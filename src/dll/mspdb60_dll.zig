//! MSPDB60.dll export definitions
//! PDB (Program Database) stubs for CL.EXE / C1.DLL compatibility.

const exports = @import("win32").mspdb60.exports;

comptime {
    _ = @import("dll_common.zig");
    for (exports) |e| @export(&e[1], .{ .name = e[0] });
}
