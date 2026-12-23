//! MSVCRT time functions implementation.

const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const msvcrt = @import("state.zig");
const civil_time = @import("../civil_time.zig");

const Tm = msvcrt.Tm;

/// Guards the static results in `Globals`: two guest threads formatting at once
/// interleaved the fills, so a caller read a mix of both. That the next call
/// overwrites what the last one returned is the C contract.
var time_static_mutex: runtime.Mutex = .{};

/// Broken-down conversion for a signed time_t. EpochSeconds takes an
/// unsigned count, so split with floor division and feed the civil helpers:
/// -1s is 1969-12-31 23:59:59, not the epoch. The instant is clamped to the
/// years tm_year (i32) can hold so a wild 64-bit input cannot trap the casts.
/// The bounds are the civil years 1900+minInt(i32)..1900+maxInt(i32), whose
/// (year - 1900) fits i32; the subtraction must widen before the cast, since
/// 1900+maxInt(i32) itself does not fit i32 and trapped in Debug / wrapped
/// in ReleaseFast for a clamped wild input (localtime64(i64max)).
fn fillTmSigned(tm: *align(1) Tm, ts_in: i64) void {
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
    const t = std.math.lossyCast(i32, time64(null));
    if (time_out) |p| p.* = t;
    return t;
}

/// Convert time_t to struct tm as local time.
/// Implementation status: Partially implemented
pub fn localtime(time_in: ?*align(1) const i32) callconv(.c) *align(1) Tm {
    return breakDown(&msvcrt.liveGlobals().local_tm, time_in);
}

/// Convert time_t to struct tm in UTC. The guest clock is UTC with no DST
/// (see kernel32/time.zig GetLocalTime), so gmtime and localtime break the
/// instant down identically here; a separate static buffer keeps the two
/// from clobbering each other when a guest holds both structs.
/// Implementation status: Partially implemented
pub fn gmtime(time_in: ?*align(1) const i32) callconv(.c) *align(1) Tm {
    return breakDown(&msvcrt.liveGlobals().utc_tm, time_in);
}

/// 64-bit version of localtime(), into the same static buffer.
/// Implementation status: Partially implemented
pub fn localtime64(time_in: ?*align(1) const i64) callconv(.c) *align(1) Tm {
    return breakDown(&msvcrt.liveGlobals().local_tm, time_in);
}

/// 64-bit version of gmtime(), into the same static buffer.
/// Implementation status: Partially implemented
pub fn gmtime64(time_in: ?*align(1) const i64) callconv(.c) *align(1) Tm {
    return breakDown(&msvcrt.liveGlobals().utc_tm, time_in);
}

/// A null `time_in`, of either time_t, is the epoch.
fn breakDown(tm: *align(1) Tm, time_in: anytype) *align(1) Tm {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    // Signed: -1 is 1969-12-31 23:59:59, the same instant mktime of that tm
    // returns, so the pair round-trips pre-epoch.
    fillTmSigned(tm, if (time_in) |p| p.* else 0);
    return tm;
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

const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const mon_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "Www Mmm dd hh:mm:ss yyyy\n" with dd right-aligned in 3 columns. Names
/// fold out-of-range fields instead of indexing out of bounds; negative
/// numbers print as zero. Returns the guest address of the static result.
fn formatTm(tm: *const Tm) usize {
    time_static_mutex.lock();
    defer time_static_mutex.unlock();
    const text = std.mem.printSentinel(&msvcrt.liveGlobals().time_text, "{s} {s}{d:>3} {d:0>2}:{d:0>2}:{d:0>2} {d}\n", .{
        day_names[@intCast(@mod(tm.tm_wday, 7))],
        mon_names[@intCast(@mod(tm.tm_mon, 12))],
        @as(u32, @intCast(@max(tm.tm_mday, 0))),
        @as(u32, @intCast(@max(tm.tm_hour, 0))),
        @as(u32, @intCast(@max(tm.tm_min, 0))),
        @as(u32, @intCast(@max(tm.tm_sec, 0))),
        @as(i64, tm.tm_year) + 1900,
    }, 0) catch "";
    if (trace.enable_tracing) trace.print("MSVCRT: formatted time '{s}'\n", .{text});
    return msvcrt.globalAddress("time_text");
}

/// Convert time_t to a string. Returns a static buffer: "Day Mon DD HH:MM:SS YYYY\n\0"
/// Implementation status: Partially implemented
pub fn ctime(time_in: ?*align(1) const i32) callconv(.c) usize {
    var tm: Tm = .{};
    fillTmSigned(&tm, if (time_in) |p| p.* else 0);
    return formatTm(&tm);
}

/// Set time zone environment variables.
/// Implementation status: Partially implemented
pub fn tzset() callconv(.c) void {
    const globals = msvcrt.liveGlobals();
    globals.timezone = 0;
    globals.daylight = 0;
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
pub fn utime(path_ptr: usize, times_ptr: usize) callconv(.c) i32 {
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
pub fn futime(fd: i32, times_ptr: usize) callconv(.c) i32 {
    const host_io = @import("../host_io.zig");
    const file = host_io.fileFromFd(fd);
    const rc = applyUtime(file, times_ptr);
    if (trace.enable_tracing) trace.print("MSVCRT: _futime(fd={d}) -> {d}\n", .{ fd, rc });
    return rc;
}

/// The UTC instant the broken-down fields name, out-of-range ones included.
fn tmSeconds(tm: *const Tm) i64 {
    // Normalize the month into [1, 12], carrying overflow into the year.
    // tm_mon is 0-based; @divFloor/@mod handle out-of-range and negative values.
    const y: i64 = @as(i64, tm.tm_year) + 1900 + @divFloor(tm.tm_mon, 12);
    const m: i64 = @mod(tm.tm_mon, 12) + 1;
    // Days from epoch (1970-01-01), exact Gregorian calendar.
    const days = civil_time.daysFromCivil(y, m, tm.tm_mday);
    return days * 86400 + @as(i64, tm.tm_hour) * 3600 + @as(i64, tm.tm_min) * 60 + @as(i64, tm.tm_sec);
}

/// Convert struct tm to time_t.
/// Implementation status: Partially implemented
pub fn mktime(tm: *Tm) callconv(.c) i32 {
    const total_secs = tmSeconds(tm);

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
    const total_secs = tmSeconds(tm);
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

/// Convert struct tm to string, in the buffer ctime uses.
/// Implementation status: Partially implemented
pub fn asctime(tm: ?*align(1) const Tm) callconv(.c) usize {
    const copy: Tm = if (tm) |p| p.* else .{ .tm_mday = 1, .tm_year = 70, .tm_wday = 4 }; // Unix epoch
    return formatTm(&copy);
}

/// 64-bit version of time().
/// Implementation status: Partially implemented
pub fn time64(t: ?*align(1) i64) callconv(.c) i64 {
    // Floor, same instant as time(): -0.5s is -1, not a truncated 0.
    const ts: i64 = @intCast(@divFloor(runtime.nanoTimestamp(), std.time.ns_per_s));
    if (t) |p| p.* = ts;
    return ts;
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
/// Format a broken-down UTC time with a C strftime pattern. Writes a
/// NUL-terminated string to `str` (at most `maxsize` bytes including the
/// NUL) and returns its length without the NUL, or 0 when the result does
/// not fit or an argument is null, leaving no partial string behind.
/// The guest clock is UTC: %Z expands to "UTC", %z to "+0000", and %Z never
/// claims a DST zone the +0000 offset contradicts.
/// Implementation status: Partially implemented
pub fn strftime(str: ?[*]u8, maxsize: u32, format: ?[*:0]const u8, tm: ?*align(1) const Tm) callconv(.c) u32 {
    return formatTime(u8, str, maxsize, format, tm);
}

/// Wide strftime, with the same pattern language.
/// Implementation status: Partially implemented
pub fn wcsftime(str: ?[*]u16, maxsize: u32, format: ?[*:0]const u16, tm: ?*align(1) const Tm) callconv(.c) u32 {
    return formatTime(u16, str, maxsize, format, tm);
}

fn formatTime(comptime Char: type, str: ?[*]Char, maxsize: u32, format: ?[*:0]const Char, tm_ptr: ?*align(1) const Tm) u32 {
    const out = str orelse return 0;
    const pattern = std.mem.span(format orelse return 0);
    const tm: Tm = (tm_ptr orelse return 0).*;
    // The first pass only measures, so that a refusal leaves `str` alone.
    const len = expandTime(Char, &.{}, pattern, &tm) orelse return 0;
    if (len >= maxsize) return 0;
    _ = expandTime(Char, out[0..len], pattern, &tm);
    out[len] = 0;
    return @intCast(len);
}

/// Expands `pattern` into `out`, or only measures it when `out` is empty. Null
/// for an unknown conversion.
fn expandTime(comptime Char: type, out: []Char, pattern: []const Char, tm: *const Tm) ?usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '%' or i + 1 == pattern.len) {
            if (out.len > 0) out[len] = pattern[i];
            len += 1;
            continue;
        }
        i += 1;
        const alternate = pattern[i] == '#' and i + 1 < pattern.len;
        if (alternate) i += 1;
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        writeConversion(&writer, std.math.cast(u8, pattern[i]) orelse return null, alternate, tm) catch return null;
        var text = writer.buffered();
        // '#' drops the leading zeros of a number.
        if (alternate) while (text.len > 1 and text[0] == '0') : (text = text[1..]) {};
        if (out.len > 0) for (out[len..][0..text.len], text) |*unit, c| {
            unit.* = c;
        };
        len += text.len;
    }
    return len;
}

/// One conversion of the "C" locale. The two-digit fields fold wild guest
/// values into range instead of printing more digits.
fn writeConversion(w: *std.Io.Writer, conversion: u8, alternate: bool, tm: *const Tm) error{ WriteFailed, Unknown }!void {
    const day = @mod(tm.tm_wday, 7);
    const month = @mod(tm.tm_mon, 12);
    const year = @as(i64, tm.tm_year) + 1900;
    const hour = @mod(tm.tm_hour, 24);
    switch (conversion) {
        '%' => try w.writeByte('%'),
        'a' => try w.writeAll(day_names[@intCast(day)]),
        'A' => try w.writeAll(full_day_names[@intCast(day)]),
        'b', 'h' => try w.writeAll(mon_names[@intCast(month)]),
        'B' => try w.writeAll(full_mon_names[@intCast(month)]),
        // msvcrt.dll's C locale: "MM/dd/yy HH:mm:ss", with '#' the long date.
        'c' => {
            try writeConversion(w, 'x', alternate, tm);
            try w.writeByte(' ');
            try writeConversion(w, 'X', false, tm);
        },
        // The signed floor century, so that %C and %y recombine to the year:
        // floor*100 + floored %y. The pad is a minimum width.
        'C' => {
            const century = @divFloor(year, 100);
            if (century < 0) try w.print("{d}", .{century}) else try w.print("{d:0>2}", .{@as(u64, @intCast(century))});
        },
        'd' => try w.print("{d:0>2}", .{pad2(tm.tm_mday)}),
        'e' => try w.print("{d: >2}", .{pad2(tm.tm_mday)}),
        'H' => try w.print("{d:0>2}", .{pad2(hour)}),
        'I' => try w.print("{d:0>2}", .{pad2(@mod(hour + 11, 12) + 1)}),
        'j' => try w.print("{d:0>3}", .{@as(u32, @intCast(@max(tm.tm_yday +| 1, 0)))}),
        'm' => try w.print("{d:0>2}", .{pad2(@as(i64, tm.tm_mon) + 1)}),
        'M' => try w.print("{d:0>2}", .{pad2(@mod(tm.tm_min, 60))}),
        'n' => try w.writeByte('\n'),
        'p' => try w.writeAll(if (hour < 12) "AM" else "PM"),
        'S' => try w.print("{d:0>2}", .{pad2(@mod(tm.tm_sec, 60))}),
        // Seconds since the epoch, folding the fields as mktime does.
        's' => try w.print("{d}", .{tmSeconds(tm)}),
        't' => try w.writeByte('\t'),
        'U' => try w.print("{d:0>2}", .{pad2(weekNumber(tm, true))}),
        'w' => try w.print("{d}", .{day}),
        'W' => try w.print("{d:0>2}", .{pad2(weekNumber(tm, false))}),
        'x' => if (alternate)
            try w.print("{s}, {s} {d:0>2}, {d}", .{ full_day_names[@intCast(day)], full_mon_names[@intCast(month)], pad2(tm.tm_mday), year })
        else
            try w.print("{d:0>2}/{d:0>2}/{d:0>2}", .{ pad2(@as(i64, tm.tm_mon) + 1), pad2(tm.tm_mday), pad2(year) }),
        'X' => try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ pad2(hour), pad2(@mod(tm.tm_min, 60)), pad2(@mod(tm.tm_sec, 60)) }),
        'y' => try w.print("{d:0>2}", .{pad2(year)}),
        'Y' => try w.print("{d}", .{year}),
        'z' => try w.writeAll("+0000"),
        'Z' => try w.writeAll("UTC"),
        else => return error.Unknown,
    }
}

/// Write the current guest wall time as "HH:MM:SS" (8 chars + NUL).
/// Implementation status: Partially implemented
pub fn strtime(buf: ?[*]u8) callconv(.c) ?[*]u8 {
    return formatNow(buf, "%H:%M:%S");
}

/// Write the current guest wall date as "MM/DD/YY".
/// Implementation status: Partially implemented
pub fn strdate(buf: ?[*]u8) callconv(.c) ?[*]u8 {
    return formatNow(buf, "%m/%d/%y");
}

fn formatNow(buf: ?[*]u8, comptime pattern: [:0]const u8) ?[*]u8 {
    var tm: Tm = .{};
    fillTmSigned(&tm, time64(null));
    _ = formatTime(u8, buf, 9, pattern, &tm);
    return buf;
}

// Tests

const testing = std.testing;

fn staticText(address: usize) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(trace.addr(address))));
}

fn asctimeStr(tm: *const Tm) []const u8 {
    return staticText(asctime(tm));
}

test "ctime space-pads the day of month like C" {
    // "Thu Jan  1", not "Thu Jan 01": C's ctime day column is space-padded
    // to width 2, the same layout asctime uses at width 3.
    const epoch: i32 = 0;
    try testing.expectEqualStrings("Thu Jan  1 00:00:00 1970\n", staticText(ctime(&epoch)));

    // A two-digit day occupies the whole column.
    const two_digit: i32 = 1000598400; // 2001-09-16T00:00:00Z
    try testing.expectEqualStrings("Sun Sep 16 00:00:00 2001\n", staticText(ctime(&two_digit)));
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
    const null_result = staticText(asctime(null));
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
    return localtime64(t).*;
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
    var copy = tm.*;
    try testing.expect(mktime(&copy) == t);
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

    try testing.expectEqual(@as(i32, 0), futime(fd, 0));
    const st = try file.stat(runtime.io());
    try testing.expectEqual(stamp_ns, st.mtime.nanoseconds);
    try testing.expectEqual(stamp_ns, st.atime.?.nanoseconds);

    // Explicit times still land as guest time_t seconds.
    const tb: Utimbuf = .{ .actime = 100, .modtime = 200 };
    try testing.expectEqual(@as(i32, 0), futime(fd, @intFromPtr(&tb)));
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
    const n = strftime(&Static.buf, Static.buf.len, Static.fmt_buf[0..fmt.len :0], tm);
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
    try testing.expectEqualStrings("23:05:09", strftimeOut("%X", &tm));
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
    try testing.expectEqual(@as(usize, 0), strftime(&buf, buf.len, "%Q", &tm));
    try testing.expectEqual(@as(u8, 'x'), buf[0]);
    try testing.expectEqual(@as(usize, 0), strftime(&buf, 7, "%Y-%m", &tm));
    try testing.expectEqual(@as(u8, 'x'), buf[0]);
    try testing.expectEqual(@as(usize, 0), strftime(null, buf.len, "%Y-%m", &tm));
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
    var out_w: [32]u16 = @splat(0xFFFF);
    const n = wcsftime(&out_w, out_w.len, std.unicode.utf8ToUtf16LeStringLiteral("%Y-%m"), &tm);
    try testing.expectEqual(@as(usize, 7), n);
    try testing.expectEqual(@as(u16, '2'), out_w[0]);
    try testing.expectEqual(@as(u16, '0'), out_w[1]);
    try testing.expectEqual(@as(u16, 0), out_w[7]);

    // Text around the conversions is kept, whatever its characters or length.
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var long: [3000:0]u16 = @splat(0x5E74);
    @memcpy(long[0..2], wide("%y"));
    var long_out: [3001]u16 = undefined;
    try testing.expectEqual(3000, wcsftime(&long_out, long_out.len, &long, &tm));
    try testing.expectEqualSlices(u16, wide("24\u{5E74}"), long_out[0..3]);
    try testing.expectEqual(0, wcsftime(&long_out, 3000, &long, &tm));
}

test "strftime follows msvcrt's C locale and its '#' flag" {
    var tm: Tm = .{};
    fillTmSigned(&tm, 1709593509); // Mon 2024-03-04 23:05:09 UTC
    try testing.expectEqualStrings("03/04/24 23:05:09", strftimeOut("%c", &tm));
    try testing.expectEqualStrings("Monday, March 04, 2024 23:05:09", strftimeOut("%#c", &tm));
    try testing.expectEqualStrings("Monday, March 04, 2024", strftimeOut("%#x", &tm));
    try testing.expectEqualStrings("4 3 64 5 Mon %", strftimeOut("%#d %#m %#j %#M %#a %#%", &tm));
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
    const gtm = gmtime64(&ts);
    try testing.expectEqual(@as(i32, 29), gtm.tm_mday);
    try testing.expectEqual(@as(i32, 124), gtm.tm_year);
}
