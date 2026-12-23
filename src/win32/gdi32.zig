//! GDI32.dll function stubs and graphics object management.
//!
//! This module provides the registration logic for GDI32 API stubs
//! and maintains global state for GDI objects (bitmaps, brushes, pens)
//! and device contexts.

const std = @import("std");
const env = @import("../loader/env.zig");
const runtime = @import("../runtime.zig");

const object = @import("gdi32/object.zig");
const dc = @import("gdi32/dc.zig");
const drawing = @import("gdi32/drawing.zig");

pub const state = @import("gdi32/state.zig");
pub const nextHandle = state.nextHandle;
pub const DibInfo = state.DibInfo;
pub const ObjectType = state.ObjectType;
pub const BrushData = state.BrushData;
pub const PenData = state.PenData;
pub const FontData = state.FontData;
pub const GdiObject = state.GdiObject;
pub const registerObject = state.registerObject;
pub const stockObject = state.stockObject;
pub const copyObject = state.copyObject;
pub const findObject = state.findObject;
pub const unregisterObject = state.unregisterObject;
pub const registerDib = state.registerDib;
pub const max_dib_bytes = state.max_dib_bytes;
pub const max_total_dib_bytes = state.max_total_dib_bytes;
pub const totalOwnedDibBytes = state.totalOwnedDibBytes;
pub const dibRowStride = state.dibRowStride;
pub const dibSurface = state.dibSurface;
pub const findDibCopy = state.findDibCopy;
pub const dibPixelLen = state.dibPixelLen;
pub const DeviceContext = state.DeviceContext;
pub const empty_dc = state.empty_dc;
pub const getDc = state.getDc;
pub const copyDc = state.copyDc;
pub const unregisterDc = state.unregisterDc;
pub const registerDc = state.registerDc;
pub const bindDcBitmap = state.bindDcBitmap;
pub const getDcDibCopy = state.getDcDibCopy;
pub const gdi_objects = &state.gdi_objects;
pub const gdi_object_count = &state.gdi_object_count;
pub const gdi_mutex = &state.gdi_mutex;
pub const dc_entries = &state.dc_entries;
pub const dc_count = &state.dc_count;

/// Registers GDI32.dll built-in exports in the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "GDI32.dll";
    const stub = @import("shared.zig");

    // Object Management (object.zig)
    try environment.addBuiltinExportComptime(m, "GetStockObject", object.GetStockObject);
    try environment.addBuiltinExportComptime(m, "SelectObject", object.SelectObject);
    try environment.addBuiltinExportComptime(m, "DeleteObject", object.stub_DeleteObject);
    try environment.addBuiltinExportComptime(m, "CreateSolidBrush", object.CreateSolidBrush);
    try environment.addBuiltinExportComptime(m, "CreatePen", object.CreatePen);
    try environment.addBuiltinExportComptime(m, "CreateFontIndirectA", object.CreateFontIndirectA);
    try environment.addBuiltinExportComptime(m, "CreateCompatibleBitmap", object.CreateCompatibleBitmap);
    try environment.addBuiltinExportComptime(m, "CreateBitmap", object.stub_CreateBitmap);
    try environment.addBuiltinExportComptime(m, "CreateDIBSection", object.CreateDIBSection);
    try environment.addBuiltinExportComptime(m, "GetObjectA", object.GetObjectA);
    try environment.addBuiltinExportComptime(m, "GetObjectType", object.GetObjectType);
    try environment.addBuiltinExportComptime(m, "GetCurrentObject", object.GetCurrentObject);
    try environment.addBuiltinExportComptime(m, "CreatePalette", object.stub_CreatePalette);
    try environment.addBuiltinExportComptime(m, "SelectPalette", object.stub_SelectPalette);
    try environment.addBuiltinExportComptime(m, "RealizePalette", object.stub_RealizePalette);
    try environment.addBuiltinExportComptime(m, "CreateRectRgn", object.stub_CreateRectRgn);
    try environment.addBuiltinExportComptime(m, "CreateBrushIndirect", object.CreateBrushIndirect);
    try environment.addBuiltinExportComptime(m, "CreatePenIndirect", object.CreatePenIndirect);
    try environment.addBuiltinExportComptime(m, "CreateFontA", object.CreateFontA);
    try environment.addBuiltinExportComptime(m, "SetPaletteEntries", object.stub_SetPaletteEntries);
    try environment.addBuiltinExportComptime(m, "UnrealizeObject", object.stub_UnrealizeObject);
    try environment.addBuiltinExportComptime(m, "CreateHalftonePalette", object.CreateHalftonePalette);
    try environment.addBuiltinExportComptime(m, "CreatePatternBrush", object.CreatePatternBrush);
    try environment.addBuiltinExportComptime(m, "CreateFontIndirectW", object.CreateFontIndirectW);
    try environment.addBuiltinExportComptime(m, "GetObjectW", object.GetObjectW);

    // Device Context (dc.zig)
    try environment.addBuiltinExportComptime(m, "GetDeviceCaps", dc.GetDeviceCaps);
    try environment.addBuiltinExportComptime(m, "CreateCompatibleDC", dc.CreateCompatibleDC);
    try environment.addBuiltinExportComptime(m, "DeleteDC", dc.stub_DeleteDC);
    try environment.addBuiltinExportComptime(m, "SaveDC", dc.SaveDC);
    try environment.addBuiltinExportComptime(m, "RestoreDC", dc.RestoreDC);
    try environment.addBuiltinExportComptime(m, "SetBkMode", dc.SetBkMode);
    try environment.addBuiltinExportComptime(m, "SetBkColor", dc.SetBkColor);
    try environment.addBuiltinExportComptime(m, "SetTextColor", dc.SetTextColor);
    try environment.addBuiltinExportComptime(m, "GetTextColor", dc.GetTextColor);
    try environment.addBuiltinExportComptime(m, "SetStretchBltMode", dc.SetStretchBltMode);
    try environment.addBuiltinExportComptime(m, "SetMapMode", dc.SetMapMode);
    try environment.addBuiltinExportComptime(m, "SetROP2", dc.SetROP2);
    try environment.addBuiltinExportComptime(m, "GetTextMetricsA", dc.GetTextMetricsA);
    try environment.addBuiltinExportComptime(m, "GetTextMetricsW", dc.GetTextMetricsW);
    try environment.addBuiltinExportComptime(m, "GetTextExtentPoint32A", dc.GetTextExtentPoint32A);
    try environment.addBuiltinExportComptime(m, "GetTextExtentPoint32W", dc.GetTextExtentPoint32W);
    try environment.addBuiltinExportComptime(m, "SetTextAlign", dc.SetTextAlign);
    try environment.addBuiltinExportComptime(m, "CreateDCA", dc.CreateDCA);
    try environment.addBuiltinExportComptime(m, "GetNearestColor", dc.stub_GetNearestColor);
    try environment.addBuiltinExportComptime(m, "UpdateColors", dc.stub_UpdateColors);
    try environment.addBuiltinExportComptime(m, "GetTextExtentExPointA", dc.GetTextExtentExPointA);
    try environment.addBuiltinExportComptime(m, "GetCharacterPlacementW", dc.stub_GetCharacterPlacementW);
    try environment.addBuiltinExportComptime(m, "TranslateCharsetInfo", dc.stub_TranslateCharsetInfo);
    try environment.addBuiltinExportComptime(m, "GetCharWidthA", dc.GetCharWidthA);
    try environment.addBuiltinExportComptime(m, "GetCharWidth32A", dc.GetCharWidthA);
    try environment.addBuiltinExportComptime(m, "GetCharWidthW", dc.GetCharWidthA);
    try environment.addBuiltinExportComptime(m, "GetCharWidth32W", dc.GetCharWidthA);
    try environment.addBuiltinExportComptime(m, "SetWindowExtEx", dc.SetWindowExtEx);
    try environment.addBuiltinExportComptime(m, "SetViewportExtEx", dc.SetViewportExtEx);
    try environment.addBuiltinExportComptime(m, "RectVisible", dc.stub_RectVisible);
    try environment.addBuiltinExportComptime(m, "GetBkMode", dc.GetBkMode);
    try environment.addBuiltinExportComptime(m, "GetBkColor", dc.GetBkColor);
    try environment.addBuiltinExportComptime(m, "CreateDCW", dc.CreateDCA);
    try environment.addBuiltinExportComptime(m, "CreateICW", dc.CreateDCA);

    // Drawing & Blitting (drawing.zig)
    try environment.addBuiltinExportComptime(m, "BitBlt", drawing.BitBlt);
    try environment.addBuiltinExportComptime(m, "StretchBlt", drawing.StretchBlt);
    try environment.addBuiltinExportComptime(m, "StretchDIBits", drawing.StretchDIBits);
    try environment.addBuiltinExportComptime(m, "TextOutA", drawing.TextOutA);
    try environment.addBuiltinExportComptime(m, "TextOutW", drawing.TextOutW);
    try environment.addBuiltinExportComptime(m, "SetPixel", drawing.SetPixel);
    try environment.addBuiltinExportComptime(m, "GetPixel", drawing.GetPixel);
    try environment.addBuiltinExportComptime(m, "MoveToEx", drawing.MoveToEx);
    try environment.addBuiltinExportComptime(m, "LineTo", drawing.LineTo);
    try environment.addBuiltinExportComptime(m, "Rectangle", drawing.Rectangle);
    try environment.addBuiltinExportComptime(m, "SetDIBitsToDevice", drawing.SetDIBitsToDevice);
    try environment.addBuiltinExportComptime(m, "GetDIBits", drawing.stub_GetDIBits);
    try environment.addBuiltinExportComptime(m, "PatBlt", drawing.PatBlt);
    try environment.addBuiltinExportComptime(m, "ExtTextOutA", drawing.ExtTextOutA);
    try environment.addBuiltinExportComptime(m, "ExtTextOutW", drawing.ExtTextOutW);
    try environment.addBuiltinExportComptime(m, "IntersectClipRect", drawing.stub_IntersectClipRect);
    try environment.addBuiltinExportComptime(m, "ExcludeClipRect", drawing.stub_ExcludeClipRect);
    try environment.addBuiltinExportComptime(m, "CombineRgn", drawing.stub_CombineRgn);
    try environment.addBuiltinExportComptime(m, "Ellipse", drawing.Ellipse);
    try environment.addBuiltinExportComptime(m, "RoundRect", drawing.RoundRect);
    try environment.addBuiltinExportComptime(m, "Polygon", drawing.Polygon);
    try environment.addBuiltinExportComptime(m, "Polyline", drawing.Polyline);

    // Generic stubs for unimplemented GDI32 functions
    try environment.addBuiltinExportComptime(m, "StartDocW", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "SetAbortProc", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "StartPage", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "EndPage", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "EndDoc", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "LPtoDP", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "EnumFontsW", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "GetTextFaceA", dc.GetTextFaceA);
    try environment.addBuiltinExportComptime(m, "GetTextFaceW", dc.GetTextFaceW);
    try environment.addBuiltinExportComptime(m, "SetBrushOrgEx", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "GetPaletteEntries", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "GetTextExtentPointW", dc.GetTextExtentPoint32W);
    try environment.addBuiltinExportComptime(m, "PtVisible", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "CreateDIBitmap", stub.stub_args(6));
    try environment.addBuiltinExportComptime(m, "PlayMetaFile", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "SetRectRgn", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "FillRgn", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "Escape", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "EnumFontFamiliesExA", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "EnumFontFamiliesExW", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "EnumFontFamiliesW", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "SetWindowOrgEx", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "SetEnhMetaFileBits", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "EnumMetaFile", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "PlayMetaFileRecord", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "PlayEnhMetaFile", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "SetViewportOrgEx", dc.SetViewportOrgEx);
    try environment.addBuiltinExportComptime(m, "GetEnhMetaFileHeader", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "GetBitmapBits", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "GetEnhMetaFileBits", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "GetMetaFileBitsEx", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "DeleteEnhMetaFile", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "GetTextExtentPointA", dc.GetTextExtentPoint32A);
    try environment.addBuiltinExportComptime(m, "SetMetaFileBitsEx", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "CreateBitmapIndirect", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "SetBitmapDimensionEx", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "CreatePolygonRgn", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "ExtFloodFill", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "OffsetRgn", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "GetDIBColorTable", object.GetDIBColorTable);
    try environment.addBuiltinExportComptime(m, "SetDIBColorTable", object.SetDIBColorTable);
    try environment.addBuiltinExportComptime(m, "GetNearestPaletteIndex", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "ResizePalette", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "SetDIBits", stub.stub_args(7));
    try environment.addBuiltinExportComptime(m, "CreateRectRgnIndirect", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "PolyBezier", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "LineDDA", stub.stub_args(6));
    try environment.addBuiltinExportComptime(m, "GetLayout", stub.stub_args(1));
    try environment.addBuiltinExportComptime(m, "SetLayout", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "DPtoLP", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "ScaleWindowExtEx", stub.stub_args(6));

    // --- Unicode (W) GDI32 stubs ---
    try environment.addBuiltinExportComptime(m, "GetTextExtentExPointW", dc.GetTextExtentExPointA);
    try environment.addBuiltinExportComptime(m, "CreateFontW", object.CreateFontW);

    // --- hgb.exe GDI32 stubs ---
    try environment.addBuiltinExportComptime(m, "GetWindowOrgEx", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "GetSystemPaletteEntries", stub.stub_args(4));
    try environment.addBuiltinExportComptime(m, "GetCurrentPositionEx", dc.GetCurrentPositionEx);
    try environment.addBuiltinExportComptime(m, "EnumFontsA", object.EnumFontsA);

    try environment.addBuiltinExportComptime(m, "StartDocA", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "SelectClipRgn", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "PtInRegion", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "GetWinMetaFileBits", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "GetTextAlign", dc.GetTextAlign);
    try environment.addBuiltinExportComptime(m, "GetEnhMetaFilePaletteEntries", stub.stub_args(3));
    try environment.addBuiltinExportComptime(m, "GetClipRgn", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "GetClipBox", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "GdiFlush", stub.stub_args(0));
    try environment.addBuiltinExportComptime(m, "ExtCreatePen", stub.stub_args(5));
    try environment.addBuiltinExportComptime(m, "CreateICA", dc.CreateDCA);
    try environment.addBuiltinExportComptime(m, "CopyEnhMetaFileA", stub.stub_args(2));
    try environment.addBuiltinExportComptime(m, "AbortDoc", stub.stub_args(1));
}

test "GDI32 pops the argument bytes the SDK declares" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const Case = struct { []const u8, u32 };
    for ([_]Case{
        .{ "BitBlt", 9 },           .{ "StretchBlt", 11 },            .{ "StretchDIBits", 13 },
        .{ "SetDIBits", 7 },        .{ "GetDIBits", 7 },              .{ "SetDIBitsToDevice", 12 },
        .{ "SetDIBColorTable", 4 }, .{ "GetCharacterPlacementW", 6 }, .{ "GetObjectW", 3 },
    }) |case| {
        const name, const arguments = case;
        try std.testing.expectEqual(arguments * 4, environment.resolveExport("GDI32.dll", name).?.param_bytes);
    }
    // USER32 exports it, GDI32 does not.
    try std.testing.expect(environment.resolveExport("GDI32.dll", "LoadImageA") == null);
}

test "GetTextExtentPoint measures like GetTextExtentPoint32" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    inline for (.{ "A", "W" }) |suffix| {
        const old = environment.resolveExport("GDI32.dll", "GetTextExtentPoint" ++ suffix).?;
        try std.testing.expectEqual(environment.resolveExport("GDI32.dll", "GetTextExtentPoint32" ++ suffix).?.addr, old.addr);
    }
}

test "a blit is bounded by the DIB's allocation, not its declared 4bpp size" {
    // 24bpp 256x256: three bytes per pixel, so the allocation is 196608 while
    // width * height * 4 would claim 262144.
    try std.testing.expectEqual(@as(usize, 256 * 256 * 3), dibPixelLen(&.{
        .handle = 1,
        .buffer = 0,
        .width = 256,
        .height = 256,
        .bpp = 24,
        .alloc_len = 256 * 256 * 3,
        .owned = true,
    }));
    // A caller-registered buffer records no length and is 32bpp scratch.
    try std.testing.expectEqual(@as(usize, 2 * 2 * 4), dibPixelLen(&.{
        .handle = 1,
        .buffer = 0,
        .width = 2,
        .height = 2,
        .bpp = 32,
    }));
    // Dimensions whose product overflows the address space saturate instead
    // of wrapping to a small bound.
    try std.testing.expectEqual(std.math.maxInt(usize), dibPixelLen(&.{
        .handle = 1,
        .buffer = 0,
        .width = std.math.maxInt(u32),
        .height = std.math.maxInt(u32),
        .bpp = 32,
        .alloc_len = 0,
    }));
}

test "dibSurface is bounded by the recorded allocation, not by 4 bytes per pixel" {
    // CreateDIBSection honours the guest's biBitCount, so an 8bpp DIB holds
    // one byte per pixel. Slicing it at width*height*4 handed every consumer
    // a span three quarters of an allocation past its end.
    var bytes: [64 * 64]u8 = undefined;
    const dib: DibInfo = .{
        .handle = 1,
        .buffer = @intFromPtr(&bytes),
        .width = 64,
        .height = 64,
        .bpp = 8,
        .alloc_len = bytes.len,
        .owned = false,
    };
    try std.testing.expectEqual(bytes.len, dibSurface(&dib).len);

    // A 32bpp DIB is allocated at exactly width*height*4 and reaches it.
    var wide: [32 * 32 * 4]u8 = undefined;
    const wide_dib: DibInfo = .{
        .handle = 2,
        .buffer = @intFromPtr(&wide),
        .width = 32,
        .height = 32,
        .bpp = 32,
        .alloc_len = wide.len,
        .owned = false,
    };
    try std.testing.expectEqual(wide.len, dibSurface(&wide_dib).len);

    // An under-allocated registration (a caller-owned buffer smaller than its
    // declared dimensions) is clamped down to what actually exists.
    const short: DibInfo = .{
        .handle = 3,
        .buffer = @intFromPtr(&wide),
        .width = 32,
        .height = 32,
        .bpp = 32,
        .alloc_len = 16,
        .owned = false,
    };
    try std.testing.expectEqual(@as(usize, 16), dibSurface(&short).len);

    // An untracked registration (alloc_len 0) has no allocation to check
    // against, so it keeps the nominal size.
    const untracked: DibInfo = .{
        .handle = 4,
        .buffer = @intFromPtr(&wide),
        .width = 8,
        .height = 8,
        .bpp = 32,
        .alloc_len = 0,
        .owned = false,
    };
    try std.testing.expectEqual(@as(usize, 8 * 8 * 4), dibSurface(&untracked).len);
}

test "FontData tmHeight and aveCharWidth survive an extreme lfHeight" {
    // lfHeight is a guest i32: INT32_MIN has no positive counterpart to
    // negate, and 46x a large height overflows the average-width product.
    // Both clamp to a height the metrics can be derived from, never trap.
    const min_font: FontData = .{ .height = std.math.minInt(i32) };
    // Pin the clamp itself: tmHeight clamps to 0x0100_0000, not merely
    // "positive" — a clamp at any other bound (or none, wrapping negative)
    // keeps > 0 for some values while breaking every text metric derived
    // from it. aveCharWidth is then 0x0100_0000 * 46 / 100 = 7717519.
    try std.testing.expectEqual(@as(i32, 0x0100_0000), min_font.tmHeight());
    try std.testing.expectEqual(@as(i32, 7717519), min_font.aveCharWidth());

    const huge_font: FontData = .{ .height = std.math.maxInt(i32) };
    try std.testing.expectEqual(huge_font.tmHeight(), min_font.tmHeight());
    try std.testing.expectEqual(huge_font.aveCharWidth(), min_font.aveCharWidth());

    const min_height: FontData = .{ .height = -0x40000000 };
    try std.testing.expectEqual(huge_font.tmHeight(), min_height.tmHeight());

    // An ordinary font keeps the documented 0.46 ratio and the 13px default.
    const normal: FontData = .{ .height = 13 };
    try std.testing.expectEqual(@as(i32, 13), normal.tmHeight());
    try std.testing.expectEqual(@as(i32, 5), normal.aveCharWidth());
    const default_font: FontData = .{};
    try std.testing.expectEqual(@as(i32, 13), default_font.tmHeight());
}

test "dibRowStride keeps the fractional byte of a sub-byte DIB" {
    // (((width * bit_count) + 31) / 32) * 4. A byte-rounded stride is 0 for
    // every 1bpp and 4bpp width, so CreateDIBSection allocated nothing.
    try std.testing.expectEqual(@as(u64, 4), dibRowStride(1, 1));
    try std.testing.expectEqual(@as(u64, 4), dibRowStride(32, 1));
    try std.testing.expectEqual(@as(u64, 8), dibRowStride(33, 1));
    try std.testing.expectEqual(@as(u64, 4), dibRowStride(1, 4));
    try std.testing.expectEqual(@as(u64, 8), dibRowStride(9, 4));
    try std.testing.expectEqual(@as(u64, 52), dibRowStride(100, 4));
    // 8bpp and above already agreed with the byte-rounded formula.
    try std.testing.expectEqual(@as(u64, 4), dibRowStride(1, 8));
    try std.testing.expectEqual(@as(u64, 4), dibRowStride(1, 24));
    try std.testing.expectEqual(@as(u64, 96), dibRowStride(32, 24));
    try std.testing.expectEqual(@as(u64, 128), dibRowStride(32, 32));
    // A bit count of 0 is the 32bpp default the callers assumed.
    try std.testing.expectEqual(dibRowStride(32, 32), dibRowStride(32, 0));
}

test "retry: registerObject/registerDc for same handle twice keep one entry" {
    const testing = std.testing;
    const handle: usize = 0xA0D1;
    try testing.expect(registerObject(.{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x11, .style = 0 } } }));
    try testing.expect(registerObject(.{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x22, .style = 0 } } }));
    var matches: usize = 0;
    {
        gdi_mutex.lock();
        defer gdi_mutex.unlock();
        for (gdi_objects[0..gdi_object_count.*]) |e| {
            if (e.handle == handle) matches += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), matches);
    try testing.expectEqual(@as(u32, 0x22), copyObject(handle).?.data.brush.color);
    try testing.expect(unregisterObject(handle));
    try testing.expect(copyObject(handle) == null);

    const dc_handle: usize = 0xA0D2;
    defer _ = unregisterDc(dc_handle);
    try testing.expect(registerDc(dc_handle));
    try testing.expect(registerDc(dc_handle));
    matches = 0;
    {
        gdi_mutex.lock();
        defer gdi_mutex.unlock();
        for (dc_entries[0..dc_count.*]) |e| {
            if (e.handle == dc_handle) matches += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), matches);
}
