//! RPCRT4.dll registration.

const std = @import("std");
const x86_memory = @import("../x86/memory.zig");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const platform = @import("../platform.zig");
const runtime = @import("../runtime.zig");
const log = @import("../log.zig");
const w32cc = @import("../calling_convention.zig");

/// RPC_S_UUID_LOCAL_ONLY: UuidCreate could not draw local entropy.
const rpc_s_uuid_local_only: i32 = 1824;

/// Registers RPCRT4.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const builtin_module = "RPCRT4.dll";
    try environment.addBuiltinExportComptime(builtin_module, "UuidCreate", stub_UuidCreate);
    try environment.addBuiltinExportComptime(builtin_module, "UuidToStringA", stub_UuidToStringA);
    try environment.addBuiltinExportComptime(builtin_module, "RpcStringFreeA", stub_RpcStringFreeA);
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

    // Format the GUID bytes from the caller's buffer into canonical form.
    var uuid_buf: [37]u8 = undefined;
    if (uuid_ptr != 0) {
        const uuid = @as([*]const u8, @ptrFromInt(trace.addr(uuid_ptr)));
        _ = std.mem.print(&uuid_buf, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
            uuid[0],  uuid[1],  uuid[2],  uuid[3],
            uuid[4],  uuid[5],  uuid[6],  uuid[7],
            uuid[8],  uuid[9],  uuid[10], uuid[11],
            uuid[12], uuid[13], uuid[14], uuid[15],
        }) catch return 14; // RPC_S_OUT_OF_MEMORY-ish; treat as failure
    } else {
        const dummy = "42424242-4242-4242-4242-424242424242";
        @memcpy(uuid_buf[0..dummy.len], dummy);
    }
    const uuid_len = 36;

    // On WASM, allocate from guest heap so the x86 code can read the string.
    // On native, allocate from page_allocator (host addresses work directly).
    if (comptime !platform.is_native) {
        if (x86_memory.guest_memory) |gmem| {
            const guest_va = gmem.guestAlloc(uuid_len + 1);
            if (guest_va != 0) {
                const offset = guest_va - gmem.base_addr;
                @memcpy(gmem.base[offset..][0..uuid_len], uuid_buf[0..uuid_len]);
                gmem.base[offset + uuid_len] = 0;
                // string_ptr is a guest VA pointing to the caller's RPC_CSTR slot.
                @as(*u32, @ptrFromInt(trace.addr(string_ptr))).* = guest_va;
                return 0;
            }
        }
    }

    // Native path: allocate string in low 4GB (needed for x86_64 compat mode)
    const stub_alloc = @import("shared.zig").raw_alloc;
    const raw = stub_alloc(uuid_len + 1) orelse return 14;
    const ptr = @as([*]u8, @ptrCast(raw));
    @memcpy(ptr[0..uuid_len], uuid_buf[0..uuid_len]);
    ptr[uuid_len] = 0;
    // Write 32-bit pointer to the output location (guest expects u32)
    @as(*u32, @ptrFromInt(string_ptr)).* = @truncate(@intFromPtr(ptr));
    return 0; // RPC_S_OK
}

pub fn stub_RpcStringFreeA(string_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("RPCRT4: RpcStringFreeA({x})\n", .{string_ptr});
    if (string_ptr != 0) {
        // string_ptr is a guest VA pointing to the caller's RPC_CSTR slot.
        const slot = @as(*u32, @ptrFromInt(trace.addr(string_ptr)));
        const str = slot.*;
        slot.* = 0;
        if (str != 0) {
            // UuidToStringA allocated this block (guest heap on WASM,
            // raw_alloc on native); returning it to its free list is
            // what stops a UuidToStringA/RpcStringFreeA loop leaking
            // 37 bytes per call. guestFreeSized/raw_free ignore alien
            // pointers, so a guest-owned string stays untouched.
            // A guest caller's double free would corrupt the guest
            // free list, which C makes UB anyway.
            if (x86_memory.guest_memory) |gmem| {
                if (platform.is_native) {
                    // Native WASM-mode test host: the pointer may be a
                    // raw_alloc block translated by the caller; raw_free
                    // handles both guest and native blocks.
                    @import("shared.zig").raw_free(@ptrFromInt(trace.addr(@as(usize, str))));
                } else {
                    gmem.guestFreeSized(str, 37);
                }
            } else {
                @import("shared.zig").raw_free(@ptrFromInt(trace.addr(@as(usize, str))));
            }
        }
    }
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
