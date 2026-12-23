//! What the DirectX and multimedia stubs share: no-op COM methods for vtable
//! slots zine does not implement, and calls back into the guest.

const std = @import("std");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const platform = @import("../platform.zig");
const shared = @import("shared.zig");
const x86_memory = @import("../x86/memory.zig");
const x86_thunks = @import("../x86/thunks.zig");
const is_test = @import("builtin").is_test;

/// Call the 32-bit guest function `target` with the tuple `args` as stdcall
/// dwords and return its EAX. An integer passes as it is. A pointer passes the
/// address of a copy the guest can read, valid during the call: host stacks and
/// constants can lie above 4 GiB or outside guest memory.
/// Returns 0 without calling when there is no memory for the copies.
pub fn callGuest(target: usize, args: anytype) u32 {
    var dwords: [args.len]u32 = undefined;
    var copies: [args.len]?*anyopaque = @splat(null);
    defer for (copies) |copy| if (copy) |memory| shared.raw_free(memory);
    inline for (args, 0..) |arg, i| {
        if (@typeInfo(@TypeOf(arg)) == .pointer) {
            const bytes = std.mem.asBytes(arg);
            const memory = shared.raw_alloc(bytes.len) orelse return 0;
            copies[i] = memory;
            @memcpy(@as([*]u8, @ptrCast(memory))[0..bytes.len], bytes);
            dwords[i] = @intCast(x86_memory.hostToGuest(@intFromPtr(memory)));
        } else dwords[i] = @intCast(arg);
    }
    if (comptime platform.is_x86) return x86_thunks.callNativeByArity(target, args.len * 4, dwords ++ @as([16 - args.len]u32, @splat(0)));
    if (comptime platform.is_x86_64) return @import("../x86/compat_thunks.zig").callCompat32Args(@intCast(target), &dwords);
    return interpretGuest(@intCast(target), &dwords);
}

fn interpretGuest(target: u32, args: []const u32) u32 {
    const gmem = x86_memory.guest_memory orelse return 0;
    // A stack of its own per call: a callback may enumerate in turn.
    const stack_size = 64 * 1024;
    const stack = gmem.guestAlloc(stack_size);
    if (stack == 0) return 0;
    defer gmem.guestFreeSized(stack, stack_size);
    var cpu = @import("../x86/cpu.zig").Cpu{};
    cpu.memory = gmem.*;
    cpu.fs_base = @intCast(@import("../teb_layout.zig").tebBaseAddr());
    // The return address is a HLT at the bottom of the stack.
    cpu.memory.write8(stack, 0xF4);
    cpu.esp = stack + stack_size - 16;
    var i = args.len;
    while (i > 0) {
        i -= 1;
        cpu.push32(args[i]);
    }
    cpu.push32(stack);
    cpu.eip = target;
    @import("../x86/execute.zig").run(&cpu);
    return cpu.eax;
}

/// Vtable entry for a method of `argc` stdcall arguments (`this` included) that
/// ignores them and returns 0 (S_OK). The callee pops the arguments, so `argc`
/// is ABI: see docs/DX_VTABLES.md. `message` is traced on every call when given.
pub fn noop(comptime argc: usize, comptime message: ?[]const u8) u32 {
    return stub(argc, 0, message);
}

/// The same for a method that answers `hresult`, so a caller does not read an
/// output the stub left unset.
pub fn failing(comptime argc: usize, comptime hresult: u32) u32 {
    return stub(argc, hresult, null);
}

fn stub(comptime argc: usize, comptime result: u32, comptime message: ?[]const u8) u32 {
    return method(@field(Answering(result, message), std.fmt.comptimePrint("{d}", .{argc})));
}

/// Functions named after their number of stdcall arguments, which ignore them and
/// return `result`.
pub fn Answering(comptime result: u32, comptime message: ?[]const u8) type {
    return struct {
        inline fn ok() usize {
            if (message) |text| {
                if (trace.enable_tracing) trace.print(text ++ "\n", .{});
            }
            return result;
        }
        pub fn @"1"(_: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"2"(_: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"3"(_: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"4"(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"5"(_: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"6"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"7"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"8"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        pub fn @"9"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
    };
}

/// Memory for pixels or samples that Lock hands to the guest: like
/// `shared.raw_alloc`, and unlike a host allocator, at a 32-bit address.
pub fn allocLockable(len: usize) ?[]u8 {
    const memory: [*]u8 = @ptrCast(shared.raw_alloc(len) orelse return null);
    return memory[0..len];
}

pub const E_NOINTERFACE: u32 = 0x80004002;

/// IUnknown::QueryInterface of an object with no other interface: S_OK would
/// send the guest through a pointer nobody wrote.
pub fn noInterface(_: usize, _: usize, ppvObj: usize) callconv(w32cc.WINAPI) i32 {
    if (ppvObj != 0) @as(*align(1) u32, @ptrFromInt(ppvObj)).* = 0;
    return @bitCast(E_NOINTERFACE);
}

/// QueryInterface of an object that is all the interfaces `iids` (the first dwords)
/// and IUnknown, and no other: their slots are the same as far as each goes.
pub fn queryInterface(comptime name: []const u8, comptime iids: []const u32) u32 {
    return method(struct {
        fn func(this: *anyopaque, riid: ?*align(1) const u32, out: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
            const iid = if (riid) |guid| guid.* else 1;
            if (trace.enable_tracing) trace.print(name ++ "::QueryInterface(0x{x:0>8})\n", .{iid});
            const known = iid == 0 or std.mem.findScalar(u32, iids, iid) != null;
            out.* = if (known) this else null;
            return if (known) 0 else @bitCast(E_NOINTERFACE);
        }
    }.func);
}

/// AddRef of an object that lives as long as the process. Its Release is a `noop`,
/// as guests release in a loop until the count is 0.
pub fn addRef() u32 {
    return stub(1, 1, null);
}

/// Vtable entry of a method that has the same answer for every caller, in the
/// output pointer that is its second argument.
pub fn answering(comptime answer: u32) u32 {
    return method(struct {
        fn func(_: usize, out: ?*align(1) u32) callconv(w32cc.WINAPI) i32 {
            (out orelse return @bitCast(@as(u32, 0x80070057))).* = answer; // E_INVALIDARG
            return 0;
        }
    }.func);
}

/// IDirect3DDevice7/8::GetInfo: S_FALSE, there are no driver statistics.
pub fn getInfo(_: usize, _: u32, _: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    return 1;
}

/// IDirect3DDevice3/7/8::ValidateDevice: any state takes one pass.
pub fn validateDevice(_: usize, passes: usize) callconv(w32cc.WINAPI) i32 {
    if (passes == 0) return @bitCast(@as(u32, 0x80070057)); // E_INVALIDARG
    @as(*align(1) u32, @ptrFromInt(passes)).* = 1;
    return 0;
}

/// The vtable with `slots`, a struct literal that names the methods in their order.
/// Each takes one dword.
pub fn vtable(slots: anytype) [std.meta.fieldNames(@TypeOf(slots)).len]u32 {
    var table: [std.meta.fieldNames(@TypeOf(slots)).len]u32 = undefined;
    inline for (comptime std.meta.fieldNames(@TypeOf(slots)), &table) |name, *slot| slot.* = @field(slots, name);
    return table;
}

/// Vtable entry for `func`, whose stdcall arguments the guest passes as
/// dwords. 32-bit code cannot run x86_64 code, so there the entry is a thunk
/// from the pool the import table uses, one per function however many slots
/// share it. COM objects are not supported on hosts with guest memory.
pub fn method(comptime func: anytype) u32 {
    if (comptime platform.uses_guest_memory) return @truncate(@intFromPtr(&func));
    const param_bytes = @typeInfo(@TypeOf(func)).@"fn".param_types.len * 4;
    const address = @import("../x86/compat_abi.zig").nativeAddress(func);
    if (comptime !platform.is_x86_64) {
        x86_thunks.registerNativeImport(address, "COM", "method", param_bytes);
        return @intCast(address);
    }
    const entry = struct {
        const target = func;
        var thunk: u32 = 0;
    };
    // The unit tests also reset the thunk table under the cached entry.
    if (is_test and entry.thunk != 0) {
        const current = thunkAt(entry.thunk);
        if (current == null or current.?.native_addr != address) entry.thunk = 0;
    }
    if (entry.thunk == 0) {
        const compat_thunks = @import("../x86/compat_thunks.zig");
        // The unit tests register stubs without main's startup.
        if (is_test and compat_thunks.getPoolRange() == null) compat_thunks.init() catch @panic("compat thunk pool");
        entry.thunk = compat_thunks.allocThunk(x86_thunks.registerNativeThunk("COM method", address, param_bytes, .stdcall)) orelse
            @panic("no compat thunk for a COM method");
    }
    return entry.thunk;
}

/// The thunk whose `CD FE <id>` code lies at `slot`.
fn thunkAt(slot: u32) ?*const x86_thunks.ThunkEntry {
    const code: *const [6]u8 = @ptrFromInt(slot);
    std.debug.assert(code[0] == 0xCD and code[1] == 0xFE);
    return x86_thunks.getEntry(std.mem.readInt(u32, code[2..], .little));
}

/// Test helper: `table` has one dword slot per digit of `arity`, the SDK's
/// argument count (`this` included) of the method at that index.
pub fn expectArity(comptime arity: []const u8, table: anytype) !void {
    const slots: []const u32 = @ptrCast(table);
    try std.testing.expectEqual(arity.len, slots.len);
    if (comptime !platform.is_x86_64) return;
    for (slots, arity, 0..) |slot, digit, index| {
        const thunk = thunkAt(slot).?;
        if (thunk.native_param_bytes != (digit - '0') * 4) {
            std.debug.print("slot {d}: {d} bytes, SDK {c} arguments\n", .{ index, thunk.native_param_bytes, digit });
            return error.TestUnexpectedResult;
        }
    }
}
