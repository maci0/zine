//! MFC42.dll registration.

const env = @import("../loader/env.zig");
const ordStr = @import("ordinals.zig").ordStr;
const stub_args = @import("shared.zig").stub_args;

/// The exports a guest may import; MFC42 has them by ordinal only.
const ordinals = .{
    500,  533,  536,  537,  540,  772,  798,  800,  823,  825,  858,  859,  860,  922,
    924,  964,  1265, 1997, 2606, 2808, 2915, 2917, 3176, 3180, 3183, 3318, 3511, 3724,
    4182, 5194, 5448, 5465, 5466, 5572, 5710, 5778, 5860, 6010, 6317, 6392, 6407,
};

/// Registers MFC42.dll functions with the environment. They return 0 and leave
/// their stdcall arguments on the stack.
/// Implementation status: Stub
pub fn register(environment: *env.Environment) !void {
    inline for (ordinals) |ordinal| try environment.addBuiltinExportComptime("MFC42.DLL", ordStr(ordinal), stub_args(0));
}
