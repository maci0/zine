//! IMM32.dll export definitions

const imm32 = @import("win32").imm32;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(&imm32.stub_ImmGetContext, .{ .name = "ImmGetContext" });
    @export(&imm32.stub_ImmReleaseContext, .{ .name = "ImmReleaseContext" });
    @export(&imm32.stub_ImmGetCompositionStringW, .{ .name = "ImmGetCompositionStringW" });
    @export(&imm32.stub_ImmSetCompositionWindow, .{ .name = "ImmSetCompositionWindow" });
    @export(&imm32.stub_ImmSetCompositionFontA, .{ .name = "ImmSetCompositionFontA" });
    @export(&imm32.stub_ImmGetVirtualKey, .{ .name = "ImmGetVirtualKey" });
    @export(stub_args(2), .{ .name = "ImmGetCompositionWindow" });
    @export(stub_args(2), .{ .name = "ImmAssociateContext" });
    @export(stub_args(4), .{ .name = "ImmNotifyIME" });
}
