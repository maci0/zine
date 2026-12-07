//! D3D7 transform and render state, shared by the device stubs and the
//! software rasterizer.
//!
//! Split out of d3d7.zig so the rasterizer does not have to import the
//! device module back, which would make the two mutually dependent.

/// Identity 4×4 matrix (row-major, matching D3D convention).
pub const identity_4x4: [16]f32 = .{
    1, 0, 0, 0,
    0, 1, 0, 0,
    0, 0, 1, 0,
    0, 0, 0, 1,
};

/// D3DTRANSFORMSTATETYPE indices used by Europa / D3D3/D3D7.
/// D3DTRANSFORMSTATE_WORLD = 1, VIEW = 2, PROJECTION = 3
/// D3D7 adds WORLD1-3 = 4-6, TEXTURE0-7 = 16-23
pub const max_transforms = 24;
pub var transform_matrices: [max_transforms][16]f32 = @as([max_transforms][16]f32, @splat(identity_4x4));

/// Render state table — D3DRENDERSTATETYPE values up to 255.
/// Defaults are set at comptime matching D3D7 documentation.
pub const max_render_states = 256;
pub var render_states: [max_render_states]u32 = blk: {
    var rs = @as([max_render_states]u32, @splat(0));
    rs[7] = 2; // D3DRS_CULLMODE = D3DCULL_CCW
    rs[14] = 1; // D3DRS_ZWRITEENABLE = TRUE
    rs[19] = 1; // D3DRS_DITHERENABLE = TRUE
    rs[24] = 1; // D3DRS_COLORVERTEX = TRUE
    rs[25] = 8; // D3DRS_ALPHAFUNC = D3DCMP_ALWAYS
    rs[27] = 2; // D3DRS_SRCBLEND = D3DBLEND_ONE
    rs[28] = 1; // D3DRS_DESTBLEND = D3DBLEND_ZERO
    rs[137] = 1; // D3DRS_LIGHTING = TRUE
    rs[174] = 0x0F; // D3DRS_COLORWRITEENABLE = all channels
    break :blk rs;
};

/// 4×4 matrix multiply using @Vector(4, f32) SIMD intrinsics.
/// result = a × b (row-major, matching D3D convention).
pub fn mat4x4Multiply(a: [16]f32, b: [16]f32) [16]f32 {
    // Extract columns of B for broadcast multiply
    const b_cols: [4]@Vector(4, f32) = .{
        .{ b[0], b[4], b[8], b[12] },
        .{ b[1], b[5], b[9], b[13] },
        .{ b[2], b[6], b[10], b[14] },
        .{ b[3], b[7], b[11], b[15] },
    };
    var r: [16]f32 = undefined;
    inline for (0..4) |row| {
        const a_row: @Vector(4, f32) = a[row * 4 ..][0..4].*;
        // Dot product of a_row with each column of B
        inline for (0..4) |col| {
            r[row * 4 + col] = @reduce(.Add, a_row * b_cols[col]);
        }
    }
    return r;
}

// -----------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------

const std = @import("std");
const testing = std.testing;

/// Bit-equality: sign of zero matters, any NaN equals any NaN.
fn expectBitsEqual(expected: f32, actual: f32) !void {
    if (std.math.isNan(expected) and std.math.isNan(actual)) return;
    const e: u32 = @bitCast(expected);
    const a: u32 = @bitCast(actual);
    if (e != a) {
        std.debug.print("expected bits 0x{x:0>8} ({d}), got 0x{x:0>8} ({d})\n", .{ e, expected, a, actual });
        return error.TestUnexpectedResult;
    }
}

/// Scalar reference: products summed left-to-right, no FMA, no reassociation.
/// Zig evaluates this expression in order on every target shipped here
/// (a probe confirmed sequential-form == @reduce bit-for-bit on native,
/// x86_64 generic, x86-no-SIMD pentium and wasm32 across optimize modes),
/// so an exact comparison is the right contract: a future backend that
/// reassociates or contracts to FMA must fail loudly instead of quietly
/// shifting transform bits across the D3D7 output.
fn dotScalar(a: [4]f32, b: [4]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
}

fn mat4x4MultiplyScalar(a: [16]f32, b: [16]f32) [16]f32 {
    var r: [16]f32 = undefined;
    for (0..4) |row| {
        for (0..4) |col| {
            r[row * 4 + col] = dotScalar(a[row * 4 ..][0..4].*, .{ b[col], b[4 + col], b[8 + col], b[12 + col] });
        }
    }
    return r;
}

/// Finite f32 with an exponent in a band that keeps products finite while
/// letting random draws hit reassociation-sensitive sums.
fn randomF32(rnd: std.Random) f32 {
    return @bitCast((rnd.uintLessThan(u32, 2) << 31) |
        ((0x20 + rnd.uintLessThan(u32, 0xA0)) << 23) |
        rnd.uintLessThan(u32, 1 << 23));
}

test "mat4x4Multiply: bit-identical to scalar reference on random and edge inputs" {
    var prng = std.Random.DefaultPrng.init(0xD3D7);
    const rnd = prng.random();
    for (0..2000) |_| {
        var a: [16]f32 = undefined;
        var b: [16]f32 = undefined;
        for (&a) |*x| x.* = randomF32(rnd);
        for (&b) |*x| x.* = randomF32(rnd);
        const got = mat4x4Multiply(a, b);
        const want = mat4x4MultiplyScalar(a, b);
        for (got, want) |g, w| try expectBitsEqual(w, g);
    }

    // Edge lanes: signed zeros, infinities, NaN, subnormal, maxima.
    const edge: [16]f32 = .{
        0,                      -0.0,                    1,                 -1,
        std.math.inf(f32),      -std.math.inf(f32),      std.math.nan(f32), @bitCast(@as(u32, 1)),
        std.math.floatMax(f32), -std.math.floatMax(f32), 1e20,              1e-20,
        0,                      1,                       -1,                0,
    };
    {
        const got = mat4x4Multiply(edge, edge);
        const want = mat4x4MultiplyScalar(edge, edge);
        for (got, want) |g, w| try expectBitsEqual(w, g);
    }
    // Identity and zero invariants (finite matrix: with Inf/NaN lanes,
    // 0 * Inf = NaN makes I * edge differ from edge on purpose).
    const finite: [16]f32 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    try testing.expectEqual(finite, mat4x4Multiply(identity_4x4, finite));
    try testing.expectEqual(finite, mat4x4Multiply(finite, identity_4x4));
    try testing.expectEqual(@as([16]f32, @splat(0)), mat4x4Multiply(@as([16]f32, @splat(0)), finite));
}

test "mat4x4Multiply: reassociation-sensitive dot keeps scalar order" {
    // Products are 1e20, 1, -1e20, 1. Left-to-right gives 1; a pairwise
    // reduction ((p0+p1)+(p2+p3)) gives 0. Pinning the scalar result pins
    // @reduce's order on the target this test binary runs on.
    const a: [16]f32 = .{ 1e20, 1, 1e20, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const b: [16]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, -1, 0, 0, 0, 1, 0, 0, 0 };
    const got = mat4x4Multiply(a, b);
    try expectBitsEqual(@as(f32, 1), got[0]);
}
