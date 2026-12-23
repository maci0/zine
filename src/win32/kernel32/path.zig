const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const path_utils = @import("../../path_utils.zig");
const w32cc = @import("../../calling_convention.zig");
const builtin = @import("builtin");
const kernel32_error = @import("error.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");

// The guest's virtual current directory is canonically stored in
// path_utils so path translation and these stubs share one source of truth.

/// Retrieves the current directory for the current process.
/// Implementation status: Partially implemented (returns C:\ by default)
pub fn GetCurrentDirectoryA(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetCurrentDirectoryA(len={d})\n", .{nBufferLength});
    if (path_utils.current_directory_len == 0) {
        // Initialize from actual host CWD in Win32 format
        const host_io = @import("../host_io.zig");
        var host_cwd: [1024]u8 = undefined;
        const len = host_io.getCwd(&host_cwd);
        if (trace.enable_tracing) trace.print("KERNEL32: getCwd retrieved '{s}'\n", .{host_cwd[0..len]});
        if (len > 0) {
            path_utils.setCurrentDirectory(host_cwd[0..len]);
        } else {
            path_utils.setCurrentDirectory("C:\\");
        }
    }

    var snapshot: [1024]u8 = undefined;
    const len = path_utils.copyCurrentDirectory(&snapshot);
    if (lpBuffer != 0 and nBufferLength > len) {
        const host_buf = trace.addr(lpBuffer);
        const buf = @as([*]u8, @ptrFromInt(host_buf));
        @memcpy(buf[0..len], snapshot[0..len]);
        buf[len] = 0;
        return @intCast(len);
    }
    // Small-buffer sizing call: Win32 returns len+1 (NUL included) and
    // writes nothing when nBufferLength <= len; the > above means exactly
    // len+1 succeeds.
    return @intCast(len + 1);
}

/// Retrieves the current directory for the current process (Unicode version).
/// Implementation status: Partially implemented (returns C:\ by default)
pub fn GetCurrentDirectoryW(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetCurrentDirectoryW(len={d})\n", .{nBufferLength});
    if (path_utils.current_directory_len == 0) {
        path_utils.setCurrentDirectory("C:\\");
    }
    var snapshot: [1024]u8 = undefined;
    const len = path_utils.copyCurrentDirectory(&snapshot);
    // The store is UTF-8 (SetCurrentDirectoryA converts CP1252 in, the W
    // twin converts CP1252 out), so the wide form needs a real UTF-8 ->
    // UTF-16 conversion: one unit per byte splits every non-ASCII
    // character, and the byte length is not the WCHAR count for the
    // sizing call.
    const need = text_utils.utf16Len(snapshot[0..len]);
    if (lpBuffer != 0 and nBufferLength > need) {
        const host_buf = trace.addr(lpBuffer);
        const buf = @as([*]u16, @ptrFromInt(host_buf));
        const n = text_utils.utf8ToWide(snapshot[0..len], buf[0 .. @as(usize, nBufferLength) - 1]);
        buf[n] = 0;
        return @intCast(n);
    }
    return @intCast(need + 1);
}

/// Changes the current directory for the current process.
/// Implementation status: Partially implemented
pub fn SetCurrentDirectoryA(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPathName == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const path = trace.c_span(lpPathName);
    if (trace.enable_tracing) trace.print("KERNEL32: SetCurrentDirectoryA('{s}')\n", .{path});

    const copy_len = @min(path.len, 1023);
    path_utils.setCurrentDirectory(path[0..copy_len]);
    return 1;
}

/// Changes the current directory for the current process (Unicode version).
/// Implementation status: Partially implemented (handles basic path conversion)
pub fn SetCurrentDirectoryW(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPathName == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    // lpPathName is a guest VA (usize param, not auto-translated).
    const wstr = @as([*]const u16, @ptrFromInt(trace.addr(lpPathName)));
    // Convert wide to the CP1252 store the A form and setCurrentDirectory
    // use, one code point at a time: &0xFF turned U+20AC into 0xAC and
    // U+4F60 into 0x60, corrupting any non-Latin directory name.
    const wlen = std.mem.findScalar(u16, wstr[0..1023], 0) orelse 1023;
    var narrow: [1024]u8 = undefined;
    const converted = ansi.wideToAnsi(wstr[0..wlen], narrow[0..1023]);
    if (trace.enable_tracing) trace.print("KERNEL32: SetCurrentDirectoryW('{s}')\n", .{converted});
    path_utils.setCurrentDirectory(converted);
    return 1;
}

/// Writes ASCII `text` and its NUL at guest address `lpBuffer`, one `Unit`
/// per character.
pub fn writeAsciiZ(comptime Unit: type, lpBuffer: usize, text: []const u8) void {
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpBuffer)));
    for (out[0..text.len], text) |*unit, c| unit.* = c;
    out[text.len] = 0;
}

/// The shared Get*Directory/GetTempPath contract: the length written when
/// `path` and its NUL fit in `size` units, else the size required.
pub fn copyFixedPath(comptime Unit: type, comptime path: []const u8, lpBuffer: usize, size: u32) u32 {
    if (lpBuffer == 0 or size <= path.len) return path.len + 1;
    writeAsciiZ(Unit, lpBuffer, path);
    return path.len;
}

/// Index just past the last separator of a Win32 path, where its file name
/// starts.
pub fn fileNameStart(comptime Unit: type, path: []const Unit) usize {
    return if (std.mem.findLastAny(Unit, path, &.{ '\\', '/' })) |at| at + 1 else 0;
}

const windows_directory = "C:\\WINDOWS";

/// Retrieves the path of the Windows directory.
/// Implementation status: Partially implemented (returns C:\WINDOWS)
pub fn GetWindowsDirectoryA(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetWindowsDirectoryA(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    return copyFixedPath(u8, windows_directory, lpBuffer, uSize);
}

pub fn GetWindowsDirectoryW(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetWindowsDirectoryW(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    return copyFixedPath(u16, windows_directory, lpBuffer, uSize);
}

/// Retrieves the full path and file name of the specified file.
/// Implementation status: Partially implemented
pub fn GetFullPathNameA(lpFileName: usize, nBufferLength: u32, lpBuffer: usize, lpFilePart: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName == 0) return 0;
    const name = trace.c_span(lpFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFullPathNameA('{s}')\n", .{name});
    const host_io = @import("../host_io.zig");

    if (lpBuffer == 0 or nBufferLength == 0) return @intCast(requiredLen(name));

    const host_buf = trace.addr(lpBuffer);
    const buf = @as([*]u8, @ptrFromInt(host_buf));
    const resolved_len = host_io.getFullPath(name, buf[0..nBufferLength]);

    const result_len = resolved_len;

    if (result_len > 0 and lpFilePart != 0) {
        var last_sep: usize = 0;
        for (0..result_len) |i| {
            if (buf[i] == '\\' or buf[i] == '/') last_sep = i + 1;
        }
        const host_fp = trace.addr(lpFilePart);
        @as(*u32, @ptrFromInt(host_fp)).* = @truncate(lpBuffer + last_sep);
    }
    return @intCast(result_len);
}

/// Buffer size a caller must pass to hold the resolved path, NUL included.
/// This is what Win32 returns from the sizing call, so it has to measure the
/// resolved path rather than the input name.
fn requiredLen(name: []const u8) usize {
    const host_io = @import("../host_io.zig");
    var scratch: [1024]u8 = undefined;
    const resolved = host_io.getFullPath(name, &scratch);
    if (resolved > 0) return resolved + 1;
    return name.len + 1;
}

/// Retrieves the full path and file name of the specified file (Unicode version).
/// Implementation status: Partially implemented
pub fn GetFullPathNameW(lpFileName: usize, nBufferLength: u32, lpBuffer: usize, lpFilePart: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName == 0) return 0;
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpFileName)));
    var len: usize = 0;
    // Bound in the condition, first: the in-body break tested len only
    // after src[len] was already read, so an unterminated buffer read
    // past the cap (to an unmapped page) before the break could fire.
    while (len < 1024 and src[len] != 0) : (len += 1) {}
    if (trace.enable_tracing) trace.print("KERNEL32: GetFullPathNameW(len={d})\n", .{len});

    // The A twin resolves a relative name against the current directory.
    // Resolving here too keeps a program that calls both from seeing a relative
    // path from one and an absolute path from the other.
    const host_io = @import("../host_io.zig");
    var narrow: [1024]u8 = undefined;
    const n_name = text_utils.wideToUtf8(src[0..len], &narrow);
    var scratch: [1024]u8 = undefined;
    const resolved = host_io.getFullPath(n_name, &scratch);

    var wide_need: [1024]u16 = undefined;
    const need: u32 = if (resolved > 0)
        @intCast(text_utils.utf8ToWide(scratch[0..resolved], &wide_need) + 1)
    else
        @intCast(len + 1);

    if (lpBuffer == 0 or nBufferLength < need) return need;

    const buf = @as([*]u16, @ptrFromInt(trace.addr(lpBuffer)));
    const written: u32 = if (resolved > 0)
        @intCast(text_utils.utf8ToWide(scratch[0..resolved], buf[0..nBufferLength]))
    else blk: {
        for (0..len) |i| buf[i] = src[i];
        break :blk @intCast(len);
    };
    buf[written] = 0;

    if (lpFilePart != 0) {
        var last_sep: u32 = 0;
        for (0..written) |i| {
            if (buf[i] == '\\' or buf[i] == '/') last_sep = @intCast(i + 1);
        }
        const host_fp = trace.addr(lpFilePart);
        @as(*align(1) u32, @ptrFromInt(host_fp)).* = @truncate(lpBuffer + last_sep * 2);
    }
    return written;
}

/// Creates a new directory.
/// Implementation status: Partially implemented (single directory; see below)
///
/// Windows fails with ERROR_ALREADY_EXISTS (183) when the directory already
/// exists, including under a different case spelling: the guest's
/// create-or-fail guard must not report success on a rerun, and must not
/// create a second directory the case-insensitive namespace cannot tell
/// apart from the first. Parent directories are not created implicitly.
pub fn CreateDirectoryA(lpPathName: usize, lpSecurityAttributes: usize) callconv(w32cc.WINAPI) i32 {
    return createDirectoryImpl(lpPathName, lpSecurityAttributes);
}

/// Unicode twin of `CreateDirectoryA`: the path arrives wide, so it is
/// narrowed first. Registering the A form directly read the wide path as
/// narrow bytes (the first character followed by a NUL).
pub fn CreateDirectoryW(lpPathName: usize, lpSecurityAttributes: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPathName == 0) return 0;
    const wstr = trace.c_span_w(lpPathName);
    var narrow: [1024]u8 = undefined;
    const converted = ansi.narrowWide(wstr, narrow[0..]);
    if (converted.len >= 1024) return 0;
    var buf: [1024]u8 = @splat(0);
    @memcpy(buf[0..converted.len], converted);
    if (trace.enable_tracing) trace.print("KERNEL32: CreateDirectoryW('{s}')\n", .{converted});
    return createDirectoryImpl(@intFromPtr(&buf), lpSecurityAttributes);
}

fn createDirectoryImpl(lpPathName: usize, lpSecurityAttributes: usize) i32 {
    _ = lpSecurityAttributes;
    if (lpPathName == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const path = trace.c_span(lpPathName);
    if (trace.enable_tracing) trace.print("KERNEL32: CreateDirectoryA('{s}')\n", .{path});
    var host_buf: [1024]u8 = undefined;
    // toHostPath maps Win32 paths into drive_c/ and anchors ".." there, so a
    // guest cannot create directories outside the virtual drive.
    const len = path_utils.toHostPath(path, &host_buf);
    if (len == 0) {
        log.err("CreateDirectoryA('{s}'): cannot resolve to a host path", .{path});
        kernel32_error.SetLastError(3); // ERROR_PATH_NOT_FOUND
        return 0;
    }
    const host_path = host_buf[0..len];
    // Already-exists covers any case variant (and the folded spelling), so
    // a rerun fails instead of succeeding silently a second time.
    var ci_buf: [1024]u8 = undefined;
    var folded_buf: [1024]u8 = undefined;
    @memcpy(folded_buf[0..len], host_path);
    const folded_len = path_utils.foldFilenameInPlace(&folded_buf, len);
    if (hostDirExists(host_path) or
        hostDirExists(folded_buf[0..folded_len]) or
        path_utils.tryCaseInsensitiveResolve(host_path, &ci_buf) != null)
    {
        kernel32_error.SetLastError(183); // ERROR_ALREADY_EXISTS
        return 0;
    }
    if (comptime builtin.target.os.tag == .linux) {
        var nt_buf: [std.posix.PATH_MAX]u8 = undefined;
        if (host_path.len >= nt_buf.len) {
            log.err("CreateDirectoryA('{s}'): host path too long ({d} bytes)", .{ path, host_path.len });
            kernel32_error.SetLastError(3); // ERROR_PATH_NOT_FOUND
            return 0;
        }
        @memcpy(nt_buf[0..host_path.len], host_path);
        nt_buf[host_path.len] = 0;
        const rc = std.os.linux.mkdir(@ptrCast(&nt_buf), 0o777);
        if (@as(isize, @bitCast(rc)) < 0) {
            const errno = std.os.linux.errno(rc);
            log.err("CreateDirectoryA('{s}'): host mkdir failed: {t}", .{ path, errno });
            kernel32_error.SetLastError(switch (errno) {
                .EXIST => 183, // ERROR_ALREADY_EXISTS
                .NOENT, .NOTDIR => 3, // ERROR_PATH_NOT_FOUND
                .ACCES, .PERM => 5, // ERROR_ACCESS_DENIED
                else => 5,
            });
            return 0;
        }
        return 1;
    }
    std.Io.Dir.cwd().createDir(runtime.io(), host_path, .default_dir) catch |err| {
        log.err("CreateDirectoryA('{s}'): host mkdir failed: {t}", .{ path, err });
        kernel32_error.SetLastError(switch (err) {
            error.PathAlreadyExists => 183, // ERROR_ALREADY_EXISTS
            error.FileNotFound, error.NotDir => 3, // ERROR_PATH_NOT_FOUND
            error.AccessDenied => 5, // ERROR_ACCESS_DENIED
            else => 5,
        });
        return 0;
    };
    return 1;
}

fn hostDirExists(path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        var nt: [std.posix.PATH_MAX]u8 = undefined;
        if (path.len >= nt.len) return false;
        @memcpy(nt[0..path.len], path);
        nt[path.len] = 0;
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, @ptrCast(&nt), std.os.linux.AT.NO_AUTOMOUNT, .{ .TYPE = true }, &stx);
        if (@as(isize, @bitCast(rc)) != 0) return false;
        return (stx.mode & std.os.linux.S.IFMT) == std.os.linux.S.IFDIR;
    }
    var file = std.Io.Dir.cwd().openDir(runtime.io(), path, .{}) catch return false;
    file.close(runtime.io());
    return true;
}

/// SHCreateDirectoryExW equivalent: creates `pszPath` including any
/// missing parents, anchored at `pszDirectory` when given (else the guest
/// current directory). Unlike CreateDirectory, already-existing is success:
/// the shell API is the idempotent mkdir -p installers rely on, so a
/// rerun converges on the same directory instead of failing setup that
/// cannot tell "created by my first attempt" from an error.
pub fn SHCreateDirectoryExW(hwnd: usize, pszDirectory: usize, pszPath: usize) callconv(w32cc.WINAPI) i32 {
    _ = hwnd;
    if (pszPath == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    var narrow: [1024]u8 = undefined;
    const converted = ansi.narrowWide(trace.c_span_w(pszPath), narrow[0..]);
    if (converted.len >= 1024) return 0;
    var full_buf: [1024]u8 = undefined;
    var path_slice: []const u8 = converted;
    if (pszDirectory != 0) {
        const dir_converted = ansi.narrowWide(trace.c_span_w(pszDirectory), full_buf[0..]);
        if (dir_converted.len >= 1024) return 0;
        const sep: u8 = if (dir_converted.len > 0 and (dir_converted[dir_converted.len - 1] == '\\' or dir_converted[dir_converted.len - 1] == '/')) 0 else '\\';
        if (dir_converted.len + @as(usize, @intFromBool(sep != 0)) + converted.len >= full_buf.len) return 0;
        var pos = dir_converted.len;
        if (sep != 0) {
            full_buf[pos] = sep;
            pos += 1;
        }
        @memcpy(full_buf[pos..][0..converted.len], converted);
        path_slice = full_buf[0 .. pos + converted.len];
    }
    return createDirectoryPathIdempotent(path_slice);
}

fn createDirectoryPathIdempotent(path: []const u8) i32 {
    var host_buf: [1024]u8 = undefined;
    const len = path_utils.toHostPath(path, &host_buf);
    if (len == 0) {
        kernel32_error.SetLastError(3); // ERROR_PATH_NOT_FOUND
        return 0;
    }
    const host_path = host_buf[0..len];
    var ci_buf: [1024]u8 = undefined;
    if (path_utils.tryCaseInsensitiveResolve(host_path, &ci_buf) != null) return 1;
    var folded_buf: [1024]u8 = undefined;
    @memcpy(folded_buf[0..len], host_path);
    const folded_len = path_utils.foldFilenameInPlace(&folded_buf, len);
    if (hostDirExists(host_path) or hostDirExists(folded_buf[0..folded_len])) return 1;
    std.Io.Dir.cwd().createDirPath(runtime.io(), host_path) catch |err| {
        // A concurrent/previous create landing between the checks above and
        // mkdir is success, not failure: the directory is there.
        var ci2: [1024]u8 = undefined;
        if (path_utils.tryCaseInsensitiveResolve(host_path, &ci2) != null) return 1;
        if (err == error.PathAlreadyExists and hostDirExists(host_path)) return 1;
        log.err("SHCreateDirectoryExW('{s}'): host mkdir failed: {t}", .{ path, err });
        kernel32_error.SetLastError(switch (err) {
            error.PathAlreadyExists => 183,
            error.FileNotFound, error.NotDir => 3,
            error.AccessDenied => 5,
            else => 5,
        });
        return 0;
    };
    return 1;
}

/// Deletes an existing empty directory. Returns TRUE on success.
/// Implementation status: Fully implemented
pub fn RemoveDirectoryA(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPathName == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const path = trace.c_span(lpPathName);
    if (trace.enable_tracing) trace.print("KERNEL32: RemoveDirectoryA('{s}')\n", .{path});
    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(path, &host_buf);
    if (host_len == 0) {
        log.err("RemoveDirectoryA('{s}'): cannot resolve to a host path", .{path});
        kernel32_error.SetLastError(3); // ERROR_PATH_NOT_FOUND (also missing dir)
        return 0;
    }

    if (!deleteDirHost(host_buf[0..host_len])) {
        const folded_len = path_utils.foldFilenameInPlace(&host_buf, host_len);
        if (!deleteDirHost(host_buf[0..folded_len])) {
            log.err("RemoveDirectoryA('{s}'): host rmdir failed", .{path});
            kernel32_error.SetLastError(145); // ERROR_DIR_NOT_EMPTY
            return 0;
        }
    }
    return 1;
}

/// Wide twin of `RemoveDirectoryA`: narrows the UTF-16 path first, like
/// `CreateDirectoryW`. Registering the A form read wide bytes as narrow,
/// so "C:\d" arrived as "C" and the call failed (or removed the wrong
/// directory) for every non-trivial wide path.
pub fn RemoveDirectoryW(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPathName == 0) return 0;
    var narrow: [1024]u8 = undefined;
    const converted = ansi.narrowWide(trace.c_span_w(lpPathName), &narrow);
    if (converted.len >= 1024) return 0;
    var buf: [1024]u8 = @splat(0);
    @memcpy(buf[0..converted.len], converted);
    return RemoveDirectoryA(@intFromPtr(&buf));
}

fn deleteDirHost(host_path: []const u8) bool {
    if (comptime @import("builtin").target.os.tag == .linux) {
        var nt: [std.posix.PATH_MAX]u8 = undefined;
        if (host_path.len >= nt.len) return false;
        @memcpy(nt[0..host_path.len], host_path);
        nt[host_path.len] = 0;
        const rc = std.os.linux.rmdir(@ptrCast(&nt));
        return @as(isize, @bitCast(rc)) == 0;
    }
    std.Io.Dir.cwd().deleteDir(runtime.io(), host_path) catch return false;
    return true;
}

/// Determines whether a disk drive is a removable, fixed, CD-ROM, RAM disk, or network drive.
/// Implementation status: No-op fallback (returns DRIVE_FIXED)
pub fn stub_GetDriveTypeA(lpRootPathName: usize) callconv(w32cc.WINAPI) u32 {
    _ = lpRootPathName;
    return 3; // DRIVE_FIXED
}

/// Determines whether a disk drive is a removable, fixed, CD-ROM, RAM disk, or network drive (Unicode version).
/// Implementation status: Stub (returns DRIVE_FIXED)
pub fn stub_GetDriveTypeW(lpRootPathName: usize) callconv(w32cc.WINAPI) u32 {
    _ = lpRootPathName;
    return 3; // DRIVE_FIXED
}

/// Converts the specified path to its long form (Unicode version).
/// Implementation status: Partially implemented (currently performs identity mapping)
pub fn GetLongPathNameW(lpszShortPath: usize, lpszLongPath: usize, cchBuffer: u32) callconv(w32cc.WINAPI) u32 {
    if (lpszShortPath == 0) return 0;
    // lpszShortPath is a guest VA (usize param, not auto-translated).
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpszShortPath)));
    var len: usize = 0;
    while (len < 4096 and src[len] != 0) len += 1;
    // Sizing call (no destination) reports the size needed, NUL included. A
    // destination too small is a failure, not a silent success that copied
    // nothing, so the caller can tell the two apart.
    if (lpszLongPath == 0) return @intCast(len + 1);
    if (cchBuffer <= len) return 0;
    const host_buf = trace.addr(lpszLongPath);
    const dst = @as([*]u16, @ptrFromInt(host_buf));
    for (0..len) |i| dst[i] = src[i];
    dst[len] = 0;
    return @intCast(len);
}

test "CreateDirectoryA fails on rerun and on a case variant, without creating parents" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 1), CreateDirectoryA(@intFromPtr("NewDir"), 0));
    // Rerun: same spelling.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CreateDirectoryA(@intFromPtr("NewDir"), 0));
    try std.testing.expectEqual(@as(u32, 183), kernel32_error.GetLastError());
    // Rerun under a different case: still already exists, no second dir.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CreateDirectoryA(@intFromPtr("newdir"), 0));
    try std.testing.expectEqual(@as(u32, 183), kernel32_error.GetLastError());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "newdir", .{}));
    // Missing parent: fails rather than creating the parent implicitly.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CreateDirectoryA(@intFromPtr("nope\\child"), 0));
    try std.testing.expectEqual(@as(u32, 3), kernel32_error.GetLastError()); // ERROR_PATH_NOT_FOUND
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "nope", .{}));
    // Null path: invalid parameter, not a silent 0.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CreateDirectoryA(0, 0));
    try std.testing.expectEqual(@as(u32, 87), kernel32_error.GetLastError());
}

test "Get/SetCurrentDirectoryA buffer boundary: exactly len+1 succeeds, len reports size" {
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }
    path_utils.setCurrentDirectory("C:\\Work");
    var buf: [16]u8 = @splat(0xFF);
    // "C:\Work" is 7 chars: a success return is the char count excluding
    // the NUL (7), so len+1 (8) succeeds; only the too-small sizing call
    // (len, 7) returns len+1 (8), NUL included.
    try std.testing.expectEqual(@as(u32, 7), GetCurrentDirectoryA(8, @intFromPtr(&buf)));
    try std.testing.expectEqualStrings("C:\\Work", buf[0..7]);
    try std.testing.expectEqual(@as(u8, 0), buf[7]);
    var short: [7]u8 = @splat(0xFF);
    try std.testing.expectEqual(@as(u32, 8), GetCurrentDirectoryA(7, @intFromPtr(&short)));
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF }, &short);
    try std.testing.expectEqual(@as(u32, 8), GetCurrentDirectoryA(0, 0));
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), SetCurrentDirectoryA(0));
    try std.testing.expectEqual(@as(u32, 87), kernel32_error.GetLastError());
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), SetCurrentDirectoryW(0));
    try std.testing.expectEqual(@as(u32, 87), kernel32_error.GetLastError());
}

test "GetCurrentDirectoryW and GetWindowsDirectoryA/W share the len+1 boundary" {
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }
    path_utils.setCurrentDirectory("C:\\Work");
    var wbuf: [16]u16 = @splat(0xFFFF);
    try std.testing.expectEqual(@as(u32, 7), GetCurrentDirectoryW(8, @intFromPtr(&wbuf)));
    try std.testing.expectEqualSlices(u16, &.{ 'C', ':', '\\', 'W', 'o', 'r', 'k', 0 }, wbuf[0..8]);
    try std.testing.expectEqual(@as(u32, 8), GetCurrentDirectoryW(7, @intFromPtr(&wbuf)));

    // "C:\WINDOWS" is 10 chars: success returns 10, sizing returns 11.
    var abuf: [16]u8 = @splat(0xFF);
    // "C:\WINDOWS" is 10 chars: success returns 10 (NUL excluded), the
    // sizing call returns 11 (NUL included).
    try std.testing.expectEqual(@as(u32, 10), GetWindowsDirectoryA(@intFromPtr(&abuf), 11));
    try std.testing.expectEqualStrings("C:\\WINDOWS", abuf[0..10]);
    try std.testing.expectEqual(@as(u8, 0), abuf[10]);
    try std.testing.expectEqual(@as(u32, 11), GetWindowsDirectoryA(@intFromPtr(&abuf), 10));
    try std.testing.expectEqual(@as(u32, 11), GetWindowsDirectoryA(0, 0));

    var wwbuf: [16]u16 = @splat(0xFFFF);
    try std.testing.expectEqual(@as(u32, 10), GetWindowsDirectoryW(@intFromPtr(&wwbuf), 11));
    try std.testing.expectEqual(@as(u32, 11), GetWindowsDirectoryW(@intFromPtr(&wwbuf), 10));
    try std.testing.expectEqualSlices(u16, &.{ 'C', ':', '\\', 'W', 'I', 'N', 'D', 'O', 'W', 'S', 0 }, wwbuf[0..11]);
}

test "SHCreateDirectoryExW creates parents and converges on rerun" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);
    // Wide "Sub\Deep" via the W entry, anchored at the guest current dir.
    const wide = [_]u16{ 'S', 'u', 'b', '\\', 'D', 'e', 'e', 'p', 0 };
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 1), SHCreateDirectoryExW(0, 0, @intFromPtr(&wide)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "SEdeep", .{}));
    var walked = try tmp.dir.openDir(runtime.io(), "Sub/Deep", .{});
    walked.close(runtime.io());
    // Rerun: same path, different case spelling — still success, no second dir.
    const wide2 = [_]u16{ 's', 'u', 'b', '\\', 'd', 'E', 'E', 'p', 0 };
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 1), SHCreateDirectoryExW(0, 0, @intFromPtr(&wide2)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "sub", .{}));
    var walked2 = try tmp.dir.openDir(runtime.io(), "Sub", .{});
    walked2.close(runtime.io());
}
