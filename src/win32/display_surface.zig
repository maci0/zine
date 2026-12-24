//! Primary display surface shared by the DirectDraw and Direct3D 7 DLLs.
//!
//! Both DDRAW and D3D7 present through the same guest-visible primary
//! surface: one pixel buffer plus the current display mode. It lives here
//! rather than in either DLL so the two stub modules do not import each
//! other.

const std = @import("std");

/// Primary surface pixel buffer. Owned by whichever DLL allocated it.
pub var buffer: []u8 = &[_]u8{};

/// Current display mode width.
pub var width: u32 = 640;
/// Current display mode height.
pub var height: u32 = 480;
/// Current display mode bits per pixel.
pub var bpp: u32 = 32;

/// One RGB565 pixel expanded to its BGRA word (little-endian B,G,R,A).
pub inline fn unpack16Pixel(rgb565: u16) u32 {
    // global_framebuf is BGRA: byte0=B(5), byte2=R(5). Expand 5/6-bit
    // channels by bit replication (v<<3 | v>>2) so max maps to 255.
    const r5: u32 = rgb565 >> 11;
    const g6: u32 = (rgb565 >> 5) & 0x3F;
    const b5: u32 = rgb565 & 0x1F;
    return ((b5 << 3) | (b5 >> 2)) | (((g6 << 2) | (g6 >> 4)) << 8) | (((r5 << 3) | (r5 >> 2)) << 16) | 0xFF000000;
}

/// Copies BGRA pixels, opaque: a word copy that forces the alpha byte in place
/// (one memory pass instead of memcpy plus a strided alpha overwrite pass).
pub fn unpack32Block(src: [*]const u8, dst: [*]u8, pixels: usize) void {
    const src_u32: [*]align(1) const u32 = @ptrCast(src);
    const dst_u32: [*]align(1) u32 = @ptrCast(dst);
    const alpha_mask: u32 = comptime std.mem.nativeToLittle(u32, 0xFF000000);
    for (0..pixels) |i| {
        dst_u32[i] = src_u32[i] | alpha_mask;
    }
}

test "unpack16Pixel: every RGB565 value lands in BGRA slots at full scale" {
    try std.testing.expectEqual([3]u32{ 0xFFFF0000, 0xFF00FF00, 0xFF0000FF }, .{ unpack16Pixel(0xF800), unpack16Pixel(0x07E0), unpack16Pixel(0x001F) });
    for (0..0x10000) |i| {
        const v: u16 = @intCast(i);
        const r5: u32 = v >> 11;
        const g6: u32 = (v >> 5) & 0x3F;
        const b5: u32 = v & 0x1F;
        const want = [4]u8{ @truncate((b5 << 3) | (b5 >> 2)), @truncate((g6 << 2) | (g6 >> 4)), @truncate((r5 << 3) | (r5 >> 2)), 255 };
        try std.testing.expectEqual(std.mem.readInt(u32, &want, .little), unpack16Pixel(v));
    }
}

test "unpack32Block: BGRA pixels are copied opaque" {
    var src: [64 * 4]u8 = undefined;
    for (&src, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    // Pre-filled, so that unwritten bytes show.
    var fb: [65 * 4]u8 = @splat(0xA5);
    unpack32Block(&src, &fb, 64);
    for (0..64) |i| try std.testing.expectEqual([4]u8{ src[i * 4], src[i * 4 + 1], src[i * 4 + 2], 255 }, fb[i * 4 ..][0..4].*);
    try std.testing.expectEqual([4]u8{ 0xA5, 0xA5, 0xA5, 0xA5 }, fb[256..260].*);
}
