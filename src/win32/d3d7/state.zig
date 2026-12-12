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
    rs[7] = 1; // D3DRS_ZENABLE = D3DZB_TRUE (depth test on)
    rs[14] = 1; // D3DRS_ZWRITEENABLE = TRUE
    rs[9] = 2; // D3DRS_SHADEMODE = D3DSHADE_GOURAUD
    rs[19] = 2; // D3DRS_SRCBLEND = D3DBLEND_ONE
    rs[20] = 1; // D3DRS_DESTBLEND = D3DBLEND_ZERO
    rs[22] = 3; // D3DRS_CULLMODE = D3DCULL_CCW (D3D default)
    // D3DRS_ALPHABLENDENABLE (27) left 0 (D3D default off): blending is
    // guest opt-in via SetRenderState, honored in rasterizeTriangle.
    rs[23] = 4; // D3DRS_ZFUNC = D3DCMP_LESSEQUAL (D3D default)
    rs[25] = 8; // D3DRS_ALPHAFUNC = D3DCMP_ALWAYS
    rs[26] = 1; // D3DRS_DITHERENABLE = TRUE
    rs[137] = 1; // D3DRS_LIGHTING = TRUE
    rs[141] = 1; // D3DRS_COLORVERTEX = TRUE
    rs[171] = 0x0F; // D3DRS_COLORWRITEENABLE = all channels
    break :blk rs;
};

/// Sequential f32 dot: the scalar form every shipped target must match.
/// On x86 (pentium, no SSE) `@Vector`/`@reduce` scalarizes through x87,
/// where register-resident 80-bit intermediates make the result depend on
/// the caller's register allocation (measured: 68/40000 lanes differed from
/// this form in one ReleaseSafe inlining shape, identical in another). The
/// shipped x86 build therefore uses this form directly; x86_64/wasm keep
/// the vector form, whose sequential `@reduce` lowering matches it
/// bit-for-bit there (0/40000 in probes). Residual x87 excess-precision
/// variance (≤1 ulp, e.g. 467/40000 lanes in a Debug shape) is inherent to
/// f32 on the pentium target in this toolchain and applies to the scalar
/// reference itself; ReleaseSafe (the shipped mode) probes clean.
fn dotSequential(a: [4]f32, b: [4]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
}

/// 4×4 matrix multiply. Result = a × b (row-major, matching D3D convention).
pub fn mat4x4Multiply(a: [16]f32, b: [16]f32) [16]f32 {
    if (comptime @import("builtin").target.cpu.arch == .x86) {
        var r: [16]f32 = undefined;
        for (0..4) |row| {
            for (0..4) |col| {
                r[row * 4 + col] = dotSequential(a[row * 4 ..][0..4].*, .{ b[col], b[4 + col], b[8 + col], b[12 + col] });
            }
        }
        return r;
    }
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

// Tests

const std = @import("std");
const testing = std.testing;
const test_helpers = @import("test_helpers.zig");
const expectBitsEqual = test_helpers.expectBitsEqual;
const randomF32 = test_helpers.randomF32;

/// Scalar reference: products summed left-to-right, no FMA, no reassociation.
/// Zig evaluates this expression in order on x86_64 generic and wasm32
/// (probes: sequential-form == @reduce bit-for-bit, 0 mismatches in 40000
/// lanes, across optimize modes and a +avx2,+fma target; IR shows separate
/// fmul/fadd, never fmuladd). On x86/pentium the vector form diverges (see
/// dotSequential), so mat4x4Multiply uses this form there directly.
/// Note the gate's test binary runs on the host target only, so the x86
/// path is verified by probe, not by `zig build test`.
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

test "mat4x4Multiply: all-negative-zero products keep scalar sign" {
    // Every product in a lane is -0: (-0)*1 = -0, and (-0)+(-0) = -0, so
    // the sequential sum is -0. A reduction that seeds +0 and adds (or a
    // pairwise form) can flip it to +0. The edge matrix above has no such
    // lane, so pin it directly; bits distinguish +0 from -0. Repeat the
    // row pattern in every output row (and its transpose over columns,
    // with the -0 row of `a` becoming a -0 column of `b`): a +0-seeded
    // reduction in one row/column slot flips only that slot, so pinning
    // lanes (0,0)/(0,1) alone would miss it.
    const a: [16]f32 = .{
        -0.0, -0.0, -0.0, -0.0,
        0,    0,    0,    0,
        -1,   -1,   -1,   -1,
        -0.0, 5,    -0.0, -0.0,
    };
    const b: [16]f32 = .{
        1, -1, 1, 0,
        1, -1, 1, 0,
        1, -1, 1, 0,
        1, -1, 1, 0,
    };
    const got = mat4x4Multiply(a, b);
    const want = mat4x4MultiplyScalar(a, b);
    for (got, want) |g, w| try expectBitsEqual(w, g);
    // Lane (0,0): all products -0 -> -0. Lane (0,1): all products +0 -> +0.
    try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(got[0])));
    try testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(got[1])));
    // Every row: an all-(-0) `a` row against all-1 `b` columns gives -0
    // in all four lanes of that row (only row 0 above pins this).
    {
        var a_repeated: [16]f32 = undefined;
        @memcpy(a_repeated[0..4], &a[0..4].*);
        @memcpy(a_repeated[4..8], &a[0..4].*);
        @memcpy(a_repeated[8..12], &a[0..4].*);
        @memcpy(a_repeated[12..16], &a[0..4].*);
        const ones: [16]f32 = @splat(1);
        const got_repeated = mat4x4Multiply(a_repeated, ones);
        const want_repeated = mat4x4MultiplyScalar(a_repeated, ones);
        for (got_repeated, want_repeated) |g, w| try expectBitsEqual(w, g);
        for (got_repeated) |g| try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(g)));
    }
    // Every column: an all-(-0) `b` column (others all 1) against an
    // all-1 `a` gives -0 in that lane of every row.
    {
        const ones: [16]f32 = @splat(1);
        inline for (0..4) |col| {
            var b_col: [16]f32 = @splat(1);
            b_col[col] = -0.0;
            b_col[4 + col] = -0.0;
            b_col[8 + col] = -0.0;
            b_col[12 + col] = -0.0;
            const got_col = mat4x4Multiply(ones, b_col);
            const want_col = mat4x4MultiplyScalar(ones, b_col);
            for (got_col, want_col) |g, w| try expectBitsEqual(w, g);
            for (0..4) |row| {
                try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(got_col[row * 4 + col])));
            }
        }
    }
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

test "mat4x4Multiply: every lane rejects pairwise reassociation and fused terms" {
    // Deterministic discriminators in every output lane. The random test
    // above catches a wholesale fault statistically, and the reassociation
    // test pins lane (0,0) only; here every lane carries a pattern whose
    // scalar result differs from a pairwise reduction and from a fused
    // multiply-add at each term position, so a fault confined to one lane
    // or one term fails here by construction, not by sampling luck.
    // Pairwise: products 1e20, 1, -1e20, 1 give 1 scalar, 0 pairwise.
    const pair_a: [16]f32 = .{
        1e20, 1, 1e20, 1,
        1e20, 1, 1e20, 1,
        1e20, 1, 1e20, 1,
        1e20, 1, 1e20, 1,
    };
    const pair_b: [16]f32 = .{
        1,  1,  1,  1,
        1,  1,  1,  1,
        -1, -1, -1, -1,
        1,  1,  1,  1,
    };
    // FMA at term k: p0 rounds the low bits of (1+2^-12)^2 away, so the
    // unfused sum with -(1+2^-11) is exactly +0 where products round to
    // f32; fusing term k keeps the 2^-24 residue (0x3380_0000). On x86
    // (pentium, x87) products stay unrounded in registers, so the
    // unfused sum itself is 0x3380_0000 there and the absolute-zero
    // assert below is skipped (got == want still pins the order). One
    // matrix per k = 1, 2, 3.
    const e: f32 = 0x1p-12;
    const op: f32 = 1 + e;
    const neg: f32 = -(1 + 2 * e);
    const fma_cases = [_]struct { a_row: [4]f32, b_col: [4]f32 }{
        .{ .a_row = .{ neg, op, 0, 0 }, .b_col = .{ 1, op, 0, 0 } },
        .{ .a_row = .{ neg, 0, op, 0 }, .b_col = .{ 1, 0, op, 0 } },
        .{ .a_row = .{ 0, 0, neg, op }, .b_col = .{ 0, 0, 1, op } },
    };

    {
        const got = mat4x4Multiply(pair_a, pair_b);
        const want = mat4x4MultiplyScalar(pair_a, pair_b);
        for (got, want) |g, w| try expectBitsEqual(w, g);
        for (got) |g| try expectBitsEqual(@as(f32, 1), g);
    }
    for (fma_cases) |c| {
        const a: [16]f32 = .{
            c.a_row[0], c.a_row[1], c.a_row[2], c.a_row[3],
            c.a_row[0], c.a_row[1], c.a_row[2], c.a_row[3],
            c.a_row[0], c.a_row[1], c.a_row[2], c.a_row[3],
            c.a_row[0], c.a_row[1], c.a_row[2], c.a_row[3],
        };
        const b: [16]f32 = .{
            c.b_col[0], c.b_col[0], c.b_col[0], c.b_col[0],
            c.b_col[1], c.b_col[1], c.b_col[1], c.b_col[1],
            c.b_col[2], c.b_col[2], c.b_col[2], c.b_col[2],
            c.b_col[3], c.b_col[3], c.b_col[3], c.b_col[3],
        };
        const got = mat4x4Multiply(a, b);
        const want = mat4x4MultiplyScalar(a, b);
        for (got, want) |g, w| try expectBitsEqual(w, g);
        if (comptime @import("builtin").target.cpu.arch != .x86) {
            for (got) |g| try expectBitsEqual(@as(f32, 0), g);
        }
    }
}

test "render_states defaults use D3DRENDERSTATETYPE indices" {
    // ZENABLE=7, ZWRITEENABLE=14, SRCBLEND=19, DESTBLEND=20, CULLMODE=22,
    // ZFUNC=23, ALPHAFUNC=25, DITHERENABLE=26, ALPHABLENDENABLE=27,
    // LIGHTING=137, COLORVERTEX=141, COLORWRITEENABLE=171.
    // Old table put CCW at 7 (ZENABLE slot) which the rasterizer read as cull,
    // and DITHER/COLORVERTEX at the SRCBLEND slots.
    try testing.expectEqual(@as(u32, 1), render_states[7]);
    try testing.expectEqual(@as(u32, 3), render_states[22]);
    try testing.expectEqual(@as(u32, 4), render_states[23]);
    try testing.expectEqual(@as(u32, 2), render_states[19]);
    try testing.expectEqual(@as(u32, 1), render_states[20]);
    try testing.expectEqual(@as(u32, 0), render_states[27]);
    try testing.expectEqual(@as(u32, 1), render_states[26]);
    try testing.expectEqual(@as(u32, 1), render_states[141]);
    try testing.expectEqual(@as(u32, 0x0F), render_states[171]);
}
test "mat4x4Multiply: bit-identical in tiny and huge exponent bands" {
    // The mid-band draws above keep every product finite and normal, so
    // underflow (products flushing to subnormal/zero) and overflow
    // (products to infinity) never occur there. A fused multiply-add or
    // a reassociated sum shows up first in these bands; pin every lane.
    const Band = struct { base: u32, span: u32, seed: u64 };
    for ([_]Band{
        .{ .base = 20, .span = 40, .seed = 0x71A1 },
        .{ .base = 180, .span = 70, .seed = 0x71A2 },
    }) |band| {
        var prng = std.Random.DefaultPrng.init(band.seed);
        const rnd = prng.random();
        for (0..2000) |_| {
            var a: [16]f32 = undefined;
            var b: [16]f32 = undefined;
            for (&a) |*x| x.* = test_helpers.randomF32Band(rnd, band.base, band.span);
            for (&b) |*x| x.* = test_helpers.randomF32Band(rnd, band.base, band.span);
            const got = mat4x4Multiply(a, b);
            const want = mat4x4MultiplyScalar(a, b);
            for (got, want) |g, w| try expectBitsEqual(w, g);
        }
    }
}
test "dotSequential: bit-identical to scalar reference on random, edge and band inputs (expanded)" {
    // dotSequential is the shipped x86/pentium dot: mat4x4Multiply
    // there calls it directly, so its bit-exactness on that target is
    // this function's, not @reduce's. The host test binary never takes
    // the x86 branch, so on host builds dotSequential was reachable by
    // no test at all. Pin it against the same sequential scalar
    // reference the vector form is pinned against.
    var prng = std.Random.DefaultPrng.init(0xD07);
    const rnd = prng.random();
    for (0..2000) |_| {
        var a: [4]f32 = undefined;
        var b: [4]f32 = undefined;
        for (&a) |*x| x.* = randomF32(rnd);
        for (&b) |*x| x.* = randomF32(rnd);
        try expectBitsEqual(dotScalar(a, b), dotSequential(a, b));
    }
    const Band = struct { base: u32, span: u32, seed: u64 };
    for ([_]Band{
        .{ .base = 20, .span = 40, .seed = 0xD071 },
        .{ .base = 180, .span = 70, .seed = 0xD072 },
    }) |band| {
        var band_prng = std.Random.DefaultPrng.init(band.seed);
        const band_rnd = band_prng.random();
        for (0..2000) |_| {
            var a: [4]f32 = undefined;
            var b: [4]f32 = undefined;
            for (&a) |*x| x.* = test_helpers.randomF32Band(band_rnd, band.base, band.span);
            for (&b) |*x| x.* = test_helpers.randomF32Band(band_rnd, band.base, band.span);
            try expectBitsEqual(dotScalar(a, b), dotSequential(a, b));
        }
    }
    const edge_a: [4]f32 = .{ 0, -0.0, 1, -1 };
    const edge_b: [4]f32 = .{ std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), @bitCast(@as(u32, 1)) };
    try expectBitsEqual(dotScalar(edge_a, edge_b), dotSequential(edge_a, edge_b));
    {
        const a: [4]f32 = .{ -0.0, -0.0, -0.0, -0.0 };
        const b: [4]f32 = .{ 1, 1, 1, 1 };
        try expectBitsEqual(dotScalar(a, b), dotSequential(a, b));
        try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(dotSequential(a, b))));
    }
    {
        const a: [4]f32 = .{ 1e20, 1, 1e20, 1 };
        const b: [4]f32 = .{ 1, 1, -1, 1 };
        try expectBitsEqual(@as(f32, 1), dotSequential(a, b));
    }
    const e: f32 = 0x1p-12;
    const op: f32 = 1 + e;
    const neg: f32 = -(1 + 2 * e);
    for ([_][2][4]f32{
        .{ .{ neg, op, 0, 0 }, .{ 1, op, 0, 0 } },
        .{ .{ neg, 0, op, 0 }, .{ 1, 0, op, 0 } },
        .{ .{ 0, 0, neg, op }, .{ 0, 0, 1, op } },
    }) |pair| {
        try expectBitsEqual(dotScalar(pair[0], pair[1]), dotSequential(pair[0], pair[1]));
        // Absolute +0 holds only where products round to f32; on x86
        // the x87 register form keeps the 2^-24 residue (see above).
        if (comptime @import("builtin").target.cpu.arch != .x86) {
            try expectBitsEqual(@as(f32, 0), dotSequential(pair[0], pair[1]));
        }
    }
}
