//! The strip of a tab control: where its tabs are, and what the frontend shows of them.
//! Partially implemented: no tabs at the bottom or a side, none that the program draws, no
//! tips, and a strip of one row scrolls in the FLTK UI without telling the guest.
const std = @import("std");
const user32 = @import("state.zig");
const message = @import("message.zig");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const controls = @import("../comctl32/controls.zig");
const text_utils = @import("../../text_utils.zig");
const Row = @import("rows.zig").Row;

/// TCS_* styles.
const TCS_BUTTONS = 0x0100;
const TCS_MULTILINE = 0x0200;
const TCS_FIXEDWIDTH = 0x0400;
const TCS_RAGGEDRIGHT = 0x0800;

/// The selected tab is that much larger on every side.
const grown = 2;
/// Around a page inside the edge of the control.
const page_margin = 4;
const text_height = 13;
const button_gap = 3;

/// What TCM_SETITEMSIZE, TCM_SETPADDING and TCM_SETMINTABWIDTH set.
const Options = struct { hwnd: usize, size: [2]i32 = .{ 0, 0 }, padding: [2]i32 = .{ 6, 3 }, min_width: i32 = 0 };
var options: message.HwndTable(Options, 16) = .{};
/// Guards it.
var mutex: runtime.Mutex = .{};

/// A tab without the growth of the selected one. `row` counts from the top.
const Tab = struct { left: i32 = 0, width: i32 = 0, row: i32 = 0 };

const Strip = struct {
    tabs: []Tab,
    rows: i32 = 1,
    tab_height: i32,
    is_buttons: bool,

    fn topOf(strip: *const Strip, row: i32) i32 {
        return grown +| row *| (strip.tab_height +| if (strip.is_buttons) @as(i32, button_gap) else 0);
    }
    fn height(strip: *const Strip) i32 {
        return strip.topOf(strip.rows);
    }
};

fn optionsOf(hwnd: usize) Options {
    mutex.lock();
    defer mutex.unlock();
    return if (options.find(hwnd)) |known| known.* else .{ .hwnd = hwnd };
}

/// Places `items` in the control. `tabs` has one for each.
fn layOut(hwnd: usize, items: []const Row, images: usize, selected: i32, tabs: []Tab) Strip {
    const set = optionsOf(hwnd);
    const info = user32.snapshotWindowInfo(hwnd);
    const style: u32 = if (info) |known| @bitCast(known.style) else 0;
    const room: i32 = if (info) |known| if (known.rect) |rect| rect.right -| rect.left -| 2 * grown else 0 else 0;
    const image = controls.imageSize(images) orelse .{ 0, 0 };
    var strip: Strip = .{
        .tabs = tabs[0..items.len],
        .tab_height = if (set.size[1] > 0) set.size[1] else @max(text_height + 2 * set.padding[1] - 1, @as(i32, @intCast(image[1])) + 3),
        .is_buttons = style & TCS_BUTTONS != 0,
    };
    const gap: i32 = if (strip.is_buttons) button_gap else 0;
    var left: i32 = grown;
    for (items, strip.tabs) |*item, *tab| {
        var units: [256]u16 = undefined;
        const len = text_utils.utf8ToWide(item.slice(), &units);
        const text = renderer.uiTextWidth(u16, units[0..len]) orelse @as(i32, @intCast(6 * len));
        const picture: i32 = if (item.images[0] >= 0 and image[0] > 0) @as(i32, @intCast(image[0])) + 3 else 0;
        const own = @max(text +| picture +| 2 *| set.padding[0], set.min_width);
        const width = if (style & TCS_FIXEDWIDTH != 0) (if (set.size[0] > 0) set.size[0] else 96) else own;
        if (style & TCS_MULTILINE != 0 and left > grown and left +| width > room +| grown) {
            left = grown;
            strip.rows += 1;
        }
        tab.* = .{ .left = left, .width = width, .row = strip.rows - 1 };
        left +|= width +| gap;
    }
    if (strip.rows == 1) return strip;
    if (style & (TCS_RAGGEDRIGHT | TCS_FIXEDWIDTH) == 0) for (0..@intCast(strip.rows)) |row| fillRow(strip.tabs, @intCast(row), room +| grown);
    // The row of the selected tab is next to the page.
    if (strip.is_buttons or selected < 0 or selected >= strip.tabs.len) return strip;
    const lowest = strip.tabs[@intCast(selected)].row;
    for (strip.tabs) |*tab| tab.row = @mod(tab.row - lowest - 1, strip.rows);
    return strip;
}

/// Widens the tabs of a row until it ends at `right`.
fn fillRow(tabs: []Tab, row: i32, right: i32) void {
    var first: usize = 0;
    while (first < tabs.len and tabs[first].row != row) first += 1;
    var end = first;
    while (end < tabs.len and tabs[end].row == row) end += 1;
    if (first == end) return;
    const count: i32 = @intCast(end - first);
    const spare = @max(right -| tabs[end - 1].left -| tabs[end - 1].width, 0);
    for (tabs[first..end], 0..) |*tab, i| {
        const at: i32 = @intCast(i);
        tab.left +|= @divTrunc(spare *| at, count);
        tab.width +|= @divTrunc(spare *| (at + 1), count) - @divTrunc(spare *| at, count);
    }
}

/// A TCM_* message about the strip, null for any other.
pub fn handle(hwnd: usize, msg: u32, wParam: usize, lParam: isize, items: []const Row, images: usize, selected: i32) ?isize {
    const param: usize = @bitCast(lParam);
    const pair = [2]i32{ @as(i16, @bitCast(@as(u16, @truncate(param)))), @as(i16, @bitCast(@as(u16, @truncate(param >> 16)))) };
    switch (msg) {
        0x1329, 0x132B, 0x1331 => { // TCM_SETITEMSIZE, TCM_SETPADDING, TCM_SETMINTABWIDTH
            const old = blk: {
                mutex.lock();
                defer mutex.unlock();
                const set = options.findOrAdd(hwnd) orelse return 0;
                defer switch (msg) {
                    0x1329 => set.size = pair,
                    0x132B => set.padding = .{ @max(pair[0], 0), @max(pair[1], 1) },
                    else => set.min_width = @bitCast(@as(u32, @truncate(param))),
                };
                break :blk set.*;
            };
            show(hwnd, items, images, selected);
            return switch (msg) {
                0x1329 => @as(i32, @bitCast(@as(u32, @as(u16, @truncate(@as(u32, @bitCast(old.size[0]))))) | @as(u32, @bitCast(old.size[1])) << 16)),
                0x132B => 0,
                else => old.min_width,
            };
        },
        0x1328, 0x130A, 0x130D, 0x132C => {},
        else => return null,
    }
    const tabs = runtime.gpa().alloc(Tab, items.len) catch return 0;
    defer runtime.gpa().free(tabs);
    const strip = layOut(hwnd, items, images, selected, tabs);
    if (msg == 0x132C) return strip.rows; // TCM_GETROWCOUNT
    if (param == 0) return 0;
    const at = trace.addr(param);
    if (msg == 0x130D) { // TCM_HITTEST: a point, and flags to set
        const info: *align(1) [3]i32 = @ptrFromInt(at);
        for (strip.tabs, 0..) |tab, i| {
            const top = strip.topOf(tab.row);
            if (info[0] < tab.left or info[0] >= tab.left +| tab.width or info[1] < top or info[1] >= top +| strip.tab_height) continue;
            info[2] = 6; // TCHT_ONITEM
            return @intCast(i);
        }
        info[2] = 1; // TCHT_NOWHERE
        return -1;
    }
    const rect: *align(1) user32.RECT = @ptrFromInt(at);
    if (msg == 0x1328) { // TCM_ADJUSTRECT: from the control to its page, or with wParam back
        const sign: i32 = if (wParam != 0) -1 else 1;
        const above = strip.height() +| page_margin;
        rect.* = .{ .left = rect.left +% page_margin * sign, .top = rect.top +% above *% sign, .right = rect.right -% page_margin * sign, .bottom = rect.bottom -% page_margin * sign };
        return 0;
    }
    if (wParam >= strip.tabs.len) return 0; // TCM_GETITEMRECT
    const tab = strip.tabs[wParam];
    const top = strip.topOf(tab.row);
    rect.* = .{ .left = tab.left, .top = top, .right = tab.left +| tab.width, .bottom = top +| strip.tab_height };
    return 1;
}

/// Hands the tabs to the frontend.
pub fn show(hwnd: usize, items: []const Row, images: usize, selected: i32) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    showAll(&info, items, images, selected) catch |err| @import("../../log.zig").warn("USER32: tabs of {x} not shown: {t}", .{ hwnd, err });
}

fn showAll(info: *const user32.WindowInfo, items: []const Row, images: usize, selected: i32) !void {
    const allocator = runtime.gpa();
    const tabs = try allocator.alloc(Tab, items.len);
    defer allocator.free(tabs);
    const strip = layOut(info.hwnd, items, images, selected, tabs);
    const shapes = try allocator.alloc(renderer.TabShape, items.len);
    defer allocator.free(shapes);
    var texts: std.Io.Writer.Allocating = .init(allocator);
    defer texts.deinit();
    for (items, strip.tabs, shapes, 0..) |*item, tab, *shape, i| {
        if (i > 0) try texts.writer.writeByte('\n');
        try texts.writer.writeAll(item.slice());
        shape.* = .{ .left = tab.left, .top = strip.topOf(tab.row), .width = tab.width, .image = item.images[0] };
    }
    renderer.setTabs(info.id, texts.written(), .{
        .shapes = std.mem.sliceAsBytes(shapes),
        .selected = selected,
        .tab_height = strip.tab_height,
        .height = if (strip.is_buttons) 0 else strip.height(),
    });
}

pub fn release(hwnd: usize) void {
    mutex.lock();
    defer mutex.unlock();
    options.remove(hwnd);
}

const testing = std.testing;

test "tabs in several rows fill the control, that of the selected one next to the page" {
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    const hwnd = 0x5D01;
    user32.window_info_table[0] = .{ .hwnd = hwnd, .style = TCS_MULTILINE, .rect = .{ .left = 0, .top = 0, .right = 104, .bottom = 90 } };
    user32.window_info_count = 1;
    defer release(hwnd);
    options.findOrAdd(hwnd).?.min_width = 40;
    var items: [5]Row = @splat(.{});
    for (&items) |*item| item.store("A");
    var tabs: [5]Tab = undefined;
    var strip = layOut(hwnd, &items, 0, 0, &tabs);
    try testing.expectEqual(3, strip.rows);
    try testing.expectEqualSlices(Tab, &.{
        .{ .left = 2, .width = 50, .row = 2 },  .{ .left = 52, .width = 50, .row = 2 },
        .{ .left = 2, .width = 50, .row = 0 },  .{ .left = 52, .width = 50, .row = 0 },
        .{ .left = 2, .width = 100, .row = 1 },
    }, strip.tabs);
    try testing.expectEqual(2 + 3 * 18, strip.height());
    strip = layOut(hwnd, &items, 0, 4, &tabs);
    try testing.expectEqualSlices(i32, &.{ 0, 0, 1, 1, 2 }, &.{ tabs[0].row, tabs[1].row, tabs[2].row, tabs[3].row, tabs[4].row });

    try testing.expectEqual(null, handle(hwnd, 0x130B, 0, 0, &items, 0, 0));
    try testing.expectEqual(3, handle(hwnd, 0x132C, 0, 0, &items, 0, 0));
    try testing.expectEqual(40, handle(hwnd, 0x1331, 0, 200, &items, 0, 0));
    try testing.expectEqual(5, handle(hwnd, 0x132C, 0, 0, &items, 0, 0));
}
