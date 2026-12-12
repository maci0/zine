const std = @import("std");
const trace = @import("../../trace.zig");
const unicase = @import("../../unicase.zig");
const text_utils = @import("../../text_utils.zig");
const w32cc = @import("../../calling_convention.zig");

pub fn CharNextA(lpsz: [*:0]const u8) callconv(w32cc.WINAPI) [*:0]const u8 {
    if (lpsz[0] == 0) return lpsz;
    return lpsz + 1;
}

pub fn CharPrevA(lpszStart: usize, lpszCurrent: usize) callconv(w32cc.WINAPI) usize {
    // Mirror CharPrevW: at the start (or before it) the result is the
    // start itself, never one byte before the string the guest named.
    if (lpszCurrent <= lpszStart) return lpszStart;
    return lpszCurrent - 1;
}

pub fn CharPrevW(lpszStart: usize, lpszCurrent: usize) callconv(w32cc.WINAPI) usize {
    if (lpszCurrent <= lpszStart) return lpszStart;
    const back = @divTrunc(lpszCurrent - lpszStart, 2);
    if (back == 0) return lpszStart;
    const units = @as([*]const u16, @ptrFromInt(trace.addr(lpszStart)))[0..back];
    // Step back one code point: a trailing low surrogate with a high
    // surrogate before it is one astral character (4 bytes), not 2.
    if (back >= 2 and units[back - 1] >= 0xDC00 and units[back - 1] < 0xE000 and
        units[back - 2] >= 0xD800 and units[back - 2] < 0xDC00)
    {
        return lpszCurrent - 4;
    }
    return lpszCurrent - 2;
}

/// Converts a single character to the OEM code page and writes it to lpszDst.
/// Implementation status: Partially implemented (identity: we don't distinguish
/// ANSI and OEM code pages, so every character maps to itself)
pub fn CharToOemA(lpszSrc: usize, lpszDst: usize) callconv(w32cc.WINAPI) i32 {
    if (lpszSrc == 0 or lpszDst == 0) return 0;
    // Exactly one character is converted: lpszDst is a one-byte destination the
    // guest commonly keeps on its own stack frame, so copying the whole string
    // overwrote whatever followed it.
    const ch = trace.c_span(lpszSrc)[0];
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpszDst)));
    dst[0] = ch;
    return @as(i32, ch);
}

// Identity — we don't distinguish ANSI and OEM codepages.
pub fn OemToCharA(lpszSrc: usize, lpszDst: usize) callconv(w32cc.WINAPI) i32 {
    return CharToOemA(lpszSrc, lpszDst);
}

pub fn CharLowerA(lpsz: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz <= 0xFF) {
        return unicase.toLowerAnsiByte(@truncate(lpsz));
    }
    const span = trace.c_span(lpsz);
    const buf = @as([*]u8, @ptrFromInt(trace.addr(lpsz)));
    for (0..span.len) |i| buf[i] = unicase.toLowerAnsiByte(buf[i]);
    return lpsz;
}

pub fn CharUpperA(lpsz: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz <= 0xFF) {
        return unicase.toUpperAnsiByte(@truncate(lpsz));
    }
    const buf = @as([*]u8, @ptrFromInt(trace.addr(lpsz)));
    const span = trace.c_span(lpsz);
    for (0..span.len) |i| buf[i] = unicase.toUpperAnsiByte(buf[i]);
    return lpsz;
}

pub fn CharUpperW(lpsz: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz <= 0xFFFF) {
        // Single BMP character as MAKEINTRESOURCE; an astral character
        // cannot be passed this way (it is a surrogate pair in memory).
        const ch: u16 = @truncate(lpsz);
        if (ch >= 0xD800 and ch < 0xE000) return lpsz;
        return unicase.toUpper(ch);
    }
    const ptr = @as([*]u16, @ptrFromInt(trace.addr(lpsz)));
    mapWideCase(ptr, true);
    return lpsz;
}

pub fn CharLowerW(lpsz: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz <= 0xFFFF) {
        const ch: u16 = @truncate(lpsz);
        if (ch >= 0xD800 and ch < 0xE000) return lpsz;
        return unicase.toLower(ch);
    }
    const ptr = @as([*]u16, @ptrFromInt(trace.addr(lpsz)));
    mapWideCase(ptr, false);
    return lpsz;
}

fn mapWideCase(str: [*]u16, upper: bool) void {
    // Bounded like trace.c_span_w (32768 units): the bounded twin
    // mapWideCaseBounded already caps at the caller's count; this
    // unbounded form caps at the c_span_w window instead of scanning
    // past an unterminated buffer (and past its end for a surrogate
    // pair starting at the last unit).
    const len = std.mem.findScalarPos(u16, str[0..32768], 0, 0) orelse 32768;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const unit = str[i];
        if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < len and str[i + 1] >= 0xDC00 and str[i + 1] < 0xE000) {
            const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, str[i + 1]) - 0xDC00);
            const mapped = if (upper) text_utils.upperCodepoint(cp) else text_utils.lowerCodepoint(cp);
            if (mapped != cp) {
                const v = mapped - 0x10000;
                str[i] = @intCast(0xD800 + (v >> 10));
                str[i + 1] = @intCast(0xDC00 + (v & 0x3FF));
            }
            i += 1;
            continue;
        }
        if (unit < 0xD800 or unit >= 0xE000) str[i] = if (upper) unicase.toUpper(unit) else unicase.toLower(unit);
    }
}

pub fn CharNextW(lpsz: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz == 0) return 0;
    const ptr = @as([*]const u16, @ptrFromInt(trace.addr(lpsz)));
    if (ptr[0] == 0) return lpsz;
    if (ptr[0] >= 0xD800 and ptr[0] < 0xDC00 and ptr[1] >= 0xDC00 and ptr[1] < 0xE000) return lpsz + 4;
    return lpsz + 2;
}

fn mapAnsiBuffer(buf: [*]u8, cch: usize, upper: bool) void {
    for (0..cch) |i| {
        buf[i] = if (upper) unicase.toUpperAnsiByte(buf[i]) else unicase.toLowerAnsiByte(buf[i]);
    }
}

pub fn CharLowerBuffA(lpsz: usize, cch: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz == 0) return 0;
    mapAnsiBuffer(@as([*]u8, @ptrFromInt(trace.addr(lpsz))), cch, false);
    return cch;
}

pub fn CharUpperBuffA(lpsz: usize, cch: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz == 0) return 0;
    mapAnsiBuffer(@as([*]u8, @ptrFromInt(trace.addr(lpsz))), cch, true);
    return cch;
}

fn mapWideCaseBounded(ptr: [*]u16, cch: usize, upper: bool) void {
    var i: usize = 0;
    while (i < cch) {
        const unit = ptr[i];
        if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < cch and ptr[i + 1] >= 0xDC00 and ptr[i + 1] < 0xE000) {
            const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, ptr[i + 1]) - 0xDC00);
            const mapped = if (upper) text_utils.upperCodepoint(cp) else text_utils.lowerCodepoint(cp);
            if (mapped != cp) {
                const v = mapped - 0x10000;
                ptr[i] = @intCast(0xD800 + (v >> 10));
                ptr[i + 1] = @intCast(0xDC00 + (v & 0x3FF));
            }
            i += 2;
            continue;
        }
        if (unit < 0xD800 or unit >= 0xE000) ptr[i] = if (upper) unicase.toUpper(unit) else unicase.toLower(unit);
        i += 1;
    }
}

pub fn CharLowerBuffW(lpsz: usize, cch: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz == 0) return 0;
    mapWideCaseBounded(@as([*]u16, @ptrFromInt(trace.addr(lpsz))), cch, false);
    return cch;
}

pub fn CharUpperBuffW(lpsz: usize, cch: usize) callconv(w32cc.WINAPI) usize {
    if (lpsz == 0) return 0;
    mapWideCaseBounded(@as([*]u16, @ptrFromInt(trace.addr(lpsz))), cch, true);
    return cch;
}

const testing = std.testing;

test "CharLowerW/CharUpperW fold non-ASCII BMP as single values" {
    // U+00C9 -> U+00E9 and reverse; ASCII-only folding left both unchanged.
    try testing.expectEqual(@as(usize, 0xE9), CharLowerW(0xC9));
    try testing.expectEqual(@as(usize, 0xC9), CharUpperW(0xE9));
    try testing.expectEqual(@as(usize, 'a'), CharLowerW('A'));
    try testing.expectEqual(@as(usize, 0x3B1), CharLowerW(0x391));
    try testing.expectEqual(@as(usize, 0x391), CharUpperW(0x3B1));
}

test "CharLowerA/CharUpperA fold CP1252 bytes" {
    try testing.expectEqual(@as(usize, 0xE9), CharLowerA(0xC9));
    try testing.expectEqual(@as(usize, 0xC9), CharUpperA(0xE9));
    try testing.expectEqual(@as(usize, 'a'), CharLowerA('A'));
}

test "CharPrevA stops at lpszStart" {
    try testing.expectEqual(@as(usize, 0x1000), CharPrevA(0x1000, 0x1000));
    try testing.expectEqual(@as(usize, 0x1000), CharPrevA(0x1000, 0x0FFF));
    try testing.expectEqual(@as(usize, 0x1000), CharPrevA(0x1000, 0x1001));
    try testing.expectEqual(@as(usize, 0x1001), CharPrevA(0x1000, 0x1002));
}

test "CharNextW/CharPrevW step over surrogate pairs" {
    var buf = [_:0]u16{ 'a', 0xD83D, 0xDE00, 'b', 0 };
    const base = @intFromPtr(&buf);
    try testing.expectEqual(base + 2, CharNextW(base));
    try testing.expectEqual(base + 6, CharNextW(base + 2)); // past U+1F600
    try testing.expectEqual(base + 6, CharPrevW(base, base + 8)); // 'b' at +6, prev is pair start +2? no: prev of 'b'+2 is 'b'
    try testing.expectEqual(base + 2, CharPrevW(base, base + 6));
    try testing.expectEqual(base, CharPrevW(base, base + 2));
    try testing.expectEqual(base, CharPrevW(base, base));
}

test "Char*Buff* map in place and return count" {
    var a = [_]u8{ 'A', 0xC9, 'Z', 0 };
    try testing.expectEqual(@as(usize, 3), CharLowerBuffA(@intFromPtr(&a), 3));
    try testing.expectEqualSlices(u8, &.{ 'a', 0xE9, 'z', 0 }, &a);
    var b = [_]u8{ 'a', 0xE9, 'z', 0 };
    try testing.expectEqual(@as(usize, 3), CharUpperBuffA(@intFromPtr(&b), 3));
    try testing.expectEqualSlices(u8, &.{ 'A', 0xC9, 'Z', 0 }, &b);
    var w = [_]u16{ 'A', 0xC9, 0x391, 0 };
    try testing.expectEqual(@as(usize, 3), CharLowerBuffW(@intFromPtr(&w), 3));
    try testing.expectEqualSlices(u16, &.{ 'a', 0xE9, 0x3B1, 0 }, &w);
    var w2 = [_]u16{ 'a', 0xE9, 0x3B1, 0 };
    try testing.expectEqual(@as(usize, 3), CharUpperBuffW(@intFromPtr(&w2), 3));
    try testing.expectEqualSlices(u16, &.{ 'A', 0xC9, 0x391, 0 }, &w2);
}

test "CharLowerW string form folds astral capitals" {
    // Deseret capital U+10400 (D801 DC00) lowers to U+10428 (D801 DC28).
    var buf = [_:0]u16{ 0xD801, 0xDC00, 'A', 0 };
    _ = CharLowerW(@intFromPtr(&buf));
    try testing.expectEqualSlices(u16, &.{ 0xD801, 0xDC28, 'a', 0 }, &buf);
}
