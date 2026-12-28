//! ComboBoxEx32: a combo box whose entries and text have pictures and indents. What this
//! file leaves out the combo box of message.zig does.
//! Partially implemented: no overlays, no texts or pictures the program gives when asked,
//! and of the notices only CBEN_ENDEDIT with Enter and Escape.
const std = @import("std");
const user32 = @import("state.zig");
const message = @import("message.zig");
const window = @import("window.zig");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const shared = @import("../shared.zig");
const Row = @import("rows.zig").Row;

/// COMBOBOXEXITEM.
const Item = extern struct {
    mask: u32,
    index: i32,
    text: u32,
    capacity: i32,
    image: i32,
    selected_image: i32,
    overlay: i32,
    indent: i32,
    param: u32,
};
/// CBEIF_*
const has_text = 0x1;
const has_image = 0x2;
const has_selected_image = 0x4;
const has_indent = 0x10;
const has_param = 0x20;

/// The field inside a combo box for a program that asks for it.
const Field = struct { hwnd: usize, combo: usize = 0 };
var fields: message.HwndTable(Field, 16) = .{};
/// Guards it.
var mutex: runtime.Mutex = .{};

/// The combo box whose field is `hwnd`, which has the text of both; else `hwnd`.
pub fn textHolder(hwnd: usize) usize {
    mutex.lock();
    defer mutex.unlock();
    return if (fields.find(hwnd)) |field| field.combo else hwnd;
}

pub fn release(hwnd: usize) void {
    mutex.lock();
    defer mutex.unlock();
    fields.remove(hwnd);
}

fn fieldOf(combo: usize) usize {
    {
        mutex.lock();
        defer mutex.unlock();
        for (fields.entries[0..fields.count]) |*field| if (field.combo == combo) return field.hwnd;
    }
    const hwnd = window.createInner(combo);
    mutex.lock();
    defer mutex.unlock();
    const field = fields.findOrAdd(hwnd) orelse return 0;
    field.combo = combo;
    return hwnd;
}

/// A CBEM_* message; null for one of a plain combo box.
pub fn handle(st: *message.ListBoxState, msg: u32, wParam: usize, lParam: isize) ?isize {
    const wide = msg >= 0x40B;
    switch (msg) {
        0x401, 0x40B => { // CBEM_INSERTITEMA, CBEM_INSERTITEMW
            const item = itemAt(lParam) orelse return -1;
            if (item.index < -1 or item.index > st.count) return -1;
            var row: Row = .{};
            fill(&row, item, wide);
            return message.insertRow(st, item.index, &row) orelse -1;
        },
        0x402 => { // CBEM_SETIMAGELIST
            const before = st.images[0];
            st.images[0] = @bitCast(lParam);
            message.rowsChanged(st);
            return @bitCast(before);
        },
        0x403 => return @bitCast(st.images[0]), // CBEM_GETIMAGELIST
        0x405, 0x40C => { // CBEM_SETITEMA, CBEM_SETITEMW
            const item = itemAt(lParam) orelse return 0;
            if (item.index == -1) setField(st, item, wide) else {
                fill(st.rowAt(item.index) orelse return 0, item, wide);
                message.rowsChanged(st);
            }
            return 1;
        },
        0x404, 0x40D => { // CBEM_GETITEMA, CBEM_GETITEMW
            const item = itemAt(lParam) orelse return 0;
            var row: Row = .{ .images = .{ st.shown_image, st.shown_image } };
            var buf: [512]u8 = undefined;
            const text = if (item.index == -1) user32.hwnd_texts.copy(st.hwnd, &buf) else blk: {
                row = (st.rowAt(item.index) orelse return 0).*;
                break :blk row.slice();
            };
            if (item.mask & has_text != 0 and item.text != 0 and item.capacity > 0) {
                _ = if (wide) user32.copyWideToGuest(text, item.text, item.capacity) else user32.copyAnsiToGuest(text, item.text, item.capacity);
            }
            if (item.mask & has_image != 0) item.image = row.images[0];
            if (item.mask & has_selected_image != 0) item.selected_image = row.images[1];
            if (item.mask & has_indent != 0) item.indent = row.indent;
            if (item.mask & has_param != 0) item.param = row.param;
            return 1;
        },
        0x406 => return @bitCast(st.hwnd), // CBEM_GETCOMBOCONTROL
        0x407 => { // CBEM_GETEDITCONTROL: 0 for CBS_DROPDOWNLIST
            const info = user32.snapshotWindowInfo(st.hwnd) orelse return 0;
            return if (info.style & 3 == 3) 0 else @bitCast(fieldOf(st.hwnd));
        },
        0x408, 0x40E => { // CBEM_SETEXSTYLE, CBEM_SETEXTENDEDSTYLE: wParam has the bits to change, 0 for all
            const mask: u32 = if (wParam == 0) std.math.maxInt(u32) else @truncate(wParam);
            const before = st.extended;
            st.extended = (before & ~mask) | (@as(u32, @truncate(@as(usize, @bitCast(lParam)))) & mask);
            return @intCast(before);
        },
        0x409 => return @intCast(st.extended), // CBEM_GETEXTENDEDSTYLE
        0x40A, 0x2005, 0x2006 => return 0, // CBEM_HASEDITCHANGED, CBEM_SETUNICODEFORMAT, CBEM_GETUNICODEFORMAT
        else => return null,
    }
}

fn itemAt(lParam: isize) ?*align(1) Item {
    return if (lParam == 0) null else @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
}

fn fill(row: *Row, item: *align(1) const Item, wide: bool) void {
    const LPSTR_TEXTCALLBACK = 0xFFFF_FFFF;
    if (item.mask & has_text != 0) {
        var buf: [Row.capacity]u8 = undefined;
        row.store(if (item.text == 0 or item.text == LPSTR_TEXTCALLBACK) "" else user32.guestText(item.text, wide, &buf));
    }
    if (item.mask & has_image != 0) row.images = @splat(imageOf(item.image));
    if (item.mask & has_selected_image != 0) row.images[1] = imageOf(item.selected_image);
    if (item.mask & has_indent != 0) row.indent = @intCast(std.math.clamp(item.indent, 0, 255));
    if (item.mask & has_param != 0) row.param = item.param;
}

fn imageOf(index: i32) i16 {
    return std.math.cast(i16, index) orelse -1;
}

/// The text of the box itself and its picture.
fn setField(st: *message.ListBoxState, item: *align(1) const Item, wide: bool) void {
    if (item.mask & has_text != 0) {
        st.cursor = -1;
        _ = window.setGuestWindowText("CBEM_SETITEM", st.hwnd, item.text, wide);
    }
    if (item.mask & (has_image | has_selected_image) == 0) return;
    st.shown_image = imageOf(if (item.mask & has_selected_image != 0) item.selected_image else item.image);
    message.rowsChanged(st); // Its picture may be one that no entry has.
}

/// CBEN_ENDEDIT: Enter or Escape in the field.
pub fn editEnded(parent: usize, hwnd: usize, ctrl_id: i32, why: u32) void {
    // NMCBEENDEDITW after its header: fChanged, iNewSelection, szText and iWhy.
    var after: [2 + 260 * 2 / 4 + 1]u32 = @splat(0);
    const st = message.listBoxStateOf(hwnd) orelse return;
    var buf: [512]u8 = undefined;
    const text = user32.hwnd_texts.copy(hwnd, &buf);
    after[0] = @intFromBool(st.cursor < 0);
    after[1] = @bitCast(st.cursor);
    const units: *[260]u16 = @ptrCast(after[2..132]);
    _ = @import("../../text_utils.zig").utf8ToWide(text, units[0..259]);
    after[132] = why;
    _ = message.sendNotice(parent, hwnd, ctrl_id, -806, &after); // CBEN_ENDEDITW
}

test "entries and the field keep their pictures" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var item: Item = undefined;
        const name = [_:0]u8{ 'C', ':' };
        var text: [8]u8 = undefined;
    };
    const combo: usize = 0x10E1;
    user32.updateWindowInfo(combo, .style, 2); // CBS_DROPDOWN
    message.setControlClass(combo, "ComboBoxEx32");
    defer {
        message.releaseControlState(combo);
        user32.hwnd_texts.remove(combo);
        user32.removeWindowInfo(combo);
    }
    const lp: isize = @bitCast(@intFromPtr(&S.item));
    S.item = .{ .mask = has_text | has_image | has_indent | has_param, .index = -1, .text = @intCast(@intFromPtr(&S.name)), .capacity = 0, .image = 3, .selected_image = 9, .overlay = 0, .indent = 2, .param = 77 };
    try std.testing.expectEqual(0, message.SendMessageA(combo, 0x401, 0, lp));
    try std.testing.expectEqual(1, message.SendMessageA(combo, 0x146, 0, 0)); // CB_GETCOUNT
    S.item = .{ .mask = 0x37, .index = 0, .text = @intCast(@intFromPtr(&S.text)), .capacity = 8, .image = 0, .selected_image = 0, .overlay = 0, .indent = 0, .param = 0 };
    try std.testing.expectEqual(1, message.SendMessageA(combo, 0x404, 0, lp));
    try std.testing.expectEqual([4]i64{ 3, 3, 2, 77 }, [4]i64{ S.item.image, S.item.selected_image, S.item.indent, S.item.param });
    try std.testing.expectEqualStrings("C:", std.mem.sliceTo(&S.text, 0));

    // The text of the box is that of the field inside it.
    const field: usize = @bitCast(message.SendMessageA(combo, 0x407, 0, 0));
    defer {
        release(field);
        user32.removeWindowInfo(field);
    }
    try std.testing.expect(field != 0 and field != combo);
    try std.testing.expectEqual(field, @as(usize, @bitCast(message.SendMessageA(combo, 0x407, 0, 0))));
    S.item = .{ .mask = has_text | has_image, .index = -1, .text = @intCast(@intFromPtr(&S.name)), .capacity = 0, .image = 5, .selected_image = 0, .overlay = 0, .indent = 0, .param = 0 };
    try std.testing.expectEqual(1, message.SendMessageA(combo, 0x405, 0, lp));
    try std.testing.expectEqual(2, message.SendMessageA(field, 0x0D, 8, @bitCast(@intFromPtr(&S.text)))); // WM_GETTEXT
    try std.testing.expectEqualStrings("C:", std.mem.sliceTo(&S.text, 0));
    S.item.mask = has_image;
    S.item.image = 0;
    try std.testing.expectEqual(1, message.SendMessageA(combo, 0x404, 0, lp));
    try std.testing.expectEqual(5, S.item.image);
}
