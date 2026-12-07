//! UTF-16 ↔ UTF-8 conversion for the Win32 `W` API boundary.
//!
//! Guest wide strings are UTF-16LE; everything downstream (control text
//! stores, renderer text, JSON payloads to the web UI, host paths) is UTF-8,
//! so the conversion happens once, here, rather than at each call site.
//!
//! Two rules apply to every direction:
//!   * An unpaired surrogate has no UTF-8 form and decodes to U+FFFD instead
//!     of failing. A guest is free to pass a lone half, and dropping the
//!     whole string over one bad unit loses every other character in it.
//!   * A fixed-size destination stops on a code point boundary. Cutting a
//!     sequence mid-way would hand the next layer invalid UTF-8.
//!
//! The host filesystem is UTF-8, so `W` path APIs convert straight to UTF-8
//! rather than to CP1252; see `src/win32/ansi.zig` for the ANSI side.

const std = @import("std");
const nfd = @import("nfd.zig");
const unicase = @import("win32/unicase.zig");

/// U+FFFD REPLACEMENT CHARACTER, the substitution for an unpaired surrogate.
const replacement: u21 = 0xFFFD;

/// Decode one UTF-16 sequence starting at `i`, returning the code point and
/// the index of the last code unit it consumed. An unpaired surrogate
/// decodes to U+FFFD and consumes one unit.
fn nextCodepoint(wide: []const u16, i: usize) struct { cp: u21, next: usize } {
    const unit = wide[i];
    if (unit >= 0xD800 and unit < 0xDC00) {
        if (i + 1 < wide.len and wide[i + 1] >= 0xDC00 and wide[i + 1] < 0xE000) {
            const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, wide[i + 1]) - 0xDC00);
            return .{ .cp = cp, .next = i + 2 };
        }
        return .{ .cp = replacement, .next = i + 1 };
    }
    if (unit >= 0xDC00 and unit < 0xE000) return .{ .cp = replacement, .next = i + 1 };
    return .{ .cp = unit, .next = i + 1 };
}

/// Convert UTF-16 to UTF-8 in `out`, stopping on a code point boundary when
/// `out` runs out of room. Returns the written prefix.
pub fn wideToUtf8(wide: []const u16, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < wide.len) {
        const step = nextCodepoint(wide, i);
        i = step.next;
        const width = std.unicode.utf8CodepointSequenceLength(step.cp) catch break;
        if (n + width > out.len) break;
        n += std.unicode.utf8Encode(step.cp, out[n..]) catch break;
    }
    return out[0..n];
}

/// Encode one code point as UTF-16 (1 or 2 code units, surrogate pair).
/// Surrogate code points never reach here: `nextCodepoint` replaces them.
fn encodeUtf16(cp: u21, out: *[2]u16) usize {
    if (cp < 0x10000) {
        out[0] = @intCast(cp);
        return 1;
    }
    const v = cp - 0x10000;
    out[0] = @intCast(0xD800 + (v >> 10));
    out[1] = @intCast(0xDC00 + (v & 0x3FF));
    return 2;
}

/// Convert UTF-8 to UTF-16 in `out`, stopping before a code unit that does
/// not fit. Invalid UTF-8 decodes to U+FFFD one byte at a time, so a store
/// that was corrupted upstream still yields displayable text. Returns the
/// number of code units written.
pub fn utf8ToWide(utf8: []const u8, out: []u16) usize {
    var pos: usize = 0;
    const view = std.unicode.Utf8View.init(utf8) catch {
        for (utf8) |b| {
            var pair: [2]u16 = undefined;
            const n = encodeUtf16(if (b < 0x80) b else replacement, &pair);
            if (pos + n > out.len) break;
            for (pair[0..n]) |u| {
                out[pos] = u;
                pos += 1;
            }
        }
        return pos;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        var pair: [2]u16 = undefined;
        const n = encodeUtf16(cp, &pair);
        if (pos + n > out.len) break;
        for (pair[0..n]) |u| {
            out[pos] = u;
            pos += 1;
        }
    }
    return pos;
}

/// The longest prefix of `text` that fits in `max` bytes without splitting a
/// UTF-8 sequence. Used to truncate text into fixed-size stores.
pub fn truncateUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Copy `src` into `dst` as a NUL-terminated string, cutting on a UTF-8 code
/// point boundary so the C side never sees half a character. `dst` must be
/// non-empty: one byte is always reserved for the terminator. Returns the
/// number of bytes copied, excluding the terminator.
pub fn copyCString(dst: []u8, src: []const u8) usize {
    const cut = truncateUtf8(src, dst.len - 1);
    @memcpy(dst[0..cut.len], cut);
    dst[cut.len] = 0;
    return cut.len;
}

/// Case-insensitive UTF-8 comparison, case-folding per code point after
/// canonical decomposition, so an NFC spelling and an NFD spelling of one
/// name compare equal (see nfd.zig for the covered ranges). Win32 names
/// files case-insensitively, so a guest opening "CAF\u{00C9}.TXT" must find
/// "caf\u{00E9}.txt" on disk; byte-wise ASCII folding alone misses the
/// accent and every non-ASCII letter, and code-point folding alone misses
/// the decomposed spelling a macOS-created file carries.
pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return nfd.eqlFolded(a, b, foldCodepoint) orelse false;
}

/// Case-insensitive comparison for a name the host filesystem holds as
/// arbitrary bytes (filenames, module names). Folds per code point when both
/// sides are valid UTF-8, and falls back to folding ASCII bytes otherwise, so
/// a name that is not valid UTF-8 still matches the same bytes in another
/// case. A case that matters only above ASCII ("CAFÉ.TXT" against
/// "café.txt") resolves through the first branch.
pub fn eqlIgnoreCaseName(a: []const u8, b: []const u8) bool {
    return eqlIgnoreCase(a, b) or std.ascii.eqlIgnoreCase(a, b);
}

/// Fold a name into the key two spellings of one identity share, writing the
/// lowercase form into `out` and returning the written prefix. Used for
/// module-registry keys, where ASCII folding alone gives one module two
/// entries and loads it twice. Folding preserves the UTF-8 length, so `out`
/// needs `name.len` bytes; a name that is not valid UTF-8 folds its ASCII
/// bytes instead, matching what the rest of the comparison falls back to.
pub fn foldKeyUtf8(name: []const u8, out: []u8) []const u8 {
    const view = std.unicode.Utf8View.init(name) catch {
        const n = @min(name.len, out.len);
        for (0..n) |i| out[i] = std.ascii.toLower(name[i]);
        return out[0..n];
    };
    var n: usize = 0;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const folded = foldCodepoint(cp);
        const width = std.unicode.utf8CodepointSequenceLength(folded) catch continue;
        if (n + width > out.len) break;
        n += std.unicode.utf8Encode(folded, out[n..]) catch continue;
    }
    return out[0..n];
}

/// Fold one code point for case-insensitive comparison: the BMP folds
/// through unicase (including its fold-only specials, final sigma and long
/// s), and the astral scripts whose capitals pair at a fixed offset fold
/// through foldAstral. Folding the whole code point, never a surrogate
/// half, keeps two different astral letters sharing a leading surrogate
/// (U+10400 and U+10401) distinct.
fn foldCodepoint(cp: u21) u21 {
    if (cp < 0x10000) return unicase.foldKey(@intCast(cp));
    return foldAstral(cp);
}

fn foldAstral(cp: u21) u21 {
    // Deseret, Osage, Adlam, Medefaidrin, Old Hungarian and Warang Citi
    // capitals sit a fixed distance below their small letters. Each pair
    // was verified against the Unicode simple mappings when written.
    const pairs = [_]struct { lo: u21, hi: u21 }{
        .{ .lo = 0x10400, .hi = 0x10427 }, // Deseret
        .{ .lo = 0x104B0, .hi = 0x104D3 }, // Osage
        .{ .lo = 0x1E900, .hi = 0x1E921 }, // Adlam
        .{ .lo = 0x16E40, .hi = 0x16E5F }, // Medefaidrin
        .{ .lo = 0x10C80, .hi = 0x10CB2 }, // Old Hungarian
        .{ .lo = 0x118A0, .hi = 0x118BF }, // Warang Citi
    };
    for (pairs) |p| {
        const span = p.hi - p.lo;
        if (cp >= p.lo and cp <= p.hi) return cp + span + 1;
        const small_lo = p.lo + span + 1;
        if (cp >= small_lo and cp <= p.hi + span + 1) return cp;
    }
    return cp;
}

const testing = std.testing;

test "wideToUtf8 combines surrogate pairs" {
    const wide = [_]u16{ 0xD83D, 0xDE00, 'a' }; // U+1F600 then 'a'
    var out: [8]u8 = undefined;
    try testing.expectEqualStrings("\u{1F600}a", wideToUtf8(&wide, &out));
}

test "wideToUtf8 substitutes unpaired surrogates instead of failing" {
    // A lone high half and a lone low half each decode to U+FFFD, and the
    // characters around them survive.
    const wide = [_]u16{ 'a', 0xD800, 'b', 0xDC00, 'c' };
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}c", wideToUtf8(&wide, &out));
}

test "wideToUtf8 stops on a code point boundary" {
    // 200 CJK characters need 600 UTF-8 bytes and do not fit in 512.
    var wide: [200]u16 = undefined;
    @memset(&wide, 0x4F60);
    var out: [512]u8 = undefined;
    const written = wideToUtf8(&wide, &out);
    try testing.expectEqual(@as(usize, 510), written.len);
    _ = try std.unicode.Utf8View.init(written);
}

test "truncateUtf8 never splits a code point" {
    // "ab" + U+00E9 (2 bytes) + U+4F60 (3 bytes)
    const s = "ab\u{00e9}\u{4f60}";
    try testing.expectEqualStrings("ab", truncateUtf8(s, 3));
    try testing.expectEqualStrings("ab\u{00e9}", truncateUtf8(s, 4));
    try testing.expectEqualStrings("ab\u{00e9}", truncateUtf8(s, 5));
    try testing.expectEqualStrings("ab\u{00e9}", truncateUtf8(s, 6));
    try testing.expectEqualStrings(s, truncateUtf8(s, 100));
}

test "copyCString terminates without splitting a character" {
    var buf: [4]u8 = undefined;
    // Three bytes of room: the two-byte é would not fit after "ab", so the
    // cut lands before it and leaves a decodable string behind.
    try testing.expectEqual(@as(usize, 2), copyCString(&buf, "ab\u{00e9}cd"));
    try testing.expectEqualStrings("ab", std.mem.span(@as([*:0]const u8, @ptrCast(&buf))));
    try testing.expectEqual(@as(usize, 3), copyCString(&buf, "abcde"));
    try testing.expectEqualStrings("abc", std.mem.span(@as([*:0]const u8, @ptrCast(&buf))));
    // A single-byte buffer holds nothing but the terminator.
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), copyCString(&one, "abc"));
    try testing.expectEqual(@as(u8, 0), one[0]);
}

test "utf8ToWide encodes astral characters as surrogate pairs" {
    var out: [4]u16 = undefined;
    const n = utf8ToWide("a\u{1F600}", &out);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(u16, 'a'), out[0]);
    try testing.expectEqual(@as(u16, 0xD83D), out[1]);
    try testing.expectEqual(@as(u16, 0xDE00), out[2]);
}

test "utf8ToWide round-trips through wideToUtf8" {
    var wide: [8]u16 = undefined;
    const n = utf8ToWide("héllo \u{4f60}", &wide);
    var out: [32]u8 = undefined;
    try testing.expectEqualStrings("héllo \u{4f60}", wideToUtf8(wide[0..n], &out));
}

test "utf8ToWide stops before a code unit that does not fit" {
    var out: [1]u16 = undefined;
    // The emoji needs two units; only the 'a' fits.
    try testing.expectEqual(@as(usize, 1), utf8ToWide("a\u{1F600}", &out));
    try testing.expectEqual(@as(u16, 'a'), out[0]);
}

test "eqlIgnoreCase folds non-ASCII letters" {
    try testing.expect(eqlIgnoreCase("CAFÉ.TXT", "café.txt"));
    try testing.expect(eqlIgnoreCase("ReadMe.TXT", "readme.txt"));
    // Different lengths and different letters stay distinct.
    try testing.expect(!eqlIgnoreCase("café.txt", "cafe.txt"));
    try testing.expect(!eqlIgnoreCase("readme.txt", "readme.tx"));
}

test "eqlIgnoreCase rejects invalid UTF-8 rather than matching" {
    try testing.expect(!eqlIgnoreCase("\xC3", "\xC3"));
    try testing.expect(eqlIgnoreCase("\xC3\xA9", "\xC3\xA9"));
}

test "eqlIgnoreCaseName folds non-UTF-8 bytes by their ASCII case" {
    // A host name that is not valid UTF-8 still resolves to itself in another
    // case, which is what the filesystem accepts.
    try testing.expect(eqlIgnoreCaseName("CAF\xE9.TXT", "caf\xE9.txt"));
    try testing.expect(!eqlIgnoreCaseName("caf\xE9.txt", "cafe.txt"));
    try testing.expect(eqlIgnoreCaseName("café.txt", "CAFÉ.TXT"));
}

test "foldKeyUtf8 puts both spellings of one name on one key" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("café.txt", foldKeyUtf8("CAFÉ.TXT", &buf));
    try testing.expectEqualStrings("москва.dll", foldKeyUtf8("Москва.DLL", &buf));
    // Astral characters without case pass through whole.
    try testing.expectEqualStrings("\u{1F600}.dll", foldKeyUtf8("\u{1F600}.DLL", &buf));
    // Astral capitals fold onto their small letters.
    try testing.expectEqualStrings("\u{10428}.dll", foldKeyUtf8("\u{10400}.DLL", &buf));
    // Invalid UTF-8 folds the ASCII bytes and leaves the rest alone.
    try testing.expectEqualStrings("caf\xE9.txt", foldKeyUtf8("CAF\xE9.TXT", &buf));
}

test "foldKeyUtf8 never writes past the destination" {
    var buf: [4]u8 = undefined;
    // Six bytes of name, four of room: each character that fits is written
    // whole, so a short destination loses the tail, never half a character.
    const key = foldKeyUtf8("héllo", &buf);
    try testing.expectEqualStrings("hél", key);
    _ = try std.unicode.Utf8View.init(key);
}

test "eqlIgnoreCase folds astral letters without merging distinct ones" {
    // Deseret capital and small letter are one name; the next capital is not.
    try testing.expect(eqlIgnoreCase("\u{10400}.dll", "\u{10428}.dll"));
    try testing.expect(!eqlIgnoreCase("\u{10400}.dll", "\u{10401}.dll"));
    try testing.expect(!eqlIgnoreCase("\u{10400}.dll", "\u{10429}.dll"));
}

test "eqlIgnoreCase meets NFC and NFD spellings of one name" {
    // Precomposed e acute against e + combining acute, in either case.
    try testing.expect(eqlIgnoreCase("caf\u{00E9}.txt", "cafe\u{0301}.txt"));
    try testing.expect(eqlIgnoreCase("CAF\u{00C9}.TXT", "cafe\u{0301}.txt"));
    try testing.expect(eqlIgnoreCaseName("caf\u{00E9}.txt", "cafe\u{0301}.txt"));
    // A different accent stays a different name.
    try testing.expect(!eqlIgnoreCase("caf\u{00E9}.txt", "cafe\u{0300}.txt"));
}

test "eqlIgnoreCase folds final sigma and sharp s capitals" {
    try testing.expect(eqlIgnoreCase("\u{03A3}.txt", "\u{03C2}.txt"));
    try testing.expect(eqlIgnoreCase("\u{03A3}.txt", "\u{03C3}.txt"));
    try testing.expect(eqlIgnoreCase("\u{1E9E}.txt", "\u{00DF}.txt"));
    try testing.expect(eqlIgnoreCase("\u{212A}.txt", "k.txt"));
}
