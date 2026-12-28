const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const runtime = @import("../../runtime.zig");
const kernel32_error = @import("../kernel32/error.zig");
const gdi_state = @import("../gdi32/state.zig");
const surface = @import("../gdi32/surface.zig");
const icon = @import("../user32/icon.zig");
const resource = @import("../user32/resource.zig");

var next_imagelist_handle: usize = 0xCC000001;

/// Live image lists, in a fixed pool so the handle values cannot run into other
/// fake ranges. Destroy frees the slot; past the cap Create fails (0).
const MAX_IMAGELISTS = 64;
const ImageListEntry = struct {
    handle: usize = 0,
    image_count: i32 = 0,
    size: [2]u32 = @splat(0),
    background: u32 = clr_none,
    /// RGBA, one image after another. Owned.
    pixels: std.ArrayList(u8) = .empty,

    fn imageBytes(e: *const ImageListEntry) usize {
        return @as(usize, e.size[0]) * e.size[1] * 4;
    }

    /// The pixels of image `i`, transparent ones after the last with `i` = count.
    fn image(e: *ImageListEntry, i: usize) ?[]u8 {
        const bytes = e.imageBytes();
        if (i == e.image_count) {
            @memset(e.pixels.addManyAsSlice(runtime.gpa(), bytes) catch {
                kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
                return null;
            }, 0);
            e.image_count += 1;
        }
        return if (i < e.image_count) e.pixels.items[bytes * i ..][0..bytes] else null;
    }
};
/// Larger images, and more of them, are refused.
const max_side = 256;
const max_images = 4096;
/// CLR_NONE: the images are drawn without a background.
const clr_none = 0xFFFFFFFF;
var imagelists: [MAX_IMAGELISTS]ImageListEntry = @splat(.{});
var imagelists_mutex: runtime.Mutex = .{};

fn findImageListLocked(himl: usize) ?*ImageListEntry {
    for (&imagelists) |*e| {
        if (e.handle != 0 and e.handle == himl) return e;
    }
    return null;
}

/// Creates an empty image list for images of `cx` by `cy` pixels.
/// Implementation status: Fully implemented, but for the size of the images
pub fn ImageList_Create(cx: i32, cy: i32, flags: u32, cInitial: i32, cGrow: i32) callconv(w32cc.WINAPI) usize {
    _ = flags;
    _ = cInitial;
    _ = cGrow;
    if (cx < 1 or cy < 1 or cx > max_side or cy > max_side) return 0;
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    for (&imagelists) |*e| {
        if (e.handle == 0) {
            const h = @atomicRmw(usize, &next_imagelist_handle, .Add, 1, .monotonic);
            e.* = .{ .handle = h, .size = .{ @bitCast(cx), @bitCast(cy) } };
            if (trace.enable_tracing) trace.print("COMCTL32: ImageList_Create -> 0x{x}\n", .{h});
            return h;
        }
    }
    kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
    return 0;
}

/// An image list of square images, given as RGBA one after another; 0 for no room.
pub fn fromPixels(side: u32, rgba: []const u8) usize {
    const himl = ImageList_Create(@intCast(side), @intCast(side), 0, 0, 0);
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return 0;
    e.pixels.appendSlice(runtime.gpa(), rgba) catch return 0;
    e.image_count = @intCast(rgba.len / e.imageBytes());
    return himl;
}

/// Destroys an image list, freeing its pool slot for reuse.
pub fn stub_ImageList_Destroy(himl: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMCTL32: ImageList_Destroy\n", .{});
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    if (findImageListLocked(himl)) |e| {
        e.pixels.deinit(runtime.gpa());
        e.* = .{};
    }
    return 1;
}

/// What of a bitmap is transparent: the white of a mask bitmap, or a color.
const Cut = union(enum) { mask: usize, color: u32 };

/// Appends the images side by side in a bitmap and returns the index of the first.
/// A bitmap nobody knows is one transparent image.
fn addImages(himl: usize, bitmap: usize, cut: Cut) i32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return -1;
    const first = e.image_count;
    const dib = gdi_state.findDibCopy(bitmap);
    const count = if (dib) |d| @max(d.width / e.size[0], 1) else 1;
    if (count > max_images or first > max_images - @as(i32, @intCast(count))) return -1;
    const source: ?surface.Surface = if (dib) |*d| .ofBitmap(d) else null;
    const mask_dib = if (cut == .mask) gdi_state.findDibCopy(cut.mask) else null;
    const mask: ?surface.Surface = if (mask_dib) |*d| .ofBitmap(d) else null;
    const clr_default = 0xFF000000;
    const key: ?u32 = if (cut == .mask) null else if (cut.color == clr_default and source != null) source.?.getPixel(0, 0) else cut.color & 0xFFFFFF;
    for (0..count) |n| {
        const out = e.image(@intCast(e.image_count)) orelse return -1;
        const from = source orelse continue;
        for (0..e.size[1]) |y| for (0..e.size[0]) |x| {
            const at_x: i32 = @intCast(n * e.size[0] + x);
            const at_y: i32 = @intCast(y);
            const color = from.getPixel(at_x, at_y); // 0x00BBGGRR, CLR_INVALID outside
            if (color > 0xFFFFFF or color == key) continue;
            if (mask) |m| if (m.getPixel(at_x, at_y) & 0xFFFFFF != 0) continue;
            out[(y * e.size[0] + x) * 4 ..][0..4].* = @bitCast(color | 0xFF000000);
        };
    }
    return first;
}

/// The size of the images, null for an unknown list.
pub fn imageSize(himl: usize) ?[2]u32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    return (findImageListLocked(himl) orelse return null).size;
}

/// Copies an image as RGBA to `out`. False when the list does not have it, or in
/// another size.
pub fn copyImage(himl: usize, index: i32, out: []u8) bool {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return false;
    if (index < 0 or index >= e.image_count or out.len != e.imageBytes()) return false;
    @memcpy(out, e.image(@intCast(index)) orelse return false);
    return true;
}

/// ImageList_Draw and ImageList_DrawEx without blends and overlays. `background` is
/// a COLORREF, CLR_NONE, or CLR_DEFAULT for that of the list.
fn drawImage(himl: usize, i: i32, hdc: usize, x: i32, y: i32, size: [2]i32, background: u32, style: u32) i32 {
    const ILD_TRANSPARENT = 1;
    const width, const height = imageSize(himl) orelse return 0;
    const rgba = runtime.gpa().alloc(u8, @as(usize, width) * height * 4) catch return 0;
    defer runtime.gpa().free(rgba);
    if (!copyImage(himl, i, rgba)) return 0;
    const under = if (style & ILD_TRANSPARENT != 0) clr_none else if (background == 0xFF000000) stub_ImageList_GetBkColor(himl) else background;
    if (under != clr_none) {
        const color: [4]u8 = @bitCast(under | 0xFF000000);
        var at: usize = 0;
        while (at < rgba.len) : (at += 4) if (rgba[at + 3] == 0) {
            rgba[at..][0..4].* = color;
        };
    }
    return icon.drawImage(hdc, x, y, .{ .width = @intCast(width), .height = @intCast(height), .rgba = rgba }, size[0], size[1]);
}

/// Implementation status: Partially implemented (no blends or overlays)
pub fn ImageList_Draw(himl: usize, i: i32, hdc: usize, x: i32, y: i32, style: u32) callconv(w32cc.WINAPI) i32 {
    return drawImage(himl, i, hdc, x, y, .{ 0, 0 }, 0xFF000000, style);
}

/// Implementation status: Partially implemented (no blends or overlays)
pub fn ImageList_DrawEx(himl: usize, i: i32, hdc: usize, x: i32, y: i32, dx: i32, dy: i32, background: u32, foreground: u32, style: u32) callconv(w32cc.WINAPI) i32 {
    _ = foreground;
    return drawImage(himl, i, hdc, x, y, .{ dx, dy }, background, style);
}

/// Appends the images of a bitmap and returns the index of the first, or -1 for an
/// unknown list.
/// Implementation status: Fully implemented
pub fn stub_ImageList_Add(himl: usize, hbmImage: usize, hbmMask: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMCTL32: ImageList_Add\n", .{});
    return addImages(himl, hbmImage, .{ .mask = hbmMask });
}

/// The same with a color for what is transparent, CLR_DEFAULT for that of the first pixel.
/// Implementation status: Fully implemented
pub fn addMasked(himl: usize, hbmImage: usize, crMask: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMCTL32: ImageList_AddMasked\n", .{});
    return addImages(himl, hbmImage, .{ .color = crMask });
}

/// Replaces image `i` with an icon, or appends the icon when `i` is -1. An icon
/// without pixels here is a transparent image.
/// Implementation status: Fully implemented
pub fn stub_ImageList_ReplaceIcon(himl: usize, i: i32, hicon: usize) callconv(w32cc.WINAPI) i32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return -1;
    const at = if (i == -1) e.image_count else i;
    if (at < 0 or at >= max_images or i != -1 and at >= e.image_count) return -1;
    const out = e.image(@intCast(at)) orelse return -1;
    @memset(out, 0);
    const from = icon.imageOf(hicon) orelse return at;
    for (0..e.size[1]) |y| for (0..e.size[0]) |x| {
        const pixel = y * from.height / e.size[1] * from.width + x * from.width / e.size[0];
        out[(y * e.size[0] + x) * 4 ..][0..4].* = from.rgba[pixel * 4 ..][0..4].*;
    };
    return at;
}

/// Creates a list with the images `cx` wide in a bitmap of a module, as high as it is.
/// Implementation status: Partially implemented (no files, and no icons or cursors)
pub fn ImageList_LoadImageA(hi: usize, lpbmp: usize, cx: i32, cGrow: i32, crMask: u32, uType: u32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ cGrow, uType };
    return loadImages(resource.stub_LoadImageA(hi, lpbmp, 0, 0, 0, uFlags), cx, crMask);
}

/// See `ImageList_LoadImageA`.
pub fn ImageList_LoadImageW(hi: usize, lpbmp: usize, cx: i32, cGrow: i32, crMask: u32, uType: u32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ cGrow, uType };
    return loadImages(resource.stub_LoadImageW(hi, lpbmp, 0, 0, 0, uFlags), cx, crMask);
}

/// Takes the bitmap.
fn loadImages(bitmap: usize, cx: i32, mask: u32) usize {
    defer _ = @import("../gdi32/object.zig").stub_DeleteObject(bitmap);
    const dib = gdi_state.findDibCopy(bitmap) orelse return 0;
    const height: i32 = @intCast(@min(dib.height, max_side));
    const himl = ImageList_Create(if (cx > 0) cx else height, height, 0, 0, 0);
    if (himl != 0) _ = addImages(himl, bitmap, .{ .color = mask });
    return himl;
}

/// Removes an image, or all for -1.
/// Implementation status: Fully implemented
pub fn ImageList_Remove(himl: usize, i: i32) callconv(w32cc.WINAPI) i32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return 0;
    if (i < -1 or i >= e.image_count) return 0;
    if (i == -1) {
        e.pixels.clearRetainingCapacity();
        e.image_count = 0;
        return 1;
    }
    e.pixels.replaceRangeAssumeCapacity(@as(usize, @intCast(i)) * e.imageBytes(), e.imageBytes(), &.{});
    e.image_count -= 1;
    return 1;
}

/// The icon of an image, which stays until the program ends; 0 for none.
/// Implementation status: Partially implemented (square images; the style is ignored)
pub fn ImageList_GetIcon(himl: usize, i: i32, flags: u32) callconv(w32cc.WINAPI) usize {
    _ = flags;
    const width, const height = imageSize(himl) orelse return 0;
    if (width != height) return 0;
    const allocator = std.heap.page_allocator;
    const rgba = allocator.alloc(u8, @as(usize, width) * height * 4) catch return 0;
    if (copyImage(himl, i, rgba)) if (icon.ofPixels(@intCast(width), rgba)) |handle| return handle;
    allocator.free(rgba);
    return 0;
}

/// The client area less the visible bars that `lpInfo` lists: pairs of a number that is
/// not zero and the id of a control, up to a zero. The first pair is the menu's.
/// Implementation status: Fully implemented
pub fn GetEffectiveClientRect(hWnd: usize, lprc: usize, lpInfo: usize) callconv(w32cc.WINAPI) void {
    const window = @import("../user32/window.zig");
    const user32 = @import("../user32/state.zig");
    if (lprc == 0) return;
    const area: *align(1) user32.RECT = @ptrFromInt(trace.addr(lprc));
    _ = window.stub_GetClientRect(hWnd, area);
    if (lpInfo == 0) return;
    const pairs: [*]align(1) const [2]i32 = @ptrFromInt(trace.addr(lpInfo));
    for (1..64) |n| {
        if (pairs[n][0] == 0) return;
        const info = user32.snapshotWindowInfo(user32.childWithId(hWnd, pairs[n][1])) orelse continue;
        const bar = info.rect orelse continue;
        if (@as(u32, @bitCast(info.style)) & user32.WS_VISIBLE == 0) continue;
        if (bar.top <= area.top) area.top = @max(area.top, bar.bottom) else area.bottom = @min(area.bottom, bar.top);
    }
}

/// Retrieves the number of images in an image list.
pub fn stub_ImageList_GetImageCount(himl: usize) callconv(w32cc.WINAPI) i32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return 0;
    return e.image_count;
}

var next_comctl_hwnd: usize = 0x00002000;

/// Sets the background colour and returns the previous one.
/// Implementation status: Partially implemented (nothing is drawn)
pub fn stub_ImageList_SetBkColor(himl: usize, clrBk: u32) callconv(w32cc.WINAPI) u32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return clr_none;
    defer e.background = clrBk;
    return e.background;
}

pub fn stub_ImageList_GetBkColor(himl: usize) callconv(w32cc.WINAPI) u32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    return (findImageListLocked(himl) orelse return clr_none).background;
}

/// The size that ImageList_Create was given.
pub fn ImageList_GetIconSize(himl: usize, cx: usize, cy: usize) callconv(w32cc.WINAPI) i32 {
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return 0;
    if (cx != 0) trace.writeGuestPtr(cx, e.size[0]);
    if (cy != 0) trace.writeGuestPtr(cy, e.size[1]);
    return 1;
}

/// Creates a status window.
/// Implementation status: Partially implemented (reports the control to the UI renderer)
pub fn CreateStatusWindowA(style: u32, lpszText: usize, hwndParent: usize, wID: u32) callconv(w32cc.WINAPI) usize {
    _ = wID;
    return createStatusWindow(style, trace.c_span(lpszText), hwndParent);
}

/// Implementation status: Partially implemented (reports the control to the UI renderer)
pub fn CreateStatusWindowW(style: u32, lpszText: usize, hwndParent: usize, wID: u32) callconv(w32cc.WINAPI) usize {
    _ = wID;
    var buf: [1024]u8 = undefined;
    return createStatusWindow(style, @import("../../text_utils.zig").wideToUtf8(trace.c_span_w(lpszText), &buf), hwndParent);
}

fn createStatusWindow(style: u32, text: []const u8, parent: usize) usize {
    const hwnd = @atomicRmw(usize, &next_comctl_hwnd, .Add, 1, .monotonic);
    if (trace.enable_tracing) trace.print("COMCTL32: CreateStatusWindow -> {x}\n", .{hwnd});
    if (@import("builtin").target.os.tag != .windows) {
        const user32 = @import("../user32/state.zig");
        {
            // ShowWindow and DestroyWindow look for it here.
            user32.window_info_mutex.lock();
            defer user32.window_info_mutex.unlock();
            if (user32.getWindowInfoLocked(hwnd)) |info| info.* = .{ .hwnd = hwnd, .id = @intCast(hwnd), .style = @bitCast(style | @import("../constants.zig").WS_CHILD), .parent = parent, .rect = std.mem.zeroes(user32.RECT) };
        }
        @import("../../gui/renderer.zig").addControl(false, "msctls_statusbar32", hwnd, 0, 0, 0, 20, style, 0, text);
        // Register the class so later SendMessage(SB_SETTEXT, …) to this hwnd
        // is dispatched as a status-bar update (not a progress-bar one).
        @import("../user32/message.zig").setControlClass(hwnd, "msctls_statusbar32");
        @import("../user32/window.zig").dockStatusBar(hwnd);
    }
    return hwnd;
}

test "ImageList create/destroy cycle recycles its pool slot" {
    const first = ImageList_Create(16, 16, 0, 1, 1);
    try std.testing.expect(first != 0);
    // Add appends and reports the new index; count tracks it.
    try std.testing.expectEqual(@as(i32, 0), stub_ImageList_Add(first, 0, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_ImageList_Add(first, 0, 0));
    try std.testing.expectEqual(@as(i32, 2), stub_ImageList_GetImageCount(first));
    // Destroy frees the slot: many create/destroy cycles stay bounded.
    for (0..128) |_| {
        const h = ImageList_Create(16, 16, 0, 1, 1);
        try std.testing.expect(h != 0);
        try std.testing.expectEqual(@as(i32, 1), stub_ImageList_Destroy(h));
    }
    try std.testing.expectEqual(@as(i32, 1), stub_ImageList_Destroy(first));
    try std.testing.expectEqual(@as(i32, 0), stub_ImageList_GetImageCount(first));
}

test "an image list keeps its size, colour and appended icons" {
    const list = ImageList_Create(32, 24, 0, 1, 1);
    defer _ = stub_ImageList_Destroy(list);
    var size: [2]u32 = @splat(0);
    try std.testing.expectEqual(1, ImageList_GetIconSize(list, @intFromPtr(&size[0]), @intFromPtr(&size[1])));
    try std.testing.expectEqual([2]u32{ 32, 24 }, size);
    try std.testing.expectEqual(0, ImageList_GetIconSize(0, 0, 0));
    try std.testing.expectEqual(clr_none, stub_ImageList_SetBkColor(list, 0x102030));
    try std.testing.expectEqual(0x102030, stub_ImageList_GetBkColor(list));
    try std.testing.expectEqual(-1, stub_ImageList_ReplaceIcon(list, 0, 1));
    try std.testing.expectEqual(0, stub_ImageList_ReplaceIcon(list, -1, 1));
    try std.testing.expectEqual(1, stub_ImageList_ReplaceIcon(list, -1, 1));
    try std.testing.expectEqual(0, stub_ImageList_ReplaceIcon(list, 0, 1));
    try std.testing.expectEqual(2, stub_ImageList_GetImageCount(list));
}

test "an image list cuts a bitmap into images and leaves the masked color out" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const testing = std.testing;
    // Two images of 2 by 1: red and the key color, then blue and white.
    var pixels = [_]u32{ 0xFF0000, 0x00FF00, 0x0000FF, 0xFFFFFF }; // 0x00RRGGBB
    const bitmap = 0x5E01;
    try testing.expect(gdi_state.registerDib(bitmap, @intFromPtr(&pixels), 4, 1, 32, 0, false));
    defer _ = gdi_state.unregisterObject(bitmap);
    const list = ImageList_Create(2, 1, 0, 0, 0);
    defer _ = stub_ImageList_Destroy(list);
    try testing.expectEqual([2]i32{ 0, 2 }, [2]i32{ addMasked(list, bitmap, 0x00FF00), stub_ImageList_GetImageCount(list) });
    var image: [8]u8 = undefined;
    try testing.expect(copyImage(list, 0, &image));
    try testing.expectEqual([8]u8{ 255, 0, 0, 255, 0, 0, 0, 0 }, image);
    try testing.expect(copyImage(list, 1, &image));
    try testing.expectEqual([8]u8{ 0, 0, 255, 255, 255, 255, 255, 255 }, image);
    try testing.expect(!copyImage(list, 2, &image) and !copyImage(list, -1, &image) and !copyImage(list, 0, image[0..4]));
    try testing.expectEqual(0, ImageList_Create(0, 16, 0, 0, 0));
    // CLR_DEFAULT: the color of the first pixel.
    try testing.expectEqual(2, addMasked(list, bitmap, 0xFF000000));
    try testing.expect(copyImage(list, 2, &image));
    try testing.expectEqual([8]u8{ 0, 0, 0, 0, 0, 255, 0, 255 }, image);
}
