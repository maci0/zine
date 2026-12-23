//! OLEAUT32.dll export definitions

const exports = @import("win32").oleaut32.exports;

comptime {
    _ = @import("dll_common.zig");
    for (exports) |e| @export(e[1], .{ .name = e[0] });
}
