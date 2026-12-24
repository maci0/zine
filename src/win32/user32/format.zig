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

/// Lays text out in a rectangle, or measures it with DT_CALCRECT.
/// Implementation status: Partially implemented (line breaks and alignment; no
/// word wrap, tabs, ellipsis, clipping or `&` prefixes)
pub fn DrawTextA(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, fmt: u32) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span(lpchText).len);
    return drawText(u8, hdc, lpchText, len, lprc, fmt);
}

/// Wide twin of DrawTextA: `cchText` and the measured width count UTF-16 units.
/// Implementation status: Partially implemented (as DrawTextA)
pub fn DrawTextW(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, fmt: u32) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span_w(lpchText).len);
    return drawText(u16, hdc, lpchText, len, lprc, fmt);
}

const DT_CENTER: u32 = 0x0001;
const DT_RIGHT: u32 = 0x0002;
const DT_VCENTER: u32 = 0x0004;
const DT_BOTTOM: u32 = 0x0008;
const DT_SINGLELINE: u32 = 0x0020;
const DT_CALCRECT: u32 = 0x0400;

fn drawText(comptime Unit: type, hdc: usize, lpchText: usize, len: i32, lprc: usize, fmt: u32) i32 {
    const face = @import("../gdi32/font5x7.zig");
    const font = selectedFont(hdc) orelse gdi32.FontData{ .height = 13, .width = 6 };
    const line_height = font.tmHeight();
    if (lpchText == 0 or lprc == 0) return line_height;
    const text = @as([*]align(1) const Unit, @ptrFromInt(trace.addr(lpchText)))[0..@intCast(len)];
    const rect = @as(*align(1) w32.RECT, @ptrFromInt(trace.addr(lprc)));
    const single = fmt & DT_SINGLELINE != 0;

    // Vertical alignment applies to a single line only. Placement uses the
    // size of the drawn face, which does not follow the selected font.
    const offset: i32 = if (!single or fmt & DT_CALCRECT != 0)
        0
    else if (fmt & DT_VCENTER != 0)
        @divTrunc(rect.bottom -| rect.top -| face.glyph_height, 2)
    else if (fmt & DT_BOTTOM != 0)
        rect.bottom -| rect.top -| face.glyph_height
    else
        0;

    var widest: i32 = 0;
    var height: i32 = 0;
    var start: usize = 0;
    while (true) {
        const newline = if (single) null else for (text[start..], start..) |unit, i| {
            if (unit == '\n') break i;
        } else null;
        var end = newline orelse text.len;
        const next = end + 1;
        if (newline != null and end > start and text[end - 1] == '\r') end -= 1;
        const count: i32 = @intCast(end - start);
        if (fmt & DT_CALCRECT != 0) {
            widest = @max(widest, font.advanceWidth(count));
        } else {
            const spare = rect.right -| rect.left -| count *| face.glyph_width;
            const indent = if (fmt & DT_CENTER != 0) @divTrunc(spare, 2) else if (fmt & DT_RIGHT != 0) spare else 0;
            const at = lpchText + start * @sizeOf(Unit);
            const textOut = if (Unit == u8) drawing.TextOutA else drawing.TextOutW;
            _ = textOut(hdc, rect.left +| indent, rect.top +| offset +| height, at, count);
        }
        height +|= line_height;
        if (newline == null or next == text.len) break;
        start = next;
    }
    if (fmt & DT_CALCRECT != 0) {
        rect.right = rect.left +| widest;
        rect.bottom = rect.top +| height;
    }
    return height +| offset;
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
    var narrow = std.mem.zeroes(w32.RECT);
    var wide = std.mem.zeroes(w32.RECT);
    _ = DrawTextA(0, @intFromPtr("Hello"), -1, @intFromPtr(&narrow), DT_CALCRECT);
    const text = std.unicode.utf8ToUtf16LeStringLiteral("Hello");
    _ = DrawTextW(0, @intFromPtr(text), -1, @intFromPtr(&wide), DT_CALCRECT);
    try std.testing.expect(narrow.right > 0);
    try std.testing.expectEqual(narrow, wide);
}

test "DrawText places each line by its alignment flags" {
    const testing = std.testing;
    const object = @import("../gdi32/object.zig");
    const hdc = dc.CreateCompatibleDC(0);
    defer _ = dc.stub_DeleteDC(hdc);
    const bitmap = object.CreateCompatibleBitmap(hdc, 40, 40);
    defer _ = object.stub_DeleteObject(bitmap);
    const old = object.SelectObject(hdc, bitmap);
    defer _ = object.SelectObject(hdc, old);
    _ = dc.SetBkMode(hdc, 1); // TRANSPARENT
    _ = dc.SetTextColor(hdc, 0x00FFFFFF);

    // "H" fills columns 0 and 4 and rows 0 to 6 of its 6x7 cell.
    const cases = [_]struct { text: [:0]const u8, flags: u32, x: i32, y: i32 }{
        .{ .text = "H", .flags = 0, .x = 0, .y = 0 },
        .{ .text = "H", .flags = DT_CENTER, .x = 17, .y = 0 },
        .{ .text = "H", .flags = DT_RIGHT, .x = 34, .y = 0 },
        .{ .text = "H", .flags = DT_VCENTER, .x = 0, .y = 0 }, // needs DT_SINGLELINE
        .{ .text = "H", .flags = DT_CENTER | DT_VCENTER | DT_SINGLELINE, .x = 17, .y = 16 },
        .{ .text = "H", .flags = DT_BOTTOM | DT_SINGLELINE, .x = 0, .y = 33 },
        .{ .text = " \r\nH", .flags = DT_RIGHT, .x = 34, .y = 13 },
    };
    for (cases) |case| {
        _ = drawing.PatBlt(hdc, 0, 0, 40, 40, 0x00000042); // BLACKNESS
        var rect: w32.RECT = .{ .left = 0, .top = 0, .right = 40, .bottom = 40 };
        _ = DrawTextA(hdc, @intFromPtr(case.text.ptr), -1, @intFromPtr(&rect), case.flags);
        const first = for (0..40 * 40) |i| {
            if (drawing.GetPixel(hdc, @intCast(i % 40), @intCast(i / 40)) & 0xFFFFFF != 0) break i;
        } else return error.NothingDrawn;
        try testing.expectEqual([2]i32{ case.x, case.y }, .{ @as(i32, @intCast(first % 40)), @as(i32, @intCast(first / 40)) });
    }

    var rect: w32.RECT = .{ .left = 5, .top = 5, .right = 0, .bottom = 0 };
    const height = DrawTextA(hdc, @intFromPtr("ab\nabcd\n"), -1, @intFromPtr(&rect), DT_CALCRECT);
    var one: w32.RECT = .{ .left = 5, .top = 5, .right = 0, .bottom = 0 };
    const line = DrawTextA(hdc, @intFromPtr("abcd"), -1, @intFromPtr(&one), DT_CALCRECT);
    try testing.expectEqual(2 * line, height);
    try testing.expectEqual(one.right, rect.right);
    try testing.expectEqual(5 + height, rect.bottom);
}
