//! NTDLL.dll export definitions

const ntdll = @import("win32").ntdll;

comptime {
    _ = @import("dll_common.zig");
    for (ntdll.exports ++ ntdll.cdecl_exports) |e| @export(e[1], .{ .name = e[0] });
}
