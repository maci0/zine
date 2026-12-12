//! MSVCRT time functions implementation.

const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const msvcrt = @import("state.zig");
const civil_time = @import("../civil_time.zig");

/// struct tm for localtime
const Tm = extern struct {
    tm_sec: i32 = 0,
    tm_min: i32 = 0,
    tm_hour: i32 = 0,
    tm_mday: i32 = 0,
    tm_mon: i32 = 0,
    tm_year: i32 = 0,
    tm_wday: i32 = 0,
    tm_yday: i32 = 0,
    tm_isdst: i32 = 0,
};
var localtime_result: Tm = .{};

/// Guards the documented static-buffer results below (localtime/ctime/
/// asctime/localtime64) and their guest-buf lazy allocs: two guest threads
/// formatting at once interleaved the fills, so a caller read a torn
/// date/time mix of both. The guest still reads the returned static buffer
/// after unlock — that aliasing is the C contract (same as MSVCRT on
/// Windows) — but the fill itself is now atomic w.r.t. other fills.
var time_static_mutex: runtime.Mutex = .{};

/// Broken-down conversion for a signed time_t. EpochSeconds takes an
/// unsigned count, so split with floor division and feed the civil helpers:
/// -1s is 1969-12-31 23:59:59, not the epoch. The instant is clamped to the
/// years tm_year (i32) can hold so a wild 64-bit input cannot trap the casts.
/// The bounds are the civil years 1900+minInt(i32)..1900+maxInt(i32), whose
/// (year - 1900) fits i32; the subtraction must widen before the cast, since
/// 1900+maxInt(i32) itself does not fit i32 and trapped in Debug / wrapped
/// in ReleaseFast for a clamped wild input (localtime64(i64max)).
fn fillTmSigned(tm: *Tm, ts_in: i64) void {
    const min_ts: i64 = civil_time.daysFromCivil(@as(i64, std.math.minInt(i32)) + 1900, 1, 1) * 86400;
    const max_ts: i64 = civil_time.daysFromCivil(@as(i64, std.math.maxInt(i32)) + 1900, 12, 31) * 86400 + 86399;
    const ts = std.math.clamp(ts_in, min_ts, max_ts);
    const days = @divFloor(ts, 86400);
    const secs_into_day: u17 = @intCast(@mod(ts, 86400));
    const cd = civil_time.civilFromDays(days);
    const jan1_days = civil_time.daysFromCivil(cd.year, 1, 1);
    tm.* = .{
        .tm_sec = @intCast(secs_into_day % 60),
        .tm_min = @intCast((secs_into_day / 60) % 60),
        .tm_hour = @intCast(secs_into_day / 3600),
        .tm_mday = @intCast(cd.day),
        .tm_mon = @intCast(cd.month - 1),
        .tm_year = @intCast(cd.year - 1900),
        .tm_wday = @intCast(@mod(days + 4, 7)),
        .tm_yday = @intCast(days - jan1_days),
        .tm_isdst = 0,
    };
}

/// Get current system time.
/// Implementation status: Partially implemented
pub fn time(time_out: ?*i32) callconv(.c) i32 {
    // time_t is 32 bits here, so a clock past 2038 saturates instead of
    // trapping in @intCast. -1 stays reserved for the error return.
    // Floor division: a pre-epoch clock at -0.5s is -1s (1969-12-31
    // 23:59:59), matching the floor split GetLocalTime and ftime use;
    // truncating reported the epoch with the second lost.
    const secs = @divFloor(runtime.nanoTimestamp(), std.time.ns_per_s);
    const t = @as(i32, @intCast(std.math.clamp(secs, std.math.minInt(i32), std.math.maxInt(i32))));
    if (time_out) |p| p.* = t;
    return t;
}

/// Convert time_t to struct tm as local time.
pub fn localtime(time_in: *const i32) callconv(.c) *Tm {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    // Signed broken-down conversion: -1 is 1969-12-31 23:59:59, the same
    // instant mktime of that tm returns, so the pair round-trips pre-epoch.
    fillTmSigned(&localtime_result, time_in.*);
    return &localtime_result;
}

var gmtime_result: Tm = .{};

/// Convert time_t to struct tm in UTC. The guest clock is UTC with no DST
/// (see kernel32/time.zig GetLocalTime), so gmtime and localtime break the
/// instant down identically here; a separate static buffer keeps the two
/// from clobbering each other when a guest holds both structs.
/// Implementation status: Partially implemented
pub fn gmtime(time_in: *const i32) callconv(.c) *Tm {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    fillTmSigned(&gmtime_result, time_in.*);
    return &gmtime_result;
}

/// Seconds between two time_t values (t1 - t0) as a double. The result is
/// an absolute-time difference: the guest clock has no zone or DST, so no
/// wall-clock adjustment applies across a transition.
/// Implementation status: Partially implemented
pub fn difftime(t1: i32, t0: i32) callconv(.c) f64 {
    return @floatFromInt(@as(i64, t1) - @as(i64, t0));
}

/// 64-bit difftime.
/// Implementation status: Partially implemented
pub fn difftime64(t1: i64, t0: i64) callconv(.c) f64 {
    return @floatFromInt(@as(i128, t1) - @as(i128, t0));
}

var ctime_buf: [26]u8 = undefined;
const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const mon_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Convert time_t to a string. Returns a static buffer: "Day Mon DD HH:MM:SS YYYY\n\0"
/// Implementation status: Partially implemented
pub fn ctime(time_in: ?*const i32) callconv(.c) [*]const u8 {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    var tm: Tm = .{};
    if (time_in) |p| {
        fillTmSigned(&tm, p.*);
    }
    const wday: usize = @intCast(@mod(tm.tm_wday, 7));
    const mon: usize = @intCast(@mod(tm.tm_mon, 12));
    const result = std.mem.print(&ctime_buf, "{s} {s} {d: >2} {d:0>2}:{d:0>2}:{d:0>2} {d}\n", .{
        day_names[wday],
        mon_names[mon],
        @as(u32, @intCast(@max(tm.tm_mday, 0))),
        @as(u32, @intCast(@max(tm.tm_hour, 0))),
        @as(u32, @intCast(@max(tm.tm_min, 0))),
        @as(u32, @intCast(@max(tm.tm_sec, 0))),
        @as(i64, tm.tm_year) + 1900,
    }) catch {
        @memcpy(ctime_buf[0..25], "Thu Jan 01 00:00:00 1970\n");
        ctime_buf[25] = 0;
        return &ctime_buf;
    };
    if (result.len < ctime_buf.len) ctime_buf[result.len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: ctime -> '{s}'\n", .{result});
    return &ctime_buf;
}

/// Set time zone environment variables.
/// Implementation status: Partially implemented
pub fn tzset() callconv(.c) void {
    msvcrt.msvcrt_timezone = 0;
    msvcrt.msvcrt_daylight = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _tzset()\n", .{});
}

/// Get current time into a _timeb structure.
/// Implementation status: Partially implemented
pub fn ftime(timeb_buf: [*]u8) callconv(.c) void {
    const ms = runtime.milliTimestamp();
    // The wall clock can sit before 1970 (negative ms) or past the 32-bit
    // time_t range; clamp the seconds and take the millisecond remainder in
    // the sign-safe form instead of casting a negative value to u64. Floor
    // division keeps secs/millitm a single instant: -1500ms is
    // secs=-2, millitm=500, not secs=-1 with a wrapped remainder.
    const secs: i32 = @intCast(std.math.clamp(@divFloor(ms, 1000), std.math.minInt(i32), std.math.maxInt(i32)));
    const millitm: u16 = @intCast(@mod(ms, 1000));
    @as(*align(1) i32, @ptrCast(timeb_buf[0..4])).* = secs; // time
    @as(*align(1) u16, @ptrCast(timeb_buf[4..6])).* = millitm; // millitm
    @as(*align(1) i16, @ptrCast(timeb_buf[6..8])).* = 0; // timezone
    @as(*align(1) i16, @ptrCast(timeb_buf[8..10])).* = 0; // dstflag
    if (trace.enable_tracing) trace.print("MSVCRT: _ftime(time={d}, ms={d})\n", .{ secs, millitm });
}

/// struct utimbuf for _utime/_futime: access then modify, as time_t seconds.
const Utimbuf = extern struct { actime: i32, modtime: i32 };

fn applyUtime(file: std.Io.File, times_ptr: usize) i32 {
    // Null times means "now" (utime semantics); otherwise both stamps come
    // from the guest utimbuf. Previously this returned success without
    // touching the file, so a guest that stamped a file to a DST-era
    // instant and read it back saw the wall-clock now instead.
    // The "now" stamp is the raw wall nanosecond reading (`time()` floors
    // that to whole seconds for its own return). It was stored after a
    // seconds conversion, so `_utime`/`_futime` with null times stamped
    // 2024 as 1.7e9 ns = 1970 instead of 1.7e18 ns.
    var atime_ns: i64 = @intCast(runtime.nanoTimestamp());
    var mtime_ns: i64 = atime_ns;
    if (times_ptr >= 0x10000) {
        const tb: *align(1) const Utimbuf = @ptrFromInt(trace.addr(times_ptr));
        atime_ns = @as(i64, tb.actime) * std.time.ns_per_s;
        mtime_ns = @as(i64, tb.modtime) * std.time.ns_per_s;
    } else if (times_ptr != 0) {
        return -1;
    }
    file.setTimestamps(runtime.io(), .{
        .access_timestamp = .{ .new = .{ .nanoseconds = atime_ns } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = mtime_ns } },
    }) catch return -1;
    return 0;
}

/// Set file modification time.
/// Implementation status: Partially implemented
pub fn stub_utime(path_ptr: usize, times_ptr: usize) callconv(.c) i32 {
    if (path_ptr < 0x10000) return -1;
    const host_io = @import("../host_io.zig");
    const path = trace.c_span(path_ptr);
    var host_buf: [1024]u8 = undefined;
    const path_utils = @import("../../path_utils.zig");
    const host_len = path_utils.toHostPath(path, &host_buf);
    if (host_len == 0) return -1;
    const file = std.Io.Dir.cwd().openFile(runtime.io(), host_buf[0..host_len], .{}) catch return -1;
    defer host_io.closeFile(file);
    const rc = applyUtime(file, times_ptr);
    if (rc != 0 and trace.enable_tracing) trace.print("MSVCRT: _utime('{s}') -> {d}\n", .{ path, rc });
    return rc;
}

/// Set file modification time using file descriptor.
/// Implementation status: Partially implemented
pub fn stub_futime(fd: i32, times_ptr: usize) callconv(.c) i32 {
    const host_io = @import("../host_io.zig");
    const file = host_io.fileFromFd(fd);
    const rc = applyUtime(file, times_ptr);
    if (trace.enable_tracing) trace.print("MSVCRT: _futime(fd={d}) -> {d}\n", .{ fd, rc });
    return rc;
}

/// Convert struct tm to time_t.
/// Implementation status: Partially implemented
pub fn mktime(tm: *Tm) callconv(.c) i32 {
    // Normalize the month into [1, 12], carrying overflow into the year.
    // tm_mon is 0-based; @divFloor/@mod handle out-of-range and negative values.
    const y: i64 = @as(i64, tm.tm_year) + 1900 + @divFloor(tm.tm_mon, 12);
    const m: i64 = @mod(tm.tm_mon, 12) + 1;

    // Days from epoch (1970-01-01), exact Gregorian calendar.
    const total_days = civil_time.daysFromCivil(y, m, tm.tm_mday);

    const total_secs = total_days * 86400 + @as(i64, tm.tm_hour) * 3600 + @as(i64, tm.tm_min) * 60 + @as(i64, tm.tm_sec);

    // The 32-bit mktime return is a signed time_t: values from
    // 1901-12-13 to 2038-01-19 are representable (negative results before
    // 1970 included), so only out-of-range results fail with -1. Clamping
    // every pre-epoch date to -1 made 1969-01-01 indistinguishable from
    // failure and broke round trips through localtime.
    if (total_secs < std.math.minInt(i32) or total_secs > std.math.maxInt(i32)) return -1;
    fillTmSigned(tm, total_secs);
    return @intCast(total_secs);
}

/// Convert struct tm to a 64-bit time_t. Same UTC normalization as mktime,
/// without the 32-bit range failure: instants past 2038-01-19 and before
/// 1901-12-13 round-trip through _localtime64 instead of failing as -1.
/// Implementation status: Partially implemented
pub fn mktime64(tm: *Tm) callconv(.c) i64 {
    const y: i64 = @as(i64, tm.tm_year) + 1900 + @divFloor(tm.tm_mon, 12);
    const m: i64 = @mod(tm.tm_mon, 12) + 1;
    const total_days = civil_time.daysFromCivil(y, m, tm.tm_mday);
    const total_secs = total_days * 86400 + @as(i64, tm.tm_hour) * 3600 + @as(i64, tm.tm_min) * 60 + @as(i64, tm.tm_sec);
    fillTmSigned(tm, total_secs);
    return total_secs;
}

var clock_start: ?i64 = null;
// Guarded by time_static_mutex: two threads racing the first clock() took
// different starts from the check-then-set otherwise.

/// Get elapsed processor time.
/// Implementation status: Partially implemented
pub fn clock() callconv(.c) i32 {
    // CLOCKS_PER_SEC is 1000 on MSVC. Measures elapsed time, so it must use
    // the monotonic clock: a wall-clock step would corrupt the delta.
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    const now = runtime.monoMilliTimestamp();
    if (clock_start == null) clock_start = now;
    const elapsed = now - clock_start.?;
    return @intCast(@min(elapsed, 0x7FFFFFFF));
}

var asctime_buf: [48]u8 = undefined;
/// Guest-side storage for asctime results. MSVC's asctime returns a static
/// buffer overwritten on every call; allocating fresh raw_alloc memory per
/// call made a guest that formats times in a loop grow the (free-less)
/// guest heap until allocation started failing. One persistent guest block,
/// reused like `inet_ntoa`'s in ws2_32, bounds it instead.
var asctime_guest_buf: ?[*]u8 = null;

/// Convert struct tm to string. Returns a static buffer formatted like C
/// asctime: "Www Mmm dd hh:mm:ss yyyy\n" with dd right-aligned in 3 columns.
/// Reads the caller's tm through the guest->host translation; out-of-range
/// field values are folded into range instead of indexing out of bounds.
/// Implementation status: Partially implemented
pub fn asctime(tm_ptr: usize) callconv(.c) [*]const u8 {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    var tm: Tm = .{ .tm_mday = 1, .tm_year = 70, .tm_wday = 4 }; // Unix epoch
    if (tm_ptr >= 0x10000) {
        const src: *align(1) const Tm = @ptrFromInt(trace.addr(tm_ptr));
        tm = src.*;
    } else if (trace.enable_tracing) {
        trace.print("MSVCRT: asctime(NULL tm) -> epoch\n", .{});
    }
    const wday: usize = @intCast(@mod(tm.tm_wday, 7));
    const mon: usize = @intCast(@mod(tm.tm_mon, 12));
    const result = std.mem.print(&asctime_buf, "{s} {s}{d:>3} {d:0>2}:{d:0>2}:{d:0>2} {d}\n", .{
        day_names[wday],
        mon_names[mon],
        @as(u32, @intCast(@max(tm.tm_mday, 0))),
        @as(u32, @intCast(@max(tm.tm_hour, 0))),
        @as(u32, @intCast(@max(tm.tm_min, 0))),
        @as(u32, @intCast(@max(tm.tm_sec, 0))),
        @as(i64, tm.tm_year) + 1900,
    }) catch {
        const fallback = "Thu Jan  1 00:00:00 1970\n";
        @memcpy(asctime_buf[0..fallback.len], fallback);
        asctime_buf[fallback.len] = 0;
        return &asctime_buf;
    };
    asctime_buf[result.len] = 0;
    // On WASM, serve from one persistent guest-memory buffer so x86 code can
    // read it and repeated calls don't grow the heap.
    const stub_common = @import("../shared.zig");
    if (x86_memory.guest_memory != null) {
        if (asctime_guest_buf == null) {
            if (stub_common.raw_alloc(asctime_buf.len)) |raw| {
                asctime_guest_buf = @as([*]u8, @ptrCast(raw));
            }
        }
        if (asctime_guest_buf) |ptr| {
            @memcpy(ptr[0..result.len], result);
            ptr[result.len] = 0;
            return ptr;
        }
    }
    return &asctime_buf;
}

/// 64-bit version of time().
/// Implementation status: Partially implemented
pub fn time64(t: ?*align(1) i64) callconv(.c) i64 {
    // Floor, same instant as time(): -0.5s is -1, not a truncated 0.
    const ts: i64 = @intCast(@divFloor(runtime.nanoTimestamp(), std.time.ns_per_s));
    if (t) |p| p.* = ts;
    return ts;
}

var tm64_buf: [64]u8 = @as([64]u8, @splat(0));
/// Guest-side storage for localtime64 results: one persistent block reused
/// per call (see asctime_guest_buf), so a guest calling it in a loop does
/// not grow the free-less guest heap one 64-byte block at a time.
var tm64_guest_buf: ?*[64]u8 = null;

/// 64-bit version of localtime(). Returns a static buffer.
/// struct tm is 40 bytes; the buffer is oversized so a guest that reads past
/// the struct sees zeroes rather than unrelated memory.
/// Implementation status: Partially implemented
pub fn localtime64(t: usize) callconv(.c) *[64]u8 {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    // A null time pointer yields the epoch, matching the 32-bit localtime.
    // The 64-bit time_t keeps dates past the 2038 32-bit limit and before
    // 1970, so the value is read as i64 and broken down signed.
    var ts: i64 = 0;
    if (t != 0) {
        const src: *align(1) const i64 = @ptrFromInt(trace.addr(t));
        ts = src.*;
    }
    var tm: Tm = .{};
    fillTmSigned(&tm, ts);
    // On WASM, serve from one persistent guest-memory block so x86 can
    // dereference it and repeated calls don't grow the heap.
    const stub_common = @import("../shared.zig");
    if (x86_memory.guest_memory != null) {
        if (tm64_guest_buf == null) {
            if (stub_common.raw_alloc(64)) |raw| {
                tm64_guest_buf = @as(*[64]u8, @ptrCast(raw));
            }
        }
        if (tm64_guest_buf) |ptr| {
            @memset(ptr, 0);
            @memcpy(ptr[0..@sizeOf(Tm)], std.mem.asBytes(&tm));
            return ptr;
        }
        @memset(&tm64_buf, 0);
        @memcpy(tm64_buf[0..@sizeOf(Tm)], std.mem.asBytes(&tm));
        return &tm64_buf;
    }
    @memset(&tm64_buf, 0);
    @memcpy(tm64_buf[0..@sizeOf(Tm)], std.mem.asBytes(&tm));
    return &tm64_buf;
}

var gmtime64_guest_buf: ?*[64]u8 = null;
var gmtime64_buf: [64]u8 = @as([64]u8, @splat(0));

/// 64-bit gmtime(). Returns a static buffer, separate from _localtime64's
/// so holding both results at once does not alias. On the UTC guest clock
/// the fields match _localtime64 for the same instant.
/// Implementation status: Partially implemented
pub fn gmtime64(t: usize) callconv(.c) *[64]u8 {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    var ts: i64 = 0;
    if (t != 0) {
        const src: *align(1) const i64 = @ptrFromInt(trace.addr(t));
        ts = src.*;
    }
    var tm: Tm = .{};
    fillTmSigned(&tm, ts);
    const stub_common = @import("../shared.zig");
    if (x86_memory.guest_memory != null) {
        if (gmtime64_guest_buf == null) {
            if (stub_common.raw_alloc(64)) |raw| {
                gmtime64_guest_buf = @as(*[64]u8, @ptrCast(raw));
            }
        }
        if (gmtime64_guest_buf) |ptr| {
            @memset(ptr, 0);
            @memcpy(ptr[0..@sizeOf(Tm)], std.mem.asBytes(&tm));
            return ptr;
        }
    }
    @memset(&gmtime64_buf, 0);
    @memcpy(gmtime64_buf[0..@sizeOf(Tm)], std.mem.asBytes(&tm));
    return &gmtime64_buf;
}

/// struct __timeb64 for _ftime64: 64-bit time_t seconds plus ms, timezone, dstflag.
const Timeb64 = extern struct {
    time: i64,
    millitm: u16,
    timezone: i16,
    dstflag: i16,
};

/// Get current time into a __timeb64 structure. Same floor split as _ftime,
/// at 64-bit width so a post-2038 virtual clock does not saturate.
/// Implementation status: Partially implemented
pub fn ftime64(timeb_buf: usize) callconv(.c) void {
    if (timeb_buf < 0x10000) return;
    const ms = runtime.milliTimestamp();
    const secs: i64 = @divFloor(ms, 1000);
    const millitm: u16 = @intCast(@mod(ms, 1000));
    const tb: *align(1) Timeb64 = @ptrFromInt(trace.addr(timeb_buf));
    tb.* = .{ .time = secs, .millitm = millitm, .timezone = 0, .dstflag = 0 };
    if (trace.enable_tracing) trace.print("MSVCRT: _ftime64(time={d}, ms={d})\n", .{ secs, millitm });
}

const full_day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const full_mon_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

/// Week number (0..53) of the date: %U counts Sundays as week starts, %W
/// Mondays. Days before the first such weekday of the year are week 0.
/// `first` is the yday of that first Sunday/Monday (0 when Jan 1 is
/// itself that weekday): (start - jan1_wday) mod 7 with start 0/1.
fn weekNumber(tm: *const Tm, sunday_start: bool) i64 {
    const jan1_days = civil_time.daysFromCivil(@as(i64, tm.tm_year) + 1900, 1, 1);
    const jan1_wday: i64 = @mod(jan1_days + 4, 7); // 0 = Sunday
    // Days from Jan 1 until the first week-start day (Sunday for %U,
    // Monday for %W); earlier days are week 0. Matches GNU date.
    const start_wday: i64 = if (sunday_start) 0 else 1; // 0 = Sunday, 1 = Monday
    const first: i64 = @mod(start_wday - jan1_wday, 7); // yday of first start weekday
    if (tm.tm_yday < first) return 0;
    return @divFloor(tm.tm_yday - first, 7) + 1;
}

/// Zero-pad targets below are formatted unsigned: Zig 0.17.1's padded
/// decimal on a signed value emits a leading `+` instead of the pad
/// (2 -> "+2", 29 -> "+29"), so every padded field casts through
/// @mod/@max to u32 -- the same form ctime/asctime already use.
fn pad2(v: i64) u32 {
    return @intCast(@mod(v, 100));
}
fn pad3(v: anytype) u32 {
    return @intCast(@max(v, 0));
}

fn appendStr(out: []u8, pos: *usize, s: []const u8) bool {
    if (pos.* + s.len > out.len) return false;
    @memcpy(out[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
    return true;
}

/// Format a broken-down UTC time with a C strftime pattern. Writes a
/// NUL-terminated string to `str` (at most `maxsize` bytes including the
/// NUL) and returns its length without the NUL, or 0 when the result does
/// not fit or an argument is null, leaving no partial string behind.
/// The guest clock is UTC: %Z expands to "UTC", %z to "+0000", and %Z never
/// claims a DST zone the +0000 offset contradicts.
/// Implementation status: Partially implemented
pub fn strftime(str: usize, maxsize: usize, format_ptr: usize, tm_ptr: usize) callconv(.c) usize {
    if (str == 0 or format_ptr < 0x10000 or tm_ptr < 0x10000 or maxsize == 0) return 0;
    const src: *align(1) const Tm = @ptrFromInt(trace.addr(tm_ptr));
    const tm = src.*;
    const fmt = trace.c_span(format_ptr);
    const out = @as([*]u8, @ptrFromInt(trace.addr(str)));
    if (maxsize > 65536) return 0; // c_span ceiling; a larger claim names no real buffer here
    var scratch: [1024]u8 = undefined;
    const cap = @min(maxsize - 1, scratch.len);
    var pos: usize = 0;
    const wday: usize = @intCast(@mod(tm.tm_wday, 7));
    const mon: usize = @intCast(@mod(tm.tm_mon, 12));
    const year_full: i64 = @as(i64, tm.tm_year) + 1900;
    const hour12: i64 = blk: {
        const h = @mod(tm.tm_hour, 24);
        break :blk if (h == 0 or h == 12) 12 else @mod(h, 12);
    };
    var i: usize = 0;
    while (i < fmt.len) {
        const ch = fmt[i];
        i += 1;
        if (ch != '%') {
            if (pos >= cap) return 0;
            scratch[pos] = ch;
            pos += 1;
            continue;
        }
        if (i >= fmt.len) {
            if (pos >= cap) return 0;
            scratch[pos] = '%';
            pos += 1;
            break;
        }
        const spec = fmt[i];
        i += 1;
        var num_buf: [40]u8 = undefined;
        const expanded: ?[]const u8 = switch (spec) {
            '%' => "%",
            'a' => day_names[wday],
            'A' => full_day_names[wday],
            'b', 'h' => mon_names[mon],
            'B' => full_mon_names[mon],
            // Zero/space pads here take unsigned values: `{d:0>2}` on a
            // signed value prints a leading '+' instead of a zero pad
            // (std.fmt reserves the pad slot for the sign). Wild guest tm
            // fields fold to 0 via @max, matching ctime/asctime below;
            // @mod results are already non-negative and cast directly.
            'c' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{s} {s} {d: >2} {d:0>2}:{d:0>2}:{d:0>2} {d}", .{
                    day_names[wday],           mon_names[mon],            pad2(tm.tm_mday), pad2(@mod(tm.tm_hour, 24)),
                    pad2(@mod(tm.tm_min, 60)), pad2(@mod(tm.tm_sec, 60)), year_full,
                }) catch break :blk null;
                break :blk s;
            },
            'C' => blk: {
                // The signed floor century, zero-padded: %C and %y must
                // recombine to the year (floor*100 + floored %y == year).
                // Truncating put year -1 in century 0 with %y=99, reading
                // back as year 99, and pad2's @mod folded every negative
                // century to 99/98.. with no sign. A format on the signed
                // century wider than two digits (100, 199, -2) prints in
                // full, matching the C library: the pad is a minimum width.
                const century = @divFloor(year_full, 100);
                const s = if (century >= 0)
                    std.fmt.bufPrint(&num_buf, "{d:0>2}", .{@as(u64, @intCast(century))}) catch break :blk null
                else
                    std.fmt.bufPrint(&num_buf, "-{d}", .{@as(u64, @intCast(-century))}) catch break :blk null;
                break :blk s;
            },
            'd' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(tm.tm_mday)}) catch break :blk null;
                break :blk s;
            },
            'e' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d: >2}", .{pad2(tm.tm_mday)}) catch break :blk null;
                break :blk s;
            },
            'H' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(@mod(tm.tm_hour, 24))}) catch break :blk null;
                break :blk s;
            },
            'I' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(hour12)}) catch break :blk null;
                break :blk s;
            },
            'j' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>3}", .{pad3(tm.tm_yday + 1)}) catch break :blk null;
                break :blk s;
            },
            'm' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(tm.tm_mon + 1)}) catch break :blk null;
                break :blk s;
            },
            'M' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(@mod(tm.tm_min, 60))}) catch break :blk null;
                break :blk s;
            },
            'n' => "\n",
            'p' => if (@mod(tm.tm_hour, 24) < 12) "AM" else "PM",
            'S' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(@mod(tm.tm_sec, 60))}) catch break :blk null;
                break :blk s;
            },
            // Seconds since the Unix epoch (UTC guest clock): recompute the
            // instant from the broken-down fields so %s round-trips with
            // mktime instead of failing the whole format. The fields are
            // folded as mktime folds them (@mod/@divFloor), so an
            // out-of-range tm still yields its normalized instant.
            's' => blk: {
                const y: i64 = @as(i64, tm.tm_year) + 1900 + @divFloor(tm.tm_mon, 12);
                const mo: i64 = @mod(tm.tm_mon, 12) + 1;
                const days = civil_time.daysFromCivil(y, mo, tm.tm_mday);
                const secs = days * 86400 + @as(i64, tm.tm_hour) * 3600 + @as(i64, tm.tm_min) * 60 + @as(i64, tm.tm_sec);
                const s = std.fmt.bufPrint(&num_buf, "{d}", .{secs}) catch break :blk null;
                break :blk s;
            },
            't' => "\t",
            'U' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(weekNumber(&tm, true))}) catch break :blk null;
                break :blk s;
            },
            'w' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d}", .{wday}) catch break :blk null;
                break :blk s;
            },
            'W' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(weekNumber(&tm, false))}) catch break :blk null;
                break :blk s;
            },
            'x' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}/{d:0>2}/{d:0>2}", .{ pad2(tm.tm_mon + 1), pad2(tm.tm_mday), pad2(@mod(year_full, 100)) }) catch break :blk null;
                break :blk s;
            },
            'X' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ pad2(hour12), pad2(@mod(tm.tm_min, 60)), pad2(@mod(tm.tm_sec, 60)) }) catch break :blk null;
                break :blk s;
            },
            'y' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d:0>2}", .{pad2(@mod(year_full, 100))}) catch break :blk null;
                break :blk s;
            },
            'Y' => blk: {
                const s = std.fmt.bufPrint(&num_buf, "{d}", .{year_full}) catch break :blk null;
                break :blk s;
            },
            'z' => "+0000",
            'Z' => "UTC",
            else => null,
        };
        if (expanded) |exp| {
            if (!appendStr(scratch[0..cap], &pos, exp)) return 0;
        } else {
            return 0;
        }
    }
    @memcpy(out[0..pos], scratch[0..pos]);
    out[pos] = 0;
    return pos;
}

/// Wide strftime. Same pattern language as the narrow strftime; the output
/// is ASCII by construction (fixed names and digits), so each byte widens
/// to one UTF-16 unit.
/// Implementation status: Partially implemented
pub fn wcsftime(str: usize, maxsize: usize, format_ptr: usize, tm_ptr: usize) callconv(.c) usize {
    if (str == 0 or format_ptr < 0x10000 or tm_ptr < 0x10000 or maxsize == 0) return 0;
    const wide_fmt = trace.c_span_w(format_ptr);
    // Narrow the format to ASCII bytes; a non-ASCII unit cannot be a
    // conversion specifier here and fails the whole format.
    var fmt_buf: [512]u8 = undefined;
    if (wide_fmt.len >= fmt_buf.len) return 0;
    for (wide_fmt, 0..) |unit, idx| {
        if (unit > 0x7F) return 0;
        fmt_buf[idx] = @intCast(unit);
    }
    // Stage host copies in statics: strftime reads through trace.addr,
    // which is the identity on native targets but translates on WASM,
    // so a stack buffer passed by host address would be mistranslated
    // there. The static staging keeps both paths on one code route.
    const staging = struct {
        var fmt_storage: [513]u8 = undefined;
        var tm_storage: Tm = undefined;
        var out_storage: [1024]u8 = undefined;
    };
    @memcpy(staging.fmt_storage[0..wide_fmt.len], fmt_buf[0..wide_fmt.len]);
    staging.fmt_storage[wide_fmt.len] = 0;
    const src: *align(1) const Tm = @ptrFromInt(trace.addr(tm_ptr));
    staging.tm_storage = src.*;
    const narrow_len = strftime(@intFromPtr(&staging.out_storage), staging.out_storage.len, @intFromPtr(&staging.fmt_storage), @intFromPtr(&staging.tm_storage));
    if (narrow_len == 0) return 0;
    if (maxsize <= narrow_len) return 0;
    const out = @as([*]u16, @ptrFromInt(trace.addr(str)));
    for (staging.out_storage[0..narrow_len], 0..) |b, idx| out[idx] = b;
    out[narrow_len] = 0;
    return narrow_len;
}

/// Write the current guest wall time as "HH:MM:SS" (8 chars + NUL).
/// Implementation status: Partially implemented
pub fn strtime(buf_ptr: usize) callconv(.c) void {
    if (buf_ptr < 0x10000) return;
    var tm: Tm = .{};
    fillTmSigned(&tm, @intCast(@divFloor(runtime.nanoTimestamp(), std.time.ns_per_s)));
    const out = @as([*]u8, @ptrFromInt(trace.addr(buf_ptr)));
    const s = std.fmt.bufPrint(out[0..9], "{d:0>2}:{d:0>2}:{d:0>2}", .{ pad2(tm.tm_hour), pad2(tm.tm_min), pad2(tm.tm_sec) }) catch return;
    _ = s;
    out[8] = 0;
}

/// Write the current guest wall date as "MM/DD/YY".
/// Implementation status: Partially implemented
pub fn strdate(buf_ptr: usize) callconv(.c) void {
    if (buf_ptr < 0x10000) return;
    var tm: Tm = .{};
    fillTmSigned(&tm, @intCast(@divFloor(runtime.nanoTimestamp(), std.time.ns_per_s)));
    const out = @as([*]u8, @ptrFromInt(trace.addr(buf_ptr)));
    const s = std.fmt.bufPrint(out[0..9], "{d:0>2}/{d:0>2}/{d:0>2}", .{ pad2(tm.tm_mon + 1), pad2(tm.tm_mday), pad2(@mod(@as(i64, tm.tm_year) + 1900, 100)) }) catch return;
    _ = s;
    out[8] = 0;
}

// Tests

const testing = std.testing;

fn asctimeStr(tm: *const Tm) []const u8 {
    return std.mem.sliceTo(asctime(@intFromPtr(tm)), 0);
}

test "ctime space-pads the day of month like C" {
    // "Thu Jan  1", not "Thu Jan 01": C's ctime day column is space-padded
    // to width 2, the same layout asctime uses at width 3.
    const epoch: i32 = 0;
    try testing.expectEqualStrings("Thu Jan  1 00:00:00 1970\n", std.mem.sliceTo(ctime(&epoch), 0));

    // A two-digit day occupies the whole column.
    const two_digit: i32 = 1000598400; // 2001-09-16T00:00:00Z
    try testing.expectEqualStrings("Sun Sep 16 00:00:00 2001\n", std.mem.sliceTo(ctime(&two_digit), 0));
}

test "asctime formats the caller's tm per the C standard layout" {
    // Classic C standard example: 1973-09-16 (a Sunday), 01:03:52.
    const tm: Tm = .{
        .tm_sec = 52,
        .tm_min = 3,
        .tm_hour = 1,
        .tm_mday = 16,
        .tm_mon = 8, // September, 0-based
        .tm_year = 73,
        .tm_wday = 0,
        .tm_yday = 258,
        .tm_isdst = 0,
    };
    try testing.expectEqualStrings("Sun Sep 16 01:03:52 1973\n", asctimeStr(&tm));

    // Single-digit day is space-padded to width 3, not zero-padded.
    const first: Tm = .{ .tm_year = 70, .tm_mday = 1, .tm_wday = 4 };
    try testing.expectEqualStrings("Thu Jan  1 00:00:00 1970\n", asctimeStr(&first));
}

test "asctime tolerates null and garbage fields" {
    // Null/near-null pointer falls back to the epoch date instead of crashing.
    const null_result = std.mem.sliceTo(asctime(0), 0);
    try testing.expectEqualStrings("Thu Jan  1 00:00:00 1970\n", null_result);

    // Out-of-range wday/mon fold into range rather than indexing out of bounds.
    const weird: Tm = .{ .tm_mday = 4, .tm_mon = 25, .tm_wday = -7 };
    try testing.expectEqualStrings("Sun Feb  4 00:00:00 1900\n", asctimeStr(&weird));

    // tm_year at the i32 edges: `tm_year + 1900` in i32 overflowed (trap in
    // Debug/ReleaseSafe, wrap in ReleaseFast); the widened i64 add prints
    // the true civil year. ctime shares the expression but its 32-bit
    // time_t input cannot reach these edges through fillTmSigned.
    const edge_hi: Tm = .{ .tm_year = std.math.maxInt(i32), .tm_mday = 1, .tm_wday = 1 };
    try testing.expect(std.mem.endsWith(u8, asctimeStr(&edge_hi), "2147485547\n"));
    const edge_lo: Tm = .{ .tm_year = std.math.minInt(i32), .tm_mday = 1, .tm_wday = 1 };
    try testing.expect(std.mem.endsWith(u8, asctimeStr(&edge_lo), "-2147481748\n"));
}

test "mktime interprets tm as UTC and normalizes month overflow" {
    // 2024-02-29T00:00:00Z exists only on leap years; pin its exact value.
    var leap_day: Tm = .{ .tm_mday = 29, .tm_mon = 1, .tm_year = 124 };
    try testing.expectEqual(@as(i32, 1709164800), mktime(&leap_day));

    var month13: Tm = .{ .tm_mday = 1, .tm_mon = 12, .tm_year = 123 };
    var jan: Tm = .{ .tm_mday = 1, .tm_mon = 0, .tm_year = 124 };
    try testing.expectEqual(mktime(&jan), mktime(&month13));
}

test "mktime updates normalized fields across leap days and year boundaries" {
    const cases = [_]struct { input: Tm, expected: Tm, timestamp: i32 }{
        .{
            .input = .{ .tm_year = 124, .tm_mon = 1, .tm_mday = 29, .tm_hour = 24, .tm_isdst = -1 },
            .expected = .{ .tm_year = 124, .tm_mon = 2, .tm_mday = 1, .tm_wday = 5, .tm_yday = 60 },
            .timestamp = 1709251200,
        },
        .{
            .input = .{ .tm_year = 123, .tm_mon = 11, .tm_mday = 31, .tm_hour = 23, .tm_min = 59, .tm_sec = 60 },
            .expected = .{ .tm_year = 124, .tm_mon = 0, .tm_mday = 1, .tm_wday = 1 },
            .timestamp = 1704067200,
        },
        .{
            .input = .{ .tm_year = 124, .tm_mon = -1, .tm_mday = 32, .tm_hour = -1 },
            .expected = .{ .tm_year = 123, .tm_mon = 11, .tm_mday = 31, .tm_hour = 23, .tm_wday = 0, .tm_yday = 364 },
            .timestamp = 1704063600,
        },
    };
    for (cases) |case| {
        var tm = case.input;
        try testing.expectEqual(case.timestamp, mktime(&tm));
        try testing.expectEqualDeep(case.expected, tm);
    }
}

test "mktime rejects dates outside time_t and leaves tm untouched" {
    // Past the 32-bit time_t ceiling on either side fails with -1, and the
    // caller's struct is not partially normalized. Pre-epoch dates inside
    // the range (1969-01-01 below) are valid signed time_t values.
    const cases = [_]Tm{
        .{ .tm_mday = 13, .tm_mon = 11, .tm_year = 1, .tm_hour = 20, .tm_min = 45, .tm_sec = 51 },
        .{ .tm_mday = 1, .tm_mon = 0, .tm_year = 200 },
    };
    for (cases) |input| {
        var tm = input;
        try testing.expectEqual(@as(i32, -1), mktime(&tm));
        try testing.expectEqualDeep(input, tm);
    }
}

fn tm64Of(t: ?*const i64) Tm {
    const buf = localtime64(if (t) |p| @intFromPtr(p) else 0);
    return @as(*align(1) const Tm, @ptrCast(buf)).*;
}

test "localtime64 converts timestamps the 32-bit time_t cannot hold" {
    // 2024-02-29T00:00:00Z, past the 2038 32-bit time_t limit.
    const leap_day: i64 = 1709164800;
    const tm = tm64Of(&leap_day);
    try testing.expectEqual(@as(i32, 2024 - 1900), tm.tm_year);
    try testing.expectEqual(@as(i32, 1), tm.tm_mon);
    try testing.expectEqual(@as(i32, 29), tm.tm_mday);
    try testing.expectEqual(@as(i32, 4), tm.tm_wday); // Thursday
    try testing.expectEqual(@as(i32, 59), tm.tm_yday); // 0-based day of year

    // Year boundaries land on the right day of week in both directions.
    const new_year: i64 = 1704067200; // 2024-01-01T00:00:00Z
    const ny = tm64Of(&new_year);
    try testing.expectEqual(@as(i32, 124), ny.tm_year);
    try testing.expectEqual(@as(i32, 0), ny.tm_mon);
    try testing.expectEqual(@as(i32, 1), ny.tm_mday);
    try testing.expectEqual(@as(i32, 0), ny.tm_yday);
    try testing.expectEqual(@as(i32, 1), ny.tm_wday); // Monday

    // A null pointer yields the epoch, not a zeroed struct.
    const null_tm = tm64Of(null);
    try testing.expectEqual(@as(i32, 70), null_tm.tm_year);
    try testing.expectEqual(@as(i32, 0), null_tm.tm_mon);
    try testing.expectEqual(@as(i32, 1), null_tm.tm_mday);
    try testing.expectEqual(@as(i32, 4), null_tm.tm_wday);

    // Pre-epoch times break down to their real civil date, not the epoch.
    const before: i64 = -86400;
    const old_tm = tm64Of(&before);
    try testing.expectEqual(@as(i32, 69), old_tm.tm_year);
    try testing.expectEqual(@as(i32, 11), old_tm.tm_mon);
    try testing.expectEqual(@as(i32, 31), old_tm.tm_mday);
    try testing.expectEqual(@as(i32, 0), old_tm.tm_hour);
    try testing.expectEqual(@as(i32, 3), old_tm.tm_wday); // Wednesday
}

test "localtime64 clamps wild timestamps to the tm_year edges without trapping" {
    // i64 extremes clamp to civil years 1900+maxInt/minInt(i32): tm_year
    // must be exactly maxInt/minInt(i32). Casting the civil year itself to
    // i32 trapped in Debug and wrapped in ReleaseFast.
    const hi: i64 = std.math.maxInt(i64);
    const hi_tm = tm64Of(&hi);
    try testing.expectEqual(std.math.maxInt(i32), hi_tm.tm_year);
    try testing.expectEqual(@as(i32, 11), hi_tm.tm_mon);
    try testing.expectEqual(@as(i32, 31), hi_tm.tm_mday);
    try testing.expectEqual(@as(i32, 23), hi_tm.tm_hour);
    try testing.expectEqual(@as(i32, 59), hi_tm.tm_min);
    try testing.expectEqual(@as(i32, 59), hi_tm.tm_sec);
    try testing.expectEqual(@as(i32, 364), hi_tm.tm_yday); // 2147485547 is not a leap year

    const lo: i64 = std.math.minInt(i64);
    const lo_tm = tm64Of(&lo);
    try testing.expectEqual(std.math.minInt(i32), lo_tm.tm_year);
    try testing.expectEqual(@as(i32, 0), lo_tm.tm_mon);
    try testing.expectEqual(@as(i32, 1), lo_tm.tm_mday);
    try testing.expectEqual(@as(i32, 0), lo_tm.tm_yday);
}

test "localtime64 keeps tm_isdst at 0 on the UTC guest clock" {
    const t: i64 = 1709164800;
    try testing.expectEqual(@as(i32, 0), tm64Of(&t).tm_isdst);
}

test "localtime inverts mktime on the UTC guest clock" {
    var t: i32 = 1709164800; // 2024-02-29T00:00:00Z
    const tm = localtime(&t);
    try testing.expectEqual(@as(i32, 2024 - 1900), tm.tm_year);
    try testing.expectEqual(@as(i32, 1), tm.tm_mon); // February
    try testing.expectEqual(@as(i32, 29), tm.tm_mday);
    try testing.expect(mktime(tm) == t);
}

test "_futime with null times stamps nanoseconds, not epoch seconds" {
    // Regression: the null-times branch divided the wall reading to
    // seconds and stored that as nanoseconds, so a 2024 clock stamped
    // 1.7e9 ns (1970-01-01T00:28:34Z). Pin a virtual clock at the leap-day
    // instant with a sub-second tail so seconds-vs-nanoseconds cannot hide.
    const stamp_ns: i128 = 1_709_164_800_123_456_789;
    var vclock = runtime.VirtualClock{ .now_ns = stamp_ns, .step_ns = 0 };
    runtime.installVirtualClock(&vclock);
    defer runtime.useHostClock();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(runtime.io(), "utime.bin", .{});
    defer @import("../host_io.zig").closeFile(file);
    const fd: i32 = @intCast(file.handle);

    try testing.expectEqual(@as(i32, 0), stub_futime(fd, 0));
    const st = try file.stat(runtime.io());
    try testing.expectEqual(stamp_ns, st.mtime.nanoseconds);
    try testing.expectEqual(stamp_ns, st.atime.?.nanoseconds);

    // Explicit times still land as guest time_t seconds.
    const tb: Utimbuf = .{ .actime = 100, .modtime = 200 };
    try testing.expectEqual(@as(i32, 0), stub_futime(fd, @intFromPtr(&tb)));
    const st2 = try file.stat(runtime.io());
    try testing.expectEqual(@as(i128, 100 * std.time.ns_per_s), st2.atime.?.nanoseconds);
    try testing.expectEqual(@as(i128, 200 * std.time.ns_per_s), st2.mtime.nanoseconds);
}

test "gmtime matches localtime fields and uses a separate buffer" {
    var t: i32 = 1709247909; // 2024-02-29 23:05:09 UTC (leap day)
    const g = gmtime(&t);
    try testing.expectEqual(@as(i32, 124), g.tm_year);
    try testing.expectEqual(@as(i32, 1), g.tm_mon);
    try testing.expectEqual(@as(i32, 29), g.tm_mday);
    try testing.expectEqual(@as(i32, 23), g.tm_hour);
    try testing.expectEqual(@as(i32, 5), g.tm_min);
    try testing.expectEqual(@as(i32, 9), g.tm_sec);
    try testing.expectEqual(@as(i32, 4), g.tm_wday); // Thursday
    try testing.expectEqual(@as(i32, 59), g.tm_yday);
    const l = localtime(&t);
    try testing.expectEqual(g.tm_year, l.tm_year);
    try testing.expectEqual(g.tm_mday, l.tm_mday);
    // The two results live in separate static buffers: a guest holding a
    // gmtime pointer across a localtime call must not see it clobbered.
    // Pointer inequality alone is weak (two calls could return distinct
    // scratch that still alias contents), so also pin that g still holds
    // the UTC breakdown after localtime ran, field by field.
    try testing.expect(g != l);
    try testing.expectEqual(@as(i32, 124), g.tm_year);
    try testing.expectEqual(@as(i32, 29), g.tm_mday);
    try testing.expectEqual(@as(i32, 23), g.tm_hour);
    // And the reverse: a later gmtime must not clobber the localtime result.
    const g2 = gmtime(&t);
    try testing.expectEqual(@intFromPtr(g), @intFromPtr(g2));
    try testing.expectEqual(@as(i32, 124), l.tm_year);
    try testing.expectEqual(@as(i32, 29), l.tm_mday);
}

test "difftime is an absolute difference with no DST adjustment" {
    try testing.expectEqual(@as(f64, 86400), difftime(1711929600, 1711843200));
    try testing.expectEqual(@as(f64, -3600), difftime(0, 3600));
    try testing.expectEqual(@as(f64, 4107542400), difftime64(4107542400, 0));
}

test "mktime64 normalizes Feb 29 on a non-leap year to Mar 1" {
    var tm: Tm = .{ .tm_year = 123, .tm_mon = 1, .tm_mday = 29, .tm_hour = 12 };
    const ts = mktime64(&tm);
    try testing.expectEqual(@as(i64, 1677672000), ts); // 2023-03-01 12:00 UTC
    try testing.expectEqual(@as(i32, 123), tm.tm_year);
    try testing.expectEqual(@as(i32, 2), tm.tm_mon);
    try testing.expectEqual(@as(i32, 1), tm.tm_mday);
}

test "_mktime64 round-trips a post-2038 instant the 32-bit mktime rejects" {
    var tm: Tm = .{ .tm_year = 200, .tm_mon = 2, .tm_mday = 1, .tm_hour = 0 };
    const ts = mktime64(&tm);
    try testing.expectEqual(@as(i64, 4107542400), ts); // 2100-03-01 00:00 UTC
    try testing.expectEqual(@as(i32, 200), tm.tm_year);
    var tm32: Tm = .{ .tm_year = 200, .tm_mon = 2, .tm_mday = 1, .tm_hour = 0 };
    try testing.expectEqual(@as(i32, -1), mktime(&tm32));
}

fn strftimeOut(fmt: []const u8, tm: *const Tm) []const u8 {
    const Static = struct {
        var buf: [128]u8 = @splat(0);
        var fmt_buf: [128]u8 = undefined;
    };
    @memset(&Static.buf, 0);
    @memcpy(Static.fmt_buf[0..fmt.len], fmt);
    Static.fmt_buf[fmt.len] = 0;
    const n = strftime(@intFromPtr(&Static.buf), Static.buf.len, @intFromPtr(&Static.fmt_buf), @intFromPtr(tm));
    std.debug.assert(n < Static.buf.len);
    return Static.buf[0..n];
}

test "strftime formats the UTC guest clock with an explicit zero offset" {
    var tm: Tm = .{};
    fillTmSigned(&tm, 1709247909); // 2024-02-29 23:05:09 UTC
    try testing.expectEqualStrings("2024-02-29 23:05:09 UTC +0000", strftimeOut("%Y-%m-%d %H:%M:%S %Z %z", &tm));
    try testing.expectEqualStrings("Thu", strftimeOut("%a", &tm));
    try testing.expectEqualStrings("Thursday", strftimeOut("%A", &tm));
    try testing.expectEqualStrings("Feb", strftimeOut("%b", &tm));
    try testing.expectEqualStrings("February", strftimeOut("%B", &tm));
    try testing.expectEqualStrings("060", strftimeOut("%j", &tm));
    try testing.expectEqualStrings("11", strftimeOut("%I", &tm));
    try testing.expectEqualStrings("PM", strftimeOut("%p", &tm));
    try testing.expectEqualStrings("24", strftimeOut("%y", &tm));
    try testing.expectEqualStrings("20", strftimeOut("%C", &tm));
    try testing.expectEqualStrings("02/29/24", strftimeOut("%x", &tm));
    try testing.expectEqualStrings("11:05:09", strftimeOut("%X", &tm));
}

test "strftime %C and %y recombine for negative years" {
    // Concrete bad inputs: year -1 (tm_year -1901) and -101. Truncating
    // %C gave century 0 (year -1 -> "00"/"99", reading back as 99) and
    // pad2 folded negative centuries unsigned, dropping the sign. The
    // signed floor century -1/-2 with the floored %y recombines exactly:
    // -1*100+99 = -1, -2*100+99 = -101.
    var neg_one: Tm = .{ .tm_year = -1901, .tm_mon = 0, .tm_mday = 1 };
    try testing.expectEqualStrings("-1", strftimeOut("%C", &neg_one));
    try testing.expectEqualStrings("99", strftimeOut("%y", &neg_one));
    try testing.expectEqualStrings("-1", strftimeOut("%Y", &neg_one));
    var neg_101: Tm = .{ .tm_year = -2001, .tm_mon = 0, .tm_mday = 1 };
    try testing.expectEqualStrings("-2", strftimeOut("%C", &neg_101));
    try testing.expectEqualStrings("99", strftimeOut("%y", &neg_101));
    // Exact centuries are unaffected by the floor/trunc choice; a
    // three-digit century prints in full rather than modulo 100.
    var neg_100: Tm = .{ .tm_year = -2000, .tm_mon = 0, .tm_mday = 1 };
    try testing.expectEqualStrings("-1", strftimeOut("%C", &neg_100));
    try testing.expectEqualStrings("00", strftimeOut("%y", &neg_100));
    var big: Tm = .{ .tm_year = 18099, .tm_mon = 0, .tm_mday = 1 }; // year 19999
    try testing.expectEqualStrings("199", strftimeOut("%C", &big));
    try testing.expectEqualStrings("99", strftimeOut("%y", &big));
}

test "strftime week numbers match GNU date on the UTC clock" {
    var tm: Tm = .{};
    fillTmSigned(&tm, 1709247909); // Thu 2024-02-29
    try testing.expectEqualStrings("08", strftimeOut("%U", &tm));
    try testing.expectEqualStrings("09", strftimeOut("%W", &tm));
    var jan1: Tm = .{};
    fillTmSigned(&jan1, 1704067200); // Mon 2024-01-01
    try testing.expectEqualStrings("00", strftimeOut("%U", &jan1));
    try testing.expectEqualStrings("01", strftimeOut("%W", &jan1));
    var dec31: Tm = .{};
    fillTmSigned(&dec31, 1735603200); // Tue 2024-12-31
    try testing.expectEqualStrings("52", strftimeOut("%U", &dec31));
    try testing.expectEqualStrings("53", strftimeOut("%W", &dec31));
}

test "strftime rejects unknown specifiers and undersized buffers without a partial string" {
    var tm: Tm = .{};
    fillTmSigned(&tm, 1709247909);
    var buf: [128]u8 = @splat('x');
    var fmt_bad: [8]u8 = .{ '%', 'Q', 0, 0, 0, 0, 0, 0 };
    try testing.expectEqual(@as(usize, 0), strftime(@intFromPtr(&buf), buf.len, @intFromPtr(&fmt_bad), @intFromPtr(&tm)));
    try testing.expectEqual(@as(u8, 'x'), buf[0]);
    var fmt_ok: [16]u8 = .{ '%', 'Y', '-', '%', 'm', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqual(@as(usize, 0), strftime(@intFromPtr(&buf), 4, @intFromPtr(&fmt_ok), @intFromPtr(&tm)));
    try testing.expectEqual(@as(u8, 'x'), buf[0]);
    try testing.expectEqual(@as(usize, 0), strftime(0, buf.len, @intFromPtr(&fmt_ok), @intFromPtr(&tm)));
}

test "strftime %s is seconds since the epoch and round-trips mktime" {
    var tm: Tm = .{};
    fillTmSigned(&tm, 1709247909);
    try testing.expectEqualStrings("1709247909", strftimeOut("%s", &tm));
    try testing.expectEqual(@as(i32, 1709247909), mktime(&tm));
    var neg: Tm = .{};
    fillTmSigned(&neg, -1);
    try testing.expectEqualStrings("-1", strftimeOut("%s", &neg));
}

test "wcsftime widens the narrow expansion to UTF-16" {
    var tm: Tm = .{};
    fillTmSigned(&tm, 1709247909);
    var fmt_w: [8]u16 = .{ '%', 'Y', '-', '%', 'm', 0, 0, 0 };
    var out_w: [32]u16 = @splat(0xFFFF);
    const n = wcsftime(@intFromPtr(&out_w), out_w.len, @intFromPtr(&fmt_w), @intFromPtr(&tm));
    try testing.expectEqual(@as(usize, 7), n);
    try testing.expectEqual(@as(u16, '2'), out_w[0]);
    try testing.expectEqual(@as(u16, '0'), out_w[1]);
    try testing.expectEqual(@as(u16, 0), out_w[7]);
}

test "_ftime64 keeps the 64-bit seconds the 32-bit _ftime saturates" {
    var vclock: runtime.VirtualClock = .{ .now_ns = 4_300_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&vclock);
    defer runtime.useHostClock();
    var tb_bytes: [10]u8 = undefined;
    ftime(&tb_bytes);
    const tb_time: i32 = @as(*align(1) const i32, @ptrCast(&tb_bytes)).*;
    try testing.expectEqual(@as(i64, std.math.maxInt(i32)), @as(i64, tb_time));
    var tb64: Timeb64 = undefined;
    ftime64(@intFromPtr(&tb64));
    try testing.expectEqual(@as(i64, 4_300_000_000), tb64.time);
    try testing.expectEqual(@as(i16, 0), tb64.timezone);
    try testing.expectEqual(@as(i16, 0), tb64.dstflag);
}

test "_gmtime64 holds its own fields apart from _localtime64" {
    var ts: i64 = 1709247909;
    const g = gmtime64(@intFromPtr(&ts));
    const gtm: *align(1) const Tm = @ptrCast(@alignCast(g));
    try testing.expectEqual(@as(i32, 29), gtm.tm_mday);
    try testing.expectEqual(@as(i32, 124), gtm.tm_year);
}
