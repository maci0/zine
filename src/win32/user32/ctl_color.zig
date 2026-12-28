//! The colors a program gives to controls: WM_CTLCOLOR*.

const std = @import("std");
const w32 = @import("../constants.zig");
const user32 = @import("state.zig");
const message = @import("message.zig");
const display = @import("display.zig");
const dc = @import("../gdi32/dc.zig");
const renderer = @import("../../gui/renderer.zig");
const testing = std.testing;

const WM_CTLCOLORMSGBOX = 0x0132;
const WM_CTLCOLOREDIT = 0x0133;
const WM_CTLCOLORLISTBOX = 0x0134;
const WM_CTLCOLORBTN = 0x0135;
const WM_CTLCOLORDLG = 0x0136;
const WM_CTLCOLORSCROLLBAR = 0x0137;
const WM_CTLCOLORSTATIC = 0x0138;

/// The message a control sends for its colors.
fn messageOf(class: []const u8, style: u32) ?u32 {
    const ES_READONLY = 0x0800;
    const WS_DISABLED = 0x0800_0000;
    if (std.ascii.eqlIgnoreCase(class, "Static")) return WM_CTLCOLORSTATIC;
    if (std.ascii.eqlIgnoreCase(class, "Button")) return if (isPushButton(style)) WM_CTLCOLORBTN else WM_CTLCOLORSTATIC;
    if (std.ascii.eqlIgnoreCase(class, "Edit")) return if (style & (ES_READONLY | WS_DISABLED) != 0) WM_CTLCOLORSTATIC else WM_CTLCOLOREDIT;
    if (std.ascii.eqlIgnoreCase(class, "ListBox") or std.ascii.eqlIgnoreCase(class, "ComboBox")) return WM_CTLCOLORLISTBOX;
    return null;
}

fn isPushButton(style: u32) bool {
    return switch (style & 0xF) {
        0, 1, 8, 0xB => true, // BS_PUSHBUTTON, BS_DEFPUSHBUTTON, BS_USERBUTTON, BS_OWNERDRAW
        else => false,
    };
}

/// What DefWindowProc does with such a message: it sets the usual colors and returns their
/// brush. Null for another message.
pub fn defWindowProc(id: u32, hdc: usize) ?isize {
    const index: i32 = switch (id) {
        WM_CTLCOLOREDIT, WM_CTLCOLORLISTBOX => 5, // COLOR_WINDOW
        WM_CTLCOLORMSGBOX, WM_CTLCOLORBTN, WM_CTLCOLORDLG, WM_CTLCOLORSTATIC => 15, // COLOR_3DFACE
        WM_CTLCOLORSCROLLBAR => 0, // COLOR_SCROLLBAR
        else => return null,
    };
    if (hdc != 0) {
        _ = dc.SetBkColor(hdc, display.GetSysColor(index));
        _ = dc.SetTextColor(hdc, display.GetSysColor(8)); // COLOR_WINDOWTEXT
    }
    return @as(i32, @bitCast(@as(u32, @truncate(display.GetSysColorBrush(index)))));
}

/// Asks the parent of a control for its colors and shows them. Guest threads only.
pub fn ask(hwnd: usize) void {
    var buf: [64]u8 = undefined;
    const class = message.copyControlClass(hwnd, &buf) orelse return;
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const parent_proc = user32.windowProcOf(info.parent);
    const style: u32 = @bitCast(info.style);
    const id = messageOf(class, style) orelse return;
    if (parent_proc == 0) return;
    const hdc = dc.CreateCompatibleDC(0);
    if (hdc == 0) return;
    defer _ = dc.stub_DeleteDC(hdc);

    var err_flag: u32 = 0;
    const answer = user32.callWndProcSafe(parent_proc, info.parent, id, hdc, @as(i32, @bitCast(@as(u32, @truncate(hwnd)))), &err_flag);
    // Push buttons have the system's colors whatever the brush.
    if (id == WM_CTLCOLORBTN) return;
    const brush: u32 = @truncate(@as(usize, @bitCast(answer)));
    const shown = colorsOf(id, brush, dc.GetTextColor(hdc));
    if (std.meta.eql(shown, renderer.ControlColors{}) and !info.colored) return;
    user32.updateWindowInfo(hwnd, .colored, true);
    renderer.setControlColors(message.controlIdOf(hwnd), shown);
}

/// A small number is the TRUE of a dialog procedure that answers everything.
fn colorsOf(id: u32, brush: u32, text: u32) renderer.ControlColors {
    if (brush <= 0xFFFF) return .{};
    const BS_NULL = 1;
    const usual: u32 = @truncate(@as(usize, @bitCast(defWindowProc(id, 0) orelse 0)));
    const ground: renderer.ControlColors.Ground = if (brush == usual)
        .usual
    else if (display.brushOf(brush)) |given|
        (if (given.style == BS_NULL) .none else .{ .color = @byteSwap(given.color) >> 8 }) // 0x00BBGGRR
    else
        .usual;
    return .{ .ground = ground, .text = @byteSwap(text) >> 8 };
}

test "each kind of control asks for its colors with its message" {
    const cases = [_]struct { []const u8, u32, ?u32 }{
        .{ "Static", 0, WM_CTLCOLORSTATIC },   .{ "BUTTON", 1, WM_CTLCOLORBTN }, .{ "Button", 3, WM_CTLCOLORSTATIC },
        .{ "Button", 7, WM_CTLCOLORSTATIC },   .{ "Edit", 0, WM_CTLCOLOREDIT },  .{ "Edit", 0x800, WM_CTLCOLORSTATIC },
        .{ "ListBox", 0, WM_CTLCOLORLISTBOX }, .{ "SysListView32", 0, null },
    };
    for (cases) |case| try testing.expectEqual(case[2], messageOf(case[0], case[1]));
}

test "a hollow brush leaves the ground, a usual one changes only the text" {
    const object = @import("../gdi32/object.zig");
    const NULL_BRUSH = 5;
    try testing.expectEqual(renderer.ControlColors{ .ground = .none, .text = 0x0000FF }, colorsOf(WM_CTLCOLORSTATIC, @truncate(object.GetStockObject(NULL_BRUSH)), 0xFF0000));
    try testing.expectEqual(renderer.ControlColors{ .text = 0xFF0000 }, colorsOf(WM_CTLCOLORSTATIC, 0xB000000F, 0x0000FF));
    try testing.expectEqual(renderer.ControlColors{ .ground = .{ .color = 0xFFFFFF } }, colorsOf(WM_CTLCOLORSTATIC, 0xB0000005, 0));
    try testing.expectEqual(renderer.ControlColors{}, colorsOf(WM_CTLCOLORSTATIC, 1, 0x0000FF));
}

test "DefWindowProc gives the usual brush and colors" {
    const hdc = dc.CreateCompatibleDC(0);
    defer _ = dc.stub_DeleteDC(hdc);
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0xB0000005))), defWindowProc(WM_CTLCOLOREDIT, hdc));
    try testing.expectEqual(display.GetSysColor(5), dc.SetBkColor(hdc, 0));
    try testing.expectEqual(null, defWindowProc(w32.WM_PAINT, hdc));
}
