//! NDDEAPI.dll export definitions

const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(3), .{ .name = "NDdeShareAddW" });
    @export(stub_args(2), .{ .name = "NDdeShareDelW" });
    @export(stub_args(5), .{ .name = "NDdeShareGetInfoW" });
    @export(stub_args(4), .{ .name = "NDdeShareSetInfoW" });
    @export(stub_args(4), .{ .name = "NDdeShareEnumW" });
    @export(stub_args(4), .{ .name = "NDdeGetShareSecurityW" });
    @export(stub_args(4), .{ .name = "NDdeSetShareSecurityW" });
    @export(stub_args(3), .{ .name = "NDdeSetTrustedShareW" });
    @export(stub_args(4), .{ .name = "NDdeGetTrustedShareW" });
    @export(stub_args(3), .{ .name = "NDdeGetErrorStringW" });
    @export(stub_args(1), .{ .name = "NDdeIsValidShareNameW" });
    @export(stub_args(1), .{ .name = "NDdeIsValidAppTopicListW" });
    @export(stub_args(4), .{ .name = "NDdeTrustedShareEnumW" });
}
