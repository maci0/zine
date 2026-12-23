//! VERSION.dll export definitions

const version = @import("win32").version;

comptime {
    _ = @import("dll_common.zig");

    @export(&version.stub_GetFileVersionInfoSizeA, .{ .name = "GetFileVersionInfoSizeA" });
    @export(&version.stub_GetFileVersionInfoA, .{ .name = "GetFileVersionInfoA" });
    @export(&version.stub_VerQueryValueA, .{ .name = "VerQueryValueA" });
    @export(&version.stub_GetFileVersionInfoSizeW, .{ .name = "GetFileVersionInfoSizeW" });
    @export(&version.stub_GetFileVersionInfoW, .{ .name = "GetFileVersionInfoW" });
    @export(&version.stub_VerQueryValueW, .{ .name = "VerQueryValueW" });
}
