//! GDI object management (brushes, pens, fonts, bitmaps).
const std = @import("std");
const trace = @import("../../trace.zig");
const state = @import("state.zig");
const kernel32_error = @import("../kernel32/error.zig");
const text_utils = @import("../../text_utils.zig");

const ERROR_NOT_ENOUGH_MEMORY = 8;
const log = @import("../../log.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

/// NULL for an object creation that found the table full, with the API named
/// and the limit reported: a handle that no lookup resolves is worse for the
/// guest than a plain failure it can check.
fn nullGdiObject(api: []const u8) usize {
    log.err("GDI32: {s}: cannot create the object, the {d}-entry GDI object table is full", .{ api, state.gdi_objects.len });
    kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
    return 0;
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
    var old_obj: usize = 0;

    if (state.copyObject(h)) |obj| {
        state.gdi_mutex.lock();
        defer state.gdi_mutex.unlock();
        if (state.getDc(hdc)) |dc_entry| {
            switch (obj.obj_type) {
                .Bitmap => {
                    old_obj = dc_entry.bitmap;
                    dc_entry.bitmap = h;
                },
                .Brush => {
                    old_obj = dc_entry.brush;
                    dc_entry.brush = h;
                },
                .Pen => {
                    old_obj = dc_entry.pen;
                    dc_entry.pen = h;
                },
                .Font => {
                    old_obj = dc_entry.font;
                    dc_entry.font = h;
                },
                // Palette/Region cannot be selected into a DC; old_obj stays 0.
                .Palette, .Region => {},
            }
        }
    } else if (state.findDibCopy(h) != null) {
        // Handle is a bitmap registered in the DIB registry (e.g. from CreateCompatibleBitmap)
        state.gdi_mutex.lock();
        defer state.gdi_mutex.unlock();
        if (state.getDc(hdc)) |dc_entry| {
            old_obj = dc_entry.bitmap;
            dc_entry.bitmap = h;
        }
    }
    // Win32 returns the object that was previously selected, and NULL when
    // nothing was selected (or the object could not be selected). Returning
    // the requested handle on failure would make a guest's
    // `SelectObject(hdc, bad)` check pass and its `DeleteObject(old)` free a
    // live object.
    return old_obj;
}

/// Deletes a GDI object, releasing its pixel buffer when zine allocated one.
/// Without this, every CreateCompatibleBitmap/CreateDIBSection cycle leaked
/// the full bitmap (up to megabytes) until process exit — a per-frame leak
/// in any app that redraws through memory bitmaps.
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
        if (obj.obj_type == .Bitmap and obj.data.bitmap.owned and obj.data.bitmap.alloc_len > 0) {
            const dib = obj.data.bitmap;
            const buf: [*]u8 = @ptrFromInt(dib.buffer);
            std.heap.page_allocator.free(buf[0..dib.alloc_len]);
        }
    }
    return 1;
}

/// Create a logical brush that has the specified solid color.
/// Implementation status: Partially implemented
pub fn CreateSolidBrush(crColor: u32) callconv(w32cc.WINAPI) usize {
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = crColor, .style = 0 } } })) return nullGdiObject("CreateSolidBrush");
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

test "LoadImageA handles are registered so DeleteObject frees their slot" {
    const saved_objects = state.gdi_objects;
    const saved_count = state.gdi_object_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_count;
    }
    state.gdi_object_count = 0;
    for (0..8) |_| {
        const h = stub_LoadImageA(0, 0, 1, 0, 0, 0);
        try std.testing.expect(h != 0);
        try std.testing.expectEqual(@as(i32, 1), stub_DeleteObject(h));
    }
    try std.testing.expectEqual(@as(usize, 0), state.gdi_object_count);
    for (0..state.gdi_objects.len) |i| {
        _ = CreateSolidBrush(@intCast(i));
    }
    try std.testing.expectEqual(@as(usize, 0), stub_LoadImageA(0, 0, 1, 0, 0, 0));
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
    const rgn = stub_CreateRectRgn(0, 0, 1, 1);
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
    const h = state.nextHandle();
    try std.testing.expect(state.registerDib(h, @intFromPtr(buf.ptr), 64, 64, 32, bytes, true));
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteObject(h));
    // findObject must no longer return the deleted handle.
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
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Pen, .data = .{ .pen = .{ .color = crColor, .width = cWidth, .style = iStyle } } })) return nullGdiObject("CreatePen");
    return handle;
}

/// Create a logical font from a LOGFONT structure.
/// Implementation status: Partially implemented (stores height, weight, face name for metrics)
pub fn CreateFontIndirectA(lplf: ?*align(1) const w32.LOGFONTA) callconv(w32cc.WINAPI) usize {
    var fd = state.FontData{};
    if (lplf) |font| {
        // Delphi can place LOGFONT in a packed record, so field reads must allow byte alignment.
        fd.height = font.lfHeight;
        fd.width = font.lfWidth;
        fd.weight = font.lfWeight;
        fd.italic = font.lfItalic != 0;
        fd.charset = font.lfCharSet;
        const face = &font.lfFaceName;
        const len = std.mem.findScalar(u8, face[0..32], 0) orelse 32;
        const stored = text_utils.truncateUtf8(face[0..len], 31);
        @memcpy(fd.face_name[0..stored.len], stored);
        fd.face_len = @intCast(stored.len);
        if (trace.enable_tracing) trace.print("GDI32: CreateFontIndirectA(face='{s}', h={d})\n", .{ fd.face_name[0..fd.face_len], fd.height });
    } else {
        if (trace.enable_tracing) trace.print("GDI32: CreateFontIndirectA(NULL)\n", .{});
    }
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Font, .data = .{ .font = fd } })) return nullGdiObject("CreateFontIndirectA");
    return handle;
}

/// Create a bitmap compatible with the device that is associated with the specified DC.
/// Implementation status: Partially implemented
pub fn CreateCompatibleBitmap(_: usize, cx: i32, cy: i32) callconv(w32cc.WINAPI) usize {
    const w: u32 = if (cx > 0) @intCast(cx) else 1;
    const h: u32 = if (cy > 0) @intCast(cy) else 1;
    if (trace.enable_tracing) trace.print("GDI32: CreateCompatibleBitmap({d}x{d})\n", .{ w, h });

    const handle = state.nextHandle();
    const bitcount = 32;
    // u64: 65536x65536 is 2^32 bytes, which wraps a u32 product.
    const total = @as(u64, w) * h * 4;
    if (total > state.max_dib_bytes) {
        if (trace.enable_tracing) trace.print("GDI32: CreateCompatibleBitmap too large ({d} bytes)\n", .{total});
        return 0;
    }
    const bytes: usize = @intCast(total);
    const buf = std.heap.page_allocator.alloc(u8, bytes) catch |err| {
        log.err("GDI32: CreateCompatibleBitmap({d}x{d}): cannot allocate {d} bytes: {t}", .{ w, h, bytes, err });
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    };
    @memset(buf, 0);

    // If the table is full the buffer would be unreachable forever, so
    // fail the call and release it instead of registering nothing.
    if (!state.registerDib(handle, @intFromPtr(buf.ptr), w, h, bitcount, bytes, true)) {
        std.heap.page_allocator.free(buf);
        return nullGdiObject("CreateCompatibleBitmap");
    }
    return handle;
}

/// Create a bitmap with the specified width, height, and color format.
/// Implementation status: Partially implemented
pub fn stub_CreateBitmap(nWidth: i32, nHeight: i32, _: u32, nBitCount: u32, lpBits: usize) callconv(w32cc.WINAPI) usize {
    const w: u32 = if (nWidth > 0) @intCast(nWidth) else 1;
    const h: u32 = if (nHeight > 0) @intCast(nHeight) else 1;
    const bpp: u16 = @truncate(if (nBitCount == 0) @as(u32, 32) else nBitCount);
    if (trace.enable_tracing) trace.print("GDI32: CreateBitmap({d}x{d} {d}bpp)\n", .{ w, h, bpp });
    // Sibling: CreateCompatibleBitmap registers a tracked DIB and returns 0
    // past `max_dib_bytes`; an untracked handle here made GetObjectA and
    // SelectObject treat a real bitmap as unknown.
    const total: u64 = state.dibRowStride(w, bpp) * h;
    if (total > state.max_dib_bytes) {
        log.err("GDI32: CreateBitmap({d}x{d} {d}bpp): {d} bytes past the {d}-byte cap", .{ w, h, bpp, total, state.max_dib_bytes });
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    }
    const bytes: usize = @intCast(total);
    const buf = std.heap.page_allocator.alloc(u8, bytes) catch |err| {
        log.err("GDI32: CreateBitmap({d}x{d} {d}bpp): cannot allocate {d} bytes: {t}", .{ w, h, bpp, bytes, err });
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    };
    @memset(buf, 0);
    if (lpBits != 0) @memcpy(buf, @as([*]const u8, @ptrFromInt(lpBits))[0..buf.len]);
    const handle = state.nextHandle();
    if (!state.registerDib(handle, @intFromPtr(buf.ptr), w, h, bpp, bytes, true)) {
        std.heap.page_allocator.free(buf);
        return nullGdiObject("CreateBitmap");
    }
    return handle;
}

/// Create a DIB that applications can write to directly.
/// Implementation status: Partially implemented
pub fn CreateDIBSection(_: usize, pbmi: usize, _: u32, ppvBits: usize, _: usize, _: u32) callconv(w32cc.WINAPI) usize {

    // Parse BITMAPINFOHEADER to determine buffer size
    var w: u32 = 256;
    var h: u32 = 256;
    var bitcount: u16 = 32;
    var buf_size: usize = 1024 * 1024 * 4; // Default fallback
    if (pbmi != 0) {
        const bmi = @as(*const w32.BITMAPINFOHEADER, @ptrFromInt(pbmi));
        const bi_width = bmi.biWidth;
        const bi_height_raw = bmi.biHeight;
        bitcount = bmi.biBitCount;
        w = if (bi_width > 0) @intCast(bi_width) else 1;
        // Negate in i64: biHeight == INT32_MIN has no i32 counterpart, and the
        // geometry runs wide because a 32bpp bitmap wider than 2^30 overflows a
        // u32 stride and the product overflows u64.
        const raw_height: u64 = if (bi_height_raw > 0) @intCast(bi_height_raw) else @intCast(-@as(i64, bi_height_raw));
        const height: u64 = @max(raw_height, 1);
        const row_stride: u64 = state.dibRowStride(w, bitcount);
        const total: u128 = @as(u128, row_stride) * height;
        if (total > state.max_dib_bytes) {
            if (trace.enable_tracing) trace.print("GDI32: CreateDIBSection too large ({d} bytes)\n", .{total});
            trace.writeGuestPtr(ppvBits, 0);
            return 0; // GDI_ERROR
        }
        h = @intCast(height);
        buf_size = @intCast(total);
        if (trace.enable_tracing) trace.print("GDI32: CreateDIBSection({d}x{d} @ {d}bpp, {d} bytes)\n", .{ w, h, bitcount, buf_size });
    } else {
        if (trace.enable_tracing) trace.print("GDI32: CreateDIBSection(no BITMAPINFO)\n", .{});
    }

    const handle = state.nextHandle();

    if (ppvBits != 0) {
        // Allocate the pixel buffer the app will render into
        const buf = std.heap.page_allocator.alloc(u8, buf_size) catch {
            trace.writeGuestPtr(ppvBits, 0);
            return 0; // GDI_ERROR
        };
        @memset(buf, 0);
        trace.writeGuestPtr(ppvBits, @intFromPtr(buf.ptr));
        // Register so BitBlt can find the pixel data via DC → bitmap lookup.
        // A full table must not strand the allocation: report failure and free.
        if (!state.registerDib(handle, @intFromPtr(buf.ptr), w, h, bitcount, buf_size, true)) {
            std.heap.page_allocator.free(buf);
            trace.writeGuestPtr(ppvBits, 0);
            return 0;
        }
    }
    return handle;
}

/// Retrieve information for the specified graphics object.
/// Implementation status: Partially implemented
pub fn GetObjectA(h: usize, c: i32, pv: usize) callconv(w32cc.WINAPI) i32 {
    if (c <= 0) return 0;

    if (state.findDibCopy(h)) |dib| {
        // BITMAP struct: { LONG bmType; LONG bmWidth; LONG bmHeight; LONG bmWidthBytes; WORD bmPlanes; WORD bmBitsPixel; LPVOID bmBits; }
        const BITMAP_SIZE: i32 = 24; // sizeof(BITMAP) on 32-bit
        if (pv == 0) return BITMAP_SIZE;
        if (c >= BITMAP_SIZE) {
            const ptr = @as([*]u8, @ptrFromInt(pv));
            @memset(ptr[0..@intCast(@as(u32, @bitCast(c)))], 0);
            @as(*i32, @ptrFromInt(pv + 0)).* = 0; // bmType
            @as(*i32, @ptrFromInt(pv + 4)).* = @intCast(dib.width); // bmWidth
            @as(*i32, @ptrFromInt(pv + 8)).* = @intCast(dib.height); // bmHeight
            @as(*i32, @ptrFromInt(pv + 12)).* = @intCast(state.dibRowStride(dib.width, dib.bpp)); // bmWidthBytes
            @as(*u16, @ptrFromInt(pv + 16)).* = 1; // bmPlanes
            @as(*u16, @ptrFromInt(pv + 18)).* = dib.bpp; // bmBitsPixel
            @as(*u32, @ptrFromInt(pv + 20)).* = @truncate(dib.buffer); // bmBits
        }
        return BITMAP_SIZE;
    }

    // Check registered GDI objects. Sibling: the DIB branch above writes
    // every field; writing only the size here left successful `GetObjectA`
    // calls handing guest buffers full of zeroes.
    if (state.copyObject(h)) |obj| {
        const struct_size: i32 = switch (obj.obj_type) {
            .Bitmap => 24, // sizeof(BITMAP); fields filled below
            .Brush => 12, // sizeof(LOGBRUSH)
            .Pen => 16, // sizeof(LOGPEN)
            .Font => 60, // sizeof(LOGFONT)
            // LOGPALETTE for a halftone palette: WORD version + WORD n +
            // 256 PALETTEENTRY (4 bytes each, the halftone palette size).
            // Returning 0 made a guest that sized its buffer from a first
            // GetObject call read past c=0 as failure.
            .Palette => 4 + 256 * 4,
            .Region => 0,
        };
        if (struct_size == 0) return 0;
        if (pv != 0 and c >= struct_size) {
            const ptr = @as([*]u8, @ptrFromInt(pv));
            @memset(ptr[0..@intCast(@as(u32, @bitCast(c)))], 0);
            switch (obj.obj_type) {
                .Bitmap => {
                    const dib = obj.data.bitmap;
                    @as(*i32, @ptrFromInt(pv + 0)).* = 0; // bmType
                    @as(*i32, @ptrFromInt(pv + 4)).* = @intCast(dib.width); // bmWidth
                    @as(*i32, @ptrFromInt(pv + 8)).* = @intCast(dib.height); // bmHeight
                    @as(*i32, @ptrFromInt(pv + 12)).* = @intCast(state.dibRowStride(dib.width, dib.bpp)); // bmWidthBytes
                    @as(*u16, @ptrFromInt(pv + 16)).* = 1; // bmPlanes
                    @as(*u16, @ptrFromInt(pv + 18)).* = dib.bpp; // bmBitsPixel
                    @as(*u32, @ptrFromInt(pv + 20)).* = @truncate(dib.buffer); // bmBits
                },
                .Brush => {
                    const brush = obj.data.brush;
                    @as(*u32, @ptrFromInt(pv + 0)).* = @bitCast(brush.style); // lbStyle
                    @as(*u32, @ptrFromInt(pv + 4)).* = brush.color; // lbColor
                    @as(*u32, @ptrFromInt(pv + 8)).* = 0; // lbHatch
                },
                .Pen => {
                    const pen = obj.data.pen;
                    @as(*u32, @ptrFromInt(pv + 0)).* = @bitCast(pen.style); // lopnStyle
                    @as(*align(1) i32, @ptrFromInt(pv + 4)).* = pen.width; // lopnWidth.x
                    @as(*align(1) i32, @ptrFromInt(pv + 8)).* = pen.width; // lopnWidth.y
                    @as(*u32, @ptrFromInt(pv + 12)).* = pen.color; // lopnColor
                },
                .Font => {
                    const fd = obj.data.font;
                    const lf = @as(*align(1) w32.LOGFONTA, @ptrFromInt(pv));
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
        @memset(@as([*]u8, @ptrFromInt(pv))[0..@intCast(@as(u32, @bitCast(c)))], 0);
    }
    return 0;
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

/// Retrieve a handle to an object of the specified type that is currently selected into the specified DC.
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

/// Load an icon, cursor, animated cursor, or bitmap.
/// Implementation status: Stub
pub fn stub_LoadImageA(_: usize, _: usize, tp: u32, _: i32, _: i32, _: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: LoadImageA(type={d})\n", .{tp});
    // Register the handle so DeleteObject/DestroyIcon can free it: handing
    // out a bare counter value left every LoadImage* call permanently
    // consuming handle space, and a create/delete loop in the guest
    // exhausted the 512-entry table even though each delete freed nothing.
    // IMAGE_ICON=1, IMAGE_CURSOR=2, IMAGE_BITMAP=0 (real LoadImage types);
    // the tracked types have no draw path here, so register the closest
    // GDI object kind (bitmap for all) purely as a lifecycle slot.
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Bitmap, .data = .{ .bitmap = .{
        .handle = handle,
        .buffer = 0,
        .width = 0,
        .height = 0,
        .bpp = 0,
        .alloc_len = 0,
        .owned = false,
    } } })) return nullGdiObject("LoadImageA");
    return handle;
}

/// Create a logical palette.
/// Implementation status: Partially implemented
pub fn stub_CreatePalette(_: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: CreatePalette\n", .{});
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Palette, .data = .{ .none = {} } })) return nullGdiObject("CreatePalette");
    return handle;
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

/// Create a rectangular region.
/// Implementation status: Partially implemented
pub fn stub_CreateRectRgn(_: i32, _: i32, _: i32, _: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: CreateRectRgn\n", .{});
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Region, .data = .{ .none = {} } })) return nullGdiObject("CreateRectRgn");
    return handle;
}

/// Create a logical brush that has the style, color, and pattern specified in a LOGBRUSH structure.
/// Implementation status: Partially implemented
pub fn CreateBrushIndirect(lplb: usize) callconv(w32cc.WINAPI) usize {
    const handle = state.nextHandle();
    var color: u32 = 0;
    var style: i32 = 0;
    if (lplb != 0) {
        // LOGBRUSH: { UINT lbStyle; COLORREF lbColor; ULONG_PTR lbHatch; }
        const lb_style = @as(*const u32, @ptrFromInt(lplb)).*;
        const lb_color = @as(*const u32, @ptrFromInt(lplb + 4)).*;
        style = @bitCast(lb_style);
        color = lb_color;
    }
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = color, .style = style } } })) return nullGdiObject("CreateBrushIndirect");
    return handle;
}

/// Create a logical pen that has the style, width, and color specified in a structure.
/// Implementation status: Partially implemented
pub fn CreatePenIndirect(lplgpn: usize) callconv(w32cc.WINAPI) usize {
    const handle = state.nextHandle();
    var color: u32 = 0;
    var width: i32 = 1;
    var style: i32 = 0;
    if (lplgpn != 0) {
        // LOGPEN: { UINT lopnStyle; POINT lopnWidth; COLORREF lopnColor; }
        const pen_style = @as(*const u32, @ptrFromInt(lplgpn)).*;
        const pen_width = @as(*const i32, @ptrFromInt(lplgpn + 4)).*;
        const pen_color = @as(*const u32, @ptrFromInt(lplgpn + 12)).*;
        style = @bitCast(pen_style);
        width = pen_width;
        color = pen_color;
    }
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Pen, .data = .{ .pen = .{ .color = color, .width = width, .style = style } } })) return nullGdiObject("CreatePenIndirect");
    return handle;
}

/// Create a logical font with the specified characteristics.
/// Implementation status: Partially implemented (stores height, weight, face for metrics)
pub fn CreateFontA(nHeight: i32, nWidth: i32, nEscapement: i32, nOrientation: i32, fnWeight: i32, fdwItalic: u32, fdwUnderline: u32, fdwStrikeOut: u32, fdwCharSet: u32, fdwOutputPrecision: u32, fdwClipPrecision: u32, fdwQuality: u32, fdwPitchAndFamily: u32, lpszFace: usize) callconv(w32cc.WINAPI) usize {
    _ = nEscapement;
    _ = nOrientation;
    _ = fdwUnderline;
    _ = fdwStrikeOut;
    _ = fdwOutputPrecision;
    _ = fdwClipPrecision;
    _ = fdwQuality;
    _ = fdwPitchAndFamily;
    var fd = state.FontData{};
    fd.height = nHeight;
    fd.width = nWidth;
    fd.weight = fnWeight;
    fd.italic = (fdwItalic != 0);
    fd.charset = fdwCharSet;
    if (lpszFace != 0) {
        const face = @as([*]const u8, @ptrFromInt(lpszFace));
        const len = std.mem.findScalar(u8, face[0..32], 0) orelse 32;
        const stored = text_utils.truncateUtf8(face[0..len], 31);
        @memcpy(fd.face_name[0..stored.len], stored);
        fd.face_len = @intCast(stored.len);
    }
    if (trace.enable_tracing) trace.print("GDI32: CreateFontA(h={d}, face='{s}')\n", .{ nHeight, fd.face_name[0..fd.face_len] });
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Font, .data = .{ .font = fd } })) return nullGdiObject("CreateFontA");
    return handle;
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
pub fn CreateHalftonePalette(hdc: usize) callconv(w32cc.WINAPI) usize {
    _ = hdc;
    const handle = state.nextHandle();
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Palette, .data = .{ .none = {} } })) return nullGdiObject("CreateHalftonePalette");
    if (trace.enable_tracing) trace.print("GDI32: CreateHalftonePalette -> 0x{x}\n", .{handle});
    return handle;
}

/// Create a logical brush with the specified bitmap pattern.
/// Implementation status: Partially implemented
pub fn CreatePatternBrush(hBitmap: usize) callconv(w32cc.WINAPI) usize {
    _ = hBitmap;
    const handle = state.nextHandle();
    // style 3 = pattern
    if (!state.registerObject(.{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0, .style = 3 } } })) return nullGdiObject("CreatePatternBrush");
    if (trace.enable_tracing) trace.print("GDI32: CreatePatternBrush -> 0x{x}\n", .{handle});
    return handle;
}

/// EnumFontsA — enumerates the fonts available on a specified device.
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
