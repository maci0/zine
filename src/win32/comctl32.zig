//! COMCTL32.dll registration.

const env = @import("../loader/env.zig");
const answering = @import("shared.zig").answering;
const stub_args = @import("shared.zig").stub_args;
const ord = @import("ordinals.zig").COMCTL32;
const stubs = @import("comctl32/controls.zig");

/// Every export by name, shared with the standalone DLL.
pub const exports = .{
    .{ "InitCommonControls", stub_args(0) },
    .{ "InitCommonControlsEx", answering(1, 1, .{}) },
    .{ "ImageList_Create", &stubs.ImageList_Create },
    .{ "ImageList_Destroy", &stubs.stub_ImageList_Destroy },
    .{ "ImageList_Add", &stubs.stub_ImageList_Add },
    .{ "ImageList_ReplaceIcon", &stubs.stub_ImageList_ReplaceIcon },
    .{ "ImageList_GetImageCount", &stubs.stub_ImageList_GetImageCount },
    .{ "ImageList_SetBkColor", &stubs.stub_ImageList_SetBkColor },
    .{ "ImageList_GetBkColor", &stubs.stub_ImageList_GetBkColor },
    .{ "_TrackMouseEvent", answering(1, 1, .{}) },
    .{ "CreateUpDownControl", stub_args(12) },
    .{ "CreateStatusWindowA", &stubs.CreateStatusWindowA },
    .{ "CreateStatusWindowW", &stubs.CreateStatusWindowW },
    .{ "CreateToolbarEx", stub_args(13) },
    .{ "ImageList_LoadImageW", stub_args(7) },
    .{ "ImageList_SetIconSize", stub_args(3) },
    .{ "ImageList_Remove", stub_args(2) },
    .{ "ImageList_AddMasked", &stubs.stub_ImageList_Add },
    // --- hgb.exe COMCTL32 stubs (ImageList drag) ---
    .{ "ImageList_GetDragImage", stub_args(2) },
    .{ "ImageList_DragShowNolock", stub_args(1) },
    .{ "ImageList_SetDragCursorImage", stub_args(4) },
    .{ "ImageList_DragMove", stub_args(2) },
    .{ "ImageList_DragLeave", stub_args(1) },
    .{ "ImageList_DragEnter", stub_args(3) },
    .{ "ImageList_EndDrag", stub_args(0) },
    .{ "ImageList_BeginDrag", stub_args(4) },
    .{ "ImageList_GetImageInfo", stub_args(3) },
    .{ "ImageList_GetIconSize", &stubs.ImageList_GetIconSize },
    .{ "ImageList_GetIcon", stub_args(3) },
    .{ "ImageList_DrawEx", stub_args(10) },
    .{ "ImageList_Replace", stub_args(4) },
    .{ "ImageList_Draw", stub_args(6) },
};

/// Registers COMCTL32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "comctl32.dll";
    // Ordinal imports
    try environment.addBuiltinExportComptime(m, ord.MakeDragList, stub_args(1));
    try environment.addBuiltinExportComptime(m, ord.LBItemFromPt, stub_args(4)); // POINT by value takes two slots
    try environment.addBuiltinExportComptime(m, ord.DrawInsert, stub_args(3));
    try environment.addBuiltinExportComptime(m, ord.InitCommonControls, stub_args(0));
    try environment.addBuiltinExportComptime(m, ord.CreateUpDownControl, stub_args(12));
    try environment.addBuiltinExportComptime(m, ord.CreateStatusWindowA, stubs.CreateStatusWindowA);
    try environment.addBuiltinExportComptime(m, ord.CreateMappedBitmap, stub_args(5));
    try environment.addBuiltinExports(m, exports);
}
