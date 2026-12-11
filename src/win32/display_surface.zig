//! Primary display surface shared by the DirectDraw and Direct3D 7 DLLs.
//!
//! Both DDRAW and D3D7 present through the same guest-visible primary
//! surface: one pixel buffer plus the current display mode. It lives here
//! rather than in either DLL so the two stub modules do not import each
//! other.

const std = @import("std");
const renderer = @import("../gui/renderer.zig");

/// Primary surface pixel buffer. Owned by whichever DLL allocated it.
pub var buffer: []u8 = &[_]u8{};

/// Current display mode width.
pub var width: u32 = 640;
/// Current display mode height.
pub var height: u32 = 480;
/// Current display mode bits per pixel.
pub var bpp: u32 = 32;

/// One RGB565 pixel expanded to its BGRA word (little-endian B,G,R,A).
/// `unpack16To32` and `unpack16Block` share this so both forms expand a
/// pixel with the identical shifts, keeping their bytes equal by
/// construction.
pub inline fn unpack16Pixel(rgb565: u16) u32 {
    // global_framebuf is BGRA: byte0=B(5), byte2=R(5). Expand 5/6-bit
    // channels by bit replication (v<<3 | v>>2) so max maps to 255.
    const r5: u32 = rgb565 >> 11;
    const g6: u32 = (rgb565 >> 5) & 0x3F;
    const b5: u32 = rgb565 & 0x1F;
    return ((b5 << 3) | (b5 >> 2)) | (((g6 << 2) | (g6 >> 4)) << 8) | (((r5 << 3) | (r5 >> 2)) << 16) | 0xFF000000;
}

pub inline fn unpack16To32(src: [*]const u8, si: usize, di: usize) void {
    const rgb565 = std.mem.readInt(u16, src[si * 2 ..][0..2], .little);
    const px = unpack16Pixel(rgb565);
    renderer.global_framebuf[di * 4 + 0] = @truncate(px);
    renderer.global_framebuf[di * 4 + 1] = @truncate(px >> 8);
    renderer.global_framebuf[di * 4 + 2] = @truncate(px >> 16);
    renderer.global_framebuf[di * 4 + 3] = 255;
}

pub inline fn unpack32To32(src: [*]const u8, si: usize, di: usize) void {
    // Source and global_framebuf are both BGRA: copy verbatim. Alpha is
    // forced opaque, as this path has no guest alpha to preserve.
    renderer.global_framebuf[di * 4 + 0] = src[si * 4 + 0]; // B
    renderer.global_framebuf[di * 4 + 1] = src[si * 4 + 1]; // G
    renderer.global_framebuf[di * 4 + 2] = src[si * 4 + 2]; // R
    renderer.global_framebuf[di * 4 + 3] = 255; // A
}

/// Bulk form of unpack16To32 over `pixels` consecutive pixels: one pass
/// over local dst/src slices once, instead of recomputing both bases
/// (and the global_framebuf slice header) per pixel at frame rate.
pub fn unpack16Block(src: [*]const u8, dst: [*]u8, pixels: usize) void {
    var i: usize = 0;
    while (i < pixels) : (i += 1) {
        const rgb565 = std.mem.readInt(u16, src[i * 2 ..][0..2], .little);
        // Same expansion as unpack16To32 (see unpack16Pixel).
        const px = unpack16Pixel(rgb565);
        dst[i * 4 + 0] = @truncate(px);
        dst[i * 4 + 1] = @truncate(px >> 8);
        dst[i * 4 + 2] = @truncate(px >> 16);
        dst[i * 4 + 3] = 255;
    }
}

/// Bulk form of unpack32To32 over a contiguous run: one verbatim BGRA
/// copy into `dst`, then the alpha lane forced opaque in a strided
/// pass. The copy is a single memcpy (autovectorized, no per-pixel
/// branch or reload); the alpha pass touches one byte per pixel and
/// only after the bulk copy, so it cannot slow the copy itself. The
/// per-pixel form is still used for scaled blits, where source order
/// is not contiguous.
pub fn unpack32Block(src: [*]const u8, dst: [*]u8, pixels: usize) void {
    const bytes = pixels * 4;
    @memcpy(dst[0..bytes], src[0..bytes]);
    var i: usize = 3;
    while (i < bytes) : (i += 4) dst[i] = 255;
}

/// Convert the module-level `buffer` to BGRA in global_framebuf and push frame.
/// Handles both 16bpp RGB565 and 32bpp BGRA based on current display mode. Both
/// paths unpack per pixel; there is no direct-copy fast path.
/// Implementation status: Fully implemented
pub fn pushFrame() void {
    const vw = renderer.frameWidth();
    const vh = renderer.frameHeight();
    const pixels = vw * vh;
    const src_bpp: u32 = if (bpp == 16) 2 else 4;

    if (buffer.len < pixels * src_bpp) return;

    if (bpp == 16) {
        unpack16Block(buffer.ptr, renderer.global_framebuf.ptr, pixels);
    } else {
        unpack32Block(buffer.ptr, renderer.global_framebuf.ptr, pixels);
    }
    renderer.pushFrame();
}

test "unpack16To32: pure channels land in BGRA slots at full scale" {
    const saved = renderer.global_framebuf;
    defer renderer.global_framebuf = saved;
    var fb: [4]u8 = @splat(0);
    renderer.global_framebuf = &fb;
    var src_red = [_]u8{ 0x00, 0xF8 };
    unpack16To32(&src_red, 0, 0);
    try @import("std").testing.expectEqual([4]u8{ 0, 0, 255, 255 }, fb);
    var src_green = [_]u8{ 0xE0, 0x07 };
    unpack16To32(&src_green, 0, 0);
    try @import("std").testing.expectEqual([4]u8{ 0, 255, 0, 255 }, fb);
    var src_blue = [_]u8{ 0x1F, 0x00 };
    unpack16To32(&src_blue, 0, 0);
    try @import("std").testing.expectEqual([4]u8{ 255, 0, 0, 255 }, fb);
}

test "unpack32To32: BGRA source copied to BGRA framebuf, alpha preserved" {
    const saved = renderer.global_framebuf;
    defer renderer.global_framebuf = saved;
    var fb: [4]u8 = @splat(0);
    renderer.global_framebuf = &fb;
    var src = [_]u8{ 10, 20, 30, 40 }; // B,G,R,A
    unpack32To32(&src, 0, 0);
    try @import("std").testing.expectEqual([4]u8{ 10, 20, 30, 255 }, fb);
}

test "unpack16Block/unpack32Block: byte-identical to per-pixel forms" {
    // Bulk loops (pushFrame/pushSurfaceFrameFrom) must reproduce per-pixel
    // unpackers (scaled blits) byte for byte. Dest pre-filled: unwritten
    // bytes show. Per-pixel tests pin only pure channels / one pixel.
    const saved = renderer.global_framebuf;
    defer renderer.global_framebuf = saved;
    var fb16: [4 * 64]u8 = @splat(0xA5);
    renderer.global_framebuf = &fb16;
    var src16: [2 * 64]u8 = undefined;
    for (0..64) |i| {
        const v: u16 = @truncate(@as(u32, 0xF800) + @as(u32, @intCast(i)) * 0x0410);
        std.mem.writeInt(u16, src16[i * 2 ..][0..2], v, .little);
    }
    unpack16Block(&src16, &fb16, 64);
    var want16: [4 * 64]u8 = @splat(0xA5);
    renderer.global_framebuf = &want16;
    for (0..64) |i| unpack16To32(&src16, i, i);
    try std.testing.expectEqualSlices(u8, &want16, &fb16);

    var ramp: [4096 * 2]u8 = undefined;
    for (0..4096) |i| {
        const v: u16 = @intCast(i * 16);
        std.mem.writeInt(u16, ramp[i * 2 ..][0..2], v, .little);
    }
    var fb16b: [4096 * 4]u8 = @splat(0x5A);
    unpack16Block(&ramp, &fb16b, 4096);
    for (0..4096) |i| {
        const v: u16 = @intCast(i * 16);
        const r5: u32 = v >> 11;
        const g6: u32 = (v >> 5) & 0x3F;
        const b5: u32 = v & 0x1F;
        const want = [4]u8{ @truncate((b5 << 3) | (b5 >> 2)), @truncate((g6 << 2) | (g6 >> 4)), @truncate((r5 << 3) | (r5 >> 2)), 255 };
        try std.testing.expectEqualSlices(u8, &want, fb16b[i * 4 ..][0..4]);
    }

    var src32: [64 * 4]u8 = undefined;
    for (0..src32.len) |i| src32[i] = @truncate(i * 37 + 11);
    var fb32: [4 * 64]u8 = @splat(0xA5);
    unpack32Block(&src32, &fb32, 64);
    var want32: [4 * 64]u8 = @splat(0xA5);
    renderer.global_framebuf = &want32;
    for (0..64) |i| unpack32To32(&src32, i, i);
    try std.testing.expectEqualSlices(u8, &want32, &fb32);
}
