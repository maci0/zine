const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

const platform = @import("../../platform.zig");
const crt_fmt = @import("../msvcrt/fmt.zig");

/// Implementation status: Partially implemented (CRT formatter, 1024-character limit).
/// wsprintf is cdecl even though it is exported by USER32.
pub const wsprintfA = if (platform.is_x86) wsprintfANative else wsprintfAThunk;
pub const wsprintfW = if (platform.is_x86) wsprintfWNative else wsprintfWThunk;

fn wsprintfANative(out: [*]u8, format: [*:0]const u8, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return wsprintfAThunk(out, format, crt_fmt.va_list_to_usize(ap));
}

fn wsprintfWNative(out: [*]u16, format: [*:0]const u16, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return wsprintfWThunk(out, format, crt_fmt.va_list_to_usize(ap));
}

fn wsprintfAThunk(out: [*]u8, format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return crt_fmt.vsnprintf(out, 1024, format, @ptrFromInt(ap));
}

fn wsprintfWThunk(out: [*]u16, format: [*:0]const u16, ap: usize) callconv(.c) i32 {
    return crt_fmt.vsnwprintf(out, 1024, format, @ptrFromInt(ap));
}

/// Implementation status: Partially implemented (same formatter as wsprintf).
pub fn wvsprintfA(out: [*]u8, format: [*:0]const u8, ap: [*]const u32) callconv(w32cc.WINAPI) i32 {
    return crt_fmt.vsnprintf(out, 1024, format, ap);
}

/// Implementation status: Partially implemented (same formatter as wsprintf).
pub fn wvsprintfW(out: [*]u16, format: [*:0]const u16, ap: [*]const u32) callconv(w32cc.WINAPI) i32 {
    return crt_fmt.vsnwprintf(out, 1024, format, ap);
}

const dc = @import("../gdi32/dc.zig");
const gdi32 = @import("../gdi32.zig");
const drawing = @import("../gdi32/drawing.zig");

fn selectedFont(hdc: usize) ?gdi32.FontData {
    const entry = gdi32.copyDc(hdc) orelse return null;
    const object = gdi32.copyObject(entry.font) orelse return null;
    return if (object.obj_type == .Font) object.data.font else null;
}

/// DrawTextA: formats text within a rectangle, supports DT_CALCRECT and basic alignment.
/// Implementation status: Partially implemented (calculates rect, draws placeholder)
pub fn DrawTextA(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, fmt: u32) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span(lpchText).len);
    return drawText(hdc, lpchText, len, lprc, fmt, drawing.TextOutA);
}

/// Wide twin of DrawTextA: `cchText` and the measured width count UTF-16 units.
/// Implementation status: Partially implemented (calculates rect, draws placeholder)
pub fn DrawTextW(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, fmt: u32) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span_w(lpchText).len);
    return drawText(hdc, lpchText, len, lprc, fmt, drawing.TextOutW);
}

fn drawText(hdc: usize, lpchText: usize, len: i32, lprc: usize, fmt: u32, textOut: *const @TypeOf(drawing.TextOutA)) i32 {
    // DT_CALCRECT = 0x0400 — compute rect but don't draw
    const DT_CALCRECT: u32 = 0x0400;

    // Get font metrics for height calculation
    const font = selectedFont(hdc);
    const fh = if (font) |f| f.tmHeight() else 13;
    const aw = if (font) |f| f.aveCharWidth() else 6;

    // Calculate bounding rect
    const text_width = len * aw;
    const text_height = fh;

    if (lprc != 0) {
        const rect = @as(*align(1) w32.RECT, @ptrFromInt(trace.addr(lprc)));
        if (fmt & DT_CALCRECT != 0) {
            rect.bottom = rect.top + text_height;
            rect.right = rect.left + text_width;
        } else {
            _ = textOut(hdc, rect.left, rect.top, lpchText, len);
        }
    }

    return text_height;
}

/// Draws gray text at (X, Y), or what `lpOutputFunc(hdc, lpData, nCount)` draws
/// into a memory DC. Implementation status: Partially implemented (`hBrush` is
/// ignored: the text is always the system gray).
pub fn GrayStringA(hDC: usize, hBrush: usize, lpOutputFunc: usize, lpData: usize, nCount: i32, X: i32, Y: i32, nWidth: i32, nHeight: i32) callconv(w32cc.WINAPI) i32 {
    _ = hBrush;
    return grayString(hDC, lpOutputFunc, lpData, nCount, X, Y, nWidth, nHeight, false);
}

/// Wide twin of GrayStringA.
pub fn GrayStringW(hDC: usize, hBrush: usize, lpOutputFunc: usize, lpData: usize, nCount: i32, X: i32, Y: i32, nWidth: i32, nHeight: i32) callconv(w32cc.WINAPI) i32 {
    _ = hBrush;
    return grayString(hDC, lpOutputFunc, lpData, nCount, X, Y, nWidth, nHeight, true);
}

fn grayString(hdc: usize, output: usize, data: usize, count: i32, x: i32, y: i32, width: i32, height: i32, wide: bool) i32 {
    const COLOR_GRAYTEXT: u32 = 0x00808080;
    // With no count, or no size, `data` is a string whatever draws it.
    const len: i32 = if (count != 0 or data == 0) count else @intCast(if (wide) trace.c_span_w(data).len else trace.c_span(data).len);
    if (output == 0) {
        const old_color = dc.SetTextColor(hdc, COLOR_GRAYTEXT);
        defer _ = dc.SetTextColor(hdc, old_color);
        return if (wide) drawing.TextOutW(hdc, x, y, data, len) else drawing.TextOutA(hdc, x, y, data, len);
    }
    const object = @import("../gdi32/object.zig");
    var size: w32.SIZE = .{ .cx = width, .cy = height };
    if (width == 0 or height == 0) {
        const font = selectedFont(hdc) orelse gdi32.FontData{};
        if (width == 0) size.cx = font.advanceWidth(@max(len, 0));
        if (height == 0) size.cy = font.tmHeight();
    }
    const memory_dc = dc.CreateCompatibleDC(hdc);
    if (memory_dc == 0) return 0;
    defer _ = dc.stub_DeleteDC(memory_dc);
    const bitmap = object.CreateCompatibleBitmap(hdc, size.cx, size.cy);
    if (bitmap == 0) return 0;
    defer _ = object.stub_DeleteObject(bitmap);
    const old_bitmap = object.SelectObject(memory_dc, bitmap);
    defer _ = object.SelectObject(memory_dc, old_bitmap);
    const font = object.GetCurrentObject(hdc, 6); // OBJ_FONT
    if (font != 0) _ = object.SelectObject(memory_dc, font);
    _ = drawing.PatBlt(memory_dc, 0, 0, size.cx, size.cy, 0x00FF0062); // WHITENESS
    _ = dc.SetBkMode(memory_dc, 1); // TRANSPARENT
    _ = dc.SetTextColor(memory_dc, COLOR_GRAYTEXT);
    const drawn = @import("../com.zig").callGuest(output, .{ memory_dc, data, @as(u32, @bitCast(len)) });
    // A count of -1 shows the image even when the callback returns FALSE.
    if (drawn == 0 and count != -1) return 0;
    // SRCAND: the white around the text leaves the destination as it is.
    _ = drawing.BitBlt(hdc, x, y, size.cx, size.cy, memory_dc, 0, 0, 0x008800C6);
    return @intFromBool(drawn != 0);
}

test "USER32 formatters use cdecl variadics and stdcall argument lists" {
    const testing = std.testing;
    var narrow: [1024]u8 = undefined;
    var wide: [1024]u16 = undefined;
    const args = [_]u32{42};
    try testing.expectEqual(@as(i32, 2), wvsprintfA(&narrow, "%u", &args));
    try testing.expectEqualStrings("42", std.mem.sliceTo(&narrow, 0));
    const wide_fmt = [_:0]u16{ '%', 'u' };
    try testing.expectEqual(@as(i32, 2), wvsprintfW(&wide, &wide_fmt, &args));
    try testing.expectEqualSlices(u16, &.{ '4', '2', 0 }, wide[0..3]);
    if (comptime platform.is_native and platform.is_x86) {
        try testing.expectEqual(@as(i32, 2), wsprintfA(&narrow, "%u", @as(u32, 42)));
        try testing.expectEqual(@as(i32, 2), wsprintfW(&wide, &wide_fmt, @as(u32, 42)));
    }
}

test "DrawTextW measures UTF-16 units like DrawTextA measures bytes" {
    const DT_CALCRECT: u32 = 0x0400;
    var narrow = std.mem.zeroes(w32.RECT);
    var wide = std.mem.zeroes(w32.RECT);
    _ = DrawTextA(0, @intFromPtr("Hello"), -1, @intFromPtr(&narrow), DT_CALCRECT);
    const text = std.unicode.utf8ToUtf16LeStringLiteral("Hello");
    _ = DrawTextW(0, @intFromPtr(text), -1, @intFromPtr(&wide), DT_CALCRECT);
    try std.testing.expect(narrow.right > 0);
    try std.testing.expectEqual(narrow, wide);
}
