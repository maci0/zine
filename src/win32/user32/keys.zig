//! What keys are called and type on a US keyboard, and input that a program makes up.
const std = @import("std");
const user32 = @import("state.zig");
const message = @import("message.zig");
const input = @import("input.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const SetLastError = @import("../kernel32/error.zig").SetLastError;
const testing = std.testing;

const VK_SHIFT = 0x10;
const VK_CONTROL = 0x11;
const VK_MENU = 0x12;
const VK_CAPITAL = 0x14;

/// The character of a key with the shift keys in `states`, the 256 bytes of
/// GetKeyboardState, or that are not down if this is 0. Null for a key without one.
fn typed(vk: u32, states: usize) ?u8 {
    const key = std.math.cast(u8, vk) orelse return null;
    const state: [256]u8 = if (states == 0) @splat(0) else @as(*const [256]u8, @ptrFromInt(trace.addr(states))).*;
    const letter = key >= 'A' and key <= 'Z';
    const shift = (state[VK_SHIFT] & 0x80 != 0) != (letter and state[VK_CAPITAL] & 1 != 0);
    const char = message.charFromVk(key, shift) orelse return null;
    if (state[VK_CONTROL] & 0x80 == 0) return char;
    return if (letter) key - 'A' + 1 else null;
}

/// The characters of a key: 1, or 0 for none. Fully implemented for the US keyboard, which
/// has no dead keys.
pub fn ToUnicodeEx(wVirtKey: u32, wScanCode: u32, lpKeyState: usize, pwszBuff: usize, cchBuff: i32, wFlags: u32, dwhkl: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ wScanCode, wFlags, dwhkl };
    const char = typed(wVirtKey, lpKeyState) orelse return 0;
    if (pwszBuff == 0 or cchBuff < 1) return 0;
    const out: [*]align(1) u16 = @ptrFromInt(trace.addr(pwszBuff));
    out[0] = char;
    if (cchBuff > 1) out[1] = 0;
    return 1;
}

pub fn ToUnicode(wVirtKey: u32, wScanCode: u32, lpKeyState: usize, pwszBuff: usize, cchBuff: i32, wFlags: u32) callconv(w32cc.WINAPI) i32 {
    return ToUnicodeEx(wVirtKey, wScanCode, lpKeyState, pwszBuff, cchBuff, wFlags, 0);
}

/// ToUnicodeEx with the character in the low byte of a WORD.
pub fn ToAsciiEx(uVirtKey: u32, uScanCode: u32, lpKeyState: usize, lpChar: usize, uFlags: u32, dwhkl: usize) callconv(w32cc.WINAPI) i32 {
    return ToUnicodeEx(uVirtKey, uScanCode, lpKeyState, lpChar, 1, uFlags, dwhkl);
}

pub fn ToAscii(uVirtKey: u32, uScanCode: u32, lpKeyState: usize, lpChar: usize, uFlags: u32) callconv(w32cc.WINAPI) i32 {
    return ToUnicodeEx(uVirtKey, uScanCode, lpKeyState, lpChar, 1, uFlags, 0);
}

pub fn MapVirtualKeyEx(uCode: u32, uMapType: u32, dwhkl: usize) callconv(w32cc.WINAPI) u32 {
    _ = dwhkl;
    return input.MapVirtualKey(uCode, uMapType);
}

pub fn VkKeyScanW(ch: u16) callconv(w32cc.WINAPI) i16 {
    return if (ch < 0x80) input.VkKeyScanA(@intCast(ch)) else -1;
}

/// The names of the keys that are not their character, by scan code; those with 0x100 have
/// the extended bit of the lParam of a key message.
const names = [_]struct { u16, []const u8 }{
    .{ 0x01, "Esc" },            .{ 0x0E, "Backspace" },    .{ 0x0F, "Tab" },         .{ 0x1C, "Enter" },
    .{ 0x1D, "Ctrl" },           .{ 0x2A, "Shift" },        .{ 0x36, "Right Shift" }, .{ 0x37, "Num *" },
    .{ 0x38, "Alt" },            .{ 0x39, "Space" },        .{ 0x3A, "Caps Lock" },   .{ 0x3B, "F1" },
    .{ 0x3C, "F2" },             .{ 0x3D, "F3" },           .{ 0x3E, "F4" },          .{ 0x3F, "F5" },
    .{ 0x40, "F6" },             .{ 0x41, "F7" },           .{ 0x42, "F8" },          .{ 0x43, "F9" },
    .{ 0x44, "F10" },            .{ 0x45, "Pause" },        .{ 0x46, "Scroll Lock" }, .{ 0x47, "Num 7" },
    .{ 0x48, "Num 8" },          .{ 0x49, "Num 9" },        .{ 0x4A, "Num -" },       .{ 0x4B, "Num 4" },
    .{ 0x4C, "Num 5" },          .{ 0x4D, "Num 6" },        .{ 0x4E, "Num +" },       .{ 0x4F, "Num 1" },
    .{ 0x50, "Num 2" },          .{ 0x51, "Num 3" },        .{ 0x52, "Num 0" },       .{ 0x53, "Num Del" },
    .{ 0x57, "F11" },            .{ 0x58, "F12" },          .{ 0x11C, "Num Enter" },  .{ 0x11D, "Right Ctrl" },
    .{ 0x135, "Num /" },         .{ 0x137, "Prnt Scrn" },   .{ 0x138, "Right Alt" },  .{ 0x145, "Num Lock" },
    .{ 0x146, "Break" },         .{ 0x147, "Home" },        .{ 0x148, "Up" },         .{ 0x149, "Page Up" },
    .{ 0x14B, "Left" },          .{ 0x14D, "Right" },       .{ 0x14F, "End" },        .{ 0x150, "Down" },
    .{ 0x151, "Page Down" },     .{ 0x152, "Insert" },      .{ 0x153, "Delete" },     .{ 0x15B, "Left Windows" },
    .{ 0x15C, "Right Windows" }, .{ 0x15D, "Application" },
};

fn keyName(param: u32, buffer: usize, size: i32, wide: bool) i32 {
    const DONT_CARE = 1 << 25; // of left and right
    var code: u16 = @intCast(param >> 16 & 0x1FF);
    if (param & DONT_CARE != 0) code = switch (code) {
        0x36 => 0x2A,
        0x11D, 0x138 => code & 0xFF,
        else => code,
    };
    var char: [1]u8 = undefined;
    const name = for (names) |entry| {
        if (entry[0] == code) break entry[1];
    } else blk: {
        char[0] = std.math.cast(u8, input.MapVirtualKey(input.MapVirtualKey(code & 0xFF, 1), 2)) orelse 0;
        break :blk if (char[0] > ' ') char[0..] else "";
    };
    if (name.len == 0 or buffer == 0 or size <= 0) return 0;
    return if (wide) user32.copyWideToGuest(name, buffer, size) else user32.copyAnsiToGuest(name, buffer, size);
}

/// The name of the key in the lParam of a key message. Fully implemented for the US keyboard
pub fn GetKeyNameTextA(lParam: i32, lpString: usize, cchSize: i32) callconv(w32cc.WINAPI) i32 {
    return keyName(@bitCast(lParam), lpString, cchSize, false);
}

pub fn GetKeyNameTextW(lParam: i32, lpString: usize, cchSize: i32) callconv(w32cc.WINAPI) i32 {
    return keyName(@bitCast(lParam), lpString, cchSize, true);
}

/// Partially implemented: only the program itself gets the key.
pub fn keybd_event(bVk: u8, bScan: u8, dwFlags: u32, dwExtraInfo: usize) callconv(w32cc.WINAPI) void {
    const KEYEVENTF_KEYUP = 2;
    const KEYEVENTF_SCANCODE = 8;
    _ = dwExtraInfo;
    const key = if (dwFlags & KEYEVENTF_SCANCODE != 0) input.MapVirtualKey(bScan, 1) else bVk;
    if (key != 0) if (renderer.on_key_event) |report| report(key, dwFlags & KEYEVENTF_KEYUP == 0);
}

/// Partially implemented: the pointer itself stays where it is, and only the program gets
/// the click.
pub fn mouse_event(dwFlags: u32, dx: i32, dy: i32, dwData: u32, dwExtraInfo: usize) callconv(w32cc.WINAPI) void {
    _ = .{ dx, dy, dwData, dwExtraInfo };
    renderer.input_mutex.lock();
    const x, const y = .{ renderer.last_mouse_x, renderer.last_mouse_y };
    renderer.input_mutex.unlock();
    const report = renderer.on_mouse_event orelse return;
    const messages = [_]u32{ w32.WM_LBUTTONDOWN, w32.WM_LBUTTONUP, w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP, w32.WM_MBUTTONDOWN, w32.WM_MBUTTONUP };
    for (messages, 1..) |msg, bit| if (dwFlags & @as(u32, 1) << @intCast(bit) != 0) report(msg, x, y); // MOUSEEVENTF_*
}

/// Partially implemented: as keybd_event and mouse_event.
pub fn SendInput(cInputs: u32, pInputs: usize, cbSize: i32) callconv(w32cc.WINAPI) u32 {
    const INPUT = extern struct { kind: u32, data: [6]u32 };
    if (pInputs == 0 or cbSize != @sizeOf(INPUT)) {
        SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const events: [*]align(1) const INPUT = @ptrFromInt(trace.addr(pInputs));
    for (events[0..cInputs]) |event| switch (event.kind) {
        // MOUSEINPUT: dx, dy, mouseData, dwFlags
        0 => mouse_event(event.data[3], @bitCast(event.data[0]), @bitCast(event.data[1]), event.data[2], 0),
        // KEYBDINPUT: wVk, wScan, dwFlags
        1 => keybd_event(@truncate(event.data[0]), @truncate(event.data[0] >> 16), event.data[1], 0),
        else => {},
    };
    return cInputs;
}

test "a key has a character by its shift keys, and a name" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var state: [256]u8 = @splat(0);
        var text: [16]u8 = undefined;
        var wide: [2]u16 = undefined;
        fn key(vk: u32) u16 {
            wide = .{ 0, 0xFFFF };
            const count = ToUnicode(vk, 0, @intFromPtr(&state), @intFromPtr(&wide), wide.len, 0);
            return if (count == 1 and wide[1] == 0) wide[0] else 0;
        }
        fn name(param: i32) []const u8 {
            return text[0..@intCast(GetKeyNameTextA(param, @intFromPtr(&text), text.len))];
        }
    };
    try testing.expectEqual('a', S.key('A'));
    S.state[VK_CAPITAL] = 1;
    try testing.expectEqual('A', S.key('A'));
    try testing.expectEqual('1', S.key('1'));
    S.state[VK_SHIFT] = 0x80;
    try testing.expectEqual('a', S.key('A'));
    try testing.expectEqual('!', S.key('1'));
    S.state[VK_CONTROL] = 0x80;
    try testing.expectEqual(1, S.key('A'));
    try testing.expectEqual(0, S.key(0x70)); // F1
    try testing.expectEqualStrings("A", S.name(0x1E << 16));
    try testing.expectEqualStrings("Home", S.name(0x147 << 16));
    try testing.expectEqualStrings("Num 7", S.name(0x47 << 16));
    try testing.expectEqualStrings("Shift", S.name(0x36 << 16 | 1 << 25));
}
