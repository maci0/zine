//! SysDateTimePick32 and SysMonthCal32. The FLTK UI draws the fields of the format and
//! changes them.
//! Partially implemented: a calendar shows one month and chooses one day, neither control
//! has colors or a font of its own, a callback field of a format stays empty, and
//! DTN_DATETIMECHANGE, MCN_SELCHANGE and MCN_SELECT are the only notifications.
const std = @import("std");
const user32 = @import("state.zig");
const message = @import("message.zig");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const civil_time = @import("../civil_time.zig");
const kernel32_time = @import("../kernel32/time.zig");

/// SYSTEMTIME.
const Time = extern struct {
    year: u16 = 2000,
    month: u16 = 1,
    day_of_week: u16 = 0,
    day: u16 = 1,
    hour: u16 = 0,
    minute: u16 = 0,
    second: u16 = 0,
    milliseconds: u16 = 0,

    fn before(time: *const Time, other: *const Time) bool {
        const fields = .{ "year", "month", "day", "hour", "minute", "second" };
        inline for (fields) |name| if (@field(time, name) != @field(other, name)) return @field(time, name) < @field(other, name);
        return false;
    }

    /// Takes a SYSTEMTIME of the guest. The weekday is derived: Delphi programs leave it 0.
    /// False for a day the calendar does not have, which changes nothing.
    fn set(time: *Time, from: Time) bool {
        if (from.year < 1601 or from.year > 30827) return false;
        if (from.month < 1 or from.month > 12) return false;
        if (from.day < 1 or from.day > std.time.epoch.getDaysInMonth(from.year, @fromBackingInt(@intCast(from.month)))) return false;
        time.* = from;
        time.day_of_week = dayOfWeek(from.year, from.month, from.day);
        return true;
    }
};

const State = struct {
    hwnd: usize,
    time: Time = .{},
    /// GDT_NONE: the box before the date is not checked.
    none: bool = false,
    /// GDTR_MIN and GDTR_MAX, which of the two ends there are.
    ends: u32 = 0,
    range: [2]Time = .{ .{}, .{} },
    format: [80]u8 = undefined,
    format_len: usize = 0,
};
var states: message.HwndTable(State, 32) = .{};
/// Guards it.
var mutex: runtime.Mutex = .{};

const GDT_VALID = 0;
const GDT_NONE = 1;
const DTS_SHOWNONE = 2;

/// 0 for Sunday.
fn dayOfWeek(year: u16, month: u16, day: u16) u16 {
    // 1970-01-01, day 0, was a Thursday, hence the +4.
    return @intCast(@mod(civil_time.daysFromCivil(year, month, day) + 4, 7));
}

/// A new control has the time of the guest's clock.
fn stateLocked(hwnd: usize) ?*State {
    if (states.find(hwnd)) |known| return known;
    const made = states.findOrAdd(hwnd) orelse return null;
    kernel32_time.GetLocalTime(@intFromPtr(&made.time));
    return made;
}

fn guestTimes(lParam: isize) ?[*]align(1) Time {
    return if (lParam == 0) null else @ptrFromInt(trace.addr(@as(u32, @truncate(@as(usize, @bitCast(lParam))))));
}

/// A DTM_* message.
pub fn handlePicker(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const times = guestTimes(lParam);
    switch (msg) {
        0x1001 => { // DTM_GETSYSTEMTIME
            mutex.lock();
            defer mutex.unlock();
            const st = stateLocked(hwnd) orelse return GDT_NONE;
            if (times) |to| to[0] = st.time;
            return if (st.none) GDT_NONE else GDT_VALID;
        },
        0x1002 => { // DTM_SETSYSTEMTIME
            const with_box = if (user32.snapshotWindowInfo(hwnd)) |info| info.style & DTS_SHOWNONE != 0 else false;
            if (wParam == GDT_NONE and !with_box) return 0;
            {
                mutex.lock();
                defer mutex.unlock();
                const st = stateLocked(hwnd) orelse return 0;
                if (wParam != GDT_NONE) if (times) |from| if (!st.time.set(from[0])) return 0;
                st.none = wParam == GDT_NONE;
            }
            show(hwnd);
            return 1;
        },
        0x1003 => return getRange(hwnd, times), // DTM_GETRANGE
        0x1004 => return setRange(hwnd, wParam, times), // DTM_SETRANGE
        0x1005, 0x1032 => { // DTM_SETFORMATA, DTM_SETFORMATW: none is that of the style
            {
                mutex.lock();
                defer mutex.unlock();
                const st = stateLocked(hwnd) orelse return 0;
                var buf: [512]u8 = undefined;
                const format = if (times == null) "" else user32.guestText(@as(u32, @truncate(@as(usize, @bitCast(lParam)))), msg == 0x1032, &buf);
                if (format.len > st.format.len) return 0;
                @memcpy(st.format[0..format.len], format);
                st.format_len = format.len;
            }
            show(hwnd);
            return 1;
        },
        else => return 0,
    }
}

/// An MCM_* message.
pub fn handleCalendar(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const times = guestTimes(lParam);
    switch (msg) {
        0x1001, 0x100D => { // MCM_GETCURSEL, MCM_GETTODAY
            const to = times orelse return 0;
            if (msg == 0x100D) {
                var now: State = .{ .hwnd = 0 };
                kernel32_time.GetLocalTime(@intFromPtr(&now.time));
                to[0] = now.time;
                return 1;
            }
            mutex.lock();
            defer mutex.unlock();
            to[0] = (stateLocked(hwnd) orelse return 0).time;
            return 1;
        },
        0x1002 => { // MCM_SETCURSEL
            const from = times orelse return 0;
            {
                mutex.lock();
                defer mutex.unlock();
                const st = stateLocked(hwnd) orelse return 0;
                if (!st.time.set(from[0])) return 0;
            }
            show(hwnd);
            return 1;
        },
        0x1003 => return 1, // MCM_GETMAXSELCOUNT
        0x1009 => { // MCM_GETMINREQRECT
            const rect: *align(1) user32.RECT = @ptrCast(times orelse return 0);
            rect.* = .{ .left = 0, .top = 0, .right = 191, .bottom = 155 };
            return 1;
        },
        0x1011 => return getRange(hwnd, times), // MCM_GETRANGE
        0x1012 => return setRange(hwnd, wParam, times), // MCM_SETRANGE
        else => return 0,
    }
}

fn getRange(hwnd: usize, times: ?[*]align(1) Time) isize {
    const to = times orelse return 0;
    mutex.lock();
    defer mutex.unlock();
    const st = stateLocked(hwnd) orelse return 0;
    @memset(std.mem.sliceAsBytes(to[0..2]), 0);
    for (st.range, 0..) |end, i| if (st.ends >> @intCast(i) & 1 != 0) {
        to[i] = end;
    };
    return @intCast(st.ends);
}

fn setRange(hwnd: usize, ends: usize, times: ?[*]align(1) Time) isize {
    mutex.lock();
    defer mutex.unlock();
    const st = stateLocked(hwnd) orelse return 0;
    var range = st.range;
    for (&range, 0..) |*end, i| if (ends >> @intCast(i) & 1 != 0) {
        const from = times orelse return 0;
        if (!end.set(from[i])) return 0;
    };
    st.range = range;
    st.ends = @truncate(ends & 3);
    return 1;
}

/// Shows the date of a picker or a calendar in the frontend.
pub fn show(hwnd: usize) void {
    if (!message.isOfClass(hwnd, "SysDateTimePick32") and !message.isOfClass(hwnd, "SysMonthCal32")) return;
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    mutex.lock();
    defer mutex.unlock();
    const st = stateLocked(hwnd) orelse return;
    var date: [16]u8 = undefined;
    var time: [16]u8 = undefined;
    const day = std.mem.print(&date, "{d:0>4}-{d:0>2}-{d:0>2}", .{ st.time.year, st.time.month, st.time.day }) catch return;
    const clock = std.mem.print(&time, "{d:0>2}:{d:0>2}:{d:0>2}", .{ st.time.hour, st.time.minute, st.time.second }) catch return;
    renderer.showDate(info.id, day, clock, st.none, st.format[0..st.format_len]);
}

/// The user chose a date, in the form of `renderer.showDate`: "" for none. One out of the
/// range does not count.
pub fn chosen(control: *const user32.WindowInfo, text: []const u8) void {
    {
        mutex.lock();
        const kept = keepLocked(control.hwnd, text);
        mutex.unlock();
        if (!kept) return show(control.hwnd);
    }
    renderer.rememberControlText(control.id, text[0..@min(text.len, 10)]);
    user32.postMessageOnce(control.parent, message.WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), message.date_notice);
}

fn keepLocked(hwnd: usize, text: []const u8) bool {
    const st = stateLocked(hwnd) orelse return false;
    st.none = text.len == 0;
    if (st.none) return true;
    var time = st.time;
    if (!time.set(parse(text, st.time) orelse return false)) return false;
    if (st.ends & 1 != 0 and time.before(&st.range[0])) return false;
    if (st.ends & 2 != 0 and st.range[1].before(&time)) return false;
    st.time = time;
    return true;
}

/// "2000-12-31", or with " 23:59:59" behind it. What the text lacks is that of `old`.
fn parse(text: []const u8, old: Time) ?Time {
    var time = old;
    var fields = std.mem.tokenizeAny(u8, text, "- :");
    inline for (.{ "year", "month", "day", "hour", "minute", "second" }, 0..) |name, i| {
        const field = fields.next() orelse return if (i == 3) time else null;
        const most: u16 = switch (i) {
            0 => 9999,
            3 => 23,
            else => 59,
        };
        @field(time, name) = std.fmt.parseInt(u16, field, 10) catch return null;
        if (@field(time, name) > most) return null;
    }
    return time;
}

/// On the guest's thread: tells the parent of a date the user chose.
pub fn tell(parent: usize, hwnd: usize, ctrl_id: i32) void {
    var after: [8]u32 = undefined;
    const none = blk: {
        mutex.lock();
        defer mutex.unlock();
        const st = states.find(hwnd) orelse return;
        const words = std.mem.bytesToValue([4]u32, std.mem.asBytes(&st.time));
        after[0..4].* = words;
        after[4..8].* = words;
        break :blk st.none;
    };
    if (message.isOfClass(hwnd, "SysMonthCal32")) { // NMSELCHANGE: the first and the last day
        _ = message.askNotice(parent, hwnd, ctrl_id, -749, &after); // MCN_SELCHANGE
        _ = message.askNotice(parent, hwnd, ctrl_id, -746, &after); // MCN_SELECT
        return;
    }
    // NMDATETIMECHANGE: a flag and the time
    var change: [5]u32 = undefined;
    change[0] = if (none) GDT_NONE else GDT_VALID;
    change[1..5].* = if (none) @splat(0) else after[0..4].*;
    _ = message.askNotice(parent, hwnd, ctrl_id, -759, &change); // DTN_DATETIMECHANGE
}

pub fn release(hwnd: usize) void {
    mutex.lock();
    defer mutex.unlock();
    states.remove(hwnd);
}

const testing = std.testing;

test "a new control has today's date" {
    // 2024-02-29 12:34:56.789 UTC, a Thursday.
    var clock = runtime.VirtualClock{ .now_ns = 1_709_210_096_789_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    defer release(0xd001);
    defer release(0xd002);

    const first = stateLocked(0xd001).?;
    try testing.expectEqual(Time{ .year = 2024, .month = 2, .day_of_week = 4, .day = 29, .hour = 12, .minute = 34, .second = 56, .milliseconds = 789 }, first.time);
    try testing.expectEqual(first, stateLocked(0xd001).?);
    try testing.expect(stateLocked(0xd002).? != first);
}

test "a stored date keeps the weekday its calendar gives, not the caller's" {
    var time: Time = .{};
    try testing.expect(time.set(.{ .year = 2000, .month = 2, .day = 29 }));
    try testing.expectEqual(29, time.day);
    try testing.expectEqual(2, time.day_of_week);
    try testing.expect(time.set(.{ .year = 2024, .month = 12, .day = 31 }));
    try testing.expectEqual(2, time.day_of_week);
    try testing.expect(time.set(.{ .year = 2025, .month = 1, .day = 1 }));
    try testing.expectEqual(3, time.day_of_week);
}

test "a date the calendar does not have is rejected and leaves the state alone" {
    const old: Time = .{ .year = 1999, .month = 12, .day = 31, .day_of_week = 5 };
    var time = old;
    for ([_][3]u16{ .{ 2001, 2, 29 }, .{ 1900, 2, 29 }, .{ 2024, 13, 1 }, .{ 2024, 4, 31 }, .{ 2024, 1, 0 } }) |ymd| {
        try testing.expect(!time.set(.{ .year = ymd[0], .month = ymd[1], .day = ymd[2] }));
    }
    try testing.expectEqual(old, time);
}

test "a chosen date is kept inside the range only, and may lack the time" {
    const hwnd = 0xd003;
    defer release(hwnd);
    const st = stateLocked(hwnd).?;
    st.time = .{ .hour = 7, .day_of_week = 6 };
    st.range = .{ .{ .year = 1999 }, .{ .year = 2001 } };
    st.ends = 3;
    try testing.expect(keepLocked(hwnd, "2000-02-29"));
    try testing.expectEqual(Time{ .month = 2, .day_of_week = 2, .day = 29, .hour = 7 }, st.time);
    try testing.expect(keepLocked(hwnd, "2000-03-01 23:59:58"));
    try testing.expectEqual(Time{ .month = 3, .day_of_week = 3, .day = 1, .hour = 23, .minute = 59, .second = 58 }, st.time);
    for ([_][]const u8{ "1998-12-31", "2001-01-02", "2000-02-30", "2000-02", "2000-02-29 24:00:00", "2000-02-29 1:2", "x" }) |bad| {
        try testing.expect(!keepLocked(hwnd, bad));
    }
    try testing.expectEqual(3, st.time.month);
    try testing.expect(keepLocked(hwnd, ""));
    try testing.expect(st.none);
}
