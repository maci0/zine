const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const renderer = @import("../gui/renderer.zig");
const kernel32 = @import("kernel32.zig");
const state = @import("kernel32/state.zig");
const w32 = @import("constants.zig");
const w32cc = @import("../calling_convention.zig");

// --- IDirect3D8 COM Interface ---

const IDirect3D8 = extern struct {
    lpVtbl: *const IDirect3D8Vtbl,
};

const IDirect3D8Vtbl = extern struct {
    // IUnknown
    QueryInterface: *const fn (*IDirect3D8, usize, *?*anyopaque) callconv(w32cc.WINAPI) i32, // 0
    AddRef: *const fn (*IDirect3D8) callconv(w32cc.WINAPI) u32, // 1
    Release: *const fn (*IDirect3D8) callconv(w32cc.WINAPI) u32, // 2
    // IDirect3D8
    RegisterSoftwareDevice: usize, // 3
    GetAdapterCount: *const fn (*IDirect3D8) callconv(w32cc.WINAPI) u32, // 4
    GetAdapterIdentifier: *const fn (*IDirect3D8, u32, u32, usize) callconv(w32cc.WINAPI) i32, // 5
    GetAdapterModeCount: *const fn (*IDirect3D8, u32) callconv(w32cc.WINAPI) u32, // 6
    EnumAdapterModes: *const fn (*IDirect3D8, u32, u32, usize) callconv(w32cc.WINAPI) i32, // 7
    GetAdapterDisplayMode: *const fn (*IDirect3D8, u32, usize) callconv(w32cc.WINAPI) i32, // 8
    CheckDeviceType: *const fn (*IDirect3D8, u32, u32, u32, u32, i32) callconv(w32cc.WINAPI) i32, // 9
    CheckDeviceFormat: *const fn (*IDirect3D8, u32, u32, u32, u32, u32, u32) callconv(w32cc.WINAPI) i32, // 10
    CheckDeviceMultiSampleType: *const fn (*IDirect3D8, u32, u32, u32, i32, usize) callconv(w32cc.WINAPI) i32, // 11
    CheckDepthStencilMatch: *const fn (*IDirect3D8, u32, u32, u32, u32, u32) callconv(w32cc.WINAPI) i32, // 12
    GetDeviceCaps: *const fn (*IDirect3D8, u32, u32, usize) callconv(w32cc.WINAPI) i32, // 13
    GetAdapterMonitor: *const fn (*IDirect3D8, u32) callconv(w32cc.WINAPI) usize, // 14
    CreateDevice: *const fn (*IDirect3D8, u32, u32, usize, u32, usize, *?*IDirect3DDevice8) callconv(w32cc.WINAPI) i32, // 15
};

// --- IDirect3DDevice8 COM Interface ---

const IDirect3DDevice8 = extern struct {
    lpVtbl: *const IDirect3DDevice8Vtbl,
};

// IDirect3DDevice8 has 97 methods (0-96)
// We only implement the ones needed
const IDirect3DDevice8Vtbl = extern struct {
    // IUnknown
    QueryInterface: usize, // 0
    AddRef: usize, // 1
    Release: *const fn (*IDirect3DDevice8) callconv(w32cc.WINAPI) u32, // 2
    // IDirect3DDevice8
    TestCooperativeLevel: *const fn (*IDirect3DDevice8) callconv(w32cc.WINAPI) i32, // 3
    GetAvailableTextureMem: *const fn (*IDirect3DDevice8) callconv(w32cc.WINAPI) u32, // 4
    ResourceManagerDiscardBytes: usize, // 5
    GetDirect3D: usize, // 6
    GetDeviceCaps: *const fn (*IDirect3DDevice8, usize) callconv(w32cc.WINAPI) i32, // 7
    GetDisplayMode: *const fn (*IDirect3DDevice8, usize) callconv(w32cc.WINAPI) i32, // 8
    GetCreationParameters: usize, // 9
    SetCursorProperties: usize, // 10
    SetCursorPosition: usize, // 11
    ShowCursor: usize, // 12
    CreateAdditionalSwapChain: usize, // 13
    Reset: *const fn (*IDirect3DDevice8, usize) callconv(w32cc.WINAPI) i32, // 14
    Present: *const fn (*IDirect3DDevice8, usize, usize, usize, usize) callconv(w32cc.WINAPI) i32, // 15
    GetBackBuffer: usize, // 16
    GetRasterStatus: usize, // 17
    SetGammaRamp: usize, // 18
    GetGammaRamp: usize, // 19
    CreateTexture: usize, // 20
    CreateVolumeTexture: usize, // 21
    CreateCubeTexture: usize, // 22
    CreateVertexBuffer: usize, // 23
    CreateIndexBuffer: usize, // 24
    CreateRenderTarget: usize, // 25
    CreateDepthStencilSurface: usize, // 26
    CreateImageSurface: usize, // 27
    CopyRects: usize, // 28
    UpdateTexture: usize, // 29
    GetFrontBuffer: usize, // 30
    SetRenderTarget: usize, // 31
    GetRenderTarget: usize, // 32
    GetDepthStencilSurface: usize, // 33
    BeginScene: *const fn (*IDirect3DDevice8) callconv(w32cc.WINAPI) i32, // 34
    EndScene: *const fn (*IDirect3DDevice8) callconv(w32cc.WINAPI) i32, // 35
    Clear: *const fn (*IDirect3DDevice8, u32, usize, u32, u32, f32, u32) callconv(w32cc.WINAPI) i32, // 36
    SetTransform: usize, // 37
    GetTransform: usize, // 38
    MultiplyTransform: usize, // 39
    SetViewport: *const fn (*IDirect3DDevice8, usize) callconv(w32cc.WINAPI) i32, // 40
    GetViewport: *const fn (*IDirect3DDevice8, usize) callconv(w32cc.WINAPI) i32, // 41
    SetMaterial: usize, // 42
    GetMaterial: usize, // 43
    SetLight: usize, // 44
    GetLight: usize, // 45
    LightEnable: usize, // 46
    GetLightEnable: usize, // 47
    SetClipPlane: usize, // 48
    GetClipPlane: usize, // 49
    SetRenderState: *const fn (*IDirect3DDevice8, u32, u32) callconv(w32cc.WINAPI) i32, // 50
    GetRenderState: usize, // 51
    BeginStateBlock: usize, // 52
    EndStateBlock: usize, // 53
    ApplyStateBlock: usize, // 54
    CaptureStateBlock: usize, // 55
    DeleteStateBlock: usize, // 56
    CreateStateBlock: usize, // 57
    SetClipStatus: usize, // 58
    GetClipStatus: usize, // 59
    GetTexture: usize, // 60
    SetTexture: usize, // 61
    GetTextureStageState: usize, // 62
    SetTextureStageState: usize, // 63
    ValidateDevice: usize, // 64
    GetInfo: usize, // 65
    SetPaletteEntries: usize, // 66
    GetPaletteEntries: usize, // 67
    SetCurrentTexturePalette: usize, // 68
    GetCurrentTexturePalette: usize, // 69
    DrawPrimitive: usize, // 70
    DrawIndexedPrimitive: usize, // 71
    DrawPrimitiveUP: usize, // 72
    DrawIndexedPrimitiveUP: usize, // 73
    ProcessVertices: usize, // 74
    CreateVertexShader: usize, // 75
    SetVertexShader: usize, // 76
    GetVertexShader: usize, // 77
    DeleteVertexShader: usize, // 78
    SetVertexShaderConstant: usize, // 79
    GetVertexShaderConstant: usize, // 80
    GetVertexShaderDeclaration: usize, // 81
    GetVertexShaderFunction: usize, // 82
    SetStreamSource: usize, // 83
    GetStreamSource: usize, // 84
    SetIndices: usize, // 85
    GetIndices: usize, // 86
    CreatePixelShader: usize, // 87
    SetPixelShader: usize, // 88
    GetPixelShader: usize, // 89
    DeletePixelShader: usize, // 90
    SetPixelShaderConstant: usize, // 91
    GetPixelShaderConstant: usize, // 92
    DrawRectPatch: usize, // 93
    DrawTriPatch: usize, // 94
    DeletePatch: usize, // 95
    CreateQuery: usize, // 96 -- D3D9 only, padded to keep the slot
};

// --- Generic D3D8 Resource (fake texture/surface/VB/IB) ---
// A minimal COM object with a large vtable full of typed noops.
// Resource identity and storage survive lock/unlock calls.

const D3D8Resource = extern struct {
    lpVtbl: *const [64]usize, // large enough for any D3D8 sub-object vtable
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = w32.D3DFMT_X8R8G8B8,
    usage: u32 = 0,
    pool: u32 = 0,
    parent: ?*D3D8Resource = null,
    data: ?[*]u8 = null,
    data_len: usize = 0,
    /// Pool bookkeeping, not part of the COM layout the guest sees past
    /// `lpVtbl`: a slot is live while `in_use` holds, and `Release`
    /// returns the slot (and its lazy `data` block) instead of leaking
    /// one `raw_alloc` per Create* call for the life of the process.
    in_use: bool = false,
};

var resource_vtbl: [64]usize = undefined;
var texture_vtbl: [64]usize = undefined;
var surface_vtbl: [64]usize = undefined;
var next_resource: usize = 0;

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
        if (slot.in_use) continue;
        slot.* = .{ .lpVtbl = &resource_vtbl, .width = renderer.frameWidth(), .height = renderer.frameHeight(), .in_use = true };
        _ = @atomicRmw(usize, &next_resource, .Add, 1, .monotonic);
        return slot;
    }
    return null;
}

/// Return one resource's slot (and its lazy pixel/vertex data) to the
/// pool. A pointer that is not a pool slot — a stack `D3D8Resource` in a
/// test, a double Release, an already-returned slot — is ignored, so a
/// guest over-releasing cannot free a neighbour's live resource twice.
/// `parent` surfaces (GetSurfaceLevel copies) return their own slot
/// only; the parent keeps its own data block.
fn freeResource(resource: *D3D8Resource) void {
    resource_pool_mutex.lock();
    defer resource_pool_mutex.unlock();
    const base = @intFromPtr(&resource_pool[0]);
    const addr = @intFromPtr(resource);
    if (addr < base or addr >= base + @sizeOf(@TypeOf(resource_pool))) return;
    if ((addr - base) % @sizeOf(D3D8Resource) != 0) return;
    if (!resource.in_use) return;
    if (resource.data) |data| {
        @import("shared.zig").raw_free(@ptrCast(data));
    }
    resource.* = .{ .lpVtbl = &resource_vtbl };
}

fn allocSurface() ?*D3D8Resource {
    const surface = allocResource() orelse return null;
    surface.lpVtbl = &surface_vtbl;
    return surface;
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

fn d3d8_AddRef(this: *IDirect3D8) callconv(w32cc.WINAPI) u32 {
    _ = this;
    return 1;
}

fn d3d8_Release(this: *IDirect3D8) callconv(w32cc.WINAPI) u32 {
    _ = this;
    return 0;
}

fn d3d8_GetAdapterCount(this: *IDirect3D8) callconv(w32cc.WINAPI) u32 {
    _ = this;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterCount -> 1\n", .{});
    return 1;
}

fn d3d8_GetAdapterIdentifier(this: *IDirect3D8, Adapter: u32, Flags: u32, pIdentifier: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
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

fn d3d8_GetAdapterModeCount(this: *IDirect3D8, Adapter: u32) callconv(w32cc.WINAPI) u32 {
    _ = this;
    _ = Adapter;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterModeCount -> 3\n", .{});
    return 3; // 640x480, 800x600, 1024x768
}

fn d3d8_EnumAdapterModes(this: *IDirect3D8, Adapter: u32, Mode: u32, pMode: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::EnumAdapterModes(mode={d})\n", .{Mode});
    if (pMode == 0) return @as(i32, @bitCast(w32.D3DERR_INVALIDCALL));
    const mode = @as(*w32.D3DDISPLAYMODE, @ptrFromInt(pMode));
    switch (Mode) {
        0 => {
            mode.Width = 640;
            mode.Height = 480;
            mode.RefreshRate = 60;
            mode.Format = w32.D3DFMT_X8R8G8B8;
        },
        1 => {
            mode.Width = 800;
            mode.Height = 600;
            mode.RefreshRate = 60;
            mode.Format = w32.D3DFMT_X8R8G8B8;
        },
        2 => {
            mode.Width = 1024;
            mode.Height = 768;
            mode.RefreshRate = 60;
            mode.Format = w32.D3DFMT_X8R8G8B8;
        },
        else => return @as(i32, @bitCast(w32.D3DERR_INVALIDCALL)),
    }
    return w32.D3D_OK;
}

fn d3d8_GetAdapterDisplayMode(this: *IDirect3D8, Adapter: u32, pMode: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::GetAdapterDisplayMode\n", .{});
    if (pMode != 0) {
        const mode = @as(*w32.D3DDISPLAYMODE, @ptrFromInt(pMode));
        mode.Width = 800;
        mode.Height = 600;
        mode.RefreshRate = 60;
        mode.Format = w32.D3DFMT_X8R8G8B8;
    }
    return w32.D3D_OK;
}

fn d3d8_CheckDeviceType(this: *IDirect3D8, Adapter: u32, CheckType: u32, DisplayFormat: u32, BackBufferFormat: u32, Windowed: i32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    _ = CheckType;
    _ = DisplayFormat;
    _ = BackBufferFormat;
    _ = Windowed;
    return w32.D3D_OK;
}

fn d3d8_CheckDeviceFormat(this: *IDirect3D8, Adapter: u32, DeviceType: u32, AdapterFormat: u32, Usage: u32, RType: u32, CheckFormat: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    _ = DeviceType;
    _ = AdapterFormat;
    _ = Usage;
    _ = RType;
    _ = CheckFormat;
    return w32.D3D_OK;
}

fn d3d8_CheckDeviceMultiSampleType(this: *IDirect3D8, Adapter: u32, DeviceType: u32, SurfaceFormat: u32, Windowed: i32, MultiSampleType: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    _ = DeviceType;
    _ = SurfaceFormat;
    _ = Windowed;
    _ = MultiSampleType;
    return w32.D3D_OK;
}

fn d3d8_CheckDepthStencilMatch(this: *IDirect3D8, Adapter: u32, DeviceType: u32, AdapterFormat: u32, RenderTargetFormat: u32, DepthStencilFormat: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    _ = DeviceType;
    _ = AdapterFormat;
    _ = RenderTargetFormat;
    _ = DepthStencilFormat;
    return w32.D3D_OK;
}

fn d3d8_GetDeviceCaps(this: *IDirect3D8, Adapter: u32, DeviceType: u32, pCaps: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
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
    const caps = @as([*]u8, @ptrFromInt(pCaps));
    @memset(caps[0..212], 0);

    // D3DCAPS8 layout (offsets in bytes):
    //   0: DeviceType (4)
    //   4: AdapterOrdinal (4)
    //   8: Caps (4)
    //  12: Caps2 (4)
    //  16: Caps3 (4)
    //  20: PresentationIntervals (4)
    //  24: CursorCaps (4)
    //  28: DevCaps (4)
    //  32: PrimitiveMiscCaps (4)
    //  36: RasterCaps (4)
    //  40: ZCmpCaps (4)
    //  44: SrcBlendCaps (4)
    //  48: DestBlendCaps (4)
    //  52: AlphaCmpCaps (4)
    //  56: ShadeCaps (4)
    //  60: TextureCaps (4)
    //  64: TextureFilterCaps (4)
    //  68: CubeTextureFilterCaps (4)
    //  72: VolumeTextureFilterCaps (4)
    //  76: TextureAddressCaps (4)
    //  80: VolumeTextureAddressCaps (4)
    //  84: LineCaps (4)
    //  88: MaxTextureWidth (4)
    //  92: MaxTextureHeight (4)
    //  96: MaxVolumeExtent (4)
    // 100: MaxTextureRepeat (4)
    // 104: MaxTextureAspectRatio (4)
    // 108: MaxAnisotropy (4)
    // 112: MaxVertexW (4, float)
    // 116: GuardBandLeft (4, float)
    // 120: GuardBandTop (4, float)
    // 124: GuardBandRight (4, float)
    // 128: GuardBandBottom (4, float)
    // 132: ExtentsAdjust (4, float)
    // 136: StencilCaps (4)
    // 140: FVFCaps (4)
    // 144: TextureOpCaps (4)
    // 148: MaxTextureBlendStages (4)
    // 152: MaxSimultaneousTextures (4)
    // 156: VertexProcessingCaps (4)
    // 160: MaxActiveLights (4)
    // 164: MaxUserClipPlanes (4)
    // 168: MaxVertexBlendMatrices (4)
    // 172: MaxVertexBlendMatrixIndex (4)
    // 176: MaxPointSize (4, float)
    // 180: MaxPrimitiveCount (4)
    // 184: MaxVertexIndex (4)
    // 188: MaxStreams (4)
    // 192: MaxStreamStride (4)
    // 196: VertexShaderVersion (4)
    // 200: MaxVertexShaderConst (4)
    // 204: PixelShaderVersion (4)
    // 208: MaxPixelShaderValue (4, float)

    @as(*align(1) u32, @ptrFromInt(pCaps + 0)).* = w32.D3DDEVTYPE_HAL; // DeviceType
    @as(*align(1) u32, @ptrFromInt(pCaps + 4)).* = 0; // AdapterOrdinal
    @as(*align(1) u32, @ptrFromInt(pCaps + 8)).* = 0x00020000; // Caps: D3DCAPS_READ_SCANLINE
    @as(*align(1) u32, @ptrFromInt(pCaps + 12)).* = 0x00080000; // Caps2: D3DCAPS2_CANRENDERWINDOWED
    @as(*align(1) u32, @ptrFromInt(pCaps + 20)).* = 0x00000001; // PresentationIntervals: D3DPRESENT_INTERVAL_ONE
    @as(*align(1) u32, @ptrFromInt(pCaps + 28)).* = 0x001BBEF0; // DevCaps: HAL capabilities
    @as(*align(1) u32, @ptrFromInt(pCaps + 32)).* = 0x000000B2; // PrimitiveMiscCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 36)).* = 0x07672191; // RasterCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 40)).* = 0xFF; // ZCmpCaps: all compare funcs
    @as(*align(1) u32, @ptrFromInt(pCaps + 44)).* = 0x1FFF; // SrcBlendCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 48)).* = 0x1FFF; // DestBlendCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 52)).* = 0xFF; // AlphaCmpCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 56)).* = 0x0207000E; // ShadeCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 60)).* = 0x0001FC01; // TextureCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 64)).* = 0x07030700; // TextureFilterCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 76)).* = 0x3F; // TextureAddressCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 84)).* = 0x1F; // LineCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 88)).* = max_texture_edge; // MaxTextureWidth
    @as(*align(1) u32, @ptrFromInt(pCaps + 92)).* = max_texture_edge; // MaxTextureHeight
    @as(*align(1) u32, @ptrFromInt(pCaps + 96)).* = 256; // MaxVolumeExtent
    @as(*align(1) u32, @ptrFromInt(pCaps + 100)).* = 8192; // MaxTextureRepeat
    @as(*align(1) u32, @ptrFromInt(pCaps + 104)).* = 2048; // MaxTextureAspectRatio
    @as(*align(1) u32, @ptrFromInt(pCaps + 108)).* = 16; // MaxAnisotropy
    @as(*align(1) f32, @ptrFromInt(pCaps + 112)).* = 1.0e10; // MaxVertexW
    @as(*align(1) u32, @ptrFromInt(pCaps + 136)).* = 0xFF; // StencilCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 140)).* = 0x000F0008; // FVFCaps: 8 texcoords
    @as(*align(1) u32, @ptrFromInt(pCaps + 144)).* = 0x03FFFFFF; // TextureOpCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 148)).* = 8; // MaxTextureBlendStages
    @as(*align(1) u32, @ptrFromInt(pCaps + 152)).* = 8; // MaxSimultaneousTextures
    @as(*align(1) u32, @ptrFromInt(pCaps + 156)).* = 0x0000013F; // VertexProcessingCaps
    @as(*align(1) u32, @ptrFromInt(pCaps + 160)).* = 8; // MaxActiveLights
    @as(*align(1) u32, @ptrFromInt(pCaps + 164)).* = 6; // MaxUserClipPlanes
    @as(*align(1) u32, @ptrFromInt(pCaps + 168)).* = 4; // MaxVertexBlendMatrices
    @as(*align(1) u32, @ptrFromInt(pCaps + 172)).* = 0; // MaxVertexBlendMatrixIndex
    @as(*align(1) f32, @ptrFromInt(pCaps + 176)).* = 256.0; // MaxPointSize
    @as(*align(1) u32, @ptrFromInt(pCaps + 180)).* = 0x000FFFFF; // MaxPrimitiveCount
    @as(*align(1) u32, @ptrFromInt(pCaps + 184)).* = 0x000FFFFF; // MaxVertexIndex
    @as(*align(1) u32, @ptrFromInt(pCaps + 188)).* = 16; // MaxStreams
    @as(*align(1) u32, @ptrFromInt(pCaps + 192)).* = 256; // MaxStreamStride
    @as(*align(1) u32, @ptrFromInt(pCaps + 196)).* = 0; // VertexShaderVersion (0=fixed function)
    @as(*align(1) u32, @ptrFromInt(pCaps + 200)).* = 96; // MaxVertexShaderConst
    @as(*align(1) u32, @ptrFromInt(pCaps + 204)).* = 0; // PixelShaderVersion (0=fixed function)
    @as(*align(1) f32, @ptrFromInt(pCaps + 208)).* = 1.0; // MaxPixelShaderValue
}

fn d3d8_GetAdapterMonitor(this: *IDirect3D8, Adapter: u32) callconv(w32cc.WINAPI) usize {
    _ = this;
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

fn d3d8_CreateDevice(this: *IDirect3D8, Adapter: u32, DeviceType: u32, hFocusWindow: usize, BehaviorFlags: u32, pPresentationParameters: usize, ppReturnedDeviceInterface: *?*IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Adapter;
    _ = DeviceType;
    _ = hFocusWindow;
    _ = BehaviorFlags;
    if (trace.enable_tracing) trace.print("D3D8: IDirect3D8::CreateDevice\n", .{});

    // Read presentation parameters for resolution
    if (pPresentationParameters != 0) {
        const pp = @as(*const w32.D3DPRESENT_PARAMETERS, @ptrFromInt(pPresentationParameters));
        if (pp.BackBufferWidth > 0 and pp.BackBufferHeight > 0) {
            renderer.setResolution(pp.BackBufferWidth, pp.BackBufferHeight);
            if (trace.enable_tracing) trace.print("D3D8: CreateDevice resolution: {d}x{d}\n", .{ pp.BackBufferWidth, pp.BackBufferHeight });
        }
    }

    // Allocate surface buffer sized to the (clamped) frame, not a fixed
    // 2048x2048 staging copy: Present/Clear copy only frameWidth()*
    // frameHeight()*4 and bail when it does not fit, and the framebuffer
    // itself is renderer.framebuf_bytes (1024x1024).
    if (surface_buffer.len == 0) {
        if (state.global_env) |genv| {
            surface_buffer = genv.allocator.alloc(u8, surfaceBufferBytes()) catch return @as(i32, @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY));
        }
    }

    ppReturnedDeviceInterface.* = &global_d3d8_device;
    return w32.D3D_OK;
}

// --- IDirect3DDevice8 Implementations ---

fn device_Release(this: *IDirect3DDevice8) callconv(w32cc.WINAPI) u32 {
    _ = this;
    return 0;
}

fn device_TestCooperativeLevel(this: *IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    _ = this;
    return w32.D3D_OK;
}

fn device_GetAvailableTextureMem(this: *IDirect3DDevice8) callconv(w32cc.WINAPI) u32 {
    _ = this;
    return 128 * 1024 * 1024; // 128MB
}

fn device_GetDeviceCaps(this: *IDirect3DDevice8, pCaps: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (pCaps != 0) {
        fillD3D8Caps(pCaps);
    }
    return 0;
}

fn device_GetDisplayMode(this: *IDirect3DDevice8, pMode: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (pMode != 0) {
        const mode = @as(*w32.D3DDISPLAYMODE, @ptrFromInt(pMode));
        mode.Width = renderer.frameWidth();
        mode.Height = renderer.frameHeight();
        mode.RefreshRate = 60;
        mode.Format = w32.D3DFMT_X8R8G8B8;
    }
    return 0;
}

fn device_Reset(this: *IDirect3DDevice8, pPresentationParameters: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    // Adopt the new back-buffer size (0 keeps the current surface) and
    // refresh the framebuffer. Old code ignored the params entirely, so a
    // resize via Reset left the guest rendering at the stale size.
    if (pPresentationParameters != 0) {
        const pp = @as(*const w32.D3DPRESENT_PARAMETERS, @ptrFromInt(pPresentationParameters)).*;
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
    const genv = state.global_env orelse return false;
    const fresh = genv.allocator.alloc(u8, need) catch return false;
    @memcpy(fresh[0..surface_buffer.len], surface_buffer);
    if (surface_buffer.len > 0) genv.allocator.free(surface_buffer);
    surface_buffer = fresh;
    return true;
}

fn device_Present(this: *IDirect3DDevice8, pSourceRect: usize, pDestRect: usize, hDestWindowOverride: usize, pDirtyRegion: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = pSourceRect;
    _ = pDestRect;
    _ = hDestWindowOverride;
    _ = pDirtyRegion;
    // Present the frame
    const pixels = renderer.frameWidth() * renderer.frameHeight();
    const bytes = @as(usize, pixels) * 4;
    if (!ensureSurfaceBuffer() or surface_buffer.len < bytes) return @bitCast(w32.D3DERR_INVALIDCALL);
    if (surface_buffer.len >= bytes) {
        // surface_buffer is already BGRA (device_Clear writes B,G,R,A), and
        // global_framebuf is BGRA: copy verbatim, preserving alpha. The old
        // swap forced A=255 and flipped R/B a second time. A wholesale
        // memcpy moves the identical bytes ([B,G,R,A] per pixel, alpha
        // preserved) and tracks the buffer length; the per-pixel loop
        // guarded only pixels*4 while reading/writing global_framebuf,
        // which is kept at least pixels*4 by setResolution.
        @memcpy(renderer.global_framebuf[0..bytes], surface_buffer[0..bytes]);
        renderer.pushFrame();
    }
    return 0;
}

fn device_BeginScene(this: *IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    _ = this;
    return 0;
}

fn device_EndScene(this: *IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    _ = this;
    return 0;
}

fn device_Clear(this: *IDirect3DDevice8, Count: u32, pRects: usize, Flags: u32, Color: u32, Z: f32, Stencil: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Count;
    _ = pRects;
    _ = Flags;
    _ = Z;
    _ = Stencil;
    // Clear the surface buffer with the given color
    const pixels = renderer.frameWidth() * renderer.frameHeight();
    const bytes = @as(usize, pixels) * 4;
    if (!ensureSurfaceBuffer() or surface_buffer.len < bytes) return @bitCast(w32.D3DERR_INVALIDCALL);
    if (surface_buffer.len >= bytes) {
        const b: u8 = @intCast(Color & 0xFF);
        const g: u8 = @intCast((Color >> 8) & 0xFF);
        const r: u8 = @intCast((Color >> 16) & 0xFF);
        fillRows(surface_buffer[0..bytes], .{ b, g, r, 255 });
    }
    return 0;
}

/// Stored D3D8 viewport (see device_SetViewport). D3D8 draws are no-ops in
/// this stub (no rasterizer), but GetViewport must round-trip what the guest
/// set instead of always reporting the full surface.
var d3d8_viewport: w32.D3DVIEWPORT8 = .{};

fn device_SetViewport(this: *IDirect3DDevice8, pViewport: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (pViewport != 0) {
        d3d8_viewport = @as(*const w32.D3DVIEWPORT8, @ptrFromInt(pViewport)).*;
    }
    return 0;
}

fn device_GetViewport(this: *IDirect3DDevice8, pViewport: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (pViewport != 0) {
        const vp = @as(*w32.D3DVIEWPORT8, @ptrFromInt(pViewport));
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

fn device_SetRenderState(this: *IDirect3DDevice8, State: u32, Value: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (State < d3d8_render_states.len) d3d8_render_states[State] = Value;
    return 0;
}

fn device_GetRenderState(this: *IDirect3DDevice8, State: u32, pValue: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (pValue != 0) {
        @as(*u32, @ptrFromInt(pValue)).* = if (State < d3d8_render_states.len) d3d8_render_states[State] else 0;
    }
    return 0;
}

// --- Device methods that return resource objects ---

fn device_GetDirect3D(this: *IDirect3DDevice8, ppD3D8: *?*IDirect3D8) callconv(w32cc.WINAPI) i32 {
    _ = this;
    ppD3D8.* = &global_d3d8;
    return 0;
}

fn validTextureSize(Width: u32, Height: u32) bool {
    return Width != 0 and Height != 0 and Width <= max_texture_edge and Height <= max_texture_edge;
}

fn device_CreateTexture(this: *IDirect3DDevice8, Width: u32, Height: u32, Levels: u32, Usage: u32, Format: u32, Pool: u32, ppTexture: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Levels;
    if (trace.enable_tracing) trace.print("D3D8: CreateTexture({d}x{d}, format={d})\n", .{ Width, Height, Format });
    if (!validTextureSize(Width, Height)) {
        ppTexture.* = null;
        return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    ppTexture.* = allocResource() orelse {
        ppTexture.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    const texture = ppTexture.*.?;
    texture.lpVtbl = &texture_vtbl;
    texture.width = Width;
    texture.height = Height;
    texture.format = Format;
    texture.usage = Usage;
    texture.pool = Pool;
    return 0;
}

fn device_CreateVertexBuffer(this: *IDirect3DDevice8, Length: u32, Usage: u32, FVF: u32, Pool: u32, ppVB: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Usage;
    _ = FVF;
    _ = Pool;
    if (trace.enable_tracing) trace.print("D3D8: CreateVertexBuffer(len={d})\n", .{Length});
    if (Length == 0 or Length > max_buffer_bytes) {
        ppVB.* = null;
        return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    ppVB.* = allocResource() orelse {
        ppVB.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    ppVB.*.?.data_len = Length;
    return 0;
}

fn device_CreateIndexBuffer(this: *IDirect3DDevice8, Length: u32, Usage: u32, Format: u32, Pool: u32, ppIB: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = Usage;
    _ = Format;
    _ = Pool;
    if (trace.enable_tracing) trace.print("D3D8: CreateIndexBuffer(len={d})\n", .{Length});
    if (Length == 0 or Length > max_buffer_bytes) {
        ppIB.* = null;
        return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    ppIB.* = allocResource() orelse {
        ppIB.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    ppIB.*.?.data_len = Length;
    return 0;
}

fn device_CreateRenderTarget(this: *IDirect3DDevice8, Width: u32, Height: u32, Format: u32, MultiSample: u32, Lockable: u32, ppSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = MultiSample;
    _ = Lockable;
    if (trace.enable_tracing) trace.print("D3D8: CreateRenderTarget({d}x{d})\n", .{ Width, Height });
    if (!validTextureSize(Width, Height)) {
        ppSurface.* = null;
        return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    ppSurface.* = allocSurface() orelse {
        ppSurface.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    ppSurface.*.?.width = Width;
    ppSurface.*.?.height = Height;
    ppSurface.*.?.format = Format;
    ppSurface.*.?.usage = 1;
    ppSurface.*.?.pool = 0;
    return 0;
}

fn device_CreateDepthStencilSurface(this: *IDirect3DDevice8, Width: u32, Height: u32, Format: u32, MultiSample: u32, ppSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = MultiSample;
    if (trace.enable_tracing) trace.print("D3D8: CreateDepthStencilSurface({d}x{d})\n", .{ Width, Height });
    if (!validTextureSize(Width, Height)) {
        ppSurface.* = null;
        return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    ppSurface.* = allocSurface() orelse {
        ppSurface.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    ppSurface.*.?.width = Width;
    ppSurface.*.?.height = Height;
    ppSurface.*.?.format = Format;
    ppSurface.*.?.usage = 2;
    ppSurface.*.?.pool = 0;
    return 0;
}

fn device_CreateImageSurface(this: *IDirect3DDevice8, Width: u32, Height: u32, Format: u32, ppSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (!validTextureSize(Width, Height)) {
        ppSurface.* = null;
        return @bitCast(w32.D3DERR_INVALIDCALL);
    }
    ppSurface.* = allocSurface() orelse {
        ppSurface.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    ppSurface.*.?.width = Width;
    ppSurface.*.?.height = Height;
    ppSurface.*.?.format = Format;
    ppSurface.*.?.usage = 0;
    ppSurface.*.?.pool = 2;
    return 0;
}

fn device_GetBackBuffer(this: *IDirect3DDevice8, BackBuffer: u32, Type: u32, ppBackBuffer: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = BackBuffer;
    _ = Type;
    ppBackBuffer.* = allocSurface() orelse {
        ppBackBuffer.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    return 0;
}

fn device_SetRenderTarget(this: *IDirect3DDevice8, pRenderTarget: usize, pNewZStencil: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = pRenderTarget;
    _ = pNewZStencil;
    return 0;
}

fn device_GetRenderTarget(this: *IDirect3DDevice8, ppRenderTarget: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    ppRenderTarget.* = allocSurface() orelse {
        ppRenderTarget.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    return 0;
}

fn device_GetDepthStencilSurface(this: *IDirect3DDevice8, ppZStencilSurface: *?*D3D8Resource) callconv(w32cc.WINAPI) i32 {
    _ = this;
    ppZStencilSurface.* = allocSurface() orelse {
        ppZStencilSurface.* = null;
        return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    };
    return 0;
}

fn device_CreateVertexShader(this: *IDirect3DDevice8, pDeclaration: usize, pFunction: usize, pHandle: *u32, Usage: u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = pDeclaration;
    _ = pFunction;
    _ = Usage;
    pHandle.* = 0xBEEF0100 +% @as(u32, @truncate(@atomicLoad(usize, &next_resource, .monotonic)));
    return 0;
}

fn device_CreatePixelShader(this: *IDirect3DDevice8, pFunction: usize, pHandle: *u32) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = pFunction;
    pHandle.* = 0xBEEF0200 +% @as(u32, @truncate(@atomicLoad(usize, &next_resource, .monotonic)));
    return 0;
}

// Typed no-ops for unimplemented device methods (stdcall must pop correct arg count)
fn noop1(_: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
/// AddRef for pooled resources: single-owner for the guest's purposes,
/// so it reports 1 without counting — Release is what returns the slot.
fn resource_AddRef(_: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    return 1;
}
/// Release for pooled resources: frees the lazy data block and returns
/// the slot for reuse, so create/release cycles stop growing the host
/// heap. Returns 0 (no references left), as a real COM object would.
fn resource_Release(this: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    freeResource(this);
    return 0;
}
fn noop2(_: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
fn noop3(_: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
fn noop4(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
fn noop5(_: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
fn noop6(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
fn noop7(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}
fn noop9(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    return 0;
}

// --- Resource method implementations ---

/// Implementation status: Partially implemented (all resources belong to the shared device).
fn resource_GetDevice(this: *D3D8Resource, output: *?*IDirect3DDevice8) callconv(w32cc.WINAPI) i32 {
    _ = this;
    output.* = &global_d3d8_device;
    return w32.D3D_OK;
}

/// Implementation status: Partially implemented (one mip level).
fn texture_GetLevelCount(this: *D3D8Resource) callconv(w32cc.WINAPI) u32 {
    _ = this;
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
    const surface = allocSurface() orelse return @bitCast(w32.D3DERR_OUTOFVIDEOMEMORY);
    surface.* = this.*;
    surface.lpVtbl = &surface_vtbl;
    surface.parent = this;
    // The copy shares the parent's lazy data pointer, but the parent
    // owns that block: nulling it here keeps the child's Release from
    // freeing storage the parent still locks through, and LockRect
    // resolves `parent orelse this` and allocates on the owner anyway.
    surface.data = null;
    ppSurfaceLevel.* = surface;
    return w32.D3D_OK;
}

fn resourceData(resource: *D3D8Resource) ?[*]u8 {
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
    const comPtr = @import("../x86/thunks.zig").comPtr;

    d3d8_vtbl = .{
        .QueryInterface = d3d8_QueryInterface,
        .AddRef = d3d8_AddRef,
        .Release = d3d8_Release,
        .RegisterSoftwareDevice = comPtr(noop2, "IDirect3D8::RegisterSoftwareDevice"), // this, pInitializeFunction
        .GetAdapterCount = d3d8_GetAdapterCount,
        .GetAdapterIdentifier = d3d8_GetAdapterIdentifier,
        .GetAdapterModeCount = d3d8_GetAdapterModeCount,
        .EnumAdapterModes = d3d8_EnumAdapterModes,
        .GetAdapterDisplayMode = d3d8_GetAdapterDisplayMode,
        .CheckDeviceType = d3d8_CheckDeviceType,
        .CheckDeviceFormat = d3d8_CheckDeviceFormat,
        .CheckDeviceMultiSampleType = d3d8_CheckDeviceMultiSampleType,
        .CheckDepthStencilMatch = d3d8_CheckDepthStencilMatch,
        .GetDeviceCaps = d3d8_GetDeviceCaps,
        .GetAdapterMonitor = d3d8_GetAdapterMonitor,
        .CreateDevice = d3d8_CreateDevice,
    };

    // Arg counts: this + params. E.g. QueryInterface(this, riid, ppv) = 3 args
    const n1 = comPtr(noop1, "IDirect3DDevice8::noop1");
    const n2 = comPtr(noop2, "IDirect3DDevice8::noop2");
    const n3 = comPtr(noop3, "IDirect3DDevice8::noop3");
    const n4 = comPtr(noop4, "IDirect3DDevice8::noop4");
    const n5 = comPtr(noop5, "IDirect3DDevice8::noop5");
    const n6 = comPtr(noop6, "IDirect3DDevice8::noop6");
    const n7 = comPtr(noop7, "IDirect3DDevice8::noop7");
    const n9 = comPtr(noop9, "IDirect3DDevice8::noop9");
    device_vtbl = .{
        .QueryInterface = n3, // 0: this, riid, ppv
        .AddRef = n1, // 1: this
        .Release = device_Release,
        .TestCooperativeLevel = device_TestCooperativeLevel,
        .GetAvailableTextureMem = device_GetAvailableTextureMem,
        .ResourceManagerDiscardBytes = n2, // 5: this, Bytes
        .GetDirect3D = comPtr(device_GetDirect3D, "IDirect3DDevice8::GetDirect3D"),
        .GetDeviceCaps = device_GetDeviceCaps,
        .GetDisplayMode = device_GetDisplayMode,
        .GetCreationParameters = n2, // 9: this, pParameters
        .SetCursorProperties = n4, // 10: this, XHotSpot, YHotSpot, pCursorBitmap
        .SetCursorPosition = n4, // 11: this, X, Y, Flags
        .ShowCursor = n2, // 12: this, bShow
        .CreateAdditionalSwapChain = n3, // 13: this, pPresentParams, ppSwapChain
        .Reset = device_Reset,
        .Present = device_Present,
        .GetBackBuffer = comPtr(device_GetBackBuffer, "IDirect3DDevice8::GetBackBuffer"),
        .GetRasterStatus = n2, // 17: this, pRasterStatus
        .SetGammaRamp = n3, // 18: this, Flags, pRamp
        .GetGammaRamp = n2, // 19: this, pRamp
        .CreateTexture = comPtr(device_CreateTexture, "IDirect3DDevice8::CreateTexture"),
        .CreateVolumeTexture = n9, // 21: this, W, H, D, Levels, Usage, Fmt, Pool, ppVolTex
        .CreateCubeTexture = n7, // 22: this, EdgeLen, Levels, Usage, Fmt, Pool, ppCubeTex
        .CreateVertexBuffer = comPtr(device_CreateVertexBuffer, "IDirect3DDevice8::CreateVertexBuffer"),
        .CreateIndexBuffer = comPtr(device_CreateIndexBuffer, "IDirect3DDevice8::CreateIndexBuffer"),
        .CreateRenderTarget = comPtr(device_CreateRenderTarget, "IDirect3DDevice8::CreateRenderTarget"),
        .CreateDepthStencilSurface = comPtr(device_CreateDepthStencilSurface, "IDirect3DDevice8::CreateDepthStencilSurface"),
        .CreateImageSurface = comPtr(device_CreateImageSurface, "IDirect3DDevice8::CreateImageSurface"),
        .CopyRects = n6, // 28: this, pSrcSurf, pSrcRects, cRects, pDstSurf, pDstPoints
        .UpdateTexture = n3, // 29: this, pSrcTex, pDstTex
        .GetFrontBuffer = n2, // 30: this, pDestSurface
        .SetRenderTarget = comPtr(device_SetRenderTarget, "IDirect3DDevice8::SetRenderTarget"),
        .GetRenderTarget = comPtr(device_GetRenderTarget, "IDirect3DDevice8::GetRenderTarget"),
        .GetDepthStencilSurface = comPtr(device_GetDepthStencilSurface, "IDirect3DDevice8::GetDepthStencilSurface"),
        .BeginScene = device_BeginScene,
        .EndScene = device_EndScene,
        .Clear = device_Clear,
        .SetTransform = n3, // 37: this, State, pMatrix
        .GetTransform = n3, // 38: this, State, pMatrix
        .MultiplyTransform = n3, // 39: this, State, pMatrix
        .SetViewport = device_SetViewport,
        .GetViewport = device_GetViewport,
        .SetMaterial = n2, // 42: this, pMaterial
        .GetMaterial = n2, // 43: this, pMaterial
        .SetLight = n3, // 44: this, Index, pLight
        .GetLight = n3, // 45: this, Index, pLight
        .LightEnable = n3, // 46: this, Index, Enable
        .GetLightEnable = n3, // 47: this, Index, pEnable
        .SetClipPlane = n3, // 48: this, Index, pPlane
        .GetClipPlane = n3, // 49: this, Index, pPlane
        .SetRenderState = device_SetRenderState,
        .GetRenderState = comPtr(device_GetRenderState, "IDirect3DDevice8::GetRenderState"), // 51: this, State, pValue
        .BeginStateBlock = n1, // 52: this
        .EndStateBlock = n2, // 53: this, pToken
        .ApplyStateBlock = n2, // 54: this, Token
        .CaptureStateBlock = n2, // 55: this, Token
        .DeleteStateBlock = n2, // 56: this, Token
        .CreateStateBlock = n3, // 57: this, Type, pToken
        .SetClipStatus = n2, // 58: this, pClipStatus
        .GetClipStatus = n2, // 59: this, pClipStatus
        .GetTexture = n3, // 60: this, Stage, ppTexture
        .SetTexture = n3, // 61: this, Stage, pTexture
        .GetTextureStageState = n4, // 62: this, Stage, Type, pValue
        .SetTextureStageState = n4, // 63: this, Stage, Type, Value
        .ValidateDevice = n2, // 64: this, pNumPasses
        .GetInfo = n4, // 65: this, DevInfoID, pDevInfoStruct, Size
        .SetPaletteEntries = n3, // 66: this, PaletteNumber, pEntries
        .GetPaletteEntries = n3, // 67: this, PaletteNumber, pEntries
        .SetCurrentTexturePalette = n2, // 68: this, PaletteNumber
        .GetCurrentTexturePalette = n2, // 69: this, pPaletteNumber
        .DrawPrimitive = n4, // 70: this, PrimitiveType, StartVertex, PrimitiveCount
        .DrawIndexedPrimitive = n7, // 71: this, Type, MinIndex, NumVertices, StartIndex, PrimCount, unused
        .DrawPrimitiveUP = n5, // 72: this, PrimitiveType, PrimitiveCount, pVertexStreamZeroData, VertexStreamZeroStride
        .DrawIndexedPrimitiveUP = n9, // 73: this, PrimType, MinVertexIdx, NumVertexIdx, PrimCount, pIdxData, IdxDataFmt, pVertData, VertStride
        .ProcessVertices = n6, // 74: this, SrcStartIdx, DestIdx, VertexCount, pDestBuf, Flags
        .CreateVertexShader = comPtr(device_CreateVertexShader, "IDirect3DDevice8::CreateVertexShader"),
        .SetVertexShader = n2, // 76: this, Handle
        .GetVertexShader = n2, // 77: this, pHandle
        .DeleteVertexShader = n2, // 78: this, Handle
        .SetVertexShaderConstant = n4, // 79: this, Register, pConstantData, ConstantCount
        .GetVertexShaderConstant = n4, // 80: this, Register, pConstantData, ConstantCount
        .GetVertexShaderDeclaration = n4, // 81: this, Handle, pData, pSizeOfData
        .GetVertexShaderFunction = n4, // 82: this, Handle, pData, pSizeOfData
        .SetStreamSource = n4, // 83: this, StreamNumber, pStreamData, Stride
        .GetStreamSource = n4, // 84: this, StreamNumber, ppStreamData, pStride
        .SetIndices = n3, // 85: this, pIndexData, BaseVertexIndex
        .GetIndices = n3, // 86: this, ppIndexData, pBaseVertexIndex
        .CreatePixelShader = comPtr(device_CreatePixelShader, "IDirect3DDevice8::CreatePixelShader"),
        .SetPixelShader = n2, // 88: this, Handle
        .GetPixelShader = n2, // 89: this, pHandle
        .DeletePixelShader = n2, // 90: this, Handle
        .SetPixelShaderConstant = n4, // 91: this, Register, pConstantData, ConstantCount
        .GetPixelShaderConstant = n4, // 92: this, Register, pConstantData, ConstantCount
        .DrawRectPatch = n4, // 93: this, Handle, pNumSegs, pRectPatchInfo
        .DrawTriPatch = n4, // 94: this, Handle, pNumSegs, pTriPatchInfo
        .DeletePatch = n2, // 95: this, Handle
        .CreateQuery = n1, // 96: padding
    };

    // Initialize resource vtable — all entries use noop3 (handles up to this+2 args safely)
    // Specific overrides: [0]=QI(3), [1]=AddRef(1), [2]=Release(1)
    // Texture-specific: [17]=GetSurfaceLevel(this, Level, ppSurf)=3, [18]=LockRect(this,Level,pLocked,pRect,Flags)=5
    // VB-specific: [11]=Lock(this,Offset,Size,ppbData,Flags)=5, [12]=Unlock(this)=1
    for (&resource_vtbl) |*entry| {
        entry.* = comPtr(noop3, "D3D8Resource::noop3");
    }
    resource_vtbl[0] = n3; // QueryInterface
    resource_vtbl[1] = comPtr(resource_AddRef, "D3D8Resource::AddRef"); // AddRef
    resource_vtbl[2] = comPtr(resource_Release, "D3D8Resource::Release"); // Release
    // IDirect3DResource8 methods (3-10) — set correct arg-count noops
    resource_vtbl[3] = comPtr(resource_GetDevice, "IDirect3DResource8::GetDevice");
    resource_vtbl[4] = n5; // SetPrivateData(this, refguid, pData, SizeOfData, Flags)
    resource_vtbl[5] = n4; // GetPrivateData(this, refguid, pData, pSizeOfData)
    resource_vtbl[6] = n2; // FreePrivateData(this, refguid)
    resource_vtbl[7] = n2; // SetPriority(this, PriorityNew)
    resource_vtbl[8] = n1; // GetPriority(this)
    resource_vtbl[9] = n1; // PreLoad(this)
    resource_vtbl[10] = n1; // GetType(this)

    // IDirect3DVertexBuffer8: Lock at index 11, Unlock at 12, GetDesc at 13
    resource_vtbl[11] = comPtr(resource_VBLock, "D3D8Resource::Lock"); // Lock(this, Offset, Size, ppbData, Flags)
    resource_vtbl[12] = n1; // Unlock(this)
    resource_vtbl[13] = n2; // Vertex/index buffer GetDesc(this, pDesc)

    // IDirect3DTexture8 methods (14-18) — CORRECT indices per D3D8 SDK
    resource_vtbl[14] = comPtr(texture_GetLevelDesc, "IDirect3DTexture8::GetLevelDesc");
    resource_vtbl[15] = comPtr(resource_GetSurfaceLevel, "D3D8Resource::GetSurfaceLevel"); // GetSurfaceLevel(this, Level, ppSurf)
    resource_vtbl[16] = comPtr(resource_LockRect, "D3D8Resource::LockRect"); // LockRect(this, Level, pLockedRect, pRect, Flags)
    resource_vtbl[17] = n2; // UnlockRect(this, Level)
    resource_vtbl[18] = n2; // AddDirtyRect(this, pDirtyRect)

    // Texture LOD methods overlap the buffer Lock/Unlock/GetDesc slots.
    texture_vtbl = resource_vtbl;
    texture_vtbl[11] = n2; // SetLOD(this, level)
    texture_vtbl[12] = n1; // GetLOD(this)
    texture_vtbl[13] = comPtr(texture_GetLevelCount, "IDirect3DTexture8::GetLevelCount");

    // IDirect3DSurface8 does not inherit IDirect3DResource8: slots 7-10
    // take different arguments, and using the texture slots corrupts ESP.
    surface_vtbl = resource_vtbl;
    surface_vtbl[7] = comPtr(surface_GetContainer, "IDirect3DSurface8::GetContainer");
    surface_vtbl[8] = comPtr(surface_GetDesc, "IDirect3DSurface8::GetDesc");
    surface_vtbl[9] = comPtr(surface_LockRect, "IDirect3DSurface8::LockRect");
    surface_vtbl[10] = n1; // UnlockRect(this)

    global_d3d8.lpVtbl = &d3d8_vtbl;
    global_d3d8_device.lpVtbl = &device_vtbl;

    const builtin_module = "d3d8.dll";
    try environment.addBuiltinExportComptime(builtin_module, "Direct3DCreate8", stub_Direct3DCreate8);

    environment.addBuiltinVtableComptime(IDirect3D8Vtbl, &d3d8_vtbl);
    environment.addBuiltinVtableComptime(IDirect3DDevice8Vtbl, &device_vtbl);

    // For resource_vtbl which is an array of usize pointers, we manually register them
    // assuming safe defaults. If the guest calls them natively, dispatchNativeCall
    // will jump to them. These are mostly noops.
    if (comptime !@import("../platform.zig").uses_guest_memory) {
        for (&resource_vtbl) |*func_ptr| {
            if (func_ptr.* != 0) {
                const thunks = @import("../x86/thunks.zig");
                // Since we don't know param_len exactly for the array at comptime, we default to 12 bytes
                // which handles noop3 safely.
                thunks.registerNativeImport(@intCast(func_ptr.*), "COM", "D3D8ResourceMethod", 12);
            }
        }
    }

    // Finalize PE export directory so games that manually parse PE exports
    // (e.g. Europa 1400 TL) can find Direct3DCreate8 in the fake header.
    try environment.finalizeExports("d3d8.dll");
}

fn stub_Direct3DCreate8(SDKVersion: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        trace.print("D3D8: Direct3DCreate8(version={d})\n", .{SDKVersion});
        trace.print("D3D8: global_d3d8 at {x}, vtbl at {x}\n", .{ @intFromPtr(&global_d3d8), @intFromPtr(global_d3d8.lpVtbl) });
        trace.print("D3D8: vtbl[10] CheckDeviceFormat at {x}\n", .{@intFromPtr(global_d3d8.lpVtbl.CheckDeviceFormat)});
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
    defer freeResource(first);
    first.lpVtbl = &texture_vtbl;
    for (0..64) |_| {
        const next = allocSurface() orelse return error.OutOfMemory;
        defer freeResource(next);
        try std.testing.expect(next != first);
    }
    try std.testing.expect(first.lpVtbl == &texture_vtbl);
}

test "D3D8 surface levels retain texture metadata and parent identity" {
    var texture = D3D8Resource{ .lpVtbl = &texture_vtbl, .width = 64, .height = 16, .format = 21, .pool = 1 };
    var surface: ?*D3D8Resource = null;
    try std.testing.expectEqual(@as(i32, 0), resource_GetSurfaceLevel(&texture, 0, &surface));
    defer freeResource(surface.?);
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
    defer freeResource(surface.?);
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

test "D3D8 Present copies BGRA verbatim and Clear fills each pixel" {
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
    try std.testing.expectEqualSlices(u8, &sb, &fb);
    try std.testing.expectEqual(@as(i32, 0), device_Clear(&global_d3d8_device, 0, 0, 3, 0x00A1B2C3, 0, 0));
    for (0..6) |i| try std.testing.expectEqualSlices(u8, &[_]u8{ 0xC3, 0xB2, 0xA1, 255 }, sb[i * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24 }, &fb);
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
    defer for (held) |slot| freeResource(slot);
    try std.testing.expect(allocResource() == null);
    var overflow: ?*D3D8Resource = @ptrFromInt(0x1000);
    try std.testing.expect(device_CreateTexture(&global_d3d8_device, 8, 8, 1, 0, 21, 0, &overflow) < 0);
    try std.testing.expect(overflow == null);
    freeResource(held[0]);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(held[0]));
    const reused = allocResource() orelse return error.OutOfMemory;
    defer freeResource(reused);
    try std.testing.expectEqual(reused, held[0]);
    try std.testing.expectEqual(@as(usize, 0), reused.data_len);
    try std.testing.expect(reused.data == null);
}

test "D3D8 Release frees the lazy data block and keeps double-release safe" {
    const resource = allocResource() orelse return error.OutOfMemory;
    defer freeResource(resource);
    resource.data_len = 64;
    _ = resourceData(resource) orelse return error.OutOfMemory;
    try std.testing.expect(resource.data != null);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(resource));
    try std.testing.expect(!resource.in_use);
    try std.testing.expect(resource.data == null);
    try std.testing.expectEqual(@as(u32, 0), resource_Release(resource));
    const again = allocResource() orelse return error.OutOfMemory;
    defer freeResource(again);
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
