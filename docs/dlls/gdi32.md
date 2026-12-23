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
| `CreateCompatibleBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:261` (`object.CreateCompatibleBitmap`) |
| `CreateBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:293` (`object.stub_CreateBitmap`) |
| `CreateDIBSection` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:330` (`object.CreateDIBSection`) |
| `GetObjectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:456` (`object.GetObjectA`) |
| `GetObjectType` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:536` (`object.GetObjectType`) |
| `GetCurrentObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:551` (`object.GetCurrentObject`) |
| `CreatePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:572` (`object.stub_CreatePalette`) |
| `SelectPalette` | stdcall | Stub | `src/win32/gdi32/object.zig:579` (`object.stub_SelectPalette`) |
| `RealizePalette` | stdcall | Stub | `src/win32/gdi32/object.zig:586` (`object.stub_RealizePalette`) |
| `CreateRectRgn` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:593` (`object.stub_CreateRectRgn`) |
| `CreateBrushIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:600` (`object.CreateBrushIndirect`) |
| `CreatePenIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:612` (`object.CreatePenIndirect`) |
| `CreateFontA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:625` (`object.CreateFontA`) |
| `SetPaletteEntries` | stdcall | Stub | `src/win32/gdi32/object.zig:639` (`object.stub_SetPaletteEntries`) |
| `UnrealizeObject` | stdcall | Stub | `src/win32/gdi32/object.zig:645` (`object.stub_UnrealizeObject`) |
| `CreateHalftonePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:651` (`object.CreateHalftonePalette`) |
| `CreatePatternBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:660` (`object.CreatePatternBrush`) |
| `CreateFontIndirectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:242` (`object.CreateFontIndirectW`) |
| `GetObjectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:519` (`object.GetObjectW`) |
| `GetDeviceCaps` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:15` (`dc.GetDeviceCaps`) |
| `CreateCompatibleDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:36` (`dc.CreateCompatibleDC`) |
| `DeleteDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:53` (`dc.stub_DeleteDC`) |
| `SaveDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:74` (`dc.SaveDC`) |
| `RestoreDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:85` (`dc.RestoreDC`) |
| `SetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:126` (`dc.SetBkMode`) |
| `SetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:132` (`dc.SetBkColor`) |
| `SetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:138` (`dc.SetTextColor`) |
| `GetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:144` (`dc.GetTextColor`) |
| `SetStretchBltMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:150` (`dc.SetStretchBltMode`) |
| `SetMapMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:156` (`dc.SetMapMode`) |
| `SetROP2` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:162` (`dc.SetROP2`) |
| `GetTextMetricsA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:179` (`dc.GetTextMetricsA`) |
| `GetTextMetricsW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:201` (`dc.GetTextMetricsW`) |
| `GetTextExtentPoint32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:208` (`dc.GetTextExtentPoint32A`) |
| `GetTextExtentPoint32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:221` (`dc.GetTextExtentPoint32W`) |
| `SetTextAlign` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:227` (`dc.SetTextAlign`) |
| `CreateDCA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:237` (`dc.CreateDCA`) |
| `GetNearestColor` | stdcall | Stub | `src/win32/gdi32/dc.zig:254` (`dc.stub_GetNearestColor`) |
| `UpdateColors` | stdcall | Stub | `src/win32/gdi32/dc.zig:260` (`dc.stub_UpdateColors`) |
| `GetTextExtentExPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:266` (`dc.GetTextExtentExPointA`) |
| `GetCharacterPlacementW` | stdcall | Stub | `src/win32/gdi32/dc.zig:288` (`dc.stub_GetCharacterPlacementW`) |
| `TranslateCharsetInfo` | stdcall | Stub | `src/win32/gdi32/dc.zig:294` (`dc.stub_TranslateCharsetInfo`) |
| `GetCharWidthA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:300` (`dc.GetCharWidthA`) |
| `GetCharWidth32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:300` (`dc.GetCharWidthA`) |
| `GetCharWidthW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:300` (`dc.GetCharWidthA`) |
| `GetCharWidth32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:300` (`dc.GetCharWidthA`) |
| `SetWindowExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:315` (`dc.SetWindowExtEx`) |
| `SetViewportExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:329` (`dc.SetViewportExtEx`) |
| `RectVisible` | stdcall | Stub | `src/win32/gdi32/dc.zig:335` (`dc.stub_RectVisible`) |
| `GetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:343` (`dc.GetBkMode`) |
| `GetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:349` (`dc.GetBkColor`) |
| `CreateDCW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:237` (`dc.CreateDCA`) |
| `CreateICW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:237` (`dc.CreateDCA`) |
| `BitBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:29` (`drawing.BitBlt`) |
| `StretchBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:39` (`drawing.StretchBlt`) |
| `StretchDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:156` (`drawing.StretchDIBits`) |
| `TextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:226` (`drawing.TextOutA`) |
| `TextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:233` (`drawing.TextOutW`) |
| `SetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:288` (`drawing.SetPixel`) |
| `GetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:295` (`drawing.GetPixel`) |
| `MoveToEx` | stdcall | Fully implemented | `src/win32/gdi32/drawing.zig:301` (`drawing.MoveToEx`) |
| `LineTo` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:319` (`drawing.LineTo`) |
| `Rectangle` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:329` (`drawing.Rectangle`) |
| `SetDIBitsToDevice` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:356` (`drawing.SetDIBitsToDevice`) |
| `GetDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:414` (`drawing.GetDIBits`) |
| `PatBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:482` (`drawing.PatBlt`) |
| `ExtTextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:490` (`drawing.ExtTextOutA`) |
| `ExtTextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:497` (`drawing.ExtTextOutW`) |
| `IntersectClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:512` (`drawing.stub_IntersectClipRect`) |
| `ExcludeClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:521` (`drawing.stub_ExcludeClipRect`) |
| `CombineRgn` | stdcall | Stub | `src/win32/gdi32/drawing.zig:530` (`drawing.stub_CombineRgn`) |
| `Ellipse` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:538` (`drawing.Ellipse`) |
| `RoundRect` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:600` (`drawing.RoundRect`) |
| `Polygon` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:607` (`drawing.Polygon`) |
| `Polyline` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:683` (`drawing.Polyline`) |
| `StartDocW` | stdcall | Stub | `src/win32/gdi32.zig:144` (`stub.stub_args(2)`) |
| `SetAbortProc` | stdcall | Stub | `src/win32/gdi32.zig:145` (`stub.stub_args(2)`) |
| `StartPage` | stdcall | Stub | `src/win32/gdi32.zig:146` (`stub.stub_args(1)`) |
| `EndPage` | stdcall | Stub | `src/win32/gdi32.zig:147` (`stub.stub_args(1)`) |
| `EndDoc` | stdcall | Stub | `src/win32/gdi32.zig:148` (`stub.stub_args(1)`) |
| `LPtoDP` | stdcall | Stub | `src/win32/gdi32.zig:149` (`stub.stub_args(3)`) |
| `EnumFontsW` | stdcall | Stub | `src/win32/gdi32.zig:150` (`stub.stub_args(4)`) |
| `GetTextFaceA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:374` (`dc.GetTextFaceA`) |
| `GetTextFaceW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:391` (`dc.GetTextFaceW`) |
| `SetBrushOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:153` (`stub.stub_args(4)`) |
| `GetPaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:154` (`stub.stub_args(4)`) |
| `GetTextExtentPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:221` (`dc.GetTextExtentPoint32W`) |
| `PtVisible` | stdcall | Stub | `src/win32/gdi32.zig:156` (`stub.stub_args(3)`) |
| `CreateDIBitmap` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:470` (`drawing.CreateDIBitmap`) |
| `PlayMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:158` (`stub.stub_args(2)`) |
| `SetRectRgn` | stdcall | Stub | `src/win32/gdi32.zig:159` (`stub.stub_args(5)`) |
| `FillRgn` | stdcall | Stub | `src/win32/gdi32.zig:160` (`stub.stub_args(3)`) |
| `Escape` | stdcall | Stub | `src/win32/gdi32.zig:161` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExA` | stdcall | Stub | `src/win32/gdi32.zig:162` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExW` | stdcall | Stub | `src/win32/gdi32.zig:163` (`stub.stub_args(5)`) |
| `EnumFontFamiliesW` | stdcall | Stub | `src/win32/gdi32.zig:164` (`stub.stub_args(4)`) |
| `SetWindowOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:165` (`stub.stub_args(4)`) |
| `SetEnhMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:166` (`stub.stub_args(2)`) |
| `EnumMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:167` (`stub.stub_args(4)`) |
| `PlayMetaFileRecord` | stdcall | Stub | `src/win32/gdi32.zig:168` (`stub.stub_args(4)`) |
| `PlayEnhMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:169` (`stub.stub_args(3)`) |
| `SetViewportOrgEx` | stdcall | Stub | `src/win32/gdi32/dc.zig:363` (`dc.SetViewportOrgEx`) |
| `GetEnhMetaFileHeader` | stdcall | Stub | `src/win32/gdi32.zig:171` (`stub.stub_args(3)`) |
| `GetBitmapBits` | stdcall | Stub | `src/win32/gdi32.zig:172` (`stub.stub_args(3)`) |
| `GetEnhMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:173` (`stub.stub_args(3)`) |
| `GetMetaFileBitsEx` | stdcall | Stub | `src/win32/gdi32.zig:174` (`stub.stub_args(3)`) |
| `DeleteEnhMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:175` (`stub.stub_args(1)`) |
| `GetTextExtentPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:208` (`dc.GetTextExtentPoint32A`) |
| `SetMetaFileBitsEx` | stdcall | Stub | `src/win32/gdi32.zig:177` (`stub.stub_args(2)`) |
| `CreateBitmapIndirect` | stdcall | Stub | `src/win32/gdi32.zig:178` (`stub.stub_args(1)`) |
| `SetBitmapDimensionEx` | stdcall | Stub | `src/win32/gdi32.zig:179` (`stub.stub_args(4)`) |
| `CreatePolygonRgn` | stdcall | Stub | `src/win32/gdi32.zig:180` (`stub.stub_args(3)`) |
| `ExtFloodFill` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(5)`) |
| `OffsetRgn` | stdcall | Stub | `src/win32/gdi32.zig:182` (`stub.stub_args(3)`) |
| `GetDIBColorTable` | stdcall | Fully implemented | `src/win32/gdi32/object.zig:405` (`object.GetDIBColorTable`) |
| `SetDIBColorTable` | stdcall | Fully implemented | `src/win32/gdi32/object.zig:396` (`object.SetDIBColorTable`) |
| `GetNearestPaletteIndex` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(2)`) |
| `ResizePalette` | stdcall | Stub | `src/win32/gdi32.zig:186` (`stub.stub_args(2)`) |
| `SetDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:396` (`drawing.SetDIBits`) |
| `CreateRectRgnIndirect` | stdcall | Stub | `src/win32/gdi32.zig:188` (`stub.stub_args(1)`) |
| `PolyBezier` | stdcall | Stub | `src/win32/gdi32.zig:189` (`stub.stub_args(3)`) |
| `LineDDA` | stdcall | Stub | `src/win32/gdi32.zig:190` (`stub.stub_args(6)`) |
| `GetLayout` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(1)`) |
| `SetLayout` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(2)`) |
| `DPtoLP` | stdcall | Stub | `src/win32/gdi32.zig:193` (`stub.stub_args(3)`) |
| `ScaleWindowExtEx` | stdcall | Stub | `src/win32/gdi32.zig:194` (`stub.stub_args(6)`) |
| `GetTextExtentExPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:266` (`dc.GetTextExtentExPointA`) |
| `CreateFontW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:631` (`object.CreateFontW`) |
| `GetWindowOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:201` (`stub.stub_args(2)`) |
| `GetSystemPaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:202` (`stub.stub_args(4)`) |
| `GetCurrentPositionEx` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:355` (`dc.GetCurrentPositionEx`) |
| `EnumFontsA` | stdcall | Stub | `src/win32/gdi32/object.zig:670` (`object.EnumFontsA`) |
| `StartDocA` | stdcall | Stub | `src/win32/gdi32.zig:206` (`stub.stub_args(2)`) |
| `SelectClipRgn` | stdcall | Stub | `src/win32/gdi32.zig:207` (`stub.stub_args(2)`) |
| `PtInRegion` | stdcall | Stub | `src/win32/gdi32.zig:208` (`stub.stub_args(3)`) |
| `GetWinMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:209` (`stub.stub_args(5)`) |
| `GetTextAlign` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:231` (`dc.GetTextAlign`) |
| `GetEnhMetaFilePaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:211` (`stub.stub_args(3)`) |
| `GetClipRgn` | stdcall | Stub | `src/win32/gdi32.zig:212` (`stub.stub_args(2)`) |
| `GetClipBox` | stdcall | Stub | `src/win32/gdi32.zig:213` (`stub.stub_args(2)`) |
| `GdiFlush` | stdcall | Stub | `src/win32/gdi32.zig:214` (`stub.stub_args(0)`) |
| `ExtCreatePen` | stdcall | Stub | `src/win32/gdi32.zig:215` (`stub.stub_args(5)`) |
| `CreateICA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:237` (`dc.CreateDCA`) |
| `CopyEnhMetaFileA` | stdcall | Stub | `src/win32/gdi32.zig:217` (`stub.stub_args(2)`) |
| `AbortDoc` | stdcall | Stub | `src/win32/gdi32.zig:218` (`stub.stub_args(1)`) |
