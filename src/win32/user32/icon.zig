//! Icons: the pixels behind an HICON, where they are drawn, and the picture that a
//! static or a button shows. Partially implemented: icons do not come from files, and a
//! handle stays valid after DestroyIcon.
const std = @import("std");
const user32 = @import("state.zig");
const display = @import("display.zig");
const resource = @import("resource.zig");
const message = @import("message.zig");
const toolbar = @import("toolbar.zig");
const controls = @import("../comctl32/controls.zig");
const icon_parser = @import("../../loader/icon_parser.zig");
const renderer = @import("../../gui/renderer.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const ansi = @import("../../ansi.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const gdi_state = @import("../gdi32/state.zig");
const drawing = @import("../gdi32/drawing.zig");
const kernel32_state = @import("../kernel32/state.zig");
const surface = @import("../gdi32/surface.zig");

/// The handle of the first icon; the others follow it.
const first_handle = 0x1C0A_0000;

/// An icon is loaded once: `source` is the address of its resource or its pixels. `group`
/// is the resource with its other sizes, in the module `instance`.
const Entry = struct { source: usize, image: icon_parser.Image, group: []const u8 = "", instance: usize = 0 };
var table: [256]Entry = undefined;
var count: usize = 0;
var mutex: runtime.Mutex = .{};

/// The icon an instance has under an id or a name, in the size nearest to `size`.
/// Null for none, or one in a form `icon_parser.decodeImage` does not know.
pub fn load(hInstance: usize, name: usize, wide: bool, size: u16) ?usize {
    return fromGroup(resource.find(RT_GROUP_ICON, hInstance, name, wide) orelse return null, hInstance, size);
}

/// The same for the icon at `index` in the module.
pub fn loadAt(hInstance: usize, index: usize, size: u16) ?usize {
    const module = kernel32_state.moduleForInstance(hInstance) orelse return null;
    return fromGroup(module.getResourceAt(RT_GROUP_ICON, index) orelse return null, hInstance, size);
}

pub fn countOf(hInstance: usize) usize {
    const module = kernel32_state.moduleForInstance(hInstance) orelse return 0;
    return module.countResources(RT_GROUP_ICON);
}

const RT_GROUP_ICON = 14;

fn fromGroup(group: []const u8, hInstance: usize, size: u16) ?usize {
    const RT_ICON = 3;
    const entry = icon_parser.groupImage(group, size) orelse return null;
    const data = resource.find(RT_ICON, hInstance, std.mem.readInt(u16, entry[12..14], .little), false) orelse return null;
    mutex.lock();
    defer mutex.unlock();
    for (table[0..count], 0..) |*known, i| if (known.source == @intFromPtr(data.ptr)) return first_handle + i;
    if (count == table.len) return null;
    const image = (icon_parser.decodeImage(runtime.gpa(), data) catch return null) orelse return null;
    table[count] = .{ .source = @intFromPtr(data.ptr), .image = image, .group = group, .instance = hInstance };
    count += 1;
    return first_handle + count - 1;
}

/// The icon of square RGBA pixels, which must stay. Null when the table is full.
pub fn ofPixels(side: u16, rgba: []u8) ?usize {
    return ofImage(.{ .width = side, .height = side, .rgba = rgba });
}

/// The same for an image of any size.
pub fn ofImage(image: icon_parser.Image) ?usize {
    mutex.lock();
    defer mutex.unlock();
    for (table[0..count], 0..) |*known, i| if (known.source == @intFromPtr(image.rgba.ptr)) return first_handle + i;
    if (count == table.len) return null;
    table[count] = .{ .source = @intFromPtr(image.rgba.ptr), .image = image };
    count += 1;
    return first_handle + count - 1;
}

/// The same icon in the size of a caption, or 0.
pub fn smaller(handle: usize) usize {
    const entry = blk: {
        mutex.lock();
        defer mutex.unlock();
        const i = handle -% first_handle;
        break :blk if (i < count) table[i] else return 0;
    };
    return if (entry.group.len == 0) 0 else fromGroup(entry.group, entry.instance, 16) orelse 0;
}

/// The pixels of an icon or a cursor, which are never freed or changed.
pub fn imageOf(handle: usize) ?icon_parser.Image {
    {
        mutex.lock();
        defer mutex.unlock();
        const i = handle -% first_handle;
        if (i < count) return table[i].image;
    }
    return @import("cursor.zig").imageOf(handle);
}

/// Draws an icon `width` by `height` pixels large, 0 for its own size.
fn paint(to: *const surface.Surface, x: i32, y: i32, image: icon_parser.Image, width: i32, height: i32) void {
    const w = if (width > 0) @min(width, 1024) else image.width;
    const h = if (height > 0) @min(height, 1024) else image.height;
    for (0..@intCast(h)) |row| {
        for (0..@intCast(w)) |column| {
            const from = (row * image.height / @as(usize, @intCast(h)) * image.width + column * image.width / @as(usize, @intCast(w))) * 4;
            const pixel = image.rgba[from..][0..4];
            const at_x = x +| @as(i32, @intCast(column));
            const at_y = y +| @as(i32, @intCast(row));
            if (pixel[3] == 0) continue;
            const under: [4]u8 = @bitCast(to.getPixel(at_x, at_y)); // COLORREF: red first
            var mixed: [4]u8 = .{ 0, 0, 0, 0 };
            for (mixed[0..3], pixel[0..3], under[0..3]) |*out, over, below| {
                out.* = @intCast((@as(u32, over) * pixel[3] + @as(u32, below) * (255 - @as(u32, pixel[3]))) / 255);
            }
            to.setPixel(at_x, at_y, @bitCast(mixed));
        }
    }
}

fn draw(hdc: usize, x: i32, y: i32, handle: usize, width: i32, height: i32) i32 {
    if (trace.enable_tracing) trace.print("USER32: DrawIcon({x}, {d}, {d}, {x}, {d}x{d})\n", .{ hdc, x, y, handle, width, height });
    return drawImage(hdc, x, y, imageOf(handle) orelse return 0, width, height);
}

/// Draws pixels as an icon is drawn. 0 for an unknown `hdc`.
pub fn drawImage(hdc: usize, x: i32, y: i32, image: icon_parser.Image, width: i32, height: i32) i32 {
    const fb = drawing.getFramebufferForDc(hdc) orelse return 0;
    const origin = @import("../gdi32.zig").getDcOrigin(hdc);
    paint(&fb, x +| origin.x, y +| origin.y, image, width, height);
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

/// Fully implemented
pub fn DrawIcon(hdc: usize, x: i32, y: i32, hIcon: usize) callconv(w32cc.WINAPI) i32 {
    return draw(hdc, x, y, hIcon, 0, 0);
}

/// Partially implemented: DI_NORMAL whatever `diFlags` says, and no brush.
pub fn DrawIconEx(hdc: usize, x: i32, y: i32, hIcon: usize, cx: i32, cy: i32, istep: u32, hbr: usize, diFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = istep;
    _ = hbr;
    const DI_DEFAULTSIZE = 0x0008;
    const system: i32 = if (diFlags & DI_DEFAULTSIZE != 0) 32 else 0;
    return draw(hdc, x, y, hIcon, if (cx == 0) system else cx, if (cy == 0) system else cy);
}

const SS_ICON = 0x3;
const SS_BITMAP = 0xE;
const SS_CENTERIMAGE = 0x200;

/// The picture of an icon or bitmap static, from the resource `name`. 0 for none.
pub fn named(style: u32, hInstance: usize, name: usize) usize {
    return switch (style & 0x1F) {
        SS_ICON => load(hInstance, name, false, 32) orelse 0,
        SS_BITMAP => resource.LoadBitmapA(hInstance, name),
        else => 0,
    };
}

/// The same with the title of the static, which is the name.
pub fn titled(style: u32, hInstance: usize, title: []const u8) usize {
    if (title.len == 0 or (style & 0x1F != SS_ICON and style & 0x1F != SS_BITMAP)) return 0;
    const name: [*]u8 = @ptrCast(shared.raw_alloc(256) orelse return 0);
    defer shared.raw_free(name);
    name[ansi.fromUtf8(title, name[0..255]).len] = 0;
    return named(style, hInstance, x86_memory.hostToGuest(@intFromPtr(name)));
}

/// STM_SETICON, STM_SETIMAGE, BM_SETIMAGE and BCM_SETIMAGELIST: the picture the
/// control had.
pub fn setPicture(hwnd: usize, handle: usize) usize {
    const info = user32.snapshotWindowInfo(hwnd) orelse return 0;
    const before = info.picture;
    user32.updateWindowInfo(hwnd, .picture, handle);
    if (handle == 0 and message.isButton(hwnd)) renderer.setControlPictures(info.id, 0, 0, "", "");
    @import("owner_draw.zig").invalidate(hwnd);
    return before;
}

pub fn bitmapOf(handle: usize) ?gdi_state.DibInfo {
    const object = gdi_state.copyObject(handle) orelse return null;
    return if (object.obj_type == .Bitmap) object.data.bitmap else null;
}

/// Shows the picture of a push button in the frontend: an icon, a bitmap or the first
/// image of a list. It goes there twice, as it is and disabled, over the button's face.
fn showOnButton(info: *const user32.WindowInfo) !void {
    const style: u32 = @bitCast(info.style);
    const in_list = controls.imageSize(info.picture);
    // BS_PUSHBUTTON or BS_DEFPUSHBUTTON, and BS_ICON or BS_BITMAP for BM_SETIMAGE.
    if (style & 0xF > 1 or (style & 0xC0 == 0 and in_list == null)) return;
    const icon = imageOf(info.picture);
    const bitmap = if (icon == null and in_list == null) bitmapOf(info.picture) orelse return else null;
    const width: usize = if (icon) |image| image.width else if (in_list) |size| size[0] else bitmap.?.width;
    const height: usize = if (icon) |image| image.height else if (in_list) |size| size[1] else bitmap.?.height;
    if (width == 0 or height == 0 or width > 256 or height > 256) return;

    const allocator = runtime.gpa();
    const picture = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(picture);
    if (icon) |image| {
        @memcpy(picture, image.rgba);
    } else if (in_list != null) {
        if (!controls.copyImage(info.picture, 0, picture)) return;
    } else {
        const from: surface.Surface = .ofBitmap(&bitmap.?);
        for (0..width * height) |i| {
            const color = from.getPixel(@intCast(i % width), @intCast(i / width)); // 0x00BBGGRR
            picture[i * 4 ..][0..4].* = @bitCast(color | 0xFF00_0000);
        }
    }
    const each = (width + 1) * (height + 1);
    const looks = try allocator.alloc(u8, each * 4 * 2);
    defer allocator.free(looks);
    @memset(looks, 0);
    toolbar.copyPicture(picture, width, looks[0 .. each * 4], false);
    toolbar.copyPicture(picture, width, looks[each * 4 ..], true);
    const face: [4]u8 = @bitCast(display.GetSysColor(15)); // COLOR_3DFACE
    for (0..each * 2) |i| {
        const pixel = looks[i * 4 ..][0..4].*;
        for (looks[i * 3 ..][0..3], pixel[0..3], face[0..3]) |*out, part, below| {
            out.* = @intCast((@as(u32, part) * pixel[3] + @as(u32, below) * (255 - pixel[3])) / 255);
        }
    }
    renderer.setControlPictures(info.id, @intCast(width + 1), @intCast(height + 1), looks[0 .. each * 2 * 3], "");
}

/// Shows the picture of a button or static in the frontend; that of a static in its
/// own size or, with SS_CENTERIMAGE, amid the control.
pub fn show(info: *const user32.WindowInfo) !void {
    if (message.isButton(info.hwnd)) return showOnButton(info);
    const icon = imageOf(info.picture);
    const bitmap: ?gdi_state.DibInfo = if (icon == null) bitmapOf(info.picture) else null;
    var width: i32 = if (icon) |image| image.width else if (bitmap) |dib| std.math.cast(i32, dib.width) orelse return else return;
    var height: i32 = if (icon) |image| image.height else std.math.cast(i32, bitmap.?.height) orelse return;
    var x: i32 = 0;
    var y: i32 = 0;
    if (@as(u32, @bitCast(info.style)) & SS_CENTERIMAGE != 0) if (info.rect) |rect| {
        x = @divFloor(rect.right -| rect.left -| width, 2);
        y = @divFloor(rect.bottom -| rect.top -| height, 2);
        width = rect.right -| rect.left;
        height = rect.bottom -| rect.top;
    };
    if (width <= 0 or height <= 0 or width > 2048 or height > 2048) return;

    const allocator = runtime.gpa();
    const size: usize = @intCast(width * height);
    const pixels = try allocator.alloc(u8, size * 4);
    defer allocator.free(pixels);
    const canvas: surface.Surface = .{ .buf = pixels, .w = @intCast(width), .h = @intCast(height), .is_screen = false };
    canvas.fillRect(0, 0, width, height, display.GetSysColor(15)); // COLOR_3DFACE
    if (icon) |image| {
        paint(&canvas, x, y, image, 0, 0);
    } else {
        const from: surface.Surface = .ofBitmap(&bitmap.?);
        for (0..@intCast(bitmap.?.height)) |row| for (0..@intCast(bitmap.?.width)) |column| {
            const at_x: i32 = @intCast(column);
            const at_y: i32 = @intCast(row);
            canvas.setPixel(x +| at_x, y +| at_y, from.getPixel(at_x, at_y));
        };
    }
    // The rows of the canvas are whole, so BGRA becomes RGB in place.
    for (0..size) |i| pixels[i * 3 ..][0..3].* = .{ pixels[i * 4 + 2], pixels[i * 4 + 1], pixels[i * 4] };
    renderer.setControlPictures(info.id, width, height, pixels[0 .. size * 3], "");
}

test "an icon is drawn in its own size or scaled, over what is there" {
    var pixels: [4 * 4 * 4]u8 = @splat(0);
    const to: surface.Surface = .{ .buf = &pixels, .w = 4, .h = 4, .is_screen = false };
    var rgba = [_]u8{ 10, 20, 30, 255, 1, 1, 1, 0, 200, 100, 0, 51, 4, 5, 6, 255 };
    const image: icon_parser.Image = .{ .width = 2, .height = 2, .rgba = &rgba };
    to.fillRect(0, 0, 4, 4, 0x646464);
    paint(&to, 2, 2, image, 0, 0);
    try std.testing.expectEqual([4]u32{ 0x1E140A, 0x646464, 0x506478, 0x060504 }, [4]u32{ to.getPixel(2, 2), to.getPixel(3, 2), to.getPixel(2, 3), to.getPixel(3, 3) });
    paint(&to, 0, 0, image, 4, 4);
    try std.testing.expectEqual([3]u32{ 0x1E140A, 0x646464, 0x060504 }, [3]u32{ to.getPixel(1, 1), to.getPixel(2, 0), to.getPixel(3, 3) });
    // What lies outside is left out.
    paint(&to, -1, 3, image, 0, 0);
    paint(&to, std.math.maxInt(i32), 0, image, 0, 0);
}
