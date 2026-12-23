//! ICMP.dll registration.

const env = @import("../loader/env.zig");
const shared = @import("shared.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "IcmpCreateFile", shared.failing(0, 0xFFFFFFFF) }, // INVALID_HANDLE_VALUE
    .{ "IcmpSendEcho2", shared.stub_args(8) },
    .{ "IcmpCloseHandle", shared.stub_args(1) },
};

/// Registers ICMP.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("ICMP.dll", exports);
}
