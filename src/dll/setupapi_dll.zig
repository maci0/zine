//! SETUPAPI.dll export definitions

const setupapi = @import("win32").setupapi;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(&setupapi.stubInvalidHandle4, .{ .name = "SetupDiGetClassDevsA" });
    @export(&setupapi.stubInvalidHandle4, .{ .name = "SetupDiGetClassDevsW" });
    @export(stub_args(3), .{ .name = "SetupDiEnumDeviceInfo" });
    @export(stub_args(7), .{ .name = "SetupDiGetDeviceRegistryPropertyA" });
    @export(stub_args(7), .{ .name = "SetupDiGetDeviceRegistryPropertyW" });
    @export(stub_args(1), .{ .name = "SetupDiDestroyDeviceInfoList" });
    @export(stub_args(5), .{ .name = "SetupDiEnumDeviceInterfaces" });
    @export(stub_args(6), .{ .name = "SetupDiGetDeviceInterfaceDetailA" });
}
