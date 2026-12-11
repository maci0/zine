//! SETUPAPI.dll export definitions

const w32cc = @import("win32").calling_convention;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(&stubInvalidHandle4, .{ .name = "SetupDiGetClassDevsA" });
    @export(&stubInvalidHandle4, .{ .name = "SetupDiGetClassDevsW" });
    @export(stub_args(3), .{ .name = "SetupDiEnumDeviceInfo" });
    @export(stub_args(6), .{ .name = "SetupDiGetDeviceRegistryPropertyA" });
    @export(stub_args(6), .{ .name = "SetupDiGetDeviceRegistryPropertyW" });
    @export(stub_args(1), .{ .name = "SetupDiDestroyDeviceInfoList" });
    @export(stub_args(5), .{ .name = "SetupDiEnumDeviceInterfaces" });
    @export(stub_args(6), .{ .name = "SetupDiGetDeviceInterfaceDetailA" });
}

fn stubInvalidHandle4(a: usize, b: usize, c: usize, d: usize) callconv(w32cc.WINAPI) usize {
    _ = .{ a, b, c, d };
    return 0xFFFFFFFF;
}
