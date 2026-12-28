//! Scroll bars: those in the frame of a window and the control. The frontend shows
//! both as controls, where `renderer.placesControls()`.

const std = @import("std");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const kernel32_error = @import("../kernel32/error.zig");
const user32 = @import("state.zig");
const message = @import("message.zig");
const window = @import("window.zig");

/// SM_CXVSCROLL and SM_CYHSCROLL.
pub const thickness = 16;

const SB_HORZ = 0;
const SB_VERT = 1;
const SB_CTL = 2;
const SB_BOTH = 3;

pub const SCROLLINFO = extern struct { cbSize: u32, fMask: u32, nMin: i32 = 0, nMax: i32 = 0, nPage: u32 = 0, nPos: i32 = 0, nTrackPos: i32 = 0 };
const SIF_RANGE = 0x01;
const SIF_PAGE = 0x02;
const SIF_POS = 0x04;
const SIF_DISABLENOSCROLL = 0x08;
const SIF_TRACKPOS = 0x10;

const Bar = struct {
    /// 0 in a free slot.
    hwnd: usize = 0,
    kind: i32 = SB_CTL,
    min: i32 = 0,
    max: i32 = 100,
    page: i32 = 0,
    pos: i32 = 0,
    /// Where the user holds the thumb.
    track: ?i32 = null,
    disabled: bool = false,
    /// Whether the frontend has a control for this bar of a window's frame.
    shown: bool = false,

    /// The greatest position: the last page starts there.
    fn last(self: *const Bar) i32 {
        return @max(self.max -| @max(self.page - 1, 0), self.min);
    }
};
var bars: [user32.MAX_WINDOWS]Bar = @splat(.{});
var bars_mutex: runtime.Mutex = .{};

/// Caller must hold `bars_mutex`.
fn findLocked(hwnd: usize, kind: i32) ?*Bar {
    for (&bars) |*bar| if (bar.hwnd == hwnd and bar.kind == kind) return bar;
    return null;
}

/// The same, with the range a new bar has. Null when all slots are taken.
fn findOrAddLocked(hwnd: usize, kind: i32) ?*Bar {
    if (findLocked(hwnd, kind)) |bar| return bar;
    const bar = findLocked(0, SB_CTL) orelse return null;
    bar.* = .{ .hwnd = hwnd, .kind = kind };
    return bar;
}

fn copyOf(hwnd: usize, kind: i32) ?Bar {
    if (hwnd == 0) return null;
    bars_mutex.lock();
    defer bars_mutex.unlock();
    return if (findLocked(hwnd, kind)) |bar| bar.* else null;
}

fn styleBits(which: i32) u32 {
    return switch (which) {
        SB_HORZ => user32.WS_HSCROLL,
        SB_VERT => user32.WS_VSCROLL,
        SB_BOTH => user32.WS_HSCROLL | user32.WS_VSCROLL,
        else => 0,
    };
}

/// Ids of the bars in frames, apart from those of the guest's controls.
const frame_bar_ids = 0x4000_0000;

fn frontendId(hwnd: usize, kind: i32) i32 {
    if (kind == SB_CTL) return message.controlIdOf(hwnd);
    return @intCast(frame_bar_ids | ((hwnd << 1 | @as(usize, @intCast(kind))) & (frame_bar_ids - 1)));
}

fn show(bar: *const Bar) void {
    if (bar.kind == SB_CTL or bar.shown) renderer.setScroll(frontendId(bar.hwnd, bar.kind), bar.min, bar.max, bar.page, bar.pos, bar.disabled);
}

/// The state of a scroll bar control in a frontend that builds it anew.
pub fn showControl(hwnd: usize) void {
    if (copyOf(hwnd, SB_CTL)) |bar| show(&bar);
}

/// Stores what `info.fMask` names. A window's bar without anything to scroll goes, or
/// is disabled with SIF_DISABLENOSCROLL. Returns the position before.
fn change(hwnd: usize, kind: i32, info: *align(1) const SCROLLINFO) i32 {
    var visible: ?bool = null;
    var old: Bar = .{};
    const new = blk: {
        bars_mutex.lock();
        defer bars_mutex.unlock();
        const bar = findOrAddLocked(hwnd, kind) orelse return 0;
        old = bar.*;
        if (info.fMask & SIF_RANGE != 0) bar.min, bar.max = if (info.nMax < info.nMin) .{ 0, 0 } else .{ info.nMin, info.nMax };
        if (info.fMask & SIF_PAGE != 0) bar.page = std.math.lossyCast(i32, info.nPage);
        if (info.fMask & SIF_POS != 0) bar.pos = info.nPos;
        bar.page = std.math.clamp(bar.page, 0, bar.max -| bar.min +| 1);
        bar.pos = std.math.clamp(bar.pos, bar.min, bar.last());
        if (info.fMask & (SIF_RANGE | SIF_PAGE | SIF_DISABLENOSCROLL) != 0) {
            if (bar.min == bar.last()) {
                if (info.fMask & SIF_DISABLENOSCROLL != 0) bar.disabled = true else visible = false;
            } else if (info.fMask != SIF_PAGE) {
                bar.disabled = false;
                visible = true;
            }
        }
        break :blk bar.*;
    };
    if (!std.meta.eql(old, new)) show(&new);
    if (visible) |on| if (kind != SB_CTL) window.setScrollStyle(hwnd, styleBits(kind), on);
    return old.pos;
}

/// Fully implemented
pub fn SetScrollInfo(hwnd: usize, nBar: i32, lpsi: ?*align(1) const SCROLLINFO, redraw: i32) callconv(w32cc.WINAPI) i32 {
    _ = redraw;
    const info = lpsi orelse return 0;
    if (trace.enable_tracing) trace.print("USER32: SetScrollInfo(hwnd={x}, bar={d}, mask={x}, {d}..{d}, page={d}, pos={d})\n", .{ hwnd, nBar, info.fMask, info.nMin, info.nMax, info.nPage, info.nPos });
    if (hwnd == 0 or nBar < SB_HORZ or nBar > SB_CTL) return 0;
    _ = change(hwnd, nBar, info);
    return GetScrollPos(hwnd, nBar);
}

/// Fully implemented
pub fn GetScrollInfo(hwnd: usize, nBar: i32, lpsi: ?*align(1) SCROLLINFO) callconv(w32cc.WINAPI) i32 {
    const info = lpsi orelse return 0;
    const bar = copyOf(hwnd, nBar) orelse blk: {
        if (nBar != SB_CTL and window.styleOf(hwnd) & styleBits(nBar) == 0) {
            kernel32_error.SetLastError(1447); // ERROR_NO_SCROLLBARS
            return 0;
        }
        break :blk Bar{};
    };
    if (info.fMask & SIF_RANGE != 0) info.nMin, info.nMax = .{ bar.min, bar.max };
    if (info.fMask & SIF_PAGE != 0) info.nPage = @intCast(bar.page);
    if (info.fMask & SIF_POS != 0) info.nPos = bar.pos;
    // The field came later than the structure.
    if (info.fMask & SIF_TRACKPOS != 0 and info.cbSize >= @sizeOf(SCROLLINFO)) info.nTrackPos = bar.track orelse bar.pos;
    return 1;
}

/// Fully implemented
pub fn SetScrollPos(hwnd: usize, nBar: i32, nPos: i32, bRedraw: i32) callconv(w32cc.WINAPI) i32 {
    _ = bRedraw;
    if (hwnd == 0 or nBar < SB_HORZ or nBar > SB_CTL) return 0;
    return change(hwnd, nBar, &.{ .cbSize = @sizeOf(SCROLLINFO), .fMask = SIF_POS, .nPos = nPos });
}

/// Fully implemented
pub fn GetScrollPos(hwnd: usize, nBar: i32) callconv(w32cc.WINAPI) i32 {
    return if (copyOf(hwnd, nBar)) |bar| bar.pos else 0;
}

/// Fully implemented
pub fn SetScrollRange(hwnd: usize, nBar: i32, nMin: i32, nMax: i32, bRedraw: i32) callconv(w32cc.WINAPI) i32 {
    _ = bRedraw;
    if (hwnd == 0 or nBar < SB_HORZ or nBar > SB_CTL) return 0;
    _ = change(hwnd, nBar, &.{ .cbSize = @sizeOf(SCROLLINFO), .fMask = SIF_RANGE, .nMin = nMin, .nMax = nMax });
    return 1;
}

/// Fully implemented
pub fn GetScrollRange(hwnd: usize, nBar: i32, lpMinPos: ?*align(1) i32, lpMaxPos: ?*align(1) i32) callconv(w32cc.WINAPI) i32 {
    const bar = copyOf(hwnd, nBar) orelse Bar{};
    if (lpMinPos) |min| min.* = bar.min;
    if (lpMaxPos) |max| max.* = bar.max;
    return 1;
}

/// Fully implemented
pub fn ShowScrollBar(hwnd: usize, wBar: i32, bShow: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: ShowScrollBar(hwnd={x}, bar={d}, show={d})\n", .{ hwnd, wBar, bShow });
    if (wBar == SB_CTL) {
        _ = window.stub_ShowWindow(hwnd, if (bShow != 0) 5 else 0); // SW_SHOW, SW_HIDE
        return 1;
    }
    window.setScrollStyle(hwnd, styleBits(wBar), bShow != 0);
    return 1;
}

/// Partially implemented: a bar with one arrow disabled is as good as enabled.
pub fn EnableScrollBar(hwnd: usize, wSBflags: u32, wArrows: u32) callconv(w32cc.WINAPI) i32 {
    const ESB_DISABLE_BOTH = 3;
    if (hwnd == 0) return 0;
    var changed = false;
    for ([_]i32{ SB_HORZ, SB_VERT, SB_CTL }) |kind| {
        if (kind != wSBflags and (wSBflags != SB_BOTH or kind == SB_CTL)) continue;
        const bar = blk: {
            bars_mutex.lock();
            defer bars_mutex.unlock();
            const bar = findOrAddLocked(hwnd, kind) orelse continue;
            if (bar.disabled == (wArrows == ESB_DISABLE_BOTH)) continue;
            bar.disabled = !bar.disabled;
            break :blk bar.*;
        };
        show(&bar);
        changed = true;
    }
    return @intFromBool(changed);
}

/// Moves the windows inside this one and has it painted again: every paint covers the
/// whole client area.
pub fn ScrollWindow(hwnd: usize, XAmount: i32, YAmount: i32, lpRect: usize, lpClipRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpClipRect;
    if (lpRect == 0) window.moveChildren(hwnd, XAmount, YAmount);
    return window.stub_InvalidateRect(hwnd, 0, 0);
}

/// See `ScrollWindow`.
pub fn ScrollWindowEx(hwnd: usize, dx: i32, dy: i32, prcScroll: usize, prcClip: usize, hrgnUpdate: usize, prcUpdate: ?*align(1) user32.RECT, flags: u32) callconv(w32cc.WINAPI) i32 {
    _ = prcScroll;
    _ = prcClip;
    _ = hrgnUpdate;
    const SW_SCROLLCHILDREN = 1;
    const SIMPLEREGION = 2;
    if (flags & SW_SCROLLCHILDREN != 0) window.moveChildren(hwnd, dx, dy);
    if (prcUpdate) |rect| _ = window.stub_GetClientRect(hwnd, rect);
    _ = window.stub_InvalidateRect(hwnd, 0, 0);
    return SIMPLEREGION;
}

/// The SBM_* messages of the control.
pub fn controlMessage(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const w: i32 = @bitCast(@as(u32, @truncate(wParam)));
    const l: i32 = @truncate(lParam);
    const at: usize = @bitCast(lParam);
    switch (msg) {
        0x00E0 => return SetScrollPos(hwnd, SB_CTL, w, l), // SBM_SETPOS
        0x00E1 => return GetScrollPos(hwnd, SB_CTL), // SBM_GETPOS
        0x00E2, 0x00E6 => { // SBM_SETRANGE, SBM_SETRANGEREDRAW
            const old = GetScrollPos(hwnd, SB_CTL);
            _ = SetScrollRange(hwnd, SB_CTL, w, l, 1);
            return if (GetScrollPos(hwnd, SB_CTL) == old) 0 else old;
        },
        0x00E3 => return GetScrollRange(hwnd, SB_CTL, guestPtr(i32, wParam), guestPtr(i32, at)), // SBM_GETRANGE
        0x00E4 => return EnableScrollBar(hwnd, SB_CTL, @truncate(wParam)), // SBM_ENABLE_ARROWS
        0x00E9 => return SetScrollInfo(hwnd, SB_CTL, guestPtr(SCROLLINFO, at), w), // SBM_SETSCROLLINFO
        0x00EA => return GetScrollInfo(hwnd, SB_CTL, guestPtr(SCROLLINFO, at)), // SBM_GETSCROLLINFO
        else => return 0,
    }
}

fn guestPtr(comptime T: type, address: usize) ?*align(1) T {
    return if (address == 0) null else @ptrFromInt(trace.addr(address));
}

/// Shows the bars of a window's frame where the window now is. `place` is the area the
/// frame leaves for them and the client area.
pub fn place(hwnd: usize, area: user32.RECT, visible: bool, in_dialog: bool) void {
    const style = window.styleOf(hwnd);
    for ([_]i32{ SB_HORZ, SB_VERT }) |kind| {
        const on = style & styleBits(kind) != 0;
        var added = false;
        const bar = blk: {
            bars_mutex.lock();
            defer bars_mutex.unlock();
            const bar = (if (on) findOrAddLocked(hwnd, kind) else findLocked(hwnd, kind)) orelse continue;
            if (!on and !bar.shown) continue;
            added = !bar.shown;
            bar.shown = true;
            break :blk bar.*;
        };
        const id = frontendId(hwnd, kind);
        // The corner between two bars belongs to neither.
        const corner: i32 = if (style & styleBits(SB_BOTH) == styleBits(SB_BOTH)) thickness else 0;
        const upright = kind == SB_VERT;
        const x = if (upright) area.right -| thickness else area.left;
        const y = if (upright) area.top else area.bottom -| thickness;
        const w = if (upright) thickness else area.right -| area.left -| corner;
        const h = if (upright) area.bottom -| area.top -| corner else thickness;
        const showing = on and visible;
        if (trace.enable_tracing) trace.print("USER32: scroll bar {d} of {x} at {d},{d} {d}x{d}, visible={}\n", .{ kind, hwnd, x, y, w, h, showing });
        if (added) {
            renderer.addControl(in_dialog, "ScrollBar", @intCast(id), x, y, w, h, @intFromBool(upright), 0, "");
            show(&bar);
        }
        renderer.placeControl(id, x, y, w, h, showing);
    }
}

/// The ids of the bars in the frame of a window, null for one it does not have.
pub fn frameBars(hwnd: usize) [2]?u32 {
    bars_mutex.lock();
    defer bars_mutex.unlock();
    var ids: [2]?u32 = @splat(null);
    for (&ids, [_]i32{ SB_HORZ, SB_VERT }) |*id, kind| if (findLocked(hwnd, kind)) |bar| if (bar.shown) {
        id.* = @bitCast(frontendId(hwnd, kind));
    };
    return ids;
}

/// Lets go of the bars of a destroyed window.
pub fn forget(hwnd: usize) void {
    if (hwnd == 0) return;
    for ([_]i32{ SB_HORZ, SB_VERT, SB_CTL }) |kind| {
        const shown = blk: {
            bars_mutex.lock();
            defer bars_mutex.unlock();
            const bar = findLocked(hwnd, kind) orelse continue;
            defer bar.* = .{};
            break :blk bar.shown;
        };
        if (shown) renderer.removeControl(frontendId(hwnd, kind));
    }
}

const SB_THUMBPOSITION = 4;
pub const SB_THUMBTRACK = 5;
const SB_ENDSCROLL = 8;

/// The user moved a scroll bar or a trackbar. `code` is an SB_* value, the same as the
/// TB_* ones, `pos` where the thumb is.
pub fn moved(id: u32, code: u32, pos: i32) void {
    if (id & frame_bar_ids == 0) return message.controlScrolled(id, code, pos);
    follow((id - frame_bar_ids) >> 1, @intCast(id & 1), code, pos);
    post((id - frame_bar_ids) >> 1, id & 1 != 0, code, pos, 0);
}

/// Remembers where the user holds the thumb.
pub fn follow(hwnd: usize, kind: i32, code: u32, pos: i32) void {
    bars_mutex.lock();
    defer bars_mutex.unlock();
    const bar = findOrAddLocked(hwnd, kind) orelse return;
    bar.track = if (code == SB_THUMBTRACK or code == SB_THUMBPOSITION) pos else null;
}

/// WM_HSCROLL or WM_VSCROLL.
pub fn post(hwnd: usize, upright: bool, code: u32, pos: i32, control: usize) void {
    const at: u32 = if (code == SB_THUMBTRACK or code == SB_THUMBPOSITION) @as(u32, @bitCast(pos)) << 16 else 0;
    user32.postScroll(hwnd, if (upright) w32.WM_VSCROLL else w32.WM_HSCROLL, at | code, @bitCast(control));
}

test "a scroll bar keeps its position inside its range" {
    const hwnd = 0x5C40;
    defer forget(hwnd);
    var info: SCROLLINFO = .{ .cbSize = @sizeOf(SCROLLINFO), .fMask = SIF_RANGE | SIF_PAGE | SIF_POS, .nMin = 0, .nMax = 99, .nPage = 10, .nPos = 95 };
    // The last page starts at 90.
    try std.testing.expectEqual(@as(i32, 90), SetScrollInfo(hwnd, SB_CTL, &info, 1));
    info = .{ .cbSize = @sizeOf(SCROLLINFO), .fMask = 0x17 };
    try std.testing.expectEqual(@as(i32, 1), GetScrollInfo(hwnd, SB_CTL, &info));
    try std.testing.expectEqual([5]i32{ 0, 99, 10, 90, 90 }, [5]i32{ info.nMin, info.nMax, @intCast(info.nPage), info.nPos, info.nTrackPos });
    try std.testing.expectEqual(@as(i32, 90), SetScrollPos(hwnd, SB_CTL, -5, 1));
    try std.testing.expectEqual(@as(i32, 0), GetScrollPos(hwnd, SB_CTL));
    follow(hwnd, SB_CTL, SB_THUMBTRACK, 40);
    info = .{ .cbSize = 24, .fMask = SIF_TRACKPOS };
    _ = GetScrollInfo(hwnd, SB_CTL, &info);
    try std.testing.expectEqual(@as(i32, 0), info.nTrackPos); // no room for it
    info.cbSize = @sizeOf(SCROLLINFO);
    _ = GetScrollInfo(hwnd, SB_CTL, &info);
    try std.testing.expectEqual(@as(i32, 40), info.nTrackPos);
    // An inverted range is an empty one.
    _ = SetScrollRange(hwnd, SB_CTL, 9, 3, 1);
    var range: [2]i32 = undefined;
    _ = GetScrollRange(hwnd, SB_CTL, &range[0], &range[1]);
    try std.testing.expectEqual([2]i32{ 0, 0 }, range);
}

test "a window's scroll bar comes and goes with something to scroll" {
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    const hwnd = 0x5C41;
    defer forget(hwnd);
    user32.window_info_table[0] = .{ .hwnd = hwnd, .parent = 0x5C42, .style = @bitCast(w32.WS_CHILD), .rect = .{ .left = 0, .top = 0, .right = 100, .bottom = 80 } };
    user32.window_info_count = 1;
    var info: SCROLLINFO = .{ .cbSize = @sizeOf(SCROLLINFO), .fMask = SIF_RANGE | SIF_PAGE, .nMax = 50, .nPage = 10 };
    try std.testing.expectEqual(@as(i32, 0), GetScrollInfo(hwnd, SB_VERT, &info));
    _ = SetScrollInfo(hwnd, SB_VERT, &info, 1);
    try std.testing.expect(window.styleOf(hwnd) & user32.WS_VSCROLL != 0);
    info.nPage = 51;
    _ = SetScrollInfo(hwnd, SB_VERT, &info, 1);
    try std.testing.expect(window.styleOf(hwnd) & user32.WS_VSCROLL == 0);
    info.fMask |= SIF_DISABLENOSCROLL;
    _ = ShowScrollBar(hwnd, SB_BOTH, 1);
    _ = SetScrollInfo(hwnd, SB_VERT, &info, 1);
    try std.testing.expectEqual(user32.WS_VSCROLL | user32.WS_HSCROLL, window.styleOf(hwnd) & (user32.WS_VSCROLL | user32.WS_HSCROLL));
    try std.testing.expect(copyOf(hwnd, SB_VERT).?.disabled);
}
