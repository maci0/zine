//! MAG_HOOK.dll export definitions

const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(1), .{ .name = "_InstallEventHook@4" });
    @export(stub_args(2), .{ .name = "_FakeCursorMove@8" });
    @export(stub_args(2), .{ .name = "_SetZoomRect@8" });
}
