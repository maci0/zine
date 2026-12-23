//! NDDEAPI.dll export definitions

const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    for (@import("win32").nddeapi.functions) |function| {
        @export(stub_args(function.argc), .{ .name = function.name ++ "W" });
    }
}
