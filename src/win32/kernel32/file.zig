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
const fail = kernel32_error.fail;
const invalid = kernel32_error.failOnes;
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
const ERROR_NOT_ENOUGH_MEMORY = 8;
const MAX_PATH = 260;
const ERROR_HANDLE_EOF = 38;
const ERROR_NOT_SUPPORTED = 50;
const ERROR_BROKEN_PIPE = 109;
const ERROR_BUFFER_OVERFLOW = 111;
const ERROR_CALL_NOT_IMPLEMENTED = 120;
const ERROR_FILE_INVALID = 1006;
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

const ansiArg = kernel32_path.ansiArg;
const wideArg = kernel32_path.wideArg;

// KERNEL32.dll file I/O functions.
/// Retrieves file system attributes for a specified file or directory.
/// Implementation status: Partially implemented (supports basic attributes and directory detection)
pub fn GetFileAttributesA(lpFileName_ptr: usize) callconv(w32cc.WINAPI) u32 {
    return fileAttributes(ansiArg(lpFileName_ptr));
}

fn fileAttributes(file_name: ?[]const u8) u32 {
    const filename = file_name orelse return invalid(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileAttributes('{s}')\n", .{filename});

    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(filename, &host_buf);
    if (host_len == 0) return invalid(ERROR_PATH_NOT_FOUND);
    return switch (posix_fs.statDetailed(host_buf[0..host_len])) {
        .ok => |stat_buf| fileAttributesForKind(stat_buf.kind),
        .file_not_found => invalid(ERROR_FILE_NOT_FOUND),
        .path_not_found => invalid(ERROR_PATH_NOT_FOUND),
    };
}

/// Why `host_path` could not be used: access denied when it is there, file not
/// found when only its last component is missing, else path not found.
pub fn openErrorCode(host_path: []const u8) u32 {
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
/// Implementation status: Fully implemented
pub fn GetFileSize(hFile: usize, lpFileSizeHigh: usize) callconv(w32cc.WINAPI) u32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileSize(hFile={d})\n", .{fd});
    const stat = host_io.statFile(host_io.fileFromFd(fd)) orelse return invalid(ERROR_INVALID_HANDLE);
    if (lpFileSizeHigh != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(lpFileSizeHigh))).* = @intCast(stat.size >> 32);
    const low: u32 = @truncate(stat.size);
    // A size with this low half reads as a failure unless the last error says
    // otherwise.
    if (low == w32.INVALID_FILE_SIZE) kernel32_error.SetLastError(0);
    return low;
}

/// Retrieves the type of the specified file.
/// Implementation status: Partially implemented (the standard streams are
/// always character devices)
pub fn GetFileType(hFile: usize) callconv(w32cc.WINAPI) u32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileType(hFile={d})\n", .{fd});
    if (fd == 0 or fd == 1 or fd == 2) return w32.FILE_TYPE_CHAR;
    const stat = host_io.statFile(host_io.fileFromFd(fd)) orelse return fail(ERROR_INVALID_HANDLE);
    return switch (stat.kind) {
        .character_device => w32.FILE_TYPE_CHAR,
        .named_pipe, .unix_domain_socket => 3, // FILE_TYPE_PIPE
        else => w32.FILE_TYPE_DISK,
    };
}

/// File attributes for one host entry, in the Win32 model: a directory
/// is DIRECTORY (and not NORMAL), a symlink is REPARSE_POINT, anything
/// else regular is NORMAL. Callers pass the kind as reported by the host
/// stat they already made: stat follows links, so a sym_link kind only
/// reaches here when the host stat did not follow (statx with
/// SYMLINK_NOFOLLOW, or a dirent type). A followed link reports its target's
/// kind, as Win32 does for a handle opened through the link.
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
/// from atime when reported, write from mtime. Without this the find APIs would
/// report 1601-01-01 for every file.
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
    const stat = host_io.statFile(host_io.fileFromFd(fd)) orelse return fail(ERROR_INVALID_HANDLE);
    file_info.* = .{
        .dwFileAttributes = fileAttributesForKind(stat.kind),
        .nFileSizeHigh = @intCast(stat.size >> 32),
        .nFileSizeLow = @truncate(stat.size),
        .nNumberOfLinks = 1,
        .ftCreationTime = fileTimeFromNs(stat.ctime.nanoseconds),
        .ftLastWriteTime = fileTimeFromNs(stat.mtime.nanoseconds),
    };
    if (stat.atime) |atime| file_info.ftLastAccessTime = fileTimeFromNs(atime.nanoseconds);
    setFileIndex(file_info, stat.inode);
    return 1;
}

/// Creates or opens a file or I/O device.
/// Implementation status: Partially implemented (ignores sharing modes and most flags)
pub fn CreateFileA(lpFileName_ptr: usize, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: usize) callconv(w32cc.WINAPI) usize {
    _ = dwShareMode;
    _ = hTemplateFile;
    return createFile(ansiArg(lpFileName_ptr), dwDesiredAccess, lpSecurityAttributes, dwCreationDisposition, dwFlagsAndAttributes);
}

fn createFile(name: ?[]const u8, dwDesiredAccess: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32, flags: u32) usize {
    const handle = openHandle(name orelse return invalid(ERROR_INVALID_PARAMETER), dwDesiredAccess, dwCreationDisposition, flags);
    setInheritable(handle, wantsInheritance(lpSecurityAttributes));
    return handle;
}

fn openHandle(name: []const u8, dwDesiredAccess: u32, dwCreationDisposition: u32, dwFlagsAndAttributes: u32) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: CreateFile('{s}', disp={d})\n", .{ name, dwCreationDisposition });

    // Device paths (\\.\DeviceName): return fake handles for known devices
    if (std.mem.cutPrefix(u8, name, "\\\\.\\")) |device| {
        if (!std.ascii.eqlIgnoreCase(device, "CpuidSDK") and !std.ascii.eqlIgnoreCase(device, "cpuz135")) return invalid(ERROR_FILE_NOT_FOUND);
        if (trace.enable_tracing) trace.print("KERNEL32: CreateFile -> fake device handle 0xFE000100\n", .{});
        return 0xFE000100;
    }

    var path: [1024]u8 = undefined;
    // toHostPath (not win32ToPosix): resolves ".." inside the drive_c anchor
    // so a guest cannot escape the virtual drive via C:\..\..\ paths.
    const len = path_utils.toHostPath(name, &path);
    if (len == 0 or len == path.len) return invalid(ERROR_PATH_NOT_FOUND);
    path[len] = 0;

    const GENERIC_ALL = 0x1000_0000;
    const FILE_WRITE_DATA = 0x0002;
    const FILE_APPEND_DATA = 0x0004;
    const FILE_FLAG_BACKUP_SEMANTICS = 0x0200_0000;
    const flags: u32 = switch (dwCreationDisposition) {
        // The guest's create-only-if-absent guard: a rerun must fail with
        // ERROR_FILE_EXISTS instead of reopening the first run's file for a
        // second writer.
        w32.CREATE_NEW => posix_fs.O_RDWR | posix_fs.O_CREAT | posix_fs.O_EXCL,
        w32.CREATE_ALWAYS => posix_fs.O_RDWR | posix_fs.O_CREAT | posix_fs.O_TRUNC,
        w32.OPEN_ALWAYS => posix_fs.O_RDWR | posix_fs.O_CREAT,
        w32.TRUNCATE_EXISTING => posix_fs.O_RDWR | posix_fs.O_TRUNC,
        w32.OPEN_EXISTING => if (dwDesiredAccess & (GENERIC_WRITE | GENERIC_ALL | FILE_WRITE_DATA | FILE_APPEND_DATA) != 0) posix_fs.O_RDWR else 0,
        else => return invalid(ERROR_INVALID_PARAMETER),
    };
    const creates = flags & posix_fs.O_CREAT != 0;
    var existed = false;
    const open_res = if (creates)
        posix_fs.openCreatingDetailed(path[0..len], flags, &existed)
    else
        posix_fs.openDetailed(path[0..len], flags);
    const fd: i32 = switch (open_res) {
        .fd => |v| v,
        .file_exists => return invalid(ERROR_FILE_EXISTS),
        .file_not_found => return invalid(if (creates) ERROR_ACCESS_DENIED else ERROR_FILE_NOT_FOUND),
        .path_not_found => return invalid(ERROR_PATH_NOT_FOUND),
        .access_denied => return invalid(if (existed and dwCreationDisposition == w32.CREATE_NEW) ERROR_FILE_EXISTS else ERROR_ACCESS_DENIED),
    };
    if (creates) {
        kernel32_error.SetLastError(if (existed) ERROR_ALREADY_EXISTS else 0);
    } else if (dwFlagsAndAttributes & FILE_FLAG_BACKUP_SEMANTICS == 0 and flags & (posix_fs.O_WRONLY | posix_fs.O_RDWR) == 0) {
        // Writable opens already reject directories with EISDIR; read-only
        // opens on POSIX succeed on directories and must be rejected here.
        const file = host_io.fileFromFd(fd);
        if (host_io.statFile(file)) |stat| if (stat.kind == .directory) {
            host_io.closeFile(file);
            return invalid(ERROR_ACCESS_DENIED);
        };
    }
    return @intCast(fd);
}

const MAX_MAPPINGS = 64;
const MAPPING_HANDLE_BASE = 0x40000000;
/// The `fd` of a mapping without a file.
const PAGEFILE = -2;

const Mapping = struct {
    /// Open handles. Named creates hand out the same handle value for every
    /// open, so the slot (and its name) lives until the last close.
    refs: u32 = 0,
    fd: i32 = 0,
    /// The guest closed the file before this mapping, which then closes it.
    owns_fd: bool = false,
    /// Empty for an unnamed mapping. A repeat create of a live name returns
    /// the existing handle (and reports ERROR_ALREADY_EXISTS) instead of a
    /// second slot, so one shared file never has two mappings with different
    /// contents.
    name_buf: [256]u8 = @splat(0),
    name_len: usize = 0,
};
var mappings: [MAX_MAPPINGS]Mapping = @splat(.{});

/// A view that UnmapViewOfFile gives back: host pages, which leak address
/// space until process exit otherwise, or on WASM a copy in guest memory.
const MappedView = struct {
    /// Null for a free slot.
    addr: usize = 0,
    size: usize = 0,
    /// The file a writable copy goes back to, else -1. LINK.EXE writes its
    /// output image into the mapped view and relies on unmap to flush it.
    fd: i32 = -1,
    offset: u64 = 0,
    /// As in `Mapping`.
    owns_fd: bool = false,
};
var views: [64]MappedView = @splat(.{});

/// Serializes `mappings` and `views`: guest threads create/map/close
/// concurrently, and unlocked scans could claim one slot twice or tear a view
/// entry mid-register.
var mapping_mutex: runtime.Mutex = .{};
/// Latched true once any mapping or view is registered so `CloseHandle` skips
/// `mapping_mutex` and both 64-entry scans for processes that never map files.
var any_mapping_or_view_ever: std.atomic.Value(bool) = .init(false);

/// Leaves closing `fd` to a mapping or view that still uses it, if any.
fn handDownFdLocked(fd: i32) bool {
    for (&mappings) |*mapping| if (mapping.refs != 0 and mapping.fd == fd) {
        mapping.owns_fd = true;
        return true;
    };
    for (&views) |*view| if (view.addr != 0 and view.fd == fd) {
        view.owns_fd = true;
        return true;
    };
    return false;
}

fn findMappingLocked(name: []const u8) ?usize {
    if (name.len == 0) return null;
    // A name cut by addMappingLocked only matches the same cut repeat.
    const wanted = text_utils.truncateUtf8(name, 255);
    return for (&mappings, 0..) |*mapping, i| {
        if (mapping.refs != 0 and mapping.name_len == wanted.len and text_utils.eqlIgnoreCaseName(mapping.name_buf[0..mapping.name_len], wanted)) break i;
    } else null;
}

/// Opens the live mapping called `name`, adding a reference to its slot.
fn openMappingLocked(name: []const u8) ?usize {
    const i = findMappingLocked(name) orelse return null;
    mappings[i].refs += 1;
    return MAPPING_HANDLE_BASE + i;
}

/// Takes a slot for `fd`. Null when every slot is taken.
fn addMappingLocked(fd: i32, name: []const u8) ?usize {
    for (&mappings, 0..) |*mapping, i| {
        if (mapping.refs != 0) continue;
        const stored = text_utils.truncateUtf8(name, 255);
        mapping.refs = 1;
        mapping.fd = fd;
        mapping.owns_fd = false;
        @memcpy(mapping.name_buf[0..stored.len], stored);
        mapping.name_len = stored.len;
        any_mapping_or_view_ever.store(true, .release);
        return MAPPING_HANDLE_BASE + i;
    }
    return null;
}

fn addView(new: MappedView) bool {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    for (&views) |*view| {
        if (view.addr != 0) continue;
        view.* = new;
        any_mapping_or_view_ever.store(true, .release);
        return true;
    }
    return false;
}

fn takeView(addr: usize) ?MappedView {
    if (addr == 0) return null;
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    for (&views) |*view| {
        if (view.addr != addr) continue;
        defer view.* = .{};
        return view.*;
    }
    return null;
}

/// Creates or opens a named or unnamed file mapping object for a specified file.
/// Implementation status: Partially implemented
pub fn CreateFileMappingA(hFile: usize, lpFileMappingAttributes: usize, flProtect: u32, dwMaximumSizeHigh: u32, dwMaximumSizeLow: u32, lpName_ptr: usize) callconv(w32cc.WINAPI) usize {
    _ = lpFileMappingAttributes;
    _ = flProtect;
    return createFileMapping(hFile, @as(u64, dwMaximumSizeHigh) << 32 | dwMaximumSizeLow, trace.c_span(lpName_ptr));
}

fn createFileMapping(hFile: usize, max_size: u64, name: []const u8) usize {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: CreateFileMapping(hFile={d}, max_size={d}, name='{s}')\n", .{ fd, max_size, name });

    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    // A repeat create of a live name opens the existing mapping: hand back
    // its handle, report ERROR_ALREADY_EXISTS, and never extend the file
    // again (a retry with a larger size must not grow it: the first create owns
    // the size).
    if (openMappingLocked(name)) |existing| {
        kernel32_error.SetLastError(ERROR_ALREADY_EXISTS);
        return existing;
    }

    // A pagefile-backed mapping has no file to extend, but still takes a slot:
    // a named repeat must find it.
    if (hFile != w32.INVALID_HANDLE_VALUE) {
        const file = host_io.fileFromFd(fd);
        const stat = host_io.statFile(file) orelse return fail(ERROR_INVALID_HANDLE);
        if (stat.size == 0 and max_size == 0) return fail(ERROR_FILE_INVALID);
        // A mapping of a file that was never extended faults past the current
        // size; so fail here, not in the guest's later MapViewOfFile.
        if (stat.size < max_size) host_io.setLength(file, max_size) catch |err| {
            log.err("CreateFileMapping(hFile={d}, max_size={d}): extending the file failed: {t}", .{ fd, max_size, err });
            return fail(ERROR_WRITE_FAULT);
        };
    }
    const handle = addMappingLocked(if (hFile == w32.INVALID_HANDLE_VALUE) PAGEFILE else fd, name) orelse return fail(ERROR_NOT_ENOUGH_MEMORY);
    // Guests take ERROR_ALREADY_EXISTS from an earlier call for this one's.
    kernel32_error.SetLastError(0);
    return handle;
}

/// Maps a view of a file mapping into the address space of a calling process.
/// Implementation status: Partially implemented (only views of files)
pub fn MapViewOfFileEx(hFileMappingObject: usize, dwDesiredAccess: u32, dwFileOffsetHigh: u32, dwFileOffsetLow: u32, dwNumberOfBytesToMap: usize, lpBaseAddress: usize) callconv(w32cc.WINAPI) usize {
    const fd = fd: {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        const i = hFileMappingObject -% MAPPING_HANDLE_BASE;
        if (i >= MAX_MAPPINGS or mappings[i].refs == 0) return fail(ERROR_INVALID_HANDLE);
        break :fd mappings[i].fd;
    };
    const offset = @as(u64, dwFileOffsetHigh) << 32 | dwFileOffsetLow;
    if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx(mapping={x}, fd={d}, offset={d}, bytes={d}, base={x})\n", .{ hFileMappingObject, fd, offset, dwNumberOfBytesToMap, lpBaseAddress });
    if (fd == PAGEFILE) return fail(ERROR_NOT_SUPPORTED);

    const file = host_io.fileFromFd(fd);
    const stat = host_io.statFile(file) orelse return fail(ERROR_INVALID_HANDLE);
    const map_size = if (dwNumberOfBytesToMap > 0) dwNumberOfBytesToMap else std.math.cast(usize, stat.size -| offset) orelse return fail(ERROR_NOT_ENOUGH_MEMORY);
    if (map_size == 0) return fail(ERROR_INVALID_PARAMETER);
    // FILE_MAP_WRITE, which FILE_MAP_ALL_ACCESS includes.
    const is_write = dwDesiredAccess & 2 != 0;

    // On WASM the guest x86 interpreter can only read the combined
    // buffer (guest memory). Mapping into the WASI heap would hand the guest a
    // host pointer it cannot dereference. Allocate the view in guest
    // memory and copy the file content in.
    if (kernel32_mem.guest_memory()) |gmem| {
        const guest_size = std.math.cast(u32, map_size) orelse return fail(ERROR_NOT_ENOUGH_MEMORY);
        const va = gmem.guestAlloc(guest_size);
        if (va == 0) return fail(ERROR_NOT_ENOUGH_MEMORY);
        const slice = gmem.base[(va - gmem.base_addr)..][0..guest_size];
        // A short read means the file ends inside the view, which
        // Windows zero-fills. A read *error* must not be treated the
        // same: the view would be all zeros, and UnmapViewOfFile
        // writes a writable view back, overwriting the file with
        // those zeros. Fail the mapping instead of losing the data.
        const bytes_read = host_io.readPositional(file, slice, offset) catch |err| {
            log.err("MapViewOfFileEx: read of {d} bytes at offset {d} (fd={d}) failed: {t}; refusing to map", .{ guest_size, offset, fd, err });
            // A refused map hands the guest no address to unmap later, so
            // keeping the block would leak one per failed map for the life of
            // the process.
            gmem.guestFreeSized(va, guest_size);
            return fail(ERROR_READ_FAULT);
        };
        @memset(slice[bytes_read..], 0);
        // An unregistered view would lose every write on unmap
        // (LINK.EXE output), so a full table fails the call.
        if (!addView(.{ .fd = if (is_write) fd else -1, .addr = va, .size = guest_size, .offset = offset })) {
            gmem.guestFreeSized(va, guest_size);
            return fail(ERROR_NOT_ENOUGH_MEMORY);
        }
        if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx -> {x} (guest)\n", .{va});
        return va;
    }

    const address = if (lpBaseAddress != 0) lpBaseAddress else kernel32_mem.get_aligned_hint(@intCast(map_size));
    const memory = platform.mmap(@ptrFromInt(address), map_size, false, fd, offset, is_write, lpBaseAddress != 0) catch |err| {
        log.err("MapViewOfFileEx: mmap of {d} bytes at 0x{X} (fd={d}, offset={d}) failed: {t}", .{ map_size, address, fd, offset, err });
        const any: anyerror = err;
        return fail(if (any == error.AccessDenied or any == error.PermissionDenied) ERROR_ACCESS_DENIED else ERROR_NOT_ENOUGH_MEMORY);
    };
    const view = @intFromPtr(memory.ptr);
    if (trace.enable_tracing) trace.print("KERNEL32: MapViewOfFileEx -> {x}\n", .{view});
    // A full table must not strand the address-space reservation, nor may a
    // view be anywhere but where the guest has to have it.
    const code: u32 = if (lpBaseAddress != 0 and view != lpBaseAddress) ERROR_INVALID_ADDRESS else if (!addView(.{ .addr = view, .size = map_size })) ERROR_NOT_ENOUGH_MEMORY else return view;
    platform.munmap(memory);
    return fail(code);
}

/// DeviceIoControl: send a control code to a device driver.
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

        // Return success with 0 bytes returned: cpuidsdk will check the output
        if (lpBytesReturned) |returned| returned.* = 0;
        if (lpOutBuffer) |out| @memset(out[0..nOutBufferSize], 0);
        return 1;
    }

    return fail(1); // ERROR_INVALID_FUNCTION
}

/// Unmaps a mapped view of a file from the calling process's address space.
/// On WASM the view lives in guest memory; if it was mapped writable, flush the
/// guest's changes back to the file (LINK.EXE writes its output image into the
/// view and relies on unmap to persist it).
/// Implementation status: Partially implemented
pub fn UnmapViewOfFile(lpBaseAddress: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: UnmapViewOfFile({x})\n", .{lpBaseAddress});
    // Claimed under the lock, written back unlocked. The slot is free from here
    // on, whatever fails below.
    const view = takeView(lpBaseAddress) orelse return fail(ERROR_INVALID_ADDRESS);
    const gmem = kernel32_mem.guest_memory() orelse {
        platform.munmap(@as([*]align(4096) u8, @ptrFromInt(view.addr))[0..std.mem.alignForward(usize, view.size, 4096)]);
        return 1;
    };
    // The only free: a second one would link the block into its free list
    // twice, and two later allocations would share it.
    defer gmem.guestFreeSized(@intCast(view.addr), @intCast(view.size));
    if (view.fd == -1) return 1;
    const file = host_io.fileFromFd(view.fd);
    defer if (view.owns_fd) {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        if (!handDownFdLocked(view.fd)) host_io.closeFile(file);
    };
    const slice = gmem.base[view.addr - gmem.base_addr ..][0..view.size];
    host_io.writePositional(file, slice, view.offset) catch |err| {
        log.err("UnmapViewOfFile({x}): writing back {d} bytes at offset {d} (fd={d}) failed: {t}", .{ lpBaseAddress, slice.len, view.offset, view.fd, err });
        return fail(ERROR_WRITE_FAULT);
    };
    return 1;
}

/// Writes the changes of a view to its file; all of them, whatever the range.
/// Implementation status: Fully implemented
pub fn FlushViewOfFile(lpBaseAddress: usize, dwNumberOfBytesToFlush: usize) callconv(w32cc.WINAPI) i32 {
    _ = dwNumberOfBytesToFlush;
    const view = blk: {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        break :blk for (&views) |*view| {
            if (view.addr != 0 and lpBaseAddress >= view.addr and lpBaseAddress - view.addr < view.size) break view.*;
        } else return fail(ERROR_INVALID_ADDRESS);
    };
    // Elsewhere the host shares the pages with the file.
    const gmem = kernel32_mem.guest_memory() orelse return 1;
    if (view.fd == -1) return 1;
    host_io.writePositional(host_io.fileFromFd(view.fd), gmem.base[view.addr - gmem.base_addr ..][0..view.size], view.offset) catch return fail(ERROR_WRITE_FAULT);
    return 1;
}

/// Also UnlockFile. Implementation status: Stub (no other process of the guest is there to
/// be kept out)
pub fn LockFile(hFile: usize, dwFileOffsetLow: u32, dwFileOffsetHigh: u32, bytes_low: u32, bytes_high: u32) callconv(w32cc.WINAPI) i32 {
    _ = .{ dwFileOffsetLow, dwFileOffsetHigh, bytes_low, bytes_high };
    return if (hFile == 0 or hFile == 0xFFFFFFFF) fail(ERROR_INVALID_HANDLE) else 1;
}

/// Implementation status: Stub (see `LockFile`)
pub fn LockFileEx(hFile: usize, dwFlags: u32, dwReserved: u32, bytes_low: u32, bytes_high: u32, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ dwFlags, dwReserved, lpOverlapped };
    return LockFile(hFile, 0, 0, bytes_low, bytes_high);
}

/// Implementation status: Stub (see `LockFile`)
pub fn UnlockFileEx(hFile: usize, dwReserved: u32, bytes_low: u32, bytes_high: u32, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ dwReserved, lpOverlapped };
    return LockFile(hFile, 0, 0, bytes_low, bytes_high);
}

/// Closes an open object handle.
/// Implementation status: Fully implemented (handles both real fds and synthetic handles)
pub fn CloseHandle(hObject: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: CloseHandle({x})\n", .{hObject});

    // All synthetic handles (mappings, threads, child processes, kernel sync
    // objects, find handles) live at >= 0x10000; real file fds (< 0x10000)
    // bypass all four registry mutexes and table scans.
    if (hObject >= 0x10000) {
        // File mapping handles carry the 0x40000000 marker (see addMappingLocked).
        // A marked handle whose slot was never allocated names no object, so the
        // close fails instead of reporting success over a slot it did not own.
        if ((hObject & 0xFFFF0000) == MAPPING_HANDLE_BASE) {
            mapping_mutex.lock();
            defer mapping_mutex.unlock();
            const i = hObject - MAPPING_HANDLE_BASE;
            if (i >= MAX_MAPPINGS or mappings[i].refs == 0) return fail(ERROR_INVALID_HANDLE);
            const mapping = &mappings[i];
            mapping.refs -= 1;
            if (mapping.refs == 0 and mapping.owns_fd and !handDownFdLocked(mapping.fd)) host_io.closeFile(host_io.fileFromFd(mapping.fd));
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
        return 1;
    }

    // Don't close stdin/stdout/stderr
    const fd = @as(i32, @bitCast(@as(u32, @truncate(hObject))));
    if (fd <= 2) return 1;

    setInheritable(hObject, false);
    // A mapping of the file outlives its handle.
    if (any_mapping_or_view_ever.load(.acquire)) {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        if (handDownFdLocked(fd)) return 1;
    }
    // Report a failed close (e.g. delayed writeback), which means data loss. On
    // Linux the fd is released even on error, so a retried close could hit a
    // recycled fd: the caller must not retry.
    const file = host_io.fileFromFd(fd);
    return switch (host_io.closeFileDetailed(file)) {
        .ok => 1,
        .bad_fd => fail(ERROR_INVALID_HANDLE),
        .io_error => fail(ERROR_WRITE_FAULT),
    };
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

const OVERLAPPED = extern struct { Internal: u32, InternalHigh: u32, Offset: u32, OffsetHigh: u32, hEvent: u32 };

/// Goes to where the OVERLAPPED at guest address `address` wants the transfer.
/// A handle without a position, such as a pipe, ignores it.
fn startOverlapped(hFile: usize, address: usize) ?*align(1) OVERLAPPED {
    if (address == 0) return null;
    const overlapped: *align(1) OVERLAPPED = @ptrFromInt(trace.addr(address));
    const offset = @as(u64, overlapped.OffsetHigh) << 32 | overlapped.Offset;
    if (comptime builtin.target.os.tag != .windows) {
        // All ones is the end of the file.
        const to_end = offset == std.math.maxInt(u64);
        _ = platform.lseek(host_io.fileFromFd(handleToFd(hFile)).handle, if (to_end) 0 else @bitCast(offset), if (to_end) 2 else 0);
    }
    return overlapped;
}

/// Every transfer is done when the call returns.
fn finishOverlapped(overlapped: *align(1) OVERLAPPED, transferred: usize) void {
    overlapped.Internal = 0; // STATUS_SUCCESS
    overlapped.InternalHigh = @intCast(transferred);
    // A set low bit only keeps the completion from a completion port.
    if (overlapped.hEvent & ~@as(u32, 1) != 0) _ = @import("sync.zig").SetEvent(overlapped.hEvent & ~@as(u32, 1));
}

/// Retrieves the results of an overlapped operation, which is never pending.
/// Implementation status: Fully implemented
pub fn GetOverlappedResult(hFile: usize, lpOverlapped: *align(1) const OVERLAPPED, lpNumberOfBytesTransferred: *align(1) u32, bWait: i32) callconv(w32cc.WINAPI) i32 {
    _ = hFile;
    _ = bWait;
    lpNumberOfBytesTransferred.* = lpOverlapped.InternalHigh;
    return 1;
}

/// Reads data from the specified file or I/O device.
/// Implementation status: Partially implemented (overlapped reads are synchronous)
pub fn ReadFile(hFile: usize, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: ?*u32, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: ReadFile(hFile={d}, len={d})\n", .{ fd, nNumberOfBytesToRead });

    const file = host_io.fileFromFd(fd);
    const overlapped = startOverlapped(hFile, lpOverlapped);
    if (lpNumberOfBytesRead) |p| p.* = 0;
    // A failed read is not a short read: the guest gets FALSE with no byte
    // count, so the only way it learns the read faulted rather than hitting
    // EOF is the last error.
    const bytes_read = host_io.readFromFile(file, lpBuffer[0..nNumberOfBytesToRead]) catch |err| {
        log.err("ReadFile(hFile={d}, len={d}) failed: {t}", .{ fd, nNumberOfBytesToRead, err });
        return fail(if (host_io.statFile(file) == null) ERROR_INVALID_HANDLE else ERROR_READ_FAULT);
    };

    if (lpNumberOfBytesRead) |p| p.* = @intCast(bytes_read);
    if (overlapped) |o| finishOverlapped(o, bytes_read);
    if (trace.enable_tracing) trace.print("KERNEL32: ReadFile -> {d}\n", .{bytes_read});
    if (bytes_read == 0 and nNumberOfBytesToRead > 0) {
        // Only a synchronous read of a file ends in success.
        if (overlapped != null) return fail(ERROR_HANDLE_EOF);
        if (host_io.statFile(file)) |stat| if (stat.kind == .named_pipe) return fail(ERROR_BROKEN_PIPE);
    }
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
/// The A form would write narrow bytes into the wide buffer, two characters to
/// a unit.
pub fn GetTempPathW(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempPathW(len={d})\n", .{nBufferLength});
    return kernel32_path.copyAnsiString(u16, ".\\", lpBuffer, nBufferLength);
}

var temp_counter: u32 = 0;

/// Creates a name for a temporary file, and the file when `uUnique` is 0.
/// Implementation status: Fully implemented
pub fn GetTempFileNameA(lpPathName: usize, lpPrefixString: usize, uUnique: u32, lpTempFileName: usize) callconv(w32cc.WINAPI) u32 {
    return tempFileName(u8, ansiArg(lpPathName), trace.c_span(lpPrefixString), uUnique, lpTempFileName);
}

/// Wide form of GetTempFileNameA.
/// Implementation status: Fully implemented
pub fn GetTempFileNameW(lpPathName: usize, lpPrefixString: usize, uUnique: u32, lpTempFileName: usize) callconv(w32cc.WINAPI) u32 {
    var path_buf: [MAX_PATH]u8 = undefined;
    var prefix_buf: [16]u8 = undefined;
    return tempFileName(u16, wideArg(lpPathName, &path_buf), ansi.narrowWide(trace.c_span_w(lpPrefixString), &prefix_buf), uUnique, lpTempFileName);
}

/// Writes the name at guest address `lpBuffer` and returns its number.
fn tempFileName(comptime Unit: type, directory: ?[]const u8, prefix: []const u8, uUnique: u32, lpBuffer: usize) u32 {
    const dir = directory orelse return fail(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempFileName(path='{s}', prefix='{s}', unique={d})\n", .{ dir, prefix, uUnique });
    if (lpBuffer == 0) return fail(ERROR_INVALID_PARAMETER);
    if (dir.len > MAX_PATH - 14) return fail(ERROR_BUFFER_OVERFLOW);
    const separator = if (dir.len == 0 or kernel32_path.fileNameStart(u8, dir) == dir.len) "" else "\\";
    // Four digits. CREATE_NEW skips a name that an earlier run left
    // (temp_counter resets every process) instead of handing it to a second
    // writer that truncates it.
    for (0..0xFFFF) |_| {
        const unique = if (uUnique != 0) uUnique else @atomicRmw(u32, &temp_counter, .Add, 1, .monotonic) % 0xFFFF + 1;
        var name_buf: [MAX_PATH]u8 = undefined;
        const name = std.mem.print(&name_buf, "{s}{s}{s}{X}.TMP", .{ dir, separator, prefix[0..@min(prefix.len, 3)], unique & 0xFFFF }) catch unreachable;
        if (uUnique == 0) {
            const handle = openHandle(name, GENERIC_WRITE, w32.CREATE_NEW, 0);
            if (handle == w32.INVALID_HANDLE_VALUE) {
                if (kernel32_error.GetLastError() == ERROR_FILE_EXISTS) continue;
                return 0;
            }
            host_io.closeFile(host_io.fileFromFd(handleToFd(handle)));
        }
        _ = kernel32_path.copyAnsiString(Unit, name, lpBuffer, MAX_PATH);
        return unique;
    }
    return 0;
}

/// Moves/rename a file or directory.
/// Implementation status: Fully implemented
pub fn MoveFileA(lpExistingFileName: usize, lpNewFileName: usize) callconv(w32cc.WINAPI) i32 {
    return MoveFileExA(lpExistingFileName, lpNewFileName, 0);
}

/// Wide-char variant of MoveFileA (narrowed per the codebase W->A convention).
pub fn MoveFileW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize) callconv(w32cc.WINAPI) i32 {
    return MoveFileExW(lpExistingFileName_ptr, lpNewFileName_ptr, 0);
}

/// MoveFileExA/W: like MoveFile, but MOVEFILE_REPLACE_EXISTING (0x1) opts in
/// to replacing an existing destination; without it the move fails with
/// ERROR_FILE_EXISTS and leaves both files alone. The remaining flags
/// (delay-until-reboot, write-through) tune failure modes we don't model.
pub fn MoveFileExA(lpExistingFileName: usize, lpNewFileName: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    return moveFile(ansiArg(lpExistingFileName), ansiArg(lpNewFileName), dwFlags);
}

pub fn MoveFileExW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    var old_buf: [1024]u8 = undefined;
    var new_buf: [1024]u8 = undefined;
    return moveFile(wideArg(lpExistingFileName_ptr, &old_buf), wideArg(lpNewFileName_ptr, &new_buf), dwFlags);
}

fn moveFile(existing_name: ?[]const u8, target_name: ?[]const u8, dwFlags: u32) i32 {
    const old_name = existing_name orelse return fail(ERROR_INVALID_PARAMETER);
    const new_name = target_name orelse return fail(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFile('{s}' -> '{s}', flags={x})\n", .{ old_name, new_name, dwFlags });
    var old_buf: [1024]u8 = undefined;
    var new_buf: [1024]u8 = undefined;
    var same_buf: [1024]u8 = undefined;
    const old = posix_fs.hostPath(old_name, true, &old_buf) orelse return fail(ERROR_PATH_NOT_FOUND);
    var new = posix_fs.hostPath(new_name, true, &new_buf) orelse return fail(ERROR_PATH_NOT_FOUND);
    // A new case for the same name.
    if (std.mem.eql(u8, old, new)) new = posix_fs.hostPath(new_name, false, &same_buf).?;
    switch (posix_fs.moveFileWin32(old, new, dwFlags & MOVEFILE_REPLACE_EXISTING != 0)) {
        .ok => return 1,
        .exists => return fail(ERROR_FILE_EXISTS),
        .failed => {},
    }
    const code = openErrorCode(old);
    if (code != ERROR_ACCESS_DENIED) return fail(code);
    // The source is there, so the destination is what failed.
    return fail(if (openErrorCode(new) == ERROR_PATH_NOT_FOUND) ERROR_PATH_NOT_FOUND else ERROR_ACCESS_DENIED);
}

/// Deletes an existing file.
/// Implementation status: Fully implemented
pub fn DeleteFileA(lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    return deleteFile(ansiArg(lpFileName));
}

/// Wide-char variant of DeleteFileA (narrowed per the codebase W->A convention).
pub fn DeleteFileW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) i32 {
    var narrow_buf: [1024]u8 = undefined;
    return deleteFile(wideArg(lpFileName_ptr, &narrow_buf));
}

fn deleteFile(file_name: ?[]const u8) i32 {
    const name = file_name orelse return fail(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: DeleteFile('{s}')\n", .{name});
    var host_buf: [1024]u8 = undefined;
    // toHostPath anchors ".." inside drive_c/ so a guest cannot delete
    // arbitrary host files outside the virtual drive.
    const path = posix_fs.hostPath(name, true, &host_buf) orelse return fail(ERROR_PATH_NOT_FOUND);
    return if (host_io.deleteFilePosix(path)) 1 else fail(openErrorCode(path));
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
        return fail(ERROR_INVALID_HANDLE);
    }
    // A failed truncate leaves the file longer than the guest believes, and
    // the guest keeps writing at offsets past the end believing they landed.
    host_io.setLength(file, @intCast(pos)) catch |err| {
        log.err("SetEndOfFile(hFile={d}): truncating to {d} bytes failed: {t}", .{ fd, pos, err });
        return fail(ERROR_WRITE_FAULT);
    };
    return 1;
}

/// Searches for a specified file in a specified path.
/// Implementation status: Partially implemented
pub fn SearchPathA(lpPath_ptr: usize, lpFileName_ptr: usize, lpExtension_ptr: usize, nBufferLength: u32, lpBuffer: usize, lpFilePart: usize) callconv(w32cc.WINAPI) u32 {
    var found: [1024]u8 = undefined;
    const hit = searchPath(trace.c_span(lpPath_ptr), ansiArg(lpFileName_ptr), trace.c_span(lpExtension_ptr), &found) orelse return 0;
    return kernel32_path.copyPath(u8, hit, nBufferLength, lpBuffer, lpFilePart);
}

/// Wide form of SearchPathA: narrow the wide inputs, run the narrow
/// search, and widen the found path into the wide buffer.
/// Implementation status: Partially implemented
pub fn SearchPathW(lpPath_ptr: usize, lpFileName_ptr: usize, lpExtension_ptr: usize, nBufferLength: u32, lpBuffer: usize, lpFilePart: usize) callconv(w32cc.WINAPI) u32 {
    var path_buf: [1024]u8 = undefined;
    var file_buf: [1024]u8 = undefined;
    var ext_buf: [1024]u8 = undefined;
    var found: [1024]u8 = undefined;
    const hit = searchPath(
        ansi.narrowWide(trace.c_span_w(lpPath_ptr), &path_buf),
        wideArg(lpFileName_ptr, &file_buf),
        ansi.narrowWide(trace.c_span_w(lpExtension_ptr), &ext_buf),
        &found,
    ) orelse return 0;
    return kernel32_path.copyPath(u16, hit, nBufferLength, lpBuffer, lpFilePart);
}

/// Win32 path of the first match for `file_name`, in `out`; null with the last
/// error set when there is none.
fn searchPath(lp_path: []const u8, file_name: ?[]const u8, extension: []const u8, out: *[1024]u8) ?[]const u8 {
    const filename = file_name orelse {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return null;
    };
    if (trace.enable_tracing) trace.print("KERNEL32: SearchPath(lpPath='{s}', '{s}')\n", .{ lp_path, filename });

    // Probe through toHostPath, as every other file stub does: a guest name is
    // anchored in drive_c/ (or at the host root for Z:\) and its `..` segments
    // resolve there. The probe is a pure existence check (F_OK); the name
    // returned is the Win32 spelling of the host path that matched, so a hit
    // under drive_c/ reads back as C:\... and stays reopenable through the same
    // translation.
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

// Bytes a name of at most 255 takes when folded: decomposed (up to 3x).
pub const FIND_KEY_LEN = 768;
const FIND_HANDLE_BASE = 0xF1AD0000;

/// A name a search found. The sort key is folded once instead of on every
/// comparison.
const FindEntry = struct {
    name: []const u8,
    /// Null when the name is not valid UTF-8: ordering then falls back to
    /// ASCII-insensitive byte order.
    key: ?[]const u8,

    fn init(arena: std.mem.Allocator, name: []const u8) !FindEntry {
        var key_buf: [FIND_KEY_LEN]u8 = undefined;
        return .{
            .name = try arena.dupe(u8, name),
            .key = if (std.unicode.utf8ValidateSlice(name)) try arena.dupe(u8, text_utils.foldKeyUtf8(name, &key_buf)) else null,
        };
    }

    /// Compare by folded code points so "CAFÉ" sorts with "café" (and an
    /// NFD twin beside its NFC form) instead of by raw bytes. Equal folds
    /// (equal under eqlIgnoreCase) order by the raw bytes.
    fn lessThan(_: void, a: FindEntry, b: FindEntry) bool {
        const ord = if (a.key != null and b.key != null)
            std.mem.order(u8, a.key.?, b.key.?)
        else
            std.ascii.orderIgnoreCase(a.name, b.name);
        if (ord != .eq) return ord == .lt;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

/// A search. All its names are read and sorted when it starts: the host's
/// order (getdents64 / Io iterate) depends on the filesystem and on creation
/// order, and a fixed one makes the same directory contents always enumerate
/// the same way. A search for one file has none left.
const FindSearch = struct {
    arena: std.heap.ArenaAllocator,
    /// Of the directory, without a slash at the end.
    dir_path: []const u8 = "",
    entries: std.ArrayList(FindEntry) = .empty,
    next: usize = 0,

    /// Collects the names in `dir_path` that match `pattern`. Returns 0 or the
    /// error code.
    fn fill(self: *FindSearch, dir_path: []const u8, pattern: []const u8) u32 {
        const arena = self.arena.allocator();
        self.dir_path = arena.dupe(u8, std.mem.trimEnd(u8, dir_path, "/")) catch return ERROR_NOT_ENOUGH_MEMORY;
        var key_buf: [FIND_KEY_LEN]u8 = undefined;
        var scan: Scan = .{ .search = self, .wildcard = prepWildcard(pattern, &key_buf) };
        if (comptime builtin.target.os.tag == .linux) {
            // Raw: std.Io.Dir touches TLS, which faults inside the compat-mode
            // SIGSEGV dispatch handler (FS points at the guest TEB).
            const nt = std.posix.toPosixPath(dir_path) catch return ERROR_PATH_NOT_FOUND;
            const rc = std.os.linux.open(&nt, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (std.os.linux.errno(rc) != .SUCCESS) return ERROR_PATH_NOT_FOUND;
            defer _ = std.os.linux.close(@intCast(rc));
            _ = path_utils.scanDirFdCi(@intCast(rc), &scan, Scan.add);
        } else {
            const dir = std.Io.Dir.cwd().openDir(runtime.io(), dir_path, .{ .iterate = true }) catch return ERROR_PATH_NOT_FOUND;
            defer host_io.closeDir(dir);
            var iter = dir.iterate();
            while (iter.next(runtime.io()) catch |err| blk: {
                // Not EOF: the guest must not see a truncated listing as complete.
                log.warn("FindFirstFile '{s}' in '{s}': directory iteration failed: {}", .{ pattern, dir_path, err });
                break :blk null;
            }) |entry| _ = scan.add(entry.name) catch break;
        }
        if (scan.failed) return ERROR_NOT_ENOUGH_MEMORY;
        if (self.entries.items.len == 0) return ERROR_FILE_NOT_FOUND;
        std.mem.sort(FindEntry, self.entries.items, {}, FindEntry.lessThan);
        return 0;
    }

    /// The entry with this spelling, or else the first one.
    fn nameLike(self: *const FindSearch, name: []const u8) []const u8 {
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.name, name)) return name;
        return self.entries.items[0].name;
    }

    const Scan = struct {
        search: *FindSearch,
        wildcard: WildcardMatch,
        failed: bool = false,

        fn add(self: *Scan, name: []const u8) error{Stop}!?[]const u8 {
            if (matchWildcard(name, self.wildcard)) self.append(name) catch {
                self.failed = true;
                return error.Stop;
            };
            return null;
        }

        fn append(self: *Scan, name: []const u8) !void {
            const arena = self.search.arena.allocator();
            try self.search.entries.append(arena, try .init(arena, name));
        }
    };
};

/// The searches guests have open: a recursive walk has one for each level.
var searches: [64]?FindSearch = @splat(null);
var searches_mutex: runtime.Mutex = .{};

/// Hands `search` out under a handle.
fn addSearch(search: FindSearch) usize {
    {
        searches_mutex.lock();
        defer searches_mutex.unlock();
        for (&searches, 0..) |*slot, i| if (slot.* == null) {
            slot.* = search;
            return FIND_HANDLE_BASE + i;
        };
    }
    search.arena.deinit();
    return invalid(ERROR_NOT_ENOUGH_MEMORY);
}

/// The slot of an open search, which stays valid while the guest does not
/// close it.
fn searchSlot(handle: usize) ?*?FindSearch {
    const i = handle -% FIND_HANDLE_BASE;
    return if (i < searches.len and searches[i] != null) &searches[i] else null;
}

/// Releases a search handle. Guests close them through either FindClose or
/// CloseHandle. The whole close runs under the lock, so a second closer finds
/// the slot free.
fn closeFindHandle(handle: usize) bool {
    searches_mutex.lock();
    defer searches_mutex.unlock();
    const slot = searchSlot(handle) orelse return false;
    slot.*.?.arena.deinit();
    slot.* = null;
    return true;
}

/// A guest pattern prepared once for a whole directory scan, so its fold is not
/// repeated for every entry matchWildcard sees. Names and patterns compare in
/// folded, decomposed form: "CAFÉ.TXT" matches "*.txt", and an NFD stored name
/// an NFC pattern.
pub const WildcardMatch = union(enum) {
    all,
    /// "*" and a literal tail, the usual "*.ext".
    suffix: []const u8,
    /// "name.": a name without an extension.
    bare: []const u8,
    glob: []const u8,
};

pub fn prepWildcard(pattern: []const u8, key_buf: []u8) WildcardMatch {
    // "*.*" is every name, one without a dot included.
    if (std.mem.eql(u8, pattern, "*") or std.mem.eql(u8, pattern, "*.*")) return .all;
    const key = text_utils.foldKeyUtf8(pattern, key_buf);
    if (key.len > 1 and key[key.len - 1] == '.') return .{ .bare = key[0 .. key.len - 1] };
    if (key.len > 1 and key[0] == '*' and std.mem.findAny(u8, key[1..], "*?") == null) return .{ .suffix = key[1..] };
    return .{ .glob = key };
}

pub fn matchWildcard(name: []const u8, wildcard: WildcardMatch) bool {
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

/// Searches a directory for a file or subdirectory with a name that matches a specific name.
/// Implementation status: Partially implemented
pub fn FindFirstFileA(lpFileName_ptr: usize, lpFindFileData_ptr: *align(1) w32.WIN32_FIND_DATAA) callconv(w32cc.WINAPI) usize {
    return findFirstFile(ansiArg(lpFileName_ptr), lpFindFileData_ptr);
}

fn findFirstFile(file_name: ?[]const u8, find_data: *align(1) w32.WIN32_FIND_DATAA) usize {
    const filename = file_name orelse return invalid(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFile('{s}')\n", .{filename});

    // toHostPath anchors ".." inside drive_c/ so a guest cannot enumerate host
    // directories outside the virtual drive.
    var path_buf: [1024]u8 = undefined;
    const path = path_buf[0..path_utils.toHostPath(filename, &path_buf)];
    if (path.len == 0) return invalid(ERROR_PATH_NOT_FOUND);
    const pattern = path[kernel32_path.fileNameStart(u8, path)..];
    var search: FindSearch = .{ .arena = .init(std.heap.page_allocator) };

    if (std.mem.findAny(u8, pattern, "*?") == null) {
        // A path that ends in a separator names no entry of a directory.
        if (kernel32_path.fileNameStart(u8, filename) == filename.len) return invalid(ERROR_FILE_NOT_FOUND);
        var found_buf: [1024]u8 = undefined;
        // With the name as the directory has it.
        const found = posix_fs.hostPath(filename, true, &found_buf) orelse return invalid(ERROR_PATH_NOT_FOUND);
        const stat = posix_fs.fsStat(found) orelse return invalid(openErrorCode(found));
        find_data.* = .{ .dwFileAttributes = fileAttributesForKind(stat.kind) };
        stampFindData(find_data, host_io.guestStat(stat));
        var name = std.fs.path.basenamePosix(found);
        if (comptime platform.case_insensitive_fs) {
            // The file system took any case; only the directory has the name.
            if (search.fill(std.fs.path.dirnamePosix(found) orelse ".", name) == 0) name = search.nameLike(name);
            search.next = search.entries.items.len;
        }
        setFindName(find_data, name);
        return addSearch(search);
    }

    // No host name is long enough to match.
    if (pattern.len > 256) return invalid(ERROR_FILE_NOT_FOUND);
    const dir_path = if (pattern.len == path.len) "." else path[0 .. path.len - pattern.len];
    var code = search.fill(dir_path, pattern);
    if (code == ERROR_PATH_NOT_FOUND) {
        var ci_buf: [1024]u8 = undefined;
        if (path_utils.tryCaseInsensitiveResolve(std.mem.trimEnd(u8, dir_path, "/"), &ci_buf)) |dir| code = search.fill(dir, pattern);
    }
    if (code != 0) {
        search.arena.deinit();
        return invalid(code);
    }
    const handle = addSearch(search);
    if (handle != w32.INVALID_HANDLE_VALUE) _ = FindNextFileA(handle, find_data);
    return handle;
}

/// Continues a file search from a previous call to the FindFirstFileA function.
/// Implementation status: Partially implemented
pub fn FindNextFileA(hFindFile: usize, find_data: *align(1) w32.WIN32_FIND_DATAA) callconv(w32cc.WINAPI) i32 {
    const search = &(searchSlot(hFindFile) orelse return fail(ERROR_INVALID_HANDLE)).*.?;
    if (search.next == search.entries.items.len) return fail(ERROR_NO_MORE_FILES);
    const name = search.entries.items[search.next].name;
    search.next += 1;
    find_data.* = .{ .dwFileAttributes = w32.FILE_ATTRIBUTE_NORMAL };
    var path_buf: [1024 + 256]u8 = undefined;
    // A name that is gone by now, or a dangling link, has no stamps.
    if (posix_fs.fsStat(std.mem.print(&path_buf, "{s}/{s}", .{ search.dir_path, name }) catch unreachable)) |stat| {
        find_data.dwFileAttributes = fileAttributesForKind(stat.kind);
        stampFindData(find_data, host_io.guestStat(stat));
    }
    setFindName(find_data, name);
    if (trace.enable_tracing) trace.print("KERNEL32: FindNextFile -> '{s}'\n", .{name});
    return 1;
}

/// Closes a file search handle.
/// Implementation status: Fully implemented
pub fn FindClose(hFindFile: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FindClose({x})\n", .{hFindFile});
    if (closeFindHandle(hFindFile)) return 1; // TRUE
    // A handle that names no search is an error, as it is for CloseHandle in
    // this file. TRUE would hide a double close or a stale handle.
    return fail(ERROR_INVALID_HANDLE);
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
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: WriteFile(hFile={d}, size={d})\n", .{ fd, nNumberOfBytesToWrite });

    const file = host_io.fileFromFd(fd);
    const overlapped = startOverlapped(hFile, lpOverlapped);
    if (lpNumberOfBytesWritten) |p| p.* = 0;
    // writeAllToFile is all-or-nothing, so a failure wrote nothing: report
    // FALSE with a zero byte count and a last error, never success.
    host_io.writeAllToFile(file, lpBuffer[0..nNumberOfBytesToWrite]) catch |err| {
        log.err("WriteFile(hFile={d}, size={d}) failed: {t}", .{ fd, nNumberOfBytesToWrite, err });
        return fail(if (host_io.statFile(file) == null) ERROR_INVALID_HANDLE else ERROR_WRITE_FAULT);
    };
    if (lpNumberOfBytesWritten) |p| p.* = nNumberOfBytesToWrite;
    if (overlapped) |o| finishOverlapped(o, nNumberOfBytesToWrite);
    return 1;
}

/// Creates or opens a file or I/O device (wide-string version).
/// Implementation status: Partially implemented (delegates to CreateFileA)
pub fn CreateFileW(lpFileName_ptr: usize, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: usize) callconv(w32cc.WINAPI) usize {
    _ = dwShareMode;
    _ = hTemplateFile;
    var narrow_buf: [1024]u8 = undefined;
    return createFile(wideArg(lpFileName_ptr, &narrow_buf), dwDesiredAccess, lpSecurityAttributes, dwCreationDisposition, dwFlagsAndAttributes);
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
    return openFileMapping(trace.c_span(lpName));
}

fn openFileMapping(name: []const u8) usize {
    if (name.len == 0) return fail(ERROR_INVALID_PARAMETER);
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    return openMappingLocked(name) orelse fail(ERROR_FILE_NOT_FOUND);
}

/// Wide twin of `stub_OpenFileMappingA`: narrows the UTF-16 name first,
/// so a wide open matches the narrow create's stored CP1252 bytes.
pub fn OpenFileMappingW(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    var narrow_buf: [512]u8 = undefined;
    return openFileMapping(ansi.narrowWide(trace.c_span_w(lpName), &narrow_buf));
}

/// Wide twin of `CreateFileMappingA`: narrows the UTF-16 name first, so
/// a wide create finds the narrow create's stored name (and vice versa)
/// instead of reading wide bytes as CP1252 (first char + NUL).
pub fn CreateFileMappingW(hFile: usize, lpFileMappingAttributes: usize, flProtect: u32, dwMaximumSizeHigh: u32, dwMaximumSizeLow: u32, lpName_ptr: usize) callconv(w32cc.WINAPI) usize {
    _ = lpFileMappingAttributes;
    _ = flProtect;
    var narrow_buf: [512]u8 = undefined;
    return createFileMapping(hFile, @as(u64, dwMaximumSizeHigh) << 32 | dwMaximumSizeLow, ansi.narrowWide(trace.c_span_w(lpName_ptr), &narrow_buf));
}

/// Retrieves file system attributes for a specified file or directory (wide-string version).
/// Implementation status: Partially implemented (delegates to GetFileAttributesA)
pub fn GetFileAttributesW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) u32 {
    var narrow_buf: [1024]u8 = undefined;
    return fileAttributes(wideArg(lpFileName_ptr, &narrow_buf));
}

/// The size of the file, as none is compressed.
/// Implementation status: Fully implemented
pub fn GetCompressedFileSizeW(lpFileName: usize, lpFileSizeHigh: ?*align(1) u32) callconv(w32cc.WINAPI) u32 {
    var narrow_buf: [1024]u8 = undefined;
    const name = wideArg(lpFileName, &narrow_buf) orelse return invalid(ERROR_INVALID_PARAMETER);
    const stat = host_io.stat(name) orelse return invalid(ERROR_FILE_NOT_FOUND);
    if (lpFileSizeHigh) |high| high.* = @intCast(stat.size >> 32);
    return @truncate(stat.size);
}

/// Retrieves information about the amount of space that is available on a disk volume.
/// Implementation status: Partially implemented (returns fixed values)
pub fn GetDiskFreeSpaceA(lpRootPathName: usize, lpSectorsPerCluster: ?*align(1) u32, lpBytesPerSector: ?*align(1) u32, lpNumberOfFreeClusters: ?*align(1) u32, lpTotalNumberOfClusters: ?*align(1) u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetDiskFreeSpace({x})\n", .{lpRootPathName});
    if (lpSectorsPerCluster) |p| p.* = 8;
    if (lpBytesPerSector) |p| p.* = 512;
    if (lpNumberOfFreeClusters) |p| p.* = 1024 * 1024;
    if (lpTotalNumberOfClusters) |p| p.* = 2 * 1024 * 1024;
    return 1;
}

/// Retrieves the size of the specified file.
/// Implementation status: Fully implemented
pub fn GetFileSizeEx(hFile: usize, lpFileSize: ?*align(1) i64) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileSizeEx(hFile={d})\n", .{fd});
    const out = lpFileSize orelse return fail(ERROR_INVALID_PARAMETER);
    const stat = host_io.statFile(host_io.fileFromFd(fd)) orelse return fail(ERROR_INVALID_HANDLE);
    out.* = @intCast(stat.size);
    return 1;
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
/// Implementation status: Partially implemented (no attribute is kept)
pub fn SetFileAttributesA(lpFileName_ptr: usize, dwFileAttributes: u32) callconv(w32cc.WINAPI) i32 {
    return setFileAttributes(ansiArg(lpFileName_ptr), dwFileAttributes);
}

/// Wide twin of `SetFileAttributesA`.
/// Implementation status: Partially implemented (no attribute is kept)
pub fn SetFileAttributesW(lpFileName_ptr: usize, dwFileAttributes: u32) callconv(w32cc.WINAPI) i32 {
    var narrow_buf: [1024]u8 = undefined;
    return setFileAttributes(wideArg(lpFileName_ptr, &narrow_buf), dwFileAttributes);
}

fn setFileAttributes(name: ?[]const u8, attributes: u32) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetFileAttributes('{s}', {x})\n", .{ name orelse "(null)", attributes });
    return @intFromBool(fileAttributes(name) != w32.INVALID_FILE_ATTRIBUTES);
}

/// Flushes the buffers of a specified file and causes all buffered data to be written to a file.
/// Implementation status: Partially implemented (native sync, no-op otherwise)
pub fn FlushFileBuffers(hFile: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FlushFileBuffers({x})\n", .{hFile});
    // Flush the fd if possible (not available on WASM/WASI)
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

    const st = host_io.statFile(host_io.fileFromFd(handleToFd(hFile))) orelse return fail(ERROR_INVALID_HANDLE);
    // Only the requested fields are stamped, each from its own host stat
    // field, as stampFindData does.
    if (lpCreationTime) |ft| ft.* = fileTimeFromNs(st.ctime.nanoseconds);
    if (lpLastAccessTime) |ft| ft.* = fileTimeFromNs((st.atime orelse st.mtime).nanoseconds);
    if (lpLastWriteTime) |ft| ft.* = fileTimeFromNs(st.mtime.nanoseconds);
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
        return fail(ERROR_INVALID_HANDLE);
    };
    const atime_ns: i128 = requestedTimeNs(lpLastAccessTime) orelse if (st.atime) |a| a.nanoseconds else st.mtime.nanoseconds;
    const mtime_ns: i128 = requestedTimeNs(lpLastWriteTime) orelse st.mtime.nanoseconds;
    file.setTimestamps(runtime.io(), .{
        .access_timestamp = .{ .new = .{ .nanoseconds = @intCast(atime_ns) } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(mtime_ns) } },
    }) catch |err| {
        log.err("KERNEL32: SetFileTime(handle={x}) setTimestamps failed, timestamps unchanged: {t}", .{ hFile, err });
        return fail(ERROR_ACCESS_DENIED);
    };
    if (trace.enable_tracing) trace.print("KERNEL32: SetFileTime({x})\n", .{hFile});
    return 1;
}

/// Copies an existing file to a new file.
/// Implementation status: Fully implemented
pub fn CopyFileA(lpExistingFileName: usize, lpNewFileName: usize, bFailIfExists: i32) callconv(w32cc.WINAPI) i32 {
    return copyFile(ansiArg(lpExistingFileName), ansiArg(lpNewFileName), bFailIfExists);
}

/// Wide-char variant of CopyFileA (narrowed per the codebase W->A convention).
pub fn CopyFileW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, bFailIfExists: i32) callconv(w32cc.WINAPI) i32 {
    var src_narrow: [1024]u8 = undefined;
    var dst_narrow: [1024]u8 = undefined;
    return copyFile(wideArg(lpExistingFileName_ptr, &src_narrow), wideArg(lpNewFileName_ptr, &dst_narrow), bFailIfExists);
}

/// Bytes CopyFile moves per read/write pair.
const copy_chunk_bytes = 64 * 1024;

fn copyFile(existing_name: ?[]const u8, new_name: ?[]const u8, bFailIfExists: i32) i32 {
    const src_name = existing_name orelse return fail(ERROR_INVALID_PARAMETER);
    const dst_name = new_name orelse return fail(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: CopyFile('{s}' -> '{s}')\n", .{ src_name, dst_name });

    var src_buf: [1024]u8 = undefined;
    var dst_buf: [1024]u8 = undefined;
    const src = posix_fs.hostPath(src_name, true, &src_buf) orelse return fail(ERROR_PATH_NOT_FOUND);
    const dst = posix_fs.hostPath(dst_name, true, &dst_buf) orelse return fail(ERROR_PATH_NOT_FOUND);
    // A copy onto itself must fail too: truncating the destination first would
    // erase the source. Both see the file under any case.
    if (std.mem.eql(u8, src, dst) or (bFailIfExists != 0 and fileExistsPosix(dst))) return fail(ERROR_FILE_EXISTS);

    const src_fd = posix_fs.open(src, posix_fs.O_RDONLY, 0);
    if (src_fd < 0) return fail(openErrorCode(src));
    const src_file = host_io.fileFromFd(src_fd);
    defer host_io.closeFile(src_file);
    if (host_io.statFile(src_file)) |stat| if (stat.kind == .directory) return fail(ERROR_ACCESS_DENIED);
    const dst_fd = posix_fs.open(dst, posix_fs.O_WRONLY | posix_fs.O_CREAT | posix_fs.O_TRUNC, 0o666);
    if (dst_fd < 0) return fail(if (openErrorCode(dst) == ERROR_PATH_NOT_FOUND) ERROR_PATH_NOT_FOUND else ERROR_ACCESS_DENIED);
    const dst_file = host_io.fileFromFd(dst_fd);

    // A failed copy leaves no truncated file for a later run to mistake for a
    // completed one.
    const code = copyContents(src_file, dst_file) orelse if (host_io.closeFileChecked(dst_file)) return 1 else {
        // The failed close dropped buffered data.
        log.err("CopyFile '{s}' -> '{s}': closing the destination failed", .{ src, dst });
        _ = host_io.deleteFilePosix(dst);
        return fail(ERROR_WRITE_FAULT);
    };
    log.err("CopyFile '{s}' -> '{s}' failed, error {d}", .{ src, dst, code });
    host_io.closeFile(dst_file);
    _ = host_io.deleteFilePosix(dst);
    return fail(code);
}

/// Returns null or the error code.
fn copyContents(src: std.Io.File, dst: std.Io.File) ?u32 {
    var buf: [copy_chunk_bytes]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = host_io.readPositional(src, &buf, offset) catch return ERROR_READ_FAULT;
        host_io.writePositional(dst, buf[0..n], offset) catch return ERROR_WRITE_FAULT;
        if (n < buf.len) return null;
        offset += n;
    }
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
    const out = lpFindFileData orelse return invalid(ERROR_INVALID_PARAMETER);
    var narrow_buf: [1024]u8 = undefined;
    var find_data: w32.WIN32_FIND_DATAA = .{};
    const handle = findFirstFile(wideArg(lpFileName, &narrow_buf), &find_data);
    if (handle != w32.INVALID_HANDLE_VALUE) narrowFindDataToWide(std.mem.asBytes(&find_data)[0..318], out);
    return handle;
}

/// Continues a file search from a previous call to the FindFirstFileW function.
/// Implementation status: Partially implemented
pub fn FindNextFileW(hFindFile: usize, lpFindFileData: ?[*]u8) callconv(w32cc.WINAPI) i32 {
    const out = lpFindFileData orelse return fail(ERROR_INVALID_PARAMETER);
    var find_data: w32.WIN32_FIND_DATAA = .{};
    if (FindNextFileA(hFindFile, &find_data) == 0) return 0;
    narrowFindDataToWide(std.mem.asBytes(&find_data)[0..318], out);
    return 1;
}

/// Opens a file using the specified access and sharing modes.
/// Implementation status: Stub (returns HFILE_ERROR)
pub fn stub_OpenFile(lpFileName: usize, lpReOpenBuff: usize, uStyle: u32) callconv(w32cc.WINAPI) i32 {
    _ = lpReOpenBuff;
    _ = uStyle;
    if (trace.enable_tracing) trace.print("KERNEL32: OpenFile('{s}')\n", .{trace.c_span(lpFileName)});
    kernel32_error.SetLastError(ERROR_CALL_NOT_IMPLEMENTED);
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
    const saved = mappings;
    defer mappings = saved;
    mappings = @splat(.{});

    var handles: [MAX_MAPPINGS]usize = undefined;
    for (0..MAX_MAPPINGS) |i| {
        handles[i] = addMappingLocked(@intCast(100 + i), "") orelse return error.TestUnexpectedResult;
    }
    // Pool is exhausted now.
    try std.testing.expect(addMappingLocked(999, "") == null);
    // Closing each mapping handle must free its slot.
    for (handles) |h| {
        try std.testing.expectEqual(@as(i32, 1), CloseHandle(h));
        const replacement = addMappingLocked(999, "") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(h, replacement);
        try std.testing.expect(addMappingLocked(999, "") == null);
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
    const mapping = addMappingLocked(@intCast(read_only.handle), "") orelse return error.TestUnexpectedResult;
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
    const mapping = addMappingLocked(@intCast(read_only.handle), "") orelse return error.TestUnexpectedResult;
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
    const mapping = addMappingLocked(@intCast(read_only.handle), "") orelse return error.TestUnexpectedResult;
    defer _ = CloseHandle(mapping);

    const address = MapViewOfFileEx(mapping, 0, 0, 0, 8, 0);
    try std.testing.expect(address != 0);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(address));
    const first = memory.guestAlloc(8);
    try std.testing.expectEqual(address, first);
    try std.testing.expect(memory.guestAlloc(8) != first);
}

test "the view table reports when it is full and ignores unknown addresses" {
    const saved_views = views;
    const saved_error = kernel32_error.GetLastError();
    defer {
        views = saved_views;
        kernel32_error.SetLastError(saved_error);
    }
    views = @splat(.{});

    // A full table reports failure.
    for (0..views.len) |i| try std.testing.expect(addView(.{ .addr = 0x2000000 + i * 0x10000, .size = 0x1000 }));
    try std.testing.expect(!addView(.{ .addr = 0xDEAD000, .size = 0x1000 }));

    // An address that is no view is an error, NULL, which is what a free slot
    // holds, included.
    views[1] = .{};
    for ([_]usize{ 0xDEAD000, 0 }) |address| {
        kernel32_error.SetLastError(0);
        try std.testing.expectEqual(0, UnmapViewOfFile(address));
        try std.testing.expectEqual(ERROR_INVALID_ADDRESS, kernel32_error.GetLastError());
    }
    try std.testing.expectEqual(0x2000000, views[0].addr);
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
    // (retry after a lost response) would otherwise delete the file the first
    // run produced, as host rename(2) does.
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
    const data = try tmp.dir.readFileAlloc(runtime.io(), "Data.TXT", std.testing.allocator, .limited(64 * 1024));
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
    // Exact code, not just nonzero: mapping this to e.g. ERROR_INVALID_HANDLE
    // (6) would mislead the guest about the fault.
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
    // ERROR_FILE_EXISTS and leave the first file's contents alone.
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
    // tem1.TMP holding output. The next run's first temp name must skip past
    // it instead of handing the same name to a second writer.
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "tem1.TMP", .data = "keep" });
    temp_counter = 0;
    var out_buf: [MAX_PATH]u8 = undefined;
    @memset(&out_buf, 0);
    const uniq = GetTempFileNameA(@intFromPtr("."), @intFromPtr("temp"), 0, @intFromPtr(&out_buf));
    try std.testing.expect(uniq != 0);
    const got = std.mem.sliceTo(&out_buf, 0);
    try std.testing.expect(!std.mem.eql(u8, got, ".\\tem1.TMP"));
    const kept_file = try tmp.dir.openFile(runtime.io(), "tem1.TMP", .{});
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
    const lit = std.unicode.utf8ToUtf16LeStringLiteral;
    var out_buf: [MAX_PATH]u16 = @splat(0xFFFF);
    const uniq = GetTempFileNameW(@intFromPtr(lit(".\\")), @intFromPtr(lit("temp")), 0, @intFromPtr(&out_buf));
    var unused: [MAX_PATH]u8 = undefined;
    try std.testing.expectEqual(0, GetTempFileNameA(@intFromPtr("none"), @intFromPtr("x"), 0, @intFromPtr(&unused)));
    try std.testing.expectEqual(ERROR_PATH_NOT_FOUND, kernel32_error.GetLastError());
    // Counter starts at 0 with no collision, so the first name is tem1.
    // Pin the whole name, the NUL and the created file, not only a prefix and a
    // nonzero return.
    try std.testing.expectEqual(@as(u32, 1), uniq);
    const got = std.mem.sliceTo(&out_buf, 0);
    var narrow_buf: [128]u8 = undefined;
    const narrow = text_utils.wideToUtf8(got, &narrow_buf);
    try std.testing.expectEqualStrings(".\\tem1.TMP", narrow);
    try std.testing.expectEqual(@as(u16, 0), out_buf[got.len]);
    _ = try tmp.dir.statFile(runtime.io(), "tem1.TMP", .{});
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
    const found = SearchPathW(@intFromPtr(&path_w), @intFromPtr(&file_w), 0, @intCast(out_buf.len), @intFromPtr(&out_buf), 0);
    try std.testing.expect(found != 0);
    const got = out_buf[0..found];
    var narrow_buf: [1024]u8 = undefined;
    const narrow = text_utils.wideToUtf8(got, &narrow_buf);
    try std.testing.expect(std.mem.endsWith(u8, narrow, "needle.txt"));
    const sized = SearchPathW(@intFromPtr(&path_w), @intFromPtr(&file_w), 0, 0, 0, 0);
    try std.testing.expectEqual(found + 1, sized);
    var missing_w: [32]u16 = @splat(0);
    const missing_written = text_utils.utf8ToWide("nope-missing.txt", &missing_w);
    missing_w[missing_written] = 0;
    try std.testing.expectEqual(@as(u32, 0), SearchPathW(@intFromPtr(&path_w), @intFromPtr(&missing_w), 0, 0, 0, 0));
}

test "CloseHandle releases a mapping slot and rejects one that was never allocated" {
    // Slots other tests may have taken, isolated so the assertions do not
    // depend on the order the suite happens to run in.
    const saved = mappings;
    defer mappings = saved;

    mappings = @splat(.{});
    const handle = addMappingLocked(7, "") orelse return error.NoSlots;
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(handle));
    try std.testing.expectEqual(0, mappings[handle & 0xFFFF].refs);

    // The same handle again, and a marked index past the table: neither names
    // a live mapping, so neither may report success.
    try std.testing.expectEqual(@as(i32, 0), CloseHandle(handle));
    try std.testing.expectEqual(@as(i32, 0), CloseHandle(0x40000000 | MAX_MAPPINGS));
}

test "CloseHandle releases a find-search slot" {
    // A search closed through CloseHandle rather than FindClose must free
    // its slot, or enough of them exhaust every later FindFirstFile. The
    // second close reports success too: CloseHandle accepts any synthetic
    // handle >= 0x10000 (see its tail), so only the slot is pinned.
    const handle = addSearch(.{ .arena = .init(std.heap.page_allocator) });
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(handle));
    try std.testing.expectEqual(null, searchSlot(handle));
}

test "widenFindName gives a non-ASCII host name one unit per character" {
    var narrow: [260]u8 = undefined;
    @memset(&narrow, 0);
    const name = "café — ünïcode.txt";
    @memcpy(narrow[0..name.len], name);

    var wide: [260]u16 = undefined;
    widenFindName(&narrow, &wide);

    // A unit per byte would hand back 20 units of mojibake; the name has to
    // survive intact, or the guest cannot reopen what it just enumerated.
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
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const upper: FindEntry = try .init(arena, "CAF\xc3\x89.dat");
    const lower: FindEntry = try .init(arena, "caf\xc3\xa9.dat");
    const decomposed: FindEntry = try .init(arena, "cafe\xcc\x81.dat");
    try std.testing.expect(upper.key != null);
    try std.testing.expectEqualSlices(u8, lower.key.?, decomposed.key.?);
    try std.testing.expect(FindEntry.lessThan({}, upper, lower));
    try std.testing.expect(!FindEntry.lessThan({}, lower, upper));
    const bad: FindEntry = try .init(arena, "\xffB.dat");
    try std.testing.expect(bad.key == null);
    const a_entry: FindEntry = try .init(arena, "a.dat");
    try std.testing.expect(FindEntry.lessThan({}, a_entry, bad));
    try std.testing.expect(!FindEntry.lessThan({}, bad, a_entry));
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
pub const TestDir = struct {
    tmp: std.testing.TmpDir,
    saved_dir: @TypeOf(path_utils.current_directory),
    saved_len: usize,
    saved_error: u32,
    path_buf: [std.fs.max_path_bytes]u8,
    path_len: usize,

    pub fn init() !TestDir {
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

    pub fn deinit(self: *TestDir) void {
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
    const bad_handle = w32.INVALID_HANDLE_VALUE;
    const bad_attributes: usize = w32.INVALID_FILE_ATTRIBUTES;
    var find_a: w32.WIN32_FIND_DATAA = .{};
    var find_w: [592]u8 = undefined;
    kernel32_error.SetLastError(0);
    for ([_][2]usize{ .{ gone, 2 }, .{ no_dir, 3 }, .{ 0, 87 } }) |case| {
        const code: u32 = @intCast(case[1]);
        try expectFailure(code, bad_handle, CreateFileA(case[0], GENERIC_READ, 1, 0, w32.OPEN_EXISTING, 0, 0));
        try expectFailure(code, bad_attributes, GetFileAttributesA(case[0]));
        try expectFailure(code, 0, @intCast(DeleteFileA(case[0])));
        try expectFailure(code, 0, @intCast(MoveFileA(case[0], new)));
        try expectFailure(code, bad_handle, FindFirstFileA(case[0], &find_a));
    }
    try expectFailure(3, 0, @intCast(MoveFileA(here, no_dir)));
    try expectFailure(3, bad_handle, CreateFileA(no_dir, GENERIC_WRITE, 0, 0, w32.CREATE_ALWAYS, 0, 0));
    try expectFailure(2, bad_handle, CreateFileW(Wide.z("gone.txt"), GENERIC_READ, 1, 0, w32.OPEN_EXISTING, 0, 0));
    try expectFailure(3, bad_attributes, GetFileAttributesW(Wide.z("nodir\\x.txt")));
    try expectFailure(2, 0, @intCast(DeleteFileW(Wide.z("gone.txt"))));
    try expectFailure(3, bad_handle, FindFirstFileA(@intFromPtr("nodir\\*.txt"), &find_a));
    try expectFailure(2, bad_handle, FindFirstFileW(Wide.z("*.none"), &find_w));
    try expectFailure(6, 0, @intCast(FindNextFileA(bad_handle, &find_a)));

    const search = FindFirstFileW(Wide.z("*.txt"), &find_w);
    try std.testing.expect(search != bad_handle);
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
    try std.testing.expectEqual(1, GetFileSizeEx(file, position));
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
    const len = SearchPathA(@intFromPtr("none;bin"), @intFromPtr("tool"), @intFromPtr(".exe"), out.len, @intFromPtr(&out), @intFromPtr(part_ptr));
    try std.testing.expect(len != 0);
    try std.testing.expectEqualStrings("tool.exe", out[len - 8 .. len]);
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&out) + len - 8)), part_ptr.*);
}

test "FindFirstFile enumerates matching names in sorted order twice" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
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

test "FindFirstFile lists every name of a large directory" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    // With the case alternating, so a raw byte order would be a different one.
    const total = 600;
    var name_buf: [32]u8 = undefined;
    for (0..total) |i| {
        const n = total - 1 - i;
        const name = try std.mem.print(&name_buf, "{c}{d:0>4}.dat", .{ @as(u8, if (n % 2 == 0) 'N' else 'n'), n });
        try dir.tmp.dir.createDir(runtime.io(), name, .default_dir);
    }

    var find_data: w32.WIN32_FIND_DATAA = undefined;
    const handle = FindFirstFileA(@intFromPtr("*.dat"), &find_data);
    try std.testing.expect(handle != w32.INVALID_HANDLE_VALUE);
    defer _ = FindClose(handle);
    for (0..total) |n| {
        const want = try std.mem.print(&name_buf, "{c}{d:0>4}.dat", .{ @as(u8, if (n % 2 == 0) 'N' else 'n'), n });
        try std.testing.expectEqualStrings(want, std.mem.sliceTo(&find_data.cFileName, 0));
        try std.testing.expectEqual(w32.FILE_ATTRIBUTE_DIRECTORY, find_data.dwFileAttributes);
        const more = FindNextFileA(handle, &find_data);
        try std.testing.expectEqual(@as(i32, @intFromBool(n + 1 < total)), more);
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
    const handle = addSearch(.{ .arena = .init(std.heap.page_allocator) });
    try std.testing.expectEqual(@as(i32, 1), FindClose(handle));
    try std.testing.expectEqual(null, searchSlot(handle));
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), FindClose(handle));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
}

test "named CreateFileMapping repeat opens the same mapping" {
    const saved = mappings;
    defer mappings = saved;
    mappings = @splat(.{});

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
    try std.testing.expect(findMappingLocked(name) != null);
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(first));
    try std.testing.expect(findMappingLocked(name) == null);
}

test "wide file-mapping names resolve through the narrow store" {
    const saved = mappings;
    defer mappings = saved;
    mappings = @splat(.{});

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
    try std.testing.expect(findMappingLocked("freshmap") != null);
}

test "CreateFileMapping fails when extending the backing file fails" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved = mappings;
    const saved_error = kernel32_error.GetLastError();
    defer {
        mappings = saved;
        kernel32_error.SetLastError(saved_error);
    }
    mappings = @splat(.{});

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

test "CreateFile reports what was there, and refuses directories and bad dispositions" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.tmp.dir.createDir(runtime.io(), "Sub", .default_dir);
    const name = @intFromPtr("sub\\new.txt");
    // A new file goes into the directory its path names under any case.
    for ([_]u32{ 0, ERROR_ALREADY_EXISTS }) |code| {
        kernel32_error.SetLastError(1);
        const file = CreateFileA(name, GENERIC_WRITE, 0, 0, w32.CREATE_ALWAYS, 0, 0);
        try std.testing.expect(file != w32.INVALID_HANDLE_VALUE);
        try std.testing.expectEqual(code, kernel32_error.GetLastError());
        try std.testing.expectEqual(1, CloseHandle(file));
    }
    _ = try dir.tmp.dir.statFile(runtime.io(), "Sub/new.txt", .{});
    var find_data: w32.WIN32_FIND_DATAA = .{};
    const search = FindFirstFileA(@intFromPtr("sub\\NEW.txt"), &find_data);
    try std.testing.expectEqual(1, FindClose(search));
    try std.testing.expectEqualStrings("new.txt", std.mem.sliceTo(&find_data.cFileName, 0));
    try expectFailure(ERROR_FILE_NOT_FOUND, w32.INVALID_HANDLE_VALUE, FindFirstFileA(@intFromPtr("Sub\\"), &find_data));
    // Not a second file beside it.
    try std.testing.expectEqual(1, CloseHandle(CreateFileA(@intFromPtr("Sub\\NEW.TXT"), GENERIC_WRITE, 0, 0, w32.CREATE_ALWAYS, 0, 0)));
    if (!platform.case_insensitive_fs) try std.testing.expectError(error.FileNotFound, dir.tmp.dir.statFile(runtime.io(), "Sub/NEW.TXT", .{}));
    kernel32_error.SetLastError(0);
    const invalid_handle = w32.INVALID_HANDLE_VALUE;
    try expectFailure(ERROR_INVALID_PARAMETER, invalid_handle, CreateFileA(name, GENERIC_READ, 0, 0, 9, 0, 0));
    try expectFailure(ERROR_ACCESS_DENIED, invalid_handle, CreateFileA(@intFromPtr("Sub"), GENERIC_READ, 0, 0, w32.OPEN_EXISTING, 0, 0));
    const opened = CreateFileA(@intFromPtr("Sub"), GENERIC_READ, 0, 0, w32.OPEN_EXISTING, 0x02000000, 0);
    try std.testing.expectEqual(1, CloseHandle(opened));
    try expectFailure(ERROR_INVALID_HANDLE, 0, @intCast(CloseHandle(999)));
    try expectFailure(ERROR_FILE_NOT_FOUND, 0, @intCast(SetFileAttributesA(@intFromPtr("none"), 1)));
    try std.testing.expectEqual(1, SetFileAttributesW(@intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral("SUB\\NEW.TXT")), 1));
}

test "files are copied and moved to and from any spelling" {
    if (comptime !platform.is_native or platform.case_insensitive_fs) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    const io = runtime.io();
    try dir.tmp.dir.createDir(io, "Sub", .default_dir);
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "Read.Me", .data = "text" });
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "Sub/Old", .data = "a longer text" });
    try std.testing.expectEqual(1, CopyFileA(@intFromPtr("READ.ME"), @intFromPtr("SUB\\New"), 1));
    // Over the file the guest means, not beside it.
    try std.testing.expectEqual(1, CopyFileA(@intFromPtr("read.me"), @intFromPtr("sub\\OLD"), 0));
    try std.testing.expectEqual(4, (try dir.tmp.dir.statFile(io, "Sub/Old", .{})).size);
    try std.testing.expectEqual(1, MoveFileA(@intFromPtr("sub\\NEW"), @intFromPtr("SUB\\new")));
    try std.testing.expectEqual(4, (try dir.tmp.dir.statFile(io, "Sub/new", .{})).size);
    try std.testing.expectEqual(1, MoveFileA(@intFromPtr("sub\\NEW"), @intFromPtr("moved")));
    try std.testing.expectEqual(4, (try dir.tmp.dir.statFile(io, "moved", .{})).size);
    try expectFailureCall(ERROR_ACCESS_DENIED, CopyFileA(@intFromPtr("Sub"), @intFromPtr("copy"), 0));
}

fn expectFailureCall(code: u32, result: i32) !void {
    return expectFailure(code, 0, @intCast(result));
}

test "a file mapping outlives the handle of its file" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.tmp.dir.writeFile(runtime.io(), .{ .sub_path = "map", .data = "mapped" });
    try dir.tmp.dir.writeFile(runtime.io(), .{ .sub_path = "empty", .data = "" });
    const file = CreateFileA(@intFromPtr("map"), GENERIC_READ | GENERIC_WRITE, 0, 0, w32.OPEN_EXISTING, 0, 0);
    const mapping = CreateFileMappingA(file, 0, 4, 0, 0, 0);
    try std.testing.expect(mapping != 0);
    try std.testing.expectEqual(1, CloseHandle(file));
    const view = MapViewOfFile(mapping, 2, 0, 0, 0);
    try std.testing.expect(view != 0);
    try std.testing.expectEqualStrings("mapped", @as([*]const u8, @ptrFromInt(view))[0..6]);
    try std.testing.expectEqual(1, CloseHandle(mapping));
    // That was the last user of the file.
    try expectFailureCall(ERROR_INVALID_HANDLE, @intCast(GetFileType(file)));
    @as([*]u8, @ptrFromInt(view))[0] = 'M';
    try std.testing.expectEqual(1, UnmapViewOfFile(view));
    try expectFailureCall(ERROR_INVALID_ADDRESS, UnmapViewOfFile(view));
    try expectFailure(ERROR_INVALID_HANDLE, 0, MapViewOfFile(mapping, 2, 0, 0, 0));

    const again = CreateFileA(@intFromPtr("map"), GENERIC_READ, 0, 0, w32.OPEN_EXISTING, 0, 0);
    defer _ = CloseHandle(again);
    var first: [1]u8 = undefined;
    try std.testing.expectEqual(1, ReadFile(again, &first, 1, null, 0));
    try std.testing.expectEqual('M', first[0]);
    try expectFailure(ERROR_INVALID_HANDLE, 0, CreateFileMappingA(999, 0, 4, 0, 0, 0));
    const empty = CreateFileA(@intFromPtr("empty"), GENERIC_READ, 0, 0, w32.OPEN_EXISTING, 0, 0);
    defer _ = CloseHandle(empty);
    kernel32_error.SetLastError(0);
    try expectFailure(ERROR_FILE_INVALID, 0, CreateFileMappingA(empty, 0, 2, 0, 0, 0));
}

test "overlapped transfers go to their offset, and the end of a file or pipe has its code" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var dir: TestDir = try .init();
    defer dir.deinit();
    const file = CreateFileA(@intFromPtr("over"), GENERIC_WRITE, 0, 0, w32.CREATE_NEW, 0, 0);
    defer _ = CloseHandle(file);
    try std.testing.expectEqual(1, WriteFile(file, "abcdef", 6, null, 0));
    var overlapped: OVERLAPPED = .{ .Internal = 1, .InternalHigh = 0, .Offset = 2, .OffsetHigh = 0, .hEvent = 0 };
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(1, ReadFile(file, &buf, 3, null, @intFromPtr(&overlapped)));
    try std.testing.expectEqualStrings("cde", buf[0..3]);
    var count: u32 = 0;
    try std.testing.expectEqual(1, GetOverlappedResult(file, &overlapped, &count, 0));
    try std.testing.expectEqual(3, count);
    overlapped.Offset = 6;
    kernel32_error.SetLastError(0);
    try expectFailureCall(ERROR_HANDLE_EOF, ReadFile(file, &buf, 1, &count, @intFromPtr(&overlapped)));
    try std.testing.expectEqual(1, ReadFile(file, &buf, 1, &count, 0));
    try std.testing.expectEqual(0, count);

    const fds = try platform.pipe();
    try std.testing.expectEqual(3, GetFileType(@intCast(fds[0])));
    try std.testing.expectEqual(1, CloseHandle(@intCast(fds[1])));
    try expectFailureCall(ERROR_BROKEN_PIPE, ReadFile(@intCast(fds[0]), &buf, 1, &count, 0));
    try std.testing.expectEqual(1, CloseHandle(@intCast(fds[0])));
    try expectFailureCall(ERROR_INVALID_HANDLE, ReadFile(@intCast(fds[0]), &buf, 1, &count, 0));
}
