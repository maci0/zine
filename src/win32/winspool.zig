//! WINSPOOL.drv registration.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("calling_convention.zig");

/// Registers WINSPOOL.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "WINSPOOL.DRV";
    try environment.addBuiltinExportComptime(m, "OpenPrinterA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "ClosePrinter", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "StartDocPrinterA", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "EndDocPrinter", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "StartPagePrinter", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "EndPagePrinter", stub_ret0_1);
    try environment.addBuiltinExportComptime(m, "WritePrinter", stub_WritePrinter);
    try environment.addBuiltinExportComptime(m, "EnumPrintersA", stub_EnumPrintersA);
    try environment.addBuiltinExportComptime(m, "DocumentPropertiesA", stub_ret0_6);
    try environment.addBuiltinExportComptime(m, "OpenPrinterW", stub_ret0_3);
    try environment.addBuiltinExportComptime(m, "GetPrinterDriverW", stub_ret0_6);
}

fn stub_ret0_1(_: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}
fn stub_ret0_3(_: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}
fn stub_ret0_6(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}
fn stub_WritePrinter(_: usize, _: usize, cbBuf: u32, pcWritten: usize) callconv(w32cc.WINAPI) i32 {
    if (pcWritten != 0) @as(*u32, @ptrFromInt(pcWritten)).* = cbBuf;
    return 1;
}
fn stub_EnumPrintersA(_: u32, _: usize, _: u32, _: usize, _: u32, pcbNeeded: usize, pcReturned: usize) callconv(w32cc.WINAPI) i32 {
    if (pcbNeeded != 0) @as(*u32, @ptrFromInt(pcbNeeded)).* = 0;
    if (pcReturned != 0) @as(*u32, @ptrFromInt(pcReturned)).* = 0;
    return 1; // success with 0 printers
}
