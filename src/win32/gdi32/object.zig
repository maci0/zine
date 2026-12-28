//! GDI object management (brushes, pens, fonts, bitmaps).
const std = @import("std");
const trace = @import("../../trace.zig");
const state = @import("state.zig");
const kernel32_error = @import("../kernel32/error.zig");
const text_utils = @import("../../text_utils.zig");
const ansi = @import("../../ansi.zig");

const ERROR_NOT_ENOUGH_MEMORY = 8;
const log = @import("../../log.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const surface = @import("surface.zig");

/// NULL for an object creation that found the table full, with the API named
/// and the limit reported: a handle that no lookup resolves is worse for the
/// guest than a plain failure it can check.
fn nullGdiObject(api: []const u8) usize {
    log.err("GDI32: {s}: cannot create the object, the {d}-entry GDI object table is full", .{ api, state.gdi_objects.len });
    kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
    return 0;
}

/// Registers a new object and returns its handle, or NULL on a full table.
fn createObject(api: []const u8, obj_type: state.ObjectType, data: @FieldType(state.GdiObject, "data")) usize {
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = obj_type, .data = data })) return nullGdiObject(api);
    return handle;
}

/// Stores the guest's face name (up to 32 bytes, NUL-terminated if shorter).
fn setFaceName(fd: *state.FontData, face: *const [32]u8) void {
    const len = std.mem.findScalar(u8, face, 0) orelse 32;
    const stored = text_utils.truncateUtf8(face[0..len], 31);
    @memcpy(fd.face_name[0..stored.len], stored);
    fd.face_len = @intCast(stored.len);
}

/// Stores the guest's wide face name, up to 32 units, as CP1252.
fn setWideFaceName(fd: *state.FontData, face: [*]align(1) const u16) void {
    var wide: [32]u16 = undefined;
    var len: usize = 0;
    while (len < wide.len and face[len] != 0) : (len += 1) wide[len] = face[len];
    fd.face_len = @intCast(ansi.wideToAnsi(wide[0..len], fd.face_name[0..31]).len);
}

/// Retrieve a handle to one of the stock GDI objects.
/// Implementation status: Partially implemented
pub fn GetStockObject(fnObject: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: GetStockObject({d})\n", .{fnObject});
    const handle = 0x0B0B0000 | @as(usize, @intCast(@as(u32, @bitCast(fnObject)) & 0xFF));

    // Lazy registration of stock objects
    if (state.copyObject(handle) == null) {
        const stock = state.stockObject(fnObject, handle) orelse return 0;
        if (!state.registerObject(stock)) return nullGdiObject("GetStockObject");
    }
    return handle;
}

/// Select an object into the specified device context (DC).
/// Implementation status: Partially implemented
pub fn SelectObject(hdc: usize, h: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: SelectObject(dc=0x{x}, obj=0x{x})\n", .{ hdc, h });
    // Win32 returns the object that was previously selected, and NULL when
    // nothing was selected (or the object could not be selected). Returning
    // the requested handle on failure would make a guest's
    // `SelectObject(hdc, bad)` check pass and its `DeleteObject(old)` free a
    // live object.
    const obj = state.copyObject(h) orelse return 0;
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    const dc = state.getDc(hdc) orelse return 0;
    const selected: *usize = switch (obj.obj_type) {
        .Bitmap => &dc.bitmap,
        .Brush => &dc.brush,
        .Pen => &dc.pen,
        .Font => &dc.font,
        // Palette/Region cannot be selected into a DC.
        .Palette, .Region => return 0,
    };
    const old = selected.*;
    selected.* = h;
    return old;
}

/// Deletes a GDI object, releasing its pixel buffer when zine allocated one.
/// Without this, every CreateCompatibleBitmap/CreateDIBSection cycle would leak
/// the full bitmap (up to megabytes) until process exit, which is once per
/// frame in an app that redraws through memory bitmaps.
pub fn stub_DeleteObject(h: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: DeleteObject(0x{x})\n", .{h});
    // Unregister first, free second: freeing while the entry still
    // resolves lets a concurrent draw (BitBlt/TextOut on another guest
    // thread) copy the DibInfo out and write into freed memory. Once
    // unregistered, no new copy can obtain the buffer; a copy already
    // taken still races, but the window shrinks to in-flight draws only.
    // Stock objects may be "deleted" legally; GetStockObject re-registers
    // them lazily on next use.
    if (state.unregisterObjectCopy(h)) |obj| {
        if (obj.data == .region) @import("region.zig").allocator.free(obj.data.region);
        if (obj.data == .brush) if (obj.data.brush.pixels) |pixels| std.heap.page_allocator.destroy(pixels);
        if (obj.obj_type == .Bitmap and obj.data.bitmap.owned and obj.data.bitmap.alloc_len > 0) {
            const dib = obj.data.bitmap;
            const buf: [*]u8 = @ptrFromInt(dib.buffer);
            if (dib.section) shared.raw_free(buf) else std.heap.page_allocator.free(buf[0..dib.alloc_len]);
        }
    }
    return 1;
}

/// Create a logical brush that has the specified solid color.
/// Implementation status: Fully implemented
pub fn CreateSolidBrush(crColor: u32) callconv(w32cc.WINAPI) usize {
    return createObject("CreateSolidBrush", .Brush, .{ .brush = .{ .color = crColor, .style = 0 } });
}

/// The rows of a hatch, HS_HORIZONTAL (0) to HS_DIAGCROSS (5).
fn hatched(color: u32, hatch: usize) state.BrushData {
    const rows = [6][8]u8{
        .{ 0, 0, 0, 0xFF, 0, 0, 0, 0 },
        @splat(0x08),
        .{ 0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01 },
        .{ 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80 },
        .{ 0x08, 0x08, 0x08, 0xFF, 0x08, 0x08, 0x08, 0x08 },
        .{ 0x81, 0x42, 0x24, 0x18, 0x18, 0x24, 0x42, 0x81 },
    };
    return .{ .color = color, .style = if (hatch < rows.len) 2 else 0, .bits = if (hatch < rows.len) rows[hatch] else @splat(0) };
}

/// Implementation status: Fully implemented
pub fn CreateHatchBrush(iHatch: i32, color: u32) callconv(w32cc.WINAPI) usize {
    return createObject("CreateHatchBrush", .Brush, .{ .brush = hatched(color, std.math.cast(usize, iHatch) orelse 6) });
}

/// The brush that repeats the corner of a surface, null when that has no pixels.
fn patternOf(from: *const surface.Surface, mono: bool) ?state.BrushData {
    if (from.w == 0 or from.h == 0) return null;
    // One smaller than 8x8 repeats itself.
    var brush: state.BrushData = .{ .color = 0x808080, .style = 3 };
    var pixels: [64]u32 = undefined;
    for (&pixels, 0..) |*pixel, i| {
        pixel.* = from.getPixel(@intCast(i % 8 % from.w), @intCast(i / 8 % from.h));
        if (mono and pixel.* != 0) brush.bits[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    }
    if (mono) return brush;
    const kept = std.heap.page_allocator.create([64]u32) catch return null;
    kept.* = pixels;
    brush.pixels = kept;
    brush.color = pixels[0];
    return brush;
}

/// Implementation status: Partially implemented (the first 8x8 pixels of a larger bitmap)
pub fn CreatePatternBrush(hbm: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: CreatePatternBrush(0x{x})\n", .{hbm});
    const bitmap = state.findDibCopy(hbm) orelse return 0;
    const brush = patternOf(&.ofBitmap(&bitmap), bitmap.bpp == 1 and bitmap.palette == 0) orelse return 0;
    return createBrush("CreatePatternBrush", brush);
}

/// A brush of the pixels of a DIB that follow its header.
/// Implementation status: Partially implemented (as CreatePatternBrush; no palette-index color table)
pub fn CreateDIBPatternBrushPt(lpPackedDIB: usize, iUsage: u32) callconv(w32cc.WINAPI) usize {
    _ = iUsage;
    if (lpPackedDIB == 0) return 0;
    const bmi = trace.addr(lpPackedDIB);
    const hdr = surface.readHeader(bmi);
    const bits = bmi + surface.bitsOffset(&hdr);
    var dib: @import("drawing.zig").DibSource = .{};
    defer dib.deinit();
    if (!dib.open(bits, bmi, null)) return 0;
    return createBrush("CreateDIBPatternBrushPt", patternOf(&dib.surface, false) orelse return 0);
}

fn createBrush(api: []const u8, brush: state.BrushData) usize {
    const handle = createObject(api, .Brush, .{ .brush = brush });
    if (handle == 0) if (brush.pixels) |pixels| std.heap.page_allocator.destroy(pixels);
    return handle;
}

test "DeleteObject removes entries so create/delete cycles stay bounded" {
    // Snapshot and restore the shared table around the test.
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }

    state.gdi_object_count = 0;

    for (0..state.gdi_objects.len) |i| {
        _ = CreateSolidBrush(@intCast(i));
    }
    try std.testing.expectEqual(state.gdi_objects.len, state.gdi_object_count);

    // Delete every object; each delete must free a slot.
    while (state.gdi_object_count > 0) {
        const h = state.gdi_objects[0].handle;
        _ = stub_DeleteObject(h);
    }
    try std.testing.expectEqual(@as(usize, 0), state.gdi_object_count);
}

test "region handles are registered so DeleteObject frees their slot" {
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }
    state.gdi_object_count = 0;
    for (0..8) |_| {
        const h = @import("clipping.zig").CreateRectRgn(0, 0, 1, 1);
        try std.testing.expect(h != 0);
        try std.testing.expectEqual(@as(i32, 1), stub_DeleteObject(h));
    }
    try std.testing.expectEqual(@as(usize, 0), state.gdi_object_count);
    for (0..state.gdi_objects.len) |i| {
        _ = CreateSolidBrush(@intCast(i));
    }
    try std.testing.expectEqual(@as(usize, 0), @import("clipping.zig").CreateRectRgn(0, 0, 1, 1));
}

test "GetObjectType reports the OBJ_ constant for each registered type" {
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }
    state.gdi_object_count = 0;
    const brush = CreateSolidBrush(0x00FF0000);
    try std.testing.expectEqual(@as(u32, 2), GetObjectType(brush)); // OBJ_BRUSH
    const pen = CreatePen(0, 1, 0);
    try std.testing.expectEqual(@as(u32, 1), GetObjectType(pen)); // OBJ_PEN
    const pal = stub_CreatePalette(0);
    try std.testing.expectEqual(@as(u32, 5), GetObjectType(pal)); // OBJ_PAL
    const rgn = @import("clipping.zig").CreateRectRgn(0, 0, 1, 1);
    try std.testing.expectEqual(@as(u32, 8), GetObjectType(rgn)); // OBJ_REGION
    try std.testing.expectEqual(@as(u32, 0), GetObjectType(0xDEADBEEF));
}

test "GetStockObject maps each wingdi index to its documented type" {
    // 10..14 and 16..17 are fonts; 15 (DEFAULT_PALETTE) is OBJ_PAL, not a
    // font; 9 is unassigned and must fail rather than hand out a handle.
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }
    state.gdi_object_count = 0;
    try std.testing.expectEqual(@as(u32, 2), GetObjectType(GetStockObject(5))); // NULL_BRUSH -> OBJ_BRUSH
    try std.testing.expectEqual(@as(u32, 1), GetObjectType(GetStockObject(8))); // NULL_PEN -> OBJ_PEN
    try std.testing.expectEqual(@as(u32, 6), GetObjectType(GetStockObject(10))); // OEM_FIXED_FONT -> OBJ_FONT
    try std.testing.expectEqual(@as(u32, 5), GetObjectType(GetStockObject(15))); // DEFAULT_PALETTE -> OBJ_PAL
    try std.testing.expectEqual(@as(u32, 6), GetObjectType(GetStockObject(17))); // DEFAULT_GUI_FONT -> OBJ_FONT
    try std.testing.expectEqual(@as(usize, 0), GetStockObject(9));
}

test "DeleteObject frees owned DIB buffers but not caller-owned ones" {
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }
    state.gdi_object_count = 0;

    // Owned registration: DeleteObject must release the allocation.
    const bytes = 64 * 64 * 4;
    const buf = try std.heap.page_allocator.alloc(u8, bytes);
    errdefer std.heap.page_allocator.free(buf);
    const h = state.nextHandle();
    try std.testing.expect(state.registerDib(h, @intFromPtr(buf.ptr), 64, 64, 32, bytes, true));
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteObject(h));
    // findObject must not return the deleted handle.
    try std.testing.expect(state.findObject(h) == null);

    // Caller-owned (stack/static) registrations must never be freed.
    var stack_px = @as([4]u32, @splat(0));
    const h2 = state.nextHandle();
    _ = state.registerDib(h2, @intFromPtr(&stack_px), 2, 2, 32, 0, false);
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteObject(h2));
    stack_px[0] = 0xDEADBEEF; // still writable, not dangling
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), stack_px[0]);
}

/// Create a logical pen with the specified style, width, and color.
/// Implementation status: Partially implemented
pub fn CreatePen(iStyle: i32, cWidth: i32, crColor: u32) callconv(w32cc.WINAPI) usize {
    return createObject("CreatePen", .Pen, .{ .pen = .{ .color = crColor, .width = cWidth, .style = iStyle } });
}

/// Create a logical font from a LOGFONT structure.
/// Implementation status: Partially implemented (stores height, weight, face name for metrics)
pub fn CreateFontIndirectA(lplf: ?*align(1) const w32.LOGFONTA) callconv(w32cc.WINAPI) usize {
    var fd = logFontData(lplf);
    if (lplf) |font| setFaceName(&fd, &font.lfFaceName);
    return createLogFont("CreateFontIndirectA", fd);
}

/// Stub: acknowledges an in-memory font resource and returns a non-zero handle.
/// Implementation status: Stub
pub fn AddFontMemResourceEx(pbFont: ?*const anyopaque, cbSize: u32, _: ?*const anyopaque, pcFonts: ?*align(1) u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: AddFontMemResourceEx(cbSize={d})\n", .{cbSize});
    if (pbFont == null or cbSize == 0) return 0;
    if (pcFonts) |out| out.* = 1;
    return state.nextHandle();
}

/// Stub: acknowledges removal of an in-memory font resource handle.
/// Implementation status: Stub
pub fn RemoveFontMemResourceEx(fh: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: RemoveFontMemResourceEx(fh={x})\n", .{fh});
    return if (fh != 0) 1 else 0;
}

/// CreateFontIndirectA for a LOGFONTW, which has the same fields up to the
/// face name of 32 wide characters.
pub fn CreateFontIndirectW(lplf: ?*align(1) const w32.LOGFONTA) callconv(w32cc.WINAPI) usize {
    var fd = logFontData(lplf);
    if (lplf) |font| setWideFaceName(&fd, @ptrCast(&font.lfFaceName));
    return createLogFont("CreateFontIndirectW", fd);
}

fn logFontData(lplf: ?*align(1) const w32.LOGFONTA) state.FontData {
    // Delphi can place LOGFONT in a packed record, so field reads must allow byte alignment.
    const font = lplf orelse return .{};
    return .{
        .height = font.lfHeight,
        .width = font.lfWidth,
        .weight = font.lfWeight,
        .italic = font.lfItalic != 0,
        .underline = font.lfUnderline != 0,
        .strike_out = font.lfStrikeOut != 0,
        .fixed_pitch = font.lfPitchAndFamily & 3 == 1,
        .charset = font.lfCharSet,
    };
}

fn createLogFont(api: []const u8, fd: state.FontData) usize {
    if (trace.enable_tracing) trace.print("GDI32: {s}(face='{s}', h={d})\n", .{ api, fd.face_name[0..fd.face_len], fd.height });
    return createObject(api, .Font, .{ .font = fd });
}

/// Registers a black bitmap, of one pixel in a direction that is not positive, and
/// returns its handle and pixels; or null, with the last error set.
fn createBitmap(comptime api: []const u8, cx: i32, cy: i32, bpp: u16) ?struct { handle: usize, pixels: []u8, height: usize } {
    const w: u32 = @intCast(@max(cx, 1));
    const h: u32 = @intCast(@max(cy, 1));
    if (trace.enable_tracing) trace.print("GDI32: " ++ api ++ "({d}x{d} {d}bpp)\n", .{ w, h, bpp });
    const total = state.dibRowStride(w, bpp) * h;
    if (total > state.max_dib_bytes) {
        log.err("GDI32: " ++ api ++ "({d}x{d} {d}bpp): {d} bytes past the {d}-byte cap", .{ w, h, bpp, total, state.max_dib_bytes });
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return null;
    }
    const pixels = std.heap.page_allocator.alloc(u8, @intCast(total)) catch |err| {
        log.err("GDI32: " ++ api ++ "({d}x{d} {d}bpp): cannot allocate {d} bytes: {t}", .{ w, h, bpp, total, err });
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return null;
    };
    @memset(pixels, 0);
    const handle = state.nextHandle();
    // If the table is full the buffer would be unreachable forever.
    if (!state.registerDib(handle, @intFromPtr(pixels.ptr), w, h, bpp, pixels.len, true)) {
        std.heap.page_allocator.free(pixels);
        _ = nullGdiObject(api);
        return null;
    }
    return .{ .handle = handle, .pixels = pixels, .height = h };
}

/// Create a bitmap compatible with the device that is associated with the specified DC.
/// Implementation status: Partially implemented
pub fn CreateCompatibleBitmap(_: usize, cx: i32, cy: i32) callconv(w32cc.WINAPI) usize {
    return (createBitmap("CreateCompatibleBitmap", cx, cy, 32) orelse return 0).handle;
}

/// Create a bitmap with the specified width, height, and color format.
/// Implementation status: Partially implemented
pub fn stub_CreateBitmap(nWidth: i32, nHeight: i32, _: u32, nBitCount: u32, lpBits: usize) callconv(w32cc.WINAPI) usize {
    const bpp: u16 = @truncate(if (nBitCount == 0) @as(u32, 32) else nBitCount);
    const bitmap = createBitmap("CreateBitmap", nWidth, nHeight, bpp) orelse return 0;
    if (lpBits != 0) {
        // The caller's rows are WORD-aligned, the stored ones DWORD-aligned.
        const bits: [*]const u8 = @ptrFromInt(trace.addr(lpBits));
        const row_bytes: usize = @intCast((@as(u64, @intCast(@max(nWidth, 1))) * bpp + 15) / 16 * 2);
        for (0..bitmap.height) |y| @memcpy(bitmap.pixels[y * (bitmap.pixels.len / bitmap.height) ..][0..row_bytes], bits[y * row_bytes ..]);
    }
    return bitmap.handle;
}

/// Create a DIB that applications can write to directly.
/// Implementation status: Partially implemented (no file mapping, and an RLE or palette-index DIB is refused or drawn as RGB)
pub fn CreateDIBSection(_: usize, pbmi: usize, _: u32, ppvBits: usize, _: usize, _: u32) callconv(w32cc.WINAPI) usize {
    if (ppvBits != 0) trace.writeGuestPtr(ppvBits, 0);
    // Without a BITMAPINFO: 256x256 at 32bpp.
    var dib: state.DibInfo = .{ .handle = state.nextHandle(), .buffer = 0, .width = 256, .height = 256, .bpp = 32, .owned = true, .section = true };
    var colors: []align(1) const u32 = &.{};
    var table: [256]u32 = undefined;
    if (pbmi != 0) {
        const bmi = trace.addr(pbmi);
        const hdr = surface.readHeader(bmi);
        dib.width = @intCast(@max(hdr.biWidth, 1));
        dib.height = @intCast(@max(@abs(@as(i64, hdr.biHeight)), 1));
        dib.bpp = hdr.biBitCount;
        dib.bottom_up = hdr.biHeight > 0;
        dib.rgb565 = surface.Format.ofHeader(bmi, &hdr) == .rgb565;
        // A color table follows the header: biClrUsed entries, or all of them.
        if (dib.bpp != 0 and dib.bpp <= 8) {
            const all = @as(u32, 1) << @intCast(dib.bpp);
            const used = if (hdr.biClrUsed == 0) all else @min(hdr.biClrUsed, all);
            colors = surface.colorTable(bmi, &hdr, &table)[0..used];
        }
        if (trace.enable_tracing) trace.print("GDI32: CreateDIBSection({d}x{d} @ {d}bpp)\n", .{ dib.width, dib.height, dib.bpp });
    } else {
        if (trace.enable_tracing) trace.print("GDI32: CreateDIBSection(no BITMAPINFO)\n", .{});
    }
    // u128: a 32bpp bitmap wider than 2^30 overflows a u32 stride, and the
    // product overflows u64.
    const total = @as(u128, state.dibRowStride(dib.width, dib.bpp)) * dib.height;
    if (total > state.max_dib_bytes) {
        if (trace.enable_tracing) trace.print("GDI32: CreateDIBSection too large ({d} bytes)\n", .{total});
        return 0;
    }
    dib.alloc_len = @intCast(total);

    // The guest writes the pixels, so they come from memory it can address.
    const palette_len: usize = if (colors.len != 0) 256 * 4 else 0;
    const memory: [*]u8 = @ptrCast(shared.raw_alloc(dib.alloc_len + palette_len) orelse {
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    });
    @memset(memory[0 .. dib.alloc_len + palette_len], 0);
    dib.buffer = @intFromPtr(memory);
    if (colors.len != 0) {
        dib.palette = dib.buffer + dib.alloc_len;
        @memcpy(@as([*]align(1) u32, @ptrFromInt(dib.palette)), colors);
    }
    // A full table must not strand the allocation: report failure and free.
    if (!state.registerBitmap(dib)) {
        shared.raw_free(memory);
        return nullGdiObject("CreateDIBSection");
    }
    if (ppvBits != 0) trace.writeGuestPtr(ppvBits, x86_memory.hostToGuest(dib.buffer));
    return dib.handle;
}

/// The color table entries `[start, start + count)` of the DIB section selected
/// into `hdc`; none for any other bitmap.
fn dibColors(hdc: usize, start: u32, count: u32) []align(1) u32 {
    const dib = state.getDcDibCopy(hdc) orelse return &.{};
    if (dib.palette == 0) return &.{};
    const table = @as([*]align(1) u32, @ptrFromInt(dib.palette))[0 .. @as(usize, 1) << @intCast(dib.bpp)];
    const from = @min(start, table.len);
    return table[from..][0..@min(count, table.len - from)];
}

/// Replaces entries of the color table of the DIB section selected into a DC.
/// Implementation status: Fully implemented
pub fn SetDIBColorTable(hdc: usize, iStart: u32, cEntries: u32, prgbq: usize) callconv(w32cc.WINAPI) u32 {
    const entries = dibColors(hdc, iStart, cEntries);
    if (prgbq == 0) return 0;
    @memcpy(entries, @as([*]align(1) const u32, @ptrFromInt(trace.addr(prgbq))));
    return @intCast(entries.len);
}

/// Reads entries of the color table of the DIB section selected into a DC.
/// Implementation status: Fully implemented
pub fn GetDIBColorTable(hdc: usize, iStart: u32, cEntries: u32, prgbq: usize) callconv(w32cc.WINAPI) u32 {
    const entries = dibColors(hdc, iStart, cEntries);
    if (prgbq == 0) return 0;
    @memcpy(@as([*]align(1) u32, @ptrFromInt(trace.addr(prgbq))), entries);
    return @intCast(entries.len);
}

/// BITMAP: bmType, bmWidth, bmHeight, bmWidthBytes, WORD bmPlanes and
/// bmBitsPixel, bmBits (NULL for a device-dependent bitmap).
fn bitmapFields(dib: *const state.DibInfo) [6]u32 {
    return .{
        0,
        dib.width,
        dib.height,
        @intCast(state.dibRowStride(dib.width, dib.bpp)),
        1 | @as(u32, dib.bpp) << 16,
        if (dib.section) @truncate(x86_memory.hostToGuest(dib.buffer)) else 0,
    };
}

/// DIBSECTION, 84 bytes: what GetObject reports for a DIB section.
const DibSection = extern struct {
    dsBm: [6]u32,
    dsBmih: w32.BITMAPINFOHEADER,
    dsBitfields: [3]u32,
    dshSection: u32 = 0,
    dsOffset: u32 = 0,

    fn of(dib: *const state.DibInfo) DibSection {
        const bm = bitmapFields(dib);
        return .{
            .dsBm = bm,
            .dsBmih = .{
                .biWidth = @bitCast(dib.width),
                .biHeight = @bitCast(dib.height), // Positive for a top-down one too.
                .biBitCount = dib.bpp,
                .biCompression = if (dib.rgb565) surface.BI_BITFIELDS else surface.BI_RGB,
                .biSizeImage = @truncate(@as(u64, bm[3]) * dib.height),
                .biClrUsed = if (dib.bpp <= 8) @as(u32, 1) << @intCast(dib.bpp) else 0,
            },
            .dsBitfields = switch (dib.bpp) {
                16 => if (dib.rgb565) .{ 0xF800, 0x07E0, 0x001F } else .{ 0x7C00, 0x03E0, 0x001F },
                32 => .{ 0xFF0000, 0x00FF00, 0x0000FF },
                else => .{ 0, 0, 0 },
            },
        };
    }
};

/// Retrieve information for the specified graphics object.
/// Implementation status: Partially implemented
pub fn GetObjectA(h: usize, c: i32, pv: usize) callconv(w32cc.WINAPI) i32 {
    if (c <= 0) return 0;

    if (state.copyObject(h)) |obj| {
        const struct_size: i32 = switch (obj.obj_type) {
            .Bitmap => 24, // sizeof(BITMAP) on 32-bit
            .Brush => 12, // sizeof(LOGBRUSH)
            .Pen => 16, // sizeof(LOGPEN)
            .Font => 60, // sizeof(LOGFONT)
            // LOGPALETTE for a halftone palette: WORD version + WORD n +
            // 256 PALETTEENTRY (4 bytes each, the halftone palette size).
            // A guest that sizes its buffer from a first GetObject call would
            // take 0 as failure.
            .Palette => 4 + 256 * 4,
            .Region => 0,
        };
        if (struct_size == 0) return 0;
        if (obj.obj_type == .Bitmap and obj.data.bitmap.section and pv != 0 and c >= @sizeOf(DibSection)) {
            @as(*align(1) DibSection, @ptrFromInt(trace.addr(pv))).* = .of(&obj.data.bitmap);
            return @sizeOf(DibSection);
        }
        if (pv != 0 and c >= struct_size) {
            const ptr = @as([*]u8, @ptrFromInt(trace.addr(pv)));
            @memset(ptr[0..@intCast(@as(u32, @bitCast(c)))], 0);
            switch (obj.obj_type) {
                .Bitmap => @as(*align(1) [6]u32, @ptrCast(ptr)).* = bitmapFields(&obj.data.bitmap),
                // lbStyle, lbColor, lbHatch
                .Brush => @as(*align(1) [3]u32, @ptrCast(ptr)).* = .{ @bitCast(obj.data.brush.style), obj.data.brush.color, 0 },
                // lopnStyle, lopnWidth.x and .y, lopnColor
                .Pen => {
                    const width: u32 = @bitCast(obj.data.pen.width);
                    @as(*align(1) [4]u32, @ptrCast(ptr)).* = .{ @bitCast(obj.data.pen.style), width, width, obj.data.pen.color };
                },
                .Font => {
                    const fd = obj.data.font;
                    const lf = @as(*align(1) w32.LOGFONTA, @ptrFromInt(trace.addr(pv)));
                    lf.* = .{
                        .lfHeight = fd.height,
                        .lfWidth = fd.width,
                        .lfWeight = fd.weight,
                        .lfItalic = if (fd.italic) 1 else 0,
                        .lfCharSet = @truncate(fd.charset),
                    };
                    if (fd.face_len > 0) @memcpy(lf.lfFaceName[0..fd.face_len], fd.face_name[0..fd.face_len]);
                },
                // Palette data is not stored (objects register `.none`);
                // the buffer was zeroed above, which is the stub answer.
                // Region likewise has no stored shape; its struct_size is 0
                // above so this arm is unreachable today, but a guest-facing
                // stub must not trap if that size ever becomes non-zero.
                .Palette, .Region => {},
            }
        }
        return struct_size;
    }

    if (pv != 0) {
        @memset(@as([*]u8, @ptrFromInt(trace.addr(pv)))[0..@intCast(@as(u32, @bitCast(c)))], 0);
    }
    return 0;
}

/// GetObjectA, with a LOGFONTW for a font.
pub fn GetObjectW(h: usize, c: i32, pv: usize) callconv(w32cc.WINAPI) i32 {
    const face_offset = @offsetOf(w32.LOGFONTA, "lfFaceName");
    const size = face_offset + 32 * 2;
    const obj = state.copyObject(h);
    if (c <= 0 or obj == null or obj.?.obj_type != .Font) return GetObjectA(h, c, pv);
    if (pv != 0 and c >= size) {
        _ = GetObjectA(h, @sizeOf(w32.LOGFONTA), pv);
        const face = @as(*align(1) [32]u16, @ptrFromInt(trace.addr(pv + face_offset)));
        face.* = @splat(0);
        const fd = obj.?.data.font;
        for (fd.face_name[0..fd.face_len], face[0..fd.face_len]) |byte, *unit| unit.* = @intCast(ansi.byteToCodepoint(byte));
    }
    return size;
}

/// Retrieve the type of the specified GDI object.
/// Implementation status: Partially implemented
pub fn GetObjectType(h: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("GDI32: GetObjectType(h=0x{x})\n", .{h});
    const obj = state.copyObject(h) orelse return 0;
    return switch (obj.obj_type) {
        .Pen => 1, // OBJ_PEN
        .Brush => 2, // OBJ_BRUSH
        .Palette => 5, // OBJ_PAL
        .Font => 6, // OBJ_FONT
        .Bitmap => 7, // OBJ_BITMAP
        .Region => 8, // OBJ_REGION
    };
}

/// Returns the handle of the specified object type selected into the DC.
/// Implementation status: Partially implemented
pub fn GetCurrentObject(hdc: usize, tp: u32) callconv(w32cc.WINAPI) usize {
    if (state.copyDc(hdc)) |entry| {
        const dc = &entry;
        return switch (tp) {
            1 => dc.pen, // OBJ_PEN
            2 => dc.brush, // OBJ_BRUSH
            6 => dc.font, // OBJ_FONT
            7 => dc.bitmap, // OBJ_BITMAP
            // OBJ_DC=3, OBJ_METADC=4, OBJ_PAL=5, OBJ_REGION=8,
            // OBJ_METAFILE=9, OBJ_MEMDC=10, OBJ_EXTPEN=11, OBJ_ENHMETADC=12,
            // OBJ_ENHMETAFILE=13, OBJ_COLORSPACE=14: none is a currently
            // selected object on this DC model, so 0 is the documented
            // "not selected / unknown" answer, not a missing case.
            else => 0,
        };
    }
    return 0;
}

/// Create a logical palette.
/// Implementation status: Partially implemented
pub fn stub_CreatePalette(_: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: CreatePalette\n", .{});
    return createObject("CreatePalette", .Palette, .{ .none = {} });
}

/// Select the specified logical palette into the specified device context.
/// Implementation status: Stub
pub fn stub_SelectPalette(_: usize, hPal: usize, _: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: SelectPalette\n", .{});
    return hPal;
}

/// Map palette entries from the current logical palette to the system palette.
/// Implementation status: Stub
pub fn stub_RealizePalette(_: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("GDI32: RealizePalette\n", .{});
    return 0;
}

/// Create a logical brush that has the style, color, and pattern specified in a LOGBRUSH structure.
/// Implementation status: Partially implemented
pub fn CreateBrushIndirect(lplb: usize) callconv(w32cc.WINAPI) usize {
    // LOGBRUSH: { UINT lbStyle; COLORREF lbColor; ULONG_PTR lbHatch; }
    const style, const color, const hatch = if (lplb != 0) @as(*align(1) const [3]u32, @ptrFromInt(trace.addr(lplb))).* else [3]u32{ 0, 0, 0 };
    return switch (style) {
        2 => CreateHatchBrush(@bitCast(hatch), color), // BS_HATCHED
        3 => CreatePatternBrush(hatch), // BS_PATTERN
        6 => CreateDIBPatternBrushPt(hatch, color), // BS_DIBPATTERNPT
        else => createObject("CreateBrushIndirect", .Brush, .{ .brush = .{ .color = color, .style = @bitCast(style) } }),
    };
}

/// Create a logical pen that has the style, width, and color specified in a structure.
/// Implementation status: Partially implemented
pub fn CreatePenIndirect(lplgpn: usize) callconv(w32cc.WINAPI) usize {
    var pen: state.PenData = .{ .color = 0, .width = 1, .style = 0 };
    if (lplgpn != 0) {
        // LOGPEN: { UINT lopnStyle; POINT lopnWidth; COLORREF lopnColor; }
        pen.style = @as(*align(1) const i32, @ptrFromInt(trace.addr(lplgpn))).*;
        pen.width = @as(*align(1) const i32, @ptrFromInt(trace.addr(lplgpn + 4))).*;
        pen.color = @as(*align(1) const u32, @ptrFromInt(trace.addr(lplgpn + 12))).*;
    }
    return createObject("CreatePenIndirect", .Pen, .{ .pen = pen });
}

/// Create a logical font with the specified characteristics.
/// Implementation status: Partially implemented (stores height, weight, face for metrics)
pub fn CreateFontA(nHeight: i32, nWidth: i32, _: i32, _: i32, fnWeight: i32, fdwItalic: u32, fdwUnderline: u32, fdwStrikeOut: u32, fdwCharSet: u32, _: u32, _: u32, _: u32, fdwPitchAndFamily: u32, lpszFace: usize) callconv(w32cc.WINAPI) usize {
    var fd: state.FontData = .{
        .height = nHeight,
        .width = nWidth,
        .weight = fnWeight,
        .italic = fdwItalic != 0,
        .underline = fdwUnderline != 0,
        .strike_out = fdwStrikeOut != 0,
        .fixed_pitch = fdwPitchAndFamily & 3 == 1,
        .charset = fdwCharSet,
    };
    if (lpszFace != 0) setFaceName(&fd, @ptrFromInt(trace.addr(lpszFace)));
    return createLogFont("CreateFontA", fd);
}

pub fn CreateFontW(nHeight: i32, nWidth: i32, _: i32, _: i32, fnWeight: i32, fdwItalic: u32, fdwUnderline: u32, fdwStrikeOut: u32, fdwCharSet: u32, _: u32, _: u32, _: u32, fdwPitchAndFamily: u32, lpszFace: usize) callconv(w32cc.WINAPI) usize {
    var fd: state.FontData = .{
        .height = nHeight,
        .width = nWidth,
        .weight = fnWeight,
        .italic = fdwItalic != 0,
        .underline = fdwUnderline != 0,
        .strike_out = fdwStrikeOut != 0,
        .fixed_pitch = fdwPitchAndFamily & 3 == 1,
        .charset = fdwCharSet,
    };
    if (lpszFace != 0) setWideFaceName(&fd, @ptrFromInt(trace.addr(lpszFace)));
    return createLogFont("CreateFontW", fd);
}

/// Set RGB (red, green, blue) color values and flags in a range of entries in a logical palette.
/// Implementation status: Stub
pub fn stub_SetPaletteEntries(_: usize, _: u32, _: u32, _: usize) callconv(w32cc.WINAPI) u32 {
    return 0;
}

/// Reset the origin of the specified brush or reset the specified palette.
/// Implementation status: Stub
pub fn stub_UnrealizeObject(_: usize) callconv(w32cc.WINAPI) i32 {
    return 1;
}

/// Create a halftone palette for the specified device context.
/// Implementation status: Partially implemented
pub fn CreateHalftonePalette(_: usize) callconv(w32cc.WINAPI) usize {
    const handle = createObject("CreateHalftonePalette", .Palette, .{ .none = {} });
    if (trace.enable_tracing and handle != 0) trace.print("GDI32: CreateHalftonePalette -> 0x{x}\n", .{handle});
    return handle;
}

/// EnumFontsA: enumerates the fonts available on a specified device.
/// Returns 1 (success, no fonts enumerated) without invoking the callback.
pub fn EnumFontsA(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: EnumFontsA -> 1 (no fonts enumerated)\n", .{});
    return 1;
}

test "GetObjectA sizes a halftone palette as LOGPALETTE" {
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }
    state.gdi_object_count = 0;
    const h = CreateHalftonePalette(0);
    try std.testing.expect(h != 0);
    try std.testing.expectEqual(@as(i32, 4 + 256 * 4), GetObjectA(h, 1, 0));
}

test "CreateDIBSection gives the guest its bits, color table and row order" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const drawing = @import("drawing.zig");
    const dc = @import("dc.zig");
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    const red = 0x00FF0000; // RGBQUAD order: blue lowest
    const green = 0x0000FF00;
    const blue = 0x000000FF;
    // 3x2, bottom-up, 8bpp, two of 256 colors given; at an odd address.
    var bmi: extern struct { pad: u8, header: [40]u8, colors: [8]u8 } = undefined;
    bmi.header = std.mem.toBytes(w32.BITMAPINFOHEADER{ .biWidth = 3, .biHeight = 2, .biBitCount = 8, .biClrUsed = 2 });
    bmi.colors = std.mem.toBytes([2]u32{ red, green });
    var bits: u32 = 0;
    const section = CreateDIBSection(0, @intFromPtr(&bmi.header), 0, @intFromPtr(&bits), 0, 0);
    try std.testing.expect(section != 0 and bits != 0);
    defer _ = stub_DeleteObject(section);
    // What the guest writes through its 32-bit pointer is what GDI draws. The
    // first stored row is the bottom one.
    @as(*[8]u8, @ptrFromInt(bits)).* = .{ 0, 1, 0, 0, 1, 1, 1, 0 };
    const src = dc.CreateCompatibleDC(0);
    const dst = dc.CreateCompatibleDC(0);
    _ = SelectObject(src, section);
    const target = CreateCompatibleBitmap(0, 3, 2);
    defer _ = stub_DeleteObject(target);
    _ = SelectObject(dst, target);
    _ = drawing.BitBlt(dst, 0, 0, 3, 2, src, 0, 0, 0x00CC0020);
    for ([6]u32{ 0x00FF00, 0x00FF00, 0x00FF00, 0x0000FF, 0x00FF00, 0x0000FF }, 0..) |want, i| {
        try std.testing.expectEqual(want, drawing.GetPixel(dst, @intCast(i % 3), @intCast(i / 3)));
    }
    // Entry 1 becomes blue, and drawing on the section picks the nearest entry.
    var colors = [3]u32{ blue, 0, 0 };
    try std.testing.expectEqual(@as(u32, 1), SetDIBColorTable(src, 1, 1, @intFromPtr(&colors)));
    try std.testing.expectEqual(@as(u32, 0x00FF0000), drawing.GetPixel(src, 1, 1));
    _ = drawing.SetPixel(src, 2, 0, 0x00000090);
    try std.testing.expectEqual(@as(u8, 0), @as([*]const u8, @ptrFromInt(bits))[6]);
    try std.testing.expectEqual(@as(u32, 2), GetDIBColorTable(src, 0, 2, @intFromPtr(&colors)));
    try std.testing.expectEqual([3]u32{ red, blue, 0 }, colors);
    try std.testing.expectEqual(@as(u32, 1), GetDIBColorTable(src, 255, 9, @intFromPtr(&colors)));
    try std.testing.expectEqual(@as(u32, 0), GetDIBColorTable(dst, 0, 1, @intFromPtr(&colors)));

    // BITMAP.bmBits names the same bits; a device-dependent bitmap has none.
    var info: [6]u32 = undefined;
    try std.testing.expectEqual(@as(i32, 24), GetObjectA(section, 24, @intFromPtr(&info)));
    try std.testing.expectEqual(bits, info[5]);
    _ = GetObjectA(target, 24, @intFromPtr(&info));
    try std.testing.expectEqual(@as(u32, 0), info[5]);

    // Room for a DIBSECTION gets one, but only from a DIB section.
    var dib: [21]u32 = @splat(7);
    try std.testing.expectEqual(@as(i32, 84), GetObjectA(section, 84, @intFromPtr(&dib)));
    try std.testing.expectEqual(bits, dib[5]);
    try std.testing.expectEqual([3]u32{ 40, dib[1], dib[2] }, dib[6..9].*);
    try std.testing.expectEqual(dib[4], dib[9]); // Planes and bit count
    try std.testing.expectEqual(dib[3] * dib[2], dib[11]);
    try std.testing.expectEqual([5]u32{ 0, 0, 0, 0, 0 }, dib[16..21].*);
    try std.testing.expectEqual(@as(i32, 24), GetObjectA(target, 84, @intFromPtr(&dib)));
}

test "CreateBitmap reads WORD-aligned rows, and a monochrome mask shows in the DC's colors" {
    const drawing = @import("drawing.zig");
    const dc = @import("dc.zig");
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    // Two 3-pixel rows of a 1bpp mask: 101, 010.
    const mask = stub_CreateBitmap(3, 2, 1, 1, @intFromPtr(&[4]u8{ 0xA0, 0, 0x40, 0 }));
    const target = CreateCompatibleBitmap(0, 3, 2);
    const back = stub_CreateBitmap(3, 2, 1, 1, 0);
    defer for ([_]usize{ mask, target, back }) |h| {
        _ = stub_DeleteObject(h);
    };
    const src = dc.CreateCompatibleDC(0);
    const dst = dc.CreateCompatibleDC(0);
    _ = SelectObject(src, mask);
    _ = SelectObject(dst, target);
    _ = dc.SetTextColor(dst, 0x000000FF);
    _ = dc.SetBkColor(dst, 0x00FF0000);
    _ = drawing.BitBlt(dst, 0, 0, 3, 2, src, 0, 0, 0x00CC0020);
    for ([6]bool{ true, false, true, false, true, false }, 0..) |set, i| {
        try std.testing.expectEqual(@as(u32, if (set) 0x00FF0000 else 0x000000FF), drawing.GetPixel(dst, @intCast(i % 3), @intCast(i / 3)));
    }
    // The other way, the source DC's background color becomes the 1 bits.
    _ = SelectObject(src, back);
    _ = drawing.BitBlt(src, 0, 0, 3, 2, dst, 0, 0, 0x00CC0020);
    for ([6]bool{ true, false, true, false, true, false }, 0..) |set, i| {
        try std.testing.expectEqual(@as(u32, if (set) 0x00FFFFFF else 0), drawing.GetPixel(src, @intCast(i % 3), @intCast(i / 3)));
    }
}

test "CreateFontIndirectA accepts byte-aligned Delphi records" {
    var bytes: [1 + @sizeOf(w32.LOGFONTA)]u8 align(4) = undefined;
    var font = w32.LOGFONTA{ .lfHeight = -16, .lfWidth = 7, .lfWeight = 700, .lfItalic = 1 };
    @memcpy(font.lfFaceName[0..5], "Arial");
    @memcpy(bytes[1..], std.mem.asBytes(&font));
    const handle = CreateFontIndirectA(@ptrCast(bytes[1..].ptr));
    defer _ = stub_DeleteObject(handle);
    const obj = state.findObject(handle) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, -16), obj.data.font.height);
    try std.testing.expectEqual(@as(i32, 700), obj.data.font.weight);
    try std.testing.expect(obj.data.font.italic);
    try std.testing.expectEqualStrings("Arial", obj.data.font.face_name[0..obj.data.font.face_len]);
}

test "the wide font calls keep the whole face name" {
    const w = std.unicode.utf8ToUtf16LeStringLiteral;
    var wide: extern struct { head: [28]u8, face: [32]u16 } align(4) = undefined;
    const ansi_font: w32.LOGFONTA = .{ .lfHeight = -12, .lfWeight = 700 };
    wide.head = std.mem.asBytes(&ansi_font)[0..28].*;
    wide.face = @splat(0);
    @memcpy(wide.face[0..6], w("Tahoma"));
    const fonts = [_]usize{
        CreateFontIndirectW(@ptrCast(&wide)),
        CreateFontW(-12, 0, 0, 0, 700, 0, 0, 0, 0, 0, 0, 0, 0, @intFromPtr(w("Tahoma"))),
    };
    for (fonts) |font| {
        defer _ = stub_DeleteObject(font);
        try std.testing.expectEqual(@as(i32, 92), GetObjectW(font, 92, 0));
        var narrow: w32.LOGFONTA = undefined;
        try std.testing.expectEqual(@as(i32, 60), GetObjectA(font, 60, @intFromPtr(&narrow)));
        try std.testing.expectEqualStrings("Tahoma", std.mem.sliceTo(&narrow.lfFaceName, 0));
        var out: @TypeOf(wide) = undefined;
        try std.testing.expectEqual(@as(i32, 92), GetObjectW(font, 92, @intFromPtr(&out)));
        try std.testing.expectEqual(wide.head, out.head);
        try std.testing.expectEqual(wide.face, out.face);
    }
}
