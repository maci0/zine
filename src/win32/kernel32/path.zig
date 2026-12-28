const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const path_utils = @import("../../path_utils.zig");
const host_io = @import("../host_io.zig");
const w32cc = @import("../../calling_convention.zig");
const builtin = @import("builtin");
const kernel32_error = @import("error.zig");
const fail = kernel32_error.fail;
const file_mod = @import("file.zig");
const posix_fs = @import("../posix_fs.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");

// The guest's virtual current directory is canonically stored in
// path_utils so path translation and these stubs share one source of truth.

const ERROR_PATH_NOT_FOUND = 3;
const ERROR_ACCESS_DENIED = 5;
const ERROR_INVALID_PARAMETER = 87;
const ERROR_DIR_NOT_EMPTY = 145;
const ERROR_BAD_PATHNAME = 161;
const ERROR_ALREADY_EXISTS = 183;
const ERROR_FILENAME_EXCED_RANGE = 206;
const ERROR_DIRECTORY = 267;

/// Retrieves the current directory for the current process.
/// Implementation status: Partially implemented (returns C:\ by default)
pub fn GetCurrentDirectoryA(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetCurrentDirectoryA(len={d})\n", .{nBufferLength});
    var snapshot: [1024]u8 = undefined;
    return copyAnsiString(u8, currentDirectory(&snapshot), lpBuffer, nBufferLength);
}

/// The guest's current directory, copied into `buf`; the host's in Win32 form
/// until the guest sets one.
fn currentDirectory(buf: *[1024]u8) []const u8 {
    if (path_utils.current_directory_len == 0) {
        const len = host_io.getCwd(buf);
        if (trace.enable_tracing) trace.print("KERNEL32: getCwd retrieved '{s}'\n", .{buf[0..len]});
        path_utils.setCurrentDirectory(if (len > 0) buf[0..len] else "C:\\");
    }
    return buf[0..path_utils.copyCurrentDirectory(buf)];
}

/// Retrieves the current directory for the current process (Unicode version).
/// Implementation status: Partially implemented (returns C:\ by default)
pub fn GetCurrentDirectoryW(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetCurrentDirectoryW(len={d})\n", .{nBufferLength});
    var snapshot: [1024]u8 = undefined;
    return copyUtf8Wide(currentDirectory(&snapshot), lpBuffer, nBufferLength);
}

/// `copyAnsiString` to a wide buffer for text that is UTF-8.
fn copyUtf8Wide(text: []const u8, lpBuffer: usize, size: u32) u32 {
    const need = text_utils.utf16Len(text);
    if (lpBuffer == 0 or size <= need) return @intCast(need + 1);
    const out = @as([*]u16, @ptrFromInt(trace.addr(lpBuffer)));
    out[text_utils.utf8ToWide(text, out[0..need])] = 0;
    return @intCast(need);
}

/// Changes the current directory for the current process.
/// Implementation status: Fully implemented
pub fn SetCurrentDirectoryA(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    return setCurrentDirectory(trace.c_span(lpPathName));
}

/// Changes the current directory for the current process (Unicode version).
/// Implementation status: Fully implemented
pub fn SetCurrentDirectoryW(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    var narrow: [1024]u8 = undefined;
    return setCurrentDirectory(ansi.narrowWide(trace.c_span_w(lpPathName), &narrow));
}

fn setCurrentDirectory(name: []const u8) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetCurrentDirectory('{s}')\n", .{name});
    if (name.len == 0) return fail(ERROR_INVALID_PARAMETER);
    var buf: [1024]u8 = undefined;
    const full = fullPath(name, &buf) orelse return fail(ERROR_FILENAME_EXCED_RANGE);
    const dir = full[0..@max(std.mem.trimEnd(u8, full, "\\").len, "C:\\".len)];
    // A drive is there even when the host has no directory for it yet.
    if (dir.len > "C:\\".len) {
        const stat = host_io.stat(dir) orelse return fail(missingCode(dir));
        if (stat.kind != .directory) return fail(ERROR_DIRECTORY);
    }
    path_utils.setCurrentDirectory(dir);
    return 1;
}

/// Why the guest path `path` could not be used.
fn missingCode(path: []const u8) u32 {
    var host_buf: [1024]u8 = undefined;
    return file_mod.openErrorCode(host_buf[0..path_utils.toHostPath(path, &host_buf)]);
}

/// Writes the absolute form of `name` into `out`, with `.` and `..` resolved
/// against the guest's current directory. Null when it does not fit.
/// A path without a drive that starts at the root is on Z:, as it is for
/// `path_utils.toHostPath`. UNC and device paths stay as they are.
fn fullPath(name: []const u8, out: []u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, "\\\\")) {
        if (name.len > out.len) return null;
        @memcpy(out[0..name.len], name);
        return out[0..name.len];
    }
    var pos: usize = 0;
    var current_buf: [1024]u8 = undefined;
    for ([_][]const u8{ if (isRooted(name)) "" else currentDirectory(&current_buf), name }) |part| {
        var rest = part;
        if (isRooted(part)) {
            if (out.len < 2) return null;
            const has_drive = part.len > 1 and part[1] == ':';
            out[0..2].* = if (has_drive) part[0..2].* else "Z:".*;
            pos = 2;
            if (has_drive) rest = part[2..];
        }
        var components = std.mem.tokenizeAny(u8, rest, "\\/");
        while (components.next()) |component| {
            if (std.mem.eql(u8, component, ".")) continue;
            if (std.mem.eql(u8, component, "..")) {
                pos = std.mem.findScalarLast(u8, out[0..pos], '\\') orelse pos;
                continue;
            }
            if (component.len >= out.len - pos) return null;
            out[pos] = '\\';
            @memcpy(out[pos + 1 ..][0..component.len], component);
            pos += 1 + component.len;
        }
    }
    if (pos == 2 or fileNameStart(u8, name) == name.len) {
        if (pos == out.len) return null;
        out[pos] = '\\';
        pos += 1;
    }
    return out[0..pos];
}

/// Whether `path` starts with a drive or a separator.
fn isRooted(path: []const u8) bool {
    if (path.len == 0) return false;
    return path[0] == '\\' or path[0] == '/' or (path.len > 1 and path[1] == ':' and std.ascii.isAlphabetic(path[0]));
}

/// Writes the CP1252 `text` and its NUL at guest address `lpBuffer` when both
/// fit in `size` units, and returns the length written; else returns the size
/// required, NUL included. The Get*Directory, GetTempPath, and
/// GetEnvironmentVariable contract. A wide `Unit` takes the character each
/// byte stands for: 0x80 is U+20AC, so copying the byte would give a C1
/// control.
pub fn copyAnsiString(comptime Unit: type, text: []const u8, lpBuffer: usize, size: u32) u32 {
    if (lpBuffer == 0 or size <= text.len) return @intCast(text.len + 1);
    // lpBuffer is a guest VA (usize params are not auto-translated).
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpBuffer)));
    for (out[0..text.len], text) |*unit, c| unit.* = if (Unit == u8) c else @intCast(ansi.byteToCodepoint(c));
    out[text.len] = 0;
    return @intCast(text.len);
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
    return copyAnsiString(u8, windows_directory, lpBuffer, uSize);
}

pub fn GetWindowsDirectoryW(lpBuffer: usize, uSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetWindowsDirectoryW(buffer={x}, size={d})\n", .{ lpBuffer, uSize });
    return copyAnsiString(u16, windows_directory, lpBuffer, uSize);
}

const drives = "C:\\\x00";

/// Bit 2 is C:, the only drive.
/// Implementation status: Fully implemented
pub fn GetLogicalDrives() callconv(w32cc.WINAPI) u32 {
    return 1 << 2;
}

/// Implementation status: Fully implemented
pub fn GetLogicalDriveStringsA(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    return copyAnsiString(u8, drives, lpBuffer, nBufferLength);
}

/// Implementation status: Fully implemented
pub fn GetLogicalDriveStringsW(nBufferLength: u32, lpBuffer: usize) callconv(w32cc.WINAPI) u32 {
    return copyAnsiString(u16, drives, lpBuffer, nBufferLength);
}

test "the drive strings end with an empty one" {
    var buf: [8]u16 = @splat(0xFFFF);
    try std.testing.expectEqual(5, GetLogicalDriveStringsW(0, 0));
    try std.testing.expectEqual(4, GetLogicalDriveStringsW(buf.len, @intFromPtr(&buf)));
    try std.testing.expectEqualSlices(u16, &.{ 'C', ':', '\\', 0, 0, 0xFFFF }, buf[0..6]);
}

/// The longest path GetFullPathName resolves.
const max_full_path = 2048;

/// Retrieves the full path and file name of the specified file.
/// Implementation status: Partially implemented (`\x` is on Z:)
pub fn GetFullPathNameA(lpFileName: usize, nBufferLength: u32, lpBuffer: usize, lpFilePart: usize) callconv(w32cc.WINAPI) u32 {
    return fullPathName(u8, trace.c_span(lpFileName), nBufferLength, lpBuffer, lpFilePart);
}

/// Retrieves the full path and file name of the specified file (Unicode version).
/// Implementation status: Partially implemented (`\x` is on Z:)
pub fn GetFullPathNameW(lpFileName: usize, nBufferLength: u32, lpBuffer: usize, lpFilePart: usize) callconv(w32cc.WINAPI) u32 {
    var narrow: [max_full_path]u8 = undefined;
    return fullPathName(u16, text_utils.wideToUtf8(trace.c_span_w(lpFileName), &narrow), nBufferLength, lpBuffer, lpFilePart);
}

fn fullPathName(comptime Unit: type, name: []const u8, size: u32, lpBuffer: usize, lpFilePart: usize) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetFullPathName('{s}')\n", .{name});
    if (name.len == 0) return fail(ERROR_INVALID_PARAMETER);
    var buf: [max_full_path]u8 = undefined;
    return copyPath(Unit, fullPath(name, &buf) orelse return fail(ERROR_FILENAME_EXCED_RANGE), size, lpBuffer, lpFilePart);
}

/// Copies a path as `copyAnsiString` does, and stores where its file name
/// starts in the pointer at `lpFilePart`, null for a path that ends in a
/// separator.
pub fn copyPath(comptime Unit: type, path: []const u8, size: u32, lpBuffer: usize, lpFilePart: usize) u32 {
    const len = if (Unit == u8) copyAnsiString(u8, path, lpBuffer, size) else copyUtf8Wide(path, lpBuffer, size);
    if (lpFilePart != 0 and lpBuffer != 0 and len < size) {
        const at = fileNameStart(Unit, @as([*]const Unit, @ptrFromInt(trace.addr(lpBuffer)))[0..len]);
        const file_part: u32 = if (at == len) 0 else @truncate(lpBuffer + at * @sizeOf(Unit));
        @as(*align(1) u32, @ptrFromInt(trace.addr(lpFilePart))).* = file_part;
    }
    return len;
}

/// The string argument at guest address `ptr`, null for a null pointer.
pub fn ansiArg(ptr: usize) ?[]const u8 {
    return if (ptr == 0) null else trace.c_span(ptr);
}

/// `ansiArg` for a wide string, narrowed into `buf`.
pub fn wideArg(ptr: usize, buf: []u8) ?[]const u8 {
    return if (ptr == 0) null else ansi.narrowWide(trace.c_span_w(ptr), buf);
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
    _ = lpSecurityAttributes;
    return createDirectory(ansiArg(lpPathName));
}

/// Unicode twin of `CreateDirectoryA`: the path arrives wide, so it is
/// narrowed first. The A form would read the wide path as narrow bytes (the
/// first character followed by a NUL).
pub fn CreateDirectoryW(lpPathName: usize, lpSecurityAttributes: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpSecurityAttributes;
    var narrow: [1024]u8 = undefined;
    return createDirectory(wideArg(lpPathName, &narrow));
}

fn createDirectory(path_name: ?[]const u8) i32 {
    const path = path_name orelse return fail(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: CreateDirectory('{s}')\n", .{path});
    var host_buf: [1024]u8 = undefined;
    // toHostPath maps Win32 paths into drive_c/ and anchors ".." there, so a
    // guest cannot create directories outside the virtual drive.
    const host_path = posix_fs.hostPath(path, false, &host_buf) orelse {
        log.err("CreateDirectory('{s}'): cannot resolve to a host path", .{path});
        return fail(ERROR_PATH_NOT_FOUND);
    };
    if (host_io.stat(path) != null) return fail(ERROR_ALREADY_EXISTS);
    const code: u32 = if (comptime builtin.target.os.tag == .linux) switch (std.os.linux.errno(std.os.linux.mkdir(host_path, 0o777))) {
        .SUCCESS => return 1,
        .EXIST => ERROR_ALREADY_EXISTS,
        .NOENT, .NOTDIR => ERROR_PATH_NOT_FOUND,
        else => ERROR_ACCESS_DENIED,
    } else if (std.Io.Dir.cwd().createDir(runtime.io(), host_path, .default_dir)) return 1 else |err| createDirErrorCode(err);
    log.err("CreateDirectory('{s}'): host mkdir failed, error {d}", .{ path, code });
    return fail(code);
}

fn createDirErrorCode(err: anyerror) u32 {
    return switch (err) {
        error.PathAlreadyExists => ERROR_ALREADY_EXISTS,
        error.FileNotFound, error.NotDir => ERROR_PATH_NOT_FOUND,
        else => ERROR_ACCESS_DENIED,
    };
}

/// Creates the directory `pszPath`, which must be absolute, with any missing
/// parents. Returns 0 or the error code, ERROR_ALREADY_EXISTS for one that is
/// there, under any case.
/// Implementation status: Partially implemented (ignores the security attributes)
pub fn SHCreateDirectoryExW(hwnd: usize, pszPath: usize, psa: usize) callconv(w32cc.WINAPI) i32 {
    _ = hwnd;
    _ = psa;
    var narrow: [1024]u8 = undefined;
    const path = ansi.narrowWide(trace.c_span_w(pszPath), &narrow);
    if (!isRooted(path)) return ERROR_BAD_PATHNAME;
    var host_buf: [1024]u8 = undefined;
    const host_path = host_buf[0..path_utils.toHostPath(path, &host_buf)];
    if (host_path.len == 0) return ERROR_FILENAME_EXCED_RANGE;
    if (host_io.stat(path) != null) return ERROR_ALREADY_EXISTS;
    std.Io.Dir.cwd().createDirPath(runtime.io(), host_path) catch |err| {
        log.err("SHCreateDirectoryExW('{s}'): host mkdir failed: {t}", .{ path, err });
        return @intCast(createDirErrorCode(err));
    };
    return 0;
}

/// Deletes an existing empty directory. Returns TRUE on success.
/// Implementation status: Fully implemented
pub fn RemoveDirectoryA(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    return removeDirectory(ansiArg(lpPathName));
}

fn removeDirectory(path_name: ?[]const u8) i32 {
    const path = path_name orelse return fail(ERROR_INVALID_PARAMETER);
    if (trace.enable_tracing) trace.print("KERNEL32: RemoveDirectory('{s}')\n", .{path});
    var host_buf: [1024]u8 = undefined;
    const host_path = posix_fs.hostPath(path, true, &host_buf) orelse return fail(ERROR_PATH_NOT_FOUND);
    const code = deleteHostDirectory(host_path);
    if (code == 0) return 1;
    log.err("RemoveDirectory('{s}') failed, error {d}", .{ path, code });
    return fail(code);
}

/// Wide twin of `RemoveDirectoryA`: narrows the UTF-16 path first, like
/// `CreateDirectoryW`. The A form would read wide bytes as narrow, so "C:\d"
/// would arrive as "C".
pub fn RemoveDirectoryW(lpPathName: usize) callconv(w32cc.WINAPI) i32 {
    var narrow: [1024]u8 = undefined;
    return removeDirectory(wideArg(lpPathName, &narrow));
}

/// Returns 0 or the error code.
fn deleteHostDirectory(host_path: [:0]const u8) u32 {
    if (comptime builtin.target.os.tag == .linux) return switch (std.os.linux.errno(std.os.linux.rmdir(host_path))) {
        .SUCCESS => 0,
        .NOTEMPTY, .EXIST => ERROR_DIR_NOT_EMPTY,
        .NOTDIR => ERROR_DIRECTORY,
        else => file_mod.openErrorCode(host_path),
    };
    std.Io.Dir.cwd().deleteDir(runtime.io(), host_path) catch |err| return switch (err) {
        error.DirNotEmpty => ERROR_DIR_NOT_EMPTY,
        error.NotDir => ERROR_DIRECTORY,
        else => file_mod.openErrorCode(host_path),
    };
    return 0;
}

/// Determines whether a disk drive is a removable, fixed, CD-ROM, RAM disk, or network drive.
/// Implementation status: No-op fallback (returns DRIVE_FIXED)
pub fn stub_GetDriveTypeA(lpRootPathName: usize) callconv(w32cc.WINAPI) u32 {
    _ = lpRootPathName;
    return 3; // DRIVE_FIXED
}

/// Determines whether a disk drive is a removable, fixed, CD-ROM, RAM disk, or network drive (Unicode version).
/// Implementation status: Stub (returns DRIVE_FIXED)
pub const stub_GetDriveTypeW = stub_GetDriveTypeA;

/// Converts the path of an existing file to its long form (Unicode version).
/// Implementation status: Partially implemented (see GetShortPathNameA)
pub fn GetLongPathNameW(lpszShortPath: usize, lpszLongPath: usize, cchBuffer: u32) callconv(w32cc.WINAPI) u32 {
    var narrow: [1024]u8 = undefined;
    const path = trace.c_span_w(lpszShortPath);
    return copyExistingPath(u16, path, ansi.narrowWide(path, &narrow), lpszLongPath, cchBuffer);
}

/// Converts the path of an existing file to its short form.
/// Implementation status: Partially implemented (no file has a short name, as
/// on a volume without them, so a path is its own short form and long form)
pub fn GetShortPathNameA(lpszLongPath: usize, lpszShortPath: usize, cchBuffer: u32) callconv(w32cc.WINAPI) u32 {
    const path = trace.c_span(lpszLongPath);
    return copyExistingPath(u8, path, path, lpszShortPath, cchBuffer);
}

fn copyExistingPath(comptime Unit: type, path: []const Unit, name: []const u8, lpBuffer: usize, size: u32) u32 {
    if (host_io.stat(name) == null) return fail(missingCode(name));
    if (lpBuffer == 0 or size <= path.len) return @intCast(path.len + 1);
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpBuffer)));
    @memmove(out[0..path.len], path); // Both may be one buffer.
    out[path.len] = 0;
    return @intCast(path.len);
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
    var full: [1024]u16 = undefined;
    const lit = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expectEqual(ERROR_BAD_PATHNAME, SHCreateDirectoryExW(0, @intFromPtr(lit("Sub\\Deep")), 0));
    _ = GetFullPathNameW(@intFromPtr(lit("Sub\\Deep")), full.len, @intFromPtr(&full), 0);
    try std.testing.expectEqual(0, SHCreateDirectoryExW(0, @intFromPtr(&full), 0));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "SEdeep", .{}));
    var walked = try tmp.dir.openDir(runtime.io(), "Sub/Deep", .{});
    defer walked.close(runtime.io());
    // Rerun: same path, different case spelling: already there, no second dir.
    _ = GetFullPathNameW(@intFromPtr(lit("sub\\dEEp")), full.len, @intFromPtr(&full), 0);
    try std.testing.expectEqual(ERROR_ALREADY_EXISTS, SHCreateDirectoryExW(0, @intFromPtr(&full), 0));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(runtime.io(), "sub", .{}));
    var walked2 = try tmp.dir.openDir(runtime.io(), "Sub", .{});
    defer walked2.close(runtime.io());
}

test "path calls that fail say why, and both twins start in one directory" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    const saved_dir = path_utils.current_directory;
    const saved_len = path_utils.current_directory_len;
    defer {
        kernel32_error.SetLastError(saved_error);
        path_utils.current_directory = saved_dir;
        path_utils.current_directory_len = saved_len;
    }
    // Nothing set yet: the wide form starts from the host directory as well.
    var narrow: [1024]u8 = undefined;
    var wide: [1024]u16 = undefined;
    path_utils.current_directory_len = 0;
    const wide_len = GetCurrentDirectoryW(wide.len, @intFromPtr(&wide));
    path_utils.current_directory_len = 0;
    const narrow_len = GetCurrentDirectoryA(narrow.len, @intFromPtr(&narrow));
    try std.testing.expectEqual(narrow_len, wide_len);
    for (narrow[0..narrow_len], wide[0..wide_len]) |a, w| try std.testing.expectEqual(a, w);

    // A buffer too small gets the size that would do, not a failure.
    var small: [4]u8 = undefined;
    try std.testing.expectEqual("C:\\dir\\x".len + 1, GetFullPathNameA(@intFromPtr("C:\\dir\\x"), small.len, @intFromPtr(&small), 0));

    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(0, RemoveDirectoryA(@intFromPtr("zine-no-such-directory")));
    try std.testing.expectEqual(2, kernel32_error.GetLastError());
    for ([_]*const fn (usize) callconv(w32cc.WINAPI) i32{ &RemoveDirectoryA, &RemoveDirectoryW }) |remove| {
        kernel32_error.SetLastError(0);
        try std.testing.expectEqual(0, remove(0));
        try std.testing.expectEqual(87, kernel32_error.GetLastError());
    }
}

test "the guest's current directory is absolute, exists, and anchors GetFullPathName" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    var dir = try file_mod.TestDir.init();
    defer dir.deinit();
    const io = runtime.io();
    try dir.tmp.dir.createDirPath(io, "Sub/Deep");
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "Sub/file", .data = "" });
    var buf: [max_full_path]u8 = undefined;
    var root_buf: [1024]u8 = undefined;
    // A directory that is not there, or no directory, leaves the current one.
    const root = root_buf[0..GetFullPathNameA(@intFromPtr("."), root_buf.len, @intFromPtr(&root_buf), 0)];
    for ([_]struct { [:0]const u8, u32 }{ .{ "none", 2 }, .{ "none\\x", 3 }, .{ "sub\\FILE", ERROR_DIRECTORY } }) |case| {
        kernel32_error.SetLastError(0);
        try std.testing.expectEqual(0, SetCurrentDirectoryA(@intFromPtr(case[0].ptr)));
        try std.testing.expectEqual(case[1], kernel32_error.GetLastError());
    }
    // Relative steps add up.
    try std.testing.expectEqual(1, SetCurrentDirectoryA(@intFromPtr("Sub")));
    try std.testing.expectEqual(1, SetCurrentDirectoryW(@intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral(".\\Deep\\"))));
    const cases = [_]struct { [:0]const u8, []const u8, ?usize }{
        .{ "a.txt", "\\Sub\\Deep\\a.txt", 10 },
        .{ "..\\x/.\\y\\", "\\Sub\\x\\y\\", null },
        .{ "..\\..", "", 0 },
    };
    for (cases) |case| {
        var part: u32 = 1;
        const len = GetFullPathNameA(@intFromPtr(case[0].ptr), buf.len, @intFromPtr(&buf), @intFromPtr(&part));
        try std.testing.expect(std.mem.startsWith(u8, buf[0..len], root));
        try std.testing.expectEqualStrings(case[1], buf[root.len..len]);
        const at = case[2] orelse {
            try std.testing.expectEqual(0, part);
            continue;
        };
        if (at > 0) try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&buf) + root.len + at)), part);
    }
    try std.testing.expectEqual(3, GetFullPathNameA(@intFromPtr("c:\\a\\..\\.."), buf.len, @intFromPtr(&buf), 0));
    try std.testing.expectEqualStrings("c:\\", buf[0..3]);
    try std.testing.expectEqual(11, GetFullPathNameA(@intFromPtr("\\\\host\\a\\.."), buf.len, @intFromPtr(&buf), 0));

    // A long relative path, and a buffer that is one byte short of it.
    const long = @as([1120]u8, @bitCast(@as([160][7]u8, @splat("folder/".*)))) ++ "file.txt";
    @memcpy(buf[0 .. long.len + 1], long ++ "\x00");
    const full_len = GetCurrentDirectoryA(0, 0) - 1 + 1 + long.len;
    try std.testing.expectEqual(full_len + 1, GetFullPathNameA(@intFromPtr(&buf), @intCast(full_len), @intFromPtr(&buf), 0));
    try std.testing.expectEqual(full_len, GetFullPathNameA(@intFromPtr(&buf), @intCast(full_len + 1), @intFromPtr(&buf), 0));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..full_len], "\\Sub\\Deep\\" ++ @as([1120]u8, @bitCast(@as([160][7]u8, @splat("folder\\".*)))) ++ "file.txt"));

    // GetLongPathNameW asks for the room it needs and for a file that exists.
    const lit = std.unicode.utf8ToUtf16LeStringLiteral;
    var wide: [16]u16 = undefined;
    try std.testing.expectEqual(8, GetLongPathNameW(@intFromPtr(lit("..\\file")), @intFromPtr(&wide), 7));
    try std.testing.expectEqual(7, GetLongPathNameW(@intFromPtr(lit("..\\file")), @intFromPtr(&wide), 8));
    try std.testing.expectEqual(0, GetLongPathNameW(@intFromPtr(lit("..\\nofile")), @intFromPtr(&wide), wide.len));
    var short: [8]u8 = undefined;
    try std.testing.expectEqual(7, GetShortPathNameA(@intFromPtr("..\\file"), @intFromPtr(&short), 8));
    try std.testing.expectEqualStrings("..\\file", short[0..7]);
    // A directory is removed under any spelling, but not with something in it.
    try std.testing.expectEqual(0, RemoveDirectoryA(@intFromPtr("..\\..\\sub")));
    try std.testing.expectEqual(ERROR_DIR_NOT_EMPTY, kernel32_error.GetLastError());
    try std.testing.expectEqual(1, RemoveDirectoryA(@intFromPtr("..\\dEEp")));
}
