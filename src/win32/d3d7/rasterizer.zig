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
    z: f32, // depth (0..1) for z-buffer: z/w, which is linear on the screen
    color: u32, // ARGB packed color
    inv_w: f32 = 1.0, // 1/clip-w: colors are linear in space, not on the screen
};

/// Where a vertex keeps its fields, from its flexible vertex format: position,
/// normal, a reserved dword, diffuse, specular and texture coordinates, each
/// only when the format has it. An offset of 0 marks an absent field.
pub const VertexLayout = struct {
    /// D3DFVF_XYZRHW: already in screen space.
    transformed: bool,
    diffuse: usize = 0,
    specular: usize = 0,
    texture: usize = 0,
    stride: usize,

    /// Null for a format without a position.
    pub fn of(vertex_type: usize) ?VertexLayout {
        // The D3DVERTEXTYPE values that are no format of their own:
        // D3DVT_VERTEX is D3DFVF_VERTEX and D3DVT_TLVERTEX D3DFVF_TLVERTEX.
        const fvf: usize = switch (vertex_type) {
            1 => 0x112,
            3 => 0x1C4,
            else => vertex_type,
        };
        const position = (fvf & 0xE) >> 1; // 1 XYZ, 2 XYZRHW, 3-7 XYZB1-XYZB5
        if (position == 0) return null;
        var self: VertexLayout = .{
            .transformed = position == 2,
            .stride = 4 * (if (position < 3) position + 2 else position + 1),
        };
        if (fvf & 0x10 != 0) self.stride += 12; // D3DFVF_NORMAL
        if (fvf & 0x20 != 0) self.stride += 4; // D3DFVF_RESERVED1
        if (fvf & 0x40 != 0) self.diffuse = self.field(4);
        if (fvf & 0x80 != 0) self.specular = self.field(4);
        const sets = @min((fvf >> 8) & 0xF, 8);
        if (sets != 0) self.texture = self.stride;
        for (0..sets) |set| {
            // D3DFVF_TEXTUREFORMAT2, 3, 4 and 1 are 0 to 3.
            const floats = [4]usize{ 2, 3, 4, 1 };
            self.stride += 4 * floats[(fvf >> @intCast(16 + 2 * set)) & 3];
        }
        return self;
    }

    fn field(self: *VertexLayout, size: usize) usize {
        defer self.stride += size;
        return self.stride;
    }
};

/// 4-component vector for homogeneous coordinates.
const Vec4 = @Vector(4, f32);

// ===== Z-Buffer =====

pub var z_buffer: []f32 = &[_]f32{};
pub var z_buffer_w: u32 = 0;
pub var z_buffer_h: u32 = 0;

/// Ensure the depth target exists for `(w, h)` without clearing existing
/// depths.
pub fn ensureZBuffer(w: u32, h: u32) void {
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

/// dvZ comes from the guest / Clear call. A non-finite clear value would
/// poison every stored depth (all compares false: blank frame). Clamp to the
/// documented [0,1] range; non-finite -> far.
fn clampDepth(depth: f32) f32 {
    return if (std.math.isFinite(depth)) @min(@max(depth, 0.0), 1.0) else 1.0;
}

pub fn clearZBuffer(depth: f32) void {
    @memset(z_buffer, clampDepth(depth));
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
    const clamped = clampDepth(depth);
    const cx1 = @min(x1, z_buffer_w);
    const cy1 = @min(y1, z_buffer_h);
    if (cx1 <= x0 or cy1 <= y0) return;
    var y: u32 = y0;
    while (y < cy1) : (y += 1) {
        const row = @as(usize, y) * @as(usize, z_buffer_w);
        const start = row + x0;
        const end = @min(row + cx1, z_buffer.len);
        if (start < end) @memset(z_buffer[start..end], clamped);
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
    // Direct3D's view volume runs from 0 (near) to 1 (far) in z, OpenGL's from -1.
    const sz = if (behind) 2.0 else ndc_z;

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

/// D3DCMP_* comparison; ALWAYS (8) and unknown functions pass.
inline fn compare(func: u32, a: anytype, b: @TypeOf(a)) bool {
    return switch (func) {
        1 => false,
        2 => a < b,
        3 => a == b,
        4 => a <= b,
        5 => a > b,
        6 => a != b,
        7 => a >= b,
        else => true,
    };
}

/// Blue, green, red and alpha of an ARGB color: the framebuffer's byte order.
inline fn channels(color: u32) [4]u32 {
    return .{ color & 0xFF, (color >> 8) & 0xFF, (color >> 16) & 0xFF, color >> 24 };
}

inline fn floatChannels(color: u32) [4]f32 {
    var out: [4]f32 = undefined;
    inline for (&out, channels(color)) |*f, c| f.* = @floatFromInt(c);
    return out;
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
    // interpolates vertex colors per pixel with perspective-correct
    // weights (TL vertices have inv_w=1, so theirs are screen-linear).
    const shade_gouraud = state.render_states[9] != 1 and (v0.color != v1.color or v0.color != v2.color);
    // Flat color, and the fallback for a non-finite interpolation.
    const flat = channels(v0.color);
    const vertex_channels: [3][4]f32 = .{
        floatChannels(v0.color),
        floatChannels(v1.color),
        floatChannels(v2.color),
    };
    // Use first vertex color for flat shading. The framebuffer is BGRA
    // (byte0=B, byte2=R — see display_surface.unpack16To32 and the
    // presenters, which swap R/B once for their RGBA targets), so an ARGB
    // word is stored as is.
    const flat_bgra_word: u32 = v0.color | 0xFF000000;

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

    const e01x = v1.x - v0.x;
    const e01y = v1.y - v0.y;
    const e12x = v2.x - v1.x;
    const e12y = v2.y - v1.y;
    const e20x = v0.x - v2.x;
    const e20y = v0.y - v2.y;
    const z_enabled = state.render_states[7] != 0; // D3DRS_ZENABLE
    const z_write = state.render_states[14] != 0; // D3DRS_ZWRITEENABLE
    // D3DRS_ZFUNC; anything outside D3DCMP_* reads as LESSEQUAL.
    const zfunc: u32 = switch (state.render_states[23]) {
        1...8 => |func| func,
        else => 4,
    };
    const z_len = z_buffer.len;
    const w_usize: usize = @intCast(w);
    const fx_start: f32 = @floatFromInt(min_x);
    const fx0_off = fx_start - v0.x;
    const fx1_off = fx_start - v1.x;
    const fx2_off = fx_start - v2.x;
    const opaque_full_write = !alpha_blend_enabled and colorwrite == 0x0F;

    const chan = struct {
        inline fn f(q0: f32, q1: f32, q2: f32, x0: f32, x1: f32, x2: f32, fallback: u32) u32 {
            const v = q0 * x0 + q1 * x1 + q2 * x2;
            if (!std.math.isFinite(v)) return fallback;
            const c = @min(@max(v + 0.5, 0.0), 255.0);
            return @intFromFloat(c);
        }
    }.f;

    const blend_helpers = struct {
        inline fn factor255(factor: u32, a: u32) u32 {
            return switch (factor) {
                1 => 0, // ZERO
                2 => 255, // ONE
                5 => a, // SRCALPHA
                6 => 255 - a, // INVSRCALPHA
                else => 255, // unknown: ONE
            };
        }
        inline fn apply(fs: u32, fd: u32, src_c: u32, dst_c: u32) u8 {
            // Exact equivalent of @min((num + 127) / 255, 255) for all num >= 0.
            const t = src_c * fs + dst_c * fd + 127;
            return @intCast(@min((t + 1 + (t >> 8)) >> 8, 255));
        }
    };

    var py = min_y;
    while (py <= max_y) : (py += 1) {
        const fy: f32 = @floatFromInt(py);
        var w0 = e01x * (fy - v0.y) - e01y * fx0_off;
        var w1 = e12x * (fy - v1.y) - e12y * fx1_off;
        var w2 = e20x * (fy - v2.y) - e20y * fx2_off;
        const row_base = @as(usize, @intCast(py)) * w_usize;

        var entered = false;
        var px = min_x;
        while (px <= max_x) : ({
            px += 1;
            w0 -= e01y;
            w1 -= e12y;
            w2 -= e20y;
        }) {
            // Inside test (handle both CW and CCW winding)
            const outside = if (positive_area)
                (w0 < 0 or w1 < 0 or w2 < 0)
            else
                (w0 > 0 or w1 > 0 or w2 > 0);
            if (outside) {
                // Each edge value moves one way along the row, so the pixels
                // inside all three form one run: past its end none follow.
                if (entered) break;
                continue;
            }
            entered = true;

            const bary0 = w1 * inv_area;
            const bary1 = w2 * inv_area;
            const bary2 = w0 * inv_area;
            const z = v0.z * bary0 + v1.z * bary1 + v2.z * bary2;

            const idx = row_base + @as(usize, @intCast(px));

            // Early-Z before the color interpolation and alpha test: neither
            // has a side effect, and depth is written only after both.
            const z_tested = z_enabled and idx < z_len;
            if (z_tested and !compare(zfunc, z, z_buffer[idx])) continue;

            // Per-pixel source colour: flat = v0, Gouraud = weighted vertex colours.
            var src = flat;
            if (shade_gouraud) {
                const iw = bary0 * v0.inv_w + bary1 * v1.inv_w + bary2 * v2.inv_w;
                const q: [3]f32 = if (iw != 0 and std.math.isFinite(iw)) blk: {
                    const inv_iw = 1.0 / iw;
                    break :blk .{ (bary0 * v0.inv_w) * inv_iw, (bary1 * v1.inv_w) * inv_iw, (bary2 * v2.inv_w) * inv_iw };
                } else .{ bary0, bary1, bary2 };
                inline for (&src, 0..) |*c, i| {
                    c.* = chan(q[0], q[1], q[2], vertex_channels[0][i], vertex_channels[1][i], vertex_channels[2][i], flat[i]);
                }
            }
            const pa = src[3];
            if (alpha_test_enabled and !compare(alpha_func, pa, alpha_ref)) continue;

            if (z_tested and z_write) z_buffer[idx] = z;
            const di = idx * 4;
            if (di + 3 < buf.len) {
                if (opaque_full_write) {
                    const word: u32 = if (!shade_gouraud)
                        flat_bgra_word
                    else
                        src[0] | (src[1] << 8) | (src[2] << 16) | 0xFF000000;
                    @as(*align(1) u32, @ptrCast(buf.ptr + di)).* = word;
                } else {
                    const blend = alpha_blend_enabled and pa != 255;
                    const fs = blend_helpers.factor255(src_blend, pa);
                    const fd = blend_helpers.factor255(dest_blend, pa);
                    // COLORWRITEENABLE bits of B, G and R.
                    inline for (.{ 4, 2, 1 }, 0..) |bit, i| {
                        const dst = &buf[di + i];
                        if (colorwrite & bit != 0) dst.* = if (blend) blend_helpers.apply(fs, fd, src[i], dst.*) else @intCast(src[i]);
                    }
                    if (colorwrite & 8 != 0) buf[di + 3] = 255;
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
inline fn parseVertex(ptr: usize, layout: *const VertexLayout, idx: usize, wvp: [16]f32, vp_x: f32, vp_y: f32, vp_w: f32, vp_h: f32, comptime is_tl: bool) ScreenVertex {
    const base = ptr +% idx *% layout.stride;
    const position = @as(*align(1) const [3]f32, @ptrFromInt(base)).*;
    var sv: ScreenVertex = if (is_tl)
        // x and y are screen coordinates, z is the depth.
        .{ .x = position[0], .y = position[1], .z = position[2], .color = 0 }
    else
        transformToScreen(.{ position[0], position[1], position[2], 1.0 }, wvp, vp_x, vp_y, vp_w, vp_h);
    sv.color = if (layout.diffuse != 0) @as(*align(1) const u32, @ptrFromInt(base +% layout.diffuse)).* else 0xFFFFFFFF;
    return sv;
}

// ===== Draw Loop (comptime-parameterised) =====

/// One DrawPrimitive call: its vertices, their mapping to the screen, and the
/// surface they land on.
const Draw = struct {
    vertices: usize,
    layout: VertexLayout,
    indices: ?[*]align(1) const u16,
    count: usize,
    wvp: [16]f32,
    vp_x: f32,
    vp_y: f32,
    vp_w: f32,
    vp_h: f32,
    buf: []u8,
    w: u32,
    h: u32,

    inline fn vertex(self: *const Draw, comptime is_tl: bool, i: usize) ScreenVertex {
        const idx: usize = if (self.indices) |ib| ib[i] else i;
        return parseVertex(self.vertices, &self.layout, idx, self.wvp, self.vp_x, self.vp_y, self.vp_w, self.vp_h, is_tl);
    }

    /// Generic draw loop, monomorphised on `comptime is_tl` to avoid per-vertex branch.
    fn triangles(self: *const Draw, comptime is_tl: bool, primType: usize) void {
        switch (primType) {
            D3DPT_TRIANGLELIST => {
                var i: usize = 0;
                while (i + 2 < self.count) : (i += 3) {
                    rasterizeTriangle(self.vertex(is_tl, i), self.vertex(is_tl, i + 1), self.vertex(is_tl, i + 2), self.buf, self.w, self.h);
                }
            },
            D3DPT_TRIANGLESTRIP => {
                // Each interior vertex belongs to two consecutive triangles:
                // carry the previous triangle's last two vertices forward
                // instead of transforming them again.
                var prev0 = self.vertex(is_tl, 0);
                var prev1 = self.vertex(is_tl, 1);
                for (2..self.count) |i| {
                    const next = self.vertex(is_tl, i);
                    // Every other triangle swaps two vertices to keep the winding.
                    if (i % 2 == 0)
                        rasterizeTriangle(prev0, prev1, next, self.buf, self.w, self.h)
                    else
                        rasterizeTriangle(prev0, next, prev1, self.buf, self.w, self.h);
                    prev0 = prev1;
                    prev1 = next;
                }
            },
            D3DPT_TRIANGLEFAN => {
                const hub = self.vertex(is_tl, 0);
                var prev = self.vertex(is_tl, 1);
                for (2..self.count) |i| {
                    const next = self.vertex(is_tl, i);
                    rasterizeTriangle(hub, prev, next, self.buf, self.w, self.h);
                    prev = next;
                }
            },
            else => {},
        }
    }
};

/// Guest viewport from D3DVIEWPORT2/D3DVIEWPORT, fed by SetViewport2 /
/// SetViewport (see setViewportRect). Defaults to the full surface; a zero
/// width/height (unset guest struct) falls back to the surface size so a
/// stale zero never collapses the view.
const Viewport = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };
pub var guest_viewport: Viewport = .{};

pub fn setViewportRect(x: u32, y: u32, w: u32, h: u32) void {
    guest_viewport.x = @floatFromInt(x);
    guest_viewport.y = @floatFromInt(y);
    guest_viewport.w = @floatFromInt(w);
    guest_viewport.h = @floatFromInt(h);
}

/// Draws `count` vertices, picked through `indices` when given.
pub fn drawPrimitives(primType: usize, vertexTypeOrFVF: usize, vertices: usize, count: usize, indices: ?[*]align(1) const u16) void {
    const layout = VertexLayout.of(vertexTypeOrFVF) orelse return;
    if (count < 3) return;
    const vw = renderer.frameWidth();
    const vh = renderer.frameHeight();
    if (vw == 0 or vh == 0) return;
    ensureZBuffer(vw, vh);
    @import("../ddraw.zig").beginRender();

    const is_tl = layout.transformed;
    // Use the guest viewport when set; TL (screen-space) vertices are
    // already in pixels and must not be re-mapped by it.
    const vp = viewport(!is_tl);
    const draw: Draw = .{
        .vertices = vertices,
        .layout = layout,
        .indices = indices,
        .count = count,
        .wvp = if (!is_tl) getWVPMatrix() else state.identity_4x4,
        .vp_x = vp.x,
        .vp_y = vp.y,
        .vp_w = vp.w,
        .vp_h = vp.h,
        .buf = if (display_surface.buffer.len >= @as(usize, vw) * @as(usize, vh) * 4)
            display_surface.buffer
        else
            renderer.global_framebuf,
        .w = vw,
        .h = vh,
    };
    // Runtime branch here, but the hot loop inside is fully monomorphised
    switch (is_tl) {
        inline else => |tl| draw.triangles(tl, primType),
    }
}

/// ProcessVertices: writes `count` vertices to `dest`, in screen space, with
/// the colors and first texture coordinates that both formats have. False when
/// `dest_fvf` is not a screen space format or the source is one.
pub fn transformVertices(dest: usize, dest_fvf: usize, src: usize, src_fvf: usize, count: usize) bool {
    const to = VertexLayout.of(dest_fvf) orelse return false;
    const from = VertexLayout.of(src_fvf) orelse return false;
    if (!to.transformed or from.transformed) return false;
    const vp = viewport(true);
    const wvp = getWVPMatrix();
    for (0..count) |i| {
        const out = dest + i * to.stride;
        const in = src + i * from.stride;
        const v = parseVertex(src, &from, i, wvp, vp.x, vp.y, vp.w, vp.h, false);
        @as(*align(1) [4]f32, @ptrFromInt(out)).* = .{ v.x, v.y, v.z, v.inv_w };
        if (to.diffuse != 0) @as(*align(1) u32, @ptrFromInt(out + to.diffuse)).* = v.color;
        if (to.specular != 0 and from.specular != 0) copyDwords(1, out + to.specular, in + from.specular);
        if (to.texture != 0 and from.texture != 0) copyDwords(2, out + to.texture, in + from.texture);
    }
    return true;
}

fn copyDwords(comptime n: usize, dest: usize, src: usize) void {
    @as(*align(1) [n]u32, @ptrFromInt(dest)).* = @as(*align(1) const [n]u32, @ptrFromInt(src)).*;
}

/// The guest viewport when `guest` and one is set, or the whole surface.
fn viewport(guest: bool) Viewport {
    if (guest and guest_viewport.w > 0 and guest_viewport.h > 0) return guest_viewport;
    return .{ .w = @floatFromInt(renderer.frameWidth()), .h = @floatFromInt(renderer.frameHeight()) };
}

// ===== Public Entry Points =====

/// DrawPrimitive: (this, primType, vertexType, lpVertices, dwVertexCount, dwFlags)
pub fn impl_DrawPrimitive(this: usize, primType: usize, vertexTypeOrFVF: usize, lpVertices: usize, dwVertexCount: usize, dwFlags: usize) callconv(w32cc.WINAPI) usize {
    _ = this;
    _ = dwFlags;
    if (lpVertices == 0) return 0;
    if (trace.enable_tracing) trace.print("D3D7: DrawPrimitive(type={d}, vtxType={d}, count={d})\n", .{ primType, vertexTypeOrFVF, dwVertexCount });

    drawPrimitives(primType, vertexTypeOrFVF, lpVertices, dwVertexCount, null);
    return 0;
}

/// DrawIndexedPrimitive: (this, primType, vertexType, lpVertices, dwVertexCount, lpIndices, dwIndexCount, dwFlags)
pub fn impl_DrawIndexedPrimitive(this: usize, primType: usize, vertexTypeOrFVF: usize, lpVertices: usize, dwVertexCount: usize, lpIndices: usize, dwIndexCount: usize, dwFlags: usize) callconv(w32cc.WINAPI) usize {
    _ = this;
    _ = dwVertexCount;
    _ = dwFlags;
    if (lpVertices == 0 or lpIndices == 0) return 0;
    if (trace.enable_tracing) trace.print("D3D7: DrawIndexedPrimitive(type={d}, count={d})\n", .{ primType, dwIndexCount });

    drawPrimitives(primType, vertexTypeOrFVF, lpVertices, dwIndexCount, @ptrFromInt(lpIndices));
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

test "rasterizeTriangle: the same triangle again is at equal depth in every pixel" {
    const saved = state.render_states;
    defer state.render_states = saved;
    state.render_states[7] = 1; // ZENABLE
    state.render_states[14] = 1; // ZWRITEENABLE
    state.render_states[23] = 4; // LESSEQUAL
    var pix: [32 * 32 * 4]u8 = @splat(0);
    ensureAndClearZBuffer(32, 32, 1.0);
    // Slanted in depth and in w, so that no pixel's depth is a round number.
    const points = [3][4]f32{ .{ 1.3, 1.1, 0.13, 0.9 }, .{ 30.7, 2.9, 0.71, 0.37 }, .{ 3.1, 29.3, 0.47, 0.23 } };
    for ([_]u32{ 0x00FF0000, 0x0000FF00 }) |color| {
        var v: [3]ScreenVertex = undefined;
        for (&v, points) |*vertex, p| vertex.* = .{ .x = p[0], .y = p[1], .z = p[2], .inv_w = p[3], .color = color };
        rasterizeTriangle(v[0], v[1], v[2], &pix, 32, 32);
    }
    var drawn: usize = 0;
    for (0..32 * 32) |i| {
        try testing.expectEqual(@as(u8, 0), pix[i * 4 + 2]); // no red shows through
        drawn += @intFromBool(pix[i * 4 + 1] != 0);
    }
    try testing.expect(drawn > 300);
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
    // z/w is linear on the screen: halfway between 0.2 and 0.9.
    try testing.expectApproxEqAbs(@as(f32, 0.55), zb[8 * 16 + 8], 1e-6);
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
test "rasterizeTriangle: covers exactly the pixels inside all three edges" {
    const size = 24;
    var pix: [size * size * 4]u8 = undefined;
    var zb: [size * size]f32 = @splat(1.0);
    const old_z = z_buffer;
    const old_rs = state.render_states;
    defer {
        z_buffer = old_z;
        state.render_states = old_rs;
    }
    z_buffer = &zb;
    state.render_states[7] = 0; // ZENABLE off
    state.render_states[22] = 1; // CULLMODE none

    // Coordinates on a quarter-pixel grid keep every edge value exact.
    var prng = std.Random.DefaultPrng.init(0x7121);
    const r = prng.random();
    for (0..500) |_| {
        var v: [3]ScreenVertex = undefined;
        for (&v) |*p| p.* = .{
            .x = @as(f32, @floatFromInt(r.intRangeAtMost(i32, -40, 140))) / 4,
            .y = @as(f32, @floatFromInt(r.intRangeAtMost(i32, -40, 140))) / 4,
            .z = 0.5,
            .color = 0xFFFFFFFF,
        };
        @memset(&pix, 0);
        rasterizeTriangle(v[0], v[1], v[2], &pix, size, size);
        const area = (v[1].x - v[0].x) * (v[2].y - v[0].y) - (v[2].x - v[0].x) * (v[1].y - v[0].y);
        for (0..size) |y| for (0..size) |x| {
            var inside = area != 0;
            for (0..3) |i| {
                const a = v[i];
                const b = v[(i + 1) % 3];
                const edge = (b.x - a.x) * (@as(f32, @floatFromInt(y)) - a.y) - (b.y - a.y) * (@as(f32, @floatFromInt(x)) - a.x);
                if (edge * std.math.sign(area) < 0) inside = false;
            }
            try testing.expectEqual(@as(u8, if (inside) 255 else 0), pix[(y * size + x) * 4]);
        };
    }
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

test "parseVertex: vertices step by the format's stride and take its color" {
    const expectEqual = testing.expectEqual;
    const identity = state.identity_4x4;
    var floats: [30]f32 = @splat(0);
    // D3DLVERTEX, 32 bytes: x, y, z, dwReserved, color, specular, tu, tv.
    const l = VertexLayout.of(0x1E2).?;
    floats[8..11].* = .{ 10, 20, 30 };
    floats[4] = @bitCast(@as(u32, 0xFFFF0000));
    floats[12] = @bitCast(@as(u32, 0xFF00FF00));
    const lit = parseVertex(@intFromPtr(&floats), &l, 1, identity, 0, 0, 100, 100, false);
    try expectEqual(@as(u32, 0xFF00FF00), lit.color);
    try expectEqual(@as(f32, 550.0), lit.x);
    try expectEqual(@as(f32, -950.0), lit.y);
    try expectEqual(@as(u32, 0xFFFF0000), parseVertex(@intFromPtr(&floats), &l, 0, identity, 0, 0, 8, 8, false).color);
    // D3DTLVERTEX, 32 bytes: x, y, z, rhw, color, specular, tu, tv.
    for ([_]usize{ 3, 0x1C4 }) |vertex_type| {
        const tl = VertexLayout.of(vertex_type).?;
        const v = parseVertex(@intFromPtr(&floats), &tl, 1, identity, 0, 0, 100, 100, true);
        try expectEqual([4]f32{ 10, 20, 30, 1 }, [4]f32{ v.x, v.y, v.z, v.inv_w });
        try expectEqual(@as(u32, 0xFF00FF00), v.color);
    }
    // No diffuse color: white.
    const plain = VertexLayout.of(0x112).?;
    try expectEqual(@as(u32, 0xFFFFFFFF), parseVertex(@intFromPtr(&floats), &plain, 0, identity, 0, 0, 8, 8, false).color);
}

test "a projected depth compares with the depth of a transformed vertex and of Clear" {
    // D3DX's left-handed perspective matrix from z 1 to 11: z 1 is depth 0, 11 is 1.
    const q = 11.0 / 10.0;
    const projection = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, q, 1, 0, 0, -q, 0 };
    for ([_][2]f32{ .{ 1, 0 }, .{ 2, 0.55 }, .{ 11, 1 } }) |case| {
        const v = transformToScreen(.{ 0, 0, case[0], 1 }, projection, 0, 0, 8, 8);
        try testing.expectApproxEqAbs(case[1], v.z, 1e-6);
    }
}

test "VertexLayout: strides and offsets of the SDK's formats" {
    const expectEqual = testing.expectEqual;
    try expectEqual(@as(?VertexLayout, null), VertexLayout.of(0x040));
    const cases = [_]struct { fvf: usize, stride: usize, diffuse: usize }{
        .{ .fvf = 0x112, .stride = 32, .diffuse = 0 }, // D3DVERTEX
        .{ .fvf = 0x1E2, .stride = 32, .diffuse = 16 }, // D3DLVERTEX
        .{ .fvf = 0x1C4, .stride = 32, .diffuse = 16 }, // D3DTLVERTEX
        .{ .fvf = 0x002, .stride = 12, .diffuse = 0 }, // XYZ
        .{ .fvf = 0x152, .stride = 36, .diffuse = 24 }, // XYZ, normal, diffuse, one texture
        .{ .fvf = 0x14E, .stride = 44, .diffuse = 32 }, // XYZB5
        .{ .fvf = 0x90242, .stride = 44, .diffuse = 12 }, // texture coordinates of 3 and 4 floats
    };
    for (cases) |case| {
        const layout = VertexLayout.of(case.fvf).?;
        try expectEqual(case.stride, layout.stride);
        try expectEqual(case.diffuse, layout.diffuse);
    }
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
