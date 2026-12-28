# `gdi32.dll` API coverage

- Registration module: `src/win32/gdi32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/gdi32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 154 (Full: 18, Partial: 69, Stub / No-op: 67, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetStockObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:51` (`object.GetStockObject`) |
| `SelectObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:65` (`object.SelectObject`) |
| `DeleteObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:93` (`object.stub_DeleteObject`) |
| `CreateSolidBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:114` (`object.CreateSolidBrush`) |
| `CreatePen` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:229` (`object.CreatePen`) |
| `CreateFontIndirectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:235` (`object.CreateFontIndirectA`) |
| `CreateCompatibleBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:315` (`object.CreateCompatibleBitmap`) |
| `CreateBitmap` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:321` (`object.stub_CreateBitmap`) |
| `CreateDIBSection` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:335` (`object.CreateDIBSection`) |
| `GetObjectA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:461` (`object.GetObjectA`) |
| `GetObjectType` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:541` (`object.GetObjectType`) |
| `GetCurrentObject` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:556` (`object.GetCurrentObject`) |
| `CreatePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:577` (`object.stub_CreatePalette`) |
| `SelectPalette` | stdcall | Stub | `src/win32/gdi32/object.zig:584` (`object.stub_SelectPalette`) |
| `RealizePalette` | stdcall | Stub | `src/win32/gdi32/object.zig:591` (`object.stub_RealizePalette`) |
| `CreateRectRgn` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:598` (`object.stub_CreateRectRgn`) |
| `CreateBrushIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:605` (`object.CreateBrushIndirect`) |
| `CreatePenIndirect` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:617` (`object.CreatePenIndirect`) |
| `CreateFontA` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:630` (`object.CreateFontA`) |
| `SetPaletteEntries` | stdcall | Stub | `src/win32/gdi32/object.zig:662` (`object.stub_SetPaletteEntries`) |
| `UnrealizeObject` | stdcall | Stub | `src/win32/gdi32/object.zig:668` (`object.stub_UnrealizeObject`) |
| `CreateHalftonePalette` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:674` (`object.CreateHalftonePalette`) |
| `CreatePatternBrush` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:682` (`object.CreatePatternBrush`) |
| `CreateFontIndirectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:259` (`object.CreateFontIndirectW`) |
| `GetObjectW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:524` (`object.GetObjectW`) |
| `GetDeviceCaps` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:18` (`dc.GetDeviceCaps`) |
| `CreateCompatibleDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:53` (`dc.CreateCompatibleDC`) |
| `DeleteDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:65` (`dc.stub_DeleteDC`) |
| `SaveDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:86` (`dc.SaveDC`) |
| `RestoreDC` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:97` (`dc.RestoreDC`) |
| `SetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:138` (`dc.SetBkMode`) |
| `SetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:144` (`dc.SetBkColor`) |
| `SetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:150` (`dc.SetTextColor`) |
| `GetTextColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:156` (`dc.GetTextColor`) |
| `SetStretchBltMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:162` (`dc.SetStretchBltMode`) |
| `SetMapMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:168` (`dc.SetMapMode`) |
| `SetROP2` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:188` (`dc.SetROP2`) |
| `GetTextMetricsA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:195` (`dc.GetTextMetricsA`) |
| `GetTextMetricsW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:201` (`dc.GetTextMetricsW`) |
| `GdiAlphaBlend` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:90` (`drawing.AlphaBlend`) |
| `GdiGradientFill` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:109` (`drawing.GradientFill`) |
| `GdiTransparentBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:101` (`drawing.TransparentBlt`) |
| `GetTextExtentPoint32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:259` (`dc.GetTextExtentPoint32A`) |
| `GetTextExtentPoint32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:265` (`dc.GetTextExtentPoint32W`) |
| `SetTextAlign` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:271` (`dc.SetTextAlign`) |
| `CreateDCA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:281` (`dc.CreateDCA`) |
| `GetNearestColor` | stdcall | Stub | `src/win32/gdi32/dc.zig:288` (`dc.stub_GetNearestColor`) |
| `UpdateColors` | stdcall | Stub | `src/win32/gdi32/dc.zig:294` (`dc.stub_UpdateColors`) |
| `GetTextExtentExPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:302` (`dc.GetTextExtentExPointA`) |
| `GetCharacterPlacementW` | stdcall | Stub | `src/win32/gdi32/dc.zig:331` (`dc.stub_GetCharacterPlacementW`) |
| `TranslateCharsetInfo` | stdcall | Stub | `src/win32/gdi32/dc.zig:337` (`dc.stub_TranslateCharsetInfo`) |
| `GetCharWidthA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:343` (`dc.GetCharWidthA`) |
| `GetCharWidth32A` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:343` (`dc.GetCharWidthA`) |
| `GetCharWidthW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:348` (`dc.GetCharWidthW`) |
| `GetCharWidth32W` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:348` (`dc.GetCharWidthW`) |
| `SetWindowExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:363` (`dc.SetWindowExtEx`) |
| `SetViewportExtEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:374` (`dc.SetViewportExtEx`) |
| `RectVisible` | stdcall | Stub | `src/win32/gdi32/dc.zig:380` (`dc.stub_RectVisible`) |
| `GetBkMode` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:392` (`dc.GetBkMode`) |
| `GetBkColor` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:398` (`dc.GetBkColor`) |
| `CreateDCW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:281` (`dc.CreateDCA`) |
| `CreateICW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:281` (`dc.CreateDCA`) |
| `BitBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:30` (`drawing.BitBlt`) |
| `StretchBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:40` (`drawing.StretchBlt`) |
| `StretchDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:227` (`drawing.StretchDIBits`) |
| `TextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:299` (`drawing.TextOutA`) |
| `TextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:306` (`drawing.TextOutW`) |
| `SetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:430` (`drawing.SetPixel`) |
| `GetPixel` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:437` (`drawing.GetPixel`) |
| `MoveToEx` | stdcall | Fully implemented | `src/win32/gdi32/drawing.zig:443` (`drawing.MoveToEx`) |
| `LineTo` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:461` (`drawing.LineTo`) |
| `Rectangle` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:471` (`drawing.Rectangle`) |
| `SetDIBitsToDevice` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:503` (`drawing.SetDIBitsToDevice`) |
| `GetDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:560` (`drawing.GetDIBits`) |
| `PatBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:628` (`drawing.PatBlt`) |
| `ExtTextOutA` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:637` (`drawing.ExtTextOutA`) |
| `ExtTextOutW` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:645` (`drawing.ExtTextOutW`) |
| `IntersectClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:673` (`drawing.stub_IntersectClipRect`) |
| `ExcludeClipRect` | stdcall | Stub | `src/win32/gdi32/drawing.zig:673` (`drawing.stub_IntersectClipRect`) |
| `CombineRgn` | stdcall | Stub | `src/win32/gdi32/drawing.zig:677` (`drawing.stub_CombineRgn`) |
| `Ellipse` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:681` (`drawing.Ellipse`) |
| `RoundRect` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:742` (`drawing.RoundRect`) |
| `Polygon` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:749` (`drawing.Polygon`) |
| `Polyline` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:824` (`drawing.Polyline`) |
| `StartDocW` | stdcall | Stub | `src/win32/gdi32.zig:188` (`stub.stub_args(2)`) |
| `SetAbortProc` | stdcall | Stub | `src/win32/gdi32.zig:186` (`stub.stub_args(2)`) |
| `StartPage` | stdcall | Stub | `src/win32/gdi32.zig:182` (`stub.stub_args(1)`) |
| `EndPage` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(1)`) |
| `EndDoc` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(1)`) |
| `LPtoDP` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(3)`) |
| `EnumFontsW` | stdcall | Stub | `src/win32/gdi32.zig:196` (`stub.stub_args(4)`) |
| `GetTextFaceA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:493` (`dc.GetTextFaceA`) |
| `GetTextFaceW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:497` (`dc.GetTextFaceW`) |
| `SetBrushOrgEx` | stdcall | Stub | `src/win32/gdi32.zig:197` (`stub.stub_args(4)`) |
| `GetPaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:196` (`stub.stub_args(4)`) |
| `GetTextExtentPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:265` (`dc.GetTextExtentPoint32W`) |
| `PtVisible` | stdcall | Stub | `src/win32/gdi32/dc.zig:386` (`dc.PtVisible`) |
| `CreateDIBitmap` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:616` (`drawing.CreateDIBitmap`) |
| `PlayMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:186` (`stub.stub_args(2)`) |
| `SetRectRgn` | stdcall | Stub | `src/win32/gdi32.zig:201` (`stub.stub_args(5)`) |
| `FillRgn` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(3)`) |
| `Escape` | stdcall | Stub | `src/win32/gdi32.zig:200` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExA` | stdcall | Stub | `src/win32/gdi32.zig:200` (`stub.stub_args(5)`) |
| `EnumFontFamiliesExW` | stdcall | Stub | `src/win32/gdi32.zig:200` (`stub.stub_args(5)`) |
| `EnumFontFamiliesW` | stdcall | Stub | `src/win32/gdi32.zig:196` (`stub.stub_args(4)`) |
| `SetWindowOrgEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:446` (`dc.SetWindowOrgEx`) |
| `SetEnhMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:187` (`stub.stub_args(2)`) |
| `EnumMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:196` (`stub.stub_args(4)`) |
| `PlayMetaFileRecord` | stdcall | Stub | `src/win32/gdi32.zig:197` (`stub.stub_args(4)`) |
| `PlayEnhMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(3)`) |
| `SetViewportOrgEx` | stdcall | Stub | `src/win32/gdi32/dc.zig:412` (`dc.SetViewportOrgEx`) |
| `GetEnhMetaFileHeader` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(3)`) |
| `GetBitmapBits` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(3)`) |
| `GetEnhMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(3)`) |
| `GetMetaFileBitsEx` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(3)`) |
| `DeleteEnhMetaFile` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(1)`) |
| `GetTextExtentPointA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:259` (`dc.GetTextExtentPoint32A`) |
| `SetMetaFileBitsEx` | stdcall | Stub | `src/win32/gdi32.zig:187` (`stub.stub_args(2)`) |
| `CreateBitmapIndirect` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(1)`) |
| `SetBitmapDimensionEx` | stdcall | Stub | `src/win32/gdi32.zig:197` (`stub.stub_args(4)`) |
| `CreatePolygonRgn` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(3)`) |
| `ExtFloodFill` | stdcall | Stub | `src/win32/gdi32.zig:200` (`stub.stub_args(5)`) |
| `OffsetRgn` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(3)`) |
| `GetDIBColorTable` | stdcall | Fully implemented | `src/win32/gdi32/object.zig:410` (`object.GetDIBColorTable`) |
| `SetDIBColorTable` | stdcall | Fully implemented | `src/win32/gdi32/object.zig:401` (`object.SetDIBColorTable`) |
| `GetNearestPaletteIndex` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(2)`) |
| `ResizePalette` | stdcall | Stub | `src/win32/gdi32.zig:186` (`stub.stub_args(2)`) |
| `SetDIBits` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:542` (`drawing.SetDIBits`) |
| `CreateRectRgnIndirect` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(1)`) |
| `PolyBezier` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(3)`) |
| `LineDDA` | stdcall | Stub | `src/win32/gdi32.zig:204` (`stub.stub_args(6)`) |
| `GetLayout` | stdcall | Stub | `src/win32/gdi32.zig:182` (`stub.stub_args(1)`) |
| `SetLayout` | stdcall | Stub | `src/win32/gdi32.zig:187` (`stub.stub_args(2)`) |
| `DPtoLP` | stdcall | Stub | `src/win32/gdi32.zig:191` (`stub.stub_args(3)`) |
| `ScaleWindowExtEx` | stdcall | Stub | `src/win32/gdi32.zig:204` (`stub.stub_args(6)`) |
| `GetTextExtentExPointW` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:307` (`dc.GetTextExtentExPointW`) |
| `CreateFontW` | stdcall | Partially implemented | `src/win32/gdi32/object.zig:645` (`object.CreateFontW`) |
| `GetWindowOrgEx` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:458` (`dc.GetWindowOrgEx`) |
| `GetSystemPaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:196` (`stub.stub_args(4)`) |
| `GetCurrentPositionEx` | stdcall | Fully implemented | `src/win32/gdi32/dc.zig:404` (`dc.GetCurrentPositionEx`) |
| `EnumFontsA` | stdcall | Stub | `src/win32/gdi32/object.zig:691` (`object.EnumFontsA`) |
| `StartDocA` | stdcall | Stub | `src/win32/gdi32.zig:187` (`stub.stub_args(2)`) |
| `SelectClipRgn` | stdcall | Stub | `src/win32/gdi32.zig:186` (`stub.stub_args(2)`) |
| `PtInRegion` | stdcall | Stub | `src/win32/gdi32.zig:193` (`stub.stub_args(3)`) |
| `GetWinMetaFileBits` | stdcall | Stub | `src/win32/gdi32.zig:201` (`stub.stub_args(5)`) |
| `GetTextAlign` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:275` (`dc.GetTextAlign`) |
| `GetEnhMetaFilePaletteEntries` | stdcall | Stub | `src/win32/gdi32.zig:192` (`stub.stub_args(3)`) |
| `GetClipRgn` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(2)`) |
| `GetClipBox` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(2)`) |
| `GdiFlush` | stdcall | Stub | `src/win32/gdi32.zig:178` (`stub.stub_args(0)`) |
| `ExtCreatePen` | stdcall | Stub | `src/win32/gdi32.zig:200` (`stub.stub_args(5)`) |
| `CreateICA` | stdcall | Partially implemented | `src/win32/gdi32/dc.zig:281` (`dc.CreateDCA`) |
| `CopyEnhMetaFileA` | stdcall | Stub | `src/win32/gdi32.zig:185` (`stub.stub_args(2)`) |
| `AbortDoc` | stdcall | Stub | `src/win32/gdi32.zig:181` (`stub.stub_args(1)`) |
