const std = @import("std");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const state = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

/// GetPixel's "the pixel is not on the surface" sentinel.
const CLR_INVALID: u32 = 0xFFFFFFFF;

/// Bytes in one scan line of a DIB as stored: row padded to a 4-byte
/// boundary (the Win32 DIB rule), i.e. state.dibRowStride. Blits must
/// step by this stride, not width*bytes-per-pixel: a 24bpp row of
/// width 3 is 12 bytes (9 used + 3 pad), and a packed read skews every
/// row after the first (green/magenta fringing on 24bpp sprites).
fn dibStride(dib: state.DibInfo) u64 {
    return state.dibRowStride(dib.width, dib.bpp);
}

/// BS_NULL/BS_HOLLOW (=1): a brush that draws no fill. Style 5 is
/// BS_HATCHED, which does fill, so it must never read as null.
fn brushIsNull(style: i32) bool {
    return style == 1;
}

/// Performs a bit-block transfer of the color data corresponding to a rectangle of pixels
/// from the specified source device context into a destination device context.
/// Implementation status: Partially implemented (supports basic raster operations: SRCCOPY, SRCPAINT, SRCAND, SRCINVERT)
pub fn BitBlt(hdcDest: usize, x: i32, y: i32, cx: i32, cy: i32, hdcSrc: usize, x1: i32, y1: i32, rop: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: BitBlt({d}x{d} @ {d},{d} -> {d},{d} srcDC={x} dstDC={x} rop={x})\n", .{ cx, cy, x1, y1, x, y, hdcSrc, hdcDest, rop });

    const src_dib = state.getDcDibCopy(hdcSrc);
    if (src_dib == null) return 1;
    const src = src_dib.?;

    const dest_dib = state.getDcDibCopy(hdcDest);
    const dest_buf = if (dest_dib) |dib|
        state.dibSurface(&dib)
    else
        renderer.global_framebuf;

    const dest_w = if (dest_dib) |dib| dib.width else renderer.frameWidth();
    const dest_h = if (dest_dib) |dib| dib.height else renderer.frameHeight();

    const src_ptr = @as([*]const u8, @ptrFromInt(src.buffer));
    const src_w = src.width;
    const src_h = src.height;

    const blit_w: i32 = if (cx > 0) cx else 0;
    const blit_h: i32 = if (cy > 0) cy else 0;

    // Clip the blit rectangle to both surfaces up front (i64 math so guest
    // coordinates cannot overflow) so the inner loops run without per-pixel
    // bounds checks. Source pixel (x1+d, y1+d') maps to dest (x+d, y+d').
    const dw: i64 = @intCast(dest_w);
    const dh: i64 = @intCast(dest_h);
    const sw: i64 = @intCast(src_w);
    const sh: i64 = @intCast(src_h);
    const lo_dy: i64 = @max(0, @max(-@as(i64, y), -@as(i64, y1)));
    const hi_dy: i64 = @min(@as(i64, blit_h), @min(dh - @as(i64, y), sh - @as(i64, y1)));
    const lo_dx: i64 = @max(0, @max(-@as(i64, x), -@as(i64, x1)));
    const hi_dx: i64 = @min(@as(i64, blit_w), @min(dw - @as(i64, x), sw - @as(i64, x1)));
    if (hi_dy <= lo_dy or hi_dx <= lo_dx) return 1;

    // A DIB below 8 bits per pixel has no byte-addressable pixel here: the
    // loops below read a whole pixel per iteration, so `bpp / 8` would be 0
    // and the row-span ceiling would divide by it.
    if (src.bpp < 8) return 1;
    const src_bpp: u32 = @as(u32, src.bpp) / 8;
    const src_stride = dibStride(src);
    // The old per-pixel guards skipped pixels whose read crossed the declared
    // w*h*bpp source bound or dest_buf.len. Reads advance monotonically within
    // a row, so one span limit per row reproduces that truncation exactly.
    // u64 math: the product overflows u32 on 32-bit hosts.
    const src_size: u64 = src_stride * src_h;
    const dest_size: u64 = dest_buf.len;
    // A declared source larger than the address space cannot exist; bail
    // instead of wrapping offsets on 32-bit hosts.
    if (src_size > std.math.maxInt(usize)) return 1;

    const op: enum { or_, and_, xor_, copy_ } = switch (rop) {
        0x00EE0086 => .or_, // SRCPAINT
        0x008800C6 => .and_, // SRCAND
        0x00660046 => .xor_, // SRCINVERT
        else => .copy_, // SRCCOPY
    };

    const span: usize = @intCast(hi_dx - lo_dx);
    const first_sx: u64 = @intCast(@as(i64, x1) + lo_dx);
    const first_dx: u64 = @intCast(@as(i64, x) + lo_dx);
    var dy: i64 = lo_dy;
    while (dy < hi_dy) : (dy += 1) {
        const sy_i: i32 = @intCast(@as(i64, y1) + dy);
        const dy_i: i32 = @intCast(@as(i64, y) + dy);
        const sbase: u64 = @as(u64, @intCast(sy_i)) * src_stride + first_sx * src_bpp;
        const dbase: u64 = (@as(u64, @intCast(dy_i)) * dest_w + first_dx) * 4;
        const src_row = src_ptr + @as(usize, @intCast(sbase));
        const dst_row = dest_buf.ptr + @as(usize, @intCast(dbase));

        // Draw pixel k iff sbase + k*bpp + 3 < src_size (ceil division), and
        // iff dbase + k*4 + 3 < dest_size.
        var row_span = span;
        if (sbase + @as(u64, span - 1) * src_bpp + 3 >= src_size) {
            const room: u64 = if (src_size > sbase + 3) src_size - 3 - sbase else 0;
            row_span = @min(row_span, @as(usize, @intCast((room + src_bpp - 1) / src_bpp)));
        }
        if (dbase + @as(u64, span - 1) * 4 + 3 >= dest_size) {
            const room: u64 = if (dest_size > dbase + 3) dest_size - 3 - dbase else 0;
            row_span = @min(row_span, @as(usize, @intCast((room + 3) / 4)));
        }

        if (op == .copy_ and src_bpp == 4) {
            // Fast path: 32bpp SRCCOPY is a contiguous bulk copy.
            @memcpy(dst_row[0 .. row_span * 4], src_row[0 .. row_span * 4]);
            continue;
        }

        for (0..row_span) |k| {
            const si_px = k * src_bpp;
            const di_px = k * 4;
            const r = src_row[si_px + 0];
            const g = src_row[si_px + 1];
            const b = src_row[si_px + 2];
            const a = if (src_bpp == 4) src_row[si_px + 3] else 255;

            switch (op) {
                .or_ => {
                    dst_row[di_px + 0] |= r;
                    dst_row[di_px + 1] |= g;
                    dst_row[di_px + 2] |= b;
                    dst_row[di_px + 3] = 255;
                },
                .and_ => {
                    dst_row[di_px + 0] &= r;
                    dst_row[di_px + 1] &= g;
                    dst_row[di_px + 2] &= b;
                    dst_row[di_px + 3] = 255;
                },
                .xor_ => {
                    dst_row[di_px + 0] ^= r;
                    dst_row[di_px + 1] ^= g;
                    dst_row[di_px + 2] ^= b;
                    dst_row[di_px + 3] = 255;
                },
                .copy_ => {
                    dst_row[di_px + 0] = r;
                    dst_row[di_px + 1] = g;
                    dst_row[di_px + 2] = b;
                    dst_row[di_px + 3] = a;
                },
            }
        }
    }

    if (dest_dib == null) {
        renderer.markScreenDirty();
    }

    return 1;
}

pub fn StretchBlt(hdcDest: usize, xDest: i32, yDest: i32, wDest: i32, hDest: i32, hdcSrc: usize, xSrc: i32, ySrc: i32, wSrc: i32, hSrc: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: StretchBlt({d}x{d} -> {d}x{d})\n", .{ wSrc, hSrc, wDest, hDest });
    if (wSrc <= 0 or hSrc <= 0 or wDest <= 0 or hDest <= 0) return 1;

    const src_dib = state.getDcDibCopy(hdcSrc) orelse return 1;
    const src_ptr = @as([*]const u8, @ptrFromInt(src_dib.buffer));
    const src_w = src_dib.width;
    const src_h = src_dib.height;
    const src_bpp: u32 = @as(u32, src_dib.bpp) / 8;

    const dest_dib = state.getDcDibCopy(hdcDest);
    const dest_buf = if (dest_dib) |dib|
        state.dibSurface(&dib)
    else
        renderer.global_framebuf;
    const dest_w = if (dest_dib) |dib| dib.width else renderer.frameWidth();
    const dest_h = if (dest_dib) |dib| dib.height else renderer.frameHeight();

    // Nearest-neighbor scaling. The source coordinate sx(dx) = xSrc +
    // dx*wSrc/wd is stepped incrementally (error accumulation) so the inner
    // loop needs no integer division; the stepping reproduces
    // floor(dx*wSrc/wd) exactly.
    const wd: u32 = @intCast(wDest);
    const hd: u32 = @intCast(hDest);
    if (xSrc < 0 or ySrc < 0) return 1;
    const xsrc: u32 = @intCast(xSrc);
    const ysrc: u32 = @intCast(ySrc);

    // sx(dx) = xsrc + floor(dx*wSrc/wd) is nondecreasing, so valid dx form a
    // contiguous range [lo_dx, min(hi_dx, cutoff)) where cutoff is the first
    // dx with sx >= src_w.
    const lo_dx: u64 = @min(@as(u64, wd), @max(0, -@as(i64, xDest)));
    const hi_dx: u64 = @min(@as(u64, wd), @max(0, @as(i64, dest_w) - xDest));
    const eff_hi_dx: u64 = blk: {
        if (xsrc >= src_w or wSrc <= 0) break :blk 0;
        // smallest dx with xsrc + dx*wSrc/wd >= src_w (ceil division)
        const ws: u64 = @intCast(wSrc);
        const room: u64 = @as(u64, src_w - xsrc) * wd;
        break :blk @min(hi_dx, (room + ws - 1) / ws);
    };
    const span_x: u64 = if (eff_hi_dx > lo_dx) eff_hi_dx - lo_dx else 0;

    const lo_dy: u64 = @min(@as(u64, hd), @max(0, -@as(i64, yDest)));
    const hi_dy: u64 = @min(@as(u64, hd), @max(0, @as(i64, dest_h) - yDest));
    const eff_hi_dy: u64 = blk: {
        if (ysrc >= src_h or hSrc <= 0) break :blk 0;
        const hs: u64 = @intCast(hSrc);
        const room: u64 = @as(u64, src_h - ysrc) * hd;
        break :blk @min(hi_dy, (room + hs - 1) / hs);
    };
    const span_y: u64 = if (eff_hi_dy > lo_dy) eff_hi_dy - lo_dy else 0;

    if (span_x == 0 or span_y == 0) {
        if (dest_dib == null) renderer.markScreenDirty();
        return 1;
    }

    // Per-row truncation mirroring the old per-pixel guards (monotonic reads).
    const src_stride: u64 = dibStride(src_dib);
    const src_size: u64 = src_stride * src_h;
    const dest_size: u64 = dest_buf.len;
    if (src_size > std.math.maxInt(usize)) {
        if (dest_dib == null) renderer.markScreenDirty();
        return 1;
    }

    const step_x: u64 = @intCast(wSrc);
    const step_y: u64 = @intCast(hSrc);
    // Direct O(1) initialization for clipped start offsets (lo_dy, lo_dx)
    // and quotient+remainder stepping so each step does at most one subtract.
    const y_init = lo_dy * step_y;
    var sy: u64 = ysrc + y_init / hd;
    var err_y: u64 = y_init % hd;
    const step_y_q: u64 = step_y / hd;
    const step_y_r: u64 = step_y % hd;

    const x_init = lo_dx * step_x;
    const init_sx: u64 = xsrc + x_init / wd;
    const init_err_x: u64 = x_init % wd;
    const step_x_q: u64 = step_x / wd;
    const step_x_r: u64 = step_x % wd;

    var dy: u64 = lo_dy;
    while (dy < eff_hi_dy) : (dy += 1) {
        const dpy: usize = @intCast(yDest + @as(i64, @intCast(dy)));
        const dbase: u64 = (@as(u64, dpy) * dest_w + @as(u64, @intCast(xDest))) * 4;
        const dst_row = dest_buf.ptr + @as(usize, @intCast(dbase));

        var row_span = span_x;
        if (dbase + (row_span - 1) * 4 + 3 >= dest_size) {
            const room: u64 = if (dest_size > dbase + 3) dest_size - 3 - dbase else 0;
            row_span = @as(usize, @intCast((room + 3) / 4));
        }
        // Source bound: sx stays < src_w by construction, so reads can only
        // cross the declared end on the DIB's final row when bpp < 4 (the
        // old guard skipped those pixels). Gate that rare case explicitly;
        // scaled sx repeats mean a linear span clamp would be wrong here.
        const risky_row = (sy == src_h - 1);

        var err_x: u64 = init_err_x;
        var sx: u64 = init_sx;
        const sy_base: u64 = sy * src_stride;
        if (src_bpp == 4 and !risky_row) {
            const src_row_ptr = src_ptr + @as(usize, @intCast(sy_base));
            const dst_words: [*]align(1) u32 = @ptrCast(dst_row);
            const src_words: [*]align(1) const u32 = @ptrCast(src_row_ptr);
            var k: usize = 0;
            while (k < row_span) : (k += 1) {
                dst_words[k] = src_words[@intCast(sx)];
                sx += step_x_q;
                err_x += step_x_r;
                if (err_x >= wd) {
                    err_x -= wd;
                    sx += 1;
                }
            }
        } else {
            var k: usize = 0;
            while (k < row_span) : (k += 1) {
                const si: usize = @intCast(sy_base + sx * src_bpp);
                if (risky_row and si + 2 >= src_size) break;
                const di = k * 4;
                dst_row[di + 0] = src_ptr[si + 0];
                dst_row[di + 1] = src_ptr[si + 1];
                dst_row[di + 2] = src_ptr[si + 2];
                dst_row[di + 3] = if (src_bpp == 4) src_ptr[si + 3] else 255;

                sx += step_x_q;
                err_x += step_x_r;
                if (err_x >= wd) {
                    err_x -= wd;
                    sx += 1;
                }
            }
        }

        sy += step_y_q;
        err_y += step_y_r;
        if (err_y >= hd) {
            err_y -= hd;
            sy += 1;
        }
    }

    if (dest_dib == null) renderer.markScreenDirty();
    return 1;
}

/// Parse a BITMAPINFOHEADER at lpbmi and blit pixel data from lpBits into a
/// destination buffer at position (dstX, dstY).
/// Handles 4-bit, 8-bit, 24-bit and 32-bit sources, and bottom-up/top-down.
pub fn blitDIBToBufferAt(lpBits: usize, lpbmi: usize, dest_buf: []u8, dest_w: u32, dest_h: u32, dstX: i32, dstY: i32, srcX: i32, srcY: i32, blitW: u32, blitH: u32, cLines: ?u32, rop: u32) void {
    blitDIBScaled(lpBits, lpbmi, dest_buf, dest_w, dest_h, dstX, dstY, srcX, srcY, blitW, blitH, cLines, rop, null);
}

/// Destination rectangle for StretchDIBits scaling: dest pixel dx in
/// [0,dst_w) samples source floor(dx*src_w/dst_w) (likewise y), the same
/// nearest-neighbour mapping StretchBlt uses. Null = 1:1 copy.
pub const StretchRect = struct { w: u32, h: u32 };

pub fn blitDIBScaled(lpBits: usize, lpbmi: usize, dest_buf: []u8, dest_w: u32, dest_h: u32, dstX: i32, dstY: i32, srcX: i32, srcY: i32, blitW: u32, blitH: u32, cLines: ?u32, rop: u32, stretch: ?StretchRect) void {
    if (lpBits == 0 or lpbmi == 0) return;

    const hdr = @as(*const w32.BITMAPINFOHEADER, @ptrFromInt(lpbmi));
    const bi_width = hdr.biWidth;
    const bi_height_raw = hdr.biHeight;
    const bi_bitcount = hdr.biBitCount;

    if (bi_width <= 0) return;
    const w: u32 = @intCast(bi_width);
    const bottom_up = bi_height_raw > 0;

    // If cLines is provided, the buffer only contains that many scan lines.
    const h: u32 = if (cLines) |cl| cl else @intCast(@abs(@as(i64, bi_height_raw)));

    if (w == 0 or h == 0 or blitW == 0 or blitH == 0) return;

    const src = @as([*]const u8, @ptrFromInt(lpBits));
    if (dest_w == 0 or dest_h == 0) return;

    // Read palette for indexed color modes (4bpp, 8bpp)
    // Palette follows immediately after BITMAPINFOHEADER (each entry is 4 bytes: B,G,R,reserved)
    const palette_ptr = @as([*]const u8, @ptrFromInt(lpbmi + hdr.biSize));

    // Rows are padded to a 4-byte boundary. The width is guest-supplied, so the
    // stride is computed in u64: a wrapped stride would point the row walk at
    // unrelated memory instead of the caller's bits.
    const actual_stride_wide: u64 = switch (bi_bitcount) {
        4, 8, 24, 32 => state.dibRowStride(w, bi_bitcount),
        else => {
            if (trace.enable_tracing) trace.print("GDI32: blitDIB unsupported bpp={d}\n", .{bi_bitcount});
            return;
        },
    };
    if (actual_stride_wide > std.math.maxInt(usize) or actual_stride_wide > std.math.maxInt(u32)) return;
    const actual_row_stride: u32 = @intCast(actual_stride_wide);

    if (bi_bitcount == 4 and trace.enable_tracing) {
        trace.print("GDI32: 4bpp blit, first 4 colors: [{X:0>2}{X:0>2}{X:0>2}, {X:0>2}{X:0>2}{X:0>2}, {X:0>2}{X:0>2}{X:0>2}, {X:0>2}{X:0>2}{X:0>2}]\n", .{ palette_ptr[2], palette_ptr[1], palette_ptr[0], palette_ptr[6], palette_ptr[5], palette_ptr[4], palette_ptr[10], palette_ptr[9], palette_ptr[8], palette_ptr[14], palette_ptr[13], palette_ptr[12] });
    }

    // Clip the blit rectangle to both surfaces up front so the inner loop
    // runs without per-pixel bounds checks. 1:1: logical source column
    // (srcX + d) maps to dest column (dstX + d). Scaled (StretchDIBits):
    // dest index d in [0,stretch) maps to source srcX + floor(d*blitW/
    // stretch.w); the dest walk is clipped to the surface and the source
    // index kept inside [srcX, srcX+blitW) intersect [0,w) by the clip
    // bounds below. A destination rectangle that starts at or past the
    // surface edge leaves hi below lo; clamping keeps the span empty
    // instead of handing the conversions below a negative width.
    const scaled = stretch != null and (stretch.?.w != blitW or stretch.?.h != blitH);
    var lo_dy: i64 = undefined;
    var hi_dy: i64 = undefined;
    var lo_dx: i64 = undefined;
    var hi_dx: i64 = undefined;
    if (scaled) {
        // Dest-index space: d maps to dest (dstX+d), source srcX+floor(d*blitW/stretch).
        lo_dy = @max(0, -@as(i64, dstY));
        hi_dy = @max(lo_dy, @min(@as(i64, stretch.?.h), @as(i64, dest_h) - dstY));
        lo_dx = @max(0, -@as(i64, dstX));
        hi_dx = @max(lo_dx, @min(@as(i64, stretch.?.w), @as(i64, dest_w) - dstX));
        // Keep source indices in range: floor(d*blitW/stretch) < blitW-srcX
        // for d < ceil((blitW-srcX)*stretch/blitW), and < w-srcX likewise.
        // (srcX/srcY are >=0 for StretchDIBits callers; a negative src
        // origin falls back to the 1:1 clip, which rejects it.)
        if (srcX < 0 or srcY < 0) return;
        {
            const room_y: i64 = @min(@as(i64, blitH) - srcY, @as(i64, h) - srcY);
            if (room_y <= 0) return;
            const cap_y: i64 = @intCast((@as(u64, @intCast(room_y)) * stretch.?.h + blitH - 1) / blitH);
            if (hi_dy > cap_y) hi_dy = cap_y;
            const room_x: i64 = @min(@as(i64, blitW) - srcX, @as(i64, w) - srcX);
            if (room_x <= 0) return;
            const cap_x: i64 = @intCast((@as(u64, @intCast(room_x)) * stretch.?.w + blitW - 1) / blitW);
            if (hi_dx > cap_x) hi_dx = cap_x;
        }
    } else {
        lo_dy = @max(0, @max(-@as(i64, srcY), -@as(i64, dstY)));
        hi_dy = @max(lo_dy, @min(@as(i64, blitH), @min(@as(i64, h) - srcY, @as(i64, dest_h) - dstY)));
        lo_dx = @max(0, @max(-@as(i64, srcX), -@as(i64, dstX)));
        hi_dx = @max(lo_dx, @min(@as(i64, blitW), @min(@as(i64, w) - srcX, @as(i64, dest_w) - dstX)));
    }
    if (hi_dy <= lo_dy or hi_dx <= lo_dx) return;

    const BlitOp = enum { or_, and_, xor_, copy_ };
    const op: BlitOp = switch (rop) {
        0x00EE0086 => .or_,
        0x008800C6 => .and_,
        0x00660046 => .xor_,
        else => .copy_,
    };

    const RowKernel = struct {
        inline fn writePixel(comptime rop_op: BlitOp, dst_row: [*]u8, di: usize, r: u8, g: u8, b: u8) void {
            switch (rop_op) {
                .copy_ => {
                    const px: u32 = @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16) | 0xFF000000;
                    @as(*align(1) u32, @ptrCast(dst_row + di)).* = px;
                },
                .or_ => {
                    dst_row[di + 0] |= r;
                    dst_row[di + 1] |= g;
                    dst_row[di + 2] |= b;
                    dst_row[di + 3] = 255;
                },
                .and_ => {
                    dst_row[di + 0] &= r;
                    dst_row[di + 1] &= g;
                    dst_row[di + 2] &= b;
                    dst_row[di + 3] = 255;
                },
                .xor_ => {
                    dst_row[di + 0] ^= r;
                    dst_row[di + 1] ^= g;
                    dst_row[di + 2] ^= b;
                    dst_row[di + 3] = 255;
                },
            }
        }

        inline fn bgrWordToRgba(w_px: u32) u32 {
            // Little-endian BGRX -> RGBA with opaque alpha:
            // byte 0 = R (was byte 2), byte 1 = G (byte 1), byte 2 = B (was byte 0), byte 3 = 0xFF.
            return (w_px & 0x0000FF00) | ((w_px & 0x00FF0000) >> 16) | ((w_px & 0x000000FF) << 16) | 0xFF000000;
        }

        fn runRows(
            comptime bpp: u16,
            comptime is_scaled: bool,
            comptime rop_op: BlitOp,
            src_base: [*]const u8,
            palette: [*]const u8,
            dest: []u8,
            dest_width: u32,
            src_stride: u32,
            src_h_val: u32,
            is_bottom_up: bool,
            dst_x: i32,
            dst_y: i32,
            src_x: i32,
            src_y: i32,
            lo_dx_v: i64,
            hi_dx_v: i64,
            lo_dy_v: i64,
            hi_dy_v: i64,
            blit_w: u32,
            blit_h: u32,
            stretch_w: u32,
            stretch_h: u32,
        ) void {
            const span_x: usize = @intCast(hi_dx_v - lo_dx_v);
            const src_x0: u32 = if (!is_scaled) @intCast(src_x + lo_dx_v) else 0;
            const src_x_u: u64 = if (is_scaled) @intCast(src_x) else 0;
            const x_init: u64 = if (is_scaled) @as(u64, @intCast(lo_dx_v)) * blit_w else 0;
            const init_sx: u64 = if (is_scaled) src_x_u + x_init / stretch_w else 0;
            const init_err_x: u64 = if (is_scaled) x_init % stretch_w else 0;
            const step_x_q: u64 = if (is_scaled) blit_w / stretch_w else 0;
            const step_x_r: u64 = if (is_scaled) blit_w % stretch_w else 0;

            const y_init: u64 = if (is_scaled) @as(u64, @intCast(lo_dy_v)) * blit_h else 0;
            var sy_acc: u64 = if (is_scaled) @as(u64, @intCast(src_y)) + y_init / stretch_h else 0;
            var err_y: u64 = if (is_scaled) y_init % stretch_h else 0;
            const step_y_q: u64 = if (is_scaled) blit_h / stretch_h else 0;
            const step_y_r: u64 = if (is_scaled) blit_h % stretch_h else 0;

            var dy: i64 = lo_dy_v;
            while (dy < hi_dy_v) : (dy += 1) {
                const src_y_logical: u32 = if (is_scaled) @intCast(sy_acc) else @intCast(src_y + dy);
                const src_y_physical: u32 = if (is_bottom_up) src_h_val - 1 - src_y_logical else src_y_logical;
                const src_row = src_base + @as(usize, src_y_physical) * src_stride;

                const screen_y: u32 = @intCast(dst_y + dy);
                var row_span: usize = span_x;
                const dbase: usize = (@as(usize, screen_y) * dest_width + @as(usize, @intCast(dst_x + lo_dx_v))) * 4;
                if (dbase + (row_span - 1) * 4 + 3 >= dest.len) {
                    const room: u64 = if (dest.len > dbase + 3) dest.len - 3 - dbase else 0;
                    row_span = @intCast((room + 3) / 4);
                }
                const dst_row = dest.ptr + dbase;

                var sx_cur: u64 = init_sx;
                var err_x: u64 = init_err_x;

                switch (bpp) {
                    32 => {
                        const src_words: [*]align(1) const u32 = @ptrCast(src_row);
                        const dst_words: [*]align(1) u32 = @ptrCast(dst_row);
                        if (rop_op == .copy_) {
                            if (!is_scaled) {
                                const sw_row = src_words + src_x0;
                                for (0..row_span) |k| {
                                    dst_words[k] = bgrWordToRgba(sw_row[k]);
                                }
                            } else {
                                for (0..row_span) |k| {
                                    dst_words[k] = bgrWordToRgba(src_words[@intCast(sx_cur)]);
                                    sx_cur += step_x_q;
                                    err_x += step_x_r;
                                    if (err_x >= stretch_w) {
                                        err_x -= stretch_w;
                                        sx_cur += 1;
                                    }
                                }
                            }
                        } else {
                            for (0..row_span) |k| {
                                const sx_i: usize = if (is_scaled) @intCast(sx_cur) else @as(usize, src_x0) + k;
                                if (is_scaled) {
                                    sx_cur += step_x_q;
                                    err_x += step_x_r;
                                    if (err_x >= stretch_w) {
                                        err_x -= stretch_w;
                                        sx_cur += 1;
                                    }
                                }
                                const si = sx_i * 4;
                                writePixel(rop_op, dst_row, k * 4, src_row[si + 2], src_row[si + 1], src_row[si + 0]);
                            }
                        }
                    },
                    24 => {
                        if (!is_scaled) {
                            var si: usize = @as(usize, src_x0) * 3;
                            for (0..row_span) |k| {
                                writePixel(rop_op, dst_row, k * 4, src_row[si + 2], src_row[si + 1], src_row[si + 0]);
                                si += 3;
                            }
                        } else {
                            for (0..row_span) |k| {
                                const si: usize = @as(usize, @intCast(sx_cur)) * 3;
                                writePixel(rop_op, dst_row, k * 4, src_row[si + 2], src_row[si + 1], src_row[si + 0]);
                                sx_cur += step_x_q;
                                err_x += step_x_r;
                                if (err_x >= stretch_w) {
                                    err_x -= stretch_w;
                                    sx_cur += 1;
                                }
                            }
                        }
                    },
                    8 => {
                        const pal_words: [*]align(1) const u32 = @ptrCast(palette);
                        const dst_words: [*]align(1) u32 = @ptrCast(dst_row);
                        if (rop_op == .copy_) {
                            if (!is_scaled) {
                                const sr = src_row + src_x0;
                                for (0..row_span) |k| {
                                    dst_words[k] = bgrWordToRgba(pal_words[sr[k]]);
                                }
                            } else {
                                for (0..row_span) |k| {
                                    dst_words[k] = bgrWordToRgba(pal_words[src_row[@intCast(sx_cur)]]);
                                    sx_cur += step_x_q;
                                    err_x += step_x_r;
                                    if (err_x >= stretch_w) {
                                        err_x -= stretch_w;
                                        sx_cur += 1;
                                    }
                                }
                            }
                        } else {
                            for (0..row_span) |k| {
                                const sx_i: usize = if (is_scaled) @intCast(sx_cur) else @as(usize, src_x0) + k;
                                if (is_scaled) {
                                    sx_cur += step_x_q;
                                    err_x += step_x_r;
                                    if (err_x >= stretch_w) {
                                        err_x -= stretch_w;
                                        sx_cur += 1;
                                    }
                                }
                                const pe = @as(usize, src_row[sx_i]) * 4;
                                writePixel(rop_op, dst_row, k * 4, palette[pe + 2], palette[pe + 1], palette[pe + 0]);
                            }
                        }
                    },
                    4 => {
                        for (0..row_span) |k| {
                            const sx_i: usize = if (is_scaled) @intCast(sx_cur) else @as(usize, src_x0) + k;
                            if (is_scaled) {
                                sx_cur += step_x_q;
                                err_x += step_x_r;
                                if (err_x >= stretch_w) {
                                    err_x -= stretch_w;
                                    sx_cur += 1;
                                }
                            }
                            const byte_val = src_row[sx_i >> 1];
                            const color_idx: usize = if ((sx_i & 1) == 0) (byte_val >> 4) else (byte_val & 0x0F);
                            const pe = color_idx * 4;
                            writePixel(rop_op, dst_row, k * 4, palette[pe + 2], palette[pe + 1], palette[pe + 0]);
                        }
                    },
                    else => {},
                }

                if (is_scaled) {
                    sy_acc += step_y_q;
                    err_y += step_y_r;
                    if (err_y >= stretch_h) {
                        err_y -= stretch_h;
                        sy_acc += 1;
                    }
                }
            }
        }

        fn dispatchOp(
            comptime bpp: u16,
            comptime is_scaled: bool,
            rop_op: BlitOp,
            src_base: [*]const u8,
            palette: [*]const u8,
            dest: []u8,
            dest_width: u32,
            src_stride: u32,
            src_h_val: u32,
            is_bottom_up: bool,
            dst_x: i32,
            dst_y: i32,
            src_x: i32,
            src_y: i32,
            lo_dx_v: i64,
            hi_dx_v: i64,
            lo_dy_v: i64,
            hi_dy_v: i64,
            blit_w: u32,
            blit_h: u32,
            stretch_w: u32,
            stretch_h: u32,
        ) void {
            switch (rop_op) {
                .copy_ => runRows(bpp, is_scaled, .copy_, src_base, palette, dest, dest_width, src_stride, src_h_val, is_bottom_up, dst_x, dst_y, src_x, src_y, lo_dx_v, hi_dx_v, lo_dy_v, hi_dy_v, blit_w, blit_h, stretch_w, stretch_h),
                .or_ => runRows(bpp, is_scaled, .or_, src_base, palette, dest, dest_width, src_stride, src_h_val, is_bottom_up, dst_x, dst_y, src_x, src_y, lo_dx_v, hi_dx_v, lo_dy_v, hi_dy_v, blit_w, blit_h, stretch_w, stretch_h),
                .and_ => runRows(bpp, is_scaled, .and_, src_base, palette, dest, dest_width, src_stride, src_h_val, is_bottom_up, dst_x, dst_y, src_x, src_y, lo_dx_v, hi_dx_v, lo_dy_v, hi_dy_v, blit_w, blit_h, stretch_w, stretch_h),
                .xor_ => runRows(bpp, is_scaled, .xor_, src_base, palette, dest, dest_width, src_stride, src_h_val, is_bottom_up, dst_x, dst_y, src_x, src_y, lo_dx_v, hi_dx_v, lo_dy_v, hi_dy_v, blit_w, blit_h, stretch_w, stretch_h),
            }
        }
    };

    const sw_val: u32 = if (scaled) stretch.?.w else 1;
    const sh_val: u32 = if (scaled) stretch.?.h else 1;
    switch (bi_bitcount) {
        32 => if (scaled)
            RowKernel.dispatchOp(32, true, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, sw_val, sh_val)
        else
            RowKernel.dispatchOp(32, false, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, 1, 1),
        24 => if (scaled)
            RowKernel.dispatchOp(24, true, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, sw_val, sh_val)
        else
            RowKernel.dispatchOp(24, false, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, 1, 1),
        8 => if (scaled)
            RowKernel.dispatchOp(8, true, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, sw_val, sh_val)
        else
            RowKernel.dispatchOp(8, false, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, 1, 1),
        4 => if (scaled)
            RowKernel.dispatchOp(4, true, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, sw_val, sh_val)
        else
            RowKernel.dispatchOp(4, false, op, src, palette_ptr, dest_buf, dest_w, actual_row_stride, h, bottom_up, dstX, dstY, srcX, srcY, lo_dx, hi_dx, lo_dy, hi_dy, blitW, blitH, 1, 1),
        else => {},
    }
}

pub fn StretchDIBits(hdc: usize, xDest: i32, yDest: i32, DestWidth: i32, DestHeight: i32, xSrc: i32, ySrc: i32, SrcWidth: i32, SrcHeight: i32, lpBits: ?*const anyopaque, lpbmi: ?*const anyopaque, iUsage: u32, rop: u32) callconv(w32cc.WINAPI) i32 {
    _ = iUsage;
    if (trace.enable_tracing) trace.print("GDI32: StretchDIBits({d}x{d} -> {d}x{d})\n", .{ SrcWidth, SrcHeight, DestWidth, DestHeight });
    const bits_ptr = lpBits orelse return 0;
    const bmi_ptr = lpbmi orelse return 0;

    const dest_dib = state.getDcDibCopy(hdc);
    const dest_buf = if (dest_dib) |dib|
        state.dibSurface(&dib)
    else
        renderer.global_framebuf;

    const dest_w = if (dest_dib) |dib| dib.width else renderer.frameWidth();
    const dest_h = if (dest_dib) |dib| dib.height else renderer.frameHeight();

    // StretchDIBits scales SrcWidth x SrcHeight into DestWidth x
    // DestHeight (negative sizes flip; |size| is the extent). The old
    // call passed the source size as the blit size and ignored the
    // destination size, copying 1:1: a 2x upscale drew at native size.
    const dw: u32 = @intCast(@abs(@as(i64, DestWidth)));
    const dh: u32 = @intCast(@abs(@as(i64, DestHeight)));
    blitDIBScaled(@intFromPtr(bits_ptr), @intFromPtr(bmi_ptr), dest_buf, dest_w, dest_h, xDest, yDest, xSrc, ySrc, @intCast(SrcWidth), @intCast(SrcHeight), null, rop, .{ .w = dw, .h = dh });

    if (dest_dib == null) {
        renderer.markScreenDirty();
    }

    return if (DestHeight > 0) DestHeight else -DestHeight;
}

pub const FramebufferInfo = struct {
    buf: []u8,
    w: u32,
    h: u32,
    is_screen: bool,

    pub fn setPixel(self: *const FramebufferInfo, x: i32, y: i32, color: u32) void {
        if (self.buf.len == 0) return; // headless (.none backend): no framebuffer
        if (x < 0 or y < 0 or x >= @as(i32, @intCast(self.w)) or y >= @as(i32, @intCast(self.h))) return;
        const di: u32 = (@as(u32, @intCast(y)) * self.w + @as(u32, @intCast(x))) * 4;
        // color is a Win32 COLORREF (0x00BBGGRR). The framebuffer is BGRA, so
        // the byte order must be swapped: COLORREF's R (low byte) goes into the
        // framebuffer's R slot (buf+2), B (high byte) into buf+0. The previous
        // code wrote R into the B slot, so every non-gray color rendered
        // red<->blue swapped on screen.
        const b: u8 = @intCast((color >> 16) & 0xFF);
        const g: u8 = @intCast((color >> 8) & 0xFF);
        const r: u8 = @intCast(color & 0xFF);
        self.buf[di + 0] = b; // B
        self.buf[di + 1] = g; // G
        self.buf[di + 2] = r; // R
        self.buf[di + 3] = 255;
    }

    /// Write one horizontal run `[x0, x1)` on row `y` with no per-pixel
    /// bounds checks: the single clip here is exactly `setPixel`'s test
    /// applied to the whole span (x0/x1 clamped to [0, w), row rejected when
    /// y is outside [0, h) or the buffer is empty), so every byte lands
    /// where the per-pixel `setPixel` calls would put it, and nowhere else.
    /// `TextOutA`'s glyph rows are runs of one color, so this replaces a
    /// per-pixel bounds test and index multiply with one clip per row.
    pub fn fillSpan(self: *const FramebufferInfo, x0_in: i32, x1_in: i32, y: i32, color: u32) void {
        if (self.buf.len == 0) return; // headless (.none backend): no framebuffer
        if (y < 0 or y >= @as(i32, @intCast(self.h))) return;
        const x0: u64 = @intCast(@max(0, x0_in));
        const x1_i64: i64 = @max(@as(i64, @intCast(x0)), @as(i64, x1_in));
        const x1: u64 = @min(@as(u64, self.w), @as(u64, @intCast(x1_i64)));
        if (x1 <= x0) return;
        const b: u8 = @intCast((color >> 16) & 0xFF);
        const g: u8 = @intCast((color >> 8) & 0xFF);
        const r: u8 = @intCast(color & 0xFF);
        const row = self.buf.ptr + @as(usize, @intCast(@as(u64, @intCast(y)) * self.w + x0)) * 4;
        const n: usize = @intCast(x1 - x0);
        // One BGRA word per pixel: same bytes as the old byte fill.
        const px: u32 = @as(u32, b) | (@as(u32, g) << 8) | (@as(u32, r) << 16) | 0xFF000000;
        const words: []align(1) u32 = @ptrCast(row[0 .. n * 4]);
        @memset(words, px);
    }

    pub fn getPixel(self: *const FramebufferInfo, x: i32, y: i32) u32 {
        // Win32 reports a read outside the surface as CLR_INVALID, which is
        // not a color: a guest flood fill must be able to tell it apart from
        // an actual black pixel.
        if (self.buf.len == 0) return CLR_INVALID;
        if (x < 0 or y < 0 or x >= @as(i32, @intCast(self.w)) or y >= @as(i32, @intCast(self.h))) return CLR_INVALID;
        const di: u32 = (@as(u32, @intCast(y)) * self.w + @as(u32, @intCast(x))) * 4;
        // Invert of setPixel: framebuffer is BGRA, COLORREF is 0x00BBGGRR.
        const b = @as(u32, self.buf[di + 0]);
        const g = @as(u32, self.buf[di + 1]);
        const r = @as(u32, self.buf[di + 2]);
        return (b << 16) | (g << 8) | r;
    }

    pub fn drawLine(self: *const FramebufferInfo, x0: i32, y0: i32, x1: i32, y1: i32, color: u32) void {
        var cx = x0;
        var cy = y0;
        // i64: a full-width line needs 2*|dx| + |dy| headroom, which is 33
        // bits, and x1 - x0 overflows i32 across the sign boundary.
        const dx: i64 = @intCast(@abs(@as(i64, x1) - x0));
        // Bresenham requires dy NEGATIVE (the error term accumulates toward
        // zero). With a positive dy both branches fired each step and the walk
        // filled the entire bounding box instead of drawing a line.
        const dy: i64 = -@as(i64, @intCast(@abs(@as(i64, y1) - y0)));
        const sx: i32 = if (x0 < x1) 1 else -1;
        const sy: i32 = if (y0 < y1) 1 else -1;
        var err = dx + dy;

        while (true) {
            self.setPixel(cx, cy, color);
            if (cx == x1 and cy == y1) break;
            const e2 = 2 * err;
            if (e2 >= dy) {
                err += dy;
                cx += sx;
            }
            if (e2 <= dx) {
                err += dx;
                cy += sy;
            }
        }
    }

    pub fn fillRect(self: *const FramebufferInfo, x: i32, y: i32, w: i32, h: i32, color: u32) void {
        if (self.buf.len == 0) return; // headless (.none backend): no framebuffer
        // Clip once so the row fills below need no per-pixel bounds checks.
        const x0: u64 = @intCast(@max(0, x));
        const y0: u64 = @intCast(@max(0, y));
        const x1: u64 = @min(@as(u64, self.w), @as(u64, @intCast(@max(x0, @as(i64, x) + w))));
        const y1: u64 = @min(@as(u64, self.h), @as(u64, @intCast(@max(y0, @as(i64, y) + h))));
        if (x1 <= x0 or y1 <= y0) return;

        // COLORREF 0x00BBGGRR -> BGRA word (little-endian byte order B,G,R,A).
        const px: u32 = ((color >> 16) & 0xFF) | (((color >> 8) & 0xFF) << 8) | ((color & 0xFF) << 16) | 0xFF000000;
        const n: usize = @intCast(x1 - x0);
        var cy: u64 = y0;
        while (cy < y1) : (cy += 1) {
            const row = self.buf.ptr + @as(usize, @intCast(cy * self.w + x0)) * 4;
            const words: []align(1) u32 = @ptrCast(row[0 .. n * 4]);
            @memset(words, px);
        }
    }
};

pub fn getFramebufferForDc(hdc: usize) ?FramebufferInfo {
    if (state.getDcDibCopy(hdc)) |dib| {
        return FramebufferInfo{
            .buf = state.dibSurface(&dib),
            .w = dib.width,
            .h = dib.height,
            .is_screen = false,
        };
    } else {
        return FramebufferInfo{
            .buf = renderer.global_framebuf,
            .w = renderer.frameWidth(),
            .h = renderer.frameHeight(),
            .is_screen = true,
        };
    }
}

pub fn TextOutA(hdc: usize, x: i32, y: i32, lpString: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    if (lpString == 0 or c <= 0) return 1;
    if (getFramebufferForDc(hdc)) |fb| {
        const font = @import("font5x7.zig");
        const dc_entry = state.copyDc(hdc);
        const bg_color = if (dc_entry) |dc| dc.bk_color else 0x00FFFFFF;
        const fg_color = if (dc_entry) |dc| dc.text_color else 0x00000000;
        const bk_mode = if (dc_entry) |dc| dc.bk_mode else 2;

        // lpString is a guest VA (usize param — not auto-translated).
        const src = @as([*]const u8, @ptrFromInt(trace.addr(lpString)));
        const count: usize = @intCast(@min(c, 4096));

        // Draw opaque background over the whole text run first.
        if (bk_mode == 2) {
            const width = @as(i32, @intCast(count)) * font.glyph_width;
            fb.fillRect(x, y, width, font.glyph_height, bg_color);
        }

        // Render each glyph with the 5x7 bitmap font. Each row of a glyph
        // is a 5-bit mask: consecutive set bits form one run written with a
        // single clipped span fill (same pixels, same order as the
        // per-pixel setPixel walk), so TextOutA pays one bounds test per
        // run instead of one per pixel.
        var gx: i32 = x;
        for (0..count) |i| {
            const ch = src[i];
            if (ch == '\n' or ch == '\r') continue;
            const rows = font.glyphForChar(ch);
            var row: i32 = 0;
            while (row < font.glyph_height) : (row += 1) {
                const bits = rows[@intCast(row)];
                var col: i32 = 0;
                while (col < 5) {
                    if ((bits >> @intCast(col)) & 1 == 0) {
                        col += 1;
                        continue;
                    }
                    var run_end: i32 = col + 1;
                    while (run_end < 5 and (bits >> @intCast(run_end)) & 1 != 0) run_end += 1;
                    fb.fillSpan(gx + col, gx + run_end, y + row, fg_color);
                    col = run_end;
                }
            }
            gx += font.glyph_width;
        }
        if (fb.is_screen) renderer.markScreenDirty();
    }
    return 1;
}

pub fn TextOutW(hdc: usize, x: i32, y: i32, lpString: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    // Narrow each wchar that the 5x7 face covers (CP1252) to its byte, then
    // reuse the A renderer. A wchar above that range has no glyph: mapping it
    // to '?' keeps a Cyrillic or CJK run from drawing the low byte of an
    // unrelated letter.
    if (lpString == 0 or c <= 0) return 1;
    var narrow_buf: [4096]u8 = undefined;
    const count: usize = @intCast(@min(c, 4096));
    const wsrc = @as([*]const u16, @ptrFromInt(trace.addr(lpString)));
    for (0..count) |i| {
        narrow_buf[i] = if (wsrc[i] <= 0xFF) @intCast(wsrc[i]) else '?';
    }
    return TextOutA(hdc, x, y, @intFromPtr(&narrow_buf), @intCast(count));
}

pub fn SetPixel(hdc: usize, x: i32, y: i32, color: u32) callconv(w32cc.WINAPI) u32 {
    if (getFramebufferForDc(hdc)) |fb| {
        fb.setPixel(x, y, color);
        if (fb.is_screen) renderer.markScreenDirty();
    }
    return color;
}

pub fn GetPixel(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) u32 {
    if (getFramebufferForDc(hdc)) |fb| {
        return fb.getPixel(x, y);
    }
    return CLR_INVALID;
}

// Map DC handle to its current path position. Process-global today (should
// be per-DC), so the x/y pair is read and written under gdi_mutex: two guest
// threads drawing at once otherwise tore the pair (x of one LineTo, y of
// another) and drew from a point neither moved to.
var current_pos_x: i32 = 0;
var current_pos_y: i32 = 0;

pub fn MoveToEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    if (lppt != 0) {
        const pt = @as(*w32.POINT, @ptrFromInt(lppt));
        pt.x = current_pos_x;
        pt.y = current_pos_y;
    }
    current_pos_x = x;
    current_pos_y = y;
    return 1;
}

pub fn LineTo(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    if (getFramebufferForDc(hdc)) |fb| {
        var pen_color: u32 = 0; // Black
        if (state.copyDc(hdc)) |dc| {
            if (state.copyObject(dc.pen)) |obj| {
                if (obj.obj_type == .Pen) pen_color = obj.data.pen.color;
            }
        }
        state.gdi_mutex.lock();
        const from_x = current_pos_x;
        const from_y = current_pos_y;
        current_pos_x = x;
        current_pos_y = y;
        state.gdi_mutex.unlock();
        fb.drawLine(from_x, from_y, x, y, pen_color);
        if (fb.is_screen) renderer.markScreenDirty();
    } else {
        state.gdi_mutex.lock();
        current_pos_x = x;
        current_pos_y = y;
        state.gdi_mutex.unlock();
    }
    return 1;
}

pub fn Rectangle(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    if (getFramebufferForDc(hdc)) |fb| {
        var pen_color: u32 = 0; // Black
        var pen_style: i32 = 0; // Solid
        var brush_color: u32 = 0x00FFFFFF; // White
        var brush_style: i32 = 0; // Solid

        if (state.copyDc(hdc)) |dc| {
            if (state.copyObject(dc.pen)) |obj| {
                if (obj.obj_type == .Pen) {
                    pen_color = obj.data.pen.color;
                    pen_style = obj.data.pen.style;
                }
            }
            if (state.copyObject(dc.brush)) |obj| {
                if (obj.obj_type == .Brush) {
                    brush_color = obj.data.brush.color;
                    brush_style = obj.data.brush.style;
                }
            }
        }

        const w = if (right > left) right - left else 0;
        const h = if (bottom > top) bottom - top else 0;

        // BS_NULL/BS_HOLLOW (style 1) draws no fill; BS_HATCHED (5) does.
        if (!brushIsNull(brush_style)) {
            fb.fillRect(left + 1, top + 1, w - 2, h - 2, brush_color);
        }

        // Draw Outline (if pen not NULL)
        if (pen_style != 5) {
            fb.drawLine(left, top, right - 1, top, pen_color); // Top
            fb.drawLine(right - 1, top, right - 1, bottom - 1, pen_color); // Right
            fb.drawLine(right - 1, bottom - 1, left, bottom - 1, pen_color); // Bottom
            fb.drawLine(left, bottom - 1, left, top, pen_color); // Left
        }

        if (fb.is_screen) renderer.markScreenDirty();
    }
    return 1;
}

pub fn SetDIBitsToDevice(hdc: usize, xDest: i32, yDest: i32, w: u32, h: u32, xSrc: i32, ySrc: i32, StartScan: u32, cLines: u32, lpvBits: ?*const anyopaque, lpbmi: ?*const anyopaque, ColorUse: u32) callconv(w32cc.WINAPI) i32 {
    _ = ColorUse;
    const bits_ptr = lpvBits orelse return 0;
    const bmi_ptr = lpbmi orelse return 0;
    const hdr = @as(*const w32.BITMAPINFOHEADER, @ptrCast(@alignCast(bmi_ptr)));
    if (trace.enable_tracing) trace.print("GDI32: SetDIBitsToDevice(dst={d},{d} slice={d}x{d} @ {d},{d} start={d} lines={d} bits={x} biW={d} biH={d})\n", .{ xDest, yDest, w, h, xSrc, ySrc, StartScan, cLines, @intFromPtr(bits_ptr), hdr.biWidth, hdr.biHeight });

    const dest_dib = state.getDcDibCopy(hdc);
    const dest_buf = if (dest_dib) |dib|
        state.dibSurface(&dib)
    else
        renderer.global_framebuf;

    const dest_w = if (dest_dib) |dib| dib.width else renderer.frameWidth();
    const dest_h = if (dest_dib) |dib| dib.height else renderer.frameHeight();

    blitDIBToBufferAt(@intFromPtr(bits_ptr), @intFromPtr(bmi_ptr), dest_buf, dest_w, dest_h, xDest, yDest, xSrc, ySrc, w, h, cLines, 0x00CC0020); // SRCCOPY

    if (dest_dib == null) {
        renderer.markScreenDirty();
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

pub fn stub_GetDIBits(hdc: usize, hbm: usize, start: u32, cLines: u32, lpvBits: usize, lpbmi: usize, usage: u32) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    _ = hbm;
    _ = start;
    _ = cLines;
    _ = lpvBits;
    _ = lpbmi;
    _ = usage;
    return 0;
}

pub fn PatBlt(hdc: usize, x: i32, y: i32, w: i32, h: i32, rop: u32) callconv(w32cc.WINAPI) i32 {
    if (getFramebufferForDc(hdc)) |fb| {
        var color: u32 = 0x00FFFFFF; // Default white

        // BLACKNESS = 0x00000042, WHITENESS = 0x00FF0062
        if (rop == 0x00000042) {
            color = 0x00000000; // Black
        } else if (rop == 0x00FF0062) {
            color = 0x00FFFFFF; // White
        } else {
            // PATCOPY (0x00F00021) or default: use the DC's selected brush color
            if (state.copyDc(hdc)) |dc| {
                if (state.copyObject(dc.brush)) |obj| {
                    if (obj.obj_type == .Brush) color = obj.data.brush.color;
                }
            }
        }

        fb.fillRect(x, y, w, h, color);
        if (fb.is_screen) renderer.markScreenDirty();
    }
    return 1;
}

/// ExtTextOutA: extended text output with opaque rectangle and character positioning.
/// Implementation status: Partially implemented (delegates to TextOutA after optional opaque rect)
pub fn ExtTextOutA(hdc: usize, x: i32, y: i32, options: u32, lprect: usize, lpString: usize, c: u32, lpDx: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpDx;
    // ETO_OPAQUE = 0x0002
    if (options & 0x0002 != 0 and lprect != 0) {
        // Fill opaque background rectangle
        if (getFramebufferForDc(hdc)) |fb| {
            const bg_color = if (state.copyDc(hdc)) |dc_e| dc_e.bk_color else 0x00FFFFFF;
            const left = @as(*const i32, @ptrFromInt(lprect)).*;
            const top = @as(*const i32, @ptrFromInt(lprect + 4)).*;
            const right = @as(*const i32, @ptrFromInt(lprect + 8)).*;
            const bot = @as(*const i32, @ptrFromInt(lprect + 12)).*;
            const w: i32 = @intCast(@min(@as(i64, right) - left, std.math.maxInt(i32)));
            const h: i32 = @intCast(@min(@as(i64, bot) - top, std.math.maxInt(i32)));
            fb.fillRect(left, top, @max(w, 0), @max(h, 0), bg_color);
            if (fb.is_screen) renderer.markScreenDirty();
        }
    }
    return TextOutA(hdc, x, y, lpString, @intCast(c));
}

/// ExtTextOutW: Unicode variant delegates to ExtTextOutA.
pub fn ExtTextOutW(hdc: usize, x: i32, y: i32, options: u32, lprect: usize, lpString: usize, c: u32, lpDx: usize) callconv(w32cc.WINAPI) i32 {
    return ExtTextOutA(hdc, x, y, options, lprect, lpString, c, lpDx);
}

pub fn stub_IntersectClipRect(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    _ = left;
    _ = top;
    _ = right;
    _ = bottom;
    return 1; // SIMPLEREGION
}

pub fn stub_ExcludeClipRect(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    _ = left;
    _ = top;
    _ = right;
    _ = bottom;
    return 1;
}

pub fn stub_CombineRgn(hrgnDst: usize, hrgnSrc1: usize, hrgnSrc2: usize, iMode: i32) callconv(w32cc.WINAPI) i32 {
    _ = hrgnDst;
    _ = hrgnSrc1;
    _ = hrgnSrc2;
    _ = iMode;
    return 1;
}

pub fn Ellipse(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    const fb = getFramebufferForDc(hdc) orelse return 1;

    var brush_color: u32 = 0x00FFFFFF;
    var brush_null = false;
    var pen_color: u32 = 0x00000000;

    if (state.copyDc(hdc)) |dc| {
        if (state.copyObject(dc.brush)) |obj| {
            if (obj.obj_type == .Brush) {
                brush_color = obj.data.brush.color;
                if (brushIsNull(obj.data.brush.style)) brush_null = true;
            }
        }
        if (state.copyObject(dc.pen)) |obj| {
            if (obj.obj_type == .Pen) pen_color = obj.data.pen.color;
        }
    }

    // Guest rectangles are unconstrained i32 values, so the sums and
    // differences widen: an extreme rectangle must not overflow here. After
    // halving, every result still fits in i32 by construction.
    const cx: i32 = @intCast(@divTrunc(@as(i64, left) + right, 2));
    const cy: i32 = @intCast(@divTrunc(@as(i64, top) + bottom, 2));
    const rx: i32 = @intCast(@divTrunc(@as(i64, right) - left, 2));
    const ry: i32 = @intCast(@divTrunc(@as(i64, bottom) - top, 2));

    if (rx <= 0 or ry <= 0) return 1;

    // The scan counter is i64: with ry at INT32_MAX (a full-height guest
    // rectangle) an i32 `y_off += 1` past ry overflows and traps.
    // Intersecting the span with the surface first also keeps a gigantic
    // ellipse from scanning billions of off-screen rows; rows outside the
    // framebuffer cannot draw anything.
    const row_lo: i64 = @max(-@as(i64, ry), @as(i64, -cy));
    const row_hi: i64 = @min(@as(i64, ry), @as(i64, fb.h) - 1 - cy);

    // Hoisted verbatim: rx/ry are fixed for the whole ellipse, so their
    // float conversions and ryf*ryf need not be rebuilt per row. Each
    // ratio keeps its original operands, so the sqrt input is identical.
    const ryf: f64 = @floatFromInt(ry);
    const rxf: f64 = @floatFromInt(rx);
    const ry_sq = ryf * ryf;

    // One scanline walk serves both passes: each row's x_span is computed
    // once (sqrt and float conversion) instead of twice. The fill must land
    // before that row's outline pixels, exactly as the two-pass form did
    // (fill for every row, then outline for every row), because the outline
    // overwrites the fill at cx ± x_span. Rows are independent, so drawing
    // a row's fill immediately before its own outline is byte-identical.
    var y_off = row_lo;
    while (y_off <= row_hi) : (y_off += 1) {
        // x^2/rx^2 + y^2/ry^2 = 1 → x = rx * sqrt(1 - y^2/ry^2)
        const yf: f64 = @floatFromInt(y_off);
        const ratio = 1.0 - (yf * yf) / ry_sq;
        if (ratio < 0) continue;
        const x_span: i32 = @intFromFloat(rxf * @sqrt(ratio));
        const yy: i32 = @intCast(@as(i64, cy) + y_off);
        if (!brush_null) {
            // The fill covers both boundary pixels too; without the +1 the
            // centre row stopped one column short of the drawn outline.
            // cx ± x_span stays inside [left, right], but twice the span can
            // exceed i32 for a full-width rectangle.
            const span: i32 = @intCast(@min(@as(i64, x_span) * 2 + 1, std.math.maxInt(i32)));
            fb.fillRect(cx - x_span, yy, span, 1, brush_color);
        }
        fb.setPixel(cx + x_span, yy, pen_color);
        fb.setPixel(cx - x_span, yy, pen_color);
    }

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn RoundRect(hdc: usize, left: i32, top: i32, right: i32, bottom: i32, width: i32, height: i32) callconv(w32cc.WINAPI) i32 {
    // Simplified: draw as a plain rectangle (corner rounding is cosmetic)
    _ = width;
    _ = height;
    return Rectangle(hdc, left, top, right, bottom);
}

pub fn Polygon(hdc: usize, apt: usize, cpt: i32) callconv(w32cc.WINAPI) i32 {
    if (apt == 0 or cpt < 3) return 1;
    const fb = getFramebufferForDc(hdc) orelse return 1;

    var pen_color: u32 = 0x00000000;
    var brush_color: u32 = 0x00FFFFFF;
    var brush_null = false;

    if (state.copyDc(hdc)) |dc| {
        if (state.copyObject(dc.pen)) |obj| {
            if (obj.obj_type == .Pen) pen_color = obj.data.pen.color;
        }
        if (state.copyObject(dc.brush)) |obj| {
            if (obj.obj_type == .Brush) {
                brush_color = obj.data.brush.color;
                if (brushIsNull(obj.data.brush.style)) brush_null = true;
            }
        }
    }

    const pts = @as([*]const w32.POINT, @ptrFromInt(apt));
    const count: usize = @intCast(cpt);

    // Simple fill: find bounding box and use scanline with even-odd rule
    if (!brush_null) {
        var min_y: i32 = pts[0].y;
        var max_y: i32 = pts[0].y;
        for (0..count) |i| {
            if (pts[i].y < min_y) min_y = pts[i].y;
            if (pts[i].y > max_y) max_y = pts[i].y;
        }
        // i64 counter: `scan_y += 1` past INT32_MAX would overflow, and
        // rows outside the surface cannot draw; intersecting with the
        // framebuffer keeps a full-height polygon off billions of rows.
        var scan_y_i64: i64 = @max(@as(i64, min_y), 0);
        const scan_hi: i64 = @min(@as(i64, max_y), @as(i64, fb.h) - 1);
        while (scan_y_i64 <= scan_hi) : (scan_y_i64 += 1) {
            const scan_y: i32 = @intCast(scan_y_i64);
            // Count intersections with each edge. The span starts empty
            // (null) rather than at a magic ±10000: a guest polygon past
            // x=10000 on a wider DIB surface must not inherit the sentinel
            // as a fill edge, and a polygon entirely left of -10000 must
            // not fill from its true edge to the sentinel.
            var min_x: ?i32 = null;
            var max_x: ?i32 = null;
            var crossings: u32 = 0;
            for (0..count) |i| {
                const j = (i + 1) % count;
                const y0 = pts[i].y;
                const y1 = pts[j].y;
                // Cheap integer y-range test first (the divisor is non-zero
                // exactly when this passes), so the i64 multiply/divide below
                // runs only for edges the scanline actually crosses. The test
                // itself is verbatim: same operands, same result.
                const lo_y = @min(y0, y1);
                const hi_y = @max(y0, y1);
                if (scan_y < lo_y or scan_y >= hi_y) continue;
                crossings += 1;
                const x0 = pts[i].x;
                const x1 = pts[j].x;
                // i64: (scan_y - y0) * (x1 - x0) overflows i32 on a tall
                // edge spanning a wide x range.
                const ix: i32 = @intCast(x0 + @divTrunc((@as(i64, scan_y) - y0) * (@as(i64, x1) - x0), @as(i64, y1) - y0));
                min_x = if (min_x) |m| @min(m, ix) else ix;
                max_x = if (max_x) |m| @max(m, ix) else ix;
            }
            if (crossings >= 2) {
                if (min_x) |lo| {
                    if (max_x) |hi| {
                        // hi - lo overflows i32 on a full-range span; saturate
                        // and let fillRect clip to the surface.
                        const span: i64 = @as(i64, hi) - lo;
                        fb.fillRect(lo, scan_y, @intCast(@min(span, std.math.maxInt(i32))), 1, brush_color);
                    }
                }
            }
        }
    }

    // Draw outline
    for (0..count) |i| {
        const j = (i + 1) % count;
        fb.drawLine(pts[i].x, pts[i].y, pts[j].x, pts[j].y, pen_color);
    }

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn Polyline(hdc: usize, apt: usize, cpt: i32) callconv(w32cc.WINAPI) i32 {
    if (apt == 0 or cpt < 2) return 1;
    const fb = getFramebufferForDc(hdc) orelse return 1;

    var pen_color: u32 = 0x00000000;
    if (state.copyDc(hdc)) |dc| {
        if (state.copyObject(dc.pen)) |obj| {
            if (obj.obj_type == .Pen) pen_color = obj.data.pen.color;
        }
    }

    const pts = @as([*]const w32.POINT, @ptrFromInt(apt));
    const count: usize = @intCast(cpt);
    for (1..count) |i| {
        fb.drawLine(pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y, pen_color);
    }

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

// Tests

const testing = @import("std").testing;

fn makeDibHeader(w: i32, h: i32, bpp: u16) w32.BITMAPINFOHEADER {
    var hdr = std.mem.zeroes(w32.BITMAPINFOHEADER);
    hdr.biSize = @sizeOf(w32.BITMAPINFOHEADER);
    hdr.biWidth = w;
    hdr.biHeight = h;
    hdr.biBitCount = bpp;
    return hdr;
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
            // Dest byte order is the blit's long-standing r,g,b,255
            // (see the 32bpp copy test above): src (10,20,30) -> (30,20,10).
            const want: [4]u8 = if (x < 2) .{ 30, 20, 10, 255 } else .{ 60, 50, 40, 255 };
            try testing.expectEqualSlices(u8, &want, dest[di..][0..4]);
        }
    }
    // 1:1 rect (stretch == blit size) reproduces the unscaled copy.
    @memset(&dest, 0);
    blitDIBScaled(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, 0, 0, 0, 0, 2, 1, null, 0x00CC0020, .{ .w = 2, .h = 1 });
    try testing.expectEqualSlices(u8, &[_]u8{ 30, 20, 10, 255 }, dest[0..4]);
    try testing.expectEqualSlices(u8, &[_]u8{ 60, 50, 40, 255 }, dest[4..8]);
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
    // TextOutA's glyph rows go through fillSpan; pin it against the
    // setPixel walk it replaces on spans clipped at every edge.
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
    // at or past the surface edge. The clip bounds then invert, which used to
    // trap the usize conversions below instead of writing nothing.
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
    // 4x2 top-down source. Source pixels are byte triplets (b,g,r); the blit
    // writes dest in its long-standing r,g,b order and forces alpha 255.
    var src_bytes: [8 * 4]u8 = undefined;
    for (0..8) |i| {
        src_bytes[i * 4 + 0] = @intCast(i); // B
        src_bytes[i * 4 + 1] = @intCast(i * 2); // G
        src_bytes[i * 4 + 2] = @intCast(i * 3); // R
        src_bytes[i * 4 + 3] = 0xAA; // A (dropped by the blit)
    }
    const expectWord = struct {
        // Dest byte order is r,g,b,255 (long-standing behavior pinned here).
        fn f(idx: usize) u32 {
            const b: u32 = @intCast(idx);
            const g: u32 = @intCast(idx * 2);
            const r: u32 = @intCast(idx * 3);
            return 0xFF000000 | (b << 16) | (g << 8) | r;
        }
    }.f;

    const header = makeDibHeader(4, -2, 32); // negative height = top-down
    var dest: [4 * 2 * 4]u8 = @splat(0);

    // Full copy at offset 0
    blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header), &dest, 4, 2, 0, 0, 0, 0, 4, 2, null, 0x00CC0020);
    for (0..8) |i| {
        try testing.expectEqual(expectWord(i), std.mem.readInt(u32, dest[i * 4 ..][0..4], .little));
    }

    // Clip: shift right by 2 and down by 1 — only source cols 0..1 land in dest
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
    try testing.expectEqual(@as(u32, 0xFF111177), std.mem.readInt(u32, dest[0..4], .little)); // top-down: row 0 first

    @memset(&dest, 0);
    blitDIBToBufferAt(@intFromPtr(&src_bytes), @intFromPtr(&header_bu), &dest, 4, 2, 0, 0, 0, 0, 4, 2, null, 0x00CC0020);
    try testing.expectEqual(@as(u32, 0xFF111177), std.mem.readInt(u32, dest[4 * 4 ..][0..4], .little)); // bottom-up: row 0 lands last
}

test "blitDIBToBufferAt: 4bpp row stride is padded, not the raw nibble count" {
    // 9 pixels of 4bpp is 5 bytes of nibbles, padded to 8 per row. The old
    // formula gave 4, so the second row was read from the middle of the first.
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
    // Dest byte order is r,g,b,255. Row 0 col 0 is red; row 1 col 0 is red too,
    // which a 4-byte stride would have read as black.
    try testing.expectEqual(@as(u32, 0xFF0000FF), std.mem.readInt(u32, dest[0..4], .little));
    try testing.expectEqual(@as(u32, 0xFF0000FF), std.mem.readInt(u32, dest[9 * 4 ..][0..4], .little));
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

    const rc = StretchBlt(0xCAFE0002, 0, 0, 4, 2, 0xCAFE0001, 0, 0, 2, 1);
    try testing.expectEqual(@as(i32, 1), rc);
    for (0..4) |x| {
        const expect: u32 = if (x < 2) src_px[0] else src_px[1];
        for (0..2) |y| {
            try testing.expectEqual(expect, dest_px[y * 4 + x]);
        }
    }
}

test "StretchBlt: negative source origin is a no-op" {
    // The old per-pixel code would have panicked casting a negative xSrc to
    // u32; the incremental version must skip drawing instead.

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

    const rc = StretchBlt(0xCAFE0004, 0, 0, 2, 2, 0xCAFE0003, -4, -4, 1, 1);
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
    // ry is INT32_MAX here; the old i32 counter trapped on y_off += 1.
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
    // Propagate OOM as a failure, not a skip: skipping here would silently
    // drop the sentinel-edge regression above on exactly the constrained
    // runs where it matters.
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
    // Sentinel-edge regression: x=10000..14999 must stay the black fill.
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
    // Default DC: white brush, black pen. Centre must be white fill; the
    // mid-height boundary pixels must be black pen (outline drawn after
    // fill for that row, as in the two-pass form).
    const rc = Ellipse(0xCAFE0020, 1, 2, 15, 14);
    try testing.expectEqual(@as(i32, 1), rc);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), px[8 * W + 8]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[8 * W + 1]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[8 * W + 15]);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), px[8 * W + 14]);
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
        _ = StretchBlt(dst_hdc, c.xd, c.yd, @intCast(c.dw), @intCast(c.dh), src_hdc, 0, 0, @intCast(c.ws), @intCast(c.hs));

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
