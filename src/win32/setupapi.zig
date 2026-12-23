//! SETUPAPI.dll registration.

const env = @import("../loader/env.zig");
const shared = @import("shared.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    // INVALID_HANDLE_VALUE: no device information set.
    .{ "SetupDiGetClassDevsA", shared.failing(4, 0xFFFFFFFF) },
    .{ "SetupDiGetClassDevsW", shared.failing(4, 0xFFFFFFFF) },
    .{ "SetupDiEnumDeviceInfo", shared.stub_args(3) },
    .{ "SetupDiGetDeviceRegistryPropertyA", shared.stub_args(7) },
    .{ "SetupDiGetDeviceRegistryPropertyW", shared.stub_args(7) },
    .{ "SetupDiDestroyDeviceInfoList", shared.stub_args(1) },
    .{ "SetupDiEnumDeviceInterfaces", shared.stub_args(5) },
    .{ "SetupDiGetDeviceInterfaceDetailA", shared.stub_args(6) },
};

/// Registers setupapi.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("setupapi.dll", exports);
}
