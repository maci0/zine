//! ICMP.dll export definitions

const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(0), .{ .name = "IcmpCreateFile" });
    @export(stub_args(1), .{ .name = "IcmpCloseHandle" });
    @export(stub_args(8), .{ .name = "IcmpSendEcho2" });
}
