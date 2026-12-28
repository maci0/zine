//! Dynamic data exchange (DDEML). Partially implemented: instances and string handles are
//! there, but no program answers, so every conversation fails as without a server.
const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const process = @import("../kernel32/process.zig");
const testing = std.testing;

const DMLERR_NO_CONV_ESTABLISHED = 0x400A;
const DMLERR_INVALIDPARAMETER = 0x4006;

var instances: std.atomic.Value(u32) = .init(0);
/// Of the last call that failed, for all instances.
var last_error: std.atomic.Value(u32) = .init(0);

fn fail(code: u32) usize {
    last_error.store(code, .release);
    return 0;
}

/// Implementation status: Partially implemented (the callback is never called)
pub fn DdeInitialize(pidInst: usize, pfnCallback: usize, afCmd: u32, ulRes: u32) callconv(w32cc.WINAPI) u32 {
    _ = .{ pfnCallback, afCmd };
    if (pidInst == 0 or ulRes != 0) return DMLERR_INVALIDPARAMETER;
    const instance: *align(1) u32 = @ptrFromInt(trace.addr(pidInst));
    if (instance.* == 0) instance.* = instances.fetchAdd(1, .monotonic) + 1;
    return 0; // DMLERR_NO_ERROR
}

pub fn DdeUninitialize(idInst: u32) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(idInst != 0);
}

pub fn DdeGetLastError(idInst: u32) callconv(w32cc.WINAPI) u32 {
    _ = idInst;
    return last_error.swap(0, .acq_rel);
}

/// A string handle is a global atom, as in Windows.
pub fn DdeCreateStringHandleA(idInst: u32, psz: usize, iCodePage: i32) callconv(w32cc.WINAPI) usize {
    _ = iCodePage;
    return if (idInst == 0 or psz == 0) fail(DMLERR_INVALIDPARAMETER) else process.GlobalAddAtomA(psz);
}

pub fn DdeCreateStringHandleW(idInst: u32, psz: usize, iCodePage: i32) callconv(w32cc.WINAPI) usize {
    _ = iCodePage;
    return if (idInst == 0 or psz == 0) fail(DMLERR_INVALIDPARAMETER) else process.GlobalAddAtomW(psz);
}

fn queryString(hsz: usize, psz: usize, cchMax: u32, wide: bool) u32 {
    var own: [256]u16 = undefined;
    const atom: u16 = @truncate(hsz);
    // Without a buffer the answer is the length.
    if (psz == 0) return process.GlobalGetAtomNameA(atom, @import("../../x86/memory.zig").hostToGuest(@intFromPtr(&own)), own.len);
    const size = std.math.lossyCast(i32, cchMax);
    return if (wide) process.GlobalGetAtomNameW(atom, psz, size) else process.GlobalGetAtomNameA(atom, psz, size);
}

pub fn DdeQueryStringA(idInst: u32, hsz: usize, psz: usize, cchMax: u32, iCodePage: i32) callconv(w32cc.WINAPI) u32 {
    _ = .{ idInst, iCodePage };
    return queryString(hsz, psz, cchMax, false);
}

pub fn DdeQueryStringW(idInst: u32, hsz: usize, psz: usize, cchMax: u32, iCodePage: i32) callconv(w32cc.WINAPI) u32 {
    _ = .{ idInst, iCodePage };
    return queryString(hsz, psz, cchMax, true);
}

pub fn DdeCmpStringHandles(hsz1: usize, hsz2: usize) callconv(w32cc.WINAPI) i32 {
    return @as(i32, @intFromBool(hsz1 > hsz2)) - @intFromBool(hsz1 < hsz2);
}

/// Also DdeFreeStringHandle. Implementation status: No-op (an atom stays)
pub fn DdeKeepStringHandle(idInst: u32, hsz: usize) callconv(w32cc.WINAPI) i32 {
    _ = idInst;
    return @intFromBool(hsz != 0);
}

/// Implementation status: Stub (nobody asks for the service)
pub fn DdeNameService(idInst: u32, hsz1: usize, hsz2: usize, afCmd: u32) callconv(w32cc.WINAPI) usize {
    _ = .{ hsz1, hsz2, afCmd };
    return if (idInst == 0) fail(DMLERR_INVALIDPARAMETER) else 1;
}

/// Implementation status: Partially implemented (there is no server to connect to)
pub fn DdeConnect(idInst: u32, hszService: usize, hszTopic: usize, pCC: usize) callconv(w32cc.WINAPI) usize {
    _ = .{ idInst, hszService, hszTopic, pCC };
    return fail(DMLERR_NO_CONV_ESTABLISHED);
}

/// Implementation status: Partially implemented (as DdeConnect)
pub fn DdeDisconnect(hConv: usize) callconv(w32cc.WINAPI) i32 {
    _ = hConv;
    return @intCast(fail(DMLERR_NO_CONV_ESTABLISHED));
}

/// Implementation status: Partially implemented (as DdeConnect)
pub fn DdeClientTransaction(pData: usize, cbData: u32, hConv: usize, hszItem: usize, wFmt: u32, wType: u32, dwTimeout: u32, pdwResult: usize) callconv(w32cc.WINAPI) usize {
    _ = .{ pData, cbData, hConv, hszItem, wFmt, wType, dwTimeout, pdwResult };
    return fail(DMLERR_NO_CONV_ESTABLISHED);
}

test "DDE names are handles, and nobody answers" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var instance: u32 = 0;
        var text: [16]u8 = undefined;
    };
    try testing.expectEqual(0, DdeInitialize(@intFromPtr(&S.instance), 0, 0, 0));
    try testing.expect(S.instance != 0);
    const name = DdeCreateStringHandleA(S.instance, @intFromPtr("ClipBook"), 1004);
    try testing.expect(name != 0);
    try testing.expectEqual(0, DdeCmpStringHandles(name, DdeCreateStringHandleA(S.instance, @intFromPtr("ClipBook"), 1004)));
    try testing.expectEqual(8, DdeQueryStringA(S.instance, name, @intFromPtr(&S.text), S.text.len, 1004));
    try testing.expectEqualStrings("ClipBook", S.text[0..8]);
    try testing.expectEqual(8, DdeQueryStringA(S.instance, name, 0, 0, 1004));
    try testing.expectEqual(0, DdeGetLastError(S.instance));
    try testing.expectEqual(0, DdeConnect(S.instance, name, 0, 0));
    try testing.expectEqual(DMLERR_NO_CONV_ESTABLISHED, DdeGetLastError(S.instance));
    try testing.expectEqual(0, DdeGetLastError(S.instance));
}
