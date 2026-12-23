//! COMDLG32.dll registration.

const env = @import("../loader/env.zig");
const stub_args = @import("shared.zig").stub_args;
const stubs = @import("comdlg32/dialogs.zig");

/// Every export by name, shared with the standalone DLL.
pub const exports = .{
    .{ "GetOpenFileNameA", &stubs.GetOpenFileNameA },
    .{ "GetSaveFileNameA", &stubs.GetSaveFileNameA },
    .{ "GetOpenFileNameW", &stubs.GetOpenFileNameW },
    .{ "GetSaveFileNameW", &stubs.GetSaveFileNameW },
    .{ "ChooseColorA", &stubs.ChooseColorA },
    .{ "ChooseFontA", &stubs.ChooseFontA },
    .{ "PrintDlgA", &stubs.PrintDlgA },
    .{ "CommDlgExtendedError", stub_args(0) },
    .{ "PageSetupDlgA", &stubs.PageSetupDlgA },
    .{ "FindTextA", &stubs.FindTextA },
    .{ "ReplaceTextA", &stubs.ReplaceTextA },
    // --- Unicode (W) COMDLG32 stubs ---
    .{ "PrintDlgW", &stubs.PrintDlgW },
    .{ "ChooseColorW", &stubs.ChooseColorA },
    .{ "ChooseFontW", &stubs.ChooseFontW },
    .{ "PageSetupDlgW", &stubs.PageSetupDlgW },
    .{ "FindTextW", stub_args(1) },
    .{ "ReplaceTextW", stub_args(1) },
};

/// Registers COMDLG32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("comdlg32.dll", exports);
}
