//! DirectInput implementation for keyboard and mouse.
const std = @import("std");
const env = @import("../loader/env.zig");
const runtime = @import("../runtime.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const noop = @import("com.zig").noop;
const failing = @import("com.zig").failing;
const method = @import("com.zig").method;
const callGuest = @import("com.zig").callGuest;

const DIERR_DEVICENOTREG: u32 = 0x80040154;
const DIERR_INVALIDPARAM: u32 = 0x80070057;
const DIERR_OBJECTNOTFOUND: u32 = 0x80070002;
const E_NOTIMPL: u32 = 0x80004001;

/// GUID_SysMouse; that of GUID_SysKeyboard starts with 0x61.
const GUID_SysMouse = [4]u32{ 0x6F1D2B60, 0x11CFD5A0, 0x4544C7BF, 0x00005453 };

// --- COM VTables ---

/// IDirectInput interface.
pub const IDirectInput = extern struct {
    lpVtbl: *const IDirectInputVtbl,
};

/// Vtable of IDirectInput to IDirectInput7, and of IDirectInput8.
pub const IDirectInputVtbl = extern struct {
    QueryInterface: u32,
    AddRef: u32,
    Release: u32,
    CreateDevice: u32,
    EnumDevices: u32,
    GetDeviceStatus: u32,
    RunControlPanel: u32,
    Initialize: u32,
    // IDirectInput2
    FindDevice: u32,
    /// CreateDeviceEx of IDirectInput7, EnumDevicesBySemantics of IDirectInput8.
    CreateDeviceEx: u32,
    // IDirectInput8
    ConfigureDevices: u32,
};

/// IDirectInputDevice interface.
pub const IDirectInputDevice = extern struct {
    lpVtbl: *const IDirectInputDeviceVtbl,
};

/// IDirectInputDevice vtable — matches real DirectX SDK layout exactly.
pub const IDirectInputDeviceVtbl = extern struct {
    // IUnknown
    QueryInterface: u32,
    AddRef: u32,
    Release: u32,
    // IDirectInputDevice
    GetCapabilities: u32,
    EnumObjects: u32,
    GetProperty: u32,
    SetProperty: u32,
    Acquire: u32,
    Unacquire: u32,
    GetDeviceState: u32,
    GetDeviceData: u32,
    SetDataFormat: u32,
    SetEventNotification: u32,
    SetCooperativeLevel: u32,
    GetObjectInfo: u32,
    GetDeviceInfo: u32,
    RunControlPanel: u32,
    Initialize: u32,
    // IDirectInputDevice2
    CreateEffect: u32,
    EnumEffects: u32,
    GetEffectInfo: u32,
    GetForceFeedbackState: u32,
    SendForceFeedbackCommand: u32,
    EnumCreatedEffectObjects: u32,
    Escape: u32,
    Poll: u32,
    SendDeviceData: u32,
    // IDirectInputDevice7
    EnumEffectsInFile: u32,
    WriteEffectToFile: u32,
    // IDirectInputDevice8
    BuildActionMap: u32,
    SetActionMap: u32,
    GetImageInfo: u32,
};

/// DirectInput device object data.
pub const DIDEVICEOBJECTDATA = extern struct {
    /// Scancode offset or axis offset.
    dwOfs: u32,
    /// Key state (0x80=down, 0x00=up) or axis delta.
    dwData: u32,
    /// Timestamp in ms.
    dwTimeStamp: u32,
    /// Global sequence number.
    dwSequence: u32,
};

const EVENT_BUFFER_SIZE = 128;

/// Ring buffer for input events.
pub const EventRingBuffer = struct {
    events: [EVENT_BUFFER_SIZE]DIDEVICEOBJECTDATA = undefined,
    head: u32 = 0,
    tail: u32 = 0, // head == tail means empty
    /// Producers run on FLTK/web backend threads; the guest consumes via
    /// GetDeviceData. Producers even advance `tail` when dropping on full, so
    /// every operation must hold this lock.
    lock: runtime.Mutex = .{},

    /// Push an event onto the buffer.
    /// Implementation status: Partially implemented
    pub fn push(self: *EventRingBuffer, evt: DIDEVICEOBJECTDATA) void {
        self.lock.lock();
        defer self.lock.unlock();
        const next_head = (self.head + 1) % EVENT_BUFFER_SIZE;
        if (next_head == self.tail) {
            // Buffer full — drop oldest event
            self.tail = (self.tail + 1) % EVENT_BUFFER_SIZE;
        }
        self.events[self.head] = evt;
        self.head = next_head;
    }

    /// Return the number of events in the buffer.
    /// Implementation status: Partially implemented
    pub fn count(self: *EventRingBuffer) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.head >= self.tail) {
            return self.head - self.tail;
        } else {
            return EVENT_BUFFER_SIZE - self.tail + self.head;
        }
    }

    /// Drain events from the buffer.
    /// Implementation status: Partially implemented
    pub fn drain(self: *EventRingBuffer, out: [*]u8, item_size: usize, max_items: u32, peek: bool) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        var n: u32 = 0;
        var pos = self.tail;
        while (pos != self.head and n < max_items) {
            copyState(out[n * item_size ..][0..item_size], std.mem.asBytes(&self.events[pos]));
            pos = (pos + 1) % EVENT_BUFFER_SIZE;
            n += 1;
        }
        if (!peek) {
            self.tail = pos;
        }
        return n;
    }

    /// Flush the buffer.
    /// Implementation status: Partially implemented
    pub fn flush(self: *EventRingBuffer) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.tail = self.head;
    }
};

// Global sequence counter for event ordering
/// Monotonic event sequence shared by all producers (UI threads), so it must
/// be atomic.
var global_sequence: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Global keyboard event buffer.
pub var keyboard_events: EventRingBuffer = .{};
/// Global mouse event buffer.
pub var mouse_events: EventRingBuffer = .{};

/// Push a keyboard event into the DirectInput buffer.
/// scancode: DirectInput scancode (DIK_xxx), e.g. DIK_ESCAPE=0x01
/// pressed: true for key down, false for key up
/// Implementation status: Partially implemented
pub fn pushKeyEvent(scancode: u8, pressed: bool) void {
    const seq = global_sequence.fetchAdd(1, .monotonic) + 1;
    keyboard_events.push(.{
        .dwOfs = scancode,
        .dwData = if (pressed) 0x80 else 0x00,
        .dwTimeStamp = getTickCount(),
        .dwSequence = seq,
    });
    if (trace.enable_tracing) trace.print("DINPUT: pushKeyEvent(scancode=0x{x}, pressed={})  buf_count={d}\n", .{ scancode, pressed, keyboard_events.count() });
}

/// Push a mouse event into the DirectInput buffer.
/// dwOfs: DIMOFS_X(0), DIMOFS_Y(4), DIMOFS_Z(8), DIMOFS_BUTTON0(12), etc.
/// dwData: axis delta or button state (0x80=down, 0x00=up)
/// Implementation status: Partially implemented
pub fn pushMouseEvent(dwOfs: u32, dwData: u32) void {
    const seq = global_sequence.fetchAdd(1, .monotonic) + 1;
    mouse_events.push(.{
        .dwOfs = dwOfs,
        .dwData = dwData,
        .dwTimeStamp = getTickCount(),
        .dwSequence = seq,
    });
}

fn getTickCount() u32 {
    // DirectInput timestamps use milliseconds (like GetTickCount): monotonic,
    // since consumers diff consecutive dwTimeStamp values.
    return @truncate(@as(u64, @bitCast(runtime.monoMilliTimestamp())));
}

/// What DirectInputCreate returns.
var global_dinput: IDirectInput = undefined;
/// What DirectInput8Create returns.
var global_dinput8: IDirectInput = undefined;
/// Whether the guest created its devices with DirectInput 8, which renumbered
/// the device types.
var is_dinput8: bool = false;

var keyboard_device: IDirectInputDevice = undefined;
var mouse_device: IDirectInputDevice = undefined;

fn nameOf(this: *const IDirectInputDevice) []const u8 {
    return if (this == &mouse_device) "mouse" else "keyboard";
}

/// The DIDEVTYPE or DI8DEVTYPE of a device, with the subtype in bits 8-15:
/// unknown mouse or enhanced keyboard.
fn typeOf(this: *const IDirectInputDevice) u32 {
    return @as(u32, if (this == &mouse_device) 0x102 else 0x403) + @as(u32, if (is_dinput8) 0x10 else 0);
}

/// Size of a DIDEVICEINSTANCEA, and of the W one.
const instance_size = 580;
const wide_instance_size = 1100;

/// The DIDEVICEINSTANCE of a device, without names, so that it reads the same in
/// both widths.
fn instanceOf(this: *const IDirectInputDevice) [wide_instance_size / 4]u32 {
    var guid = GUID_SysMouse;
    guid[0] += @intFromBool(this == &keyboard_device);
    // dwSize, guidInstance, guidProduct, dwDevType.
    return [_]u32{instance_size} ++ guid ++ guid ++ [_]u32{typeOf(this)} ++ @as([wide_instance_size / 4 - 10]u32, @splat(0));
}

// IDirectInput Implementation

fn dinput_QueryInterface(this: *anyopaque, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = riid;
    if (trace.enable_tracing) trace.print("DINPUT: QueryInterface\n", .{});
    ppvObj.* = this;
    return 0; // S_OK
}

fn dinput_AddRef(_: *IDirectInput) callconv(w32cc.WINAPI) u32 {
    return 1;
}

fn dinput_CreateDevice(this: *IDirectInput, rguid: ?*align(1) const [4]u32, out: *?*IDirectInputDevice, _: usize) callconv(w32cc.WINAPI) i32 {
    out.* = null;
    var guid = (rguid orelse return @bitCast(DIERR_INVALIDPARAM)).*;
    const is_keyboard = guid[0] == GUID_SysMouse[0] + 1;
    guid[0] -%= @intFromBool(is_keyboard);
    if (!std.meta.eql(guid, GUID_SysMouse)) return @bitCast(DIERR_DEVICENOTREG);
    const device = if (is_keyboard) &keyboard_device else &mouse_device;
    if (trace.enable_tracing) trace.print("DINPUT: IDirectInput::CreateDevice -> {s}\n", .{nameOf(device)});
    is_dinput8 = this == &global_dinput8;
    out.* = device;
    return 0; // DI_OK
}

fn dinput7_CreateDeviceEx(this: *IDirectInput, rguid: ?*align(1) const [4]u32, _: usize, out: *?*IDirectInputDevice, outer: usize) callconv(w32cc.WINAPI) i32 {
    return dinput_CreateDevice(this, rguid, out, outer);
}

/// Lists the mouse and the keyboard, unless the guest asks for another class
/// of device or for force feedback.
fn dinput_EnumDevices(this: *IDirectInput, class: u32, lpCallback: usize, pvRef: usize, flags: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DINPUT: IDirectInput::EnumDevices\n", .{});
    const DIEDFL_FORCEFEEDBACK = 0x100;
    if (lpCallback == 0) return @bitCast(DIERR_INVALIDPARAM);
    if (flags & DIEDFL_FORCEFEEDBACK != 0) return 0;
    is_dinput8 = this == &global_dinput8;
    for ([_]*IDirectInputDevice{ &mouse_device, &keyboard_device }) |device| {
        // The classes and the types agree in the low digit.
        if (class != 0 and (class ^ typeOf(device)) & 0xF != 0) continue;
        if (callGuest(lpCallback, .{ &instanceOf(device), pvRef }) == 0) break; // DIENUM_STOP
    }
    return 0; // DI_OK
}

// IDirectInputDevice Implementation

fn device_QueryInterface(this: *anyopaque, _: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    ppvObj.* = this;
    return 0; // S_OK
}

fn device_AddRef(_: *IDirectInputDevice) callconv(w32cc.WINAPI) u32 {
    return 1;
}

/// Fills a DIDEVCAPS of the size the guest names: that of DirectX 3 or 5.
fn device_GetCapabilities(this: *IDirectInputDevice, caps: ?[*]align(1) u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DINPUT: IDirectInputDevice::GetCapabilities ({s})\n", .{nameOf(this)});
    const out = caps orelse return @bitCast(DIERR_INVALIDPARAM);
    const size = out[0];
    if (size != 24 and size != 44) return @bitCast(DIERR_INVALIDPARAM);
    const DIDC_ATTACHED = 1;
    const axes: u32, const buttons: u32 = if (this == &mouse_device) .{ 3, 4 } else .{ 0, 256 };
    // The force feedback fields of DirectX 5 are 0.
    const all = [_]u32{ size, DIDC_ATTACHED, typeOf(this), axes, buttons } ++ @as([6]u32, @splat(0));
    @memcpy(out[0 .. size / 4], all[0 .. size / 4]);
    return 0; // DI_OK
}

/// Fills a DIDEVICEINSTANCE of the size the guest names, that of DirectX 3 or
/// later, in either width.
fn device_GetDeviceInfo(this: *IDirectInputDevice, out: ?[*]align(1) u32) callconv(w32cc.WINAPI) i32 {
    const info = out orelse return @bitCast(DIERR_INVALIDPARAM);
    const size = info[0];
    if (size < 40 or size > wide_instance_size or size % 4 != 0) return @bitCast(DIERR_INVALIDPARAM);
    var instance = instanceOf(this);
    instance[0] = size;
    @memcpy(info[0 .. size / 4], instance[0 .. size / 4]);
    return 0; // DI_OK
}

fn device_Acquire(this: *IDirectInputDevice) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DINPUT: IDirectInputDevice::Acquire ({s})\n", .{nameOf(this)});
    return 0; // DI_OK
}

fn device_Unacquire(this: *IDirectInputDevice) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DINPUT: IDirectInputDevice::Unacquire ({s})\n", .{nameOf(this)});
    return 0; // DI_OK
}

/// DIMOUSESTATE, which starts the DIMOUSESTATE2 of 8 buttons.
const DIMOUSESTATE = extern struct {
    lX: i32,
    lY: i32,
    lZ: i32,
    rgbButtons: [4]u8,
};

fn device_GetDeviceState(this: *IDirectInputDevice, cbData: u32, lpvData: usize) callconv(w32cc.WINAPI) i32 {
    if (cbData == 0 or lpvData == 0) return 0;
    const renderer = @import("../gui/renderer.zig");
    const out = @as([*]u8, @ptrFromInt(lpvData))[0..cbData];
    // Read and clear as one step: a GUI thread accumulating a delta between the
    // two would have it overwritten by the reset.
    renderer.input_mutex.lock();
    defer renderer.input_mutex.unlock();
    if (this == &mouse_device) {
        const mouse: DIMOUSESTATE = .{ .lX = renderer.mouse_dx, .lY = renderer.mouse_dy, .lZ = renderer.mouse_dz, .rgbButtons = renderer.mouse_buttons };
        renderer.mouse_dx = 0;
        renderer.mouse_dy = 0;
        renderer.mouse_dz = 0;
        copyState(out, std.mem.asBytes(&mouse));
    } else copyState(out, renderer.keyboard_state[0..256]);
    return 0;
}

/// Copies as much of a device's state as the guest has room for, and clears the
/// rest.
fn copyState(out: []u8, held: []const u8) void {
    const len = @min(out.len, held.len);
    @memcpy(out[0..len], held[0..len]);
    @memset(out[len..], 0);
}

/// IDirectInputDevice::GetDeviceData — returns buffered input events.
/// cbObjectData: size of each DIDEVICEOBJECTDATA struct (16 or 20 bytes)
/// rgdod: output buffer for events (may be null to just query count)
/// pdwInOut: IN = max items to read, OUT = items actually read
/// dwFlags: 0 = consume events, 1 = DIGDD_PEEK (don't consume)
fn device_GetDeviceData(this: *IDirectInputDevice, cbObjectData: u32, rgdod: usize, pdwInOut: *u32, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    const buffer = if (this == &mouse_device) &mouse_events else &keyboard_events;
    const peek = (dwFlags & 1) != 0; // DIGDD_PEEK = 1

    if (rgdod == 0) {
        // Null buffer: return count of available events.
        const avail = buffer.count();
        pdwInOut.* = avail;
        if (!peek) buffer.flush();
        return 0; // DI_OK
    }

    // DirectX 8 added uAppData, which is 0 without an action map.
    if (cbObjectData != 16 and cbObjectData != 20) return @bitCast(DIERR_INVALIDPARAM);
    const items_read = buffer.drain(@ptrFromInt(rgdod), cbObjectData, pdwInOut.*, peek);
    pdwInOut.* = items_read;

    if (trace.enable_tracing and items_read > 0) {
        trace.print("DINPUT: GetDeviceData({s}) -> {d} events\n", .{ nameOf(this), items_read });
    }

    return 0; // DI_OK
}

fn device_CreateEffect(_: *IDirectInputDevice, _: usize, _: usize, ppEffect: *?*anyopaque, _: usize) callconv(w32cc.WINAPI) i32 {
    ppEffect.* = null;
    return @bitCast(E_NOTIMPL);
}

fn device_GetForceFeedbackState(_: *IDirectInputDevice, pdwOut: *u32) callconv(w32cc.WINAPI) i32 {
    pdwOut.* = 0;
    return 0; // DI_OK
}

fn device_SendDeviceData(_: *IDirectInputDevice, _: u32, _: usize, pdwInOut: *u32, _: u32) callconv(w32cc.WINAPI) i32 {
    pdwInOut.* = 0;
    return 0; // DI_OK
}

// VTable Initialization

var device_vtbl: IDirectInputDeviceVtbl = undefined;
var dinput_vtbl: IDirectInputVtbl = undefined;
var dinput8_vtbl: IDirectInputVtbl = undefined;

/// Initialize DirectInput vtables.
/// Implementation status: Partially implemented
pub fn initVtables() void {
    device_vtbl = .{
        .QueryInterface = method(device_QueryInterface),
        .AddRef = method(device_AddRef),
        .Release = noop(1, "DINPUT: IDirectInputDevice::Release"),
        .GetCapabilities = method(device_GetCapabilities),
        .EnumObjects = noop(4, "DINPUT: IDirectInputDevice::EnumObjects"),
        .GetProperty = failing(3, E_NOTIMPL),
        .SetProperty = noop(3, "DINPUT: IDirectInputDevice::SetProperty"),
        .Acquire = method(device_Acquire),
        .Unacquire = method(device_Unacquire),
        .GetDeviceState = method(device_GetDeviceState),
        .GetDeviceData = method(device_GetDeviceData),
        .SetDataFormat = noop(2, "DINPUT: IDirectInputDevice::SetDataFormat"),
        .SetEventNotification = noop(2, "DINPUT: IDirectInputDevice::SetEventNotification"),
        .SetCooperativeLevel = noop(3, "DINPUT: IDirectInputDevice::SetCooperativeLevel"),
        .GetObjectInfo = failing(4, DIERR_OBJECTNOTFOUND),
        .GetDeviceInfo = method(device_GetDeviceInfo),
        .RunControlPanel = noop(3, null),
        .Initialize = noop(4, null),
        .CreateEffect = method(device_CreateEffect),
        .EnumEffects = noop(4, null),
        .GetEffectInfo = failing(3, E_NOTIMPL),
        .GetForceFeedbackState = method(device_GetForceFeedbackState),
        .SendForceFeedbackCommand = noop(2, null),
        .EnumCreatedEffectObjects = noop(4, null),
        .Escape = noop(2, null),
        .Poll = noop(1, null),
        .SendDeviceData = method(device_SendDeviceData),
        .EnumEffectsInFile = noop(5, null),
        .WriteEffectToFile = noop(5, null),
        .BuildActionMap = noop(4, null),
        .SetActionMap = noop(4, null),
        .GetImageInfo = failing(2, E_NOTIMPL),
    };

    dinput_vtbl = .{
        .QueryInterface = method(dinput_QueryInterface),
        .AddRef = method(dinput_AddRef),
        .Release = noop(1, "DINPUT: IDirectInput::Release"),
        .CreateDevice = method(dinput_CreateDevice),
        .EnumDevices = method(dinput_EnumDevices),
        .GetDeviceStatus = noop(2, null),
        .RunControlPanel = noop(3, null),
        .Initialize = noop(3, null),
        .FindDevice = failing(4, DIERR_DEVICENOTREG),
        .CreateDeviceEx = method(dinput7_CreateDeviceEx),
        .ConfigureDevices = failing(5, E_NOTIMPL),
    };
    dinput8_vtbl = dinput_vtbl;
    dinput8_vtbl.CreateDeviceEx = failing(6, E_NOTIMPL); // EnumDevicesBySemantics

    global_dinput.lpVtbl = &dinput_vtbl;
    global_dinput8.lpVtbl = &dinput8_vtbl;
    keyboard_device.lpVtbl = &device_vtbl;
    mouse_device.lpVtbl = &device_vtbl;
}

/// DirectInputCreateA exported entry point.
/// Implementation status: Stub
pub fn stub_DirectInputCreateA(_: usize, _: u32, ppDI: *?*IDirectInput, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DINPUT: DirectInputCreateA\n", .{});
    ppDI.* = &global_dinput;
    return 0; // DI_OK
}

/// DirectInput8Create exported entry point.
/// Implementation status: Stub
pub fn stub_DirectInput8Create(_: usize, _: u32, _: usize, ppvOut: *?*IDirectInput, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DINPUT8: DirectInput8Create\n", .{});
    ppvOut.* = &global_dinput8;
    return 0; // DI_OK
}

/// Map a Windows Virtual Key code to a DirectInput keyboard scancode (DIK_xxx).
/// Returns 0 if no mapping exists.
/// Implementation status: Partially implemented
pub fn vkToDIK(vk: usize) u8 {
    return switch (vk) {
        0x1B => 0x01, // VK_ESCAPE -> DIK_ESCAPE
        0x31 => 0x02, // VK_1 -> DIK_1
        0x32 => 0x03, // VK_2 -> DIK_2
        0x33 => 0x04, // VK_3 -> DIK_3
        0x34 => 0x05, // VK_4 -> DIK_4
        0x35 => 0x06, // VK_5 -> DIK_5
        0x36 => 0x07, // VK_6 -> DIK_6
        0x37 => 0x08, // VK_7 -> DIK_7
        0x38 => 0x09, // VK_8 -> DIK_8
        0x39 => 0x0A, // VK_9 -> DIK_9
        0x30 => 0x0B, // VK_0 -> DIK_0
        0x08 => 0x0E, // VK_BACK -> DIK_BACK
        0x09 => 0x0F, // VK_TAB -> DIK_TAB
        0x51 => 0x10, // Q -> DIK_Q
        0x57 => 0x11, // W -> DIK_W
        0x45 => 0x12, // E -> DIK_E
        0x52 => 0x13, // R -> DIK_R
        0x54 => 0x14, // T -> DIK_T
        0x59 => 0x15, // Y -> DIK_Y
        0x55 => 0x16, // U -> DIK_U
        0x49 => 0x17, // I -> DIK_I
        0x4F => 0x18, // O -> DIK_O
        0x50 => 0x19, // P -> DIK_P
        0x0D => 0x1C, // VK_RETURN -> DIK_RETURN
        0x11 => 0x1D, // VK_CONTROL -> DIK_LCONTROL
        0x41 => 0x1E, // A -> DIK_A
        0x53 => 0x1F, // S -> DIK_S
        0x44 => 0x20, // D -> DIK_D
        0x46 => 0x21, // F -> DIK_F
        0x47 => 0x22, // G -> DIK_G
        0x48 => 0x23, // H -> DIK_H
        0x4A => 0x24, // J -> DIK_J
        0x4B => 0x25, // K -> DIK_K
        0x4C => 0x26, // L -> DIK_L
        0x10 => 0x2A, // VK_SHIFT -> DIK_LSHIFT
        0x5A => 0x2C, // Z -> DIK_Z
        0x58 => 0x2D, // X -> DIK_X
        0x43 => 0x2E, // C -> DIK_C
        0x56 => 0x2F, // V -> DIK_V
        0x42 => 0x30, // B -> DIK_B
        0x4E => 0x31, // N -> DIK_N
        0x4D => 0x32, // M -> DIK_M
        0x12 => 0x38, // VK_MENU -> DIK_LALT
        0x20 => 0x39, // VK_SPACE -> DIK_SPACE
        0x70 => 0x3B, // VK_F1 -> DIK_F1
        0x71 => 0x3C, // VK_F2 -> DIK_F2
        0x72 => 0x3D, // VK_F3 -> DIK_F3
        0x73 => 0x3E, // VK_F4 -> DIK_F4
        0x74 => 0x3F, // VK_F5 -> DIK_F5
        0x75 => 0x40, // VK_F6 -> DIK_F6
        0x76 => 0x41, // VK_F7 -> DIK_F7
        0x77 => 0x42, // VK_F8 -> DIK_F8
        0x78 => 0x43, // VK_F9 -> DIK_F9
        0x79 => 0x44, // VK_F10 -> DIK_F10
        0x7A => 0x57, // VK_F11 -> DIK_F11
        0x7B => 0x58, // VK_F12 -> DIK_F12
        0x26 => 0xC8, // VK_UP -> DIK_UP
        0x28 => 0xD0, // VK_DOWN -> DIK_DOWN
        0x25 => 0xCB, // VK_LEFT -> DIK_LEFT
        0x27 => 0xCD, // VK_RIGHT -> DIK_RIGHT
        0x2E => 0xD3, // VK_DELETE -> DIK_DELETE
        0x24 => 0xC7, // VK_HOME -> DIK_HOME
        0x23 => 0xCF, // VK_END -> DIK_END
        0x21 => 0xC9, // VK_PRIOR (PageUp) -> DIK_PGUP
        0x22 => 0xD1, // VK_NEXT (PageDown) -> DIK_PGDN
        0x2D => 0xD2, // VK_INSERT -> DIK_INSERT
        else => 0,
    };
}

/// Registers DINPUT.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    initVtables();

    const builtin_module = "DINPUT.dll";
    try environment.addBuiltinExportComptime(builtin_module, "DirectInputCreateA", stub_DirectInputCreateA);
}

test "DirectInput vtables match the SDK's slot count and argument counts" {
    initVtables();
    const expectArity = @import("com.zig").expectArity;
    try expectArity("31124331135223423454322421555442", &device_vtbl);
    try expectArity("31145233455", &dinput_vtbl);
    try expectArity("31145233465", &dinput8_vtbl);
}

test "DirectInput creates the two devices it lists, and no other" {
    initVtables();
    var device: ?*IDirectInputDevice = null;
    for ([_]*IDirectInputDevice{ &mouse_device, &keyboard_device }) |want| {
        const guid: *align(1) const [4]u32 = instanceOf(want)[1..5];
        try std.testing.expectEqual(@as(i32, 0), dinput_CreateDevice(&global_dinput, guid, &device, 0));
        try std.testing.expectEqual(want, device.?);
    }
    // GUID_Joystick.
    try std.testing.expectEqual(DIERR_DEVICENOTREG, @as(u32, @bitCast(dinput_CreateDevice(&global_dinput, &.{ 0x6F1D2B70, 0x11CFD5A0, 0x4544C7BF, 0x00005453 }, &device, 0))));
    try std.testing.expect(device == null);

    var caps = [_]u32{24} ++ @as([6]u32, @splat(0xAA));
    try std.testing.expectEqual(@as(i32, 0), device_GetCapabilities(&mouse_device, &caps));
    try std.testing.expectEqual([7]u32{ 24, 1, 0x102, 3, 4, 0, 0xAA }, caps);
    var short = [1]u32{20};
    try std.testing.expectEqual(DIERR_INVALIDPARAM, @as(u32, @bitCast(device_GetCapabilities(&mouse_device, &short))));
    // DirectInput 8 has its own type numbers.
    try std.testing.expectEqual(@as(i32, 0), dinput_CreateDevice(&global_dinput8, instanceOf(&keyboard_device)[1..5], &device, 0));
    var info = [_]u32{instance_size} ++ @as([145]u32, @splat(0xAA));
    try std.testing.expectEqual(@as(i32, 0), device_GetDeviceInfo(device.?, &info));
    try std.testing.expectEqual([2]u32{ 0x413, 0 }, info[9..11].*);
    try std.testing.expectEqual(@as(u32, 0xAA), info[145]);
    is_dinput8 = false;
}

test "GetDeviceData and GetDeviceState fill what the guest's structures have more" {
    const renderer = @import("../gui/renderer.zig");
    mouse_events.flush();
    pushMouseEvent(0, 5);
    pushMouseEvent(12, 0x80);
    // DIDEVICEOBJECTDATA has 20 bytes from DirectX 8 on.
    var events: [2][5]u32 = @splat(@splat(0xAA));
    var count: u32 = 2;
    try std.testing.expectEqual(@as(i32, 0), device_GetDeviceData(&mouse_device, 20, @intFromPtr(&events), &count, 0));
    try std.testing.expectEqual(@as(u32, 2), count);
    try std.testing.expectEqual([2]u32{ 0, 5 }, events[0][0..2].*);
    try std.testing.expectEqual([2]u32{ 12, 0x80 }, events[1][0..2].*);
    try std.testing.expectEqual([2]u32{ 0, 0 }, .{ events[0][4], events[1][4] });

    const saved = .{ renderer.mouse_dx, renderer.mouse_buttons };
    defer renderer.mouse_dx, renderer.mouse_buttons = saved;
    renderer.mouse_dx = 7;
    renderer.mouse_buttons = .{ 0x80, 0, 0, 0 };
    var state: [6]u32 = @splat(0xAAAAAAAA);
    // DIMOUSESTATE2 has 20.
    try std.testing.expectEqual(@as(i32, 0), device_GetDeviceState(&mouse_device, 20, @intFromPtr(&state)));
    try std.testing.expectEqual([4]u32{ 7, 0x80, 0, 0xAAAAAAAA }, .{ state[0], state[3], state[4], state[5] });
    try std.testing.expectEqual(@as(i32, 0), renderer.mouse_dx);
}
