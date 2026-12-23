//! DirectDraw (DDRAW.dll) implementation.
//!
//! This module provides the DirectDraw and DirectDraw7 COM interfaces,
//! as well as surface and clipper management. It uses the renderer
//! abstraction for pixel presentation.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const renderer = @import("../gui/renderer.zig");
const w32 = @import("constants.zig");
const w32cc = @import("../calling_convention.zig");
const d3d7 = @import("d3d7/d3d7.zig");
const display_surface = @import("display_surface.zig");
const noop = @import("com.zig").noop;
const method = @import("com.zig").method;
const callGuest = @import("com.zig").callGuest;
const runtime = @import("../runtime.zig");
const shared = @import("shared.zig");
const gdi = @import("gdi32/state.zig");
const View = @import("gdi32/surface.zig").Surface;
const Format = @import("gdi32/surface.zig").Format;
const blit = @import("gdi32/surface.zig").blit;
const framebuffer = @import("gdi32/surface.zig").framebuffer;
const BlitMode = @import("gdi32/surface.zig").BlitMode;
const Axis = @import("gdi32/surface.zig").Axis;

/// An error of ddraw.h: MAKE_DDHRESULT(code).
fn ddError(comptime code: u16) i32 {
    return @bitCast(@as(u32, 0x88760000) | code);
}
const DDERR_INVALIDRECT = ddError(150);
const DDERR_NOCOLORKEY = ddError(215);
const DDERR_NOTFOUND = ddError(255);
const DDERR_OUTOFVIDEOMEMORY = ddError(380);
const DDERR_NOTFLIPPABLE = ddError(582);
const DDERR_NOCLIPLIST = ddError(205);
const DDERR_VERTICALBLANKINPROGRESS = ddError(537);
const DDERR_NOCLIPPERATTACHED = ddError(568);
const DDERR_NOPALETTEATTACHED = ddError(572);
const DDERR_NOTAOVERLAYSURFACE = ddError(580);
const DDERR_UNSUPPORTEDMODE = ddError(590);
const DDERR_CANTDUPLICATE = ddError(583);
const DDERR_INVALIDPIXELFORMAT = ddError(145);
const DDERR_ALREADYINITIALIZED = ddError(5);
const DDERR_UNSUPPORTED: i32 = @bitCast(@as(u32, 0x80004001));
const DDERR_OUTOFMEMORY: i32 = @bitCast(@as(u32, 0x8007000E));

// --- COM VTables ---

/// DirectDraw COM object.
const IDirectDraw = extern struct {
    lpVtbl: *const IDirectDrawVtbl,
};

/// DirectDraw surface COM object. All zero is a free slot of the pool.
const IDirectDrawSurface = extern struct {
    lpVtbl: ?*const IDirectDrawSurfaceVtbl = null,
    /// 0 for a free slot.
    refs: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    caps: u32 = 0,
    /// Whether the guest holds the primary's pixels.
    locked: bool = false,
    has_src_key: bool = false,
    has_clipper: bool = false,
    /// DDCKEY_SRCBLT, as a pixel of the display mode.
    src_key: u32 = 0,
    /// `size` bytes, allocated on first use. Those of the primary are the copy
    /// of the screen that Lock hands out.
    pixels: ?[*]u8 = null,
    size: usize = 0,
    /// The back buffer of a flipping chain. This surface holds a reference.
    attached: ?*IDirectDrawSurface = null,
    /// Set by the guest. This surface holds a reference.
    palette: ?*IDirectDrawPalette = null,
    /// From GetDC until ReleaseDC, and the bitmap selected into it.
    dc: usize = 0,
    bitmap: usize = 0,
};

/// DirectDraw palette COM object. All zero is a free slot of the pool.
const IDirectDrawPalette = extern struct {
    lpVtbl: ?*const IDirectDrawPaletteVtbl = null,
    /// 0 for a free slot.
    refs: u32 = 0,
    caps: u32 = 0,
    /// RGBQUADs, as the color table of a DIB. The top byte is the guest's peFlags.
    colors: [256]u32 = @splat(0),

    fn store(self: *IDirectDrawPalette, first: u32, count: u32, entries: usize) void {
        for (self.colors[first..][0..count], @as([*]align(1) const u32, @ptrFromInt(entries))) |*color, entry| color.* = swapRedBlue(entry);
        // The desktop keeps black and white unless the guest asks for all.
        if (self.caps & DDPCAPS_ALLOW256 != 0) return;
        self.colors[0] = 0;
        self.colors[255] = 0xFFFFFF;
    }
};

/// IDirectDrawPalette vtable.
const IDirectDrawPaletteVtbl = extern struct {
    QueryInterface: u32,
    AddRef: u32,
    Release: u32,
    GetCaps: u32,
    GetEntries: u32,
    Initialize: u32,
    SetEntries: u32,
};

/// IDirectDraw7 vtable (superset of IDirectDraw — 30 entries).
/// All `usize` entries are filled with @intFromPtr(&ddraw_Dummy) at init
/// to prevent EIP=0 crashes when the game calls unimplemented methods.
const IDirectDrawVtbl = extern struct {
    QueryInterface: u32,
    AddRef: u32,
    Release: u32,
    Compact: u32,
    CreateClipper: u32,
    CreatePalette: u32,
    CreateSurface: u32,
    DuplicateSurface: u32,
    EnumDisplayModes: u32,
    EnumSurfaces: u32,
    FlipToGDISurface: u32,
    GetCaps: u32,
    GetDisplayMode: u32,
    GetFourCCCodes: u32,
    GetGDISurface: u32,
    GetMonitorFrequency: u32,
    GetScanLine: u32,
    GetVerticalBlankStatus: u32,
    Initialize: u32,
    RestoreDisplayMode: u32,
    SetCooperativeLevel: u32,
    SetDisplayMode: u32,
    WaitForVerticalBlank: u32,
    // IDirectDraw7 additions (indices 23-29):
    GetAvailableVidMem: u32,
    GetSurfaceFromDC: u32,
    RestoreAllSurfaces: u32,
    TestCooperativeLevel: u32,
    GetDeviceIdentifier: u32,
    StartModeTest: u32,
    EvaluateMode: u32,
};

/// DirectDraw clipper COM object.
const IDirectDrawClipper = extern struct {
    lpVtbl: *const IDirectDrawClipperVtbl,
};

/// IDirectDrawClipper vtable.
const IDirectDrawClipperVtbl = extern struct {
    QueryInterface: u32,
    AddRef: u32,
    Release: u32,
    GetClipList: u32,
    GetHWnd: u32,
    Initialize: u32,
    IsClipListChanged: u32,
    SetClipList: u32,
    SetHWnd: u32,
};

/// IDirectDrawSurface7 vtable (superset of IDirectDrawSurface — 40+ entries).
const IDirectDrawSurfaceVtbl = extern struct {
    QueryInterface: u32,
    AddRef: u32,
    Release: u32,
    AddAttachedSurface: u32,
    AddOverlayDirtyRect: u32,
    Blt: u32,
    BltBatch: u32,
    BltFast: u32,
    DeleteAttachedSurface: u32,
    EnumAttachedSurfaces: u32,
    EnumOverlayZOrders: u32,
    Flip: u32,
    GetAttachedSurface: u32,
    GetBltStatus: u32,
    GetCaps: u32,
    GetClipper: u32,
    GetColorKey: u32,
    GetDC: u32,
    GetFlipStatus: u32,
    GetOverlayPosition: u32,
    GetPalette: u32,
    GetPixelFormat: u32,
    GetSurfaceDesc: u32,
    Initialize: u32,
    IsLost: u32,
    Lock: u32,
    ReleaseDC: u32,
    Restore: u32,
    SetClipper: u32,
    SetColorKey: u32,
    SetOverlayPosition: u32,
    SetPalette: u32,
    Unlock: u32,
    UpdateOverlay: u32,
    UpdateOverlayDisplay: u32,
    UpdateOverlayZOrder: u32,
    // IDirectDrawSurface7 additions:
    GetDDInterface: u32,
    PageLock: u32,
    PageUnlock: u32,
    SetSurfaceDesc: u32,
    SetPrivateData: u32,
    GetPrivateData: u32,
    FreePrivateData: u32,
    GetUniquenessValue: u32,
    ChangeUniquenessValue: u32,
    SetPriority: u32,
    GetPriority: u32,
    SetLOD: u32,
    GetLOD: u32,
};

// --- Instances ---

var global_ddraw: IDirectDraw = undefined;
/// The same as IDirectDraw, whose SetDisplayMode has two arguments less.
var global_ddraw1: IDirectDraw = undefined;
var global_primary_surface: IDirectDrawSurface = .{};
var global_clipper: IDirectDrawClipper = undefined;

/// Windows bounds the number of surfaces by memory alone.
var surface_pool: [2048]IDirectDrawSurface = @splat(.{});
/// Slots below this one have been in use.
var surface_count: usize = 0;

var palette_pool: [256]IDirectDrawPalette = @splat(.{});

/// Whether the guest took the whole screen, so that primary coordinates are
/// those of the framebuffer.
var exclusive: bool = false;

/// Guards the surface and palette pools, the references and the pixel allocations. Guest
/// threads create, flip and release surfaces concurrently. Pixels are copied
/// outside it.
var ddraw_mutex: runtime.Mutex = .{};

/// Claims a slot with one reference for a surface of the given size, or null
/// when all are taken. Caller holds ddraw_mutex.
fn claimSurfaceLocked(w: u32, h: u32) ?*IDirectDrawSurface {
    const surface = for (surface_pool[0..surface_count]) |*slot| {
        if (slot.refs == 0) break slot;
    } else blk: {
        if (surface_count == surface_pool.len) return null;
        surface_count += 1;
        break :blk &surface_pool[surface_count - 1];
    };
    surface.* = .{ .lpVtbl = &surface_vtbl, .refs = 1, .width = w, .height = h };
    return surface;
}

/// The surface at a guest address, or null for anything else.
fn findSurface(address: usize) ?*IDirectDrawSurface {
    if (address == @intFromPtr(&global_primary_surface)) return &global_primary_surface;
    const offset = address -% @intFromPtr(&surface_pool);
    if (offset >= @sizeOf(@TypeOf(surface_pool)) or offset % @sizeOf(IDirectDrawSurface) != 0) return null;
    const surface = &surface_pool[offset / @sizeOf(IDirectDrawSurface)];
    return if (surface.refs != 0) surface else null;
}

fn surface_AddRef(this: *IDirectDrawSurface) callconv(w32cc.WINAPI) u32 {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    this.refs += 1;
    return this.refs;
}

/// Drops a reference; the last one frees the pixels, the slot and the surface's
/// own reference to its back buffer.
/// Implementation status: Fully implemented
fn surface_Release(this: *IDirectDrawSurface) callconv(w32cc.WINAPI) u32 {
    ddraw_mutex.lock();
    if (this.refs > 1) {
        defer ddraw_mutex.unlock();
        this.refs -= 1;
        return this.refs;
    }
    const last = this.*;
    this.* = .{ .lpVtbl = last.lpVtbl };
    ddraw_mutex.unlock();
    if (render_target == this) render_target = null;
    if (last.dc != 0) dropDc(last.dc, last.bitmap);
    if (last.pixels) |pixels| shared.raw_free(pixels);
    if (last.attached) |back| _ = surface_Release(back);
    if (last.palette) |palette| _ = palette_Release(palette);
    return 0;
}

const DDPCAPS_8BIT = 4;
const DDPCAPS_ALLOW256 = 0x40;

/// IDirectDraw::CreatePalette — a palette for 8bpp surfaces.
/// Implementation status: Partially implemented (no smaller palettes, as there are no such surfaces)
fn ddraw_CreatePalette(_: *IDirectDraw, flags: u32, entries: usize, out: *?*IDirectDrawPalette, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::CreatePalette(flags=0x{x})\n", .{flags});
    out.* = null;
    if (entries == 0) return w32.DDERR_INVALIDPARAMS;
    if (flags & DDPCAPS_8BIT == 0) return DDERR_UNSUPPORTED;
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    const palette = for (&palette_pool) |*slot| {
        if (slot.refs == 0) break slot;
    } else return DDERR_OUTOFMEMORY;
    palette.* = .{ .lpVtbl = &palette_vtbl, .refs = 1, .caps = flags };
    palette.store(0, 256, entries);
    out.* = palette;
    return w32.DD_OK;
}

fn palette_AddRef(this: *IDirectDrawPalette) callconv(w32cc.WINAPI) u32 {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    this.refs += 1;
    return this.refs;
}

fn palette_Release(this: *IDirectDrawPalette) callconv(w32cc.WINAPI) u32 {
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    this.refs -|= 1;
    return this.refs;
}

fn palette_GetCaps(this: *IDirectDrawPalette, out: *align(1) u32) callconv(w32cc.WINAPI) i32 {
    const DDPCAPS_PRIMARYSURFACE = 0x10;
    out.* = this.caps | @as(u32, if (global_primary_surface.palette == this) DDPCAPS_PRIMARYSURFACE else 0);
    return w32.DD_OK;
}

/// Between a PALETTEENTRY and an RGBQUAD, whose red and blue change places.
fn swapRedBlue(color: u32) u32 {
    return (color & 0xFF00FF00) | (color >> 16 & 0xFF) | (color & 0xFF) << 16;
}

fn palette_GetEntries(this: *IDirectDrawPalette, _: u32, first: u32, count: u32, entries: usize) callconv(w32cc.WINAPI) i32 {
    if (entries == 0 or first > 256 or count > 256 - first) return w32.DDERR_INVALIDPARAMS;
    for (this.colors[first..][0..count], @as([*]align(1) u32, @ptrFromInt(entries))) |color, *entry| entry.* = swapRedBlue(color);
    return w32.DD_OK;
}

/// IDirectDrawPalette::SetEntries — changes colors, on the screen too.
/// Implementation status: Fully implemented
fn palette_SetEntries(this: *IDirectDrawPalette, _: u32, first: u32, count: u32, entries: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawPalette::SetEntries({d}, {d})\n", .{ first, count });
    if (entries == 0 or first > 256 or count > 256 - first) return w32.DDERR_INVALIDPARAMS;
    this.store(first, count, entries);
    if (global_primary_surface.palette == this) paletteChanged();
    return w32.DD_OK;
}

/// Shows the primary in its new colors. A guest that fades between two Sleeps
/// sees every step, and one that also flips is not paced twice per frame.
fn paletteChanged() void {
    if (display_surface.bpp != 8) return;
    screenChanged(renderer.frameIsDue());
}

/// IDirectDrawSurface::SetPalette — attaches a palette, or none.
/// Implementation status: Partially implemented (all surfaces show and copy in the primary's colors)
fn surface_SetPalette(this: *IDirectDrawSurface, address: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::SetPalette(this=0x{x} palette=0x{x})\n", .{ @intFromPtr(this), address });
    if (display_surface.bpp != 8) return DDERR_INVALIDPIXELFORMAT;
    const palette: ?*IDirectDrawPalette = if (address == 0) null else for (&palette_pool) |*slot| {
        if (@intFromPtr(slot) == address and slot.refs != 0) break slot;
    } else return w32.DDERR_INVALIDPARAMS;
    if (palette) |new| _ = palette_AddRef(new);
    const old = this.palette;
    this.palette = palette;
    if (old) |last| _ = palette_Release(last);
    if (this == &global_primary_surface) paletteChanged();
    return w32.DD_OK;
}

fn surface_GetPalette(this: *IDirectDrawSurface, out: *?*IDirectDrawPalette) callconv(w32cc.WINAPI) i32 {
    out.* = this.palette;
    _ = palette_AddRef(this.palette orelse return DDERR_NOPALETTEATTACHED);
    return w32.DD_OK;
}

/// Color table of an 8bpp surface: its own, else the one of the screen.
fn colorsOf(surface: *const IDirectDrawSurface) [*]align(1) const u32 {
    const palette = surface.palette orelse global_primary_surface.palette orelse return Format.index8.defaultPalette();
    return &palette.colors;
}

/// Where a Direct3D 7 device draws, set by the guest. The rasterizer works in
/// `display_surface.buffer` instead, at 32bpp whatever the mode is.
var render_target: ?*IDirectDrawSurface = null;
/// Whether that buffer, and not the target, has the newest pixels.
var rendering: bool = false;

fn renderView() View {
    return (View{ .buf = display_surface.buffer, .w = renderer.frameWidth(), .h = renderer.frameHeight(), .is_screen = false }).clamped();
}

pub fn setRenderTarget(address: usize) i32 {
    const target = findSurface(address) orelse return w32.DDERR_INVALIDPARAMS;
    endRender();
    render_target = target;
    return w32.DD_OK;
}

/// The render target with a new reference, or null.
pub fn getRenderTarget() ?*anyopaque {
    const target = render_target orelse return null;
    _ = surface_AddRef(target);
    return target;
}

/// Before the rasterizer draws: gives it the pixels of the target.
pub fn beginRender() void {
    if (rendering) return;
    const target = render_target orelse return;
    const pixels = viewOf(target) orelse return;
    copyUnscaled(&renderView(), &pixels);
    rendering = true;
}

/// Before anything else uses the target: gives it the rasterizer's pixels.
fn endRender() void {
    if (!rendering) return;
    rendering = false;
    const pixels = viewOf(render_target orelse return) orelse return;
    copyUnscaled(&pixels, &renderView());
}

fn copyUnscaled(dest: *const View, source: *const View) void {
    _ = blit(dest, source, .unscaled(0, 0, source.w), .unscaled(0, 0, source.h), .{ .keep_alpha = true });
}

/// EndScene: shows the frame if it was drawn on the primary. That of any other
/// surface shows when the guest flips or blits it.
pub fn endScene() void {
    // A run without a GUI has no framebuffer to present to.
    if (renderer.global_framebuf.len == 0) return;
    const target = render_target orelse {
        copyUnscaled(&framebuffer(), &renderView());
        return renderer.presentFrame();
    };
    if (target != &global_primary_surface) return;
    endRender();
    screenChanged(true);
}

/// The primary covers the framebuffer.
fn getSurfaceDims(surface: *const IDirectDrawSurface) struct { w: u32, h: u32 } {
    if (surface == &global_primary_surface) return .{ .w = renderer.frameWidth(), .h = renderer.frameHeight() };
    return .{ .w = surface.width, .h = surface.height };
}

/// Pixels of a surface in the format of the display mode, or null without memory
/// or, for the primary, without a window. The guest and GDI read them as a
/// top-down DIB.
fn memoryView(surface: *IDirectDrawSurface) ?View {
    if (surface == render_target) endRender();
    const dims = getSurfaceDims(surface);
    // Room for 32bpp whatever the mode, which can change under the surface.
    const size = @as(usize, dims.w) * dims.h * 4;
    if (size == 0) return null;
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    // The primary grows with the window.
    if (surface.size < size) {
        if (surface.pixels) |pixels| shared.raw_free(pixels);
        surface.pixels = null;
        surface.size = 0;
        const pixels = @import("com.zig").allocLockable(size) orelse return null;
        @memset(pixels, 0);
        surface.pixels = pixels.ptr;
        surface.size = size;
        if (trace.enable_tracing) trace.print("DDRAW: Allocated surface buffer for 0x{x} ({d}x{d}) buf=0x{x}\n", .{ @intFromPtr(surface), dims.w, dims.h, @intFromPtr(pixels.ptr) });
    }
    return .{
        .buf = surface.pixels.?[0..surface.size],
        .w = dims.w,
        .h = dims.h,
        .is_screen = false,
        .format = switch (display_surface.bpp) {
            8 => .index8,
            16 => .rgb565,
            else => .bgr32,
        },
        // The same for all, so that a copy between them keeps the indices.
        .palette = colorsOf(&global_primary_surface),
    };
}

/// What drawing on a surface changes: its pixels, or the screen for the primary.
/// The screen has no indices, so an 8bpp primary keeps them in its pixels, which
/// `updateFramebuffer` converts.
fn viewOf(surface: *IDirectDrawSurface) ?View {
    if (surface != &global_primary_surface or display_surface.bpp == 8) return memoryView(surface);
    if (surface == render_target) endRender();
    return framebuffer();
}

/// Bits per pixel of the surfaces.
fn surfaceDepth() u16 {
    return switch (display_surface.bpp) {
        8, 16 => |bpp| @intCast(bpp),
        else => 32,
    };
}

fn pitchOf(width: u32) u32 {
    return @intCast(gdi.dibRowStride(width, surfaceDepth()));
}

/// Part of a surface.
const Area = struct {
    x: i64,
    y: i64,
    w: i64,
    h: i64,

    /// The area of a guest RECT in the surface's pixels, or all of it without
    /// one. Null for an empty rectangle.
    fn of(rect: usize, surface: *const IDirectDrawSurface) ?Area {
        const dims = getSurfaceDims(surface);
        if (rect == 0) return .{ .x = 0, .y = 0, .w = dims.w, .h = dims.h };
        const left: i64, const top: i64, const right: i64, const bottom: i64 = @as(*align(1) const [4]i32, @ptrFromInt(rect)).*;
        if (right <= left or bottom <= top) return null;
        const origin = originOf(surface);
        return .{ .x = left - origin[0], .y = top - origin[1], .w = right - left, .h = bottom - top };
    }

    fn covers(self: Area, view: *const View) bool {
        return self.x <= 0 and self.y <= 0 and self.x + self.w >= view.w and self.y + self.h >= view.h;
    }
};

/// Where the framebuffer lies on the primary. A window's guest names positions on
/// the screen, and the framebuffer is the window's client area.
fn originOf(surface: *const IDirectDrawSurface) [2]i32 {
    if (surface != &global_primary_surface or exclusive) return .{ 0, 0 };
    const user32 = @import("user32/state.zig");
    const frame = user32.calcFrameAdjustments(user32.getWindowStyle(), user32.getWindowHasMenu(), user32.getWindowExStyle());
    return .{ user32.getWindowX() + frame.left, user32.getWindowY() + frame.top };
}

/// Whether an 8bpp primary changed since the framebuffer got its colors.
var indices_changed: std.atomic.Value(bool) = .init(false);

/// Makes a change of the primary visible: at once when it is a `frame` the guest
/// presents, else with the next message, as for GDI.
fn screenChanged(frame: bool) void {
    if (display_surface.bpp == 8) indices_changed.store(true, .release);
    if (frame) renderer.presentFrame() else renderer.markScreenDirty();
}

/// Before a frame is shown: converts an 8bpp primary.
fn updateFramebuffer() void {
    if (display_surface.bpp != 8 or !indices_changed.swap(false, .acq_rel)) return;
    const primary = memoryView(&global_primary_surface) orelse return;
    copyUnscaled(&framebuffer(), &primary);
}

/// What GDI draws on in an 8bpp mode. The framebuffer until the primary has colors.
fn indexedScreen() ?View {
    const primary = &global_primary_surface;
    if (display_surface.bpp != 8 or primary.refs == 0 or (primary.palette == null and primary.dc == 0)) return null;
    var view = memoryView(primary) orelse return null;
    view.is_screen = true;
    view.palette = colorsOf(primary);
    indices_changed.store(true, .release);
    return view;
}

/// Draws `from` of `source` on `to` of `this`, without the pixels of `key`.
fn copyArea(this: *IDirectDrawSurface, to: Area, source: *IDirectDrawSurface, from: Area, mode_: BlitMode, key: ?u32) i32 {
    var mode = mode_;
    mode.key = key;
    mode.keep_alpha = true;
    const dest = viewOf(this) orelse return DDERR_OUTOFMEMORY;
    const src = viewOf(source) orelse return DDERR_OUTOFMEMORY;
    const drew = blit(
        &dest,
        &src,
        .{ .dst = to.x, .dst_len = to.w, .src = from.x, .src_len = from.w },
        .{ .dst = to.y, .dst_len = to.h, .src = from.y, .src_len = from.h },
        mode,
    );
    if (drew and this == &global_primary_surface) screenChanged(to.covers(&dest));
    return w32.DD_OK;
}

/// IDirectDrawSurface::BltFast — unscaled copy to (dwX, dwY) on this surface.
/// Implementation status: Partially implemented (clips; no destination color key)
fn surface_BltFast(this: *IDirectDrawSurface, dwX: i32, dwY: i32, lpDDSrcSurface: usize, lpSrcRect: usize, dwTrans: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::BltFast(dst=0x{x} x={d} y={d} src=0x{x})\n", .{ @intFromPtr(this), dwX, dwY, lpDDSrcSurface });
    const source = findSurface(lpDDSrcSurface) orelse return w32.DDERR_INVALIDPARAMS;
    const from = Area.of(lpSrcRect, source) orelse return DDERR_INVALIDRECT;
    const DDBLTFAST_SRCCOLORKEY = 1;
    var key: ?u32 = null;
    if (dwTrans & DDBLTFAST_SRCCOLORKEY != 0) {
        if (!source.has_src_key) return DDERR_NOCOLORKEY;
        key = source.src_key;
    }
    const origin = originOf(this);
    return copyArea(this, .{ .x = @as(i64, dwX) - origin[0], .y = @as(i64, dwY) - origin[1], .w = from.w, .h = from.h }, source, from, .{}, key);
}

// --- Implementations ---

/// IDirectDraw::QueryInterface — queries the object for a specific interface.
/// Implementation status: Partially implemented (supports IDirect3D3 and IDirect3D7)
fn ddraw_QueryInterface(this: *anyopaque, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    if (riid != 0) {
        const first_dword = @as(*align(1) const u32, @ptrFromInt(riid)).*;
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
        if (first_dword == 0x6C14DB80) { // IID_IDirectDraw
            ppvObj.* = @ptrCast(&global_ddraw1);
            return w32.S_OK;
        }
        if (first_dword == 0xB3A6F3E0 or // IID_IDirectDraw2
            first_dword == 0x9C59509A or // IID_IDirectDraw4
            first_dword == 0x15E65EC0) // IID_IDirectDraw7
        {
            ppvObj.* = @ptrCast(&global_ddraw);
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

    // For IUnknown and the versions of a surface, return self
    ppvObj.* = this;
    return w32.S_OK;
}

/// IUnknown::Release of the DirectDraw object and the clipper, which are static.
/// Implementation status: No-op fallback
fn ddraw_Release(_: *anyopaque) callconv(w32cc.WINAPI) u32 {
    return 0;
}

fn surface_QueryInterface(this: *IDirectDrawSurface, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    const result = ddraw_QueryInterface(this, riid, ppvObj);
    if (ppvObj.* == @as(*anyopaque, this)) _ = surface_AddRef(this);
    return result;
}

/// IDirectDraw::Dummy — placeholder for unimplemented methods.
/// Implementation status: Stub
fn ddraw_Dummy(this: *anyopaque) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy(this=0x{x})\n", .{@intFromPtr(this)});
    return w32.DD_OK;
}

// Dummy stubs for different argument counts (stdcall requires callee cleanup)

fn ddraw_Dum3(a: usize, b: usize, c: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy3(this=0x{x}, 0x{x}, 0x{x})\n", .{ a, b, c });
    return w32.DD_OK;
}

fn ddraw_Dum5(a: usize, b: usize, c: usize, d: usize, e: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: Dummy5(this=0x{x}, 0x{x}, 0x{x}, 0x{x}, 0x{x})\n", .{ a, b, c, d, e });
    return w32.DD_OK;
}

/// Vtable entry of a method that has the same answer for every caller, in the
/// output pointer that is its second argument.
fn answering(comptime answer: u32) u32 {
    return method(struct {
        fn func(_: usize, out: usize) callconv(w32cc.WINAPI) i32 {
            if (out == 0) return w32.DDERR_INVALIDPARAMS;
            @as(*align(1) u32, @ptrFromInt(out)).* = answer;
            return w32.DD_OK;
        }
    }.func);
}

/// Vtable entry of a method without an answer that the guest could use.
fn failing(comptime argc: usize, comptime result: i32) u32 {
    return @import("com.zig").failing(argc, @bitCast(result));
}

/// The refresh rate that EnumDisplayModes reports.
const refresh_hz = 60;

/// The line a display of the current mode draws now. The vertical blank is a
/// twentieth of the height more.
fn scanLine() u32 {
    const period = std.time.ns_per_s / refresh_hz;
    const elapsed: u64 = @intCast(@mod(runtime.monoNanoTimestamp(), period));
    return @intCast(elapsed * (display_surface.height + display_surface.height / 20 + 1) / period);
}

fn ddraw_GetScanLine(_: *IDirectDraw, out: *align(1) u32) callconv(w32cc.WINAPI) i32 {
    out.* = scanLine();
    return if (out.* < display_surface.height) w32.DD_OK else DDERR_VERTICALBLANKINPROGRESS;
}

fn ddraw_GetVerticalBlankStatus(_: *IDirectDraw, out: *align(1) u32) callconv(w32cc.WINAPI) i32 {
    out.* = @intFromBool(scanLine() >= display_surface.height);
    return w32.DD_OK;
}

/// IDirectDraw::WaitForVerticalBlank — shows what is drawn, and sleeps until the
/// next vertical blank begins or ends.
/// Implementation status: Partially implemented (no event)
fn ddraw_WaitForVerticalBlank(_: *IDirectDraw, flags: u32, _: usize) callconv(w32cc.WINAPI) i32 {
    const DDWAITVB_BLOCKBEGINEVENT = 2;
    const DDWAITVB_BLOCKEND = 4;
    if (flags & DDWAITVB_BLOCKBEGINEVENT != 0) return DDERR_UNSUPPORTED;
    renderer.flushScreenIfDirty();
    const period = std.time.ns_per_s / refresh_hz;
    // The blank is the last twentieth of the period.
    const end: u64 = if (flags & DDWAITVB_BLOCKEND != 0) period else period * 20 / 21;
    const elapsed: u64 = @intCast(@mod(runtime.monoNanoTimestamp(), period));
    runtime.pauseOrAdvance(if (elapsed < end) end - elapsed else end + period - elapsed);
    return w32.DD_OK;
}

/// What the guest hears of video memory: surfaces are bounded by their number.
const video_memory = 64 << 20;

/// IDirectDraw::GetCaps — the same for the driver and the emulation.
/// Implementation status: Partially implemented (without the raster operations)
fn ddraw_GetCaps(_: *IDirectDraw, driver: usize, emulation: usize) callconv(w32cc.WINAPI) i32 {
    if (driver == 0 and emulation == 0) return w32.DDERR_INVALIDPARAMS;
    const DDCAPS_3D = 1;
    const DDCAPS_BLT = 0x40;
    const DDCAPS_BLTSTRETCH = 0x200;
    const DDCAPS_PALETTE = 0x8000;
    const DDCAPS_COLORKEY = 0x400000;
    const DDCAPS_BLTCOLORFILL = 0x4000000;
    const DDCKEYCAPS_SRCBLT = 0x200;
    for ([_]usize{ driver, emulation }) |address| {
        if (address == 0) continue;
        // The guest names the size of its version of DDCAPS.
        const caps: [*]align(1) u32 = @ptrFromInt(address);
        const len = @min(caps[0], 380) / 4;
        if (len < 17) return w32.DDERR_INVALIDPARAMS;
        @memset(caps[1..len], 0);
        caps[1] = DDCAPS_3D | DDCAPS_BLT | DDCAPS_BLTSTRETCH | DDCAPS_PALETTE | DDCAPS_COLORKEY | DDCAPS_BLTCOLORFILL;
        caps[3] = DDCKEYCAPS_SRCBLT;
        caps[6] = DDPCAPS_8BIT | DDPCAPS_ALLOW256; // dwPalCaps
        caps[15] = video_memory; // dwVidMemTotal
        caps[16] = video_memory; // dwVidMemFree
    }
    return w32.DD_OK;
}

fn ddraw_GetAvailableVidMem(_: *IDirectDraw, _: usize, total: usize, free: usize) callconv(w32cc.WINAPI) i32 {
    for ([_]usize{ total, free }) |out| {
        if (out != 0) @as(*align(1) u32, @ptrFromInt(out)).* = video_memory;
    }
    return w32.DD_OK;
}

/// Without codes, as there are no FOURCC formats.
fn ddraw_GetFourCCCodes(_: *IDirectDraw, count: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (count == 0) return w32.DDERR_INVALIDPARAMS;
    @as(*align(1) u32, @ptrFromInt(count)).* = 0;
    return w32.DD_OK;
}

fn ddraw_GetGDISurface(_: *IDirectDraw, out: *?*IDirectDrawSurface) callconv(w32cc.WINAPI) i32 {
    out.* = null;
    if (global_primary_surface.refs == 0) return DDERR_NOTFOUND;
    _ = surface_AddRef(&global_primary_surface);
    out.* = &global_primary_surface;
    return w32.DD_OK;
}

fn ddraw_GetSurfaceFromDC(_: *IDirectDraw, dc: usize, out: *?*IDirectDrawSurface) callconv(w32cc.WINAPI) i32 {
    out.* = null;
    const surface = if (dc == 0)
        return DDERR_NOTFOUND
    else if (global_primary_surface.dc == dc)
        &global_primary_surface
    else for (surface_pool[0..surface_count]) |*slot| {
        if (slot.dc == dc) break slot;
    } else return DDERR_NOTFOUND;
    _ = surface_AddRef(surface);
    out.* = surface;
    return w32.DD_OK;
}

/// IDirectDraw7::GetDeviceIdentifier — a device that no guest has a workaround
/// for: only its names are set.
fn ddraw_GetDeviceIdentifier(_: *IDirectDraw, out: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    if (out == 0) return w32.DDERR_INVALIDPARAMS;
    const identifier: *[1068]u8 = @ptrFromInt(out); // DDDEVICEIDENTIFIER2 without its last field
    identifier.* = @splat(0);
    identifier[0..9].* = "zine.dll\x00".*; // szDriver
    identifier[512..][0..5].* = "zine\x00".*; // szDescription
    return w32.DD_OK;
}

fn surface_SetClipper(this: *IDirectDrawSurface, clipper: usize) callconv(w32cc.WINAPI) i32 {
    this.has_clipper = clipper != 0;
    return w32.DD_OK;
}

fn surface_GetClipper(this: *IDirectDrawSurface, out: *?*IDirectDrawClipper) callconv(w32cc.WINAPI) i32 {
    out.* = if (this.has_clipper) &global_clipper else null;
    return if (this.has_clipper) w32.DD_OK else DDERR_NOCLIPPERATTACHED;
}

fn surface_GetDDInterface(_: *IDirectDrawSurface, out: *?*IDirectDraw) callconv(w32cc.WINAPI) i32 {
    out.* = &global_ddraw;
    return w32.DD_OK;
}

/// The window of the clipper, which restricts nothing.
var clipper_window: usize = 0;

fn clipper_SetHWnd(_: *IDirectDrawClipper, _: u32, window: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawClipper::SetHWnd(0x{x})\n", .{window});
    clipper_window = window;
    return w32.DD_OK;
}

fn clipper_GetHWnd(_: *IDirectDrawClipper, out: *align(1) u32) callconv(w32cc.WINAPI) i32 {
    out.* = @truncate(clipper_window);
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
        if (@import("kernel32/state.zig").global_env != null) {
            display_surface.buffer = @import("com.zig").allocLockable(renderer.framebuf_bytes) orelse {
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
        const desc = @as(*align(1) w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc));
        flags = desc.dwFlags;
        if ((flags & w32.DDSD_WIDTH) != 0) w = desc.dwWidth;
        if ((flags & w32.DDSD_HEIGHT) != 0) h = desc.dwHeight;
        if ((flags & w32.DDSD_BACKBUFFERCOUNT) != 0) back_buffer_count = desc.dwBackBufferCount;
        if ((flags & w32.DDSD_CAPS) != 0) caps = desc.ddsCaps.dwCaps;
    }

    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::CreateSurface({d}x{d} flags=0x{x} caps=0x{x} bbcount={d} size={d})\n", .{ w, h, flags, caps, back_buffer_count, if (lpDDSurfaceDesc != 0) @as(*align(1) u32, @ptrFromInt(lpDDSurfaceDesc)).* else @as(u32, 0) });

    lplpDDSurface.* = null;
    if (w > 4096 or h > 4096) return w32.DDERR_INVALIDPARAMS;

    if (w > 0 and h > 0) {
        ddraw_mutex.lock();
        defer ddraw_mutex.unlock();
        const surface = claimSurfaceLocked(w, h) orelse return DDERR_OUTOFVIDEOMEMORY;
        surface.caps = caps;
        lplpDDSurface.* = surface;
    } else {
        // Primary surface (no explicit dimensions): one object, however often
        // it is created.
        const primary = &global_primary_surface;
        const DDSCAPS_PRIMARYSURFACE = 0x200;
        primary.caps = caps | DDSCAPS_PRIMARYSURFACE;

        // In fullscreen mode, set resolution and create implicit backbuffer
        const is_fullscreen = exclusive or display_surface.bpp != 32 or display_surface.width != 640 or display_surface.height != 480;
        const has_back_buffer = is_fullscreen or back_buffer_count > 0;
        if (has_back_buffer) renderer.setResolution(display_surface.width, display_surface.height);

        ddraw_mutex.lock();
        defer ddraw_mutex.unlock();
        if (has_back_buffer and primary.attached == null) {
            const back = claimSurfaceLocked(display_surface.width, display_surface.height) orelse return DDERR_OUTOFVIDEOMEMORY;
            const DDSCAPS_BACKBUFFER = 0x4;
            back.caps = DDSCAPS_BACKBUFFER;
            primary.attached = back;
        }
        primary.refs += 1;
        lplpDDSurface.* = primary;
    }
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
    // The depths that EnumDisplayModes lists: surfaces have no other formats.
    if (dwBPP != 8 and dwBPP != 16 and dwBPP != 32) return DDERR_UNSUPPORTEDMODE;
    display_surface.width = dwWidth;
    display_surface.height = dwHeight;
    display_surface.bpp = dwBPP;

    // In fullscreen DDraw mode, the window client area equals the display mode.
    // This ensures GetClientRect returns correct dimensions if the game cached
    // them during WM_CREATE (before SetWindowPos expanded the window).
    const user32 = @import("user32/state.zig");
    user32.setCurrentClientWidth(@intCast(display_surface.width));
    user32.setCurrentClientHeight(@intCast(display_surface.height));

    // The back buffer is as large as the mode; its next user gets new pixels.
    ddraw_mutex.lock();
    defer ddraw_mutex.unlock();
    if (global_primary_surface.attached) |back| {
        if (back.width != dwWidth or back.height != dwHeight) {
            back.width = dwWidth;
            back.height = dwHeight;
        }
    }
    return w32.DD_OK;
}

/// SetDisplayMode of the first IDirectDraw.
fn ddraw1_SetDisplayMode(this: *IDirectDraw, width: u32, height: u32, depth: u32) callconv(w32cc.WINAPI) i32 {
    return ddraw_SetDisplayMode(this, width, height, depth, 0, 0);
}

/// IDirectDraw::SetCooperativeLevel — how the guest shares the screen.
/// Implementation status: Partially implemented
fn ddraw_SetCooperativeLevel(_: *IDirectDraw, _: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::SetCooperativeLevel(flags=0x{x})\n", .{dwFlags});
    const DDSCL_EXCLUSIVE = 0x10;
    exclusive = dwFlags & DDSCL_EXCLUSIVE != 0;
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

/// Indices for an 8-bit format, RGB565 for a 16-bit one, else RGB888 in 32 bits with the given alpha mask.
fn setPixelFormat(pf: *align(1) w32.DDPIXELFORMAT, bit_count: u32, alpha_mask: u32) void {
    pf.dwSize = 32;
    const DDPF_PALETTEINDEXED8 = 0x20;
    pf.dwFlags = w32.DDPF_RGB | @as(u32, if (bit_count == 8) DDPF_PALETTEINDEXED8 else 0);
    pf.dwRGBBitCount = bit_count;
    pf.dwRBitMask, pf.dwGBitMask, pf.dwBBitMask, pf.dwRGBAlphaBitMask = switch (bit_count) {
        8 => [4]u32{ 0, 0, 0, 0 },
        16 => [4]u32{ 0xF800, 0x07E0, 0x001F, 0 },
        else => [4]u32{ 0x00FF0000, 0x0000FF00, 0x000000FF, alpha_mask },
    };
}

/// IDirectDraw::GetDisplayMode — retrieves the current display mode.
/// Implementation status: Partially implemented (returns current width, height, and pixel format)
fn ddraw_GetDisplayMode(this: *IDirectDraw, lpDDSurfaceDesc: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    const ret_addr = @returnAddress();
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDraw::GetDisplayMode (ret: 0x{x})\n", .{ret_addr});

    if (lpDDSurfaceDesc != 0) {
        const desc = @as(*align(1) w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc));
        desc.dwSize = 108;
        desc.dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT | w32.DDSD_PIXELFORMAT;
        desc.dwHeight = display_surface.height;
        desc.dwWidth = display_surface.width;

        setPixelFormat(&desc.ddpfPixelFormat, display_surface.bpp, 0xFF000000);
        desc.ddpfPixelFormat.dwFourCC = 0;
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
            .{ .w = 640, .h = 480, .bpp = 8 },
            .{ .w = 640, .h = 480, .bpp = 16 },
            .{ .w = 640, .h = 480, .bpp = 32 },
            .{ .w = 800, .h = 600, .bpp = 8 },
            .{ .w = 800, .h = 600, .bpp = 16 },
            .{ .w = 800, .h = 600, .bpp = 32 },
            .{ .w = 1024, .h = 768, .bpp = 8 },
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

            setPixelFormat(&desc.ddpfPixelFormat, mode.bpp, 0);

            const cont = callGuest(lpEnumCallback, .{ &desc, lpContext });
            if (cont == 0) break; // DDENUMRET_CANCEL
        }
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::Blt — performs a bit block transfer.
/// Implementation status: Partially implemented (supports color fill and basic blitting to primary)
fn surface_Blt(this: *IDirectDrawSurface, lpDestRect: usize, lpDDSrcSurface_raw: usize, lpSrcRect: usize, dwFlags: u32, lpDDBltFx: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) {
        trace.print("DDRAW: IDirectDrawSurface::Blt (dst=0x{x} src=0x{x} flags=0x{x})\n", .{ @intFromPtr(this), lpDDSrcSurface_raw, dwFlags });
        if (lpDestRect != 0) {
            const dr = @as(*align(1) const [4]i32, @ptrFromInt(lpDestRect));
            trace.print("DDRAW:   dstRect=({d},{d})-({d},{d})\n", .{ dr[0], dr[1], dr[2], dr[3] });
        }
        if (lpSrcRect != 0) {
            const sr = @as(*align(1) const [4]i32, @ptrFromInt(lpSrcRect));
            trace.print("DDRAW:   srcRect=({d},{d})-({d},{d})\n", .{ sr[0], sr[1], sr[2], sr[3] });
        }
    }

    const DDBLT_COLORFILL = 0x00000400;
    const DDBLT_DDFX = 0x00000800;
    const DDBLT_KEYSRC = 0x00008000;
    const DDBLT_KEYSRCOVERRIDE = 0x00010000;
    const DDBLT_ROP = 0x00020000;
    const DDBLT_DEPTHFILL = 0x02000000;
    const uses_fx = DDBLT_DEPTHFILL | DDBLT_COLORFILL | DDBLT_DDFX | DDBLT_KEYSRCOVERRIDE | DDBLT_ROP;
    if (dwFlags & uses_fx != 0 and lpDDBltFx == 0) return w32.DDERR_INVALIDPARAMS;
    // dwSize, dwDDFX and dwROP come first in DDBLTFX. dwFillColor is at 80, and
    // ddckSrcColorkey at 92.
    const fx: [*]align(1) const u32 = @ptrFromInt(@max(lpDDBltFx, 1));

    var to = Area.of(lpDestRect, this) orelse return DDERR_INVALIDRECT;
    if (dwFlags & DDBLT_COLORFILL != 0) {
        const dest = viewOf(this) orelse return DDERR_OUTOFMEMORY;
        // The color is a pixel of the display mode.
        const color = fx[80 / 4];
        if (trace.enable_tracing) trace.print("DDRAW: Blt color fill = 0x{x:0>8}\n", .{color});
        const value = if (dest.format != .bgr32)
            color
        else if (display_surface.bpp == 16)
            display_surface.unpack16Pixel(@truncate(color))
        else
            color | 0xFF000000;
        dest.fillValue(to.x, to.y, to.x + to.w, to.y + to.h, value);
        // Before the frame is drawn on it, so not worth presenting.
        if (this == &global_primary_surface) screenChanged(false);
        return w32.DD_OK;
    }
    if (dwFlags & DDBLT_DEPTHFILL != 0) {
        // There is one depth buffer, as large as the frame. The value is of the
        // 16-bit format that EnumZBufferFormats offers.
        const all: View = .{ .buf = &.{}, .w = renderer.frameWidth(), .h = renderer.frameHeight(), .is_screen = false };
        const depth = @as(f32, @floatFromInt(@min(fx[80 / 4], 0xFFFF))) / 0xFFFF;
        const rasterizer = @import("d3d7/rasterizer.zig");
        if (lpDestRect == 0 or to.covers(&all)) {
            rasterizer.ensureAndClearZBuffer(all.w, all.h, depth);
        } else {
            rasterizer.ensureZBuffer(all.w, all.h);
            rasterizer.clearZRect(@intCast(std.math.clamp(to.x, 0, all.w)), @intCast(std.math.clamp(to.y, 0, all.h)), @intCast(std.math.clamp(to.x + to.w, 0, all.w)), @intCast(std.math.clamp(to.y + to.h, 0, all.h)), depth);
        }
        return w32.DD_OK;
    }
    // Without a source there is nothing else to draw.
    if (lpDDSrcSurface_raw == 0) return w32.DD_OK;
    const source = findSurface(lpDDSrcSurface_raw) orelse return w32.DDERR_INVALIDPARAMS;
    const from = Area.of(lpSrcRect, source) orelse return DDERR_INVALIDRECT;
    var key: ?u32 = null;
    if (dwFlags & DDBLT_KEYSRCOVERRIDE != 0) {
        key = fx[92 / 4];
    } else if (dwFlags & DDBLT_KEYSRC != 0) {
        if (!source.has_src_key) return DDERR_NOCOLORKEY;
        key = source.src_key;
    }
    if (dwFlags & DDBLT_DDFX != 0) {
        const DDBLTFX_MIRRORLEFTRIGHT = 2;
        const DDBLTFX_MIRRORUPDOWN = 4;
        if (fx[1] & DDBLTFX_MIRRORLEFTRIGHT != 0) {
            to.x += to.w - 1;
            to.w = -to.w;
        }
        if (fx[1] & DDBLTFX_MIRRORUPDOWN != 0) {
            to.y += to.h - 1;
            to.h = -to.h;
        }
    }
    return copyArea(this, to, source, from, if (dwFlags & DDBLT_ROP != 0) .ofRop(fx[2], 0) else .{}, key);
}

/// IDirectDrawSurface::Lock — hands out the surface's pixels, from the corner of
/// a rectangle if one is given.
/// Implementation status: Partially implemented (does not exclude other users)
fn surface_Lock(this: *IDirectDrawSurface, lpDestRect: usize, lpDDSurfaceDesc: usize, _: u32, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::Lock (this=0x{x} bpp={d})\n", .{ @intFromPtr(this), display_surface.bpp });
    if (lpDDSurfaceDesc == 0) return w32.DDERR_INVALIDPARAMS;
    const area = Area.of(lpDestRect, this) orelse return DDERR_INVALIDRECT;
    const view = memoryView(this) orelse return DDERR_OUTOFMEMORY;
    if (area.x < 0 or area.y < 0 or area.x >= view.w or area.y >= view.h) return DDERR_INVALIDRECT;
    if (this == &global_primary_surface and !this.locked) {
        this.locked = true;
        // At 8bpp they are the primary's own.
        if (view.format != .index8) copyWhole(&view, &framebuffer());
    }
    describe(this, lpDDSurfaceDesc);
    const x: usize = @intCast(area.x);
    const y: usize = @intCast(area.y);
    const bytes_per_pixel: usize = surfaceDepth() / 8;
    const address = @intFromPtr(view.buf.ptr) + y * pitchOf(view.w) + x * bytes_per_pixel;
    @as(*align(1) w32.DDSURFACEDESC, @ptrFromInt(lpDDSurfaceDesc)).lpSurface = @truncate(address);
    return w32.DD_OK;
}

/// Copies one view onto another, scaled to its size.
fn copyWhole(dest: *const View, source: *const View) void {
    _ = blit(
        dest,
        source,
        .{ .dst = 0, .dst_len = dest.w, .src = 0, .src_len = source.w },
        .{ .dst = 0, .dst_len = dest.h, .src = 0, .src_len = source.h },
        .{},
    );
}

/// IDirectDrawSurface::Unlock — the end of a Lock, which shows what the guest
/// drew on the primary.
/// Implementation status: Fully implemented
fn surface_Unlock(this: *IDirectDrawSurface, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::Unlock (this=0x{x})\n", .{@intFromPtr(this)});
    // A back buffer is shown by Flip or Blt: presenting here would flicker.
    if (this.locked) {
        this.locked = false;
        if (memoryView(this)) |view| {
            if (view.format != .index8) copyWhole(&framebuffer(), &view);
            screenChanged(false);
        }
    }
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetDC — a DC that draws on the surface.
/// Implementation status: Fully implemented
fn surface_GetDC(this: *IDirectDrawSurface, lphDC: *u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::GetDC(this=0x{x})\n", .{@intFromPtr(this)});
    lphDC.* = 0;
    const DDERR_DCALREADYCREATED = ddError(620);
    const DDERR_CANTCREATEDC = ddError(585);
    if (this.dc != 0) return DDERR_DCALREADYCREATED;
    const dc = gdi.nextHandle();
    var bitmap: usize = 0;
    // A DC without a bitmap draws on the screen.
    if (this != &global_primary_surface) {
        const view = memoryView(this) orelse return DDERR_OUTOFMEMORY;
        bitmap = gdi.nextHandle();
        if (!gdi.registerBitmap(.{
            .handle = bitmap,
            .buffer = @intFromPtr(view.buf.ptr),
            .width = view.w,
            .height = view.h,
            .bpp = surfaceDepth(),
            .rgb565 = view.format == .rgb565,
            .palette = @intFromPtr(colorsOf(this)),
            .alloc_len = view.buf.len,
        })) return DDERR_CANTCREATEDC;
    }
    if (!gdi.registerDc(dc)) {
        _ = gdi.unregisterObject(bitmap);
        return DDERR_CANTCREATEDC;
    }
    gdi.bindDcBitmap(dc, bitmap);
    this.dc = dc;
    this.bitmap = bitmap;
    lphDC.* = @intCast(dc);
    return w32.DD_OK;
}

fn dropDc(dc: usize, bitmap: usize) void {
    _ = gdi.unregisterDc(dc);
    if (bitmap != 0) _ = gdi.unregisterObject(bitmap);
}

/// IDirectDrawSurface::ReleaseDC — ends the use of GetDC's DC.
/// Implementation status: Fully implemented
fn surface_ReleaseDC(this: *IDirectDrawSurface, hDC: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::ReleaseDC(hDC=0x{x})\n", .{hDC});
    if (hDC == 0 or this.dc != hDC) return w32.DDERR_INVALIDPARAMS;
    dropDc(this.dc, this.bitmap);
    this.dc = 0;
    this.bitmap = 0;
    return w32.DD_OK;
}

/// IDirectDrawSurface::SetColorKey — stores the source color key.
/// Implementation status: Partially implemented (the low value of DDCKEY_SRCBLT)
fn surface_SetColorKey(this: *IDirectDrawSurface, dwFlags: u32, lpDDColorKey: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::SetColorKey(flags=0x{x})\n", .{dwFlags});
    if (dwFlags & DDCKEY_SRCBLT == 0) return w32.DD_OK;
    this.has_src_key = lpDDColorKey != 0;
    if (lpDDColorKey != 0) this.src_key = @as(*align(1) const w32.DDCOLORKEY, @ptrFromInt(lpDDColorKey)).dwColorSpaceLowValue;
    return w32.DD_OK;
}
const DDCKEY_SRCBLT = 8;

fn surface_GetColorKey(this: *IDirectDrawSurface, dwFlags: u32, lpDDColorKey: usize) callconv(w32cc.WINAPI) i32 {
    if (lpDDColorKey == 0) return w32.DDERR_INVALIDPARAMS;
    if (dwFlags & DDCKEY_SRCBLT == 0 or !this.has_src_key) return DDERR_NOCOLORKEY;
    @as(*align(1) w32.DDCOLORKEY, @ptrFromInt(lpDDColorKey)).* = .{ .dwColorSpaceLowValue = this.src_key, .dwColorSpaceHighValue = this.src_key };
    return w32.DD_OK;
}

/// IDirectDrawSurface::Flip — presents the back buffer, or the given surface.
/// Implementation status: Partially implemented (one back buffer, which keeps its pixels)
fn surface_Flip(this: *IDirectDrawSurface, lpDDSurfaceTargetOverride: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::Flip (this=0x{x} override=0x{x})\n", .{ @intFromPtr(this), lpDDSurfaceTargetOverride });
    const source = if (lpDDSurfaceTargetOverride != 0) findSurface(lpDDSurfaceTargetOverride) else global_primary_surface.attached;
    const view = viewOf(source orelse return DDERR_NOTFLIPPABLE) orelse return DDERR_OUTOFMEMORY;
    copyWhole(&(viewOf(&global_primary_surface) orelse return DDERR_OUTOFMEMORY), &view);
    screenChanged(true);
    return w32.DD_OK;
}

/// IDirectDrawSurface::EnumAttachedSurfaces — calls back with each attached
/// surface, whose new reference the guest owns.
/// Implementation status: Fully implemented
fn surface_EnumAttachedSurfaces(this: *IDirectDrawSurface, context: usize, callback: usize) callconv(w32cc.WINAPI) i32 {
    if (callback == 0) return w32.DDERR_INVALIDPARAMS;
    const back = this.attached orelse return w32.DD_OK;
    _ = surface_AddRef(back);
    var desc: [31]u32 = @splat(0);
    desc[0] = 124; // sizeof(DDSURFACEDESC2), which starts with a DDSURFACEDESC
    describe(back, @intFromPtr(&desc));
    _ = callGuest(callback, .{ back, &desc, context });
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetAttachedSurface — the back buffer of the primary, and
/// the primary for the back buffer.
/// Implementation status: Partially implemented (no other attachments)
fn surface_GetAttachedSurface(this: *IDirectDrawSurface, lpDDSCaps: usize, lplpDDAttachedSurface: *?*IDirectDrawSurface) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::GetAttachedSurface\n", .{});
    lplpDDAttachedSurface.* = null;
    const primary = &global_primary_surface;
    const back = primary.attached orelse return DDERR_NOTFOUND;
    const found = if (this == primary) back else if (this == back) primary else return DDERR_NOTFOUND;
    const DDSCAPS_ZBUFFER = 0x00020000;
    if (lpDDSCaps != 0 and @as(*align(1) const u32, @ptrFromInt(lpDDSCaps)).* & DDSCAPS_ZBUFFER != 0) return DDERR_NOTFOUND;
    _ = surface_AddRef(found);
    lplpDDAttachedSurface.* = found;
    return w32.DD_OK;
}

/// IDirectDrawSurface::AddAttachedSurface — a flipping chain the guest builds
/// itself. A depth buffer needs no attaching here.
/// Implementation status: Partially implemented
fn surface_AddAttachedSurface(this: *IDirectDrawSurface, lpDDSAttachedSurface: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::AddAttachedSurface\n", .{});
    const surface = findSurface(lpDDSAttachedSurface) orelse return w32.DDERR_INVALIDPARAMS;
    if (this != &global_primary_surface or surface == this or
        surface.width != display_surface.width or surface.height != display_surface.height) return w32.DD_OK;
    _ = surface_AddRef(surface);
    if (this.attached) |old| _ = surface_Release(old);
    this.attached = surface;
    return w32.DD_OK;
}

/// IDirectDrawSurface::GetCaps — retrieves the capabilities of the surface.
/// Implementation status: Fully implemented
fn surface_GetCaps(this: *IDirectDrawSurface, lpDDSCaps: usize) callconv(w32cc.WINAPI) i32 {
    if (lpDDSCaps != 0) @as(*align(1) u32, @ptrFromInt(lpDDSCaps)).* = capsOf(this);
    return w32.DD_OK;
}

fn capsOf(surface: *const IDirectDrawSurface) u32 {
    return if (surface.caps != 0) surface.caps else w32.DDSCAPS_OFFSCREENPLAIN;
}

/// IDirectDrawSurface::GetSurfaceDesc — retrieves a description of the surface.
/// Implementation status: Partially implemented (returns dimensions and pixel format)
fn surface_GetSurfaceDesc(this: *IDirectDrawSurface, lpDDSurfaceDesc: usize) callconv(w32cc.WINAPI) i32 {
    if (lpDDSurfaceDesc != 0) describe(this, lpDDSurfaceDesc);
    return w32.DD_OK;
}

/// Fills in a DDSURFACEDESC, or the part a DDSURFACEDESC2 shares with it.
fn describe(surface: *const IDirectDrawSurface, address: usize) void {
    const dims = getSurfaceDims(surface);
    const desc = @as(*align(1) w32.DDSURFACEDESC, @ptrFromInt(address));
    if (desc.dwSize != 124) desc.dwSize = 108;
    desc.dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT | w32.DDSD_PITCH | w32.DDSD_PIXELFORMAT | w32.DDSD_CAPS;
    desc.dwHeight = dims.h;
    desc.dwWidth = dims.w;
    desc.lPitch = pitchOf(dims.w);
    setPixelFormat(&desc.ddpfPixelFormat, surfaceDepth(), 0xFF000000);
    desc.ddsCaps.dwCaps = capsOf(surface);
}

/// IDirectDrawSurface::GetPixelFormat — retrieves the pixel format of the surface.
/// Implementation status: Partially implemented (returns current display mode pixel format)
fn surface_GetPixelFormat(this: *IDirectDrawSurface, lpDDPixelFormat: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (trace.enable_tracing) trace.print("DDRAW: IDirectDrawSurface::GetPixelFormat\n", .{});
    if (lpDDPixelFormat != 0) {
        setPixelFormat(@ptrFromInt(lpDDPixelFormat), surfaceDepth(), 0xFF000000);
    }
    return w32.DD_OK;
}

var clipper_vtbl: IDirectDrawClipperVtbl = undefined;
var ddraw_vtbl: IDirectDrawVtbl = undefined;
var ddraw1_vtbl: IDirectDrawVtbl = undefined;
var palette_vtbl: IDirectDrawPaletteVtbl = undefined;
var surface_vtbl: IDirectDrawSurfaceVtbl = undefined;

/// Registers the DirectDraw module and its vtables.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const D1 = method(ddraw_Dummy);
    const D2 = noop(2, "DDRAW: Dummy2");
    const D3 = method(ddraw_Dum3);
    const D4 = noop(4, "DDRAW: Dummy4");
    const D5 = method(ddraw_Dum5);

    clipper_vtbl = .{
        .QueryInterface = method(ddraw_QueryInterface),
        .AddRef = D1,
        .Release = method(ddraw_Release),
        .GetClipList = failing(4, DDERR_NOCLIPLIST), // this,rect,rgn,size
        .GetHWnd = method(clipper_GetHWnd), // this,hwnd
        .Initialize = D3, // this,dd,flags
        .IsClipListChanged = answering(0), // this,changed
        .SetClipList = D3, // this,rgn,flags
        .SetHWnd = method(clipper_SetHWnd),
    };

    palette_vtbl = .{
        .QueryInterface = method(@import("com.zig").noInterface),
        .AddRef = method(palette_AddRef),
        .Release = method(palette_Release),
        .GetCaps = method(palette_GetCaps),
        .GetEntries = method(palette_GetEntries),
        .Initialize = failing(4, DDERR_ALREADYINITIALIZED), // this,dd,flags,entries
        .SetEntries = method(palette_SetEntries),
    };

    ddraw_vtbl = .{
        .QueryInterface = method(ddraw_QueryInterface),
        .AddRef = D1,
        .Release = method(ddraw_Release),
        .Compact = D1,
        .CreateClipper = method(ddraw_CreateClipper),
        .CreatePalette = method(ddraw_CreatePalette), // this,flags,entries,pal,unk
        .CreateSurface = method(ddraw_CreateSurface),
        .DuplicateSurface = failing(3, DDERR_CANTDUPLICATE), // this,src,dst
        .EnumDisplayModes = method(ddraw_EnumDisplayModes),
        .EnumSurfaces = D5, // this,flags,desc,ctx,cb
        .FlipToGDISurface = D1,
        .GetCaps = method(ddraw_GetCaps), // this,drivercaps,helcaps
        .GetDisplayMode = method(ddraw_GetDisplayMode),
        .GetFourCCCodes = method(ddraw_GetFourCCCodes), // this,numcodes,codes
        .GetGDISurface = method(ddraw_GetGDISurface), // this,surf
        .GetMonitorFrequency = answering(refresh_hz), // this,freq
        .GetScanLine = method(ddraw_GetScanLine), // this,scanline
        .GetVerticalBlankStatus = method(ddraw_GetVerticalBlankStatus), // this,status
        .Initialize = D2, // this,guid
        .RestoreDisplayMode = method(ddraw_RestoreDisplayMode),
        .SetCooperativeLevel = method(ddraw_SetCooperativeLevel),
        .SetDisplayMode = method(ddraw_SetDisplayMode),
        .WaitForVerticalBlank = method(ddraw_WaitForVerticalBlank), // this,flags,event
        // IDirectDraw7 extras:
        .GetAvailableVidMem = method(ddraw_GetAvailableVidMem), // this,caps,total,free
        .GetSurfaceFromDC = method(ddraw_GetSurfaceFromDC), // this,dc,surf
        .RestoreAllSurfaces = D1,
        .TestCooperativeLevel = D1,
        .GetDeviceIdentifier = method(ddraw_GetDeviceIdentifier), // this,devid,flags
        .StartModeTest = D4, // this,modes,count,flags
        .EvaluateMode = D3, // this,flags,timeout
    };

    surface_vtbl = .{
        .QueryInterface = method(surface_QueryInterface),
        .AddRef = method(surface_AddRef),
        .Release = method(surface_Release),
        .AddAttachedSurface = method(surface_AddAttachedSurface),
        .AddOverlayDirtyRect = noop(2, "DDRAW.Surf: AddOverlayDirtyRect"),
        .Blt = method(surface_Blt),
        .BltBatch = failing(4, DDERR_UNSUPPORTED),
        .BltFast = method(surface_BltFast),
        .DeleteAttachedSurface = D3,
        .EnumAttachedSurfaces = method(surface_EnumAttachedSurfaces),
        .EnumOverlayZOrders = noop(4, "DDRAW.Surf: EnumOverlayZOrders"),
        .Flip = method(surface_Flip),
        .GetAttachedSurface = method(surface_GetAttachedSurface),
        .GetBltStatus = noop(2, "DDRAW.Surf: GetBltStatus"),
        .GetCaps = method(surface_GetCaps),
        .GetClipper = method(surface_GetClipper),
        .GetColorKey = method(surface_GetColorKey),
        .GetDC = method(surface_GetDC),
        .GetFlipStatus = noop(2, "DDRAW.Surf: GetFlipStatus"),
        .GetOverlayPosition = failing(3, DDERR_NOTAOVERLAYSURFACE),
        .GetPalette = method(surface_GetPalette),
        .GetPixelFormat = method(surface_GetPixelFormat),
        .GetSurfaceDesc = method(surface_GetSurfaceDesc),
        .Initialize = D3,
        .IsLost = noop(1, null),
        .Lock = method(surface_Lock),
        .ReleaseDC = method(surface_ReleaseDC),
        .Restore = noop(1, null),
        .SetClipper = method(surface_SetClipper),
        .SetColorKey = method(surface_SetColorKey),
        .SetOverlayPosition = failing(3, DDERR_NOTAOVERLAYSURFACE),
        .SetPalette = method(surface_SetPalette),
        .Unlock = method(surface_Unlock),
        .UpdateOverlay = failing(6, DDERR_NOTAOVERLAYSURFACE),
        .UpdateOverlayDisplay = failing(2, DDERR_NOTAOVERLAYSURFACE),
        .UpdateOverlayZOrder = failing(3, DDERR_NOTAOVERLAYSURFACE),
        // IDirectDrawSurface2+ extras:
        .GetDDInterface = method(surface_GetDDInterface),
        .PageLock = noop(2, "DDRAW.Surf: PageLock"),
        .PageUnlock = noop(2, "DDRAW.Surf: PageUnlock"),
        .SetSurfaceDesc = failing(3, DDERR_UNSUPPORTED),
        .SetPrivateData = failing(5, DDERR_UNSUPPORTED),
        .GetPrivateData = failing(4, DDERR_NOTFOUND),
        .FreePrivateData = failing(2, DDERR_NOTFOUND),
        .GetUniquenessValue = answering(0),
        .ChangeUniquenessValue = noop(1, "DDRAW.Surf: ChangeUniquenessValue"),
        .SetPriority = noop(2, "DDRAW.Surf: SetPriority"),
        .GetPriority = answering(0),
        .SetLOD = noop(2, "DDRAW.Surf: SetLOD"),
        .GetLOD = answering(0),
    };

    ddraw1_vtbl = ddraw_vtbl;
    ddraw1_vtbl.SetDisplayMode = method(ddraw1_SetDisplayMode);

    @import("gdi32/surface.zig").indexed_screen = indexedScreen;
    renderer.before_frame = updateFramebuffer;

    global_ddraw.lpVtbl = &ddraw_vtbl;
    global_ddraw1.lpVtbl = &ddraw1_vtbl;
    global_primary_surface.lpVtbl = &surface_vtbl;
    global_clipper.lpVtbl = &clipper_vtbl;

    const builtin_module = "DDRAW.dll";
    try environment.addBuiltinExportComptime(builtin_module, "DirectDrawCreate", stub_DirectDrawCreate);
    try environment.addBuiltinExportComptime(builtin_module, "DirectDrawCreateEx", stub_DirectDrawCreateEx);
    try environment.addBuiltinExportComptime(builtin_module, "DirectDrawEnumerateExA", stub_DirectDrawEnumerateExA);

    d3d7.init();
}

/// DirectDrawCreate — creates an instance of a DirectDraw object.
/// Implementation status: Partially implemented (returns global instance)
fn stub_DirectDrawCreate(lpGUID: usize, lplpDD: *?*IDirectDraw, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpGUID;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("DDRAW: DirectDrawCreate()\n", .{});

    // The guest asks QueryInterface for a later version.
    lplpDD.* = &global_ddraw1;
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
        _ = callGuest(lpCallback, .{ 0, "Primary Display Driver", "display", lpContext, 0 });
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

test "the primary has no pixels while the window has no size" {
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    defer {
        renderer.setFrameWidth(saved_w);
        renderer.setFrameHeight(saved_h);
    }
    renderer.setFrameWidth(0);
    renderer.setFrameHeight(0);
    try std.testing.expect(memoryView(&global_primary_surface) == null);
    try std.testing.expectEqual(@as(usize, 0), global_primary_surface.size);
}

const testing = std.testing;

/// Presents a surface of these pixels, in rows of `pitchOf(w)` bytes.
fn presentForTest(pixels: []u8, w: u32, h: u32) void {
    var source: IDirectDrawSurface = .{ .refs = 1, .width = w, .height = h, .pixels = pixels.ptr, .size = pixels.len };
    global_primary_surface.attached = &source;
    defer global_primary_surface.attached = null;
    _ = surface_Flip(&global_primary_surface, 0, 0);
}

test "a presented surface is scaled to the window, matching the division form byte for byte" {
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
            const src_len = @as(usize, pitchOf(c.w)) * c.h;
            var src: [1024]u8 = @splat(0);
            for (0..src_len) |i| src[i] = @truncate(i * 37 + 11);
            var fb: [1024]u8 = @splat(0xEE);
            renderer.global_framebuf = fb[0 .. @as(usize, c.vw) * c.vh * 4];
            renderer.setFrameWidth(c.vw);
            renderer.setFrameHeight(c.vh);
            presentForTest(&src, c.w, c.h);
            for (0..@as(usize, c.vh)) |dy| {
                for (0..@as(usize, c.vw)) |dx| {
                    const sx = (dx * @as(usize, c.w)) / @as(usize, c.vw);
                    const sy = (dy * @as(usize, c.h)) / @as(usize, c.vh);
                    const row = src[sy * pitchOf(c.w) ..];
                    const di = dy * @as(usize, c.vw) + dx;
                    var want: [4]u8 = undefined;
                    if (mode_bpp == 16) {
                        const rgb565 = std.mem.readInt(u16, row[sx * 2 ..][0..2], .little);
                        const r5: u32 = rgb565 >> 11;
                        const g6: u32 = (rgb565 >> 5) & 0x3F;
                        const b5: u32 = rgb565 & 0x1F;
                        want = .{ @truncate((b5 << 3) | (b5 >> 2)), @truncate((g6 << 2) | (g6 >> 4)), @truncate((r5 << 3) | (r5 >> 2)), 255 };
                    } else {
                        want = .{ row[sx * 4 + 0], row[sx * 4 + 1], row[sx * 4 + 2], 255 };
                    }
                    try testing.expectEqualSlices(u8, &want, fb[di * 4 ..][0..4]);
                }
            }
        }
    }
}

test "a presented surface is scaled: odd sizes, fewer rows than dst, noise-filled dst" {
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
            const src_len = @as(usize, pitchOf(c.w)) * c.h;
            var src: [2048]u8 = @splat(0);
            for (0..src_len) |i| src[i] = @truncate(i * 53 + 7);
            var fb: [2048]u8 = @splat(0xEE);
            renderer.global_framebuf = fb[0 .. @as(usize, c.vw) * c.vh * 4];
            renderer.setFrameWidth(c.vw);
            renderer.setFrameHeight(c.vh);
            presentForTest(&src, c.w, c.h);
            for (0..@as(usize, c.vh)) |dy| {
                for (0..@as(usize, c.vw)) |dx| {
                    const sx = (dx * @as(usize, c.w)) / @as(usize, c.vw);
                    const sy = (dy * @as(usize, c.h)) / @as(usize, c.vh);
                    const row = src[sy * pitchOf(c.w) ..];
                    const di = dy * @as(usize, c.vw) + dx;
                    var want: [4]u8 = undefined;
                    if (mode_bpp == 16) {
                        const rgb565 = std.mem.readInt(u16, row[sx * 2 ..][0..2], .little);
                        const r5: u32 = rgb565 >> 11;
                        const g6: u32 = (rgb565 >> 5) & 0x3F;
                        const b5: u32 = rgb565 & 0x1F;
                        want = .{ @truncate((b5 << 3) | (b5 >> 2)), @truncate((g6 << 2) | (g6 >> 4)), @truncate((r5 << 3) | (r5 >> 2)), 255 };
                    } else {
                        want = .{ row[sx * 4 + 0], row[sx * 4 + 1], row[sx * 4 + 2], 255 };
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

test "DirectDraw vtables match the SDK's slot count and argument counts" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const expectArity = @import("com.zig").expectArity;
    try expectArity("311423233", &clipper_vtbl);
    try expectArity("3112545", &palette_vtbl);
    try expectArity("311145435513232222213634311343", &ddraw_vtbl);
    // SetDisplayMode of the first version has no refresh rate and no flags.
    try expectArity("311145435513232222213434311343", &ddraw1_vtbl);
    var created: ?*IDirectDraw = null;
    try std.testing.expectEqual(w32.DD_OK, stub_DirectDrawCreate(0, &created, 0));
    try std.testing.expectEqual(&ddraw1_vtbl, created.?.lpVtbl);
    var later: ?*anyopaque = null;
    const iid_ddraw2 = [4]u32{ 0xB3A6F3E0, 0x11CF2B43, 0xAA00DEA2, 0x5633B900 };
    try std.testing.expectEqual(w32.S_OK, ddraw_QueryInterface(created.?, @intFromPtr(&iid_ddraw2), &later));
    try std.testing.expectEqual(@as(*anyopaque, &global_ddraw), later.?);
    try expectArity("3112264633433222322322231521233226232223542212222", &surface_vtbl);
}

/// A 16-pixel-wide window of 8 rows in a 32bpp exclusive mode, for one test.
const TestScreen = struct {
    frame: [16 * 8]u32 = @splat(0),
    saved_frame: []u8,
    saved_size: [2]u32,
    saved_mode: [3]u32,
    saved_resolution: bool,
    saved_exclusive: bool,

    fn init(self: *TestScreen) void {
        self.* = .{
            .saved_frame = renderer.global_framebuf,
            .saved_size = .{ renderer.frameWidth(), renderer.frameHeight() },
            .saved_mode = .{ display_surface.width, display_surface.height, display_surface.bpp },
            .saved_resolution = renderer.resolutionIsSet(),
            .saved_exclusive = exclusive,
        };
        renderer.global_framebuf = std.mem.sliceAsBytes(&self.frame);
        renderer.setFrameWidth(16);
        renderer.setFrameHeight(8);
        renderer.setResolutionIsSet(false);
        display_surface.width = 16;
        display_surface.height = 8;
        display_surface.bpp = 32;
        exclusive = true;
    }

    fn shown(self: *TestScreen) *[16 * 8]u32 {
        updateFramebuffer();
        return &self.frame;
    }

    fn deinit(self: *TestScreen) void {
        renderer.global_framebuf = self.saved_frame;
        renderer.setFrameWidth(self.saved_size[0]);
        renderer.setFrameHeight(self.saved_size[1]);
        renderer.setResolutionIsSet(self.saved_resolution);
        display_surface.width, display_surface.height, display_surface.bpp = self.saved_mode;
        exclusive = self.saved_exclusive;
    }

    /// A new surface whose pixel (x, y) is 0xFF000000 | y << 8 | x.
    fn surface(w: u32, h: u32) !*IDirectDrawSurface {
        var desc: w32.DDSURFACEDESC = .{ .dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT, .dwWidth = w, .dwHeight = h };
        var made: ?*IDirectDrawSurface = null;
        try testing.expectEqual(w32.DD_OK, ddraw_CreateSurface(&global_ddraw, @intFromPtr(&desc), &made, 0));
        for (pixelsForTest(made.?), 0..) |*px, i| px.* = 0xFF000000 | @as(u32, @intCast(i / w)) << 8 | @as(u32, @intCast(i % w));
        return made.?;
    }
};

fn pixelsForTest(surface: *IDirectDrawSurface) []align(1) u32 {
    return @ptrCast(memoryView(surface).?.buf);
}

/// DDBLTFX with this fill color.
fn fillEffect(color: u32) [25]u32 {
    var fx: [25]u32 = @splat(0);
    fx[80 / 4] = color; // ddraw.h: offsetof(DDBLTFX, dwFillColor)
    return fx;
}

test "a surface handed out by Lock lies below 4 GiB, and a rectangle's pixels are at its corner" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const surface = try TestScreen.surface(10, 6);
    defer _ = surface_Release(surface);
    try testing.expect(@intFromPtr(surface.pixels.?) <= std.math.maxInt(u32));
    var desc: w32.DDSURFACEDESC = .{};
    const rect = [4]i32{ 3, 2, 5, 4 };
    try testing.expectEqual(w32.DD_OK, surface_Lock(surface, @intFromPtr(&rect), @intFromPtr(&desc), 0, 0));
    try testing.expectEqual(@as(u32, 40), desc.lPitch);
    try testing.expectEqual(@as(u32, 0xFF000203), @as(*const u32, @ptrFromInt(@as(usize, desc.lpSurface))).*);
    const outside = [4]i32{ 10, 0, 11, 1 };
    try testing.expectEqual(DDERR_INVALIDRECT, surface_Lock(surface, @intFromPtr(&outside), @intFromPtr(&desc), 0, 0));
}

test "a surface larger than the viewport gets a buffer of its own size" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const surface = try TestScreen.surface(128, 100);
    defer _ = surface_Release(surface);
    var desc: w32.DDSURFACEDESC = .{};
    try testing.expectEqual(w32.DD_OK, surface_Lock(surface, 0, @intFromPtr(&desc), 0, 0));
    try testing.expectEqual(@as(usize, 128 * 100 * 4), surface.size);

    // A fill after the viewport grew stays inside the buffer.
    renderer.setFrameWidth(256);
    renderer.setFrameHeight(256);
    const fx = fillEffect(0x00112233);
    try testing.expectEqual(w32.DD_OK, surface_Blt(surface, 0, 0, 0, 0x400, @intFromPtr(&fx)));
    const pixels: [*]const u32 = @ptrFromInt(desc.lpSurface);
    try testing.expectEqual(@as(u32, 0xFF112233), pixels[128 * 100 - 1]);
}

test "releasing a surface frees its slot, and a full pool fails" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const saved_count = surface_count;
    var made: [surface_pool.len]*IDirectDrawSurface = undefined;
    for (0..surface_pool.len * 2) |_| _ = surface_Release(try TestScreen.surface(1, 1));
    try testing.expect(surface_count <= saved_count + 1);
    const kept = try TestScreen.surface(2, 1);
    try testing.expectEqual(@as(u32, 2), surface_AddRef(kept));
    try testing.expectEqual(@as(u32, 1), surface_Release(kept));
    try testing.expectEqual(@as(u32, 0xFF000001), pixelsForTest(kept)[1]);

    var desc: w32.DDSURFACEDESC = .{ .dwFlags = w32.DDSD_WIDTH | w32.DDSD_HEIGHT, .dwWidth = 1, .dwHeight = 1 };
    var count: usize = 0;
    var surface: ?*IDirectDrawSurface = null;
    const result = while (true) : (count += 1) {
        const hr = ddraw_CreateSurface(&global_ddraw, @intFromPtr(&desc), &surface, 0);
        if (hr != w32.DD_OK) break hr;
        try testing.expect(surface.? != kept and surface.? != &global_primary_surface);
        made[count] = surface.?;
    };
    try testing.expectEqual(DDERR_OUTOFVIDEOMEMORY, result);
    try testing.expectEqual(@as(?*IDirectDrawSurface, null), surface);
    for (made[0..count]) |one| _ = surface_Release(one);
    _ = surface_Release(kept);
}

test "Blt and BltFast between surfaces draw the rectangles they are given" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const source = try TestScreen.surface(10, 6);
    defer _ = surface_Release(source);
    const dest = try TestScreen.surface(7, 5);
    defer _ = surface_Release(dest);
    const pixels = pixelsForTest(dest);
    @memset(pixels, 0);
    const from = [4]i32{ 4, 1, 6, 3 };
    const to = [4]i32{ 1, 2, 3, 4 };
    try testing.expectEqual(w32.DD_OK, surface_Blt(dest, @intFromPtr(&to), @intFromPtr(source), @intFromPtr(&from), 0, 0));
    for (pixels[0..35], 0..) |px, i| {
        const x, const y = .{ i % 7, i / 7 };
        const inside = x >= 1 and x < 3 and y >= 2 and y < 4;
        try testing.expectEqual(if (inside) 0xFF000000 | (y - 1) << 8 | (x + 3) else 0, px);
    }
    // Scaled to twice the width and mirrored.
    @memset(pixels, 0);
    var fx = fillEffect(0);
    fx[1] = 2; // DDBLTFX_MIRRORLEFTRIGHT
    const wide = [4]i32{ 0, 0, 4, 1 };
    const pair = [4]i32{ 0, 0, 2, 1 };
    try testing.expectEqual(w32.DD_OK, surface_Blt(dest, @intFromPtr(&wide), @intFromPtr(source), @intFromPtr(&pair), 0x800, @intFromPtr(&fx)));
    try testing.expectEqual([5]u32{ 0xFF000001, 0xFF000001, 0xFF000000, 0xFF000000, 0 }, pixels[0..5].*);
    // BltFast, without the pixels of the color key and clipped on the left.
    @memset(pixels, 0);
    try testing.expectEqual(DDERR_NOCOLORKEY, surface_BltFast(dest, 0, 0, @intFromPtr(source), @intFromPtr(&from), 1));
    const key = [2]u32{ 0x000105, 0x000105 };
    try testing.expectEqual(w32.DD_OK, surface_SetColorKey(source, DDCKEY_SRCBLT, @intFromPtr(&key)));
    try testing.expectEqual(w32.DD_OK, surface_BltFast(dest, 3, 0, @intFromPtr(source), @intFromPtr(&from), 1));
    try testing.expectEqual([7]u32{ 0, 0, 0, 0xFF000104, 0, 0, 0 }, pixels[0..7].*);
    try testing.expectEqual([3]u32{ 0xFF000204, 0xFF000205, 0 }, pixels[10..13].*);
    @memset(pixels, 0);
    try testing.expectEqual(w32.DD_OK, surface_BltFast(dest, -1, 0, @intFromPtr(source), @intFromPtr(&from), 0));
    try testing.expectEqual([2]u32{ 0xFF000105, 0 }, pixels[0..2].*);
    // Only the rectangle is filled, with DDBLTFX's dwFillColor.
    @memset(pixels, 0);
    fx = fillEffect(0x00ABCDEF);
    try testing.expectEqual(w32.DD_OK, surface_Blt(dest, @intFromPtr(&to), 0, 0, 0x400, @intFromPtr(&fx)));
    try testing.expectEqual(@as(usize, 4), std.mem.countScalar(u32, @as([]const u32, @alignCast(pixels[0..35])), 0xFFABCDEF));
    try testing.expectEqual(@as(u32, 0xFFABCDEF), pixels[2 * 7 + 1]);
    const empty = [4]i32{ 2, 2, 2, 3 };
    try testing.expectEqual(DDERR_INVALIDRECT, surface_Blt(dest, @intFromPtr(&empty), @intFromPtr(source), 0, 0, 0));
}

test "the primary shows Blt, BltFast and Unlock where the guest drew" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const primary = &global_primary_surface;
    const source = try TestScreen.surface(2, 1);
    defer _ = surface_Release(source);
    const rect = [4]i32{ 5, 3, 7, 4 };
    try testing.expectEqual(w32.DD_OK, surface_Blt(primary, @intFromPtr(&rect), @intFromPtr(source), 0, 0, 0));
    try testing.expectEqual(w32.DD_OK, surface_BltFast(primary, 0, 7, @intFromPtr(source), 0, 0));
    try testing.expectEqualSlices(u32, &.{ 0, 0xFF000000, 0xFF000001, 0 }, screen.frame[3 * 16 + 4 ..][0..4]);
    try testing.expectEqual(@as(u32, 0xFF000001), screen.frame[7 * 16 + 1]);
    var desc: w32.DDSURFACEDESC = .{};
    try testing.expectEqual(w32.DD_OK, surface_Lock(primary, 0, @intFromPtr(&desc), 0, 0));
    const pixels: [*]u32 = @ptrFromInt(@as(usize, desc.lpSurface));
    try testing.expectEqual(@as(u32, 0xFF000001), pixels[3 * 16 + 6]);
    pixels[0] = 0x00123456;
    try testing.expectEqual(w32.DD_OK, surface_Unlock(primary, 0));
    try testing.expectEqual(@as(u32, 0xFF123456), screen.frame[0]);
    try testing.expectEqual(@as(u32, 0xFF000001), screen.frame[3 * 16 + 6]);
    try testing.expectEqual(@as(u32, 0), surface_Release(primary));
}

test "GetDC draws on the surface" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const surface = try TestScreen.surface(4, 3);
    defer _ = surface_Release(surface);
    for ([_]u32{ 32, 16 }) |bpp| {
        display_surface.bpp = bpp;
        var dc: u32 = 0;
        try testing.expectEqual(w32.DD_OK, surface_GetDC(surface, &dc));
        var other: u32 = 1;
        try testing.expect(surface_GetDC(surface, &other) < 0);
        _ = @import("gdi32/drawing.zig").SetPixel(dc, 1, 2, 0x0000FF);
        const row = memoryView(surface).?.buf[pitchOf(4) * 2 ..];
        if (bpp == 32)
            try testing.expectEqual([4]u8{ 0, 0, 0xFF, 0xFF }, row[4..8].*)
        else
            try testing.expectEqual([2]u8{ 0, 0xF8 }, row[2..4].*);
        try testing.expectEqual(w32.DD_OK, surface_ReleaseDC(surface, dc));
        try testing.expect(gdi.copyDc(dc) == null);
    }
    try testing.expectEqual(@as(u32, 0), screen.frame[2 * 16 + 1]);
}

test "the primary holds its back buffer, and nothing else is attached" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const primary = &global_primary_surface;
    var desc: w32.DDSURFACEDESC = .{ .dwFlags = w32.DDSD_CAPS | w32.DDSD_BACKBUFFERCOUNT, .dwBackBufferCount = 1, .ddsCaps = .{ .dwCaps = 0x218 } };
    var made: ?*IDirectDrawSurface = null;
    try testing.expectEqual(w32.DD_OK, ddraw_CreateSurface(&global_ddraw, @intFromPtr(&desc), &made, 0));
    try testing.expectEqual(@as(?*IDirectDrawSurface, primary), made);
    var back: ?*IDirectDrawSurface = null;
    var caps: u32 = 4; // DDSCAPS_BACKBUFFER
    try testing.expectEqual(w32.DD_OK, surface_GetAttachedSurface(primary, @intFromPtr(&caps), &back));
    try testing.expectEqual(@as(u32, 1), surface_Release(back.?));
    pixelsForTest(back.?)[17] = 0x00445566;
    try testing.expectEqual(w32.DD_OK, surface_Flip(primary, 0, 0));
    try testing.expectEqual(@as(u32, 0xFF445566), screen.frame[17]);
    // The levels of a texture without mipmaps end here.
    const texture = try TestScreen.surface(4, 4);
    caps = 0x00401000;
    var level: ?*IDirectDrawSurface = texture;
    try testing.expectEqual(DDERR_NOTFOUND, surface_GetAttachedSurface(texture, @intFromPtr(&caps), &level));
    try testing.expectEqual(@as(?*IDirectDrawSurface, null), level);
    _ = surface_Release(texture);
    try testing.expectEqual(@as(u32, 0), surface_Release(primary));
    try testing.expectEqual(@as(u32, 0), back.?.refs);
    try testing.expectEqual(DDERR_NOTFLIPPABLE, surface_Flip(primary, 0, 0));
}

test {
    _ = @import("dinput.zig");
}

test "Direct3D draws on the render target, which Flip and Lock then show" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    const saved = .{ display_surface.buffer, render_target };
    defer {
        rendering = false;
        display_surface.buffer, render_target = saved;
    }
    var buffer: [16 * 8]u32 = @splat(0);
    display_surface.buffer = std.mem.sliceAsBytes(&buffer);
    const rasterizer = @import("d3d7/rasterizer.zig");
    const vertices = [3][8]f32{
        .{ 0, 0, 0.5, 1, @bitCast(@as(u32, 0xFFFF0000)), 0, 0, 0 },
        .{ 8, 0, 0.5, 1, @bitCast(@as(u32, 0xFFFF0000)), 0, 0, 0 },
        .{ 0, 8, 0.5, 1, @bitCast(@as(u32, 0xFFFF0000)), 0, 0, 0 },
    };
    const state = @import("d3d7/state.zig");
    const saved_states = state.render_states;
    defer state.render_states = saved_states;
    state.render_states[7] = 0; // ZENABLE
    state.render_states[22] = 1; // D3DCULL_NONE

    const target = try TestScreen.surface(16, 8);
    defer _ = surface_Release(target);
    try testing.expectEqual(w32.DD_OK, setRenderTarget(@intFromPtr(target)));
    _ = rasterizer.impl_DrawPrimitive(0, 4, 0x1C4, @intFromPtr(&vertices), 3, 0);
    // The surface has the triangle over what it had before, and the screen, which
    // is not the target, has nothing.
    endScene();
    try testing.expectEqual(@as(u32, 0), screen.frame[17]);
    var pixels = pixelsForTest(target);
    try testing.expectEqual(@as(u32, 0xFFFF0000), pixels[17]);
    try testing.expectEqual(@as(u32, 0xFF00070F), pixels[127]);
    // What the guest draws in between stays under the next triangle.
    pixels[127] = 0xFF123456;
    pixels[17] = 0;
    _ = rasterizer.impl_DrawPrimitive(0, 4, 0x1C4, @intFromPtr(&vertices), 3, 0);
    pixels = pixelsForTest(target);
    try testing.expectEqual([2]u32{ 0xFFFF0000, 0xFF123456 }, .{ pixels[17], pixels[127] });
    try testing.expectEqual(w32.DD_OK, surface_BltFast(&global_primary_surface, 0, 0, @intFromPtr(target), 0, 0));
    try testing.expectEqual(@as(u32, 0xFFFF0000), screen.frame[17]);

    // On the primary, EndScene shows the frame, in a 16bpp mode too.
    display_surface.bpp = 16;
    screen.frame = @splat(0xFF000000);
    try testing.expectEqual(w32.DD_OK, setRenderTarget(@intFromPtr(&global_primary_surface)));
    _ = rasterizer.impl_DrawPrimitive(0, 4, 0x1C4, @intFromPtr(&vertices), 3, 0);
    endScene();
    try testing.expectEqual([2]u32{ 0xFFFF0000, 0xFF000000 }, .{ screen.frame[17], screen.frame[127] });
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, setRenderTarget(0x1234));

    const saved_depth = .{ rasterizer.z_buffer, rasterizer.z_buffer_w, rasterizer.z_buffer_h };
    defer rasterizer.z_buffer, rasterizer.z_buffer_w, rasterizer.z_buffer_h = saved_depth;
    var depths: [16 * 8]f32 = @splat(0.5);
    rasterizer.z_buffer, rasterizer.z_buffer_w, rasterizer.z_buffer_h = .{ &depths, 16, 8 };
    // A depth fill clears the depth buffer, or a rectangle of it.
    var fx = fillEffect(0xFFFF);
    try testing.expectEqual(w32.DD_OK, surface_Blt(target, 0, 0, 0, 0x02000000, @intFromPtr(&fx)));
    fx = fillEffect(0);
    const corner = [4]i32{ -3, -3, 2, 1 };
    try testing.expectEqual(w32.DD_OK, surface_Blt(target, @intFromPtr(&corner), 0, 0, 0x02000000, @intFromPtr(&fx)));
    try testing.expectEqual([3]f32{ 0, 0, 1 }, rasterizer.z_buffer[0..3].*);
    try testing.expectEqual(@as(f32, 1), rasterizer.z_buffer[16]);
}

test "the queries of DirectDraw answer or fail, and never succeed without an answer" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    var out: u32 = 7;
    // Nothing but the primary was asked for a DC, so there is none to find.
    var surface: ?*IDirectDrawSurface = &global_primary_surface;
    try testing.expectEqual(DDERR_NOTFOUND, ddraw_GetSurfaceFromDC(&global_ddraw, 0x1234, &surface));
    try testing.expectEqual(@as(?*IDirectDrawSurface, null), surface);
    const target = try TestScreen.surface(2, 2);
    defer _ = surface_Release(target);
    try testing.expectEqual(w32.DD_OK, surface_GetDC(target, &out));
    try testing.expectEqual(w32.DD_OK, ddraw_GetSurfaceFromDC(&global_ddraw, out, &surface));
    try testing.expectEqual(target, surface.?);
    try testing.expectEqual(@as(u32, 1), surface_Release(target));
    try testing.expectEqual(w32.DD_OK, surface_ReleaseDC(target, out));

    var clipper: ?*IDirectDrawClipper = &global_clipper;
    try testing.expectEqual(DDERR_NOCLIPPERATTACHED, surface_GetClipper(target, &clipper));
    try testing.expectEqual(@as(?*IDirectDrawClipper, null), clipper);
    _ = surface_SetClipper(target, 1);
    try testing.expectEqual(w32.DD_OK, surface_GetClipper(target, &clipper));
    try testing.expectEqual(&global_clipper, clipper.?);

    // DDCAPS of the first version, which the guest's own data follows.
    var caps: [96]u32 = @splat(7);
    caps[0] = 316;
    try testing.expectEqual(w32.DD_OK, ddraw_GetCaps(&global_ddraw, @intFromPtr(&caps), 0));
    try testing.expectEqual([3]u32{ video_memory, 0, 7 }, .{ caps[15], caps[78], caps[79] });
    try testing.expect(caps[1] & 0x40 != 0);

    // A guest that waits for the vertical blank by polling sees it come and go.
    var seen = [2]bool{ false, false };
    while (!seen[0] or !seen[1]) {
        _ = ddraw_GetVerticalBlankStatus(&global_ddraw, &out);
        seen[out] = true;
    }
    while (ddraw_GetScanLine(&global_ddraw, &out) != w32.DD_OK) {}
    try testing.expect(out < display_surface.height);

    try testing.expectEqual(DDERR_UNSUPPORTEDMODE, ddraw_SetDisplayMode(&global_ddraw, 640, 480, 24, 0, 0));
    try testing.expectEqual(@as(u32, 32), display_surface.bpp);
}

test "an 8bpp mode keeps indices, and the screen follows the palette" {
    var screen: TestScreen = undefined;
    screen.init();
    defer screen.deinit();
    var environment = env.Environment.init(testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const user32 = @import("user32/state.zig");
    const client = .{ user32.getCurrentClientWidth(), user32.getCurrentClientHeight() };
    defer {
        user32.setCurrentClientWidth(client[0]);
        user32.setCurrentClientHeight(client[1]);
    }
    try testing.expectEqual(w32.DD_OK, ddraw_SetDisplayMode(&global_ddraw, 16, 8, 8, 0, 0));

    // PALETTEENTRYs: entry i is red i, green 1, blue 2.
    var entries: [256]u32 = undefined;
    for (&entries, 0..) |*entry, i| entry.* = @as(u32, @intCast(i)) | 0x00020100;
    var made: ?*IDirectDrawPalette = null;
    try testing.expectEqual(DDERR_UNSUPPORTED, ddraw_CreatePalette(&global_ddraw, 1, @intFromPtr(&entries), &made, 0));
    try testing.expectEqual(@as(?*IDirectDrawPalette, null), made);
    try testing.expectEqual(w32.DD_OK, ddraw_CreatePalette(&global_ddraw, DDPCAPS_8BIT | DDPCAPS_ALLOW256, @intFromPtr(&entries), &made, 0));
    const palette = made.?;

    var desc: w32.DDSURFACEDESC = .{};
    var opened: ?*IDirectDrawSurface = null;
    try testing.expectEqual(w32.DD_OK, ddraw_CreateSurface(&global_ddraw, @intFromPtr(&desc), &opened, 0));
    const primary = opened.?;
    defer _ = surface_Release(primary);
    const back = primary.attached.?;
    try testing.expectEqual(DDERR_NOPALETTEATTACHED, surface_GetPalette(primary, &made));
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, surface_SetPalette(primary, 1));
    try testing.expectEqual(w32.DD_OK, surface_SetPalette(primary, @intFromPtr(palette)));
    try testing.expectEqual(w32.DD_OK, surface_GetPalette(primary, &made));
    try testing.expectEqual(palette, made.?);
    try testing.expectEqual(@as(u32, 2), palette_Release(palette));
    var caps: u32 = 0;
    try testing.expectEqual(w32.DD_OK, palette_GetCaps(palette, &caps));
    try testing.expectEqual(@as(u32, 0x54), caps);

    // The guest writes indices to the back buffer, and Flip shows their colors.
    try testing.expectEqual(w32.DD_OK, surface_Lock(back, 0, @intFromPtr(&desc), 0, 0));
    try testing.expectEqual([4]u32{ 16, 8, 0x60, 0 }, .{ desc.lPitch, desc.ddpfPixelFormat.dwRGBBitCount, desc.ddpfPixelFormat.dwFlags, desc.ddpfPixelFormat.dwRBitMask });
    const pixels: [*]u8 = @ptrFromInt(@as(usize, desc.lpSurface));
    for (pixels[0 .. 16 * 8], 0..) |*px, i| px.* = @intCast(i);
    try testing.expectEqual(w32.DD_OK, surface_Unlock(back, 0));
    try testing.expectEqual(w32.DD_OK, surface_Flip(primary, 0, 0));
    try testing.expectEqual([3]u32{ 0xFF000102, 0xFF010102, 0xFF110102 }, .{ screen.shown()[0], screen.shown()[1], screen.shown()[17] });

    // Two entries of one color: a copy keeps their indices apart, in any palette.
    entries[7] = entries[6];
    try testing.expectEqual(w32.DD_OK, palette_SetEntries(palette, 0, 7, 1, @intFromPtr(&entries[7])));
    try testing.expectEqual(@as(u32, 0xFF060102), screen.shown()[7]);
    const sprite = try TestScreen.surface(4, 1);
    defer _ = surface_Release(sprite);
    try testing.expectEqual(w32.DD_OK, ddraw_CreatePalette(&global_ddraw, DDPCAPS_8BIT, @intFromPtr(&entries), &made, 0));
    const own = made.?;
    try testing.expectEqual(w32.DD_OK, surface_SetPalette(sprite, @intFromPtr(own)));
    try testing.expectEqual(@as(u32, 1), palette_Release(own));
    memoryView(sprite).?.buf[0..4].* = .{ 6, 7, 0, 9 };
    _ = surface_SetColorKey(sprite, DDCKEY_SRCBLT, @intFromPtr(&[2]u32{ 0, 0 }));
    try testing.expectEqual(w32.DD_OK, surface_BltFast(primary, 1, 2, @intFromPtr(sprite), 0, 1));
    try testing.expectEqual([6]u8{ 32, 6, 7, 35, 9, 37 }, memoryView(primary).?.buf[32..38].*);
    try testing.expectEqual([6]u32{ 0xFF200102, 0xFF060102, 0xFF060102, 0xFF230102, 0xFF090102, 0xFF250102 }, screen.shown()[32..38].*);

    // New colors show without another draw.
    try testing.expectEqual(w32.DD_OK, palette_SetEntries(palette, 0, 9, 1, @intFromPtr(&@as(u32, 0x04332211))));
    try testing.expectEqual(@as(u32, 0xFF112233), screen.shown()[36]);
    var got: [2]u32 = undefined;
    try testing.expectEqual(w32.DD_OK, palette_GetEntries(palette, 0, 8, 2, @intFromPtr(&got)));
    try testing.expectEqual([2]u32{ 0x00020108, 0x04332211 }, got);
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, palette_SetEntries(palette, 0, 255, 2, @intFromPtr(&got)));

    // A fill takes an index, and a mirrored copy shows all it drew.
    try testing.expectEqual(w32.DD_OK, surface_Blt(primary, @intFromPtr(&[4]i32{ 0, 0, 2, 1 }), 0, 0, 0x400, @intFromPtr(&fillEffect(200))));
    try testing.expectEqual([3]u32{ 0xFFC80102, 0xFFC80102, 0xFF020102 }, screen.shown()[0..3].*);
    var mirror = fillEffect(0);
    mirror[1] = 2; // DDBLTFX_MIRRORLEFTRIGHT
    try testing.expectEqual(w32.DD_OK, surface_Blt(primary, @intFromPtr(&[4]i32{ 4, 0, 8, 1 }), @intFromPtr(sprite), 0, 0x800, @intFromPtr(&mirror)));
    try testing.expectEqual([5]u32{ 0xFF112233, 0xFF000102, 0xFF060102, 0xFF060102, 0xFF080102 }, screen.shown()[4..9].*);

    // GDI finds the nearest color of the surface's own palette.
    var dc: u32 = 0;
    const drawing = @import("gdi32/drawing.zig");
    try testing.expectEqual(w32.DD_OK, surface_GetDC(primary, &dc));
    _ = drawing.SetPixel(dc, 15, 7, 0x000201F0);
    try testing.expectEqual(@as(u32, 0x332211), drawing.GetPixel(dc, 36 % 16, 2));
    try testing.expectEqual(w32.DD_OK, surface_ReleaseDC(primary, dc));
    try testing.expectEqual(@as(u8, 0xF0), memoryView(primary).?.buf[127]);
    try testing.expectEqual(@as(u32, 0xFFF00102), screen.shown()[127]);
    try testing.expectEqual(w32.DD_OK, surface_GetDC(sprite, &dc));
    // Without DDPCAPS_ALLOW256 the last entry is white.
    _ = drawing.SetPixel(dc, 0, 0, 0xFFFFFF);
    try testing.expectEqual(w32.DD_OK, surface_ReleaseDC(sprite, dc));
    try testing.expectEqual(@as(u8, 255), memoryView(sprite).?.buf[0]);

    // So does GDI on the DC of a window, whose pixels stay when the guest draws on.
    _ = drawing.SetPixel(0, 3, 3, 0x000201F1);
    try testing.expectEqual(w32.DD_OK, surface_BltFast(primary, 0, 0, @intFromPtr(sprite), 0, 0));
    try testing.expectEqual(@as(u32, 0xFFF10102), screen.shown()[3 * 16 + 3]);
    try testing.expectEqual(@as(u8, 0xF1), memoryView(primary).?.buf[3 * 16 + 3]);
    try testing.expectEqual(@as(u32, 0x000201F1), drawing.GetPixel(0, 3, 3));

    // The surface keeps the palette that the guest releases.
    try testing.expectEqual(@as(u32, 1), palette_Release(palette));
    try testing.expectEqual(w32.DD_OK, surface_SetPalette(primary, 0));
    try testing.expectEqual(@as(u32, 0), palette.refs);
    try testing.expectEqual(w32.DD_OK, ddraw_SetDisplayMode(&global_ddraw, 16, 8, 32, 0, 0));
    try testing.expectEqual(DDERR_INVALIDPIXELFORMAT, surface_SetPalette(primary, @intFromPtr(own)));
}
