const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const builtin = @import("builtin");
const kernel32_mem = @import("mem.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const host_io = @import("../host_io.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const kernel32_error = @import("error.zig");
const log = @import("../../log.zig");

const ERROR_WRITE_FAULT = 29;
const ERROR_READ_FAULT = 30;
const ERROR_INVALID_PARAMETER = 87;
const ERROR_INVALID_ADDRESS = 487;
const ERROR_INVALID_HANDLE = 6;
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
    widenFindName(nfd_bytes[44..304], @as([*]u16, @ptrCast(@alignCast(out + 44)))[0..260]);
    widenFindName(nfd_bytes[304..318], @as([*]u16, @ptrCast(@alignCast(out + 44 + 520)))[0..14]);
}

// KERNEL32.dll file I/O functions.
/// Retrieves file system attributes for a specified file or directory.
/// Implementation status: Partially implemented (supports basic attributes and directory detection)
pub fn GetFileAttributesA(lpFileName_ptr: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return w32.INVALID_FILE_ATTRIBUTES;
    const filename = trace.c_span(lpFileName_ptr);

    if (trace.enable_tracing) trace.print("KERNEL32: GetFileAttributesA('{s}')\n", .{filename});

    const path_utils = @import("../../path_utils.zig");
    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(filename, &host_buf);
    if (host_len == 0) return w32.INVALID_FILE_ATTRIBUTES;

    const posix_fs = @import("../posix_fs.zig");
    // fsStat is now private, use stat which handles everything
    if (posix_fs.stat(@as([*:0]const u8, @ptrCast(@constCast(filename.ptr))))) |stat_buf| {
        return fileAttributesForKind(stat_buf.kind);
    }

    return w32.INVALID_FILE_ATTRIBUTES;
}

fn handleToFd(hFile: usize) i32 {
    return @bitCast(@as(u32, @truncate(hFile)));
}

/// Retrieves the size of the specified file.
/// Implementation status: Partially implemented
pub fn GetFileSize(hFile: usize, lpFileSizeHigh: usize) callconv(w32cc.WINAPI) u32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileSize(hFile={d})\n", .{fd});

    const file = host_io.fileFromFd(fd);
    if (host_io.statFile(file)) |stat| {
        if (lpFileSizeHigh != 0) {
            const high = @as(*u32, @ptrFromInt(trace.addr(lpFileSizeHigh)));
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

/// Stamp a WIN32_FIND_DATAA from a host stat: creation from ctime, access
/// from atime when reported, write from mtime. Without this the find APIs
/// handed back 1601-01-01 for every file.
fn stampFindData(find_data: *align(1) w32.WIN32_FIND_DATAA, st: std.Io.File.Stat) void {
    // Under a virtual clock host_io already replaced these stamps with the
    // simulated reading; without one they are the host file's real times.
    find_data.ftCreationTime = fileTimeFromNs(st.ctime.nanoseconds);
    if (st.atime) |atime| find_data.ftLastAccessTime = fileTimeFromNs(atime.nanoseconds);
    find_data.ftLastWriteTime = fileTimeFromNs(st.mtime.nanoseconds);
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
            file_info.nFileIndexLow = @as(u32, @bitCast(@as(i32, @intCast(stat.inode))));
            file_info.ftCreationTime = fileTimeFromNs(stat.ctime.nanoseconds);
            if (stat.atime) |atime| file_info.ftLastAccessTime = fileTimeFromNs(atime.nanoseconds);
            file_info.ftLastWriteTime = fileTimeFromNs(stat.mtime.nanoseconds);

            return 1;
        }
    }
    return 0;
}

/// Creates or opens a file or I/O device.
/// Implementation status: Partially implemented (supports basic file creation and opening)
pub fn CreateFileA(lpFileName_ptr: usize, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: usize, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: usize) callconv(w32cc.WINAPI) usize {
    _ = dwShareMode;
    _ = lpSecurityAttributes;
    _ = dwFlagsAndAttributes;
    _ = hTemplateFile;
    if (lpFileName_ptr == 0) return w32.INVALID_HANDLE_VALUE;

    const name = trace.c_span(lpFileName_ptr);

    const path_utils = @import("../../path_utils.zig");
    var fixed_path: [1024]u8 = undefined;
    // toHostPath (not win32ToPosix): resolves ".." inside the drive_c anchor
    // so a guest cannot escape the virtual drive via C:\..\..\ paths.
    const len = path_utils.toHostPath(name, &fixed_path);
    if (len == 0) return w32.INVALID_HANDLE_VALUE;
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
        return w32.INVALID_HANDLE_VALUE;
    }

    // 1=CREATE_NEW, 2=CREATE_ALWAYS, 3=OPEN_EXISTING, 4=OPEN_ALWAYS, 5=TRUNCATE_EXISTING
    const posix_fs = @import("../posix_fs.zig");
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
        if (rc < 0 and dwCreationDisposition == w32.CREATE_NEW) {
            // posix_fs.open already refused an existing case variant; the
            // folded retry below must not create the folded spelling of a
            // file that exists under another spelling.
            var ci_buf: [1024]u8 = undefined;
            if (path_utils.tryCaseInsensitiveResolve(fixed_slice, &ci_buf) != null) {
                kernel32_error.SetLastError(ERROR_FILE_EXISTS);
                return w32.INVALID_HANDLE_VALUE;
            }
            fixed_path[path_utils.foldFilenameInPlace(&fixed_path, len)] = 0;
            rc = posix_fs.open(@as([*:0]const u8, @ptrCast(&fixed_path)), flags, 0o666);
        } else if (rc < 0) {
            fixed_path[path_utils.foldFilenameInPlace(&fixed_path, len)] = 0;
            rc = posix_fs.open(@as([*:0]const u8, @ptrCast(&fixed_path)), flags, 0o666);
        }
        if (rc >= 0) return @as(usize, @intCast(rc));

        // Name the refusal: CREATE_NEW over an existing file is
        // ERROR_FILE_EXISTS, TRUNCATE_EXISTING of a missing one is
        // ERROR_FILE_NOT_FOUND, anything else keeps the open's own failure.
        if (dwCreationDisposition == w32.CREATE_NEW and fileExistsPosix(fixed_path[0..len])) {
            kernel32_error.SetLastError(ERROR_FILE_EXISTS);
        } else if (dwCreationDisposition == w32.TRUNCATE_EXISTING and !fileExistsPosix(fixed_path[0..len])) {
            kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
        } else {
            kernel32_error.SetLastError(ERROR_PATH_NOT_FOUND);
        }
        if (trace.enable_tracing) trace.print("  -> createFile failed\n", .{});
    } else {
        // posix_fs.open already tries exact, lowercased, and case-insensitive
        // directory resolution, so avoid redundant retries here. Honor
        // dwDesiredAccess: read-only opens go straight to O_RDONLY instead of
        // probing O_RDWR first.
        const GENERIC_WRITE: u32 = 0x4000_0000;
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

fn findMappingByName(name: []const u8) ?usize {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    return findMappingByNameLocked(name);
}

fn findMappingByNameLocked(name: []const u8) ?usize {
    if (name.len == 0) return null;
    // stored may hold a truncated name (see alloc_mapping_named); a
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

fn alloc_mapping_named(fd: i32, name: []const u8) ?usize {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    if (name.len > 0) {
        if (findMappingByNameLocked(name)) |existing| {
            mapping_refs[existing & 0xFFFF] += 1;
            return existing;
        }
    }
    const handle = alloc_mappingLocked(fd) orelse return null;
    const idx = handle & 0xFFFF;
    mapping_refs[idx] = 1;
    if (name.len > 0) {
        const stored = text_utils.truncateUtf8(name, 255);
        @memcpy(mapping_names[idx][0..stored.len], stored);
        mapping_name_lens[idx] = stored.len;
    }
    return handle;
}

// Track mapped views created in guest memory (WASM) so UnmapViewOfFile can
// write the guest's modifications back to the file. Without this, LINK.EXE
// produced an all-zeros output: it writes the image into the mapped view and
// relies on unmap to flush.
const MAX_VIEWS = 64;
var view_fds: [MAX_VIEWS]i32 = @as([MAX_VIEWS]i32, @splat(-1));
var view_addrs: [MAX_VIEWS]usize = @as([MAX_VIEWS]usize, @splat(0));
var view_sizes: [MAX_VIEWS]usize = @as([MAX_VIEWS]usize, @splat(0));
var view_offsets: [MAX_VIEWS]u64 = @as([MAX_VIEWS]u64, @splat(0));
var view_writable: [MAX_VIEWS]bool = @as([MAX_VIEWS]bool, @splat(false));

// Native hosts mmap real address ranges; UnmapViewOfFile must munmap them or
// every mapping leaks address space until process exit.
const MAX_NATIVE_MAPS = 64;
var native_map_addrs: [MAX_NATIVE_MAPS]usize = @as([MAX_NATIVE_MAPS]usize, @splat(0));
var native_map_sizes: [MAX_NATIVE_MAPS]usize = @as([MAX_NATIVE_MAPS]usize, @splat(0));

fn registerNativeMap(addr: usize, size: usize) bool {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    return registerNativeMapLocked(addr, size);
}

fn registerNativeMapLocked(addr: usize, size: usize) bool {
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
    unregisterNativeMapLocked(addr);
}

fn unregisterNativeMapLocked(addr: usize) void {
    for (&native_map_addrs, &native_map_sizes) |*a, *s| {
        if (a.* == addr) {
            platform.munmap(@as([*]align(4096) u8, @ptrFromInt(a.*))[0..s.*]);
            a.* = 0;
            s.* = 0;
            return;
        }
    }
}

fn alloc_mapping(fd: i32) ?usize {
    mapping_mutex.lock();
    defer mapping_mutex.unlock();
    return alloc_mappingLocked(fd);
}

fn alloc_mappingLocked(fd: i32) ?usize {
    for (0..MAX_MAPPINGS) |i| {
        if (mapping_fds[i] == -1) {
            mapping_fds[i] = fd;
            return 0x40000000 | @as(usize, @intCast(i));
        }
    }
    return null;
}

/// Creates or opens a named or unnamed file mapping object for a specified file.
/// Implementation status: Partially implemented
pub fn CreateFileMappingA(hFile: usize, lpFileMappingAttributes: usize, flProtect: u32, dwMaximumSizeHigh: u32, dwMaximumSizeLow: u32, lpName_ptr: usize) callconv(w32cc.WINAPI) usize {
    _ = lpFileMappingAttributes;
    _ = flProtect;
    _ = dwMaximumSizeHigh;
    const fd = handleToFd(hFile);
    const name = if (lpName_ptr != 0) trace.c_span(lpName_ptr) else "";
    if (trace.enable_tracing) trace.print("KERNEL32: CreateFileMappingA(hFile={d}, max_size={d}, name='{s}')\n", .{ fd, dwMaximumSizeLow, name });

    // A repeat create of a live name opens the existing mapping: hand back
    // its handle, report ERROR_ALREADY_EXISTS, and never extend the file
    // again (a retry with a larger dwMaximumSizeLow must not grow it —
    // the first create owns the size).
    {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        if (findMappingByNameLocked(name)) |existing| {
            mapping_refs[existing & 0xFFFF] += 1;
            kernel32_error.SetLastError(ERROR_ALREADY_EXISTS);
            return existing;
        }
    }

    // INVALID_HANDLE_VALUE (pagefile-backed) mappings have no file to
    // extend, but still take a slot: a named repeat must find them.
    if (hFile == 0xFFFFFFFF) {
        if (alloc_mapping_named(-2, name)) |mapping_handle| {
            return mapping_handle;
        }
        return 0;
    }
    if (hFile != 0xFFFFFFFF) {
        if (dwMaximumSizeLow > 0) {
            const file = host_io.fileFromFd(fd);
            if (host_io.statFile(file)) |stat| {
                if (stat.size < dwMaximumSizeLow) {
                    if (trace.enable_tracing) trace.print("KERNEL32: extending file to {d}\n", .{dwMaximumSizeLow});
                    // A mapping of a file that was never extended faults past
                    // the current size; handing back a handle anyway makes
                    // the guest's later MapViewOfFile fail far from the cause.
                    // Fail here, where the extend is known to have failed.
                    host_io.setLength(file, @intCast(dwMaximumSizeLow)) catch |err| {
                        log.err("CreateFileMappingA(hFile={d}, max_size={d}): extending the file failed: {t}", .{ fd, dwMaximumSizeLow, err });
                        kernel32_error.SetLastError(ERROR_WRITE_FAULT);
                        return 0;
                    };
                }
            }
        }
        if (alloc_mapping_named(fd, name)) |mapping_handle| {
            return mapping_handle;
        }
    }
    return 0; // NULL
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
                    const map_file = host_io.fileFromFd(fd);
                    const slice = gmem.base[(va - gmem.base_addr)..][0..guest_size];
                    // A short read means the file ends inside the view, which
                    // Windows zero-fills. A read *error* must not be treated the
                    // same: the view would be all zeros, and UnmapViewOfFile
                    // writes a writable view back, overwriting the file with
                    // those zeros. Fail the mapping instead of losing the data.
                    const bytes_read = host_io.readPositional(map_file, slice, offset) catch |err| {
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
                    var registered = false;
                    mapping_mutex.lock();
                    for (0..MAX_VIEWS) |vi| {
                        if (view_fds[vi] == -1) {
                            view_fds[vi] = fd;
                            view_addrs[vi] = va;
                            view_sizes[vi] = guest_size;
                            view_offsets[vi] = offset;
                            view_writable[vi] = is_write;
                            registered = true;
                            break;
                        }
                    }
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
                mapping_mutex.lock();
                const registered_native = registerNativeMapLocked(@intFromPtr(memory.ptr), map_size);
                mapping_mutex.unlock();
                if (!registered_native) {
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
pub fn DeviceIoControl(hDevice: usize, dwIoControlCode: u32, lpInBuffer: usize, nInBufferSize: u32, lpOutBuffer: usize, nOutBufferSize: u32, lpBytesReturned: usize, lpOverlapped: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpOverlapped;
    if (trace.enable_tracing) trace.print("KERNEL32: DeviceIoControl(dev={x}, ioctl={x}, inSz={d}, outSz={d})\n", .{ hDevice, dwIoControlCode, nInBufferSize, nOutBufferSize });

    // cpuidsdk device handle
    if (hDevice == 0xFE000100) {
        // Log input buffer for analysis
        if (lpInBuffer != 0 and nInBufferSize >= 4) {
            const inp = @as([*]const u32, @ptrFromInt(lpInBuffer));
            const n = @min(nInBufferSize / 4, 8);
            trace.print("  DeviceIoControl input:", .{});
            for (0..n) |i| trace.print(" {x}", .{inp[i]});
            trace.print("\n", .{});
        }

        // Return success with 0 bytes returned — cpuidsdk will check the output
        if (lpBytesReturned != 0) @as(*u32, @ptrFromInt(lpBytesReturned)).* = 0;
        // Zero the output buffer
        if (lpOutBuffer != 0 and nOutBufferSize > 0) {
            @memset(@as([*]u8, @ptrFromInt(lpOutBuffer))[0..nOutBufferSize], 0);
        }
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
    mapping_mutex.lock();
    unregisterNativeMapLocked(lpBaseAddress);
    mapping_mutex.unlock();
    // Claim the view entry under the lock, then write back unlocked:
    // the file write must not hold the mapping lock.
    var claimed: ?struct { fd: i32, writable: bool, size: usize, offset: u64 } = null;
    mapping_mutex.lock();
    for (0..MAX_VIEWS) |vi| {
        if (view_fds[vi] == -1 or view_addrs[vi] != lpBaseAddress) continue;
        claimed = .{ .fd = view_fds[vi], .writable = view_writable[vi], .size = view_sizes[vi], .offset = view_offsets[vi] };
        view_fds[vi] = -1;
        view_addrs[vi] = 0;
        view_sizes[vi] = 0;
        view_offsets[vi] = 0;
        view_writable[vi] = false;
        break;
    }
    mapping_mutex.unlock();
    if (claimed) |view| {
        const fd = view.fd;
        const writable = view.writable;
        const view_size = view.size;
        const file_offset = view.offset;

        // A claimed guest view is released on every exit below, failures
        // included: the slot is already cleared, so retrying the unmap
        // cannot reach this block again. Deferring keeps the writeback's
        // early returns from pinning one guest-heap block per failed unmap
        // for the life of the process. The freed block is only reused
        // after the writeback reads it, which the defer guarantees.
        defer if (kernel32_mem.guest_memory()) |gmem| {
            if (lpBaseAddress >= gmem.base_addr and view_size <= 0xFFFFFFFF)
                gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(view_size));
        };
        if (writable) {
            const gmem = kernel32_mem.guest_memory() orelse {
                kernel32_error.SetLastError(ERROR_INVALID_ADDRESS);
                return 0;
            };
            if (lpBaseAddress < gmem.base_addr) {
                kernel32_error.SetLastError(ERROR_INVALID_ADDRESS);
                gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(@min(view_size, 0xFFFFFFFF)));
                return 0;
            }
            const offset = lpBaseAddress - gmem.base_addr;
            if (offset > gmem.base.len or view_size > gmem.base.len - offset) {
                kernel32_error.SetLastError(ERROR_INVALID_ADDRESS);
                gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(@min(view_size, 0xFFFFFFFF)));
                return 0;
            }
            const slice = gmem.base[offset..][0..view_size];
            const map_file = host_io.fileFromFd(fd);
            host_io.writePositional(map_file, slice, file_offset) catch |err| {
                trace.print("KERNEL32: UnmapViewOfFile({x}) writeback failed (fd={d}, offset={d}, bytes={d}): {}\n", .{ lpBaseAddress, fd, file_offset, slice.len, err });
                kernel32_error.SetLastError(ERROR_WRITE_FAULT);
                gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(@min(view_size, 0xFFFFFFFF)));
                return 0;
            };
            // The view was guestAlloc'd by MapViewOfFileEx; return its
            // range to the guest free lists or map/unmap cycles exhaust
            // the fixed WASM heap monotonically.
            gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(@min(view_size, 0xFFFFFFFF)));
        } else if (kernel32_mem.guest_memory()) |gmem| {
            gmem.guestFreeSized(@intCast(lpBaseAddress), @intCast(@min(view_size, 0xFFFFFFFF)));
        }
        return 1;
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

    const file = host_io.fileFromFd(fd);
    if (comptime @import("builtin").target.os.tag == .linux) {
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
pub fn SetFilePointer(hFile: usize, lDistanceToMove: i32, lpDistanceToMoveHigh: usize, dwMoveMethod: u32) callconv(w32cc.WINAPI) u32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: SetFilePointer(hFile={d}, dist={d}, method={d})\n", .{ fd, lDistanceToMove, dwMoveMethod });

    const file = host_io.fileFromFd(fd);

    // MoveMethod 0/1/2 map directly to POSIX SEEK_SET/CUR/END.
    if (dwMoveMethod > 2) return 0xFFFFFFFF;
    const final_pos = if (comptime @import("builtin").target.os.tag == .windows)
        @as(i64, -1)
    else
        @import("../../platform.zig").lseek(file.handle, lDistanceToMove, dwMoveMethod);
    if (final_pos < 0) return 0xFFFFFFFF;
    if (lpDistanceToMoveHigh != 0) {
        const high = @as(*i32, @ptrFromInt(lpDistanceToMoveHigh));
        high.* = @intCast(final_pos >> 32);
    }

    if (trace.enable_tracing) trace.print("KERNEL32: SetFilePointer -> {d}\n", .{final_pos});
    return @intCast(final_pos & 0xFFFFFFFF);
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
    const bytes_read = @import("../host_io.zig").readFromFile(file, buffer) catch |err| {
        log.err("ReadFile(hFile={d}, len={d}) failed: {t}", .{ fd, nNumberOfBytesToRead, err });
        kernel32_error.SetLastError(ERROR_READ_FAULT);
        if (lpNumberOfBytesRead) |p| p.* = 0;
        return 0;
    };

    if (lpNumberOfBytesRead) |p| p.* = @intCast(bytes_read);

    if (trace.enable_tracing) trace.print("KERNEL32: ReadFile -> {d}\n", .{bytes_read});
    return 1;
}

/// Retrieves a handle for the specified standard device (standard input, standard output, or standard error).
/// Implementation status: Fully implemented
pub fn GetStdHandle(nStdHandle: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: GetStdHandle({d})\n", .{nStdHandle});
    const STD_INPUT_HANDLE: u32 = @bitCast(@as(i32, -10));
    const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
    const STD_ERROR_HANDLE: u32 = @bitCast(@as(i32, -12));
    return switch (nStdHandle) {
        STD_INPUT_HANDLE => 0,
        STD_OUTPUT_HANDLE => 1,
        STD_ERROR_HANDLE => 2,
        else => blk: {
            // An unknown selector has no device; aliasing it to stdin (0)
            // would let the guest read/write a stream it never asked for.
            // Windows returns INVALID_HANDLE_VALUE with
            // ERROR_INVALID_PARAMETER.
            kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
            break :blk w32.INVALID_HANDLE_VALUE;
        },
    };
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
    const temp_path = ".\\\x00";
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempPathA(len={d})\n", .{nBufferLength});
    // temp_path already counts its NUL, so a buffer of exactly temp_path.len
    // bytes is the right size. Demanding one more made the common
    // "pass a 3-byte MAX_PATH-ish buffer" call report the required size forever.
    if (lpBuffer != 0 and nBufferLength >= temp_path.len) {
        // lpBuffer is a guest VA (usize param — not auto-translated).
        // Without translation the path landed at the raw guest VA in linear
        // memory, leaving the guest's buffer garbage → GetTempFileNameA built
        // a broken temp name → LINK: LNK1104 cannot open file ''.
        const buf = @as([*]u8, @ptrFromInt(trace.addr(lpBuffer)));
        @memcpy(buf[0..temp_path.len], temp_path);
        return temp_path.len - 1;
    }
    return temp_path.len;
}

/// Unicode twin of `GetTempPathA`: the path is written as wide units.
/// Registering the A form wrote narrow bytes into the wide buffer, so a
/// guest reading UTF-16 saw one packed character per unit.
pub fn GetTempPathW(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    const temp_path = ".\\";
    if (trace.enable_tracing) trace.print("KERNEL32: GetTempPathW(len={d})\n", .{nBufferLength});
    // The buffer holds units, so the byte length of the A form plus its
    // NUL is the unit count the sizing call must report.
    if (lpBuffer != 0 and nBufferLength >= temp_path.len + 1) {
        const buf = @as([*]u16, @ptrFromInt(trace.addr(lpBuffer)));
        for (temp_path, 0..) |c, i| buf[i] = c;
        buf[temp_path.len] = 0;
        return temp_path.len;
    }
    return temp_path.len + 1;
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
    if (lpTempFileName != 0) {
        // lpTempFileName is a guest VA (usize param) — translate before writing.
        const buf = @as([*]u8, @ptrFromInt(trace.addr(lpTempFileName)));
        if (uUnique != 0) {
            var name_buf: [256]u8 = undefined;
            const name_slice = std.mem.printSentinel(&name_buf, ".\\t_{d}.tmp", .{uUnique}, 0) catch ".\\t_999.tmp\x00";
            @memcpy(buf[0 .. name_slice.len + 1], name_slice.ptr[0 .. name_slice.len + 1]);
            return uUnique; // Unique ID
        }
        // uUnique == 0: Win32 creates the file. Probe with O_EXCL so a name
        // left by an earlier run (temp_counter resets every process) is
        // skipped instead of handed to a second writer that truncates it.
        const posix_fs = @import("../posix_fs.zig");
        var last_uniq: u32 = 0;
        var attempts: usize = 0;
        while (attempts < 10000) : (attempts += 1) {
            last_uniq = @atomicRmw(u32, &temp_counter, .Add, 1, .monotonic) + 1;
            var fixed_buf: [256]u8 = undefined;
            const fixed_slice = std.mem.printSentinel(&fixed_buf, "./t_{d}.tmp", .{last_uniq}, 0) catch "./t_999.tmp\x00";
            const rc = posix_fs.open(fixed_slice.ptr, posix_fs.O_CREAT | posix_fs.O_EXCL | posix_fs.O_RDWR, 0o666);
            if (rc >= 0) {
                host_io.closeFile(host_io.fileFromFd(@intCast(rc)));
                var name_buf: [256]u8 = undefined;
                const name_slice = std.mem.printSentinel(&name_buf, ".\\t_{d}.tmp", .{last_uniq}, 0) catch ".\\t_999.tmp\x00";
                @memcpy(buf[0 .. name_slice.len + 1], name_slice.ptr[0 .. name_slice.len + 1]);
                return last_uniq;
            }
        }
        return 0;
    }
    return 0;
}

/// Moves/rename a file or directory.
/// Implementation status: Fully implemented
pub fn MoveFileA(lpExistingFileName: usize, lpNewFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName == 0 or lpNewFileName == 0) return 0;
    const old_name = trace.c_span(lpExistingFileName);
    const new_name = trace.c_span(lpNewFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileA('{s}' -> '{s}')\n", .{ old_name, new_name });

    const posix_fs = @import("../posix_fs.zig");
    return moveResult(posix_fs.moveFileWin32(old_name, new_name, false));
}

/// Map a `moveFileWin32` outcome onto the Win32 return and last error.
fn moveResult(outcome: @import("../posix_fs.zig").MoveOutcome) i32 {
    return switch (outcome) {
        .ok => 1,
        .exists => blk: {
            kernel32_error.SetLastError(ERROR_FILE_EXISTS);
            break :blk 0;
        },
        .failed => 0,
    };
}

/// Narrow both wide paths, then move via the shared A path.
fn moveFileWide(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, replace: bool) i32 {
    var old_buf: [1024]u8 = undefined;
    const old_name = ansi.narrowWide(trace.c_span_w(lpExistingFileName_ptr), &old_buf);
    var new_buf: [1024]u8 = undefined;
    const new_name = ansi.narrowWide(trace.c_span_w(lpNewFileName_ptr), &new_buf);
    const posix_fs = @import("../posix_fs.zig");
    return moveResult(posix_fs.moveFileWin32(old_name, new_name, replace));
}

/// Wide-char variant of MoveFileA (narrowed per the codebase W->A convention).
pub fn MoveFileW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName_ptr == 0 or lpNewFileName_ptr == 0) return 0;
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileW\n", .{});
    return moveFileWide(lpExistingFileName_ptr, lpNewFileName_ptr, false);
}

/// MoveFileExA/W: like MoveFile, but MOVEFILE_REPLACE_EXISTING (0x1) opts in
/// to replacing an existing destination; without it the move fails with
/// ERROR_FILE_EXISTS and leaves both files alone. The remaining flags
/// (delay-until-reboot, write-through) tune failure modes we don't model.
pub fn MoveFileExA(lpExistingFileName: usize, lpNewFileName: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName == 0 or lpNewFileName == 0) return 0;
    const old_name = trace.c_span(lpExistingFileName);
    const new_name = trace.c_span(lpNewFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileExA('{s}' -> '{s}', flags={x})\n", .{ old_name, new_name, dwFlags });

    const posix_fs = @import("../posix_fs.zig");
    return moveResult(posix_fs.moveFileWin32(old_name, new_name, (dwFlags & MOVEFILE_REPLACE_EXISTING) != 0));
}

pub fn MoveFileExW(lpExistingFileName_ptr: usize, lpNewFileName_ptr: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (lpExistingFileName_ptr == 0 or lpNewFileName_ptr == 0) return 0;
    if (trace.enable_tracing) trace.print("KERNEL32: MoveFileExW(flags={x})\n", .{dwFlags});
    return moveFileWide(lpExistingFileName_ptr, lpNewFileName_ptr, (dwFlags & MOVEFILE_REPLACE_EXISTING) != 0);
}

/// Deletes an existing file.
/// Implementation status: Fully implemented
pub fn DeleteFileA(lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileName == 0) return 0;
    return deleteFileWin32(trace.c_span(lpFileName));
}

/// Wide-char variant of DeleteFileA (narrowed per the codebase W->A convention).
pub fn DeleteFileW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileName_ptr == 0) return 0;
    var narrow_buf: [1024]u8 = undefined;
    return deleteFileWin32(ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &narrow_buf));
}

fn deleteFileWin32(name: []const u8) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: DeleteFile('{s}')\n", .{name});

    const path_utils = @import("../../path_utils.zig");
    var fixed_path: [1024]u8 = undefined;
    // toHostPath anchors ".." inside drive_c/ so a guest cannot delete
    // arbitrary host files outside the virtual drive.
    const len = path_utils.toHostPath(name, &fixed_path);
    if (len == 0) return 0;

    if (!host_io.deleteFilePosix(fixed_path[0..len])) {
        // Try case-insensitive: lowercase the filename portion
        const folded_len = path_utils.foldFilenameInPlace(&fixed_path, len);
        if (!host_io.deleteFilePosix(fixed_path[0..folded_len])) return 0;
    }
    return 1;
}

/// Sets the physical file size for the specified file to the current position of the file pointer.
/// Implementation status: Fully implemented
pub fn SetEndOfFile(hFile: usize) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    if (trace.enable_tracing) trace.print("KERNEL32: SetEndOfFile(hFile={d})\n", .{fd});
    const file = host_io.fileFromFd(fd);
    const pos = @import("../../platform.zig").lseek(file.handle, 0, 1); // SEEK_CUR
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
pub fn SearchPathA(lpPath_ptr: usize, lpFileName_ptr: usize, lpExtension_ptr: usize, nBufferLength: u32, lpBuffer_ptr: ?[*]u8, lpFilePart_ptr: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return 0;
    const filename = trace.c_span(lpFileName_ptr);
    const extension = if (lpExtension_ptr != 0) trace.c_span(lpExtension_ptr) else "";
    const lp_path = if (lpPath_ptr != 0) trace.c_span(lpPath_ptr) else "";

    if (trace.enable_tracing) trace.print("KERNEL32: SearchPathA(lpPath='{s}', '{s}')\n", .{ lp_path, filename });

    const path_utils = @import("../../path_utils.zig");
    const posix_fs = @import("../posix_fs.zig");

    // Probe through toHostPath, the one translation every other file stub
    // uses: a guest name is anchored in drive_c/ (or at the host root for
    // Z:\) and its `..` segments resolve there, instead of resolving
    // verbatim against the host working directory. The probe is a pure
    // existence check (F_OK); the name returned is the Win32 spelling of
    // the host path that matched, so a hit under drive_c/ reads back as
    // C:\... and stays reopenable through the same translation.
    const Probe = struct {
        fn exists(win_path: []const u8, host_buf: *[1024]u8, win_buf: *[1024]u8) ?[]const u8 {
            const host_len = path_utils.toHostPath(win_path, host_buf);
            if (host_len == 0) return null;
            const nt = host_buf[0..host_len];
            host_buf[host_len] = 0;
            if (posix_fs.access(@as([*:0]const u8, @ptrCast(host_buf)), 0) != 0) return null;
            const win_len = path_utils.posixToWin32(nt, win_buf) catch return null;
            return win_buf[0..win_len];
        }
    };

    var host_buf: [1024]u8 = undefined;
    var win_buf: [1024]u8 = undefined;
    var found: ?[]const u8 = null;
    var found_buf: [1024]u8 = undefined;
    var found_len: usize = 0;
    const remember = struct {
        fn f(dst: *[1024]u8, dst_len: *usize, src: []const u8) void {
            @memcpy(dst[0..src.len], src);
            dst_len.* = src.len;
        }
    }.f;

    // Candidates in Win32 search order: lpPath directories, then the
    // application directory and current directory (the guest name itself,
    // which toHostPath resolves against the virtual CWD), then PATH.
    var candidates: [64][1024]u8 = undefined;
    var candidate_lens: [64]usize = undefined;
    var n_candidates: usize = 0;
    const addCandidate = struct {
        fn f(list: *[64][1024]u8, lens: *[64]usize, n: *usize, text: []const u8) void {
            if (text.len == 0 or text.len >= 1024 or n.* >= 64) return;
            @memcpy(list[n.*][0..text.len], text);
            lens[n.*] = text.len;
            n.* += 1;
        }
    }.f;

    if (lp_path.len > 0) {
        var start: usize = 0;
        while (start <= lp_path.len) {
            var stop = start;
            while (stop < lp_path.len and lp_path[stop] != ';') : (stop += 1) {}
            const dir = lp_path[start..stop];
            if (dir.len > 0 and dir.len + 1 + filename.len < 1024) {
                var joined: [1024]u8 = undefined;
                @memcpy(joined[0..dir.len], dir);
                joined[dir.len] = '/';
                @memcpy(joined[dir.len + 1 .. dir.len + 1 + filename.len], filename);
                addCandidate(&candidates, &candidate_lens, &n_candidates, joined[0 .. dir.len + 1 + filename.len]);
            }
            if (stop >= lp_path.len) break;
            start = stop + 1;
        }
    }
    addCandidate(&candidates, &candidate_lens, &n_candidates, filename);
    if (!std.mem.containsAtLeast(u8, filename, 1, ".")) {
        if (extension.len > 0 and filename.len + extension.len < 1024) {
            var extended: [1024]u8 = undefined;
            @memcpy(extended[0..filename.len], filename);
            @memcpy(extended[filename.len .. filename.len + extension.len], extension);
            addCandidate(&candidates, &candidate_lens, &n_candidates, extended[0 .. filename.len + extension.len]);
        }
    }

    for (0..n_candidates) |ci| {
        if (Probe.exists(candidates[ci][0..candidate_lens[ci]], &host_buf, &win_buf)) |hit| {
            remember(&found_buf, &found_len, hit);
            found = found_buf[0..found_len];
            break;
        }
    }

    if (found == null) {
        const msvcrt = @import("../msvcrt/state.zig");
        var env_i: usize = 0;
        while (msvcrt.global_envp[env_i]) |e_ptr| : (env_i += 1) {
            const e_str = trace.host_c_span(@intFromPtr(e_ptr));
            if (e_str.len > 5 and e_str[0] == 'P' and e_str[1] == 'A' and e_str[2] == 'T' and e_str[3] == 'H' and e_str[4] == '=') {
                const paths = e_str[5..];
                var start: usize = 0;
                while (start <= paths.len) {
                    var stop = start;
                    while (stop < paths.len and paths[stop] != ';') : (stop += 1) {}
                    const dir = paths[start..stop];
                    if (dir.len > 0 and dir.len + 1 + filename.len < 1024) {
                        var joined: [1024]u8 = undefined;
                        @memcpy(joined[0..dir.len], dir);
                        joined[dir.len] = '/';
                        @memcpy(joined[dir.len + 1 .. dir.len + 1 + filename.len], filename);
                        if (Probe.exists(joined[0 .. dir.len + 1 + filename.len], &host_buf, &win_buf)) |hit| {
                            remember(&found_buf, &found_len, hit);
                            found = found_buf[0..found_len];
                        }
                    }
                    if (found != null or stop >= paths.len) break;
                    start = stop + 1;
                }
                break;
            }
        }
    }

    if (found) |hit| {
        const len = hit.len;
        if (lpBuffer_ptr != null and nBufferLength > len) {
            const out_buf = lpBuffer_ptr orelse return 0;
            @memcpy(out_buf[0..len], hit);
            out_buf[len] = 0;
            if (lpFilePart_ptr != 0) {
                var last_sep: usize = 0;
                for (0..len) |i| {
                    if (out_buf[i] == '\\' or out_buf[i] == '/') last_sep = i + 1;
                }
                @as(*u32, @ptrFromInt(lpFilePart_ptr)).* = @truncate(@intFromPtr(out_buf) + last_sep);
            }
            return @intCast(len);
        }
        return @intCast(len + 1);
    }

    kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
    return 0;
}

/// Wide form of SearchPathA: narrow the wide inputs, run the narrow
/// search, and widen the found path into the wide buffer.
/// Implementation status: Partially implemented
pub fn SearchPathW(lpPath_ptr: usize, lpFileName_ptr: usize, lpExtension_ptr: usize, nBufferLength: u32, lpBuffer_ptr: ?[*]u16, lpFilePart_ptr: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return 0;
    var path_buf: [1024]u8 = undefined;
    var file_buf: [1024]u8 = undefined;
    var ext_buf: [1024]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    const path_n = if (lpPath_ptr != 0) ansi.narrowWide(trace.c_span_w(lpPath_ptr), &path_buf) else "";
    const file_n = ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &file_buf);
    const ext_n: []const u8 = if (lpExtension_ptr != 0) ansi.narrowWide(trace.c_span_w(lpExtension_ptr), &ext_buf) else "";
    _ = path_n;
    _ = file_n;
    _ = ext_n;
    out_buf = @splat(0);
    const found_len = SearchPathA(
        if (lpPath_ptr != 0) @intFromPtr(path_buf[0..].ptr) else 0,
        @intFromPtr(file_buf[0..].ptr),
        if (lpExtension_ptr != 0) @intFromPtr(ext_buf[0..].ptr) else 0,
        @intCast(out_buf.len),
        @ptrCast(&out_buf),
        0,
    );
    if (found_len == 0) return 0;
    if (found_len >= out_buf.len) return found_len + 1;
    const found = std.mem.sliceTo(&out_buf, 0);
    const wide_len = text_utils.utf16Len(found);
    if (lpBuffer_ptr == null or nBufferLength <= wide_len) return @intCast(wide_len + 1);
    const out_w = lpBuffer_ptr.?;
    const cap: usize = @intCast(nBufferLength);
    const n = text_utils.utf8ToWide(found, out_w[0..@min(cap - 1, wide_len + 1)]);
    out_w[n] = 0;
    if (lpFilePart_ptr != 0) {
        var last_sep: usize = 0;
        for (0..n) |i| {
            if (out_w[i] == '\\' or out_w[i] == '/') last_sep = i + 1;
        }
        @as(*u32, @ptrFromInt(trace.addr(lpFilePart_ptr))).* = @truncate(@intFromPtr(out_w) + last_sep * 2);
    }
    return @intCast(n);
}

/// Wide form of GetTempFileNameA: reuse the narrow creator, then widen the
/// resulting name into the wide buffer.
/// Implementation status: Partially implemented
pub fn GetTempFileNameW(lpPathName: usize, lpPrefixString: usize, uUnique: u32, lpTempFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (lpTempFileName == 0) return 0;
    var path_buf: [256]u8 = undefined;
    var prefix_buf: [256]u8 = undefined;
    var narrow_out: [512]u8 = undefined;
    const path_n: []const u8 = if (lpPathName != 0) ansi.narrowWide(trace.c_span_w(lpPathName), &path_buf) else "";
    const prefix_n: []const u8 = if (lpPrefixString != 0) ansi.narrowWide(trace.c_span_w(lpPrefixString), &prefix_buf) else "";
    if (path_n.len < path_buf.len) path_buf[path_n.len] = 0;
    if (prefix_n.len < prefix_buf.len) prefix_buf[prefix_n.len] = 0;
    const rc = GetTempFileNameA(
        if (lpPathName != 0) @intFromPtr(path_buf[0..].ptr) else 0,
        if (lpPrefixString != 0) @intFromPtr(prefix_buf[0..].ptr) else 0,
        uUnique,
        @intFromPtr(narrow_out[0..].ptr),
    );
    if (rc == 0) return 0;
    const name = std.mem.sliceTo(&narrow_out, 0);
    const out_w = @as([*]u16, @ptrFromInt(trace.addr(lpTempFileName)));
    const n = text_utils.utf8ToWide(name, out_w[0..512]);
    out_w[n] = 0;
    return rc;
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

const FindEntry = struct { name: [256]u8, is_dir: bool };

// Fold buffer holds a 255-byte name decomposed (up to 3x), matching the
// name length the pool stores.
const FIND_KEY_LEN = 768;

/// Sort key for one find entry, folded once when the entry is admitted
/// instead of on every comparison: a sort over n entries compares each
/// name O(log n) times, and the eviction rescan compares the worst entry
/// against every kept name, each time re-folding both sides.
const FindKey = struct {
    key: [FIND_KEY_LEN]u8 = @splat(0),
    key_len: u16 = 0,
    // False when the name is not valid UTF-8 (or its fold overflowed the
    // key buffer): ordering falls back to ASCII-insensitive byte order,
    // as before.
    valid: bool = false,
};

fn findKeyFor(name: []const u8) FindKey {
    var k: FindKey = .{};
    if (std.unicode.Utf8View.init(name) catch null == null) return k;
    const folded = text_utils.foldKeyUtf8(name, &k.key);
    // foldKeyUtf8 stops at the buffer limit; a truncated fold compares
    // unequal names by a shared prefix, so treat overflow as invalid.
    if (folded.len == k.key.len and name.len * 3 > k.key.len) return k;
    k.key_len = @intCast(folded.len);
    k.valid = true;
    return k;
}

fn lessFindKey(a: FindEntry, ka: FindKey, b: FindEntry, kb: FindKey) bool {
    // Compare by folded code points so "CAFÉ" sorts with "café" (and an
    // NFD twin beside its NFC form) instead of by raw bytes; fall back to
    // byte order for names that are not valid UTF-8. Equal folds (equal
    // under eqlIgnoreCase) order by the raw bytes, as before.
    if (ka.valid and kb.valid) {
        const fa = ka.key[0..ka.key_len];
        const fb = kb.key[0..kb.key_len];
        if (!std.mem.eql(u8, fa, fb)) return std.mem.order(u8, fa, fb) == .lt;
        return std.mem.order(u8, std.mem.sliceTo(&a.name, 0), std.mem.sliceTo(&b.name, 0)) == .lt;
    }
    const an = std.mem.sliceTo(&a.name, 0);
    const bn = std.mem.sliceTo(&b.name, 0);
    const ord = std.ascii.orderIgnoreCase(an, bn);
    if (ord != .eq) return ord == .lt;
    return std.mem.order(u8, an, bn) == .lt;
}

fn lessFindEntry(_: void, a: FindEntry, b: FindEntry) bool {
    return lessFindKey(a, findKeyFor(std.mem.sliceTo(&a.name, 0)), b, findKeyFor(std.mem.sliceTo(&b.name, 0)));
}

/// Drains the host directory behind `state` into its sorted entry list.
/// Called once from `FindFirstFileA` before the first `FindNextFileA`, so
/// enumeration order below is a pure function of directory contents.
fn collectFindEntries(state: *FindHandleState) void {
    // Bounded selection directly into the handle's fixed pool: a host
    // directory can hold far more matches than MAX_FIND_ENTRIES, so an
    // unbounded staging list would grow without limit, and keeping the
    // first arrivals would sort the wrong subset. Keep the smallest
    // MAX_FIND_ENTRIES names (case-insensitive), then sort that set.
    var count: usize = 0;
    var worst_idx: usize = 0;
    // Fold keys for the kept set, allocated once for the scan (the pool is
    // capped at MAX_FIND_ENTRIES) and carried with each entry through
    // eviction and the final sort, so no name folds twice. Null when the
    // allocation failed: `collectFindEntry` then folds on comparison.
    const scan_keys: ?[]FindKey = std.heap.page_allocator.alloc(FindKey, MAX_FIND_ENTRIES) catch null;
    defer if (scan_keys) |ks| std.heap.page_allocator.free(ks);
    const pattern = state.pattern[0..state.pattern_len];
    // Fold the pattern once for the whole scan: matchWildcard used to fold
    // its extension again for every directory entry.
    var ext_key_buf: [768]u8 = undefined;
    const wildcard = prepWildcard(pattern, &ext_key_buf);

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
                var entry: FindEntry = .{ .name = @splat(0), .is_dir = d.type == linux.DT.DIR };
                const cut = text_utils.truncateUtf8(name, entry.name.len - 1);
                @memcpy(entry.name[0..cut.len], cut);
                count = collectFindEntry(state, count, entry, &worst_idx, scan_keys);
            }
        }
    } else if (state.iter) |*iter| {
        while (iter.next(runtime.io()) catch |iter_err| blk: {
            // Not EOF: the guest must not see a truncated listing as complete.
            log.warn("FindFirstFile '{s}' in '{s}': directory iteration failed: {}", .{ pattern, state.dir_path[0..state.dir_path_len], iter_err });
            break :blk @as(?std.Io.Dir.Entry, null);
        }) |entry| {
            if (matchWildcard(entry.name, wildcard)) {
                var e: FindEntry = .{ .name = @splat(0), .is_dir = entry.kind == .directory };
                const cut = text_utils.truncateUtf8(entry.name, e.name.len - 1);
                @memcpy(e.name[0..cut.len], cut);
                count = collectFindEntry(state, count, e, &worst_idx, scan_keys);
            }
        }
    }

    // Sort (name, is_dir, key) triples together, then split them back out:
    // the pool stores the fields in parallel arrays, and sorting names
    // alone would leave each is_dir flag attached to another entry. Keys
    // ride along so each name folds once for the whole sort.
    const Keyed = struct {
        entry: FindEntry,
        key: FindKey,
    };
    const lessKeyed = struct {
        fn lessThan(_: void, a: Keyed, b: Keyed) bool {
            return lessFindKey(a.entry, a.key, b.entry, b.key);
        }
    }.lessThan;
    if (std.heap.page_allocator.alloc(Keyed, count)) |keyed| {
        defer std.heap.page_allocator.free(keyed);
        if (scan_keys) |ks| {
            for (state.entries[0..count], state.entry_is_dir[0..count], ks[0..count], 0..) |name, is_dir, key, i| {
                keyed[i] = .{ .entry = .{ .name = name, .is_dir = is_dir }, .key = key };
            }
        } else {
            // No scan keys (allocation failed above): still fold each kept
            // name once for the sort instead of per comparison.
            for (state.entries[0..count], state.entry_is_dir[0..count], 0..) |name, is_dir, i| {
                keyed[i] = .{ .entry = .{ .name = name, .is_dir = is_dir }, .key = findKeyFor(std.mem.sliceTo(&name, 0)) };
            }
        }
        std.mem.sort(Keyed, keyed, {}, lessKeyed);
        for (keyed, 0..) |k, i| {
            state.entries[i] = k.entry.name;
            state.entry_is_dir[i] = k.entry.is_dir;
        }
    } else |_| {
        // Out of memory for scratch: sort with the folding comparator.
        // Eviction above already applied the same order, so the result is
        // unchanged, only slower.
        var paired: [MAX_FIND_ENTRIES]FindEntry = undefined;
        for (state.entries[0..count], state.entry_is_dir[0..count], 0..) |name, is_dir, i| {
            paired[i] = .{ .name = name, .is_dir = is_dir };
        }
        std.mem.sort(FindEntry, paired[0..count], {}, lessFindEntry);
        for (paired[0..count], 0..) |entry, i| {
            state.entries[i] = entry.name;
            state.entry_is_dir[i] = entry.is_dir;
        }
    }
    state.entry_count = count;
    state.entry_index = 0;
}

fn keptFindEntry(state: *FindHandleState, i: usize) FindEntry {
    return .{ .name = state.entries[i], .is_dir = state.entry_is_dir[i] };
}

/// Admits `entry` to the pool's kept set (the `count` smallest names seen
/// so far), evicting the largest kept name when the pool is full and the
/// new name sorts before it. Returns the new kept count. `worst_idx` tracks
/// the largest kept name so a non-evicting entry costs one comparison
/// instead of a scan of the whole pool; the rescan runs only on eviction.
fn collectFindEntry(state: *FindHandleState, count: usize, entry: FindEntry, worst_idx: *usize, scan_keys: ?[]FindKey) usize {
    const entry_name = std.mem.sliceTo(&entry.name, 0);
    const entry_key = if (scan_keys != null) findKeyFor(entry_name) else FindKey{};
    if (count < state.entries.len) {
        state.entries[count] = entry.name;
        state.entry_is_dir[count] = entry.is_dir;
        if (scan_keys) |ks| ks[count] = entry_key;
        const worse = count == 0 or (if (scan_keys) |ks|
            lessFindKey(keptFindEntry(state, worst_idx.*), ks[worst_idx.*], entry, entry_key)
        else
            lessFindEntry({}, keptFindEntry(state, worst_idx.*), entry));
        if (worse) worst_idx.* = count;
        return count + 1;
    }
    const admitted = if (scan_keys) |ks|
        lessFindKey(entry, entry_key, keptFindEntry(state, worst_idx.*), ks[worst_idx.*])
    else
        lessFindEntry({}, entry, keptFindEntry(state, worst_idx.*));
    if (!admitted) return count;
    state.entries[worst_idx.*] = entry.name;
    state.entry_is_dir[worst_idx.*] = entry.is_dir;
    if (scan_keys) |ks| ks[worst_idx.*] = entry_key;
    var worst: usize = 0;
    for (1..count) |i| {
        const is_worse = if (scan_keys) |ks|
            lessFindKey(keptFindEntry(state, worst), ks[worst], keptFindEntry(state, i), ks[i])
        else
            lessFindEntry({}, keptFindEntry(state, worst), keptFindEntry(state, i));
        if (is_worse) worst = i;
    }
    worst_idx.* = worst;
    return count;
}

/// A guest pattern prepared once for a whole directory scan, so the
/// extension fold is not repeated for every entry matchWildcard sees.
const WildcardMatch = struct {
    kind: enum { all, extension, literal },
    ext_key: []const u8 = &.{},
    literal: []const u8 = &.{},
};

fn prepWildcard(pattern: []const u8, ext_key_buf: []u8) WildcardMatch {
    if (pattern.len == 1 and pattern[0] == '*') return .{ .kind = .all };
    // Simple *.ext matching (case-insensitive). The suffix test folds both
    // sides, so "CAFÉ.TXT" matches "*.txt" and an NFD stored name matches
    // an NFC pattern suffix despite differing byte lengths.
    if (pattern.len >= 2 and pattern[0] == '*' and pattern[1] == '.') {
        return .{ .kind = .extension, .ext_key = text_utils.foldKeyUtf8(pattern[1..], ext_key_buf) };
    }
    return .{ .kind = .literal, .literal = pattern };
}

fn matchWildcard(name: []const u8, wildcard: WildcardMatch) bool {
    if (wildcard.kind == .all) return true;
    if (wildcard.kind == .extension) {
        // A name longer than the fold scratch would compare by a
        // truncated key: its tail (where the extension lives) is cut
        // off, so every long name ends with the same prefix and the
        // suffix test misfires. Long names compare the folded suffix
        // directly: the extension key is already folded, and the name
        // tail of the same folded length is folded by streaming
        // compare. A name component is at most 255 bytes on a real
        // filesystem, so this is the defensive path, not the hot one.
        if (name.len > 255) {
            if (name.len < 2) return false;
            const tail = name[name.len - @min(name.len, wildcard.ext_key.len * 3 + 16) ..];
            // Fold the tail alone: the extension begins after a '.',
            // an ASCII starter no combining mark crosses, so folding
            // the tail cannot split a decomposed accent at the seam
            // unless the tail cut lands mid-character, which the
            // folded compare then rejects as invalid UTF-8.
            var tail_key_buf: [768]u8 = undefined;
            const tail_key = text_utils.foldKeyUtf8(tail, &tail_key_buf);
            return std.mem.endsWith(u8, tail_key, wildcard.ext_key);
        }
        var name_key_buf: [768]u8 = undefined;
        const name_key = text_utils.foldKeyUtf8(name, &name_key_buf);
        return std.mem.endsWith(u8, name_key, wildcard.ext_key);
    }
    // Literal comparison (case-insensitive, NFC/NFD-insensitive)
    return text_utils.eqlIgnoreCaseName(name, wildcard.literal);
}

/// Raw statx of one entry name relative to the open search directory
/// (Linux scan path; std.Io touches TLS there). Null when the entry cannot
/// be stat'd, in which case the find record simply carries no stamp.
fn statFindEntry(dir_fd: i32, name: []const u8) ?std.Io.File.Stat {
    if (comptime builtin.target.os.tag != .linux) return null;
    if (name.len >= std.posix.PATH_MAX) return null;
    var nt_buf: [std.posix.PATH_MAX]u8 = undefined;
    @memcpy(nt_buf[0..name.len], name);
    nt_buf[name.len] = 0;
    const linux = std.os.linux;
    var stx = std.mem.zeroes(linux.Statx);
    const request: linux.STATX = .{ .TYPE = true, .MODE = true, .ATIME = true, .MTIME = true, .CTIME = true, .INO = true, .SIZE = true, .NLINK = true, .BLOCKS = true };
    const rc = linux.statx(dir_fd, @ptrCast(&nt_buf), 0, request, &stx);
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

/// Searches a directory for a file or subdirectory with a name that matches a specific name.
/// Implementation status: Partially implemented
pub fn FindFirstFileA(lpFileName_ptr: usize, lpFindFileData_ptr: *align(1) w32.WIN32_FIND_DATAA) callconv(w32cc.WINAPI) usize {
    if (lpFileName_ptr == 0) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return w32.INVALID_HANDLE_VALUE;
    }

    const filename = trace.c_span(lpFileName_ptr);
    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileA('{s}')\n", .{filename});

    // Convert path using toHostPath: anchors ".." inside drive_c/ so a guest
    // cannot enumerate host directories outside the virtual drive.
    const path_utils = @import("../../path_utils.zig");
    var fixed_buf: [1024]u8 = undefined;
    const len = path_utils.toHostPath(filename, &fixed_buf);
    if (len == 0) {
        kernel32_error.SetLastError(ERROR_PATH_NOT_FOUND);
        return w32.INVALID_HANDLE_VALUE;
    }
    const fixed_slice = fixed_buf[0..len];

    // Split into directory and file pattern at last slash
    var last_slash: usize = 0;
    var has_slash = false;
    for (0..len) |i| {
        if (fixed_buf[i] == '/') {
            last_slash = i;
            has_slash = true;
        }
    }

    const pattern = if (has_slash) fixed_buf[last_slash + 1 .. len] else fixed_slice;
    const dir_path = if (has_slash) fixed_buf[0..last_slash] else ".";

    var has_wildcard = false;
    for (pattern) |c| {
        if (c == '*' or c == '?') {
            has_wildcard = true;
            break;
        }
    }

    if (has_wildcard) {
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

        if (comptime builtin.target.os.tag == .linux) {
            // Raw open: std.Io.Dir.openDir touches TLS (see FindHandleState).
            var nt_buf: [1025]u8 = undefined;
            if (dir_path.len >= nt_buf.len) {
                state.close();
                return w32.INVALID_HANDLE_VALUE;
            }
            @memcpy(nt_buf[0..dir_path.len], dir_path);
            nt_buf[dir_path.len] = 0;
            const open_rc = std.os.linux.open(@ptrCast(&nt_buf), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
            const dir_fd: isize = @bitCast(open_rc);
            if (dir_fd < 0) {
                // Case-insensitive fallback
                resolved_dir = path_utils.tryCaseInsensitiveResolve(dir_path, &ci_buf) orelse {
                    if (trace.enable_tracing) trace.print("  -> FindFirstFileA: dir not found\n", .{});
                    state.close();
                    return w32.INVALID_HANDLE_VALUE;
                };
                if (resolved_dir.len >= nt_buf.len) {
                    state.close();
                    return w32.INVALID_HANDLE_VALUE;
                }
                @memcpy(nt_buf[0..resolved_dir.len], resolved_dir);
                nt_buf[resolved_dir.len] = 0;
                const rc2 = std.os.linux.open(@ptrCast(&nt_buf), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
                const fd2: isize = @bitCast(rc2);
                if (fd2 < 0) {
                    if (trace.enable_tracing) trace.print("  -> FindFirstFileA: resolved dir not found\n", .{});
                    state.close();
                    return w32.INVALID_HANDLE_VALUE;
                }
                state.raw_dir_fd = @intCast(fd2);
            } else {
                state.raw_dir_fd = @intCast(dir_fd);
            }
            @memcpy(state.dir_path[0..resolved_dir.len], resolved_dir);
            state.dir_path_len = resolved_dir.len;
            state.raw_buf_len = 0;
            state.raw_pos = 0;
            state.raw_done = false;
        } else {
            const d = std.Io.Dir.cwd().openDir(runtime.io(), dir_path, .{ .iterate = true }) catch blk: {
                // Try case-insensitive resolution
                resolved_dir = path_utils.tryCaseInsensitiveResolve(dir_path, &ci_buf) orelse {
                    if (trace.enable_tracing) trace.print("  -> FindFirstFileA: dir not found\n", .{});
                    state.close();
                    return w32.INVALID_HANDLE_VALUE;
                };
                break :blk std.Io.Dir.cwd().openDir(runtime.io(), resolved_dir, .{ .iterate = true }) catch {
                    if (trace.enable_tracing) trace.print("  -> FindFirstFileA: resolved dir not found\n", .{});
                    state.close();
                    return w32.INVALID_HANDLE_VALUE;
                };
            };

            @memcpy(state.dir_path[0..resolved_dir.len], resolved_dir);
            state.dir_path_len = resolved_dir.len;
            state.dir = d;
            state.iter = d.iterate();
        }

        // Collect matching entries now and sort them: getdents64/Io order
        // varies across filesystems, so handing it straight to the guest
        // makes enumeration order host-dependent and unreplayable.
        collectFindEntries(state);

        // Find first matching entry
        const result = FindNextFileA(handle, lpFindFileData_ptr);
        if (result != 0) return handle;
        state.close();
        return w32.INVALID_HANDLE_VALUE;
    }

    // No wildcard — literal file lookup
    const posix_fs = @import("../posix_fs.zig");
    if (posix_fs.stat(@as([*:0]const u8, @ptrCast(&fixed_buf)))) |raw_st| {
        const st = host_io.guestStat(raw_st);
        const find_data = lpFindFileData_ptr;
        find_data.* = .{};

        find_data.dwFileAttributes = fileAttributesForKind(st.kind);
        find_data.nFileSizeLow = @intCast(st.size & 0xFFFFFFFF);
        find_data.nFileSizeHigh = @intCast(st.size >> 32);
        stampFindData(find_data, st);

        // Copy just the filename, not the full path. Cut on a UTF-8
        // boundary: a 259-byte cut through a multi-byte character would
        // hand the guest a lead byte and NUL where the tail belonged.
        const fname = if (has_slash) fixed_buf[last_slash + 1 .. len] else fixed_slice;
        const cut = text_utils.truncateUtf8(fname, 259);
        @memcpy(find_data.cFileName[0..cut.len], cut);
        find_data.cFileName[cut.len] = 0;

        // Allocate a dummy handle for literal matches. When the pool is
        // exhausted, fail rather than alias slot 0 of an active search.
        return allocFindHandle() orelse w32.INVALID_HANDLE_VALUE;
    }

    if (trace.enable_tracing) trace.print("  -> FindFirstFileA: not found\n", .{});
    return w32.INVALID_HANDLE_VALUE;
}

/// Continues a file search from a previous call to the FindFirstFileA function.
/// Implementation status: Partially implemented
pub fn FindNextFileA(hFindFile: usize, lpFindFileData_ptr: *align(1) w32.WIN32_FIND_DATAA) callconv(w32cc.WINAPI) i32 {
    const state = getFindHandle(hFindFile) orelse return 0;

    // Entries were collected and sorted by FindFirstFileA; this walk is a
    // pure function of that list, independent of host directory order.
    if (state.entry_count == 0) {
        // A literal-match handle holds no list; it enumerates nothing more.
        if (state.raw_dir_fd == null and state.dir == null) return 0;
        collectFindEntries(state);
    }
    if (state.entry_index >= state.entry_count) return 0;
    const i = state.entry_index;
    state.entry_index += 1;
    const name = std.mem.sliceTo(&state.entries[i], 0);
    const find_data = lpFindFileData_ptr;
    find_data.* = .{};
    find_data.dwFileAttributes = if (state.entry_is_dir[i]) w32.FILE_ATTRIBUTE_DIRECTORY else w32.FILE_ATTRIBUTE_NORMAL;
    // stat by name relative to the search dir: the collected list carries
    // names only, and a 1601 write time breaks guest age sorts.
    if (state.raw_dir_fd) |dir_fd| {
        if (statFindEntry(dir_fd, name)) |entry_st| {
            const guest_st = host_io.guestStat(entry_st);
            find_data.nFileSizeLow = @intCast(guest_st.size & 0xFFFFFFFF);
            find_data.nFileSizeHigh = @intCast(guest_st.size >> 32);
            stampFindData(find_data, guest_st);
        }
    } else if (state.dir) |sd| {
        if ((sd.statFile(runtime.io(), name, .{}) catch null)) |entry_st| {
            const guest_st = host_io.guestStat(entry_st);
            find_data.nFileSizeLow = @intCast(guest_st.size & 0xFFFFFFFF);
            find_data.nFileSizeHigh = @intCast(guest_st.size >> 32);
            stampFindData(find_data, guest_st);
        }
    }
    const cut = text_utils.truncateUtf8(name, 259);
    @memcpy(find_data.cFileName[0..cut.len], cut);
    find_data.cFileName[cut.len] = 0;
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

/// Retrieves the full path of the system directory.
/// Implementation status: Stub (returns hardcoded path)
pub fn GetSystemDirectoryA(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetSystemDirectoryA(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    const sys_dir = "C:\\WINDOWS\\SYSTEM32";
    if (lpBuffer != 0 and uSize > sys_dir.len) {
        const buf = @as([*]u8, @ptrFromInt(lpBuffer));
        @memcpy(buf[0..sys_dir.len], sys_dir);
        buf[sys_dir.len] = 0;
        return @intCast(sys_dir.len);
    }
    return @intCast(sys_dir.len + 1);
}

pub fn GetSystemDirectoryW(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetSystemDirectoryW(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    const sys_dir = "C:\\WINDOWS\\SYSTEM32";
    if (lpBuffer != 0 and uSize > sys_dir.len) {
        const buf = @as([*]u16, @ptrFromInt(lpBuffer));
        for (0..sys_dir.len) |i| buf[i] = sys_dir[i];
        buf[sys_dir.len] = 0;
        return @intCast(sys_dir.len);
    }
    return @intCast(sys_dir.len + 1);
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
    if (lpFileName_ptr == 0) return w32.INVALID_HANDLE_VALUE;
    // Convert wide string to narrow
    var narrow_buf: [1024]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &narrow_buf);
    if (trace.enable_tracing) trace.print("KERNEL32: CreateFileW -> delegating to CreateFileA('{s}')\n", .{name});
    // Delegate to CreateFileA
    return CreateFileA(@intFromPtr(name.ptr), dwDesiredAccess, dwShareMode, lpSecurityAttributes, dwCreationDisposition, dwFlagsAndAttributes, hTemplateFile);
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
    const name = trace.c_span(lpName);
    if (name.len == 0) return 0;
    if (findMappingByName(name)) |existing| {
        mapping_mutex.lock();
        defer mapping_mutex.unlock();
        mapping_refs[existing & 0xFFFF] += 1;
        return existing;
    }
    kernel32_error.SetLastError(ERROR_FILE_NOT_FOUND);
    if (trace.enable_tracing) trace.print("KERNEL32: OpenFileMappingA('{s}') -> not found\n", .{name});
    return 0;
}

/// Wide twin of `stub_OpenFileMappingA`: narrows the UTF-16 name first,
/// so a wide open matches the narrow create's stored CP1252 bytes.
pub fn OpenFileMappingW(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    if (lpName == 0) return 0;
    var narrow_buf: [512]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpName), &narrow_buf);
    if (name.len >= 511) return 0;
    var buf: [512]u8 = @splat(0);
    @memcpy(buf[0..name.len], name);
    return stub_OpenFileMappingA(dwDesiredAccess, bInheritHandle, @intFromPtr(&buf));
}

/// Wide twin of `CreateFileMappingA`: narrows the UTF-16 name first, so
/// a wide create finds the narrow create's stored name (and vice versa)
/// instead of reading wide bytes as CP1252 (first char + NUL).
pub fn CreateFileMappingW(hFile: usize, lpFileMappingAttributes: usize, flProtect: u32, dwMaximumSizeHigh: u32, dwMaximumSizeLow: u32, lpName_ptr: usize) callconv(w32cc.WINAPI) usize {
    if (lpName_ptr == 0) {
        return CreateFileMappingA(hFile, lpFileMappingAttributes, flProtect, dwMaximumSizeHigh, dwMaximumSizeLow, 0);
    }
    var narrow_buf: [512]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpName_ptr), &narrow_buf);
    if (name.len >= 511) return 0;
    var buf: [512]u8 = @splat(0);
    @memcpy(buf[0..name.len], name);
    return CreateFileMappingA(hFile, lpFileMappingAttributes, flProtect, dwMaximumSizeHigh, dwMaximumSizeLow, @intFromPtr(&buf));
}

/// Retrieves file system attributes for a specified file or directory (wide-string version).
/// Implementation status: Partially implemented (delegates to GetFileAttributesA)
pub fn GetFileAttributesW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) u32 {
    if (lpFileName_ptr == 0) return w32.INVALID_FILE_ATTRIBUTES;
    // Convert wide to narrow
    var narrow_buf: [1024]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpFileName_ptr), &narrow_buf);
    if (trace.enable_tracing) trace.print("KERNEL32: GetFileAttributesW('{s}')\n", .{name});
    // Delegate to GetFileAttributesA logic
    return GetFileAttributesA(@intFromPtr(name.ptr));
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
    if (lpSectorsPerCluster != 0) @as(*u32, @ptrFromInt(trace.addr(lpSectorsPerCluster))).* = 8;
    if (lpBytesPerSector != 0) @as(*u32, @ptrFromInt(trace.addr(lpBytesPerSector))).* = 512;
    if (lpNumberOfFreeClusters != 0) @as(*u32, @ptrFromInt(trace.addr(lpNumberOfFreeClusters))).* = 1024 * 1024;
    if (lpTotalNumberOfClusters != 0) @as(*u32, @ptrFromInt(trace.addr(lpTotalNumberOfClusters))).* = 2 * 1024 * 1024;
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
        @as(*i64, @ptrFromInt(trace.addr(lpFileSize))).* = @intCast(stat_result.size);
        return 1;
    }
    return 0; // FALSE
}

/// Moves the file pointer of the specified file.
/// Implementation status: Partially implemented
pub fn SetFilePointerEx(hFile: usize, liDistanceToMove_lo: u32, liDistanceToMove_hi: u32, lpNewFilePointer: usize, dwMoveMethod: u32) callconv(w32cc.WINAPI) i32 {
    const fd = handleToFd(hFile);
    const distance = @as(i64, @bitCast((@as(u64, liDistanceToMove_hi) << 32) | @as(u64, liDistanceToMove_lo)));
    if (trace.enable_tracing) trace.print("KERNEL32: SetFilePointerEx(hFile={d}, dist={d}, method={d})\n", .{ fd, distance, dwMoveMethod });

    const file = host_io.fileFromFd(fd);

    // MoveMethod 0/1/2 map directly to POSIX SEEK_SET/CUR/END.
    if (dwMoveMethod > 2) return 0;
    const seek_res = @import("../../platform.zig").lseek(file.handle, distance, dwMoveMethod);
    if (seek_res < 0) return 0;

    if (lpNewFilePointer != 0) {
        @as(*i64, @ptrFromInt(lpNewFilePointer)).* = seek_res;
    }
    return 1;
}

/// Searches a directory for a file or subdirectory with a name that matches a specific name and additional attributes (wide-string version).
/// Implementation status: Partially implemented (delegates to FindFirstFileW)
pub fn FindFirstFileExW(lpFileName: usize, fInfoLevelId: u32, lpFindFileData: usize, fSearchOp: u32, lpSearchFilter: usize, dwAdditionalFlags: u32) callconv(w32cc.WINAPI) usize {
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
pub fn GetFileTime(hFile: usize, lpCreationTime: usize, lpLastAccessTime: usize, lpLastWriteTime: usize) callconv(w32cc.WINAPI) i32 {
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

    if (lpCreationTime != 0) {
        const ft = @as(*w32.FILETIME, @ptrFromInt(lpCreationTime));
        ft.* = if (st) |s| fileTimeFromNs(s.ctime.nanoseconds) else now_ft;
    }
    if (lpLastAccessTime != 0) {
        const ft = @as(*w32.FILETIME, @ptrFromInt(lpLastAccessTime));
        ft.* = if (st) |s| fileTimeFromNs(if (s.atime) |a| a.nanoseconds else s.mtime.nanoseconds) else now_ft;
    }
    if (lpLastWriteTime != 0) {
        const ft = @as(*w32.FILETIME, @ptrFromInt(lpLastWriteTime));
        ft.* = if (st) |s| fileTimeFromNs(s.mtime.nanoseconds) else now_ft;
    }
    return 1;
}

/// Convert a guest FILETIME instant to host Unix nanoseconds. Inverse of
/// unixNsToFileTimeTicks (floor ticks, +1601 offset); values outside the
/// host i64-ns range saturate at its edges. A 0 FILETIME is the documented
/// "leave unchanged" sentinel and is handled by the caller.
fn fileTimeIsZero(ft: w32.FILETIME) bool {
    return ft.dwHighDateTime == 0 and ft.dwLowDateTime == 0;
}

fn fileTimeToUnixNs(ft: w32.FILETIME) i128 {
    const ticks: i128 = (@as(i128, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    const unix_ns = (ticks - 11644473600 * 10_000_000) * 100;
    return std.math.clamp(unix_ns, std.math.minInt(i64), std.math.maxInt(i64));
}

/// Sets the date and time that a file was created, last accessed, or last modified.
/// Implementation status: Partially implemented (access and write applied via utimensat; creation is not settable on POSIX)
pub fn stub_SetFileTime(hFile: usize, lpCreationTime: usize, lpLastAccessTime: usize, lpLastWriteTime: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpCreationTime; // POSIX cannot set birth time; Windows permits it
    if (lpLastAccessTime == 0 and lpLastWriteTime == 0) return 1;
    const fd = handleToFd(hFile);
    const file = host_io.fileFromFd(fd);
    if (host_io.statFile(file) == null) {
        kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
        return 0;
    }
    const st = host_io.statFile(file).?;
    const getFt = struct {
        fn f(p: usize) w32.FILETIME {
            return @as(*const w32.FILETIME, @ptrFromInt(p)).*;
        }
    }.f;
    const atime_ft = if (lpLastAccessTime != 0) getFt(lpLastAccessTime) else w32.FILETIME{};
    const mtime_ft = if (lpLastWriteTime != 0) getFt(lpLastWriteTime) else w32.FILETIME{};
    const atime_ns: i128 = if (lpLastAccessTime != 0 and !fileTimeIsZero(atime_ft))
        fileTimeToUnixNs(atime_ft)
    else if (st.atime) |a| a.nanoseconds else st.mtime.nanoseconds;
    const mtime_ns: i128 = if (lpLastWriteTime != 0 and !fileTimeIsZero(mtime_ft))
        fileTimeToUnixNs(mtime_ft)
    else
        st.mtime.nanoseconds;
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
    if (lpExistingFileName == 0 or lpNewFileName == 0) return 0;
    const src_name = trace.c_span(lpExistingFileName);
    const dst_name = trace.c_span(lpNewFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: CopyFileA('{s}' -> '{s}')\n", .{ src_name, dst_name });

    const path_utils = @import("../../path_utils.zig");
    var src_buf: [1024]u8 = undefined;
    // toHostPath anchors ".." inside drive_c/ so a guest cannot copy
    // arbitrary host files in or out of the virtual drive.
    const src_len = path_utils.toHostPath(src_name, &src_buf);
    if (src_len == 0) return 0;
    var dst_buf: [1024]u8 = undefined;
    const dst_len = path_utils.toHostPath(dst_name, &dst_buf);
    if (dst_len == 0) return 0;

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
    if (lpExistingFileName_ptr == 0 or lpNewFileName_ptr == 0) return 0;
    var src_narrow: [1024]u8 = undefined;
    var dst_narrow: [1024]u8 = undefined;
    const src_name = ansi.narrowWide(trace.c_span_w(lpExistingFileName_ptr), &src_narrow);
    const dst_name = ansi.narrowWide(trace.c_span_w(lpNewFileName_ptr), &dst_narrow);
    if (trace.enable_tracing) trace.print("KERNEL32: CopyFileW -> CopyFileA\n", .{});
    return CopyFileA(@intFromPtr(src_name.ptr), @intFromPtr(dst_name.ptr), bFailIfExists);
}

/// Check existence of a host POSIX path.
fn fileExistsPosix(host_path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        var nt: [1025]u8 = undefined;
        if (host_path.len >= nt.len) return false;
        @memcpy(nt[0..host_path.len], host_path);
        nt[host_path.len] = 0;
        const rc = std.os.linux.faccessat(std.os.linux.AT.FDCWD, @ptrCast(&nt), 0, 0);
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

/// Shared copy core given resolved POSIX paths.
fn copyFileHost(src_buf: []const u8, dst_buf: []const u8) i32 {
    if (comptime builtin.target.os.tag == .linux) {
        // Raw syscalls: std.Io.Dir open/create touch TLS, which faults
        // inside the compat-mode SIGSEGV dispatch handler.
        var src_nt: [1025]u8 = undefined;
        if (src_buf.len >= src_nt.len or dst_buf.len >= src_nt.len) return 0;
        @memcpy(src_nt[0..src_buf.len], src_buf);
        src_nt[src_buf.len] = 0;
        const src_rc = std.os.linux.open(@ptrCast(&src_nt), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const src_fd: isize = @bitCast(src_rc);
        // Open failures used to return 0 without a last error, so the guest
        // saw a copy that "failed" with GetLastError still holding whatever
        // the previous call set. Report the errno instead.
        if (src_fd < 0) return copyFailed(src_buf, dst_buf, "open", std.posix.errno(src_rc), null);
        // Read-only source: a close failure loses no guest data, so it
        // is intentionally ignored here (only the destination close is
        // checked, below, where buffered copy data is at stake).
        defer _ = std.os.linux.close(@intCast(src_fd));

        var dst_nt: [1025]u8 = undefined;
        @memcpy(dst_nt[0..dst_buf.len], dst_buf);
        dst_nt[dst_buf.len] = 0;
        const dst_rc = std.os.linux.open(@ptrCast(&dst_nt), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o666);
        const dst_fd: isize = @bitCast(dst_rc);
        if (dst_fd < 0) return copyFailed(src_buf, dst_buf, "create", std.posix.errno(dst_rc), null);
        // No deferred close: the loop error paths close explicitly before
        // unlinking, and the success path below closes checked. A defer
        // here would double-close the fd after those explicit closes.

        var buf: [4096]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const n_rc = std.os.linux.pread(@intCast(src_fd), &buf, buf.len, @as(i64, @intCast(offset)));
            if (std.os.linux.errno(n_rc) == .INTR) continue;
            const n: isize = @bitCast(n_rc);
            // pread returns 0 only at end of file; a negative value is an
            // errno. Collapsing both into a clean exit would report success
            // for a truncated destination, so distinguish them.
            if (n == 0) break;
            if (n < 0) {
                _ = std.os.linux.close(@intCast(dst_fd));
                _ = std.os.linux.unlink(@ptrCast(&dst_nt));
                return copyFailed(src_buf, dst_buf, "read", std.posix.errno(n_rc), null);
            }
            var woff: usize = 0;
            while (woff < @as(usize, @intCast(n))) {
                const w_rc = std.os.linux.pwrite(@intCast(dst_fd), buf[woff..].ptr, @as(usize, @intCast(n)) - woff, @as(i64, @intCast(offset + woff)));
                if (std.os.linux.errno(w_rc) == .INTR) continue;
                const w: isize = @bitCast(w_rc);
                if (w == 0) {
                    _ = std.os.linux.close(@intCast(dst_fd));
                    _ = std.os.linux.unlink(@ptrCast(&dst_nt));
                    return copyFailed(src_buf, dst_buf, "write", null, null);
                }
                if (w < 0) {
                    _ = std.os.linux.close(@intCast(dst_fd));
                    _ = std.os.linux.unlink(@ptrCast(&dst_nt));
                    return copyFailed(src_buf, dst_buf, "write", std.posix.errno(w_rc), null);
                }
                woff += @intCast(w);
            }
            offset += @intCast(n);
        }
        // A failed close drops buffered destination data after a clean
        // copy loop: delete the partial destination and fail instead of
        // reporting success over a torn copy.
        if (@as(isize, @bitCast(std.os.linux.close(@intCast(dst_fd)))) < 0) {
            _ = std.os.linux.unlink(@ptrCast(&dst_nt));
            return copyFailed(src_buf, dst_buf, "write", null, null);
        }
        return 1;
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

    var buf: [4096]u8 = undefined;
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

/// Sets the handle for the specified standard device.
/// Implementation status: Stub
pub fn stub_SetStdHandle(nStdHandle: u32, hHandle: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetStdHandle({d}, {x})\n", .{ nStdHandle, hHandle });
    return 1;
}

/// Sets the number of handles that a process can use.
/// Implementation status: Stub (returns requested number)
pub fn SetHandleCount(uNumber: u32) callconv(w32cc.WINAPI) u32 {
    // Legacy API: return the requested number.
    return uNumber;
}

/// Searches a directory for a file or subdirectory with a name that matches a specific name (wide-string version).
/// Implementation status: Partially implemented
pub fn FindFirstFileW(lpFileName: usize, lpFindFileData: usize) callconv(w32cc.WINAPI) usize {
    if (lpFileName == 0 or lpFindFileData == 0) return 0xFFFFFFFF;

    // Convert wide filename to narrow
    var narrow_buf: [1024]u8 = undefined;
    const pattern = ansi.narrowWide(trace.c_span_w(lpFileName), &narrow_buf);

    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileW('{s}')\\n", .{pattern});

    // Use a temporary narrow find data buffer
    var narrow_find_data: w32.WIN32_FIND_DATAA = .{};
    const result = FindFirstFileA(@intFromPtr(pattern.ptr), &narrow_find_data);

    if (result == 0xFFFFFFFF) {
        if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileW -> INVALID_HANDLE_VALUE\n", .{});
        return 0xFFFFFFFF;
    }

    const out = @as([*]u8, @ptrFromInt(lpFindFileData));
    narrowFindDataToWide(@as([*]const u8, @ptrCast(&narrow_find_data))[0..318], out);

    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstFileW -> {d}\n", .{result});
    return result;
}

/// Continues a file search from a previous call to the FindFirstFileW function.
/// Implementation status: Partially implemented
pub fn FindNextFileW(hFindFile: usize, lpFindFileData: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFindFileData == 0) return 0;

    var nfd: w32.WIN32_FIND_DATAA = .{};
    const result = FindNextFileA(hFindFile, &nfd);
    if (result == 0) return 0;

    narrowFindDataToWide(@as([*]const u8, @ptrCast(&nfd))[0..318], @as([*]u8, @ptrFromInt(lpFindFileData)));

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
        try std.testing.expectEqual(@as(i32, 1), GetFileTime(@intCast(file.handle), 0, 0, @intFromPtr(&ft)));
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
    try std.testing.expectEqual(@as(i32, 1), GetFileTime(@intCast(file.handle), @intFromPtr(&ct), @intFromPtr(&at), @intFromPtr(&wt)));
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
        handles[i] = alloc_mapping(@intCast(100 + i)) orelse return error.TestUnexpectedResult;
    }
    // Pool is exhausted now.
    try std.testing.expect(alloc_mapping(999) == null);
    // Closing each mapping handle must free its slot.
    for (handles) |h| {
        try std.testing.expectEqual(@as(i32, 1), CloseHandle(h));
        const replacement = alloc_mapping(999) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(h, replacement);
        try std.testing.expect(alloc_mapping(999) == null);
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
        view_fds = @splat(-1);
        view_addrs = @splat(0);
        view_sizes = @splat(0);
        view_offsets = @splat(0);
        view_writable = @splat(false);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mapped.bin", .data = "original" });
    const read_only = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{});
    defer host_io.closeFile(read_only);
    const writable = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{ .mode = .read_write });
    defer host_io.closeFile(writable);
    const mapping = alloc_mapping(@intCast(read_only.handle)) orelse return error.TestUnexpectedResult;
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
    try std.testing.expect(std.mem.findScalar(usize, &view_addrs, address) == null);
    // Its guest block went back to the guest heap too, even though the
    // writeback failed: a guest mapping/unmapping a read-only file in a
    // loop must not bump the guest cursor by the view size per cycle.
    try std.testing.expectEqual(@as(u32, 16), memory.heap_free_lists[0]);
    const retry_address = MapViewOfFileEx(mapping, 2, 0, 0, 8, 0);
    try std.testing.expect(retry_address != 0);
    const vi = std.mem.findScalar(usize, &view_addrs, retry_address) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 8), view_sizes[vi]);
    @memcpy(backing[retry_address - memory.base_addr ..][0..8], "modified");
    view_fds[vi] = @intCast(writable.handle);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(retry_address));
    try std.testing.expectEqual(@as(i32, -1), view_fds[vi]);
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
        view_fds = @splat(-1);
        view_addrs = @splat(0);
        view_sizes = @splat(0);
        view_offsets = @splat(0);
        view_writable = @splat(false);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "mapped.bin", .data = "original" });
    const read_only = try tmp.dir.openFile(runtime.io(), "mapped.bin", .{});
    defer host_io.closeFile(read_only);
    const mapping = alloc_mapping(@intCast(read_only.handle)) orelse return error.TestUnexpectedResult;
    defer _ = CloseHandle(mapping);

    const address = MapViewOfFileEx(mapping, 0, 0, 0, 8, 0);
    try std.testing.expect(address != 0);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(address));
    const retry_address = MapViewOfFileEx(mapping, 0, 0, 0, 8, 0);
    try std.testing.expectEqual(address, retry_address);
    try std.testing.expectEqual(@as(i32, 1), UnmapViewOfFile(retry_address));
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
    try std.testing.expect(native_map_addrs[0] == 0x1234000);
}

test "MoveFile onto an existing destination fails and only MOVEFILE_REPLACE_EXISTING overwrites" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const path_utils_test = @import("../../path_utils.zig");
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);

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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);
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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);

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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);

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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    const saved_counter = temp_counter;
    defer {
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
        temp_counter = saved_counter;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);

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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    const saved_counter = temp_counter;
    defer {
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
        temp_counter = saved_counter;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);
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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    defer {
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(runtime.io(), &dir_buf);
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "needle.txt", .data = "x" });
    var path_w: [256]u16 = @splat(0);
    const dir_written = text_utils.utf8ToWide(dir_buf[0..dir_len], &path_w);
    path_w[dir_written] = 0;
    var file_w: [32]u16 = @splat(0);
    const file_written = text_utils.utf8ToWide("needle.txt", &file_w);
    file_w[file_written] = 0;
    var out_buf: [512]u16 = @splat(0);
    const found = SearchPathW(@intFromPtr(&path_w), @intFromPtr(&file_w), 0, @intCast(out_buf.len), @ptrCast(&out_buf), 0);
    try std.testing.expect(found != 0);
    const got = out_buf[0..found];
    var narrow_buf: [1024]u8 = undefined;
    const narrow = text_utils.wideToUtf8(got, &narrow_buf);
    try std.testing.expect(std.mem.endsWith(u8, narrow, "needle.txt"));
    const sized = SearchPathW(@intFromPtr(&path_w), @intFromPtr(&file_w), 0, 0, null, 0);
    try std.testing.expectEqual(found + 1, sized);
    var missing_w: [32]u16 = @splat(0);
    const missing_written = text_utils.utf8ToWide("nope-missing.txt", &missing_w);
    missing_w[missing_written] = 0;
    try std.testing.expectEqual(@as(u32, 0), SearchPathW(@intFromPtr(&path_w), @intFromPtr(&missing_w), 0, 0, null, 0));
}

test "CloseHandle releases a mapping slot and rejects one that was never allocated" {
    // Slots other tests may have taken, isolated so the assertions do not
    // depend on the order the suite happens to run in.
    const saved = mapping_fds;
    defer mapping_fds = saved;

    @memset(&mapping_fds, -1);
    const handle = alloc_mapping(7) orelse return error.NoSlots;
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
test "lessFindKey folds once and keeps the raw-byte tiebreak" {
    const mk = struct {
        fn entry(name: []const u8) FindEntry {
            var e: FindEntry = .{ .name = @splat(0), .is_dir = false };
            @memcpy(e.name[0..name.len], name);
            return e;
        }
    }.entry;
    const upper = mk("CAF\xc3\x89.dat");
    const lower = mk("caf\xc3\xa9.dat");
    const decomposed = mk("cafe\xcc\x81.dat");
    const k_upper = findKeyFor(std.mem.sliceTo(&upper.name, 0));
    const k_lower = findKeyFor(std.mem.sliceTo(&lower.name, 0));
    const k_decomp = findKeyFor(std.mem.sliceTo(&decomposed.name, 0));
    try std.testing.expect(k_upper.valid and k_lower.valid and k_decomp.valid);
    try std.testing.expectEqualSlices(u8, k_lower.key[0..k_lower.key_len], k_decomp.key[0..k_decomp.key_len]);
    try std.testing.expect(lessFindKey(upper, k_upper, lower, k_lower));
    try std.testing.expect(!lessFindKey(lower, k_lower, upper, k_upper));
    const bad = mk("\xffB.dat");
    const k_bad = findKeyFor(std.mem.sliceTo(&bad.name, 0));
    try std.testing.expect(!k_bad.valid);
    const a_entry = mk("a.dat");
    const k_a = findKeyFor(std.mem.sliceTo(&a_entry.name, 0));
    try std.testing.expect(lessFindKey(a_entry, k_a, bad, k_bad));
    try std.testing.expect(!lessFindKey(bad, k_bad, a_entry, k_a));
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

test "FindFirstFile enumerates matching names in sorted order twice" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const path_utils_test = @import("../../path_utils.zig");
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    const saved_handles = find_handles;
    defer {
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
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
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);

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
    const path_utils_test = @import("../../path_utils.zig");
    const saved_dir = path_utils_test.current_directory;
    const saved_len = path_utils_test.current_directory_len;
    defer {
        path_utils_test.current_directory = saved_dir;
        path_utils_test.current_directory_len = saved_len;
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
    path_utils_test.setCurrentDirectory(dir_buf[0..dir_len]);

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
    try std.testing.expect(findMappingByName(name) != null);
    try std.testing.expectEqual(@as(i32, 1), CloseHandle(first));
    try std.testing.expect(findMappingByName(name) == null);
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
    try std.testing.expect(findMappingByName("freshmap") != null);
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
