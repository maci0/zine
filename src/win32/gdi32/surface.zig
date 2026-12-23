//! Pixel storage behind the GDI drawing calls: the surface a DC draws on, the
//! formats a DIB can have, and the blit between two surfaces.

const std = @import("std");
const state = @import("state.zig");
const w32 = @import("../constants.zig");

/// GetPixel's "the pixel is not on the surface" sentinel.
const CLR_INVALID: u32 = 0xFFFFFFFF;

/// Alpha byte of a BGRA word: drawn pixels are opaque.
const opaque_alpha: u32 = 0xFF000000;

/// Surface pixel of a COLORREF: 0x00BBGGRR to opaque BGRA, the byte order of the
/// framebuffer and of every DIB.
pub inline fn colorPixel(color: u32) u32 {
    return @byteSwap(color) >> 8 | opaque_alpha;
}

/// Entries of a color table (RGBQUAD, so BGRX words).
const Palette = [*]align(1) const u32;

/// Even grays from black to white, for an indexed bitmap without a color table.
fn grays(comptime n: usize) *const [n]u32 {
    return &struct {
        const table = blk: {
            var entries: [n]u32 = undefined;
            for (&entries, 0..) |*entry, i| entry.* = i * 0xFF / (n - 1) * 0x010101;
            break :blk entries;
        };
    }.table;
}

/// How a pixel is stored. `load` and `store` move the stored value, `color`
/// and `value` convert it from and to a BGRA word.
pub const Format = enum {
    index1,
    index4,
    index8,
    rgb555,
    rgb565,
    bgr24,
    bgr32,

    /// Null for a depth no surface has. 0 is the 32bpp default.
    pub fn of(bpp: u16, rgb565: bool) ?Format {
        return switch (bpp) {
            1 => .index1,
            4 => .index4,
            8 => .index8,
            16 => if (rgb565) .rgb565 else .rgb555,
            24 => .bgr24,
            0, 32 => .bgr32,
            else => null,
        };
    }

    /// The format of the DIB a header at `bmi` describes; null for a compressed
    /// one. The masks of a BI_BITFIELDS DIB follow the first 40 bytes.
    pub fn ofHeader(bmi: usize, hdr: *const w32.BITMAPINFOHEADER) ?Format {
        if (hdr.biBitCount == 0) return null;
        const BI_RGB = 0;
        const BI_BITFIELDS = 3;
        return switch (hdr.biCompression) {
            BI_RGB => .of(hdr.biBitCount, false),
            BI_BITFIELDS => .of(hdr.biBitCount, @as(*align(1) const u32, @ptrFromInt(bmi + 44)).* == 0x07E0),
            else => null,
        };
    }

    fn bits(self: Format) u16 {
        return switch (self) {
            .index1 => 1,
            .index4 => 4,
            .index8 => 8,
            .rgb555, .rgb565 => 16,
            .bgr24 => 24,
            .bgr32 => 32,
        };
    }

    fn defaultPalette(self: Format) Palette {
        return switch (self) {
            .index1 => grays(2),
            .index4 => grays(16),
            else => grays(256),
        };
    }

    // The callers keep `x` inside the row, so its offsets cannot wrap and are
    // not checked per pixel.
    inline fn load(comptime self: Format, row: [*]const u8, x: usize) u32 {
        return switch (self) {
            // The high bits are the left pixel.
            .index1 => row[x >> 3] >> @intCast(7 - (x & 7)) & 1,
            .index4 => if (x & 1 == 0) row[x >> 1] >> 4 else row[x >> 1] & 0x0F,
            .index8 => row[x],
            .rgb555, .rgb565 => @as([*]align(1) const u16, @ptrCast(row))[x],
            .bgr24 => row[x *% 3] | (@as(u32, row[x *% 3 +% 1]) << 8) | (@as(u32, row[x *% 3 +% 2]) << 16),
            .bgr32 => @as([*]align(1) const u32, @ptrCast(row))[x],
        };
    }

    inline fn store(comptime self: Format, row: [*]u8, x: usize, v: u32) void {
        switch (self) {
            .index1 => {
                const mask = @as(u8, 0x80) >> @intCast(x & 7);
                row[x >> 3] = if (v & 1 != 0) row[x >> 3] | mask else row[x >> 3] & ~mask;
            },
            .index4 => {
                const low = x & 1 != 0;
                const nibble: u8 = @intCast(v & 0x0F);
                row[x >> 1] = if (low) row[x >> 1] & 0xF0 | nibble else row[x >> 1] & 0x0F | nibble << 4;
            },
            .index8 => row[x] = @truncate(v),
            .rgb555, .rgb565 => @as([*]align(1) u16, @ptrCast(row))[x] = @truncate(v),
            .bgr24 => row[x * 3 ..][0..3].* = .{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16) },
            .bgr32 => @as([*]align(1) u32, @ptrCast(row))[x] = v,
        }
    }

    /// The top byte is the stored one or 0, not an alpha.
    inline fn color(comptime self: Format, palette: Palette, v: u32) u32 {
        switch (self) {
            .index1, .index4, .index8 => return palette[v],
            .rgb555, .rgb565 => {
                const green_bits = if (self == .rgb565) 6 else 5;
                const r = v >> (5 + green_bits) & 31;
                const g = v >> 5 & ((1 << green_bits) - 1);
                const b = v & 31;
                // Repeating the high bits below maps full scale to 255.
                const g8 = g << (8 - green_bits) | g >> (2 * green_bits - 8);
                return (r << 3 | r >> 2) << 16 | g8 << 8 | (b << 3 | b >> 2);
            },
            .bgr24, .bgr32 => return v,
        }
    }

    fn value(self: Format, palette: Palette, px: u32) u32 {
        const b, const g, const r = .{ px & 0xFF, px >> 8 & 0xFF, px >> 16 & 0xFF };
        switch (self) {
            .index1, .index4, .index8 => {
                var best: u32 = 0;
                var best_distance: u32 = std.math.maxInt(u32);
                for (palette[0 .. @as(usize, 1) << @intCast(self.bits())], 0..) |entry, i| {
                    const db = @as(i32, @intCast(entry & 0xFF)) - @as(i32, @intCast(b));
                    const dg = @as(i32, @intCast(entry >> 8 & 0xFF)) - @as(i32, @intCast(g));
                    const dr = @as(i32, @intCast(entry >> 16 & 0xFF)) - @as(i32, @intCast(r));
                    const distance: u32 = @intCast(db * db + dg * dg + dr * dr);
                    if (distance >= best_distance) continue;
                    best = @intCast(i);
                    best_distance = distance;
                    if (distance == 0) break;
                }
                return best;
            },
            .rgb555 => return r >> 3 << 10 | g >> 3 << 5 | b >> 3,
            .rgb565 => return r >> 3 << 11 | g >> 2 << 5 | b >> 3,
            .bgr24, .bgr32 => return px | opaque_alpha,
        }
    }
};

/// A bitmap in memory or the screen.
pub const Surface = struct {
    buf: []u8,
    w: u32,
    h: u32,
    is_screen: bool,
    format: Format = .bgr32,
    palette: Palette = grays(256),
    /// Row 0 of the image is the last one stored.
    bottom_up: bool = false,

    /// Surface of a registered bitmap; one of an unknown depth has no rows.
    pub fn ofBitmap(dib: *const state.DibInfo) Surface {
        const format = Format.of(dib.bpp, dib.rgb565);
        const f = format orelse .bgr32;
        const surface: Surface = .{
            .buf = if (dib.buffer != 0) state.dibSurface(dib) else &.{},
            .w = dib.width,
            .h = if (format != null) dib.height else 0,
            .is_screen = false,
            .format = f,
            .palette = if (dib.palette != 0) @ptrFromInt(dib.palette) else f.defaultPalette(),
            .bottom_up = dib.bottom_up,
        };
        return surface.clamped();
    }

    /// Bytes from one row to the next. Rows are padded to a 4-byte boundary (the
    /// Win32 DIB rule): a 24bpp row of width 3 is 12 bytes, 9 used and 3 pad.
    fn stride(self: *const Surface) usize {
        return @intCast(state.dibRowStride(self.w, self.format.bits()));
    }

    /// This surface without the rows its buffer does not hold: all of them
    /// without a GUI, whose framebuffer is empty, and the tail of a
    /// caller-registered buffer shorter than it declared.
    pub fn clamped(self: Surface) Surface {
        var fit = self;
        const row_bytes = self.stride();
        const held = if (row_bytes == 0) 0 else self.buf.len / row_bytes;
        if (held < self.h) fit.h = if (self.bottom_up) 0 else @intCast(held);
        return fit;
    }

    /// First byte of row `y`, which is below `h`.
    inline fn rowPtr(self: *const Surface, y: usize) [*]u8 {
        return self.buf.ptr + (if (self.bottom_up) self.h - 1 - y else y) * self.stride();
    }

    fn holds(self: *const Surface, x: i32, y: i32) bool {
        return x >= 0 and y >= 0 and x < self.w and y < self.h and self.buf.len != 0;
    }

    /// Whether the color table is `format`'s default: a device-dependent bitmap,
    /// which at 1bpp is monochrome.
    fn isMono(self: *const Surface) bool {
        return self.format == .index1 and self.palette == Format.index1.defaultPalette();
    }

    /// Stores `v` in `n` pixels of row `y` that lie on the surface.
    fn fillPixels(self: *const Surface, x0: usize, n: usize, y: usize, v: u32) void {
        const row = self.rowPtr(y);
        switch (self.format) {
            .bgr32 => @memset(@as([*]align(1) u32, @ptrCast(row))[x0..][0..n], v),
            inline else => |f| for (x0..x0 + n) |x| f.store(row, x, v),
        }
    }

    pub fn setPixel(self: *const Surface, x: i32, y: i32, color: u32) void {
        if (!self.holds(x, y)) return;
        self.fillPixels(@intCast(x), 1, @intCast(y), self.valueOf(color));
    }

    /// The stored value of a COLORREF.
    fn valueOf(self: *const Surface, color: u32) u32 {
        return self.format.value(self.palette, colorPixel(color));
    }

    /// Write one horizontal run `[x0, x1)` on row `y`, with one clip instead of
    /// `setPixel`'s bounds test per pixel.
    pub fn fillSpan(self: *const Surface, x0: i32, x1: i32, y: i32, color: u32) void {
        self.fillArea(x0, y, x1, @as(i64, y) + 1, color);
    }

    pub fn getPixel(self: *const Surface, x: i32, y: i32) u32 {
        // Win32 reports a read outside the surface as CLR_INVALID, which is
        // not a color: a guest flood fill must be able to tell it apart from
        // an actual black pixel.
        if (!self.holds(x, y)) return CLR_INVALID;
        const row = self.rowPtr(@intCast(y));
        // Inverse of colorPixel: BGRA to the COLORREF 0x00BBGGRR.
        return switch (self.format) {
            inline else => |f| @byteSwap(f.color(self.palette, f.load(row, @intCast(x)))) >> 8,
        };
    }

    pub fn drawLine(self: *const Surface, x0: i32, y0: i32, x1: i32, y1: i32, color: u32) void {
        // A horizontal or vertical line is a clipped fill, however long.
        if (y0 == y1 or x0 == x1) return self.fillArea(@min(x0, x1), @min(y0, y1), @as(i64, @max(x0, x1)) + 1, @as(i64, @max(y0, y1)) + 1, color);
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
        const v = self.valueOf(color);

        while (true) {
            if (self.holds(cx, cy)) self.fillPixels(@intCast(cx), 1, @intCast(cy), v);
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

    pub fn fillRect(self: *const Surface, x: i32, y: i32, w: i32, h: i32, color: u32) void {
        self.fillArea(x, y, @as(i64, x) + w, @as(i64, y) + h, color);
    }

    /// Fills columns `[left, right)` of rows `[top, bottom)`, clipped.
    fn fillArea(self: *const Surface, left: i64, top: i64, right: i64, bottom: i64, color: u32) void {
        if (self.buf.len == 0) return; // headless (.none backend): no framebuffer
        const x0: usize = @intCast(std.math.clamp(left, 0, self.w));
        const x1: usize = @intCast(std.math.clamp(right, 0, self.w));
        const y0: usize = @intCast(std.math.clamp(top, 0, self.h));
        const y1: usize = @intCast(std.math.clamp(bottom, 0, self.h));
        if (x1 <= x0 or y1 <= y0) return;
        const v = self.valueOf(color);
        for (y0..y1) |row| self.fillPixels(x0, x1 - x0, row, v);
    }

    fn sameFormat(self: *const Surface, other: *const Surface) bool {
        if (self.format != other.format) return false;
        const bits = self.format.bits();
        if (bits > 8 or self.palette == other.palette) return true;
        const colors = @as(usize, 1) << @intCast(bits);
        for (self.palette[0..colors], other.palette[0..colors]) |a, b| if (a != b) return false;
        return true;
    }
};

/// Raster operations the blits distinguish; every other code copies.
pub const BlitOp = enum {
    or_,
    and_,
    xor_,
    copy_,

    pub fn fromRop(rop: u32) BlitOp {
        return switch (rop) {
            0x00EE0086 => .or_, // SRCPAINT
            0x008800C6 => .and_, // SRCAND
            0x00660046 => .xor_, // SRCINVERT
            else => .copy_, // SRCCOPY
        };
    }

    inline fn combine(op: BlitOp, old: anytype, px: @TypeOf(old)) @TypeOf(old) {
        return switch (op) {
            .or_ => old | px,
            .and_ => old & px,
            .xor_ => old ^ px,
            .copy_ => px,
        };
    }

    /// Writes the source pixel `px` to `dst`; a combining op leaves it opaque.
    inline fn apply(comptime op: BlitOp, dst: *align(1) u32, px: u32) void {
        op.applyBlock(1, dst[0..1], .{px});
    }

    inline fn applyBlock(comptime op: BlitOp, comptime n: usize, dst: *align(1) [n]u32, px: @Vector(n, u32)) void {
        const old: @Vector(n, u32) = dst.*;
        const alpha: @Vector(n, u32) = @splat(if (op == .copy_) 0 else opaque_alpha);
        dst.* = op.combine(old, px) | alpha;
    }
};

/// Nearest-neighbour walk along one axis: step i samples source
/// origin + floor(i * src_len / dst_len). Stepping the quotient and remainder
/// reproduces that value exactly without a division per pixel.
const Stepper = struct {
    pos: usize,
    err: usize = 0,
    step: usize = 1,
    err_step: usize = 0,
    dst_len: usize = 1,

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

/// One axis of a blit as the guest gives it: an origin and an extent in the
/// destination and in the source. A negative extent runs down from the origin,
/// which it includes; signs that differ mirror the image.
pub const Axis = struct {
    dst: i64,
    dst_len: i64,
    src: i64,
    src_len: i64,

    pub fn unscaled(dst: i64, src: i64, len: i64) Axis {
        return .{ .dst = dst, .dst_len = len, .src = src, .src_len = len };
    }

    /// The part of the blit inside both surfaces. The walk visits the
    /// destination pixels `first..first + len`, from the last one when mirrored.
    const Clipped = struct { first: usize, len: usize, mirrored: bool, walk: Stepper };

    fn clip(self: Axis, dst_limit: u32, src_limit: u32) ?Clipped {
        // Extents are at most 2^31 and origins at most 2^32 from zero, so the
        // products below fit.
        const reach = std.math.maxInt(u32);
        const dst_len: i64 = @intCast(@min(@abs(self.dst_len), 1 << 31));
        const src_len: i64 = @intCast(@min(@abs(self.src_len), 1 << 31));
        if (dst_len == 0 or src_len == 0) return null;
        const dst = if (self.dst_len < 0) self.dst - dst_len + 1 else self.dst;
        const src = std.math.clamp(if (self.src_len < 0) self.src - src_len + 1 else self.src, -reach, reach);
        const mirrored = (self.dst_len < 0) != (self.src_len < 0);

        var lo: i64 = @max(0, -dst);
        var hi: i64 = @min(dst_len, @as(i64, dst_limit) - dst);
        if (mirrored) {
            const from_right = dst_len - hi;
            hi = dst_len - lo;
            lo = from_right;
        }
        // The first step at or past source pixel `at`: a ceiling division.
        const stepAt = struct {
            fn f(at: i64, d: i64, s: i64) i64 {
                return if (d == s) at else @divFloor(at * d + s - 1, s);
            }
        }.f;
        lo = @max(lo, stepAt(@max(0, -src), dst_len, src_len));
        hi = @min(hi, stepAt(std.math.clamp(src_limit - src, 0, src_len), dst_len, src_len));
        if (hi <= lo) return null;
        return .{
            .first = @intCast(if (mirrored) dst + dst_len - hi else dst + lo),
            .len = @intCast(hi - lo),
            .mirrored = mirrored,
            .walk = if (dst_len == src_len) .{ .pos = @intCast(src + lo) } else .{
                .pos = @intCast(src + @divFloor(lo * src_len, dst_len)),
                .err = @intCast(@mod(lo * src_len, dst_len)),
                .step = @intCast(@divFloor(src_len, dst_len)),
                .err_step = @intCast(@mod(src_len, dst_len)),
                .dst_len = @intCast(dst_len),
            },
        };
    }
};

/// Whether `len` bytes at `addr` share no byte with `buf`.
fn disjoint(addr: usize, len: usize, buf: []const u8) bool {
    return addr +| len <= @intFromPtr(buf.ptr) or addr >= @intFromPtr(buf.ptr) + buf.len;
}

/// What a blit does beyond moving pixels.
pub const BlitMode = struct {
    op: BlitOp,
    /// Whether a 32bpp source pixel keeps its top byte in a plain copy.
    keep_alpha: bool = false,
    /// COLORREFs of the destination and source DC, for a monochrome bitmap: its
    /// 0 and 1 bits show as the destination's text and background color, and
    /// source pixels of the source's background color set its bits.
    text_color: u32 = 0,
    bk_color: u32 = 0x00FFFFFF,
    src_bk_color: u32 = 0x00FFFFFF,
};

/// Draws `source` on `dest`. False when nothing of it lies on the surface.
pub fn blit(dest: *const Surface, source: *const Surface, x: Axis, y: Axis, mode: BlitMode) bool {
    const cols = x.clip(dest.w, source.w) orelse return false;
    const lines = y.clip(dest.h, source.h) orelse return false;
    var src = source.*;
    const mono_colors = [2]u32{ colorPixel(mode.text_color), colorPixel(mode.bk_color) };
    if (src.isMono() and !dest.isMono()) src.palette = &mono_colors;

    const same_bitmap = src.buf.ptr == dest.buf.ptr;
    const run: Blit = .{
        .dest = dest,
        .src = &src,
        .x = cols,
        .y = lines,
        .src_stable = disjoint(@intFromPtr(src.buf.ptr), src.buf.len, dest.buf) and
            disjoint(@intFromPtr(src.palette), 256 * 4, dest.buf),
        // Moving part of a bitmap down or right over itself starts from the far
        // end, so that no pixel is read after it was overwritten.
        .backward = same_bitmap and x.dst_len == x.src_len and y.dst_len == y.src_len and
            (lines.first > lines.walk.pos or (lines.first == lines.walk.pos and cols.first > cols.walk.pos)),
    };
    if (dest.format != .bgr32) {
        run.anyFormat(mode.op, if (dest.isMono() and !src.isMono()) colorPixel(mode.src_bk_color) else null);
    } else if (src.format == .bgr32 and mode.op == .copy_ and mode.keep_alpha) {
        run.toBgr32(.bgr32, .copy_, true);
    } else switch (src.format) {
        inline else => |format| switch (mode.op) {
            inline else => |op| run.toBgr32(format, op, false),
        },
    }
    return true;
}

/// A clipped blit, ready for the row kernels.
const Blit = struct {
    dest: *const Surface,
    src: *const Surface,
    x: Axis.Clipped,
    y: Axis.Clipped,
    /// Whether the source and its color table lie outside the destination, so
    /// drawing cannot change what a later row reads.
    src_stable: bool,
    backward: bool,

    /// The destination row of step `r`, and with `row` its source row.
    inline fn line(self: *const Blit, r: usize) usize {
        return if (self.y.mirrored or self.backward) self.y.len - 1 - r else r;
    }

    inline fn sourceRow(self: *const Blit, r: usize, row: *Stepper) usize {
        defer row.advance();
        return if (self.backward) self.y.walk.pos + self.line(r) else row.pos;
    }

    /// Pixels a 1:1 row converts at once. Without vector registers (the x86 and
    /// wasm32 targets) blocks only add spills, so those go one by one.
    const lanes = std.simd.suggestVectorLength(u32) orelse 1;

    fn toBgr32(self: *const Blit, comptime format: Format, comptime op: BlitOp, comptime keep_alpha: bool) void {
        const pixel = struct {
            inline fn at(palette: Palette, src_row: [*]const u8, sx: usize) u32 {
                return format.color(palette, format.load(src_row, sx)) | (if (keep_alpha) 0 else opaque_alpha);
            }
        }.at;
        const start = self.x.walk;
        const palette = self.src.palette;
        // 2x: one conversion per source pixel, stored as a pair.
        const double = self.src_stable and start.step == 0 and start.err_step * 2 == start.dst_len;
        var row = self.y.walk;
        var prev: ?struct { sy: usize, words: []align(1) u32 } = null;
        for (0..self.y.len) |r| {
            const dst = @as([*]align(1) u32, @ptrCast(self.dest.rowPtr(self.y.first + self.line(r))))[self.x.first..][0..self.x.len];
            const sy = self.sourceRow(r, &row);
            // An upscale repeats source rows: copy the row already drawn.
            if (op == .copy_ and self.src_stable) {
                if (prev) |p| if (p.sy == sy) {
                    @memcpy(dst, p.words);
                    continue;
                };
                prev = .{ .sy = sy, .words = dst };
            }

            const src_row = self.src.rowPtr(sy);
            var col = start;
            if (self.x.mirrored) {
                for (0..dst.len) |k| {
                    op.apply(&dst[dst.len - 1 - k], pixel(palette, src_row, col.pos));
                    col.advance();
                }
                continue;
            }
            var k: usize = 0;
            if (col.step == 1 and col.err_step == 0) {
                const sx = col.pos;
                if (keep_alpha) {
                    @memmove(std.mem.sliceAsBytes(dst), src_row[sx * 4 ..][0 .. dst.len * 4]);
                    continue;
                }
                if (self.backward) {
                    while (k < dst.len) : (k += 1) {
                        const i = dst.len - 1 - k;
                        op.apply(&dst[i], pixel(palette, src_row, sx +% i));
                    }
                    continue;
                }
                if (lanes > 1 and self.src_stable) {
                    while (dst.len - k >= lanes) : (k += lanes) {
                        var px: [lanes]u32 = undefined;
                        inline for (&px, 0..) |*p, i| p.* = pixel(palette, src_row, sx +% k +% i);
                        op.applyBlock(lanes, dst[k..][0..lanes], px);
                    }
                }
                for (dst[k..], k..) |*d, i| op.apply(d, pixel(palette, src_row, sx +% i));
                continue;
            }
            if (double and op == .copy_) {
                if (col.err != 0) {
                    dst[0] = pixel(palette, src_row, col.pos);
                    col.advance();
                    k = 1;
                }
                const sx = col.pos;
                const pairs = (dst.len - k) / 2;
                const out = dst[k..].ptr;
                for (0..pairs) |i| {
                    const px = pixel(palette, src_row, sx +% i);
                    out[i * 2] = px;
                    out[i * 2 + 1] = px;
                }
                k += pairs * 2;
                col.pos += pairs;
            }
            for (dst[k..]) |*d| {
                op.apply(d, pixel(palette, src_row, col.pos));
                col.advance();
            }
        }
    }

    /// Onto a bitmap that is not 32bpp: the raster operation works on stored
    /// values. With `mono_key` a destination bit is whether the source pixel
    /// has that color.
    fn anyFormat(self: *const Blit, op: BlitOp, mono_key: ?u32) void {
        const convert = !self.dest.sameFormat(self.src);
        var last_px: ?u32 = null;
        var last_value: u32 = 0;
        var row = self.y.walk;
        for (0..self.y.len) |r| {
            const dst_row = self.dest.rowPtr(self.y.first + self.line(r));
            const src_row = self.src.rowPtr(self.sourceRow(r, &row));
            var col = self.x.walk;
            for (0..self.x.len) |k| {
                const at = if (self.x.mirrored or self.backward) self.x.len - 1 - k else k;
                const sx = if (self.backward) self.x.walk.pos + at else col.pos;
                col.advance();
                const v = switch (self.src.format) {
                    inline else => |f| blk: {
                        const stored = f.load(src_row, sx);
                        if (!convert) break :blk stored;
                        const px = f.color(self.src.palette, stored) | opaque_alpha;
                        if (last_px != px) {
                            last_px = px;
                            last_value = if (mono_key) |key| @intFromBool(px == key) else self.dest.format.value(self.dest.palette, px);
                        }
                        break :blk last_value;
                    },
                };
                switch (self.dest.format) {
                    inline else => |f| f.store(dst_row, self.x.first + at, op.combine(f.load(dst_row, self.x.first + at), v)),
                }
            }
        }
    }
};
