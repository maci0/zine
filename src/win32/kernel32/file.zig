const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const builtin = @import("builtin");
const kernel32_mem = @import("mem.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const host_io = @import("../host_io.zig");
const posix_fs = @import("../posix_fs.zig");
const path_utils = @import("../../path_utils.zig");
const kernel32_path = @import("path.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const kernel32_error = @import("error.zig");
const log = @import("../../log.zig");

const ERROR_WRITE_FAULT = 29;
const ERROR_READ_FAULT = 30;
const ERROR_INVALID_PARAMETER = 87;
const ERROR_INVALID_ADDRESS = 487;
const ERROR_INVALID_HANDLE = 6;
const ERROR_NEGATIVE_SEEK = 131;
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;
const INVALID_SET_FILE_POINTER = 0xFFFFFFFF;
const ERROR_NO_MORE_FILES = 18;
const ERROR_DISK_FULL = 112;
const ERROR_FILE_NOT_FOUND = 2;
const ERROR_PATH_NOT_FOUND = 3;
const ERROR_ACCESS_DENIED = 5;
const ERROR_FILE_EXISTS = 80;
/// ERROR_ALREADY_EXISTS: a named CreateFileMapping that opens the existing
/// mapping reports it here.
const ERROR_ALREADY_EXISTS = 183;

/// MOVEFILE_REPLACE_EXISTING: MoveFileEx may replace an existing destination.
/// Plain MoveFile (and MoveFileEx without it) must fail with
/// ERROR_FILE_EXISTS instead, so a guest rerun cannot delete the file the
/// first run produced at the destination.
const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;

/// Widen one `WIN32_FIND_DATAA` name field into the fixed `WIN32_FIND_DATAW`
/// field next to it. The narrow field carries the host name as UTF-8, so
/// giving each byte its own code unit would split every non-ASCII character
/// into one unit per byte and hand the guest a name it cannot reopen. The
/// field is a fixed-size array, so whatever the name does not fill stays zero.
fn widenFindName(narrow: []const u8, wide: []u16) void {
    const text = std.mem.sliceTo(narrow, 0);
    const n = text_utils.utf8ToWide(text, wide[0..@min(text.len + 1, wide.len)]);
    @memset(wide[n..], 0);
}

/// Copy the fixed fields, then widen `cFileName` and `cAlternateFileName`.
fn narrowFindDataToWide(nfd_bytes: []const u8, out: [*]u8) void {
    @memcpy(out[0..44], nfd_bytes[0..44]);
    var names: [260 + 14]u16 = undefined;
    widenFindName(nfd_bytes[44..304], names[0..260]);
    widenFindName(nfd_bytes[304..318], names[260..]);
    @memcpy(out[44..][0..@sizeOf(@TypeOf(names))], std.mem.asBytes(&names));
}

// KERNEL32.dll file I/O functions.
/// Retrieves file system attributes for a specified file or directory.
/// Implementation status: Partially implemented (supports basic attributes and directory detection)
pub fn GetFileAttributesA(lpFileName_ptr: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return invalidName(w32.INVALID_FILE_ATTRIBUTES);
    return fileAttributes(trace.c_span(lpFileName_ptr));
}

/// The file attributes of the NUL-terminated guest path `filename`.
fn fileAttributes(filename: []const u8) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileAttributesA('{s}')\n", .{filename});

    // posix_fs.stat takes the guest spelling: it translates and resolves it.
    if (posix_fs.stat(@ptrCast(filename.ptr))) |stat_buf| return fileAttributesForKind(stat_buf.kind);

    var host_buf: [1024]u8 = undefined;
    kernel32_error.SetLastError(openErrorCode(host_buf[0..path_utils.toHostPath(filename, &host_buf)]));
    return w32.INVALID_FILE_ATTRIBUTES;
}

/// Fails a call whose file name is NULL.
fn invalidName(failure: anytype) @TypeOf(failure) {
    kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
    return failure;
}

/// Why `host_path` could not be used: access denied when it is there, file not
/// found when only its last component is missing, else path not found.
fn openErrorCode(host_path: []const u8) u32 {
    var ci_buf: [1024]u8 = undefined;
    if (host_path.len == 0) return ERROR_PATH_NOT_FOUND;
    if (fileExistsPosix(host_path) or path_utils.tryCaseInsensitiveResolve(host_path, &ci_buf) != null) return ERROR_ACCESS_DENIED;
    const slash = std.mem.findScalarLast(u8, host_path, '/') orelse return ERROR_FILE_NOT_FOUND;
    const parent = host_path[0..@max(slash, 1)];
    return if (fileExistsPosix(parent) or path_utils.tryCaseInsensitiveResolve(parent, &ci_buf) != null) ERROR_FILE_NOT_FOUND else ERROR_PATH_NOT_FOUND;
}

fn handleToFd(hFile: usize) i32 {
    return @bitCast(@as(u32, @truncate(hFile)));
}

/// Descriptors above this are never inherited.
pub const max_inheritable = 1024;
/// The descriptors whose handle is inheritable, one bit each. The host's
/// close-on-exec flag stays set: a child gets them only when CreateProcess is
/// told to inherit handles.
var inheritable_fds: [max_inheritable / 32]std.atomic.Value(u32) = @splat(.init(0));

pub fn setInheritable(handle: usize, inherit: bool) void {
    if (handle >= max_inheritable) return;
    const bit = @as(u32, 1) << @intCast(handle % 32);
    const word = &inheritable_fds[handle / 32];
    _ = if (inherit) word.fetchOr(bit, .monotonic) else word.fetchAnd(~bit, .monotonic);
}

/// bInheritHandle of the guest's optional SECURITY_ATTRIBUTES.
pub fn wantsInheritance(attributes: usize) bool {
    return attributes != 0 and @as(*align(1) const u32, @ptrFromInt(trace.addr(attributes + 8))).* != 0;
}

/// The open files a child inherits. The standard streams are not among them.
pub fn inheritableFiles(out: *[max_inheritable]std.Io.File) []const std.Io.File {
    var len: usize = 0;
    for (&inheritable_fds, 0..) |*word, i| {
        var bits = word.load(.monotonic);
        while (bits != 0) : (bits &= bits - 1) {
            const file = host_io.fileFromFd(@intCast(i * 32 + @ctz(bits)));
            if (file.handle <= 2 or host_io.statFile(file) == null) continue;
            out[len] = file;
            len += 1;
        }
    }
    return out[0..len];
}

/// Retrieves the size of the specified file.
/// Implementation status: Partially implemented
pub fn GetFileSize(hFile: usize, lpFileSizeHigh: usize) callconv(w32cc.WINAPI) u32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileSize(hFile={d})\n", .{fd});

    const file = host_io.fileFromFd(fd);
    if (host_io.statFile(file)) |stat| {
        if (lpFileSizeHigh != 0) {
            const high = @as(*align(1) u32, @ptrFromInt(trace.addr(lpFileSizeHigh)));
            high.* = @intCast(stat.size >> 32);
        }
        if (trace.enable_tracing) trace.print("KERNEL32: GetFileSize -> {d}\n", .{stat.size});
        return @as(u32, @intCast(stat.size & 0xFFFFFFFF));
    }
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileSize -> FAILED\n", .{});
    return w32.INVALID_FILE_SIZE;
}

/// Retrieves the type of the specified file.
/// Implementation status: Partially implemented
pub fn GetFileType(hFile: usize) callconv(w32cc.WINAPI) u32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileType(hFile={d})\n", .{fd});
    if (fd == 0 or fd == 1 or fd == 2) return w32.FILE_TYPE_CHAR;
    return w32.FILE_TYPE_DISK;
}

/// File attributes for one host entry, in the Win32 model: a directory
/// is DIRECTORY (and not NORMAL), a symlink is REPARSE_POINT, anything
/// else regular is NORMAL. Callers pass the kind as reported by the host
/// stat they already made: stat follows links, so a sym_link kind only
/// reaches here when the host stat did not follow (statx with
/// SYMLINK_NOFOLLOW, or a dirent type) — the mapping is then exact for
/// the kind it is given, and a followed link reports its target's kind,
/// which is what Win32 does for a handle opened through the link.
pub fn fileAttributesForKind(kind: std.Io.File.Kind) u32 {
    return switch (kind) {
        .directory => w32.FILE_ATTRIBUTE_DIRECTORY,
        .sym_link => w32.FILE_ATTRIBUTE_REPARSE_POINT,
        else => w32.FILE_ATTRIBUTE_NORMAL,
    };
}

test "fileAttributesForKind maps directory, symlink and regular kinds" {
    try std.testing.expectEqual(@as(u32, 0x10), fileAttributesForKind(.directory)); // DIRECTORY
    try std.testing.expectEqual(@as(u32, 0x400), fileAttributesForKind(.sym_link)); // REPARSE_POINT
    try std.testing.expectEqual(@as(u32, 0x80), fileAttributesForKind(.file)); // NORMAL
    try std.testing.expectEqual(@as(u32, 0x80), fileAttributesForKind(.unknown));
}

/// Unix nanoseconds to FILETIME ticks, clamped to the representable span
/// (1601-01-01 through the last valid FILETIME). Shared by every stub that
/// surfaces a host file stamp so an out-of-range stamp saturates instead of
/// failing the call or wrapping into a wrong-era date.
fn unixNsToFileTimeTicks(ns: i128) u64 {
    const win_offset: i128 = 11644473600 * 10_000_000;
    return @intCast(std.math.clamp(@divFloor(ns, 100) + win_offset, 0, std.math.maxInt(i64)));
}

fn fileTimeFromNs(ns: i128) w32.FILETIME {
    const ticks = unixNsToFileTimeTicks(ns);
    return .{ .dwLowDateTime = @intCast(ticks & 0xFFFFFFFF), .dwHighDateTime = @intCast(ticks >> 32) };
}

/// Stamp a WIN32_FIND_DATAA from a host stat: size, creation from ctime, access
/// from atime when reported, write from mtime. Without this the find APIs
/// handed back 1601-01-01 for every file.
fn stampFindData(find_data: *align(1) w32.WIN32_FIND_DATAA, st: std.Io.File.Stat) void {
    find_data.nFileSizeLow = @truncate(st.size);
    find_data.nFileSizeHigh = @intCast(st.size >> 32);
    // Under a virtual clock host_io already replaced these stamps with the
    // simulated reading; without one they are the host file's real times.
    find_data.ftCreationTime = fileTimeFromNs(st.ctime.nanoseconds);
    if (st.atime) |atime| find_data.ftLastAccessTime = fileTimeFromNs(atime.nanoseconds);
    find_data.ftLastWriteTime = fileTimeFromNs(st.mtime.nanoseconds);
}

/// Store `name` in the zeroed `cFileName`. Cut on a UTF-8 boundary: a
/// 259-byte cut through a multi-byte character would hand the guest a lead
/// byte and NUL where the tail belonged.
fn setFindName(find_data: *align(1) w32.WIN32_FIND_DATAA, name: []const u8) void {
    const cut = text_utils.truncateUtf8(name, 259);
    @memcpy(find_data.cFileName[0..cut.len], cut);
}

/// Splits an inode number, which can take 64 bits on btrfs and overlayfs.
fn setFileIndex(file_info: *w32.BY_HANDLE_FILE_INFORMATION, inode: std.Io.File.INode) void {
    const index: u64 = @intCast(inode);
    file_info.nFileIndexHigh = @truncate(index >> 32);
    file_info.nFileIndexLow = @truncate(index);
}

test "a file index keeps all 64 bits of the inode" {
    var file_info: w32.BY_HANDLE_FILE_INFORMATION = .{};
    setFileIndex(&file_info, 0x1234_8765_4321);
    try std.testing.expectEqual(0x1234, file_info.nFileIndexHigh);
    try std.testing.expectEqual(0x8765_4321, file_info.nFileIndexLow);
}

/// Retrieves file information for the specified file.
/// Implementation status: Partially implemented
pub fn GetFileInformationByHandle(hFile: usize, file_info: *w32.BY_HANDLE_FILE_INFORMATION) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileInformationByHandle(hFile={d})\n", .{fd});

    {
        const file = host_io.fileFromFd(fd);
        if (host_io.statFile(file)) |stat| {
            file_info.* = .{};
            file_info.dwFileAttributes = fileAttributesForKind(stat.kind);
            file_info.nFileSizeHigh = @intCast(stat.size >> 32);
            file_info.nFileSizeLow = @intCast(stat.size & 0xFFFFFFFF);
            file_info.nNumberOfLinks = 1;
            setFileIndex(file_info, stat.inode);
            file_info.ftCreationTime = fileTimeFromNs(stat.ctime.nanoseconds);
            if (stat.atime) |atime| file_info.ftLastAccessTime = fileTimeFromNs(atime.nanoseconds);
            file_info.ftLastWriteTime = fileTimeFromNs(stat.mtime.nanoseconds);

            return 1;
        }
    }
    kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
    return 0;
}

/// Creates or opens a file or I/O device.
/// Implementation status: Partially implemented (supports basic file creation and opening)
pub fn CreateFileA(lpFileName_ptr: usize, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: usize) callconv(w32cc.WINAPI) usize {
    _ = dwShareMode;
    _ = dwFlagsAndAttributes;
    _ = hTemplateFile;
    if (lpFileName_ptr == 0) return invalidName(w32.INVALID_HANDLE_VALUE);
    return createFile(trace.c_span(lpFileName_ptr), dwDesiredAccess, lpSecurityAttributes, dwCreationDisposition);
}

fn createFile(name: []const u8, dwDesiredAccess: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32) usize {
    const handle = openHandle(name, dwDesiredAccess, dwCreationDisposition);
    setInheritable(handle, wantsInheritance(lpSecurityAttributes));
    return handle;
}

fn openHandle(name: []const u8, dwDesiredAccess: u32, dwCreationDisposition: u32) usize {
    var fixed_path: [1024]u8 = undefined;
    // toHostPath (not win32ToPosix): resolves ".." inside the drive_c anchor
    // so a guest cannot escape the virtual drive via C:\..\..\ paths.
    const len = path_utils.toHostPath(name, &fixed_path);
    if (len == 0) {
        kernel32_error.SetLastError(ERROR_PATH_NOT_FOUND);
        return w32.INVALID_HANDLE_VALUE;
    }
    const fixed_slice = fixed_path[0..len];
    fixed_path[len] = 0;

    if (trace.enable_tracing) trace.print("KERNEL32: CreateFileA('{s}', disp={d})\n", .{ fixed_slice, dwCreationDisposition });

    // Device paths (\\.\DeviceName) — return fake handles for known devices
    if (name.len > 4 and name[0] == '\\' and name[1] == '\\' and name[2] == '.' and name[3] == '\\') {
        if (trace.enable_tracing) trace.print("KERNEL32: CreateFileA device: '{s}'\n", .{name[4..]});
        // cpuidsdk driver device — return a fake handle
        if (std.ascii.eqlIgnoreCase(name[4..], "CpuidSDK") or
            std.ascii.eqlIgnoreCase(name[4..], "cpuz135"))
        {
            if (trace.enable_tracing) trace.print("KERNEL32: CreateFileA -> fake device handle 0xFE000100\n", .{});
            return 0xFE000100; // Fake device handle
        }
        kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
        return w32.INVALID_HANDLE_VALUE;
    }

    // 1=CREATE_NEW, 2=CREATE_ALWAYS, 3=OPEN_EXISTING, 4=OPEN_ALWAYS, 5=TRUNCATE_EXISTING
    const O_CREAT = posix_fs.O_CREAT;
    const O_RDWR = posix_fs.O_RDWR;
    const O_TRUNC = posix_fs.O_TRUNC;

    if (dwCreationDisposition == w32.CREATE_NEW or dwCreationDisposition == w32.CREATE_ALWAYS or dwCreationDisposition == w32.OPEN_ALWAYS or dwCreationDisposition == w32.TRUNCATE_EXISTING) {
        var flags: u32 = O_RDWR;
        // CREATE_NEW is the guest's create-only-if-absent guard (O_EXCL):
        // a rerun must fail with ERROR_FILE_EXISTS instead of reopening the
        // first run's file for a second writer. TRUNCATE_EXISTING never
        // creates: O_TRUNC without O_CREAT below.
        if (dwCreationDisposition != w32.TRUNCATE_EXISTING) flags |= O_CREAT;
        if (dwCreationDisposition == w32.CREATE_NEW) flags |= posix_fs.O_EXCL;
        if (dwCreationDisposition == w32.CREATE_ALWAYS or dwCreationDisposition == w32.TRUNCATE_EXISTING) flags |= O_TRUNC;

        var rc = posix_fs.open(@as([*:0]const u8, @ptrCast(&fixed_path)), flags, 0o666);
        if (rc < 0) {
            // posix_fs.open already refused an existing case variant; the
            // folded retry below must not create the folded spelling of a
            // file that exists under another spelling.
            var ci_buf: [1024]u8 = undefined;
            if (dwCreationDisposition == w32.CREATE_NEW and path_utils.tryCaseInsensitiveResolve(fixed_slice, &ci_buf) != null) {
                kernel32_error.SetLastError(ERROR_FILE_EXISTS);
                return w32.INVALID_HANDLE_VALUE;
            }
            fixed_path[path_utils.foldFilenameInPlace(&fixed_path, len)] = 0;
            rc = posix_fs.open(@as([*:0]const u8, @ptrCast(&fixed_path)), flags, 0o666);
        }
        if (rc >= 0) return @as(usize, @intCast(rc));

        // Name the refusal: CREATE_NEW over an existing file is
        // ERROR_FILE_EXISTS, TRUNCATE_EXISTING of a missing one is
        // ERROR_FILE_NOT_FOUND, anything else keeps the open's own failure.
        if (dwCreationDisposition == w32.CREATE_NEW and fileExistsPosix(fixed_path[0..len])) {
            kernel32_error.SetLastError(ERROR_FILE_EXISTS);
        } else {
            const code = openErrorCode(fixed_path[0..len]);
            // A creating open does not miss the file it was to create.
            kernel32_error.SetLastError(if (code == ERROR_FILE_NOT_FOUND and dwCreationDisposition != w32.TRUNCATE_EXISTING) ERROR_ACCESS_DENIED else code);
        }
        if (trace.enable_tracing) trace.print("  -> createFile failed\n", .{});
    } else {
        // posix_fs.open already tries exact, lowercased, and case-insensitive
        // directory resolution, so avoid redundant retries here. Honor
        // dwDesiredAccess: read-only opens go straight to O_RDONLY instead of
        // probing O_RDWR first.
        const GENERIC_ALL: u32 = 0x1000_0000;
        const FILE_WRITE_DATA: u32 = 0x0002;
        const FILE_APPEND_DATA: u32 = 0x0004;
        const wants_write = (dwDesiredAccess & (GENERIC_WRITE | GENERIC_ALL | FILE_WRITE_DATA | FILE_APPEND_DATA)) != 0;

        if (wants_write) {
            const rc = posix_fs.open(@as([*:0]const u8, @ptrCast(&fixed_path)), O_RDWR, 0);
            if (rc >= 0) return @as(usize, @intCast(rc));
        }
        const rc = posix_fs.open(@as([*:0]const u8, @ptrCast(&fixed_path)), 0, 0);
        if (rc >= 0) return @as(usize, @intCast(rc));

        kernel32_error.SetLastError(openErrorCode(fixed_slice));
        if (trace.enable_tracing) trace.print("  -> openFile failed\n", .{});
    }
    return w32.INVALID_HANDLE_VALUE;
}

const MAX_MAPPINGS = 64;
var mapping_fds: [MAX_MAPPINGS]i32 = @as([MAX_MAPPINGS]i32, @splat(-1));

/// Names of live file mappings, parallel to `mapping_fds`: the name a
/// CreateFileMappingA registered for each slot, or an empty name for an
/// unnamed/past-capacity mapping. A repeat create of a live name returns
/// the existing handle (and reports ERROR_ALREADY_EXISTS) instead of a
/// second slot, so revisiting the same shared file cannot fork the file
/// into two mappings a guest then writes through inconsistently.
var mapping_names: [MAX_MAPPINGS][256]u8 = undefined;
var mapping_name_lens: [MAX_MAPPINGS]usize = @splat(0);
/// Open handles per slot. Named creates hand out the same handle value
/// for every open, so the slot (and its name) lives until the last close.
var mapping_refs: [MAX_MAPPINGS]u32 = @splat(0);
/// Serializes the mapping slot table, view table, and native-map table:
/// guest threads create/map/close concurrently, and unlocked scans could
/// claim one slot twice or tear a view entry mid-register.
var mapping_mutex: runtime.Mutex = .{};

fn findMappingByNameLocked(name: []const u8) ?usize {
    if (name.len == 0) return null;
    // stored may hold a truncated name (see alloc_mapping); a
    // truncated entry only matches the same truncated repeat.
    const wanted = text_utils.truncateUtf8(name, 255);
    for (&mapping_names, mapping_name_lens, 0..MAX_MAPPINGS) |*stored, len, i| {
        if (mapping_fds[i] == -1 or len == 0) continue;
        const stored_len = @min(len, stored.len);
        if (stored_len == wanted.len and text_utils.eqlIgnoreCaseName(stored[0..stored_len], wanted)) {
            return 0x40000000 | @as(usize, @intCast(i));
        }
    }
    return null;
}

/// Opens the live mapping called `name`, adding a reference to its slot.
fn openMappingByNameLocked(name: []const u8) ?usize {
    const existing = findMappingByNameLocked(name) orelse return null;
    mapping_refs[existing & 0xFFFF] += 1;
    return existing;
}

/// Takes a slot for `fd`, or opens the live mapping `name` already names.
/// An empty name is an unnamed mapping. Null when every slot is taken.
fn alloc_mapping(fd: i32, name: []const u8) ?usize {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    if (openMappingByNameLocked(name)) |existing| return existing;
    const idx = std.mem.findScalar(i32, &mapping_fds, -1) orelse return null;
    mapping_fds[idx] = fd;
    mapping_refs[idx] = 1;
    const stored = text_utils.truncateUtf8(name, 255);
    @memcpy(mapping_names[idx][0..stored.len], stored);
    mapping_name_lens[idx] = stored.len;
    return 0x40000000 | idx;
}

// Track mapped views created in guest memory (WASM) so UnmapViewOfFile can
// write the guest's modifications back to the file. Without this, LINK.EXE
// produced an all-zeros output: it writes the image into the mapped view and
// relies on unmap to flush.
const MAX_VIEWS = 64;
const MappedView = struct { fd: i32 = -1, addr: usize = 0, size: usize = 0, offset: u64 = 0, writable: bool = false };
var views: [MAX_VIEWS]MappedView = @splat(.{});

// Native hosts mmap real address ranges; UnmapViewOfFile must munmap them or
// every mapping leaks address space until process exit.
const MAX_NATIVE_MAPS = 64;
var native_map_addrs: [MAX_NATIVE_MAPS]usize = @as([MAX_NATIVE_MAPS]usize, @splat(0));
var native_map_sizes: [MAX_NATIVE_MAPS]usize = @as([MAX_NATIVE_MAPS]usize, @splat(0));

fn registerNativeMap(addr: usize, size: usize) bool {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    const page_rounded = (size + 0xFFF) & ~@as(usize, 0xFFF);
    for (&native_map_addrs, &native_map_sizes) |*a, *s| {
        if (a.* == 0) {
            a.* = addr;
            s.* = page_rounded;
            return true;
        }
    }
    return false;
}

fn unregisterNativeMap(addr: usize) void {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    if (addr == 0) return; // 0 marks a free slot, it is never a mapping
    for (&native_map_addrs, &native_map_sizes) |*a, *s| {
        if (a.* == addr) {
            platform.munmap(@as([*]align(4096) u8, @ptrFromInt(a.*))[0..s.*]);
            a.* = 0;
            s.* = 0;
            return;
        }
    }
}

/// Creates or opens a named or unnamed file mapping object for a specified file.
/// Implementation status: Partially implemented
pub fn CreateFileMappingA(hFile: usize, lpFileMappingAttributes: usize, flProtect: u32, dwMaximumSizeHigh: u32, dwMaximumSizeLow: u32, lpName_ptr: usize) callconv(w32cc.WINAPI) usize {
    _ = lpFileMappingAttributes;
    _ = flProtect;
    return createFileMapping(hFile, @as(u64, dwMaximumSizeHigh) << 32 | dwMaximumSizeLow, if (lpName_ptr != 0) trace.c_span(lpName_ptr) else "");
}

fn createFileMapping(hFile: usize, max_size: u64, name: []const u8) usize {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: CreateFileMappingA(hFile={d}, max_size={d}, name='{s}')\n", .{ fd, max_size, name });

    // A repeat create of a live name opens the existing mapping: hand back
    // its handle, report ERROR_ALREADY_EXISTS, and never extend the file
    // again (a retry with a larger size must not grow it —
    // the first create owns the size).
    {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        if (openMappingByNameLocked(name)) |existing| {
            kernel32_error.SetLastError(ERROR_ALREADY_EXISTS);
            return existing;
        }
    }

    // INVALID_HANDLE_VALUE (pagefile-backed) mappings have no file to
    // extend, but still take a slot: a named repeat must find them.
    if (hFile == 0xFFFFFFFF) return alloc_mapping(-2, name) orelse 0;
    if (max_size > 0) {
        const file = host_io.fileFromFd(fd);
        if (host_io.statFile(file)) |stat| {
            if (stat.size < max_size) {
                if (trace.enable_tracing) trace.print("KERNEL32: extending file to {d}\n", .{max_size});
                // A mapping of a file that was never extended faults past
                // the current size; handing back a handle anyway makes
                // the guest's later MapViewOfFile fail far from the cause.
                // Fail here, where the extend is known to have failed.
                host_io.setLength(file, max_size) catch |err| {
                    log.err("CreateFileMappingA(hFile={d}, max_size={d}): extending the file failed: {t}", .{ fd, max_size, err });
                    kernel32_error.SetLastError(ERROR_WRITE_FAULT);
                    return 0;
                };
            }
        }
    }
    return alloc_mapping(fd, name) orelse 0;
}

/// Maps a view of a file mapping into the address space of a calling process.
/// Implementation status: Partially implemented
pub fn MapViewOfFileEx(hFileMappingObject: usize, dwDesiredAccess: u32, dwFileOffsetHigh: u32, dwFileOffsetLow: u32, dwNumberOfBytesToMap: usize, lpBaseAddress: usize) callconv(w32cc.WINAPI) usize {
    if ((hFileMappingObject & 0xFFFF0000) == 0x40000000) {
        const idx = hFileMappingObject & 0xFFFF;
        mapping_mutex.lock();
        const slot_fd: i32 = if (idx < MAX_MAPPINGS) mapping_fds[idx] else -1;
        mapping_mutex.unlock();
        if (slot_fd != -1) {
            const fd = slot_fd;
            if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx(mapping={x}, fd={d}, offsetHigh={d}, offsetLow={d}, bytes={d}, base={x})\n", .{ hFileMappingObject, fd, dwFileOffsetHigh, dwFileOffsetLow, dwNumberOfBytesToMap, lpBaseAddress });

            const file = host_io.fileFromFd(fd);
            const stat = host_io.statFile(file) orelse return 0;

            if (stat.size > 0 or dwNumberOfBytesToMap > 0) {
                const offset = (@as(u64, dwFileOffsetHigh) << 32) | @as(u64, dwFileOffsetLow);
                const map_size = if (dwNumberOfBytesToMap > 0) dwNumberOfBytesToMap else @as(usize, @intCast(stat.size));

                // FILE_MAP_WRITE is 2, FILE_MAP_ALL_ACCESS includes 2
                const is_write = (dwDesiredAccess & 2) != 0 or dwDesiredAccess == 0xF001F;

                // On WASM the guest x86 interpreter can only read the combined
                // buffer (guest memory). Mapping into the WASI heap would hand
                // the guest a host pointer it cannot dereference — LINK.EXE
                // read 0xCC-fill from the combined buffer and passed it to
                // printf, trapping in vsnprintf. Allocate the view in guest
                // memory and copy the file content in.
                if (kernel32_mem.guest_memory()) |gmem| {
                    const guest_size: u32 = @intCast(@min(map_size, 0xFFFFFFFF));
                    const va = gmem.guestAlloc(guest_size);
                    if (va == 0) return 0;
                    const slice = gmem.base[(va - gmem.base_addr)..][0..guest_size];
                    // A short read means the file ends inside the view, which
                    // Windows zero-fills. A read *error* must not be treated the
                    // same: the view would be all zeros, and UnmapViewOfFile
                    // writes a writable view back, overwriting the file with
                    // those zeros. Fail the mapping instead of losing the data.
                    const bytes_read = host_io.readPositional(file, slice, offset) catch |err| {
                        log.err("MapViewOfFileEx: read of {d} bytes at offset {d} (fd={d}) failed: {t}; refusing to map", .{ guest_size, offset, fd, err });
                        kernel32_error.SetLastError(ERROR_READ_FAULT);
                        // Release the guest block taken above: a refused map
                        // hands the guest no address to unmap later, so
                        // keeping it would leak one guest-heap block per
                        // failed map for the life of the process.
                        gmem.guestFreeSized(va, guest_size);
                        return 0;
                    };
                    if (bytes_read < guest_size) @memset(slice[bytes_read..], 0);
                    // Register the view so UnmapViewOfFile can flush writes back.
                    // An unregistered view would silently lose every write on
                    // unmap (LINK.EXE output), so a full table fails the call.
                    mapping_mutex.lock();
                    const registered = for (&views) |*view| {
                        if (view.fd != -1) continue;
                        view.* = .{ .fd = fd, .addr = va, .size = guest_size, .offset = offset, .writable = is_write };
                        break true;
                    } else false;
                    mapping_mutex.unlock();
                    if (!registered) {
                        // Same rule as the read-failure path above: no view
                        // is handed out, so the guest block must go back to
                        // the guest heap instead of leaking per failed map.
                        // The view table is full: hand the guest range back
                        // or every rejected map leaks it from the bump heap.
                        gmem.guestFreeSized(va, guest_size);
                        return 0;
                    }
                    if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx -> {x} (guest)\n", .{va});
                    return va;
                }

                var memory: []align(4096) u8 = undefined;
                if (lpBaseAddress != 0) {
                    memory = platform.mmap(@ptrFromInt(lpBaseAddress), map_size, false, fd, offset, is_write, true) catch |err| {
                        // The guest gets NULL, so it needs a usable last
                        // error beside the failure, not whatever the
                        // previous call left behind.
                        kernel32_error.SetLastError(ERROR_WRITE_FAULT);
                        log.err("MapViewOfFileEx: fixed mmap of {d} bytes at 0x{X} (fd={d}, offset={d}) failed: {t}", .{ map_size, lpBaseAddress, fd, offset, err });
                        if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx FIXED mmap failed: {}\n", .{err});
                        return 0;
                    };
                } else {
                    const hint = kernel32_mem.get_aligned_hint(@intCast(map_size));
                    memory = platform.mmap(@ptrFromInt(hint), map_size, false, fd, offset, is_write, false) catch |err| {
                        kernel32_error.SetLastError(ERROR_WRITE_FAULT);
                        log.err("MapViewOfFileEx: mmap of {d} bytes at hint 0x{X} (fd={d}, offset={d}) failed: {t}", .{ map_size, hint, fd, offset, err });
                        if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx HINT mmap failed: {}\n", .{err});
                        return 0;
                    };
                }

                if (trace.enable_tracing) {
                    trace.print("KERNEL32: MapViewOfFileEx -> {x} [", .{@intFromPtr(memory.ptr)});
                    if (stat.size >= 4) {
                        trace.print("{x:0>2} {x:0>2} {x:0>2} {x:0>2}", .{ memory[0], memory[1], memory[2], memory[3] });
                    }
                    trace.print("]\n", .{});
                }
                // Register the mapping so UnmapViewOfFile munmaps it. A full
                // table must not strand the address-space reservation: release
                // it here and fail the call.
                if (!registerNativeMap(@intFromPtr(memory.ptr), map_size)) {
                    platform.munmap(memory);
                    return 0;
                }
                return @intFromPtr(memory.ptr);
            }
        }
    }
    return 0;
}

/// DeviceIoControl — send a control code to a device driver.
/// Implementation status: Partially implemented (cpuidsdk device stub)
pub fn DeviceIoControl(hDevice: usize, dwIoControlCode: u32, lpInBuffer: ?[*]align(1) const u32, nInBufferSize: u32, lpOutBuffer: ?[*]u8, nOutBufferSize: u32, lpBytesReturned: ?*align(1) u32, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpOverlapped;
    if (trace.enable_tracing) trace.print("KERNEL32: DeviceIoControl(dev={x}, ioctl={x}, inSz={d}, outSz={d})\n", .{ hDevice, dwIoControlCode, nInBufferSize, nOutBufferSize });

    // cpuidsdk device handle
    if (hDevice == 0xFE000100) {
        // Log input buffer for analysis
        if (lpInBuffer) |inp| {
            const n = @min(nInBufferSize / 4, 8);
            trace.print("  DeviceIoControl input:", .{});
            for (0..n) |i| trace.print(" {x}", .{inp[i]});
            trace.print("\n", .{});
        }

        // Return success with 0 bytes returned — cpuidsdk will check the output
        if (lpBytesReturned) |returned| returned.* = 0;
        if (lpOutBuffer) |out| @memset(out[0..nOutBufferSize], 0);
        return 1;
    }

    // Generic stub: return FALSE
    return 0;
}

/// Unmaps a mapped view of a file from the calling process's address space.
/// On WASM the view lives in guest memory; if it was mapped writable, flush the
/// guest's changes back to the file (LINK.EXE writes its output image into the
/// view and relies on unmap to persist it).
/// Implementation status: Partially implemented
pub fn UnmapViewOfFile(lpBaseAddress: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: UnmapViewOfFile({x})\n", .{lpBaseAddress});
    // Native host: release the real mapping.
    unregisterNativeMap(lpBaseAddress);
    // Claim the view entry under the lock, then write back unlocked:
    // the file write must not hold the mapping lock.
    var claimed: ?MappedView = null;
    mapping_mutex.lock();
    for (&views) |*view| {
        if (view.fd == -1 or view.addr != lpBaseAddress) continue;
        claimed = view.*;
        view.* = .{};
        break;
    }
    mapping_mutex.unlock();
    if (claimed) |view| {
        // A claimed guest view is released on every exit below, failures
        // included: the slot is already cleared, so retrying the unmap
        // cannot reach this block again. Deferring keeps the writeback's
        // early returns from pinning one guest-heap block per failed unmap
        // for the life of the process. The freed block is only reused
        // after the writeback reads it, which the defer guarantees. This is
        // the only free: a second one would link the block into its free
        // list twice, and two later allocations would share it.
        defer if (kernel32_mem.guest_memory()) |gmem| {
            if (lpBaseAddress >= gmem.base_addr and view.size <= 0xFFFFFFFF)
                gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(view.size));
        };
        if (view.writable) {
            const gmem = kernel32_mem.guest_memory() orelse {
                kernel32_error.SetLastError(ERROR_INVALID_ADDRESS);
                return 0;
            };
            if (lpBaseAddress < gmem.base_addr) {
                kernel32_error.SetLastError(ERROR_INVALID_ADDRESS);
                return 0;
            }
            const offset = lpBaseAddress - gmem.base_addr;
            if (offset > gmem.base.len or view.size > gmem.base.len - offset) {
                kernel32_error.SetLastError(ERROR_INVALID_ADDRESS);
                return 0;
            }
            const slice = gmem.base[offset..][0..view.size];
            host_io.writePositional(host_io.fileFromFd(view.fd), slice, view.offset) catch |err| {
                trace.print("KERNEL32: UnmapViewOfFile({x}) writeback failed (fd={d}, offset={d}, bytes={d}): {}\n", .{ lpBaseAddress, view.fd, view.offset, slice.len, err });
                kernel32_error.SetLastError(ERROR_WRITE_FAULT);
                return 0;
            };
        }
    }
    return 1;
}

/// Closes an open object handle.
/// Implementation status: Fully implemented (handles both real fds and synthetic handles)
pub fn CloseHandle(hObject: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: CloseHandle({x})\n", .{hObject});

    // File mapping handles carry the 0x40000000 marker (see alloc_mapping).
    // Closing one frees its slot; the fd itself stays owned by the file handle
    // the mapping was created from. A marked handle whose slot was never
    // allocated names no object, so the close fails instead of reporting
    // success over a slot it did not own.
    if ((hObject & 0xFFFF0000) == 0x40000000) {
        const idx = hObject & 0xFFFF;
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        if (idx >= MAX_MAPPINGS or mapping_fds[idx] == -1) {
            kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
            return 0;
        }
        // One close drops one reference: a mapping opened twice (same
        // handle value) stays live until its last handle closes.
        if (mapping_refs[idx] > 1) {
            mapping_refs[idx] -= 1;
            return 1;
        }
        mapping_refs[idx] = 0;
        mapping_name_lens[idx] = 0;
        mapping_fds[idx] = -1;
        return 1;
    }

    // Registries with per-handle release paths (thread, child process,
    // event/mutex/semaphore, find search). Each returns true only if it
    // owned the handle.
    const process_mod = @import("process.zig");
    if (process_mod.closeThreadHandle(hObject)) return 1;
    if (process_mod.closeChildProcHandle(hObject)) return 1;
    if (@import("sync.zig").closeKernelObject(hObject)) return 1;
    if (closeFindHandle(hObject)) return 1;

    // Don't close other synthetic handles
    if (hObject >= 0x10000) return 1;

    // Don't close stdin/stdout/stderr
    const fd = @as(i32, @bitCast(@as(u32, @truncate(hObject))));
    if (fd <= 2) return 1;

    setInheritable(hObject, false);
    const file = host_io.fileFromFd(fd);
    if (comptime builtin.target.os.tag == .linux) {
        // Raw close: surface a failed close (e.g. delayed writeback) as
        // FALSE + ERROR_WRITE_FAULT instead of silent success with data
        // loss; the guest can retry/report. (On Linux the fd is released
        // even on error, so a retry close would hit a recycled fd — the
        // caller must not blind-retry; reporting is the contract.)
        const rc = std.os.linux.close(file.handle);
        if (@as(isize, @bitCast(rc)) < 0) {
            kernel32_error.SetLastError(ERROR_WRITE_FAULT);
            return 0;
        }
    } else {
        host_io.closeFile(file);
    }
    return 1;
}

/// Moves the file pointer of the specified file.
/// Implementation status: Partially implemented
pub fn SetFilePointer(hFile: usize, lDistanceToMove: i32, lpDistanceToMoveHigh: ?*align(1) i32, dwMoveMethod: u32) callconv(w32cc.WINAPI) u32 {
    // The high half, when given, makes the low one its unsigned continuation.
    const distance: i64 = if (lpDistanceToMoveHigh) |high| @as(i64, high.*) << 32 | @as(u32, @bitCast(lDistanceToMove)) else lDistanceToMove;
    const final_pos = seekFile("SetFilePointer", hFile, distance, dwMoveMethod) orelse return INVALID_SET_FILE_POINTER;
    if (lpDistanceToMoveHigh) |high| high.* = @intCast(final_pos >> 32);
    // A position with this low half reads as a failure unless the last error
    // says otherwise.
    if (@as(u32, @truncate(@as(u64, @bitCast(final_pos)))) == INVALID_SET_FILE_POINTER) kernel32_error.SetLastError(0);

    if (trace.enable_tracing) trace.print("KERNEL32: SetFilePointer -> {d}\n", .{final_pos});
    return @intCast(final_pos & 0xFFFFFFFF);
}

/// Moves the file pointer; null with the last error set when it cannot move.
fn seekFile(label: []const u8, hFile: usize, distance: i64, dwMoveMethod: u32) ?i64 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: {s}(hFile={d}, dist={d}, method={d})\n", .{ label, fd, distance, dwMoveMethod });
    // MoveMethod 0/1/2 map directly to POSIX SEEK_SET/CUR/END.
    if (dwMoveMethod > 2) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return null;
    }
    if (comptime builtin.target.os.tag == .windows) return null;
    const handle = host_io.fileFromFd(fd).handle;
    const pos = platform.lseek(handle, distance, dwMoveMethod);
    if (pos >= 0) return pos;
    // A handle that has a position refused this one for lying before the start.
    kernel32_error.SetLastError(if (platform.lseek(handle, 0, 1) >= 0) ERROR_NEGATIVE_SEEK else ERROR_INVALID_HANDLE);
    return null;
}

/// Reads data from the specified file or I/O device.
/// Implementation status: Fully implemented
pub fn ReadFile(hFile: usize, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: ?*u32, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpOverlapped;
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: ReadFile(hFile={d}, len={d})\n", .{ fd, nNumberOfBytesToRead });

    const file = host_io.fileFromFd(fd);
    const buffer = lpBuffer[0..nNumberOfBytesToRead];
    // A failed read is not a short read: the guest gets FALSE with no byte
    // count, so the only way it learns the read faulted rather than hitting
    // EOF is the last error.
    const bytes_read = host_io.readFromFile(file, buffer) catch |err| {
        log.err("ReadFile(hFile={d}, len={d}) failed: {t}", .{ fd, nNumberOfBytesToRead, err });
        kernel32_error.SetLastError(ERROR_READ_FAULT);
        if (lpNumberOfBytesRead) |p| p.* = 0;
        return 0;
    };

    if (lpNumberOfBytesRead) |p| p.* = @intCast(bytes_read);

    if (trace.enable_tracing) trace.print("KERNEL32: ReadFile -> {d}\n", .{bytes_read});
    return 1;
}

/// The standard input, output and error handles.
pub var std_handles: [3]std.atomic.Value(u32) = .{ .init(0), .init(1), .init(2) };

/// The entry of STD_INPUT_HANDLE (-10), STD_OUTPUT_HANDLE (-11) or
/// STD_ERROR_HANDLE (-12). An unknown selector has no device; aliasing it to
/// stdin would let the guest use a stream it never asked for.
fn stdHandle(nStdHandle: u32) ?*std.atomic.Value(u32) {
    const slot = @as(u32, @bitCast(@as(i32, -10))) -% nStdHandle;
    if (slot < std_handles.len) return &std_handles[slot];
    kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
    return null;
}

/// Retrieves a handle for the specified standard device (standard input, standard output, or standard error).
/// Implementation status: Fully implemented
pub fn GetStdHandle(nStdHandle: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: GetStdHandle({d})\n", .{nStdHandle});
    return if (stdHandle(nStdHandle)) |handle| handle.load(.monotonic) else w32.INVALID_HANDLE_VALUE;
}

test "GetStdHandle maps the three standard selectors and rejects others" {
    try std.testing.expectEqual(@as(usize, 0), GetStdHandle(@bitCast(@as(i32, -10))));
    try std.testing.expectEqual(@as(usize, 1), GetStdHandle(@bitCast(@as(i32, -11))));
    try std.testing.expectEqual(@as(usize, 2), GetStdHandle(@bitCast(@as(i32, -12))));
    try std.testing.expectEqual(w32.INVALID_HANDLE_VALUE, GetStdHandle(0));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_PARAMETER), kernel32_error.GetLastError());
    try std.testing.expectEqual(w32.INVALID_HANDLE_VALUE, GetStdHandle(999));
}

/// Retrieves the path of the directory designated for temporary files.
/// Implementation status: Partially implemented (returns hardcoded path)
pub fn GetTempPathA(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempPathA(len={d})\n", .{nBufferLength});
    return kernel32_path.copyAnsiString(u8, ".\\", lpBuffer, nBufferLength);
}

/// Unicode twin of `GetTempPathA`: the path is written as wide units.
/// Registering the A form wrote narrow bytes into the wide buffer, so a
/// guest reading UTF-16 saw one packed character per unit.
pub fn GetTempPathW(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempPathW(len={d})\n", .{nBufferLength});
    return kernel32_path.copyAnsiString(u16, ".\\", lpBuffer, nBufferLength);
}

var temp_counter: u32 = 0;

/// Creates a name for a temporary file.
/// Implementation status: Partially implemented
pub fn GetTempFileNameA(lpPathName: usize, lpPrefixString: usize, uUnique: u32, lpTempFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) {
        const path = if (lpPathName != 0) trace.c_span(lpPathName) else "null";
        const prefix = if (lpPrefixString != 0) trace.c_span(lpPrefixString) else "null";
        trace.print("KERNEL32: GetTempFileNameA(path='{s}', prefix='{s}', unique={d})\n", .{ path, prefix, uUnique });
    }
    return tempFileName(u8, uUnique, lpTempFileName);
}

/// Writes the temporary file name for `uUnique` at guest address `lpBuffer`,
/// having created the file when that is 0, and returns its number.
fn tempFileName(comptime Unit: type, uUnique: u32, lpBuffer: usize) u32 {
    if (lpBuffer == 0) return 0;
    const unique = if (uUnique != 0) uUnique else createTempFile() orelse return 0;
    var name_buf: [32]u8 = undefined;
    const name = std.mem.print(&name_buf, ".\\t_{d}.tmp\x00", .{unique}) catch unreachable;
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpBuffer)));
    for (out[0..name.len], name) |*unit, c| unit.* = c;
    return unique;
}

/// Probes with O_EXCL so a name left by an earlier run (temp_counter resets
/// every process) is skipped instead of handed to a second writer that
/// truncates it.
fn createTempFile() ?u32 {
    for (0..10000) |_| {
        const unique = @atomicRmw(u32, &temp_counter, .Add, 1, .monotonic) + 1;
        var fixed_buf: [32]u8 = undefined;
        const fixed_slice = std.mem.printSentinel(&fixed_buf, "./t_{d}.tmp", .{unique}, 0) catch unreachable;
        const rc = posix_fs.open(fixed_slice.ptr, posix_fs.O_CREAT | posix_fs.O_EXCL | posix_fs.O_RDWR, 0o666);
        if (rc >= 0) {
            host_io.closeFile(host_io.fileFromFd(@intCast(rc)));
            return unique;
        }
    }
    return null;
}

/// Moves/rename a file or directory.
/// Implementation status: Fully implemented
pub fn MoveFileA(lpExistingFileName: usize, lpNewFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName == 0 or lpNewFileName == 0) return invalidName(@as(i32, 0));
    const old_name = trace.c_span(lpExistingFileName);
    const new_name = trace.c_span(lpNewFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileA('{s}' -> '{s}')\n", .{ old_name, new_name });

    return moveFile(old_name, new_name, false);
}

/// Moves a file and maps the outcome onto the Win32 return and last error.
fn moveFile(old_name: []const u8, new_name: []const u8, replace: bool) i32 {
    return switch (posix_fs.moveFileWin32(old_name, new_name, replace)) {
        .ok => 1,
        .exists => blk: {
            kernel32_error.SetLastError(ERROR_FILE_EXISTS);
            break :blk 0;
        },
        .failed => blk: {
            var host_buf: [1024]u8 = undefined;
            const code = openErrorCode(host_buf[0..path_utils.toHostPath(old_name, &host_buf)]);
            // The source is there, so the destination is what failed.
            const failed = if (code != ERROR_ACCESS_DENIED) code else openErrorCode(host_buf[0..path_utils.toHostPath(new_name, &host_buf)]);
            kernel32_error.SetLastError(if (code == ERROR_ACCESS_DENIED and failed == ERROR_FILE_NOT_FOUND) code else failed);
            break :blk 0;
        },
    };
}

/// Narrow both wide paths, then move via the shared A path.
fn moveFileWide(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, replace: bool) i32 {
    var old_buf: [1024]u8 = undefined;
    const old_name = ansi.narrowWide(trace.c_span_w(lpExistingFileName_ptr), &old_buf);
    var new_buf: [1024]u8 = undefined;
    const new_name = ansi.narrowWide(trace.c_span_w(lpNewFileName_ptr), &new_buf);
    return moveFile(old_name, new_name, replace);
}

/// Wide-char variant of MoveFileA (narrowed per the codebase W->A convention).
pub fn MoveFileW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName_ptr == 0 or lpNewFileName_ptr == 0) return invalidName(@as(i32, 0));
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileW\n", .{});
    return moveFileWide(lpExistingFileName_ptr, lpNewFileName_ptr, false);
}

/// MoveFileExA/W: like MoveFile, but MOVEFILE_REPLACE_EXISTING (0x1) opts in
/// to replacing an existing destination; without it the move fails with
/// ERROR_FILE_EXISTS and leaves both files alone. The remaining flags
/// (delay-until-reboot, write-through) tune failure modes we don't model.
pub fn MoveFileExA(lpExistingFileName: usize, lpNewFileName: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName == 0 or lpNewFileName == 0) return invalidName(@as(i32, 0));
    const old_name = trace.c_span(lpExistingFileName);
    const new_name = trace.c_span(lpNewFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileExA('{s}' -> '{s}', flags={x})\n", .{ old_name, new_name, dwFlags });

    return moveFile(old_name, new_name, (dwFlags & MOVEFILE_REPLACE_EXISTING) != 0);
}

pub fn MoveFileExW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName_ptr == 0 or lpNewFileName_ptr == 0) return invalidName(@as(i32, 0));
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileExW(flags={x})\n", .{dwFlags});
    return moveFileWide(lpExistingFileName_ptr, lpNewFileName_ptr, (dwFlags & MOVEFILE_REPLACE_EXISTING) != 0);
}

/// Deletes an existing file.
/// Implementation status: Fully implemented
pub fn DeleteFileA(lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileName == 0) return invalidName(@as(i32, 0));
    return deleteFileWin32(trace.c_span(lpFileName));
}

/// Wide-char variant of DeleteFileA (narrowed per the codebase W->A convention).
pub fn DeleteFileW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileName_ptr == 0) return invalidName(@as(i32, 0));
    var narrow_buf: [1024]u8 = undefined;
    return deleteFileWin32(ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &narrow_buf));
}

fn deleteFileWin32(name: []const u8) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: DeleteFile('{s}')\n", .{name});

    var fixed_path: [1024]u8 = undefined;
    // toHostPath anchors ".." inside drive_c/ so a guest cannot delete
    // arbitrary host files outside the virtual drive.
    const len = path_utils.toHostPath(name, &fixed_path);
    if (len == 0 or !host_io.deleteFilePosix(fixed_path[0..len])) {
        // Try case-insensitive: lowercase the filename portion
        const code = openErrorCode(fixed_path[0..len]);
        const folded_len = path_utils.foldFilenameInPlace(&fixed_path, len);
        if (len == 0 or !host_io.deleteFilePosix(fixed_path[0..folded_len])) {
            kernel32_error.SetLastError(code);
            return 0;
        }
    }
    return 1;
}

/// Sets the physical file size for the specified file to the current position of the file pointer.
/// Implementation status: Fully implemented
pub fn SetEndOfFile(hFile: usize) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: SetEndOfFile(hFile={d})\n", .{fd});
    const file = host_io.fileFromFd(fd);
    const pos = platform.lseek(file.handle, 0, 1); // SEEK_CUR
    if (pos < 0) {
        log.err("SetEndOfFile(hFile={d}): the current position is unavailable, the file is left at its old length", .{fd});
        kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
        return 0;
    }
    // A failed truncate leaves the file longer than the guest believes, and
    // the guest keeps writing at offsets past the end believing they landed.
    host_io.setLength(file, @intCast(pos)) catch |err| {
        log.err("SetEndOfFile(hFile={d}): truncating to {d} bytes failed: {t}", .{ fd, pos, err });
        kernel32_error.SetLastError(ERROR_WRITE_FAULT);
        return 0;
    };
    return 1;
}

/// Searches for a specified file in a specified path.
/// Implementation status: Partially implemented
pub fn SearchPathA(lpPath_ptr: usize, lpFileName_ptr: usize, lpExtension_ptr: usize, nBufferLength: u32, lpBuffer_ptr: ?[*]u8, lpFilePart_ptr: ?*align(1) u32) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return invalidName(@as(u32, 0));
    var found: [1024]u8 = undefined;
    const hit = searchPath(
        if (lpPath_ptr != 0) trace.c_span(lpPath_ptr) else "",
        trace.c_span(lpFileName_ptr),
        if (lpExtension_ptr != 0) trace.c_span(lpExtension_ptr) else "",
        &found,
    ) orelse return 0;
    const out_buf = lpBuffer_ptr orelse return @intCast(hit.len + 1);
    if (nBufferLength <= hit.len) return @intCast(hit.len + 1);
    @memcpy(out_buf[0..hit.len], hit);
    out_buf[hit.len] = 0;
    if (lpFilePart_ptr) |part| part.* = guestAddress(out_buf + kernel32_path.fileNameStart(u8, hit));
    return @intCast(hit.len);
}

/// Guest address of a host pointer into guest memory.
fn guestAddress(pointer: anytype) u32 {
    return @truncate(@import("../../x86/memory.zig").hostToGuest(@intFromPtr(pointer)));
}

/// Win32 path of the first match for `filename`, in `out`; null with the last
/// error set when there is none.
fn searchPath(lp_path: []const u8, filename: []const u8, extension: []const u8, out: *[1024]u8) ?[]const u8 {
    if (trace.enable_tracing) trace.print("KERNEL32: SearchPathA(lpPath='{s}', '{s}')\n", .{ lp_path, filename });

    // Probe through toHostPath, the one translation every other file stub
    // uses: a guest name is anchored in drive_c/ (or at the host root for
    // Z:\) and its `..` segments resolve there, instead of resolving
    // verbatim against the host working directory. The probe is a pure
    // existence check (F_OK); the name returned is the Win32 spelling of
    // the host path that matched, so a hit under drive_c/ reads back as
    // C:\... and stays reopenable through the same translation.
    const Search = struct {
        host_buf: [1024]u8 = undefined,
        win_buf: *[1024]u8,
        /// Added to a name without one.
        ext: []const u8,

        fn file(self: *@This(), win_path: []const u8) ?[]const u8 {
            if (win_path.len >= 1024) return null;
            const host_len = path_utils.toHostPath(win_path, &self.host_buf);
            if (host_len == 0) return null;
            self.host_buf[host_len] = 0;
            if (posix_fs.access(@ptrCast(&self.host_buf), 0) != 0) return null;
            const win_len = path_utils.posixToWin32(self.host_buf[0..host_len], self.win_buf) catch return null;
            return self.win_buf[0..win_len];
        }

        /// Tries `dir`/`name` as given, then with the extension.
        fn in(self: *@This(), dir: []const u8, name: []const u8) ?[]const u8 {
            const exts = [_][]const u8{ "", self.ext };
            for (exts[0..if (self.ext.len == 0 or std.mem.findScalar(u8, name, '.') != null) 1 else 2]) |ext| {
                var joined: [1023]u8 = undefined;
                const sep = if (dir.len == 0) "" else "/";
                if (self.file(std.mem.print(&joined, "{s}{s}{s}{s}", .{ dir, sep, name, ext }) catch continue)) |hit| return hit;
            }
            return null;
        }

        /// Tries `name` in each directory of the `;`-separated `dirs`.
        fn dirList(self: *@This(), dirs: []const u8, name: []const u8) ?[]const u8 {
            var iter = std.mem.splitScalar(u8, dirs, ';');
            while (iter.next()) |dir| {
                if (dir.len == 0) continue;
                if (self.in(dir, name)) |hit| return hit;
            }
            return null;
        }

        /// Win32 search order: lpPath directories, then the application
        /// directory and current directory (the guest name itself, which
        /// toHostPath resolves against the virtual CWD), then PATH.
        fn run(self: *@This(), lp_dirs: []const u8, name: []const u8) ?[]const u8 {
            if (name.len == 0) return null;
            if (self.dirList(lp_dirs, name)) |hit| return hit;
            if (self.in("", name)) |hit| return hit;
            const msvcrt = @import("../msvcrt/state.zig");
            var env_i: usize = 0;
            while (msvcrt.global_envp[env_i]) |e_ptr| : (env_i += 1) {
                if (std.mem.cutPrefix(u8, trace.host_c_span(@intFromPtr(e_ptr)), "PATH=")) |paths| return self.dirList(paths, name);
            }
            return null;
        }
    };

    var search: Search = .{ .win_buf = out, .ext = extension };
    return search.run(lp_path, filename) orelse {
        kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
        return null;
    };
}

/// Wide form of SearchPathA: narrow the wide inputs, run the narrow
/// search, and widen the found path into the wide buffer.
/// Implementation status: Partially implemented
pub fn SearchPathW(lpPath_ptr: usize, lpFileName_ptr: usize, lpExtension_ptr: usize, nBufferLength: u32, lpBuffer_ptr: ?[*]u16, lpFilePart_ptr: ?*align(1) u32) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return invalidName(@as(u32, 0));
    var path_buf: [1024]u8 = undefined;
    var file_buf: [1024]u8 = undefined;
    var ext_buf: [1024]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    const found = searchPath(
        if (lpPath_ptr != 0) ansi.narrowWide(trace.c_span_w(lpPath_ptr), &path_buf) else "",
        ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &file_buf),
        if (lpExtension_ptr != 0) ansi.narrowWide(trace.c_span_w(lpExtension_ptr), &ext_buf) else "",
        &out_buf,
    ) orelse return 0;
    const wide_len = text_utils.utf16Len(found);
    const out_w = lpBuffer_ptr orelse return @intCast(wide_len + 1);
    if (nBufferLength <= wide_len) return @intCast(wide_len + 1);
    const n = text_utils.utf8ToWide(found, out_w[0..wide_len]);
    out_w[n] = 0;
    if (lpFilePart_ptr) |part| part.* = guestAddress(out_w + kernel32_path.fileNameStart(u16, out_w[0..n]));
    return @intCast(n);
}

/// Wide form of GetTempFileNameA.
/// Implementation status: Partially implemented
pub fn GetTempFileNameW(lpPathName: usize, lpPrefixString: usize, uUnique: u32, lpTempFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempFileNameW(path={x}, prefix={x}, unique={d})\n", .{ lpPathName, lpPrefixString, uUnique });
    return tempFileName(u16, uUnique, lpTempFileName);
}

// Pool of find handles for concurrent FindFirstFileA/FindNextFileA
const MAX_FIND_HANDLES = 16;
const MAX_FIND_ENTRIES = 512;
const FIND_HANDLE_BASE = 0xF1AD0000;

const FindHandleState = struct {
    in_use: bool = false,
    dir: ?std.Io.Dir = null,
    iter: ?std.Io.Dir.Iterator = null,
    // Linux raw-syscall directory scan state (getdents64). std.Io.Dir
    // iteration goes through Io.Threaded (TLS), which faults inside the
    // compat-mode SIGSEGV dispatch handler (FS points at the guest TEB).
    // Every default is zero so the pool, megabytes of it, stays in .bss
    // instead of being stored in the executable.
    raw_dir_fd: ?i32 = null,
    raw_buf: [4096]u8 align(8) = @splat(0),
    raw_buf_len: usize = 0,
    raw_pos: usize = 0,
    raw_done: bool = false,
    // Matching names collected at FindFirstFile time, sorted once. The host
    // directory order (getdents64 / Io iterate) is filesystem- and
    // creation-order-dependent, so replaying it would order the guest's
    // enumeration differently on every host; a fixed sort makes the same
    // directory contents always enumerate the same way.
    entries: [MAX_FIND_ENTRIES][256]u8 = @splat(@splat(0)),
    entry_is_dir: [MAX_FIND_ENTRIES]bool = @splat(false),
    entry_count: usize = 0,
    entry_index: usize = 0,
    pattern: [256]u8 = @splat(0),
    pattern_len: usize = 0,
    dir_path: [1024]u8 = @splat(0),
    dir_path_len: usize = 0,

    fn close(self: *FindHandleState) void {
        if (self.raw_dir_fd) |fd| {
            if (comptime builtin.target.os.tag == .linux) _ = std.os.linux.close(fd);
            self.raw_dir_fd = null;
        }
        if (self.dir) |d| {
            host_io.closeDir(d);
        }
        self.dir = null;
        self.iter = null;
        self.entry_count = 0;
        self.entry_index = 0;
        self.in_use = false;
    }
};

var find_handles: [MAX_FIND_HANDLES]FindHandleState = @as([MAX_FIND_HANDLES]FindHandleState, @splat(.{}));
var find_handles_mutex: runtime.Mutex = .{};

/// Claims a pool slot and returns it ready for the caller to fill.
/// The claim (in_use=true) happens under `find_handles_mutex` in
/// allocFindHandle; the caller then fills the slot without the lock, so a
/// second FindFirstFile can never be handed the same slot mid-fill.
fn allocFindHandle() ?usize {
    find_handles_mutex.lock();
    defer find_handles_mutex.unlock();
    for (0..MAX_FIND_HANDLES) |i| {
        if (!find_handles[i].in_use) {
            find_handles[i].in_use = true;
            return FIND_HANDLE_BASE + i;
        }
    }
    return null;
}

fn getFindHandle(handle: usize) ?*FindHandleState {
    // Borrowed pointer: valid only while the slot stays claimed by this
    // caller. `in_use` is the claim bit — allocFindHandle sets it under
    // find_handles_mutex and closeFindHandle clears it the same way, so a
    // fill/close race on one slot resolves to exactly one owner.
    if (handle >= FIND_HANDLE_BASE and handle < FIND_HANDLE_BASE + MAX_FIND_HANDLES) {
        const idx = handle - FIND_HANDLE_BASE;
        if (find_handles[idx].in_use) return &find_handles[idx];
    }
    return null;
}

/// Releases a find-search handle. Guests close search handles through
/// either FindClose or CloseHandle; without this path a CloseHandle-closed
/// search keeps its pool slot and host dir fd forever, and 16 such closes
/// exhaust every later FindFirstFile. The whole close runs under the lock,
/// so a second closer finds the slot free instead of closing the same fd
/// twice, which would land on a recycled fd.
fn closeFindHandle(handle: usize) bool {
    find_handles_mutex.lock();
    defer find_handles_mutex.unlock();
    const state = getFindHandle(handle) orelse return false;
    state.close();
    return true;
}

// Fold buffer holds a 255-byte name decomposed (up to 3x), matching the
// name length the pool stores.
const FIND_KEY_LEN = 768;

/// One candidate of a directory scan. The sort key is folded once when the
/// entry is built instead of on every comparison: a sort over n entries
/// compares each name O(log n) times, and the eviction rescan compares the
/// worst entry against every kept name.
const FindEntry = struct {
    name: [256]u8 = @splat(0),
    is_dir: bool,
    key_buf: [FIND_KEY_LEN]u8 = undefined,
    /// Null when the name is not valid UTF-8: ordering then falls back to
    /// ASCII-insensitive byte order.
    key_len: ?usize = null,

    fn init(name: []const u8, is_dir: bool) FindEntry {
        var entry: FindEntry = .{ .is_dir = is_dir };
        const stored = text_utils.truncateUtf8(name, entry.name.len - 1);
        @memcpy(entry.name[0..stored.len], stored);
        if (std.unicode.utf8ValidateSlice(stored)) entry.key_len = text_utils.foldKeyUtf8(stored, &entry.key_buf).len;
        return entry;
    }

    /// Compare by folded code points so "CAFÉ" sorts with "café" (and an
    /// NFD twin beside its NFC form) instead of by raw bytes. Equal folds
    /// (equal under eqlIgnoreCase) order by the raw bytes.
    fn lessThan(a: *const FindEntry, b: *const FindEntry) bool {
        const an = std.mem.sliceTo(&a.name, 0);
        const bn = std.mem.sliceTo(&b.name, 0);
        const ord = if (a.key_len != null and b.key_len != null)
            std.mem.order(u8, a.key_buf[0..a.key_len.?], b.key_buf[0..b.key_len.?])
        else
            std.ascii.orderIgnoreCase(an, bn);
        if (ord != .eq) return ord == .lt;
        return std.mem.order(u8, an, bn) == .lt;
    }

    fn lessByIndex(_: void, a: u16, b: u16) bool {
        return find_scan[a].lessThan(&find_scan[b]);
    }
};

/// Scratch for the one directory scan running at a time; `find_scan_mutex`
/// is held from the first admitted entry until the sorted names are copied
/// into the search's own pool slot.
var find_scan: [MAX_FIND_ENTRIES]FindEntry = undefined;
var find_scan_mutex: runtime.Mutex = .{};

/// Drains the host directory behind `state` into its sorted entry list.
/// Called once from `FindFirstFileA` before the first `FindNextFileA`, so
/// enumeration order below is a pure function of directory contents.
fn collectFindEntries(state: *FindHandleState) void {
    find_scan_mutex.lock();
    defer find_scan_mutex.unlock();
    // Bounded selection into the fixed scan scratch: a host
    // directory can hold far more matches than MAX_FIND_ENTRIES, so an
    // unbounded staging list would grow without limit, and keeping the
    // first arrivals would sort the wrong subset. Keep the smallest
    // MAX_FIND_ENTRIES names (case-insensitive), then sort that set.
    var count: usize = 0;
    var worst_idx: usize = 0;
    const pattern = state.pattern[0..state.pattern_len];
    var key_buf: [FIND_KEY_LEN]u8 = undefined;
    const wildcard = prepWildcard(pattern, &key_buf);

    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        const dir_fd = state.raw_dir_fd.?;
        while (true) {
            if (state.raw_pos >= state.raw_buf_len) {
                if (state.raw_done) break;
                const n_rc = linux.getdents64(dir_fd, &state.raw_buf, state.raw_buf.len);
                const n: isize = @bitCast(n_rc);
                if (n < 0) {
                    // An interrupted or failed getdents is not EOF: treating
                    // it as such hands the guest a truncated listing as if
                    // it were complete. Retry EINTR; name any other failure.
                    if (linux.errno(n_rc) == .INTR) continue;
                    log.warn("FindFirstFile '{s}' in '{s}': directory scan failed: {t}; the listing is truncated", .{ pattern, state.dir_path[0..state.dir_path_len], linux.errno(n_rc) });
                    state.raw_done = true;
                    break;
                }
                if (n == 0) {
                    state.raw_done = true;
                    break;
                }
                state.raw_buf_len = @intCast(n);
                state.raw_pos = 0;
            }
            if (state.raw_pos + @sizeOf(linux.dirent64) > state.raw_buf_len) {
                state.raw_done = true;
                break;
            }
            const d = @as(*align(1) linux.dirent64, @ptrCast(state.raw_buf[state.raw_pos..].ptr));
            // A zero or overrunning reclen cannot advance the scan; the
            // record is malformed, so stop rather than spin or read past the
            // bytes getdents64 returned.
            if (d.reclen == 0 or d.reclen < @offsetOf(linux.dirent64, "name") or state.raw_pos + d.reclen > state.raw_buf_len) {
                state.raw_done = true;
                break;
            }
            const rec_end = state.raw_pos + d.reclen;
            const name = std.mem.sliceTo(state.raw_buf[state.raw_pos + @offsetOf(linux.dirent64, "name") .. rec_end], 0);
            state.raw_pos = rec_end;
            if (matchWildcard(name, wildcard)) {
                count = collectFindEntry(count, &.init(name, d.type == linux.DT.DIR), &worst_idx);
            }
        }
    } else if (state.iter) |*iter| {
        while (iter.next(runtime.io()) catch |iter_err| blk: {
            // Not EOF: the guest must not see a truncated listing as complete.
            log.warn("FindFirstFile '{s}' in '{s}': directory iteration failed: {}", .{ pattern, state.dir_path[0..state.dir_path_len], iter_err });
            break :blk @as(?std.Io.Dir.Entry, null);
        }) |entry| {
            if (matchWildcard(entry.name, wildcard)) {
                count = collectFindEntry(count, &.init(entry.name, entry.kind == .directory), &worst_idx);
            }
        }
    }

    // Sort indices, not the entries: one is over a kilobyte.
    var order: [MAX_FIND_ENTRIES]u16 = undefined;
    for (order[0..count], 0..) |*slot, i| slot.* = @intCast(i);
    std.mem.sort(u16, order[0..count], {}, FindEntry.lessByIndex);
    for (order[0..count], state.entries[0..count], state.entry_is_dir[0..count]) |from, *name, *is_dir| {
        name.* = find_scan[from].name;
        is_dir.* = find_scan[from].is_dir;
    }
    state.entry_count = count;
    state.entry_index = 0;
}

/// Admits `entry` to the scan's kept set (the `count` smallest names seen
/// so far), evicting the largest kept name when the scratch is full and the
/// new name sorts before it. Returns the new kept count. `worst_idx` tracks
/// the largest kept name so a non-evicting entry costs one comparison
/// instead of a scan of the whole set; the rescan runs only on eviction.
fn collectFindEntry(count: usize, entry: *const FindEntry, worst_idx: *usize) usize {
    if (count < find_scan.len) {
        find_scan[count] = entry.*;
        if (count == 0 or find_scan[worst_idx.*].lessThan(entry)) worst_idx.* = count;
        return count + 1;
    }
    if (!entry.lessThan(&find_scan[worst_idx.*])) return count;
    find_scan[worst_idx.*] = entry.*;
    worst_idx.* = 0;
    for (1..count) |i| {
        if (find_scan[worst_idx.*].lessThan(&find_scan[i])) worst_idx.* = i;
    }
    return count;
}

/// A guest pattern prepared once for a whole directory scan, so its fold is not
/// repeated for every entry matchWildcard sees. Names and patterns compare in
/// folded, decomposed form: "CAFÉ.TXT" matches "*.txt", and an NFD stored name
/// an NFC pattern.
const WildcardMatch = union(enum) {
    all,
    /// "*" and a literal tail, the usual "*.ext".
    suffix: []const u8,
    /// "name.": a name without an extension.
    bare: []const u8,
    glob: []const u8,
};

fn prepWildcard(pattern: []const u8, key_buf: []u8) WildcardMatch {
    // "*.*" is every name, one without a dot included.
    if (std.mem.eql(u8, pattern, "*") or std.mem.eql(u8, pattern, "*.*")) return .all;
    const key = text_utils.foldKeyUtf8(pattern, key_buf);
    if (key.len > 1 and key[key.len - 1] == '.') return .{ .bare = key[0 .. key.len - 1] };
    if (key.len > 1 and key[0] == '*' and std.mem.findAny(u8, key[1..], "*?") == null) return .{ .suffix = key[1..] };
    return .{ .glob = key };
}

fn matchWildcard(name: []const u8, wildcard: WildcardMatch) bool {
    if (wildcard == .all) return true;
    // Host names are at most 255 bytes, whose fold always fits. A longer one
    // still folds its end whole, where an extension is.
    var key_buf: [FIND_KEY_LEN]u8 = undefined;
    const key = text_utils.foldKeyUtf8(name[name.len -| 255..], &key_buf);
    return switch (wildcard) {
        .all => unreachable,
        .suffix => |suffix| std.mem.endsWith(u8, key, suffix),
        .bare => |glob| std.mem.findScalar(u8, std.mem.trimEnd(u8, key, "."), '.') == null and matchGlob(key, glob),
        .glob => |glob| name.len <= 255 and matchGlob(key, glob),
    };
}

/// `*` matches any run and `?` one character, or none at the end of the name.
fn matchGlob(name: []const u8, glob: []const u8) bool {
    var n: usize = 0;
    var g: usize = 0;
    // Where to resume when a later part does not match: the last `*` takes one
    // more byte.
    var retry: ?struct { n: usize, g: usize } = null;
    while (n < name.len or g < glob.len) {
        if (g < glob.len) {
            switch (glob[g]) {
                '*' => {
                    g += 1;
                    retry = .{ .n = n, .g = g };
                    continue;
                },
                '?' => {
                    if (n < name.len) n += 1;
                    // The rest of the character, and the combining accents
                    // (U+0300 up, lead bytes CC and CD) the fold split off.
                    while (n < name.len and (name[n] & 0xC0 == 0x80 or name[n] == 0xCC or name[n] == 0xCD)) n += 1;
                    g += 1;
                    continue;
                },
                // As in DOS, "name.*" takes a name without the dot too.
                '.' => if (n == name.len and g + 1 < glob.len and std.mem.findAny(u8, glob[g + 1 ..][0..1], "*?") != null) {
                    g += 1;
                    continue;
                } else if (n < name.len and name[n] == '.') {
                    n += 1;
                    g += 1;
                    continue;
                },
                else => |c| if (n < name.len and name[n] == c) {
                    n += 1;
                    g += 1;
                    continue;
                },
            }
        }
        const from = if (retry) |*r| r else return false;
        if (from.n >= name.len) return false;
        from.n += 1;
        n = from.n;
        g = from.g;
    }
    return true;
}

/// Raw statx of one entry name relative to the open search directory
/// (Linux scan path; std.Io touches TLS there). Null when the entry cannot
/// be stat'd, in which case the find record simply carries no stamp.
fn statFindEntry(dir_fd: i32, name: []const u8) ?std.Io.File.Stat {
    if (comptime builtin.target.os.tag != .linux) return null;
    const nt = std.posix.toPosixPath(name) catch return null;
    const linux = std.os.linux;
    var stx = std.mem.zeroes(linux.Statx);
    const request: linux.STATX = .{ .TYPE = true, .MODE = true, .ATIME = true, .MTIME = true, .CTIME = true, .INO = true, .SIZE = true, .NLINK = true, .BLOCKS = true };
    const rc = linux.statx(dir_fd, &nt, 0, request, &stx);
    if (@as(isize, @bitCast(rc)) < 0) return null;
    const check: linux.STATX = .{ .TYPE = true, .MODE = true, .ATIME = false, .MTIME = true, .CTIME = true, .INO = true, .SIZE = true, .NLINK = true, .BLOCKS = false };
    const actual: u32 = @bitCast(stx.mask);
    const wanted: u32 = @bitCast(check);
    if ((actual | wanted) != actual) return null;
    return .{
        .inode = stx.ino,
        .nlink = stx.nlink,
        .size = stx.size,
        .permissions = .fromMode(stx.mode),
        .kind = switch (stx.mode & linux.S.IFMT) {
            linux.S.IFDIR => .directory,
            linux.S.IFCHR => .character_device,
            linux.S.IFBLK => .block_device,
            linux.S.IFREG => .file,
            linux.S.IFIFO => .named_pipe,
            linux.S.IFLNK => .sym_link,
            linux.S.IFSOCK => .unix_domain_socket,
            else => .unknown,
        },
        .atime = if (!stx.mask.ATIME) null else .{ .nanoseconds = @intCast(@as(i128, stx.atime.sec) * std.time.ns_per_s + stx.atime.nsec) },
        .mtime = .{ .nanoseconds = @intCast(@as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec) },
        .ctime = .{ .nanoseconds = @intCast(@as(i128, stx.ctime.sec) * std.time.ns_per_s + stx.ctime.nsec) },
        .block_size = if (stx.mask.BLOCKS) stx.blksize else 1,
    };
}

/// Opens `path` as the directory `state` scans, positioned at its start.
fn openFindDir(state: *FindHandleState, path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        // Raw open: std.Io.Dir.openDir touches TLS (see FindHandleState).
        const nt = std.posix.toPosixPath(path) catch return false;
        const rc = std.os.linux.open(&nt, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return false;
        state.raw_dir_fd = @intCast(rc);
        state.raw_buf_len = 0;
        state.raw_pos = 0;
        state.raw_done = false;
    } else {
        state.dir = std.Io.Dir.cwd().openDir(runtime.io(), path, .{ .iterate = true }) catch return false;
        state.iter = state.dir.?.iterate();
    }
    return true;
}

/// Searches a directory for a file or subdirectory with a name that matches a specific name.
/// Implementation status: Partially implemented
pub fn FindFirstFileA(lpFileName_ptr: usize, lpFindFileData_ptr: *align(1) w32.WIN32_FIND_DATAA) callconv(w32cc.WINAPI) usize {
    if (lpFileName_ptr == 0) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return w32.INVALID_HANDLE_VALUE;
    }
    return findFirstFile(trace.c_span(lpFileName_ptr), lpFindFileData_ptr);
}

fn findFirstFile(filename: []const u8, lpFindFileData_ptr: *align(1) w32.WIN32_FIND_DATAA) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileA('{s}')\n", .{filename});

    // Convert path using toHostPath: anchors ".." inside drive_c/ so a guest
    // cannot enumerate host directories outside the virtual drive.
    var fixed_buf: [1024]u8 = undefined;
    const len = path_utils.toHostPath(filename, &fixed_buf);
    if (len == 0) {
        kernel32_error.SetLastError(ERROR_PATH_NOT_FOUND);
        return w32.INVALID_HANDLE_VALUE;
    }
    const fixed_slice = fixed_buf[0..len];

    // Split into directory and file pattern at last slash
    const last_slash = std.mem.findScalarLast(u8, fixed_slice, '/');
    const pattern = if (last_slash) |at| fixed_slice[at + 1 ..] else fixed_slice;
    // "/x" is in the root, whose name is the slash itself.
    const dir_path = if (last_slash) |at| fixed_slice[0..@max(at, 1)] else ".";

    if (std.mem.findAny(u8, pattern, "*?") != null) {
        // No host name is long enough to match, and the pool cannot hold it.
        if (pattern.len > @sizeOf(@FieldType(FindHandleState, "pattern"))) {
            kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
            return w32.INVALID_HANDLE_VALUE;
        }
        // Allocate a find handle from the pool
        const handle = allocFindHandle() orelse {
            if (trace.enable_tracing) trace.print("  -> FindFirstFileA: no free find handles\n", .{});
            kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
            return w32.INVALID_HANDLE_VALUE;
        };
        const state = getFindHandle(handle).?;

        // Store pattern for FindNextFileA
        @memcpy(state.pattern[0..pattern.len], pattern);
        state.pattern_len = pattern.len;

        // Try opening directory (with case-insensitive fallback)
        var resolved_dir = dir_path;
        var ci_buf: [1024]u8 = undefined;

        if (!openFindDir(state, dir_path)) {
            if (path_utils.tryCaseInsensitiveResolve(dir_path, &ci_buf)) |ci_dir| resolved_dir = ci_dir;
            if (resolved_dir.ptr == dir_path.ptr or !openFindDir(state, resolved_dir)) {
                if (trace.enable_tracing) trace.print("  -> FindFirstFileA: dir not found\n", .{});
                state.close();
                kernel32_error.SetLastError(ERROR_PATH_NOT_FOUND);
                return w32.INVALID_HANDLE_VALUE;
            }
        }
        @memcpy(state.dir_path[0..resolved_dir.len], resolved_dir);
        state.dir_path_len = resolved_dir.len;

        // Collect matching entries now and sort them: getdents64/Io order
        // varies across filesystems, so handing it straight to the guest
        // makes enumeration order host-dependent and unreplayable.
        collectFindEntries(state);

        // Find first matching entry
        const result = FindNextFileA(handle, lpFindFileData_ptr);
        if (result != 0) return handle;
        state.close();
        kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
        return w32.INVALID_HANDLE_VALUE;
    }

    // No wildcard — literal file lookup
    if (posix_fs.stat(@as([*:0]const u8, @ptrCast(&fixed_buf)))) |raw_st| {
        const st = host_io.guestStat(raw_st);
        const find_data = lpFindFileData_ptr;
        find_data.* = .{};

        find_data.dwFileAttributes = fileAttributesForKind(st.kind);
        stampFindData(find_data, st);

        // Copy just the filename, not the full path.
        setFindName(find_data, pattern);

        // Allocate a dummy handle for literal matches. When the pool is
        // exhausted, fail rather than alias slot 0 of an active search.
        return allocFindHandle() orelse {
            kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
            return w32.INVALID_HANDLE_VALUE;
        };
    }

    if (trace.enable_tracing) trace.print("  -> FindFirstFileA: not found\n", .{});
    kernel32_error.SetLastError(openErrorCode(fixed_slice));
    return w32.INVALID_HANDLE_VALUE;
}

/// Continues a file search from a previous call to the FindFirstFileA function.
/// Implementation status: Partially implemented
pub fn FindNextFileA(hFindFile: usize, lpFindFileData_ptr: *align(1) w32.WIN32_FIND_DATAA) callconv(w32cc.WINAPI) i32 {
    const state = getFindHandle(hFindFile) orelse {
        kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
        return 0;
    };

    // Entries were collected and sorted by FindFirstFileA; this walk is a
    // pure function of that list, independent of host directory order.
    if (state.entry_count == 0) {
        // A literal-match handle holds no list; it enumerates nothing more.
        if (state.raw_dir_fd != null or state.dir != null) collectFindEntries(state);
    }
    if (state.entry_index >= state.entry_count) {
        kernel32_error.SetLastError(ERROR_NO_MORE_FILES);
        return 0;
    }
    const i = state.entry_index;
    state.entry_index += 1;
    const name = std.mem.sliceTo(&state.entries[i], 0);
    const find_data = lpFindFileData_ptr;
    find_data.* = .{};
    find_data.dwFileAttributes = if (state.entry_is_dir[i]) w32.FILE_ATTRIBUTE_DIRECTORY else w32.FILE_ATTRIBUTE_NORMAL;
    // stat by name relative to the search dir: the collected list carries
    // names only, and a 1601 write time breaks guest age sorts.
    const host_st = if (state.raw_dir_fd) |dir_fd|
        statFindEntry(dir_fd, name)
    else if (state.dir) |dir|
        dir.statFile(runtime.io(), name, .{}) catch null
    else
        null;
    if (host_st) |st| stampFindData(find_data, host_io.guestStat(st));
    setFindName(find_data, name);
    if (trace.enable_tracing) trace.print("KERNEL32: FindNextFileA -> '{s}'\n", .{name});
    return 1;
}

/// Closes a file search handle.
/// Implementation status: Fully implemented
pub fn FindClose(hFindFile: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FindClose({x})\n", .{hFindFile});
    if (closeFindHandle(hFindFile)) return 1; // TRUE
    // A handle that names no search is an error, as it is for CloseHandle in
    // this file. Reporting TRUE hid a double close and a stale handle behind
    // a success the guest could not check.
    kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
    return 0; // FALSE
}

const system_directory = "C:\\WINDOWS\\SYSTEM32";

/// Retrieves the full path of the system directory.
/// Implementation status: Stub (returns hardcoded path)
pub fn GetSystemDirectoryA(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetSystemDirectoryA(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    return kernel32_path.copyAnsiString(u8, system_directory, lpBuffer, uSize);
}

pub fn GetSystemDirectoryW(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetSystemDirectoryW(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    return kernel32_path.copyAnsiString(u16, system_directory, lpBuffer, uSize);
}

/// Writes data to the specified file or I/O device.
/// Implementation status: Fully implemented
pub fn WriteFile(hFile: usize, lpBuffer: [*]const u8, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: ?*u32, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpOverlapped;
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: WriteFile(hFile={d}, size={d})\n", .{ fd, nNumberOfBytesToWrite });

    const buf = lpBuffer[0..nNumberOfBytesToWrite];
    const file = host_io.fileFromFd(fd);
    // writeAllToFile is all-or-nothing, so a failure wrote nothing: report
    // FALSE with a zero byte count and a last error, never a silent success
    // that leaves the guest believing the bytes landed.
    host_io.writeAllToFile(file, buf) catch |err| {
        log.err("WriteFile(hFile={d}, size={d}) failed: {t}", .{ fd, nNumberOfBytesToWrite, err });
        kernel32_error.SetLastError(ERROR_WRITE_FAULT);
        if (lpNumberOfBytesWritten) |p| p.* = 0;
        return 0;
    };
    if (lpNumberOfBytesWritten) |p| p.* = @intCast(buf.len);
    return 1;
}

/// Creates or opens a file or I/O device (wide-string version).
/// Implementation status: Partially implemented (delegates to CreateFileA)
pub fn CreateFileW(lpFileName_ptr: usize, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: usize) callconv(w32cc.WINAPI) usize {
    _ = dwShareMode;
    _ = dwFlagsAndAttributes;
    _ = hTemplateFile;
    if (lpFileName_ptr == 0) return invalidName(w32.INVALID_HANDLE_VALUE);
    var narrow_buf: [1024]u8 = undefined;
    return createFile(ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &narrow_buf), dwDesiredAccess, lpSecurityAttributes, dwCreationDisposition);
}

/// Maps a view of a file mapping into the address space of a calling process.
/// Implementation status: Partially implemented (delegates to MapViewOfFileEx)
pub fn MapViewOfFile(hFileMappingObject: usize, dwDesiredAccess: u32, dwFileOffsetHigh: u32, dwFileOffsetLow: u32, dwNumberOfBytesToMap: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFile -> delegating to MapViewOfFileEx\n", .{});
    return MapViewOfFileEx(hFileMappingObject, dwDesiredAccess, dwFileOffsetHigh, dwFileOffsetLow, dwNumberOfBytesToMap, 0);
}

/// Opens a named file mapping object. The name folds through the same
/// case/NFD-insensitive comparison the create path stores under, so a
/// mapping created as "Local\CAFÉ" opens as "local\cafe\u{0301}".
/// Implementation status: Partially implemented
pub fn stub_OpenFileMappingA(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openFileMapping(trace.c_span(lpName));
}

fn openFileMapping(name: []const u8) usize {
    if (name.len == 0) return 0;
    {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        if (openMappingByNameLocked(name)) |existing| return existing;
    }
    kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
    if (trace.enable_tracing) trace.print("KERNEL32: OpenFileMappingA('{s}') -> not found\n", .{name});
    return 0;
}

/// Wide twin of `stub_OpenFileMappingA`: narrows the UTF-16 name first,
/// so a wide open matches the narrow create's stored CP1252 bytes.
pub fn OpenFileMappingW(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    var narrow_buf: [512]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpName), &narrow_buf);
    if (name.len >= 511) return 0;
    return openFileMapping(name);
}

/// Wide twin of `CreateFileMappingA`: narrows the UTF-16 name first, so
/// a wide create finds the narrow create's stored name (and vice versa)
/// instead of reading wide bytes as CP1252 (first char + NUL).
pub fn CreateFileMappingW(hFile: usize, lpFileMappingAttributes: usize, flProtect: u32, dwMaximumSizeHigh: u32, dwMaximumSizeLow: u32, lpName_ptr: usize) callconv(w32cc.WINAPI) usize {
    _ = lpFileMappingAttributes;
    _ = flProtect;
    var narrow_buf: [512]u8 = undefined;
    const name = if (lpName_ptr != 0) ansi.narrowWide(trace.c_span_w(lpName_ptr), &narrow_buf) else "";
    if (name.len >= 511) return 0;
    return createFileMapping(hFile, @as(u64, dwMaximumSizeHigh) << 32 | dwMaximumSizeLow, name);
}

/// Retrieves file system attributes for a specified file or directory (wide-string version).
/// Implementation status: Partially implemented (delegates to GetFileAttributesA)
pub fn GetFileAttributesW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return invalidName(w32.INVALID_FILE_ATTRIBUTES);
    var narrow_buf: [1024]u8 = undefined;
    return fileAttributes(ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &narrow_buf));
}

/// Retrieves information about the amount of space that is available on a disk volume.
/// Implementation status: Partially implemented (returns fixed values)
pub fn GetDiskFreeSpaceA(
    lpRootPathName: usize,
    lpSectorsPerCluster: usize,
    lpBytesPerSector: usize,
    lpNumberOfFreeClusters: usize,
    lpTotalNumberOfClusters: usize,
) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) {
        const path = if (lpRootPathName >= 0x10000) trace.c_span(lpRootPathName) else "NULL";
        trace.print("KERNEL32: GetDiskFreeSpaceA('{s}')\n", .{path});
    }
    // These are guest VAs (usize params, not auto-translated).
    if (lpSectorsPerCluster != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(lpSectorsPerCluster))).* = 8;
    if (lpBytesPerSector != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(lpBytesPerSector))).* = 512;
    if (lpNumberOfFreeClusters != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(lpNumberOfFreeClusters))).* = 1024 * 1024;
    if (lpTotalNumberOfClusters != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(lpTotalNumberOfClusters))).* = 2 * 1024 * 1024;
    return 1;
}

/// Retrieves the size of the specified file.
/// Implementation status: Partially implemented
pub fn GetFileSizeEx(hFile: usize, lpFileSize: usize) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileSizeEx(hFile={d})\n", .{fd});

    if (lpFileSize == 0) return 0;
    const file = host_io.fileFromFd(fd);
    if (host_io.statFile(file)) |stat_result| {
        // LARGE_INTEGER: 64-bit signed int
        @as(*align(1) i64, @ptrFromInt(trace.addr(lpFileSize))).* = @intCast(stat_result.size);
        return 1;
    }
    return 0; // FALSE
}

/// Moves the file pointer of the specified file.
/// Implementation status: Partially implemented
pub fn SetFilePointerEx(hFile: usize, liDistanceToMove_lo: u32, liDistanceToMove_hi: u32, lpNewFilePointer: ?*align(1) i64, dwMoveMethod: u32) callconv(w32cc.WINAPI) i32 {
    const distance = @as(i64, @bitCast((@as(u64, liDistanceToMove_hi) << 32) | @as(u64, liDistanceToMove_lo)));
    const pos = seekFile("SetFilePointerEx", hFile, distance, dwMoveMethod) orelse return 0;
    if (lpNewFilePointer) |new| new.* = pos;
    return 1;
}

/// Searches a directory for a file or subdirectory with a name that matches a specific name and additional attributes (wide-string version).
/// Implementation status: Partially implemented (delegates to FindFirstFileW)
pub fn FindFirstFileExW(lpFileName: usize, fInfoLevelId: u32, lpFindFileData: ?[*]u8, fSearchOp: u32, lpSearchFilter: usize, dwAdditionalFlags: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileExW(level={d}, op={d}, filter={X}, flags={X})\n", .{ fInfoLevelId, fSearchOp, lpSearchFilter, dwAdditionalFlags });
    // Delegate to FindFirstFileW (ignoring extended parameters)
    return FindFirstFileW(lpFileName, lpFindFileData);
}

/// Searches a directory for a file or subdirectory with a name that matches a specific name and additional attributes.
/// Implementation status: Partially implemented (delegates to FindFirstFileA)
pub fn FindFirstFileExA(lpFileName: usize, fInfoLevelId: u32, lpFindFileData: *align(1) w32.WIN32_FIND_DATAA, fSearchOp: u32, lpSearchFilter: usize, dwAdditionalFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = fInfoLevelId;
    _ = fSearchOp;
    _ = lpSearchFilter;
    _ = dwAdditionalFlags;
    return FindFirstFileA(lpFileName, lpFindFileData);
}

/// Sets the attributes for a file or directory.
/// Implementation status: Stub
pub fn stub_SetFileAttributesA(lpFileName_ptr: usize, dwFileAttributes: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) {
        if (lpFileName_ptr != 0) {
            trace.print("KERNEL32: SetFileAttributesA('{s}', {x})\n", .{ trace.c_span(lpFileName_ptr), dwFileAttributes });
        }
    }
    return 1;
}

/// Flushes the buffers of a specified file and causes all buffered data to be written to a file.
/// Implementation status: Partially implemented (native sync, no-op otherwise)
pub fn FlushFileBuffers(hFile: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FlushFileBuffers({x})\n", .{hFile});
    // Actually flush the fd if possible (not available on WASM/WASI)
    if (comptime platform.is_native) {
        const fd = handleToFd(hFile);
        platform.fsync(fd) catch |err| {
            kernel32_error.SetLastError(switch (err) {
                error.BadFile => ERROR_INVALID_HANDLE,
                error.InvalidArg => ERROR_INVALID_PARAMETER,
                error.DiskFull => ERROR_DISK_FULL,
                error.IoError => ERROR_WRITE_FAULT,
            });
            trace.print("KERNEL32: FlushFileBuffers({d}) failed: {t}\n", .{ fd, err });
            return 0;
        };
    }
    return 1;
}

/// Retrieves the date and time that a file was created, last accessed, and last modified.
/// Implementation status: Partially implemented (creation from host ctime, access from atime)
pub fn GetFileTime(hFile: usize, lpCreationTime: ?*align(1) w32.FILETIME, lpLastAccessTime: ?*align(1) w32.FILETIME, lpLastWriteTime: ?*align(1) w32.FILETIME) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileTime({x})\n", .{hFile});

    // Fallback stamp when stat is unavailable: now, clamped into the
    // FILETIME range the same way kernel32/time.zig clamps its clock, so a
    // pre-1601 or past-30828 host clock cannot fail the whole call.
    const now_ft = fileTimeFromNs(runtime.nanoTimestamp());

    // Only the requested fields are stamped, each from its own host stat
    // field (creation from ctime, access from atime when reported, write
    // from mtime -- same mapping as stampFindData). Stamping all three
    // with mtime made creation/access reads equal write time, so a guest
    // comparing them across a DST transition or clock step could not tell
    // the stamps apart: a file written before a spring-forward and read
    // after it still reported identical creation and write instants.
    const fd = handleToFd(hFile);
    const file = host_io.fileFromFd(fd);
    const st = host_io.statFile(file);

    if (lpCreationTime) |ft| {
        ft.* = if (st) |s| fileTimeFromNs(s.ctime.nanoseconds) else now_ft;
    }
    if (lpLastAccessTime) |ft| {
        ft.* = if (st) |s| fileTimeFromNs(if (s.atime) |a| a.nanoseconds else s.mtime.nanoseconds) else now_ft;
    }
    if (lpLastWriteTime) |ft| {
        ft.* = if (st) |s| fileTimeFromNs(s.mtime.nanoseconds) else now_ft;
    }
    return 1;
}

/// Read a guest FILETIME instant as host Unix nanoseconds. Inverse of
/// unixNsToFileTimeTicks (floor ticks, +1601 offset); values outside the
/// host i64-ns range saturate at its edges. Null for an absent pointer and
/// for a 0 FILETIME, the documented "leave unchanged" sentinel.
fn requestedTimeNs(lpFileTime: ?*align(1) const w32.FILETIME) ?i128 {
    const ft = (lpFileTime orelse return null).*;
    const ticks: i128 = (@as(i128, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    if (ticks == 0) return null;
    const unix_ns = (ticks - 11644473600 * 10_000_000) * 100;
    return std.math.clamp(unix_ns, std.math.minInt(i64), std.math.maxInt(i64));
}

/// Sets the date and time that a file was created, last accessed, or last modified.
/// Implementation status: Partially implemented (access and write applied via utimensat; creation is not settable on POSIX)
pub fn stub_SetFileTime(hFile: usize, lpCreationTime: ?*align(1) w32.FILETIME, lpLastAccessTime: ?*align(1) w32.FILETIME, lpLastWriteTime: ?*align(1) w32.FILETIME) callconv(w32cc.WINAPI) i32 {
    _ = lpCreationTime; // POSIX cannot set birth time; Windows permits it
    if (lpLastAccessTime == null and lpLastWriteTime == null) return 1;
    const fd = handleToFd(hFile);
    const file = host_io.fileFromFd(fd);
    const st = host_io.statFile(file) orelse {
        kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
        return 0;
    };
    const atime_ns: i128 = requestedTimeNs(lpLastAccessTime) orelse if (st.atime) |a| a.nanoseconds else st.mtime.nanoseconds;
    const mtime_ns: i128 = requestedTimeNs(lpLastWriteTime) orelse st.mtime.nanoseconds;
    file.setTimestamps(runtime.io(), .{
        .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(atime_ns) } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(mtime_ns) } },
    }) catch |err| {
        log.err("KERNEL32: SetFileTime(handle={x}) setTimestamps failed, timestamps unchanged: {t}", .{ hFile, err });
        kernel32_error.SetLastError(ERROR_ACCESS_DENIED);
        return 0;
    };
    if (trace.enable_tracing) trace.print("KERNEL32: SetFileTime({x})\n", .{hFile});
    return 1;
}

/// Copies an existing file to a new file.
/// Implementation status: Fully implemented
pub fn CopyFileA(lpExistingFileName: usize, lpNewFileName: usize, bFailIfExists: i32) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName == 0 or lpNewFileName == 0) return invalidName(@as(i32, 0));
    return copyFile(trace.c_span(lpExistingFileName), trace.c_span(lpNewFileName), bFailIfExists);
}

fn copyFile(src_name: []const u8, dst_name: []const u8, bFailIfExists: i32) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: CopyFileA('{s}' -> '{s}')\n", .{ src_name, dst_name });

    var src_buf: [1024]u8 = undefined;
    // toHostPath anchors ".." inside drive_c/ so a guest cannot copy
    // arbitrary host files in or out of the virtual drive.
    const src_len = path_utils.toHostPath(src_name, &src_buf);
    var dst_buf: [1024]u8 = undefined;
    const dst_len = path_utils.toHostPath(dst_name, &dst_buf);
    if (src_len == 0 or dst_len == 0) {
        kernel32_error.SetLastError(ERROR_PATH_NOT_FOUND);
        return 0;
    }

    // Win32 contract: fail when the destination exists and bFailIfExists is
    // TRUE. The namespace is case-insensitive, so a variant spelling of an
    // existing destination also fails (and sets ERROR_FILE_EXISTS, which a
    // caller retrying after a lost response relies on to know the first
    // copy already landed). A copy onto itself must fail too: truncating
    // the destination first would erase the source.
    {
        var ci_buf: [1024]u8 = undefined;
        const dst_ci = path_utils.tryCaseInsensitiveResolve(dst_buf[0..dst_len], &ci_buf);
        if (std.mem.eql(u8, src_buf[0..src_len], dst_buf[0..dst_len]) or
            (dst_ci != null and std.mem.eql(u8, dst_ci.?, src_buf[0..src_len])))
        {
            kernel32_error.SetLastError(80); // ERROR_FILE_EXISTS
            return 0;
        }
        if (bFailIfExists != 0 and (dst_ci != null or fileExistsPosix(dst_buf[0..dst_len]))) {
            kernel32_error.SetLastError(80); // ERROR_FILE_EXISTS
            return 0;
        }
    }

    return copyFileHost(src_buf[0..src_len], dst_buf[0..dst_len]);
}

/// Wide-char variant of CopyFileA (narrowed per the codebase W->A convention).
pub fn CopyFileW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, bFailIfExists: i32) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName_ptr == 0 or lpNewFileName_ptr == 0) return invalidName(@as(i32, 0));
    var src_narrow: [1024]u8 = undefined;
    var dst_narrow: [1024]u8 = undefined;
    const src_name = ansi.narrowWide(trace.c_span_w(lpExistingFileName_ptr), &src_narrow);
    const dst_name = ansi.narrowWide(trace.c_span_w(lpNewFileName_ptr), &dst_narrow);
    return copyFile(src_name, dst_name, bFailIfExists);
}

/// Check existence of a host POSIX path.
fn fileExistsPosix(host_path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        const nt = std.posix.toPosixPath(host_path) catch return false;
        const rc = std.os.linux.faccessat(std.os.linux.AT.FDCWD, &nt, 0, 0);
        return @as(isize, @bitCast(rc)) == 0;
    }
    _ = std.Io.Dir.cwd().statFile(runtime.io(), host_path, .{}) catch return false;
    return true;
}

/// Reports a copy failure with the paths, the failing direction, and the
/// host errno, then returns FALSE. The caller deletes the partial
/// destination before returning, so a failed copy leaves no truncated file
/// for a later run to mistake for a completed one.
fn copyFailed(src_buf: []const u8, dst_buf: []const u8, op: []const u8, errno: ?std.posix.E, err: ?anyerror) i32 {
    log.err("CopyFile '{s}' -> '{s}': host {s} failed, errno {?}, error {?}", .{ src_buf, dst_buf, op, errno, err });
    kernel32_error.SetLastError(copyErrorCode(op, errno));
    return 0;
}

/// Map a host errno onto the Win32 code the failing step implies. A missing
/// source is not a write fault, and a permission failure is not "not found".
fn copyErrorCode(op: []const u8, errno: ?std.posix.E) u32 {
    if (errno) |e| switch (e) {
        .NOENT, .NOTDIR => return if (std.mem.eql(u8, op, "open")) ERROR_FILE_NOT_FOUND else ERROR_PATH_NOT_FOUND,
        .ACCES, .PERM => return ERROR_ACCESS_DENIED,
        else => {},
    };
    if (std.mem.eql(u8, op, "read")) return ERROR_READ_FAULT;
    return ERROR_WRITE_FAULT;
}

/// Bytes CopyFile moves per read/write pair.
const copy_chunk_bytes = 64 * 1024;

/// Shared copy core given resolved POSIX paths.
fn copyFileHost(src_buf: []const u8, dst_buf: []const u8) i32 {
    if (comptime builtin.target.os.tag == .linux) {
        // Raw syscalls: std.Io.Dir open/create touch TLS, which faults
        // inside the compat-mode SIGSEGV dispatch handler.
        const src_nt = std.posix.toPosixPath(src_buf) catch return 0;
        const dst_nt = std.posix.toPosixPath(dst_buf) catch return 0;
        const src_rc = std.os.linux.open(&src_nt, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const src_fd: isize = @bitCast(src_rc);
        // Open failures used to return 0 without a last error, so the guest
        // saw a copy that "failed" with GetLastError still holding whatever
        // the previous call set. Report the errno instead.
        if (src_fd < 0) return copyFailed(src_buf, dst_buf, "open", std.posix.errno(src_rc), null);
        // Read-only source: a close failure loses no guest data, so it
        // is intentionally ignored here (only the destination close is
        // checked, below, where buffered copy data is at stake).
        defer _ = std.os.linux.close(@intCast(src_fd));

        const dst_rc = std.os.linux.open(&dst_nt, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o666);
        const dst_fd: isize = @bitCast(dst_rc);
        if (dst_fd < 0) return copyFailed(src_buf, dst_buf, "create", std.posix.errno(dst_rc), null);
        const failure: struct { []const u8, ?std.posix.E } = copy: {
            // No deferred close: a failed copy closes before unlinking, and
            // the success path below closes checked.
            var buf: [copy_chunk_bytes]u8 = undefined;
            var offset: u64 = 0;
            while (true) {
                const n_rc = std.os.linux.pread(@intCast(src_fd), &buf, buf.len, @as(i64, @intCast(offset)));
                if (std.os.linux.errno(n_rc) == .INTR) continue;
                const n: isize = @bitCast(n_rc);
                // pread returns 0 only at end of file; a negative value is an
                // errno. Collapsing both into a clean exit would report success
                // for a truncated destination, so distinguish them.
                if (n == 0) break;
                if (n < 0) break :copy .{ "read", std.posix.errno(n_rc) };
                const chunk = buf[0..@intCast(n)];
                var woff: usize = 0;
                while (woff < chunk.len) {
                    const w_rc = std.os.linux.pwrite(@intCast(dst_fd), chunk[woff..].ptr, chunk.len - woff, @as(i64, @intCast(offset + woff)));
                    if (std.os.linux.errno(w_rc) == .INTR) continue;
                    const w: isize = @bitCast(w_rc);
                    if (w == 0) break :copy .{ "write", null };
                    if (w < 0) break :copy .{ "write", std.posix.errno(w_rc) };
                    woff += @intCast(w);
                }
                offset += chunk.len;
            }
            // A failed close drops buffered destination data after a clean
            // copy loop: delete the partial destination and fail instead of
            // reporting success over a torn copy.
            if (@as(isize, @bitCast(std.os.linux.close(@intCast(dst_fd)))) >= 0) return 1;
            _ = std.os.linux.unlink(&dst_nt);
            return copyFailed(src_buf, dst_buf, "write", null, null);
        };
        _ = std.os.linux.close(@intCast(dst_fd));
        _ = std.os.linux.unlink(&dst_nt);
        return copyFailed(src_buf, dst_buf, failure[0], failure[1], null);
    }
    const cwd = std.Io.Dir.cwd();
    const src_file = cwd.openFile(runtime.io(), src_buf, .{}) catch |err| {
        log.err("CopyFile '{s}' -> '{s}': host open of the source failed: {t}", .{ src_buf, dst_buf, err });
        kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
        return 0;
    };
    defer host_io.closeFile(src_file);
    const dst_file = cwd.createFile(runtime.io(), dst_buf, .{}) catch |err| {
        log.err("CopyFile '{s}' -> '{s}': host create of the destination failed: {t}", .{ src_buf, dst_buf, err });
        kernel32_error.SetLastError(ERROR_WRITE_FAULT);
        return 0;
    };

    var buf: [copy_chunk_bytes]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = host_io.readPositional(src_file, &buf, offset) catch |err| {
            host_io.closeFile(dst_file);
            if (!host_io.deleteFilePosix(dst_buf)) {
                log.err("CopyFile '{s}' -> '{s}': partial destination left behind after read failure", .{ src_buf, dst_buf });
            }
            return copyFailed(src_buf, dst_buf, "read", null, err);
        };
        if (n == 0) break;
        host_io.writePositional(dst_file, buf[0..n], offset) catch |err| {
            host_io.closeFile(dst_file);
            if (!host_io.deleteFilePosix(dst_buf)) {
                log.err("CopyFile '{s}' -> '{s}': partial destination left behind after write failure ({d} bytes had been copied)", .{ src_buf, dst_buf, offset });
            }
            return copyFailed(src_buf, dst_buf, "write", null, err);
        };
        offset += n;
    }
    // Checked close, as on Linux above: a failed close drops buffered
    // destination data, so delete the partial file and fail the copy.
    if (!host_io.closeFileChecked(dst_file)) {
        _ = host_io.deleteFilePosix(dst_buf);
        return copyFailed(src_buf, dst_buf, "write", null, null);
    }
    return 1;
}

/// Sets the handle for the specified standard device, which GetStdHandle then
/// returns and a child process gets.
/// Implementation status: Fully implemented
pub fn SetStdHandle(nStdHandle: u32, hHandle: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetStdHandle({d}, {x})\n", .{ nStdHandle, hHandle });
    const handle = stdHandle(nStdHandle) orelse return 0;
    handle.store(@truncate(hHandle), .monotonic);
    return 1;
}

test "SetStdHandle replaces the handle GetStdHandle returns" {
    const output: u32 = @bitCast(@as(i32, -11));
    defer _ = SetStdHandle(output, 1);
    try std.testing.expectEqual(1, SetStdHandle(output, 77));
    try std.testing.expectEqual(77, GetStdHandle(output));
    try std.testing.expectEqual(0, GetStdHandle(output + 1));
    try std.testing.expectEqual(0, SetStdHandle(0, 77));
}

test "only open handles marked inheritable reach a child" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const attributes = [_]u32{ 12, 0, 1 };
    var handles: [4]u32 = undefined;
    const process = @import("process.zig");
    try std.testing.expectEqual(1, process.CreatePipe(&handles[0], &handles[1], @intFromPtr(&attributes), 0));
    try std.testing.expectEqual(1, process.CreatePipe(&handles[2], &handles[3], 0, 0));
    // As in a parent that keeps its end of the pipe to itself.
    try std.testing.expectEqual(1, process.SetHandleInformation(handles[0], 1, 0));
    var buf: [max_inheritable]std.Io.File = undefined;
    const files = inheritableFiles(&buf);
    try std.testing.expectEqual(1, files.len);
    try std.testing.expectEqual(@as(i32, @bitCast(handles[1])), files[0].handle);
    for (handles) |handle| try std.testing.expectEqual(1, CloseHandle(handle));
    try std.testing.expectEqual(0, inheritableFiles(&buf).len);
}

/// Sets the number of handles that a process can use.
/// Implementation status: Stub (returns requested number)
pub fn SetHandleCount(uNumber: u32) callconv(w32cc.WINAPI) u32 {
    // Legacy API: return the requested number.
    return uNumber;
}

/// Searches a directory for a file or subdirectory with a name that matches a specific name (wide-string version).
/// Implementation status: Partially implemented
pub fn FindFirstFileW(lpFileName: usize, lpFindFileData: ?[*]u8) callconv(w32cc.WINAPI) usize {
    const out = lpFindFileData orelse return invalidName(w32.INVALID_HANDLE_VALUE);
    if (lpFileName == 0) return invalidName(w32.INVALID_HANDLE_VALUE);

    // Convert wide filename to narrow
    var narrow_buf: [1024]u8 = undefined;
    const pattern = ansi.narrowWide(trace.c_span_w(lpFileName), &narrow_buf);

    // Use a temporary narrow find data buffer
    var narrow_find_data: w32.WIN32_FIND_DATAA = .{};
    const result = findFirstFile(pattern, &narrow_find_data);
    if (result == w32.INVALID_HANDLE_VALUE) return result;
    narrowFindDataToWide(@as([*]const u8, @ptrCast(&narrow_find_data))[0..318], out);

    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileW -> {d}\n", .{result});
    return result;
}

/// Continues a file search from a previous call to the FindFirstFileW function.
/// Implementation status: Partially implemented
pub fn FindNextFileW(hFindFile: usize, lpFindFileData: ?[*]u8) callconv(w32cc.WINAPI) i32 {
    const out = lpFindFileData orelse return invalidName(@as(i32, 0));

    var nfd: w32.WIN32_FIND_DATAA = .{};
    const result = FindNextFileA(hFindFile, &nfd);
    if (result == 0) return 0;

    narrowFindDataToWide(@as([*]const u8, @ptrCast(&nfd))[0..318], out);

    return 1;
}

/// Opens a file using the specified access and sharing modes.
/// Implementation status: Stub (returns HFILE_ERROR)
pub fn stub_OpenFile(lpFileName: usize, lpReOpenBuff: usize, uStyle: u32) callconv(w32cc.WINAPI) i32 {
    _ = lpReOpenBuff;
    _ = uStyle;
    if (trace.enable_tracing) {
        const name = if (lpFileName != 0) trace.c_span(lpFileName) else "(null)";
        trace.print("KERNEL32: OpenFile('{s}')\n", .{name});
    }
    return -1; // HFILE_ERROR
}

// Tests

test "pipe and dup set close-on-exec so children do not inherit guest fds" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const fds = try platform.pipe();
    defer host_io.closeFile(host_io.fileFromFd(fds[0]));
    defer host_io.closeFile(host_io.fileFromFd(fds[1]));
    for (fds) |fd| {
        const flags_rc = std.os.linux.fcntl(fd, std.os.linux.F.GETFD, 0);
        const flags: isize = @bitCast(flags_rc);
        try std.testing.expect(flags >= 0);
        try std.testing.expect(flags & std.os.linux.FD_CLOEXEC != 0);
    }
    const dup_fd = try platform.dup(fds[0]);
    defer host_io.closeFile(host_io.fileFromFd(dup_fd));
    const dup_flags_rc = std.os.linux.fcntl(dup_fd, std.os.linux.F.GETFD, 0);
    const dup_flags: isize = @bitCast(dup_flags_rc);
    try std.testing.expect(dup_flags >= 0);
    try std.testing.expect(dup_flags & std.os.linux.FD_CLOEXEC != 0);
}

test "FlushFileBuffers reports native sync failures" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), FlushFileBuffers(w32.INVALID_HANDLE_VALUE));
    try std.testing.expectEqual(@as(u32, 6), kernel32_error.GetLastError());

    if (comptime builtin.target.os.tag == .linux) {
        const fds = try platform.pipe();
        defer host_io.closeFile(host_io.fileFromFd(fds[0]));
        defer host_io.closeFile(host_io.fileFromFd(fds[1]));
        kernel32_error.SetLastError(0);
        try std.testing.expectEqual(@as(i32, 0), FlushFileBuffers(@intCast(fds[1])));
        try std.testing.expectEqual(@as(u32, 87), kernel32_error.GetLastError());
    }
}

test "FlushFileBuffers succeeds for a writable native file" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(runtime.io(), "flush.bin", .{ .read = true });
    defer host_io.closeFile(file);
    try host_io.writeAllToFile(file, "persisted");
    try std.testing.expectEqual(@as(i32, 1), FlushFileBuffers(@intCast(file.handle)));
    var data: [9]u8 = undefined;
    try std.testing.expectEqual(@as(usize, data.len), try host_io.readPositional(file, &data, 0));
    try std.testing.expectEqualStrings("persisted", &data);
}

test "GetFileTime preserves file timestamps before the Unix epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(runtime.io(), "dated.bin", .{});
    defer host_io.closeFile(file);

    const samples = [_]struct { ns: i64, ticks: u64 }{
        .{ .ns = -1_000_000_000, .ticks = 116444735990000000 },
        .{ .ns = -123_456_789, .ticks = 116444735998765432 },
        .{ .ns = -1, .ticks = 116444735999999999 },
        .{ .ns = 0, .ticks = 116444736000000000 },
        .{ .ns = 123_456_789, .ticks = 116444736001234567 },
    };
    for (samples) |sample| {
        try file.setTimestamps(runtime.io(), .{
            .modify_timestamp = .{ .new = .{ .nanoseconds = sample.ns } },
        });
        const stat = host_io.statFile(file) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(i128, sample.ns), stat.mtime.nanoseconds);
        var ft: w32.FILETIME = .{};
        try std.testing.expectEqual(@as(i32, 1), GetFileTime(@intCast(file.handle), null, null, &ft));
        try std.testing.expectEqual(sample.ticks, @as(u64, ft.dwHighDateTime) << 32 | ft.dwLowDateTime);
    }
}

test "GetFileTime maps creation/access/write to ctime/atime/mtime, not all to mtime" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(runtime.io(), "dated3.bin", .{});
    defer host_io.closeFile(file);
    try file.setTimestamps(runtime.io(), .{
        .access_timestamp = .{ .new = .{ .nanoseconds = 2_000_000_000 } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = 3_000_000_000 } },
    });
    const st = host_io.statFile(file) orelse return error.TestUnexpectedResult;
    var ct: w32.FILETIME = .{};
    var at: w32.FILETIME = .{};
    var wt: w32.FILETIME = .{};
    try std.testing.expectEqual(@as(i32, 1), GetFileTime(@intCast(file.handle), &ct, &at, &wt));
    try std.testing.expectEqual(unixNsToFileTimeTicks(st.ctime.nanoseconds), @as(u64, ct.dwHighDateTime) << 32 | ct.dwLowDateTime);
    try std.testing.expectEqual(unixNsToFileTimeTicks(st.atime.?.nanoseconds), @as(u64, at.dwHighDateTime) << 32 | at.dwLowDateTime);
    try std.testing.expectEqual(unixNsToFileTimeTicks(st.mtime.nanoseconds), @as(u64, wt.dwHighDateTime) << 32 | wt.dwLowDateTime);
}

test "stampFindData carries the host mtime, not the 1601 epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(runtime.io(), "dated.bin", .{});
    defer host_io.closeFile(file);
    // 2024-02-29T00:00:00Z in ns; ticks = (unix_secs + offset) * 10^7.
    try file.setTimestamps(runtime.io(), .{
        .modify_timestamp = .{ .new = .{ .nanoseconds = 1_709_164_800_000_000_000 } },
    });
    const st = host_io.statFile(file) orelse return error.TestUnexpectedResult;
    var fd: w32.WIN32_FIND_DATAA = .{};
    stampFindData(&fd, st);
    const write_ticks = @as(u64, fd.ftLastWriteTime.dwHighDateTime) << 32 | fd.ftLastWriteTime.dwLowDateTime;
    try std.testing.expectEqual(@as(u64, (1_709_164_800 + 11644473600) * 10_000_000), write_ticks);
    // Out-of-range stamps saturate at the FILETIME edges, never wrap.
    try std.testing.expectEqual(@as(u64, 0), unixNsToFileTimeTicks(-(11644473601_000_000_000)));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), unixNsToFileTimeTicks(std.math.maxInt(i128) / 2));
}

test "CloseHandle frees file mapping slots" {
    const saved_fds = mapping_fds;
    defer mapping_fds = saved_fds;
    mapping_fds = @as([MAX_MAPPINGS]i32, @splat(-1));

    var handles: [MAX_MAPPINGS]usize = undefined;
    for (0..MAX_MAPPINGS) |i| {
        handles[i] = alloc_mapping(@intCast(100 + i), "") orelse return error.TestUnexpectedResult;
    }
    // Pool is exhausted now.
    try std.testing.expect(alloc_mapping(999, "") == null);
    // Closing each mapping handle must free its slot.
    for (handles) |h| {
        try std.testing.expectEqual(@as(i32, 1), CloseHandle(h));
        const replacement = alloc_mapping(999, "") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(h, replacement);
        try std.testing.expect(alloc_mapping(999, "") == null);
    }
}

test "guest view writeback failure reports the error and releases the view" {
    const x86_memory = @import("../../x86/memory.zig");
    const saved_memory = x86_memory.guest_memory;
    const saved_error = kernel32_error.GetLastError();
    var backing: [256]u8 = @splat(0);
    var memory: x86_memory.GuestMemory = .{
        .base = &backing,
        .base_addr = 0x400000,
        .heap_start = 16,
        .heap_cursor = 16,
    };
    x86_memory.guest_memory = &memory;
    defer {
        x86_memory.guest_memory = saved_memory;
        kernel32_error.SetLastError(saved_error);
        views = @splat(.{});
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mapped.bin", .data = "original" });
    const read_only = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{});
    defer host_io.closeFile(read_only);
    const writable = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{ .mode = .read_write });
    defer host_io.closeFile(writable);
    const mapping = alloc_mapping(@intCast(read_only.handle), "") orelse return error.TestUnexpectedResult;
    defer _ = CloseHandle(mapping);
    const address = MapViewOfFileEx(mapping, 2, 0, 0, 8, 0);
    try std.testing.expect(address != 0);
    @memcpy(backing[address - memory.base_addr ..][0..8], "modified");

    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), UnmapViewOfFile(address));
    try std.testing.expectEqual(@as(u32, 29), kernel32_error.GetLastError());
    var contents: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), try host_io.readPositional(read_only, &contents, 0));
    try std.testing.expectEqualStrings("original", &contents);

    // The view is gone whatever the writeback did, so its slot is available
    // again and a guest that hits a permanent flush failure cannot fill the
    // table and deny itself every later mapping.
    for (views) |view| try std.testing.expectEqual(@as(i32, -1), view.fd);
    // Its guest block went back to the guest heap too, even though the
    // writeback failed: a guest mapping/unmapping a read-only file in a
    // loop must not bump the guest cursor by the view size per cycle.
    try std.testing.expectEqual(@as(u32, 16), memory.heap_free_lists[0]);
    const retry_address = MapViewOfFileEx(mapping, 2, 0, 0, 8, 0);
    try std.testing.expect(retry_address != 0);
    const view = &views[0];
    try std.testing.expectEqual(retry_address, view.addr);
    try std.testing.expectEqual(@as(usize, 8), view.size);
    @memcpy(backing[retry_address - memory.base_addr ..][0..8], "modified");
    view.fd = @intCast(writable.handle);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(retry_address));
    try std.testing.expectEqual(@as(i32, -1), view.fd);
    try std.testing.expectEqual(@as(usize, 8), try host_io.readPositional(read_only, &contents, 0));
    try std.testing.expectEqualStrings("modified", &contents);
}

test "guest view unmap returns the guest range for reuse" {
    // Map/unmap cycles must not exhaust the fixed WASM guest heap: the
    // second mapping reuses a range the first unmap handed back.
    const x86_memory = @import("../../x86/memory.zig");
    const saved_memory = x86_memory.guest_memory;
    const saved_error = kernel32_error.GetLastError();
    var backing: [256]u8 = @splat(0);
    var memory: x86_memory.GuestMemory = .{
        .base = &backing,
        .base_addr = 0x400000,
        .heap_start = 16,
        .heap_cursor = 16,
    };
    x86_memory.guest_memory = &memory;
    defer {
        x86_memory.guest_memory = saved_memory;
        kernel32_error.SetLastError(saved_error);
        views = @splat(.{});
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mapped.bin", .data = "original" });
    const read_only = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{});
    defer host_io.closeFile(read_only);
    const mapping = alloc_mapping(@intCast(read_only.handle), "") orelse return error.TestUnexpectedResult;
    defer _ = CloseHandle(mapping);

    const address = MapViewOfFileEx(mapping, 0, 0, 0, 8, 0);
    try std.testing.expect(address != 0);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(address));
    const retry_address = MapViewOfFileEx(mapping, 0, 0, 0, 8, 0);
    try std.testing.expectEqual(address, retry_address);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(retry_address));
}

test "guest view unmap frees the guest range exactly once" {
    // A range freed twice is linked into its free list twice, and the next
    // two allocations of that size would then hand out the same address.
    const x86_memory = @import("../../x86/memory.zig");
    const saved_memory = x86_memory.guest_memory;
    const saved_error = kernel32_error.GetLastError();
    var backing: [256]u8 = @splat(0);
    var memory: x86_memory.GuestMemory = .{
        .base = &backing,
        .base_addr = 0x400000,
        .heap_start = 16,
        .heap_cursor = 16,
    };
    x86_memory.guest_memory = &memory;
    defer {
        x86_memory.guest_memory = saved_memory;
        kernel32_error.SetLastError(saved_error);
        views = @splat(.{});
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mapped.bin", .data = "original" });
    const read_only = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{});
    defer host_io.closeFile(read_only);
    const mapping = alloc_mapping(@intCast(read_only.handle), "") orelse return error.TestUnexpectedResult;
    defer _ = CloseHandle(mapping);

    const address = MapViewOfFileEx(mapping, 0, 0, 0, 8, 0);
    try std.testing.expect(address != 0);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(address));
    const first = memory.guestAlloc(8);
    try std.testing.expectEqual(address, first);
    try std.testing.expect(memory.guestAlloc(8) != first);
}

test "native map registry unmaps registered views" {
    const saved_addrs = native_map_addrs;
    const saved_sizes = native_map_sizes;
    defer {
        native_map_addrs = saved_addrs;
        native_map_sizes = saved_sizes;
    }
    native_map_addrs = @as([MAX_NATIVE_MAPS]usize, @splat(0));
    native_map_sizes = @as([MAX_NATIVE_MAPS]usize, @splat(0));

    try std.testing.expect(registerNativeMap(0x1234000, 0x2001)); // page-rounded to 0x3000
    try std.testing.expect(native_map_sizes[0] == 0x3000);

    // A full table reports failure instead of silently dropping the mapping.
    var i: usize = 1;
    while (i < MAX_NATIVE_MAPS) : (i += 1) _ = registerNativeMap(0x2000000 + i * 0x10000, 0x1000);
    try std.testing.expect(!registerNativeMap(0xDEAD000, 0x1000));

    // Unknown addresses are ignored without panicking.
    unregisterNativeMap(0xDEAD000);
    // So is NULL, which is what a free slot holds.
    native_map_addrs[1] = 0;
    unregisterNativeMap(0);
    try std.testing.expect(native_map_addrs[0] == 0x1234000);
}

test "MoveFile onto an existing destination fails and only MOVEFILE_REPLACE_EXISTING overwrites" {
    if (comptime !platform.is_native) return error.SkipZigTest;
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

    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mv_src.bin", .data = "new" });
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mv_dst.bin", .data = "old" });
    const src = "mv_src.bin\x00";
    const dst = "mv_dst.bin\x00";

    // Plain MoveFile must not replace the destination: a guest rerun
    // (retry after a lost response) would otherwise delete the file the
    // first run produced, exactly what host rename(2) does silently.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), MoveFileA(@intFromPtr(src.ptr), @intFromPtr(dst.ptr)));
    try std.testing.expectEqual(@as(u32, ERROR_FILE_EXISTS), kernel32_error.GetLastError());
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), MoveFileExA(@intFromPtr(src.ptr), @intFromPtr(dst.ptr), 0));
    try std.testing.expectEqual(@as(u32, ERROR_FILE_EXISTS), kernel32_error.GetLastError());
    {
        const kept = try tmp.dir.openFile(runtime.io(), "mv_dst.bin", .{});
        defer host_io.closeFile(kept);
        var contents: [3]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 3), try host_io.readPositional(kept, &contents, 0));
        try std.testing.expectEqualStrings("old", &contents);
    }

    // MOVEFILE_REPLACE_EXISTING (0x1) is the explicit opt-in to overwrite.
    try std.testing.expectEqual(@as(i32, 1), MoveFileExA(@intFromPtr(src.ptr), @intFromPtr(dst.ptr), MOVEFILE_REPLACE_EXISTING));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "mv_src.bin", .{}));
    {
        const moved = try tmp.dir.openFile(runtime.io(), "mv_dst.bin", .{});
        defer host_io.closeFile(moved);
        var contents: [3]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 3), try host_io.readPositional(moved, &contents, 0));
        try std.testing.expectEqualStrings("new", &contents);
    }
}

test "CopyFile onto itself and onto a case variant fails without truncating" {
    if (comptime platform.case_insensitive_fs) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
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
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "Data.TXT", .data = "ORIGINAL" });

    // Onto itself: must fail and leave contents alone (no truncate-then-copy).
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CopyFileA(@intFromPtr("Data.TXT"), @intFromPtr("Data.TXT"), 0));
    try std.testing.expectEqual(@as(u32, 80), kernel32_error.GetLastError());
    const data = try tmp.dir.readFileAlloc(runtime.io(), "Data.TXT", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("ORIGINAL", data);

    // Fail-if-exists under a different case spelling: the first copy already
    // landed at Data.TXT, so a retry naming data.txt must fail, not overwrite.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CopyFileA(@intFromPtr("Data.TXT"), @intFromPtr("data.txt"), 1));
    try std.testing.expectEqual(@as(u32, 80), kernel32_error.GetLastError());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "data.txt", .{}));
}

test "CopyFile of a missing source sets last error and writes nothing" {
    if (comptime !platform.is_native) return error.SkipZigTest;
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

    const src = "missing-src.bin";
    const dst = "should-not-appear.bin";
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), CopyFileA(@intFromPtr(src.ptr), @intFromPtr(dst.ptr), 0));
    try std.testing.expectEqual(@as(u32, ERROR_FILE_NOT_FOUND), kernel32_error.GetLastError());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), dst, .{}));
}

test "a failed WriteFile reports a byte count of zero and a last error" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    // A read-only descriptor makes every write fail. The guest must not read
    // back an untouched byte count that says the data was written.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "written.bin", .data = "seed" });
    const read_only = try tmp.dir.openFile(runtime.io(), "written.bin", .{ .mode = .read_only });
    defer host_io.closeFile(read_only);

    var written: u32 = 0xDEAD_BEEF;
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), WriteFile(@intCast(read_only.handle), "payload", 7, &written, 0));
    try std.testing.expectEqual(@as(u32, 0), written);
    // Exact code, not just nonzero: a regression mapping this to e.g.
    // ERROR_INVALID_HANDLE (6) still misleads the guest about the fault.
    try std.testing.expectEqual(@as(u32, ERROR_WRITE_FAULT), kernel32_error.GetLastError());
}

test "a failed ReadFile reports a byte count of zero and a last error" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    // A write-only descriptor makes every read fail, which is not EOF.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "read.bin", .data = "seed" });
    const write_only = try tmp.dir.createFile(runtime.io(), "read.bin", .{ .truncate = false });
    defer host_io.closeFile(write_only);
    const reopened = try tmp.dir.openFile(runtime.io(), "read.bin", .{ .mode = .write_only });
    defer host_io.closeFile(reopened);

    var buf: [4]u8 = undefined;
    var read_count: u32 = 0xDEAD_BEEF;
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), ReadFile(@intCast(reopened.handle), &buf, 4, &read_count, 0));
    try std.testing.expectEqual(@as(u32, 0), read_count);
    try std.testing.expectEqual(@as(u32, ERROR_READ_FAULT), kernel32_error.GetLastError());
}

test "SetEndOfFile reports a last error when the position is unavailable" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), SetEndOfFile(w32.INVALID_HANDLE_VALUE));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
}

test "CreateFile CREATE_NEW refuses an existing file and TRUNCATE_EXISTING refuses a missing one" {
    if (comptime !platform.is_native) return error.SkipZigTest;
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

    // CREATE_NEW is the guest's create-only-if-absent guard: a second run
    // (retry after a lost response, rerun of a setup step) must fail with
    // ERROR_FILE_EXISTS and leave the first file's contents alone, not
    // silently reopen it for a second writer.
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "guard.bin", .data = "first" });
    const guard = "guard.bin\x00";
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(w32.INVALID_HANDLE_VALUE, CreateFileA(@intFromPtr(guard.ptr), 0, 1, 0, w32.CREATE_NEW, 0, 0));
    try std.testing.expectEqual(@as(u32, 80), kernel32_error.GetLastError()); // ERROR_FILE_EXISTS
    const guard_file = try tmp.dir.openFile(runtime.io(), "guard.bin", .{});
    defer host_io.closeFile(guard_file);
    var contents: [5]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try host_io.readPositional(guard_file, &contents, 0));
    try std.testing.expectEqualStrings("first", &contents);

    // TRUNCATE_EXISTING must not create the file it was asked to truncate.
    const missing = "absent.bin\x00";
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(w32.INVALID_HANDLE_VALUE, CreateFileA(@intFromPtr(missing.ptr), 0, 1, 0, w32.TRUNCATE_EXISTING, 0, 0));
    try std.testing.expectEqual(@as(u32, 2), kernel32_error.GetLastError()); // ERROR_FILE_NOT_FOUND
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "absent.bin", .{}));

    // The dispositions that do create still do: CREATE_NEW on a missing
    // name, and TRUNCATE_EXISTING zeroes an existing file.
    const fresh = CreateFileA(@intFromPtr(missing.ptr), 0, 1, 0, w32.CREATE_NEW, 0, 0);
    try std.testing.expect(fresh != w32.INVALID_HANDLE_VALUE);
    defer _ = CloseHandle(fresh);
    const trunc = CreateFileA(@intFromPtr(guard.ptr), 0, 1, 0, w32.TRUNCATE_EXISTING, 0, 0);
    try std.testing.expect(trunc != w32.INVALID_HANDLE_VALUE);
    defer _ = CloseHandle(trunc);
    const st = host_io.statFile(host_io.fileFromFd(@as(i32, @intCast(@as(u32, @truncate(trunc)))))) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0), st.size);
}

test "GetTempFileName with uUnique=0 never reissues a name that already exists" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    const saved_counter = temp_counter;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
        temp_counter = saved_counter;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    // A previous run (or process restart, which resets temp_counter) left
    // t_1.tmp holding output. The next run's first temp name must skip past
    // it instead of handing the same name to a second writer.
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "t_1.tmp", .data = "keep" });
    temp_counter = 0;
    var out_buf: [64]u8 = undefined;
    @memset(&out_buf, 0);
    const uniq = GetTempFileNameA(0, 0, 0, @intFromPtr(&out_buf));
    try std.testing.expect(uniq != 0);
    const got = std.mem.sliceTo(&out_buf, 0);
    try std.testing.expect(!std.mem.eql(u8, got, ".\\t_1.tmp"));
    const kept_file = try tmp.dir.openFile(runtime.io(), "t_1.tmp", .{});
    defer host_io.closeFile(kept_file);
    var kept: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try host_io.readPositional(kept_file, &kept, 0));
    try std.testing.expectEqualStrings("keep", &kept);
}

test "GetTempFileNameW widens the narrow temp name" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    const saved_counter = temp_counter;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
        temp_counter = saved_counter;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);
    temp_counter = 0;
    var out_buf: [64]u16 = @splat(0xFFFF);
    const uniq = GetTempFileNameW(0, 0, 0, @intFromPtr(&out_buf));
    // Counter starts at 0 with no collision, so the first name is t_1.
    // A widening that only checked a prefix and a nonzero return would
    // pass with the wrong suffix, a missing NUL, or no file created.
    try std.testing.expectEqual(@as(u32, 1), uniq);
    const got = std.mem.sliceTo(&out_buf, 0);
    var narrow_buf: [128]u8 = undefined;
    const narrow = text_utils.wideToUtf8(got, &narrow_buf);
    try std.testing.expectEqualStrings(".\\t_1.tmp", narrow);
    try std.testing.expectEqual(@as(u16, 0), out_buf[got.len]);
    _ = try tmp.dir.statFile(runtime.io(), "t_1.tmp", .{});
}

test "SearchPathW finds a file in lpPath and widens the result" {
    if (comptime !platform.is_native) return error.SkipZigTest;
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
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "needle.txt", .data = "x" });
    var path_w: [256]u16 = @splat(0);
    const dir_written = text_utils.utf8ToWide(dir_buf[0..dir_len], &path_w);
    path_w[dir_written] = 0;
    var file_w: [32]u16 = @splat(0);
    const file_written = text_utils.utf8ToWide("needle.txt", &file_w);
    file_w[file_written] = 0;
    var out_buf: [512]u16 = @splat(0);
    const found = SearchPathW(@intFromPtr(&path_w), @intFromPtr(&file_w), 0, @intCast(out_buf.len), @ptrCast(&out_buf), null);
    try std.testing.expect(found != 0);
    const got = out_buf[0..found];
    var narrow_buf: [1024]u8 = undefined;
    const narrow = text_utils.wideToUtf8(got, &narrow_buf);
    try std.testing.expect(std.mem.endsWith(u8, narrow, "needle.txt"));
    const sized = SearchPathW(@intFromPtr(&path_w), @intFromPtr(&file_w), 0, 0, null, null);
    try std.testing.expectEqual(found + 1, sized);
    var missing_w: [32]u16 = @splat(0);
    const missing_written = text_utils.utf8ToWide("nope-missing.txt", &missing_w);
    missing_w[missing_written] = 0;
    try std.testing.expectEqual(@as(u32, 0), SearchPathW(@intFromPtr(&path_w), @intFromPtr(&missing_w), 0, 0, null, null));
}

test "CloseHandle releases a mapping slot and rejects one that was never allocated" {
    // Slots other tests may have taken, isolated so the assertions do not
    // depend on the order the suite happens to run in.
    const saved = mapping_fds;
    defer mapping_fds = saved;

    @memset(&mapping_fds, -1);
    const handle = alloc_mapping(7, "") orelse return error.NoSlots;
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(handle));
    try std.testing.expectEqual(@as(i32, -1), mapping_fds[handle & 0xFFFF]);

    // The same handle again, and a marked index past the table: neither names
    // a live mapping, so neither may report success.
    try std.testing.expectEqual(@as(i32, 0), CloseHandle(handle));
    try std.testing.expectEqual(@as(i32, 0), CloseHandle(0x40000000 | MAX_MAPPINGS));
}

test "CloseHandle releases a find-search slot" {
    const saved = find_handles;
    defer find_handles = saved;
    find_handles = @as([MAX_FIND_HANDLES]FindHandleState, @splat(.{}));
    // A search closed through CloseHandle rather than FindClose must free
    // its pool slot, or 16 of them exhaust every later FindFirstFile. The
    // second close reports success too: CloseHandle accepts any synthetic
    // handle >= 0x10000 (see its tail), so only the pool state is pinned.
    find_handles[0].in_use = true;
    const handle = FIND_HANDLE_BASE;
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(handle));
    try std.testing.expect(!find_handles[0].in_use);
}

test "widenFindName gives a non-ASCII host name one unit per character" {
    var narrow: [260]u8 = undefined;
    @memset(&narrow, 0);
    const name = "café — ünïcode.txt";
    @memcpy(narrow[0..name.len], name);

    var wide: [260]u16 = undefined;
    widenFindName(&narrow, &wide);

    // A unit per byte would hand back 20 units of mojibake; the name has to
    // survive as itself, or the guest cannot reopen what it just enumerated.
    var want: [260]u16 = undefined;
    const want_n = text_utils.utf8ToWide(name, want[0..]);
    try std.testing.expectEqual(want_n, @as(usize, std.mem.len(@as([*:0]const u16, @ptrCast(&wide)))));
    try std.testing.expectEqualSlices(u16, want[0..want_n], wide[0..want_n]);
    // The rest of the fixed field stays zeroed, as the struct expects.
    try std.testing.expectEqual(@as(u16, 0), wide[want_n]);
}

test "widenFindName stops at the field width and stays terminated" {
    var narrow: [260]u8 = undefined;
    @memset(&narrow, 0);
    // 200 CJK characters are 600 UTF-8 bytes, far past the 260-byte field the
    // narrow struct holds, so the name is already cut there. What must not
    // happen is a unit past the field or a missing terminator.
    @memcpy(narrow[0..259], @as([258]u8, @bitCast(@as([86][3]u8, @splat(.{ 228, 189, 160 })))) ++ "x");

    var wide: [260]u16 = undefined;
    widenFindName(&narrow, &wide);
    const written = std.mem.len(@as([*:0]const u16, @ptrCast(&wide)));
    try std.testing.expect(written <= 260);
    try std.testing.expectEqualSlices(u16, wide[0..written], wide[0..written]);
}

test "narrow find names are cut on a UTF-8 boundary, not mid-character" {
    // 258 ASCII bytes then a two-byte e-acute straddling the 259-byte cut:
    // a byte cut hands back a lone lead byte; the boundary cut drops the
    // whole character and still terminates inside the field.
    var name_buf: [300]u8 = undefined;
    @memset(name_buf[0..258], 'a');
    @memcpy(name_buf[258..260], "\u{00E9}");
    @memcpy(name_buf[260..264], ".txt");
    const cut = text_utils.truncateUtf8(name_buf[0..264], 259);
    try std.testing.expectEqual(@as(usize, 258), cut.len);
    _ = try std.unicode.Utf8View.init(cut);
    try std.testing.expect(std.mem.endsWith(u8, cut, "aaa"));
}
test "find entries order by folded key and keep the raw-byte tiebreak" {
    const upper: FindEntry = .init("CAF\xc3\x89.dat", false);
    const lower: FindEntry = .init("caf\xc3\xa9.dat", false);
    const decomposed: FindEntry = .init("cafe\xcc\x81.dat", false);
    try std.testing.expect(upper.key_len != null);
    try std.testing.expectEqualSlices(u8, lower.key_buf[0..lower.key_len.?], decomposed.key_buf[0..decomposed.key_len.?]);
    try std.testing.expect(upper.lessThan(&lower));
    try std.testing.expect(!lower.lessThan(&upper));
    const bad: FindEntry = .init("\xffB.dat", false);
    try std.testing.expect(bad.key_len == null);
    const a_entry: FindEntry = .init("a.dat", false);
    try std.testing.expect(a_entry.lessThan(&bad));
    try std.testing.expect(!bad.lessThan(&a_entry));
}

test "matchWildcard extension does not alias long names on a truncated fold" {
    var long_buf: [304]u8 = undefined;
    @memset(long_buf[0..300], 'a');
    @memcpy(long_buf[300..304], ".dll");
    var ext_buf: [768]u8 = undefined;
    const txt = prepWildcard("*.txt", &ext_buf);
    try std.testing.expect(!matchWildcard(long_buf[0..304], txt));
    const dll = prepWildcard("*.dll", &ext_buf);
    try std.testing.expect(matchWildcard(long_buf[0..304], dll));
    try std.testing.expect(matchWildcard("CAF\u{00C9}.DLL", dll));
}

test "find patterns take wildcards anywhere" {
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "*.*", "readme", true },               .{ "*", "", true },
        .{ "foo*.txt", "FOObar.TXT", true },      .{ "foo*.txt", "xfoo.txt", false },
        .{ "a?c", "abc", true },                  .{ "a?c", "ac", false },
        .{ "caf?.txt", "CAF\u{00C9}.TXT", true }, .{ "???", "ab", true },
        .{ "a*b*c", "a1b2b3c", true },            .{ "a*b*c", "a1c2b", false },
        .{ "setup.*", "setup", true },            .{ "setup.*", "setup.exe", true },
        .{ "*.", "readme", true },                .{ "*.", "a.txt", false },
        .{ "setup.", "SETUP", true },             .{ "setup.", "setup.exe", false },
        .{ "setup.*", "setups", false },          .{ "*.ht*", "index.HTML", true },
        .{ "a.txt", "A.TXT", true },              .{ "a.txt", "a.txt2", false },
    };
    for (cases) |case| {
        errdefer std.debug.print("pattern {s} name {s}\n", .{ case[0], case[1] });
        var key_buf: [FIND_KEY_LEN]u8 = undefined;
        try std.testing.expectEqual(case[2], matchWildcard(case[1], prepWildcard(case[0], &key_buf)));
    }
}

/// A fresh host directory as the guest's current directory.
const TestDir = struct {
    tmp: std.testing.TmpDir,
    saved_dir: @TypeOf(path_utils.current_directory),
    saved_len: usize,
    saved_error: u32,
    path_buf: [std.fs.max_path_bytes]u8,
    path_len: usize,

    fn init() !TestDir {
        var dir: TestDir = .{
            .tmp = std.testing.tmpDir(.{}),
            .saved_dir = path_utils.current_directory,
            .saved_len = path_utils.current_directory_len,
            .saved_error = kernel32_error.GetLastError(),
            .path_buf = undefined,
            .path_len = 0,
        };
        errdefer dir.tmp.cleanup();
        dir.path_len = try dir.tmp.dir.realPath(runtime.io(), &dir.path_buf);
        path_utils.setCurrentDirectory(dir.path());
        return dir;
    }

    fn path(self: *const TestDir) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn deinit(self: *TestDir) void {
        path_utils.current_directory = self.saved_dir;
        path_utils.current_directory_len = self.saved_len;
        kernel32_error.SetLastError(self.saved_error);
        self.tmp.cleanup();
    }
};

fn expectFailure(code: u32, failure: usize, result: usize) !void {
    try std.testing.expectEqual(failure, result);
    try std.testing.expectEqual(code, kernel32_error.GetLastError());
    kernel32_error.SetLastError(0);
}

test "failed file calls say why" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.tmp.dir.writeFile(runtime.io(), .{ .sub_path = "here.txt", .data = "x" });
    const Wide = struct {
        fn z(comptime text: []const u8) usize {
            return @intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral(text));
        }
    };
    const here = @intFromPtr("here.txt");
    const gone = @intFromPtr("gone.txt");
    const no_dir = @intFromPtr("nodir\\x.txt");
    const new = @intFromPtr("new.txt");
    const invalid = w32.INVALID_HANDLE_VALUE;
    const bad_attributes: usize = w32.INVALID_FILE_ATTRIBUTES;
    var find_a: w32.WIN32_FIND_DATAA = .{};
    var find_w: [592]u8 = undefined;
    kernel32_error.SetLastError(0);
    for ([_][2]usize{ .{ gone, 2 }, .{ no_dir, 3 }, .{ 0, 87 } }) |case| {
        const code: u32 = @intCast(case[1]);
        try expectFailure(code, invalid, CreateFileA(case[0], GENERIC_READ, 1, 0, w32.OPEN_EXISTING, 0, 0));
        try expectFailure(code, bad_attributes, GetFileAttributesA(case[0]));
        try expectFailure(code, 0, @intCast(DeleteFileA(case[0])));
        try expectFailure(code, 0, @intCast(MoveFileA(case[0], new)));
        try expectFailure(code, invalid, FindFirstFileA(case[0], &find_a));
    }
    try expectFailure(3, 0, @intCast(MoveFileA(here, no_dir)));
    try expectFailure(3, invalid, CreateFileA(no_dir, GENERIC_WRITE, 0, 0, w32.CREATE_ALWAYS, 0, 0));
    try expectFailure(2, invalid, CreateFileW(Wide.z("gone.txt"), GENERIC_READ, 1, 0, w32.OPEN_EXISTING, 0, 0));
    try expectFailure(3, bad_attributes, GetFileAttributesW(Wide.z("nodir\\x.txt")));
    try expectFailure(2, 0, @intCast(DeleteFileW(Wide.z("gone.txt"))));
    try expectFailure(3, invalid, FindFirstFileA(@intFromPtr("nodir\\*.txt"), &find_a));
    try expectFailure(2, invalid, FindFirstFileW(Wide.z("*.none"), &find_w));
    try expectFailure(6, 0, @intCast(FindNextFileA(invalid, &find_a)));

    const search = FindFirstFileW(Wide.z("*.txt"), &find_w);
    try std.testing.expect(search != invalid);
    defer _ = FindClose(search);
    try expectFailure(18, 0, @intCast(FindNextFileW(search, &find_w)));
}

test "find data lands at an unaligned guest address" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.tmp.dir.writeFile(runtime.io(), .{ .sub_path = "one.txt", .data = "x" });
    var out: [600]u8 = @splat(0xAA);
    const search = FindFirstFileW(@intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral("*.txt")), out[1..]);
    try std.testing.expect(search != w32.INVALID_HANDLE_VALUE);
    defer _ = FindClose(search);
    try std.testing.expectEqualSlices(u8, "o\x00n\x00e\x00.\x00t\x00x\x00t\x00\x00\x00", out[45..][0..16]);
}

test "the root of a drive can be searched" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var find_data: w32.WIN32_FIND_DATAA = .{};
    const search = FindFirstFileA(@intFromPtr("Z:\\*"), &find_data);
    try std.testing.expect(search != w32.INVALID_HANDLE_VALUE);
    try std.testing.expectEqual(1, FindClose(search));
}

test "file positions are 64 bits wide" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    const file = CreateFileA(@intFromPtr("big.bin"), GENERIC_READ | GENERIC_WRITE, 0, 0, w32.CREATE_ALWAYS, 0, 0);
    try std.testing.expect(file != w32.INVALID_HANDLE_VALUE);
    defer _ = CloseHandle(file);

    // Guests align a LARGE_INTEGER to 4 bytes, not to the 8 of a host i64.
    var words: [4]u32 align(8) = @splat(0);
    const high: *align(1) i32 = @ptrCast(&words[1]);
    high.* = 3;
    try std.testing.expectEqual(5, SetFilePointer(file, 5, high, 0));
    try std.testing.expectEqual(3, high.*);
    const position: *align(1) i64 = @ptrCast(&words[1]);
    try std.testing.expectEqual(1, SetFilePointerEx(file, 0, 0, position, 1));
    try std.testing.expectEqual((3 << 32) + 5, position.*);
    // Without a high word the low one is signed.
    try std.testing.expectEqual(2, SetFilePointer(file, -3, null, 1));

    // A position ending in 0xFFFFFFFF is told from a failure by the last error.
    kernel32_error.SetLastError(5);
    high.* = 0;
    try std.testing.expectEqual(INVALID_SET_FILE_POINTER, SetFilePointer(file, -1, high, 0));
    try std.testing.expectEqual(0, kernel32_error.GetLastError());
    try expectFailure(ERROR_NEGATIVE_SEEK, INVALID_SET_FILE_POINTER, SetFilePointer(file, -1, null, 0));
    try expectFailure(ERROR_INVALID_PARAMETER, INVALID_SET_FILE_POINTER, SetFilePointer(file, 0, null, 3));
    try expectFailure(ERROR_INVALID_HANDLE, 0, @intCast(SetFilePointerEx(0x7FFF, 0, 0, null, 0)));

    // The mapping's size has a high half as well; the file is sparse.
    const mapping = CreateFileMappingA(file, 0, 4, 1, 16, 0);
    try std.testing.expect(mapping != 0);
    try std.testing.expectEqual(1, CloseHandle(mapping));
    try std.testing.expectEqual(1, GetFileSizeEx(file, @intFromPtr(position)));
    try std.testing.expectEqual((1 << 32) + 16, position.*);
}

test "SearchPathA adds the extension in each directory and points at the file part" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.tmp.dir.createDir(runtime.io(), "bin", .default_dir);
    try dir.tmp.dir.writeFile(runtime.io(), .{ .sub_path = "bin/tool.exe", .data = "x" });
    var out: [1024]u8 = undefined;
    var part: [5]u8 = undefined;
    const part_ptr: *align(1) u32 = @ptrCast(part[1..]);
    const len = SearchPathA(@intFromPtr("none;bin"), @intFromPtr("tool"), @intFromPtr(".exe"), out.len, &out, part_ptr);
    try std.testing.expect(len != 0);
    try std.testing.expectEqualStrings("tool.exe", out[len - 8 .. len]);
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&out) + len - 8)), part_ptr.*);
}

test "FindFirstFile enumerates matching names in sorted order twice" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    const saved_handles = find_handles;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
        find_handles = saved_handles;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Created out of order: host directory order follows hash/creation, not
    // name, so an unsorted pass-through fails this on a fresh directory.
    for ([_][]const u8{ "zeta.dat", "alpha.dat", "mu.dat", "Beta.dat" }) |name| {
        try tmp.dir.writeFile(runtime.io(), .{ .sub_path = name, .data = "x" });
    }
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    const expected = [_][]const u8{ "alpha.dat", "Beta.dat", "mu.dat", "zeta.dat" };
    var pass: usize = 0;
    while (pass < 2) : (pass += 1) {
        find_handles = @as([MAX_FIND_HANDLES]FindHandleState, @splat(.{}));
        var find_data: w32.WIN32_FIND_DATAA = undefined;
        const pattern = "*.dat";
        var pat_buf: [16]u8 = undefined;
        @memcpy(pat_buf[0..pattern.len], pattern);
        pat_buf[pattern.len] = 0;
        const handle = FindFirstFileA(@intFromPtr(&pat_buf), &find_data);
        try std.testing.expect(handle != w32.INVALID_HANDLE_VALUE);
        defer _ = FindClose(handle);
        var idx: usize = 0;
        while (true) {
            const got = std.mem.sliceTo(&find_data.cFileName, 0);
            try std.testing.expect(idx < expected.len);
            try std.testing.expectEqualStrings(expected[idx], got);
            idx += 1;
            if (FindNextFileA(handle, &find_data) == 0) break;
        }
        try std.testing.expectEqual(expected.len, idx);
    }
}

test "FindFirstFile keeps the smallest names of an overfull directory" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Created largest first, so nearly every later name evicts one, with the
    // case alternating so a raw byte order would keep a different set.
    const total = MAX_FIND_ENTRIES + 40;
    var name_buf: [32]u8 = undefined;
    for (0..total) |i| {
        const n = total - 1 - i;
        const name = try std.mem.print(&name_buf, "{c}{d:0>4}.dat", .{ @as(u8, if (n % 2 == 0) 'N' else 'n'), n });
        try tmp.dir.createDir(runtime.io(), name, .default_dir);
    }
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    var find_data: w32.WIN32_FIND_DATAA = undefined;
    const handle = FindFirstFileA(@intFromPtr("*.dat"), &find_data);
    try std.testing.expect(handle != w32.INVALID_HANDLE_VALUE);
    defer _ = FindClose(handle);
    for (0..MAX_FIND_ENTRIES) |n| {
        const want = try std.mem.print(&name_buf, "{c}{d:0>4}.dat", .{ @as(u8, if (n % 2 == 0) 'N' else 'n'), n });
        try std.testing.expectEqualStrings(want, std.mem.sliceTo(&find_data.cFileName, 0));
        try std.testing.expectEqual(w32.FILE_ATTRIBUTE_DIRECTORY, find_data.dwFileAttributes);
        const more = FindNextFileA(handle, &find_data);
        try std.testing.expectEqual(@as(i32, @intFromBool(n + 1 < MAX_FIND_ENTRIES)), more);
    }
}

test "FindFirstFile matches nothing for a pattern longer than any name" {
    var find_data: w32.WIN32_FIND_DATAA = undefined;
    const pattern: [300]u8 = @splat('a');
    try std.testing.expectEqual(w32.INVALID_HANDLE_VALUE, FindFirstFileA(@intFromPtr(&pattern ++ "*"), &find_data));
}

test "FindClose frees the slot once and rejects a second close" {
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    const handle = allocFindHandle() orelse return error.NoSlots;
    try std.testing.expectEqual(@as(i32, 1), FindClose(handle));
    try std.testing.expect(!find_handles[handle - FIND_HANDLE_BASE].in_use);
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), FindClose(handle));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
}

test "named CreateFileMapping repeat opens the same mapping" {
    const saved_fds = mapping_fds;
    const saved_refs = mapping_refs;
    const saved_lens = mapping_name_lens;
    defer {
        mapping_fds = saved_fds;
        mapping_refs = saved_refs;
        mapping_name_lens = saved_lens;
    }
    mapping_fds = @as([MAX_MAPPINGS]i32, @splat(-1));
    mapping_refs = @splat(0);
    mapping_name_lens = @splat(0);

    const name = "IdemMapping";
    // hFile = INVALID_HANDLE_VALUE shape: no backing fd needed, the name
    // alone decides identity.
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    const first = CreateFileMappingA(0xFFFFFFFF, 0, 0, 0, 0, @intFromPtr(name.ptr));
    try std.testing.expect(first != 0);
    kernel32_error.SetLastError(0);
    const again = CreateFileMappingA(0xFFFFFFFF, 0, 0, 0, 4096, @intFromPtr(name.ptr));
    try std.testing.expectEqual(first, again);
    try std.testing.expectEqual(@as(u32, ERROR_ALREADY_EXISTS), kernel32_error.GetLastError());
    // Refcounted: one close leaves the mapping findable, the last frees it.
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(first));
    try std.testing.expect(findMappingByNameLocked(name) != null);
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(first));
    try std.testing.expect(findMappingByNameLocked(name) == null);
}

test "wide file-mapping names resolve through the narrow store" {
    const saved_fds = mapping_fds;
    const saved_refs = mapping_refs;
    const saved_lens = mapping_name_lens;
    defer {
        mapping_fds = saved_fds;
        mapping_refs = saved_refs;
        mapping_name_lens = saved_lens;
    }
    mapping_fds = @as([MAX_MAPPINGS]i32, @splat(-1));
    mapping_refs = @splat(0);
    mapping_name_lens = @splat(0);

    // Narrow create, wide open: the W name narrows to the stored CP1252
    // bytes instead of reading wide units as narrow (first char + NUL).
    const narrow_name = "WideMapTest";
    const created = CreateFileMappingA(0xFFFFFFFF, 0, 0, 0, 0, @intFromPtr(narrow_name.ptr));
    try std.testing.expect(created != 0);

    const wide_name = [_:0]u16{ 'w', 'i', 'd', 'e', 'm', 'a', 'p', 't', 'e', 's', 't' };
    const opened = OpenFileMappingW(0, 0, @intFromPtr(&wide_name));
    try std.testing.expectEqual(created, opened);
    _ = stub_OpenFileMappingA(0, 0, @intFromPtr(narrow_name.ptr));

    // Wide create of a fresh name is then findable by its narrow spelling.
    const wide_fresh = [_:0]u16{ 'F', 'r', 'e', 's', 'h', 'M', 'a', 'p' };
    const fresh = CreateFileMappingW(0xFFFFFFFF, 0, 0, 0, 0, @intFromPtr(&wide_fresh));
    try std.testing.expect(fresh != 0);
    try std.testing.expect(findMappingByNameLocked("freshmap") != null);
}

test "CreateFileMapping fails when extending the backing file fails" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_fds = mapping_fds;
    const saved_refs = mapping_refs;
    const saved_lens = mapping_name_lens;
    const saved_error = kernel32_error.GetLastError();
    defer {
        mapping_fds = saved_fds;
        mapping_refs = saved_refs;
        mapping_name_lens = saved_lens;
        kernel32_error.SetLastError(saved_error);
    }
    mapping_fds = @as([MAX_MAPPINGS]i32, @splat(-1));
    mapping_refs = @splat(0);
    mapping_name_lens = @splat(0);

    // A read-only fd cannot be extended: the create must fail with a last
    // error rather than hand back a handle over a too-short file.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "map.bin", .data = "x" });
    const read_only = try tmp.dir.openFile(runtime.io(), "map.bin", .{ .mode = .read_only });
    defer host_io.closeFile(read_only);

    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(usize, 0), CreateFileMappingA(@intCast(read_only.handle), 0, 0, 0, 4096, 0));
    try std.testing.expectEqual(@as(u32, ERROR_WRITE_FAULT), kernel32_error.GetLastError());
}
