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

/// Alpha byte of an RGBA/BGRA word: drawn pixels are opaque.
const opaque_alpha: u32 = 0xFF000000;

/// Swaps the red and blue bytes of a pixel word and makes it opaque: BGRX DIB
/// pixels to the blits' RGBA, and COLORREF 0x00BBGGRR to the fills' BGRA.
inline fn swapRedBlueOpaque(px: u32) u32 {
    return swapBlock(1, .{px})[0];
}

inline fn swapBlock(comptime n: usize, px: @Vector(n, u32)) @Vector(n, u32) {
    const low: @Vector(n, u32) = @splat(0xFF);
    const half: @Vector(n, u5) = @splat(16);
    return (px & (low << @splat(8))) | ((px >> half) & low) | ((px & low) << half) | @as(@Vector(n, u32), @splat(opaque_alpha));
}

/// Raster operations the blits distinguish; every other code copies.
const BlitOp = enum {
    or_,
    and_,
    xor_,
    copy_,

    fn fromRop(rop: u32) BlitOp {
        return switch (rop) {
            0x00EE0086 => .or_, // SRCPAINT
            0x008800C6 => .and_, // SRCAND
            0x00660046 => .xor_, // SRCINVERT
            else => .copy_, // SRCCOPY
        };
    }

    /// Writes the source pixel `px` to `dst`; a combining op leaves it opaque.
    inline fn apply(comptime op: BlitOp, dst: *align(1) u32, px: u32) void {
        op.applyBlock(1, dst[0..1], .{px});
    }

    inline fn applyBlock(comptime op: BlitOp, comptime n: usize, dst: *align(1) [n]u32, px: @Vector(n, u32)) void {
        const old: @Vector(n, u32) = dst.*;
        const alpha: @Vector(n, u32) = @splat(opaque_alpha);
        dst.* = switch (op) {
            .or_ => old | px | alpha,
            .and_ => (old & px) | alpha,
            .xor_ => (old ^ px) | alpha,
            .copy_ => px,
        };
    }
};

/// Nearest-neighbour walk along one axis: destination index d samples source
/// origin + floor(d * src_len / dst_len). Stepping the quotient and remainder
/// reproduces that value exactly without a division per pixel.
const Stepper = struct {
    pos: usize,
    err: usize,
    step: usize,
    err_step: usize,
    dst_len: usize,

    /// Starts at destination index `first`, past any clipped-off pixels.
    fn init(origin: u32, first: u64, src_len: u32, dst_len: u32) Stepper {
        const at = first * src_len;
        return .{
            .pos = @intCast(origin + at / dst_len),
            .err = @intCast(at % dst_len),
            .step = src_len / dst_len,
            .err_step = src_len % dst_len,
            .dst_len = dst_len,
        };
    }

    inline fn advance(self: *Stepper) void {
        self.pos += self.step;
        // Compared before adding: the sum can pass a 32-bit usize.
        const wrap = self.dst_len - self.err_step;
        if (self.err >= wrap) {
            self.err -= wrap;
            self.pos += 1;
        } else {
            self.err += self.err_step;
        }
    }
};

/// Leading pixels of a `span`-pixel row, `px_bytes` apart from byte offset
/// `base`, whose four bytes all lie inside a `limit`-byte buffer.
fn pixelsInside(span: usize, base: u64, px_bytes: u32, limit: u64) usize {
    const room: u64 = if (limit > base + 3) limit - 3 - base else 0;
    return @intCast(@min(span, (room + px_bytes - 1) / px_bytes));
}

/// Whether `len` bytes at `addr` share no byte with `buf`.
fn disjoint(addr: usize, len: u64, buf: []const u8) bool {
    return @as(u64, addr) +| len <= @intFromPtr(buf.ptr) or addr >= @intFromPtr(buf.ptr) + buf.len;
}

/// Pixel of a DIB surface as the blits store it: a 32bpp pixel as is,
/// anything narrower as three color bytes made opaque.
inline fn surfacePixel(px: [*]const u8, px_bytes: u32) u32 {
    if (px_bytes == 4) return @as(*align(1) const u32, @ptrCast(px)).*;
    return px[0] | (@as(u32, px[1]) << 8) | (@as(u32, px[2]) << 16) | opaque_alpha;
}

/// Performs a bit-block transfer of the color data corresponding to a rectangle of pixels
/// from the specified source device context into a destination device context.
/// Implementation status: Partially implemented (supports basic raster operations: SRCCOPY, SRCPAINT, SRCAND, SRCINVERT)
pub fn BitBlt(hdcDest: usize, x: i32, y: i32, cx: i32, cy: i32, hdcSrc: usize, x1: i32, y1: i32, rop: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: BitBlt({d}x{d} @ {d},{d} -> {d},{d} srcDC={x} dstDC={x} rop={x})\n", .{ cx, cy, x1, y1, x, y, hdcSrc, hdcDest, rop });

    const src = state.getDcDibCopy(hdcSrc) orelse return 1;
    const dest = surfaceForDc(hdcDest);
    const src_ptr = @as([*]const u8, @ptrFromInt(src.buffer));

    // Clip the blit rectangle to both surfaces up front (i64 math so guest
    // coordinates cannot overflow) so the inner loops run without per-pixel
    // bounds checks. Source pixel (x1+d, y1+d') maps to dest (x+d, y+d').
    const lo_dy: i64 = @max(0, @max(-@as(i64, y), -@as(i64, y1)));
    const hi_dy: i64 = @min(@as(i64, cy), @min(@as(i64, dest.h) - y, @as(i64, src.height) - y1));
    const lo_dx: i64 = @max(0, @max(-@as(i64, x), -@as(i64, x1)));
    const hi_dx: i64 = @min(@as(i64, cx), @min(@as(i64, dest.w) - x, @as(i64, src.width) - x1));
    if (hi_dy <= lo_dy or hi_dx <= lo_dx) return 1;

    // A DIB below 8 bits per pixel has no byte-addressable pixel here: the
    // loops below read a whole pixel per iteration, so `bpp / 8` would be 0
    // and the row-span ceiling would divide by it.
    if (src.bpp < 8) return 1;
    const src_bpp: u32 = @as(u32, src.bpp) / 8;
    const src_stride = dibStride(src);
    // u64 math: the product overflows u32 on 32-bit hosts.
    const src_size: u64 = src_stride * src.height;
    // A declared source larger than the address space cannot exist; bail
    // instead of wrapping offsets on 32-bit hosts.
    if (src_size > std.math.maxInt(usize)) return 1;

    const op = BlitOp.fromRop(rop);
    const span: usize = @intCast(hi_dx - lo_dx);
    const first_sx: u64 = @intCast(@as(i64, x1) + lo_dx);
    const first_dx: u64 = @intCast(@as(i64, x) + lo_dx);
    var dy: i64 = lo_dy;
    while (dy < hi_dy) : (dy += 1) {
        const sbase: u64 = @as(u64, @intCast(y1 + dy)) * src_stride + first_sx * src_bpp;
        const dbase: u64 = (@as(u64, @intCast(y + dy)) * dest.w + first_dx) * 4;
        const src_row = src_ptr + @as(usize, @intCast(sbase));
        const dst_row = dest.buf.ptr + @as(usize, @intCast(dbase));

        // Reads and writes advance monotonically within a row, so one limit
        // per row keeps both inside the declared source and the destination.
        const row_span = pixelsInside(pixelsInside(span, sbase, src_bpp, src_size), dbase, 4, dest.buf.len);

        if (op == .copy_ and src_bpp == 4) {
            // Fast path: 32bpp SRCCOPY is a contiguous bulk copy.
            @memcpy(dst_row[0 .. row_span * 4], src_row[0 .. row_span * 4]);
            continue;
        }

        const dst_words: [*]align(1) u32 = @ptrCast(dst_row);
        switch (op) {
            inline else => |rop_op| for (0..row_span) |k| {
                rop_op.apply(&dst_words[k], surfacePixel(src_row + k * src_bpp, src_bpp));
            },
        }
    }

    if (dest.is_screen) renderer.markScreenDirty();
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
    const dest = surfaceForDc(hdcDest);

    if (xSrc < 0 or ySrc < 0) return 1;
    const xsrc: u32 = @intCast(xSrc);
    const ysrc: u32 = @intCast(ySrc);
    const wd: u32 = @intCast(wDest);
    const hd: u32 = @intCast(hDest);
    const ws: u32 = @intCast(wSrc);
    const hs: u32 = @intCast(hSrc);
    defer if (dest.is_screen) renderer.markScreenDirty();

    // sx(dx) = xsrc + floor(dx*wSrc/wd) is nondecreasing, so valid dx form a
    // contiguous range [lo_dx, min(hi_dx, cutoff)) where cutoff is the first
    // dx with sx >= src_w (ceil division). Likewise for rows.
    const lo_dx: u64 = @min(@as(u64, wd), @max(0, -@as(i64, xDest)));
    const hi_dx: u64 = @min(@as(u64, wd), @max(0, @as(i64, dest.w) - xDest), (@as(u64, src_w -| xsrc) * wd + ws - 1) / ws);
    const lo_dy: u64 = @min(@as(u64, hd), @max(0, -@as(i64, yDest)));
    const hi_dy: u64 = @min(@as(u64, hd), @max(0, @as(i64, dest.h) - yDest), (@as(u64, src_h -| ysrc) * hd + hs - 1) / hs);
    if (hi_dx <= lo_dx or hi_dy <= lo_dy) return 1;

    const src_stride: u64 = dibStride(src_dib);
    const src_size: u64 = src_stride * src_h;
    if (src_size > std.math.maxInt(usize)) return 1;

    const row_start = Stepper.init(xsrc, lo_dx, ws, wd);
    var row = Stepper.init(ysrc, lo_dy, hs, hd);
    // An upscale repeats source rows. Copying the row already drawn is exact
    // unless drawing it changed the source, or the end of a sub-3-byte source
    // cut it short.
    const can_repeat = src_bpp >= 3 and disjoint(src_dib.buffer, src_size, dest.buf);
    var prev: ?struct { sy: usize, words: []align(1) u32 } = null;

    var dy: u64 = lo_dy;
    while (dy < hi_dy) : (dy += 1) {
        const dpy: u64 = @intCast(yDest + @as(i64, @intCast(dy)));
        const dbase: u64 = (dpy * dest.w + @as(u64, @intCast(xDest))) * 4;
        const row_span = pixelsInside(@intCast(hi_dx - lo_dx), dbase, 4, dest.buf.len);
        const dst_words: []align(1) u32 = @as([*]align(1) u32, @ptrCast(dest.buf.ptr + @as(usize, @intCast(dbase))))[0..row_span];

        const sy = row.pos;
        row.advance();
        if (can_repeat) {
            if (prev) |p| if (p.sy == sy) {
                @memcpy(dst_words, p.words[0..row_span]);
                continue;
            };
            prev = .{ .sy = sy, .words = dst_words };
        }

        var col = row_start;
        for (dst_words) |*dst| {
            const si: usize = @intCast(sy * src_stride + @as(u64, col.pos) * src_bpp);
            // sx stays < src_w, so only a source below three bytes per pixel
            // can cross the declared end, on the DIB's final row.
            if (si + 2 >= src_size) break;
            dst.* = surfacePixel(src_ptr + si, src_bpp);
            col.advance();
        }
    }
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

/// A clipped DIB blit, ready for the row kernels.
const DibBlit = struct {
    bits: [*]const u8,
    /// Color table of an indexed DIB: BGRX entries.
    palette: [*]align(1) const u32,
    stride: usize,
    height: u32,
    bottom_up: bool,
    /// Whether the source and its color table lie outside the destination, so
    /// drawing cannot change what a later row reads.
    src_stable: bool,
    dest: []u8,
    dest_w: u32,
    /// Byte offset of the first drawn pixel in `dest`.
    dest_base: usize,
    span: usize,
    rows: usize,
    col: Stepper,
    row: Stepper,

    /// Source pixel `sx` of a row, as BGRX. The clip keeps `sx` inside the row,
    /// so its offset cannot wrap and is not checked per pixel.
    inline fn raw(comptime bpp: u16, palette: [*]align(1) const u32, src_row: [*]const u8, sx: usize) u32 {
        return switch (bpp) {
            32 => @as([*]align(1) const u32, @ptrCast(src_row))[sx],
            24 => src_row[sx *% 3] | (@as(u32, src_row[sx *% 3 +% 1]) << 8) | (@as(u32, src_row[sx *% 3 +% 2]) << 16),
            8 => palette[src_row[sx]],
            // The high nibble is the left pixel of the pair.
            4 => palette[if (sx & 1 == 0) src_row[sx >> 1] >> 4 else src_row[sx >> 1] & 0x0F],
            else => comptime unreachable,
        };
    }

    /// Pixels a 1:1 row converts at once. Without vector registers (the x86 and
    /// wasm32 targets) blocks only add spills, so those go one by one.
    const lanes = std.simd.suggestVectorLength(u32) orelse 1;

    inline fn sample(comptime bpp: u16, palette: [*]align(1) const u32, src_row: [*]const u8, sx: usize) u32 {
        return swapRedBlueOpaque(raw(bpp, palette, src_row, sx));
    }

    fn run(self: *const DibBlit, comptime bpp: u16, comptime op: BlitOp) void {
        // 2x: one conversion per source pixel, stored as a pair.
        const double = self.src_stable and self.col.step == 0 and self.col.err_step * 2 == self.col.dst_len;
        const palette = self.palette;
        var row = self.row;
        var prev: ?struct { sy: usize, words: []align(1) u32 } = null;
        for (0..self.rows) |r| {
            const dbase = self.dest_base + r * self.dest_w * 4;
            const span = pixelsInside(self.span, dbase, 4, self.dest.len);
            const dst: []align(1) u32 = @as([*]align(1) u32, @ptrCast(self.dest.ptr + dbase))[0..span];
            const sy = row.pos;
            row.advance();
            // An upscale repeats source rows: copy the row already drawn.
            if (op == .copy_ and self.src_stable) {
                if (prev) |p| if (p.sy == sy) {
                    @memcpy(dst, p.words[0..span]);
                    continue;
                };
                prev = .{ .sy = sy, .words = dst };
            }

            const physical = if (self.bottom_up) self.height - 1 - sy else sy;
            const src_row = self.bits + physical * self.stride;
            var col = self.col;
            var k: usize = 0;
            if (col.step == 1 and col.err_step == 0) {
                const sx = col.pos;
                if (lanes > 1 and self.src_stable) {
                    while (span - k >= lanes) : (k += lanes) {
                        var px: [lanes]u32 = undefined;
                        inline for (&px, 0..) |*p, i| p.* = raw(bpp, palette, src_row, sx +% k +% i);
                        op.applyBlock(lanes, dst[k..][0..lanes], swapBlock(lanes, px));
                    }
                }
                for (dst[k..], k..) |*d, i| op.apply(d, sample(bpp, palette, src_row, sx +% i));
                continue;
            }
            if (double and op == .copy_) {
                if (col.err != 0 and span > 0) {
                    dst[0] = sample(bpp, palette, src_row, col.pos);
                    col.advance();
                    k = 1;
                }
                const sx = col.pos;
                const pairs = (span - k) / 2;
                const out = dst[k..].ptr;
                for (0..pairs) |i| {
                    const px = sample(bpp, palette, src_row, sx +% i);
                    out[i * 2] = px;
                    out[i * 2 + 1] = px;
                }
                k += pairs * 2;
                col.pos += pairs;
            }
            for (dst[k..]) |*d| {
                op.apply(d, sample(bpp, palette, src_row, col.pos));
                col.advance();
            }
        }
    }
};

pub fn blitDIBScaled(lpBits: usize, lpbmi: usize, dest_buf: []u8, dest_w: u32, dest_h: u32, dstX: i32, dstY: i32, srcX: i32, srcY: i32, blitW: u32, blitH: u32, cLines: ?u32, rop: u32, stretch: ?StretchRect) void {
    if (lpBits == 0 or lpbmi == 0) return;

    const hdr = @as(*const w32.BITMAPINFOHEADER, @ptrFromInt(lpbmi));
    const bpp = hdr.biBitCount;
    if (hdr.biWidth <= 0) return;
    const w: u32 = @intCast(hdr.biWidth);

    // If cLines is provided, the buffer only contains that many scan lines.
    const h: u32 = if (cLines) |cl| cl else @intCast(@abs(@as(i64, hdr.biHeight)));

    if (h == 0 or blitW == 0 or blitH == 0) return;
    if (dest_w == 0 or dest_h == 0) return;

    // Color table of an indexed DIB: it follows the header, one BGRX entry
    // per color.
    const palette_addr = lpbmi + hdr.biSize;

    // Rows are padded to a 4-byte boundary. The width is guest-supplied, so the
    // stride is computed in u64: a wrapped stride would point the row walk at
    // unrelated memory instead of the caller's bits.
    const stride: u64 = switch (bpp) {
        4, 8, 24, 32 => state.dibRowStride(w, bpp),
        else => {
            if (trace.enable_tracing) trace.print("GDI32: blitDIB unsupported bpp={d}\n", .{bpp});
            return;
        },
    };
    if (stride > std.math.maxInt(usize) or stride > std.math.maxInt(u32)) return;

    if (bpp == 4 and trace.enable_tracing) {
        const pal = @as([*]const u8, @ptrFromInt(palette_addr));
        trace.print("GDI32: 4bpp blit, first 4 colors: [{X:0>2}{X:0>2}{X:0>2}, {X:0>2}{X:0>2}{X:0>2}, {X:0>2}{X:0>2}{X:0>2}, {X:0>2}{X:0>2}{X:0>2}]\n", .{ pal[2], pal[1], pal[0], pal[6], pal[5], pal[4], pal[10], pal[9], pal[8], pal[14], pal[13], pal[12] });
    }

    // Clip the blit rectangle to both surfaces up front so the inner loop
    // runs without per-pixel bounds checks. 1:1: logical source column
    // (srcX + d) maps to dest column (dstX + d). Scaled (StretchDIBits):
    // dest index d in [0,stretch) maps to source srcX + floor(d*blitW/
    // stretch.w); the dest walk is clipped to the surface and the source
    // index kept inside [srcX, srcX+blitW) intersect [0,w) by the clip
    // bounds below.
    var lo_dy: i64 = @max(0, -@as(i64, dstY));
    var hi_dy: i64 = @as(i64, dest_h) - dstY;
    var lo_dx: i64 = @max(0, -@as(i64, dstX));
    var hi_dx: i64 = @as(i64, dest_w) - dstX;
    const scale: ?StretchRect = if (stretch) |s| (if (s.w != blitW or s.h != blitH) s else null) else null;
    if (scale) |s| {
        // Keep source indices in range: floor(d*blitW/stretch) < blitW-srcX
        // for d < ceil((blitW-srcX)*stretch/blitW), and < w-srcX likewise.
        // (srcX/srcY are >=0 for StretchDIBits callers.)
        if (srcX < 0 or srcY < 0) return;
        const room_y: i64 = @min(@as(i64, blitH), @as(i64, h)) - srcY;
        const room_x: i64 = @min(@as(i64, blitW), @as(i64, w)) - srcX;
        if (room_y <= 0 or room_x <= 0) return;
        const cap_y: i64 = @intCast((@as(u64, @intCast(room_y)) * s.h + blitH - 1) / blitH);
        const cap_x: i64 = @intCast((@as(u64, @intCast(room_x)) * s.w + blitW - 1) / blitW);
        hi_dy = @min(hi_dy, @as(i64, s.h), cap_y);
        hi_dx = @min(hi_dx, @as(i64, s.w), cap_x);
    } else {
        lo_dy = @max(lo_dy, -@as(i64, srcY));
        hi_dy = @min(hi_dy, @as(i64, blitH), @as(i64, h) - srcY);
        lo_dx = @max(lo_dx, -@as(i64, srcX));
        hi_dx = @min(hi_dx, @as(i64, blitW), @as(i64, w) - srcX);
    }
    if (hi_dy <= lo_dy or hi_dx <= lo_dx) return;

    const first_y: usize = @intCast(dstY + lo_dy);
    const first_x: usize = @intCast(dstX + lo_dx);
    const blit: DibBlit = .{
        .bits = @ptrFromInt(lpBits),
        .palette = @ptrFromInt(palette_addr),
        .stride = @intCast(stride),
        .height = h,
        .bottom_up = hdr.biHeight > 0,
        .src_stable = disjoint(lpBits, stride * h, dest_buf) and disjoint(palette_addr, 256 * 4, dest_buf),
        .dest = dest_buf,
        .dest_w = dest_w,
        .dest_base = (first_y * dest_w + first_x) * 4,
        .span = @intCast(hi_dx - lo_dx),
        .rows = @intCast(hi_dy - lo_dy),
        .col = if (scale) |s| .init(@intCast(srcX), @intCast(lo_dx), blitW, s.w) else .init(@intCast(srcX + lo_dx), 0, 1, 1),
        .row = if (scale) |s| .init(@intCast(srcY), @intCast(lo_dy), blitH, s.h) else .init(@intCast(srcY + lo_dy), 0, 1, 1),
    };
    switch (bpp) {
        inline 4, 8, 24, 32 => |depth| switch (BlitOp.fromRop(rop)) {
            inline else => |op| blit.run(depth, op),
        },
        else => unreachable, // rejected with the stride above
    }
}

pub fn StretchDIBits(hdc: usize, xDest: i32, yDest: i32, DestWidth: i32, DestHeight: i32, xSrc: i32, ySrc: i32, SrcWidth: i32, SrcHeight: i32, lpBits: ?*const anyopaque, lpbmi: ?*const anyopaque, iUsage: u32, rop: u32) callconv(w32cc.WINAPI) i32 {
    _ = iUsage;
    if (trace.enable_tracing) trace.print("GDI32: StretchDIBits({d}x{d} -> {d}x{d})\n", .{ SrcWidth, SrcHeight, DestWidth, DestHeight });
    const bits_ptr = lpBits orelse return 0;
    const bmi_ptr = lpbmi orelse return 0;
    const dest = surfaceForDc(hdc);

    // StretchDIBits scales SrcWidth x SrcHeight into DestWidth x
    // DestHeight (negative sizes flip; |size| is the extent). The old
    // call passed the source size as the blit size and ignored the
    // destination size, copying 1:1: a 2x upscale drew at native size.
    blitDIBScaled(@intFromPtr(bits_ptr), @intFromPtr(bmi_ptr), dest.buf, dest.w, dest.h, xDest, yDest, xSrc, ySrc, @intCast(SrcWidth), @intCast(SrcHeight), null, rop, .{ .w = @abs(DestWidth), .h = @abs(DestHeight) });

    if (dest.is_screen) renderer.markScreenDirty();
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
        // color is a Win32 COLORREF (0x00BBGGRR); the framebuffer is BGRA.
        std.mem.writeInt(u32, self.buf[di..][0..4], swapRedBlueOpaque(color), .little);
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
        const row = self.buf.ptr + @as(usize, @intCast(@as(u64, @intCast(y)) * self.w + x0)) * 4;
        const n: usize = @intCast(x1 - x0);
        const words: []align(1) u32 = @ptrCast(row[0 .. n * 4]);
        @memset(words, swapRedBlueOpaque(color));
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

        const px = swapRedBlueOpaque(color);
        const n: usize = @intCast(x1 - x0);
        var cy: u64 = y0;
        while (cy < y1) : (cy += 1) {
            const row = self.buf.ptr + @as(usize, @intCast(cy * self.w + x0)) * 4;
            const words: []align(1) u32 = @ptrCast(row[0 .. n * 4]);
            @memset(words, px);
        }
    }
};

/// Drawing surface of a DC: its selected DIB, else the screen.
fn surfaceForDc(hdc: usize) FramebufferInfo {
    if (state.getDcDibCopy(hdc)) |dib| {
        return .{ .buf = state.dibSurface(&dib), .w = dib.width, .h = dib.height, .is_screen = false };
    }
    return .{ .buf = renderer.global_framebuf, .w = renderer.frameWidth(), .h = renderer.frameHeight(), .is_screen = true };
}

pub fn getFramebufferForDc(hdc: usize) ?FramebufferInfo {
    return surfaceForDc(hdc);
}

/// Attributes of a DC; an unknown handle draws with the defaults.
fn dcState(hdc: usize) state.DeviceContext {
    return state.copyDc(hdc) orelse state.empty_dc;
}

/// Pen selected into a DC, or the default solid black one.
fn selectedPen(dc: state.DeviceContext) state.PenData {
    if (state.copyObject(dc.pen)) |obj| {
        if (obj.obj_type == .Pen) return obj.data.pen;
    }
    return .{ .color = 0x00000000, .width = 1, .style = 0 };
}

/// Brush selected into a DC, or the default solid white one.
fn selectedBrush(dc: state.DeviceContext) state.BrushData {
    if (state.copyObject(dc.brush)) |obj| {
        if (obj.obj_type == .Brush) return obj.data.brush;
    }
    return .{ .color = 0x00FFFFFF, .style = 0 };
}

pub fn TextOutA(hdc: usize, x: i32, y: i32, lpString: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    if (lpString == 0 or c <= 0) return 1;
    const fb = surfaceForDc(hdc);
    const font = @import("font5x7.zig");
    const dc = dcState(hdc);

    // lpString is a guest VA (usize param — not auto-translated).
    const src = @as([*]const u8, @ptrFromInt(trace.addr(lpString)));
    const count: usize = @intCast(@min(c, 4096));

    // Draw opaque background over the whole text run first.
    if (dc.bk_mode == 2) {
        const width = @as(i32, @intCast(count)) * font.glyph_width;
        fb.fillRect(x, y, width, font.glyph_height, dc.bk_color);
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
            // The face keeps the leftmost pixel in bit 4; the walk wants it in bit 0.
            const bits = @bitReverse(@as(u5, @truncate(rows[@intCast(row)])));
            var col: i32 = 0;
            while (col < 5) {
                if ((bits >> @intCast(col)) & 1 == 0) {
                    col += 1;
                    continue;
                }
                var run_end: i32 = col + 1;
                while (run_end < 5 and (bits >> @intCast(run_end)) & 1 != 0) run_end += 1;
                fb.fillSpan(gx + col, gx + run_end, y + row, dc.text_color);
                col = run_end;
            }
        }
        gx += font.glyph_width;
    }
    if (fb.is_screen) renderer.markScreenDirty();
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
    const fb = surfaceForDc(hdc);
    fb.setPixel(x, y, color);
    if (fb.is_screen) renderer.markScreenDirty();
    return color;
}

pub fn GetPixel(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) u32 {
    return surfaceForDc(hdc).getPixel(x, y);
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
    const fb = surfaceForDc(hdc);
    const pen = selectedPen(dcState(hdc));
    state.gdi_mutex.lock();
    const from_x = current_pos_x;
    const from_y = current_pos_y;
    current_pos_x = x;
    current_pos_y = y;
    state.gdi_mutex.unlock();
    fb.drawLine(from_x, from_y, x, y, pen.color);
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn Rectangle(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    const fb = surfaceForDc(hdc);
    const dc = dcState(hdc);
    const pen = selectedPen(dc);
    const brush = selectedBrush(dc);

    const w = if (right > left) right - left else 0;
    const h = if (bottom > top) bottom - top else 0;

    // BS_NULL/BS_HOLLOW (style 1) draws no fill; BS_HATCHED (5) does.
    if (!brushIsNull(brush.style)) {
        fb.fillRect(left + 1, top + 1, w - 2, h - 2, brush.color);
    }

    // Draw Outline (if pen not NULL)
    if (pen.style != 5) {
        fb.drawLine(left, top, right - 1, top, pen.color); // Top
        fb.drawLine(right - 1, top, right - 1, bottom - 1, pen.color); // Right
        fb.drawLine(right - 1, bottom - 1, left, bottom - 1, pen.color); // Bottom
        fb.drawLine(left, bottom - 1, left, top, pen.color); // Left
    }

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn SetDIBitsToDevice(hdc: usize, xDest: i32, yDest: i32, w: u32, h: u32, xSrc: i32, ySrc: i32, StartScan: u32, cLines: u32, lpvBits: ?*const anyopaque, lpbmi: ?*const anyopaque, ColorUse: u32) callconv(w32cc.WINAPI) i32 {
    _ = ColorUse;
    const bits_ptr = lpvBits orelse return 0;
    const bmi_ptr = lpbmi orelse return 0;
    const hdr = @as(*const w32.BITMAPINFOHEADER, @ptrCast(@alignCast(bmi_ptr)));
    if (trace.enable_tracing) trace.print("GDI32: SetDIBitsToDevice(dst={d},{d} slice={d}x{d} @ {d},{d} start={d} lines={d} bits={x} biW={d} biH={d})\n", .{ xDest, yDest, w, h, xSrc, ySrc, StartScan, cLines, @intFromPtr(bits_ptr), hdr.biWidth, hdr.biHeight });

    const dest = surfaceForDc(hdc);
    blitDIBToBufferAt(@intFromPtr(bits_ptr), @intFromPtr(bmi_ptr), dest.buf, dest.w, dest.h, xDest, yDest, xSrc, ySrc, w, h, cLines, 0x00CC0020); // SRCCOPY

    if (dest.is_screen) renderer.markScreenDirty();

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
    const fb = surfaceForDc(hdc);
    const color: u32 = switch (rop) {
        0x00000042 => 0x00000000, // BLACKNESS
        0x00FF0062 => 0x00FFFFFF, // WHITENESS
        // PATCOPY (0x00F00021) or default: the DC's selected brush color
        else => selectedBrush(dcState(hdc)).color,
    };
    fb.fillRect(x, y, w, h, color);
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

/// ExtTextOutA: extended text output with opaque rectangle and character positioning.
/// Implementation status: Partially implemented (delegates to TextOutA after optional opaque rect)
pub fn ExtTextOutA(hdc: usize, x: i32, y: i32, options: u32, lprect: usize, lpString: usize, c: u32, lpDx: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpDx;
    // ETO_OPAQUE = 0x0002
    if (options & 0x0002 != 0 and lprect != 0) {
        // Fill opaque background rectangle
        const fb = surfaceForDc(hdc);
        const left = @as(*const i32, @ptrFromInt(lprect)).*;
        const top = @as(*const i32, @ptrFromInt(lprect + 4)).*;
        const right = @as(*const i32, @ptrFromInt(lprect + 8)).*;
        const bot = @as(*const i32, @ptrFromInt(lprect + 12)).*;
        const w: i32 = @intCast(@min(@as(i64, right) - left, std.math.maxInt(i32)));
        const h: i32 = @intCast(@min(@as(i64, bot) - top, std.math.maxInt(i32)));
        fb.fillRect(left, top, @max(w, 0), @max(h, 0), dcState(hdc).bk_color);
        if (fb.is_screen) renderer.markScreenDirty();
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
    const fb = surfaceForDc(hdc);

    const dc = dcState(hdc);
    const pen = selectedPen(dc);
    const brush = selectedBrush(dc);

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
        if (!brushIsNull(brush.style)) {
            // The fill covers both boundary pixels too; without the +1 the
            // centre row stopped one column short of the drawn outline.
            // cx ± x_span stays inside [left, right], but twice the span can
            // exceed i32 for a full-width rectangle.
            const span: i32 = @intCast(@min(@as(i64, x_span) * 2 + 1, std.math.maxInt(i32)));
            fb.fillRect(cx - x_span, yy, span, 1, brush.color);
        }
        fb.setPixel(cx + x_span, yy, pen.color);
        fb.setPixel(cx - x_span, yy, pen.color);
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
    const fb = surfaceForDc(hdc);

    const dc = dcState(hdc);
    const pen = selectedPen(dc);
    const brush = selectedBrush(dc);

    const pts = @as([*]const w32.POINT, @ptrFromInt(apt));
    const count: usize = @intCast(cpt);

    // Simple fill: find bounding box and use scanline with even-odd rule
    if (!brushIsNull(brush.style)) {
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
                        fb.fillRect(lo, scan_y, @intCast(@min(span, std.math.maxInt(i32))), 1, brush.color);
                    }
                }
            }
        }
    }

    // Draw outline
    for (0..count) |i| {
        const j = (i + 1) % count;
        fb.drawLine(pts[i].x, pts[i].y, pts[j].x, pts[j].y, pen.color);
    }

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn Polyline(hdc: usize, apt: usize, cpt: i32) callconv(w32cc.WINAPI) i32 {
    if (apt == 0 or cpt < 2) return 1;
    const fb = surfaceForDc(hdc);

    const pen = selectedPen(dcState(hdc));

    const pts = @as([*]const w32.POINT, @ptrFromInt(apt));
    const count: usize = @intCast(cpt);
    for (1..count) |i| {
        fb.drawLine(pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y, pen.color);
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

/// Saves the object and DC tables a test registers into; `restore` puts them back.
const SavedTables = struct {
    objects: @TypeOf(state.gdi_objects),
    object_count: usize,
    dcs: @TypeOf(state.dc_entries),
    dc_count: usize,

    fn take() SavedTables {
        return .{ .objects = state.gdi_objects, .object_count = state.gdi_object_count, .dcs = state.dc_entries, .dc_count = state.dc_count };
    }

    fn restore(self: *const SavedTables) void {
        state.gdi_objects = self.objects;
        state.gdi_object_count = self.object_count;
        state.dc_entries = self.dcs;
        state.dc_count = self.dc_count;
    }
};

/// Registers a memory DC with a caller-owned 32bpp top-down bitmap selected.
fn testDc(pixels: []u32, w: u32) !usize {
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
            for (out[0..3], [3]u8{ bgr[2], bgr[1], bgr[0] }) |*d, s| d.* = switch (rop) {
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

test "blitDIBScaled: a source overlapping the destination is read pixel by pixel" {
    // 2x1 32bpp source at the destination's second pixel, doubled over it:
    // each pixel reads what the previous writes left behind.
    const header = makeDibHeader(2, -1, 32);
    var buf: [4 * 4]u8 align(4) = .{ 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0 };
    blitDIBScaled(@intFromPtr(&buf) + 4, @intFromPtr(&header), &buf, 4, 1, 0, 0, 0, 0, 2, 1, null, 0x00CC0020, .{ .w = 4, .h = 1 });
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 3, 2, 1, 255, 7, 6, 5, 255, 5, 6, 7, 255 }, &buf);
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
