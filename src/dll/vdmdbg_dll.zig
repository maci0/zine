//! VDMDBG.dll export definitions

const exports = @import("win32").vdmdbg.exports;

comptime {
    _ = @import("dll_common.zig");
    for (exports) |e| @export(e[1], .{ .name = e[0] });
}
