# `gdi32.dll` API Coverage

- **Registration module:** `src/win32/gdi32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/gdi32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 152 (Full: 12, Partial: 62, Stub / No-op: 78, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetStockObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:24` (`object.GetStockObject`) |
| `SelectObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:38` (`object.SelectObject`) |
| `DeleteObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:88` (`object.stub_DeleteObject`) |
| `CreateSolidBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:109` (`object.CreateSolidBrush`) |
| `CreatePen` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:225` (`object.CreatePen`) |
| `CreateFontIndirectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:233` (`object.CreateFontIndirectA`) |
| `CreateCompatibleBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:258` (`object.CreateCompatibleBitmap`) |
| `CreateBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:290` (`object.stub_CreateBitmap`) |
| `CreateDIBSection` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:322` (`object.CreateDIBSection`) |
| `GetObjectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:377` (`object.GetObjectA`) |
| `GetObjectType` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:473` (`object.GetObjectType`) |
| `GetCurrentObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:488` (`object.GetCurrentObject`) |
| `LoadImageA` | stdcall | Stub | `src/win32/gdi32/object.zig:509` (`object.stub_LoadImageA`) |
| `CreatePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:533` (`object.stub_CreatePalette`) |
| `SelectPalette` | stdcall | Stub | `src/win32/gdi32/object.zig:542` (`object.stub_SelectPalette`) |
| `RealizePalette` | stdcall | Stub | `src/win32/gdi32/object.zig:549` (`object.stub_RealizePalette`) |
| `CreateRectRgn` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:556` (`object.stub_CreateRectRgn`) |
| `CreateBrushIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:565` (`object.CreateBrushIndirect`) |
| `CreatePenIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:582` (`object.CreatePenIndirect`) |
| `CreateFontA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:602` (`object.CreateFontA`) |
| `SetPaletteEntries` | stdcall | Stub | `src/win32/gdi32/object.zig:632` (`object.stub_SetPaletteEntries`) |
| `UnrealizeObject` | stdcall | Stub | `src/win32/gdi32/object.zig:638` (`object.stub_UnrealizeObject`) |
| `CreateHalftonePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:644` (`object.CreateHalftonePalette`) |
| `CreatePatternBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:654` (`object.CreatePatternBrush`) |
| `CreateFontIndirectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:233` (`object.CreateFontIndirectA`) |
| `GetObjectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:377` (`object.GetObjectA`) |
| `GetDeviceCaps` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:15` (`dc.GetDeviceCaps`) |
| `CreateCompatibleDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:36` (`dc.CreateCompatibleDC`) |
| `DeleteDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:50` (`dc.stub_DeleteDC`) |
| `SaveDC` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:63` (`dc.SaveDC`) |
| `RestoreDC` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:81` (`dc.RestoreDC`) |
| `SetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:102` (`dc.SetBkMode`) |
| `SetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:115` (`dc.SetBkColor`) |
| `SetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:128` (`dc.SetTextColor`) |
| `GetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:141` (`dc.GetTextColor`) |
| `SetStretchBltMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:150` (`dc.SetStretchBltMode`) |
| `SetMapMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:163` (`dc.SetMapMode`) |
| `SetROP2` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:176` (`dc.SetROP2`) |
| `GetTextMetricsA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:201` (`dc.GetTextMetricsA`) |
| `GetTextMetricsW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:223` (`dc.GetTextMetricsW`) |
| `GetTextExtentPoint32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:229` (`dc.GetTextExtentPoint32A`) |
| `GetTextExtentPoint32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:242` (`dc.GetTextExtentPoint32W`) |
| `SetTextAlign` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:248` (`dc.SetTextAlign`) |
| `CreateDCA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:266` (`dc.CreateDCA`) |
| `GetNearestColor` | stdcall | Stub | `src/win32/gdi32/dc.zig:283` (`dc.stub_GetNearestColor`) |
| `UpdateColors` | stdcall | Stub | `src/win32/gdi32/dc.zig:289` (`dc.stub_UpdateColors`) |
| `GetTextExtentExPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:295` (`dc.GetTextExtentExPointA`) |
| `GetCharacterPlacementW` | stdcall | Stub | `src/win32/gdi32/dc.zig:317` (`dc.stub_GetCharacterPlacementW`) |
| `TranslateCharsetInfo` | stdcall | Stub | `src/win32/gdi32/dc.zig:323` (`dc.stub_TranslateCharsetInfo`) |
| `GetCharWidthA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:329` (`dc.GetCharWidthA`) |
| `GetCharWidth32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:329` (`dc.GetCharWidthA`) |
| `GetCharWidthW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:329` (`dc.GetCharWidthA`) |
| `GetCharWidth32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:329` (`dc.GetCharWidthA`) |
| `SetWindowExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:344` (`dc.SetWindowExtEx`) |
| `SetViewportExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:358` (`dc.SetViewportExtEx`) |
| `RectVisible` | stdcall | Stub | `src/win32/gdi32/dc.zig:372` (`dc.stub_RectVisible`) |
| `GetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:380` (`dc.GetBkMode`) |
| `GetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:389` (`dc.GetBkColor`) |
| `CreateDCW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:266` (`dc.CreateDCA`) |
| `CreateICW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:266` (`dc.CreateDCA`) |
| `BitBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:29` (`drawing.BitBlt`) |
| `StretchBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:165` (`drawing.StretchBlt`) |
| `StretchDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:589` (`drawing.StretchDIBits`) |
| `TextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:749` (`drawing.TextOutA`) |
| `TextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:800` (`drawing.TextOutW`) |
| `SetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:815` (`drawing.SetPixel`) |
| `GetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:823` (`drawing.GetPixel`) |
| `MoveToEx` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:837` (`drawing.MoveToEx`) |
| `LineTo` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:851` (`drawing.LineTo`) |
| `Rectangle` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:876` (`drawing.Rectangle`) |
| `SetDIBitsToDevice` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:919` (`drawing.SetDIBitsToDevice`) |
| `GetDIBits` | stdcall | Stub | `src/win32/gdi32/drawing.zig:950` (`drawing.stub_GetDIBits`) |
| `PatBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:961` (`drawing.PatBlt`) |
| `ExtTextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:987` (`drawing.ExtTextOutA`) |
| `ExtTextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:1008` (`drawing.ExtTextOutW`) |
| `IntersectClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:1012` (`drawing.stub_IntersectClipRect`) |
| `ExcludeClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:1021` (`drawing.stub_ExcludeClipRect`) |
| `CombineRgn` | stdcall | Stub | `src/win32/gdi32/drawing.zig:1030` (`drawing.stub_CombineRgn`) |
| `Ellipse` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:1038` (`drawing.Ellipse`) |
| `RoundRect` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:1112` (`drawing.RoundRect`) |
| `Polygon` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:1119` (`drawing.Polygon`) |
| `Polyline` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:1208` (`drawing.Polyline`) |
| `StartDocW` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `SetAbortProc` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `StartPage` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `EndPage` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `EndDoc` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `LPtoDP` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `EnumFontsW` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `GetTextFaceA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:421` (`dc.GetTextFaceA`) |
| `GetTextFaceW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:438` (`dc.GetTextFaceW`) |
| `SetBrushOrgEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `GetPaletteEntries` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `GetTextExtentPointW` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `PtVisible` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `CreateDIBitmap` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(6)`) |
| `PlayMetaFile` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `SetRectRgn` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `FillRgn` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `Escape` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExA` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExW` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `EnumFontFamiliesW` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `SetWindowOrgEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `SetEnhMetaFileBits` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `EnumMetaFile` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `PlayMetaFileRecord` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `PlayEnhMetaFile` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `SetViewportOrgEx` | stdcall | Stub | `src/win32/gdi32/dc.zig:410` (`dc.SetViewportOrgEx`) |
| `GetEnhMetaFileHeader` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `GetBitmapBits` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `GetEnhMetaFileBits` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `GetMetaFileBitsEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `DeleteEnhMetaFile` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `GetTextExtentPointA` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `SetMetaFileBitsEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `CreateBitmapIndirect` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `SetBitmapDimensionEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `CreatePolygonRgn` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `ExtFloodFill` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `OffsetRgn` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `GetDIBColorTable` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `SetDIBColorTable` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `GetNearestPaletteIndex` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `ResizePalette` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `SetDIBits` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(6)`) |
| `CreateRectRgnIndirect` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `PolyBezier` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `LineDDA` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(6)`) |
| `GetLayout` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
| `SetLayout` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `DPtoLP` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `ScaleWindowExtEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(6)`) |
| `GetTextExtentExPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:295` (`dc.GetTextExtentExPointA`) |
| `CreateFontW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:602` (`object.CreateFontA`) |
| `GetWindowOrgEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `GetSystemPaletteEntries` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `GetCurrentPositionEx` | stdcall | Stub | `src/win32/gdi32/dc.zig:398` (`dc.GetCurrentPositionEx`) |
| `EnumFontsA` | stdcall | Stub | `src/win32/gdi32/object.zig:665` (`object.EnumFontsA`) |
| `StartDocA` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `SelectClipRgn` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `PtInRegion` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `GetWinMetaFileBits` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `GetTextAlign` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:259` (`dc.GetTextAlign`) |
| `GetEnhMetaFilePaletteEntries` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
| `GetClipRgn` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `GetClipBox` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `GdiFlush` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(0)`) |
| `ExtCreatePen` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `CreateICA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:266` (`dc.CreateDCA`) |
| `CopyEnhMetaFileA` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `AbortDoc` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(1)`) |
