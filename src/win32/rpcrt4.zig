//! RPCRT4.dll registration.

const std = @import("std");
const x86_memory = @import("../x86/memory.zig");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const shared = @import("shared.zig");
const runtime = @import("../runtime.zig");
const log = @import("../log.zig");
const w32cc = @import("../calling_convention.zig");

/// RPC_S_UUID_LOCAL_ONLY: UuidCreate could not draw local entropy.
const rpc_s_uuid_local_only: i32 = 1824;

/// Every export by name, shared with the standalone DLL.
pub const exports = .{
    .{ "UuidCreate", &stub_UuidCreate },
    .{ "UuidToStringA", &stub_UuidToStringA },
    .{ "RpcStringFreeA", &stub_RpcStringFreeA },
};

/// Registers RPCRT4.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("RPCRT4.dll", exports);
}

pub fn stub_UuidCreate(uuid_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("RPCRT4: UuidCreate({x})\n", .{uuid_ptr});
    if (uuid_ptr == 0) {
        log.err("RPCRT4: UuidCreate: null UUID pointer", .{});
        return rpc_s_uuid_local_only;
    }
    // uuid_ptr is a guest VA (usize param — not auto-translated).
    const out = @as([*]u8, @ptrFromInt(trace.addr(uuid_ptr)));
    // Every call draws fresh bytes, so successive GUIDs differ the way
    // a real UuidCreate's do. The draw comes from the one guest stream
    // (see runtime.guestRandomBytes): seeded when the run asked for a
    // seed, host-secure otherwise. The old constant fill made every
    // GUID in a run identical, which no replay could distinguish from
    // a guest bug that reused one buffer.
    if (!runtime.guestRandomBytes(out[0..16])) {
        // Host entropy failed: no fresh GUID exists to hand back. Zero the
        // buffer so no partial/stale bytes survive as a plausible UUID,
        // and signal failure instead of RPC_S_OK.
        @memset(out[0..16], 0);
        log.err("RPCRT4: UuidCreate: host entropy source failed", .{});
        return rpc_s_uuid_local_only;
    }
    return 0; // RPC_S_OK
}

pub fn stub_UuidToStringA(uuid_ptr: usize, string_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("RPCRT4: UuidToStringA(uuid={x}, string_ptr={x})\n", .{ uuid_ptr, string_ptr });
    if (string_ptr == 0) return 0;
    // UUID: a DWORD and two WORDs, little-endian, then eight bytes. A null
    // pointer stands for the nil UUID.
    var uuid: [16]u8 = @splat(0);
    if (uuid_ptr != 0) uuid = @as(*const [16]u8, @ptrFromInt(trace.addr(uuid_ptr))).*;
    const memory: *[37]u8 = @ptrCast(shared.raw_alloc(37) orelse return 14); // RPC_S_OUT_OF_MEMORY
    _ = std.mem.print(memory, "{x:0>8}-{x:0>4}-{x:0>4}-{x}-{x}\x00", .{
        std.mem.readInt(u32, uuid[0..4], .little),
        std.mem.readInt(u16, uuid[4..6], .little),
        std.mem.readInt(u16, uuid[6..8], .little),
        uuid[8..10],
        uuid[10..16],
    }) catch unreachable;
    trace.writeGuestPtr(string_ptr, shared.hostToGuest(@intFromPtr(memory)));
    return 0; // RPC_S_OK
}

pub fn stub_RpcStringFreeA(string_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("RPCRT4: RpcStringFreeA({x})\n", .{string_ptr});
    if (string_ptr == 0) return 0;
    // string_ptr is a guest VA pointing to the caller's RPC_CSTR slot.
    const slot = @as(*align(1) u32, @ptrFromInt(trace.addr(string_ptr)));
    if (slot.* != 0) shared.raw_free(@ptrFromInt(trace.addr(slot.*)));
    slot.* = 0;
    return 0; // RPC_S_OK
}

test "UuidCreate: seeded draws replay byte-for-byte and successive GUIDs differ" {
    const testing = std.testing;
    const saved_gmem = x86_memory.guest_memory;
    x86_memory.guest_memory = null;
    defer {
        x86_memory.guest_memory = saved_gmem;
        runtime.clearGuestSeed();
    }

    var first_buf: [16]u8 = undefined;
    var second_buf: [16]u8 = undefined;
    runtime.installGuestSeed(0xC0FFEE);
    try testing.expectEqual(@as(i32, 0), stub_UuidCreate(@intFromPtr(&first_buf)));
    try testing.expectEqual(@as(i32, 0), stub_UuidCreate(@intFromPtr(&second_buf)));
    const first = first_buf;
    const second = second_buf;

    var replay_buf: [16]u8 = undefined;
    runtime.installGuestSeed(0xC0FFEE);
    try testing.expectEqual(@as(i32, 0), stub_UuidCreate(@intFromPtr(&replay_buf)));
    try testing.expectEqualSlices(u8, &first, &replay_buf);
    try testing.expect(!std.mem.eql(u8, &first, &second));

    // A null buffer is a caller error, not a successful no-op GUID.
    {
        const saved_level = log.getMinLevel();
        defer log.setMinLevel(saved_level);
        log.setMinLevel(.fatal);
        try testing.expectEqual(rpc_s_uuid_local_only, stub_UuidCreate(0));
    }
}

test "UuidToString reads the fields as little-endian integers" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const testing = std.testing;
    const uuid = [16]u8{ 0x33, 0x22, 0x11, 0x00, 0x55, 0x44, 0x77, 0x66, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    var string: u32 = 0;
    for ([_]struct { usize, []const u8 }{
        .{ @intFromPtr(&uuid), "00112233-4455-6677-8899-aabbccddeeff" },
        .{ 0, "00000000-0000-0000-0000-000000000000" },
    }) |case| {
        try testing.expectEqual(0, stub_UuidToStringA(case[0], @intFromPtr(&string)));
        try testing.expectEqualStrings(case[1], trace.c_span(string));
        try testing.expectEqual(0, stub_RpcStringFreeA(@intFromPtr(&string)));
        try testing.expectEqual(0, string);
    }
}
