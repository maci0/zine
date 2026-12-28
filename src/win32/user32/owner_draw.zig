//! Owner-drawn buttons and statics: WM_DRAWITEM. The program paints each look of
//! the control into a bitmap, and the frontend shows those. Text goes to the
//! frontend apart from the pixels, since only that has the UI font.
//! Partially implemented: no lists, combo boxes, menus or tabs, and only where
//! `renderer.placesControls`.
const std = @import("std");
const user32 = @import("state.zig");
const message = @import("message.zig");
const display = @import("display.zig");
const renderer = @import("../../gui/renderer.zig");
const runtime = @import("../../runtime.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const gdi_state = @import("../gdi32/state.zig");
const dc = @import("../gdi32/dc.zig");
const object = @import("../gdi32/object.zig");
const surface = @import("../gdi32/surface.zig");

const WM_DRAWITEM = 0x002B;
/// Larger controls stay as the frontend draws them.
const max_side = 1024;

/// itemState of each look a button has, in the order the frontend knows them:
/// at rest, pressed, with the focus. A static has the first.
const looks = [_]u32{ 0, 0x0001 | 0x0010, 0x0010 }; // ODS_SELECTED, ODS_FOCUS
const ODS_DISABLED = 0x0004;

/// CtlType of a control its parent draws, null for any other.
fn drawnType(info: *const user32.WindowInfo) ?u32 {
    const style: u32 = @bitCast(info.style);
    var buf: [64]u8 = undefined;
    const class = message.copyControlClass(info.hwnd, &buf) orelse return null;
    if (std.ascii.eqlIgnoreCase(class, "Button") and style & 0xF == 0xB) return 4; // BS_OWNERDRAW, ODT_BUTTON
    if (std.ascii.eqlIgnoreCase(class, "Static") and style & 0x1F == 0xD) return 5; // SS_OWNERDRAW, ODT_STATIC
    return null;
}

/// Shows the picture of a static or button again. A control that the program draws, or whose
/// rows it gives when asked, follows when it next takes a message. Any thread.
pub fn invalidate(hwnd: usize) void {
    if (!renderer.placesControls()) return;
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    if (info.picture != 0) return @import("icon.zig").show(&info) catch |err| @import("../../log.zig").warn("USER32: picture of control {x}: {t}", .{ hwnd, err });
    if (drawnType(&info) == null) return message.invalidateRows(hwnd);
    user32.updateWindowInfo(hwnd, .undrawn, true);
    user32.postMessageOnce(info.parent, WM_DRAWITEM, 0, 0);
}

/// Whether `msg` is that of `invalidate`; draws the controls it was for. No guest
/// posts this message: it carries a pointer.
pub fn take(msg: *const user32.MSG) bool {
    if (msg.message != WM_DRAWITEM or msg.lParam != 0) return false;
    drawPending(msg.hwnd);
    return true;
}

/// Draws what was invalidated in `parent`, or in every window. Guest threads only.
pub fn drawPending(parent: ?usize) void {
    const infos = user32.snapshotAllWindowInfo();
    for (infos.entries[0..infos.count]) |*info| {
        if (!info.undrawn or info.parent != parent orelse info.parent) continue;
        user32.updateWindowInfo(info.hwnd, .undrawn, false);
        draw(info) catch |err| @import("../../log.zig").warn("USER32: owner-drawn control {x}: {t}", .{ info.hwnd, err });
    }
}

fn draw(info: *const user32.WindowInfo) !void {
    const kind = drawnType(info) orelse return;
    const proc = user32.windowProcOf(info.parent);
    const rect = info.rect orelse return;
    // WS_EX_CLIENTEDGE and WS_EX_STATICEDGE, which the frontend draws.
    const edge: i32 = if (info.exstyle & 0x200 != 0) 2 else @intFromBool(info.exstyle & 0x20000 != 0);
    const width = rect.right -| rect.left -| 2 * edge;
    const height = rect.bottom -| rect.top -| 2 * edge;
    if (proc == 0 or width <= 0 or height <= 0 or width > max_side or height > max_side) return;

    const hdc = dc.CreateCompatibleDC(0);
    if (hdc == 0) return error.OutOfDeviceContexts;
    defer _ = dc.stub_DeleteDC(hdc);
    const bitmap = object.CreateCompatibleBitmap(hdc, width, height);
    if (bitmap == 0) return error.OutOfBitmaps;
    defer _ = object.stub_DeleteObject(bitmap);
    const old_bitmap = object.SelectObject(hdc, bitmap);
    defer _ = object.SelectObject(hdc, old_bitmap);
    const dib = gdi_state.getDcDibCopy(hdc) orelse return error.OutOfBitmaps;
    const pixels: surface.Surface = .ofBitmap(&dib);

    const item: *align(1) [12]u32 = @ptrCast(shared.raw_alloc(48) orelse return error.OutOfMemory);
    defer shared.raw_free(@ptrCast(item));

    const count: usize = if (kind == 4) looks.len else 1;
    const allocator = runtime.gpa();
    const plane = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 3;
    const rgb = try allocator.alloc(u8, plane * count);
    defer allocator.free(rgb);
    var text_buf: [2048]u8 = undefined;
    var log: gdi_state.TextLog = .{ .writer = .fixed(&text_buf) };

    const face = display.GetSysColor(15); // COLOR_3DFACE
    const disabled: u32 = if (@as(u32, @bitCast(info.style)) & 0x0800_0000 != 0) ODS_DISABLED else 0; // WS_DISABLED
    for (looks[0..count], 0..) |state, look| {
        pixels.fillRect(0, 0, width, height, face);
        log.look = look;
        {
            gdi_state.gdi_mutex.lock();
            defer gdi_state.gdi_mutex.unlock();
            const entry = gdi_state.getDc(hdc) orelse return error.OutOfDeviceContexts;
            entry.* = .{ .handle = hdc, .bitmap = bitmap, .brush = 0, .pen = 0, .font = 0, .bk_mode = 2, .bk_color = face, .text_color = 0, .rop2 = 13, .stretch_mode = 1, .text_align = 0, .map_mode = 1, .memory = true, .text_log = &log };
        }
        // DRAWITEMSTRUCT; ODA_DRAWENTIRE.
        item.* = .{ kind, @bitCast(info.ctrl_id), 0, 1, state | disabled, @truncate(info.hwnd), @truncate(hdc), 0, 0, @bitCast(width), @bitCast(height), 0 };
        var err_flag: u32 = 0;
        _ = user32.callWndProcSafe(proc, info.parent, WM_DRAWITEM, @as(u32, @bitCast(info.ctrl_id)), @bitCast(x86_memory.hostToGuest(@intFromPtr(item))), &err_flag);
        var at = plane * look;
        var y: i32 = 0;
        while (y < height) : (y += 1) {
            var x: i32 = 0;
            while (x < width) : (x += 1) {
                const color = pixels.getPixel(x, y); // 0x00BBGGRR
                rgb[at..][0..3].* = .{ @truncate(color), @truncate(color >> 8), @truncate(color >> 16) };
                at += 3;
            }
        }
    }
    renderer.setControlPictures(info.id, width, height, rgb, log.writer.buffered());
}
