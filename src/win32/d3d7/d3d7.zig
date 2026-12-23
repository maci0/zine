// Direct3D stubs — IDirect3D7, IDirect3D3, IDirect3DDevice3, IDirect3DViewport3
//
// Europa 1400 uses IDirect3D3 (obtained via IDirectDraw::QueryInterface).
// It then calls IDirect3D3::CreateDevice to get IDirect3DDevice3.
// These have DIFFERENT vtable layouts from IDirect3D7/IDirect3DDevice7.
// See docs/DX_VTABLES.md for the authoritative reference.

const std = @import("std");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const com = @import("../com.zig");
const failing = com.failing;
const display_surface = @import("../display_surface.zig");
const ddraw = @import("../ddraw.zig");
const noop = com.noop;
const method = com.method;
const callGuest = com.callGuest;
const rasterizer = @import("rasterizer.zig");
const vertex_buffer = @import("vertex_buffer.zig");
const state = @import("state.zig");

// ===== IDirect3D7 =====

pub const IDirect3D7 = extern struct {
    lpVtbl: *const IDirect3D7Vtbl,
};

// IDirect3D7 vtable: 8 methods
const IDirect3D7Vtbl = extern struct {
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    EnumDevices: u32, // 3
    CreateDevice: u32, // 4
    CreateVertexBuffer: u32, // 5
    EnumZBufferFormats: u32, // 6
    EvictManagedTextures: u32, // 7
};

// IDirect3D3 vtable: 12 methods (from Wine d3d.h)
// 0: QueryInterface
// 1: AddRef
// 2: Release
// 3: EnumDevices
// 4: CreateLight
// 5: CreateMaterial
// 6: CreateViewport
// 7: FindDevice
// 8: CreateDevice
// 9: CreateVertexBuffer
// 10: EnumZBufferFormats
// 11: EvictManagedTextures
const IDirect3D3Vtbl = extern struct {
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    EnumDevices: u32, // 3
    CreateLight: u32, // 4
    CreateMaterial: u32, // 5
    CreateViewport: u32, // 6
    FindDevice: u32, // 7
    CreateDevice: u32, // 8
    CreateVertexBuffer: u32, // 9
    EnumZBufferFormats: u32, // 10
    EvictManagedTextures: u32, // 11
};

// ===== IDirect3DDevice3 =====
// 42 methods — see docs/DX_VTABLES.md for the reference

pub const IDirect3DDevice3 = extern struct {
    lpVtbl: *const IDirect3DDevice3Vtbl,
};

const IDirect3DDevice3Vtbl = extern struct {
    // IUnknown (0-2)
    QueryInterface: u32, // 0: 0x00
    AddRef: u32, // 1: 0x04
    Release: u32, // 2: 0x08
    // IDirect3DDevice3 (3-41)
    GetCaps: u32, // 3: 0x0C  GetCaps(D3DDEVICEDESC*, D3DDEVICEDESC*)
    GetStats: u32, // 4: 0x10
    AddViewport: u32, // 5: 0x14  AddViewport(IDirect3DViewport3*)
    DeleteViewport: u32, // 6: 0x18
    NextViewport: u32, // 7: 0x1C
    EnumTextureFormats: u32, // 8: 0x20  EnumTextureFormats(callback, ctx)
    BeginScene: u32, // 9: 0x24
    EndScene: u32, // 10: 0x28
    GetDirect3D: u32, // 11: 0x2C
    SetCurrentViewport: u32, // 12: 0x30
    GetCurrentViewport: u32, // 13: 0x34
    SetRenderTarget: u32, // 14: 0x38
    GetRenderTarget: u32, // 15: 0x3C
    Begin: u32, // 16: 0x40
    BeginIndexed: u32, // 17: 0x44
    Vertex: u32, // 18: 0x48
    Index: u32, // 19: 0x4C
    End: u32, // 20: 0x50
    GetRenderState: u32, // 21: 0x54
    SetRenderState: u32, // 22: 0x58
    GetLightState: u32, // 23: 0x5C
    SetLightState: u32, // 24: 0x60
    SetTransform: u32, // 25: 0x64
    GetTransform: u32, // 26: 0x68
    MultiplyTransform: u32, // 27: 0x6C
    DrawPrimitive: u32, // 28: 0x70
    DrawIndexedPrimitive: u32, // 29: 0x74
    SetClipStatus: u32, // 30: 0x78
    GetClipStatus: u32, // 31: 0x7C
    DrawPrimitiveStrided: u32, // 32: 0x80
    DrawIndexedPrimitiveStrided: u32, // 33: 0x84
    DrawPrimitiveVB: u32, // 34: 0x88
    DrawIndexedPrimitiveVB: u32, // 35: 0x8C
    ComputeSphereVisibility: u32, // 36: 0x90
    GetTexture: u32, // 37: 0x94
    SetTexture: u32, // 38: 0x98
    GetTextureStageState: u32, // 39: 0x9C
    SetTextureStageState: u32, // 40: 0xA0
    ValidateDevice: u32, // 41: 0xA4
};

// ===== IDirect3DViewport3 =====
// 21 methods — see docs/DX_VTABLES.md

pub const IDirect3DViewport3 = extern struct {
    lpVtbl: *const IDirect3DViewport3Vtbl,
};

const IDirect3DViewport3Vtbl = extern struct {
    QueryInterface: u32, // 0: 0x00
    AddRef: u32, // 1: 0x04
    Release: u32, // 2: 0x08
    Initialize: u32, // 3: 0x0C
    GetViewport: u32, // 4: 0x10
    SetViewport: u32, // 5: 0x14
    TransformVertices: u32, // 6: 0x18
    LightElements: u32, // 7: 0x1C
    SetBackground: u32, // 8: 0x20
    GetBackground: u32, // 9: 0x24
    SetBackgroundDepth: u32, // 10: 0x28
    GetBackgroundDepth: u32, // 11: 0x2C
    Clear: u32, // 12: 0x30
    AddLight: u32, // 13: 0x34
    DeleteLight: u32, // 14: 0x38
    NextLight: u32, // 15: 0x3C
    GetViewport2: u32, // 16: 0x40
    SetViewport2: u32, // 17: 0x44
    SetBackgroundDepth2: u32, // 18: 0x48
    GetBackgroundDepth2: u32, // 19: 0x4C
    Clear2: u32, // 20: 0x50
};

// ===== IDirect3DDevice7 (still needed for IDirect3D7 path) =====

pub const IDirect3DDevice7 = extern struct {
    lpVtbl: *const IDirect3DDevice7Vtbl,
};

// IDirect3DDevice7 vtable: 48 methods
const IDirect3DDevice7Vtbl = extern struct {
    QueryInterface: u32, // 0: 0x00
    AddRef: u32, // 1: 0x04
    Release: u32, // 2: 0x08
    GetCaps: u32, // 3: 0x0C
    EnumTextureFormats: u32, // 4: 0x10
    BeginScene: u32, // 5: 0x14
    EndScene: u32, // 6: 0x18
    GetDirect3D: u32, // 7
    SetRenderTarget: u32, // 8
    GetRenderTarget: u32, // 9
    Clear: u32, // 10
    SetTransform: u32, // 11
    GetTransform: u32, // 12
    SetViewport: u32, // 13
    MultiplyTransform: u32, // 14
    GetViewport: u32, // 15
    SetMaterial: u32, // 16
    GetMaterial: u32, // 17
    SetLight: u32, // 18
    GetLight: u32, // 19
    SetRenderState: u32, // 20
    GetRenderState: u32, // 21
    BeginStateBlock: u32, // 22
    EndStateBlock: u32, // 23
    PreLoad: u32, // 24
    DrawPrimitive: u32, // 25
    DrawIndexedPrimitive: u32, // 26
    SetClipStatus: u32, // 27
    GetClipStatus: u32, // 28
    DrawPrimitiveStrided: u32, // 29
    DrawIndexedPrimitiveStrided: u32, // 30
    DrawPrimitiveVB: u32, // 31
    DrawIndexedPrimitiveVB: u32, // 32
    ComputeSphereVisibility: u32, // 33
    GetTexture: u32, // 34
    SetTexture: u32, // 35
    GetTextureStageState: u32, // 36
    SetTextureStageState: u32, // 37
    ValidateDevice: u32, // 38
    ApplyStateBlock: u32, // 39
    CaptureStateBlock: u32, // 40
    DeleteStateBlock: u32, // 41
    CreateStateBlock: u32, // 42
    Load: u32, // 43
    LightEnable: u32, // 44
    GetLightEnable: u32, // 45
    SetClipPlane: u32, // 46
    GetClipPlane: u32, // 47
    GetInfo: u32, // 48
};

// ===== IDirect3DMaterial3 =====

pub const IDirect3DMaterial3 = extern struct {
    lpVtbl: *const IDirect3DMaterial3Vtbl,
};

const IDirect3DMaterial3Vtbl = extern struct {
    // IUnknown
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    // IDirect3DMaterial3
    SetMaterial: u32, // 3
    GetMaterial: u32, // 4
    GetHandle: u32, // 5
};

// ===== IDirect3DLight =====

pub const IDirect3DLight = extern struct {
    lpVtbl: *const IDirect3DLightVtbl,
};

const IDirect3DLightVtbl = extern struct {
    // IUnknown
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    // IDirect3DLight
    Initialize: u32, // 3
    SetLight: u32, // 4
    GetLight: u32, // 5
};

// ===== IDirect3DTexture2 =====

pub const IDirect3DTexture2 = extern struct {
    lpVtbl: *const IDirect3DTexture2Vtbl,
};

const IDirect3DTexture2Vtbl = extern struct {
    // IUnknown (0-2)
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    // IDirect3DTexture2 (3-5)
    GetHandle: u32, // 3
    PaletteChanged: u32, // 4
    Load: u32, // 5
};

const MAX_TEXTURES = 64;
var texture_pool: [MAX_TEXTURES]IDirect3DTexture2 = undefined;
var texture_pool_count: u32 = 0;
var texture2_vtbl: IDirect3DTexture2Vtbl = undefined;

// ===== Instances =====

/// Guards texture_pool_count + slot claim in allocTexture: racing
/// QueryInterface calls read the same count and handed out the same
/// slot. Leaf lock, held only across the count bump, never a guest call.
var texture_pool_mutex: @import("../../runtime.zig").Mutex = .{};

pub var global_d3d7: IDirect3D7 = undefined;
pub var global_d3d3: IDirect3D7 = undefined; // IDirect3D3-compatible vtable, same struct type
var global_d3d7_device: IDirect3DDevice7 = undefined;
var global_d3d3_device: IDirect3DDevice3 = undefined;
var global_viewport3: IDirect3DViewport3 = undefined;
var global_material3: IDirect3DMaterial3 = undefined;
var global_light: IDirect3DLight = undefined;

var d3d7_vtbl: IDirect3D7Vtbl = undefined;
var d3d3_vtbl: IDirect3D3Vtbl = undefined;
var device7_vtbl: IDirect3DDevice7Vtbl = undefined;
var device3_vtbl: IDirect3DDevice3Vtbl = undefined;
var viewport3_vtbl: IDirect3DViewport3Vtbl = undefined;
var material3_vtbl: IDirect3DMaterial3Vtbl = undefined;
var light_vtbl: IDirect3DLightVtbl = undefined;

/// Allocate a texture object from the pool for QueryInterface.
pub fn allocTexture() *IDirect3DTexture2 {
    texture_pool_mutex.lock();
    defer texture_pool_mutex.unlock();
    if (texture_pool_count < MAX_TEXTURES) {
        const idx = texture_pool_count;
        texture_pool[idx].lpVtbl = &texture2_vtbl;
        texture_pool_count += 1;
        return &texture_pool[idx];
    }
    // Out of pool — recycle last one
    return &texture_pool[MAX_TEXTURES - 1];
}

/// The set and get methods of a viewport structure of `dwords`, whose dwX, dwY,
/// dwWidth and dwHeight start at `rect`. D3DVIEWPORT and D3DVIEWPORT2 have their
/// size before that, D3DVIEWPORT7 has none.
fn StoredViewport(comptime name: []const u8, comptime dwords: usize, comptime rect: usize) type {
    return struct {
        var stored: ?[dwords]u32 = null;

        fn set(_: usize, viewport: ?*align(1) const [dwords]u32) callconv(w32cc.WINAPI) i32 {
            const given = (viewport orelse return w32.DDERR_INVALIDPARAMS).*;
            if (rect == 1 and given[0] != dwords * 4) return w32.DDERR_INVALIDPARAMS;
            stored = given;
            rasterizer.setViewportRect(given[rect], given[rect + 1], given[rect + 2], given[rect + 3]);
            if (trace.enable_tracing) trace.print("D3D7: Set" ++ name ++ "(width={d}, height={d})\n", .{ given[rect + 2], given[rect + 3] });
            return w32.D3D_OK;
        }

        /// Before any set, the display mode's size.
        fn get(_: usize, viewport: ?*align(1) [dwords]u32) callconv(w32cc.WINAPI) i32 {
            const out = viewport orelse return w32.DDERR_INVALIDPARAMS;
            var initial: [dwords]u32 = @splat(0);
            if (rect == 1) initial[0] = dwords * 4 else initial[5] = @bitCast(@as(f32, 1)); // dvMaxZ
            initial[rect + 2] = display_surface.width;
            initial[rect + 3] = display_surface.height;
            out.* = stored orelse initial;
            if (trace.enable_tracing) trace.print("D3D7: Get" ++ name ++ " -> width={d}, height={d}\n", .{ out[rect + 2], out[rect + 3] });
            return w32.D3D_OK;
        }
    };
}
const Viewport1 = StoredViewport("Viewport", 11, 1);
const Viewport2 = StoredViewport("Viewport2", 11, 1);
const Viewport7 = StoredViewport("Viewport7", 6, 0);

// ===== Pipeline State Storage =====

/// Texture stage state: 8 stages × 32 state types.
const MAX_TEXTURE_STAGES = 8;
const MAX_TSS_STATES = 32;
var texture_stage_states: [MAX_TEXTURE_STAGES][MAX_TSS_STATES]u32 = @as([MAX_TEXTURE_STAGES][MAX_TSS_STATES]u32, @splat(@as([MAX_TSS_STATES]u32, @splat(0))));

/// Active texture handles per stage.
var texture_handles: [MAX_TEXTURE_STAGES]usize = @as([MAX_TEXTURE_STAGES]usize, @splat(0));

/// The diffuse color of the material, ARGB.
var material_color: u32 = 0;
/// What IDirect3DViewport3::Clear fills with.
var viewport_bg_color: u32 = 0;

/// Handle of the one material.
const material_handle = 1;

/// Keeps the diffuse color of a D3DMATERIAL, which follows its size.
fn material3_SetMaterial(_: usize, material: ?*align(1) const extern struct { size: u32, diffuse: [4]f32 }) callconv(w32cc.WINAPI) i32 {
    const c = (material orelse return w32.DDERR_INVALIDPARAMS).diffuse;
    const chan = struct {
        fn f(v: f32) u32 {
            if (!std.math.isFinite(v)) return 0;
            return @intFromFloat(@min(@max(v, 0.0), 1.0) * 255.0 + 0.5);
        }
    }.f;
    material_color = (chan(c[3]) << 24) | (chan(c[0]) << 16) | (chan(c[1]) << 8) | chan(c[2]);
    return w32.D3D_OK;
}

/// The color is that of the material now: as all share one object, a later
/// SetMaterial is likely for another.
fn vp_SetBackground(_: usize, handle: u32) callconv(w32cc.WINAPI) i32 {
    if (handle != material_handle) return w32.DDERR_INVALIDPARAMS;
    viewport_bg_color = material_color;
    return w32.D3D_OK;
}

// ===== IDirect3D7/D3D3 Implementations =====

// IID_IDirect3DHALDevice = {84E63dE0-46AA-11CF-816F-0000C020156E}
const hal_guid = [16]u8{ 0xE0, 0x3D, 0xE6, 0x84, 0xAA, 0x46, 0xCF, 0x11, 0x81, 0x6F, 0x00, 0x00, 0xC0, 0x20, 0x15, 0x6E };

fn d3d7_QueryInterface(this: *IDirect3D7, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = riid;
    if (trace.enable_tracing) trace.print("D3D7: IDirect3D7::QueryInterface\n", .{});
    ppvObj.* = @ptrCast(this);
    return w32.S_OK;
}

fn d3d7_AddRef(_: *IDirect3D7) callconv(w32cc.WINAPI) u32 {
    return 1;
}

fn d3d7_Release(_: *IDirect3D7) callconv(w32cc.WINAPI) u32 {
    return 1;
}

// D3DPRIMCAPS is 56 bytes (14 DWORDs), NOT 48!
// Layout verified from Wine d3dcaps.h — see docs/DX_VTABLES.md
const primitive_caps = [14]u32{
    56, // dwSize
    0x3FF, // dwMiscCaps
    0x1F01, // dwRasterCaps
    0xFF, // dwZCmpCaps
    0x1FF, // dwSrcBlendCaps
    0x1FF, // dwDestBlendCaps
    0xFF, // dwAlphaCmpCaps
    0x1F, // dwShadeCaps
    0x1FF, // dwTextureCaps
    0x7, // dwTextureFilterCaps
    0x7, // dwTextureBlendCaps
    0x7, // dwTextureAddressCaps
    32, // dwStippleWidth
    32, // dwStippleHeight
};

/// D3DDEVICEDESC (old-style) = 252 bytes (0xFC), as DWORDs.
const device_desc: [63]u32 = blk: {
    var desc: [63]u32 = @splat(0);
    desc[0x00 / 4] = 252; // dwSize
    desc[0x04 / 4] = 0x7FF; // dwFlags = all capability groups present
    desc[0x08 / 4] = 2; // dcmColorModel = D3DCOLOR_RGB (NOT 1 which is MONO!)
    desc[0x0C / 4] = 0x00017FF1; // dwDevCaps
    desc[0x10 / 4] = 8; // dtcTransformCaps.dwSize
    desc[0x14 / 4] = 1; // dtcTransformCaps.dwCaps = D3DTRANSFORMCAPS_CLIP
    desc[0x18 / 4] = 1; // bClipping = TRUE
    desc[0x1C / 4] = 16; // dlcLightingCaps.dwSize
    desc[0x20 / 4] = 0x1E; // dlcLightingCaps.dwCaps
    desc[0x28 / 4] = 8; // dlcLightingCaps.dwNumLights
    desc[0x2C / 4 ..][0..14].* = primitive_caps; // dpcLineCaps
    desc[0x64 / 4 ..][0..14].* = primitive_caps; // dpcTriCaps
    desc[0x9C / 4] = 0x0F00; // dwDeviceRenderBitDepth = DDBD_8|DDBD_16|DDBD_24|DDBD_32
    desc[0xA0 / 4] = 0x0E00; // dwDeviceZBufferBitDepth = DDBD_16|DDBD_24|DDBD_32
    desc[0xA8 / 4] = 65536; // dwMaxVertexCount
    desc[0xAC / 4] = 1; // dwMinTextureWidth
    desc[0xB0 / 4] = 1; // dwMinTextureHeight
    desc[0xB4 / 4] = 2048; // dwMaxTextureWidth
    desc[0xB8 / 4] = 2048; // dwMaxTextureHeight
    break :blk desc;
};

/// D3DDEVICEDESC7 is another structure, of 236 bytes and without a size field.
const device_desc7: [59]u32 = blk: {
    var desc: [59]u32 = @splat(0);
    desc[0] = 0x00017FF1; // dwDevCaps
    desc[4 / 4 ..][0..14].* = primitive_caps; // dpcLineCaps
    desc[60 / 4 ..][0..14].* = primitive_caps; // dpcTriCaps
    desc[116 / 4] = 0x0F00; // dwDeviceRenderBitDepth
    desc[120 / 4] = 0x0E00; // dwDeviceZBufferBitDepth
    desc[124 / 4] = 1; // dwMinTextureWidth
    desc[128 / 4] = 1; // dwMinTextureHeight
    desc[132 / 4] = 2048; // dwMaxTextureWidth
    desc[136 / 4] = 2048; // dwMaxTextureHeight
    desc[196 / 4 ..][0..4].* = @bitCast(hal_guid); // deviceGUID
    break :blk desc;
};

fn d3d7_EnumDevices(_: *IDirect3D7, lpEnumDevicesCallback: usize, lpUserArg: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: IDirect3D7::EnumDevices\n", .{});

    if (lpEnumDevicesCallback != 0) {
        // D3D7 EnumDevices callback: HRESULT CALLBACK(LPSTR lpDeviceDescription, LPSTR lpDeviceName, LPD3DDEVICEDESC7 lpD3DDeviceDesc, LPVOID lpContext)
        _ = callGuest(lpEnumDevicesCallback, .{ "Zine HAL Device", "HAL", &device_desc7, lpUserArg });
    }
    return w32.D3D_OK;
}

/// IDirect3D3 EnumDevices — callback takes 6 args:
/// HRESULT CALLBACK(GUID* lpGuid, LPSTR lpDesc, LPSTR lpName, LPD3DDEVICEDESC lpHWDesc, LPD3DDEVICEDESC lpHELDesc, LPVOID lpCtx)
fn d3d3_EnumDevices(_: *IDirect3D7, lpEnumDevicesCallback: usize, lpUserArg: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: IDirect3D3::EnumDevices\n", .{});

    if (lpEnumDevicesCallback != 0) {
        var hel_desc: [63]u32 = @splat(0);
        hel_desc[0x00 / 4] = 252; // dwSize

        if (trace.enable_tracing) trace.print("D3D7: EnumDevices callback=0x{x} calling with HAL guid\n", .{lpEnumDevicesCallback});
        const result = callGuest(lpEnumDevicesCallback, .{ &hal_guid, "Zine HAL Device", "HAL", &device_desc, &hel_desc, lpUserArg });
        if (trace.enable_tracing) trace.print("D3D7: EnumDevices callback returned {d}\n", .{result});
    }
    return w32.D3D_OK;
}

fn d3d7_CreateDevice(_: *IDirect3D7, rclsid: usize, lpDDS: usize, lplpD3DDevice: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = rclsid;
    if (trace.enable_tracing) trace.print("D3D7: IDirect3D7::CreateDevice\n", .{});
    renderer.setResolution(display_surface.width, display_surface.height);
    _ = ddraw.setRenderTarget(lpDDS);
    lplpD3DDevice.* = @ptrCast(&global_d3d7_device);
    return w32.D3D_OK;
}

/// IDirect3D3::CreateDevice(this, rclsid, pDDS, ppDevice, pUnkOuter)
fn d3d3_CreateDevice(_: *IDirect3D7, rclsid: usize, lpDDS: usize, lplpD3DDevice: *?*anyopaque, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = rclsid;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("D3D7: IDirect3D3::CreateDevice\n", .{});
    renderer.setResolution(display_surface.width, display_surface.height);
    _ = ddraw.setRenderTarget(lpDDS);
    lplpD3DDevice.* = @ptrCast(&global_d3d3_device);
    // Signal that a paint is needed — so the next PeekMessageA returns WM_PAINT,
    // allowing the game's WndProc to initialize rendering now that the D3D device exists.
    const user32 = @import("../user32/state.zig");
    user32.setNeedsPaint(true);
    return w32.D3D_OK;
}

fn d3d7_CreateVertexBuffer(_: *IDirect3D7, lpVBDesc: usize, lplpD3DVertexBuffer: *?*anyopaque, _: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: CreateVertexBuffer\n", .{});
    var result: i32 = undefined;
    lplpD3DVertexBuffer.* = @ptrCast(vertex_buffer.create(lpVBDesc, &result));
    return result;
}

/// IDirect3D3 takes a trailing pUnkOuter that IDirect3D7 dropped.
fn d3d3_CreateVertexBuffer(this: *IDirect3D7, lpVBDesc: usize, lplpD3DVertexBuffer: *?*anyopaque, dwFlags: u32, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = pUnkOuter;
    return d3d7_CreateVertexBuffer(this, lpVBDesc, lplpD3DVertexBuffer, dwFlags);
}

fn d3d7_EnumZBufferFormats(_: *IDirect3D7, riidDevice: usize, lpEnumCallback: usize, lpContext: usize) callconv(w32cc.WINAPI) i32 {
    _ = riidDevice;
    if (trace.enable_tracing) trace.print("D3D7: EnumZBufferFormats\n", .{});
    if (lpEnumCallback != 0) {
        var pf: w32.DDPIXELFORMAT = std.mem.zeroes(w32.DDPIXELFORMAT);
        pf.dwSize = 32;
        pf.dwFlags = 0x00000400; // DDPF_ZBUFFER
        pf.dwRGBBitCount = 16; // dwZBufferBitDepth
        pf.dwRBitMask = 0xFFFF; // dwZBitMask
        _ = callGuest(lpEnumCallback, .{ &pf, lpContext });
    }
    return w32.D3D_OK;
}

// ===== IDirect3D3 Specific Stubs =====

/// Vtable entry of a method that creates one of the global objects.
fn creating(comptime object: anytype, comptime name: []const u8) u32 {
    return method(struct {
        fn func(_: *IDirect3D7, out: *?*anyopaque, _: usize) callconv(w32cc.WINAPI) i32 {
            if (trace.enable_tracing) trace.print("D3D7: IDirect3D3::Create" ++ name ++ "\n", .{});
            out.* = @ptrCast(object);
            return w32.D3D_OK;
        }
    }.func);
}

fn d3d3_FindDevice(_: *IDirect3D7, pSearch: usize, pResult: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: IDirect3D3::FindDevice(search=0x{x}, result=0x{x})\n", .{ pSearch, pResult });
    if (pResult != 0) {
        const dest = @as([*]u8, @ptrFromInt(pResult + 4));
        @memcpy(dest[0..16], &hal_guid);
    }
    return w32.D3D_OK;
}

// ===== IDirect3DTexture2 Implementation =====

fn texture2_GetHandle(this: *IDirect3DTexture2, hDevice: usize, lpHandle: *u32) callconv(w32cc.WINAPI) i32 {
    _ = hDevice;
    // Return a unique handle based on pool index (1-based, 0 = no texture)
    const base = @intFromPtr(&texture_pool[0]);
    const addr = @intFromPtr(this);
    const idx: u32 = if (addr >= base) @intCast((addr - base) / @sizeOf(IDirect3DTexture2)) else 0;
    lpHandle.* = idx + 1;
    if (trace.enable_tracing) trace.print("D3D7: IDirect3DTexture2::GetHandle -> {d}\n", .{idx + 1});
    return w32.D3D_OK;
}

// ===== IDirect3DDevice3 Implementations =====

/// The same capabilities for the hardware and the emulation, in as much of a
/// D3DDEVICEDESC as the guest's version has.
fn device3_GetCaps(_: usize, hardware: usize, emulation: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D3Dev: GetCaps\n", .{});
    for ([_]usize{ hardware, emulation }) |address| {
        if (address == 0) continue;
        const out: [*]align(1) u32 = @ptrFromInt(address);
        const len = @min(out[0] / 4, device_desc.len);
        if (len == 0) return w32.DDERR_INVALIDPARAMS;
        @memcpy(out[1..len], device_desc[1..len]);
    }
    return w32.D3D_OK;
}

/// Vtable entry of a method that hands out one of the global objects.
fn handingOut(comptime object: anytype) u32 {
    return method(struct {
        fn func(_: usize, out: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
            out.* = @ptrCast(object);
            return w32.D3D_OK;
        }
    }.func);
}

/// Without a reference count, as textures have none.
fn device7_GetTexture(_: usize, stage: u32, out: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    out.* = null;
    if (stage >= MAX_TEXTURE_STAGES) return w32.DDERR_INVALIDPARAMS;
    out.* = @ptrFromInt(texture_handles[stage]);
    return w32.D3D_OK;
}

fn material3_GetHandle(_: usize, _: usize, handle: usize) callconv(w32cc.WINAPI) i32 {
    if (handle == 0) return w32.DDERR_INVALIDPARAMS;
    @as(*align(1) u32, @ptrFromInt(handle)).* = material_handle;
    return w32.D3D_OK;
}

fn device_SetRenderTarget(_: usize, surface: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: SetRenderTarget(0x{x})\n", .{surface});
    return ddraw.setRenderTarget(surface);
}

fn device_GetRenderTarget(_: usize, out: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    out.* = ddraw.getRenderTarget() orelse return w32.DDERR_INVALIDPARAMS;
    return w32.D3D_OK;
}

fn device_EndScene(_: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: EndScene\n", .{});
    ddraw.endScene();
    return w32.D3D_OK;
}

/// A DDPIXELFORMAT the enum callbacks see, in the masks the app expects.
const PixelFormat = struct { bpp: u32, r: u32, g: u32, b: u32, a: u32, flags: u32 };

fn enumTextureFormats(formats: []const PixelFormat, lpd3dEnumPixelProc: usize, lpArg: usize) void {
    if (lpd3dEnumPixelProc == 0) return;
    for (formats) |fmt| {
        var pf: w32.DDPIXELFORMAT = std.mem.zeroes(w32.DDPIXELFORMAT);
        pf.dwSize = 32;
        pf.dwFlags = fmt.flags;
        pf.dwRGBBitCount = fmt.bpp;
        pf.dwRBitMask = fmt.r;
        pf.dwGBitMask = fmt.g;
        pf.dwBBitMask = fmt.b;
        pf.dwRGBAlphaBitMask = fmt.a;
        if (callGuest(lpd3dEnumPixelProc, .{ &pf, lpArg }) == 0) break;
    }
}

fn device3_EnumTextureFormats(_: usize, lpd3dEnumPixelProc: usize, lpArg: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D3Dev: EnumTextureFormats\n", .{});
    enumTextureFormats(&.{
        .{ .bpp = 16, .r = 0xF800, .g = 0x07E0, .b = 0x001F, .a = 0, .flags = 0x40 }, // RGB565
        .{ .bpp = 16, .r = 0x7C00, .g = 0x03E0, .b = 0x001F, .a = 0x8000, .flags = 0x41 }, // ARGB1555
        .{ .bpp = 32, .r = 0x00FF0000, .g = 0x0000FF00, .b = 0x000000FF, .a = 0xFF000000, .flags = 0x41 }, // ARGB8888
        .{ .bpp = 32, .r = 0x00FF0000, .g = 0x0000FF00, .b = 0x000000FF, .a = 0, .flags = 0x40 }, // XRGB8888
    }, lpd3dEnumPixelProc, lpArg);
    return w32.D3D_OK;
}

// ===== IDirect3DDevice7 Implementations =====

fn device7_GetCaps(_: *IDirect3DDevice7, pCaps: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: IDirect3DDevice7::GetCaps\n", .{});
    if (pCaps == 0) return w32.DDERR_INVALIDPARAMS;
    @as(*align(1) [59]u32, @ptrFromInt(pCaps)).* = device_desc7;
    return w32.D3D_OK;
}

fn device7_EnumTextureFormats(_: *IDirect3DDevice7, lpd3dEnumPixelProc: usize, lpArg: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: EnumTextureFormats\n", .{});
    enumTextureFormats(&.{
        .{ .bpp = 16, .r = 0xF800, .g = 0x07E0, .b = 0x001F, .a = 0, .flags = 0x40 },
        .{ .bpp = 32, .r = 0x00FF0000, .g = 0x0000FF00, .b = 0x000000FF, .a = 0xFF000000, .flags = 0x41 },
        .{ .bpp = 32, .r = 0x00FF0000, .g = 0x0000FF00, .b = 0x000000FF, .a = 0, .flags = 0x40 },
    }, lpd3dEnumPixelProc, lpArg);
    return w32.D3D_OK;
}

/// Clears the target and the z-buffer in `rects`, D3DRECTs of left, top, right and
/// bottom, or all of them without any. What lies outside keeps its pixels.
fn clearRects(count: u32, rects: usize, flags: u32, color: u32, depth: f32) void {
    const D3DCLEAR_TARGET: u32 = 0x1;
    const D3DCLEAR_ZBUFFER: u32 = 0x2;
    const w = renderer.frameWidth();
    const h = renderer.frameHeight();
    if (flags & D3DCLEAR_TARGET != 0) ddraw.beginRender();
    const all = [1][4]i32{.{ 0, 0, std.math.maxInt(i32), std.math.maxInt(i32) }};
    const areas: []align(1) const [4]i32 = if (rects == 0 or count == 0) &all else @as([*]align(1) const [4]i32, @ptrFromInt(rects))[0..count];
    for (areas) |r| {
        // An ARGB color is the BGRA pixel of the target.
        if (flags & D3DCLEAR_TARGET != 0) ddraw.renderView().fillValue(r[0], r[1], r[2], r[3], color | 0xFF000000);
        if (flags & D3DCLEAR_ZBUFFER != 0) rasterizer.clearZBuffer(w, h, r[0], r[1], r[2], r[3], depth);
    }
}

fn device7_Clear(_: *IDirect3DDevice7, dwCount: u32, lpRects: usize, dwFlags: u32, dwColor: u32, dvZ: f32, dwStencil: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwStencil;
    if (trace.enable_tracing) trace.print("D3D7: Clear(count={d}, flags=0x{x}, color=0x{x:0>8}, z={d})\n", .{ dwCount, dwFlags, dwColor, @as(u32, @bitCast(dvZ)) });
    clearRects(dwCount, lpRects, dwFlags, dwColor, dvZ);
    return w32.D3D_OK;
}

/// IDirect3DViewport3::Clear(this, dwCount, lpRects, dwFlags).
fn vp_Clear(_: usize, dwCount: u32, lpRects: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("D3D7: Viewport3::Clear(count={d}, flags=0x{x})\n", .{ dwCount, dwFlags });
    // Without a background depth surface, that is the far plane.
    clearRects(dwCount, lpRects, dwFlags, viewport_bg_color, 1);
    return w32.D3D_OK;
}

fn vp_Clear2(_: usize, dwCount: u32, lpRects: usize, dwFlags: u32, dwColor: u32, dvZ: f32, dwStencil: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwStencil;
    if (trace.enable_tracing) trace.print("D3D7: Viewport3::Clear2(count={d}, flags=0x{x})\n", .{ dwCount, dwFlags });
    clearRects(dwCount, lpRects, dwFlags, dwColor, dvZ);
    return w32.D3D_OK;
}

/// ===== Pipeline State Implementations =====
/// SetTransform — shared implementation for Device3 (this, type, matrix) and Device7.
/// D3D3 Device3 slot 25: SetTransform(this, d3dts, lpD3DMatrix)
fn impl_SetTransform(_: usize, d3dts: usize, lpMatrix: usize) callconv(w32cc.WINAPI) usize {
    if (d3dts < state.max_transforms and lpMatrix != 0) {
        const src = @as(*align(1) const [16]f32, @ptrFromInt(lpMatrix));
        state.transform_matrices[d3dts] = src.*;
        if (trace.enable_tracing) trace.print("D3D7: SetTransform(type={d})\n", .{d3dts});
    }
    return 0; // D3D_OK
}

/// GetTransform — retrieves a stored transform matrix.
fn impl_GetTransform(_: usize, d3dts: usize, lpMatrix: usize) callconv(w32cc.WINAPI) usize {
    if (d3dts < state.max_transforms and lpMatrix != 0) {
        const dst = @as(*align(1) [16]f32, @ptrFromInt(lpMatrix));
        dst.* = state.transform_matrices[d3dts];
        if (trace.enable_tracing) trace.print("D3D7: GetTransform(type={d})\n", .{d3dts});
    }
    return 0;
}

/// MultiplyTransform — multiplies current matrix by new matrix: M[type] = M[type] × lpMatrix.
fn impl_MultiplyTransform(_: usize, d3dts: usize, lpMatrix: usize) callconv(w32cc.WINAPI) usize {
    if (d3dts < state.max_transforms and lpMatrix != 0) {
        const m = @as(*align(1) const [16]f32, @ptrFromInt(lpMatrix));
        state.transform_matrices[d3dts] = state.mat4x4Multiply(state.transform_matrices[d3dts], m.*);
        if (trace.enable_tracing) trace.print("D3D7: MultiplyTransform(type={d})\n", .{d3dts});
    }
    return 0;
}

/// SetRenderState — stores a render state value.
fn impl_SetRenderState(_: usize, dwState: usize, dwValue: usize) callconv(w32cc.WINAPI) usize {
    if (dwState < state.max_render_states) {
        state.render_states[dwState] = @truncate(dwValue);
        if (trace.enable_tracing) trace.print("D3D7: SetRenderState({d} = 0x{x})\n", .{ dwState, dwValue });
    }
    return 0;
}

/// GetRenderState — retrieves a stored render state.
fn impl_GetRenderState(_: usize, dwState: usize, lpdwValue: usize) callconv(w32cc.WINAPI) usize {
    if (dwState < state.max_render_states and lpdwValue != 0) {
        @as(*align(1) u32, @ptrFromInt(lpdwValue)).* = state.render_states[dwState];
    }
    return 0;
}

/// SetTexture — binds a texture handle to a stage.
fn impl_SetTexture(_: usize, dwStage: usize, lpTexture: usize) callconv(w32cc.WINAPI) usize {
    if (dwStage < MAX_TEXTURE_STAGES) {
        texture_handles[dwStage] = lpTexture;
        if (trace.enable_tracing) trace.print("D3D7: SetTexture(stage={d}, tex=0x{x})\n", .{ dwStage, lpTexture });
    }
    return 0;
}

/// SetTextureStageState — stores a texture stage state value.
fn impl_SetTextureStageState(_: usize, dwStage: usize, dwState: usize, dwValue: usize) callconv(w32cc.WINAPI) usize {
    if (dwStage < MAX_TEXTURE_STAGES and dwState < MAX_TSS_STATES) {
        texture_stage_states[dwStage][dwState] = @truncate(dwValue);
        if (trace.enable_tracing) trace.print("D3D7: SetTextureStageState(stage={d}, state={d}, val=0x{x})\n", .{ dwStage, dwState, dwValue });
    }
    return 0;
}

/// GetTextureStageState — retrieves a stored texture stage state.
fn impl_GetTextureStageState(_: usize, dwStage: usize, dwState: usize, lpdwValue: usize) callconv(w32cc.WINAPI) usize {
    if (dwStage < MAX_TEXTURE_STAGES and dwState < MAX_TSS_STATES and lpdwValue != 0) {
        @as(*align(1) u32, @ptrFromInt(lpdwValue)).* = texture_stage_states[dwStage][dwState];
    }
    return 0;
}

/// ===== Registration =====
/// Implementation status: Partially implemented
pub fn init() void {
    const N1 = noop(1, null);
    const N2 = noop(2, null);
    const N3 = noop(3, null);
    const N6 = noop(6, null);

    d3d7_vtbl = .{
        .QueryInterface = method(d3d7_QueryInterface),
        .AddRef = method(d3d7_AddRef),
        .Release = method(d3d7_Release),
        .EnumDevices = method(d3d7_EnumDevices),
        .CreateDevice = method(d3d7_CreateDevice),
        .CreateVertexBuffer = method(d3d7_CreateVertexBuffer),
        .EnumZBufferFormats = method(d3d7_EnumZBufferFormats),
        .EvictManagedTextures = noop(1, null),
    };

    d3d3_vtbl = .{
        .QueryInterface = method(d3d7_QueryInterface),
        .AddRef = method(d3d7_AddRef),
        .Release = method(d3d7_Release),
        .EnumDevices = method(d3d3_EnumDevices),
        .CreateLight = creating(&global_light, "Light"),
        .CreateMaterial = creating(&global_material3, "Material"),
        .CreateViewport = creating(&global_viewport3, "Viewport"),
        .FindDevice = method(d3d3_FindDevice),
        .CreateDevice = method(d3d3_CreateDevice),
        .CreateVertexBuffer = method(d3d3_CreateVertexBuffer),
        .EnumZBufferFormats = method(d3d7_EnumZBufferFormats),
        .EvictManagedTextures = noop(1, null),
    };

    // Queries of state that is not kept, state blocks and vertices given one by
    // one fail: the guest gets no answer that is not true.
    const F2 = failing(2, 0x80004001); // E_NOTIMPL
    const F3 = failing(3, 0x80004001);

    // IDirect3DDevice3 vtable — 42 methods (traced stubs)
    device3_vtbl = .{
        .QueryInterface = method(com.noInterface), // 0
        .AddRef = noop(1, "D3D3Dev: AddRef"), // 1
        .Release = noop(1, "D3D3Dev: Release"), // 2
        .GetCaps = method(device3_GetCaps), // 3
        .GetStats = F2, // 4
        .AddViewport = noop(2, "D3D3Dev: AddViewport"), // 5
        .DeleteViewport = noop(2, "D3D3Dev: DeleteViewport"), // 6
        .NextViewport = failing(4, 0x80004001), // 7
        .EnumTextureFormats = method(device3_EnumTextureFormats), // 8
        .BeginScene = noop(1, "D3D7: BeginScene"), // 9
        .EndScene = method(device_EndScene), // 10
        .GetDirect3D = handingOut(&global_d3d3), // 11
        .SetCurrentViewport = noop(2, "D3D3Dev: SetCurrentViewport"), // 12
        .GetCurrentViewport = handingOut(&global_viewport3), // 13
        .SetRenderTarget = method(device_SetRenderTarget), // 14
        .GetRenderTarget = method(device_GetRenderTarget), // 15
        .Begin = failing(4, 0x80004001), // 16
        .BeginIndexed = failing(6, 0x80004001), // 17
        .Vertex = failing(2, 0x80004001), // 18
        .Index = failing(2, 0x80004001), // 19
        .End = failing(2, 0x80004001), // 20
        .GetRenderState = method(impl_GetRenderState), // 21
        .SetRenderState = method(impl_SetRenderState), // 22
        .GetLightState = F3, // 23
        .SetLightState = noop(3, "D3D3Dev: SetLightState"), // 24
        .SetTransform = method(impl_SetTransform), // 25
        .GetTransform = method(impl_GetTransform), // 26
        .MultiplyTransform = method(impl_MultiplyTransform), // 27
        .DrawPrimitive = method(rasterizer.impl_DrawPrimitive), // 28
        .DrawIndexedPrimitive = method(rasterizer.impl_DrawIndexedPrimitive), // 29
        .SetClipStatus = noop(2, "D3D3Dev: SetClipStatus"), // 30
        .GetClipStatus = F2, // 31
        .DrawPrimitiveStrided = failing(6, 0x80004001), // 32
        .DrawIndexedPrimitiveStrided = failing(8, 0x80004001), // 33
        .DrawPrimitiveVB = method(vertex_buffer.DrawPrimitiveVB), // 34
        .DrawIndexedPrimitiveVB = method(vertex_buffer.Device3_DrawIndexedPrimitiveVB), // 35
        .ComputeSphereVisibility = failing(6, 0x80004001), // 36
        .GetTexture = method(device7_GetTexture), // 37
        .SetTexture = method(impl_SetTexture), // 38
        .GetTextureStageState = method(impl_GetTextureStageState), // 39
        .SetTextureStageState = method(impl_SetTextureStageState), // 40
        .ValidateDevice = method(com.validateDevice), // 41
    };

    // IDirect3DDevice7 vtable — 49 methods
    device7_vtbl = .{
        .QueryInterface = method(com.noInterface),
        .AddRef = N1,
        .Release = N1,
        .GetCaps = method(device7_GetCaps),
        .EnumTextureFormats = method(device7_EnumTextureFormats),
        .BeginScene = noop(1, "D3D7: BeginScene"),
        .EndScene = method(device_EndScene),
        .GetDirect3D = handingOut(&global_d3d7),
        .SetRenderTarget = method(device_SetRenderTarget),
        .GetRenderTarget = method(device_GetRenderTarget),
        .Clear = method(device7_Clear),
        .SetTransform = method(impl_SetTransform),
        .GetTransform = method(impl_GetTransform),
        .SetViewport = method(Viewport7.set),
        .MultiplyTransform = method(impl_MultiplyTransform),
        .GetViewport = method(Viewport7.get),
        .SetMaterial = N2,
        .GetMaterial = F2,
        .SetLight = N3,
        .GetLight = F3,
        .SetRenderState = method(impl_SetRenderState),
        .GetRenderState = method(impl_GetRenderState),
        .BeginStateBlock = failing(1, 0x80004001),
        .EndStateBlock = F2,
        .PreLoad = N2,
        .DrawPrimitive = method(rasterizer.impl_DrawPrimitive),
        .DrawIndexedPrimitive = method(rasterizer.impl_DrawIndexedPrimitive),
        .SetClipStatus = N2,
        .GetClipStatus = F2,
        .DrawPrimitiveStrided = failing(6, 0x80004001),
        .DrawIndexedPrimitiveStrided = failing(8, 0x80004001),
        .DrawPrimitiveVB = method(vertex_buffer.DrawPrimitiveVB),
        .DrawIndexedPrimitiveVB = method(vertex_buffer.Device7_DrawIndexedPrimitiveVB),
        .ComputeSphereVisibility = failing(6, 0x80004001),
        .GetTexture = method(device7_GetTexture),
        .SetTexture = method(impl_SetTexture),
        .GetTextureStageState = method(impl_GetTextureStageState),
        .SetTextureStageState = method(impl_SetTextureStageState),
        .ValidateDevice = method(com.validateDevice),
        .ApplyStateBlock = F2,
        .CaptureStateBlock = F2,
        .DeleteStateBlock = F2,
        .CreateStateBlock = F3,
        .Load = N6,
        .LightEnable = N3,
        .GetLightEnable = F3,
        .SetClipPlane = N3,
        .GetClipPlane = F3,
        .GetInfo = method(com.getInfo),
    };

    // IDirect3DViewport3 vtable — 21 methods
    viewport3_vtbl = .{
        .QueryInterface = method(com.noInterface), // 0
        .AddRef = N1, // 1
        .Release = N1, // 2
        .Initialize = N2, // 3
        .GetViewport = method(Viewport1.get), // 4
        .SetViewport = method(Viewport1.set), // 5
        .TransformVertices = failing(5, 0x80004001), // 6
        .LightElements = F3, // 7
        .SetBackground = method(vp_SetBackground), // 8
        .GetBackground = F3, // 9
        .SetBackgroundDepth = F2, // 10
        .GetBackgroundDepth = F3, // 11
        .Clear = method(vp_Clear), // 12: this, count, rects, flags
        .AddLight = N2, // 13
        .DeleteLight = N2, // 14
        .NextLight = failing(4, 0x80004001), // 15
        .GetViewport2 = method(Viewport2.get), // 16
        .SetViewport2 = method(Viewport2.set), // 17
        .SetBackgroundDepth2 = F2, // 18
        .GetBackgroundDepth2 = F3, // 19
        .Clear2 = method(vp_Clear2), // 20: this, count, rects, flags, color, z, stencil
    };

    // IDirect3DMaterial3 vtable — 6 methods
    material3_vtbl = .{
        .QueryInterface = method(com.noInterface),
        .AddRef = N1,
        .Release = N1,
        .SetMaterial = method(material3_SetMaterial),
        .GetMaterial = F2,
        .GetHandle = method(material3_GetHandle),
    };

    // IDirect3DLight vtable — 6 methods
    light_vtbl = .{
        .QueryInterface = method(com.noInterface),
        .AddRef = N1,
        .Release = N1,
        .Initialize = N2,
        .SetLight = N2,
        .GetLight = F2,
    };

    // IDirect3DTexture2 vtable — 6 methods
    texture2_vtbl = .{
        .QueryInterface = method(com.noInterface),
        .AddRef = N1,
        .Release = N1,
        .GetHandle = method(texture2_GetHandle),
        .PaletteChanged = N3,
        .Load = N2,
    };

    vertex_buffer.init();
    global_d3d7.lpVtbl = &d3d7_vtbl;
    global_d3d3.lpVtbl = @ptrCast(&d3d3_vtbl);
    global_d3d7_device.lpVtbl = &device7_vtbl;
    global_d3d3_device.lpVtbl = &device3_vtbl;
    global_viewport3.lpVtbl = &viewport3_vtbl;
    global_material3.lpVtbl = &material3_vtbl;
    global_light.lpVtbl = &light_vtbl;
}

test "device7_Clear: target clear fills BGRA bytes and forces alpha" {
    const saved_buf = display_surface.buffer;
    const saved_w = renderer.global_width.load(.acquire);
    const saved_h = renderer.global_height.load(.acquire);
    defer display_surface.buffer = saved_buf;
    defer renderer.setFrameWidth(saved_w);
    defer renderer.setFrameHeight(saved_h);
    var buf: [2 * 2 * 4]u8 align(4) = @splat(0xA5);
    display_surface.buffer = &buf;
    renderer.setFrameWidth(2);
    renderer.setFrameHeight(2);
    try std.testing.expectEqual(w32.D3D_OK, device7_Clear(undefined, 0, 0, 0x1, 0x00112233, 1.0, 0));
    try std.testing.expectEqualSlices(u8, &[16]u8{ 0x33, 0x22, 0x11, 0xFF, 0x33, 0x22, 0x11, 0xFF, 0x33, 0x22, 0x11, 0xFF, 0x33, 0x22, 0x11, 0xFF }, &buf);
    @memset(&buf, 0xA5);
    try std.testing.expectEqual(w32.D3D_OK, device7_Clear(undefined, 0, 0, 0x2, 0x00112233, 1.0, 0));
    for (buf) |v| try std.testing.expectEqual(@as(u8, 0xA5), v);
}

test "a viewport is read and written in the layout of its interface" {
    const testing = std.testing;
    const saved = .{ rasterizer.guest_viewport, Viewport7.stored, Viewport2.stored };
    defer rasterizer.guest_viewport, Viewport7.stored, Viewport2.stored = saved;
    // D3DVIEWPORT7: dwX, dwY, dwWidth, dwHeight, dvMinZ, dvMaxZ, 24 bytes.
    var out: [12]u32 = @splat(0xAA);
    Viewport7.stored = null;
    try testing.expectEqual(w32.D3D_OK, Viewport7.get(0, out[0..6]));
    try testing.expectEqual([5]u32{ display_surface.width, display_surface.height, 0, @bitCast(@as(f32, 1)), 0xAA }, out[2..7].*);
    try testing.expectEqual(w32.D3D_OK, Viewport7.set(0, &.{ 0, 16, 320, 200, 0, @bitCast(@as(f32, 0.5)) }));
    try testing.expectEqual(@TypeOf(rasterizer.guest_viewport){ .x = 0, .y = 16, .w = 320, .h = 200 }, rasterizer.guest_viewport);
    try testing.expectEqual(w32.D3D_OK, Viewport7.get(0, out[0..6]));
    try testing.expectEqual([4]u32{ 0, 16, 320, 200 }, out[0..4].*);
    // The others start with dwSize.
    var viewport2: [11]u32 = @splat(0);
    viewport2[0..5].* = .{ 44, 1, 2, 30, 40 };
    try testing.expectEqual(w32.D3D_OK, Viewport2.set(0, &viewport2));
    try testing.expectEqual(@TypeOf(rasterizer.guest_viewport){ .x = 1, .y = 2, .w = 30, .h = 40 }, rasterizer.guest_viewport);
    viewport2[0] = 0;
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, Viewport2.set(0, &viewport2));
}

test "Viewport3 clears to the color of the background's material" {
    const testing = std.testing;
    const saved = .{ display_surface.buffer, renderer.frameWidth(), renderer.frameHeight(), viewport_bg_color, material_color };
    defer {
        display_surface.buffer = saved[0];
        renderer.setFrameWidth(saved[1]);
        renderer.setFrameHeight(saved[2]);
        viewport_bg_color = saved[3];
        material_color = saved[4];
    }
    var pixels: [2]u32 = .{ 0xA5A5A5A5, 0xA5A5A5A5 };
    display_surface.buffer = std.mem.sliceAsBytes(&pixels);
    renderer.setFrameWidth(2);
    renderer.setFrameHeight(1);
    // D3DMATERIAL starts with dwSize and the diffuse r, g, b, a. The handle that
    // SetBackground takes is no address.
    try testing.expectEqual(w32.D3D_OK, material3_SetMaterial(0, &.{ .size = 80, .diffuse = .{ 1, 0.5, 0, 1 } }));
    var handle: u32 = 0;
    try testing.expectEqual(w32.D3D_OK, material3_GetHandle(0, 0, @intFromPtr(&handle)));
    try testing.expectEqual(w32.D3D_OK, vp_SetBackground(0, handle));
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, vp_SetBackground(0, handle + 1));
    const rect = [4]i32{ 1, -5, 90, 1 };
    try testing.expectEqual(w32.D3D_OK, vp_Clear(0, 1, @intFromPtr(&rect), 1));
    try testing.expectEqual([2]u32{ 0xA5A5A5A5, 0xFFFF8000 }, pixels);
}

test "EndScene without a framebuffer presents nothing" {
    const saved_buf = display_surface.buffer;
    const saved_fb = renderer.global_framebuf;
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    defer {
        display_surface.buffer = saved_buf;
        renderer.global_framebuf = saved_fb;
        renderer.setFrameWidth(saved_w);
        renderer.setFrameHeight(saved_h);
    }
    var px: [2 * 2 * 4]u8 = @splat(7);
    display_surface.buffer = &px;
    renderer.global_framebuf = &.{};
    renderer.setFrameWidth(2);
    renderer.setFrameHeight(2);
    try std.testing.expectEqual(w32.D3D_OK, device_EndScene(0));
}

test "D3D7 vtables match the SDK's slot count and argument counts" {
    init();
    const expectArity = com.expectArity;
    try expectArity("31134441", &d3d7_vtbl);
    try expectArity("311333335541", &d3d3_vtbl);
    try expectArity("311322243112223246222333333368226866633442", &device3_vtbl);
    try expectArity("3112311232733232223333122682268686334422223633334", &device7_vtbl);
    try expectArity("311222532323422422237", &viewport3_vtbl);
    try expectArity("311223", &material3_vtbl);
    try expectArity("311222", &light_vtbl);
    try expectArity("311332", &texture2_vtbl);
    try expectArity("311418238", &vertex_buffer.vtbl);
    // Neither keeps what it is given, so neither succeeds.
    try std.testing.expectEqual(failing(3, 0x80004001), device7_vtbl.CreateStateBlock);
    try std.testing.expectEqual(failing(4, 0x80004001), device3_vtbl.Begin);
}

test "a vertex buffer keeps its vertices, draws them and transforms them" {
    const testing = std.testing;
    init();
    const saved_buf = display_surface.buffer;
    const saved_w = renderer.frameWidth();
    const saved_h = renderer.frameHeight();
    const saved_states = state.render_states;
    const saved_viewport = rasterizer.guest_viewport;
    defer {
        display_surface.buffer = saved_buf;
        renderer.setFrameWidth(saved_w);
        renderer.setFrameHeight(saved_h);
        state.render_states = saved_states;
        rasterizer.guest_viewport = saved_viewport;
    }
    var pixels: [8 * 8 * 4]u8 align(4) = @splat(0);
    display_surface.buffer = &pixels;
    renderer.setFrameWidth(8);
    renderer.setFrameHeight(8);
    rasterizer.guest_viewport = .{};
    state.render_states[7] = 0; // ZENABLE
    state.render_states[22] = 1; // D3DCULL_NONE

    // dwSize, dwCaps, dwFVF, dwNumVertices.
    var desc = [4]u32{ 16, 0, 0x1C4, 0 };
    var object: ?*anyopaque = &desc;
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, d3d7_CreateVertexBuffer(&global_d3d7, @intFromPtr(&desc), &object, 0));
    try testing.expectEqual(@as(?*anyopaque, null), object);

    desc[3] = 4;
    try testing.expectEqual(w32.D3D_OK, d3d7_CreateVertexBuffer(&global_d3d7, @intFromPtr(&desc), &object, 0));
    const buffer: *vertex_buffer.VertexBuffer = @ptrCast(@alignCast(object.?));
    var size: u32 = 0;
    var data: u32 = 0;
    try testing.expectEqual(w32.D3D_OK, vertex_buffer.Lock(buffer, 0, @intFromPtr(&data), @intFromPtr(&size)));
    try testing.expectEqual(@as(u32, 4 * 32), size);
    const vertices: *align(1) [4][8]f32 = @ptrFromInt(@as(usize, data));
    // Vertex 0 is skipped below; 1 to 3 cover the upper left half.
    for (vertices[1..], [_][2]f32{ .{ 0, 0 }, .{ 8, 0 }, .{ 0, 8 } }) |*vertex, at| {
        vertex.* = .{ at[0], at[1], 0.5, 1, @bitCast(@as(u32, 0xFF0000FF)), 0, 0, 0 };
    }
    var desc_out: [4]u32 = undefined;
    _ = vertex_buffer.GetVertexBufferDesc(buffer, @intFromPtr(&desc_out));
    try testing.expectEqual(desc, desc_out);
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, vertex_buffer.DrawPrimitiveVB(0, 4, buffer, 2, 3, 0));
    try testing.expectEqual(w32.D3D_OK, vertex_buffer.DrawPrimitiveVB(0, 4, buffer, 1, 3, 0));
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0, 0, 0xFF }, pixels[4 * 9 ..][0..4]);
    @memset(&pixels, 0);
    const indices = [3]u16{ 0, 2, 1 };
    try testing.expectEqual(w32.D3D_OK, vertex_buffer.Device7_DrawIndexedPrimitiveVB(0, 4, buffer, 1, 3, &indices, 3, 0));
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0, 0, 0xFF }, pixels[4 * 9 ..][0..4]);

    // XYZ and diffuse, 16 bytes, transformed into the screen space buffer.
    desc = .{ 16, 0, 0x042, 1 };
    try testing.expectEqual(w32.D3D_OK, d3d7_CreateVertexBuffer(&global_d3d7, @intFromPtr(&desc), &object, 0));
    const source: *vertex_buffer.VertexBuffer = @ptrCast(@alignCast(object.?));
    _ = vertex_buffer.Lock(source, 0, @intFromPtr(&data), 0);
    @as(*align(1) [4]f32, @ptrFromInt(@as(usize, data))).* = .{ 0.5, -0.5, 0.25, @bitCast(@as(u32, 0x80102030)) };
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, vertex_buffer.ProcessVertices(source, 1, 0, 1, buffer, 0, 0, 0));
    try testing.expectEqual(w32.D3D_OK, vertex_buffer.ProcessVertices(buffer, 1, 3, 1, source, 0, 0, 0));
    try testing.expectEqual([5]f32{ 6, 6, 0.25, 1, @bitCast(@as(u32, 0x80102030)) }, vertices[3][0..5].*);

    try testing.expectEqual(@as(u32, 2), vertex_buffer.AddRef(buffer));
    try testing.expectEqual(@as(u32, 1), vertex_buffer.Release(buffer));
    try testing.expectEqual(@as(u32, 0), vertex_buffer.Release(buffer));
    try testing.expectEqual(@as(u32, 0), vertex_buffer.Release(source));
}

test "device queries write the structure the SDK declares, and nothing after it" {
    const testing = std.testing;
    init();
    // D3DDEVICEDESC7 is 236 bytes.
    var caps: [60]u32 = @splat(7);
    try testing.expectEqual(w32.D3D_OK, device7_GetCaps(&global_d3d7_device, @intFromPtr(&caps)));
    try testing.expectEqual([2]u32{ 2048, 2048 }, caps[33..35].*);
    try testing.expectEqualSlices(u8, &hal_guid, std.mem.sliceAsBytes(caps[49..53]));
    try testing.expectEqual(@as(u32, 7), caps[59]);
    // A D3DDEVICEDESC has the size that its guest says.
    var desc: [63]u32 = @splat(7);
    desc[0] = 204;
    try testing.expectEqual(w32.D3D_OK, device3_GetCaps(0, @intFromPtr(&desc), 0));
    try testing.expectEqual([3]u32{ 2, 2048, 7 }, .{ desc[2], desc[0xB4 / 4], desc[51] });

    const saved = texture_handles;
    defer texture_handles = saved;
    var texture: ?*anyopaque = null;
    _ = impl_SetTexture(0, 1, 0x1230);
    try testing.expectEqual(w32.D3D_OK, device7_GetTexture(0, 1, &texture));
    try testing.expectEqual(@as(usize, 0x1230), @intFromPtr(texture));
    try testing.expectEqual(w32.DDERR_INVALIDPARAMS, device7_GetTexture(0, 99, &texture));
    try testing.expectEqual(@as(?*anyopaque, null), texture);
}
