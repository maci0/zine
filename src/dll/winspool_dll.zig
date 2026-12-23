//! WINSPOOL.DRV export definitions

const winspool = @import("win32").winspool;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(stub_args(3), .{ .name = "OpenPrinterA" });
    @export(stub_args(1), .{ .name = "ClosePrinter" });
    @export(stub_args(3), .{ .name = "StartDocPrinterA" });
    @export(stub_args(1), .{ .name = "EndDocPrinter" });
    @export(stub_args(1), .{ .name = "StartPagePrinter" });
    @export(stub_args(1), .{ .name = "EndPagePrinter" });
    @export(&winspool.stub_WritePrinter, .{ .name = "WritePrinter" });
    @export(&winspool.stub_EnumPrintersA, .{ .name = "EnumPrintersA" });
    @export(stub_args(6), .{ .name = "DocumentPropertiesA" });
    @export(stub_args(3), .{ .name = "OpenPrinterW" });
    @export(stub_args(6), .{ .name = "GetPrinterDriverW" });
}
