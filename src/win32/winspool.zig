//! WINSPOOL.drv registration. There are no printers: OpenPrinter fails, and so does every call that needs its handle.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const stub_args = @import("shared.zig").stub_args;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "OpenPrinterA", stub_args(3) },
    .{ "ClosePrinter", stub_args(1) },
    .{ "StartDocPrinterA", stub_args(3) },
    .{ "EndDocPrinter", stub_args(1) },
    .{ "StartPagePrinter", stub_args(1) },
    .{ "EndPagePrinter", stub_args(1) },
    .{ "WritePrinter", stub_args(4) },
    .{ "EnumPrintersA", &stub_EnumPrintersA },
    .{ "DocumentPropertiesA", stub_args(6) },
    .{ "OpenPrinterW", stub_args(3) },
    .{ "GetPrinterDriverW", stub_args(6) },
};

/// Registers WINSPOOL.drv functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("WINSPOOL.DRV", exports);
}

pub fn stub_EnumPrintersA(_: u32, _: usize, _: u32, _: usize, _: u32, pcbNeeded: usize, pcReturned: usize) callconv(w32cc.WINAPI) i32 {
    if (pcbNeeded != 0) trace.writeGuestPtr(pcbNeeded, 0);
    if (pcReturned != 0) trace.writeGuestPtr(pcReturned, 0);
    return 1; // success with 0 printers
}
