//! The tips of tooltips_class32 and of toolbars. The FLTK UI says over what the pointer
//! rests, and shows the answer.
//! Partially implemented: tips without a title, a balloon, tracking or their own colors.
const std = @import("std");
const user32 = @import("state.zig");
const window = @import("window.zig");
const message = @import("message.zig");
const resource = @import("resource.zig");
const trace = @import("../../trace.zig");
const x86_memory = @import("../../x86/memory.zig");
const runtime = @import("../../runtime.zig");
const shared = @import("../shared.zig");
const renderer = @import("../../gui/renderer.zig");

/// The longest tip shown, in bytes of UTF-8.
pub const max_text = 512;

const TTF_IDISHWND = 0x01;
const LPSTR_TEXTCALLBACK = 0xFFFF_FFFF;

/// A TOOLINFO.
const Tool = struct {
    tip: usize,
    owner: usize,
    id: usize,
    flags: u32,
    rect: user32.RECT,
    active: bool = true,
    /// Whether the owner gives the text each time.
    asks: bool = false,
    text: [max_text]u8 = undefined,
    len: usize = 0,

    fn isSame(tool: *const Tool, other: *const Tool) bool {
        return tool.tip == other.tip and tool.owner == other.owner and tool.id == other.id;
    }
};

const max_tools = 128;
var tools: [max_tools]Tool = undefined;
var tool_count: usize = 0;
/// Guards both.
var mutex: runtime.Mutex = .{};

/// The guest's TOOLINFO up to the fields that every version has.
const ToolInfo = extern struct {
    cbSize: u32,
    uFlags: u32,
    hwnd: u32,
    uId: u32,
    rect: user32.RECT,
    hinst: u32,
    lpszText: u32,
};

/// What a tooltip control does with a TTM_* message.
pub fn handle(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const info: ?*align(1) const ToolInfo = if (lParam == 0) null else @ptrFromInt(trace.addr(@as(u32, @truncate(@as(usize, @bitCast(lParam))))));
    const wide = msg >= 0x0430;
    switch (msg) {
        0x0401 => { // TTM_ACTIVATE
            mutex.lock();
            defer mutex.unlock();
            for (tools[0..tool_count]) |*tool| if (tool.tip == hwnd) {
                tool.active = wParam != 0;
            };
        },
        0x0404, 0x0409, 0x0432, 0x0436 => return @intFromBool(put(readTool(hwnd, info orelse return 0, wide))), // TTM_ADDTOOL, SETTOOLINFO
        0x040C, 0x0439 => { // TTM_UPDATETIPTEXT
            const new = readTool(hwnd, info orelse return 0, wide);
            mutex.lock();
            defer mutex.unlock();
            const tool = findLocked(&new) orelse return 0;
            tool.asks, tool.text, tool.len = .{ new.asks, new.text, new.len };
        },
        0x0406, 0x0434 => { // TTM_NEWTOOLRECT
            const new = readTool(hwnd, info orelse return 0, wide);
            mutex.lock();
            defer mutex.unlock();
            if (findLocked(&new)) |tool| tool.rect = new.rect;
        },
        0x0405, 0x0433 => { // TTM_DELTOOL
            const gone = readTool(hwnd, info orelse return 0, wide);
            mutex.lock();
            defer mutex.unlock();
            const tool = findLocked(&gone) orelse return 0;
            tool_count -= 1;
            tool.* = tools[tool_count];
        },
        0x040D => { // TTM_GETTOOLCOUNT
            mutex.lock();
            defer mutex.unlock();
            var count: isize = 0;
            for (tools[0..tool_count]) |*tool| count += @intFromBool(tool.tip == hwnd);
            return count;
        },
        0x0418, 0x0419 => return -1, // TTM_SETMAXTIPWIDTH, GETMAXTIPWIDTH: no width was set
        else => {},
    }
    return 0;
}

fn findLocked(wanted: *const Tool) ?*Tool {
    for (tools[0..tool_count]) |*tool| if (tool.isSame(wanted)) return tool;
    return null;
}

fn put(tool: Tool) bool {
    mutex.lock();
    defer mutex.unlock();
    const slot = findLocked(&tool) orelse blk: {
        if (tool_count == max_tools) return false;
        tool_count += 1;
        break :blk &tools[tool_count - 1];
    };
    slot.* = tool;
    return true;
}

fn readTool(tip: usize, info: *align(1) const ToolInfo, wide: bool) Tool {
    var tool: Tool = .{ .tip = tip, .owner = info.hwnd, .id = info.uId, .flags = info.uFlags, .rect = info.rect, .asks = info.lpszText == LPSTR_TEXTCALLBACK };
    // Older structs end before a text that is not there.
    if (!tool.asks and info.cbSize >= @sizeOf(ToolInfo)) tool.len = readText(info.hinst, info.lpszText, wide, &tool.text).len;
    return tool;
}

/// The text of a TOOLINFO or an NMTTDISPINFO: a string, or one of the resources of `instance`.
fn readText(instance: usize, text: u32, wide: bool, buf: *[max_text]u8) []const u8 {
    if (text == 0) return "";
    if (text > 0xFFFF) return user32.guestText(text, wide, buf);
    const memory = shared.raw_alloc(2 * max_text) orelse return "";
    defer shared.raw_free(memory);
    const guest = x86_memory.hostToGuest(@intFromPtr(memory));
    const len = resource.LoadStringW(instance, text, guest, max_text);
    return if (len > 0) user32.guestText(guest, true, buf) else "";
}

/// Forgets a tooltip control, or the tools of a window.
pub fn release(hwnd: usize) void {
    mutex.lock();
    defer mutex.unlock();
    var i: usize = 0;
    while (i < tool_count) {
        const tool = &tools[i];
        if (tool.tip != hwnd and tool.owner != hwnd and (tool.flags & TTF_IDISHWND == 0 or tool.id != hwnd)) {
            i += 1;
            continue;
        }
        tool_count -= 1;
        tool.* = tools[tool_count];
    }
}

/// Where the pointer rests, as x and y in 16 bits each.
var rest_point: std.atomic.Value(u32) = .init(0);

/// See `renderer.on_pointer_rest`.
pub fn pointerRests(ctrl_id: u32, x: i32, y: i32) void {
    rest_point.store(@as(u32, @as(u16, @truncate(@as(u32, @bitCast(y))))) << 16 | @as(u16, @truncate(@as(u32, @bitCast(x)))), .release);
    user32.postMessageOnce(window.frontWindow(), message.WM_NOTIFY, ctrl_id, message.tip_notice);
}

/// On the guest's thread: shows the tip for what is under the pointer, if it has one.
pub fn show(ctrl_id: u32) void {
    const point = rest_point.load(.acquire);
    const x: i32, const y: i32 = .{ @as(i16, @bitCast(@as(u16, @truncate(point)))), @as(i16, @bitCast(@as(u16, @truncate(point >> 16)))) };
    const front = window.frontWindow();
    const under = if (ctrl_id != 0) (message.frontendControl(ctrl_id, null) orelse return).hwnd else window.hitTestMouse(front, x, y).hwnd;
    const origin = window.clientArea(front);
    const area = window.clientArea(under);
    var buf: [max_text]u8 = undefined;
    const inside = [2]i32{ origin.left +% x -% area.left, origin.top +% y -% area.top };
    const found = @import("toolbar.zig").tipAt(under, inside, &buf) orelse toolAt(under, inside, &buf) orelse return;
    if (found.text.len == 0) return;
    const left, const top = .{ area.left -% origin.left, area.top -% origin.top };
    renderer.showTip(.{ found.rect.left +% left, found.rect.top +% top, found.rect.right -| found.rect.left, found.rect.bottom -| found.rect.top }, found.text);
}

pub const Found = struct { text: []const u8, rect: user32.RECT };

/// The tip of a point in the client area of `hwnd`, and the part of it that the tip is for.
fn toolAt(hwnd: usize, point: [2]i32, buf: *[max_text]u8) ?Found {
    const x, const y = point;
    const tool = blk: {
        mutex.lock();
        defer mutex.unlock();
        for (tools[0..tool_count]) |*tool| {
            if (!tool.active) continue;
            if (tool.flags & TTF_IDISHWND != 0) {
                if (tool.id == hwnd) break :blk tool.*;
            } else if (tool.owner == hwnd and x >= tool.rect.left and x < tool.rect.right and y >= tool.rect.top and y < tool.rect.bottom) break :blk tool.*;
        }
        return null;
    };
    const area = window.clientArea(hwnd);
    const rect: user32.RECT = if (tool.flags & TTF_IDISHWND != 0) .{ .left = 0, .top = 0, .right = area.right -| area.left, .bottom = area.bottom -| area.top } else tool.rect;
    if (tool.asks) return .{ .text = askOwner(tool.owner, tool.tip, tool.id, tool.flags, buf), .rect = rect };
    @memcpy(buf[0..tool.len], tool.text[0..tool.len]);
    return .{ .text = buf[0..tool.len], .rect = rect };
}

/// Asks a window for the text of a tool, with TTN_GETDISPINFO in either character set.
pub fn askOwner(owner: usize, tip: usize, id: usize, flags: u32, buf: *[max_text]u8) []const u8 {
    for ([_]bool{ true, false }) |wide| {
        // An NMTTDISPINFO: the header, lpszText, szText[80], hinst, uFlags and lParam.
        const inline_words: usize = if (wide) 40 else 20;
        const words = 3 + 1 + inline_words + 3;
        const memory = shared.raw_alloc(words * 4) orelse return "";
        defer shared.raw_free(memory);
        const notice: [*]align(1) u32 = @ptrCast(memory);
        @memset(notice[0..words], 0);
        notice[3] = @intCast(x86_memory.hostToGuest(@intFromPtr(&notice[4])));
        notice[4 + inline_words + 1] = flags;
        _ = message.notify(owner, tip, @bitCast(@as(u32, @truncate(id))), if (wide) -530 else -520, notice);
        const text = readText(notice[4 + inline_words], notice[3], wide, buf);
        if (text.len > 0) return text;
    }
    return "";
}

const testing = std.testing;

test "a tooltip control finds the tool under a point and forgets it with its window" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct { // below 4 GB, as a stack is not
        var info: ToolInfo = undefined;
        const text: [:0]const u8 = "Caf\xe9";
        const other: [:0]const u8 = "Other";
    };
    const tip, const owner = .{ 0x5E01, 0x5E02 };
    const at: isize = @intCast(@intFromPtr(&S.info));
    S.info = .{ .cbSize = 44, .uFlags = 0, .hwnd = owner, .uId = 7, .rect = .{ .left = 10, .top = 10, .right = 20, .bottom = 20 }, .hinst = 0, .lpszText = @intCast(@intFromPtr(S.text.ptr)) };
    defer release(owner);
    try testing.expectEqual(1, handle(tip, 0x0404, 0, at)); // TTM_ADDTOOLA
    try testing.expectEqual(1, handle(tip, 0x0404, 0, at)); // once
    try testing.expectEqual(1, handle(tip, 0x040D, 0, 0)); // TTM_GETTOOLCOUNT
    var buf: [max_text]u8 = undefined;
    try testing.expectEqualStrings("Caf\u{e9}", toolAt(owner, .{ 19, 10 }, &buf).?.text);
    try testing.expectEqual(null, toolAt(owner, .{ 20, 10 }, &buf));
    try testing.expectEqual(null, toolAt(tip, .{ 19, 10 }, &buf));

    S.info.rect.right = 30;
    S.info.lpszText = @intCast(@intFromPtr(S.other.ptr));
    _ = handle(tip, 0x0406, 0, at); // TTM_NEWTOOLRECTA
    try testing.expectEqualStrings("Caf\u{e9}", toolAt(owner, .{ 20, 10 }, &buf).?.text);
    _ = handle(tip, 0x040C, 0, at); // TTM_UPDATETIPTEXTA
    try testing.expectEqualStrings("Other", toolAt(owner, .{ 20, 10 }, &buf).?.text);
    _ = handle(tip, 0x0401, 0, 0); // TTM_ACTIVATE
    try testing.expectEqual(null, toolAt(owner, .{ 20, 10 }, &buf));
    release(owner);
    try testing.expectEqual(0, handle(tip, 0x040D, 0, 0));
}
