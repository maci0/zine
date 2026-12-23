const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const state = @import("state.zig");

/// MSVCRT path utilities: _splitpath, _makepath, _fullpath,
/// _searchenv, _getcwd, _tempnam, _mktemp.
/// --- Path utilities ---
/// _mktemp: Replace the trailing run of 'X' characters in the template with
/// characters from a process-wide counter (the rightmost 'X' cycles fastest);
/// the count of trailing 'X's sets the width, so `XXXXXX` yields six
/// base-36 digits. Windows reserves six digits on `_mktemp` templates
/// regardless of the run length, so a shorter run narrows the name space.
/// The filled name is reserved with exclusive-create (like `tempnam`):
/// the counter resets every process, so a rerun must skip a name an
/// earlier run left on disk instead of handing it back for the guest to
/// open and truncate. The reserved empty file is left for the guest to
/// open, matching `_tempnam`'s reservation.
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
                if (tryCreateExclusive(slice[0..len])) break;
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
    if (trace.enable_tracing) {
        const d_str = if (drv) |d| std.mem.span(d) else "null";
        const dir_str = if (dir) |d| std.mem.span(d) else "null";
        const f_str = if (fname) |d| std.mem.span(d) else "null";
        const e_str = if (ext) |d| std.mem.span(d) else "null";
        trace.print("MSVCRT: _makepath(drv='{s}', dir='{s}', fname='{s}', ext='{s}')\n", .{ d_str, dir_str, f_str, e_str });
    }
    var len: usize = 0;
    if (drv) |d| {
        const s = std.mem.span(d);
        if (s.len > 0) {
            @memmove(out[len..][0..s.len], s);
            len += s.len;
            if (s[s.len - 1] != ':') {
                out[len] = ':';
                len += 1;
            }
        }
    }
    if (dir) |d| {
        const s = std.mem.span(d);
        if (s.len > 0) {
            @memmove(out[len..][0..s.len], s);
            len += s.len;
            if (s[s.len - 1] != '/' and s[s.len - 1] != '\\') {
                out[len] = '\\';
                len += 1;
            }
        }
    }
    if (fname) |d| {
        const s = std.mem.span(d);
        @memmove(out[len..][0..s.len], s);
        len += s.len;
    }
    if (ext) |d| {
        const s = std.mem.span(d);
        if (s.len > 0) {
            if (s[0] != '.') {
                out[len] = '.';
                len += 1;
            }
            @memmove(out[len..][0..s.len], s);
            len += s.len;
        }
    }
    out[len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _makepath -> {s}\n", .{out[0..len]});
}

/// Reused storage for `_fullpath(NULL, ...)` (sized to the largest request
/// seen) and `_getcwd(NULL, ...)`: one block each, overwritten per call, so
/// repeated calls cost a fixed footprint instead of a fresh block per call
/// on the free-less guest heap. Same bound as the inet_ntoa/asctime statics.
var fullpath_buf: ?[*]u8 = null;
/// Guards the lazy allocs and fills of fullpath_buf/getcwd_buf: two guest
/// threads racing the first calls both allocated (one block leaked on the
/// free-less guest heap, the smaller winning call could then overflow the
/// winner's block), and interleaved fills handed each caller a torn path.
/// Caller reads after unlock keep the C static-buffer aliasing contract.
var path_static_mutex: runtime.Mutex = .{};
var fullpath_buf_len: usize = 0;
var getcwd_buf: ?[*]u8 = null;

/// Implementation status: Partially implemented
pub fn fullpath(abs_buf: usize, rel: usize, max: usize) callconv(.c) usize {
    path_static_mutex.lock();
    defer path_static_mutex.unlock();
    if (rel == 0) return 0;
    const s = trace.c_span(rel);
    var dp = abs_buf;
    var dp_host: usize = 0;
    if (dp == 0) {
        const alloc_size = if (max > 0) max else 4096;
        const stub_common = @import("../shared.zig");
        if (fullpath_buf == null or fullpath_buf_len < alloc_size) {
            const p = stub_common.raw_alloc(alloc_size) orelse return 0;
            fullpath_buf = @as([*]u8, @ptrCast(p));
            fullpath_buf_len = alloc_size;
        }
        dp = @intFromPtr(fullpath_buf.?);
        dp_host = dp; // raw_alloc returns a host pointer already
    } else {
        // abs_buf is a GUEST virtual address (usize param — the comptime
        // thunk does not auto-translate). Without this, the result was
        // written to the raw guest VA in linear memory and the caller read
        // back an empty name → "fatal error C1074: 'IDB' is illegal
        // extension for PDB file".
        dp_host = trace.addr(dp);
    }
    const buf_size = if (max > 0) max else 4096;
    const cl = @min(s.len, buf_size - 1);
    @memmove(@as([*]u8, @ptrFromInt(dp_host))[0..cl], s[0..cl]);
    @as([*]u8, @ptrFromInt(dp_host))[cl] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _fullpath(abs={x}, rel='{s}', max={d}) -> {x}\n", .{ abs_buf, s, max, dp });
    return dp;
}

/// --- _searchenv / _getcwd ---
/// Implementation status: Partially implemented
pub fn searchenv(filename_ptr: usize, varname_ptr: usize, result_ptr: usize) callconv(.c) void {
    const filename = if (filename_ptr != 0) trace.c_span(filename_ptr) else "";
    const varname = if (varname_ptr != 0) trace.c_span(varname_ptr) else "";

    if (trace.enable_tracing) trace.print("MSVCRT: _searchenv('{s}', '{s}')\n", .{ filename, varname });

    if (result_ptr == 0) return;
    const result_buf = @as([*]u8, @ptrFromInt(trace.addr(result_ptr)));
    result_buf[0] = 0; // default to empty

    const env_val_ptr = @import("process.zig").getenv(varname_ptr);
    if (env_val_ptr == null) return;
    // getenv is called directly (not through the thunk layer), so it returns
    // a HOST pointer — do NOT run it through trace.c_span, which expects a
    // guest VA and would re-translate the host pointer into garbage.
    const env_val = std.mem.span(@as([*:0]const u8, @ptrCast(env_val_ptr.?)));

    var it = std.mem.splitScalar(u8, env_val, ';');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;

        // dir and filename are both guest-controlled lengths, and full_path
        // is a fixed stack buffer plus its NUL. A candidate that does not
        // fit cannot name a reachable file here, so skip it (the next PATH
        // entry may be short) rather than memcpy past the buffer.
        if (dir.len + filename.len + 2 > 1024) continue;

        var full_path: [1024]u8 = undefined;
        var full_len: usize = 0;
        @memcpy(full_path[full_len .. full_len + dir.len], dir);
        full_len += dir.len;
        if (full_path[full_len - 1] != '\\' and full_path[full_len - 1] != '/') {
            full_path[full_len] = '\\';
            full_len += 1;
        }
        @memcpy(full_path[full_len .. full_len + filename.len], filename);
        full_len += filename.len;
        full_path[full_len] = 0;

        // full_path is a HOST buffer on the stub stack — its address can
        // numerically fall inside the guest VA range, so passing it through
        // the guest-facing access() stub (which c_spans/translates its arg)
        // would re-translate it into garbage. Call the POSIX-level access
        // directly: it takes a host path and does its own toHostPath.
        const posix_fs = @import("../posix_fs.zig");
        if (posix_fs.access(@as([*:0]const u8, @ptrCast(&full_path)), 0) == 0) {
            @memcpy(result_buf[0..full_len], full_path[0..full_len]);
            result_buf[full_len] = 0;
            if (trace.enable_tracing) trace.print("  -> found at '{s}'\n", .{full_path[0..full_len]});
            return;
        }
    }
    if (trace.enable_tracing) trace.print("MSVCRT: _searchenv -> NOT FOUND\n", .{});
}

/// Implementation status: Partially implemented
pub fn getcwd(buffer_ptr: usize, maxlen: i32) callconv(.c) ?*anyopaque {
    path_static_mutex.lock();
    defer path_static_mutex.unlock();
    const host_io = @import("../host_io.zig");
    var cwd_buf: [1024]u8 = undefined;
    const cwd_len = host_io.getCwd(&cwd_buf); // raw syscall on Linux (TLS-safe)
    if (cwd_len == 0) return null;
    const path = cwd_buf[0..cwd_len];

    const buf: [*]u8 = if (buffer_ptr != 0) blk: {
        // maxlen is a signed guest size; comparing usize against it directly
        // relies on the mixed-sign peer-type resolution. Spell out the
        // non-positive case and cast only once maxlen is known positive.
        if (maxlen <= 0 or path.len >= @as(usize, @intCast(maxlen))) {
            state.setErrno(34); // ERANGE
            return null;
        }
        break :blk @ptrFromInt(trace.addr(buffer_ptr));
    } else getcwd_buf orelse blk: {
        // 1024 matches the stack cwd_buf above: the longest path getCwd
        // can hand back, so one allocation serves every later call.
        const raw = @import("../shared.zig").raw_alloc(1024) orelse return null;
        getcwd_buf = @ptrCast(raw);
        break :blk getcwd_buf.?;
    };
    @memcpy(buf[0..path.len], path);
    std.mem.replaceScalar(u8, buf[0..path.len], '/', '\\');
    buf[path.len] = 0;
    return buf;
}

/// The current directory of a drive: 0 names the current drive, 1 A:, 3 C:.
/// The guest has the C: drive alone, so any other fails with EACCES.
/// Implementation status: Partially implemented
pub fn getdcwd(drive: i32, buffer_ptr: usize, maxlen: i32) callconv(.c) ?*anyopaque {
    if (trace.enable_tracing) trace.print("MSVCRT: _getdcwd({d}, {x}, {d})\n", .{ drive, buffer_ptr, maxlen });
    if (drive != 0 and drive != 3) {
        state.setErrno(13); // EACCES
        return null;
    }
    return getcwd(buffer_ptr, maxlen);
}

var tempnam_counter: u32 = 0;

/// --- tempnam ---
/// Implementation status: Partially implemented
pub fn tempnam(dir_ptr: usize, prefix_ptr: usize) callconv(.c) usize {
    const prefix = if (prefix_ptr != 0) trace.c_span(prefix_ptr) else "tmp";
    _ = dir_ptr;

    // Probe with O_EXCL: the counter resets every process, so a name left
    // by an earlier run must be skipped, not recreated (truncated) here.
    var attempts: usize = 0;
    while (attempts < 10000) : (attempts += 1) {
        const count = @atomicRmw(u32, &tempnam_counter, .Add, 1, .monotonic);
        var name_buf: [256]u8 = undefined;
        const name = std.mem.print(&name_buf, "{s}_{d}.tmp\x00", .{ prefix, count }) catch "zine_tmp.tmp\x00";
        const name_slice = name[0 .. name.len - 1];
        if (tryCreateExclusive(name_slice)) {
            const alloc_ptr = std.heap.page_allocator.alloc(u8, name.len) catch {
                // The reserved file must not outlive a failed _tempnam:
                // unlink (best-effort) so the name does not leak as an
                // empty file the caller never learned about.
                _ = deleteTempFile(name_slice);
                return 0;
            };
            @memcpy(alloc_ptr[0..name.len], name[0..name.len]);
            if (trace.enable_tracing) trace.print("MSVCRT: _tempnam -> '{s}'\n", .{name_slice});
            return @intFromPtr(alloc_ptr.ptr);
        }
    }
    return 0;
}

/// `tmpnam(buf)` takes a single argument, unlike the two-argument
/// `_tempnam(dir, prefix)`: registering `tempnam` for `tmpnam` fed the
/// second "prefix" parameter from whatever the caller left in the next
/// stack slot. Delegate with the default prefix, then honour the buffer:
/// copy into `buf` and return it, or return the generated name directly
/// when `buf` is null.
/// Implementation status: Partially implemented
pub fn tmpnam(buf_ptr: usize) callconv(.c) usize {
    const generated = tempnam(0, 0);
    if (generated == 0 or buf_ptr == 0) return generated;
    const name = std.mem.span(@as([*:0]const u8, @ptrFromInt(generated)));
    const buf = @as([*]u8, @ptrFromInt(trace.addr(buf_ptr)));
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    std.heap.page_allocator.free(@as([*]u8, @ptrFromInt(generated))[0 .. name.len + 1]);
    return buf_ptr;
}

/// Create `name` empty, failing when it already exists. Raw create on
/// Linux: std.Io.Dir.createFile touches TLS (see _close).
fn tryCreateExclusive(name_slice: []const u8) bool {
    if (comptime @import("builtin").target.os.tag == .linux) {
        var nt_buf: [512]u8 = undefined;
        if (name_slice.len >= nt_buf.len) return false;
        @memcpy(nt_buf[0..name_slice.len], name_slice);
        nt_buf[name_slice.len] = 0;
        const rc = std.os.linux.open(@ptrCast(&nt_buf), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o666);
        const fd: isize = @bitCast(rc);
        if (fd >= 0) {
            _ = std.os.linux.close(@intCast(fd));
            return true;
        }
        return false;
    }
    const file = std.Io.Dir.cwd().createFile(runtime.io(), name_slice, .{ .read = false, .truncate = false, .exclusive = true }) catch |err| {
        // Only an already-existing name is an expected retry signal; any
        // other failure (permission, disk full) must be visible, or tempnam
        // burns its bounded retries on a full disk in silence.
        if (err != error.PathAlreadyExists) {
            log.warn("tempnam: reserving '{s}' failed: {t}", .{ name_slice, err });
        }
        return false;
    };
    file.close(runtime.io());
    return true;
}

/// Best-effort unlink of a reserved temp file (see `tempnam`): the caller
/// never received the name, so leaving it strands an empty file in the cwd.
fn deleteTempFile(name_slice: []const u8) void {
    if (comptime @import("builtin").target.os.tag == .linux) {
        var nt_buf: [512]u8 = undefined;
        if (name_slice.len >= nt_buf.len) {
            log.warn("tempnam cleanup: '{s}' too long to unlink ({d} bytes), file left in place", .{ name_slice, name_slice.len });
            return;
        }
        @memcpy(nt_buf[0..name_slice.len], name_slice);
        nt_buf[name_slice.len] = 0;
        const rc = std.os.linux.unlink(@ptrCast(&nt_buf));
        if (@as(isize, @bitCast(rc)) < 0) {
            const errno = std.os.linux.errno(rc);
            if (errno != .NOENT) log.warn("tempnam cleanup: unlink '{s}' failed: {t}", .{ name_slice, errno });
        }
        return;
    }
    std.Io.Dir.cwd().deleteFile(runtime.io(), name_slice) catch |err| {
        if (err != error.FileNotFound) log.warn("tempnam cleanup: deleteFile '{s}' failed: {t}", .{ name_slice, err });
    };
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
    std.heap.page_allocator.free(@as([*]u8, @ptrFromInt(got_ptr))[0 .. got.len + 1]);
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
    try std.testing.expect(getcwd(@intFromPtr(&here), here.len) != null);
    for ([_]i32{ 0, 3 }) |drive| {
        try std.testing.expectEqual(@intFromPtr(&there), @intFromPtr(getdcwd(drive, @intFromPtr(&there), there.len)));
        try std.testing.expectEqualStrings(std.mem.sliceTo(&here, 0), std.mem.sliceTo(&there, 0));
    }
    try std.testing.expect(getdcwd(1, @intFromPtr(&there), there.len) == null);
    try std.testing.expectEqual(@as(i32, 13), state.getErrno());
    try std.testing.expect(getdcwd(0, @intFromPtr(&there), 1) == null);
    try std.testing.expectEqual(@as(i32, 34), state.getErrno());
}
