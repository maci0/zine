//! MSVCRT low-level file descriptor I/O.

const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const builtin = @import("builtin");
const platform = @import("../../platform.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const io = @import("io.zig");
const state = @import("state.zig");
const host_io = @import("../host_io.zig");

const FILE = state.File;

/// MSVCRT errno for a failed low-level operation whose host cause the
/// raw-syscall layer collapsed to a generic error. EIO is the honest value:
/// the operation did not land, and the guest must not read errno 0 beside -1.
const ERRNO_EIO: i32 = 5;
const ERRNO_ENOENT: i32 = 2;
const ERRNO_EBADF: i32 = 9;
const ERRNO_EINVAL: i32 = 22;
/// EOVERFLOW: a 64-bit file offset/size that the 32-bit CRT return type
/// (`long`) cannot name. The wrappers below report -1 here instead of a
/// truncating `@intCast` (panic in safe builds, wrap to a negative or
/// small-positive value in ReleaseFast on a >2GiB file).
const ERRNO_EOVERFLOW: i32 = 75;

/// Narrow a host 64-bit offset/size to the CRT's signed 32-bit return,
/// failing with -1/EOVERFLOW past INT32_MAX instead of truncating. Takes
/// i128 so a u64 size past i64 range coerces cleanly instead of trapping
/// in an intermediate cast.
fn i32FromI64(v: i128) ?i32 {
    if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return null;
    return @intCast(v);
}

fn longOrOverflow(v: i128) i32 {
    return i32FromI64(v) orelse fail(ERRNO_EOVERFLOW);
}

/// The -1 a failed call returns beside errno.
fn fail(errno: i32) i32 {
    state.setErrno(errno);
    return -1;
}

/// Low 32 bits of a host size for the 32-bit `struct stat` size field
/// (offset 20). MSVC's 32-bit stat stores `long` there, so bytes past
/// 4GiB are unrepresentable; wrap explicitly the way the native struct
/// does (the old `@intCast` trapped in safe builds past 4GiB).
fn statSize32(size: u64) u32 {
    return @truncate(size);
}

/// The guest's `struct _stat`, whose C layout pads st_mode to offset 6.
const CrtStat = extern struct {
    dev: u32,
    ino: u16 = 0,
    mode: u16 align(2),
    nlink: i16 = 1,
    uid: i16 = 0,
    gid: i16 = 0,
    rdev: u32,
    size: u32,
    atime: i32,
    mtime: i32,
    ctime: i32,

    fn init(dev: u32, st: std.Io.File.Stat, executable: bool) CrtStat {
        // The type, then read and write (nothing is read-only here) for all.
        const mode: u16 = 0o666 | @as(u16, switch (st.kind) {
            .directory => 0x4000, // _S_IFDIR
            .character_device => 0x2000, // _S_IFCHR
            .named_pipe => 0x1000, // _S_IFIFO
            else => 0x8000, // _S_IFREG
        });
        const seconds = struct {
            fn of(stamp: std.Io.Timestamp) i32 {
                return std.math.lossyCast(i32, @divFloor(stamp.nanoseconds, std.time.ns_per_s));
            }
        }.of;
        return .{
            .dev = dev,
            .mode = if (executable or st.kind == .directory) mode | 0o111 else mode,
            .rdev = dev,
            .size = statSize32(st.size),
            .atime = seconds(st.atime orelse st.mtime),
            .mtime = seconds(st.mtime),
            .ctime = seconds(st.ctime),
        };
    }
};

/// Determines if a file has the specified access permissions.
/// Implementation status: Fully implemented
pub fn access(path_ptr: usize, mode: i32) callconv(.c) i32 {
    if (path_ptr == 0) return fail(ERRNO_EINVAL);
    const path = trace.c_span(path_ptr);
    const result = host_io.access(path, mode);
    if (result != 0) {
        state.setErrno(if (host_io.stat(path) == null) 2 else 13); // ENOENT / EACCES
    }
    if (trace.enable_tracing) trace.print("MSVCRT: _access('{s}', {d}) -> {d}\n", .{ path, mode, result });
    return result;
}

/// Deletes a file (`_unlink` and `remove`). Returns 0 on success, -1 on failure.
/// Implementation status: Partially implemented
pub fn unlink(path_ptr: usize) callconv(.c) i32 {
    if (path_ptr == 0) return fail(ERRNO_EINVAL);
    const path = trace.c_span(path_ptr);
    const result = @import("../posix_fs.zig").unlink(path);
    if (result != 0) {
        // -1 beside errno 0 read as success-adjacent to the guest; name the
        // common cause (missing file) and fall back to EIO otherwise, as
        // read/write do. posix_fs collapses the host errno, so ENOENT vs
        // EACCES cannot be distinguished past it without re-statting here.
        state.setErrno(if (host_io.stat(path) == null) ERRNO_ENOENT else ERRNO_EIO);
    }
    if (trace.enable_tracing) trace.print("MSVCRT: _unlink('{s}') -> {d}\n", .{ path, result });
    return result;
}

/// Renames or moves a file. Returns 0 on success, -1 on failure.
/// Implementation status: Partially implemented
pub fn rename(old_ptr: usize, new_ptr: usize) callconv(.c) i32 {
    if (old_ptr == 0 or new_ptr == 0) return fail(ERRNO_EINVAL);
    const old_path = trace.c_span(old_ptr);
    const new_path = trace.c_span(new_ptr);
    const result = @import("../posix_fs.zig").renameWin32(old_path, new_path);
    if (result != 0) {
        // renameWin32 fails for an existing destination (EEXIST), a missing
        // source (ENOENT), or a host error (EIO); distinguish the first two
        // by re-statting so the guest's errno-based retry logic works.
        state.setErrno(blk: {
            if (host_io.stat(new_path) != null) break :blk 17; // EEXIST
            if (host_io.stat(old_path) == null) break :blk 2; // ENOENT
            break :blk ERRNO_EIO;
        });
    }
    if (trace.enable_tracing) trace.print("MSVCRT: rename('{s}' -> '{s}') -> {d}\n", .{ old_path, new_path, result });
    return result;
}

/// Opens a file; `_open` is `_sopen` without the sharing argument.
/// Implementation status: Partially implemented
pub fn open(path_ptr: usize, oflag: i32, pmode: i32) callconv(.c) i32 {
    return sopen(path_ptr, oflag, 0, pmode);
}

/// Opens a file with shared access.
/// Implementation status: Partially implemented
pub fn sopen(path_ptr: usize, oflag: i32, shflag: i32, pmode: i32) callconv(.c) i32 {
    _ = shflag;
    _ = pmode;
    if (path_ptr == 0) return fail(ERRNO_EINVAL);
    const path = trace.c_span(path_ptr);

    if (trace.enable_tracing) trace.print("MSVCRT: _sopen('{s}', {x})\n", .{ path, oflag });

    // Translate Windows oflags to POSIX flags
    // Windows CRT flag values (from MSVC headers)
    const o_wronly = 0x0001;
    const o_rdwr = 0x0002;
    const o_append = 0x0008;
    const o_creat = 0x0100;
    const o_excl = 0x0400;
    const o_trunc = 0x0200;

    var flags: u32 = 0;
    if ((oflag & o_creat) != 0) flags |= host_io.O_CREAT;
    // _O_EXCL with _O_CREAT is the guest's create-only-if-absent guard: a
    // rerun (retry after an ambiguous failure, replayed setup step) must
    // fail EEXIST instead of reopening and truncating the first run's file.
    // Dropping it made the guard a silent truncating reopen.
    if ((oflag & o_creat) != 0 and (oflag & o_excl) != 0) flags |= host_io.O_EXCL;
    if ((oflag & o_rdwr) != 0) {
        flags |= host_io.O_RDWR;
    } else if ((oflag & o_wronly) != 0) {
        flags |= host_io.O_WRONLY;
    }
    if ((oflag & o_trunc) != 0) flags |= host_io.O_TRUNC;
    if ((oflag & o_append) != 0) flags |= host_io.O_APPEND;

    const rc = host_io.open(path, flags, 0o666);
    if (rc < 0) {
        // Exclusive-create refusal is EEXIST (17) so the guest's retry logic
        // can tell "already created" from a generic open failure; other
        // failures keep the -1 return beside a set errno, never a bare -1.
        if ((flags & host_io.O_EXCL) != 0 and host_io.stat(path) != null) {
            state.setErrno(17); // EEXIST
        } else {
            state.setErrno(2); // ENOENT: missing file/dir is the common _open failure
        }
    }
    if (trace.enable_tracing) trace.print("  -> fd {d}\n", .{rc});
    return rc;
}

/// Reads data from a file.
/// Implementation status: Fully implemented
pub fn read(fd: i32, buffer: [*]u8, count: u32) callconv(.c) i32 {
    if (trace.enable_tracing) trace.print("MSVCRT: _read(fd={d}, count={d})\n", .{ fd, count });
    if (count == 0) return 0;
    const file = host_io.fileFromFd(fd);
    const buf = buffer;
    const read_bytes = host_io.readFromFile(file, buf[0..count]) catch |err| {
        // -1 is the documented failure return beside errno; returning it with
        // errno untouched made a failed read look like a clean -1/EOF.
        if (trace.enable_tracing) trace.print("MSVCRT: _read(fd={d}, count={d}) failed: {t}\n", .{ fd, count, err });
        return fail(ERRNO_EIO);
    };
    if (trace.enable_tracing) {
        trace.print("  -> read {d} bytes\n", .{read_bytes});
        for (0..read_bytes) |i| {
            trace.print("{x:0>2} ", .{buf[i]});
        }
        trace.print("\n", .{});
    }
    return @intCast(read_bytes);
}

/// Writes data to a file.
/// Implementation status: Fully implemented
pub fn write(fd: i32, buffer_ptr: usize, count: u32) callconv(.c) i32 {
    if (trace.enable_tracing) trace.print("MSVCRT: _write(fd={d}, buf={x}, count={d})\n", .{ fd, buffer_ptr, count });
    if (buffer_ptr == 0 or count == 0) return 0;
    // On WASM, read from guest memory buffer directly instead of trace.addr
    // (which may return a stale host pointer if WASM memory grew)
    const slice = if (x86_memory.guest_memory) |gmem| blk: {
        const offset = @as(u32, @truncate(buffer_ptr)) -% gmem.base_addr;
        if (offset < gmem.base.len) {
            // A count past the end of guest memory names no buffer.
            if (count > gmem.base.len - offset) return fail(ERRNO_EINVAL);
            break :blk gmem.base[offset..][0..count];
        }
        break :blk @as([*]const u8, @ptrFromInt(trace.addr(buffer_ptr)))[0..count];
    } else @as([*]const u8, @ptrFromInt(trace.addr(buffer_ptr)))[0..count];
    const out_file = host_io.fileFromFd(fd);
    host_io.writeAllToFile(out_file, slice) catch |err| {
        // _write's contract is -1 plus errno; a trace-only note left the
        // guest with errno 0 beside the failure, indistinguishable from a
        // clean zero-byte write.
        if (trace.enable_tracing) trace.print("MSVCRT: _write(fd={d}, count={d}) failed: {t}\n", .{ fd, count, err });
        return fail(ERRNO_EIO);
    };
    return @bitCast(count);
}

/// Moves the file pointer to the specified location.
/// Implementation status: Fully implemented
pub fn lseek(fd: i32, offset: i32, origin: i32) callconv(.c) i32 {
    if (origin < 0 or origin > 2) return fail(ERRNO_EINVAL);
    const pos = platform.lseek(host_io.fileFromFd(fd).handle, offset, @intCast(origin));
    if (pos < 0) return fail(if (host_io.statFile(host_io.fileFromFd(fd)) == null) ERRNO_EBADF else ERRNO_EINVAL);
    return longOrOverflow(pos);
}

/// Closes the specified file.
/// Implementation status: Fully implemented
pub fn close(fd: i32) callconv(.c) i32 {
    if (trace.enable_tracing) trace.print("MSVCRT: _close(fd={d})\n", .{fd});
    if (comptime platform.is_wasm) {
        if (fd == 3) {
            if (trace.enable_tracing) trace.print("  -> ignored (WASI root dir)\n", .{});
            return 0;
        }
    }
    if (fd < 3) return fail(ERRNO_EBADF);
    // A failed close is reported, not success: the fd stays open (or its state
    // is unknown) and the guest must not reuse it blindly.
    return if (host_io.closeFileChecked(host_io.fileFromFd(fd))) 0 else fail(ERRNO_EBADF);
}

/// Retrieves the file descriptor associated with a stream.
/// Implementation status: Fully implemented
pub fn fileno(file_ptr: ?*FILE) callconv(.c) i32 {
    if (file_ptr) |ms_file| {
        return ms_file.file;
    }
    return -1;
}

/// Gets the current position of the file pointer.
/// Implementation status: Fully implemented
pub fn tell(fd: i32) callconv(.c) i32 {
    return lseek(fd, 0, 1);
}

/// Changes the size of a file.
/// Implementation status: Fully implemented
pub fn chsize(fd: i32, size: i32) callconv(.c) i32 {
    if (size < 0) return fail(ERRNO_EINVAL);
    host_io.setLength(host_io.fileFromFd(fd), @intCast(size)) catch {
        if (trace.enable_tracing) trace.print("MSVCRT: _chsize(fd={d}, size={d}) failed\n", .{ fd, size });
        return fail(ERRNO_EIO);
    };
    return 0;
}

/// Gets the length of a file.
/// Implementation status: Fully implemented
pub fn filelength(fd: i32) callconv(.c) i32 {
    const st = host_io.statFile(host_io.fileFromFd(fd)) orelse return fail(ERRNO_EBADF);
    if (trace.enable_tracing) trace.print("MSVCRT: _filelength(fd={d}) -> {d}\n", .{ fd, st.size });
    return longOrOverflow(st.size);
}

/// Gets status information on a file.
/// Implementation status: Partially implemented
pub fn stat(path_str: [*:0]const u8, out: *align(1) CrtStat) callconv(.c) i32 {
    const path = std.mem.span(path_str);
    const st = host_io.stat(path) orelse {
        if (trace.enable_tracing) trace.print("MSVCRT: _stat('{s}') -> -1\n", .{path});
        return fail(ERRNO_ENOENT);
    };
    const extension = std.fs.path.extension(path);
    const executable = for ([_][]const u8{ ".exe", ".com", ".bat", ".cmd" }) |name| {
        if (std.ascii.eqlIgnoreCase(extension, name)) break true;
    } else false;
    out.* = .init(2, st, executable); // drive C
    if (trace.enable_tracing) trace.print("MSVCRT: _stat('{s}') -> 0 (size={d})\n", .{ path, st.size });
    return 0;
}

/// Gets status information on an open file.
/// Implementation status: Partially implemented
pub fn fstat(fd: i32, out: *align(1) CrtStat) callconv(.c) i32 {
    const st = host_io.statFile(host_io.fileFromFd(fd)) orelse return fail(ERRNO_EBADF);
    out.* = .init(@bitCast(fd), st, false);
    if (trace.enable_tracing) trace.print("MSVCRT: _fstat(fd={d}) -> size {d}\n", .{ fd, st.size });
    return 0;
}

/// Whether a descriptor names a character device.
/// Implementation status: Fully implemented
pub fn isatty(fd: i32) callconv(.c) i32 {
    const st = host_io.statFile(host_io.fileFromFd(fd)) orelse return fail(ERRNO_EBADF) + 1;
    return if (st.kind == .character_device) 0x40 else 0; // FDEV
}

/// Returns a second descriptor for the open file.
/// Implementation status: Fully implemented (fails on WASM)
pub fn dup(fd: i32) callconv(.c) i32 {
    return platform.dup(fd) catch fail(ERRNO_EBADF);
}

/// Makes `to` name `from`'s open file, closing what it named before.
/// Implementation status: Fully implemented (fails on WASM)
pub fn dup2(from: i32, to: i32) callconv(.c) i32 {
    const done = switch (comptime builtin.target.os.tag) {
        .linux => std.os.linux.errno(std.os.linux.dup2(from, to)) == .SUCCESS,
        .macos => std.c.dup2(from, to) >= 0,
        else => false,
    };
    return if (done) 0 else fail(ERRNO_EBADF);
}

/// Stores a pipe's read and write descriptors.
/// Implementation status: Partially implemented (fails on WASM)
pub fn pipe(fds: *align(1) [2]i32, size: u32, mode: i32) callconv(.c) i32 {
    if (trace.enable_tracing) trace.print("MSVCRT: _pipe(size={d}, mode={x})\n", .{ size, mode });
    fds.* = platform.pipe() catch return fail(24); // EMFILE
    return 0;
}

/// Win32 `WIN32_FIND_DATAA` (320 bytes) translated into the MSVCRT
/// `_finddata_t` the guest reads: attributes, three 32-bit stamps (seconds
/// since the Unix epoch), size, name.
const CRT_FIND_DATA = extern struct {
    attrib: u32 = 0,
    time_create: i32 = 0,
    time_access: i32 = 0,
    time_write: i32 = 0,
    size: u32 = 0,
    name: [260]u8 = @as([260]u8, @splat(0)),
};

fn fileTimeToUnixSeconds(ft: @import("../constants.zig").FILETIME) i64 {
    // Signed i128: a pre-1970 stamp is a negative Unix time (1969-12-31
    // 23:59:59 is -1), not the epoch. Clamping it to 0 made every
    // pre-1970 file look exactly epoch-born, and the unsigned subtraction
    // had no way to say so. The 1601 lower bound reaches -11644473600,
    // well inside i64, and the u64 tick range tops out near year 30828,
    // also inside i64 seconds.
    const ticks: i128 = (@as(i128, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    const epoch_diff: i128 = 11644473600; // seconds between 1601 and 1970
    return @intCast(@divFloor(ticks, 10_000_000) - epoch_diff);
}

/// A `time_t` field of the find data: -1 for a stamp it cannot hold, as for
/// one the file system does not keep.
fn findTime(ft: @import("../constants.zig").FILETIME) i32 {
    return i32FromI64(fileTimeToUnixSeconds(ft)) orelse -1;
}

fn stampCrtFindData(out: *align(1) CRT_FIND_DATA, fd: *align(1) @import("../constants.zig").WIN32_FIND_DATAA) void {
    out.* = .{};
    out.attrib = fd.dwFileAttributes;
    out.time_create = findTime(fd.ftCreationTime);
    out.time_access = findTime(fd.ftLastAccessTime);
    out.time_write = findTime(fd.ftLastWriteTime);
    out.size = fd.nFileSizeLow;
    @memcpy(&out.name, &fd.cFileName);
}

/// Finds the first instance of a filename that matches the file specified in the argument.
/// Implementation status: Partially implemented (delegates to FindFirstFileA)
pub fn findfirst(path_ptr: usize, find_data_ptr: usize) callconv(.c) i32 {
    if (path_ptr == 0 or find_data_ptr == 0) return fail(ERRNO_EINVAL);
    const pattern = trace.c_span(path_ptr);
    if (pattern.len == 0) return fail(ERRNO_EINVAL);
    const kernel32_file = @import("../kernel32/file.zig");
    const w32 = @import("../constants.zig");
    var fd: w32.WIN32_FIND_DATAA = .{};
    const handle = kernel32_file.FindFirstFileA(path_ptr, &fd);
    if (handle == w32.INVALID_HANDLE_VALUE) {
        // Invalid parameter (bad pattern) vs no match: errno ENOENT covers
        // the missing-file case guests branch on; a null pattern was
        // already handled above.
        if (trace.enable_tracing) trace.print("MSVCRT: _findfirst('{s}') -> -1 (ENOENT)\n", .{pattern});
        return fail(ERRNO_ENOENT);
    }
    stampCrtFindData(@as(*align(1) CRT_FIND_DATA, @ptrFromInt(trace.addr(find_data_ptr))), &fd);
    if (trace.enable_tracing) trace.print("MSVCRT: _findfirst('{s}') -> handle {d}\n", .{ pattern, handle });
    return @bitCast(@as(u32, @truncate(handle))); // may have the sign bit
}

/// Finds the next name, if any, that matches the argument specified in a previous call to _findfirst.
/// Implementation status: Partially implemented (delegates to FindNextFileA)
pub fn findnext(handle: i32, find_data_ptr: usize) callconv(.c) i32 {
    if (find_data_ptr == 0) return fail(ERRNO_EINVAL);
    const kernel32_file = @import("../kernel32/file.zig");
    const w32 = @import("../constants.zig");
    var fd: w32.WIN32_FIND_DATAA = .{};
    if (kernel32_file.FindNextFileA(@as(u32, @bitCast(handle)), &fd) == 0) {
        if (trace.enable_tracing) trace.print("MSVCRT: _findnext(handle={d}) -> -1 (exhausted)\n", .{handle});
        return fail(ERRNO_ENOENT);
    }
    stampCrtFindData(@as(*align(1) CRT_FIND_DATA, @ptrFromInt(trace.addr(find_data_ptr))), &fd);
    return 0;
}

/// Releases a `_findfirst` search handle (`_findclose`).
/// Implementation status: Partially implemented (delegates to FindClose)
pub fn findclose(handle: i32) callconv(.c) i32 {
    if (@import("../kernel32/file.zig").FindClose(@as(u32, @bitCast(handle))) == 0) return fail(ERRNO_EBADF);
    return 0;
}

/// Retrieves the operating-system file handle that is associated with the specified file descriptor.
/// Implementation status: Fully implemented
pub fn get_osfhandle(fd: i32) callconv(.c) isize {
    return @as(isize, @intCast(fd));
}

/// Associates a C run-time file descriptor with an existing operating-system file handle.
/// Implementation status: Fully implemented
pub fn open_osfhandle(osfhandle: isize, flags: i32) callconv(.c) i32 {
    _ = flags;
    return @intCast(osfhandle);
}

/// UCRT replacement for _iob array access.
/// Implementation status: Fully implemented
pub fn acrt_iob_func(index: u32) callconv(.c) usize {
    return if (index < 3) state.globalAddress("iob") + index * @sizeOf(FILE) else 0;
}

test "_unlink deletes the file and rename moves it" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const path_utils = @import("../../path_utils.zig");
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    // CL's intermediate files: C2 removes them once it has read them.
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "000000ex", .data = "il" });
    try std.testing.expectEqual(@as(i32, 0), rename(@intFromPtr(".\\000000ex"), @intFromPtr(".\\000000sy")));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "000000ex", .{}));
    try std.testing.expectEqual(@as(i32, 0), unlink(@intFromPtr(".\\000000sy")));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "000000sy", .{}));
    try std.testing.expectEqual(@as(i32, -1), unlink(@intFromPtr(".\\000000sy")));
}

test "_sopen _O_CREAT|_O_EXCL refuses a rerun and preserves the first file" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const path_utils = @import("../../path_utils.zig");
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);
    const guard = ".\\guard.bin";
    const first = sopen(@intFromPtr(guard), 0x0001 | 0x0100 | 0x0400 | 0x0200, 0, 0);
    try std.testing.expect(first >= 0);
    try std.testing.expectEqual(@as(i32, 5), write(first, @intFromPtr("first"), 5));
    try std.testing.expectEqual(@as(i32, 0), close(first));
    const saved_errno = state.getErrno();
    defer state.setErrno(saved_errno);
    state.setErrno(0);
    try std.testing.expectEqual(@as(i32, -1), sopen(@intFromPtr(guard), 0x0001 | 0x0100 | 0x0400 | 0x0200, 0, 0));
    try std.testing.expectEqual(@as(i32, 17), state.getErrno());
    const got = try tmp.dir.readFileAlloc(runtime.io(), "guard.bin", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("first", got);
}

test "32-bit file offsets fail past INT32_MAX instead of truncating" {
    const testing = std.testing;
    // A >2GiB file/offset: the old `@intCast(pos)` trapped in safe builds
    // and wrapped negative in ReleaseFast; the helper must refuse it.
    try testing.expectEqual(@as(?i32, std.math.maxInt(i32)), i32FromI64(std.math.maxInt(i32)));
    try testing.expectEqual(@as(?i32, null), i32FromI64(@as(i64, std.math.maxInt(i32)) + 1));
    try testing.expectEqual(@as(?i32, null), i32FromI64(std.math.maxInt(i64)));
    try testing.expectEqual(@as(?i32, null), i32FromI64(std.math.maxInt(u64)));
    try testing.expectEqual(@as(?i32, 0), i32FromI64(0));
    // 32-bit stat size wraps explicitly (native struct behaviour), never traps.
    try testing.expectEqual(@as(u32, 0xFFFF_FFFF), statSize32(0xFFFF_FFFF));
    try testing.expectEqual(@as(u32, 0), statSize32(0x1_0000_0000));
    try testing.expectEqual(@as(u32, 1), statSize32(0x1_0000_0001));
}

test "fileTimeToUnixSeconds keeps pre-1970 stamps negative, not epoch" {
    const ft = struct {
        fn fromTicks(ticks: u64) @import("../constants.zig").FILETIME {
            return .{
                .dwLowDateTime = @intCast(ticks & 0xFFFFFFFF),
                .dwHighDateTime = @intCast(ticks >> 32),
            };
        }
    }.fromTicks;
    const epoch_ticks: u64 = 11644473600 * 10_000_000;
    try std.testing.expectEqual(@as(i64, -1), fileTimeToUnixSeconds(ft(epoch_ticks - 10_000_000)));
    try std.testing.expectEqual(@as(i64, -1), fileTimeToUnixSeconds(ft(epoch_ticks - 1)));
    try std.testing.expectEqual(@as(i64, -11644473600), fileTimeToUnixSeconds(ft(0)));
    try std.testing.expectEqual(@as(i64, 0), fileTimeToUnixSeconds(ft(epoch_ticks)));
    try std.testing.expectEqual(@as(i64, 1), fileTimeToUnixSeconds(ft(epoch_ticks + 10_000_000)));
}

test "_findfirst enumerates matches in sorted order and _findclose releases" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const path_utils = @import("../../path_utils.zig");
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    const ext = "." ++ "dat";
    for ([_][]const u8{ "zeta", "alpha", "mu" }) |stem| {
        var name_buf: [64]u8 = undefined;
        const nm = std.fmt.bufPrint(&name_buf, "{s}{s}", .{ stem, ext }) catch unreachable;
        try tmp.dir.writeFile(runtime.io(), .{ .sub_path = nm, .data = "xyz" });
    }

    var out: CRT_FIND_DATA = undefined;
    const out_ptr = @intFromPtr(&out);
    var pat_buf: [16]u8 = undefined;
    pat_buf[0] = '*';
    @memcpy(pat_buf[1..5], ext);
    pat_buf[5] = 0;

    const handle = findfirst(@intFromPtr(&pat_buf), out_ptr);
    try std.testing.expect(handle != -1);
    defer _ = findclose(handle);
    try std.testing.expectEqualStrings("alpha" ++ ext, std.mem.sliceTo(&out.name, 0));
    try std.testing.expectEqual(3, out.size);
    try std.testing.expect(out.time_write > 0);

    try std.testing.expectEqual(@as(i32, 0), findnext(handle, out_ptr));
    try std.testing.expectEqualStrings("mu" ++ ext, std.mem.sliceTo(&out.name, 0));
    try std.testing.expectEqual(@as(i32, 0), findnext(handle, out_ptr));
    try std.testing.expectEqualStrings("zeta" ++ ext, std.mem.sliceTo(&out.name, 0));
    try std.testing.expectEqual(@as(i32, -1), findnext(handle, out_ptr));
    try std.testing.expectEqual(@as(i32, 2), state.getErrno());

    var none_buf: [16]u8 = undefined;
    none_buf[0] = '*';
    @memcpy(none_buf[1..6], ".nope");
    none_buf[6] = 0;
    const none_handle = findfirst(@intFromPtr(&none_buf), out_ptr);
    try std.testing.expectEqual(@as(isize, -1), none_handle);
    try std.testing.expectEqual(@as(i32, 2), state.getErrno());

    try std.testing.expectEqual(@as(i32, 0), findclose(handle));
}

test "_stat and _fstat fill the CRT's struct" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    try std.testing.expectEqual(36, @sizeOf(CrtStat));
    try std.testing.expectEqual(6, @offsetOf(CrtStat, "mode"));
    try std.testing.expectEqual(20, @offsetOf(CrtStat, "size"));
    try std.testing.expectEqual(280, @sizeOf(CRT_FIND_DATA));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "tool.EXE", .{ .read = true });
    defer file.close(std.testing.io);
    try host_io.writeAllToFile(file, "12345");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    var st: CrtStat = undefined;
    try std.testing.expectEqual(0, stat(try std.mem.printSentinel(&path, "Z:{s}/tool.EXE", .{dir}, 0), &st));
    try std.testing.expectEqual(0o100777, st.mode);
    try std.testing.expectEqual(5, st.size);
    try std.testing.expect(st.mtime > 1_600_000_000);
    try std.testing.expectEqual(0, stat(try std.mem.printSentinel(&path, "Z:{s}", .{dir}, 0), &st));
    try std.testing.expectEqual(0o040777, st.mode);
    try std.testing.expectEqual(-1, stat(try std.mem.printSentinel(&path, "Z:{s}/none", .{dir}, 0), &st));
    try std.testing.expectEqual(ERRNO_ENOENT, state.getErrno());

    const fd: i32 = @intCast(file.handle);
    try std.testing.expectEqual(0, fstat(fd, &st));
    try std.testing.expectEqual(0o100666, st.mode);
    try std.testing.expectEqual(0, isatty(fd));

    // Two descriptors of one open file share its position.
    const second = dup(fd);
    try std.testing.expect(second >= 3 and second != fd);
    try std.testing.expectEqual(5, tell(second));
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(0, pipe(&fds, 512, 0));
    try std.testing.expectEqual(0, fstat(fds[0], &st));
    try std.testing.expectEqual(0o010666, st.mode);
    try std.testing.expectEqual(0, dup2(fds[1], second));
    try std.testing.expectEqual(2, write(second, @intFromPtr("ok"), 2));
    var got: [4]u8 = undefined;
    try std.testing.expectEqual(2, read(fds[0], &got, 4));
    for ([_]i32{ second, fds[0], fds[1] }) |open_fd| try std.testing.expectEqual(0, close(open_fd));
    for ([_]i32{ dup(second), dup2(second, fd), tell(second), filelength(second), fstat(second, &st), close(second) }) |result| {
        try std.testing.expectEqual(-1, result);
        try std.testing.expectEqual(ERRNO_EBADF, state.getErrno());
    }
}

test "_lseek past 2 GiB fails instead of trapping" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sparse = try tmp.dir.createFile(std.testing.io, "sparse", .{});
    defer sparse.close(std.testing.io);
    const fd: i32 = @intCast(sparse.handle);
    const max = std.math.maxInt(i32);
    try std.testing.expectEqual(@as(i32, max), lseek(fd, max, 0));
    try std.testing.expectEqual(@as(i32, -1), lseek(fd, 1, 1));
    try std.testing.expectEqual(ERRNO_EOVERFLOW, state.getErrno());
    try std.testing.expectEqual(@as(i32, 0), lseek(fd, 0, 0));
}

test "_write rejects a count past the end of guest memory" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved = x86_memory.guest_memory;
    defer x86_memory.guest_memory = saved;
    var bytes: [64]u8 = @splat('x');
    var gmem: x86_memory.GuestMemory = .{ .base = &bytes, .base_addr = 0x10000 };
    x86_memory.guest_memory = &gmem;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer out.close(std.testing.io);
    const fd: i32 = @intCast(out.handle);
    // offset + count wraps to 7 in 32 bits.
    try std.testing.expectEqual(@as(i32, -1), write(fd, 0x10008, 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(i32, -1), write(fd, 0x10008, 57));
    try std.testing.expectEqual(@as(i32, 56), write(fd, 0x10008, 56));
}
