# `comctl32.dll` API coverage

- Registration module: `src/win32/comctl32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/comctl32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 39 (Full: 6, Partial: 10, Stub / No-op: 23, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `InitCommonControls` | stdcall | Stub | `src/win32/comctl32.zig:11` (`stub_args(0)`) |
| `InitCommonControlsEx` | stdcall | Stub | `src/win32/comctl32.zig:12` (`answering(1, 1, .{})`) |
| `ImageList_Create` | stdcall | Fully implemented | `src/win32/comctl32/controls.zig:57` (`stubs.ImageList_Create`) |
| `ImageList_Destroy` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:88` (`stubs.stub_ImageList_Destroy`) |
| `ImageList_Add` | stdcall | Fully implemented | `src/win32/comctl32/controls.zig:183` (`stubs.stub_ImageList_Add`) |
| `ImageList_ReplaceIcon` | stdcall | Fully implemented | `src/win32/comctl32/controls.zig:198` (`stubs.stub_ImageList_ReplaceIcon`) |
| `ImageList_GetImageCount` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:215` (`stubs.stub_ImageList_GetImageCount`) |
| `ImageList_SetBkColor` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:226` (`stubs.stub_ImageList_SetBkColor`) |
| `ImageList_GetBkColor` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:234` (`stubs.stub_ImageList_GetBkColor`) |
| `ord.MakeDragList` | stdcall | Stub | `src/win32/comctl32.zig:51` (`stub_args(1)`) |
| `ord.LBItemFromPt` | stdcall | Stub | `src/win32/comctl32.zig:52` (`stub_args(4)`) |
| `ord.DrawInsert` | stdcall | Stub | `src/win32/comctl32.zig:53` (`stub_args(3)`) |
| `ord.InitCommonControls` | stdcall | Stub | `src/win32/comctl32.zig:54` (`stub_args(0)`) |
| `_TrackMouseEvent` | stdcall | Stub | `src/win32/comctl32.zig:20` (`answering(1, 1, .{})`) |
| `CreateUpDownControl` | stdcall | Fully implemented | `src/win32/user32/spin.zig:195` (`@import("user32/spin.zig").CreateUpDownControl`) |
| `CreateStatusWindowA` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:252` (`stubs.CreateStatusWindowA`) |
| `CreateStatusWindowW` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:258` (`stubs.CreateStatusWindowW`) |
| `ord.CreateStatusWindowA` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:252` (`stubs.CreateStatusWindowA`) |
| `CreateToolbarEx` | stdcall | Stub | `src/win32/comctl32.zig:24` (`stub_args(13)`) |
| `ImageList_LoadImageW` | stdcall | Stub | `src/win32/comctl32.zig:25` (`stub_args(7)`) |
| `ImageList_SetIconSize` | stdcall | Stub | `src/win32/comctl32.zig:26` (`stub_args(3)`) |
| `ImageList_Remove` | stdcall | Stub | `src/win32/comctl32.zig:27` (`stub_args(2)`) |
| `ord.CreateMappedBitmap` | stdcall | Partially implemented | `src/win32/user32/resource.zig:342` (`@import("user32/resource.zig").CreateMappedBitmap`) |
| `ImageList_AddMasked` | stdcall | Fully implemented | `src/win32/comctl32/controls.zig:190` (`stubs.addMasked`) |
| `ImageList_GetDragImage` | stdcall | Stub | `src/win32/comctl32.zig:30` (`stub_args(2)`) |
| `ImageList_DragShowNolock` | stdcall | Stub | `src/win32/comctl32.zig:31` (`stub_args(1)`) |
| `ImageList_SetDragCursorImage` | stdcall | Stub | `src/win32/comctl32.zig:32` (`stub_args(4)`) |
| `ImageList_DragMove` | stdcall | Stub | `src/win32/comctl32.zig:33` (`stub_args(2)`) |
| `ImageList_DragLeave` | stdcall | Stub | `src/win32/comctl32.zig:34` (`stub_args(1)`) |
| `ImageList_DragEnter` | stdcall | Stub | `src/win32/comctl32.zig:35` (`stub_args(3)`) |
| `ImageList_EndDrag` | stdcall | Stub | `src/win32/comctl32.zig:36` (`stub_args(0)`) |
| `ImageList_BeginDrag` | stdcall | Stub | `src/win32/comctl32.zig:37` (`stub_args(4)`) |
| `ImageList_GetImageInfo` | stdcall | Stub | `src/win32/comctl32.zig:38` (`stub_args(3)`) |
| `ImageList_GetIconSize` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:241` (`stubs.ImageList_GetIconSize`) |
| `ImageList_GetIcon` | stdcall | Stub | `src/win32/comctl32.zig:40` (`stub_args(3)`) |
| `ImageList_DrawEx` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:175` (`stubs.ImageList_DrawEx`) |
| `ImageList_Replace` | stdcall | Stub | `src/win32/comctl32.zig:42` (`stub_args(4)`) |
| `ImageList_Draw` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:170` (`stubs.ImageList_Draw`) |
| `ord.CreateUpDownControl` | stdcall | Fully implemented | `src/win32/user32/spin.zig:195` (`@import("user32/spin.zig").CreateUpDownControl`) |
