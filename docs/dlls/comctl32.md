# `comctl32.dll` API Coverage

- **Registration module:** `src/win32/comctl32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/comctl32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 38 (Full: 0, Partial: 8, Stub / No-op: 30, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `InitCommonControls` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:28` (`stubs.stub_InitCommonControls`) |
| `InitCommonControlsEx` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:34` (`stubs.stub_InitCommonControlsEx`) |
| `ImageList_Create` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:42` (`stubs.ImageList_Create`) |
| `ImageList_Destroy` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:63` (`stubs.stub_ImageList_Destroy`) |
| `ImageList_Add` | stdcall | Stub | `src/win32/comctl32/controls.zig:73` (`stubs.stub_ImageList_Add`) |
| `ImageList_ReplaceIcon` | stdcall | Stub | `src/win32/comctl32/controls.zig:87` (`stubs.stub_ImageList_ReplaceIcon`) |
| `ImageList_GetImageCount` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:96` (`stubs.stub_ImageList_GetImageCount`) |
| `ImageList_SetBkColor` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:105` (`stubs.stub_ImageList_SetBkColor`) |
| `ImageList_GetBkColor` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:113` (`stubs.stub_ImageList_GetBkColor`) |
| `ord.TrackMouseEvent_13` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:121` (`stubs.stub_TrackMouseEvent`) |
| `ord.CreateUpDownControl_14` | stdcall | Stub | `src/win32/comctl32/controls.zig:129` (`stubs.stub_CreateUpDownControl`) |
| `ord.CreateStatusWindowA_15` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:150` (`stubs.CreateStatusWindowA`) |
| `ord.InitCommonControls` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:34` (`stubs.stub_InitCommonControlsEx`) |
| `_TrackMouseEvent` | stdcall | No-op fallback | `src/win32/comctl32/controls.zig:121` (`stubs.stub_TrackMouseEvent`) |
| `CreateUpDownControl` | stdcall | Stub | `src/win32/comctl32/controls.zig:129` (`stubs.stub_CreateUpDownControl`) |
| `CreateStatusWindowA` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:150` (`stubs.CreateStatusWindowA`) |
| `CreateStatusWindowW` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:150` (`stubs.CreateStatusWindowA`) |
| `ord.CreateStatusWindowA` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:150` (`stubs.CreateStatusWindowA`) |
| `CreateToolbarEx` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args10`) |
| `ImageList_LoadImageW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args7`) |
| `ImageList_SetIconSize` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ImageList_Remove` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ord.CreateMappedBitmap` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `ImageList_AddMasked` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ImageList_GetDragImage` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ImageList_DragShowNolock` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `ImageList_SetDragCursorImage` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `ImageList_DragMove` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ImageList_DragLeave` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `ImageList_DragEnter` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ImageList_EndDrag` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `ImageList_BeginDrag` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `ImageList_GetImageInfo` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ImageList_GetIconSize` | stdcall | Partially implemented | `src/win32/comctl32/controls.zig:172` (`stubs.ImageList_GetIconSize`) |
| `ImageList_GetIcon` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ImageList_DrawEx` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args9`) |
| `ImageList_Replace` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ImageList_Draw` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
