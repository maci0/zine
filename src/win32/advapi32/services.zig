//! ADVAPI32 user management, service control, and generic stub helpers.

const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");

// User management

/// Retrieves the name of the user associated with the current thread.
/// Implementation status: Partially implemented (returns hardcoded "User")
pub fn GetUserNameA(lpBuffer: ?[*]u8, pcbBuffer: ?*u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: GetUserNameA\n", .{});
    const name = "User";
    if (lpBuffer) |buf| {
        if (pcbBuffer) |cb| {
            if (cb.* >= name.len + 1) {
                @memcpy(buf[0..name.len], name);
                buf[name.len] = 0;
                cb.* = @intCast(name.len + 1);
                return 1;
            }
        }
    }
    if (pcbBuffer) |cb| cb.* = @intCast(name.len + 1);
    return 0;
}

/// Wide-char version of GetUserNameA. Returns hardcoded L"User".
/// Implementation status: Partially implemented (returns hardcoded "User")
pub fn GetUserNameW(lpBuffer: ?[*]u16, pcbBuffer: ?*u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: GetUserNameW\n", .{});
    const name = [_]u16{ 'U', 's', 'e', 'r', 0 };
    const name_chars: u32 = 5; // 4 chars + null
    if (lpBuffer) |buf| {
        if (pcbBuffer) |cb| {
            if (cb.* >= name_chars) {
                for (0..name_chars) |i| buf[i] = name[i];
                cb.* = name_chars;
                return 1;
            }
        }
    }
    if (pcbBuffer) |cb| cb.* = name_chars;
    return 0;
}

// Generic stubs returning TRUE.

pub fn stub_ret_true_1(_: usize) callconv(w32cc.WINAPI) i32 {
    return 1;
}

pub fn stub_ret_true_2(_: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 1;
}

pub fn stub_ret_true_3(_: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 1;
}

pub fn stub_ret_true_4(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 1;
}

// Service Control Manager

/// Next available handle for Service Control Manager stubs.
pub var next_sc_handle: usize = 0xFE100001;
// Live SCM/service handles are pooled (bounded): a bare counter plus a
// no-op CloseServiceHandle meant an open/close loop burned handle space
// forever. Close frees the slot; past the cap opens fail (0). The atomic
// bump stays: two guest threads took the same handle from a plain
// read-modify-write and aliased each other.
const runtime = @import("../../runtime.zig");
const kernel32_error = @import("../kernel32/error.zig");
const MAX_SC_HANDLES = 64;
var sc_handles: [MAX_SC_HANDLES]usize = @splat(0);
var sc_handles_mutex: runtime.Mutex = .{};

fn allocScHandle() usize {
    sc_handles_mutex.lock();
    defer sc_handles_mutex.unlock();
    for (&sc_handles) |*entry| {
        if (entry.* == 0) {
            const h = @atomicRmw(usize, &next_sc_handle, .Add, 1, .monotonic);
            entry.* = h;
            return h;
        }
    }
    kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
    return 0;
}

pub fn CloseServiceHandle(h: usize) callconv(w32cc.WINAPI) i32 {
    sc_handles_mutex.lock();
    defer sc_handles_mutex.unlock();
    for (&sc_handles) |*entry| {
        if (entry.* != 0 and entry.* == h) entry.* = 0;
    }
    return 1;
}

/// Establishes a connection to the service control manager.
pub fn OpenSCManagerA(lpMachineName: usize, lpDatabaseName: usize, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ lpMachineName, lpDatabaseName, dwDesiredAccess };
    if (trace.enable_tracing) trace.print("ADVAPI32: OpenSCManagerA -> fake handle\n", .{});
    return allocScHandle();
}

/// Opens an existing service.
pub fn OpenServiceA(hSCManager: usize, lpServiceName: usize, dwDesiredAccess: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ hSCManager, dwDesiredAccess };
    if (trace.enable_tracing) {
        const name = if (lpServiceName != 0) trace.c_span(lpServiceName) else "(null)";
        trace.print("ADVAPI32: OpenServiceA('{s}') -> fake handle\n", .{name});
    }
    return allocScHandle();
}

/// Creates a service object and adds it to the specified service control manager database.
pub fn CreateServiceA(hSCManager: usize, lpServiceName: usize, lpDisplayName: usize, dwDesiredAccess: u32, dwServiceType: u32, dwStartType: u32, dwErrorControl: u32, lpBinaryPathName: usize, a9: usize) callconv(w32cc.WINAPI) usize {
    _ = .{ hSCManager, lpDisplayName, dwDesiredAccess, dwServiceType, dwStartType, dwErrorControl, lpBinaryPathName, a9 };
    if (trace.enable_tracing) {
        const name = if (lpServiceName != 0) trace.c_span(lpServiceName) else "(null)";
        trace.print("ADVAPI32: CreateServiceA('{s}') -> fake handle\n", .{name});
    }
    return allocScHandle();
}

/// Starts a service.
pub fn StartServiceA(hService: usize, dwNumServiceArgs: u32, lpServiceArgVectors: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ hService, dwNumServiceArgs, lpServiceArgVectors };
    if (trace.enable_tracing) trace.print("ADVAPI32: StartServiceA -> TRUE\n", .{});
    return 1; // TRUE
}

/// Sends a control code to a service.
pub fn ControlService(hService: usize, dwControl: u32, lpServiceStatus: usize) callconv(w32cc.WINAPI) i32 {
    _ = hService;
    if (trace.enable_tracing) trace.print("ADVAPI32: ControlService(control={d})\n", .{dwControl});
    if (lpServiceStatus != 0) {
        const status = @as([*]u32, @ptrFromInt(lpServiceStatus));
        status[0] = 0x10; // SERVICE_WIN32_OWN_PROCESS
        // INTERROGATE (4) → RUNNING, STOP (1) → STOP_PENDING
        status[1] = if (dwControl == 1) @as(u32, 3) else @as(u32, 4);
        status[2] = 0x05; // SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_PAUSE_CONTINUE
        status[3] = 0;
        status[4] = 0;
        status[5] = 0;
        status[6] = 0;
    }
    return 1; // TRUE
}

/// Retrieves the current status of the specified service.
pub fn QueryServiceStatus(hService: usize, lpServiceStatus: usize) callconv(w32cc.WINAPI) i32 {
    _ = hService;
    if (lpServiceStatus != 0) {
        const status = @as([*]u32, @ptrFromInt(lpServiceStatus));
        status[0] = 0x10; // SERVICE_WIN32_OWN_PROCESS
        status[1] = 1; // SERVICE_STOPPED
        status[2] = 0; // dwControlsAccepted
        status[3] = 0; // dwWin32ExitCode
        status[4] = 0; // dwServiceSpecificExitCode
        status[5] = 0; // dwCheckPoint
        status[6] = 0; // dwWaitHint
    }
    return 1; // TRUE
}

// Tests

test "stub_ret_true_2 always returns TRUE" {
    const std = @import("std");
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_2(0x1234, 1));
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_2(0, 0));
    // The 1/3/4-arity siblings share the same registration surface: a
    // copy-paste slip returning 0 in one of them would only surface as a
    // guest seeing FALSE from an unrelated API.
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_1(0x1234));
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_1(0));
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_3(0x1234, 1, 2));
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_3(0, 0, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_4(0x1234, 1, 2, 3));
    try std.testing.expectEqual(@as(i32, 1), stub_ret_true_4(0, 0, 0, 0));
}

test "GetUserNameA writes the name and required size, and refuses a short buffer" {
    const std = @import("std");
    var buf: [8]u8 = @splat(0xFF);
    var size: u32 = @intCast(buf.len);
    try std.testing.expectEqual(@as(i32, 1), GetUserNameA(&buf, &size));
    try std.testing.expectEqualStrings("User", buf[0..4]);
    try std.testing.expectEqual(@as(u8, 0), buf[4]);
    try std.testing.expectEqual(@as(u32, 5), size);

    // One byte short (and a null size pointer) must fail with the required
    // size reported, not truncate into a lying success.
    var short: [4]u8 = @splat(0xFF);
    var short_size: u32 = @intCast(short.len);
    try std.testing.expectEqual(@as(i32, 0), GetUserNameA(&short, &short_size));
    try std.testing.expectEqual(@as(u32, 5), short_size);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF }, &short);
    try std.testing.expectEqual(@as(i32, 0), GetUserNameA(&buf, null));
    try std.testing.expectEqual(@as(i32, 0), GetUserNameA(null, &size));
    try std.testing.expectEqual(@as(u32, 5), size);
}

test "GetUserNameW writes wide units and required size, and refuses a short buffer" {
    const std = @import("std");
    var buf: [8]u16 = @splat(0xFFFF);
    var size: u32 = @intCast(buf.len);
    try std.testing.expectEqual(@as(i32, 1), GetUserNameW(&buf, &size));
    try std.testing.expectEqualSlices(u16, &.{ 'U', 's', 'e', 'r', 0 }, buf[0..5]);
    try std.testing.expectEqual(@as(u32, 5), size);

    var short: [4]u16 = @splat(0xFFFF);
    var short_size: u32 = @intCast(short.len);
    try std.testing.expectEqual(@as(i32, 0), GetUserNameW(&short, &short_size));
    try std.testing.expectEqual(@as(u32, 5), short_size);
    try std.testing.expectEqualSlices(u16, &.{ 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF }, &short);
    try std.testing.expectEqual(@as(i32, 0), GetUserNameW(&buf, null));
    try std.testing.expectEqual(@as(i32, 0), GetUserNameW(null, &size));
    try std.testing.expectEqual(@as(u32, 5), size);
}

test "SCM open/close cycle recycles its handle pool" {
    const std = @import("std");
    const mgr = OpenSCManagerA(0, 0, 0);
    try std.testing.expect(mgr != 0);
    for (0..128) |_| {
        const svc = OpenServiceA(mgr, @intFromPtr("Svc\x00"), 0);
        try std.testing.expect(svc != 0);
        try std.testing.expectEqual(@as(i32, 1), CloseServiceHandle(svc));
    }
    try std.testing.expectEqual(@as(i32, 1), CloseServiceHandle(mgr));
}
