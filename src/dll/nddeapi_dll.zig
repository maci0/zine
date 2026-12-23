//! NDDEAPI.dll export definitions

const nddeapi = @import("win32").nddeapi;

comptime {
    _ = @import("dll_common.zig");

    for (nddeapi.functions) |function| {
        @export(nddeapi.stub(function.argc), .{ .name = function.name ++ "W" });
    }
}
