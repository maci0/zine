//! MFC42.dll export definitions

comptime {
    _ = @import("dll_common.zig");

    // MFC42 uses ordinal-only exports. Export a generic stub for common ordinals.
    @export(@import("win32").shared.stub_args(0), .{ .name = "MFC42_stub" });
}
