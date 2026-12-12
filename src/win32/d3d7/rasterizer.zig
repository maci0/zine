//! Software triangle rasterizer for D3D3/D3D7 DrawPrimitive calls.
//!
//! Transforms vertices through the World×View×Projection matrix chain,
//! applies perspective divide and viewport mapping, then rasterizes
//! flat-shaded triangles with z-buffer depth testing.
//!
//! Hot paths use `inline` and (except on x86, see transformVec4) `@Vector`
//! SIMD. Vertex parsing is comptime-parameterised on `is_tl` to eliminate
//! branches in the inner loop.

const std = @import("std");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const w32cc = @import("../../calling_convention.zig");
const display_surface = @import("../display_surface.zig");

// ===== Types =====

/// Screen-space vertex after transform + viewport mapping.
const ScreenVertex = struct {
    x: f32,
    y: f32,
    z: f32, // depth (0..1) for z-buffer (perspective-correct: see inv_w)
    color: u32, // ARGB packed color
    inv_w: f32 = 1.0, // 1/clip-w; screen-linear interpolation is wrong under perspective
};

/// Guest vertex layouts the rasterizer reads (D3D7 fixed-function).
/// D3DLVERTEX (untransformed): x,y,z (0..12), normal (12..24),
/// specular (24..28), diffuse (28..32), tu,tv (32..40) — 40 bytes.
/// D3DTLVERTEX (pre-transformed): x,y,z,rhw (0..16), color (16..20),
/// specular (20..24), tu,tv (24..32) — 32 bytes.
/// The diffuse/color offset differs between the two, so the stride must
/// come from the vertex type, not a single constant: the old fixed 32
/// read every vertex after the first out of the wrong record.
const vertex_stride_l = 40;
const vertex_stride_tl = 32;
const diffuse_offset_l = 28;
const color_offset_tl = 16;

comptime {
    // Pin the layout sizes/offsets above against the specification so a
    // future edit cannot silently reintroduce a mismatched stride.
    std.debug.assert(vertex_stride_l == 40);
    std.debug.assert(vertex_stride_tl == 32);
    std.debug.assert(diffuse_offset_l == 28);
    std.debug.assert(color_offset_tl == 16);
}

/// 4-component vector for homogeneous coordinates.
const Vec4 = @Vector(4, f32);

// ===== Z-Buffer =====

var z_buffer: []f32 = &[_]f32{};
var z_buffer_w: u32 = 0;
var z_buffer_h: u32 = 0;

fn ensureZBuffer(w: u32, h: u32) void {
    // A zero-size request (minimized / not yet sized) keeps the old pair:
    // freeing to an empty buffer would make every depth test read "pass"
    // against nothing and then index past a stale len on the next frame.
    if (w == 0 or h == 0) return;
    if (z_buffer_w == w and z_buffer_h == h and z_buffer.len > 0) return;
    if (@import("../kernel32/state.zig").global_env) |genv| {
        const need = @as(usize, w) * @as(usize, h);
        const fresh = genv.allocator.alloc(f32, need) catch return; // keep old on failure
        @memset(fresh, 1.0); // far plane
        if (z_buffer.len > 0) genv.allocator.free(z_buffer);
        z_buffer = fresh;
        z_buffer_w = w;
        z_buffer_h = h;
    }
}

pub fn clearZBuffer(depth: f32) void {
    if (z_buffer.len > 0) {
        // dvZ comes from the guest / Clear call. A non-finite clear value
        // would poison every stored depth (all compares false: blank
        // frame). Clamp to the documented [0,1] range; non-finite -> far.
        const clamped: f32 = if (!std.math.isFinite(depth)) 1.0 else @min(@max(depth, 0.0), 1.0);
        @memset(z_buffer, clamped);
    }
}

/// Allocate (or keep) the depth target for the current surface size and
/// clear it, so a Clear that arrives before any draw is not lost: the old
/// code cleared an empty buffer and ensureZBuffer then filled 1.0, so a
/// guest clear to e.g. 0.5 was replaced by 1.0 and near geometry at the
/// cleared depth was culled.
pub fn ensureAndClearZBuffer(w: u32, h: u32, depth: f32) void {
    ensureZBuffer(w, h);
    clearZBuffer(depth);
}

/// Clear only rect [x0,x1)x[y0,y1) of the z-buffer (Clear with rects):
/// pixels outside keep their depth, unlike a full-surface clear.
pub fn clearZRect(x0: u32, y0: u32, x1: u32, y1: u32, depth: f32) void {
    if (z_buffer.len == 0 or z_buffer_w == 0) return;
    const clamped: f32 = if (!std.math.isFinite(depth)) 1.0 else @min(@max(depth, 0.0), 1.0);
    const cx1 = @min(x1, z_buffer_w);
    const cy1 = @min(y1, z_buffer_h);
    if (cx1 <= x0 or cy1 <= y0) return;
    var y: u32 = y0;
    while (y < cy1) : (y += 1) {
        const row = @as(usize, y) * @as(usize, z_buffer_w);
        for (x0..cx1) |x| {
            const idx = row + x;
            if (idx < z_buffer.len) z_buffer[idx] = clamped;
        }
    }
}

// ===== Transform Pipeline =====

const state = @import("state.zig");

/// Sequential f32 dot: the shipped x86/pentium form of transformVec4's
/// lanes (see transformVec4). Named, like dotSequential in state.zig, so a
/// test can pin it on host builds where the `comptime arch == .x86` branch
/// in transformVec4 is dead and the expression would otherwise be tested
/// by no build at all.
fn transformDotSequential(v: [4]f32, m_col: [4]f32) f32 {
    return v[0] * m_col[0] + v[1] * m_col[1] + v[2] * m_col[2] + v[3] * m_col[3];
}

/// Transform a position through a 4×4 matrix, returning homogeneous coords.
/// On x86 (pentium, no SSE) `@reduce` scalarizes through x87 and its result
/// varies with the caller's register allocation; use the sequential scalar
/// form there (see dotSequential in state.zig). Elsewhere the vector form's
/// sequential `@reduce` lowering matches the scalar reference bit-for-bit.
inline fn transformVec4(m: [16]f32, v: Vec4) Vec4 {
    if (comptime @import("builtin").target.cpu.arch == .x86) {
        const va: [4]f32 = v;
        var r: [4]f32 = undefined;
        for (0..4) |col| {
            r[col] = transformDotSequential(va, .{ m[col], m[4 + col], m[8 + col], m[12 + col] });
        }
        return r;
    }
    // Column vectors — each @reduce(.Add, v * col) is a SIMD dot product
    const c0: Vec4 = .{ m[0], m[4], m[8], m[12] };
    const c1: Vec4 = .{ m[1], m[5], m[9], m[13] };
    const c2: Vec4 = .{ m[2], m[6], m[10], m[14] };
    const c3: Vec4 = .{ m[3], m[7], m[11], m[15] };
    return .{
        @reduce(.Add, v * c0),
        @reduce(.Add, v * c1),
        @reduce(.Add, v * c2),
        @reduce(.Add, v * c3),
    };
}

/// Build combined World×View×Projection matrix using SIMD multiply.
inline fn getWVPMatrix() [16]f32 {
    const world = state.transform_matrices[1]; // D3DTRANSFORMSTATE_WORLD
    const view = state.transform_matrices[2]; // D3DTRANSFORMSTATE_VIEW
    const proj = state.transform_matrices[3]; // D3DTRANSFORMSTATE_PROJECTION
    const wv = state.mat4x4Multiply(world, view);
    return state.mat4x4Multiply(wv, proj);
}

/// Transform a 3D vertex to screen space.
inline fn transformToScreen(pos: Vec4, wvp: [16]f32, vp_x: f32, vp_y: f32, vp_w: f32, vp_h: f32) ScreenVertex {
    const clip = transformVec4(wvp, pos);
    const w = clip[3];
    // w==0 (vertex on the eye plane) must map off-screen like the
    // behind-eye case below; the old (0,0,z=0) sentinel drew a stray
    // triangle at the origin and, z=0 passing every depth compare,
    // stuck in the z-buffer.
    if (w == 0) return .{ .x = -1.0e9, .y = -1.0e9, .z = 2.0, .color = 0, .inv_w = 0 };
    const inv_w = 1.0 / w;

    // NDC: [-1,1] → viewport. One Y flip here (NDC y-up to framebuffer
    // row-down) is the only mirroring in this pipeline, and rasterizeTriangle
    // culls against this screen winding, so the two agree.
    const ndc_x = clip[0] * inv_w;
    const ndc_y = clip[1] * inv_w;
    const ndc_z = clip[2] * inv_w;

    // A vertex behind the eye (w < 0) must never be drawn: dividing flips it
    // to a plausible screen spot and it disappears only by luck of depth.
    // Map it far off-screen so bbox clamping drops the triangle. A triangle
    // straddling the near plane loses its behind-eye vertices too (no
    // near-plane clip in this rasterizer); D3D7 guests that cross the near
    // plane without clipping show a hole there instead of wrapped geometry.
    const behind = w < 0 or !std.math.isFinite(clip[0]) or !std.math.isFinite(clip[1]) or !std.math.isFinite(clip[2]);
    const sx = if (behind) -1.0e9 else vp_x + (1.0 + ndc_x) * 0.5 * vp_w;
    const sy = if (behind) -1.0e9 else vp_y + (1.0 - ndc_y) * 0.5 * vp_h;
    const sz = if (behind) 2.0 else (ndc_z + 1.0) * 0.5; // map to [0,1]

    return .{
        .x = sx,
        .y = sy,
        .z = sz,
        .color = 0,
        .inv_w = if (behind) 0 else inv_w,
    };
}

// ===== Triangle Rasterizer =====

/// Rounded screen coordinate as a pixel index, or null when the value is not
/// a finite number inside the i32 range. Vertex positions and transform
/// matrices come from guest memory, so NaN and Inf reach this point (an
/// infinite clip w, a guest-supplied NaN) and trap in @intFromFloat.
fn pixelIndex(v: f32, comptime round_up: bool) ?i32 {
    if (!std.math.isFinite(v)) return null;
    const r = if (round_up) @ceil(v) else @floor(v);
    if (r < -2147483648.0 or r >= 2147483648.0) return null;
    return @intFromFloat(r);
}

/// Rasterize a single flat-shaded triangle with z-buffer test.
/// Marked inline — this is called per-triangle in the draw loop.
inline fn rasterizeTriangle(v0: ScreenVertex, v1: ScreenVertex, v2: ScreenVertex, buf: []u8, w: u32, h: u32) void {
    // Bounding box (clamped to viewport)
    const min_x = @max(pixelIndex(@min(@min(v0.x, v1.x), v2.x), false) orelse return, 0);
    const max_x = @min(pixelIndex(@max(@max(v0.x, v1.x), v2.x), true) orelse return, @as(i32, @intCast(w)) - 1);
    const min_y = @max(pixelIndex(@min(@min(v0.y, v1.y), v2.y), false) orelse return, 0);
    const max_y = @min(pixelIndex(@max(@max(v0.y, v1.y), v2.y), true) orelse return, @as(i32, @intCast(h)) - 1);

    if (min_x > max_x or min_y > max_y) return;

    // Edge function setup (2× signed area)
    const area = (v1.x - v0.x) * (v2.y - v0.y) - (v2.x - v0.x) * (v1.y - v0.y);
    if (area == 0) return; // degenerate

    // Cull mode: D3DRS_CULLMODE (22); D3DCULL_NONE=1, D3DCULL_CW=2,
    // D3DCULL_CCW=3. Area here is the screen-space signed 2x area with y
    // down (viewport below): area > 0 is clockwise on screen.
    const cull_mode = state.render_states[22]; // D3DRS_CULLMODE
    if (cull_mode == 2 and area > 0) return; // cull CW winding
    if (cull_mode == 3 and area < 0) return; // cull CCW winding

    const inv_area = 1.0 / area;
    const positive_area = area > 0;

    // Shading mode: D3DRS_SHADEMODE (9): D3DSHADE_FLAT=1, GOURAUD=2
    // (the D3D default when unset). Flat uses v0's color; Gouraud
    // interpolates vertex colors per pixel with the same
    // perspective-correct weights as depth (TL vertices have inv_w=1,
    // so their weights reduce to screen-linear, as on hardware).
    const shade_gouraud = state.render_states[9] != 1;
    const r0: u32 = (v0.color >> 16) & 0xFF;
    const r1: u32 = (v1.color >> 16) & 0xFF;
    const r2: u32 = (v2.color >> 16) & 0xFF;
    const g0: u32 = (v0.color >> 8) & 0xFF;
    const g1: u32 = (v1.color >> 8) & 0xFF;
    const g2: u32 = (v2.color >> 8) & 0xFF;
    const b0: u32 = v0.color & 0xFF;
    const b1: u32 = v1.color & 0xFF;
    const b2: u32 = v2.color & 0xFF;
    const a0: u32 = (v0.color >> 24) & 0xFF;
    const a1: u32 = (v1.color >> 24) & 0xFF;
    const a2: u32 = (v2.color >> 24) & 0xFF;
    // Use first vertex color for flat shading. The framebuffer is BGRA
    // (byte0=B, byte2=R — see display_surface.unpack16To32 and the
    // presenters, which swap R/B once for their RGBA targets), so red
    // must land in byte2: writing r to byte0 swapped every drawn
    // triangle's red and blue channels.
    const color = v0.color;
    const sa: u32 = (color >> 24) & 0xFF;
    const r: u8 = @intCast((color >> 16) & 0xFF);
    const g: u8 = @intCast((color >> 8) & 0xFF);
    const b: u8 = @intCast(color & 0xFF);

    // Alpha path inputs, read once per triangle like the depth state
    // below. D3DRS_ALPHATESTENABLE=15, ALPHAREF=24, ALPHAFUNC=25;
    // D3DRS_ALPHABLENDENABLE=27, SRCBLEND=19, DESTBLEND=20. Blend
    // factors: ZERO=1 ONE=2 SRCALPHA=5 INVSRCALPHA=6.
    // D3DRS_COLORWRITEENABLE=171 (bits R=1,G=2,B=4,A=8): a disabled
    // channel keeps its old value (incl. opaque-alpha forcing below).
    const colorwrite: u32 = state.render_states[171];
    const alpha_test_enabled = state.render_states[15] != 0;
    const alpha_ref: u32 = state.render_states[24];
    const alpha_func = state.render_states[25];
    const alpha_blend_enabled = state.render_states[27] != 0;
    const src_blend = state.render_states[19];
    const dest_blend = state.render_states[20];

    // Per-triangle edge deltas and render states hoisted verbatim out of
    // the per-pixel loop: nothing in the loop writes them (the z-buffer
    // stores below touch only the depth values). Each product and
    // subtraction keeps its original operands and order, so every
    // barycentric value is bit-identical to the unhoisted form.
    const e01x = v1.x - v0.x;
    const e01y = v1.y - v0.y;
    const e12x = v2.x - v1.x;
    const e12y = v2.y - v1.y;
    const e20x = v0.x - v2.x;
    const e20y = v0.y - v2.y;
    const z_enabled = state.render_states[7] != 0; // D3DRS_ZENABLE
    const z_write = state.render_states[14] != 0; // D3DRS_ZWRITEENABLE
    const zfunc = state.render_states[23]; // D3DRS_ZFUNC
    const z_len = z_buffer.len;
    const w_usize: usize = @intCast(w);

    var py = min_y;
    while (py <= max_y) : (py += 1) {
        const fy: f32 = @floatFromInt(py);
        // Row-constant terms of each edge function, hoisted verbatim.
        const w0_row = e01x * (fy - v0.y);
        const w1_row = e12x * (fy - v1.y);
        const w2_row = e20x * (fy - v2.y);
        const row_base = @as(usize, @intCast(py)) * w_usize;

        var px = min_x;
        while (px <= max_x) : (px += 1) {
            const fx: f32 = @floatFromInt(px);

            // Barycentric coordinates via edge functions
            const w0 = w0_row - e01y * (fx - v0.x);
            const w1 = w1_row - e12y * (fx - v1.x);
            const w2 = w2_row - e20y * (fx - v2.x);

            // Inside test (handle both CW and CCW winding)
            const outside = if (positive_area)
                (w0 < 0 or w1 < 0 or w2 < 0)
            else
                (w0 > 0 or w1 > 0 or w2 > 0);
            if (outside) continue;

            // Interpolate depth perspective-correctly. NDC z and 1/w are
            // both linear in clip space, so (z/w) and (1/w) are each
            // screen-linear: interpolate both, then divide. Interpolating
            // z directly (the old form) bows depth for tilted triangles
            // and orders overlapping surfaces wrongly. Falls back to the
            // linear form when inv_w is degenerate (TL vertices, w==0).
            const bary0 = w1 * inv_area;
            const bary1 = w2 * inv_area;
            const bary2 = w0 * inv_area;
            const iw = bary0 * v0.inv_w + bary1 * v1.inv_w + bary2 * v2.inv_w;
            const z = if (iw != 0 and std.math.isFinite(iw)) (bary0 * (v0.z * v0.inv_w) + bary1 * (v1.z * v1.inv_w) + bary2 * (v2.z * v2.inv_w)) / iw else v0.z * bary0 + v1.z * bary1 + v2.z * bary2;

            // Per-pixel source colour: flat = v0, Gouraud = weighted
            // vertex colours (same weights as depth). bp/ap/rp/gp are
            // [0,255] after clamp; non-finite weights fall back to v0.
            var pr: u32 = r;
            var pg: u32 = g;
            var pb: u32 = b;
            var pa: u32 = sa;
            if (shade_gouraud) {
                const chan = struct {
                    fn f(q0: f32, q1: f32, q2: f32, x0: u32, x1: u32, x2: u32) u32 {
                        const v = q0 * @as(f32, @floatFromInt(x0)) + q1 * @as(f32, @floatFromInt(x1)) + q2 * @as(f32, @floatFromInt(x2));
                        if (!std.math.isFinite(v)) return x0;
                        const c = @min(@max(v + 0.5, 0.0), 255.0);
                        return @intFromFloat(c);
                    }
                }.f;
                if (iw != 0 and std.math.isFinite(iw)) {
                    const q0 = bary0 * v0.inv_w / iw;
                    const q1 = bary1 * v1.inv_w / iw;
                    const q2 = bary2 * v2.inv_w / iw;
                    pr = chan(q0, q1, q2, r0, r1, r2);
                    pg = chan(q0, q1, q2, g0, g1, g2);
                    pb = chan(q0, q1, q2, b0, b1, b2);
                    pa = chan(q0, q1, q2, a0, a1, a2);
                } else {
                    pr = chan(bary0, bary1, bary2, r0, r1, r2);
                    pg = chan(bary0, bary1, bary2, g0, g1, g2);
                    pb = chan(bary0, bary1, bary2, b0, b1, b2);
                    pa = chan(bary0, bary1, bary2, a0, a1, a2);
                }
            }

            // Alpha test (D3DRS_ALPHATESTENABLE): discard before any
            // depth/color write, D3DCMP_* func on (src alpha, ALPHAREF).
            if (alpha_test_enabled) {
                const a_pass = switch (alpha_func) {
                    1 => false,
                    2 => pa < alpha_ref,
                    3 => pa == alpha_ref,
                    4 => pa <= alpha_ref,
                    5 => pa > alpha_ref,
                    6 => pa != alpha_ref,
                    7 => pa >= alpha_ref,
                    8 => true,
                    else => true, // D3DCMP_ALWAYS default
                };
                if (!a_pass) continue;
            }

            // Z-buffer test honoring D3DRS_ZFUNC (23), then pixel write.
            // Default is D3DCMP_LESSEQUAL(4): equal-depth redraws (coplanar
            // decals, second pass at same depth) must pass; the old strict
            // `<` dropped them. D3DRS_ZENABLE(7)=0 disables the test and the
            // write; D3DRS_ZWRITEENABLE(14)=0 tests without writing.
            // A missing z-buffer (never allocated: allocation failed, or
            // ensureZBuffer skipped on a zero size) must not fail every
            // pixel when depth testing is on but nothing was ever
            // cleared: passing untested matches a cleared-to-far buffer
            // (LESSEQUAL vs 1.0) for in-range depth, while the old
            // `idx >= z_len -> false` blanked the whole frame.
            const idx = row_base + @as(usize, @intCast(px));
            const z_pass: bool = blk: {
                if (!z_enabled or idx >= z_len) break :blk true;
                const stored = z_buffer[idx];
                break :blk switch (zfunc) {
                    1 => false, // NEVER
                    2 => z < stored, // LESS
                    3 => z == stored, // EQUAL
                    4 => z <= stored, // LESSEQUAL (default)
                    5 => z > stored, // GREATER
                    6 => z != stored, // NOTEQUAL
                    7 => z >= stored, // GREATEREQUAL
                    8 => true, // ALWAYS
                    else => z <= stored, // unknown: D3D default
                };
            };
            if (z_pass) {
                if (idx < z_len and z_enabled and z_write) z_buffer[idx] = z;
                const di = idx * 4;
                if (di + 3 < buf.len) {
                    if (alpha_blend_enabled and pa != 255) {
                        // Generic SRC/DEST factors in the stored gamma
                        // bytes: the framebuffer is sRGB bytes end to
                        // end, never decoded, so no linear conversion
                        // here. out = (src*Fs + dst*Fd + 127)/255, one
                        // rounding of the sum. sa==255 and blend-off
                        // keep the old verbatim store bit-identical.
                        const blend = struct {
                            fn factor255(factor: u32, a: u32) u32 {
                                return switch (factor) {
                                    1 => 0, // ZERO
                                    2 => 255, // ONE
                                    5 => a, // SRCALPHA
                                    6 => 255 - a, // INVSRCALPHA
                                    else => 255, // unknown: ONE
                                };
                            }
                            fn f(src_factor: u32, dst_factor: u32, src_c: u32, dst_c: u32, a: u32) u8 {
                                const num = src_c * factor255(src_factor, a) + dst_c * factor255(dst_factor, a);
                                return @intCast(@min((num + 127) / 255, 255));
                            }
                        }.f;
                        if (colorwrite & 4 != 0) buf[di + 0] = blend(src_blend, dest_blend, pb, buf[di + 0], pa);
                        if (colorwrite & 2 != 0) buf[di + 1] = blend(src_blend, dest_blend, pg, buf[di + 1], pa);
                        if (colorwrite & 1 != 0) buf[di + 2] = blend(src_blend, dest_blend, pr, buf[di + 2], pa);
                        // Alpha stays opaque: every presenter forces
                        // 255 (display_surface unpackers) or treats
                        // <255 as premultiplied transparency (Canvas2D
                        // putImageData, FLTK RGBA), so a blended alpha
                        // of e.g. 191 would darken the presented pixel.
                        if (colorwrite & 8 != 0) buf[di + 3] = 255;
                    } else {
                        if (colorwrite & 4 != 0) buf[di + 0] = @intCast(pb);
                        if (colorwrite & 2 != 0) buf[di + 1] = @intCast(pg);
                        if (colorwrite & 1 != 0) buf[di + 2] = @intCast(pr);
                        if (colorwrite & 8 != 0) buf[di + 3] = 255;
                    }
                }
            }
        }
    }
}

// ===== Vertex Parsing =====

/// D3DPT_* primitive types
const D3DPT_TRIANGLELIST = 4;
const D3DPT_TRIANGLESTRIP = 5;
const D3DPT_TRIANGLEFAN = 6;

/// Parse a vertex from guest memory. `comptime is_tl` eliminates the transform
/// branch — LLVM gets separate code paths for transformed vs untransformed vertices.
inline fn parseVertex(ptr: usize, stride: usize, idx: usize, wvp: [16]f32, vp_x: f32, vp_y: f32, vp_w: f32, vp_h: f32, comptime is_tl: bool) ScreenVertex {
    const base = ptr + idx * stride;
    const x = @as(*const f32, @ptrFromInt(base)).*;
    const y = @as(*const f32, @ptrFromInt(base + 4)).*;
    const z = @as(*const f32, @ptrFromInt(base + 8)).*;

    if (is_tl) {
        // Pre-transformed: x,y are screen coords, z is depth, rhw at +12;
        // diffuse color at +16 (D3DTLVERTEX layout).
        const color = @as(*const u32, @ptrFromInt(base + color_offset_tl)).*;
        return .{ .x = x, .y = y, .z = z, .color = color };
    } else {
        // Transform through WVP
        var sv = transformToScreen(.{ x, y, z, 1.0 }, wvp, vp_x, vp_y, vp_w, vp_h);
        // Read diffuse color at the D3DLVERTEX offset (after the normal
        // and specular fields). The old offset 16 read the normal's z
        // component as the color.
        if (stride >= diffuse_offset_l + 4) {
            sv.color = @as(*const u32, @ptrFromInt(base + diffuse_offset_l)).*;
        } else {
            sv.color = 0xFFFFFFFF;
        }
        return sv;
    }
}

// ===== Draw Loop (comptime-parameterised) =====

/// Generic draw loop, monomorphised on `comptime is_tl` to avoid per-vertex branch.
fn drawTriangles(comptime is_tl: bool, primType: usize, lpVertices: usize, count: usize, indices_opt: ?[*]const u16, wvp: [16]f32, vp_x: f32, vp_y: f32, vp_w: f32, vp_h: f32, buf: []u8, vw: u32, vh: u32) void {
    // Stride from the vertex layout: D3DLVERTEX is 40 bytes, D3DTLVERTEX
    // is 32. One fixed stride read every vertex after the first from the
    // wrong record (garbage positions and colors).
    const stride: usize = if (is_tl) vertex_stride_tl else vertex_stride_l;

    // Helper to fetch vertex index
    const getIdx = struct {
        inline fn get(idx: usize, idxs: ?[*]const u16) usize {
            return if (idxs) |ib| ib[idx] else idx;
        }
    }.get;

    switch (primType) {
        D3DPT_TRIANGLELIST => {
            var i: usize = 0;
            while (i + 2 < count) : (i += 3) {
                const sv0 = parseVertex(lpVertices, stride, getIdx(i, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                const sv1 = parseVertex(lpVertices, stride, getIdx(i + 1, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                const sv2 = parseVertex(lpVertices, stride, getIdx(i + 2, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                rasterizeTriangle(sv0, sv1, sv2, buf, vw, vh);
            }
        },
        D3DPT_TRIANGLESTRIP => {
            // Each interior vertex belongs to two consecutive triangles.
            // The old form parsed all three vertices per triangle, so
            // every interior vertex was transformed twice. Carry the
            // previous triangle's last two vertices forward: vertex i+1
            // becomes the next triangle's sv0 and i+2 its sv1 (in strip
            // order, before the even/odd winding swap below). Parsing is
            // a pure read of guest memory, so reusing the parsed value is
            // byte-identical to re-parsing the same record.
            if (count >= 3) {
                var prev0 = parseVertex(lpVertices, stride, getIdx(0, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                var prev1 = parseVertex(lpVertices, stride, getIdx(1, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                var i: usize = 0;
                while (i + 2 < count) : (i += 1) {
                    const sv2 = parseVertex(lpVertices, stride, getIdx(i + 2, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                    if (i % 2 == 0)
                        rasterizeTriangle(prev0, prev1, sv2, buf, vw, vh)
                    else
                        rasterizeTriangle(prev0, sv2, prev1, buf, vw, vh);
                    prev0 = prev1;
                    prev1 = sv2;
                }
            }
        },
        D3DPT_TRIANGLEFAN => {
            const sv0 = parseVertex(lpVertices, stride, getIdx(0, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
            var i: usize = 1;
            while (i + 1 < count) : (i += 1) {
                const sv1 = parseVertex(lpVertices, stride, getIdx(i, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                const sv2 = parseVertex(lpVertices, stride, getIdx(i + 1, indices_opt), wvp, vp_x, vp_y, vp_w, vp_h, is_tl);
                rasterizeTriangle(sv0, sv1, sv2, buf, vw, vh);
            }
        },
        else => {},
    }
}

/// Guest viewport from D3DVIEWPORT2/D3DVIEWPORT, fed by SetViewport2 /
/// SetViewport (see setViewportRect). Defaults to the full surface; a zero
/// width/height (unset guest struct) falls back to the surface size so a
/// stale zero never collapses the view.
pub var guest_viewport: struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 } = .{};

pub fn setViewportRect(x: u32, y: u32, w: u32, h: u32) void {
    guest_viewport.x = @floatFromInt(x);
    guest_viewport.y = @floatFromInt(y);
    guest_viewport.w = @floatFromInt(w);
    guest_viewport.h = @floatFromInt(h);
}

/// Shared setup for both DrawPrimitive and DrawIndexedPrimitive.
fn setupDraw(vertexTypeOrFVF: usize, vw: u32, vh: u32) struct { is_tl: bool, wvp: [16]f32, vp_x: f32, vp_y: f32, vp_w: f32, vp_h: f32, buf: []u8 } {
    const is_tl = (vertexTypeOrFVF == 3) or (vertexTypeOrFVF & 0x004) != 0;
    const wvp = if (!is_tl) getWVPMatrix() else state.identity_4x4;
    const buf = if (display_surface.buffer.len >= @as(usize, vw) * @as(usize, vh) * 4)
        display_surface.buffer
    else
        renderer.global_framebuf;
    // Use the guest viewport when set; TL (screen-space) vertices are
    // already in pixels and must not be re-mapped by it.
    const use_vp = !is_tl and guest_viewport.w > 0 and guest_viewport.h > 0;
    return .{
        .is_tl = is_tl,
        .wvp = wvp,
        .vp_x = if (use_vp) guest_viewport.x else 0,
        .vp_y = if (use_vp) guest_viewport.y else 0,
        .vp_w = if (use_vp) guest_viewport.w else @floatFromInt(vw),
        .vp_h = if (use_vp) guest_viewport.h else @floatFromInt(vh),
        .buf = buf,
    };
}

// ===== Public Entry Points =====

/// DrawPrimitive: (this, primType, vertexType, lpVertices, dwVertexCount, dwFlags)
pub fn impl_DrawPrimitive(this: usize, primType: usize, vertexTypeOrFVF: usize, lpVertices: usize, dwVertexCount: usize, dwFlags: usize) callconv(w32cc.WINAPI) usize {
    _ = this;
    _ = dwFlags;
    if (lpVertices == 0 or dwVertexCount < 3) return 0;
    if (trace.enable_tracing) trace.print("D3D7: DrawPrimitive(type={d}, vtxType={d}, count={d})\n", .{ primType, vertexTypeOrFVF, dwVertexCount });

    const vw = renderer.frameWidth();
    const vh = renderer.frameHeight();
    if (vw == 0 or vh == 0) return 0;
    ensureZBuffer(vw, vh);

    const s = setupDraw(vertexTypeOrFVF, vw, vh);
    // Runtime branch here, but the hot loop inside is fully monomorphised
    if (s.is_tl)
        drawTriangles(true, primType, lpVertices, dwVertexCount, null, s.wvp, s.vp_x, s.vp_y, s.vp_w, s.vp_h, s.buf, vw, vh)
    else
        drawTriangles(false, primType, lpVertices, dwVertexCount, null, s.wvp, s.vp_x, s.vp_y, s.vp_w, s.vp_h, s.buf, vw, vh);
    return 0;
}

/// DrawIndexedPrimitive: (this, primType, vertexType, lpVertices, dwVertexCount, lpIndices, dwIndexCount, dwFlags)
pub fn impl_DrawIndexedPrimitive(this: usize, primType: usize, vertexTypeOrFVF: usize, lpVertices: usize, dwVertexCount: usize, lpIndices: usize, dwIndexCount: usize, dwFlags: usize) callconv(w32cc.WINAPI) usize {
    _ = this;
    _ = dwVertexCount;
    _ = dwFlags;
    if (lpVertices == 0 or lpIndices == 0 or dwIndexCount < 3) return 0;
    if (trace.enable_tracing) trace.print("D3D7: DrawIndexedPrimitive(type={d}, count={d})\n", .{ primType, dwIndexCount });

    const vw = renderer.frameWidth();
    const vh = renderer.frameHeight();
    if (vw == 0 or vh == 0) return 0;
    ensureZBuffer(vw, vh);

    const s = setupDraw(vertexTypeOrFVF, vw, vh);
    const indices = @as([*]const u16, @ptrFromInt(lpIndices));
    if (s.is_tl)
        drawTriangles(true, primType, lpVertices, dwIndexCount, indices, s.wvp, s.vp_x, s.vp_y, s.vp_w, s.vp_h, s.buf, vw, vh)
    else
        drawTriangles(false, primType, lpVertices, dwIndexCount, indices, s.wvp, s.vp_x, s.vp_y, s.vp_w, s.vp_h, s.buf, vw, vh);
    return 0;
}

// Tests

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");
const expectBitsEqual = test_helpers.expectBitsEqual;
const randomF32 = test_helpers.randomF32;

test "rasterizer: pixelIndex rejects non-finite and out-of-range coordinates" {
    // A guest NaN or Inf coordinate must not reach @intFromFloat.
    try testing.expect(pixelIndex(std.math.nan(f32), false) == null);
    try testing.expect(pixelIndex(std.math.inf(f32), true) == null);
    try testing.expect(pixelIndex(-std.math.inf(f32), false) == null);
    try testing.expect(pixelIndex(3.0e30, true) == null);

    try testing.expectEqual(@as(?i32, 4), pixelIndex(4.7, false));
    try testing.expectEqual(@as(?i32, 5), pixelIndex(4.2, true));
    try testing.expectEqual(@as(?i32, -5), pixelIndex(-4.2, false));
    try testing.expectEqual(@as(?i32, -4), pixelIndex(-4.7, true));
}

/// Scalar reference for transformVec4: column dots summed left-to-right.
fn transformVec4Scalar(m: [16]f32, v: [4]f32) [4]f32 {
    var r: [4]f32 = undefined;
    for (0..4) |col| {
        const p = [4]f32{ v[0] * m[col], v[1] * m[4 + col], v[2] * m[8 + col], v[3] * m[12 + col] };
        r[col] = p[0] + p[1] + p[2] + p[3];
    }
    return r;
}

test "transformVec4: bit-identical to scalar reference on random and edge inputs" {
    var prng = std.Random.DefaultPrng.init(0xCAFE);
    const rnd = prng.random();
    for (0..2000) |_| {
        var m: [16]f32 = undefined;
        var v_arr: [4]f32 = undefined;
        for (&m) |*x| x.* = randomF32(rnd);
        for (&v_arr) |*x| x.* = randomF32(rnd);
        const v: Vec4 = v_arr;
        const got = transformVec4(m, v);
        const want = transformVec4Scalar(m, v_arr);
        inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
    }

    const edge_m: [16]f32 = .{
        0,                      -0.0,                    1,                 -1,
        std.math.inf(f32),      -std.math.inf(f32),      std.math.nan(f32), @bitCast(@as(u32, 1)),
        std.math.floatMax(f32), -std.math.floatMax(f32), 1e20,              1e-20,
        0,                      1,                       -1,                0,
    };
    const edge_v: [4]f32 = .{ std.math.nan(f32), -0.0, 1e20, 1 };
    {
        const got = transformVec4(edge_m, edge_v);
        const want = transformVec4Scalar(edge_m, edge_v);
        inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
    }
    // Identity through the scalar reference (a -0 lane sums to +0, so
    // identity is numeric here, not bitwise, on signed-zero inputs).
    {
        const v_arr: [4]f32 = .{ 1.5, -0.0, 0, -2.5 };
        const got = transformVec4(state.identity_4x4, v_arr);
        const want = transformVec4Scalar(state.identity_4x4, v_arr);
        inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
    }
}

test "transformVec4: all-negative-zero products keep scalar sign" {
    // Lane 0 products are all -0 ((-0)*1), so the sequential sum is -0;
    // a +0-seeded reduction would give +0. Lane 1 products are all +0
    // ((-0)*(-1)). Bits distinguish the two zeros. Pin every lane
    // (each output lane is a separate @reduce): rotate the all-(-0)
    // column through all four lanes.
    const m: [16]f32 = .{
        1, -1, 1, 0,
        1, -1, 1, 0,
        1, -1, 1, 0,
        1, -1, 1, 0,
    };
    const v: [4]f32 = .{ -0.0, -0.0, -0.0, -0.0 };
    const got = transformVec4(m, v);
    const want = transformVec4Scalar(m, v);
    inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
    try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(got[0])));
    try testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(got[1])));
    inline for (0..4) |lane| {
        var m_lane: [16]f32 = @splat(1);
        m_lane[lane] = 1;
        m_lane[4 + lane] = 1;
        m_lane[8 + lane] = 1;
        m_lane[12 + lane] = 1;
        const got_lane = transformVec4(m_lane, v);
        const want_lane = transformVec4Scalar(m_lane, v);
        inline for (0..4) |i| try expectBitsEqual(want_lane[i], got_lane[i]);
        try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(got_lane[lane])));
    }
}

test "transformVec4: reassociation-sensitive dot keeps scalar order" {
    // Products 1e20, 1, -1e20, 1 in lane 0: scalar order gives 1, pairwise 0.
    const m: [16]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, -1, 0, 0, 0, 1, 0, 0, 0 };
    const got = transformVec4(m, .{ 1e20, 1, 1e20, 1 });
    try expectBitsEqual(@as(f32, 1), got[0]);
}

test "transformVec4: every lane rejects pairwise reassociation and fused terms" {
    // Deterministic discriminators in every lane, mirroring
    // mat4x4Multiply's: the random test catches a wholesale fault
    // statistically and the reassociation test pins lane 0 only; here
    // each column carries a pattern whose scalar result differs from a
    // pairwise reduction and from a fused multiply-add at each term
    // position. Lane c dot = sum_k v[k] * m[k*4 + c].
    const e: f32 = 0x1p-12;
    const op: f32 = 1 + e;
    const neg: f32 = -(1 + 2 * e);

    // Pairwise: m columns all [1, 1, -1, 1], v = [1e20, 1, 1e20, 1]:
    // products 1e20, 1, -1e20, 1 give 1 scalar, 0 pairwise, in all lanes.
    {
        const m: [16]f32 = .{
            1,  1,  1,  1,
            1,  1,  1,  1,
            -1, -1, -1, -1,
            1,  1,  1,  1,
        };
        const v: [4]f32 = .{ 1e20, 1, 1e20, 1 };
        const got = transformVec4(m, v);
        const want = transformVec4Scalar(m, v);
        inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
        inline for (0..4) |i| try expectBitsEqual(@as(f32, 1), got[i]);
    }

    // FMA at term k: one (v, m-column) pair per k = 1, 2, 3, repeated in
    // every column. Unfused sum is exactly +0; fusing term k leaves the
    // 2^-24 residue (0x3380_0000).
    const fma_cases = [_]struct { v: [4]f32, col: [4]f32 }{
        .{ .v = .{ neg, op, 0, 0 }, .col = .{ 1, op, 0, 0 } },
        .{ .v = .{ neg, 0, op, 0 }, .col = .{ 1, 0, op, 0 } },
        .{ .v = .{ 0, 0, neg, op }, .col = .{ 0, 0, 1, op } },
    };
    for (fma_cases) |c| {
        const m: [16]f32 = .{
            c.col[0], c.col[0], c.col[0], c.col[0],
            c.col[1], c.col[1], c.col[1], c.col[1],
            c.col[2], c.col[2], c.col[2], c.col[2],
            c.col[3], c.col[3], c.col[3], c.col[3],
        };
        const got = transformVec4(m, c.v);
        const want = transformVec4Scalar(m, c.v);
        inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
        // Absolute +0 holds only where products round to f32; on x86
        // (pentium, x87) the unfused sum keeps the 2^-24 residue.
        if (comptime @import("builtin").target.cpu.arch != .x86) {
            inline for (0..4) |i| try expectBitsEqual(@as(f32, 0), got[i]);
        }
    }
}

test "transformDotSequential: bit-identical to scalar reference on random, edge and band inputs" {
    // transformDotSequential is the shipped x86/pentium lane form:
    // transformVec4 there calls it directly, so its bit-exactness on that
    // target is this function's, not @reduce's. The host test binary never
    // takes the x86 branch, so on host builds its body was reachable by no
    // test at all. Pin it against the same sequential scalar reference the
    // vector form is pinned against (mirrors dotSequential's pin in
    // state.zig).
    var prng = std.Random.DefaultPrng.init(0xD0C7);
    const rnd = prng.random();
    for (0..2000) |_| {
        var v: [4]f32 = undefined;
        var c: [4]f32 = undefined;
        for (&v) |*x| x.* = randomF32(rnd);
        for (&c) |*x| x.* = randomF32(rnd);
        try expectBitsEqual(v[0] * c[0] + v[1] * c[1] + v[2] * c[2] + v[3] * c[3], transformDotSequential(v, c));
    }
    const Band = struct { base: u32, span: u32, seed: u64 };
    for ([_]Band{
        .{ .base = 20, .span = 40, .seed = 0xD0C71 },
        .{ .base = 180, .span = 70, .seed = 0xD0C72 },
    }) |band| {
        var band_prng = std.Random.DefaultPrng.init(band.seed);
        const band_rnd = band_prng.random();
        for (0..2000) |_| {
            var v: [4]f32 = undefined;
            var c: [4]f32 = undefined;
            for (&v) |*x| x.* = test_helpers.randomF32Band(band_rnd, band.base, band.span);
            for (&c) |*x| x.* = test_helpers.randomF32Band(band_rnd, band.base, band.span);
            try expectBitsEqual(v[0] * c[0] + v[1] * c[1] + v[2] * c[2] + v[3] * c[3], transformDotSequential(v, c));
        }
    }
    {
        // Edge lanes the random/band draws never produce: signed zeros,
        // infinities, NaN, a subnormal and a maximum. Mirrors the edge
        // pin on dotSequential (state.zig), the shipped x86 lane this
        // one mirrors: a special-value lane dropped or flushed by a
        // future rewrite would pass the finite tests above.
        const v: [4]f32 = .{ 0, -0.0, 1, -1 };
        const c: [4]f32 = .{ std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), @bitCast(@as(u32, 1)) };
        try expectBitsEqual(v[0] * c[0] + v[1] * c[1] + v[2] * c[2] + v[3] * c[3], transformDotSequential(v, c));
        const vmax: [4]f32 = .{ std.math.floatMax(f32), -std.math.floatMax(f32), 1, -1 };
        const wmax: [4]f32 = .{ 1, 1, std.math.inf(f32), -std.math.inf(f32) };
        try expectBitsEqual(vmax[0] * wmax[0] + vmax[1] * wmax[1] + vmax[2] * wmax[2] + vmax[3] * wmax[3], transformDotSequential(vmax, wmax));
    }
    {
        const v: [4]f32 = .{ -0.0, -0.0, -0.0, -0.0 };
        const c: [4]f32 = .{ 1, 1, 1, 1 };
        try expectBitsEqual(v[0] * c[0] + v[1] * c[1] + v[2] * c[2] + v[3] * c[3], transformDotSequential(v, c));
        try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(transformDotSequential(v, c))));
    }
    {
        const v: [4]f32 = .{ 1e20, 1, 1e20, 1 };
        const c: [4]f32 = .{ 1, 1, -1, 1 };
        try expectBitsEqual(@as(f32, 1), transformDotSequential(v, c));
    }
    const e: f32 = 0x1p-12;
    const op: f32 = 1 + e;
    const neg: f32 = -(1 + 2 * e);
    for ([_][2][4]f32{
        .{ .{ neg, op, 0, 0 }, .{ 1, op, 0, 0 } },
        .{ .{ neg, 0, op, 0 }, .{ 1, 0, op, 0 } },
        .{ .{ 0, 0, neg, op }, .{ 0, 0, 1, op } },
    }) |pair| {
        try expectBitsEqual(pair[0][0] * pair[1][0] + pair[0][1] * pair[1][1] + pair[0][2] * pair[1][2] + pair[0][3] * pair[1][3], transformDotSequential(pair[0], pair[1]));
        if (comptime @import("builtin").target.cpu.arch != .x86) {
            try expectBitsEqual(@as(f32, 0), transformDotSequential(pair[0], pair[1]));
        }
    }
}

test "rasterizeTriangle: CCW default culls CCW and equal depth passes" {
    var pix: [8 * 8 * 4]u8 = @splat(0);
    var zb: [8 * 8]f32 = @splat(1.0);
    const old_z = z_buffer;
    const old_rs = state.render_states;
    defer {
        z_buffer = old_z;
        state.render_states = old_rs;
    }
    z_buffer = &zb;
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0x00FF0000 }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0x00FF0000 }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0x00FF0000 }, &pix, 8, 8);
    try testing.expectEqual(@as(u8, 0), pix[(2 * 8 + 2) * 4 + 0]);
    try testing.expectEqual(@as(u8, 0), pix[(2 * 8 + 2) * 4 + 1]);
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0x00FF0000 }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0x00FF0000 }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0x00FF0000 }, &pix, 8, 8);
    // Framebuffer is BGRA: pure red lands in byte2, byte0 stays 0.
    try testing.expectEqual(@as(u8, 255), pix[(2 * 8 + 2) * 4 + 2]);
    try testing.expectEqual(@as(u8, 0), pix[(2 * 8 + 2) * 4 + 0]);
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0x0000FF00 }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0x0000FF00 }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0x0000FF00 }, &pix, 8, 8);
    try testing.expectEqual(@as(u8, 255), pix[(2 * 8 + 2) * 4 + 1]);
    const behind_sv = transformToScreen(.{ 0, 0, 0, -1.0 }, state.identity_4x4, 0, 0, 8, 8);
    try testing.expect(behind_sv.x < -100);
}
test "transformVec4: bit-identical in tiny and huge exponent bands" {
    // Same gap as mat4x4Multiply: mid-band draws never underflow or
    // overflow a product. Pin every lane in both bands.
    const Band = struct { base: u32, span: u32, seed: u64 };
    for ([_]Band{
        .{ .base = 20, .span = 40, .seed = 0x71B1 },
        .{ .base = 180, .span = 70, .seed = 0x71B2 },
    }) |band| {
        var prng = std.Random.DefaultPrng.init(band.seed);
        const rnd = prng.random();
        for (0..2000) |_| {
            var m: [16]f32 = undefined;
            var v_arr: [4]f32 = undefined;
            for (&m) |*x| x.* = test_helpers.randomF32Band(rnd, band.base, band.span);
            for (&v_arr) |*x| x.* = test_helpers.randomF32Band(rnd, band.base, band.span);
            const got = transformVec4(m, v_arr);
            const want = transformVec4Scalar(m, v_arr);
            inline for (0..4) |i| try expectBitsEqual(want[i], got[i]);
        }
    }
}

test "rasterizeTriangle: perspective depth, Gouraud and colorwrite" {
    var pixbuf: [16 * 16 * 4]u8 = @splat(0);
    var zb: [16 * 16]f32 = @splat(1.0);
    const old_z = z_buffer;
    const old_rs = state.render_states;
    defer {
        z_buffer = old_z;
        state.render_states = old_rs;
    }
    z_buffer = &zb;
    state.render_states[22] = 1;
    state.render_states[9] = 1;
    const near = ScreenVertex{ .x = 2, .y = 2, .z = 0.2, .color = 0xFFFF0000, .inv_w = 1.0 };
    const fa = ScreenVertex{ .x = 2, .y = 14, .z = 0.9, .color = 0xFFFF0000, .inv_w = 1.0 / 3.0 };
    const fbv = ScreenVertex{ .x = 14, .y = 14, .z = 0.9, .color = 0xFFFF0000, .inv_w = 1.0 / 3.0 };
    rasterizeTriangle(near, fa, fbv, &pixbuf, 16, 16);
    try testing.expect(zb[8 * 16 + 8] < 0.5);
    const q0 = ScreenVertex{ .x = 1, .y = 1, .z = 0.5, .color = 0xFF00FF00, .inv_w = 1 };
    const q1 = ScreenVertex{ .x = 1, .y = 15, .z = 0.5, .color = 0xFF00FF00, .inv_w = 1 };
    const q2 = ScreenVertex{ .x = 15, .y = 15, .z = 0.5, .color = 0xFF00FF00, .inv_w = 1 };
    rasterizeTriangle(q0, q1, q2, &pixbuf, 16, 16);
    try testing.expectEqual(@as(u8, 255), pixbuf[(3 * 16 + 3) * 4 + 2]);
    try testing.expectEqual(@as(u8, 255), pixbuf[(13 * 16 + 13) * 4 + 1]);
    state.render_states[7] = 0;
    state.render_states[9] = 2;
    var small: [8 * 8 * 4]u8 = @splat(0xEE);
    const gv0 = ScreenVertex{ .x = 1, .y = 1, .z = 0.5, .color = 0xFFFF0000 };
    const gv1 = ScreenVertex{ .x = 1, .y = 6, .z = 0.5, .color = 0xFFFF0000 };
    const gv2 = ScreenVertex{ .x = 6, .y = 1, .z = 0.5, .color = 0xFF0000FF };
    rasterizeTriangle(gv0, gv1, gv2, &small, 8, 8);
    const mid = (2 * 8 + 3) * 4;
    try testing.expect(small[mid + 2] > small[mid + 0]);
    try testing.expect(small[mid + 0] > 0);
    @memset(&small, 0xEE);
    state.render_states[9] = 1;
    rasterizeTriangle(gv0, gv1, gv2, &small, 8, 8);
    try testing.expectEqual(@as(u8, 0), small[mid + 0]);
    try testing.expectEqual(@as(u8, 255), small[mid + 2]);
    @memset(&small, 0xEE);
    state.render_states[171] = 1;
    rasterizeTriangle(gv0, gv1, gv2, &small, 8, 8);
    try testing.expectEqual(@as(u8, 0xEE), small[mid + 0]);
    try testing.expectEqual(@as(u8, 0xEE), small[mid + 1]);
    try testing.expectEqual(@as(u8, 255), small[mid + 2]);
    try testing.expectEqual(@as(u8, 0xEE), small[mid + 3]);
}
test "rasterizeTriangle: vertex color lands in BGRA slots" {
    var pix: [8 * 8 * 4]u8 = @splat(0);
    var zb: [8 * 8]f32 = @splat(1.0);
    const old_z = z_buffer;
    const old_rs = state.render_states;
    defer {
        z_buffer = old_z;
        state.render_states = old_rs;
    }
    z_buffer = &zb;
    state.render_states[22] = 1;
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0x80112233 }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0x80112233 }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0x80112233 }, &pix, 8, 8);
    const di = (2 * 8 + 2) * 4;
    try testing.expectEqual([4]u8{ 0x33, 0x22, 0x11, 255 }, pix[di..][0..4].*);
}

test "rasterizeTriangle: alpha blend source-over and alpha test discard" {
    var pix: [8 * 8 * 4]u8 = @splat(0);
    var zb: [8 * 8]f32 = @splat(1.0);
    const old_z = z_buffer;
    const old_rs = state.render_states;
    defer {
        z_buffer = old_z;
        state.render_states = old_rs;
    }
    z_buffer = &zb;
    state.render_states[22] = 1; // CULL_NONE
    state.render_states[7] = 0; // ZENABLE off: isolate color path
    const di = (2 * 8 + 2) * 4;
    // Destination (B,G,R,A) = (32,32,32,255); source alpha 128,
    // source (B,G,R) = (16,32,48): source-over -> src/2 + dst/2 rounded:
    // B (16*128 + 32*127 + 127)/255 = 24, G 32, R (48*128+32*127+127)/255 = 40.
    pix[di..][0..4].* = .{ 32, 32, 32, 255 };
    state.render_states[27] = 1; // ALPHABLENDENABLE
    state.render_states[19] = 5; // SRCBLEND = SRCALPHA
    state.render_states[20] = 6; // DESTBLEND = INVSRCALPHA
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0x80302010 }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0x80302010 }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0x80302010 }, &pix, 8, 8);
    try testing.expectEqual([4]u8{ 24, 32, 40, 255 }, pix[di..][0..4].*);
    // Alpha test: GREATER than ref 200 discards alpha 128, no write.
    state.render_states[15] = 1; // ALPHATESTENABLE
    state.render_states[24] = 200; // ALPHAREF
    state.render_states[25] = 5; // ALPHAFUNC = GREATER
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0x80302010 }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0x80302010 }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0x80302010 }, &pix, 8, 8);
    try testing.expectEqual([4]u8{ 24, 32, 40, 255 }, pix[di..][0..4].*);
    // Missing z-buffer with ZENABLE on must still draw (not blank).
    state.render_states[7] = 1;
    state.render_states[15] = 0;
    state.render_states[27] = 0;
    z_buffer = &[_]f32{};
    rasterizeTriangle(.{ .x = 1, .y = 1, .z = 0.5, .color = 0xFF0000FF }, .{ .x = 6, .y = 1, .z = 0.5, .color = 0xFF0000FF }, .{ .x = 1, .y = 6, .z = 0.5, .color = 0xFF0000FF }, &pix, 8, 8);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pix[di..][0..4].*);
    // w==0 maps off-screen, never to the origin at z=0.
    const bad = transformToScreen(.{ 0, 0, 0, 0 }, state.identity_4x4, 0, 0, 8, 8);
    try testing.expect(bad.x < -100 and bad.z > 1);
}

test "parseVertex: D3DLVERTEX stride steps whole records" {
    var verts: [3 * 40]u8 = @splat(0);
    const putF = struct {
        fn f(buf: []u8, off: usize, v: f32) void {
            std.mem.writeInt(u32, buf[off..][0..4], @bitCast(v), .little);
        }
        fn u(buf: []u8, off: usize, v: u32) void {
            std.mem.writeInt(u32, buf[off..][0..4], v, .little);
        }
    };
    putF.f(&verts, 8, 1.0);
    putF.u(&verts, 16, 0xAAAAAAA0);
    putF.u(&verts, 28, 0xFFFF0000);
    putF.f(&verts, 40 + 0, 10.0);
    putF.f(&verts, 40 + 4, 20.0);
    putF.f(&verts, 40 + 8, 30.0);
    putF.u(&verts, 40 + 28, 0xFF00FF00);
    putF.f(&verts, 80 + 0, -1.0);
    putF.f(&verts, 80 + 4, -2.0);
    putF.f(&verts, 80 + 8, -3.0);
    putF.u(&verts, 80 + 28, 0xFF0000FF);
    const base = @intFromPtr(&verts[0]);
    const id = state.identity_4x4;
    const s0 = parseVertex(base, 40, 0, id, 0, 0, 8, 8, false);
    const s1 = parseVertex(base, 40, 1, id, 0, 0, 100, 100, false);
    const s2 = parseVertex(base, 40, 2, id, 0, 0, 100, 100, false);
    try testing.expectEqual(@as(u32, 0xFFFF0000), s0.color);
    try testing.expectEqual(@as(u32, 0xFF00FF00), s1.color);
    try testing.expectEqual(@as(u32, 0xFF0000FF), s2.color);
    try testing.expectEqual(@as(f32, 550.0), s1.x);
    try testing.expectEqual(@as(f32, -950.0), s1.y);
    try testing.expectEqual(@as(f32, 0.0), s2.x);
    try testing.expectEqual(@as(f32, 150.0), s2.y);
}

test "parseVertex: D3DTLVERTEX stride and color at +16" {
    var verts: [2 * 32]u8 = @splat(0);
    const putF = struct {
        fn f(buf: []u8, off: usize, v: f32) void {
            std.mem.writeInt(u32, buf[off..][0..4], @bitCast(v), .little);
        }
        fn u(buf: []u8, off: usize, v: u32) void {
            std.mem.writeInt(u32, buf[off..][0..4], v, .little);
        }
    };
    putF.f(&verts, 0, 1.0);
    putF.f(&verts, 4, 2.0);
    putF.f(&verts, 8, 0.25);
    putF.u(&verts, 16, 0xFF112233);
    putF.f(&verts, 32 + 0, 5.0);
    putF.f(&verts, 32 + 4, 6.0);
    putF.f(&verts, 32 + 8, 0.75);
    putF.u(&verts, 32 + 16, 0xFF445566);
    const base = @intFromPtr(&verts[0]);
    const id = state.identity_4x4;
    const t0 = parseVertex(base, 32, 0, id, 0, 0, 100, 100, true);
    const t1 = parseVertex(base, 32, 1, id, 0, 0, 100, 100, true);
    try testing.expectEqual(@as(f32, 1.0), t0.x);
    try testing.expectEqual(@as(u32, 0xFF112233), t0.color);
    try testing.expectEqual(@as(f32, 5.0), t1.x);
    try testing.expectEqual(@as(f32, 6.0), t1.y);
    try testing.expectEqual(@as(f32, 0.75), t1.z);
    try testing.expectEqual(@as(u32, 0xFF445566), t1.color);
}

test "clearZBuffer: non-finite and out-of-range depths clamp" {
    var zb: [4]f32 = @splat(0.25);
    const old_z = z_buffer;
    const old_w = z_buffer_w;
    const old_h = z_buffer_h;
    defer {
        z_buffer = old_z;
        z_buffer_w = old_w;
        z_buffer_h = old_h;
    }
    z_buffer = &zb;
    z_buffer_w = 2;
    z_buffer_h = 2;
    clearZBuffer(std.math.nan(f32));
    try testing.expectEqual(@as(f32, 1.0), zb[0]);
    clearZBuffer(std.math.inf(f32));
    try testing.expectEqual(@as(f32, 1.0), zb[0]);
    clearZBuffer(2.5);
    try testing.expectEqual(@as(f32, 1.0), zb[0]);
    clearZBuffer(-0.5);
    try testing.expectEqual(@as(f32, 0.0), zb[0]);
    clearZBuffer(0.5);
    try testing.expectEqual(@as(f32, 0.5), zb[0]);
}

test "getWVPMatrix: composes world/view/projection in order, bit-identical to scalar chain" {
    const saved = state.transform_matrices;
    defer state.transform_matrices = saved;

    const ScalarMul = struct {
        fn mul(a: [16]f32, b: [16]f32) [16]f32 {
            var r: [16]f32 = undefined;
            for (0..4) |row| {
                for (0..4) |col| {
                    const p = [4]f32{ a[row * 4 + 0] * b[col], a[row * 4 + 1] * b[4 + col], a[row * 4 + 2] * b[8 + col], a[row * 4 + 3] * b[12 + col] };
                    r[row * 4 + col] = p[0] + p[1] + p[2] + p[3];
                }
            }
            return r;
        }
    };
    const scalarMul = ScalarMul.mul;

    var prng = std.Random.DefaultPrng.init(0x9A17);
    const rnd = prng.random();
    for (0..500) |_| {
        var world: [16]f32 = undefined;
        var view: [16]f32 = undefined;
        var proj: [16]f32 = undefined;
        for (&world) |*x| x.* = randomF32(rnd);
        for (&view) |*x| x.* = randomF32(rnd);
        for (&proj) |*x| x.* = randomF32(rnd);
        state.transform_matrices[1] = world;
        state.transform_matrices[2] = view;
        state.transform_matrices[3] = proj;
        const got = getWVPMatrix();
        const want = scalarMul(scalarMul(world, view), proj);
        for (got, want) |g, w| try expectBitsEqual(w, g);
    }
    // Edge: identity view/proj must return world bit-for-bit on finite lanes
    // is NOT asserted (0*Inf lanes); use finite world instead.
    {
        const finite: [16]f32 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
        state.transform_matrices[1] = finite;
        state.transform_matrices[2] = state.identity_4x4;
        state.transform_matrices[3] = state.identity_4x4;
        const got = getWVPMatrix();
        const want = scalarMul(scalarMul(finite, state.identity_4x4), state.identity_4x4);
        for (got, want) |g, w| try expectBitsEqual(w, g);
    }
}
