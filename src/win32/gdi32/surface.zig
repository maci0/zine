//! Pixel storage behind the GDI drawing calls: the surface a DC draws on, the
//! formats a DIB can have, and the blit between two surfaces.

const std = @import("std");
const state = @import("state.zig");
const w32 = @import("../constants.zig");
const renderer = @import("../../gui/renderer.zig");
const region = @import("region.zig");

/// GetPixel's "the pixel is not on the surface" sentinel.
const CLR_INVALID: u32 = 0xFFFFFFFF;

/// Alpha byte of a BGRA word: drawn pixels are opaque.
const opaque_alpha: u32 = 0xFF000000;

/// Surface pixel of a COLORREF: 0x00BBGGRR to opaque BGRA, the byte order of the
/// framebuffer and of every DIB.
pub inline fn colorPixel(color: u32) u32 {
    return @byteSwap(color) >> 8 | opaque_alpha;
}

/// `amount` parts of 255 of one pixel over another.
fn mixed(under: u32, over: u32, amount: u32) u32 {
    var out: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shift| {
        const sum = (under >> shift & 0xFF) * (255 - amount) + (over >> shift & 0xFF) * amount;
        out |= (sum + 127) / 255 << shift;
    }
    return out;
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

pub const BI_RGB = 0;
pub const BI_RLE8 = 1;
pub const BI_RLE4 = 2;
pub const BI_BITFIELDS = 3;

/// The header of a BITMAPINFO, or of a BITMAPCOREINFO in the same form. That one
/// keeps its `biSize` of 12, before a color table of 3-byte entries.
pub fn readHeader(bmi: usize) w32.BITMAPINFOHEADER {
    const info: *align(1) const w32.BITMAPINFOHEADER = @ptrFromInt(bmi);
    if (info.biSize != core_header_size) return info.*;
    const width, const height, _, const bits = @as(*align(1) const [4]u16, @ptrFromInt(bmi + 4)).*;
    return .{ .biSize = core_header_size, .biWidth = width, .biHeight = height, .biBitCount = bits };
}

pub const core_header_size = 12;

/// Where the pixels of a packed DIB are, from its header: past the masks of
/// BI_BITFIELDS or the color table.
pub fn bitsOffset(hdr: *const w32.BITMAPINFOHEADER) usize {
    const masks: usize = if (hdr.biCompression == BI_BITFIELDS and hdr.biSize == @sizeOf(w32.BITMAPINFOHEADER)) 12 else 0;
    const all: u32 = if (hdr.biBitCount <= 8) @as(u32, 1) << @intCast(hdr.biBitCount) else 0;
    const colors: usize = if (hdr.biClrUsed != 0) @min(hdr.biClrUsed, 256) else all;
    return hdr.biSize + masks + colors * @as(usize, if (hdr.biSize == core_header_size) 3 else 4);
}

/// The color table after a header, copied to `table` when its entries are not
/// RGBQUADs.
pub fn colorTable(bmi: usize, hdr: *const w32.BITMAPINFOHEADER, table: *[256]u32) Palette {
    if (hdr.biSize != core_header_size or hdr.biBitCount > 8) return @ptrFromInt(bmi +% hdr.biSize);
    const triples: [*]const [3]u8 = @ptrFromInt(bmi + core_header_size);
    for (table[0 .. @as(usize, 1) << @intCast(hdr.biBitCount)], triples) |*entry, t| {
        entry.* = t[0] | @as(u32, t[1]) << 8 | @as(u32, t[2]) << 16;
    }
    return table;
}

/// Expands BI_RLE8 or BI_RLE4 into the rows of an 8bpp DIB, bottom row first.
/// Pixels the codes skip keep their value.
pub fn expandRle(codes: []const u8, rows: []u8, w: u32, h: u32, four_bits: bool) void {
    const stride: usize = @intCast(state.dibRowStride(w, 8));
    var x: usize = 0;
    var y: usize = 0;
    var i: usize = 0;
    while (i + 1 < codes.len and y < h) {
        const first, const second = codes[i..][0..2].*;
        i += 2;
        // A run repeats the second byte; an absolute one lists `second` pixels.
        var count: usize = first;
        const absolute = first == 0;
        if (absolute) switch (second) {
            0 => {
                x = 0;
                y += 1;
                continue;
            },
            1 => return,
            2 => {
                if (i + 1 >= codes.len) return;
                x += codes[i];
                y += codes[i + 1];
                i += 2;
                continue;
            },
            else => count = second,
        };
        for (0..count) |k| {
            const at = if (!absolute) i - 1 else i + (if (four_bits) k / 2 else k);
            if (at >= codes.len) return;
            const byte = codes[at];
            if (x < w) rows[y * stride + x] = if (!four_bits) byte else if (k % 2 == 0) byte >> 4 else byte & 0x0F;
            x += 1;
        }
        // The pixels of an absolute run are padded to a 16-bit boundary.
        if (absolute) i += ((if (four_bits) (count + 1) / 2 else count) + 1) / 2 * 2;
    }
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

    pub fn defaultPalette(self: Format) Palette {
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

/// The surface that has the pixels of the screen in place of the framebuffer:
/// that of DirectDraw in an 8bpp mode, if there is one.
pub var indexed_screen: ?*const fn () ?Surface = null;

/// What a DC of the screen or a window draws on.
pub fn screenSurface() Surface {
    if (indexed_screen) |indexed| if (indexed()) |found| return found;
    return framebuffer();
}

pub fn framebuffer() Surface {
    const screen: Surface = .{ .buf = renderer.global_framebuf, .w = renderer.frameWidth(), .h = renderer.frameHeight(), .is_screen = true };
    return screen.clamped();
}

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
    /// Bytes from one row to the next, when they are not those of `w` pixels.
    pitch: ?usize = null,
    /// Ternary raster operation that shapes and fills are drawn with, their color
    /// being the pattern.
    ink: u8 = pattern_copy,
    /// The only pixels that are drawn on, as `region.zig` keeps them, or null for all.
    clip: ?[]const w32.RECT = null,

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
        return self.pitch orelse @intCast(state.dibRowStride(self.w, self.format.bits()));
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

    /// The pixels of this top-down surface inside `area`, as a surface that starts
    /// at the first of them. The pixels are whole bytes.
    pub fn view(self: Surface, area: w32.RECT) Surface {
        std.debug.assert(!self.bottom_up and self.format.bits() % 8 == 0 and self.clip == null);
        const left: usize = @intCast(std.math.clamp(@as(i64, area.left), 0, self.w));
        const top: usize = @intCast(std.math.clamp(@as(i64, area.top), 0, self.h));
        const right: usize = @intCast(std.math.clamp(@as(i64, area.right), 0, self.w));
        const bottom: usize = @intCast(std.math.clamp(@as(i64, area.bottom), 0, self.h));
        var part = self;
        part.pitch = self.stride();
        part.w = @intCast(right -| left);
        part.h = @intCast(bottom -| top);
        part.buf = if (part.w == 0 or part.h == 0) &.{} else self.buf[top * part.pitch.? + left * self.format.bits() / 8 ..];
        return part;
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
    fn fillPixels(self: *const Surface, x0: usize, n: usize, y: usize, color: u32) void {
        const row = self.rowPtr(y);
        const alpha = if (self.format == .bgr32) opaque_alpha else 0;
        var v = color;
        if (self.ink != pattern_copy) {
            if (usesDest(self.ink)) switch (self.format) {
                inline else => |f| {
                    for (x0..x0 + n) |x| f.store(row, x, ternary(self.ink, color, 0, f.load(row, x)) | alpha);
                    return;
                },
            };
            v = ternary(self.ink, color, 0, 0) | alpha;
        }
        switch (self.format) {
            .bgr32 => @memset(@as([*]align(1) u32, @ptrCast(row))[x0..][0..n], v),
            .rgb555, .rgb565 => @memset(@as([*]align(1) u16, @ptrCast(row))[x0..][0..n], @truncate(v)),
            .index8 => @memset(row[x0..][0..n], @truncate(v)),
            inline else => |f| for (x0..x0 + n) |x| f.store(row, x, v),
        }
    }

    /// Whether the clip lets a pixel be drawn on.
    fn lets(self: *const Surface, x: i32, y: i32) bool {
        return if (self.clip) |list| region.contains(list, x, y) else true;
    }

    pub fn setPixel(self: *const Surface, x: i32, y: i32, color: u32) void {
        if (!self.holds(x, y) or !self.lets(x, y)) return;
        self.fillPixels(@intCast(x), 1, @intCast(y), self.valueOf(color));
    }

    /// The stored value of a COLORREF.
    pub fn valueOf(self: *const Surface, color: u32) u32 {
        return self.format.value(self.palette, colorPixel(color));
    }

    /// Write one horizontal run `[x0, x1)` on row `y`, with one clip instead of
    /// `setPixel`'s bounds test per pixel.
    pub fn fillSpan(self: *const Surface, x0: i32, x1: i32, y: i32, color: u32) void {
        self.fillArea(x0, y, x1, @as(i64, y) + 1, color);
    }

    /// Mixes a COLORREF into the pixels of row `y` from `x` on, by how much of each
    /// is covered. A bitmap with a color table has no shades: half covered counts as
    /// covered.
    pub fn blendRow(self: *const Surface, x: i32, y: i32, coverage: []const u8, color: u32) void {
        const list = self.clip orelse return self.blendWhole(x, y, coverage, color);
        for (list) |rect| {
            if (y < rect.top or y >= rect.bottom) continue;
            const from: usize = @intCast(std.math.clamp(@as(i64, rect.left) - x, 0, @as(i64, @intCast(coverage.len))));
            const to: usize = @intCast(std.math.clamp(@as(i64, rect.right) - x, 0, @as(i64, @intCast(coverage.len))));
            if (from < to) self.blendWhole(x +| @as(i32, @intCast(from)), y, coverage[from..to], color);
        }
    }

    fn blendWhole(self: *const Surface, x: i32, y: i32, coverage: []const u8, color: u32) void {
        const skipped: usize = @intCast(@max(0, -@as(i64, x)));
        if (y < 0 or y >= self.h or x >= self.w or skipped >= coverage.len or self.buf.len == 0) return;
        const start: usize = @intCast(@max(0, x));
        const shown = coverage[skipped..][0..@min(coverage.len - skipped, self.w - start)];
        const row = self.rowPtr(@intCast(y));
        const over = colorPixel(color);
        const solid = self.valueOf(color);
        switch (self.format) {
            inline else => |f| for (shown, start..) |amount, at| {
                if (amount == 0) continue;
                const shaded = f != .index1 and f != .index4 and f != .index8;
                if (!shaded and amount < 128) continue;
                f.store(row, at, if (shaded and amount < 255) f.value(self.palette, mixed(f.color(self.palette, f.load(row, at)), over, amount)) else solid);
            },
        }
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

    /// Draws from (x0, y0) to (x1, y1), with that last pixel only if `closed`.
    pub fn drawLine(self: *const Surface, x0: i32, y0: i32, x1: i32, y1: i32, color: u32, closed: bool) void {
        self.drawDashed(x0, y0, x1, y1, closed, &.{ .color = color });
    }

    /// The pixels of a line one pixel wide.
    pub const Dashes = struct {
        color: u32,
        /// Lengths of its strokes and gaps, in turn. None is a solid line.
        lengths: []const u8 = &.{},
        /// Color of the gaps, null for none.
        gap: ?u32 = null,
        /// How far into the pattern it starts.
        phase: u64 = 0,

        /// The color `step` pixels from the start.
        fn at(self: *const Dashes, step: u64) ?u32 {
            var period: u64 = 0;
            for (self.lengths) |length| period += length;
            if (period == 0) return self.color;
            var rest = (self.phase +% step) % period;
            for (self.lengths, 0..) |length, i| {
                if (rest < length) return if (i % 2 == 0) self.color else self.gap;
                rest -= length;
            }
            return self.color;
        }
    };

    /// `drawLine` with a pattern of strokes.
    pub fn drawDashed(self: *const Surface, x0: i32, y0: i32, x1: i32, y1: i32, closed: bool, dashes: *const Dashes) void {
        if (self.buf.len == 0) return;
        const from = [2]i64{ x0, y0 };
        const delta = [2]i64{ @as(i64, x1) - x0, @as(i64, y1) - y0 };
        const length = [2]i64{ @intCast(@abs(delta[0])), @intCast(@abs(delta[1])) };
        // Pixels along the longer, major axis.
        const major: usize = @intFromBool(length[1] > length[0]);
        const minor = 1 - major;
        const count = length[major] + @intFromBool(closed);
        if (length[minor] == 0 and dashes.lengths.len == 0) {
            // A clipped fill, however long.
            var low = from;
            var high = [2]i64{ from[0] + 1, from[1] + 1 };
            if (delta[major] < 0) low[major] -= count - 1;
            high[major] = low[major] + count;
            return self.fillArea(low[0], low[1], high[0], high[1], dashes.color);
        }

        // Step n is n pixels along the major axis and floor((2 * short * n +
        // long) / (2 * long)) along the minor one: Bresenham's line. Solving
        // both for the surface's edges leaves the steps inside. i128: the
        // products reach 2^66.
        const long: i128 = @max(length[major], 1);
        const short: i128 = length[minor];
        const size = [2]i64{ self.w, self.h };
        const span = struct {
            /// Distances from `at` in the direction of `d` inside [0, limit).
            fn f(at: i64, d: i64, limit: i64) [2]i128 {
                return if (d > 0) .{ -at, limit - at } else .{ at - limit + 1, at + 1 };
            }
        }.f;
        const along = span(from[major], delta[major], size[major]);
        const across = span(from[minor], delta[minor], size[minor]);
        // The first step whose minor distance is at least `m`.
        const reach = struct {
            fn f(m: i128, l: i128, s: i128) i128 {
                if (s == 0) return if (m > 0) std.math.maxInt(i64) else 0;
                return @divFloor(2 * l * m - l + 2 * s - 1, 2 * s);
            }
        }.f;
        const first = @max(0, along[0], if (across[0] > 0) reach(across[0], long, short) else 0);
        const end = @min(count, along[1], reach(across[1], long, short));
        if (end <= first) return;

        const scaled = 2 * short * first + long;
        var rest: i64 = @intCast(@mod(scaled, 2 * long));
        var at: [2]i64 = undefined;
        const step = [2]i64{ std.math.sign(delta[0]), std.math.sign(delta[1]) };
        at[major] = from[major] + step[major] * @as(i64, @intCast(first));
        at[minor] = from[minor] + step[minor] * @as(i64, @intCast(@divFloor(scaled, 2 * long)));
        const v = self.valueOf(dashes.color);
        const gap = if (dashes.gap) |color| self.valueOf(color) else null;
        for (0..@intCast(end - first)) |n| {
            const stored = if (dashes.lengths.len == 0) v else if (dashes.at(@as(u64, @intCast(first)) + n)) |color| if (color == dashes.color) v else gap.? else null;
            if (stored) |value| if (self.lets(@intCast(at[0]), @intCast(at[1]))) self.fillPixels(@intCast(at[0]), 1, @intCast(at[1]), value);
            at[major] += step[major];
            rest += 2 * length[minor];
            if (rest >= 2 * @max(length[major], 1)) {
                rest -= 2 * @max(length[major], 1);
                at[minor] += step[minor];
            }
        }
    }

    pub fn fillRect(self: *const Surface, x: i32, y: i32, w: i32, h: i32, color: u32) void {
        self.fillArea(x, y, @as(i64, x) + w, @as(i64, y) + h, color);
    }

    /// Fills columns `[left, right)` of rows `[top, bottom)`, clipped.
    pub fn fillArea(self: *const Surface, left: i64, top: i64, right: i64, bottom: i64, color: u32) void {
        self.fillValue(left, top, right, bottom, self.valueOf(color));
    }

    /// `fillArea` with a stored pixel value.
    pub fn fillValue(self: *const Surface, left: i64, top: i64, right: i64, bottom: i64, v: u32) void {
        const list = self.clip orelse return self.fillWhole(left, top, right, bottom, v);
        for (list) |rect| self.fillWhole(@max(left, rect.left), @max(top, rect.top), @min(right, rect.right), @min(bottom, rect.bottom), v);
    }

    fn fillWhole(self: *const Surface, left: i64, top: i64, right: i64, bottom: i64, v: u32) void {
        if (self.buf.len == 0) return; // headless (.none backend): no framebuffer
        const x0: usize = @intCast(std.math.clamp(left, 0, self.w));
        const x1: usize = @intCast(std.math.clamp(right, 0, self.w));
        const y0: usize = @intCast(std.math.clamp(top, 0, self.h));
        const y1: usize = @intCast(std.math.clamp(bottom, 0, self.h));
        if (x1 <= x0 or y1 <= y0) return;
        self.fillPixels(x0, x1 - x0, y0, v);
        const bytes = self.format.bits() / 8;
        // Copying the first row is twice as fast as storing pixels.
        const first = if (bytes != 0 and self.ink == pattern_copy) (self.rowPtr(y0) + x0 * bytes)[0 .. (x1 - x0) * bytes] else null;
        for (y0 + 1..y1) |row| {
            if (first) |pixels| @memcpy(self.rowPtr(row) + x0 * bytes, pixels) else self.fillPixels(x0, x1 - x0, row, v);
        }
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

/// PATCOPY's code.
const pattern_copy = 0xF0;

/// The result of the ternary raster operation `code`: bits 16 to 23 of a ROP
/// name the result for each combination of a pattern, source and destination bit.
fn ternary(code: u8, p: u32, s: u32, d: u32) u32 {
    var out: u32 = 0;
    inline for (0..8) |i| {
        if (code >> i & 1 != 0)
            out |= (if (i & 4 != 0) p else ~p) & (if (i & 2 != 0) s else ~s) & (if (i & 1 != 0) d else ~d);
    }
    return out;
}

pub fn usesPattern(code: u8) bool {
    return (code >> 4 ^ code) & 0x0F != 0;
}

pub fn usesSource(code: u8) bool {
    return (code >> 2 ^ code) & 0x33 != 0;
}

fn usesDest(code: u8) bool {
    return (code >> 1 ^ code) & 0x55 != 0;
}

/// The code of a ternary raster operation such as SRCCOPY.
pub fn ropCode(rop: u32) u8 {
    return @truncate(rop >> 16);
}

/// The ternary code of a pen mix mode, R2_BLACK (1) to R2_WHITE (16): those are
/// one more than the results for each pen and destination bit.
pub fn mixCode(rop2: i32) u8 {
    if (rop2 < 1 or rop2 > 16) return pattern_copy;
    const mix: u8 = @intCast(rop2 - 1);
    const destination_only = mix & 3;
    const with_pen = mix >> 2;
    return destination_only * 0b101 | with_pen * 0b1010000;
}

/// Raster operations with row kernels of their own.
pub const BlitOp = enum {
    or_,
    and_,
    xor_,
    copy_,

    pub fn fromRop(rop: u32) ?BlitOp {
        return switch (rop) {
            0x00EE0086 => .or_, // SRCPAINT
            0x008800C6 => .and_, // SRCAND
            0x00660046 => .xor_, // SRCINVERT
            0x00CC0020 => .copy_, // SRCCOPY
            else => null,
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
        self.pos +%= self.step;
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

    /// The destination pixels, from the first to past the last.
    pub fn destination(self: Axis) [2]i64 {
        return if (self.dst_len < 0) .{ self.dst + self.dst_len + 1, self.dst + 1 } else .{ self.dst, self.dst + self.dst_len };
    }

    /// The part of the blit inside both surfaces. The walk visits the
    /// destination pixels `first..first + len`, from the last one when mirrored.
    const Clipped = struct {
        first: usize,
        len: usize,
        mirrored: bool,
        walk: Stepper,

        /// The walk from its start, or for a 1:1 blit from the far end.
        inline fn from(self: *const Clipped, far_end: bool) Walk {
            const reversed = self.mirrored or far_end;
            var walk: Walk = .{ .src = self.walk, .dst = self.first, .step = if (reversed) std.math.maxInt(usize) else 1 };
            if (reversed) walk.dst += self.len - 1;
            if (far_end) {
                walk.src.pos += self.len - 1;
                walk.src.step = std.math.maxInt(usize);
            }
            return walk;
        }
    };

    /// The destination and source pixel of one step. Both go one back by wrapping.
    const Walk = struct {
        src: Stepper,
        dst: usize,
        step: usize,

        inline fn advance(self: *Walk) void {
            self.dst +%= self.step;
            self.src.advance();
        }
    };

    /// With the destination pixels from `dst_from`, which is not negative, to `dst_limit`.
    fn clip(self: Axis, dst_from: i64, dst_limit: i64, src_limit: u32) ?Clipped {
        // Extents are at most 2^31 and origins at most 2^32 from zero, so the
        // products below fit.
        const reach = std.math.maxInt(u32);
        const dst_len: i64 = @intCast(@min(@abs(self.dst_len), 1 << 31));
        const src_len: i64 = @intCast(@min(@abs(self.src_len), 1 << 31));
        if (dst_len == 0 or src_len == 0) return null;
        const dst = if (self.dst_len < 0) self.dst - dst_len + 1 else self.dst;
        const src = std.math.clamp(if (self.src_len < 0) self.src - src_len + 1 else self.src, -reach, reach);
        const mirrored = (self.dst_len < 0) != (self.src_len < 0);

        var lo: i64 = @max(0, dst_from - dst);
        var hi: i64 = @min(dst_len, dst_limit - dst);
        if (mirrored) {
            const from_right = dst_len - hi;
            hi = dst_len - lo;
            lo = from_right;
        }
        // The first step at or past source pixel `at`: a ceiling division.
        const stepAt = struct {
            fn f(at: i64, d: i64, s: i64) i64 {
                if (s <= 0 or d == s) return at;
                return @divFloor(at * d + s - 1, s);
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
    op: BlitOp = .copy_,
    /// Code of a ternary raster operation to use in place of `op`, and the
    /// COLORREF of its pattern.
    ternary: ?u8 = null,
    pattern: u32 = 0,
    /// Whether a 32bpp source pixel keeps its top byte in a plain copy. On the
    /// screen that is an alpha, and as most guests leave it 0, none is kept.
    keep_alpha: bool = false,
    /// COLORREFs of the destination and source DC, for a monochrome bitmap: its
    /// 0 and 1 bits show as the destination's text and background color, and
    /// source pixels of the source's background color set its bits. Without that
    /// one, the nearest of black and white does.
    text_color: u32 = 0,
    bk_color: u32 = 0x00FFFFFF,
    src_bk_color: ?u32 = null,
    /// Stored source pixels of this value are not drawn.
    key: ?u32 = null,

    pub fn ofRop(rop: u32, pattern: u32) BlitMode {
        const op = BlitOp.fromRop(rop) orelse return .{ .ternary = ropCode(rop), .pattern = pattern };
        return .{ .op = op };
    }
};

/// Draws `source` on `dest`. False when nothing of it lies on the surface.
pub fn blit(dest: *const Surface, source: *const Surface, x: Axis, y: Axis, mode: BlitMode) bool {
    var from = source.*;
    var copied: []u8 = &.{};
    defer if (copied.len != 0) std.heap.page_allocator.free(copied);
    if (dest.clip) |list| if (list.len > 1 and !disjoint(@intFromPtr(source.buf.ptr), source.buf.len, dest.buf)) {
        // A part drawn first would change what a later one reads.
        copied = std.heap.page_allocator.dupe(u8, source.buf) catch &.{};
        if (copied.len != 0) from.buf = copied;
    };
    var drew = false;
    var parts: Parts = .init(dest);
    while (parts.next()) |part| {
        const cols = x.clip(part.left, part.right, source.w) orelse continue;
        const lines = y.clip(part.top, part.bottom, source.h) orelse continue;
        blitPart(dest, &from, x, y, cols, lines, mode);
        drew = true;
    }
    return drew;
}

/// The parts of a surface its clip leaves.
const Parts = struct {
    list: ?[]const w32.RECT,
    whole: w32.RECT,
    at: usize = 0,

    fn init(of: *const Surface) Parts {
        return .{ .list = of.clip, .whole = .{ .left = 0, .top = 0, .right = std.math.lossyCast(i32, of.w), .bottom = std.math.lossyCast(i32, of.h) } };
    }

    fn next(self: *Parts) ?w32.RECT {
        defer self.at += 1;
        const list = self.list orelse return if (self.at == 0) self.whole else null;
        if (self.at >= list.len) return null;
        const rect = list[self.at];
        return .{
            .left = @max(rect.left, 0),
            .top = @max(rect.top, 0),
            .right = @min(rect.right, self.whole.right),
            .bottom = @min(rect.bottom, self.whole.bottom),
        };
    }
};

fn blitPart(dest: *const Surface, source: *const Surface, x: Axis, y: Axis, cols: Axis.Clipped, lines: Axis.Clipped, mode: BlitMode) void {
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
    if (dest.format != .bgr32 or mode.key != null or mode.ternary != null) {
        const mono_key = if (dest.isMono() and !src.isMono()) mode.src_bk_color else null;
        run.anyFormat(mode, if (mono_key) |key| colorPixel(key) else null);
    } else if (src.format == .bgr32 and mode.op == .copy_ and mode.keep_alpha and !dest.is_screen) {
        run.toBgr32(.bgr32, .copy_, true);
    } else switch (src.format) {
        inline else => |format| switch (mode.op) {
            inline else => |op| run.toBgr32(format, op, false),
        },
    }
}

/// Mixes `source` into `dest` by `opacity` parts of 255 and, if it has alpha, by the
/// top byte of each of its pixels, whose colors are multiplied by it already.
pub fn blend(dest: *const Surface, source: *const Surface, x: Axis, y: Axis, opacity: u8, has_alpha: bool) void {
    var parts: Parts = .init(dest);
    while (parts.next()) |part| {
        const cols = x.clip(part.left, part.right, source.w) orelse continue;
        const lines = y.clip(part.top, part.bottom, source.h) orelse continue;
        blendPart(dest, source, cols, lines, opacity, has_alpha);
    }
}

fn blendPart(dest: *const Surface, source: *const Surface, cols: Axis.Clipped, lines: Axis.Clipped, opacity: u8, has_alpha: bool) void {
    var row = lines.from(false);
    for (0..lines.len) |_| {
        defer row.advance();
        const dst_row = dest.rowPtr(row.dst);
        const src_row = source.rowPtr(row.src.pos);
        var at = cols.from(false);
        for (0..cols.len) |_| {
            defer at.advance();
            const over = switch (source.format) {
                inline else => |f| f.color(source.palette, f.load(src_row, at.src.pos)),
            };
            const alpha = if (has_alpha) over >> 24 else 255;
            const kept = 255 - alpha * opacity / 255;
            switch (dest.format) {
                inline else => |f| {
                    const under = f.color(dest.palette, f.load(dst_row, at.dst));
                    var out: u32 = 0;
                    inline for (.{ 0, 8, 16 }) |shift| {
                        const sum = (under >> shift & 0xFF) * kept + (over >> shift & 0xFF) * opacity;
                        out |= @as(u32, @min((sum + 127) / 255, 255)) << shift;
                    }
                    f.store(dst_row, at.dst, f.value(dest.palette, out));
                },
            }
        }
    }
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
        var row = self.y.from(self.backward);
        var prev: ?struct { sy: usize, words: []align(1) u32 } = null;
        for (0..self.y.len) |_| {
            defer row.advance();
            const dst_row: [*]align(1) u32 = @ptrCast(self.dest.rowPtr(row.dst));
            const dst = dst_row[self.x.first..][0..self.x.len];
            const sy = row.src.pos;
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
            if (keep_alpha and self.unscaled()) {
                @memmove(std.mem.sliceAsBytes(dst), src_row[col.pos * 4 ..][0 .. dst.len * 4]);
                continue;
            }
            if (self.x.mirrored or self.backward) {
                var at = self.x.from(self.backward);
                for (0..dst.len) |_| {
                    op.apply(&dst_row[at.dst], pixel(palette, src_row, at.src.pos));
                    at.advance();
                }
                continue;
            }
            var k: usize = 0;
            if (self.unscaled()) {
                const sx = col.pos;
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

    /// Whether each row is a run of source pixels.
    fn unscaled(self: *const Blit) bool {
        return !self.x.mirrored and self.x.walk.step == 1 and self.x.walk.err_step == 0;
    }

    /// Copies stored values between surfaces of one format.
    fn moveValues(self: *const Blit, comptime format: Format, key: ?u32) void {
        const bits = comptime format.bits();
        const color_bits: u32 = comptime (1 << @min(bits, 24)) - 1;
        const bytes = bits / 8;
        const len = self.x.len * bytes;
        var row = self.y.from(self.backward);
        var prev: ?struct { sy: usize, pixels: []const u8 } = null;
        for (0..self.y.len) |_| {
            defer row.advance();
            const sy = row.src.pos;
            const dst_row = self.dest.rowPtr(row.dst);
            const src_row = self.src.rowPtr(sy);
            if (bytes != 0 and key == null) {
                const pixels = dst_row[self.x.first * bytes ..][0..len];
                if (self.unscaled()) {
                    @memmove(pixels, src_row[self.x.walk.pos * bytes ..]);
                    continue;
                }
                // An upscale repeats source rows.
                if (self.src_stable) {
                    if (prev) |p| if (p.sy == sy) {
                        @memcpy(pixels, p.pixels);
                        continue;
                    };
                    prev = .{ .sy = sy, .pixels = pixels };
                }
            }
            var at = self.x.from(self.backward);
            for (0..self.x.len) |_| {
                defer at.advance();
                const v = format.load(src_row, at.src.pos);
                if (key) |transparent| if ((v ^ transparent) & color_bits == 0) continue;
                format.store(dst_row, at.dst, v);
            }
        }
    }

    /// The blits without a row kernel. The raster operation works on stored
    /// values. With `mono_key` a destination bit is whether the source pixel
    /// has that color.
    fn anyFormat(self: *const Blit, mode: BlitMode, mono_key: ?u32) void {
        const pattern = self.dest.valueOf(mode.pattern);
        const alpha = if (self.dest.format == .bgr32) opaque_alpha else 0;
        const convert = !self.dest.sameFormat(self.src);
        if (!convert and mode.op == .copy_ and mode.ternary == null) switch (self.dest.format) {
            inline else => |format| return self.moveValues(format, mode.key),
        };
        var last_px: ?u32 = null;
        var last_value: u32 = 0;
        var row = self.y.from(self.backward);
        for (0..self.y.len) |_| {
            defer row.advance();
            const dst_row = self.dest.rowPtr(row.dst);
            const src_row = self.src.rowPtr(row.src.pos);
            var at = self.x.from(self.backward);
            for (0..self.x.len) |_| {
                defer at.advance();
                const v = switch (self.src.format) {
                    inline else => |f| blk: {
                        const stored = f.load(src_row, at.src.pos);
                        const color_bits: u32 = comptime (1 << @min(f.bits(), 24)) - 1;
                        if (mode.key) |key| if ((stored ^ key) & color_bits == 0) continue;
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
                    inline else => |f| {
                        const old = f.load(dst_row, at.dst);
                        f.store(dst_row, at.dst, if (mode.ternary) |code| ternary(code, pattern, v, old) | alpha else mode.op.combine(old, v));
                    },
                }
            }
        }
    }
};

test "a view of a surface keeps to its area" {
    var px: [4 * 3]u32 = @splat(0);
    const whole: Surface = .{ .buf = std.mem.sliceAsBytes(&px), .w = 4, .h = 3, .is_screen = false };
    const part = whole.view(.{ .left = 1, .top = 1, .right = 3, .bottom = 9 });
    part.fillRect(0, 0, 100, 100, 0xFFFFFF);
    for (px, 0..) |got, i| {
        const inside = i / 4 >= 1 and (i % 4 == 1 or i % 4 == 2);
        try std.testing.expectEqual(@as(u32, if (inside) 0xFFFFFFFF else 0), got);
    }
    // One outside, or turned around, has no pixels.
    for ([_]w32.RECT{ .{ .left = 9, .top = 0, .right = 12, .bottom = 3 }, .{ .left = 3, .top = 2, .right = 1, .bottom = 0 } }) |area| {
        const none = whole.view(area);
        none.fillRect(0, 0, 4, 4, 0);
        try std.testing.expectEqual(@as(usize, 0), none.buf.len);
    }
}
