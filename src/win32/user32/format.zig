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
const drawing = @import("../gdi32/drawing.zig");
const Font = @import("../gdi32/font.zig").Font;

/// The stops of TabbedTextOut: none are eight average characters apart, one is their
/// distance, more are their places.
const TabStops = struct {
    distance: i32,
    places: []align(1) const i32,

    fn of(font: Font, count: i32, list: usize) TabStops {
        const places: []align(1) const i32 = if (count <= 0 or list == 0) &.{} else @as([*]align(1) const i32, @ptrFromInt(trace.addr(list)))[0..@intCast(@min(count, 256))];
        const distance = if (places.len == 1) places[0] else 8 *| font.averageWidth();
        return .{ .distance = @max(1, @as(i32, @intCast(@min(@abs(distance), std.math.maxInt(i32))))), .places = if (places.len == 1) &.{} else places };
    }

    /// The first stop to the right of `x`, measured from the origin of the stops.
    fn after(self: TabStops, x: i32) i32 {
        for (self.places) |place| if (place > x) return place;
        return (@divFloor(x, self.distance) +| 1) *| self.distance;
    }
};

/// The size of a text with tabs, and the text itself at `at` if there is one.
fn tabbedText(comptime Unit: type, hdc: usize, at: ?[2]i32, string: usize, count: i32, stop_count: i32, stop_list: usize, origin: i32) i32 {
    if (string == 0 or count == 0) return 0;
    const font: Font = .of(hdc);
    const all = if (Unit == u8) trace.c_span(string) else trace.c_span_w(string);
    const text = if (count < 0) all else @as([*]align(1) const Unit, @ptrFromInt(trace.addr(string)))[0..@intCast(@min(count, 8192))];
    const stops: TabStops = .of(font, stop_count, stop_list);
    const left = if (at) |place| place[0] else 0;
    // The stops count from the origin, which is not where the text starts.
    const shift = if (at == null) 0 else left -| origin;
    var x: i32 = 0;
    var start: usize = 0;
    while (true) {
        const end = for (text[start..], start..) |unit, i| {
            if (unit == '\t') break i;
        } else text.len;
        const part = text[start..end];
        if (at) |place| if (part.len > 0) {
            const address = string + start * @sizeOf(Unit);
            const length: i32 = @intCast(part.len);
            _ = if (Unit == u8) drawing.TextOutA(hdc, left +| x, place[1], address, length) else drawing.TextOutW(hdc, left +| x, place[1], address, length);
        };
        x +|= font.measure(Unit, part);
        if (end == text.len) break;
        x = stops.after(x +| shift) -| shift;
        start = end + 1;
    }
    const width: u16 = @intCast(std.math.clamp(x, 0, 0xFFFF));
    const height: u16 = @intCast(std.math.clamp(font.lineHeight(), 0, 0xFFFF));
    return @bitCast(@as(u32, height) << 16 | width);
}

/// Partially implemented: as every text, on the left whatever SetTextAlign says of tabs.
pub fn TabbedTextOutA(hdc: usize, x: i32, y: i32, lpString: usize, nCount: i32, nTabPositions: i32, lpnTabStopPositions: usize, nTabOrigin: i32) callconv(w32cc.WINAPI) i32 {
    return tabbedText(u8, hdc, .{ x, y }, lpString, nCount, nTabPositions, lpnTabStopPositions, nTabOrigin);
}

pub fn TabbedTextOutW(hdc: usize, x: i32, y: i32, lpString: usize, nCount: i32, nTabPositions: i32, lpnTabStopPositions: usize, nTabOrigin: i32) callconv(w32cc.WINAPI) i32 {
    return tabbedText(u16, hdc, .{ x, y }, lpString, nCount, nTabPositions, lpnTabStopPositions, nTabOrigin);
}

/// Fully implemented
pub fn GetTabbedTextExtentA(hdc: usize, lpString: usize, nCount: i32, nTabPositions: i32, lpnTabStopPositions: usize) callconv(w32cc.WINAPI) i32 {
    return tabbedText(u8, hdc, null, lpString, nCount, nTabPositions, lpnTabStopPositions, 0);
}

/// Fully implemented
pub fn GetTabbedTextExtentW(hdc: usize, lpString: usize, nCount: i32, nTabPositions: i32, lpnTabStopPositions: usize) callconv(w32cc.WINAPI) i32 {
    return tabbedText(u16, hdc, null, lpString, nCount, nTabPositions, lpnTabStopPositions, 0);
}

test "tab stops lie eight characters apart, at a distance or at places" {
    const S = struct {
        var places = [2]i32{ 30, 50 };
    };
    const even: TabStops = .{ .distance = 48, .places = &.{} };
    try std.testing.expectEqual(48, even.after(0));
    try std.testing.expectEqual(96, even.after(48));
    const placed: TabStops = .{ .distance = 48, .places = &S.places };
    try std.testing.expectEqual(30, placed.after(29));
    try std.testing.expectEqual(50, placed.after(30));
    try std.testing.expectEqual(96, placed.after(50));
}

/// Lays text out in a rectangle, or measures it with DT_CALCRECT.
/// Implementation status: Partially implemented (DT_MODIFYSTRING, DT_EDITCONTROL and
/// DT_RTLREADING are not used)
pub fn DrawTextA(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, fmt: u32) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span(lpchText).len);
    return drawText(u8, hdc, lpchText, len, lprc, fmt, 8);
}

/// Wide twin of DrawTextA: `cchText` and the measured width count UTF-16 units.
/// Implementation status: Partially implemented (as DrawTextA)
pub fn DrawTextW(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, fmt: u32) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span_w(lpchText).len);
    return drawText(u16, hdc, lpchText, len, lprc, fmt, 8);
}

/// DrawText with the margins and the tab width of DRAWTEXTPARAMS, which gets the
/// length of the text back. Implementation status: Partially implemented (as DrawTextA)
pub fn DrawTextExA(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, format: u32, lpdtp: usize) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span(lpchText).len);
    return drawTextEx(u8, hdc, lpchText, len, lprc, format, lpdtp);
}

/// Wide twin of DrawTextExA.
pub fn DrawTextExW(hdc: usize, lpchText: usize, cchText: i32, lprc: usize, format: u32, lpdtp: usize) callconv(w32cc.WINAPI) i32 {
    const len: i32 = if (cchText >= 0) cchText else @intCast(trace.c_span_w(lpchText).len);
    return drawTextEx(u16, hdc, lpchText, len, lprc, format, lpdtp);
}

fn drawTextEx(comptime Unit: type, hdc: usize, lpchText: usize, len: i32, lprc: usize, format: u32, lpdtp: usize) i32 {
    if (lpdtp == 0 or lprc == 0) return drawText(Unit, hdc, lpchText, len, lprc, format, 8);
    const params: *align(1) extern struct { size: u32, tab: i32, left: i32, right: i32, drawn: u32 } = @ptrFromInt(trace.addr(lpdtp));
    const rect = @as(*align(1) w32.RECT, @ptrFromInt(trace.addr(lprc)));
    const average = Font.of(hdc).averageWidth();
    const left = params.left *| average;
    const right = params.right *| average;
    rect.left +|= left;
    rect.right -|= right;
    defer {
        rect.left -|= left;
        rect.right +|= right;
        params.drawn = @intCast(len);
    }
    return drawText(Unit, hdc, lpchText, len, lprc, format, if (format & DT_TABSTOP != 0) std.math.clamp(params.tab, 1, 255) else 8);
}

const DT_CENTER: u32 = 0x0001;
const DT_RIGHT: u32 = 0x0002;
const DT_VCENTER: u32 = 0x0004;
const DT_BOTTOM: u32 = 0x0008;
const DT_WORDBREAK: u32 = 0x0010;
const DT_SINGLELINE: u32 = 0x0020;
const DT_EXPANDTABS: u32 = 0x0040;
const DT_TABSTOP: u32 = 0x0080;
const DT_NOCLIP: u32 = 0x0100;
const DT_CALCRECT: u32 = 0x0400;
const DT_NOPREFIX: u32 = 0x0800;
const DT_PATH_ELLIPSIS: u32 = 0x4000;
const DT_END_ELLIPSIS: u32 = 0x8000;
const DT_WORD_ELLIPSIS: u32 = 0x40000;
const DT_HIDEPREFIX: u32 = 0x100000;

/// One line of DrawText, in CP1252. What does not fit is left out.
const Line = struct {
    bytes: [1024]u8 = undefined,
    /// From each character to the next.
    steps: [1024]i32 = undefined,
    len: usize = 0,
    width: i32 = 0,
    has_tab: bool = false,
    /// The character that had an `&` before it.
    mark: ?usize = null,

    /// Takes the characters of `text`, without its prefixes unless they stay.
    fn set(self: *Line, comptime Unit: type, font: Font, text: []align(1) const Unit, fmt: u32, tab: i32) void {
        self.* = .{};
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '&' and fmt & DT_NOPREFIX == 0 and i + 1 < text.len) {
                i += 1;
                if (text[i] != '&') self.mark = self.len;
            }
            const byte = Font.byteOf(text[i]);
            const is_tab = byte == '\t' and fmt & DT_EXPANDTABS != 0;
            self.has_tab = self.has_tab or is_tab;
            self.add(byte, if (is_tab) tab - @mod(self.width, tab) else font.drawnWidth(u8, &.{byte}));
        }
        self.settle(font);
    }

    fn add(self: *Line, byte: u8, step: i32) void {
        if (self.len == self.bytes.len) return;
        self.bytes[self.len] = byte;
        self.steps[self.len] = step;
        self.width +|= step;
        self.len += 1;
    }

    /// The frontend's characters are not whole pixels wide, so their sum is not the width.
    fn settle(self: *Line, font: Font) void {
        if (!self.has_tab) self.width = font.drawnWidth(u8, self.bytes[0..self.len]);
    }

    /// Cuts the end off, or for a path what comes before its last name, until the
    /// line with dots in place of it fits.
    fn shorten(self: *Line, font: Font, room: i32, path: bool) void {
        const full = self.*;
        const last = if (path) std.mem.findScalarLast(u8, full.bytes[0..full.len], '\\') orelse full.len else full.len;
        var cut = last;
        while (true) : (cut -= 1) {
            self.len = 0;
            self.width = 0;
            for (full.bytes[0..cut], full.steps[0..cut]) |byte, step| self.add(byte, step);
            for ("...") |dot| self.add(dot, font.drawnWidth(u8, "."));
            for (full.bytes[last..full.len], full.steps[last..full.len]) |byte, step| self.add(byte, step);
            self.settle(font);
            if (self.width <= room or cut == 0) break;
        }
        if (self.mark) |mark| if (mark >= cut) {
            self.mark = null;
        };
    }
};

/// How many characters of `text` go on a line `room` pixels wide: up to the last
/// space that is still in it, or a whole word that is longer.
fn wrapAt(comptime Unit: type, font: Font, text: []align(1) const Unit, room: i32, fmt: u32, tab: i32) usize {
    var width: i32 = 0;
    var last_space: ?usize = null;
    for (text, 0..) |unit, i| {
        if (unit == ' ' or unit == '\t') last_space = i;
        if (unit == '&' and fmt & DT_NOPREFIX == 0 and (i == 0 or text[i - 1] != '&')) continue;
        width +|= if (unit == '\t' and fmt & DT_EXPANDTABS != 0) tab - @mod(width, tab) else font.drawnWidth(Unit, &.{unit});
        if (width > room) if (last_space) |space| return space;
    }
    return text.len;
}

fn drawText(comptime Unit: type, hdc: usize, lpchText: usize, len: i32, lprc: usize, fmt: u32, tab_length: i32) i32 {
    const font: Font = .of(hdc);
    const line_height = font.lineHeight();
    if (lpchText == 0 or lprc == 0) return line_height;
    const text = @as([*]align(1) const Unit, @ptrFromInt(trace.addr(lpchText)))[0..@intCast(len)];
    const rect = @as(*align(1) w32.RECT, @ptrFromInt(trace.addr(lprc)));
    const single = fmt & DT_SINGLELINE != 0;
    const tab = @max(1, tab_length *| font.averageWidth());
    const room = rect.right -| rect.left;

    // Vertical alignment applies to a single line only.
    const offset: i32 = if (!single or fmt & DT_CALCRECT != 0)
        0
    else if (fmt & DT_VCENTER != 0)
        @divTrunc(rect.bottom -| rect.top -| font.drawnHeight(), 2)
    else if (fmt & DT_BOTTOM != 0)
        rect.bottom -| rect.top -| font.drawnHeight()
    else
        0;

    var line: Line = .{};
    var widest: i32 = 0;
    var height: i32 = 0;
    var start: usize = 0;
    while (true) {
        const newline = if (single) null else for (text[start..], start..) |unit, i| {
            if (unit == '\n') break i;
        } else null;
        var end = newline orelse text.len;
        var next = end + 1;
        if (newline != null and end > start and text[end - 1] == '\r') end -= 1;
        var last = newline == null or next == text.len;
        if (fmt & DT_WORDBREAK != 0 and !single) {
            const fitting = wrapAt(Unit, font, text[start..end], room, fmt, tab);
            if (start + fitting < end) {
                end = start + fitting;
                next = end + 1; // past the space
                last = false;
            }
        }
        line.set(Unit, font, text[start..end], fmt, tab);
        if (line.width > room and fmt & (DT_END_ELLIPSIS | DT_WORD_ELLIPSIS | DT_PATH_ELLIPSIS) != 0) line.shorten(font, room, fmt & DT_PATH_ELLIPSIS != 0);
        const drawn = line.bytes[0..line.len];
        if (fmt & DT_CALCRECT != 0) {
            // What the guest is told of a font the frontend does not draw follows its height.
            widest = @max(widest, if (font.sheet == null) font.measure(u8, drawn) else line.width);
        } else {
            const spare = room -| line.width;
            const indent = if (fmt & DT_CENTER != 0) @divTrunc(spare, 2) else if (fmt & DT_RIGHT != 0) spare else 0;
            drawing.drawText(hdc, rect.left +| indent, rect.top +| offset +| height, drawn, .{
                .steps = if (line.has_tab) line.steps[0..line.len] else null,
                .clip = if (fmt & DT_NOCLIP == 0) rect.* else null,
                .mark = if (fmt & DT_HIDEPREFIX == 0) line.mark else null,
            });
        }
        height +|= line_height;
        if (last) break;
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
        const font: Font = .of(hdc);
        if (width == 0) size.cx = font.data.advanceWidth(@max(len, 0));
        if (height == 0) size.cy = font.lineHeight();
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

test "DrawText wraps, expands tabs, shortens and leaves out prefixes" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    const testing = std.testing;
    const font: Font = .of(0);
    const cell = font.drawnWidth(u8, "x");
    var line: Line = .{};
    const Case = struct { text: []const u8, flags: u32 = 0, room: i32 = 100, want: []const u8, mark: ?usize = null, width: ?i32 = null };
    for ([_]Case{
        .{ .text = "&Open && close&", .want = "Open & close&", .mark = 0 },
        .{ .text = "a&b", .flags = DT_NOPREFIX, .want = "a&b" },
        .{ .text = "a\tb", .flags = DT_EXPANDTABS, .want = "a\tb", .width = 5 },
        .{ .text = "abcdefgh", .room = 6, .want = "abc..." },
        .{ .text = "C:\\long\\name", .flags = DT_PATH_ELLIPSIS, .room = 10, .want = "C:...\\name" },
        .{ .text = "&abcdefgh", .room = 2, .want = "..." },
    }) |case| {
        line.set(u8, font, case.text, case.flags, 4 * cell);
        if (line.width > case.room * cell) line.shorten(font, case.room * cell, case.flags & DT_PATH_ELLIPSIS != 0);
        try testing.expectEqualStrings(case.want, line.bytes[0..line.len]);
        try testing.expectEqual(case.mark, line.mark);
        if (case.width) |width| try testing.expectEqual(width * cell, line.width);
    }
    for ([_]struct { []const u8, i32, usize }{ .{ "one two three", 8, 7 }, .{ "one two three", 7, 7 }, .{ "one two three", 6, 3 }, .{ "longword x", 4, 8 }, .{ "one", 3, 3 } }) |case| {
        try testing.expectEqual(case[2], wrapAt(u8, font, case[0], case[1] * cell, 0, cell));
    }
    var rect: w32.RECT = .{ .right = 7 * cell };
    const height = DrawTextA(0, @intFromPtr("one two three"), -1, @intFromPtr(&rect), DT_WORDBREAK | DT_CALCRECT);
    try testing.expectEqual(2 * font.lineHeight(), height);
}
