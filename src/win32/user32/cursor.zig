//! Cursors: those of Windows, of resources and of a program's own pixels, and which one
//! shows. Partially implemented: files and animated cursors are not read, a handle stays
//! valid after DestroyCursor, and only the FLTK UI shows cursors.
const std = @import("std");
const user32 = @import("state.zig");
const window = @import("window.zig");
const message = @import("message.zig");
const input = @import("input.zig");
const resource = @import("resource.zig");
const icon = @import("icon.zig");
const mdi = @import("mdi.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const icon_parser = @import("../../loader/icon_parser.zig");
const renderer = @import("../../gui/renderer.zig");
const testing = std.testing;

pub const WM_SETCURSOR = 0x0020;

/// The IDC_* of Windows' own cursors, whose handles are `system_handle` and more.
const IDC_ARROW = 32512;
const IDC_IBEAM = 32513;
const IDC_WAIT = 32514;
const IDC_SIZENWSE = 32642;
const IDC_SIZENESW = 32643;
const IDC_SIZEWE = 32644;
const IDC_SIZENS = 32645;
const IDC_HAND = 32649;
const IDC_APPSTARTING = 32650;
const last_id = 32651; // IDC_HELP
const system_handle = 0x1C0C_0000;
/// The handle of the first cursor that has pixels; the others follow it.
const first_handle = 0x1C0D_0000;

pub const arrow = system_handle;

/// `source` is the address of the resource, 0 for one the program made.
const Entry = struct { source: usize, image: icon_parser.Image, hot: [2]u16 };
var table: [256]Entry = undefined;
var count: usize = 0;
var mutex: runtime.Mutex = .{};

/// The handle of the cursor that shows, 0 for none.
var current: std.atomic.Value(usize) = .init(arrow);
/// ShowCursor's count.
var shown: std.atomic.Value(i32) = .init(0);
/// Whether the window under the pointer was asked since an hourglass came.
var asked: std.atomic.Value(bool) = .init(true);

/// The cursor that comes with Windows under an IDC_* name.
fn systemCursor(name: usize) ?usize {
    return if (name >= IDC_ARROW and name <= last_id) system_handle + (name - IDC_ARROW) else null;
}

fn entryOf(handle: usize) ?Entry {
    mutex.lock();
    defer mutex.unlock();
    const i = handle -% first_handle;
    return if (i < count) table[i] else null;
}

/// The pixels of a cursor, which are never freed or changed.
pub fn imageOf(handle: usize) ?icon_parser.Image {
    return if (entryOf(handle)) |entry| entry.image else null;
}

/// Takes the pixels over. Null when the table is full.
fn add(source: usize, image: icon_parser.Image, hot: [2]u16) ?usize {
    mutex.lock();
    defer mutex.unlock();
    if (count == table.len) {
        runtime.gpa().free(image.rgba);
        return null;
    }
    table[count] = .{ .source = source, .image = image, .hot = .{ @min(hot[0], image.width - 1), @min(hot[1], image.height - 1) } };
    count += 1;
    return first_handle + count - 1;
}

/// The cursor an instance has under an id or a name; null for none.
pub fn load(hInstance: usize, name: usize, wide: bool) ?usize {
    const RT_CURSOR = 1;
    const RT_GROUP_CURSOR = 12;
    const group = resource.find(RT_GROUP_CURSOR, hInstance, name, wide) orelse return null;
    const entry = icon_parser.groupImage(group, 32) orelse return null;
    const data = resource.find(RT_CURSOR, hInstance, std.mem.readInt(u16, entry[12..14], .little), false) orelse return null;
    const known = blk: {
        mutex.lock();
        defer mutex.unlock();
        break :blk for (table[0..count], 0..) |*one, i| {
            if (one.source == @intFromPtr(data.ptr)) break first_handle + i;
        } else null;
    };
    if (known) |handle| return handle;
    const cursor = (icon_parser.decodeCursor(runtime.gpa(), data) catch return null) orelse return null;
    return add(@intFromPtr(data.ptr), cursor.image, cursor.hot);
}

/// Windows 95 has no hand among its own cursors: programs take that of WinHelp.
pub const help_viewer = "WINHLP32.exe";
fn isHelpViewer(hInstance: usize) bool {
    const environment = @import("../kernel32/state.zig").global_env orelse return false;
    return environment.getBuiltinHandle(help_viewer) == hInstance;
}

fn loadCursor(hInstance: usize, name: usize, wide: bool) usize {
    if (trace.enable_tracing) trace.print("USER32: LoadCursor(0x{X}, 0x{X})\n", .{ hInstance, name });
    if (hInstance == 0) return systemCursor(name) orelse arrow;
    if (isHelpViewer(hInstance)) return if (name == 106) systemCursor(IDC_HAND).? else arrow;
    return load(hInstance, name, wide) orelse arrow;
}

/// Partially implemented: a cursor that is not there or cannot be read is an arrow.
pub fn LoadCursorA(hInstance: usize, lpCursorName: usize) callconv(w32cc.WINAPI) usize {
    return loadCursor(hInstance, lpCursorName, false);
}

/// Partially implemented: see `LoadCursorA`.
pub fn LoadCursorW(hInstance: usize, lpCursorName: usize) callconv(w32cc.WINAPI) usize {
    return loadCursor(hInstance, lpCursorName, true);
}

/// Fully implemented
pub fn SetCursor(hCursor: usize) callconv(w32cc.WINAPI) usize {
    const before = current.swap(hCursor, .acq_rel);
    if (before != hCursor) {
        asked.store(!isHourglass(hCursor), .release);
        show();
    }
    return before;
}

/// Fully implemented
pub fn GetCursor() callconv(w32cc.WINAPI) usize {
    return current.load(.acquire);
}

/// Fully implemented
pub fn GetCursorInfo(info: usize) callconv(w32cc.WINAPI) i32 {
    const CURSORINFO = extern struct { size: u32, flags: u32, cursor: u32, x: i32, y: i32 };
    if (info == 0) return 0;
    const to: *align(1) CURSORINFO = @ptrFromInt(trace.addr(info));
    if (to.size != @sizeOf(CURSORINFO)) {
        @import("../kernel32/error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const at = input.cursor();
    to.* = .{ .size = to.size, .flags = @intFromBool(shown.load(.acquire) >= 0), .cursor = @truncate(GetCursor()), .x = at.x, .y = at.y }; // CURSOR_SHOWING
    return 1;
}

/// Fully implemented
pub fn ShowCursor(bShow: i32) callconv(w32cc.WINAPI) i32 {
    const delta: i32 = if (bShow != 0) 1 else -1;
    const before = shown.fetchAdd(delta, .acq_rel);
    const now = before +% delta;
    if (trace.enable_tracing) trace.print("USER32: ShowCursor({d}) -> {d}\n", .{ bShow, now });
    if ((before < 0) != (now < 0)) show();
    return now;
}

fn isHourglass(handle: usize) bool {
    return handle == system_handle + (IDC_WAIT - IDC_ARROW) or handle == system_handle + (IDC_APPSTARTING - IDC_ARROW);
}

/// Hands the cursor to the frontend.
fn show() void {
    const handle = if (shown.load(.acquire) < 0) 0 else current.load(.acquire);
    if (entryOf(handle)) |entry| {
        const image = entry.image;
        return renderer.setCursor(-1, .{ .width = image.width, .height = image.height, .hot = entry.hot, .rgba = image.rgba });
    }
    const id = handle -% system_handle;
    renderer.setCursor(if (handle == 0) 0 else IDC_ARROW + @as(i32, if (id <= last_id - IDC_ARROW) @intCast(id) else 0), .{});
}

// --- Which cursor a window has ---

/// WM_SETCURSOR for a message of the mouse that the program takes from its queue.
pub fn follow(msg: *const user32.MSG) void {
    const part: u32 = switch (msg.message) {
        0x0200...0x0209 => mdi.HTCLIENT, // WM_MOUSEMOVE to WM_MBUTTONDBLCLK
        0x00A0...0x00A9 => @truncate(msg.wParam), // WM_NCMOUSEMOVE to WM_NCMBUTTONDBLCLK
        else => return,
    };
    if (renderer.placesControls() and input.GetCapture() == 0) ask(msg.hwnd, part, msg.message);
}

/// A program that waits for input again has no reason to show an hourglass, unless its
/// window says so.
pub fn settle() void {
    if (asked.swap(true, .acq_rel) or !renderer.placesControls()) return;
    const at = input.position();
    const target = window.hitTestMouse(window.frontWindow(), at.x, at.y);
    ask(target.hwnd, target.part, w32.WM_MOUSEMOVE);
}

fn ask(hwnd: usize, part: u32, id: u32) void {
    const param: isize = @as(i32, @bitCast(part & 0xFFFF | id << 16));
    if (message.SendMessageA(hwnd, WM_SETCURSOR, hwnd, param) != 0) return;
    // The procedure of a dialog leaves the default to the dialog manager.
    if (@import("dialog.zig").wasDialog(hwnd)) _ = defWindowProc(hwnd, hwnd, param);
}

/// What DefWindowProc does with WM_SETCURSOR: the parent is asked first, then `under`,
/// the window with the pointer, has the cursor of its class or of the part of its frame.
pub fn defWindowProc(hwnd: usize, under: usize, lParam: isize) isize {
    const info = user32.snapshotWindowInfo(hwnd);
    if (info) |i| if (@as(u32, @bitCast(i.style)) & w32.WS_CHILD != 0 and i.parent != 0 and i.parent != hwnd) {
        if (message.SendMessageA(i.parent, WM_SETCURSOR, under, lParam) != 0) return 1;
    };
    const part: u32 = @truncate(@as(usize, @bitCast(lParam)) & 0xFFFF);
    const size: usize = switch (part) {
        mdi.HTCLIENT => {
            const own = cursorOf(under);
            if (own == 0) return 0; // The program sets it itself.
            _ = SetCursor(own);
            return 0;
        },
        10, 11 => IDC_SIZEWE, // HTLEFT, HTRIGHT
        12, 15 => IDC_SIZENS, // HTTOP, HTBOTTOM
        13, 17 => IDC_SIZENWSE, // HTTOPLEFT, HTBOTTOMRIGHT
        14, 16 => IDC_SIZENESW, // HTTOPRIGHT, HTBOTTOMLEFT
        else => IDC_ARROW,
    };
    _ = SetCursor(systemCursor(size).?);
    return @intFromBool(size != IDC_ARROW);
}

/// The cursor of the class of a window.
fn cursorOf(hwnd: usize) usize {
    const GCL_HCURSOR = -12;
    if (user32.getClassLong(hwnd, GCL_HCURSOR)) |set| return set;
    if (window.classOf(hwnd)) |entry| return entry.class.hCursor;
    var buf: [64]u8 = undefined;
    const class = message.copyControlClass(hwnd, &buf) orelse return arrow;
    return if (std.ascii.eqlIgnoreCase(class, "Edit") or std.ascii.startsWithIgnoreCase(class, "RichEdit")) systemCursor(IDC_IBEAM).? else arrow;
}

// --- Made from pixels ---

/// The bits of a CreateCursor or CreateIcon: rows of whole words, the first one on top.
const Planes = struct {
    and_bits: [*]const u8,
    xor_bits: [*]const u8,
    width: usize,

    fn bit(plane: [*]const u8, width: usize, x: usize, y: usize) bool {
        return plane[(width + 15) / 16 * 2 * y + x / 8] >> @intCast(7 - x % 8) & 1 != 0;
    }

    /// Where both have a 1 the pixels of the screen would be inverted: black stands in.
    fn pixel(self: Planes, x: usize, y: usize) [4]u8 {
        const clear, const light = .{ bit(self.and_bits, self.width, x, y), bit(self.xor_bits, self.width, x, y) };
        const shade: u8 = if (light and !clear) 255 else 0;
        return .{ shade, shade, shade, if (clear and !light) 0 else 255 };
    }
};

fn imageOfPlanes(width: i32, height: i32, and_bits: usize, xor_bits: usize) ?icon_parser.Image {
    if (width <= 0 or height <= 0 or width > 256 or height > 256 or and_bits == 0 or xor_bits == 0) return null;
    const planes: Planes = .{ .and_bits = @ptrFromInt(trace.addr(and_bits)), .xor_bits = @ptrFromInt(trace.addr(xor_bits)), .width = @intCast(width) };
    const w: usize, const h: usize = .{ @intCast(width), @intCast(height) };
    const rgba = runtime.gpa().alloc(u8, w * h * 4) catch return null;
    for (0..h) |y| for (0..w) |x| {
        rgba[(y * w + x) * 4 ..][0..4].* = planes.pixel(x, y);
    };
    return .{ .width = @intCast(w), .height = @intCast(h), .rgba = rgba };
}

/// Fully implemented
pub fn CreateCursor(hInst: usize, xHotSpot: i32, yHotSpot: i32, nWidth: i32, nHeight: i32, pvANDPlane: usize, pvXORPlane: usize) callconv(w32cc.WINAPI) usize {
    _ = hInst;
    const image = imageOfPlanes(nWidth, nHeight, pvANDPlane, pvXORPlane) orelse return 0;
    return add(0, image, .{ std.math.lossyCast(u16, xHotSpot), std.math.lossyCast(u16, yHotSpot) }) orelse 0;
}

/// Partially implemented: only of one bit per pixel.
pub fn CreateIcon(hInstance: usize, nWidth: i32, nHeight: i32, cPlanes: u32, cBitsPixel: u32, lpbANDbits: usize, lpbXORbits: usize) callconv(w32cc.WINAPI) usize {
    _ = hInstance;
    if (cPlanes & 0xFF != 1 or cBitsPixel & 0xFF != 1) return 0;
    const image = imageOfPlanes(nWidth, nHeight, lpbANDbits, lpbXORbits) orelse return 0;
    return icon.ofImage(image) orelse 0;
}

/// Partially implemented: in the size of the resource, whatever is asked for.
pub fn CreateIconFromResourceEx(presbits: usize, dwResSize: u32, fIcon: i32, dwVer: u32, cxDesired: i32, cyDesired: i32, Flags: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ dwVer, cxDesired, cyDesired, Flags };
    if (presbits == 0) return 0;
    const data = @as([*]const u8, @ptrFromInt(trace.addr(presbits)))[0..dwResSize];
    if (fIcon != 0) return icon.ofImage((icon_parser.decodeImage(runtime.gpa(), data) catch return 0) orelse return 0) orelse 0;
    const made = (icon_parser.decodeCursor(runtime.gpa(), data) catch return 0) orelse return 0;
    return add(0, made.image, made.hot) orelse 0;
}

/// Partially implemented: see `CreateIconFromResourceEx`.
pub fn CreateIconFromResource(presbits: usize, dwResSize: u32, fIcon: i32, dwVer: u32) callconv(w32cc.WINAPI) usize {
    return CreateIconFromResourceEx(presbits, dwResSize, fIcon, dwVer, 0, 0, 0);
}

/// Also CopyCursor. Fully implemented: handles stay valid, so one can stand for both.
pub fn CopyIcon(hIcon: usize) callconv(w32cc.WINAPI) usize {
    return hIcon;
}

const ICONINFO = extern struct { is_icon: i32, x: u32, y: u32, mask: u32, color: u32 };

/// Fully implemented
pub fn CreateIconIndirect(piconinfo: usize) callconv(w32cc.WINAPI) usize {
    const Surface = @import("../gdi32/surface.zig").Surface;
    if (piconinfo == 0) return 0;
    const given: *align(1) const ICONINFO = @ptrFromInt(trace.addr(piconinfo));
    const mask = icon.bitmapOf(given.mask) orelse return 0;
    const color = icon.bitmapOf(given.color);
    // Without colors the mask has a second half with them.
    const w: usize = mask.width;
    const h: usize = if (color == null) mask.height / 2 else mask.height;
    if (w == 0 or h == 0 or w > 256 or h > 256) return 0;
    const masks: Surface = .ofBitmap(&mask);
    const colors: Surface = if (color) |*bitmap| .ofBitmap(bitmap) else masks;
    const rgba = runtime.gpa().alloc(u8, w * h * 4) catch return 0;
    for (0..h) |y| for (0..w) |x| {
        const clear = masks.getPixel(@intCast(x), @intCast(y)) & 0xFFFFFF != 0;
        const pixel: [4]u8 = @bitCast(colors.getPixel(@intCast(x), @intCast(if (color == null) y + h else y))); // COLORREF
        const inverts = clear and (pixel[0] | pixel[1] | pixel[2]) != 0;
        rgba[(y * w + x) * 4 ..][0..4].* = if (inverts) .{ 0, 0, 0, 255 } else .{ pixel[0], pixel[1], pixel[2], if (clear) 0 else 255 };
    };
    const image: icon_parser.Image = .{ .width = @intCast(w), .height = @intCast(h), .rgba = rgba };
    if (given.is_icon != 0) return icon.ofImage(image) orelse 0;
    return add(0, image, .{ std.math.lossyCast(u16, given.x), std.math.lossyCast(u16, given.y) }) orelse 0;
}

/// Gives the bitmaps of an icon or cursor to the program. Partially implemented: a cursor
/// of two colors has a color bitmap too.
pub fn GetIconInfo(hIcon: usize, piconinfo: usize) callconv(w32cc.WINAPI) i32 {
    const object = @import("../gdi32/object.zig");
    const Surface = @import("../gdi32/surface.zig").Surface;
    const own = entryOf(hIcon);
    const image = if (own) |entry| entry.image else icon.imageOf(hIcon) orelse return 0;
    if (piconinfo == 0) return 0;
    const w, const h = .{ @as(i32, image.width), @as(i32, image.height) };
    const mask = object.stub_CreateBitmap(w, h, 1, 1, 0);
    const color = object.stub_CreateBitmap(w, h, 1, 32, 0);
    const made = .{ icon.bitmapOf(mask) orelse return 0, icon.bitmapOf(color) orelse return 0 };
    const masks: Surface, const colors: Surface = .{ .ofBitmap(&made[0]), .ofBitmap(&made[1]) };
    for (0..image.height) |y| for (0..image.width) |x| {
        const pixel = image.rgba[(y * image.width + x) * 4 ..][0..4];
        const clear = pixel[3] == 0;
        masks.setPixel(@intCast(x), @intCast(y), if (clear) 0xFFFFFF else 0);
        colors.setPixel(@intCast(x), @intCast(y), if (clear) 0 else @bitCast([4]u8{ pixel[0], pixel[1], pixel[2], 0 }));
    };
    const hot: [2]u32 = if (own) |entry| .{ entry.hot[0], entry.hot[1] } else .{ image.width / 2, image.height / 2 };
    @as(*align(1) ICONINFO, @ptrFromInt(trace.addr(piconinfo))).* = .{ .is_icon = @intFromBool(own == null), .x = hot[0], .y = hot[1], .mask = @truncate(mask), .color = @truncate(color) };
    return 1;
}

test "SetCursor returns the cursor before, and names one of Windows by its handle" {
    const start = GetCursor();
    defer _ = SetCursor(start);
    _ = SetCursor(arrow);
    const wait = LoadCursorA(0, IDC_WAIT);
    try testing.expectEqual(arrow, SetCursor(wait));
    try testing.expect(isHourglass(wait) and !asked.load(.acquire));
    try testing.expectEqual(wait, SetCursor(0));
    try testing.expectEqual(0, GetCursor());
    try testing.expectEqual(arrow, LoadCursorA(0, 1));
}

test "ShowCursor counts" {
    try testing.expectEqual([3]i32{ -1, 0, 1 }, [3]i32{ ShowCursor(0), ShowCursor(1), ShowCursor(1) });
    _ = ShowCursor(0);
}

test "a frame has the arrows of its sides, a client area the cursor of its class" {
    const saved = .{ user32.window_info_table, user32.window_info_count, GetCursor() };
    defer {
        user32.window_info_table, user32.window_info_count, _ = saved;
        _ = SetCursor(saved[2]);
    }
    const hwnd = 0x5C70;
    user32.window_info_table[0] = .{ .hwnd = hwnd };
    user32.window_info_count = 1;
    try testing.expectEqual(1, defWindowProc(hwnd, hwnd, 11)); // HTRIGHT
    try testing.expectEqual(systemCursor(IDC_SIZEWE).?, GetCursor());
    try testing.expectEqual(0, defWindowProc(hwnd, hwnd, 2)); // HTCAPTION
    try testing.expectEqual(arrow, GetCursor());
    message.setControlClass(hwnd, "Edit");
    defer message.releaseControlState(hwnd);
    try testing.expectEqual(0, defWindowProc(hwnd, hwnd, mdi.HTCLIENT));
    try testing.expectEqual(systemCursor(IDC_IBEAM).?, GetCursor());
}

test "the two planes of a cursor make black, white, clear and inverted pixels" {
    const planes: Planes = .{ .and_bits = &.{ 0b0011_0000, 0 }, .xor_bits = &.{ 0b0101_0000, 0 }, .width = 4 };
    const expected = [4][4]u8{ .{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 255 } };
    for (expected, 0..) |pixel, x| try testing.expectEqual(pixel, planes.pixel(x, 0));
}
