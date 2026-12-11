//! CARDS.dll export definitions

const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(0), .{ .name = "cdtTerm" });
    @export(stub_args(2), .{ .name = "cdtInit" });
    @export(stub_args(4), .{ .name = "cdtAnimate" });
    @export(stub_args(6), .{ .name = "cdtDraw" });
    @export(stub_args(8), .{ .name = "cdtDrawExt" });
}
