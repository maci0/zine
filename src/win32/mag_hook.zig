//! Magnification hook registration.

const env = @import("../loader/env.zig");
const stub_args = @import("shared.zig").stub_args;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "_FakeCursorMove@8", stub_args(2) },
    .{ "_SetZoomRect@8", stub_args(2) },
    .{ "_InstallEventHook@4", stub_args(1) },
};

/// Registers MAG_HOOK.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("MAG_HOOK.dll", exports);
}
