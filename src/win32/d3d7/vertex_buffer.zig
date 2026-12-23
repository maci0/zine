//! IDirect3DVertexBuffer and IDirect3DVertexBuffer7, and the draws from them.

const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const com = @import("../com.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const rasterizer = @import("rasterizer.zig");
const method = com.method;

const Desc = extern struct {
    dwSize: u32 = @sizeOf(Desc),
    dwCaps: u32 = 0,
    dwFVF: u32 = 0,
    dwNumVertices: u32 = 0,
};

pub const Vtbl = extern struct {
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    Lock: u32, // 3
    Unlock: u32, // 4
    ProcessVertices: u32, // 5
    GetVertexBufferDesc: u32, // 6
    Optimize: u32, // 7
    ProcessVerticesStrided: u32, // 8: IDirect3DVertexBuffer7 only
};

pub var vtbl: Vtbl = undefined;

/// D3DMAXNUMVERTICES: what 16-bit indices reach.
const max_vertices = 0xFFFF;

/// One block of guest-addressable memory: the object, then its vertices.
pub const VertexBuffer = extern struct {
    lpVtbl: *const Vtbl,
    refs: u32 = 1,
    desc: Desc,

    fn vertices(self: *VertexBuffer) usize {
        return @intFromPtr(self) + @sizeOf(VertexBuffer);
    }

    /// The first of `count` vertices from `start`, or null if they are not all
    /// in the buffer.
    fn range(self: *VertexBuffer, start: u32, count: u32) ?usize {
        if (@as(u64, start) + count > self.desc.dwNumVertices) return null;
        return self.vertices() + rasterizer.VertexLayout.of(self.desc.dwFVF).?.stride * start;
    }
};

/// A new vertex buffer, or null for a description that names no vertices and
/// for lack of memory, with the HRESULT in `result`.
pub fn create(desc_address: usize, result: *i32) ?*VertexBuffer {
    result.* = w32.DDERR_INVALIDPARAMS;
    if (desc_address == 0) return null;
    const desc = @as(*align(1) const Desc, @ptrFromInt(desc_address)).*;
    if (desc.dwSize != @sizeOf(Desc) or desc.dwNumVertices == 0 or desc.dwNumVertices > max_vertices) return null;
    const layout = rasterizer.VertexLayout.of(desc.dwFVF) orelse return null;
    const memory = com.allocLockable(@sizeOf(VertexBuffer) + layout.stride * desc.dwNumVertices) orelse {
        result.* = @bitCast(@as(u32, 0x8007000E)); // DDERR_OUTOFMEMORY
        return null;
    };
    @memset(memory, 0);
    const buffer: *VertexBuffer = @ptrCast(@alignCast(memory.ptr));
    buffer.* = .{ .lpVtbl = &vtbl, .desc = desc };
    result.* = w32.D3D_OK;
    return buffer;
}

pub fn AddRef(this: *VertexBuffer) callconv(w32cc.WINAPI) u32 {
    return @atomicRmw(u32, &this.refs, .Add, 1, .monotonic) + 1;
}

pub fn Release(this: *VertexBuffer) callconv(w32cc.WINAPI) u32 {
    const left = @atomicRmw(u32, &this.refs, .Sub, 1, .acq_rel) - 1;
    if (left == 0) shared.raw_free(this);
    return left;
}

pub fn Lock(this: *VertexBuffer, _: u32, data: usize, size: usize) callconv(w32cc.WINAPI) i32 {
    if (data == 0) return w32.DDERR_INVALIDPARAMS;
    trace.writeGuestPtr(data, x86_memory.hostToGuest(this.vertices()));
    if (size != 0) @as(*align(1) u32, @ptrFromInt(size)).* =
        @intCast(rasterizer.VertexLayout.of(this.desc.dwFVF).?.stride * this.desc.dwNumVertices);
    return w32.D3D_OK;
}

pub fn GetVertexBufferDesc(this: *VertexBuffer, desc: usize) callconv(w32cc.WINAPI) i32 {
    if (desc == 0) return w32.DDERR_INVALIDPARAMS;
    @as(*align(1) Desc, @ptrFromInt(desc)).* = this.desc;
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (transforms; does not light or report extents)
pub fn ProcessVertices(this: *VertexBuffer, operation: u32, dest_index: u32, count: u32, source: ?*VertexBuffer, source_index: u32, _: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: ProcessVertices(op=0x{x}, count={d})\n", .{ operation, count });
    const from = source orelse return w32.DDERR_INVALIDPARAMS;
    const D3DVOP_TRANSFORM = 1;
    const dest = this.range(dest_index, count) orelse return w32.DDERR_INVALIDPARAMS;
    const src = from.range(source_index, count) orelse return w32.DDERR_INVALIDPARAMS;
    if (operation & D3DVOP_TRANSFORM == 0 or
        !rasterizer.transformVertices(dest, this.desc.dwFVF, src, from.desc.dwFVF, count)) return w32.DDERR_INVALIDPARAMS;
    return w32.D3D_OK;
}

fn draw(primitive: usize, buffer: ?*VertexBuffer, start: u32, vertex_count: u32, indices: ?[*]align(1) const u16, count: usize) i32 {
    const from = buffer orelse return w32.DDERR_INVALIDPARAMS;
    const first = from.range(start, vertex_count) orelse return w32.DDERR_INVALIDPARAMS;
    if (trace.enable_tracing) trace.print("D3D7: draw from vertex buffer (type={d}, start={d}, count={d})\n", .{ primitive, start, count });
    rasterizer.drawPrimitives(primitive, from.desc.dwFVF, first, count, indices);
    return w32.D3D_OK;
}

/// Both devices: (this, type, buffer, first vertex, count, flags).
pub fn DrawPrimitiveVB(_: usize, primitive: usize, buffer: ?*VertexBuffer, start: u32, count: u32, _: u32) callconv(w32cc.WINAPI) i32 {
    return draw(primitive, buffer, start, count, null, count);
}

/// IDirect3DDevice3: (this, type, buffer, indices, index count, flags).
pub fn Device3_DrawIndexedPrimitiveVB(_: usize, primitive: usize, buffer: ?*VertexBuffer, indices: ?[*]align(1) const u16, count: u32, _: u32) callconv(w32cc.WINAPI) i32 {
    if (indices == null) return w32.DDERR_INVALIDPARAMS;
    return draw(primitive, buffer, 0, 0, indices, count);
}

/// IDirect3DDevice7: indices count from the vertex `start`.
pub fn Device7_DrawIndexedPrimitiveVB(_: usize, primitive: usize, buffer: ?*VertexBuffer, start: u32, vertex_count: u32, indices: ?[*]align(1) const u16, count: u32, _: u32) callconv(w32cc.WINAPI) i32 {
    if (indices == null) return w32.DDERR_INVALIDPARAMS;
    return draw(primitive, buffer, start, vertex_count, indices, count);
}

pub fn init() void {
    vtbl = .{
        .QueryInterface = method(com.noInterface),
        .AddRef = method(AddRef),
        .Release = method(Release),
        .Lock = method(Lock),
        .Unlock = com.noop(1, null),
        .ProcessVertices = method(ProcessVertices),
        .GetVertexBufferDesc = method(GetVertexBufferDesc),
        .Optimize = com.noop(3, null),
        .ProcessVerticesStrided = com.failing(8, 0x80004001), // DDERR_UNSUPPORTED
    };
}
