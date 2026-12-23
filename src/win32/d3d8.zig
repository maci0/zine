const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const renderer = @import("../gui/renderer.zig");
const com = @import("com.zig");
const noop = com.noop;
const method = com.method;
const failing = com.failing;
const state = @import("kernel32/state.zig");
const w32 = @import("constants.zig");
const w32cc = @import("../calling_convention.zig");

const D3DERR_NOTFOUND: u32 = 0x88760866;
const D3DERR_NOTAVAILABLE: u32 = 0x8876086A;

// --- IDirect3D8 COM Interface ---

const IDirect3D8 = extern struct {
    lpVtbl: *const IDirect3D8Vtbl,
};

const IDirect3D8Vtbl = extern struct {
    // IUnknown
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    // IDirect3D8
    RegisterSoftwareDevice: u32, // 3
    GetAdapterCount: u32, // 4
    GetAdapterIdentifier: u32, // 5
    GetAdapterModeCount: u32, // 6
    EnumAdapterModes: u32, // 7
    GetAdapterDisplayMode: u32, // 8
    CheckDeviceType: u32, // 9
    CheckDeviceFormat: u32, // 10
    CheckDeviceMultiSampleType: u32, // 11
    CheckDepthStencilMatch: u32, // 12
    GetDeviceCaps: u32, // 13
    GetAdapterMonitor: u32, // 14
    CreateDevice: u32, // 15
};

// --- IDirect3DDevice8 COM Interface ---

const IDirect3DDevice8 = extern struct {
    lpVtbl: *const IDirect3DDevice8Vtbl,
};

// IDirect3DDevice8 has 97 methods (0-96)
// We only implement the ones needed
const IDirect3DDevice8Vtbl = extern struct {
    // IUnknown
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    // IDirect3DDevice8
    TestCooperativeLevel: u32, // 3
    GetAvailableTextureMem: u32, // 4
    ResourceManagerDiscardBytes: u32, // 5
    GetDirect3D: u32, // 6
    GetDeviceCaps: u32, // 7
    GetDisplayMode: u32, // 8
    GetCreationParameters: u32, // 9
    SetCursorProperties: u32, // 10
    SetCursorPosition: u32, // 11
    ShowCursor: u32, // 12
    CreateAdditionalSwapChain: u32, // 13
    Reset: u32, // 14
    Present: u32, // 15
    GetBackBuffer: u32, // 16
    GetRasterStatus: u32, // 17
    SetGammaRamp: u32, // 18
    GetGammaRamp: u32, // 19
    CreateTexture: u32, // 20
    CreateVolumeTexture: u32, // 21
    CreateCubeTexture: u32, // 22
    CreateVertexBuffer: u32, // 23
    CreateIndexBuffer: u32, // 24
    CreateRenderTarget: u32, // 25
    CreateDepthStencilSurface: u32, // 26
    CreateImageSurface: u32, // 27
    CopyRects: u32, // 28
    UpdateTexture: u32, // 29
    GetFrontBuffer: u32, // 30
    SetRenderTarget: u32, // 31
    GetRenderTarget: u32, // 32
    GetDepthStencilSurface: u32, // 33
    BeginScene: u32, // 34
    EndScene: u32, // 35
    Clear: u32, // 36
    SetTransform: u32, // 37
    GetTransform: u32, // 38
    MultiplyTransform: u32, // 39
    SetViewport: u32, // 40
    GetViewport: u32, // 41
    SetMaterial: u32, // 42
    GetMaterial: u32, // 43
    SetLight: u32, // 44
    GetLight: u32, // 45
    LightEnable: u32, // 46
    GetLightEnable: u32, // 47
    SetClipPlane: u32, // 48
    GetClipPlane: u32, // 49
    SetRenderState: u32, // 50
    GetRenderState: u32, // 51
    BeginStateBlock: u32, // 52
    EndStateBlock: u32, // 53
    ApplyStateBlock: u32, // 54
    CaptureStateBlock: u32, // 55
    DeleteStateBlock: u32, // 56
    CreateStateBlock: u32, // 57
    SetClipStatus: u32, // 58
    GetClipStatus: u32, // 59
    GetTexture: u32, // 60
    SetTexture: u32, // 61
    GetTextureStageState: u32, // 62
    SetTextureStageState: u32, // 63
    ValidateDevice: u32, // 64
    GetInfo: u32, // 65
    SetPaletteEntries: u32, // 66
    GetPaletteEntries: u32, // 67
    SetCurrentTexturePalette: u32, // 68
    GetCurrentTexturePalette: u32, // 69
    DrawPrimitive: u32, // 70
    DrawIndexedPrimitive: u32, // 71
    DrawPrimitiveUP: u32, // 72
    DrawIndexedPrimitiveUP: u32, // 73
    ProcessVertices: u32, // 74
    CreateVertexShader: u32, // 75
    SetVertexShader: u32, // 76
    GetVertexShader: u32, // 77
    DeleteVertexShader: u32, // 78
    SetVertexShaderConstant: u32, // 79
    GetVertexShaderConstant: u32, // 80
    GetVertexShaderDeclaration: u32, // 81
    GetVertexShaderFunction: u32, // 82
    SetStreamSource: u32, // 83
    GetStreamSource: u32, // 84
    SetIndices: u32, // 85
    GetIndices: u32, // 86
    CreatePixelShader: u32, // 87
    SetPixelShader: u32, // 88
    GetPixelShader: u32, // 89
    DeletePixelShader: u32, // 90
    SetPixelShaderConstant: u32, // 91
    GetPixelShaderConstant: u32, // 92
    GetPixelShaderFunction: u32, // 93
    DrawRectPatch: u32, // 94
    DrawTriPatch: u32, // 95
    DeletePatch: u32, // 96
};

// --- Generic D3D8 Resource (fake texture/surface/VB/IB) ---
// A minimal COM object with a large vtable full of typed noops.
// Resource identity and storage survive lock/unlock calls.

/// D3DRESOURCETYPE.
const ResourceType = enum(u32) { surface = 1, texture = 3, vertex_buffer = 6, index_buffer = 7 };

const D3D8Resource = extern struct {
    lpVtbl: *const [64]u32, // large enough for any D3D8 sub-object vtable
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = w32.D3DFMT_X8R8G8B8,
    usage: u32 = 0,
    pool: u32 = 0,
    parent: ?*D3D8Resource = null,
    data: ?[*]u8 = null,
    data_len: usize = 0,
    kind: ResourceType = .surface,
    fvf: u32 = 0,
    /// Its pixels are those of `surface_buffer`.
    is_back_buffer: bool = false,
    /// References of the guest and of surfaces that have this as `parent`. The
    /// slot and its `data` are free again at 0.
    refs: u32 = 0,
};

var resource_vtbl: [64]u32 = undefined;
var texture_vtbl: [64]u32 = undefined;
var surface_vtbl: [64]u32 = undefined;

/// Max texture edge, matching the MaxTextureWidth/Height fillD3D8Caps
/// advertises: a CreateTexture past it can never be served by the
/// caps-honouring guest, and its LockRect would allocate guest-sized
/// storage lazily. Refuse at creation instead.
pub const max_texture_edge: u32 = 2048;
/// Cap on one vertex/index buffer: resourceData allocates the full
/// data_len on first Lock, so an unbounded Length is a host allocation
/// sized by one guest argument, checked only when Lock happens.
pub const max_buffer_bytes: u32 = 64 * 1024 * 1024;
/// Cap on one texture surface. CreateTexture already refuses edges past
/// max_texture_edge, but resource_LockRect derives data_len from
/// surface_GetDesc for a surface copied from an arbitrary D3D8Resource
/// (GetSurfaceLevel) and resourceData allocates that length lazily with
/// the check absent. 2048x2048 32bpp is the largest surface the
/// advertised caps can describe; the effective allocation bound in
/// resourceData is the larger of this and max_buffer_bytes.
pub const max_texture_bytes: u32 = 2048 * 2048 * 4;

fn surfaceBufferBytes() usize {
    const w = renderer.frameWidth();
    const h = renderer.frameHeight();
    if (w == 0 or h == 0) return renderer.framebuf_bytes;
    const area = @as(u64, w) * h * 4;
    return @intCast(@min(area, @as(u64, renderer.framebuf_bytes)));
}

/// Cap on live D3D8 resources (textures, surfaces, vertex/index
/// buffers). Every Create* previously `raw_alloc`'d a fresh struct whose
/// Release was a generic noop returning 0, so a guest streaming
/// textures per frame grew the host heap without bound until OOM. The
/// cap mirrors the DDraw surface pool (256); past it, creation fails
/// with OUTOFVIDEOMEMORY like a real driver at capacity.
pub const max_resources = 256;
var resource_pool: [max_resources]D3D8Resource = @as([max_resources]D3D8Resource, @splat(.{ .lpVtbl = &resource_vtbl }));
var resource_pool_mutex: @import("../runtime.zig").Mutex = .{};

fn allocResource() ?*D3D8Resource {
    resource_pool_mutex.lock();
    defer resource_pool_mutex.unlock();
    for (&resource_pool) |*slot| {
        if (slot.refs != 0) continue;
        slot.* = .{ .lpVtbl = &resource_vtbl, .width = renderer.frameWidth(), .height = renderer.frameHeight(), .refs = 1 };
        return slot;
    }
    return null;
}

/// Drops one reference and returns how many are left. The last one frees the
/// resource and the reference it has to its parent. A resource without any, or
/// one that a test keeps outside the pool, stays as it is.
fn releaseResource(this: *D3D8Resource) u32 {
    resource_pool_mutex.lock();
    defer resource_pool_mutex.unlock();
    var resource = this;
    while (true) {
        if (resource.refs == 0) return 0;
        resource.refs -= 1;
        if (resource.refs != 0 or @intFromPtr(resource) -% @intFromPtr(&resource_pool) >= @sizeOf(@TypeOf(resource_pool))) break;
        const parent = resource.parent;
        if (resource.data) |data| @import("shared.zig").raw_free(@ptrCast(data));
        resource.* = .{ .lpVtbl = &resource_vtbl };
        resource = parent orelse break;
    }
    return this.refs;
}

// --- Instances ---

var global_d3d8: IDirect3D8 = undefined;
var global_d3d8_device: IDirect3DDevice8 = undefined;

var d3d8_vtbl: IDirect3D8Vtbl = undefined;
var device_vtbl: IDirect3DDevice8Vtbl = undefined;

// --- IDirect3D8 Implementations ---

fn d3d8_QueryInterface(this: *IDirect3D8, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = riid;
    ppvObj.* = @ptrCast(this);
    return w32.S_OK;
}

fn d3d8_AddRef(_: *IDirect3D8) callconv(w32cc.WINAPI) u32 {
    return 1;
}

fn d3d8_GetAdapterCount(_: *IDirect3D8) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterCount -> 1\n", .{});
    return 1;
}

fn d3d8_GetAdapterIdentifier(_: *IDirect3D8, Adapter: u32, Flags: u32, pIdentifier: usize) callconv(w32cc.WINAPI) i32 {
    _ = Adapter;
    _ = Flags;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterIdentifier\n", .{});
    if (pIdentifier != 0) {
        // D3DADAPTER_IDENTIFIER8: Driver[512], Description[512], ...
        const buf = @as([*]u8, @ptrFromInt(pIdentifier));
        @memset(buf[0 .. 1024 + 44], 0); // D3DADAPTER_IDENTIFIER8 is 1068 bytes.
        const driver = "Zine Virtual GPU";
        @memcpy(buf[0..driver.len], driver);
        const desc = "Zine D3D8 Emulation";
        @memcpy(buf[512 .. 512 + desc.len], desc);
    }
    return w32.D3D_OK;
}

const adapter_modes = [_][2]u32{ .{ 640, 480 }, .{ 800, 600 }, .{ 1024, 768 } };

fn displayMode(width: u32, height: u32) w32.D3DDISPLAYMODE {
    return .{ .Width = width, .Height = height, .RefreshRate = 60, .Format = w32.D3DFMT_X8R8G8B8 };
}

fn d3d8_GetAdapterModeCount(_: *IDirect3D8, Adapter: u32) callconv(w32cc.WINAPI) u32 {
    _ = Adapter;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterModeCount -> 3\n", .{});
    return adapter_modes.len;
}

fn d3d8_EnumAdapterModes(_: *IDirect3D8, Adapter: u32, Mode: u32, pMode: usize) callconv(w32cc.WINAPI) i32 {
    _ = Adapter;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::EnumAdapterModes(mode={d})\n", .{Mode});
    if (pMode == 0) return @as(i32, @bitCast(w32.D3DERR_INVALIDCALL));
    if (Mode >= adapter_modes.len) return @as(i32, @bitCast(w32.D3DERR_INVALIDCALL));
    @as(*align(1) w32.D3DDISPLAYMODE, @ptrFromInt(pMode)).* = displayMode(adapter_modes[Mode][0], adapter_modes[Mode][1]);
    return w32.D3D_OK;
}

fn d3d8_GetAdapterDisplayMode(_: *IDirect3D8, Adapter: u32, pMode: usize) callconv(w32cc.WINAPI) i32 {
    _ = Adapter;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterDisplayMode\n", .{});
    if (pMode != 0) @as(*align(1) w32.D3DDISPLAYMODE, @ptrFromInt(pMode)).* = displayMode(800, 600);
    return w32.D3D_OK;
}

fn d3d8_GetDeviceCaps(_: *IDirect3D8, Adapter: u32, DeviceType: u32, pCaps: usize) callconv(w32cc.WINAPI) i32 {
    _ = Adapter;
    _ = DeviceType;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetDeviceCaps\n", .{});
    if (pCaps != 0) {
        fillD3D8Caps(pCaps);
    }
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (emulated device capabilities).
/// D3DCAPS8 has 53 four-byte fields; D3DCAPS9's larger size corrupts the caller's stack.
fn fillD3D8Caps(pCaps: usize) void {
    @as(*align(1) [53]u32, @ptrFromInt(pCaps)).* = caps;
}

const caps: [53]u32 = blk: {
    var c: [53]u32 = @splat(0);
    c[0] = w32.D3DDEVTYPE_HAL; // DeviceType
    c[2] = 0x00020000; // Caps: D3DCAPS_READ_SCANLINE
    c[3] = 0x00080000; // Caps2: D3DCAPS2_CANRENDERWINDOWED
    c[5] = 0x00000001; // PresentationIntervals: D3DPRESENT_INTERVAL_ONE
    c[7] = 0x001BBEF0; // DevCaps: HAL capabilities
    c[8] = 0x000000B2; // PrimitiveMiscCaps
    c[9] = 0x07672191; // RasterCaps
    c[10] = 0xFF; // ZCmpCaps: all compare funcs
    c[11] = 0x1FFF; // SrcBlendCaps
    c[12] = 0x1FFF; // DestBlendCaps
    c[13] = 0xFF; // AlphaCmpCaps
    c[14] = 0x0207000E; // ShadeCaps
    c[15] = 0x00004401; // TextureCaps: no cube or volume textures
    c[16] = 0x07030700; // TextureFilterCaps
    c[19] = 0x3F; // TextureAddressCaps
    c[21] = 0x1F; // LineCaps
    c[22] = max_texture_edge; // MaxTextureWidth
    c[23] = max_texture_edge; // MaxTextureHeight
    c[25] = 8192; // MaxTextureRepeat
    c[26] = 2048; // MaxTextureAspectRatio
    c[27] = 16; // MaxAnisotropy
    c[28] = @bitCast(@as(f32, 1.0e10)); // MaxVertexW
    c[34] = 0xFF; // StencilCaps
    c[35] = 0x000F0008; // FVFCaps: 8 texcoords
    c[36] = 0x03FFFFFF; // TextureOpCaps
    c[37] = 8; // MaxTextureBlendStages
    c[38] = 8; // MaxSimultaneousTextures
    c[39] = 0x0000013F; // VertexProcessingCaps
    c[40] = 8; // MaxActiveLights
    c[41] = 6; // MaxUserClipPlanes
    c[42] = 4; // MaxVertexBlendMatrices
    c[44] = @bitCast(@as(f32, 256.0)); // MaxPointSize
    c[45] = 0x000FFFFF; // MaxPrimitiveCount
    c[46] = 0x000FFFFF; // MaxVertexIndex
    c[47] = 16; // MaxStreams
    c[48] = 256; // MaxStreamStride
    c[50] = 96; // MaxVertexShaderConst
    c[52] = @bitCast(@as(f32, 1.0)); // MaxPixelShaderValue
    break :blk c;
};

fn d3d8_GetAdapterMonitor(_: *IDirect3D8, Adapter: u32) callconv(w32cc.WINAPI) usize {
    _ = Adapter;
    return 0xBEEF0020; // Fake HMONITOR
}

var surface_buffer: []u8 = &[_]u8{};

/// Fill `dst` with `bytes` repeated: one splat plus a copy per row. The
/// result is byte-identical to the per-pixel clear loop it replaces
/// (each pixel [b,g,r,255]), with the loop count kept at row granularity.
fn fillRows(dst: []u8, bytes: [4]u8) void {
    const row: [16]u8 = bytes ++ bytes ++ bytes ++ bytes;
    var off: usize = 0;
    while (off + 16 <= dst.len) : (off += 16) @memcpy(dst[off..][0..16], &row);
    while (off + 4 <= dst.len) : (off += 4) @memcpy(dst[off..][0..4], &bytes);
}

fn d3d8_CreateDevice(_: *IDirect3D8, Adapter: u32, DeviceType: u32, hFocusWindow: usize, BehaviorFlags: u32, pPresentationParameters: usize, ppReturnedDeviceInterface: *?*IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::CreateDevice\n", .{});

    // Read presentation parameters for resolution
    if (pPresentationParameters != 0) {
        const pp = @as(*align(1) const w32.D3DPRESENT_PARAMETERS, @ptrFromInt(pPresentationParameters));
        if (pp.BackBufferWidth > 0 and pp.BackBufferHeight > 0) {
            renderer.setResolution(pp.BackBufferWidth, pp.BackBufferHeight);
            if (trace.enable_tracing) trace.print("D3D8: CreateDevice resolution: {d}x{d}\n", .{ pp.BackBufferWidth, pp.BackBufferHeight });
        }
    }

    if (!ensureSurfaceBuffer()) return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    creation_parameters = .{ Adapter, DeviceType, @truncate(hFocusWindow), BehaviorFlags };
    ppReturnedDeviceInterface.* = &global_d3d8_device;
    return w32.D3D_OK;
}

/// D3DDEVICE_CREATION_PARAMETERS: adapter, device type, focus window, flags.
var creation_parameters: [4]u32 = @splat(0);

// --- IDirect3DDevice8 Implementations ---

fn device_GetCreationParameters(_: *IDirect3DDevice8, output: *align(1) [4]u32) callconv(w32cc.WINAPI) i32 {
    output.* = creation_parameters;
    return 0;
}

fn device_GetAvailableTextureMem(_: *IDirect3DDevice8) callconv(w32cc.WINAPI) u32 {
    return 128 * 1024 * 1024; // 128MB
}

fn device_GetDeviceCaps(_: *IDirect3DDevice8, pCaps: usize) callconv(w32cc.WINAPI) i32 {
    if (pCaps != 0) {
        fillD3D8Caps(pCaps);
    }
    return 0;
}

fn device_GetDisplayMode(_: *IDirect3DDevice8, pMode: usize) callconv(w32cc.WINAPI) i32 {
    if (pMode != 0) @as(*align(1) w32.D3DDISPLAYMODE, @ptrFromInt(pMode)).* = displayMode(renderer.frameWidth(), renderer.frameHeight());
    return 0;
}

fn device_Reset(_: *IDirect3DDevice8, pPresentationParameters: usize) callconv(w32cc.WINAPI) i32 {
    // Adopt the new back-buffer size (0 keeps the current surface) and
    // refresh the framebuffer. Old code ignored the params entirely, so a
    // resize via Reset left the guest rendering at the stale size.
    if (pPresentationParameters != 0) {
        const pp = @as(*align(1) const w32.D3DPRESENT_PARAMETERS, @ptrFromInt(pPresentationParameters)).*;
        if (pp.BackBufferWidth != 0 and pp.BackBufferHeight != 0) {
            renderer.setResolution(pp.BackBufferWidth, pp.BackBufferHeight);
        }
        // Device reset invalidates any cached picture: refill is done by
        // setResolution above (btnface fill); surface_buffer is re-cleared
        // by the guest's next Clear.
    }
    return 0;
}

/// Grow `surface_buffer` to cover the current frame, keeping the old
/// buffer when allocation fails. Returns false when the buffer is still
/// too small: callers then fail the call instead of silently
/// presenting/clearing a stale smaller frame after a resize to a
/// larger back buffer. With no environment (tests swap in stack
/// buffers) the caller owns sizing and this returns false.
fn ensureSurfaceBuffer() bool {
    const need = surfaceBufferBytes();
    if (surface_buffer.len >= need) return true;
    if (state.global_env == null) return false;
    const fresh = com.allocLockable(need) orelse return false;
    @memcpy(fresh[0..surface_buffer.len], surface_buffer);
    if (surface_buffer.len > 0) @import("shared.zig").raw_free(surface_buffer.ptr);
    surface_buffer = fresh;
    return true;
}

/// The frame-sized part of `surface_buffer`, or null when it cannot be served.
fn frameSurface() ?[]u8 {
    const bytes = @as(usize, renderer.frameWidth() * renderer.frameHeight()) * 4;
    if (!ensureSurfaceBuffer() or surface_buffer.len < bytes) return null;
    return surface_buffer[0..bytes];
}

fn device_Present(_: *IDirect3DDevice8, pSourceRect: usize, pDestRect: usize, hDestWindowOverride: usize, pDirtyRegion: usize) callconv(w32cc.WINAPI) i32 {
    _ = pSourceRect;
    _ = pDestRect;
    _ = hDestWindowOverride;
    _ = pDirtyRegion;
    const frame = frameSurface() orelse return @bitCast(w32.D3DERR_INVALIDCALL);
    // Both are BGRA, but the top byte of a back buffer pixel is unused and that
    // of the framebuffer is an alpha. setResolution keeps global_framebuf at
    // least a frame long, but a run without a GUI has none.
    if (renderer.global_framebuf.len < frame.len) return 0;
    @import("display_surface.zig").unpack32Block(frame.ptr, renderer.global_framebuf.ptr, frame.len / 4);
    renderer.presentFrame();
    return 0;
}

fn device_Clear(_: *IDirect3DDevice8, Count: u32, pRects: usize, Flags: u32, Color: u32, Z: f32, Stencil: u32) callconv(w32cc.WINAPI) i32 {
    _ = Count;
    _ = pRects;
    _ = Flags;
    _ = Z;
    _ = Stencil;
    const frame = frameSurface() orelse return @bitCast(w32.D3DERR_INVALIDCALL);
    // An ARGB color word is B,G,R,A in memory, the buffer's byte order.
    fillRows(frame, @bitCast(Color | 0xFF000000));
    return 0;
}

/// Stored D3D8 viewport (see device_SetViewport). D3D8 draws are no-ops in
/// this stub (no rasterizer), but GetViewport must round-trip what the guest
/// set instead of always reporting the full surface.
var d3d8_viewport: w32.D3DVIEWPORT8 = .{};

fn device_SetViewport(_: *IDirect3DDevice8, pViewport: usize) callconv(w32cc.WINAPI) i32 {
    if (pViewport != 0) {
        d3d8_viewport = @as(*align(1) const w32.D3DVIEWPORT8, @ptrFromInt(pViewport)).*;
    }
    return 0;
}

fn device_GetViewport(_: *IDirect3DDevice8, pViewport: usize) callconv(w32cc.WINAPI) i32 {
    if (pViewport != 0) {
        const vp = @as(*align(1) w32.D3DVIEWPORT8, @ptrFromInt(pViewport));
        // Round-trip the guest viewport; before any SetViewport report the
        // full surface (Width/Height 0 in the stored struct means unset).
        if (d3d8_viewport.Width != 0 and d3d8_viewport.Height != 0) {
            vp.* = d3d8_viewport;
        } else {
            vp.X = 0;
            vp.Y = 0;
            vp.Width = renderer.frameWidth();
            vp.Height = renderer.frameHeight();
            vp.MinZ = 0.0;
            vp.MaxZ = 1.0;
        }
    }
    return 0;
}

/// Stored D3D8 render states (sparse; 0 = D3D8 default for booleans).
/// D3D8 draws are no-ops in this stub, but Set/Get must round-trip so guests
/// that read back ALPHABLENDENABLE/ZENABLE etc. see what they set.
var d3d8_render_states: [256]u32 = @splat(0);

fn device_SetRenderState(_: *IDirect3DDevice8, State: u32, Value: u32) callconv(w32cc.WINAPI) i32 {
    if (State < d3d8_render_states.len) d3d8_render_states[State] = Value;
    return 0;
}

fn device_GetRenderState(_: *IDirect3DDevice8, State: u32, pValue: usize) callconv(w32cc.WINAPI) i32 {
    if (pValue != 0) {
        @as(*align(1) u32, @ptrFromInt(pValue)).* = if (State < d3d8_render_states.len) d3d8_render_states[State] else 0;
    }
    return 0;
}

// --- Device methods that return resource objects ---

fn device_GetDirect3D(_: *IDirect3DDevice8, ppD3D8: *?*IDirect3D8) callconv(w32cc.WINAPI) i32 {
    ppD3D8.* = &global_d3d8;
    return 0;
}

fn validTextureSize(Width: u32, Height: u32) bool {
    return Width != 0 and Height != 0 and Width <= max_texture_edge and Height <= max_texture_edge;
}

/// Creates a pooled image resource, or nulls `out` and fails.
fn createImage(out: *?*D3D8Resource, vtbl: *const [64]u32, width: u32, height: u32, format: u32, usage: u32, pool: u32) i32 {
    out.* = null;
    if (!validTextureSize(width, height)) return @bitCast(w32.D3DERR_INVALIDCALL);
    const image = allocResource() orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    image.lpVtbl = vtbl;
    if (vtbl == &texture_vtbl) image.kind = .texture;
    image.width = width;
    image.height = height;
    image.format = format;
    image.usage = usage;
    image.pool = pool;
    out.* = image;
    return 0;
}

/// Creates a pooled vertex or index buffer, or nulls `out` and fails.
fn createBuffer(out: *?*D3D8Resource, description: D3D8Resource) i32 {
    out.* = null;
    if (description.data_len == 0 or description.data_len > max_buffer_bytes) return @bitCast(w32.D3DERR_INVALIDCALL);
    const buffer = allocResource() orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    buffer.* = description;
    buffer.refs = 1;
    out.* = buffer;
    return 0;
}

/// Hands out a frame-sized surface: the back buffer, or a stand-in for the depth
/// buffer, which there is none of.
fn returnFrameSurface(out: *?*D3D8Resource, is_back_buffer: bool) i32 {
    out.* = allocResource();
    const surface = out.* orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    surface.lpVtbl = &surface_vtbl;
    surface.is_back_buffer = is_back_buffer;
    return 0;
}

fn device_CreateTexture(_: *IDirect3DDevice8, Width: u32, Height: u32, Levels: u32, Usage: u32, Format: u32, Pool: u32, ppTexture: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = Levels;
    if (trace.enable_tracing) trace.print("D3D8: CreateTexture({d}x{d}, format={d})\n", .{ Width, Height, Format });
    return createImage(ppTexture, &texture_vtbl, Width, Height, Format, Usage, Pool);
}

fn device_CreateVertexBuffer(_: *IDirect3DDevice8, Length: u32, Usage: u32, FVF: u32, Pool: u32, ppVB: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D8: CreateVertexBuffer(len={d})\n", .{Length});
    const D3DFMT_VERTEXDATA = 100;
    return createBuffer(ppVB, .{ .lpVtbl = &resource_vtbl, .kind = .vertex_buffer, .format = D3DFMT_VERTEXDATA, .usage = Usage, .pool = Pool, .data_len = Length, .fvf = FVF });
}

fn device_CreateIndexBuffer(_: *IDirect3DDevice8, Length: u32, Usage: u32, Format: u32, Pool: u32, ppIB: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D8: CreateIndexBuffer(len={d})\n", .{Length});
    return createBuffer(ppIB, .{ .lpVtbl = &resource_vtbl, .kind = .index_buffer, .format = Format, .usage = Usage, .pool = Pool, .data_len = Length });
}

fn device_CreateRenderTarget(_: *IDirect3DDevice8, Width: u32, Height: u32, Format: u32, MultiSample: u32, Lockable: u32, ppSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = MultiSample;
    _ = Lockable;
    if (trace.enable_tracing) trace.print("D3D8: CreateRenderTarget({d}x{d})\n", .{ Width, Height });
    return createImage(ppSurface, &surface_vtbl, Width, Height, Format, 1, 0);
}

fn device_CreateDepthStencilSurface(_: *IDirect3DDevice8, Width: u32, Height: u32, Format: u32, MultiSample: u32, ppSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = MultiSample;
    if (trace.enable_tracing) trace.print("D3D8: CreateDepthStencilSurface({d}x{d})\n", .{ Width, Height });
    return createImage(ppSurface, &surface_vtbl, Width, Height, Format, 2, 0);
}

fn device_CreateImageSurface(_: *IDirect3DDevice8, Width: u32, Height: u32, Format: u32, ppSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    return createImage(ppSurface, &surface_vtbl, Width, Height, Format, 0, 2);
}

fn device_GetBackBuffer(_: *IDirect3DDevice8, BackBuffer: u32, Type: u32, ppBackBuffer: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = BackBuffer;
    _ = Type;
    return returnFrameSurface(ppBackBuffer, true);
}

fn device_GetRenderTarget(_: *IDirect3DDevice8, ppRenderTarget: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    return returnFrameSurface(ppRenderTarget, true);
}

fn device_GetDepthStencilSurface(_: *IDirect3DDevice8, ppZStencilSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    return returnFrameSurface(ppZStencilSurface, false);
}

/// A shader handle is odd, which tells it from an FVF code in SetVertexShader.
var next_shader: std.atomic.Value(u32) = .init(0xBEEF0101);

fn device_CreateVertexShader(_: *IDirect3DDevice8, pDeclaration: usize, pFunction: usize, pHandle: *u32, Usage: u32) callconv(w32cc.WINAPI) i32 {
    _ = pDeclaration;
    _ = pFunction;
    _ = Usage;
    pHandle.* = next_shader.fetchAdd(2, .monotonic);
    return 0;
}

fn device_CreatePixelShader(_: *IDirect3DDevice8, pFunction: usize, pHandle: *u32) callconv(w32cc.WINAPI) i32 {
    _ = pFunction;
    pHandle.* = next_shader.fetchAdd(2, .monotonic);
    return 0;
}

fn resource_AddRef(this: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    resource_pool_mutex.lock();
    defer resource_pool_mutex.unlock();
    this.refs += 1;
    return this.refs;
}

fn resource_Release(this: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    return releaseResource(this);
}

fn resource_GetType(this: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    return @backingInt(this.kind);
}

/// D3DVERTEXBUFFER_DESC, or the D3DINDEXBUFFER_DESC it starts with.
fn buffer_GetDesc(this: *D3D8Resource, output: [*]align(1) u32) callconv(w32cc.WINAPI) i32 {
    output[0..5].* = .{ this.format, @backingInt(this.kind), this.usage, this.pool, @intCast(this.data_len) };
    if (this.kind == .vertex_buffer) output[5] = this.fvf;
    return w32.D3D_OK;
}

// --- Resource method implementations ---

/// Implementation status: Partially implemented (all resources belong to the shared device).
fn resource_GetDevice(_: *D3D8Resource, output: *?*IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    output.* = &global_d3d8_device;
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (one mip level).
fn texture_GetLevelCount(_: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    return 1;
}

const iid_texture8 = [_]u8{ 0x75, 0xd5, 0xcd, 0xe4, 0x66, 0x28, 0x01, 0x4f, 0xb1, 0x2e, 0x7e, 0xec, 0xe1, 0xec, 0x93, 0x58 };
const iid_unknown = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0xc0, 0, 0, 0, 0, 0, 0, 0x46 };

/// Implementation status: Partially implemented (texture and IUnknown containers).
fn surface_GetContainer(this: *D3D8Resource, riid: ?*const [16]u8, output: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    output.* = null;
    const parent = this.parent orelse return @bitCast(@as(u32, 0x80004002));
    const iid = riid orelse return @bitCast(@as(u32, 0x80004002));
    if (!std.mem.eql(u8, iid, &iid_texture8) and !std.mem.eql(u8, iid, &iid_unknown)) return @bitCast(@as(u32, 0x80004002));
    _ = resource_AddRef(parent);
    output.* = parent;
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (unmultisampled RGB and DXT surfaces).
fn surface_GetDesc(this: *D3D8Resource, output: *align(1) [8]u32) callconv(w32cc.WINAPI) i32 {
    const cells: u64 = switch (this.format) {
        0x31545844...0x35545844 => @max(1, (@as(u64, this.width) + 3) / 4) * @max(1, (@as(u64, this.height) + 3) / 4),
        else => @as(u64, this.width) * this.height,
    };
    const bytes: u64 = switch (this.format) {
        20 => 3, // R8G8B8
        21, 22 => 4, // A8R8G8B8, X8R8G8B8
        23...26 => 2, // R5G6B5 through A4R4G4B4
        28 => 1, // A8
        0x31545844 => 8, // DXT1 block
        0x32545844, 0x33545844, 0x34545844, 0x35545844 => 16, // DXT2-5 block
        else => return @bitCast(w32.D3DERR_INVALIDCALL),
    };
    const size = std.math.mul(u64, cells, bytes) catch return @bitCast(w32.D3DERR_INVALIDCALL);
    if (size > std.math.maxInt(u32)) return @bitCast(w32.D3DERR_INVALIDCALL);
    output.* = .{ this.format, 1, this.usage, this.pool, @intCast(size), 0, this.width, this.height };
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (one mip level).
fn texture_GetLevelDesc(this: *D3D8Resource, level: u32, output: *align(1) [8]u32) callconv(w32cc.WINAPI) i32 {
    if (level != 0) return @bitCast(w32.D3DERR_INVALIDCALL);
    return surface_GetDesc(this, output);
}

/// Implementation status: Partially implemented (level zero).
fn surface_LockRect(this: *D3D8Resource, locked: *align(1) w32.D3DLOCKED_RECT, rect: ?*align(1) const w32.RECT, flags: u32) callconv(w32cc.WINAPI) i32 {
    return resource_LockRect(this, 0, locked, rect, flags);
}

/// Implementation status: Partially implemented (one surface level with stable parent identity).
fn resource_GetSurfaceLevel(this: *D3D8Resource, Level: u32, ppSurfaceLevel: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    ppSurfaceLevel.* = null;
    if (Level != 0) return @bitCast(w32.D3DERR_INVALIDCALL);
    const surface = allocResource() orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    surface.* = this.*;
    surface.lpVtbl = &surface_vtbl;
    surface.refs = 1;
    surface.kind = .surface;
    surface.parent = this;
    _ = resource_AddRef(this);
    // The copy shares the parent's lazy data pointer, but the parent
    // owns that block: nulling it here keeps the child's Release from
    // freeing storage the parent still locks through, and LockRect
    // resolves `parent orelse this` and allocates on the owner anyway.
    surface.data = null;
    ppSurfaceLevel.* = surface;
    return w32.D3D_OK;
}

fn resourceData(resource: *D3D8Resource) ?[*]u8 {
    if (resource.is_back_buffer) {
        const frame = frameSurface() orelse return null;
        // One from before a Reset can be larger.
        return if (resource.data_len <= frame.len) frame.ptr else null;
    }
    if (resource.data == null) {
        if (resource.data_len == 0) return null;
        // Vertex/index buffers were capped at creation; textures reach
        // here via LockRect with a GetDesc-derived length. One bound at
        // the allocation site covers both paths before any bytes move.
        if (resource.data_len > max_buffer_bytes and resource.data_len > max_texture_bytes) return null;
        const memory = @import("shared.zig").raw_alloc(resource.data_len) orelse return null;
        resource.data = @ptrCast(memory);
    }
    return resource.data;
}

/// Implementation status: Partially implemented (level zero, rectangular locks).
fn resource_LockRect(this: *D3D8Resource, Level: u32, locked: *align(1) w32.D3DLOCKED_RECT, rect: ?*align(1) const w32.RECT, Flags: u32) callconv(w32cc.WINAPI) i32 {
    _ = Flags;
    locked.* = .{ .Pitch = 0, .pBits = 0 };
    if (Level != 0) return @bitCast(w32.D3DERR_INVALIDCALL);
    const owner = this.parent orelse this;
    var desc: [8]u32 = undefined;
    const result = surface_GetDesc(owner, &desc);
    if (result < 0) return result;
    const compressed = owner.format >= 0x31545844 and owner.format <= 0x35545844;
    const rows = if (compressed) @max(1, (@as(u64, owner.height) + 3) / 4) else owner.height;
    if (rows == 0 or owner.width == 0) return @bitCast(w32.D3DERR_INVALIDCALL);
    const pitch = desc[4] / rows;
    if (pitch > std.math.maxInt(i32)) return @bitCast(w32.D3DERR_INVALIDCALL);
    // Uncompressed bytes-per-pixel is derived from the pitch below; a pitch
    // narrower than the row width truncates to 0 and would silently drop
    // the x term from every rect offset.
    if (!compressed and pitch / owner.width == 0) return @bitCast(w32.D3DERR_INVALIDCALL);
    var offset: usize = 0;
    if (rect) |r| {
        if (r.left < 0 or r.top < 0 or r.right <= r.left or r.bottom <= r.top or r.right > owner.width or r.bottom > owner.height)
            return @bitCast(w32.D3DERR_INVALIDCALL);
        const x: u32 = @intCast(r.left);
        const y: u32 = @intCast(r.top);
        if (compressed and (x % 4 != 0 or y % 4 != 0)) return @bitCast(w32.D3DERR_INVALIDCALL);
        offset = if (compressed) @as(usize, y / 4) * @as(usize, @intCast(pitch)) + @as(usize, x / 4) * (if (owner.format == 0x31545844) @as(usize, 8) else 16) else @as(usize, y) * @as(usize, @intCast(pitch)) + @as(usize, x) * (@as(usize, @intCast(pitch)) / owner.width);
        // A rect that ends on the surface edge lands one row past the buffer:
        // 8x4 at 4 bytes per pixel is 128 bytes, and (0,4) is offset 128.
        if (offset >= desc[4]) return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    owner.data_len = desc[4];
    const data = resourceData(owner) orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    locked.Pitch = @intCast(pitch);
    locked.pBits = @intCast(@import("../x86/memory.zig").hostToGuest(@intFromPtr(data + offset)));
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (persistent storage; lock flags are ignored).
fn resource_VBLock(this: *D3D8Resource, OffsetToLock: u32, SizeToLock: u32, ppbData: *?*anyopaque, Flags: u32) callconv(w32cc.WINAPI) i32 {
    _ = Flags;
    ppbData.* = null;
    if (OffsetToLock >= this.data_len or SizeToLock > this.data_len - OffsetToLock) return @bitCast(w32.D3DERR_INVALIDCALL);
    const data = resourceData(this) orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    ppbData.* = @ptrCast(data + OffsetToLock);
    return w32.D3D_OK;
}

/// --- Registration ---
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    d3d8_vtbl = .{
        .QueryInterface = method(d3d8_QueryInterface),
        .AddRef = method(d3d8_AddRef),
        .Release = noop(1, null),
        .RegisterSoftwareDevice = noop(2, null), // this, pInitializeFunction
        .GetAdapterCount = method(d3d8_GetAdapterCount),
        .GetAdapterIdentifier = method(d3d8_GetAdapterIdentifier),
        .GetAdapterModeCount = method(d3d8_GetAdapterModeCount),
        .EnumAdapterModes = method(d3d8_EnumAdapterModes),
        .GetAdapterDisplayMode = method(d3d8_GetAdapterDisplayMode),
        .CheckDeviceType = noop(6, null),
        .CheckDeviceFormat = noop(7, null),
        .CheckDeviceMultiSampleType = noop(6, null),
        .CheckDepthStencilMatch = noop(6, null),
        .GetDeviceCaps = method(d3d8_GetDeviceCaps),
        .GetAdapterMonitor = method(d3d8_GetAdapterMonitor),
        .CreateDevice = method(d3d8_CreateDevice),
    };

    // Arg counts: this + params. E.g. QueryInterface(this, riid, ppv) = 3 args
    const n1 = noop(1, null);
    const n2 = noop(2, null);
    const n3 = noop(3, null);
    const n4 = noop(4, null);
    const n5 = noop(5, null);
    const n6 = noop(6, null);
    const n9 = noop(9, null);
    // For what is not kept: the documented answer of a pure device, so that no
    // guest reads an output nobody wrote.
    const get2 = failing(2, w32.D3DERR_INVALIDCALL);
    const get3 = failing(3, w32.D3DERR_INVALIDCALL);
    const get4 = failing(4, w32.D3DERR_INVALIDCALL);
    device_vtbl = .{
        .QueryInterface = method(com.noInterface), // 0: this, riid, ppv
        .AddRef = n1, // 1: this
        .Release = noop(1, null),
        .TestCooperativeLevel = noop(1, null),
        .GetAvailableTextureMem = method(device_GetAvailableTextureMem),
        .ResourceManagerDiscardBytes = n2, // 5: this, Bytes
        .GetDirect3D = method(device_GetDirect3D),
        .GetDeviceCaps = method(device_GetDeviceCaps),
        .GetDisplayMode = method(device_GetDisplayMode),
        .GetCreationParameters = method(device_GetCreationParameters),
        .SetCursorProperties = n4, // 10: this, XHotSpot, YHotSpot, pCursorBitmap
        .SetCursorPosition = n4, // 11: this, X, Y, Flags
        .ShowCursor = n2, // 12: this, bShow
        .CreateAdditionalSwapChain = failing(3, D3DERR_NOTAVAILABLE), // 13: this, pPresentParams, ppSwapChain
        .Reset = method(device_Reset),
        .Present = method(device_Present),
        .GetBackBuffer = method(device_GetBackBuffer),
        .GetRasterStatus = get2, // 17: this, pRasterStatus
        .SetGammaRamp = n3, // 18: this, Flags, pRamp
        .GetGammaRamp = get2, // 19: this, pRamp
        .CreateTexture = method(device_CreateTexture),
        .CreateVolumeTexture = failing(9, D3DERR_NOTAVAILABLE), // 21: this, W, H, D, Levels, Usage, Fmt, Pool, ppVolTex
        .CreateCubeTexture = failing(7, D3DERR_NOTAVAILABLE), // 22: this, EdgeLen, Levels, Usage, Fmt, Pool, ppCubeTex
        .CreateVertexBuffer = method(device_CreateVertexBuffer),
        .CreateIndexBuffer = method(device_CreateIndexBuffer),
        .CreateRenderTarget = method(device_CreateRenderTarget),
        .CreateDepthStencilSurface = method(device_CreateDepthStencilSurface),
        .CreateImageSurface = method(device_CreateImageSurface),
        .CopyRects = n6, // 28: this, pSrcSurf, pSrcRects, cRects, pDstSurf, pDstPoints
        .UpdateTexture = n3, // 29: this, pSrcTex, pDstTex
        .GetFrontBuffer = get2, // 30: this, pDestSurface
        .SetRenderTarget = noop(3, null),
        .GetRenderTarget = method(device_GetRenderTarget),
        .GetDepthStencilSurface = method(device_GetDepthStencilSurface),
        .BeginScene = noop(1, null),
        .EndScene = noop(1, null),
        .Clear = method(device_Clear),
        .SetTransform = n3, // 37: this, State, pMatrix
        .GetTransform = get3, // 38: this, State, pMatrix
        .MultiplyTransform = n3, // 39: this, State, pMatrix
        .SetViewport = method(device_SetViewport),
        .GetViewport = method(device_GetViewport),
        .SetMaterial = n2, // 42: this, pMaterial
        .GetMaterial = get2, // 43: this, pMaterial
        .SetLight = n3, // 44: this, Index, pLight
        .GetLight = get3, // 45: this, Index, pLight
        .LightEnable = n3, // 46: this, Index, Enable
        .GetLightEnable = get3, // 47: this, Index, pEnable
        .SetClipPlane = n3, // 48: this, Index, pPlane
        .GetClipPlane = get3, // 49: this, Index, pPlane
        .SetRenderState = method(device_SetRenderState),
        .GetRenderState = method(device_GetRenderState), // 51: this, State, pValue
        .BeginStateBlock = failing(1, w32.D3DERR_INVALIDCALL), // 52: this
        .EndStateBlock = get2, // 53: this, pToken
        .ApplyStateBlock = get2, // 54: this, Token
        .CaptureStateBlock = get2, // 55: this, Token
        .DeleteStateBlock = get2, // 56: this, Token
        .CreateStateBlock = get3, // 57: this, Type, pToken
        .SetClipStatus = n2, // 58: this, pClipStatus
        .GetClipStatus = get2, // 59: this, pClipStatus
        .GetTexture = get3, // 60: this, Stage, ppTexture
        .SetTexture = n3, // 61: this, Stage, pTexture
        .GetTextureStageState = get4, // 62: this, Stage, Type, pValue
        .SetTextureStageState = n4, // 63: this, Stage, Type, Value
        .ValidateDevice = method(com.validateDevice),
        .GetInfo = method(com.getInfo), // 65: this, DevInfoID, pDevInfoStruct, Size
        .SetPaletteEntries = n3, // 66: this, PaletteNumber, pEntries
        .GetPaletteEntries = get3, // 67: this, PaletteNumber, pEntries
        .SetCurrentTexturePalette = n2, // 68: this, PaletteNumber
        .GetCurrentTexturePalette = get2, // 69: this, pPaletteNumber
        .DrawPrimitive = n4, // 70: this, PrimitiveType, StartVertex, PrimitiveCount
        .DrawIndexedPrimitive = n6, // 71: this, Type, MinIndex, NumVertices, StartIndex, PrimCount
        .DrawPrimitiveUP = n5, // 72: this, PrimitiveType, PrimitiveCount, pVertexStreamZeroData, VertexStreamZeroStride
        .DrawIndexedPrimitiveUP = n9, // 73: this, PrimType, MinVertexIdx, NumVertexIdx, PrimCount, pIdxData, IdxDataFmt, pVertData, VertStride
        .ProcessVertices = n6, // 74: this, SrcStartIdx, DestIdx, VertexCount, pDestBuf, Flags
        .CreateVertexShader = method(device_CreateVertexShader),
        .SetVertexShader = n2, // 76: this, Handle
        .GetVertexShader = get2, // 77: this, pHandle
        .DeleteVertexShader = n2, // 78: this, Handle
        .SetVertexShaderConstant = n4, // 79: this, Register, pConstantData, ConstantCount
        .GetVertexShaderConstant = get4, // 80: this, Register, pConstantData, ConstantCount
        .GetVertexShaderDeclaration = get4, // 81: this, Handle, pData, pSizeOfData
        .GetVertexShaderFunction = get4, // 82: this, Handle, pData, pSizeOfData
        .SetStreamSource = n4, // 83: this, StreamNumber, pStreamData, Stride
        .GetStreamSource = get4, // 84: this, StreamNumber, ppStreamData, pStride
        .SetIndices = n3, // 85: this, pIndexData, BaseVertexIndex
        .GetIndices = get3, // 86: this, ppIndexData, pBaseVertexIndex
        .CreatePixelShader = method(device_CreatePixelShader),
        .SetPixelShader = n2, // 88: this, Handle
        .GetPixelShader = get2, // 89: this, pHandle
        .DeletePixelShader = n2, // 90: this, Handle
        .SetPixelShaderConstant = n4, // 91: this, Register, pConstantData, ConstantCount
        .GetPixelShaderConstant = get4, // 92: this, Register, pConstantData, ConstantCount
        .GetPixelShaderFunction = get4, // 93: this, Handle, pData, pSizeOfData
        .DrawRectPatch = n4, // 94: this, Handle, pNumSegs, pRectPatchInfo
        .DrawTriPatch = n4, // 95: this, Handle, pNumSegs, pTriPatchInfo
        .DeletePatch = n2, // 96: this, Handle
    };

    resource_vtbl = @splat(n3);
    resource_vtbl[0] = method(com.noInterface);
    resource_vtbl[1] = method(resource_AddRef); // AddRef
    resource_vtbl[2] = method(resource_Release); // Release
    // IDirect3DResource8 methods (3-10) — set correct arg-count noops
    resource_vtbl[3] = method(resource_GetDevice);
    resource_vtbl[4] = n5; // SetPrivateData(this, refguid, pData, SizeOfData, Flags)
    resource_vtbl[5] = failing(4, D3DERR_NOTFOUND); // GetPrivateData(this, refguid, pData, pSizeOfData)
    resource_vtbl[6] = n2; // FreePrivateData(this, refguid)
    resource_vtbl[7] = n2; // SetPriority(this, PriorityNew)
    resource_vtbl[8] = n1; // GetPriority(this)
    resource_vtbl[9] = n1; // PreLoad(this)
    resource_vtbl[10] = method(resource_GetType);

    // IDirect3DVertexBuffer8: Lock at index 11, Unlock at 12, GetDesc at 13
    resource_vtbl[11] = method(resource_VBLock); // Lock(this, Offset, Size, ppbData, Flags)
    resource_vtbl[12] = n1; // Unlock(this)
    resource_vtbl[13] = method(buffer_GetDesc);

    // IDirect3DTexture8 methods (14-18) — CORRECT indices per D3D8 SDK
    resource_vtbl[14] = method(texture_GetLevelDesc);
    resource_vtbl[15] = method(resource_GetSurfaceLevel); // GetSurfaceLevel(this, Level, ppSurf)
    resource_vtbl[16] = method(resource_LockRect); // LockRect(this, Level, pLockedRect, pRect, Flags)
    resource_vtbl[17] = n2; // UnlockRect(this, Level)
    resource_vtbl[18] = n2; // AddDirtyRect(this, pDirtyRect)

    // Texture LOD methods overlap the buffer Lock/Unlock/GetDesc slots.
    texture_vtbl = resource_vtbl;
    texture_vtbl[11] = n2; // SetLOD(this, level)
    texture_vtbl[12] = n1; // GetLOD(this)
    texture_vtbl[13] = method(texture_GetLevelCount);

    // IDirect3DSurface8 does not inherit IDirect3DResource8: slots 7-10
    // take different arguments, and using the texture slots corrupts ESP.
    surface_vtbl = resource_vtbl;
    surface_vtbl[7] = method(surface_GetContainer);
    surface_vtbl[8] = method(surface_GetDesc);
    surface_vtbl[9] = method(surface_LockRect);
    surface_vtbl[10] = n1; // UnlockRect(this)

    global_d3d8.lpVtbl = &d3d8_vtbl;
    global_d3d8_device.lpVtbl = &device_vtbl;

    const builtin_module = "d3d8.dll";
    try environment.addBuiltinExportComptime(builtin_module, "Direct3DCreate8", stub_Direct3DCreate8);

    // Finalize PE export directory so games that manually parse PE exports
    // (e.g. Europa 1400 TL) can find Direct3DCreate8 in the fake header.
    try environment.finalizeExports("d3d8.dll");
}

fn stub_Direct3DCreate8(SDKVersion: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        trace.print("D3D8: Direct3DCreate8(version={d})\n", .{SDKVersion});
        trace.print("D3D8: global_d3d8 at {x}, vtbl at {x}\n", .{ @intFromPtr(&global_d3d8), @intFromPtr(global_d3d8.lpVtbl) });
        trace.print("D3D8: vtbl[10] CheckDeviceFormat at {x}\n", .{global_d3d8.lpVtbl.CheckDeviceFormat});
    }
    return @intFromPtr(&global_d3d8);
}

test "D3D8 capability writes stay within the 212-byte SDK structure" {
    var buffer = @as([214]u8, @splat(0xaa));
    fillD3D8Caps(@intFromPtr(&buffer[1]));
    try std.testing.expectEqual(@as(u8, 0xaa), buffer[0]);
    try std.testing.expectEqual(@as(u8, 0xaa), buffer[213]);
    try std.testing.expectEqual(@as(u32, w32.D3DDEVTYPE_HAL), std.mem.readInt(u32, buffer[1..5], .little));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 1.0))), std.mem.readInt(u32, buffer[209..213], .little));
}

test "D3D8 adapter identifier writes stay within the SDK structure" {
    var buffer = @as([1070]u8, @splat(0xaa));
    try std.testing.expectEqual(@as(i32, 0), d3d8_GetAdapterIdentifier(&global_d3d8, 0, 0, @intFromPtr(&buffer[1])));
    try std.testing.expectEqual(@as(u8, 0xaa), buffer[0]);
    try std.testing.expectEqual(@as(u8, 0xaa), buffer[1069]);
}

test "an unsupported D3D8 surface container query clears its output and fails" {
    var resource = D3D8Resource{ .lpVtbl = undefined };
    var output: ?*anyopaque = @ptrFromInt(0x1000);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80004002))), surface_GetContainer(&resource, null, &output));
    try std.testing.expect(output == null);
}

test "D3D8 resources return a device instead of succeeding with an unset output" {
    var resource = D3D8Resource{ .lpVtbl = undefined };
    var device: ?*IDirect3DDevice8 = null;
    try std.testing.expectEqual(@as(i32, 0), resource_GetDevice(&resource, &device));
    try std.testing.expectEqual(&global_d3d8_device, device.?);
    try std.testing.expectEqual(@as(u32, 1), texture_GetLevelCount(&resource));
}

test "D3D8 resource identities are not recycled while the guest still holds them" {
    const first = allocResource() orelse return error.OutOfMemory;
    defer _ = releaseResource(first);
    first.lpVtbl = &texture_vtbl;
    for (0..64) |_| {
        const next = allocResource() orelse return error.OutOfMemory;
        defer _ = releaseResource(next);
        try std.testing.expect(next != first);
    }
    try std.testing.expect(first.lpVtbl == &texture_vtbl);
}

test "D3D8 surface levels retain texture metadata and parent identity" {
    var texture = D3D8Resource{ .lpVtbl = &texture_vtbl, .width = 64, .height = 16, .format = 21, .pool = 1 };
    var surface: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), resource_GetSurfaceLevel(&texture, 0, &surface));
    defer _ = releaseResource(surface.?);
    var desc: [8]u32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), surface_GetDesc(surface.?, &desc));
    try std.testing.expectEqualSlices(u32, &.{ 21, 1, 0, 1, 4096, 0, 64, 16 }, &desc);
    var parent: ?*anyopaque = null;
    try std.testing.expectEqual(@as(i32, 0), surface_GetContainer(surface.?, &iid_texture8, &parent));
    try std.testing.expectEqual(@intFromPtr(&texture), @intFromPtr(parent));
    try std.testing.expect(texture_GetLevelDesc(&texture, 1, &desc) < 0);
    texture.width = std.math.maxInt(u32);
    texture.height = std.math.maxInt(u32);
    try std.testing.expect(surface_GetDesc(&texture, &desc) < 0);
}

test "D3D8 buffer locks preserve independent storage and offsets" {
    var vertex = D3D8Resource{ .lpVtbl = undefined, .data_len = 32 };
    var index = D3D8Resource{ .lpVtbl = undefined, .data_len = 16 };
    var v: ?*anyopaque = null;
    var i: ?*anyopaque = null;
    try std.testing.expectEqual(@as(i32, 0), resource_VBLock(&vertex, 0, 0, &v, 0));
    try std.testing.expectEqual(@as(i32, 0), resource_VBLock(&index, 0, 16, &i, 0));
    @memset(@as([*]u8, @ptrCast(v.?))[0..32], 0x56);
    @memset(@as([*]u8, @ptrCast(i.?))[0..16], 0x12);
    try std.testing.expectEqual(@as(i32, 0), resource_VBLock(&vertex, 7, 4, &v, 0));
    try std.testing.expectEqual(@as(u8, 0x56), @as(*u8, @ptrCast(v.?)).*);
    try std.testing.expectEqual(@intFromPtr(vertex.data.?) + 7, @intFromPtr(v.?));
    try std.testing.expectEqual(@as(u8, 0x12), index.data.?[0]);
    try std.testing.expect(resource_VBLock(&index, 15, 2, &i, 0) < 0);
    try std.testing.expect(i == null);
}

test "D3D8 surface locks share texture storage without overwriting buffers" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    var texture = D3D8Resource{ .lpVtbl = &texture_vtbl, .width = 8, .height = 4, .format = 21 };
    var surface: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), resource_GetSurfaceLevel(&texture, 0, &surface));
    defer _ = releaseResource(surface.?);
    var locked: w32.D3DLOCKED_RECT = undefined;
    try std.testing.expectEqual(@as(i32, 0), resource_LockRect(&texture, 0, &locked, null, 0));
    try std.testing.expectEqual(@as(u32, 32), locked.Pitch);
    texture.data.?[36] = 0xAB;
    const rect = w32.RECT{ .left = 1, .top = 1, .right = 3, .bottom = 2 };
    try std.testing.expectEqual(@as(i32, 0), surface_LockRect(surface.?, &locked, &rect, 0));
    try std.testing.expectEqual(@as(u32, @intCast(@import("../x86/memory.zig").hostToGuest(@intFromPtr(texture.data.? + 36)))), locked.pBits);
    try std.testing.expectEqual(@as(u8, 0xAB), texture.data.?[36]);
    // top == height passes the rectangle check but the row offset equals the
    // buffer length, so the pointer would start past the allocation.
    const past = w32.RECT{ .left = 0, .top = 4, .right = 1, .bottom = 4 };
    try std.testing.expect(surface_LockRect(surface.?, &locked, &past, 0) < 0);
}

test "D3D8 LockRect derives bytes-per-pixel from pitch without truncation" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    // 8x4 A8R8G8B8: pitch 32, width 8, so bpp is exactly 4 and a rect at
    // (2,1) lands at 1*32 + 2*4 = 40. A pitch/width truncation to 0 would
    // drop the x term and hand back offset 32.
    var texture = D3D8Resource{ .lpVtbl = &texture_vtbl, .width = 8, .height = 4, .format = 21 };
    var locked: w32.D3DLOCKED_RECT = undefined;
    try std.testing.expectEqual(@as(i32, 0), resource_LockRect(&texture, 0, &locked, null, 0));
    const data_base = @intFromPtr(texture.data.?);
    const rect = w32.RECT{ .left = 2, .top = 1, .right = 4, .bottom = 3 };
    try std.testing.expectEqual(@as(i32, 0), resource_LockRect(&texture, 0, &locked, &rect, 0));
    try std.testing.expectEqual(@as(u32, @intCast(@import("../x86/memory.zig").hostToGuest(data_base + 40))), locked.pBits);
}

test "D3D8 Present shows opaque BGRA pixels and Clear fills each pixel" {
    const old_fb = renderer.global_framebuf;
    const old_sb = surface_buffer;
    const old_w = renderer.frameWidth();
    const old_h = renderer.frameHeight();
    defer {
        renderer.global_framebuf = old_fb;
        surface_buffer = old_sb;
        renderer.setFrameWidth(old_w);
        renderer.setFrameHeight(old_h);
    }
    var fb: [3 * 2 * 4]u8 = @splat(0xEE);
    var sb: [24]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24 };
    renderer.global_framebuf = &fb;
    surface_buffer = &sb;
    renderer.setFrameWidth(3);
    renderer.setFrameHeight(2);
    try std.testing.expectEqual(@as(i32, 0), device_Present(&global_d3d8_device, 0, 0, 0, 0));
    const shown = [_]u8{ 1, 2, 3, 255, 5, 6, 7, 255, 9, 10, 11, 255, 13, 14, 15, 255, 17, 18, 19, 255, 21, 22, 23, 255 };
    try std.testing.expectEqualSlices(u8, &shown, &fb);
    try std.testing.expectEqual(@as(i32, 0), device_Clear(&global_d3d8_device, 0, 0, 3, 0x00A1B2C3, 0, 0));
    for (0..6) |i| try std.testing.expectEqualSlices(u8, &[_]u8{ 0xC3, 0xB2, 0xA1, 255 }, sb[i * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &shown, &fb);
    // Without a GUI there is no framebuffer to present to.
    renderer.global_framebuf = &.{};
    try std.testing.expectEqual(@as(i32, 0), device_Present(&global_d3d8_device, 0, 0, 0, 0));
}

test "D3D8 creation refuses sizes past the advertised caps before allocating" {
    try std.testing.expect(validTextureSize(1, 1));
    try std.testing.expect(validTextureSize(max_texture_edge, max_texture_edge));
    try std.testing.expect(!validTextureSize(0, 8));
    try std.testing.expect(!validTextureSize(max_texture_edge + 1, 8));
    try std.testing.expect(!validTextureSize(8, std.math.maxInt(u32)));

    var tex: ?*D3D8Resource = @ptrFromInt(0x1000);
    try std.testing.expect(device_CreateTexture(&global_d3d8_device, 4096, 4096, 1, 0, 21, 0, &tex) < 0);
    try std.testing.expect(tex == null);
    var vb: ?*D3D8Resource = @ptrFromInt(0x1000);
    try std.testing.expect(device_CreateVertexBuffer(&global_d3d8_device, max_buffer_bytes + 1, 0, 0, 0, &vb) < 0);
    try std.testing.expect(vb == null);
    var ib: ?*D3D8Resource = @ptrFromInt(0x1000);
    try std.testing.expect(device_CreateIndexBuffer(&global_d3d8_device, 0, 0, 0, 0, &ib) < 0);
    try std.testing.expect(ib == null);
    var rt: ?*D3D8Resource = @ptrFromInt(0x1000);
    try std.testing.expect(device_CreateRenderTarget(&global_d3d8_device, 0, 8, 21, 0, 0, &rt) < 0);
    try std.testing.expect(rt == null);
}

test "D3D8 surface buffer is sized to the clamped frame, not a fixed 2048 square" {
    const old_w = renderer.frameWidth();
    const old_h = renderer.frameHeight();
    defer {
        renderer.setFrameWidth(old_w);
        renderer.setFrameHeight(old_h);
    }
    renderer.setFrameWidth(640);
    renderer.setFrameHeight(480);
    try std.testing.expectEqual(@as(usize, 640 * 480 * 4), surfaceBufferBytes());
    renderer.setFrameWidth(4096);
    renderer.setFrameHeight(4096);
    try std.testing.expectEqual(renderer.framebuf_bytes, surfaceBufferBytes());
    renderer.setFrameWidth(0);
    renderer.setFrameHeight(0);
    try std.testing.expectEqual(renderer.framebuf_bytes, surfaceBufferBytes());
}

test "D3D8 resourceData refuses a surface length past both caps before allocating" {
    var huge = D3D8Resource{ .lpVtbl = undefined, .data_len = @max(max_buffer_bytes, max_texture_bytes) + 1 };
    try std.testing.expect(resourceData(&huge) == null);
    try std.testing.expect(huge.data == null);
    var zero = D3D8Resource{ .lpVtbl = undefined, .data_len = 0 };
    try std.testing.expect(resourceData(&zero) == null);
}

test "D3D8 resource pool bounds live resources and Release recycles the slot" {
    var held: [max_resources]*D3D8Resource = undefined;
    for (&held) |*slot| {
        slot.* = allocResource() orelse return error.OutOfMemory;
    }
    defer for (held) |slot| {
        _ = releaseResource(slot);
    };
    try std.testing.expect(allocResource() == null);
    var overflow: ?*D3D8Resource = @ptrFromInt(0x1000);
    try std.testing.expect(device_CreateTexture(&global_d3d8_device, 8, 8, 1, 0, 21, 0, &overflow) < 0);
    try std.testing.expect(overflow == null);
    _ = releaseResource(held[0]);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(held[0]));
    const reused = allocResource() orelse return error.OutOfMemory;
    defer _ = releaseResource(reused);
    try std.testing.expectEqual(reused, held[0]);
    try std.testing.expectEqual(@as(usize, 0), reused.data_len);
    try std.testing.expect(reused.data == null);
}

test "D3D8 Release frees the lazy data block and keeps double-release safe" {
    const resource = allocResource() orelse return error.OutOfMemory;
    defer _ = releaseResource(resource);
    resource.data_len = 64;
    _ = resourceData(resource) orelse return error.OutOfMemory;
    try std.testing.expect(resource.data != null);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(resource));
    try std.testing.expectEqual(@as(u32, 0), resource.refs);
    try std.testing.expect(resource.data == null);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(resource));
    const again = allocResource() orelse return error.OutOfMemory;
    defer _ = releaseResource(again);
    try std.testing.expectEqual(again, resource);
}

test "D3D8 Present and Clear fail instead of silently skipping after a grow" {
    const old_fb = renderer.global_framebuf;
    const old_sb = surface_buffer;
    const old_w = renderer.frameWidth();
    const old_h = renderer.frameHeight();
    defer {
        renderer.global_framebuf = old_fb;
        surface_buffer = old_sb;
        renderer.setFrameWidth(old_w);
        renderer.setFrameHeight(old_h);
    }
    var fb: [8 * 8 * 4]u8 = @splat(0xEE);
    var sb: [4]u8 = .{ 1, 2, 3, 4 };
    renderer.global_framebuf = &fb;
    surface_buffer = &sb;
    renderer.setFrameWidth(8);
    renderer.setFrameHeight(8);
    try std.testing.expect(device_Present(&global_d3d8_device, 0, 0, 0, 0) < 0);
    try std.testing.expect(device_Clear(&global_d3d8_device, 0, 0, 3, 0x00A1B2C3, 0, 0) < 0);
    for (fb) |b| try std.testing.expectEqual(@as(u8, 0xEE), b);
}

test "a D3D8 resource lives as long as the guest or a surface of it holds it" {
    var texture: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), device_CreateTexture(&global_d3d8_device, 8, 4, 1, 0, 21, 1, &texture));
    var level: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), resource_GetSurfaceLevel(texture.?, 0, &level));
    try std.testing.expectEqual(@as(u32, 3), resource_AddRef(texture.?));
    var container: ?*anyopaque = null;
    try std.testing.expectEqual(@as(i32, 0), surface_GetContainer(level.?, &iid_texture8, &container));
    for ([_]u32{ 3, 2, 1 }) |left| try std.testing.expectEqual(left, resource_Release(texture.?));
    // Only the surface has it now.
    try std.testing.expectEqual(@as(u32, 1), texture.?.refs);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(level.?));
    try std.testing.expectEqual(@as(u32, 0), texture.?.refs);
}

test "D3D8 resources and shaders say what they are" {
    var vb: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), device_CreateVertexBuffer(&global_d3d8_device, 48, 8, 0x142, 1, &vb));
    defer _ = resource_Release(vb.?);
    var ib: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), device_CreateIndexBuffer(&global_d3d8_device, 12, 0, 101, 1, &ib));
    defer _ = resource_Release(ib.?);
    var desc: [6]u32 = @splat(0xAA);
    try std.testing.expectEqual(@as(i32, 0), buffer_GetDesc(ib.?, &desc));
    try std.testing.expectEqual([6]u32{ 101, 7, 0, 1, 12, 0xAA }, desc);
    try std.testing.expectEqual(@as(i32, 0), buffer_GetDesc(vb.?, &desc));
    try std.testing.expectEqual([6]u32{ 100, 6, 8, 1, 48, 0x142 }, desc);
    try std.testing.expectEqual(@as(u32, 6), resource_GetType(vb.?));
    var handles: [3]u32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), device_CreateVertexShader(&global_d3d8_device, 0, 0, &handles[0], 0));
    try std.testing.expectEqual(@as(i32, 0), device_CreateVertexShader(&global_d3d8_device, 0, 0, &handles[1], 0));
    try std.testing.expectEqual(@as(i32, 0), device_CreatePixelShader(&global_d3d8_device, 0, &handles[2]));
    try std.testing.expect(handles[0] != handles[1] and handles[1] != handles[2]);
    for (handles) |handle| try std.testing.expectEqual(@as(u32, 1), handle & 1);
}

test "pixels a guest locks in the D3D8 back buffer are those Present shows" {
    const saved = .{ surface_buffer, renderer.frameWidth(), renderer.frameHeight() };
    defer {
        surface_buffer = saved[0];
        renderer.setFrameWidth(saved[1]);
        renderer.setFrameHeight(saved[2]);
    }
    var pixels: [4 * 2]u32 = @splat(0);
    surface_buffer = std.mem.asBytes(&pixels);
    renderer.setFrameWidth(4);
    renderer.setFrameHeight(2);
    var back: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), device_GetBackBuffer(&global_d3d8_device, 0, 0, &back));
    defer _ = resource_Release(back.?);
    back.?.data_len = @sizeOf(@TypeOf(pixels));
    try std.testing.expectEqual(@intFromPtr(&pixels), @intFromPtr(resourceData(back.?)));
    // After a Reset to a smaller size the old surface has too many pixels.
    renderer.setFrameHeight(1);
    try std.testing.expect(resourceData(back.?) == null);
}

test "D3D8 does not succeed at what it leaves undone" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    for ([_]u32{ device_vtbl.GetTransform, device_vtbl.GetLight, device_vtbl.GetTexture, device_vtbl.GetIndices }) |slot|
        try std.testing.expectEqual(failing(3, w32.D3DERR_INVALIDCALL), slot);
    for ([_]u32{ device_vtbl.GetMaterial, device_vtbl.GetGammaRamp, device_vtbl.GetFrontBuffer, device_vtbl.GetPixelShader }) |slot|
        try std.testing.expectEqual(failing(2, w32.D3DERR_INVALIDCALL), slot);
    try std.testing.expectEqual(failing(4, w32.D3DERR_INVALIDCALL), device_vtbl.GetTextureStageState);
    try std.testing.expectEqual(failing(9, D3DERR_NOTAVAILABLE), device_vtbl.CreateVolumeTexture);
    try std.testing.expectEqual(failing(7, D3DERR_NOTAVAILABLE), device_vtbl.CreateCubeTexture);
    try std.testing.expectEqual(method(com.noInterface), resource_vtbl[0]);
    // The capabilities say so as well: D3DPTEXTURECAPS_CUBEMAP and _VOLUMEMAP.
    try std.testing.expectEqual(@as(u32, 0), caps[15] & 0x2800);
    creation_parameters = .{ 0, 1, 0x1234, 0x40 };
    var got: [4]u32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), device_GetCreationParameters(&global_d3d8_device, &got));
    try std.testing.expectEqual(creation_parameters, got);
}

test "D3D8 vtables match the SDK's slot count and argument counts" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const expectArity = com.expectArity;
    try expectArity("3112142436766427", &d3d8_vtbl);
    try expectArity("3111122222442325423289766765632322117333222233333333122223223344243322465965222444444333222444442", &device_vtbl);
    // A state block that is not kept has no token to hand out.
    try std.testing.expectEqual(failing(3, w32.D3DERR_INVALIDCALL), device_vtbl.CreateStateBlock);
}

test "D3DERR and DDERR constants have the SDK's values" {
    // d3d8.h: MAKE_D3DHRESULT(n) is 0x88760000 | n; ddraw.h: E_INVALIDARG.
    try std.testing.expectEqual(@as(u32, 0x88760000 | 2156), w32.D3DERR_INVALIDCALL);
    try std.testing.expectEqual(@as(u32, 0x88760000 | 380), w32.D3DERR_OUTOFVIDEOMEMORY);
    try std.testing.expectEqual(@as(u32, 0x80070057), @as(u32, @bitCast(w32.DDERR_INVALIDPARAMS)));
}
