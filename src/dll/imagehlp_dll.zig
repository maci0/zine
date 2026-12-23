//! IMAGEHLP.dll export definitions

const exports = @import("win32").imagehlp.exports;

comptime {
    _ = @import("dll_common.zig");
    for (exports) |e| @export(e[1], .{ .name = e[0] });
}
