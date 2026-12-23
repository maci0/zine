const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const runtime = @import("../../runtime.zig");
const kernel32_error = @import("../kernel32/error.zig");

var next_imagelist_handle: usize = 0xCC000001;

/// Live image lists, bounded. ImageList_Create handed out a bare counter
/// value and ImageList_Destroy freed nothing, so a guest create/destroy
/// loop burned handle space forever and the handle values eventually
/// collided with other fake ranges. A fixed pool makes destroy free the
/// slot; past the cap Create fails (0) instead of leaking.
const MAX_IMAGELISTS = 64;
const ImageListEntry = struct { handle: usize = 0, image_count: i32 = 0, size: [2]u32 = @splat(0), background: u32 = clr_none };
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
/// Implementation status: Partially implemented (counts the images, keeps no pixels)
pub fn ImageList_Create(cx: i32, cy: i32, flags: u32, cInitial: i32, cGrow: i32) callconv(w32cc.WINAPI) usize {
    _ = flags;
    _ = cInitial;
    _ = cGrow;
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

/// Destroys an image list, freeing its pool slot for reuse.
pub fn stub_ImageList_Destroy(himl: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMCTL32: ImageList_Destroy\n", .{});
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    if (findImageListLocked(himl)) |e| e.* = .{};
    return 1;
}

/// Appends an image and returns its index, or -1 for an unknown list. The pixels
/// are not kept. ImageList_AddMasked takes a colour in place of `hbmMask`.
/// Implementation status: Partially implemented
pub fn stub_ImageList_Add(himl: usize, hbmImage: usize, hbmMask: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ hbmImage, hbmMask };
    if (trace.enable_tracing) trace.print("COMCTL32: ImageList_Add\n", .{});
    imagelists_mutex.lock();
    defer imagelists_mutex.unlock();
    const e = findImageListLocked(himl) orelse return -1;
    defer e.image_count += 1;
    return e.image_count;
}

/// Replaces image `i` with an icon, or appends the icon when `i` is -1.
/// Implementation status: Partially implemented
pub fn stub_ImageList_ReplaceIcon(himl: usize, i: i32, hicon: usize) callconv(w32cc.WINAPI) i32 {
    if (i == -1) return stub_ImageList_Add(himl, hicon, 0);
    return if (i >= 0 and i < stub_ImageList_GetImageCount(himl)) i else -1;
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
    _ = .{ hwndParent, wID };
    return createStatusWindow(style, trace.c_span(lpszText));
}

/// Implementation status: Partially implemented (reports the control to the UI renderer)
pub fn CreateStatusWindowW(style: u32, lpszText: usize, hwndParent: usize, wID: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ hwndParent, wID };
    var buf: [1024]u8 = undefined;
    return createStatusWindow(style, @import("../../text_utils.zig").wideToUtf8(trace.c_span_w(lpszText), &buf));
}

fn createStatusWindow(style: u32, text: []const u8) usize {
    const hwnd = @atomicRmw(usize, &next_comctl_hwnd, .Add, 1, .monotonic);
    if (trace.enable_tracing) trace.print("COMCTL32: CreateStatusWindow -> {x}\n", .{hwnd});
    if (@import("builtin").target.os.tag != .windows) {
        @import("../../gui/renderer.zig").addControl("msctls_statusbar32", hwnd, 0, 0, 0, 20, style, text);
        // Register the class so later SendMessage(SB_SETTEXT, …) to this hwnd
        // is dispatched as a status-bar update (not a progress-bar one).
        @import("../user32/message.zig").setControlClass(hwnd, "msctls_statusbar32");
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
