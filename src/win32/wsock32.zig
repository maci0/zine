//! WSOCK32.dll registration.

const env = @import("../loader/env.zig");

/// Registers WSOCK32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try @import("ws2_32.zig").registerSockets(environment, "WSOCK32.dll", @import("ordinals.zig").WSOCK32);
}
