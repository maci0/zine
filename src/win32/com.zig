//! What the DirectX and multimedia stubs share: no-op COM methods for vtable
//! slots zine does not implement, and calls back into the guest.

const std = @import("std");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const platform = @import("../platform.zig");
const shared = @import("shared.zig");
const x86_memory = @import("../x86/memory.zig");
const x86_thunks = @import("../x86/thunks.zig");
const comPtr = x86_thunks.comPtr;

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
    const by_argc = struct {
        inline fn ok() usize {
            if (message) |text| {
                if (trace.enable_tracing) trace.print(text ++ "\n", .{});
            }
            return 0;
        }
        fn @"1"(_: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"2"(_: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"3"(_: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"4"(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"5"(_: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"6"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"7"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"8"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
        fn @"9"(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
            return ok();
        }
    };
    return comPtr(@field(by_argc, std.fmt.comptimePrint("{d}", .{argc})), "noop");
}
