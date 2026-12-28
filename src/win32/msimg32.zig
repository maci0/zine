//! MSIMG32.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const drawing = @import("gdi32/drawing.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "AlphaBlend", &drawing.AlphaBlend },
    .{ "GradientFill", &drawing.GradientFill },
    .{ "TransparentBlt", &drawing.TransparentBlt },
};

/// Registers MSIMG32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("MSIMG32.dll", exports);
}

test "GDI32 has the functions of MSIMG32 under its own names" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    try @import("gdi32.zig").register(&environment);
    inline for (.{ .{ "AlphaBlend", "GdiAlphaBlend" }, .{ "GradientFill", "GdiGradientFill" }, .{ "TransparentBlt", "GdiTransparentBlt" } }) |names| {
        try std.testing.expectEqual(environment.resolveExport("MSIMG32.dll", names[0]).?.param_bytes, environment.resolveExport("GDI32.dll", names[1]).?.param_bytes);
    }
}
