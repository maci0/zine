//! WINSPOOL.DRV export definitions

const w32cc = @import("win32").calling_convention;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(3), .{ .name = "OpenPrinterA" });
    @export(stub_args(1), .{ .name = "ClosePrinter" });
    @export(stub_args(3), .{ .name = "StartDocPrinterA" });
    @export(stub_args(1), .{ .name = "EndDocPrinter" });
    @export(stub_args(1), .{ .name = "StartPagePrinter" });
    @export(stub_args(1), .{ .name = "EndPagePrinter" });
    @export(&stub_WritePrinter, .{ .name = "WritePrinter" });
    @export(&stub_EnumPrintersA, .{ .name = "EnumPrintersA" });
    @export(stub_args(6), .{ .name = "DocumentPropertiesA" });
    @export(stub_args(3), .{ .name = "OpenPrinterW" });
    @export(stub_args(6), .{ .name = "GetPrinterDriverW" });
}

fn stub_WritePrinter(hPrinter: usize, pBuf: usize, cbBuf: u32, pcWritten: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ hPrinter, pBuf };
    if (pcWritten != 0) @as(*u32, @ptrFromInt(pcWritten)).* = cbBuf;
    return 1;
}
fn stub_EnumPrintersA(Flags: u32, Name: usize, Level: u32, pPrinterEnum: usize, cbBuf: u32, pcbNeeded: usize, pcReturned: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ Flags, Name, Level, pPrinterEnum, cbBuf };
    if (pcbNeeded != 0) @as(*u32, @ptrFromInt(pcbNeeded)).* = 0;
    if (pcReturned != 0) @as(*u32, @ptrFromInt(pcReturned)).* = 0;
    return 1;
}
