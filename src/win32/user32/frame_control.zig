//! The parts of frames and controls that DrawFrameControl draws: caption buttons, arrows,
//! menu marks, push buttons, check boxes and radio buttons.

const std = @import("std");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const display = @import("display.zig");
const window = @import("window.zig");
const drawing = @import("../gdi32/drawing.zig");
const Surface = @import("../gdi32/surface.zig").Surface;
const RECT = w32.RECT;

pub const DFC_CAPTION = 1;
pub const DFC_MENU = 2;
pub const DFC_SCROLL = 3;
pub const DFC_BUTTON = 4;

pub const DFCS_INACTIVE = 0x0100;
pub const DFCS_PUSHED = 0x0200;
const DFCS_CHECKED = 0x0400;
const DFCS_ADJUSTRECT = 0x2000;
const DFCS_FLAT = 0x4000;
const DFCS_MONO = 0x8000;

pub const Caption = enum(u8) { close, minimize, maximize, restore, help };

/// A picture of one color.
const Glyph = struct {
    /// Its place in a button of 16 by 14.
    x: i32 = 0,
    y: i32 = 0,
    rows: []const []const u8,

    fn width(self: Glyph) i32 {
        return @intCast(self.rows[0].len);
    }

    fn height(self: Glyph) i32 {
        return @intCast(self.rows.len);
    }

    fn draw(self: Glyph, fb: *const Surface, x: i32, y: i32, color: u32) void {
        for (self.rows, 0..) |row, down| for (row, 0..) |ink, across| {
            if (ink == '#') fb.fillRect(x +| @as(i32, @intCast(across)), y +| @as(i32, @intCast(down)), 1, 1, color);
        };
    }

    /// In the middle of `rc`; etched when it is off.
    fn center(self: Glyph, fb: *const Surface, rc: RECT, off: bool, shift: i32) void {
        const x = rc.left +| @divFloor(rc.right -| rc.left -| self.width(), 2) +| shift;
        const y = rc.top +| @divFloor(rc.bottom -| rc.top -| self.height(), 2) +| shift;
        self.mark(fb, x, y, off);
    }

    fn mark(self: Glyph, fb: *const Surface, x: i32, y: i32, off: bool) void {
        if (off) self.draw(fb, x +| 1, y +| 1, display.GetSysColor(20)); // COLOR_3DHILIGHT
        self.draw(fb, x, y, display.GetSysColor(if (off) 16 else 18)); // COLOR_3DSHADOW, COLOR_BTNTEXT
    }
};

const caption_glyphs = std.EnumArray(Caption, Glyph).init(.{
    .close = .{ .x = 4, .y = 3, .rows = &.{
        "##....##",
        ".##..##.",
        "..####..",
        "...##...",
        "..####..",
        ".##..##.",
        "##....##",
    } },
    .minimize = .{ .x = 4, .y = 9, .rows = &.{ "######", "######" } },
    .maximize = .{ .x = 3, .y = 2, .rows = &(.{ "#########", "#########" } ++ @as([6][]const u8, @splat("#.......#")) ++ .{"#########"}) },
    .restore = .{ .x = 3, .y = 2, .rows = &.{
        "..######",
        "..######",
        "..#....#",
        "######.#",
        "######.#",
        "#....###",
        "#....#..",
        "#....#..",
        "######..",
    } },
    .help = .{ .x = 5, .y = 2, .rows = &.{
        "#####.",
        "##..##",
        "##..##",
        "...###",
        "..###.",
        "..##..",
        "......",
        "..##..",
        "..##..",
    } },
});

const arrow_up: Glyph = .{ .rows = &.{ "...#...", "..###..", ".#####.", "#######" } };
const arrow_down: Glyph = .{ .rows = &.{ "#######", ".#####.", "..###..", "...#..." } };
const arrow_left: Glyph = .{ .rows = &.{ "...#", "..##", ".###", "####", ".###", "..##", "...#" } };
const arrow_right: Glyph = .{ .rows = &.{ "#...", "##..", "###.", "####", "###.", "##..", "#..." } };
const check_mark: Glyph = .{ .rows = &.{ "......#", ".....##", "#...###", "##.###.", "#####..", ".###...", "..#...." } };
const bullet: Glyph = .{ .rows = &.{ ".####.", "######", "######", "######", "######", ".####." } };
const radio_dot: Glyph = .{ .rows = &.{ ".##.", "####", "####", ".##." } };

/// The well of a radio button: G shadow, D dark shadow, W highlight, F light, and a space
/// for the inside.
const radio_well = [12][]const u8{
    "....GGGG....",
    "..GGDDDDGG..",
    ".GDD    DDW.",
    ".GD      FW.",
    "GD        FW",
    "GD        FW",
    "GD        FW",
    "GD        FW",
    ".GD      FW.",
    ".GFF    FFW.",
    "..WWFFFFWW..",
    "....WWWW....",
};

fn frame(fb: *const Surface, rc: RECT, top_left: u32, bottom_right: u32) RECT {
    const w, const h = .{ rc.right -| rc.left, rc.bottom -| rc.top };
    fb.fillRect(rc.left, rc.top, w, 1, top_left);
    fb.fillRect(rc.left, rc.top, 1, h, top_left);
    fb.fillRect(rc.left, rc.bottom -| 1, w, 1, bottom_right);
    fb.fillRect(rc.right -| 1, rc.top, 1, h, bottom_right);
    return .{ .left = rc.left +| 1, .top = rc.top +| 1, .right = rc.right -| 1, .bottom = rc.bottom -| 1 };
}

/// The face of a push button. What is on it moves by the result.
pub fn button(fb: *const Surface, rc: RECT, bits: u32) i32 {
    const white, const light, const shadow, const dark = .{ display.GetSysColor(20), display.GetSysColor(22), display.GetSysColor(16), display.GetSysColor(21) };
    const pushed = bits & DFCS_PUSHED != 0;
    const inside = if (bits & (DFCS_FLAT | DFCS_MONO) != 0) flat: {
        const line = display.GetSysColor(if (bits & DFCS_MONO != 0) 6 else 16); // COLOR_WINDOWFRAME
        break :flat frame(fb, rc, line, line);
    } else if (pushed)
        frame(fb, frame(fb, rc, dark, white), shadow, light)
    else
        frame(fb, frame(fb, rc, white, dark), light, shadow);
    fb.fillRect(inside.left, inside.top, inside.right -| inside.left, inside.bottom -| inside.top, display.GetSysColor(15)); // COLOR_3DFACE
    return @intFromBool(pushed);
}

/// A caption button, whose glyph keeps its size.
pub fn caption(fb: *const Surface, rc: RECT, which: Caption, bits: u32) void {
    const shift = button(fb, rc, bits);
    const glyph = caption_glyphs.get(which);
    const x = rc.left +| @divFloor(rc.right -| rc.left -| 16, 2) +| glyph.x;
    const y = rc.top +| @divFloor(rc.bottom -| rc.top -| 14, 2) +| glyph.y;
    glyph.mark(fb, x +| shift, y +| shift, bits & DFCS_INACTIVE != 0);
}

/// The well of a check box or a radio button with its mark.
fn well(fb: *const Surface, rc: RECT, bits: u32) void {
    const side = @min(rc.right -| rc.left, rc.bottom -| rc.top);
    const off = bits & DFCS_INACTIVE != 0;
    const third = bits & 8 != 0; // DFCS_BUTTON3STATE
    const inside = display.GetSysColor(if (bits & DFCS_PUSHED != 0 or off or third) 15 else 5); // COLOR_3DFACE, COLOR_WINDOW
    const x, const y = .{ rc.left +| @divFloor(rc.right -| rc.left -| side, 2), rc.top +| @divFloor(rc.bottom -| rc.top -| side, 2) };
    if (bits & 6 != 0) { // DFCS_BUTTONRADIO, DFCS_BUTTONRADIOMASK
        const left, const top = .{ x +| @divFloor(side -| 12, 2), y +| @divFloor(side -| 12, 2) };
        for (radio_well, 0..) |row, down| for (row, 0..) |ink, across| {
            const color = switch (ink) {
                'G' => display.GetSysColor(16),
                'D' => display.GetSysColor(21),
                'W' => display.GetSysColor(20),
                'F' => display.GetSysColor(22),
                ' ' => inside,
                else => continue,
            };
            fb.fillRect(left +| @as(i32, @intCast(across)), top +| @as(i32, @intCast(down)), 1, 1, color);
        };
        if (bits & DFCS_CHECKED != 0) radio_dot.draw(fb, left +| 4, top +| 4, display.GetSysColor(if (off) 16 else 8)); // COLOR_WINDOWTEXT
        return;
    }
    var box: RECT = .{ .left = x, .top = y, .right = x +| side, .bottom = y +| side };
    if (bits & (DFCS_FLAT | DFCS_MONO) != 0) {
        const line = display.GetSysColor(if (bits & DFCS_MONO != 0) 6 else 16);
        box = frame(fb, box, line, line);
    } else {
        box = frame(fb, box, display.GetSysColor(16), display.GetSysColor(20));
        box = frame(fb, box, display.GetSysColor(21), display.GetSysColor(22));
    }
    fb.fillRect(box.left, box.top, box.right -| box.left, box.bottom -| box.top, inside);
    if (bits & DFCS_CHECKED == 0) return;
    const left, const top = .{ x +| @divFloor(side -| 7, 2), y +| @divFloor(side -| 7, 2) };
    check_mark.draw(fb, left, top, display.GetSysColor(if (off or third) 16 else 8));
}

/// The grip in the corner of a window that can be sized.
fn grip(fb: *const Surface, rc: RECT) void {
    fb.fillRect(rc.left, rc.top, rc.right -| rc.left, rc.bottom -| rc.top, display.GetSysColor(15));
    const reach = @min(@min(rc.right -| rc.left, rc.bottom -| rc.top), 13) -| 1;
    var i: i32 = 0;
    while (i < reach) : (i += 1) {
        const color = switch (@mod(i, 4)) {
            0, 1 => display.GetSysColor(16),
            3 => display.GetSysColor(20),
            else => continue,
        };
        var along: i32 = 0;
        while (along <= i) : (along += 1) fb.fillRect(rc.right -| 1 -| i +| along, rc.bottom -| 1 -| along, 1, 1, color);
    }
}

/// Draws the part `kind`, a DFC_* number, in the state `bits`. False for an unknown one.
pub fn draw(fb: *const Surface, rc: RECT, kind: u32, bits: u32) bool {
    const off = bits & DFCS_INACTIVE != 0;
    switch (kind) {
        DFC_CAPTION => caption(fb, rc, std.enums.fromInt(Caption, bits & 0xFF) orelse return false, bits),
        DFC_MENU => {
            fb.fillRect(rc.left, rc.top, rc.right -| rc.left, rc.bottom -| rc.top, display.GetSysColor(5));
            const glyph = switch (bits & 0xFF) {
                0 => arrow_right, // DFCS_MENUARROW
                1 => check_mark,
                2 => bullet,
                4 => arrow_left, // DFCS_MENUARROWRIGHT: for text from the right to the left
                else => return false,
            };
            glyph.center(fb, rc, off, 0);
        },
        DFC_SCROLL => {
            const glyph = switch (bits & 0xFF) {
                0 => arrow_up,
                1, 5 => arrow_down, // DFCS_SCROLLCOMBOBOX
                2 => arrow_left,
                3 => arrow_right,
                8, 0x10 => {
                    grip(fb, rc);
                    return true;
                },
                else => return false,
            };
            glyph.center(fb, rc, off, button(fb, rc, bits));
        },
        DFC_BUTTON => if (bits & 0x10 != 0) {
            _ = button(fb, rc, bits);
        } else well(fb, rc, bits),
        else => return false,
    }
    return true;
}

/// Implementation status: Partially implemented (DFCS_TRANSPARENT and DFCS_HOT change
/// nothing, and the masks of a radio button draw all of it)
pub fn DrawFrameControl(hdc: usize, lprc: usize, kind: u32, bits: u32) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;
    const fb = drawing.getFramebufferForDc(hdc) orelse return 0;
    if (!draw(&fb, window.surfaceRect(hdc, lprc), kind, bits)) return 0;
    if (bits & DFCS_ADJUSTRECT != 0 and kind == DFC_BUTTON and bits & 0x10 != 0) {
        const rc: *align(1) RECT = @ptrFromInt(trace.addr(lprc));
        rc.* = .{ .left = rc.left +| 2, .top = rc.top +| 2, .right = rc.right -| 2, .bottom = rc.bottom -| 2 };
    }
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

const testing = std.testing;

test "DrawFrameControl draws each part with its glyph, moved when pushed and etched when off" {
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    var px: [20 * 20]u32 = @splat(0);
    const hdc = try drawing.testDc(&px, 20);
    const color = struct {
        fn color(index: i32) u32 {
            const rgb = display.GetSysColor(index);
            return 0xFF000000 | (rgb & 0xFF) << 16 | (rgb & 0xFF00) | ((rgb >> 16) & 0xFF);
        }
    }.color;
    const at = struct {
        fn at(pixels: []const u32, x: usize, y: usize) u32 {
            return pixels[y * 20 + x];
        }
    }.at;
    var rc: RECT = .{ .left = 0, .top = 0, .right = 16, .bottom = 14 };
    // The cross starts at (4, 3), and (6, 3) is beside it.
    try testing.expectEqual(1, DrawFrameControl(hdc, @intFromPtr(&rc), DFC_CAPTION, 0));
    try testing.expectEqual([3]u32{ color(20), color(18), color(15) }, [3]u32{ at(&px, 0, 0), at(&px, 4, 3), at(&px, 6, 3) });
    try testing.expectEqual(1, DrawFrameControl(hdc, @intFromPtr(&rc), DFC_CAPTION, DFCS_PUSHED));
    try testing.expectEqual([3]u32{ color(21), color(15), color(18) }, [3]u32{ at(&px, 0, 0), at(&px, 4, 3), at(&px, 5, 4) });
    try testing.expectEqual(1, DrawFrameControl(hdc, @intFromPtr(&rc), DFC_CAPTION, 1 | DFCS_INACTIVE));
    try testing.expectEqual([2]u32{ color(16), color(20) }, [2]u32{ at(&px, 4, 9), at(&px, 10, 11) });

    rc = .{ .left = 0, .top = 0, .right = 13, .bottom = 13 };
    try testing.expectEqual(1, DrawFrameControl(hdc, @intFromPtr(&rc), DFC_BUTTON, DFCS_CHECKED));
    try testing.expectEqual([3]u32{ color(16), color(5), color(8) }, [3]u32{ at(&px, 0, 0), at(&px, 3, 3), at(&px, 9, 3) });
    try testing.expectEqual(0, DrawFrameControl(hdc, @intFromPtr(&rc), DFC_CAPTION, 9));
    try testing.expectEqual(0, DrawFrameControl(hdc, @intFromPtr(&rc), 9, 0));
    try testing.expectEqual(1, DrawFrameControl(hdc, @intFromPtr(&rc), DFC_BUTTON, 0x10 | DFCS_ADJUSTRECT));
    try testing.expectEqual(RECT{ .left = 2, .top = 2, .right = 11, .bottom = 11 }, rc);
}
