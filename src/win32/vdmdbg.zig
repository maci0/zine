//! VDMDBG.dll registration.

const env = @import("../loader/env.zig");
const stub_args = @import("shared.zig").stub_args;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "VDMTerminateTaskWOW", stub_args(2) },
    .{ "VDMEnumTaskWOWEx", stub_args(3) },
};

/// Registers VDMDBG.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("VDMDBG.dll", exports);
}
