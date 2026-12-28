//! CARDS.dll: the playing cards of Solitaire and FreeCell. The pictures are zine's own, see
//! `scripts/cards.ts`.

const std = @import("std");
const env = @import("../loader/env.zig");
const drawing = @import("gdi32/drawing.zig");
const renderer = @import("../gui/renderer.zig");
const runtime = @import("../runtime.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "cdtInit", &cdtInit },
    .{ "cdtTerm", &cdtTerm },
    .{ "cdtDraw", &cdtDraw },
    .{ "cdtDrawExt", &cdtDrawExt },
    .{ "cdtAnimate", &cdtAnimate },
};

/// Registers CARDS.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("CARDS.dll", exports);
}

const width = 71;
const height = 96;

/// The pictures of cards.bin. Before them are the faces: aces to kings, each as clubs,
/// diamonds, hearts and spades.
const Picture = enum(u8) {
    /// Card 53 is the place for a pile, and 54 to 65 are backs.
    ghost = 52,
    last_back = 64,
    cross = 65,
    ring = 66,
    _,
};
const count = 67;
const palette_len = 256 * 3;

var mutex: runtime.Mutex = .{};
/// The palette, then a byte for each pixel, 0 for none. Made once and never freed.
var unpacked: ?[]const u8 = null;

fn pictures() ?[]const u8 {
    mutex.lock();
    defer mutex.unlock();
    if (unpacked) |all| return all;
    const all = std.heap.page_allocator.alloc(u8, palette_len + count * width * height) catch return null;
    var packed_cards: std.Io.Reader = .fixed(@embedFile("cards.bin"));
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var from: std.compress.flate.Decompress = .init(&packed_cards, .raw, &window);
    from.reader.readSliceAll(all) catch {
        std.heap.page_allocator.free(all);
        return null;
    };
    unpacked = all;
    return all;
}

/// Fully implemented: the size of a card.
fn cdtInit(card_width: ?*align(1) i32, card_height: ?*align(1) i32) callconv(w32cc.WINAPI) i32 {
    (card_width orelse return 0).* = width;
    (card_height orelse return 0).* = height;
    return 1;
}

/// No-op fallback: the pictures stay.
fn cdtTerm() callconv(w32cc.WINAPI) void {}

/// Fully implemented
fn cdtDraw(hdc: usize, x: i32, y: i32, card: i32, mode: u32, color: u32) callconv(w32cc.WINAPI) i32 {
    return cdtDrawExt(hdc, x, y, width, height, card, mode, color);
}

/// Fully implemented: a face or a back in the size (dx, dy), or what `mode` puts in its
/// place. Transparent at its corners.
fn cdtDrawExt(hdc: usize, x: i32, y: i32, dx: i32, dy: i32, card: i32, mode: u32, color: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("CARDS: cdtDrawExt({x}, {d}, {d}, {d}x{d}, card={d}, mode={d})\n", .{ hdc, x, y, dx, dy, card, mode });
    const what: Picture = switch (mode) {
        0, 2 => if (card >= 0 and card < 52) @fromBackingInt(@as(u8, @intCast(card))) else return 0, // face up, highlighted
        1 => if (card >= 53 and card <= 65) @fromBackingInt(@as(u8, @intCast(card - 1))) else return 0, // face down
        3, 5 => .ghost,
        4 => .last_back, // Only its outline: the table is seen again.
        6 => .cross,
        7 => .ring,
        else => return 0,
    };
    const all = pictures() orelse return 0;
    const surface = drawing.getFramebufferForDc(hdc) orelse return 0;
    const origin = @import("gdi32.zig").getDcOrigin(hdc);
    const w: usize, const h: usize = .{ @intCast(std.math.clamp(dx, 0, 1024)), @intCast(std.math.clamp(dy, 0, 1024)) };
    const picture = all[palette_len + @as(usize, @backingInt(what)) * width * height ..][0 .. width * height];
    for (0..h) |row| for (0..w) |column| {
        const index: usize = picture[row * height / h * width + column * width / w];
        if (index == 0) continue;
        const rgb = all[index * 3 ..][0..3];
        const shown = @as(u32, rgb[0]) | @as(u32, rgb[1]) << 8 | @as(u32, rgb[2]) << 16;
        surface.setPixel(x +| origin.x +| @as(i32, @intCast(column)), y +| origin.y +| @as(i32, @intCast(row)), switch (mode) {
            2 => ~shown & 0xFFFFFF,
            4 => color & 0xFFFFFF,
            else => shown,
        });
    };
    if (surface.is_screen) renderer.markScreenDirty();
    return 1;
}

/// No-op fallback: no back moves.
fn cdtAnimate(hdc: usize, card: i32, x: i32, y: i32, state: i32) callconv(w32cc.WINAPI) i32 {
    _ = .{ hdc, card, x, y, state };
    return 0;
}

test "cards are drawn with their corners cut" {
    const gdi_object = @import("gdi32/object.zig");
    const dc = @import("gdi32/dc.zig");
    var size: [2]i32 = .{ 0, 0 };
    try std.testing.expectEqual(@as(i32, 1), cdtInit(&size[0], &size[1]));
    try std.testing.expectEqual([2]i32{ 71, 96 }, size);
    const hdc = dc.CreateCompatibleDC(0);
    defer _ = dc.stub_DeleteDC(hdc);
    const bitmap = gdi_object.CreateCompatibleBitmap(0, 80, 100);
    defer _ = gdi_object.stub_DeleteObject(bitmap);
    _ = gdi_object.SelectObject(hdc, bitmap);
    const table = 0x008000;
    for (0..100) |y| for (0..80) |x| {
        _ = drawing.SetPixel(hdc, @intCast(x), @intCast(y), table);
    };
    try std.testing.expectEqual(@as(i32, 1), cdtDraw(hdc, 0, 0, 3, 0, 0));
    try std.testing.expectEqual(@as(u32, table), drawing.GetPixel(hdc, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), drawing.GetPixel(hdc, 30, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFFFF), drawing.GetPixel(hdc, 20, 20));
    try std.testing.expectEqual(@as(u32, 0), drawing.GetPixel(hdc, 35, 48)); // the spade
    try std.testing.expectEqual(@as(i32, 1), cdtDraw(hdc, 0, 0, 3, 2, 0));
    try std.testing.expectEqual(@as(u32, 0), drawing.GetPixel(hdc, 20, 20));
    try std.testing.expectEqual(@as(i32, 1), cdtDraw(hdc, 0, 0, 3, 4, table));
    try std.testing.expectEqual(@as(u32, table), drawing.GetPixel(hdc, 20, 20));
    for ([_][2]i32{ .{ 52, 0 }, .{ -1, 0 }, .{ 52, 1 }, .{ 66, 1 }, .{ 0, 8 } }) |wrong| {
        try std.testing.expectEqual(@as(i32, 0), cdtDraw(hdc, 0, 0, wrong[0], @intCast(wrong[1]), 0));
    }
}
