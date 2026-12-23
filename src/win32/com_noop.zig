//! No-op COM methods for vtable slots zine does not implement.

const std = @import("std");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const comPtr = @import("../x86/thunks.zig").comPtr;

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
    const by_argc = struct {
        inline fn ok() usize {
            if (message) |text| {
                if (trace.enable_tracing) trace.print(text ++ "\n", .{});
            }
            return result;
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
