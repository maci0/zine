const std = @import("std");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const state = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const surface = @import("surface.zig");
const region = @import("region.zig");
const shape = @import("shape.zig");
const ansi = @import("../../ansi.zig");
const Surface = surface.Surface;
const FontSheet = @import("../../gui/font_sheet.zig").FontSheet;
const Axis = surface.Axis;

/// The name user32 knows a drawing surface by.
pub const FramebufferInfo = Surface;

/// BS_NULL/BS_HOLLOW (=1): a brush that draws no fill. Style 5 is
/// BS_HATCHED, which does fill, so it must never read as null.
fn brushIsNull(style: i32) bool {
    return style == 1;
}

/// Performs a bit-block transfer of the color data corresponding to a rectangle of pixels
/// from the specified source device context into a destination device context.
/// Implementation status: Partially implemented (with a source, a hatched or pattern brush counts as a solid one)
pub fn BitBlt(hdcDest: usize, x: i32, y: i32, cx: i32, cy: i32, hdcSrc: usize, x1: i32, y1: i32, rop: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: BitBlt({d}x{d} @ {d},{d} -> {d},{d} srcDC={x} dstDC={x} rop={x})\n", .{ cx, cy, x1, y1, x, y, hdcSrc, hdcDest, rop });

    return blitDc(hdcDest, hdcSrc, .unscaled(x, x1, cx), .unscaled(y, y1, cy), rop);
}

/// Copies a bitmap from a source rectangle into a destination rectangle,
/// stretching or compressing it and mirroring it when the signs of the extents
/// differ.
/// Implementation status: Partially implemented (nearest neighbour whatever the stretch mode)
pub fn StretchBlt(hdcDest: usize, xDest: i32, yDest: i32, wDest: i32, hDest: i32, hdcSrc: usize, xSrc: i32, ySrc: i32, wSrc: i32, hSrc: i32, rop: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: StretchBlt({d}x{d} -> {d}x{d})\n", .{ wSrc, hSrc, wDest, hDest });
    return blitDc(
        hdcDest,
        hdcSrc,
        .{ .dst = xDest, .dst_len = wDest, .src = xSrc, .src_len = wSrc },
        .{ .dst = yDest, .dst_len = hDest, .src = ySrc, .src_len = hSrc },
        rop,
    );
}

/// Draws the bitmap or screen of `hdcSrc` on the surface of `hdcDest`.
fn blitDc(hdcDest: usize, hdcSrc: usize, x_in: Axis, y_in: Axis, rop: u32) i32 {
    const dc = dcState(hdcDest);
    const origin = dc.effectiveOrigin();
    var x = x_in;
    var y = y_in;
    x.dst +%= origin.x;
    y.dst +%= origin.y;
    const code = surface.ropCode(rop);
    if (!surface.usesSource(code)) return patternBlt(hdcDest, x, y, code);
    if (hdcSrc == 0) return 0;
    const from = dcState(hdcSrc);
    const src = deviceOf(hdcSrc, &from);
    x.src +%= from.effectiveOrigin().x;
    y.src +%= from.effectiveOrigin().y;
    const dest = surfaceForDc(hdcDest);
    const brush = selectedBrush(dc);
    if (surface.usesPattern(code) and brushIsNull(brush.style)) return 1;
    var mode: surface.BlitMode = .ofRop(rop, brush.color);
    mode.keep_alpha = true;
    mode.text_color = dc.text_color;
    mode.bk_color = dc.bk_color;
    mode.src_bk_color = from.bk_color;
    if (surface.blit(&dest, &src, x, y, mode) and dest.is_screen) renderer.markScreenDirty();
    return 1;
}

/// The source and destination of a blit that scales, or null when the sizes are not
/// positive.
fn scaledBlit(hdcDest: usize, x: [2]i32, y: [2]i32, size: [2]i32, hdcSrc: usize, src_size: [2]i32) ?struct { dest: Surface, src: Surface, x: Axis, y: Axis } {
    for (size ++ src_size) |length| if (length < 0) return null;
    const origin = dcState(hdcDest).effectiveOrigin();
    const from = dcState(hdcSrc);
    const src_origin = from.effectiveOrigin();
    return .{
        .dest = surfaceForDc(hdcDest),
        .src = deviceOf(hdcSrc, &from),
        .x = .{ .dst = @as(i64, x[0]) + origin.x, .src = @as(i64, x[1]) + src_origin.x, .dst_len = size[0], .src_len = src_size[0] },
        .y = .{ .dst = @as(i64, y[0]) + origin.y, .src = @as(i64, y[1]) + src_origin.y, .dst_len = size[1], .src_len = src_size[1] },
    };
}

/// Mixes a bitmap into another, by a constant and by the alpha of its pixels.
/// Implementation status: Partially implemented (nearest neighbour when it scales)
pub fn AlphaBlend(hdcDest: usize, xDest: i32, yDest: i32, wDest: i32, hDest: i32, hdcSrc: usize, xSrc: i32, ySrc: i32, wSrc: i32, hSrc: i32, blend: u32) callconv(w32cc.WINAPI) i32 {
    const run = scaledBlit(hdcDest, .{ xDest, xSrc }, .{ yDest, ySrc }, .{ wDest, hDest }, hdcSrc, .{ wSrc, hSrc }) orelse return 0;
    // BLENDFUNCTION, by value: the operation, flags, SourceConstantAlpha and AlphaFormat.
    if (blend & 0xFFFF != 0) return 0; // AC_SRC_OVER is all there is
    surface.blend(&run.dest, &run.src, run.x, run.y, @truncate(blend >> 16), blend >> 24 & 1 != 0);
    if (run.dest.is_screen) renderer.markScreenDirty();
    return 1;
}

/// Copies a bitmap without its pixels of one color.
/// Implementation status: Partially implemented (nearest neighbour when it scales)
pub fn TransparentBlt(hdcDest: usize, xDest: i32, yDest: i32, wDest: i32, hDest: i32, hdcSrc: usize, xSrc: i32, ySrc: i32, wSrc: i32, hSrc: i32, crTransparent: u32) callconv(w32cc.WINAPI) i32 {
    const run = scaledBlit(hdcDest, .{ xDest, xSrc }, .{ yDest, ySrc }, .{ wDest, hDest }, hdcSrc, .{ wSrc, hSrc }) orelse return 0;
    if (surface.blit(&run.dest, &run.src, run.x, run.y, .{ .key = run.src.valueOf(crTransparent) }) and run.dest.is_screen) renderer.markScreenDirty();
    return 1;
}

/// Fills rectangles that change from the color of one corner to that of the other.
/// Implementation status: Partially implemented (no triangles)
pub fn GradientFill(hdc: usize, pVertex: usize, nVertex: u32, pMesh: usize, nMesh: u32, ulMode: u32) callconv(w32cc.WINAPI) i32 {
    const Vertex = extern struct { x: i32, y: i32, red: u16, green: u16, blue: u16, alpha: u16 };
    const GRADIENT_FILL_RECT_V = 1;
    if (pVertex == 0 or pMesh == 0 or ulMode > GRADIENT_FILL_RECT_V) return 0;
    const vertices = @as([*]align(1) const Vertex, @ptrFromInt(trace.addr(pVertex)))[0..nVertex];
    const mesh = @as([*]align(1) const [2]u32, @ptrFromInt(trace.addr(pMesh)))[0..nMesh];
    const fb = surfaceForDc(hdc);
    const origin = dcState(hdc).effectiveOrigin();
    const down = ulMode == GRADIENT_FILL_RECT_V;
    for (mesh) |corners| {
        if (@max(corners[0], corners[1]) >= nVertex) return 0;
        var from = vertices[corners[0]];
        var to = vertices[corners[1]];
        if (if (down) from.y > to.y else from.x > to.x) std.mem.swap(Vertex, &from, &to);
        const start: i64, const end: i64 = if (down) .{ @as(i64, from.y) + origin.y, @as(i64, to.y) + origin.y } else .{ @as(i64, from.x) + origin.x, @as(i64, to.x) + origin.x };
        const across: [2]i64 = if (down) .{ @as(i64, @min(from.x, to.x)) + origin.x, @as(i64, @max(from.x, to.x)) + origin.x } else .{ @as(i64, @min(from.y, to.y)) + origin.y, @as(i64, @max(from.y, to.y)) + origin.y };
        const limit: i64 = if (down) fb.h else fb.w;
        var at = @max(start, 0);
        while (at < @min(end, limit)) : (at += 1) {
            var color: u32 = 0;
            inline for (.{ .{ from.red, to.red, 0 }, .{ from.green, to.green, 8 }, .{ from.blue, to.blue, 16 } }) |channel| {
                const value = @divTrunc(channel[0] * (end - at) + channel[1] * (at - start), end - start);
                color |= @as(u32, @intCast(value >> 8)) << channel[2];
            }
            if (down) fb.fillArea(across[0], at, across[1], at + 1, color) else fb.fillArea(at, across[0], at + 1, across[1], color);
        }
    }
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

/// A blit without a source: draws the brush by the raster operation `code`.
fn patternBlt(hdc: usize, x: Axis, y: Axis, code: u8) i32 {
    const dc = dcState(hdc);
    const paint: shape.Paint = if (surface.usesPattern(code)) .of(&selectedBrush(dc), &dc) else .{ .solid = 0 };
    var fb = surfaceForDc(hdc);
    fb.ink = code;
    const left, const right = x.destination();
    const top, const bottom = y.destination();
    paint.fill(&fb, left, top, right, bottom);
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

/// Parse a BITMAPINFOHEADER at lpbmi and blit pixel data from lpBits into a
/// destination buffer at position (dstX, dstY). The source row srcY counts from
/// the top of the image.
pub fn blitDIBToBufferAt(lpBits: usize, lpbmi: usize, dest_buf: []u8, dest_w: u32, dest_h: u32, dstX: i32, dstY: i32, srcX: i32, srcY: i32, blitW: u32, blitH: u32, cLines: ?u32, rop: u32) void {
    blitDIBScaled(lpBits, lpbmi, dest_buf, dest_w, dest_h, dstX, dstY, srcX, srcY, blitW, blitH, cLines, rop, null);
}

/// Destination extents of a scaled blit. Null = 1:1 copy.
pub const StretchRect = struct { w: u32, h: u32 };

pub fn blitDIBScaled(lpBits: usize, lpbmi: usize, dest_buf: []u8, dest_w: u32, dest_h: u32, dstX: i32, dstY: i32, srcX: i32, srcY: i32, blitW: u32, blitH: u32, cLines: ?u32, rop: u32, stretch: ?StretchRect) void {
    if (lpBits == 0 or lpbmi == 0) return;
    var dib: DibSource = .{};
    defer dib.deinit();
    if (!dib.open(lpBits, lpbmi, cLines)) return;
    const dest: Surface = .{ .buf = dest_buf, .w = dest_w, .h = dest_h, .is_screen = false };
    const to: StretchRect = stretch orelse .{ .w = blitW, .h = blitH };
    _ = surface.blit(
        &dest.clamped(),
        &dib.surface,
        .{ .dst = dstX, .dst_len = to.w, .src = srcX, .src_len = blitW },
        .{ .dst = dstY, .dst_len = to.h, .src = srcY, .src_len = blitH },
        .ofRop(rop, 0),
    );
}

/// The DIB a BITMAPINFO and its bits describe, as a surface to draw from.
pub const DibSource = struct {
    surface: Surface = undefined,
    /// The color table of a BITMAPCOREINFO as RGBQUADs.
    table: [256]u32 = undefined,
    /// The pixels of a compressed DIB.
    expanded: []u8 = &.{},

    /// With `lines` rows of bits supplied, or all of them when null. False for a
    /// DIB that cannot be drawn.
    pub fn open(self: *DibSource, bits: usize, bmi: usize, lines: ?u32) bool {
        const hdr = surface.readHeader(bmi);
        if (hdr.biWidth <= 0) return false;
        const w: u32 = @intCast(hdr.biWidth);
        const rle = hdr.biCompression == surface.BI_RLE8 or hdr.biCompression == surface.BI_RLE4;
        const format = if (rle) .index8 else surface.Format.ofHeader(bmi, &hdr) orelse {
            if (trace.enable_tracing) trace.print("GDI32: blitDIB unsupported bpp={d} compression={d}\n", .{ hdr.biBitCount, hdr.biCompression });
            return false;
        };
        // The guest supplies the size, so it is computed wide: a wrapped one would
        // point the row walk at unrelated memory instead of the caller's bits.
        const h = lines orelse @as(u32, @intCast(@abs(@as(i64, hdr.biHeight))));
        const len = @as(u128, state.dibRowStride(w, if (rle) 8 else hdr.biBitCount)) * h;
        if (len > if (rle) state.max_dib_bytes else std.math.maxInt(isize)) return false;
        if (rle) {
            self.expanded = std.heap.page_allocator.alloc(u8, @intCast(len)) catch return false;
            @memset(self.expanded, 0);
            surface.expandRle(@as([*]const u8, @ptrFromInt(bits))[0..hdr.biSizeImage], self.expanded, w, h, hdr.biCompression == surface.BI_RLE4);
        }
        self.surface = .{
            .buf = if (rle) self.expanded else @as([*]u8, @ptrFromInt(bits))[0..@intCast(len)],
            .w = w,
            .h = h,
            .is_screen = false,
            .format = format,
            .palette = surface.colorTable(bmi, &hdr, &self.table),
            .bottom_up = hdr.biHeight > 0,
        };
        return true;
    }

    pub fn deinit(self: *DibSource) void {
        if (self.expanded.len != 0) std.heap.page_allocator.free(self.expanded);
    }
};

/// Copies a rectangle of a DIB onto the surface, scaled like StretchBlt.
/// Implementation status: Partially implemented (no JPEG, no palette-index color table)
pub fn StretchDIBits(hdc: usize, xDest: i32, yDest: i32, DestWidth: i32, DestHeight: i32, xSrc: i32, ySrc: i32, SrcWidth: i32, SrcHeight: i32, lpBits: ?*const anyopaque, lpbmi: ?*const anyopaque, _: u32, rop: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: StretchDIBits({d}x{d} -> {d}x{d})\n", .{ SrcWidth, SrcHeight, DestWidth, DestHeight });
    const bits_ptr = lpBits orelse return 0;
    const bmi_ptr = lpbmi orelse return 0;
    const dest = surfaceForDc(hdc);
    const origin = dcState(hdc).effectiveOrigin();
    var source: DibSource = .{};
    defer source.deinit();
    if (source.open(@intFromPtr(bits_ptr), @intFromPtr(bmi_ptr), null)) {
        const dib = &source.surface;
        // The origin of a bottom-up DIB is its lower-left corner. Counted from
        // the top, the rectangle ends where it began, and a negative extent
        // includes its origin.
        const rows_from_top = @as(i64, dib.h) - ySrc - SrcHeight - @as(i64, if (SrcHeight < 0) 2 else 0);
        const drew = surface.blit(
            &dest,
            dib,
            .{ .dst = @as(i64, xDest) + origin.x, .dst_len = DestWidth, .src = xSrc, .src_len = SrcWidth },
            .{ .dst = @as(i64, yDest) + origin.y, .dst_len = DestHeight, .src = if (dib.bottom_up) rows_from_top else ySrc, .src_len = SrcHeight },
            .ofRop(rop, selectedBrush(dcState(hdc)).color),
        );
        if (drew and dest.is_screen) renderer.markScreenDirty();
    }
    return @intCast(@min(@abs(DestHeight), std.math.maxInt(i32)));
}

/// The clip of the surface this thread draws on last.
threadlocal var clip_rects: region.Buffer = undefined;

/// Drawing surface of a DC: its selected DIB, else the screen, with the DC's clip. That
/// one is valid until the thread asks for another.
pub fn surfaceForDc(hdc: usize) FramebufferInfo {
    const dc = dcState(hdc);
    var fb = deviceOf(hdc, &dc);
    if (dc.drawn != null) if (state.copyDcClip(hdc, .drawn, &clip_rects)) |list| {
        const corner = dc.corner();
        region.offset(list, corner.x, corner.y);
        fb.clip = list;
    };
    return fb;
}

/// All of the surface of a DC, to read from.
pub fn deviceOf(hdc: usize, dc: *const state.DeviceContext) FramebufferInfo {
    if (state.getDcDibCopy(hdc)) |dib| {
        if (dib.buffer != 0) return .ofBitmap(&dib);
    }
    // A memory DC starts with a bitmap of one pixel, which shows nowhere.
    if (dc.memory) return .{ .buf = &.{}, .w = 0, .h = 0, .is_screen = false };
    const screen = surface.screenSurface();
    return if (dc.area) |area| screen.view(area) else screen;
}

/// The surface of a DC, for shapes: those mix with it by the DC's ROP2.
pub fn shapeSurface(hdc: usize, dc: *const state.DeviceContext) Surface {
    var fb = surfaceForDc(hdc);
    fb.ink = surface.mixCode(dc.rop2);
    return fb;
}

pub fn getFramebufferForDc(hdc: usize) ?FramebufferInfo {
    return surfaceForDc(hdc);
}

/// Attributes of a DC; an unknown handle draws with the defaults.
pub fn dcState(hdc: usize) state.DeviceContext {
    return state.copyDc(hdc) orelse state.empty_dc;
}

/// Pen selected into a DC, or the default solid black one.
pub fn selectedPen(dc: state.DeviceContext) state.PenData {
    if (state.copyObject(dc.pen)) |obj| {
        if (obj.obj_type == .Pen) return obj.data.pen;
    }
    return .{ .color = 0x00000000, .width = 1, .style = 0 };
}

/// Brush selected into a DC, or the default solid white one.
pub fn selectedBrush(dc: state.DeviceContext) state.BrushData {
    if (state.copyObject(dc.brush)) |obj| {
        if (obj.obj_type == .Brush) return obj.data.brush;
    }
    return .{ .color = 0x00FFFFFF, .style = 0 };
}

/// Longest run one text call draws.
pub const max_text = 4096;

pub fn TextOutA(hdc: usize, x: i32, y: i32, lpString: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    if (lpString == 0 or c <= 0) return 1;
    // lpString is a guest VA (usize param, not auto-translated).
    drawText(hdc, x, y, @as([*]const u8, @ptrFromInt(trace.addr(lpString)))[0..@min(@as(u32, @intCast(c)), max_text)], .{});
    return 1;
}

pub fn TextOutW(hdc: usize, x: i32, y: i32, lpString: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    if (lpString == 0 or c <= 0) return 1;
    drawWide(hdc, x, y, lpString, @intCast(c), .{});
    return 1;
}

/// A character without a CP1252 byte draws as '?', not as the letter of its low byte.
fn drawWide(hdc: usize, x: i32, y: i32, string: usize, count: u32, options: TextOptions) void {
    const wide = @as([*]align(1) const u16, @ptrFromInt(trace.addr(string)))[0..@min(count, max_text)];
    var narrow: [max_text]u8 = undefined;
    for (wide, narrow[0..wide.len]) |unit, *byte| byte.* = Font.byteOf(unit);
    drawText(hdc, x, y, narrow[0..wide.len], options);
}

const bitmap_font = @import("font5x7.zig");
const Font = @import("font.zig").Font;

pub const TextOptions = struct {
    /// How far each character moves the next, in place of the font's widths.
    steps: ?[]align(1) const i32 = null,
    /// What is drawn of the text, in coordinates of the DC.
    clip: ?w32.RECT = null,
    /// A character to underline.
    mark: ?usize = null,
};

/// Draws CP1252 text with the reference point the DC's text alignment names.
pub fn drawText(hdc: usize, x_in: i32, y_in: i32, text: []const u8, options: TextOptions) void {
    const fb = surfaceForDc(hdc);
    const dc = dcState(hdc);
    const font: Font = .of(hdc);
    const origin = dc.effectiveOrigin();
    const height = font.drawnHeight();
    const width = if (options.steps) |steps| sum(steps[0..text.len]) else font.drawnWidth(u8, text);
    const left = x_in +% origin.x -| switch (dc.text_align & 6) {
        2 => width, // TA_RIGHT
        6 => @divTrunc(width, 2), // TA_CENTER
        else => 0, // TA_LEFT
    };
    // The bitmap face has no descenders.
    const ascent = if (font.sheet) |sheet| sheet.ascent else height;
    const top = y_in +% origin.y -| switch (dc.text_align & 24) {
        24 => ascent, // TA_BASELINE
        8 => height, // TA_BOTTOM
        else => 0, // TA_TOP
    };
    var clip: w32.RECT = .{ .right = std.math.maxInt(i32), .bottom = std.math.maxInt(i32) };
    if (options.clip) |rect| clip = .{
        .left = rect.left +| origin.x,
        .top = rect.top +| origin.y,
        .right = rect.right +| origin.x,
        .bottom = rect.bottom +| origin.y,
    };

    // Draw opaque background over the whole text run first.
    if (dc.bk_mode == 2) fillClipped(&fb, clip, left, top, width, height, dc.bk_color);
    if (dc.text_log) |log| return log.add(left, top, width, height, dc.text_color, text);

    var pen = left;
    for (text, 0..) |char, i| {
        const start = pen;
        if (font.sheet) |sheet| {
            pen +|= sheet.advances[char];
            drawGlyph(&fb, clip, start -| sheet.indent, top, sheet, char, dc.text_color);
        } else {
            if (char == '\n' or char == '\r') continue;
            pen +|= bitmap_font.glyph_width;
            drawBitmapGlyph(&fb, clip, start, top, char, dc.text_color);
        }
        if (options.steps) |steps| pen = start +| steps[i];
        if (options.mark == i) fillClipped(&fb, clip, start, top +| ascent +| 1, pen -| start, 1, dc.text_color);
    }
    const stroke = @max(1, @divTrunc(height, 14));
    if (font.data.underline) fillClipped(&fb, clip, left, top +| ascent +| 1, width, stroke, dc.text_color);
    if (font.data.strike_out) fillClipped(&fb, clip, left, top +| @divTrunc(ascent * 2, 3), width, stroke, dc.text_color);
    if (fb.is_screen) renderer.markScreenDirty();
}

fn sum(steps: []align(1) const i32) i32 {
    var total: i32 = 0;
    for (steps) |step| total +|= step;
    return total;
}

fn fillClipped(fb: *const Surface, clip: w32.RECT, x: i32, y: i32, w: i32, h: i32, color: u32) void {
    fb.fillArea(@max(x, clip.left), @max(y, clip.top), @min(x +| w, clip.right), @min(y +| h, clip.bottom), color);
}

fn drawGlyph(fb: *const Surface, clip: w32.RECT, x: i32, top: i32, sheet: *const FontSheet, char: u8, color: u32) void {
    const skipped: usize = @intCast(@max(0, clip.left -| x));
    const end: usize = @intCast(@max(0, clip.right -| x));
    const first_row: usize = @intCast(@max(0, @max(clip.top, 0) -| top));
    const last_row: usize = @intCast(std.math.clamp(@min(clip.bottom, std.math.lossyCast(i32, fb.h)) -| top, 0, sheet.height()));
    if (first_row >= last_row) return;
    for (first_row..last_row) |y| {
        const row = sheet.row(char, y);
        if (skipped >= @min(row.len, end)) return;
        fb.blendRow(x +| @as(i32, @intCast(skipped)), top +| @as(i32, @intCast(y)), row[skipped..@min(row.len, end)], color);
    }
}

/// Each row of a glyph is a 5-bit mask: consecutive set bits form one run written
/// with a single clipped span fill, so a glyph pays one bounds test per run instead
/// of one per pixel.
fn drawBitmapGlyph(fb: *const Surface, clip: w32.RECT, x: i32, top: i32, char: u8, color: u32) void {
    for (bitmap_font.glyphForChar(char), 0..) |glyph_row, row| {
        const y = top +| @as(i32, @intCast(row));
        if (y < clip.top or y >= clip.bottom) continue;
        // The face keeps the leftmost pixel in bit 4; the walk wants it in bit 0.
        const bits = @bitReverse(@as(u5, @truncate(glyph_row)));
        var col: i32 = 0;
        while (col < 5) {
            if ((bits >> @intCast(col)) & 1 == 0) {
                col += 1;
                continue;
            }
            var run_end: i32 = col + 1;
            while (run_end < 5 and (bits >> @intCast(run_end)) & 1 != 0) run_end += 1;
            fb.fillSpan(@max(x +| col, clip.left), @min(x +| run_end, clip.right), y, color);
            col = run_end;
        }
    }
}

pub fn SetPixel(hdc: usize, x: i32, y: i32, color: u32) callconv(w32cc.WINAPI) u32 {
    const fb = surfaceForDc(hdc);
    const origin = dcState(hdc).effectiveOrigin();
    fb.setPixel(x +| origin.x, y +| origin.y, color);
    if (fb.is_screen) renderer.markScreenDirty();
    return color;
}

pub fn GetPixel(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) u32 {
    const dc = dcState(hdc);
    const origin = dc.effectiveOrigin();
    return deviceOf(hdc, &dc).getPixel(x +| origin.x, y +| origin.y);
}

/// Moves the DC's current position and reports the previous one.
/// Implementation status: Fully implemented
pub fn MoveToEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    const old = movePosition(hdc, .{ .x = x, .y = y });
    if (lppt != 0) @as(*align(1) w32.POINT, @ptrFromInt(trace.addr(lppt))).* = old;
    return 1;
}

/// Replaces the current position of a DC under one lock, so that two guest
/// threads cannot tear the pair. An unknown handle has none and is at 0,0.
pub fn movePosition(hdc: usize, to: w32.POINT) w32.POINT {
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    const dc = state.getDc(hdc) orelse return .{};
    defer dc.position = to;
    return dc.position;
}

pub fn SetDIBitsToDevice(hdc: usize, xDest: i32, yDest: i32, w: u32, h: u32, xSrc: i32, ySrc: i32, StartScan: u32, cLines: u32, lpvBits: ?*const anyopaque, lpbmi: ?*const anyopaque, _: u32) callconv(w32cc.WINAPI) i32 {
    const bits_ptr = lpvBits orelse return 0;
    const bmi_ptr = lpbmi orelse return 0;
    const hdr = surface.readHeader(@intFromPtr(bmi_ptr));
    if (trace.enable_tracing) trace.print("GDI32: SetDIBitsToDevice(dst={d},{d} slice={d}x{d} @ {d},{d} start={d} lines={d} bits={x} biW={d} biH={d})\n", .{ xDest, yDest, w, h, xSrc, ySrc, StartScan, cLines, @intFromPtr(bits_ptr), hdr.biWidth, hdr.biHeight });

    const dest = surfaceForDc(hdc);
    const origin = dcState(hdc).effectiveOrigin();
    var source: DibSource = .{};
    defer source.deinit();
    if (source.open(@intFromPtr(bits_ptr), @intFromPtr(bmi_ptr), cLines)) {
        const dib = &source.surface;
        // The bits hold the scan lines from StartScan on. A bottom-up DIB counts
        // both those and ySrc from its lower-left corner.
        const src_y = if (dib.bottom_up) @as(i64, StartScan) + cLines - ySrc - h else @as(i64, ySrc) - StartScan;
        const drew = surface.blit(&dest, dib, .unscaled(@as(i64, xDest) + origin.x, xSrc, w), .unscaled(@as(i64, yDest) + origin.y, src_y, h), .{});
        if (drew and dest.is_screen) renderer.markScreenDirty();
    }

    // cLines == 0 means "copy the whole bitmap", and the scan lines actually
    // transferred are what the caller gets back. A guest-supplied cLines above
    // INT32_MAX, or a biHeight of INT32_MIN, must saturate rather than trap in
    // the cast.
    const transferred: u32 = if (cLines != 0)
        @min(cLines, std.math.maxInt(i32))
    else
        @min(@abs(@as(i64, hdr.biHeight)), std.math.maxInt(i32));
    return @intCast(transferred);
}

/// Where `count` scan lines from `start` lie in a bitmap of `h` rows: the top row
/// and how many there are. A bottom-up DIB counts from the last row.
fn scanRows(h: u32, start: u32, count: u32, bottom_up: bool) struct { top: u32, n: u32 } {
    const from = @min(start, h);
    const n = @min(count, h - from);
    return .{ .top = if (bottom_up) h - from - n else from, .n = n };
}

/// Stores scan lines of a DIB in a bitmap.
/// Implementation status: Partially implemented (no palette-index color table)
pub fn SetDIBits(_: usize, hbm: usize, start: u32, cLines: u32, lpBits: usize, lpbmi: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    const bitmap = state.findDibCopy(hbm) orelse return 0;
    if (lpBits == 0 or lpbmi == 0) return 0;
    var source: DibSource = .{};
    defer source.deinit();
    if (!source.open(trace.addr(lpBits), trace.addr(lpbmi), cLines)) return 0;
    const dib = &source.surface;
    const dest: Surface = .ofBitmap(&bitmap);
    const rows = scanRows(dest.h, start, cLines, dib.bottom_up);
    // Lines past the bitmap's end are the first rows of a bottom-up DIB.
    const src_top = if (dib.bottom_up) cLines - rows.n else 0;
    _ = surface.blit(&dest, dib, .unscaled(0, 0, dest.w), .unscaled(rows.top, src_top, rows.n), .{});
    return std.math.lossyCast(i32, rows.n);
}

/// Copies scan lines of a bitmap into a DIB of the format the guest's header
/// names, with its color table; or describes the bitmap in the header.
/// Implementation status: Partially implemented (no RLE, no palette-index color table)
pub fn GetDIBits(_: usize, hbm: usize, start: u32, cLines: u32, lpvBits: usize, lpbmi: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    const bitmap = state.findDibCopy(hbm) orelse return 0;
    if (lpbmi == 0) return 0;
    const bmi = trace.addr(lpbmi);
    const src: Surface = .ofBitmap(&bitmap);
    const info: *align(1) w32.BITMAPINFOHEADER = @ptrFromInt(bmi);
    var hdr = surface.readHeader(bmi);
    const is_core = hdr.biSize == surface.core_header_size;
    const height = std.math.lossyCast(i32, src.h);
    if (hdr.biBitCount == 0) {
        // Only the description is wanted, without a color table.
        if (is_core) return 0;
        hdr.biWidth = std.math.lossyCast(i32, src.w);
        hdr.biHeight = height;
        hdr.biPlanes = 1;
        hdr.biBitCount = bitmap.bpp;
        hdr.biCompression = if (src.format == .rgb565) surface.BI_BITFIELDS else surface.BI_RGB;
        hdr.biSizeImage = @truncate(state.dibRowStride(src.w, bitmap.bpp) * src.h);
        hdr.biClrUsed = 0;
        hdr.biClrImportant = 0;
        info.* = hdr;
        return height;
    }
    if (hdr.biWidth <= 0) return 0;
    const width: u32 = @intCast(hdr.biWidth);
    // The masks of BI_BITFIELDS are part of the answer.
    if (hdr.biCompression == surface.BI_BITFIELDS) {
        const masks: *align(1) [3]u32 = @ptrFromInt(bmi + 40);
        masks.* = if (hdr.biBitCount == 16) .{ 0xF800, 0x07E0, 0x001F } else .{ 0xFF0000, 0x00FF00, 0x0000FF };
    }
    const format = surface.Format.ofHeader(bmi, &hdr) orelse return 0;
    if (!is_core) info.biSizeImage = @truncate(state.dibRowStride(width, hdr.biBitCount) * @abs(hdr.biHeight));
    var dest: Surface = .{ .buf = &.{}, .w = width, .h = 0, .is_screen = false, .format = format, .bottom_up = hdr.biHeight > 0 };
    if (hdr.biBitCount <= 8) {
        // The bitmap's own colors if they fit, else evenly spread grays.
        const colors = if (src.format == format) src.palette else format.defaultPalette();
        for (0..@as(usize, 1) << @intCast(hdr.biBitCount)) |i| {
            const at = bmi + hdr.biSize;
            if (is_core)
                @as(*[3]u8, @ptrFromInt(at + i * 3)).* = .{ @truncate(colors[i]), @truncate(colors[i] >> 8), @truncate(colors[i] >> 16) }
            else
                @as(*align(1) u32, @ptrFromInt(at + i * 4)).* = colors[i];
        }
        dest.palette = colors;
    }
    if (lpvBits == 0) return height;
    const rows = scanRows(src.h, start, cLines, dest.bottom_up);
    dest.h = rows.n;
    dest.buf = @as([*]u8, @ptrFromInt(trace.addr(lpvBits)))[0..@intCast(state.dibRowStride(width, hdr.biBitCount) * rows.n)];
    _ = surface.blit(&dest, &src, .unscaled(0, 0, @min(width, src.w)), .unscaled(0, rows.top, rows.n), .{ .keep_alpha = true });
    return std.math.lossyCast(i32, rows.n);
}

/// Creates a bitmap of the size a header names, with a DIB's pixels when `init`
/// has CBM_INIT.
/// Implementation status: Partially implemented (the bitmap is 32bpp)
pub fn CreateDIBitmap(hdc: usize, lpbmih: usize, init: u32, lpbInit: usize, lpbmi: usize, usage: u32) callconv(w32cc.WINAPI) usize {
    if (lpbmih == 0) return 0;
    const hdr = surface.readHeader(trace.addr(lpbmih));
    const rows: u32 = @min(@abs(hdr.biHeight), std.math.maxInt(i32));
    const handle = @import("object.zig").CreateCompatibleBitmap(hdc, hdr.biWidth, @intCast(rows));
    const CBM_INIT = 4;
    if (handle != 0 and init & CBM_INIT != 0) _ = SetDIBits(hdc, handle, 0, rows, lpbInit, lpbmi, usage);
    return handle;
}

/// Draws the DC's brush by a raster operation without a source.
/// Implementation status: Fully implemented
pub fn PatBlt(hdc: usize, x: i32, y: i32, w: i32, h: i32, rop: u32) callconv(w32cc.WINAPI) i32 {
    const code = surface.ropCode(rop);
    if (surface.usesSource(code)) return 0;
    const origin = dcState(hdc).effectiveOrigin();
    return patternBlt(hdc, .unscaled(x +% origin.x, 0, w), .unscaled(y +% origin.y, 0, h), code);
}

/// Text over an opaque rectangle, clipped to it, or with its own character steps.
/// Implementation status: Partially implemented (no glyph indices, no vertical steps)
pub fn ExtTextOutA(hdc: usize, x: i32, y: i32, options: u32, lprect: usize, lpString: usize, c: u32, lpDx: usize) callconv(w32cc.WINAPI) i32 {
    fillOpaqueRect(hdc, options, lprect);
    if (lpString == 0 or c == 0) return 1;
    drawText(hdc, x, y, @as([*]const u8, @ptrFromInt(trace.addr(lpString)))[0..@min(c, max_text)], extOptions(options, lprect, c, lpDx));
    return 1;
}

/// Wide twin of ExtTextOutA.
pub fn ExtTextOutW(hdc: usize, x: i32, y: i32, options: u32, lprect: usize, lpString: usize, c: u32, lpDx: usize) callconv(w32cc.WINAPI) i32 {
    fillOpaqueRect(hdc, options, lprect);
    if (lpString == 0 or c == 0) return 1;
    drawWide(hdc, x, y, lpString, c, extOptions(options, lprect, c, lpDx));
    return 1;
}

fn extOptions(options: u32, lprect: usize, count: u32, lpDx: usize) TextOptions {
    const ETO_CLIPPED = 4;
    const ETO_PDY = 0x2000; // pairs of steps
    return .{
        .clip = if (options & ETO_CLIPPED != 0 and lprect != 0) @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprect))).* else null,
        .steps = if (lpDx != 0 and options & ETO_PDY == 0) @as([*]align(1) const i32, @ptrFromInt(trace.addr(lpDx)))[0..@min(count, max_text)] else null,
    };
}

/// The ETO_OPAQUE (2) rectangle of ExtTextOut, in the background color.
fn fillOpaqueRect(hdc: usize, options: u32, lprect: usize) void {
    if (options & 2 == 0 or lprect == 0) return;
    const rect = @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprect))).*;
    const fb = surfaceForDc(hdc);
    const dc = dcState(hdc);
    const origin = dc.effectiveOrigin();
    fb.fillRect(rect.left +% origin.x, rect.top +% origin.y, rect.right -| rect.left, rect.bottom -| rect.top, dc.bk_color);
    if (fb.is_screen) renderer.markScreenDirty();
}

// Tests

const testing = @import("std").testing;
const Ellipse = shape.Ellipse;
const LineTo = shape.LineTo;
const Polygon = shape.Polygon;
const Polyline = shape.Polyline;
const Rectangle = shape.Rectangle;

fn makeDibHeader(w: i32, h: i32, bpp: u16) w32.BITMAPINFOHEADER {
    var hdr = std.mem.zeroes(w32.BITMAPINFOHEADER);
    hdr.biSize = @sizeOf(w32.BITMAPINFOHEADER);
    hdr.biWidth = w;
    hdr.biHeight = h;
    hdr.biBitCount = bpp;
    return hdr;
}

/// Saves the object and DC tables a test registers into; `restore` puts them back.
pub const SavedTables = struct {
    objects: @TypeOf(state.gdi_objects),
    object_count: usize,
    dcs: @TypeOf(state.dc_entries),
    dc_count: usize,

    pub fn take() SavedTables {
        return .{ .objects = state.gdi_objects, .object_count = state.gdi_object_count, .dcs = state.dc_entries, .dc_count = state.dc_count };
    }

    pub fn restore(self: *const SavedTables) void {
        state.gdi_objects = self.objects;
        state.gdi_object_count = self.object_count;
        state.dc_entries = self.dcs;
        state.dc_count = self.dc_count;
    }
};

/// Registers a memory DC with a caller-owned 32bpp top-down bitmap selected.
pub fn testDc(pixels: []u32, w: u32) !usize {
    const bitmap = state.nextHandle();
    const hdc = state.nextHandle();
    try testing.expect(state.registerDib(bitmap, @intFromPtr(pixels.ptr), w, @intCast(pixels.len / w), 32, 0, false));
    try testing.expect(state.registerDc(hdc));
    state.bindDcBitmap(hdc, bitmap);
    return hdc;
}

test "TextOutA: glyphs read left to right" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [12 * 7]u32 = @splat(0);
    const hdc = try testDc(&px, 12);
    state.getDc(hdc).?.bk_mode = 1; // TRANSPARENT
    state.getDc(hdc).?.text_color = 0x00FFFFFF;
    try testing.expectEqual(@as(i32, 1), TextOutA(hdc, 0, 0, @intFromPtr("LF"), 2));
    const want = [7]*const [12]u8{
        "#.....#####.",
        "#.....#.....",
        "#.....#.....",
        "#.....####..",
        "#.....#.....",
        "#.....#.....",
        "#####.#.....",
    };
    for (px, 0..) |got, i| {
        try testing.expectEqual(@as(u32, if (want[i / 12][i % 12] == '#') 0xFFFFFFFF else 0), got);
    }
}

test "text: extended output, alignment and wide characters" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [16 * 16]u32 = undefined;
    const hdc = try testDc(&px, 16);
    const dc = state.getDc(hdc).?;
    dc.bk_color = 0x00FF0000;
    dc.text_color = 0x00FFFFFF;
    const Reference = struct {
        /// Lowest coordinates and number of white pixels, and number of background ones.
        fn scan(pixels: []const u32) [4]usize {
            var out: [4]usize = .{ 99, 99, 0, 0 };
            for (pixels, 0..) |p, i| {
                if (p == 0xFF0000FF) out[3] += 1;
                if (p != 0xFFFFFFFF) continue;
                out[0] = @min(out[0], i % 16);
                out[1] = @min(out[1], i / 16);
                out[2] += 1;
            }
            return out;
        }
    };
    // ETO_OPAQUE fills the rectangle; the count is a UINT and does not trap.
    const rect: w32.RECT = .{ .left = 0, .top = 0, .right = 16, .bottom = 16 };
    dc.bk_mode = 1;
    for ([_]bool{ false, true }) |wide| {
        px = @splat(0);
        const text = [_]u16{'L'} ++ @as([4]u16, @splat(0));
        const rc = if (wide)
            ExtTextOutW(hdc, 2, 3, 2, @intFromPtr(&rect), @intFromPtr(&text), 1, 0)
        else
            ExtTextOutA(hdc, 2, 3, 2, @intFromPtr(&rect), @intFromPtr("L"), 1, 0);
        try testing.expectEqual(@as(i32, 1), rc);
        try testing.expectEqual([4]usize{ 2, 3, 11, 256 - 11 }, Reference.scan(&px));
    }
    try testing.expectEqual(@as(i32, 1), ExtTextOutA(hdc, 0, 0, 2, @intFromPtr(&rect), 0, 0xFFFFFFFF, 0));
    // TA_RIGHT | TA_BASELINE measure back from the reference point.
    px = @splat(0);
    dc.text_align = 2 | 24;
    _ = TextOutA(hdc, 12, 12, @intFromPtr("L"), 1);
    try testing.expectEqual([4]usize{ 6, 5, 11, 0 }, Reference.scan(&px));
    dc.text_align = 0;
    // U+2019 has the CP1252 byte 0x92, U+0416 has none.
    const wide = [2]u16{ 0x2019, 0x0416 };
    var narrow: [16 * 16]u32 = @splat(0);
    const other = try testDc(&narrow, 16);
    state.getDc(other).?.* = blk: {
        var copy = state.getDc(hdc).?.*;
        copy.handle = other;
        copy.bitmap = state.getDc(other).?.bitmap;
        break :blk copy;
    };
    px = @splat(0);
    _ = TextOutW(hdc, 0, 0, @intFromPtr(&wide), 2);
    _ = TextOutA(other, 0, 0, @intFromPtr("\x92?"), 2);
    try testing.expectEqual(narrow, px);
}

test "lines: the current position belongs to its DC, and a null pen draws nothing" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [2][4 * 4]u32 = @splat(@splat(0));
    const a = try testDc(&px[0], 4);
    const b = try testDc(&px[1], 4);
    var old: w32.POINT = undefined;
    _ = MoveToEx(a, 1, 2, 0);
    _ = MoveToEx(b, 3, 3, @intFromPtr(&old));
    try testing.expectEqual(w32.POINT{ .x = 0, .y = 0 }, old);
    _ = @import("dc.zig").GetCurrentPositionEx(a, @intFromPtr(&old));
    try testing.expectEqual(w32.POINT{ .x = 1, .y = 2 }, old);
    _ = LineTo(a, 3, 2);
    for (px[0], 0..) |p, i| try testing.expectEqual(i >= 9 and i <= 10, p != 0);
    try testing.expectEqual(@as([16]u32, @splat(0)), px[1]);

    const pen = state.nextHandle();
    try testing.expect(state.registerObject(.{ .handle = pen, .obj_type = .Pen, .data = .{ .pen = .{ .color = 0, .width = 0, .style = 5 } } }));
    const brush = state.nextHandle();
    try testing.expect(state.registerObject(.{ .handle = brush, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0, .style = 1 } } }));
    state.getDc(b).?.pen = pen;
    state.getDc(b).?.brush = brush;
    const points = [3]w32.POINT{ .{ .x = 0, .y = 0 }, .{ .x = 3, .y = 0 }, .{ .x = 3, .y = 3 } };
    _ = LineTo(b, 0, 0);
    _ = Polyline(b, @intFromPtr(&points), 3);
    _ = Polygon(b, @intFromPtr(&points), 3);
    _ = Ellipse(b, 0, 0, 4, 4);
    try testing.expectEqual(@as([16]u32, @splat(0)), px[1]);

    // Extreme rectangles clip instead of overflowing or walking every pixel.
    const min = std.math.minInt(i32);
    const max = std.math.maxInt(i32);
    for ([_][4]i32{ .{ min, min, max, max }, .{ min, min, min, min }, .{ max, max, max, max }, .{ max, max, min, min } }) |r| {
        try testing.expectEqual(@as(i32, 1), Rectangle(a, r[0], r[1], r[2], r[3]));
    }
}

test "blitDIBScaled: matches a per-pixel reference for every depth, ROP and scale" {
    var prng = std.Random.DefaultPrng.init(0xB117);
    const r = prng.random();
    const dest_w = 64;
    const dest_h = 48;
    var dib: extern struct { header: [@sizeOf(w32.BITMAPINFOHEADER)]u8, palette: [256][4]u8 } align(4) = undefined;
    var bits: [40 * 4 * 30]u8 align(4) = undefined;
    r.bytes(&bits);
    r.bytes(std.mem.asBytes(&dib.palette));

    const depths = [_]u16{ 4, 8, 24, 32 };
    const rops = [_]u32{ 0x00CC0020, 0x00EE0086, 0x008800C6, 0x00660046 };
    for (0..600) |round| {
        const bpp = depths[round % 4];
        const rop = rops[(round / 4) % 4];
        const w = r.intRangeAtMost(u32, 1, 40);
        const h = r.intRangeAtMost(u32, 1, 30);
        const bottom_up = r.boolean();
        const header = makeDibHeader(@intCast(w), if (bottom_up) @intCast(h) else -@as(i32, @intCast(h)), bpp);
        @memcpy(&dib.header, std.mem.asBytes(&header));
        const to: StretchRect = switch (r.uintLessThan(u8, 4)) {
            0 => .{ .w = w, .h = h },
            1 => .{ .w = w * 2, .h = h * 2 },
            2 => .{ .w = w * 3, .h = h },
            else => .{ .w = r.intRangeAtMost(u32, 1, 90), .h = r.intRangeAtMost(u32, 1, 70) },
        };
        const x = r.intRangeAtMost(i32, -20, 40);
        const y = r.intRangeAtMost(i32, -20, 40);

        var got: [dest_w * dest_h * 4]u8 = undefined;
        r.bytes(&got);
        var want = got;
        const stride = (w * bpp + 31) / 32 * 4;
        for (0..to.h) |dy| for (0..to.w) |dx| {
            const px = @as(i64, x) + @as(i64, @intCast(dx));
            const py = @as(i64, y) + @as(i64, @intCast(dy));
            if (px < 0 or py < 0 or px >= dest_w or py >= dest_h) continue;
            const sx = dx * w / to.w;
            const sy = dy * h / to.h;
            const row = bits[(if (bottom_up) h - 1 - sy else sy) * stride ..];
            const bgr: []const u8 = switch (bpp) {
                4 => &dib.palette[if (sx % 2 == 0) row[sx / 2] >> 4 else row[sx / 2] & 15],
                8 => &dib.palette[row[sx]],
                else => row[sx * (bpp / 8) ..],
            };
            const out = want[@intCast((py * dest_w + px) * 4)..][0..4];
            for (out[0..3], bgr[0..3]) |*d, s| d.* = switch (rop) {
                0x00EE0086 => d.* | s,
                0x008800C6 => d.* & s,
                0x00660046 => d.* ^ s,
                else => s,
            };
            out[3] = 255;
        };
        blitDIBScaled(@intFromPtr(&bits), @intFromPtr(&dib), &got, dest_w, dest_h, x, y, 0, 0, w, h, null, rop, to);
        try testing.expectEqualSlices(u8, &want, &got);
    }
}

test "blits match a per-pixel reference for every format, mirroring and row order" {
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const r = prng.random();
    const formats = comptime std.enums.values(surface.Format);
    var palette: [256]u32 = undefined;
    r.bytes(std.mem.asBytes(&palette));
    var src_buf: [20 * 4 * 12]u8 = undefined;
    var dst_buf: [24 * 4 * 16]u8 = undefined;
    for (0..4000) |round| {
        r.bytes(&src_buf);
        r.bytes(&dst_buf);
        const whole_src: Surface = .{ .buf = &src_buf, .w = r.intRangeAtMost(u32, 1, 20), .h = r.intRangeAtMost(u32, 1, 12), .is_screen = false, .format = formats[round % formats.len], .palette = &palette, .bottom_up = r.boolean() };
        const whole_dst: Surface = .{ .buf = &dst_buf, .w = r.intRangeAtMost(u32, 1, 24), .h = r.intRangeAtMost(u32, 1, 16), .is_screen = false, .format = if (r.boolean()) .bgr32 else .bgr24, .bottom_up = r.boolean() };
        const src = whole_src.clamped();
        const dst = whole_dst.clamped();
        const op = r.enumValue(surface.BlitOp);
        const same_size = r.boolean();
        var axes: [2]Axis = undefined;
        for (&axes) |*axis| {
            axis.dst_len = r.intRangeAtMost(i64, -30, 30);
            axis.src_len = if (same_size) axis.dst_len else r.intRangeAtMost(i64, -25, 25);
            axis.dst = r.intRangeAtMost(i64, -10, 30);
            axis.src = r.intRangeAtMost(i64, -10, 25);
        }
        var want: [24 * 16]u32 = undefined;
        for (0..dst.h) |py| for (0..dst.w) |px| {
            const at = &want[py * dst.w + px];
            at.* = dst.getPixel(@intCast(px), @intCast(py));
            var from: [2]i32 = undefined;
            const hit = for (axes, [2]i64{ @intCast(px), @intCast(py) }, &from) |axis, p, *s| {
                const d_len: i64 = @intCast(@abs(axis.dst_len));
                const s_len: i64 = @intCast(@abs(axis.src_len));
                // From the end of the destination the guest named first.
                const away = if (axis.dst_len < 0) axis.dst - p else p - axis.dst;
                if (away < 0 or away >= d_len or s_len == 0) break false;
                // The scaling runs from the low end unless it is mirrored.
                const mirrored = (axis.dst_len < 0) != (axis.src_len < 0);
                const low = if (axis.dst_len < 0) d_len - 1 - away else away;
                const step = if (mirrored) d_len - 1 - low else low;
                const src_low = if (axis.src_len < 0) axis.src - s_len + 1 else axis.src;
                s.* = @intCast(src_low + @divFloor(step * s_len, d_len));
            } else true;
            if (!hit) continue;
            const s = src.getPixel(from[0], from[1]);
            if (s == 0xFFFFFFFF) continue;
            at.* = switch (op) {
                .or_ => at.* | s,
                .and_ => at.* & s,
                .xor_ => at.* ^ s,
                .copy_ => s,
            };
        };
        _ = surface.blit(&dst, &src, axes[0], axes[1], .{ .op = op });
        for (0..dst.h) |py| for (0..dst.w) |px| {
            try testing.expectEqual(want[py * dst.w + px], dst.getPixel(@intCast(px), @intCast(py)));
        };
    }
}

test "a copy between surfaces of one format is the one of the raster operation's code" {
    var prng = std.Random.DefaultPrng.init(0xC0B1);
    const r = prng.random();
    const formats = comptime std.enums.values(surface.Format);
    var palette: [256]u32 = undefined;
    r.bytes(std.mem.asBytes(&palette));
    const size = 24 * 4 * 16;
    for (0..3000) |round| {
        // The operation SRCCOPY by its code takes the general path. Both draw from
        // a surface of its own, or from the one drawn on.
        var bufs: [2][2 * size]u8 = undefined;
        r.bytes(&bufs[0]);
        for (&bufs[0]) |*byte| byte.* &= 0x83; // so that a key is found
        bufs[1] = bufs[0];
        const same_buffer = r.boolean();
        const w = r.intRangeAtMost(u32, 1, 24);
        const h = r.intRangeAtMost(u32, 1, 16);
        const same_size = r.boolean();
        var axes: [2]Axis = undefined;
        for (&axes) |*axis| {
            axis.dst_len = r.intRangeAtMost(i64, if (same_buffer) 1 else -30, 30);
            axis.src_len = if (same_size or same_buffer) axis.dst_len else r.intRangeAtMost(i64, -25, 25);
            axis.dst = r.intRangeAtMost(i64, -10, 30);
            axis.src = r.intRangeAtMost(i64, -10, 25);
        }
        const key: ?u32 = if (r.boolean()) r.int(u32) & 0x838383 else null;
        for (&bufs, [2]?u8{ null, 0xCC }) |*buf, code| {
            const dst: Surface = .{ .buf = buf[0..size], .w = w, .h = h, .is_screen = false, .format = formats[round % formats.len], .palette = &palette };
            var src = dst;
            if (!same_buffer) src.buf = buf[size..];
            _ = surface.blit(&dst, &src, axes[0], axes[1], .{ .key = key, .ternary = code });
            // The code's result is opaque at 32bpp, a copy with a key as it is stored.
            if (dst.format == .bgr32) for (0..size / 4) |i| {
                buf[i * 4 + 3] = 0;
            };
        }
        try testing.expectEqualSlices(u8, bufs[1][0..size], bufs[0][0..size]);
    }
}

test "a 32bpp copy is opaque on the screen and keeps the top byte elsewhere" {
    // The top byte of a BI_RGB pixel is unused, so guests leave it 0. The
    // framebuffer's is an alpha.
    var px = [_]u32{ 0x00112233, 0x44556677, 0x00112233 };
    const src: Surface = .{ .buf = std.mem.sliceAsBytes(px[0..2]), .w = 2, .h = 1, .is_screen = false };
    for ([_]struct { bool, i64, [3]u32 }{
        .{ false, 2, .{ 0x00112233, 0x44556677, 0 } },
        .{ true, 2, .{ 0xFF112233, 0xFF556677, 0 } },
        .{ false, 3, .{ 0x00112233, 0x00112233, 0x44556677 } },
        .{ true, 3, .{ 0xFF112233, 0xFF112233, 0xFF556677 } },
    }) |case| {
        const is_screen, const width, const want = case;
        var got: [3]u32 = @splat(0);
        const dest: Surface = .{ .buf = std.mem.asBytes(&got), .w = 3, .h = 1, .is_screen = is_screen };
        try testing.expect(surface.blit(&dest, &src, .{ .dst = 0, .dst_len = width, .src = 0, .src_len = 2 }, .unscaled(0, 0, 1), .{ .keep_alpha = true }));
        try testing.expectEqual(want, got);
    }
}

test "pixel formats store the bits a DIB documents" {
    var buf: [8]u8 = undefined;
    const red = 0x000000FF; // COLORREF
    const Case = struct { surface.Format, []const u8 };
    for ([_]Case{
        .{ .rgb555, &.{ 0x00, 0x7C } },
        .{ .rgb565, &.{ 0x00, 0xF8 } },
        .{ .bgr24, &.{ 0, 0, 0xFF } },
        .{ .bgr32, &.{ 0, 0, 0xFF, 0xFF } },
    }) |case| {
        buf = @splat(0x5A);
        const s: Surface = .{ .buf = &buf, .w = 1, .h = 1, .is_screen = false, .format = case[0] };
        s.setPixel(0, 0, red);
        try testing.expectEqualSlices(u8, case[1], buf[0..case[1].len]);
        try testing.expectEqual(@as(u8, 0x5A), buf[case[1].len]);
        try testing.expectEqual(@as(u32, red), s.getPixel(0, 0));
    }
    // The high bits of a packed byte are the left pixel.
    const colors: [16]u32 = .{ 0, 0xFFFFFF } ++ @as([14]u32, @splat(0x808080));
    buf = @splat(0);
    const nibbles: Surface = .{ .buf = &buf, .w = 3, .h = 1, .is_screen = false, .format = .index4, .palette = &colors };
    nibbles.fillRect(0, 0, 1, 1, 0xFFFFFF);
    nibbles.fillRect(2, 0, 5, 1, 0xFFFFFF);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x10 }, buf[0..2]);
    const packed_bits: Surface = .{ .buf = &buf, .w = 9, .h = 1, .is_screen = false, .format = .index1, .palette = &colors };
    packed_bits.fillRect(0, 0, 9, 1, 0);
    packed_bits.fillRect(1, 0, 8, 1, 0xFFFFFF);
    // Bits past the width (0x10, from the nibbles) stay.
    try testing.expectEqualSlices(u8, &.{ 0x7F, 0x90 }, buf[0..2]);
}

test "StretchDIBits: a scaled part, mirrored extents and a bottom-up origin" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [4 * 2]u32 = @splat(0);
    const hdc = try testDc(&px, 4);
    // Three pixels in each of two rows; bottom-up, so 1 2 3 is the lower one.
    const bits = [6]u32{ 1, 2, 3, 4, 5, 6 };
    const header = makeDibHeader(3, 2, 32);
    // The right two columns of the row at the lower-left origin, doubled.
    try testing.expectEqual(@as(i32, 1), StretchDIBits(hdc, 0, 0, 4, 1, 1, 0, 2, 1, &bits, &header, 0, 0x00CC0020));
    try testing.expectEqualSlices(u32, &.{ 0xFF000002, 0xFF000002, 0xFF000003, 0xFF000003, 0, 0, 0, 0 }, &px);
    // A negative width mirrors, and INT32_MIN does not trap.
    try testing.expectEqual(@as(i32, 2), StretchDIBits(hdc, 2, 0, -3, 2, 0, 0, 3, 2, &bits, &header, 0, 0x00CC0020));
    try testing.expectEqualSlices(u32, &.{ 0xFF000006, 0xFF000005, 0xFF000004, 0xFF000003, 0xFF000003, 0xFF000002, 0xFF000001, 0 }, &px);
    const min = std.math.minInt(i32);
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), StretchDIBits(hdc, min, min, min, min, min, min, min, min, &bits, &header, 0, 0x00CC0020));
}

test "SetDIBitsToDevice: a bitmap sent in bands lands where the whole one would" {
    const saved: SavedTables = .take();
    defer saved.restore();
    const bits = [4]u32{ 1, 2, 3, 4 }; // one pixel per scan line
    for ([_]i32{ 4, -4 }) |height| {
        const header = makeDibHeader(1, height, 32);
        var whole: [6]u32 = @splat(0);
        _ = SetDIBitsToDevice(try testDc(&whole, 1), 0, 1, 1, 3, 0, 1, 0, 4, &bits, &header, 0);
        try testing.expectEqual(if (height > 0) [6]u32{ 0, 0xFF000004, 0xFF000003, 0xFF000002, 0, 0 } else [6]u32{ 0, 0xFF000002, 0xFF000003, 0xFF000004, 0, 0 }, whole);
        var banded: [6]u32 = @splat(0);
        const hdc = try testDc(&banded, 1);
        for (0..2) |band| {
            try testing.expectEqual(@as(i32, 2), SetDIBitsToDevice(hdc, 0, 1, 1, 3, 0, 1, @intCast(band * 2), 2, bits[band * 2 ..].ptr, &header, 0));
        }
        try testing.expectEqual(whole, banded);
    }
}

test "StretchBlt: raster operation, mirroring and a destination left of the surface" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var src = [3]u32{ 0xFF0000F0, 0xFF000F00, 0xFF0F0000 };
    var dst: [3]u32 = @splat(0xFF111111);
    const src_dc = try testDc(&src, 3);
    const dst_dc = try testDc(&dst, 3);
    try testing.expectEqual(@as(i32, 1), StretchBlt(dst_dc, 0, 0, 3, 1, src_dc, 0, 0, 3, 1, 0x008800C6));
    try testing.expectEqual([3]u32{ 0xFF000010, 0xFF000100, 0xFF010000 }, dst);
    _ = StretchBlt(dst_dc, 2, 0, -3, 1, src_dc, 0, 0, 3, 1, 0x00CC0020);
    try testing.expectEqual([3]u32{ src[2], src[1], src[0] }, dst);
    // Twice as wide and starting two pixels to the left: 0 0 | 1 1 2.
    _ = StretchBlt(dst_dc, -2, 0, 6, 1, src_dc, 0, 0, 3, 1, 0x00CC0020);
    try testing.expectEqual([3]u32{ src[1], src[1], src[2] }, dst);
}

test "BitBlt: moving part of a bitmap over itself keeps every pixel" {
    const saved: SavedTables = .take();
    defer saved.restore();
    for ([_]u32{ 0x00CC0020, 0x00EE0086 }) |rop| {
        for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ 2, 1 }, .{ -1, -1 } }) |by| {
            var px: [5 * 5]u32 = undefined;
            for (&px, 0..) |*p, i| p.* = if (rop == 0x00CC0020) @intCast(0xFF000000 + i) else 0xFF000000;
            if (rop != 0x00CC0020) px[12] = 0xFF000001;
            var want = px;
            for (0..25) |i| {
                const x = @as(i32, @intCast(i % 5)) - by[0];
                const y = @as(i32, @intCast(i / 5)) - by[1];
                if (x < 0 or y < 0 or x > 4 or y > 4) continue;
                const s = px[@intCast(y * 5 + x)];
                want[i] = if (rop == 0x00CC0020) s else px[i] | s;
            }
            const hdc = try testDc(&px, 5);
            _ = BitBlt(hdc, by[0], by[1], 5, 5, hdc, 0, 0, rop);
            try testing.expectEqual(want, px);
        }
    }
}

test "blitDIBScaled: a source overlapping the destination is read pixel by pixel" {
    // 3x1 32bpp source at the destination's second pixel, doubled over it: the
    // last pair reads the third source pixel after the second overwrote it.
    const header = makeDibHeader(3, -1, 32);
    var px: [6]u32 = .{ 0, 0x04030201, 0x08070605, 0x0C0B0A09, 0, 0 };
    blitDIBScaled(@intFromPtr(&px[1]), @intFromPtr(&header), std.mem.asBytes(&px), 6, 1, 0, 0, 0, 0, 3, 1, null, 0x00CC0020, .{ .w = 6, .h = 1 });
    try testing.expectEqual([6]u32{ 0xFF030201, 0xFF030201, 0xFF070605, 0xFF070605, 0xFF070605, 0xFF070605 }, px);
}

test "blitDIBScaled: 2x upscale repeats source pixels, 1:1 unchanged" {
    // 2x1 top-down 32bpp source scaled into a 4x2 dest rect:
    // sx(dx)=floor(dx*2/4) -> 0,0,1,1; sy likewise (row 0 repeats).
    var src_bytes: [2 * 4]u8 = .{ 10, 20, 30, 0xAA, 40, 50, 60, 0xAA };
    const header = makeDibHeader(2, -1, 32);
    var dest: [4 * 2 * 4]u8 = @splat(0);
    blitDIBScaled(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, 0, 0, 0, 0, 2, 1, null, 0x00CC0020, .{ .w = 4, .h = 2 });
    for (0..2) |y| {
        for (0..4) |x| {
            const di = (y * 4 + x) * 4;
            const want: [4]u8 = if (x < 2) .{ 10, 20, 30, 255 } else .{ 40, 50, 60, 255 };
            try testing.expectEqualSlices(u8, &want, dest[di..][0..4]);
        }
    }
    // 1:1 rect (stretch == blit size) reproduces the unscaled copy.
    @memset(&dest, 0);
    blitDIBScaled(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, 0, 0, 0, 0, 2, 1, null, 0x00CC0020, .{ .w = 2, .h = 1 });
    try testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30, 255 }, dest[0..4]);
    try testing.expectEqualSlices(u8, &[_]u8{ 40, 50, 60, 255 }, dest[4..8]);
    try testing.expectEqual(@as(u8, 0), dest[8]);
}

test "fillRect: fills clamped intersection with BGRA bytes" {
    var buf: [8 * 4 * 4]u8 = @splat(0);
    const fb = FramebufferInfo{ .buf = &buf, .w = 8, .h = 4, .is_screen = false };

    // COLORREF 0x00102030: B=0x10 G=0x20 R=0x30 -> bytes B,G,R,A = 10 20 30 FF
    fb.fillRect(-2, -1, 5, 3, 0x00102030);

    // Row 0: columns 0..2 filled (x from -2..2 clipped to >=0)
    for (0..3) |x| {
        const di = x * 4;
        try testing.expectEqual(@as(u8, 0x10), buf[di + 0]);
        try testing.expectEqual(@as(u8, 0x20), buf[di + 1]);
        try testing.expectEqual(@as(u8, 0x30), buf[di + 2]);
        try testing.expectEqual(@as(u8, 0xFF), buf[di + 3]);
    }
    // Column 3 on row 0 untouched
    try testing.expectEqual(@as(u8, 0), buf[12]);
    // Rows 1..2 fully filled
    try testing.expectEqual(@as(u8, 0x10), buf[4 * 8]);
    // Row 3 untouched
    try testing.expectEqual(@as(u8, 0), buf[4 * 24]);

    // Rect entirely outside the buffer is a no-op
    fb.fillRect(100, 100, 10, 10, 0x00FFFFFF);
    try testing.expectEqual(@as(u8, 0), buf[4 * 24]);
}

test "fillSpan: byte-identical to per-pixel setPixel on clipped spans" {
    // TextOutA's glyph rows go through fillSpan; pin it against a setPixel walk
    // on spans clipped at every edge.
    var got: [8 * 4 * 4]u8 = @splat(0);
    var want: [8 * 4 * 4]u8 = @splat(0);
    const fb_got = FramebufferInfo{ .buf = &got, .w = 8, .h = 4, .is_screen = false };
    const fb_want = FramebufferInfo{ .buf = &want, .w = 8, .h = 4, .is_screen = false };
    const spans = [_]struct { x0: i32, x1: i32, y: i32 }{
        .{ .x0 = 2, .x1 = 5, .y = 1 }, // interior run
        .{ .x0 = -3, .x1 = 2, .y = 0 }, // clipped left
        .{ .x0 = 6, .x1 = 99, .y = 3 }, // clipped right
        .{ .x0 = 0, .x1 = 8, .y = -1 }, // row above
        .{ .x0 = 0, .x1 = 8, .y = 4 }, // row below
        .{ .x0 = 5, .x1 = 5, .y = 2 }, // empty
        .{ .x0 = 7, .x1 = 3, .y = 2 }, // inverted
    };
    for (spans) |s| {
        fb_got.fillSpan(s.x0, s.x1, s.y, 0x00102030);
        var x: i32 = s.x0;
        while (x < s.x1) : (x += 1) fb_want.setPixel(x, s.y, 0x00102030);
    }
    try testing.expectEqualSlices(u8, &want, &got);
}

test "blitDIBToBufferAt: destination entirely off the surface is a no-op" {
    // A guest can hand SetDIBitsToDevice a destination rectangle that starts
    // at or past the surface edge. The clip bounds then invert, and the usize
    // conversions below must not trap: nothing is written.
    const header = makeDibHeader(4, -2, 32);
    var src_bytes: [8 * 4]u8 = @splat(0x7F);
    var dest: [4 * 2 * 4]u8 = @splat(0x11);

    for ([_]struct { x: i32, y: i32 }{
        .{ .x = 4, .y = 0 }, // right of the surface
        .{ .x = 0, .y = 2 }, // below the surface
        .{ .x = 99, .y = 99 }, // far outside on both axes
        .{ .x = -99, .y = 0 }, // far left, source offset pushes the span empty
    }) |off| {
        @memset(&dest, 0x11);
        blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, off.x, off.y, 0, 0, 4, 2, null, 0x00CC0020);
        for (dest) |b| try testing.expectEqual(@as(u8, 0x11), b);
    }
}

test "blitDIBToBufferAt: 32bpp top-down copy with clipping" {
    // 4x2 top-down source. The blit keeps the b,g,r order of its pixels, which
    // is the framebuffer's too, and forces alpha 255.
    var src_bytes: [8 * 4]u8 = undefined;
    for (0..8) |i| {
        src_bytes[i * 4 + 0] = @intCast(i); // B
        src_bytes[i * 4 + 1] = @intCast(i * 2); // G
        src_bytes[i * 4 + 2] = @intCast(i * 3); // R
        src_bytes[i * 4 + 3] = 0xAA; // A (dropped by the blit)
    }
    const expectWord = struct {
        fn f(idx: usize) u32 {
            const b: u32 = @intCast(idx);
            const g: u32 = @intCast(idx * 2);
            const r: u32 = @intCast(idx * 3);
            return 0xFF000000 | (r << 16) | (g << 8) | b;
        }
    }.f;

    const header = makeDibHeader(4, -2, 32); // negative height = top-down
    var dest: [4 * 2 * 4]u8 = @splat(0);

    // Full copy at offset 0
    blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, 0, 0, 0, 0, 4, 2, null, 0x00CC0020);
    for (0..8) |i| {
        try testing.expectEqual(expectWord(i), std.mem.readInt(u32, dest[i * 4 ..][0..4], .little));
    }

    // Clip: shift right by 2 and down by 1: only source cols 0..1 land in dest
    @memset(&dest, 0);
    blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, 2, 1, 0, 0, 4, 2, null, 0x00CC0020);
    // dest row 1, col 2 = src row 0 col 0
    try testing.expectEqual(expectWord(0), std.mem.readInt(u32, dest[(4 + 2) * 4 ..][0..4], .little));
    try testing.expectEqual(expectWord(1), std.mem.readInt(u32, dest[(4 + 3) * 4 ..][0..4], .little));
    // dest row 0 untouched
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, dest[0..4], .little));
}

test "blitDIBToBufferAt: 32bpp bottom-up row order" {
    // Positive biHeight = bottom-up: the first stored row is the BOTTOM
    // image row, so it lands in the last dest row.
    var src_bytes: [4 * 2 * 4]u8 = @splat(0);
    const header_td = makeDibHeader(4, -2, 32);
    const header_bu = makeDibHeader(4, 2, 32);
    var dest: [4 * 2 * 4]u8 = @splat(0);

    // Mark source row 0 (physical) with a recognizable R byte = 0x77.
    @memset(src_bytes[0..16], 0x11);
    @memset(src_bytes[16..32], 0x22);
    src_bytes[2] = 0x77;

    blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header_td), &dest, 4, 2, 0, 0, 0, 0, 4, 2, null, 0x00CC0020);
    try testing.expectEqual(@as(u32, 0xFF771111), std.mem.readInt(u32, dest[0..4], .little)); // top-down: row 0 first

    @memset(&dest, 0);
    blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header_bu), &dest, 4, 2, 0, 0, 0, 0, 4, 2, null, 0x00CC0020);
    try testing.expectEqual(@as(u32, 0xFF771111), std.mem.readInt(u32, dest[4 * 4 ..][0..4], .little)); // bottom-up: row 0 lands last
}

test "blitDIBToBufferAt: 4bpp row stride is padded, not the raw nibble count" {
    // 9 pixels of 4bpp is 5 bytes of nibbles, padded to 8 per row. A 4-byte
    // stride would read the second row from the middle of the first.
    // Palette entry 1 is red (B,G,R), entry 0 is black.
    var header_bytes: [40 + 16]u8 = @splat(0);
    const hdr: *w32.BITMAPINFOHEADER = @ptrCast(@alignCast(&header_bytes));
    hdr.* = makeDibHeader(9, 2, 4);
    header_bytes[40 + 4 + 2] = 0xFF; // palette[1].R

    var src: [16]u8 = @splat(0);
    src[0] = 0x10; // pixel 0 = index 1
    src[8] = 0x10; // row 1, pixel 0 = index 1
    var dest: [9 * 2 * 4]u8 = @splat(0);

    blitDIBToBufferAt(@intFromPtr(&src), @intFromPtr(&header_bytes), &dest, 9, 2, 0, 0, 0, 0, 9, 2, null, 0x00CC0020);
    // Row 0 col 0 is red; row 1 col 0 is red too,
    // which a 4-byte stride would have read as black.
    try testing.expectEqual(@as(u32, 0xFFFF0000), std.mem.readInt(u32, dest[0..4], .little));
    try testing.expectEqual(@as(u32, 0xFFFF0000), std.mem.readInt(u32, dest[9 * 4 ..][0..4], .little));
    try testing.expectEqual(@as(u32, 0xFF000000), std.mem.readInt(u32, dest[4..8], .little));
}

test "blitDIBToBufferAt: SRCPAINT ORs into destination" {
    var src_px = [_]u32{0xFF101010};
    const header = makeDibHeader(1, 1, 32);
    var dest: [4]u8 = .{ 0x00, 0x20, 0x40, 0x80 };
    blitDIBToBufferAt(@intFromPtr(&src_px), @intFromPtr(&header), &dest, 1, 1, 0, 0, 0, 0, 1, 1, null, 0x00EE0086);
    try testing.expectEqual(@as(u8, 0x10), dest[0]);
    try testing.expectEqual(@as(u8, 0x30), dest[1]);
    try testing.expectEqual(@as(u8, 0x50), dest[2]);
    try testing.expectEqual(@as(u8, 0xFF), dest[3]); // alpha forced opaque
}

test "BitBlt: 32bpp SRCCOPY and SRCINVERT reproduce the per-pixel raster ops" {
    // Pins BitBlt's 32bpp SRCCOPY word-copy fast path and the SRCINVERT /
    // SRCPAINT byte ops. Dest pre-filled so unwritten bytes show.
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    var src_bytes: [6 * 4]u8 = undefined;
    for (0..6) |i| {
        src_bytes[i * 4 + 0] = @intCast(i * 17 + 3); // B
        src_bytes[i * 4 + 1] = @intCast(i * 29 + 5); // G
        src_bytes[i * 4 + 2] = @intCast(i * 41 + 7); // R
        src_bytes[i * 4 + 3] = 0xAA; // A (copy path keeps it; others force 255)
    }
    const src_px = @as([6]u32, @bitCast(src_bytes));
    var dest_bytes: [6 * 4]u8 = @splat(0x7F);
    _ = state.registerDib(0xBEEF0030, @intFromPtr(&src_bytes), 3, 2, 32, 0, false);
    _ = state.registerDib(0xBEEF0031, @intFromPtr(&dest_bytes), 3, 2, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0030));
    state.bindDcBitmap(0xCAFE0030, 0xBEEF0030);
    try testing.expect(state.registerDc(0xCAFE0031));
    state.bindDcBitmap(0xCAFE0031, 0xBEEF0031);

    // SRCCOPY: verbatim word copy (alpha included, existing fast-path behavior).
    try testing.expectEqual(@as(i32, 1), BitBlt(0xCAFE0031, 0, 0, 3, 2, 0xCAFE0030, 0, 0, 0x00CC0020));
    for (0..6) |i| try testing.expectEqual(src_px[i], std.mem.readInt(u32, dest_bytes[i * 4 ..][0..4], .little));

    // SRCINVERT: per-channel ^=, alpha forced 255.
    @memset(&dest_bytes, 0x7F);
    try testing.expectEqual(@as(i32, 1), BitBlt(0xCAFE0031, 0, 0, 3, 2, 0xCAFE0030, 0, 0, 0x00660046));
    for (0..6) |i| {
        const s = src_px[i];
        const want: u32 = 0xFF000000 | ((0x7F7F7F ^ s) & 0x00FFFFFF);
        try testing.expectEqual(want, std.mem.readInt(u32, dest_bytes[i * 4 ..][0..4], .little));
    }

    // SRCPAINT: per-channel |=, alpha forced 255.
    @memset(&dest_bytes, 0x7F);
    try testing.expectEqual(@as(i32, 1), BitBlt(0xCAFE0031, 0, 0, 3, 2, 0xCAFE0030, 0, 0, 0x00EE0086));
    for (0..6) |i| {
        const s = src_px[i];
        const want: u32 = 0xFF000000 | ((0x7F7F7F | s) & 0x00FFFFFF);
        try testing.expectEqual(want, std.mem.readInt(u32, dest_bytes[i * 4 ..][0..4], .little));
    }
}

test "StretchBlt: 2x upscale maps source by floor(dx*wSrc/wd)" {

    // Snapshot and restore the shared object/DC tables so this test cannot
    // leak registrations into other tests.
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }

    // 2x1 source scaled to 4x2: sx(dx) = xSrc + floor(dx*2/4) -> 0,0,1,1.
    var src_px = [_]u32{ 0xFF111111, 0xFF222222 };
    var dest_px = @as([(4 * 2)]u32, @splat(0));

    // Caller-owned stack buffers: owned=false so DeleteObject never frees them.
    _ = state.registerDib(0xBEEF0001, @intFromPtr(&src_px), 2, 1, 32, 0, false);
    _ = state.registerDib(0xBEEF0002, @intFromPtr(&dest_px), 4, 2, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0001));
    state.bindDcBitmap(0xCAFE0001, 0xBEEF0001);
    try testing.expect(state.registerDc(0xCAFE0002));
    state.bindDcBitmap(0xCAFE0002, 0xBEEF0002);

    const rc = StretchBlt(0xCAFE0002, 0, 0, 4, 2, 0xCAFE0001, 0, 0, 2, 1, 0x00CC0020);
    try testing.expectEqual(@as(i32, 1), rc);
    for (0..4) |x| {
        const expect: u32 = if (x < 2) src_px[0] else src_px[1];
        for (0..2) |y| {
            try testing.expectEqual(expect, dest_px[y * 4 + x]);
        }
    }
}

test "StretchBlt: negative source origin is a no-op" {
    // A negative xSrc must skip drawing, not panic in a cast to u32.

    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }

    var src_px = [_]u32{0xFF111111};
    var dest_px = @as([(2 * 2)]u32, @splat(0));

    _ = state.registerDib(0xBEEF0003, @intFromPtr(&src_px), 1, 1, 32, 0, false);
    _ = state.registerDib(0xBEEF0004, @intFromPtr(&dest_px), 2, 2, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0003));
    state.bindDcBitmap(0xCAFE0003, 0xBEEF0003);
    try testing.expect(state.registerDc(0xCAFE0004));
    state.bindDcBitmap(0xCAFE0004, 0xBEEF0004);

    const rc = StretchBlt(0xCAFE0004, 0, 0, 2, 2, 0xCAFE0003, -4, -4, 1, 1, 0x00CC0020);
    try testing.expectEqual(@as(i32, 1), rc);
    for (dest_px) |px| try testing.expectEqual(@as(u32, 0), px);
}

test "Ellipse: a full-range guest rectangle returns instead of overflowing the scan counter" {
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    var px = [_]u32{0xFF000000};
    _ = state.registerDib(0xBEEF0010, @intFromPtr(&px), 1, 1, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0010));
    state.bindDcBitmap(0xCAFE0010, 0xBEEF0010);
    // ry is INT32_MAX here, where an i32 counter would trap on y_off += 1.
    const rc = Ellipse(0xCAFE0010, std.math.minInt(i32), std.math.minInt(i32), std.math.maxInt(i32), std.math.maxInt(i32));
    try testing.expectEqual(@as(i32, 1), rc);
    const rc2 = Ellipse(0xCAFE0010, 0, 0, 1, 1);
    try testing.expectEqual(@as(i32, 1), rc2);
}

test "Polygon: a full-range guest polygon returns instead of overflowing the scan counter" {
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    var px = [_]u32{0xFF000000};
    _ = state.registerDib(0xBEEF0011, @intFromPtr(&px), 1, 1, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0011));
    state.bindDcBitmap(0xCAFE0011, 0xBEEF0011);
    const pts = [_]w32.POINT{
        .{ .x = 0, .y = std.math.minInt(i32) },
        .{ .x = 0, .y = std.math.maxInt(i32) },
        .{ .x = 1, .y = 0 },
    };
    const rc = Polygon(0xCAFE0011, @intFromPtr(&pts), 3);
    try testing.expectEqual(@as(i32, 1), rc);
}

test "Polygon fill: spans past x=10000 do not inherit the old sentinel edge" {
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    const W = 20002;
    const H = 3;
    // Propagate OOM as a failure: a skip would drop the sentinel-edge check on
    // constrained runs.
    const px = try std.testing.allocator.alloc(u32, W * H);
    defer std.testing.allocator.free(px);
    @memset(px, 0xFF000000);
    _ = state.registerDib(0xBEEF0012, @intFromPtr(px.ptr), W, H, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0012));
    state.bindDcBitmap(0xCAFE0012, 0xBEEF0012);
    const pts = [_]w32.POINT{
        .{ .x = 15000, .y = 0 },
        .{ .x = 16000, .y = 0 },
        .{ .x = 15500, .y = 2 },
    };
    const rc = Polygon(0xCAFE0012, @intFromPtr(&pts), 3);
    try testing.expectEqual(@as(i32, 1), rc);
    // Sentinel edge: x=10000..14999 must stay the black fill.
    try testing.expectEqual(@as(u32, 0xFF000000), px[10000]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[14999]);
    // Interior is white. Endpoints are redrawn by the black outline pass.
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), px[W + 15500]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[15000]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[16001]);
}

test "Ellipse: brushed filled ellipse keeps white fill, black outline at boundary" {
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    const W = 16;
    const H = 16;
    var px: [W * H]u32 = @splat(0);
    _ = state.registerDib(0xBEEF0020, @intFromPtr(&px), W, H, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE0020));
    state.bindDcBitmap(0xCAFE0020, 0xBEEF0020);
    // White inside, a black outline, and nothing at the right and bottom edge, which
    // the rectangle does not include.
    const rc = Ellipse(0xCAFE0020, 1, 2, 15, 14);
    try testing.expectEqual(@as(i32, 1), rc);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), px[8 * W + 8]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[8 * W + 1]);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), px[8 * W + 13]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[8 * W + 14]);
    try testing.expectEqual(@as(u32, 0), px[8 * W + 15]);
    try testing.expectEqual(@as(u32, 0), px[0]);
}

test "StretchBlt: stepping matches division form byte for byte on odd/clipped sizes" {
    // Extends the 2x-upscale pin: every size below against the division
    // reference floor(dx*wSrc/wd), dest pre-filled, incl. downscale,
    // dest offsets, and BPP<4 final-row path via 24bpp.
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    const Case = struct { sw: u32, sh: u32, dw: u32, dh: u32, ws: i32, hs: i32, xd: i32, yd: i32, bpp: u32, tag: u32 };
    const cases = [_]Case{
        .{ .sw = 3, .sh = 2, .dw = 7, .dh = 5, .ws = 3, .hs = 2, .xd = 0, .yd = 0, .bpp = 32, .tag = 0xB100 },
        .{ .sw = 7, .sh = 5, .dw = 3, .dh = 2, .ws = 7, .hs = 5, .xd = 0, .yd = 0, .bpp = 32, .tag = 0xB101 },
        .{ .sw = 5, .sh = 5, .dw = 9, .dh = 9, .ws = 5, .hs = 5, .xd = 0, .yd = 0, .bpp = 32, .tag = 0xB102 },
        .{ .sw = 4, .sh = 3, .dw = 6, .dh = 6, .ws = 4, .hs = 3, .xd = 4, .yd = 4, .bpp = 32, .tag = 0xB103 },
        .{ .sw = 6, .sh = 4, .dw = 10, .dh = 7, .ws = 6, .hs = 4, .xd = 0, .yd = 0, .bpp = 24, .tag = 0xB104 },
        .{ .sw = 2, .sh = 9, .dw = 11, .dh = 3, .ws = 2, .hs = 9, .xd = 1, .yd = 0, .bpp = 32, .tag = 0xB105 },
    };
    for (cases) |c| {
        const repr: u32 = if (c.bpp == 32) 4 else 3;
        const src_len = ((@as(usize, c.sw) * @as(usize, c.bpp) + 31) / 32) * 4 * @as(usize, c.sh);
        var src: [4096]u8 = undefined;
        for (0..src_len) |i| src[i] = @truncate(i * 29 + 3);
        var dest: [4096]u8 = @splat(0xEE);
        const src_base: u32 = if (c.bpp == 24) 0xB200 else c.tag * 0x1000 + 0x100;
        const dst_base: u32 = c.tag * 0x1000 + 0x200;
        _ = state.registerDib(src_base, @intFromPtr(&src), c.sw, c.sh, @intCast(c.bpp), 0, false);
        _ = state.registerDib(dst_base, @intFromPtr(&dest), c.dw, c.dh, 32, 0, false);
        const src_hdc: u32 = src_base + 1;
        const dst_hdc: u32 = dst_base + 1;
        try testing.expect(state.registerDc(src_hdc));
        state.bindDcBitmap(src_hdc, src_base);
        try testing.expect(state.registerDc(dst_hdc));
        state.bindDcBitmap(dst_hdc, dst_base);
        _ = StretchBlt(dst_hdc, c.xd, c.yd, @intCast(c.dw), @intCast(c.dh), src_hdc, 0, 0, @intCast(c.ws), @intCast(c.hs), 0x00CC0020);

        // Reference: per-pixel division form, same clipping (dest only).
        var want: [4096]u8 = @splat(0xEE);
        for (0..@as(usize, c.dh)) |dy| {
            for (0..@as(usize, c.dw)) |dx| {
                const screen_x = @as(i64, @intCast(dx)) + c.xd;
                const screen_y = @as(i64, @intCast(dy)) + c.yd;
                if (screen_x < 0 or screen_y < 0 or screen_x >= c.dw or screen_y >= c.dh) continue;
                const sx = (dx * @as(usize, @intCast(c.ws))) / @as(usize, c.dw);
                const sy = (dy * @as(usize, @intCast(c.hs))) / @as(usize, c.dh);
                if (sx >= c.sw or sy >= c.sh) continue;
                const sstride: usize = if (c.bpp == 24) ((@as(usize, c.sw) * 24 + 31) / 32) * 4 else @as(usize, c.sw) * repr;
                const si = sy * sstride + sx * repr;
                const di = (@as(usize, @intCast(screen_y)) * c.dw + @as(usize, @intCast(screen_x))) * 4;
                want[di + 0] = src[si + 0];
                want[di + 1] = src[si + 1];
                want[di + 2] = src[si + 2];
                want[di + 3] = if (repr == 4) src[si + 3] else 255;
            }
        }
        const dest_len = @as(usize, c.dw) * c.dh * 4;
        try testing.expectEqualSlices(u8, want[0..dest_len], dest[0..dest_len]);
    }
}

test "BitBlt: 24bpp source rows are padded to four bytes" {
    const saved_objects = state.gdi_objects;
    const saved_object_count = state.gdi_object_count;
    const saved_dcs = state.dc_entries;
    const saved_dc_count = state.dc_count;
    defer {
        state.gdi_objects = saved_objects;
        state.gdi_object_count = saved_object_count;
        state.dc_entries = saved_dcs;
        state.dc_count = saved_dc_count;
    }
    var srcbuf: [24]u8 = @splat(0xEE);
    srcbuf[0] = 10;
    srcbuf[1] = 20;
    srcbuf[2] = 30;
    srcbuf[3] = 40;
    srcbuf[4] = 50;
    srcbuf[5] = 60;
    srcbuf[6] = 70;
    srcbuf[7] = 80;
    srcbuf[8] = 90;
    srcbuf[12] = 15;
    srcbuf[13] = 25;
    srcbuf[14] = 35;
    srcbuf[15] = 45;
    srcbuf[16] = 55;
    srcbuf[17] = 65;
    srcbuf[18] = 75;
    srcbuf[19] = 85;
    srcbuf[20] = 95;
    var dstbuf: [24]u8 = @splat(0);
    _ = state.registerDib(0xBEEF2401, @intFromPtr(&srcbuf), 3, 2, 24, 24, false);
    _ = state.registerDib(0xBEEF2402, @intFromPtr(&dstbuf), 3, 2, 32, 0, false);
    try testing.expect(state.registerDc(0xCAFE2401));
    state.bindDcBitmap(0xCAFE2401, 0xBEEF2401);
    try testing.expect(state.registerDc(0xCAFE2402));
    state.bindDcBitmap(0xCAFE2402, 0xBEEF2402);
    try testing.expectEqual(@as(i32, 1), BitBlt(0xCAFE2402, 0, 0, 3, 2, 0xCAFE2401, 0, 0, 0x00CC0020));
    try testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255 }, dstbuf[0..12]);
    try testing.expectEqualSlices(u8, &[_]u8{ 15, 25, 35, 255, 45, 55, 65, 255, 75, 85, 95, 255 }, dstbuf[12..24]);
}

/// Selects a solid brush of a color into a test DC.
fn testBrush(hdc: usize, color: u32) !void {
    const brush = state.nextHandle();
    try testing.expect(state.registerObject(.{ .handle = brush, .obj_type = .Brush, .data = .{ .brush = .{ .color = color, .style = 0 } } }));
    state.getDc(hdc).?.brush = brush;
}

test "BitBlt, StretchBlt and PatBlt apply the raster operation wingdi.h names" {
    const saved: SavedTables = .take();
    defer saved.restore();
    const S = 0xFF33557F;
    const D = 0xFF0F0FF0;
    const P = 0x00CC3366; // Its COLORREF has the bytes the other way around.
    var src_px: [4]u32 = @splat(S);
    var dst_px: [4]u32 = undefined;
    const src = try testDc(&src_px, 2);
    const dst = try testDc(&dst_px, 2);
    try testBrush(dst, @byteSwap(@as(u32, P)) >> 8);
    const Case = struct { rop: u32, want: u32, source: bool = true };
    for ([_]Case{
        .{ .rop = 0x00CC0020, .want = S }, // SRCCOPY
        .{ .rop = 0x00EE0086, .want = S | D }, // SRCPAINT
        .{ .rop = 0x008800C6, .want = S & D }, // SRCAND
        .{ .rop = 0x00660046, .want = S ^ D }, // SRCINVERT
        .{ .rop = 0x00440328, .want = S & ~@as(u32, D) }, // SRCERASE
        .{ .rop = 0x00330008, .want = ~@as(u32, S) }, // NOTSRCCOPY
        .{ .rop = 0x001100A6, .want = ~@as(u32, S | D) }, // NOTSRCERASE
        .{ .rop = 0x00C000CA, .want = S & P }, // MERGECOPY
        .{ .rop = 0x00BB0226, .want = ~@as(u32, S) | D }, // MERGEPAINT
        .{ .rop = 0x00FB0A09, .want = P | ~@as(u32, S) | D }, // PATPAINT
        .{ .rop = 0x00F00021, .want = P, .source = false }, // PATCOPY
        .{ .rop = 0x005A0049, .want = P ^ D, .source = false }, // PATINVERT
        .{ .rop = 0x00550009, .want = ~@as(u32, D), .source = false }, // DSTINVERT
        .{ .rop = 0x00000042, .want = 0, .source = false }, // BLACKNESS
        .{ .rop = 0x00FF0062, .want = 0xFFFFFF, .source = false }, // WHITENESS
    }) |case| {
        const want = case.want | 0xFF000000;
        dst_px = @splat(D);
        try testing.expectEqual(@as(i32, 1), BitBlt(dst, 1, 0, 1, 2, if (case.source) src else 0, 0, 0, case.rop));
        try testing.expectEqual([4]u32{ D, want, D, want }, dst_px);
        dst_px = @splat(D);
        try testing.expectEqual(@as(i32, 1), StretchBlt(dst, 0, 1, 2, 1, src, 0, 0, 1, 1, case.rop));
        try testing.expectEqual([4]u32{ D, D, want, want }, dst_px);
        dst_px = @splat(D);
        try testing.expectEqual(@as(i32, @intFromBool(!case.source)), PatBlt(dst, 0, 0, 1, 1, case.rop));
        try testing.expectEqual([4]u32{ if (case.source) D else want, D, D, D }, dst_px);
    }
    // Without the source it needs, a blit fails.
    try testing.expectEqual(@as(i32, 0), BitBlt(dst, 0, 0, 1, 1, 0, 0, 0, 0x00CC0020));
}

test "lines and shapes mix with the surface by the DC's ROP2" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [16]u32 = @splat(0xFF123456);
    const hdc = try testDc(&px, 4);
    const pen = state.nextHandle();
    try testing.expect(state.registerObject(.{ .handle = pen, .obj_type = .Pen, .data = .{ .pen = .{ .color = 0xFFFFFF, .width = 0, .style = 0 } } }));
    state.getDc(hdc).?.pen = pen;
    // R2_XORPEN draws a focus frame the first time and removes it the second.
    state.getDc(hdc).?.rop2 = 7;
    try testBrush(hdc, 0);
    _ = Rectangle(hdc, 0, 0, 4, 4);
    for (px, 0..) |p, i| {
        const inside = (i % 4 == 1 or i % 4 == 2) and i / 4 > 0 and i / 4 < 3;
        try testing.expectEqual(@as(u32, if (inside) 0xFF123456 else 0xFFEDCBA9), p);
    }
    _ = Rectangle(hdc, 0, 0, 4, 4);
    try testing.expectEqual(@as([16]u32, @splat(0xFF123456)), px);
    state.getDc(hdc).?.rop2 = 11; // R2_NOP
    _ = LineTo(hdc, 3, 3);
    try testing.expectEqual(@as([16]u32, @splat(0xFF123456)), px);
}

test "drawLine: clipping keeps the pixels of the whole line, and costs nothing outside" {
    var prng = std.Random.DefaultPrng.init(0x11E);
    const r = prng.random();
    var small: [16 * 12]u32 = undefined;
    var large: [100 * 100]u32 = undefined;
    const view: Surface = .{ .buf = std.mem.sliceAsBytes(&small), .w = 16, .h = 12, .is_screen = false };
    const whole: Surface = .{ .buf = std.mem.sliceAsBytes(&large), .w = 100, .h = 100, .is_screen = false };
    for (0..3000) |_| {
        @memset(&small, 0);
        @memset(&large, 0);
        var p: [4]i32 = undefined;
        for (&p) |*v| v.* = r.intRangeAtMost(i32, 0, 99);
        const closed = r.boolean();
        // The same line, seen through a window at (40, 40).
        whole.drawLine(p[0], p[1], p[2], p[3], 0xFFFFFF, closed);
        view.drawLine(p[0] - 40, p[1] - 40, p[2] - 40, p[3] - 40, 0xFFFFFF, closed);
        for (0..12) |y| try testing.expectEqualSlices(u32, large[(y + 40) * 100 + 40 ..][0..16], small[y * 16 ..][0..16]);
        // Bresenham's line, from its first pixel to its last.
        const dx: i32 = @intCast(@abs(p[2] - p[0]));
        const dy: i32 = @intCast(@abs(p[3] - p[1]));
        var lit: usize = 0;
        for (large) |v| lit += @intFromBool(v != 0);
        try testing.expectEqual(@as(usize, @intCast(@max(dx, dy))) + @intFromBool(closed), lit);
        const end = @as(usize, @intCast(p[3])) * 100 + @as(usize, @intCast(p[2]));
        try testing.expectEqual(closed, large[end] != 0);
        if (closed or lit > 0) try testing.expect(large[@as(usize, @intCast(p[1])) * 100 + @as(usize, @intCast(p[0]))] != 0);
    }
    // Four billion steps long: this returns at once only if it is clipped.
    @memset(&small, 0);
    const min = std.math.minInt(i32);
    const max = std.math.maxInt(i32);
    view.drawLine(min, min, max, max, 0xFFFFFF, true);
    for (small, 0..) |v, i| try testing.expectEqual(i % 16 == i / 16, v != 0);
    view.drawLine(min, 20, max, 21, 0xFFFFFF, true);
    view.drawLine(max, min, max - 1, max, 0xFFFFFF, true);
    for (small, 0..) |v, i| try testing.expectEqual(i % 16 == i / 16, v != 0);
}

test "SetDIBits and GetDIBits convert scan lines, counted from the bottom of a bottom-up DIB" {
    const saved: SavedTables = .take();
    defer saved.restore();
    const red = 0xFFFF0000;
    const blue = 0xFF0000FF;
    var px: [2 * 3]u32 = @splat(0xFF000000);
    const hdc = try testDc(&px, 2);
    const bitmap = state.getDc(hdc).?.bitmap;

    var hdr = makeDibHeader(2, 3, 24);
    const rows = [2][8]u8{ .{ 0, 0, 0xFF, 0xFF, 0, 0, 0, 0 }, .{ 0xFF, 0, 0, 0, 0, 0xFF, 0, 0 } }; // red blue, blue red
    // Lines 1 and 2 from the bottom.
    try testing.expectEqual(@as(i32, 2), SetDIBits(0, bitmap, 1, 2, @intFromPtr(&rows), @intFromPtr(&hdr), 0));
    try testing.expectEqual([6]u32{ blue, red, red, blue, 0xFF000000, 0xFF000000 }, px);
    // Only one of two lines fits; the other one is past the top.
    px = @splat(0xFF000000);
    try testing.expectEqual(@as(i32, 1), SetDIBits(0, bitmap, 2, 2, @intFromPtr(&rows), @intFromPtr(&hdr), 0));
    try testing.expectEqual([6]u32{ red, blue, 0xFF000000, 0xFF000000, 0xFF000000, 0xFF000000 }, px);
    try testing.expectEqual(@as(i32, 0), SetDIBits(0, 0x1234, 0, 2, @intFromPtr(&rows), @intFromPtr(&hdr), 0));

    // A header without a bit count asks for a description.
    var info: extern struct { hdr: w32.BITMAPINFOHEADER, colors: [256]u32 } = .{ .hdr = .{}, .colors = @splat(7) };
    try testing.expectEqual(@as(i32, 3), GetDIBits(0, bitmap, 0, 0, 0, @intFromPtr(&info), 0));
    try testing.expectEqual(w32.BITMAPINFOHEADER{ .biWidth = 2, .biHeight = 3, .biBitCount = 32, .biSizeImage = 24 }, info.hdr);
    try testing.expectEqual(@as(u32, 7), info.colors[0]);

    // The top line, as 24bpp.
    info.hdr = hdr;
    var line: [9]u8 = @splat(0x5A);
    try testing.expectEqual(@as(i32, 1), GetDIBits(0, bitmap, 2, 9, @intFromPtr(&line), @intFromPtr(&info), 0));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0xFF, 0xFF, 0, 0 }, line[0..6]);
    try testing.expectEqual(@as(u8, 0x5A), line[8]);
    try testing.expectEqual(@as(u32, 24), info.hdr.biSizeImage);
    // The first line of a top-down DIB is the top one too.
    info.hdr.biHeight = -3;
    line = @splat(0);
    try testing.expectEqual(@as(i32, 1), GetDIBits(0, bitmap, 0, 1, @intFromPtr(&line), @intFromPtr(&info), 0));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0xFF, 0xFF, 0, 0 }, line[0..6]);

    // At 8bpp the color table is part of the answer, and the bits index it.
    info.hdr = makeDibHeader(2, -3, 8);
    var indices: [12]u8 = undefined;
    px = .{ 0xFF000000, 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFFFFFFFF, 0xFF000000 };
    try testing.expectEqual(@as(i32, 3), GetDIBits(0, bitmap, 0, 3, @intFromPtr(&indices), @intFromPtr(&info), 0));
    for (px, [_]usize{ 0, 1, 4, 5, 8, 9 }) |want, at| try testing.expectEqual(want & 0xFFFFFF, info.colors[indices[at]] & 0xFFFFFF);
}

test "a BITMAPCOREINFO has 16-bit dimensions and a color table of RGBTRIPLEs" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [4]u32 = @splat(0);
    const hdc = try testDc(&px, 2);
    const core: extern struct { size: u32 = 12, dims: [4]u16 = .{ 2, 2, 1, 1 }, colors: [2][3]u8 = .{ .{ 0, 0, 0xFF }, .{ 0xFF, 0, 0 } } } = .{};
    const bits = [8]u8{ 0b01000000, 0, 0, 0, 0b10000000, 0, 0, 0 }; // Bottom row first: red blue, then blue red.
    const want = [4]u32{ 0xFF0000FF, 0xFFFF0000, 0xFFFF0000, 0xFF0000FF };
    try testing.expect(StretchDIBits(hdc, 0, 0, 2, 2, 0, 0, 2, 2, @ptrCast(&bits), @ptrCast(&core), 0, 0x00CC0020) > 0);
    try testing.expectEqual(want, px);

    const bitmap = CreateDIBitmap(hdc, @intFromPtr(&core), 4, @intFromPtr(&bits), @intFromPtr(&core), 0);
    defer _ = @import("object.zig").stub_DeleteObject(bitmap);
    px = @splat(0);
    state.bindDcBitmap(hdc, bitmap);
    for (want, 0..) |w, i| try testing.expectEqual(@byteSwap(w << 8), GetPixel(hdc, @intCast(i % 2), @intCast(i / 2)));
}

test "compressed DIBs draw the pixels their codes describe" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var info: extern struct { hdr: w32.BITMAPINFOHEADER, colors: [16]u32 } = .{ .hdr = makeDibHeader(6, 3, 8), .colors = undefined };
    for (&info.colors, 0..) |*c, i| c.* = @intCast(i);
    const Case = struct { bpp: u16, compression: u32, codes: []const u8, want: [18]u8 };
    for ([_]Case{
        .{
            .bpp = 8,
            .compression = 1,
            // Three 5s and an absolute run of three (padded); end of line; a jump
            // of two right and one up; 9 past the right edge; end of bitmap.
            .codes = &.{ 3, 5, 0, 3, 1, 2, 3, 0, 0, 0, 0, 2, 2, 1, 7, 9, 0, 1, 6, 6 },
            .want = .{ 0, 0, 9, 9, 9, 9, 0, 0, 0, 0, 0, 0, 5, 5, 5, 1, 2, 3 },
        },
        .{
            .bpp = 4,
            .compression = 2,
            // Alternating nibbles, an absolute run of five padded to four bytes,
            // and a stream that ends inside a run.
            .codes = &.{ 5, 0x12, 0, 0, 0, 5, 0x34, 0x56, 0x70, 0, 0, 0, 0, 6, 0x88 },
            .want = .{ 8, 8, 0, 0, 0, 0, 3, 4, 5, 6, 7, 0, 1, 2, 1, 2, 1, 0 },
        },
    }) |case| {
        var px: [18]u32 = undefined;
        const hdc = try testDc(&px, 6);
        info.hdr.biBitCount = case.bpp;
        info.hdr.biCompression = case.compression;
        info.hdr.biSizeImage = @intCast(case.codes.len);
        try testing.expect(StretchDIBits(hdc, 0, 0, 6, 3, 0, 0, 6, 3, @ptrCast(case.codes.ptr), @ptrCast(&info), 0, 0x00CC0020) > 0);
        for (case.want, px) |want, p| try testing.expectEqual(@as(u32, 0xFF000000) | want, p);
    }
}

test "BitBlt copies the screen, and a memory DC without a bitmap draws nowhere" {
    const saved: SavedTables = .take();
    defer saved.restore();
    const old = .{ renderer.global_framebuf, renderer.frameWidth(), renderer.frameHeight() };
    defer {
        renderer.global_framebuf = old[0];
        renderer.setFrameWidth(old[1]);
        renderer.setFrameHeight(old[2]);
    }
    var frame: [2]u32 = @splat(0);
    renderer.global_framebuf = std.mem.sliceAsBytes(&frame);
    renderer.setFrameWidth(2);
    renderer.setFrameHeight(1);
    const screen = getFramebufferForDc(0).?;
    screen.setPixel(1, 0, 0x0000C0FF);
    var px: [1]u32 = .{0};
    const dst = try testDc(&px, 1);
    try testing.expectEqual(@as(i32, 1), BitBlt(dst, 0, 0, 1, 1, 0xDC123, 1, 0, 0x00CC0020));
    try testing.expectEqual(@as(u32, 0xFFFFC000), px[0]);
    const empty = @import("dc.zig").CreateCompatibleDC(0);
    _ = PatBlt(empty, 1, 0, 1, 1, 0x00FF0062);
    try testing.expectEqual(@as(u32, 0x0000C0FF), screen.getPixel(1, 0));
}

test "a DC with an origin and an area draws inside it, and logs its text for the frontend" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var px: [8 * 6]u32 = @splat(0);
    const hdc = try testDc(&px, 8);
    var written: [64]u8 = undefined;
    var log: state.TextLog = .{ .writer = .fixed(&written), .look = 2 };
    state.getDc(hdc).?.text_log = &log;
    state.getDc(hdc).?.bk_mode = 1; // TRANSPARENT
    state.getDc(hdc).?.text_color = 0x0000FF;
    const font: Font = .of(hdc);
    _ = TextOutA(hdc, 3, 1, @intFromPtr("a\x01b"), 3);
    var want: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&want, "2 3 1 {d} {d} 255 ab\n", .{ font.drawnWidth(u8, "a\x01b"), font.drawnHeight() }), log.writer.buffered());
    try testing.expectEqual(@as([8 * 6]u32, @splat(0)), px);
    // A run that does not fit is left out whole.
    log.writer.end = written.len - 4;
    _ = TextOutA(hdc, 3, 1, @intFromPtr("ab"), 2);
    try testing.expectEqual(written.len - 4, log.writer.end);
}

test "text of a font the frontend draws is measured, placed and shaded by its sheet" {
    const font_sheet = @import("../../gui/font_sheet.zig");
    const Fake = struct {
        fn draw(sheet: *font_sheet.FontSheet) void {
            sheet.ascent = 1;
            sheet.descent = 1;
            sheet.average_width = 2;
            sheet.widest = 3;
            sheet.cell_width = 2;
            sheet.advances = @splat(2);
            sheet.advances['W'] = 3;
            sheet.coverage = &shaded;
            sheet.finish(true);
        }
        // Each character is a column of full and one of a fifth's cover.
        const shaded: [2 * 2 * 256]u8 = @bitCast(@as([2 * 256][2]u8, @splat(.{ 255, 51 })));
    };
    const saved: SavedTables = .take();
    defer saved.restore();
    const old_draw = font_sheet.draw;
    font_sheet.draw = &Fake.draw;
    defer {
        font_sheet.draw = old_draw;
        font_sheet.reset();
    }
    var px: [8 * 4]u32 = @splat(0xFFFFFFFF);
    const hdc = try testDc(&px, 8);
    state.getDc(hdc).?.bk_mode = 1; // TRANSPARENT
    var size: w32.SIZE = .{};
    const dc = @import("dc.zig");
    _ = dc.GetTextExtentPoint32A(hdc, @intFromPtr("aW"), 2, @intFromPtr(&size));
    try testing.expectEqual(w32.SIZE{ .cx = 5, .cy = 2 }, size);
    _ = dc.SetTextAlign(hdc, 24); // TA_BASELINE
    _ = TextOutA(hdc, 1, 1, @intFromPtr("Wa"), 2);
    const black = 0xFF000000;
    const light = 0xFFCCCCCC;
    const white = 0xFFFFFFFF;
    try testing.expectEqual([8]u32{ white, black, light, white, black, light, white, white }, px[0..8].*);
    try testing.expectEqual(px[0..8].*, px[8..16].*);
    try testing.expectEqual(@as([8]u32, @splat(white)), px[16..24].*);

    // Its own steps, clipped to the rectangle.
    @memset(&px, white);
    const rect: w32.RECT = .{ .left = 0, .top = 0, .right = 5, .bottom = 1 };
    _ = ExtTextOutA(hdc, 0, 1, 4, @intFromPtr(&rect), @intFromPtr("aa"), 2, @intFromPtr(&[2]i32{ 4, 4 }));
    try testing.expectEqual([8]u32{ black, light, white, white, black, white, white, white }, px[0..8].*);
    try testing.expectEqual(@as([8]u32, @splat(white)), px[8..16].*);
}

test "AlphaBlend, TransparentBlt and GradientFill mix colors" {
    const saved: SavedTables = .take();
    defer saved.restore();
    var under: [3]u32 = @splat(0xFFFFFFFF);
    // Premultiplied: half of red, all of it, and nothing.
    var over: [3]u32 = .{ 0x80800000, 0xFFFF0000, 0 };
    const dest = try testDc(&under, 3);
    const src = try testDc(&over, 3);
    try testing.expectEqual(1, AlphaBlend(dest, 0, 0, 3, 1, src, 0, 0, 3, 1, 0x01FF0000));
    try testing.expectEqual([3]u32{ 0xFFFF7F7F, 0xFFFF0000, 0xFFFFFFFF }, under);
    // By the constant alone, 51 of 255.
    under = @splat(0xFF000000);
    try testing.expectEqual(1, AlphaBlend(dest, 1, 0, 1, 1, src, 1, 0, 1, 1, 0x00330000));
    try testing.expectEqual([3]u32{ 0xFF000000, 0xFF330000, 0xFF000000 }, under);
    try testing.expectEqual(0, AlphaBlend(dest, 0, 0, -1, 1, src, 0, 0, 1, 1, 0x00330000));

    under = @splat(0xFF000000);
    over = .{ 0xFF00FF00, 0xFF123456, 0xFF00FF00 };
    try testing.expectEqual(1, TransparentBlt(dest, 0, 0, 3, 1, src, 0, 0, 3, 1, 0x0000FF00));
    try testing.expectEqual([3]u32{ 0xFF000000, 0xFF123456, 0xFF000000 }, under);

    const Vertex = extern struct { x: i32, y: i32, red: u16, green: u16, blue: u16, alpha: u16 };
    const corners = [2]Vertex{ .{ .x = 2, .y = 1, .red = 0, .green = 0, .blue = 0xFF00, .alpha = 0 }, .{ .x = 0, .y = 0, .red = 0xFF00, .green = 0, .blue = 0xFF00, .alpha = 0 } };
    try testing.expectEqual(1, GradientFill(dest, @intFromPtr(&corners), 2, @intFromPtr(&[2]u32{ 0, 1 }), 1, 0));
    try testing.expectEqual([3]u32{ 0xFFFF00FF, 0xFF7F00FF, 0xFF000000 }, under);
    try testing.expectEqual(0, GradientFill(dest, @intFromPtr(&corners), 2, @intFromPtr(&[2]u32{ 0, 2 }), 1, 0));
}
