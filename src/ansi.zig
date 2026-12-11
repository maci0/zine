//! Windows ANSI code page (CP1252, the value GetACP reports) conversion.
//!
//! Guest strings that cross an `*A` API boundary are CP1252 bytes, not UTF-8.
//! Everything downstream of such a boundary (renderer text, control text
//! stores, JSON payloads to the web UI) is UTF-8, so the conversion happens
//! once, here, rather than at each call site. Top-level beside `unicase.zig`
//! (its only consumer outside `win32/`), not inside the stub layer.

const std = @import("std");

/// The ANSI code page Zine reports and converts for, matching kernel32.GetACP.
pub const code_page: u32 = 1252;

/// Unmappable substitution for WideCharToMultiByte without WC_NO_BEST_FIT_CHARS.
pub const default_char: u8 = '?';

/// CP1252 mappings for bytes 0x80..0x9F. Outside that range the code page is
/// identical to Latin-1, so 0x00..0x7F and 0xA0..0xFF map to their byte value.
const upper_table = [32]u16{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

/// Decode one CP1252 byte to a Unicode code point. Undefined bytes (0x81,
/// 0x8D, 0x8F, 0x90, 0x9D) have no CP1252 character and decode to the
/// matching C1 control, as the Windows API does.
pub fn byteToCodepoint(b: u8) u21 {
    if (b >= 0x80 and b < 0xA0) return upper_table[b - 0x80];
    return b;
}

/// Encode one code point to CP1252, or null when the code page has no
/// character for it (callers substitute default_char).
pub fn codepointToByte(cp: u21) ?u8 {
    if (cp < 0x80 or (cp >= 0xA0 and cp <= 0xFF)) return @intCast(cp);
    for (upper_table, 0..) |u, i| {
        if (u == cp and cp >= 0xA0) return @intCast(0x80 + i);
    }
    return null;
}

/// Decode a CP1252 string into `out` as UTF-8, stopping on a character
/// boundary if `out` runs out of room. Returns the written prefix of `out`.
pub fn toUtf8(ansi: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (ansi) |b| {
        const cp = byteToCodepoint(b);
        const width = std.unicode.utf8CodepointSequenceLength(cp) catch continue;
        if (n + width > out.len) break;
        n += std.unicode.utf8Encode(cp, out[n..]) catch continue;
    }
    return out[0..n];
}

/// The number of CP1252 bytes `fromUtf8` would write for `utf8` given room:
/// one byte per code point, with each invalid byte and each truncated tail
/// counting one default_char, exactly as `fromUtf8` emits them. Length
/// getters answer with this count directly instead of converting into a
/// fixed buffer, which capped the reported length at the buffer size and
/// left a guest that sized its buffer from the answer unable to read the
/// tail of a long string.
pub fn fromUtf8Len(utf8: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            n += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > utf8.len) {
            n += 1;
            break;
        }
        if (std.unicode.utf8Decode(utf8[i .. i + seq_len])) |_| {
            n += 1;
            i += seq_len;
        } else |_| {
            n += 1;
            i += 1;
        }
    }
    return n;
}

/// Encode a UTF-8 string into `out` as CP1252, substituting default_char for
/// code points the code page cannot represent. A multi-byte character that
/// does not fit in the remaining room ends the output rather than being
/// split. Returns the written prefix of `out`.
pub fn fromUtf8(utf8: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) {
        if (n >= out.len) break;
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            // Invalid byte: one default character, never the raw byte.
            // Passing UTF-8 bytes through unchanged would manufacture
            // mojibake ("é" arriving as C3 A9 read back as "Ã©").
            out[n] = default_char;
            n += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > utf8.len) {
            out[n] = default_char;
            n += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            out[n] = default_char;
            n += 1;
            i += 1;
            continue;
        };
        out[n] = codepointToByte(cp) orelse default_char;
        n += 1;
        i += seq_len;
    }
    return out[0..n];
}

/// The bytes a wide-to-ANSI conversion produced, and whether any code point
/// needed the default character. `WideCharToMultiByte` reports the second part
/// through lpUsedDefaultChar, so the conversion that fills the buffer is the
/// one that answers it.
pub const AnsiResult = struct {
    bytes: []const u8,
    used_default: bool,
};

/// Encode a UTF-16 string into `out` as CP1252, the width a wide `W` API
/// string would have in its narrow form. Surrogate pairs are combined first,
/// so a character outside the BMP encodes as the default character per code
/// point rather than as two broken halves; a surrogate pair the code page
/// cannot represent likewise becomes one default character. Reports whether
/// any character had no representation in the code page.
pub fn wideToAnsiReport(wide: []const u16, out: []u8) AnsiResult {
    var n: usize = 0;
    var used_default = false;
    var i: usize = 0;
    while (i < wide.len) {
        var cp: u21 = wide[i];
        i += 1;
        if (cp >= 0xD800 and cp < 0xDC00) {
            if (i < wide.len and wide[i] >= 0xDC00 and wide[i] < 0xE000) {
                cp = 0x10000 + ((@as(u21, cp) - 0xD800) << 10) + (@as(u21, wide[i]) - 0xDC00);
                i += 1;
            } else {
                cp = 0xFFFD;
            }
        } else if (cp >= 0xDC00 and cp < 0xE000) {
            cp = 0xFFFD;
        }
        if (n >= out.len) break;
        if (codepointToByte(cp)) |b| {
            out[n] = b;
        } else {
            used_default = true;
            out[n] = default_char;
        }
        n += 1;
    }
    return .{ .bytes = out[0..n], .used_default = used_default };
}

pub fn wideToAnsi(wide: []const u16, out: []u8) []const u8 {
    return wideToAnsiReport(wide, out).bytes;
}

/// Narrow `wide` into a NUL-terminated CP1252 buffer (`buf` must be
/// non-empty; one byte is the terminator). The shared narrow form of the
/// kernel32 `W` twins, which each carried this copy.
pub fn narrowWide(wide: []const u16, buf: []u8) []const u8 {
    const n = wideToAnsi(wide, buf[0 .. buf.len - 1]);
    buf[n.len] = 0;
    return buf[0..n.len];
}

test "cp1252 round trip for the 0x80..0x9F range" {
    // The table is written out rather than derived from byteToCodepoint, so a
    // wrong entry in upper_table fails instead of agreeing with itself.
    const expected_utf8 = [32][]const u8{
        "\u{20AC}", "\u{0081}", "\u{201A}", "\u{0192}", "\u{201E}", "\u{2026}", "\u{2020}", "\u{2021}",
        "\u{02C6}", "\u{2030}", "\u{0160}", "\u{2039}", "\u{0152}", "\u{008D}", "\u{017D}", "\u{008F}",
        "\u{0090}", "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "\u{2022}", "\u{2013}", "\u{2014}",
        "\u{02DC}", "\u{2122}", "\u{0161}", "\u{203A}", "\u{0153}", "\u{009D}", "\u{017E}", "\u{0178}",
    };
    // The five undefined CP1252 bytes have no reverse mapping, so the round
    // trip replaces them with default_char, as Windows does.
    const expected_byte = [32]?u8{
        0x80, null, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8A, 0x8B, 0x8C, null, 0x8E, null,
        null, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97,
        0x98, 0x99, 0x9A, 0x9B, 0x9C, null, 0x9E, 0x9F,
    };

    for (expected_utf8, 0..) |want, i| {
        const b: u8 = @intCast(0x80 + i);

        var utf8_buf: [4]u8 = undefined;
        try std.testing.expectEqualStrings(want, toUtf8(&[_]u8{b}, &utf8_buf));

        const round: u8 = expected_byte[i] orelse default_char;
        var back: [4]u8 = undefined;
        try std.testing.expectEqualSlices(u8, &[_]u8{round}, fromUtf8(want, &back));
    }
}

test "latin-1 range is identical to the byte value" {
    for (0xA0..0x100) |i| {
        const b: u8 = @intCast(i);
        try std.testing.expectEqual(@as(u21, b), byteToCodepoint(b));
        try std.testing.expectEqual(@as(?u8, b), codepointToByte(b));
    }
}

test "euro sign decodes to U+20AC and encodes back to 0x80" {
    try std.testing.expectEqual(@as(u21, 0x20AC), byteToCodepoint(0x80));
    try std.testing.expectEqual(@as(?u8, 0x80), codepointToByte(0x20AC));

    var out: [8]u8 = undefined;
    const decoded = toUtf8("\x80", &out);
    try std.testing.expectEqualStrings("\u{20AC}", decoded);

    var back: [8]u8 = undefined;
    try std.testing.expectEqualStrings("\x80", fromUtf8(decoded, &back));
}

test "invalid UTF-8 becomes the default char, not mojibake bytes" {
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a?(b", fromUtf8("a\xC3(b", &out));
    try std.testing.expectEqualStrings("??", fromUtf8("\xFF\xFE", &out));
    try std.testing.expectEqualStrings("ab?", fromUtf8("ab\xC3", &out));
    try std.testing.expectEqualStrings("caf\xE9?", fromUtf8("caf\u{00E9}\xFF", &out));
}

test "characters outside cp1252 become the default char" {
    var out: [8]u8 = undefined;
    // Japanese has no CP1252 representation: one default char per code point.
    try std.testing.expectEqualStrings("??", fromUtf8("\u{4f60}\u{597d}", &out));
    // The euro sign is representable, so it survives the round trip.
    try std.testing.expectEqualStrings("\x80", fromUtf8("\u{20AC}", &out));
}

test "wideToAnsi keeps Latin-1 characters and substitutes the rest" {
    var out: [16]u8 = undefined;
    const path = [_:0]u16{ 'C', ':', '\\', 'c', 'a', 'f', 0x00E9, '.', 't', 'x', 't' };
    // C:\café.txt survives, since CP1252 is Latin-1 above 0xA0.
    try std.testing.expectEqualStrings("C:\\caf\xE9.txt", wideToAnsi(&path, &out));
    // A CJK character is not the low byte of its code point.
    const cjk = [_:0]u16{0x4f60};
    try std.testing.expectEqualStrings("?", wideToAnsi(&cjk, &out));
    // A surrogate pair is one character, so it is one default character.
    const emoji = [_:0]u16{ 0xD83D, 0xDE00 };
    try std.testing.expectEqualStrings("?", wideToAnsi(&emoji, &out));
    // An unpaired half is not silently dropped.
    const lone = [_:0]u16{ 'a', 0xD800, 'b' };
    try std.testing.expectEqualStrings("a?b", wideToAnsi(&lone, &out));
}

test "wideToAnsi stops when out is full" {
    var out: [2]u8 = undefined;
    const text = [_:0]u16{ 'a', 'b', 'c' };
    try std.testing.expectEqualStrings("ab", wideToAnsi(&text, &out));
}

test "fromUtf8Len counts one byte per code point past any fixed buffer" {
    // A length getter that converted into a 1024-byte scratch buffer capped
    // its answer there: a 2000-character title reported 1024, and the guest
    // buffer sized from that answer never received the tail. The count must
    // agree with fromUtf8 on every shape, long ones included.
    const cases = [_][]const u8{ "", "abc", "caf\u{00E9}", "a\xC3(b", "ab\xC3", "\u{4F60}\u{597D}", "\xFF\xFE" };
    for (cases) |c| {
        var big: [4096]u8 = undefined;
        try std.testing.expectEqual(fromUtf8(c, &big).len, fromUtf8Len(c));
    }
    var long_buf: [2000]u8 = undefined;
    @memset(&long_buf, 'a');
    try std.testing.expectEqual(@as(usize, 2000), fromUtf8Len(&long_buf));
    // 1100 three-byte CJK code points: one CP1252 byte each.
    var cjk: [3300]u8 = undefined;
    for (0..1100) |k| @memcpy(cjk[k * 3 .. k * 3 + 3], "\u{4E2D}");
    try std.testing.expectEqual(@as(usize, 1100), fromUtf8Len(&cjk));
}

test "wideToAnsiReport reports the default character only when one was used" {
    var out: [8]u8 = undefined;
    const representable = [_:0]u16{ 'c', 0x00E9, 0x20AC };
    try std.testing.expectEqualStrings("c\xE9\x80", wideToAnsiReport(&representable, &out).bytes);
    try std.testing.expect(!wideToAnsiReport(&representable, &out).used_default);

    const unrepresentable = [_:0]u16{0x4F60};
    try std.testing.expectEqualStrings("?", wideToAnsiReport(&unrepresentable, &out).bytes);
    try std.testing.expect(wideToAnsiReport(&unrepresentable, &out).used_default);
}
