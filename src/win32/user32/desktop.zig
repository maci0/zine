//! Window stations and desktops. Fully implemented for what a guest can have: the
//! interactive station `WinSta0` and its desktop `Default`, which also gets the input.
const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const window = @import("window.zig");
const testing = std.testing;
const SetLastError = @import("../kernel32/error.zig").SetLastError;

const ERROR_FILE_NOT_FOUND = 2;
const ERROR_ACCESS_DENIED = 5;
const ERROR_INVALID_HANDLE = 6;
const ERROR_INVALID_PARAMETER = 87;
const ERROR_INSUFFICIENT_BUFFER = 122;

const station: usize = 0x5C;
const desktop: usize = 0x60;
const station_name = "WinSta0";
const desktop_name = "Default";

fn fail(code: u32) usize {
    SetLastError(code);
    return 0;
}

fn known(handle: usize) i32 {
    return if (handle == station or handle == desktop) 1 else @intCast(fail(ERROR_INVALID_HANDLE));
}

/// Whether the guest's string is `name` in any case.
fn isName(comptime C: type, text: usize, name: []const u8) bool {
    const units: [*]align(1) const C = @ptrFromInt(trace.addr(text));
    for (name, 0..) |want, i| {
        const unit = units[i];
        if (unit > 0x7F or std.ascii.toLower(@intCast(unit)) != std.ascii.toLower(want)) return false;
    }
    return units[name.len] == 0;
}

fn openStation(comptime C: type, name: usize) usize {
    if (name == 0) return fail(ERROR_INVALID_PARAMETER);
    return if (isName(C, name, station_name)) station else fail(ERROR_FILE_NOT_FOUND);
}

fn openDesktop(comptime C: type, name: usize) usize {
    if (name == 0) return fail(ERROR_INVALID_PARAMETER);
    if (isName(C, name, desktop_name)) return desktop;
    // The logon desktop exists, for the system only.
    return fail(if (isName(C, name, "Winlogon")) ERROR_ACCESS_DENIED else ERROR_FILE_NOT_FOUND);
}

pub fn GetProcessWindowStation() callconv(w32cc.WINAPI) usize {
    return station;
}

pub fn SetProcessWindowStation(hWinSta: usize) callconv(w32cc.WINAPI) i32 {
    return if (hWinSta == station) 1 else @intCast(fail(ERROR_INVALID_HANDLE));
}

pub fn OpenWindowStationA(lpszWinSta: usize, fInherit: i32, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ fInherit, dwDesiredAccess };
    return openStation(u8, lpszWinSta);
}

pub fn OpenWindowStationW(lpszWinSta: usize, fInherit: i32, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ fInherit, dwDesiredAccess };
    return openStation(u16, lpszWinSta);
}

pub fn CloseWindowStation(hWinSta: usize) callconv(w32cc.WINAPI) i32 {
    return known(hWinSta);
}

pub fn GetThreadDesktop(dwThreadId: u32) callconv(w32cc.WINAPI) usize {
    _ = dwThreadId;
    return desktop;
}

pub fn SetThreadDesktop(hDesktop: usize) callconv(w32cc.WINAPI) i32 {
    return if (hDesktop == desktop) 1 else @intCast(fail(ERROR_INVALID_HANDLE));
}

pub fn OpenInputDesktop(dwFlags: u32, fInherit: i32, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ dwFlags, fInherit, dwDesiredAccess };
    return desktop;
}

pub fn OpenDesktopA(lpszDesktop: usize, dwFlags: u32, fInherit: i32, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ dwFlags, fInherit, dwDesiredAccess };
    return openDesktop(u8, lpszDesktop);
}

pub fn OpenDesktopW(lpszDesktop: usize, dwFlags: u32, fInherit: i32, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ dwFlags, fInherit, dwDesiredAccess };
    return openDesktop(u16, lpszDesktop);
}

pub fn CloseDesktop(hDesktop: usize) callconv(w32cc.WINAPI) i32 {
    return known(hDesktop);
}

pub fn EnumDesktopWindows(hDesktop: usize, lpfn: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    // Zero is the current desktop.
    if (hDesktop != 0 and hDesktop != desktop) return @intCast(fail(ERROR_INVALID_HANDLE));
    return window.EnumWindows(lpfn, lParam);
}

fn enumerate(comptime C: type, name: []const u8, callback: usize, lParam: usize) i32 {
    if (callback == 0) return @intCast(fail(ERROR_INVALID_PARAMETER));
    const text: [*]align(1) C = @ptrCast(shared.raw_alloc((name.len + 1) * @sizeOf(C)) orelse return 0);
    defer shared.raw_free(@ptrCast(text));
    for (name, 0..) |unit, i| text[i] = unit;
    text[name.len] = 0;
    return @bitCast(@as(u32, @truncate(@import("../com.zig").callGuest(callback, .{ x86_memory.hostToGuest(@intFromPtr(text)), lParam }))));
}

pub fn EnumWindowStationsA(lpEnumFunc: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    return enumerate(u8, station_name, lpEnumFunc, lParam);
}

pub fn EnumWindowStationsW(lpEnumFunc: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    return enumerate(u16, station_name, lpEnumFunc, lParam);
}

pub fn EnumDesktopsA(hwinsta: usize, lpEnumFunc: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    if (hwinsta != 0 and hwinsta != station) return @intCast(fail(ERROR_INVALID_HANDLE));
    return enumerate(u8, desktop_name, lpEnumFunc, lParam);
}

pub fn EnumDesktopsW(hwinsta: usize, lpEnumFunc: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    if (hwinsta != 0 and hwinsta != station) return @intCast(fail(ERROR_INVALID_HANDLE));
    return enumerate(u16, desktop_name, lpEnumFunc, lParam);
}

const USEROBJECTFLAGS = extern struct { fInherit: i32 = 0, fReserved: i32 = 0, dwFlags: u32 };

fn objectInformation(comptime C: type, handle: usize, index: i32, buffer: usize, length: u32, needed: usize) i32 {
    if (known(handle) == 0) return 0;
    const flags: USEROBJECTFLAGS = .{ .dwFlags = if (handle == station) 1 else 0 }; // WSF_VISIBLE
    var text: [16]C = undefined;
    const bytes: []const u8 = switch (index) {
        1 => std.mem.asBytes(&flags), // UOI_FLAGS
        2, 3 => blk: { // UOI_NAME, UOI_TYPE
            const source: []const u8 = if (handle == station)
                (if (index == 2) station_name else "WindowStation")
            else
                (if (index == 2) desktop_name else "Desktop");
            for (source, 0..) |unit, i| text[i] = unit;
            text[source.len] = 0;
            break :blk std.mem.sliceAsBytes(text[0 .. source.len + 1]);
        },
        4 => &.{}, // UOI_USER_SID: no user is logged on to it
        else => return @intCast(fail(ERROR_INVALID_PARAMETER)),
    };
    if (needed != 0) trace.writeGuestPtr(needed, @intCast(bytes.len));
    if (bytes.len > length or (buffer == 0 and bytes.len != 0)) return @intCast(fail(ERROR_INSUFFICIENT_BUFFER));
    if (bytes.len != 0) @memcpy(@as([*]u8, @ptrFromInt(trace.addr(buffer))), bytes);
    return 1;
}

pub fn GetUserObjectInformationA(hObj: usize, nIndex: i32, pvInfo: usize, nLength: u32, lpnLengthNeeded: usize) callconv(w32cc.WINAPI) i32 {
    return objectInformation(u8, hObj, nIndex, pvInfo, nLength, lpnLengthNeeded);
}

pub fn GetUserObjectInformationW(hObj: usize, nIndex: i32, pvInfo: usize, nLength: u32, lpnLengthNeeded: usize) callconv(w32cc.WINAPI) i32 {
    return objectInformation(u16, hObj, nIndex, pvInfo, nLength, lpnLengthNeeded);
}

test "the input desktop is Default on a visible WinSta0" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var name: [16]u8 = undefined;
        var needed: u32 = 0;
        var flags: USEROBJECTFLAGS = undefined;
    };
    try testing.expectEqual(1, GetUserObjectInformationA(OpenInputDesktop(0, 0, 0), 2, @intFromPtr(&S.name), S.name.len, @intFromPtr(&S.needed)));
    try testing.expectEqualStrings("Default", S.name[0 .. S.needed - 1]);
    try testing.expectEqual(0, GetUserObjectInformationA(desktop, 2, @intFromPtr(&S.name), 7, @intFromPtr(&S.needed)));
    try testing.expectEqual(8, S.needed);
    try testing.expectEqual(1, GetUserObjectInformationA(GetProcessWindowStation(), 1, @intFromPtr(&S.flags), @sizeOf(USEROBJECTFLAGS), 0));
    try testing.expectEqual(1, S.flags.dwFlags);
    try testing.expectEqual(0, GetUserObjectInformationA(1, 1, @intFromPtr(&S.flags), @sizeOf(USEROBJECTFLAGS), 0));
    try testing.expectEqual(station, OpenWindowStationA(@intFromPtr("winsta0"), 0, 0));
    try testing.expectEqual(desktop, OpenDesktopA(@intFromPtr("default"), 0, 0, 0));
    try testing.expectEqual(0, OpenDesktopA(@intFromPtr("Winlogon"), 0, 0, 0));
}
