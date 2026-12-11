//! VDMDBG.dll export definitions

const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(2), .{ .name = "VDMTerminateTaskWOW" });
    @export(stub_args(3), .{ .name = "VDMEnumTaskWOWEx" });
}
