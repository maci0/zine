//! The up-down control: two arrows that count, mostly at the edge of the edit control
//! beside them, their buddy.

const std = @import("std");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const user32 = @import("state.zig");
const message = @import("message.zig");
const scroll = @import("scroll.zig");
const window = @import("window.zig");

const UDS_WRAP = 0x01;
const UDS_SETBUDDYINT = 0x02;
const UDS_ALIGNRIGHT = 0x04;
const UDS_ALIGNLEFT = 0x08;
const UDS_AUTOBUDDY = 0x10;
const UDS_HORZ = 0x40;
const UDS_NOTHOUSANDS = 0x80;

/// What the control has beside its position and range.
pub const Buddy = struct { hwnd: usize = 0, hex: bool = false };

fn styleOf(hwnd: usize) u32 {
    return window.styleOf(hwnd);
}

/// Gives a new control with UDS_AUTOBUDDY the one made before it.
pub fn adopt(hwnd: usize) void {
    const GW_HWNDPREV = 3;
    if (styleOf(hwnd) & UDS_AUTOBUDDY == 0) return;
    const before = window.GetWindow(hwnd, GW_HWNDPREV);
    if (before != 0) _ = setBuddy(hwnd, before);
}

/// The arrows take their width from the buddy they align to. Returns the buddy before.
fn setBuddy(hwnd: usize, buddy: usize) usize {
    const st = message.upDownStateOf(hwnd) orelse return 0;
    const old = st.buddy.hwnd;
    st.buddy.hwnd = buddy;
    show(hwnd);
    const style = styleOf(hwnd);
    if (!renderer.placesControls() or style & (UDS_ALIGNRIGHT | UDS_ALIGNLEFT) == 0) return old;
    const rect = (user32.snapshotWindowInfo(buddy) orelse return old).rect orelse return old;
    const width = scroll.thickness;
    const overlap = 2; // of the buddy's edge
    const left, const right = if (style & UDS_ALIGNRIGHT != 0) .{ rect.left, rect.right -| width } else .{ rect.left +| width, rect.right };
    _ = window.stub_MoveWindow(buddy, left, rect.top, right -| left, rect.bottom -| rect.top, 1);
    _ = window.stub_MoveWindow(hwnd, if (style & UDS_ALIGNRIGHT != 0) right -| overlap else rect.left, rect.top, width + overlap, rect.bottom -| rect.top, 1);
    return old;
}

/// Tells the frontend whose arrows these are.
pub fn show(hwnd: usize) void {
    const st = message.upDownStateOf(hwnd) orelse return;
    if (st.buddy.hwnd != 0) renderer.setSpinBuddy(message.controlIdOf(hwnd), message.controlIdOf(st.buddy.hwnd));
}

/// Shows the position in the buddy.
fn write(hwnd: usize) void {
    const st = message.upDownStateOf(hwnd) orelse return;
    const style = styleOf(hwnd);
    if (style & UDS_SETBUDDYINT == 0 or st.buddy.hwnd == 0) return;
    var buf: [16]u8 = undefined;
    const text = format(&buf, st.pos, st.buddy.hex, style & UDS_NOTHOUSANDS == 0);
    var old: [16]u8 = undefined;
    if (std.mem.eql(u8, user32.hwnd_texts.copy(st.buddy.hwnd, &old), text)) return;
    window.showText(st.buddy.hwnd, text);
    message.textChanged(st.buddy.hwnd);
}

fn format(buf: *[16]u8, value: i32, hex: bool, grouped: bool) []const u8 {
    if (hex) return std.mem.print(buf, "0x{X:0>4}", .{@as(u32, @bitCast(value))}) catch buf[0..0];
    var digits: [12]u8 = undefined;
    const plain = std.mem.print(&digits, "{d}", .{@abs(value)}) catch return buf[0..0];
    var len: usize = 0;
    if (value < 0) {
        buf[0] = '-';
        len = 1;
    }
    for (plain, 0..) |digit, i| {
        if (grouped and i > 0 and (plain.len - i) % 3 == 0) {
            buf[len] = ',';
            len += 1;
        }
        buf[len] = digit;
        len += 1;
    }
    return buf[0..len];
}

fn parse(text: []const u8, hex: bool) ?i32 {
    var digits: [16]u8 = undefined;
    var len: usize = 0;
    for (std.mem.trim(u8, text, " ")) |c| {
        if (c == ',') continue;
        if (len == digits.len) return null;
        digits[len] = c;
        len += 1;
    }
    const number = digits[0..len];
    if (!hex) return std.fmt.parseInt(i32, number, 10) catch null;
    const bare = if (std.ascii.startsWithIgnoreCase(number, "0x")) number[2..] else number;
    return @bitCast(std.fmt.parseInt(u32, bare, 16) catch return null);
}

/// The position, which a number typed in the buddy replaces.
fn read(hwnd: usize) i32 {
    const st = message.upDownStateOf(hwnd) orelse return 0;
    if (styleOf(hwnd) & UDS_SETBUDDYINT == 0 or st.buddy.hwnd == 0) return st.pos;
    var buf: [32]u8 = undefined;
    const typed = parse(user32.hwnd_texts.copy(st.buddy.hwnd, &buf), st.buddy.hex) orelse return st.pos;
    if (typed >= @min(st.min, st.max) and typed <= @max(st.min, st.max)) st.pos = typed;
    return st.pos;
}

/// Returns the position before.
fn setPos(hwnd: usize, pos: i32) i32 {
    const st = message.upDownStateOf(hwnd) orelse return 0;
    const old = read(hwnd);
    // A maximum below the minimum is a valid range that counts the other way.
    st.pos = std.math.clamp(pos, @min(st.min, st.max), @max(st.min, st.max));
    renderer.updateControlValue(message.controlIdOf(hwnd), st.pos);
    write(hwnd);
    return old;
}

/// Counts one step, unless the parent forbids it. Guest thread only.
pub fn step(hwnd: usize, up: bool) void {
    const UDN_DELTAPOS = -722;
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const st = message.upDownStateOf(hwnd) orelse return;
    const low, const high = .{ @min(st.min, st.max), @max(st.min, st.max) };
    if (low == high) return;
    // NMUPDOWN: the position and the step, which the parent may change.
    var after = [2]u32{ @bitCast(read(hwnd)), @bitCast(@as(i32, if (up == (st.max > st.min)) 1 else -1)) };
    if (message.askNotice(info.parent, hwnd, info.ctrl_id, UDN_DELTAPOS, &after)) return;
    var next = @as(i32, @bitCast(after[0])) +| @as(i32, @bitCast(after[1]));
    if (info.style & UDS_WRAP != 0 and (next < low or next > high)) next = if (next < low) high else low;
    _ = setPos(hwnd, next);
    report(&info, 4); // SB_THUMBPOSITION
}

/// Tells the parent with WM_VSCROLL, or with WM_HSCROLL for UDS_HORZ.
pub fn report(info: *const user32.WindowInfo, code: u32) void {
    const st = message.upDownStateOf(info.hwnd) orelse return;
    scroll.post(info.parent, info.style & UDS_HORZ == 0, code, st.pos, info.hwnd);
}

/// The UDM_* messages.
pub fn controlMessage(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const st = message.upDownStateOf(hwnd) orelse return 0;
    const w: i32 = @bitCast(@as(u32, @truncate(wParam)));
    const l: i32 = @truncate(lParam);
    const low: i16 = @truncate(l);
    const high: i16 = @truncate(l >> 16);
    switch (msg) {
        0x0465 => message.setRange(hwnd, st, high, low), // UDM_SETRANGE: MAKELONG(max, min), signed
        0x0466 => return pack(st.max, st.min), // UDM_GETRANGE
        // The 16-bit forms return the position in the low word; a high word is an error.
        0x0467 => return setPos(hwnd, low) & 0xFFFF, // UDM_SETPOS
        0x0468 => return read(hwnd) & 0xFFFF, // UDM_GETPOS
        0x0469 => return @bitCast(setBuddy(hwnd, wParam)), // UDM_SETBUDDY
        0x046A => return @bitCast(st.buddy.hwnd), // UDM_GETBUDDY
        0x046D => { // UDM_SETBASE
            if (w != 10 and w != 16) return 0;
            const old: isize = if (st.buddy.hex) 16 else 10;
            _ = read(hwnd);
            st.buddy.hex = w == 16;
            write(hwnd);
            return old;
        },
        0x046E => return if (st.buddy.hex) 16 else 10, // UDM_GETBASE
        0x046F => message.setRange(hwnd, st, w, l), // UDM_SETRANGE32
        0x0470 => { // UDM_GETRANGE32
            if (wParam != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(wParam))).* = st.min;
            if (lParam != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = st.max;
        },
        0x0471 => return setPos(hwnd, l), // UDM_SETPOS32
        0x0472 => { // UDM_GETPOS32: lParam = BOOL* set on error
            if (lParam != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = 0;
            return read(hwnd);
        },
        else => {},
    }
    return 0;
}

fn pack(low: i32, high: i32) isize {
    return high << 16 | (low & 0xFFFF);
}

/// Fully implemented
pub fn CreateUpDownControl(dwStyle: u32, x: i32, y: i32, cx: i32, cy: i32, hParent: usize, nID: i32, hInst: usize, hBuddy: usize, nUpper: i32, nLower: i32, nPos: i32) callconv(w32cc.WINAPI) usize {
    const hwnd = window.createControl("msctls_updown32", dwStyle, x, y, cx, cy, hParent, @as(u32, @bitCast(nID)), hInst);
    if (hwnd == 0) return 0;
    const st = message.upDownStateOf(hwnd) orelse return hwnd;
    if (hBuddy != 0) _ = setBuddy(hwnd, hBuddy);
    message.setRange(hwnd, st, nLower, nUpper);
    _ = setPos(hwnd, nPos);
    return hwnd;
}

test "an up-down control writes and reads its buddy" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-1,234,567", format(&buf, -1234567, false, true));
    try std.testing.expectEqualStrings("-2147483648", format(&buf, std.math.minInt(i32), false, false));
    try std.testing.expectEqualStrings("-2,147,483,648", format(&buf, std.math.minInt(i32), false, true));
    try std.testing.expectEqualStrings("999", format(&buf, 999, false, true));
    try std.testing.expectEqualStrings("0x00FF", format(&buf, 255, true, true));
    try std.testing.expectEqual(@as(?i32, 1234), parse(" 1,234 ", false));
    try std.testing.expectEqual(@as(?i32, 255), parse("0xff", true));
    try std.testing.expectEqual(@as(?i32, null), parse("12a", false));

    const edit, const spin = .{ 0x5C50, 0x5C51 };
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    defer message.releaseControlState(spin);
    defer user32.hwnd_texts.remove(edit);
    user32.window_info_table[0] = .{ .hwnd = edit, .parent = 0x5C52, .style = @bitCast(w32.WS_CHILD) };
    user32.window_info_table[1] = .{ .hwnd = spin, .parent = 0x5C52, .style = @bitCast(w32.WS_CHILD | UDS_SETBUDDYINT | UDS_AUTOBUDDY | UDS_WRAP) };
    user32.window_info_count = 2;
    adopt(spin);
    try std.testing.expectEqual(@as(isize, edit), controlMessage(spin, 0x046A, 0, 0));
    _ = controlMessage(spin, 0x0465, 0, 10 << 16 | 20); // 10 to 20
    try std.testing.expectEqual(@as(isize, 0), controlMessage(spin, 0x0467, 0, 30));
    try std.testing.expectEqualStrings("20", user32.hwnd_texts.copy(edit, &buf));
    step(spin, true); // starts over
    try std.testing.expectEqualStrings("10", user32.hwnd_texts.copy(edit, &buf));
    user32.hwnd_texts.set(edit, "17");
    step(spin, true);
    try std.testing.expectEqual(@as(isize, 18), controlMessage(spin, 0x0468, 0, 0));
}
