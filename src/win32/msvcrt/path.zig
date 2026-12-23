const std = @import("std");
const trace = @import("../../trace.zig");
const path_utils = @import("../../path_utils.zig");
const x86_memory = @import("../../x86/memory.zig");
const host_io = @import("../host_io.zig");
const mem = @import("mem.zig");
const state = @import("state.zig");

/// Longest path these functions build, with its terminator.
const max_path = 1024;

fn fail(errno: i32) usize {
    state.setErrno(errno);
    return 0;
}

/// Makes sure that `name` is free, with an empty file as its reservation: the
/// counters below restart in every process, so a name that an earlier run left
/// on disk must be skipped, not handed out for the guest to truncate. False
/// when the name is taken. A name that no file can have (a missing directory)
/// counts as free; the guest's own open reports it.
fn reserve(name: []const u8) bool {
    const fd = host_io.open(name, host_io.O_CREAT | host_io.O_EXCL | host_io.O_WRONLY, 0o666);
    if (fd < 0) return host_io.access(name, 0) != 0;
    host_io.closeFile(host_io.fileFromFd(fd));
    return true;
}

/// _mktemp: Replace the trailing run of 'X' characters in the template with
/// characters from a process-wide counter (the rightmost 'X' cycles fastest);
/// the count of trailing 'X's sets the width, so `XXXXXX` yields six
/// base-36 digits. Windows reserves six digits on `_mktemp` templates
/// regardless of the run length, so a shorter run narrows the name space.
/// Implementation status: Partially implemented (counter-based; the probe
/// reserves the name, a guest that never creates it leaves an empty file)
var mktemp_counter: u32 = 0;
pub fn mktemp(template: ?*anyopaque) callconv(.c) ?*anyopaque {
    if (template) |t| {
        const slice = @as([*]u8, @ptrCast(t));

        // Find length and convert tmp\ prefix to tmp_ for posix compatibility
        var len: usize = 0;
        // Bound first, else element 4096 is read before the cap test.
        while (len < 4096 and slice[len] != 0) : (len += 1) {}

        // Convert backslash-based tmp path prefix to underscore for POSIX
        if (len >= 4 and slice[0] == 't' and slice[1] == 'm' and slice[2] == 'p' and slice[3] == '\\') {
            slice[3] = '_';
        }

        // Find the rightmost run of 'X' characters
        var x_start: usize = len;
        while (x_start > 0 and slice[x_start - 1] == 'X') : (x_start -= 1) {}
        const x_count = len - x_start;

        // Replace backslashes with forward slashes for posix file operations,
        // before probing so the reserved name is the name the guest receives.
        std.mem.replaceScalar(u8, slice[0..len], '\\', '/');

        if (x_count > 0) {
            const chars = "0123456789abcdefghijklmnopqrstuvwxyz";
            // Probe each candidate with exclusive-create; on collision
            // advance the counter and refill. Bounded like tempnam so
            // a saturated short-X namespace fails instead of spinning.
            var attempts: usize = 0;
            while (attempts < 10000) : (attempts += 1) {
                const count = @atomicRmw(u32, &mktemp_counter, .Add, 1, .monotonic);
                var val = count;
                var i: usize = 0;
                while (i < x_count) : (i += 1) {
                    const pos = len - 1 - i;
                    slice[pos] = chars[val % chars.len];
                    val /= @intCast(chars.len);
                }
                if (reserve(slice[0..len])) break;
            } else {
                return null;
            }
        }

        if (trace.enable_tracing) trace.print("MSVCRT: _mktemp -> '{s}'\n", .{slice[0..len]});
        return t;
    }
    return null;
}

/// Implementation status: Partially implemented
pub fn splitpath(path: [*:0]const u8, drv_out: ?[*]u8, dir_out: ?[*]u8, fname_out: ?[*]u8, ext_out: ?[*]u8) callconv(.c) void {
    splitPathUnits(u8, "{s}", "_splitpath", std.mem.span(path), .{ drv_out, dir_out, fname_out, ext_out });
}

/// Implementation status: Partially implemented
pub fn wsplitpath(path: [*:0]const u16, drv_out: ?[*]u16, dir_out: ?[*]u16, fname_out: ?[*]u16, ext_out: ?[*]u16) callconv(.c) void {
    splitPathUnits(u16, "{f}", "_wsplitpath", std.mem.span(path), .{ drv_out, dir_out, fname_out, ext_out });
}

/// `outs` receive the drive, directory, file name and extension.
fn splitPathUnits(comptime T: type, comptime spec: []const u8, comptime name: []const u8, s: []const T, outs: [4]?[*]T) void {
    const printable = struct {
        fn of(text: []const T) if (T == u8) []const u8 else @TypeOf(std.unicode.fmtUtf16Le(&.{})) {
            return if (T == u8) text else std.unicode.fmtUtf16Le(text);
        }
    }.of;
    if (trace.enable_tracing) trace.print("MSVCRT: " ++ name ++ "('" ++ spec ++ "')\n", .{printable(s)});
    const drive_len: usize = if (s.len >= 2 and s[1] == ':') 2 else 0;
    var de = drive_len;
    var es = s.len;
    for (drive_len..s.len) |i| {
        if (s[i] == '/' or s[i] == '\\') de = i + 1;
        if (s[i] == '.') es = i;
    }
    if (es < de) es = s.len;

    const parts = [4][]const T{ s[0..drive_len], s[drive_len..de], s[de..es], s[es..] };
    inline for (.{ "drv", "dir", "fname", "ext" }, parts, outs) |label, part, out| {
        if (out) |d| {
            @memmove(d[0..part.len], part);
            d[part.len] = 0;
            if (trace.enable_tracing) trace.print("MSVCRT: " ++ name ++ " " ++ label ++ "='" ++ spec ++ "'\n", .{printable(d[0..part.len])});
        }
    }
}

/// Implementation status: Partially implemented
pub fn makepath(out: [*]u8, drv: ?[*:0]const u8, dir: ?[*:0]const u8, fname: ?[*:0]const u8, ext: ?[*:0]const u8) callconv(.c) void {
    var len: usize = 0;
    inline for (.{ "drive", "directory", "name", "extension" }, .{ drv, dir, fname, ext }) |part, value| {
        const text = if (value) |v| std.mem.span(v) else "";
        if (text.len > 0) {
            if (comptime std.mem.eql(u8, part, "extension")) if (text[0] != '.') {
                out[len] = '.';
                len += 1;
            };
            @memmove(out[len..][0..text.len], text);
            len += text.len;
            const last = text[text.len - 1];
            const separator: ?u8 = if (comptime std.mem.eql(u8, part, "drive"))
                (if (last != ':') ':' else null)
            else if (comptime std.mem.eql(u8, part, "directory"))
                (if (last != '/' and last != '\\') '\\' else null)
            else
                null;
            if (separator) |c| {
                out[len] = c;
                len += 1;
            }
        }
    }
    out[len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _makepath -> {s}\n", .{out[0..len]});
}

/// Stores `text` in the guest's buffer of `size` bytes, or in a block that the
/// guest frees when it gave none. Returns its guest address, or 0 with errno.
fn storePath(text: []const u8, buffer: usize, size: usize) usize {
    if (text.len == 0) return fail(2); // ENOENT
    const out: [*]u8 = if (buffer != 0) blk: {
        if (text.len >= size) return fail(34); // ERANGE
        break :blk @ptrFromInt(trace.addr(buffer));
    } else @ptrCast(mem.malloc(@max(text.len + 1, @min(size, max_path))) orelse return 0);
    @memcpy(out[0..text.len], text);
    out[text.len] = 0;
    return if (buffer != 0) buffer else x86_memory.hostToGuest(@intFromPtr(out));
}

/// The current directory, where relative names resolve: the guest's own once
/// it is known, else the host's.
fn currentDirectory(buf: *[max_path]u8) []const u8 {
    const len = path_utils.copyCurrentDirectory(buf);
    const path = buf[0..if (len > 0) len else host_io.getCwd(buf)];
    std.mem.replaceScalar(u8, path, '/', '\\');
    return path;
}

/// Makes `path` absolute, with "." and ".." resolved. Empty when it is too long.
fn absolutePath(path: []const u8, buf: *[max_path]u8) []const u8 {
    var current: [max_path]u8 = undefined;
    const has_drive = path.len >= 2 and path[1] == ':';
    const rest = path[if (has_drive) 2 else 0..];
    const rooted = rest.len > 0 and (rest[0] == '\\' or rest[0] == '/');
    // A share's name stays above the root that ".." cannot leave.
    const share = rooted and !has_drive and rest.len > 1 and (rest[1] == '\\' or rest[1] == '/');
    const base = currentDirectory(&current);
    const drive = if (share) "\\" else if (has_drive) path[0..2] else base[0..@min(base.len, 2)];

    var len = drive.len;
    @memcpy(buf[0..len], drive);
    const root = len;
    for ([_][]const u8{ if (rooted) "" else base[@min(base.len, 2)..], rest }) |part| {
        var names = std.mem.tokenizeAny(u8, part, "\\/");
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                len = std.mem.findScalarLast(u8, buf[root..len], '\\') orelse 0;
                len += root;
                continue;
            }
            if (len + 1 + name.len >= buf.len) return "";
            buf[len] = '\\';
            @memcpy(buf[len + 1 ..][0..name.len], name);
            len += 1 + name.len;
        }
    }
    const directory = rest.len > 0 and (rest[rest.len - 1] == '\\' or rest[rest.len - 1] == '/');
    if (len == root or directory) {
        buf[len] = '\\';
        len += 1;
    }
    return buf[0..len];
}

/// Implementation status: Partially implemented
pub fn fullpath(buffer: usize, rel: usize, size: usize) callconv(.c) usize {
    const name = if (rel == 0) "" else trace.c_span(rel);
    var buf: [max_path]u8 = undefined;
    const path = if (name.len == 0) currentDirectory(&buf) else absolutePath(name, &buf);
    if (trace.enable_tracing) trace.print("MSVCRT: _fullpath('{s}', max={d}) -> '{s}'\n", .{ name, size, path });
    if (path.len == 0) return fail(34); // ERANGE
    return storePath(path, buffer, size);
}

/// Looks for a file in the current directory, then along the directories an
/// environment variable lists. Stores its full path, or an empty string.
/// Implementation status: Partially implemented
pub fn searchenv(filename_ptr: usize, varname_ptr: usize, result_ptr: usize) callconv(.c) void {
    if (result_ptr == 0) return;
    const result: [*]u8 = @ptrFromInt(trace.addr(result_ptr));
    const filename = if (filename_ptr != 0) trace.c_span(filename_ptr) else "";
    var buf: [max_path]u8 = undefined;
    const found: []const u8 = blk: {
        if (filename.len == 0) break :blk "";
        if (host_io.access(filename, 0) == 0) break :blk absolutePath(filename, &buf);
        // getenv returns a host pointer when it is called directly.
        const list = @import("process.zig").getenv(varname_ptr) orelse break :blk "";
        var it = std.mem.tokenizeScalar(u8, std.mem.span(@as([*:0]const u8, @ptrCast(list))), ';');
        while (it.next()) |dir| {
            const last = dir[dir.len - 1];
            // A candidate that does not fit cannot name a reachable file.
            const path = std.mem.print(&buf, "{s}{s}{s}", .{ dir, if (last == '\\' or last == '/') "" else "\\", filename }) catch continue;
            if (host_io.access(path, 0) == 0) break :blk path;
        }
        break :blk "";
    };
    @memmove(result[0..found.len], found);
    result[found.len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _searchenv -> '{s}'\n", .{found});
}

/// Implementation status: Partially implemented
pub fn getcwd(buffer: usize, maxlen: i32) callconv(.c) usize {
    var buf: [max_path]u8 = undefined;
    return storePath(currentDirectory(&buf), buffer, @intCast(@max(maxlen, 0)));
}

/// The current directory of a drive: 0 names the current drive, 1 A:, 3 C:.
/// The guest has the C: drive alone, so any other fails with EACCES.
/// Implementation status: Partially implemented
pub fn getdcwd(drive: i32, buffer: usize, maxlen: i32) callconv(.c) usize {
    if (trace.enable_tracing) trace.print("MSVCRT: _getdcwd({d}, {x}, {d})\n", .{ drive, buffer, maxlen });
    if (drive != 0 and drive != 3) return fail(13); // EACCES
    return getcwd(buffer, maxlen);
}

/// Changes the current directory.
/// Implementation status: Fully implemented
pub fn chdir(name: [*:0]const u8) callconv(.c) i32 {
    var buf: [max_path]u8 = undefined;
    const path = absolutePath(std.mem.span(name), &buf);
    const st = host_io.stat(path);
    if (trace.enable_tracing) trace.print("MSVCRT: _chdir('{s}') -> '{s}'\n", .{ name, path });
    if (path.len == 0 or st == null or st.?.kind != .directory) {
        state.setErrno(2); // ENOENT
        return -1;
    }
    path_utils.setCurrentDirectory(path);
    return 0;
}

/// Makes a drive the current one; the guest has the C: drive alone.
/// Implementation status: Partially implemented
pub fn chdrive(drive: i32) callconv(.c) i32 {
    if (drive == 3) return 0;
    state.setErrno(13); // EACCES
    return -1;
}

var tempnam_counter: u32 = 0;

/// Writes a free name for a file in `dir` into `buf`.
fn temporaryName(buf: *[max_path]u8, dir: []const u8, prefix: []const u8) ?[]const u8 {
    for (0..10000) |_| {
        const count = @atomicRmw(u32, &tempnam_counter, .Add, 1, .monotonic);
        const plain = dir.len == 0 or std.mem.eql(u8, dir, ".");
        const slash = if (plain or dir[dir.len - 1] == '\\' or dir[dir.len - 1] == '/') "" else "\\";
        const name = std.mem.print(buf, "{s}{s}{s}_{d}.tmp", .{ if (plain) "" else dir, slash, prefix, count }) catch return null;
        if (reserve(name)) {
            if (trace.enable_tracing) trace.print("MSVCRT: temporary name '{s}'\n", .{name});
            return name;
        }
    }
    return null;
}

/// Names a free file in the TMP directory, else in `dir_ptr`, else in the
/// current one. The guest frees the name.
/// Implementation status: Partially implemented
pub fn tempnam(dir_ptr: usize, prefix_ptr: usize) callconv(.c) usize {
    const dirs = [_][]const u8{
        if (@import("process.zig").getenv(x86_memory.hostToGuest(@intFromPtr("TMP")))) |value| std.mem.span(@as([*:0]const u8, @ptrCast(value))) else "",
        if (dir_ptr != 0) trace.c_span(dir_ptr) else "",
    };
    const dir = for (dirs) |dir| {
        if (host_io.stat(dir)) |st| if (st.kind == .directory) break dir;
    } else "";
    var buf: [max_path]u8 = undefined;
    return storePath(temporaryName(&buf, dir, if (prefix_ptr != 0) trace.c_span(prefix_ptr) else "tmp") orelse "", 0, 0);
}

/// Names a free file in the current directory, in the guest's buffer or in a
/// static one.
/// Implementation status: Partially implemented
pub fn tmpnam(buffer: usize) callconv(.c) usize {
    var buf: [max_path]u8 = undefined;
    const name = temporaryName(&buf, "", "tmp") orelse return 0;
    return storePath(name, if (buffer != 0) buffer else state.globalAddress("tmpnam"), name.len + 1);
}

test "tempnam skips a name left by an earlier run" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved = tempnam_counter;
    defer tempnam_counter = saved;
    // tempnam creates in the process cwd, so the colliding file goes
    // there and is removed on exit; the returned name must skip it.
    const collide = "tmp_1.tmp";
    const cfd = std.os.linux.open(collide, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o666);
    try std.testing.expect(@as(isize, @bitCast(cfd)) >= 0);
    _ = std.os.linux.close(@as(std.os.linux.fd_t, @intCast(@as(isize, @bitCast(cfd)))));
    defer _ = std.os.linux.unlink(collide);
    tempnam_counter = 1;
    const got_ptr = tempnam(0, @intFromPtr("tmp\x00"));
    try std.testing.expect(got_ptr != 0);
    const got = std.mem.span(@as([*:0]const u8, @ptrFromInt(got_ptr)));
    try std.testing.expectEqualStrings("tmp_2.tmp", got);
    var got_nt: [64]u8 = undefined;
    @memcpy(got_nt[0..got.len], got);
    got_nt[got.len] = 0;
    defer _ = std.os.linux.unlink(@ptrCast(&got_nt));
    mem.free(@ptrFromInt(got_ptr));
}

test "_mktemp skips a name left by an earlier run" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved = mktemp_counter;
    defer mktemp_counter = saved;

    // The probe reserves in the process cwd (like tempnam), so the
    // colliding file goes there and is removed on exit. A first run
    // created and kept it; the counter resets every process, so a
    // rerun's _mktemp must not hand the same name back for the guest
    // to truncate. Template trailing X-run is the _mktemp form.
    const collide = "mkprobe00\x00";
    const cfd = std.os.linux.open(@ptrCast(collide.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o666);
    try std.testing.expect(@as(isize, @bitCast(cfd)) >= 0);
    _ = std.os.linux.close(@as(std.os.linux.fd_t, @intCast(@as(isize, @bitCast(cfd)))));
    defer _ = std.os.linux.unlink(@ptrCast(collide.ptr));

    mktemp_counter = 0;
    var tmpl: [10:0]u8 = @splat(0);
    @memcpy(tmpl[0..7], "mkprobe");
    @memcpy(tmpl[7..9], "XX");
    const got_ptr = mktemp(&tmpl);
    try std.testing.expect(got_ptr != null);
    const got = std.mem.span(@as([*:0]const u8, @ptrCast(got_ptr.?)));
    try std.testing.expect(!std.mem.eql(u8, got, "mkprobe00"));
    try std.testing.expectEqualStrings("mkprobe01", got);
    var got_nt: [64]u8 = undefined;
    @memcpy(got_nt[0..got.len], got);
    got_nt[got.len] = 0;
    defer _ = std.os.linux.unlink(@ptrCast(&got_nt));
    // The earlier run's file still exists empty (the probe reserved a
    // fresh name instead of unlinking or truncating the collide file).
    try std.testing.expect(@import("../host_io.zig").stat("mkprobe00") != null);
}

test "tmpnam writes into the caller buffer and returns it" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved = tempnam_counter;
    defer tempnam_counter = saved;
    tempnam_counter = 0;
    var buf: [64:0]u8 = @splat(0);
    const got_ptr = tmpnam(@intFromPtr(&buf));
    try std.testing.expectEqual(@intFromPtr(&buf), got_ptr);
    const got = std.mem.span(@as([*:0]const u8, @ptrCast(&buf)));
    // Default prefix "tmp", first counter value 0, file created on disk.
    // `len > 0` alone would pass with a garbage or wrong-prefix name.
    try std.testing.expectEqualStrings("tmp_0.tmp", got);
    try std.testing.expectEqual(@as(u8, 0), buf[got.len]);
    var got_nt: [64]u8 = undefined;
    @memcpy(got_nt[0..got.len], got);
    got_nt[got.len] = 0;
    defer _ = std.os.linux.unlink(@ptrCast(&got_nt));
}

test "_wsplitpath and _splitpath split alike, in place too" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var outs: [4][32]u16 = undefined;
    wsplitpath(wide("C:\\d\u{e9}r\\a.b.txt"), &outs[0], &outs[1], &outs[2], &outs[3]);
    const want = [4][]const u16{ wide("C:"), wide("\\d\u{e9}r\\"), wide("a.b"), wide(".txt") };
    for (want, &outs) |part, *out| try std.testing.expectEqualSlices(u16, part, std.mem.sliceTo(out, 0));

    // The output may be the path's own buffer.
    var path = "C:\\dir\\name.ext".*;
    var terminated: [32:0]u8 = @splat(0);
    @memcpy(terminated[0..path.len], &path);
    splitpath(&terminated, null, null, &terminated, null);
    try std.testing.expectEqualStrings("name", std.mem.sliceTo(&terminated, 0));
}

test "_getdcwd takes the drive first and knows only C:" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    var here: [1024]u8 = undefined;
    var there: [1024]u8 = undefined;
    try std.testing.expectEqual(@intFromPtr(&here), getcwd(@intFromPtr(&here), here.len));
    for ([_]i32{ 0, 3 }) |drive| {
        try std.testing.expectEqual(@intFromPtr(&there), getdcwd(drive, @intFromPtr(&there), there.len));
        try std.testing.expectEqualStrings(std.mem.sliceTo(&here, 0), std.mem.sliceTo(&there, 0));
    }
    try std.testing.expectEqual(0, getdcwd(1, @intFromPtr(&there), there.len));
    try std.testing.expectEqual(@as(i32, 13), state.getErrno());
    try std.testing.expectEqual(0, getdcwd(0, @intFromPtr(&there), 1));
    try std.testing.expectEqual(@as(i32, 34), state.getErrno());
}

test "_fullpath, _chdir and _searchenv agree on the current directory" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    var saved: [max_path]u8 = undefined;
    const saved_len = path_utils.copyCurrentDirectory(&saved);
    defer path_utils.setCurrentDirectory(saved[0..saved_len]);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/here.txt", .data = "" });
    var host: [std.fs.max_path_bytes]u8 = undefined;
    const host_len = try tmp.dir.realPath(std.testing.io, &host);
    var dir_buf: [max_path]u8 = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "Z:{s}", .{host[0..host_len]}, 0);
    std.mem.replaceScalar(u8, dir, '/', '\\');

    var out: [max_path:0]u8 = @splat(0);
    var want: [max_path]u8 = undefined;
    const text = struct {
        fn of(buf: *const [max_path:0]u8) []const u8 {
            return std.mem.sliceTo(buf, 0);
        }
    }.of;
    try std.testing.expectEqual(0, chdir(dir));
    try std.testing.expectEqual(0, chdir("sub"));
    try std.testing.expectEqual(-1, chdir("nowhere"));
    try std.testing.expectEqual(2, state.getErrno());
    try std.testing.expectEqual(-1, chdir("here.txt"));
    try std.testing.expectEqual(@intFromPtr(&out), getcwd(@intFromPtr(&out), out.len));
    try std.testing.expectEqualStrings(try std.mem.print(&want, "{s}\\sub", .{dir}), text(&out));

    try std.testing.expectEqual(@intFromPtr(&out), fullpath(@intFromPtr(&out), @intFromPtr("./x/..\\here.txt"), out.len));
    try std.testing.expectEqualStrings(try std.mem.print(&want, "{s}\\sub\\here.txt", .{dir}), text(&out));
    try std.testing.expect(host_io.stat(text(&out)) != null);
    for ([_][2][:0]const u8{ .{ "c:/a/./b\\..\\..\\..\\d", "c:\\d" }, .{ "\\d\\", "Z:\\d\\" }, .{ "C:\\", "C:\\" }, .{ "\\\\host\\share\\f", "\\\\host\\share\\f" } }) |case| {
        _ = fullpath(@intFromPtr(&out), @intFromPtr(case[0].ptr), out.len);
        try std.testing.expectEqualStrings(case[1], text(&out));
    }
    try std.testing.expectEqual(0, fullpath(@intFromPtr(&out), @intFromPtr("here.txt"), 8));
    try std.testing.expectEqual(34, state.getErrno());
    // Without a buffer every call returns a block of its own.
    const first = fullpath(0, @intFromPtr("a"), 0);
    const second = fullpath(0, @intFromPtr("b"), 0);
    try std.testing.expect(first != second);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.span(@as([*:0]const u8, @ptrFromInt(first))), "\\sub\\a"));
    mem.free(@ptrFromInt(first));
    mem.free(@ptrFromInt(second));

    searchenv(@intFromPtr("here.txt"), @intFromPtr("ZINE_TEST_NONE"), @intFromPtr(&out));
    try std.testing.expectEqualStrings(try std.mem.print(&want, "{s}\\sub\\here.txt", .{dir}), text(&out));
    searchenv(@intFromPtr("absent.txt"), @intFromPtr("ZINE_TEST_NONE"), @intFromPtr(&out));
    try std.testing.expectEqualStrings("", text(&out));

    // A template with a directory names a file there.
    var template: [max_path:0]u8 = @splat(0);
    _ = try std.mem.print(&template, "{s}\\sub\\tXXXXXX", .{dir});
    try std.testing.expect(mktemp(&template) != null);
    try std.testing.expect(host_io.stat(text(&template)) != null);
}
