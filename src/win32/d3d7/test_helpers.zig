//! Shared bit-exact f32 test helpers for the D3D7 matrix tests.

const std = @import("std");

/// Bit-equality: sign of zero matters, any NaN equals any NaN.
pub fn expectBitsEqual(expected: f32, actual: f32) !void {
    if (std.math.isNan(expected) and std.math.isNan(actual)) return;
    const e: u32 = @bitCast(expected);
    const a: u32 = @bitCast(actual);
    if (e != a) {
        std.debug.print("expected bits 0x{x:0>8} ({d}), got 0x{x:0>8} ({d})\n", .{ e, expected, a, actual });
        return error.TestUnexpectedResult;
    }
}

/// Finite f32 with an exponent in a band that keeps products finite while
/// letting random draws hit reassociation-sensitive sums.
pub fn randomF32(rnd: std.Random) f32 {
    return @bitCast((rnd.uintLessThan(u32, 2) << 31) |
        ((0x20 + rnd.uintLessThan(u32, 0xA0)) << 23) |
        rnd.uintLessThan(u32, 1 << 23));
}
