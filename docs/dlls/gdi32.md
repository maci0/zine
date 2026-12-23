# `gdi32.dll` API Coverage

- **Registration module:** `src/win32/gdi32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/gdi32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 151 (Full: 18, Partial: 64, Stub / No-op: 69, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetStockObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:51` (`object.GetStockObject`) |
| `SelectObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:65` (`object.SelectObject`) |
| `DeleteObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:93` (`object.stub_DeleteObject`) |
| `CreateSolidBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:114` (`object.CreateSolidBrush`) |
| `CreatePen` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:228` (`object.CreatePen`) |
| `CreateFontIndirectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:234` (`object.CreateFontIndirectA`) |
| `CreateCompatibleBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:289` (`object.CreateCompatibleBitmap`) |
| `CreateBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:295` (`object.stub_CreateBitmap`) |
| `CreateDIBSection` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:309` (`object.CreateDIBSection`) |
| `GetObjectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:435` (`object.GetObjectA`) |
| `GetObjectType` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:515` (`object.GetObjectType`) |
| `GetCurrentObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:530` (`object.GetCurrentObject`) |
| `CreatePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:551` (`object.stub_CreatePalette`) |
| `SelectPalette` | stdcall | Stub | `src/win32/gdi32/object.zig:558` (`object.stub_SelectPalette`) |
| `RealizePalette` | stdcall | Stub | `src/win32/gdi32/object.zig:565` (`object.stub_RealizePalette`) |
| `CreateRectRgn` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:572` (`object.stub_CreateRectRgn`) |
| `CreateBrushIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:579` (`object.CreateBrushIndirect`) |
| `CreatePenIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:591` (`object.CreatePenIndirect`) |
| `CreateFontA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:604` (`object.CreateFontA`) |
| `SetPaletteEntries` | stdcall | Stub | `src/win32/gdi32/object.zig:618` (`object.stub_SetPaletteEntries`) |
| `UnrealizeObject` | stdcall | Stub | `src/win32/gdi32/object.zig:624` (`object.stub_UnrealizeObject`) |
| `CreateHalftonePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:630` (`object.CreateHalftonePalette`) |
| `CreatePatternBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:638` (`object.CreatePatternBrush`) |
| `CreateFontIndirectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:242` (`object.CreateFontIndirectW`) |
| `GetObjectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:498` (`object.GetObjectW`) |
| `GetDeviceCaps` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:16` (`dc.GetDeviceCaps`) |
| `CreateCompatibleDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:51` (`dc.CreateCompatibleDC`) |
| `DeleteDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:63` (`dc.stub_DeleteDC`) |
| `SaveDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:84` (`dc.SaveDC`) |
| `RestoreDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:95` (`dc.RestoreDC`) |
| `SetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:136` (`dc.SetBkMode`) |
| `SetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:142` (`dc.SetBkColor`) |
| `SetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:148` (`dc.SetTextColor`) |
| `GetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:154` (`dc.GetTextColor`) |
| `SetStretchBltMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:160` (`dc.SetStretchBltMode`) |
| `SetMapMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:166` (`dc.SetMapMode`) |
| `SetROP2` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:172` (`dc.SetROP2`) |
| `GetTextMetricsA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:189` (`dc.GetTextMetricsA`) |
| `GetTextMetricsW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:211` (`dc.GetTextMetricsW`) |
| `GetTextExtentPoint32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:218` (`dc.GetTextExtentPoint32A`) |
| `GetTextExtentPoint32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:230` (`dc.GetTextExtentPoint32W`) |
| `SetTextAlign` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:236` (`dc.SetTextAlign`) |
| `CreateDCA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:246` (`dc.CreateDCA`) |
| `GetNearestColor` | stdcall | Stub | `src/win32/gdi32/dc.zig:253` (`dc.stub_GetNearestColor`) |
| `UpdateColors` | stdcall | Stub | `src/win32/gdi32/dc.zig:259` (`dc.stub_UpdateColors`) |
| `GetTextExtentExPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:267` (`dc.GetTextExtentExPointA`) |
| `GetCharacterPlacementW` | stdcall | Stub | `src/win32/gdi32/dc.zig:285` (`dc.stub_GetCharacterPlacementW`) |
| `TranslateCharsetInfo` | stdcall | Stub | `src/win32/gdi32/dc.zig:291` (`dc.stub_TranslateCharsetInfo`) |
| `GetCharWidthA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:297` (`dc.GetCharWidthA`) |
| `GetCharWidth32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:297` (`dc.GetCharWidthA`) |
| `GetCharWidthW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:297` (`dc.GetCharWidthA`) |
| `GetCharWidth32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:297` (`dc.GetCharWidthA`) |
| `SetWindowExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:312` (`dc.SetWindowExtEx`) |
| `SetViewportExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:323` (`dc.SetViewportExtEx`) |
| `RectVisible` | stdcall | Stub | `src/win32/gdi32/dc.zig:329` (`dc.stub_RectVisible`) |
| `GetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:341` (`dc.GetBkMode`) |
| `GetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:347` (`dc.GetBkColor`) |
| `CreateDCW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:246` (`dc.CreateDCA`) |
| `CreateICW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:246` (`dc.CreateDCA`) |
| `BitBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:29` (`drawing.BitBlt`) |
| `StretchBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:39` (`drawing.StretchBlt`) |
| `StretchDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:156` (`drawing.StretchDIBits`) |
| `TextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:224` (`drawing.TextOutA`) |
| `TextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:231` (`drawing.TextOutW`) |
| `SetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:286` (`drawing.SetPixel`) |
| `GetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:293` (`drawing.GetPixel`) |
| `MoveToEx` | stdcall | Fully implemented | `src/win32/gdi32/drawing.zig:299` (`drawing.MoveToEx`) |
| `LineTo` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:317` (`drawing.LineTo`) |
| `Rectangle` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:327` (`drawing.Rectangle`) |
| `SetDIBitsToDevice` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:354` (`drawing.SetDIBitsToDevice`) |
| `GetDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:411` (`drawing.GetDIBits`) |
| `PatBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:479` (`drawing.PatBlt`) |
| `ExtTextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:487` (`drawing.ExtTextOutA`) |
| `ExtTextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:493` (`drawing.ExtTextOutW`) |
| `IntersectClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:508` (`drawing.stub_IntersectClipRect`) |
| `ExcludeClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:508` (`drawing.stub_IntersectClipRect`) |
| `CombineRgn` | stdcall | Stub | `src/win32/gdi32/drawing.zig:512` (`drawing.stub_CombineRgn`) |
| `Ellipse` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:516` (`drawing.Ellipse`) |
| `RoundRect` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:578` (`drawing.RoundRect`) |
| `Polygon` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:585` (`drawing.Polygon`) |
| `Polyline` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:661` (`drawing.Polyline`) |
| `StartDocW` | stdcall | Stub | `src/win32/gdi32.zig:172` (`stub.stub_args(2)`) |
| `SetAbortProc` | stdcall | Stub | `src/win32/gdi32.zig:171` (`stub.stub_args(2)`) |
| `StartPage` | stdcall | Stub | `src/win32/gdi32.zig:167` (`stub.stub_args(1)`) |
| `EndPage` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(1)`) |
| `EndDoc` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(1)`) |
| `LPtoDP` | stdcall | Stub | `src/win32/gdi32.zig:176` (`stub.stub_args(3)`) |
| `EnumFontsW` | stdcall | Stub | `src/win32/gdi32.zig:180` (`stub.stub_args(4)`) |
| `GetTextFaceA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:385` (`dc.GetTextFaceA`) |
| `GetTextFaceW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:389` (`dc.GetTextFaceW`) |
| `SetBrushOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(4)`) |
| `GetPaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:180` (`stub.stub_args(4)`) |
| `GetTextExtentPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:230` (`dc.GetTextExtentPoint32W`) |
| `PtVisible` | stdcall | Stub | `src/win32/gdi32/dc.zig:335` (`dc.PtVisible`) |
| `CreateDIBitmap` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:467` (`drawing.CreateDIBitmap`) |
| `PlayMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:171` (`stub.stub_args(2)`) |
| `SetRectRgn` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(5)`) |
| `FillRgn` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(3)`) |
| `Escape` | stdcall | Stub | `src/win32/gdi32.zig:184` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExA` | stdcall | Stub | `src/win32/gdi32.zig:184` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExW` | stdcall | Stub | `src/win32/gdi32.zig:184` (`stub.stub_args(5)`) |
| `EnumFontFamiliesW` | stdcall | Stub | `src/win32/gdi32.zig:180` (`stub.stub_args(4)`) |
| `SetWindowOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(4)`) |
| `SetEnhMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:171` (`stub.stub_args(2)`) |
| `EnumMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:180` (`stub.stub_args(4)`) |
| `PlayMetaFileRecord` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(4)`) |
| `PlayEnhMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:176` (`stub.stub_args(3)`) |
| `SetViewportOrgEx` | stdcall | Stub | `src/win32/gdi32/dc.zig:361` (`dc.SetViewportOrgEx`) |
| `GetEnhMetaFileHeader` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(3)`) |
| `GetBitmapBits` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(3)`) |
| `GetEnhMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(3)`) |
| `GetMetaFileBitsEx` | stdcall | Stub | `src/win32/gdi32.zig:176` (`stub.stub_args(3)`) |
| `DeleteEnhMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(1)`) |
| `GetTextExtentPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:218` (`dc.GetTextExtentPoint32A`) |
| `SetMetaFileBitsEx` | stdcall | Stub | `src/win32/gdi32.zig:172` (`stub.stub_args(2)`) |
| `CreateBitmapIndirect` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(1)`) |
| `SetBitmapDimensionEx` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(4)`) |
| `CreatePolygonRgn` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(3)`) |
| `ExtFloodFill` | stdcall | Stub | `src/win32/gdi32.zig:184` (`stub.stub_args(5)`) |
| `OffsetRgn` | stdcall | Stub | `src/win32/gdi32.zig:176` (`stub.stub_args(3)`) |
| `GetDIBColorTable` | stdcall | Fully implemented | `src/win32/gdi32/object.zig:384` (`object.GetDIBColorTable`) |
| `SetDIBColorTable` | stdcall | Fully implemented | `src/win32/gdi32/object.zig:375` (`object.SetDIBColorTable`) |
| `GetNearestPaletteIndex` | stdcall | Stub | `src/win32/gdi32.zig:170` (`stub.stub_args(2)`) |
| `ResizePalette` | stdcall | Stub | `src/win32/gdi32.zig:171` (`stub.stub_args(2)`) |
| `SetDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:393` (`drawing.SetDIBits`) |
| `CreateRectRgnIndirect` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(1)`) |
| `PolyBezier` | stdcall | Stub | `src/win32/gdi32.zig:176` (`stub.stub_args(3)`) |
| `LineDDA` | stdcall | Stub | `src/win32/gdi32.zig:188` (`stub.stub_args(6)`) |
| `GetLayout` | stdcall | Stub | `src/win32/gdi32.zig:167` (`stub.stub_args(1)`) |
| `SetLayout` | stdcall | Stub | `src/win32/gdi32.zig:172` (`stub.stub_args(2)`) |
| `DPtoLP` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(3)`) |
| `ScaleWindowExtEx` | stdcall | Stub | `src/win32/gdi32.zig:188` (`stub.stub_args(6)`) |
| `GetTextExtentExPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:267` (`dc.GetTextExtentExPointA`) |
| `CreateFontW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:610` (`object.CreateFontW`) |
| `GetWindowOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:170` (`stub.stub_args(2)`) |
| `GetSystemPaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:180` (`stub.stub_args(4)`) |
| `GetCurrentPositionEx` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:353` (`dc.GetCurrentPositionEx`) |
| `EnumFontsA` | stdcall | Stub | `src/win32/gdi32/object.zig:647` (`object.EnumFontsA`) |
| `StartDocA` | stdcall | Stub | `src/win32/gdi32.zig:172` (`stub.stub_args(2)`) |
| `SelectClipRgn` | stdcall | Stub | `src/win32/gdi32.zig:171` (`stub.stub_args(2)`) |
| `PtInRegion` | stdcall | Stub | `src/win32/gdi32.zig:177` (`stub.stub_args(3)`) |
| `GetWinMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(5)`) |
| `GetTextAlign` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:240` (`dc.GetTextAlign`) |
| `GetEnhMetaFilePaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:176` (`stub.stub_args(3)`) |
| `GetClipRgn` | stdcall | Stub | `src/win32/gdi32.zig:170` (`stub.stub_args(2)`) |
| `GetClipBox` | stdcall | Stub | `src/win32/gdi32.zig:170` (`stub.stub_args(2)`) |
| `GdiFlush` | stdcall | Stub | `src/win32/gdi32.zig:163` (`stub.stub_args(0)`) |
| `ExtCreatePen` | stdcall | Stub | `src/win32/gdi32.zig:184` (`stub.stub_args(5)`) |
| `CreateICA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:246` (`dc.CreateDCA`) |
| `CopyEnhMetaFileA` | stdcall | Stub | `src/win32/gdi32.zig:170` (`stub.stub_args(2)`) |
| `AbortDoc` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(1)`) |
