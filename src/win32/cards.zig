//! CARDS.dll registration.

const env = @import("../loader/env.zig");
const stub_args = @import("shared.zig").stub_args;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "cdtInit", stub_args(2) },
    .{ "cdtTerm", stub_args(0) },
    .{ "cdtDraw", stub_args(6) },
    .{ "cdtDrawExt", stub_args(8) },
    .{ "cdtAnimate", stub_args(4) },
};

/// Registers CARDS.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("CARDS.dll", exports);
}
