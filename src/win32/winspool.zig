//! WINSPOOL.drv registration.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const kernel32 = @import("kernel32.zig");

/// Registers WINSPOOL.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "WINSPOOL.DRV";
    try environment.addBuiltinExportComptime(m, "OpenPrinterA", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "ClosePrinter", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "StartDocPrinterA", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "EndDocPrinter", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "StartPagePrinter", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "EndPagePrinter", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "WritePrinter", stub_WritePrinter);
    try environment.addBuiltinExportComptime(m, "EnumPrintersA", stub_EnumPrintersA);
    try environment.addBuiltinExportComptime(m, "DocumentPropertiesA", kernel32.stub_args6);
    try environment.addBuiltinExportComptime(m, "OpenPrinterW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "GetPrinterDriverW", kernel32.stub_args6);
}

pub fn stub_WritePrinter(hPrinter: usize, pBuf: usize, cbBuf: u32, pcWritten: usize) callconv(w32cc.WINAPI) i32 {
    _ = hPrinter;
    _ = pBuf;
    if (pcWritten != 0) @as(*u32, @ptrFromInt(pcWritten)).* = cbBuf;
    return 1;
}
pub fn stub_EnumPrintersA(_: u32, _: usize, _: u32, _: usize, _: u32, pcbNeeded: usize, pcReturned: usize) callconv(w32cc.WINAPI) i32 {
    if (pcbNeeded != 0) @as(*u32, @ptrFromInt(pcbNeeded)).* = 0;
    if (pcReturned != 0) @as(*u32, @ptrFromInt(pcReturned)).* = 0;
    return 1; // success with 0 printers
}
