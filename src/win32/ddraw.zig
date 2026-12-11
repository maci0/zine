//! DirectDraw (DDRAW.dll) implementation.
//!
//! This module provides the DirectDraw and DirectDraw7 COM interfaces,
//! as well as surface and clipper management. It uses the renderer
//! abstraction for pixel presentation.

const std = @import("std");
const env = @import("../loader/env.zig");
const x86_memory = @import("../x86/memory.zig");
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const renderer = @import("../gui/renderer.zig");
const w32 = @import("constants.zig");
const w32cc = @import("../calling_convention.zig");
const d3d7 = @import("d3d7/d3d7.zig");
const display_surface = @import("display_surface.zig");
const runtime = @import("../runtime.zig");

// --- COM VTables ---

/// DirectDraw COM object.
const IDirectDraw = extern struct {
    lpVtbl: *const IDirectDrawVtbl,
};

/// DirectDraw surface COM object.
const IDirectDrawSurface = extern struct {
    lpVtbl: *const IDirectDrawSurfaceVtbl,
};

/// IDirectDraw7 vtable (superset of IDirectDraw — 30 entries).
/// All `usize` entries are filled with @intFromPtr(&ddraw_Dummy) at init
/// to prevent EIP=0 crashes when the game calls unimplemented methods.
const IDirectDrawVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, usize, *?*anyopaque) callconv(w32cc.WINAPI) i32,
    AddRef: usize,
    Release: *const fn (*anyopaque) callconv(w32cc.WINAPI) u32,
    Compact: usize,
    CreateClipper: *const fn (*IDirectDraw, u32, *?*IDirectDrawClipper, usize) callconv(w32cc.WINAPI) i32,
    CreatePalette: usize,
    CreateSurface: *const fn (*IDirectDraw, usize, *?*IDirectDrawSurface, usize) callconv(w32cc.WINAPI) i32,
    DuplicateSurface: usize,
    EnumDisplayModes: *const fn (*IDirectDraw, u32, usize, usize, usize) callconv(w32cc.WINAPI) i32,
    EnumSurfaces: usize,
    FlipToGDISurface: usize,
    GetCaps: usize,
    GetDisplayMode: *const fn (*IDirectDraw, usize) callconv(w32cc.WINAPI) i32,
    GetFourCCCodes: usize,
    GetGDISurface: usize,
    GetMonitorFrequency: usize,
    GetScanLine: usize,
    GetVerticalBlankStatus: usize,
    Initialize: usize,
    RestoreDisplayMode: *const fn (*IDirectDraw) callconv(w32cc.WINAPI) i32,
    SetCooperativeLevel: *const fn (*IDirectDraw, usize, u32) callconv(w32cc.WINAPI) i32,
    SetDisplayMode: *const fn (*IDirectDraw, u32, u32, u32, u32, u32) callconv(w32cc.WINAPI) i32,
    WaitForVerticalBlank: *const fn (*IDirectDraw, u32, usize) callconv(w32cc.WINAPI) i32,
    // IDirectDraw7 additions (indices 23-29):
    GetAvailableVidMem: usize,
    GetSurfaceFromDC: usize,
    RestoreAllSurfaces: usize,
    TestCooperativeLevel: usize,
    GetDeviceIdentifier: usize,
    StartModeTest: usize,
    EvaluateMode: usize,
};

/// DirectDraw clipper COM object.
const IDirectDrawClipper = extern struct {
    lpVtbl: *const IDirectDrawClipperVtbl,
};

/// IDirectDrawClipper vtable.
const IDirectDrawClipperVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, usize, *?*anyopaque) callconv(w32cc.WINAPI) i32,
    AddRef: usize,
    Release: *const fn (*anyopaque) callconv(w32cc.WINAPI) u32,
    GetClipList: usize,
    GetHWnd: usize,
    Initialize: usize,
    IsClipListChanged: usize,
    SetClipList: usize,
    SetHWnd: *const fn (*IDirectDrawClipper, u32, usize) callconv(w32cc.WINAPI) i32,
};

/// IDirectDrawSurface7 vtable (superset of IDirectDrawSurface — 40+ entries).
const IDirectDrawSurfaceVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, usize, *?*anyopaque) callconv(w32cc.WINAPI) i32,
    AddRef: usize,
    Release: *const fn (*anyopaque) callconv(w32cc.WINAPI) u32,
    AddAttachedSurface: usize,
    AddOverlay: usize,
    Blt: *const fn (*IDirectDrawSurface, usize, usize, usize, u32, usize) callconv(w32cc.WINAPI) i32,
    BltBatch: usize,
    BltFast: *const fn (*IDirectDrawSurface, u32, u32, usize, usize, u32) callconv(w32cc.WINAPI) i32,
    DeleteAttachedSurface: usize,
    EnumAttachedSurfaces: usize,
    EnumOverlayZOrders: usize,
    Flip: *const fn (*IDirectDrawSurface, usize, u32) callconv(w32cc.WINAPI) i32,
    GetAttachedSurface: *const fn (*IDirectDrawSurface, usize, *?*IDirectDrawSurface) callconv(w32cc.WINAPI) i32,
    GetBltStatus: usize,
    GetCaps: *const fn (*IDirectDrawSurface, usize) callconv(w32cc.WINAPI) i32,
    GetClipper: usize,
    GetColorKey: usize,
    GetDC: *const fn (*IDirectDrawSurface, *u32) callconv(w32cc.WINAPI) i32,
    GetFlipStatus: usize,
    GetOverlayPosition: usize,
    GetPalette: usize,
    GetPixelFormat: *const fn (*IDirectDrawSurface, usize) callconv(w32cc.WINAPI) i32,
    GetSurfaceDesc: *const fn (*IDirectDrawSurface, usize) callconv(w32cc.WINAPI) i32,
    Initialize: usize,
    IsLost: *const fn (*IDirectDrawSurface) callconv(w32cc.WINAPI) i32,
    Lock: *const fn (*IDirectDrawSurface, usize, usize, u32, usize) callconv(w32cc.WINAPI) i32,
    ReleaseDC: *const fn (*IDirectDrawSurface, u32) callconv(w32cc.WINAPI) i32,
    Restore: *const fn (*IDirectDrawSurface) callconv(w32cc.WINAPI) i32,
    SetClipper: *const fn (*IDirectDrawSurface, usize) callconv(w32cc.WINAPI) i32,
    SetColorKey: usize,
    SetOverlayPosition: usize,
    SetPalette: usize,
    Unlock: *const fn (*IDirectDrawSurface, usize) callconv(w32cc.WINAPI) i32,
    UpdateOverlay: usize,
    UpdateOverlayDisplay: usize,
    UpdateOverlayZOrder: usize,
    // IDirectDrawSurface7 additions:
    GetDDInterface: usize,
    PageLock: usize,
    PageUnlock: usize,
    SetSurfaceDesc: usize,
    SetPrivateData: usize,
    GetPrivateData: usize,
    FreePrivateData: usize,
    GetUniquenessValue: usize,
    ChangeUniquenessValue: usize,
    SetPriority: usize,
    GetPriority: usize,
    SetLOD: usize,
    GetLOD: usize,
};

// --- Instances ---

var global_ddraw: IDirectDraw = undefined;
var global_primary_surface: IDirectDrawSurface = undefined;
var global_clipper: IDirectDrawClipper = undefined;

// Windows DirectDraw had no fixed surface count limit (bounded by VRAM/sysmem).
// 256 is effectively unlimited for any real game.
const MAX_SURFACES = 256;
var surface_pool: [MAX_SURFACES]IDirectDrawSurface = undefined;
var surface_widths: [MAX_SURFACES]u32 = @as([MAX_SURFACES]u32, @splat(0));
var surface_heights: [MAX_SURFACES]u32 = @as([MAX_SURFACES]u32, @splat(0));

var surface_count: u32 = 0;

/// Guards the surface pool, the per-surface buffer map and the backbuffer
/// pointer below. Guest threads create/flip/release surfaces concurrently;
/// unsynchronized, two `CreateSurface` calls claim one pool slot and two
/// `getOrAllocSurfaceBuffer` calls allocate two buffers for one surface
/// (one leaked, both handed out). Sections are table scans/copies only;
/// Blt/Flip pixel copies run outside it on the returned buffer pointer.
var ddraw_mutex: runtime.Mutex = .{};

// Per-surface buffer map: keyed by `this` pointer address.
// Works with dxwrapper (different `this` pointers) and native surfaces alike.
const MAX_SURFACE_BUFS = 64;
var sbuf_keys: [MAX_SURFACE_BUFS]usize = @as([MAX_SURFACE_BUFS]usize, @splat(0));
var sbuf_ptrs: [MAX_SURFACE_BUFS]?[*]u8 = @as([MAX_SURFACE_BUFS]?[*]u8, @splat(null));
var sbuf_sizes: [MAX_SURFACE_BUFS]usize = @as([MAX_SURFACE_BUFS]usize, @splat(0));
var sbuf_count: u32 = 0;

// The backbuffer surface (largest offscreen) — set during CreateSurface
var backbuffer_surface: ?*IDirectDrawSurface = null;
var backbuffer_w: u32 = 0;
var backbuffer_h: u32 = 0;

/// Look up the dimensions for a given surface pointer.
fn getSurfaceDims(surf: *IDirectDrawSurface) struct { w: u32, h: u32 } {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    for (0..surface_count) |i| {
        if (&surface_pool[i] == surf) {
            return .{ .w = surface_widths[i], .h = surface_heights[i] };
        }
    }
    return .{ .w = renderer.frameWidth(), .h = renderer.frameHeight() };
}

/// Get or allocate a per-surface buffer keyed by `this` pointer address.
/// Lookup, alloc and insert are one critical section: split, two threads
/// for the same surface both miss, both alloc, and the second insert
/// overwrites the first's entry — leaking one buffer and handing the two
/// callers different storage for one surface. The alloc/memset run under
/// the lock (a one-off surface-sized memset, not per-frame work); Blt
/// copies outside it.
fn getOrAllocSurfaceBuffer(this_addr: usize) ?[*]u8 {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    // Look up existing entry
    for (0..sbuf_count) |i| {
        if (sbuf_keys[i] == this_addr) return sbuf_ptrs[i];
    }
    // Allocate new buffer
    if (sbuf_count >= MAX_SURFACE_BUFS) return null;
    const w = renderer.frameWidth();
    const h = renderer.frameHeight();
    // Zero-size viewport (minimized / not yet sized): no target to
    // allocate yet. Handing out a zero-length buffer would let a later
    // Flip publish an empty frame and Blt copy nothing, silently.
    if (w == 0 or h == 0) return null;
    const size = @as(usize, w) * @as(usize, h) * 4;
    if (@import("kernel32/state.zig").global_env) |genv| {
        const buf = genv.allocator.alloc(u8, size) catch return null;
        @memset(buf, 0);
        sbuf_keys[sbuf_count] = this_addr;
        sbuf_ptrs[sbuf_count] = buf.ptr;
        sbuf_sizes[sbuf_count] = size;
        sbuf_count += 1;
        if (trace.enable_tracing) trace.print("DDRAW: Allocated surface buffer for 0x{x} ({d}x{d}) buf=0x{x} trunc=0x{x}\n", .{ this_addr, w, h, @intFromPtr(buf.ptr), @as(u32, @truncate(@intFromPtr(buf.ptr))) });
        return buf.ptr;
    }
    return null;
}

/// Length of the buffer `getOrAllocSurfaceBuffer` handed out for a surface.
/// The declared surface dimensions do not bound it: a surface can be created
/// larger than the viewport, while every buffer is viewport-sized.
fn getSurfaceBufSize(this_addr: usize) usize {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    for (0..sbuf_count) |i| {
        if (sbuf_keys[i] == this_addr) return sbuf_sizes[i];
    }
    return 0;
}

/// Length of a surface buffer identified by its pointer, for the paths that
/// hold the buffer rather than the surface it belongs to. A pointer that is
/// not one of ours is the display surface's own buffer.
fn getBufLenByPtr(buf: [*]u8) usize {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    for (0..sbuf_count) |i| {
        if (sbuf_ptrs[i] != null and @intFromPtr(sbuf_ptrs[i].?) == @intFromPtr(buf)) return sbuf_sizes[i];
    }
    return display_surface.buffer.len;
}

/// IDirectDrawSurface::BltFast — fast blt from source surface to (dwX,dwY) on this surface.
/// Implementation status: Partially implemented (supports clipping and bpp conversion)
fn surface_BltFast(this: *IDirectDrawSurface, dwX: u32, dwY: u32, lpDDSrcSurface_raw: usize, lpSrcRect: usize, dwTrans: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwTrans;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::BltFast(dst=0x{x} x={d} y={d} src=0x{x})\n", .{ @intFromPtr(this), dwX, dwY, lpDDSrcSurface_raw });

    if (lpDDSrcSurface_raw == 0) return w32.DD_OK;

    const dst_buf = getOrAllocSurfaceBuffer(@intFromPtr(this)) orelse return w32.DD_OK;
    const dst_dims = getSurfaceDims(this);
    const dst_w = dst_dims.w;
    const dst_h = dst_dims.h;

    const src_buf = getOrAllocSurfaceBuffer(lpDDSrcSurface_raw) orelse return w32.DD_OK;
    const src_surf: *IDirectDrawSurface = @ptrFromInt(lpDDSrcSurface_raw);
    const src_dims = getSurfaceDims(src_surf);
    var src_w = src_dims.w;
    var src_h = src_dims.h;

    // Parse source rect if provided (RECT: left, top, right, bottom — each i32)
    var src_left: u32 = 0;
    var src_top: u32 = 0;
    if (lpSrcRect != 0) {
        const rect = @as(*const [4]i32, @ptrFromInt(lpSrcRect));
        src_left = @intCast(@max(0, rect[0]));
        src_top = @intCast(@max(0, rect[1]));
        const right: u32 = @intCast(@max(0, rect[2]));
        const bottom: u32 = @intCast(@max(0, rect[3]));
        src_w = if (right > src_left) right - src_left else 0;
        src_h = if (bottom > src_top) bottom - src_top else 0;
    }

    const bpp: u32 = if (display_surface.bpp == 16) 2 else 4;

    // Copy pixels. The rect is guest-supplied, so the copy is clipped to what
    // the source surface holds and to the end of both buffers: a rect past
    // either surface would otherwise read (and, through Flip, publish) memory
    // that is not the source's.
    const copy_w = @min(src_w, @min(if (dst_w > dwX) dst_w - dwX else 0, if (src_dims.w > src_left) src_dims.w - src_left else 0));
    const copy_h = @min(src_h, @min(if (dst_h > dwY) dst_h - dwY else 0, if (src_dims.h > src_top) src_dims.h - src_top else 0));

    const src_pitch: u64 = @as(u64, src_dims.w) * bpp;
    const dst_pitch: u64 = @as(u64, dst_w) * bpp;
    const src_size = getSurfaceBufSize(lpDDSrcSurface_raw);
    const dst_size = getSurfaceBufSize(@intFromPtr(this));

    for (0..copy_h) |y| {
        const src_off = (@as(u64, src_top + @as(u32, @intCast(y))) * src_pitch + @as(u64, src_left) * bpp);
        const dst_off = (@as(u64, dwY + @as(u32, @intCast(y))) * dst_pitch + @as(u64, dwX) * bpp);
        const row_bytes = @as(u64, copy_w) * bpp;
        if (src_off + row_bytes > src_size or dst_off + row_bytes > dst_size) break;
        @memcpy(dst_buf[@intCast(dst_off)..@intCast(dst_off + row_bytes)], src_buf[@intCast(src_off)..@intCast(src_off + row_bytes)]);
    }

    return w32.DD_OK;
}

// --- Implementations ---

/// IDirectDraw::QueryInterface — queries the object for a specific interface.
/// Implementation status: Partially implemented (supports IDirect3D3 and IDirect3D7)
fn ddraw_QueryInterface(this: *anyopaque, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    if (riid != 0) {
        const first_dword = @as(*const u32, @ptrFromInt(riid)).*;
        if (trace.enable_tracing) trace.print("DDRAW: QueryInterface(riid=0x{x}, guid_dword=0x{x:0>8})\n", .{ riid, first_dword });
        if (first_dword == 0xBB223240) { // IID_IDirect3D3
            if (trace.enable_tracing) trace.print("DDRAW: QueryInterface -> IDirect3D3\n", .{});
            ppvObj.* = @ptrCast(&d3d7.global_d3d3);
            return w32.S_OK;
        }
        if (first_dword == 0xF5049E77 or // IID_IDirect3D7
            first_dword == 0x84E63dE0) // IID_IDirect3D
        {
            if (trace.enable_tracing) trace.print("DDRAW: QueryInterface -> IDirect3D7\n", .{});
            ppvObj.* = @ptrCast(&d3d7.global_d3d7);
            return w32.S_OK;
        }
        if (first_dword == 0x93281502) { // IID_IDirect3DTexture2
            if (trace.enable_tracing) trace.print("DDRAW: QueryInterface -> IDirect3DTexture2\n", .{});
            ppvObj.* = @ptrCast(d3d7.allocTexture());
            return w32.S_OK;
        }
    } else {
        if (trace.enable_tracing) trace.print("DDRAW: QueryInterface(riid=NULL)\n", .{});
    }

    // For IDirectDraw upgrades (IDirectDraw4, IDirectDraw7, etc.), return self
    ppvObj.* = this;
    return w32.S_OK;
}

/// Release a surface's pixel buffer, if it owns one.
/// Returns the buffer size in bytes, or null when this address owns none.
fn releaseSurfaceBuffer(this_addr: usize) ?usize {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    for (0..sbuf_count) |i| {
        if (sbuf_keys[i] != this_addr) continue;
        const size = sbuf_sizes[i];
        if (@import("kernel32/state.zig").global_env) |genv| {
            if (sbuf_ptrs[i]) |p| genv.allocator.free(p[0..size]);
        }
        sbuf_count -= 1;
        if (i != sbuf_count) {
            sbuf_keys[i] = sbuf_keys[sbuf_count];
            sbuf_ptrs[i] = sbuf_ptrs[sbuf_count];
            sbuf_sizes[i] = sbuf_sizes[sbuf_count];
        }
        sbuf_keys[sbuf_count] = 0;
        sbuf_ptrs[sbuf_count] = null;
        return size;
    }
    return null;
}

/// IDirectDraw::Release — decrements the reference count.
/// For IDirectDrawSurface this also returns the surface's pixel buffer, which
/// is a full w*h*4 allocation; without this the per-surface table fills up and
/// every later surface renders as a blank source.
/// Implementation status: Stub
fn ddraw_Release(this: *anyopaque) callconv(w32cc.WINAPI) u32 {
    _ = releaseSurfaceBuffer(@intFromPtr(this));
    return 0;
}

/// IDirectDraw::Dummy — placeholder for unimplemented methods.
/// Implementation status: Stub
fn ddraw_Dummy(this: *anyopaque) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy(this=0x{x})\n", .{@intFromPtr(this)});
    return w32.DD_OK;
}

// Dummy stubs for different argument counts (stdcall requires callee cleanup)
fn ddraw_Dum2(_: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy2\n", .{});
    return w32.DD_OK;
}

fn ddraw_Dum3(a: usize, b: usize, c: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy3(this=0x{x}, 0x{x}, 0x{x})\n", .{ a, b, c });
    return w32.DD_OK;
}

fn ddraw_Dum4(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy4\n", .{});
    return w32.DD_OK;
}

fn ddraw_Dum5(a: usize, b: usize, c: usize, d: usize, e: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy5(this=0x{x}, 0x{x}, 0x{x}, 0x{x}, 0x{x})\n", .{ a, b, c, d, e });
    return w32.DD_OK;
}

// Comptime-generic traced stubs for DDraw surface methods
fn surf_tn1(comptime name: []const u8) fn (usize) callconv(w32cc.WINAPI) i32 {
    return struct {
        fn func(_: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("DDRAW.Surf: " ++ name ++ "\n", .{});
            return 0;
        }
    }.func;
}
fn surf_tn2(comptime name: []const u8) fn (usize, usize) callconv(w32cc.WINAPI) i32 {
    return struct {
        fn func(_: usize, _: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("DDRAW.Surf: " ++ name ++ "\n", .{});
            return 0;
        }
    }.func;
}
fn surf_tn3(comptime name: []const u8) fn (usize, usize, usize) callconv(w32cc.WINAPI) i32 {
    return struct {
        fn func(a: usize, b: usize, c: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("DDRAW.Surf: " ++ name ++ "(0x{x}, 0x{x}, 0x{x})\n", .{ a, b, c });
            return 0;
        }
    }.func;
}
fn surf_tn4(comptime name: []const u8) fn (usize, usize, usize, usize) callconv(w32cc.WINAPI) i32 {
    return struct {
        fn func(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("DDRAW.Surf: " ++ name ++ "\n", .{});
            return 0;
        }
    }.func;
}
fn surf_tn5(comptime name: []const u8) fn (usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) i32 {
    return struct {
        fn func(a: usize, b: usize, c: usize, d: usize, e: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("DDRAW.Surf: " ++ name ++ "(0x{x}, 0x{x}, 0x{x}, 0x{x}, 0x{x})\n", .{ a, b, c, d, e });
            return 0;
        }
    }.func;
}
fn surf_tn6(comptime name: []const u8) fn (usize, usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) i32 {
    return struct {
        fn func(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("DDRAW.Surf: " ++ name ++ "\n", .{});
            return 0;
        }
    }.func;
}

/// IDirectDrawClipper::SetHWnd — sets the window handle to be used for clipping.
/// Implementation status: Stub
fn clipper_SetHWnd(this: *IDirectDrawClipper, dwFlags: u32, hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = dwFlags;
    _ = hWnd;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawClipper::SetHWnd\n", .{});
    return w32.DD_OK;
}

/// IDirectDraw::CreateClipper — creates a DirectDrawClipper object.
/// Implementation status: Partially implemented (returns global instance)
fn ddraw_CreateClipper(this: *IDirectDraw, dwFlags: u32, lplpDDClipper: *?*IDirectDrawClipper, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = dwFlags;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::CreateClipper\n", .{});
    lplpDDClipper.* = &global_clipper;
    return w32.DD_OK;
}

/// IDirectDraw::CreateSurface — creates a DirectDrawSurface object.
/// Implementation status: Partially implemented (supports primary, backbuffer, and offscreen surfaces)
fn ddraw_CreateSurface(this: *IDirectDraw, lpDDSurfaceDesc: usize, lplpDDSurface: *?*IDirectDrawSurface, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = pUnkOuter;

    // Ensure shared surface buffer exists (fallback for shared operations).
    // Sized to the framebuffer capacity, not a fixed 2048x2048 staging
    // copy: every reader (D3D7 clear/rasterizer, Blt fallbacks here)
    // bounds its copy by the clamped viewport, which setResolution caps
    // at renderer.framebuf_bytes.
    if (display_surface.buffer.len == 0) {
        if (@import("kernel32/state.zig").global_env) |genv| {
            display_surface.buffer = genv.allocator.alloc(u8, renderer.framebuf_bytes) catch {
                log.err("ddraw: failed to allocate {d}-byte surface buffer", .{renderer.framebuf_bytes});
                return @bitCast(@as(u32, 0x8007000E)); // E_OUTOFMEMORY
            };
            @memset(display_surface.buffer, 0);
        }
    }

    var w: u32 = 0;
    var h: u32 = 0;
    var flags: u32 = 0;
    var caps: u32 = 0;
    var back_buffer_count: u32 = 0;
    if (lpDDSurfaceDesc != 0) {
        const desc = @as(*w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc));
        flags = desc.dwFlags;
        if ((flags & w32.DDSD_WIDTH) != 0) w = desc.dwWidth;
        if ((flags & w32.DDSD_HEIGHT) != 0) h = desc.dwHeight;
        if ((flags & w32.DDSD_BACKBUFFERCOUNT) != 0) back_buffer_count = desc.dwBackBufferCount;
        if ((flags & w32.DDSD_CAPS) != 0) caps = desc.ddsCaps.dwCaps;
    }

    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::CreateSurface({d}x{d} flags=0x{x} caps=0x{x} bbcount={d} size={d})\n", .{ w, h, flags, caps, back_buffer_count, if (lpDDSurfaceDesc != 0) @as(*u32, @ptrFromInt(lpDDSurfaceDesc)).* else @as(u32, 0) });

    // Clamp to sane dimensions — guard against DDSURFACEDESC2 misparse
    if (w > 4096) w = 0;
    if (h > 4096) h = 0;

    if (w > 0 and h > 0) {
        // Offscreen surface with explicit dimensions. Claim, publish and
        // backbuffer-track under one lock: two threads creating surfaces
        // at once must not claim the same pool slot.
        ddraw_mutex.lock();
        defer ddraw_mutex.unlock();
        if (surface_count < MAX_SURFACES) {
            const idx = surface_count;
            surface_pool[idx].lpVtbl = &surface_vtbl;
            surface_widths[idx] = w;
            surface_heights[idx] = h;
            surface_count += 1;
            lplpDDSurface.* = &surface_pool[idx];

            // Track as backbuffer only if it matches the display mode dimensions
            // (don't let offscreen sprite/texture surfaces override the resolution)
            if (w == display_surface.width and h == display_surface.height and backbuffer_surface == null) {
                backbuffer_surface = &surface_pool[idx];
                backbuffer_w = w;
                backbuffer_h = h;
            }
        } else {
            lplpDDSurface.* = &global_primary_surface;
        }
    } else {
        // Primary surface (no explicit dimensions)
        lplpDDSurface.* = &global_primary_surface;

        // In fullscreen mode, set resolution and create implicit backbuffer
        const is_fullscreen = display_surface.bpp != 32 or display_surface.width != 640 or display_surface.height != 480;
        if (is_fullscreen or back_buffer_count > 0) {
            renderer.setResolution(display_surface.width, display_surface.height);

            // Create an implicit backbuffer in the pool
            ddraw_mutex.lock();
            defer ddraw_mutex.unlock();
            if (surface_count < MAX_SURFACES) {
                const idx = surface_count;
                surface_pool[idx].lpVtbl = &surface_vtbl;
                surface_widths[idx] = display_surface.width;
                surface_heights[idx] = display_surface.height;
                surface_count += 1;
                backbuffer_surface = &surface_pool[idx];
                backbuffer_w = display_surface.width;
                backbuffer_h = display_surface.height;
            }
        }
    }
    return w32.DD_OK;
}

/// IDirectDraw::SetCooperativeLevel — determines how the application interacts with the display.
/// Implementation status: Stub
fn ddraw_SetCooperativeLevel(this: *IDirectDraw, hWnd: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = hWnd;
    _ = dwFlags;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::SetCooperativeLevel\n", .{});
    return w32.DD_OK;
}

/// IDirectDraw::SetDisplayMode — sets the mode of the display-device hardware.
/// Implementation status: Partially implemented (updates internal state and renderer resolution)
fn ddraw_SetDisplayMode(this: *IDirectDraw, dwWidth: u32, dwHeight: u32, dwBPP: u32, dwRefreshRate: u32, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = dwRefreshRate;
    _ = dwFlags;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::SetDisplayMode({d}x{d} @ {d}bpp)\n", .{ dwWidth, dwHeight, dwBPP });
    // A zero or oversized mode has no surface the framebuffer can hold:
    // keep the old mode and fail, instead of poisoning every later
    // Present (zero-size) or surface allocation with a huge size.
    if (dwWidth == 0 or dwHeight == 0 or dwWidth > 4096 or dwHeight > 4096) return w32.DDERR_INVALIDPARAMS;
    display_surface.width = dwWidth;
    display_surface.height = dwHeight;
    display_surface.bpp = dwBPP;

    // In fullscreen DDraw mode, the window client area equals the display mode.
    // This ensures GetClientRect returns correct dimensions if the game cached
    // them during WM_CREATE (before SetWindowPos expanded the window).
    const user32 = @import("user32/state.zig");
    user32.setCurrentClientWidth(@intCast(display_surface.width));
    user32.setCurrentClientHeight(@intCast(display_surface.height));

    // Reset surface pool — app will create new surfaces
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    surface_count = 0;
    backbuffer_surface = null;
    backbuffer_w = 0;
    backbuffer_h = 0;
    return w32.DD_OK;
}

/// IDirectDraw::RestoreDisplayMode — restores the display mode to the original mode.
/// Implementation status: Partially implemented (resets to 640x480x32)
fn ddraw_RestoreDisplayMode(this: *IDirectDraw) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::RestoreDisplayMode\n", .{});
    display_surface.width = 640;
    display_surface.height = 480;
    display_surface.bpp = 32;
    return w32.DD_OK;
}

/// IDirectDraw::WaitForVerticalBlank — waits for the vertical blank interval.
/// Implementation status: Stub
fn ddraw_WaitForVerticalBlank(this: *IDirectDraw, dwFlags: u32, hEvent: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = dwFlags;
    _ = hEvent;
    return w32.DD_OK;
}

/// IDirectDraw::GetDisplayMode — retrieves the current display mode.
/// Implementation status: Partially implemented (returns current width, height, and pixel format)
fn ddraw_GetDisplayMode(this: *IDirectDraw, lpDDSurfaceDesc: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    const ret_addr = @returnAddress();
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::GetDisplayMode (ret: 0x{x})\n", .{ret_addr});

    if (lpDDSurfaceDesc != 0) {
        const desc = @as(*w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc));
        desc.dwSize = 108;
        desc.dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT | w32.DDSD_PIXELFORMAT;
        desc.dwHeight = display_surface.height;
        desc.dwWidth = display_surface.width;

        desc.ddpfPixelFormat.dwSize = 32;
        desc.ddpfPixelFormat.dwFlags = w32.DDPF_RGB;
        desc.ddpfPixelFormat.dwFourCC = 0;
        desc.ddpfPixelFormat.dwRGBBitCount = display_surface.bpp;
        if (display_surface.bpp == 16) {
            desc.ddpfPixelFormat.dwRBitMask = 0xF800; // RGB565
            desc.ddpfPixelFormat.dwGBitMask = 0x07E0;
            desc.ddpfPixelFormat.dwBBitMask = 0x001F;
            desc.ddpfPixelFormat.dwRGBAlphaBitMask = 0;
        } else {
            desc.ddpfPixelFormat.dwRBitMask = 0x00FF0000; // BGRA8888
            desc.ddpfPixelFormat.dwGBitMask = 0x0000FF00;
            desc.ddpfPixelFormat.dwBBitMask = 0x000000FF;
            desc.ddpfPixelFormat.dwRGBAlphaBitMask = 0xFF000000;
        }
    }
    return w32.DD_OK;
}

/// IDirectDraw::EnumDisplayModes — enumerates all of the display modes the hardware supports.
/// Implementation status: Partially implemented (enumerates several common modes)
fn ddraw_EnumDisplayModes(this: *IDirectDraw, dwFlags: u32, lpDDSurfaceDesc: usize, lpContext: usize, lpEnumCallback: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = dwFlags;
    _ = lpDDSurfaceDesc;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::EnumDisplayModes\n", .{});
    if (lpEnumCallback != 0) {
        // Enumerate several common modes Europa 1400 may want
        const modes = [_]struct { w: u32, h: u32, bpp: u32 }{
            .{ .w = 640, .h = 480, .bpp = 16 },
            .{ .w = 640, .h = 480, .bpp = 32 },
            .{ .w = 800, .h = 600, .bpp = 16 },
            .{ .w = 800, .h = 600, .bpp = 32 },
            .{ .w = 1024, .h = 768, .bpp = 16 },
            .{ .w = 1024, .h = 768, .bpp = 32 },
        };

        for (modes) |mode| {
            var desc = w32.DDSURFACEDESC{};
            desc.dwSize = 108;
            desc.dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT | w32.DDSD_PITCH | w32.DDSD_PIXELFORMAT;
            desc.dwHeight = mode.h;
            desc.dwWidth = mode.w;
            desc.lPitch = mode.w * (mode.bpp / 8);
            desc.dwRefreshRate = 60;

            desc.ddpfPixelFormat.dwSize = 32;
            desc.ddpfPixelFormat.dwFlags = w32.DDPF_RGB;
            desc.ddpfPixelFormat.dwRGBBitCount = mode.bpp;
            if (mode.bpp == 16) {
                desc.ddpfPixelFormat.dwRBitMask = 0xF800;
                desc.ddpfPixelFormat.dwGBitMask = 0x07E0;
                desc.ddpfPixelFormat.dwBBitMask = 0x001F;
                desc.ddpfPixelFormat.dwRGBAlphaBitMask = 0;
            } else {
                desc.ddpfPixelFormat.dwRBitMask = 0x00FF0000;
                desc.ddpfPixelFormat.dwGBitMask = 0x0000FF00;
                desc.ddpfPixelFormat.dwBBitMask = 0x000000FF;
                desc.ddpfPixelFormat.dwRGBAlphaBitMask = 0x00000000;
            }

            const cont = ddrawCallEnumCallback(lpEnumCallback, @intFromPtr(&desc), lpContext);
            if (cont == 0) break; // DDENUMRET_CANCEL
        }
    }
    return w32.DD_OK;
}

/// Invoke a 32-bit guest callback with (arg0, arg1): direct on native x86,
/// via the compat dispatcher on native x86_64 (a direct 64-bit call
/// misdecodes the 32-bit machine code), interpreter on WASM.
fn ddrawCallEnumCallback(cb_addr: usize, arg0: usize, arg1: usize) i32 {
    const platform = @import("../platform.zig");
    if (comptime platform.is_x86) {
        const cb = @as(*const fn (usize, usize) callconv(w32cc.WINAPI) i32, @ptrFromInt(cb_addr));
        return cb(arg0, arg1);
    }
    if (comptime platform.is_x86_64) {
        const compat = @import("../x86/compat_thunks.zig");
        return @bitCast(compat.callCompat32_4(@truncate(cb_addr), @truncate(arg0), @truncate(arg1), 0, 0));
    }
    // WASM: interpreter.
    const x86_cpu = @import("../x86/cpu.zig");
    const x86_execute = @import("../x86/execute.zig");
    var cpu = x86_cpu.Cpu{};
    if (x86_memory.guest_memory) |gm| cpu.memory = gm.*;
    var stack: [256]u8 = undefined;
    cpu.esp = @truncate(@intFromPtr(&stack) + stack.len - 16);
    cpu.push32(@intCast(arg1));
    cpu.push32(@intCast(arg0));
    cpu.push32(0);
    cpu.eip = @intCast(cb_addr);
    x86_execute.run(&cpu);
    return @bitCast(cpu.eax);
}

/// IDirectDrawSurface::Blt — performs a bit block transfer.
/// Implementation status: Partially implemented (supports color fill and basic blitting to primary)
fn surface_Blt(this: *IDirectDrawSurface, lpDestRect: usize, lpDDSrcSurface_raw: usize, lpSrcRect: usize, dwFlags: u32, lpDDBltFx: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) {
        trace.print("DDRAW: IDirectDrawSurface::Blt (dst=0x{x} src=0x{x} flags=0x{x})\n", .{ @intFromPtr(this), lpDDSrcSurface_raw, dwFlags });
        if (lpDestRect != 0) {
            const dr = @as(*const [4]i32, @ptrFromInt(lpDestRect));
            trace.print("DDRAW:   dstRect=({d},{d})-({d},{d})\n", .{ dr[0], dr[1], dr[2], dr[3] });
        }
        if (lpSrcRect != 0) {
            const sr = @as(*const [4]i32, @ptrFromInt(lpSrcRect));
            trace.print("DDRAW:   srcRect=({d},{d})-({d},{d})\n", .{ sr[0], sr[1], sr[2], sr[3] });
        }
    }

    const DDBLT_COLORFILL = 0x00000400;

    // Color fill — write to the per-surface buffer for THIS surface
    if (lpDDSrcSurface_raw == 0) {
        if ((dwFlags & DDBLT_COLORFILL) != 0 and lpDDBltFx != 0) {
            const fill_color = @as(*align(1) u32, @ptrFromInt(lpDDBltFx + 76)).*;
            if (trace.enable_tracing) trace.print("DDRAW: Blt color fill = 0x{x:0>8}\n", .{fill_color});
            const buf = getOrAllocSurfaceBuffer(@intFromPtr(this)) orelse return w32.DD_OK;
            const w = renderer.frameWidth();
            const h = renderer.frameHeight();
            const pixels = @as(usize, w) * @as(usize, h);
            if (pixels == 0) return w32.DD_OK;
            if (display_surface.bpp == 16) {
                // In 16bpp mode, fill_color is a raw 16-bit value. Seed one
                // word, then double the written prefix with memcpy (as
                // renderer.fillBtnface does): log2 vectorized block copies
                // instead of a per-pixel loop over the whole surface.
                const fill16: u16 = @truncate(fill_color);
                const words = buf[0 .. pixels * 2];
                std.mem.writeInt(u16, words[0..2], fill16, .little);
                var filled: usize = 2;
                while (filled < words.len) {
                    const n = @min(filled, words.len - filled);
                    @memcpy(words[filled..][0..n], words[0..n]);
                    filled += n;
                }
            } else {
                // 32bpp: seed one BGRA word, double the prefix the same way.
                const px: u32 = (fill_color & 0x00FFFFFF) | 0xFF000000;
                const words = buf[0 .. pixels * 4];
                std.mem.writeInt(u32, words[0..4], px, .little);
                var filled: usize = 4;
                while (filled < words.len) {
                    const n = @min(filled, words.len - filled);
                    @memcpy(words[filled..][0..n], words[0..n]);
                    filled += n;
                }
            }
            // Don't push frame here — the game will call Flip() to present.
            // Pushing on every Blt color-fill causes flickering (black frames).
        }
        return w32.DD_OK;
    }

    // Blt with source to PRIMARY surface = windowed-mode present.
    // Only push frame when blitting TO the primary surface (this == primary).
    if (this == &global_primary_surface) {
        const src_buf = getOrAllocSurfaceBuffer(lpDDSrcSurface_raw) orelse display_surface.buffer.ptr;
        const src_surf: *IDirectDrawSurface = @ptrFromInt(lpDDSrcSurface_raw);
        const src_dims = getSurfaceDims(src_surf);
        const src_len = getBufLenByPtr(src_buf);
        pushSurfaceFrameFrom(src_buf, src_dims.w, src_dims.h, src_len);
    } else {
        // Blt between offscreen surfaces: copy pixels, do not present.
        const src_buf = getOrAllocSurfaceBuffer(lpDDSrcSurface_raw) orelse return w32.DD_OK;
        const dst_buf = getOrAllocSurfaceBuffer(@intFromPtr(this)) orelse return w32.DD_OK;
        const src_surf: *IDirectDrawSurface = @ptrFromInt(lpDDSrcSurface_raw);
        const src_dims = getSurfaceDims(src_surf);
        const bpp: u32 = if (display_surface.bpp == 16) 2 else 4;
        // The buffers are viewport-sized; a surface can declare more pixels
        // than that, so the copy stops at the shorter of the two.
        const size = @min(
            @as(u64, src_dims.w) * src_dims.h * bpp,
            @min(
                @as(u64, getSurfaceBufSize(lpDDSrcSurface_raw)),
                @as(u64, getSurfaceBufSize(@intFromPtr(this))),
            ),
        );
        @memcpy(dst_buf[0..@intCast(size)], src_buf[0..@intCast(size)]);
    }

    return w32.DD_OK;
}

/// Push frame from a specific source buffer (used for Blt to primary).
/// Supports nearest-neighbor scaling when source dims differ from viewport.
fn pushSurfaceFrameFrom(src: [*]u8, declared_w: u32, declared_h: u32, src_len: usize) void {
    const vw = renderer.frameWidth();
    const vh = renderer.frameHeight();

    if (renderer.global_framebuf.len < vw * vh * 4) return;
    if (declared_w == 0 or declared_h == 0) return;
    // The declared surface size can exceed the buffer behind it; shrink the
    // rows and then the height until the read fits, so the frame never
    // publishes memory past the surface.
    const bpp: u32 = if (display_surface.bpp == 16) 2 else 4;
    const fit_w = @min(declared_w, @as(u32, @intCast(@min(src_len / bpp, @as(usize, std.math.maxInt(u32))))));
    if (fit_w == 0) return;
    const fit_h = @min(declared_h, @as(u32, @intCast(src_len / (@as(usize, fit_w) * bpp))));
    if (fit_h == 0) return;
    const w = fit_w;
    const h = fit_h;

    if (w == vw and h == vh) {
        // Fast path: source matches viewport — one contiguous bulk pass
        // instead of two nested loops recomputing both bases per pixel.
        const pixels = @as(usize, vw) * @as(usize, vh);
        if (display_surface.bpp == 16) {
            display_surface.unpack16Block(src, renderer.global_framebuf.ptr, pixels);
        } else {
            display_surface.unpack32Block(src, renderer.global_framebuf.ptr, pixels);
        }
    } else {
        // Scaled path: nearest-neighbor resampling from source to viewport.
        // sx(dx) = dx*w/vw (likewise sy) is stepped incrementally so the
        // per-pixel path needs no division (as in StretchBlt); the stepping
        // reproduces floor(dx*w/vw) exactly: err < vw after each subtract
        // run, so repeated subtracts restore it before the next add, and
        // at dx=0 sx=0.
        // The 32bpp form writes through to the framebuffer directly instead
        // of going through the per-pixel helper, which re-reads the global
        // framebuffer slice header per pixel.
        const vw_z: usize = vw;
        const vh_z: usize = vh;
        const w_z: usize = w;
        const h_z: usize = h;
        const dst = renderer.global_framebuf.ptr;
        var err_y: usize = 0;
        var sy: usize = 0;
        for (0..vh_z) |dy| {
            // Row bases bound once per row: the old per-pixel form
            // recomputed sy*w and dy*vw (and called unpack16To32, which
            // re-read the framebuffer slice header) for every pixel.
            const src_row = sy * w_z;
            const dst_row = dy * vw_z;
            var err_x: usize = 0;
            var sx: usize = 0;
            for (0..vw_z) |dx| {
                const si = src_row + sx;
                const di = dst_row + dx;
                if (bpp == 2) {
                    const px = display_surface.unpack16Pixel(std.mem.readInt(u16, src[si * 2 ..][0..2], .little));
                    dst[di * 4 + 0] = @truncate(px);
                    dst[di * 4 + 1] = @truncate(px >> 8);
                    dst[di * 4 + 2] = @truncate(px >> 16);
                    dst[di * 4 + 3] = 255;
                } else {
                    dst[di * 4 + 0] = src[si * 4 + 0];
                    dst[di * 4 + 1] = src[si * 4 + 1];
                    dst[di * 4 + 2] = src[si * 4 + 2];
                    dst[di * 4 + 3] = 255;
                }
                err_x += w_z;
                while (err_x >= vw_z) {
                    err_x -= vw_z;
                    sx += 1;
                }
            }
            err_y += h_z;
            while (err_y >= vh_z) {
                err_y -= vh_z;
                sy += 1;
            }
        }
    }
    renderer.pushFrame();
}

/// IDirectDrawSurface::Lock — obtains a pointer to the surface memory.
/// Implementation status: Partially implemented (returns pointer to per-surface buffer)
fn surface_Lock(this: *IDirectDrawSurface, lpDestRect: usize, lpDDSurfaceDesc: usize, dwFlags: u32, hEvent: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpDestRect;
    _ = dwFlags;
    _ = hEvent;
    const bytes_per_pixel: u32 = if (display_surface.bpp == 16) 2 else 4;
    const dims = getSurfaceDims(this);
    const w = dims.w;
    const h = dims.h;
    if (trace.enable_tracing) {
        trace.print("DDRAW: IDirectDrawSurface::Lock (this=0x{x} dims={d}x{d} pitch={d} bpp={d})\n", .{ @intFromPtr(this), w, h, w * bytes_per_pixel, display_surface.bpp });
    }
    if (lpDDSurfaceDesc != 0) {
        const desc = @as(*w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc));
        // Get or allocate per-surface buffer keyed by this pointer
        const buf = getOrAllocSurfaceBuffer(@intFromPtr(this)) orelse display_surface.buffer.ptr;
        desc.lpSurface = @truncate(@intFromPtr(buf));
        desc.lPitch = w * bytes_per_pixel;
        desc.dwWidth = w;
        desc.dwHeight = h;
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetDC — retrieves a device context for the surface.
/// Implementation status: Stub (returns dummy DC handle)
fn surface_GetDC(this: *IDirectDrawSurface, lphDC: *u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::GetDC(this=0x{x})\n", .{@intFromPtr(this)});
    // Return a dummy DC handle (non-zero so caller thinks it succeeded)
    lphDC.* = 0xDC000001;
    return w32.DD_OK;
}

/// IDirectDrawSurface::ReleaseDC — releases the device context.
/// Implementation status: Stub
fn surface_ReleaseDC(this: *IDirectDrawSurface, hDC: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::ReleaseDC(hDC=0x{x})\n", .{hDC});
    return w32.DD_OK;
}

/// IDirectDrawSurface::Unlock — notifies DirectDraw that the surface memory is no longer being used.
/// Implementation status: Stub
fn surface_Unlock(this: *IDirectDrawSurface, lpRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpRect;
    if (trace.enable_tracing) {
        if (getOrAllocSurfaceBuffer(@intFromPtr(this))) |buf| {
            var non_zero: u32 = 0;
            const check_len: usize = @min(1024 * 768 * 2, 4096); // check first 4KB
            for (0..check_len) |i| {
                if (buf[i] != 0) non_zero += 1;
            }
            trace.print("DDRAW: IDirectDrawSurface::Unlock (this=0x{x}, non-zero bytes in first 4KB: {d})\n", .{ @intFromPtr(this), non_zero });
        } else {
            trace.print("DDRAW: IDirectDrawSurface::Unlock (no buffer)\n", .{});
        }
    }
    // Don't push frame on Unlock — the game will call Flip() to present.
    // Pushing on every Unlock causes flickering (partial frames).
    return w32.DD_OK;
}

/// IDirectDrawSurface::Flip — makes the surface memory associated with the back buffer associated with the primary surface.
/// Implementation status: Partially implemented (presents the backbuffer to the renderer)
fn surface_Flip(this: *IDirectDrawSurface, lpDDSurfaceTargetOverride: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    ddraw_mutex.lock();
    const bb_addr: usize = if (backbuffer_surface) |bb| @intFromPtr(bb) else 0;
    ddraw_mutex.unlock();
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::Flip (this=0x{x} override=0x{x} bb=0x{x})\n", .{
        @intFromPtr(this),
        lpDDSurfaceTargetOverride,
        bb_addr,
    });

    // In fullscreen mode, Flip presents the backbuffer.
    // Try the explicit target override first, then the backbuffer surface.
    var src_buf: ?[*]u8 = null;

    if (lpDDSurfaceTargetOverride != 0) {
        // Explicit target: look up its per-surface buffer
        src_buf = getOrAllocSurfaceBuffer(lpDDSurfaceTargetOverride);
    }

    if (src_buf == null) {
        // Try the backbuffer surface's pool address
        ddraw_mutex.lock();
        const bb = backbuffer_surface;
        ddraw_mutex.unlock();
        if (bb) |b| {
            src_buf = getOrAllocSurfaceBuffer(@intFromPtr(b));
        }
    }

    if (src_buf == null) {
        // Last resort: scan all allocated surface buffers for the first
        // non-primary one. This can present an unrelated surface, so
        // name it in the trace: a frame from the wrong surface must not
        // pass silently as this surface's frame.
        ddraw_mutex.lock();
        defer ddraw_mutex.unlock();
        for (0..sbuf_count) |i| {
            if (sbuf_keys[i] != @intFromPtr(&global_primary_surface)) {
                src_buf = sbuf_ptrs[i];
                if (trace.enable_tracing) trace.print("DDRAW: Flip fallback presents surface buffer 0x{x} (no backbuffer/override)\n", .{sbuf_keys[i]});
                break;
            }
        }
    }

    if (src_buf) |buf| {
        pushSurfaceFrameFrom(buf, renderer.frameWidth(), renderer.frameHeight(), getBufLenByPtr(buf));
    } else {
        display_surface.pushFrame();
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetAttachedSurface — retrieves the attached surface.
/// Implementation status: Partially implemented (returns the backbuffer)
fn surface_GetAttachedSurface(this: *IDirectDrawSurface, lpDDSCaps: usize, lplpDDAttachedSurface: *?*IDirectDrawSurface) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = lpDDSCaps;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::GetAttachedSurface\n", .{});
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    if (backbuffer_surface) |bb| {
        lplpDDAttachedSurface.* = bb;
    } else {
        lplpDDAttachedSurface.* = &global_primary_surface;
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetCaps — retrieves the capabilities of the surface.
/// Implementation status: Stub
fn surface_GetCaps(this: *IDirectDrawSurface, lpDDSCaps: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (lpDDSCaps != 0) {
        @as(*align(1) u32, @ptrFromInt(lpDDSCaps)).* = w32.DDSCAPS_OFFSCREENPLAIN;
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetSurfaceDesc — retrieves a description of the surface.
/// Implementation status: Partially implemented (returns dimensions and pixel format)
fn surface_GetSurfaceDesc(this: *IDirectDrawSurface, lpDDSurfaceDesc: usize) callconv(w32cc.WINAPI) i32 {
    const dims = getSurfaceDims(this);
    const bytes_per_pixel: u32 = if (display_surface.bpp == 16) 2 else 4;
    if (lpDDSurfaceDesc != 0) {
        const desc = @as(*w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc));
        desc.dwSize = 108;
        desc.dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT | w32.DDSD_PITCH | w32.DDSD_PIXELFORMAT | w32.DDSD_CAPS;
        desc.dwHeight = dims.h;
        desc.dwWidth = dims.w;
        desc.lPitch = dims.w * bytes_per_pixel;
        // Pixel format
        desc.ddpfPixelFormat.dwSize = 32;
        if (display_surface.bpp == 16) {
            desc.ddpfPixelFormat.dwFlags = 0x40; // DDPF_RGB
            desc.ddpfPixelFormat.dwRGBBitCount = 16;
            desc.ddpfPixelFormat.dwRBitMask = 0xF800;
            desc.ddpfPixelFormat.dwGBitMask = 0x07E0;
            desc.ddpfPixelFormat.dwBBitMask = 0x001F;
            desc.ddpfPixelFormat.dwRGBAlphaBitMask = 0;
        } else {
            desc.ddpfPixelFormat.dwFlags = 0x40; // DDPF_RGB
            desc.ddpfPixelFormat.dwRGBBitCount = 32;
            desc.ddpfPixelFormat.dwRBitMask = 0x00FF0000;
            desc.ddpfPixelFormat.dwGBitMask = 0x0000FF00;
            desc.ddpfPixelFormat.dwBBitMask = 0x000000FF;
            desc.ddpfPixelFormat.dwRGBAlphaBitMask = 0xFF000000;
        }
        // Caps
        desc.ddsCaps.dwCaps = 0x40; // DDSCAPS_OFFSCREENPLAIN
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetPixelFormat — retrieves the pixel format of the surface.
/// Implementation status: Partially implemented (returns current display mode pixel format)
fn surface_GetPixelFormat(this: *IDirectDrawSurface, lpDDPixelFormat: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::GetPixelFormat\n", .{});
    if (lpDDPixelFormat != 0) {
        const pf = @as(*w32.DDPIXELFORMAT, @ptrFromInt(lpDDPixelFormat));
        pf.dwSize = 32;
        if (display_surface.bpp == 16) {
            pf.dwFlags = 0x40; // DDPF_RGB
            pf.dwRGBBitCount = 16;
            pf.dwRBitMask = 0xF800;
            pf.dwGBitMask = 0x07E0;
            pf.dwBBitMask = 0x001F;
            pf.dwRGBAlphaBitMask = 0;
        } else {
            pf.dwFlags = 0x40; // DDPF_RGB
            pf.dwRGBBitCount = 32;
            pf.dwRBitMask = 0x00FF0000;
            pf.dwGBitMask = 0x0000FF00;
            pf.dwBBitMask = 0x000000FF;
            pf.dwRGBAlphaBitMask = 0xFF000000;
        }
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::IsLost — determines whether the surface memory has been freed.
/// Implementation status: Stub (always returns DD_OK)
fn surface_IsLost(this: *IDirectDrawSurface) callconv(w32cc.WINAPI) i32 {
    _ = this;
    return w32.DD_OK; // not lost
}

/// IDirectDrawSurface::Restore — restores a surface that has been lost.
/// Implementation status: Stub
fn surface_Restore(this: *IDirectDrawSurface) callconv(w32cc.WINAPI) i32 {
    _ = this;
    return w32.DD_OK;
}

/// IDirectDrawSurface::SetClipper — attaches a clipper object to the surface.
/// Implementation status: Stub
fn surface_SetClipper(this: *IDirectDrawSurface, lpDDClipper: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = lpDDClipper;
    return w32.DD_OK;
}

var clipper_vtbl: IDirectDrawClipperVtbl = undefined;
var ddraw_vtbl: IDirectDrawVtbl = undefined;
var surface_vtbl: IDirectDrawSurfaceVtbl = undefined;

/// Registers the DirectDraw module and its vtables.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const comPtr = @import("../x86/thunks.zig").comPtr;
    const D1: usize = comPtr(ddraw_Dummy, "IDirectDraw::Dummy1");
    const D2: usize = comPtr(ddraw_Dum2, "IDirectDraw::Dummy2");
    const D3: usize = comPtr(ddraw_Dum3, "IDirectDraw::Dummy3");
    const D4: usize = comPtr(ddraw_Dum4, "IDirectDraw::Dummy4");
    const D5: usize = comPtr(ddraw_Dum5, "IDirectDraw::Dummy5");

    clipper_vtbl = .{
        .QueryInterface = @ptrCast(&ddraw_QueryInterface),
        .AddRef = D1,
        .Release = ddraw_Release,
        .GetClipList = D4, // this,rect,rgn,size
        .GetHWnd = D2, // this,hwnd
        .Initialize = D2, // this,dd
        .IsClipListChanged = D2, // this,changed
        .SetClipList = D3, // this,rgn,flags
        .SetHWnd = clipper_SetHWnd,
    };

    ddraw_vtbl = .{
        .QueryInterface = @ptrCast(&ddraw_QueryInterface),
        .AddRef = D1,
        .Release = ddraw_Release,
        .Compact = D1,
        .CreateClipper = ddraw_CreateClipper,
        .CreatePalette = D5, // this,flags,entries,pal,unk
        .CreateSurface = ddraw_CreateSurface,
        .DuplicateSurface = D3, // this,src,dst
        .EnumDisplayModes = ddraw_EnumDisplayModes,
        .EnumSurfaces = D5, // this,flags,desc,ctx,cb
        .FlipToGDISurface = D1,
        .GetCaps = D3, // this,drivercaps,helcaps
        .GetDisplayMode = ddraw_GetDisplayMode,
        .GetFourCCCodes = D3, // this,numcodes,codes
        .GetGDISurface = D2, // this,surf
        .GetMonitorFrequency = D2, // this,freq
        .GetScanLine = D2, // this,scanline
        .GetVerticalBlankStatus = D2, // this,status
        .Initialize = D2, // this,guid
        .RestoreDisplayMode = @ptrCast(&ddraw_RestoreDisplayMode),
        .SetCooperativeLevel = ddraw_SetCooperativeLevel,
        .SetDisplayMode = ddraw_SetDisplayMode,
        .WaitForVerticalBlank = @ptrCast(&ddraw_WaitForVerticalBlank),
        // IDirectDraw7 extras:
        .GetAvailableVidMem = D4, // this,caps,total,free
        .GetSurfaceFromDC = D3, // this,dc,surf
        .RestoreAllSurfaces = D1,
        .TestCooperativeLevel = D1,
        .GetDeviceIdentifier = D3, // this,devid,flags
        .StartModeTest = D4, // this,modes,count,flags
        .EvaluateMode = D3, // this,flags,timeout
    };

    surface_vtbl = .{
        .QueryInterface = @ptrCast(&ddraw_QueryInterface),
        .AddRef = comPtr(surf_tn1("AddRef"), "IDirectDrawSurface::AddRef"),
        .Release = ddraw_Release,
        .AddAttachedSurface = comPtr(surf_tn2("AddAttachedSurface"), "IDirectDrawSurface::AddAttachedSurface"),
        .AddOverlay = comPtr(surf_tn6("AddOverlayDirtyRect"), "IDirectDrawSurface::AddOverlayDirtyRect"),
        .Blt = surface_Blt,
        .BltBatch = comPtr(surf_tn4("BltBatch"), "IDirectDrawSurface::BltBatch"),
        .BltFast = surface_BltFast,
        .DeleteAttachedSurface = comPtr(surf_tn3("DeleteAttachedSurface"), "IDirectDrawSurface::DeleteAttachedSurface"),
        .EnumAttachedSurfaces = comPtr(surf_tn3("EnumAttachedSurfaces"), "IDirectDrawSurface::EnumAttachedSurfaces"),
        .EnumOverlayZOrders = comPtr(surf_tn4("EnumOverlayZOrders"), "IDirectDrawSurface::EnumOverlayZOrders"),
        .Flip = surface_Flip,
        .GetAttachedSurface = surface_GetAttachedSurface,
        .GetBltStatus = comPtr(surf_tn2("GetBltStatus"), "IDirectDrawSurface::GetBltStatus"),
        .GetCaps = @ptrCast(&surface_GetCaps),
        .GetClipper = comPtr(surf_tn2("GetClipper"), "IDirectDrawSurface::GetClipper"),
        .GetColorKey = comPtr(surf_tn3("GetColorKey"), "IDirectDrawSurface::GetColorKey"),
        .GetDC = surface_GetDC,
        .GetFlipStatus = comPtr(surf_tn2("GetFlipStatus"), "IDirectDrawSurface::GetFlipStatus"),
        .GetOverlayPosition = comPtr(surf_tn3("GetOverlayPosition"), "IDirectDrawSurface::GetOverlayPosition"),
        .GetPalette = comPtr(surf_tn2("GetPalette"), "IDirectDrawSurface::GetPalette"),
        .GetPixelFormat = @ptrCast(&surface_GetPixelFormat),
        .GetSurfaceDesc = @ptrCast(&surface_GetSurfaceDesc),
        .Initialize = comPtr(surf_tn3("Initialize"), "IDirectDrawSurface::Initialize"),
        .IsLost = surface_IsLost,
        .Lock = surface_Lock,
        .ReleaseDC = surface_ReleaseDC,
        .Restore = surface_Restore,
        .SetClipper = surface_SetClipper,
        .SetColorKey = comPtr(surf_tn3("SetColorKey"), "IDirectDrawSurface::SetColorKey"),
        .SetOverlayPosition = comPtr(surf_tn3("SetOverlayPosition"), "IDirectDrawSurface::SetOverlayPosition"),
        .SetPalette = comPtr(surf_tn2("SetPalette"), "IDirectDrawSurface::SetPalette"),
        .Unlock = surface_Unlock,
        .UpdateOverlay = comPtr(surf_tn6("UpdateOverlay"), "IDirectDrawSurface::UpdateOverlay"),
        .UpdateOverlayDisplay = comPtr(surf_tn2("UpdateOverlayDisplay"), "IDirectDrawSurface::UpdateOverlayDisplay"),
        .UpdateOverlayZOrder = comPtr(surf_tn3("UpdateOverlayZOrder"), "IDirectDrawSurface::UpdateOverlayZOrder"),
        // IDirectDrawSurface2+ extras:
        .GetDDInterface = comPtr(surf_tn2("GetDDInterface"), "IDirectDrawSurface::GetDDInterface"),
        .PageLock = comPtr(surf_tn2("PageLock"), "IDirectDrawSurface::PageLock"),
        .PageUnlock = comPtr(surf_tn2("PageUnlock"), "IDirectDrawSurface::PageUnlock"),
        .SetSurfaceDesc = comPtr(surf_tn3("SetSurfaceDesc"), "IDirectDrawSurface::SetSurfaceDesc"),
        .SetPrivateData = comPtr(surf_tn5("SetPrivateData"), "IDirectDrawSurface::SetPrivateData"),
        .GetPrivateData = comPtr(surf_tn4("GetPrivateData"), "IDirectDrawSurface::GetPrivateData"),
        .FreePrivateData = comPtr(surf_tn2("FreePrivateData"), "IDirectDrawSurface::FreePrivateData"),
        .GetUniquenessValue = comPtr(surf_tn2("GetUniquenessValue"), "IDirectDrawSurface::GetUniquenessValue"),
        .ChangeUniquenessValue = comPtr(surf_tn1("ChangeUniquenessValue"), "IDirectDrawSurface::ChangeUniquenessValue"),
        .SetPriority = comPtr(surf_tn2("SetPriority"), "IDirectDrawSurface::SetPriority"),
        .GetPriority = comPtr(surf_tn2("GetPriority"), "IDirectDrawSurface::GetPriority"),
        .SetLOD = comPtr(surf_tn2("SetLOD"), "IDirectDrawSurface::SetLOD"),
        .GetLOD = comPtr(surf_tn2("GetLOD"), "IDirectDrawSurface::GetLOD"),
    };

    global_ddraw.lpVtbl = &ddraw_vtbl;
    global_primary_surface.lpVtbl = &surface_vtbl;
    global_clipper.lpVtbl = &clipper_vtbl;

    const builtin_module = "DDRAW.dll";
    try environment.addBuiltinExportComptime(builtin_module, "DirectDrawCreate", stub_DirectDrawCreate);
    try environment.addBuiltinExportComptime(builtin_module, "DirectDrawCreateEx", stub_DirectDrawCreateEx);
    try environment.addBuiltinExportComptime(builtin_module, "DirectDrawEnumerateExA", stub_DirectDrawEnumerateExA);

    environment.addBuiltinVtableComptime(IDirectDrawVtbl, &ddraw_vtbl);
    environment.addBuiltinVtableComptime(IDirectDrawSurfaceVtbl, &surface_vtbl);
    environment.addBuiltinVtableComptime(IDirectDrawClipperVtbl, &clipper_vtbl);

    d3d7.init();
    d3d7.registerVtables(environment);
}

/// DirectDrawCreate — creates an instance of a DirectDraw object.
/// Implementation status: Partially implemented (returns global instance)
fn stub_DirectDrawCreate(lpGUID: usize, lplpDD: *?*IDirectDraw, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpGUID;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("DDRAW: DirectDrawCreate()\n", .{});

    lplpDD.* = &global_ddraw;
    return w32.DD_OK;
}

/// DirectDrawCreateEx — creates an instance of a DirectDraw object that supports the IDirectDraw7 interface.
/// Implementation status: Partially implemented (returns global instance)
fn stub_DirectDrawCreateEx(lpGUID: usize, lplpDD: *?*anyopaque, iid: usize, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpGUID;
    _ = iid;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("DDRAW: DirectDrawCreateEx()\n", .{});
    lplpDD.* = @ptrCast(&global_ddraw);
    return w32.DD_OK;
}

/// DirectDrawEnumerateExA — enumerates all DirectDraw devices.
/// Implementation status: Partially implemented (calls back once with the primary display driver)
fn stub_DirectDrawEnumerateExA(lpCallback: usize, lpContext: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    if (trace.enable_tracing) trace.print("DDRAW: DirectDrawEnumerateExA()\n", .{});
    if (lpCallback != 0) {
        // Call back once with NULL GUID = primary display device
        // Must pass valid string pointers — the game's callback reads them
        const cb = @as(*const fn (usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) i32, @ptrFromInt(lpCallback));
        _ = cb(0, @intFromPtr("Primary Display Driver\x00".ptr), @intFromPtr("display\x00".ptr), lpContext, 0);
    }
    return w32.DD_OK;
}

test "SetDisplayMode rejects an oversized guest mode, keeping the old mode" {
    const saved_w = display_surface.width;
    const saved_h = display_surface.height;
    const saved_bpp = display_surface.bpp;
    defer {
        display_surface.width = saved_w;
        display_surface.height = saved_h;
        display_surface.bpp = saved_bpp;
    }
    try std.testing.expectEqual(@as(i32, w32.DDERR_INVALIDPARAMS), ddraw_SetDisplayMode(&global_ddraw, 65536, 65536, 32, 0, 0));
    try std.testing.expectEqual(saved_w, display_surface.width);
    try std.testing.expectEqual(saved_h, display_surface.height);
    try std.testing.expectEqual(saved_bpp, display_surface.bpp);
}

test "getOrAllocSurfaceBuffer: zero-size viewport allocates nothing" {
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    const saved_count = sbuf_count;
    defer {
        renderer.setFrameWidth(saved_w);
        renderer.setFrameHeight(saved_h);
        sbuf_count = saved_count;
    }
    renderer.setFrameWidth(0);
    renderer.setFrameHeight(0);
    try std.testing.expect(getOrAllocSurfaceBuffer(0xDEAD0001) == null);
    try std.testing.expectEqual(saved_count, sbuf_count);
}

const testing = std.testing;

test "pushSurfaceFrameFrom scaled path matches division form byte for byte" {
    const saved_fb = renderer.global_framebuf;
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    const saved_set = renderer.resolutionIsSet();
    const saved_bpp = display_surface.bpp;
    defer {
        renderer.global_framebuf = saved_fb;
        renderer.setFrameWidth(saved_w);
        renderer.setFrameHeight(saved_h);
        renderer.setResolutionIsSet(saved_set);
        display_surface.bpp = saved_bpp;
    }
    const cases = [_]struct { vw: u32, vh: u32, w: u32, h: u32 }{
        .{ .vw = 1, .vh = 1, .w = 1, .h = 1 },
        .{ .vw = 4, .vh = 2, .w = 2, .h = 1 },
        .{ .vw = 2, .vh = 3, .w = 5, .h = 2 },
        .{ .vw = 7, .vh = 5, .w = 3, .h = 4 },
        .{ .vw = 3, .vh = 3, .w = 3, .h = 3 },
    };
    renderer.setResolutionIsSet(false);
    for (cases) |c| {
        for ([_]u32{ 16, 32 }) |mode_bpp| {
            display_surface.bpp = mode_bpp;
            const bytes_per_px: usize = if (mode_bpp == 16) 2 else 4;
            const src_len = @as(usize, c.w) * c.h * bytes_per_px;
            var src: [1024]u8 = undefined;
            for (0..src_len) |i| src[i] = @truncate(i * 37 + 11);
            var fb: [1024]u8 = @splat(0xEE);
            renderer.global_framebuf = fb[0 .. @as(usize, c.vw) * c.vh * 4];
            renderer.setFrameWidth(c.vw);
            renderer.setFrameHeight(c.vh);
            pushSurfaceFrameFrom(src[0..].ptr, c.w, c.h, src_len);
            for (0..@as(usize, c.vh)) |dy| {
                for (0..@as(usize, c.vw)) |dx| {
                    const sx = (dx * @as(usize, c.w)) / @as(usize, c.vw);
                    const sy = (dy * @as(usize, c.h)) / @as(usize, c.vh);
                    const si = sy * @as(usize, c.w) + sx;
                    const di = dy * @as(usize, c.vw) + dx;
                    var want: [4]u8 = undefined;
                    if (mode_bpp == 16) {
                        const rgb565 = std.mem.readInt(u16, src[si * 2 ..][0..2], .little);
                        const r5: u32 = rgb565 >> 11;
                        const g6: u32 = (rgb565 >> 5) & 0x3F;
                        const b5: u32 = rgb565 & 0x1F;
                        want = .{ @truncate((b5 << 3) | (b5 >> 2)), @truncate((g6 << 2) | (g6 >> 4)), @truncate((r5 << 3) | (r5 >> 2)), 255 };
                    } else {
                        want = .{ src[si * 4 + 0], src[si * 4 + 1], src[si * 4 + 2], 255 };
                    }
                    try testing.expectEqualSlices(u8, &want, fb[di * 4 ..][0..4]);
                }
            }
        }
    }
}

test "pushSurfaceFrameFrom scaled path: odd sizes, fewer rows than dst, noise-filled dst" {
    // The byte-for-byte test above uses 5 sizes; this extends to odd/prime
    // ratios both directions and dest sizes the old cases omit, with dst
    // pre-filled so an unstepped row/column shows. Reference = division form.
    const saved_fb = renderer.global_framebuf;
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    const saved_set = renderer.resolutionIsSet();
    const saved_bpp = display_surface.bpp;
    defer {
        renderer.global_framebuf = saved_fb;
        renderer.setFrameWidth(saved_w);
        renderer.setFrameHeight(saved_h);
        renderer.setResolutionIsSet(saved_set);
        display_surface.bpp = saved_bpp;
    }
    renderer.setResolutionIsSet(false);
    const cases = [_]struct { vw: u32, vh: u32, w: u32, h: u32 }{
        .{ .vw = 2, .vh = 2, .w = 7, .h = 5 },
        .{ .vw = 9, .vh = 7, .w = 2, .h = 3 },
        .{ .vw = 11, .vh = 4, .w = 11, .h = 4 },
        .{ .vw = 13, .vh = 11, .w = 1, .h = 1 },
        .{ .vw = 3, .vh = 17, .w = 17, .h = 3 },
        .{ .vw = 5, .vh = 1, .w = 3, .h = 9 },
        .{ .vw = 1, .vh = 5, .w = 9, .h = 3 },
    };
    for (cases) |c| {
        for ([_]u32{ 16, 32 }) |mode_bpp| {
            display_surface.bpp = mode_bpp;
            const bpp_bytes: usize = if (mode_bpp == 16) 2 else 4;
            const src_len = @as(usize, c.w) * c.h * bpp_bytes;
            var src: [2048]u8 = undefined;
            for (0..src_len) |i| src[i] = @truncate(i * 53 + 7);
            var fb: [2048]u8 = @splat(0xEE);
            renderer.global_framebuf = fb[0 .. @as(usize, c.vw) * c.vh * 4];
            renderer.setFrameWidth(c.vw);
            renderer.setFrameHeight(c.vh);
            pushSurfaceFrameFrom(src[0..].ptr, c.w, c.h, src_len);
            for (0..@as(usize, c.vh)) |dy| {
                for (0..@as(usize, c.vw)) |dx| {
                    const sx = (dx * @as(usize, c.w)) / @as(usize, c.vw);
                    const sy = (dy * @as(usize, c.h)) / @as(usize, c.vh);
                    const si = sy * @as(usize, c.w) + sx;
                    const di = dy * @as(usize, c.vw) + dx;
                    var want: [4]u8 = undefined;
                    if (mode_bpp == 16) {
                        const rgb565 = std.mem.readInt(u16, src[si * 2 ..][0..2], .little);
                        const r5: u32 = rgb565 >> 11;
                        const g6: u32 = (rgb565 >> 5) & 0x3F;
                        const b5: u32 = rgb565 & 0x1F;
                        want = .{ @truncate((b5 << 3) | (b5 >> 2)), @truncate((g6 << 2) | (g6 >> 4)), @truncate((r5 << 3) | (r5 >> 2)), 255 };
                    } else {
                        want = .{ src[si * 4 + 0], src[si * 4 + 1], src[si * 4 + 2], 255 };
                    }
                    try testing.expectEqualSlices(u8, &want, fb[di * 4 ..][0..4]);
                }
            }
        }
    }
}

test "SetDisplayMode rejects zero and oversized modes, keeps the old mode" {
    const ow = display_surface.width;
    const oh = display_surface.height;
    const ob = display_surface.bpp;
    defer {
        display_surface.width = ow;
        display_surface.height = oh;
        display_surface.bpp = ob;
    }
    display_surface.width = 640;
    display_surface.height = 480;
    display_surface.bpp = 32;
    var dd: IDirectDraw = undefined;
    try testing.expect(ddraw_SetDisplayMode(&dd, 0, 480, 32, 0, 0) != 0);
    try testing.expectEqual(@as(u32, 640), display_surface.width);
    try testing.expect(ddraw_SetDisplayMode(&dd, 640, 0, 32, 0, 0) != 0);
    try testing.expect(ddraw_SetDisplayMode(&dd, 65535, 65535, 32, 0, 0) != 0);
    try testing.expectEqual(@as(u32, 640), display_surface.width);
    try testing.expectEqual(@as(i32, 0), ddraw_SetDisplayMode(&dd, 800, 600, 32, 0, 0));
    try testing.expectEqual(@as(u32, 800), display_surface.width);
}
