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
//! rather than to CP1252; see `src/ansi.zig` for the ANSI side.

const std = @import("std");
const nfd = @import("nfd.zig");
const unicase = @import("unicase.zig");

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

/// Number of UTF-16 code units `utf8ToWide` produces for `utf8`, so the
/// wide length getters report what the wide text getters will copy.
pub fn utf16Len(utf8: []const u8) usize {
    var scratch: [2]u16 = undefined;
    var n: usize = 0;
    const view = std.unicode.Utf8View.init(utf8) catch {
        for (utf8) |b| {
            n += encodeUtf16(if (b < 0x80) b else replacement, &scratch);
        }
        return n;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        n += encodeUtf16(cp, &scratch);
    }
    return n;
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
/// UTF-8 sequence. Used to truncate text into fixed-size stores. Text that
/// is not valid UTF-8 (arbitrary host filename bytes) is cut the same way
/// and then back to the last valid sequence end, so the result is always
/// valid UTF-8 rather than a lead byte plus an unrelated ASCII byte.
pub fn truncateUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    if (std.unicode.Utf8View.init(text[0..end]) catch null == null) {
        // Invalid bytes inside the prefix: keep only the valid head.
        // One walk: `utf8Decode` rejects overlong forms, surrogate
        // halves and out-of-range code points per sequence, so the
        // valid head is the prefix before the first bad sequence —
        // no per-sequence re-validation of the whole prefix (O(n^2)).
        var valid_end: usize = 0;
        var i: usize = 0;
        while (i < end) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
            if (i + seq_len > end) break;
            _ = std.unicode.utf8Decode(text[i .. i + seq_len]) catch break;
            i += seq_len;
            valid_end = i;
        }
        end = valid_end;
    }
    return text[0..end];
}

/// Number of UTF-8 code points in `text`. Invalid UTF-8 counts one per
/// byte, matching the one-byte-at-a-time U+FFFD policy of `utf8ToWide`.
pub fn utf8CodepointCount(text: []const u8) usize {
    var view = std.unicode.Utf8View.init(text) catch return text.len;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint() != null) n += 1;
    return n;
}

/// Byte offset in `text` of the `cp_index`-th code point (clamped to the
/// text length). Units: `cp_index` is a code-point index, return is bytes.
pub fn byteOffsetOfCodepoint(text: []const u8, cp_index: usize) usize {
    var view = std.unicode.Utf8View.init(text) catch return @min(cp_index, text.len);
    var it = view.iterator();
    var n: usize = 0;
    while (n < cp_index) : (n += 1) {
        if (it.nextCodepoint() == null) return text.len;
    }
    return it.i;
}

/// Code-point index of byte offset `byte_off` in `text`, rounding a
/// mid-sequence offset down to the start of its code point. Units: input
/// bytes, output code points.
pub fn codepointIndexOfByte(text: []const u8, byte_off: usize) usize {
    var view = std.unicode.Utf8View.init(text) catch return @min(byte_off, text.len);
    var it = view.iterator();
    var n: usize = 0;
    while (it.i < byte_off) {
        if (it.nextCodepoint() == null) break;
        // A mid-sequence offset belongs to the code point it falls in,
        // whose index is the count completed before it.
        if (it.i > byte_off) break;
        n += 1;
    }
    return n;
}

/// Copy `src` into `dst` as a NUL-terminated string, cutting on a UTF-8 code
/// point boundary so the C side never sees half a character. `dst` must be
/// non-empty: one byte is always reserved for the terminator. Returns the
/// number of bytes copied, excluding the terminator.
pub fn copyCString(dst: []u8, src: []const u8) usize {
    std.debug.assert(dst.len > 0);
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
    // Fast path: pure-ASCII names (the overwhelming case: DLLs, env vars,
    // classes, files) fold bytewise. The NFD path below re-validates the
    // whole UTF-8 text, decomposes and folds per code point, and sorts
    // combining marks per segment — measured ~15us per 128-byte compare vs
    // ~0.02us bytewise. ASCII bytes decompose to themselves and fold to
    // lowercase, so the two paths agree on ASCII input; a non-ASCII byte
    // anywhere takes the full folded path unchanged.
    if (isPureAscii(a) and isPureAscii(b)) {
        return std.ascii.eqlIgnoreCase(a, b);
    }
    return nfd.eqlFolded(a, b, foldCodepoint) orelse false;
}

pub fn isPureAscii(s: []const u8) bool {
    // 8 bytes at a time: a plain byte loop is what SWAR/vectorised
    // `std.ascii.eqlIgnoreCase` then rescans, so the ASCII check must
    // not itself cost a scalar pass per byte on the table-scan paths
    // (env vars, window classes) that call these compares per entry.
    var i: usize = 0;
    while (i + 8 <= s.len) : (i += 8) {
        const chunk = std.mem.readInt(u64, s[i..][0..8], .little);
        if (chunk & 0x8080_8080_8080_8080 != 0) return false;
    }
    while (i < s.len) : (i += 1) {
        if (s[i] >= 0x80) return false;
    }
    return true;
}

/// Case-insensitive comparison for a name the host filesystem holds as
/// arbitrary bytes (filenames, module names). Folds per code point when both
/// sides are valid UTF-8, and falls back to folding ASCII bytes otherwise, so
/// a name that is not valid UTF-8 still matches the same bytes in another
/// case. A case that matters only above ASCII ("CAFÉ.TXT" against
/// "café.txt") resolves through the first branch.
/// One-pass ASCII-fold comparison: `true`/`false` when every byte pair up
/// to the deciding difference is ASCII (ASCII bytes decompose to
/// themselves and fold to lowercase, so a differing ASCII pair settles the
/// folded comparison too), `null` when a non-ASCII byte appears first and
/// the full folded path must decide. Lengths differing with no deciding
/// pair also yields `null`: the longer side's tail may carry a combining
/// mark the folded path would absorb.
fn eqlAsciiFold(a: []const u8, b: []const u8) ?bool {
    if (a.len != b.len) {
        // A deciding pair can still settle it before any non-ASCII byte.
        const n = @min(a.len, b.len);
        for (a[0..n], b[0..n]) |ca, cb| {
            if (ca >= 0x80 or cb >= 0x80) return null;
            if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
        }
        return null;
    }
    for (a, b) |ca, cb| {
        if (ca >= 0x80 or cb >= 0x80) return null;
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

pub fn eqlIgnoreCaseName(a: []const u8, b: []const u8) bool {
    // Pure ASCII on both sides is the overwhelming case (env names, class
    // names, module names): one pass both proves ASCII and compares,
    // exiting at the first differing pair instead of pre-scanning both
    // strings (isPureAscii x2) and then rescanning to fold.
    if (eqlAsciiFold(a, b)) |eq| return eq;
    if (eqlIgnoreCase(a, b)) return true;
    // Invalid UTF-8 reaches here as CP1252 bytes (registry value names,
    // module names): fold each byte through the ANSI code page so
    // 0xC9/0xE9 compare equal, not only ASCII case.
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (unicase.toLowerAnsiByte(ca) != unicase.toLowerAnsiByte(cb)) return false;
    }
    return true;
}

/// Fold a name into the key two spellings of one identity share, writing the
/// folded *decomposed* (NFD) form into `out`, so an NFC spelling
/// ("caf\u{00E9}.txt") and its NFD twin ("cafe\u{0301}.txt") share one key —
/// the same equivalence `eqlIgnoreCase` proves, which a plain code-point
/// fold missed (the two keys differed in length and bytes, so the registry
/// loaded one module twice). Decomposition can grow a name (one precomposed
/// code point becomes 2-3), so `out` should hold `name.len * 3`; a shorter
/// destination stops on a code point boundary. A name that is not valid
/// UTF-8 folds its ASCII bytes instead, matching the comparison fallback.
pub fn foldKeyUtf8(name: []const u8, out: []u8) []const u8 {
    // ASCII has no decompositions or combining marks. Its Unicode fold
    // is the ASCII lowercase mapping, including when the output truncates.
    if (isPureAscii(name)) {
        const n = @min(name.len, out.len);
        return std.ascii.lowerString(out[0..n], name[0..n]);
    }
    const view = std.unicode.Utf8View.init(name) catch {
        // CP1252 fallback, matching eqlIgnoreCaseName: fold accented
        // bytes (0xC9 -> 0xE9), not only ASCII, or a key and a comparison
        // disagree about whether two spellings are one name.
        const n = @min(name.len, out.len);
        for (0..n) |i| out[i] = unicase.toLowerAnsiByte(name[i]);
        return out[0..n];
    };
    _ = view;
    // FoldedIter decomposes, folds, and canonically orders combining marks
    // exactly as eqlFolded compares, so a key and a comparison can never
    // disagree about whether two spellings are one name.
    var n: usize = 0;
    var iter = nfd.FoldedIter{ .text = name };
    while (iter.next(foldCodepoint)) |folded| {
        const width = std.unicode.utf8CodepointSequenceLength(folded) catch continue;
        if (n + width > out.len) break;
        n += std.unicode.utf8Encode(folded, out[n..]) catch continue;
    }
    return out[0..n];
}

test "ASCII fold key agrees with Unicode folding and respects output length" {
    var ascii: [128]u8 = undefined;
    for (&ascii, 0..) |*byte, i| byte.* = @intCast(i);
    var expected: [ascii.len]u8 = undefined;
    var iter = nfd.FoldedIter{ .text = &ascii };
    for (&expected) |*byte| byte.* = @intCast(iter.next(foldCodepoint).?);
    try std.testing.expectEqual(@as(?u21, null), iter.next(foldCodepoint));
    var out: [ascii.len]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &expected, foldKeyUtf8(&ascii, &out));
    try std.testing.expectEqualSlices(u8, expected[0..70], foldKeyUtf8(&ascii, out[0..70]));
}

/// Fold one code point for case-insensitive comparison: the BMP folds
/// through unicase (including its fold-only specials, final sigma and long
/// s), and the astral scripts whose capitals pair at a fixed offset fold
/// through foldAstral. Folding the whole code point, never a surrogate
/// half, keeps two different astral letters sharing a leading surrogate
/// (U+10400 and U+10401) distinct.
pub fn foldCodepoint(cp: u21) u21 {
    if (cp < 0x10000) return unicase.foldKey(@intCast(cp));
    return foldAstral(cp);
}

/// Astral scripts whose capitals sit a fixed distance below their small
/// letters: `cap_lo..cap_hi` are the capitals, `offset` is small minus
/// capital. The offset is not always the capital count plus one: Osage and
/// Old Hungarian reserve digits and numerals between the cases, so the
/// offset is wider than the range (verified against the Unicode simple
/// mappings). One table feeds both directions so they cannot drift.
const astral_pairs = [_]struct { cap_lo: u21, cap_hi: u21, offset: u21 }{
    .{ .cap_lo = 0x10400, .cap_hi = 0x10427, .offset = 0x28 }, // Deseret
    .{ .cap_lo = 0x104B0, .cap_hi = 0x104D3, .offset = 0x28 }, // Osage
    .{ .cap_lo = 0x1E900, .cap_hi = 0x1E921, .offset = 0x22 }, // Adlam
    .{ .cap_lo = 0x16E40, .cap_hi = 0x16E5F, .offset = 0x20 }, // Medefaidrin
    .{ .cap_lo = 0x10C80, .cap_hi = 0x10CB2, .offset = 0x40 }, // Old Hungarian
    .{ .cap_lo = 0x118A0, .cap_hi = 0x118BF, .offset = 0x20 }, // Warang Citi
};

fn foldAstral(cp: u21) u21 {
    for (astral_pairs) |p| {
        if (cp >= p.cap_lo and cp <= p.cap_hi) return cp + p.offset;
        const small_lo = p.cap_lo + p.offset;
        if (cp >= small_lo and cp <= p.cap_hi + p.offset) return cp;
    }
    return cp;
}

/// Lowercase one code point the way `towlower` does: BMP through unicase,
/// astral capitals at a fixed offset through foldAstral.
pub fn lowerCodepoint(cp: u21) u21 {
    if (cp < 0x10000) return unicase.toLower(@intCast(cp));
    return foldAstral(cp);
}

/// Uppercase one code point the way `towupper` does. The astral scripts in
/// `foldAstral` pair capitals below smalls, so the reverse offset applies;
/// other astral code points pass through unchanged.
pub fn upperCodepoint(cp: u21) u21 {
    if (cp < 0x10000) return unicase.toUpper(@intCast(cp));
    for (astral_pairs) |p| {
        const small_lo = p.cap_lo + p.offset;
        if (cp >= small_lo and cp <= p.cap_hi + p.offset) return cp - p.offset;
    }
    return cp;
}

/// One step of the decomposed-fold stream over UTF-16 units, mirroring
/// `nfd.FoldedIter` for wide text: decode a code point, split it into
/// canonical pieces, fold each piece, and canonically reorder combining
/// marks within a starter segment. Used by the wide comparison helpers so
/// an astral letter folds as a whole code point and an NFC spelling meets
/// its NFD twin, instead of comparing surrogate halves byte-wise.
pub const WideFoldIter = struct {
    wide: []const u16,
    unit_pos: usize = 0,
    peeked: ?Decoded = null,
    seg: [32]u21 = undefined,
    seg_len: usize = 0,
    seg_pos: usize = 0,
    overflow: [32]u21 = undefined,
    overflow_len: usize = 0,
    done: bool = false,

    const Decoded = struct { cp: u21, next: usize };

    fn readCp(self: *WideFoldIter) ?Decoded {
        if (self.peeked) |p| {
            self.peeked = null;
            return p;
        }
        if (self.unit_pos >= self.wide.len) return null;
        const step = nextCodepoint(self.wide, self.unit_pos);
        self.unit_pos = step.next;
        return .{ .cp = step.cp, .next = step.next };
    }

    fn fillSegment(self: *WideFoldIter) bool {
        self.seg_len = 0;
        self.seg_pos = 0;
        var first = true;
        while (true) {
            const decoded = self.readCp() orelse break;
            var pieces: [nfd.max_decomp]u21 = undefined;
            const count = nfd.decompose(decoded.cp, &pieces);
            if (!first and nfd.combiningClass(pieces[0]) == 0) {
                self.peeked = decoded;
                break;
            }
            first = false;
            // Past overflow the pieces are dropped, matching FoldedIter:
            // 32 buffered plus 32 held already exceed any real name, and
            // the comparison stays total.
            for (pieces[0..count]) |piece| {
                const folded = foldCodepoint(piece);
                if (self.seg_len < self.seg.len) {
                    self.seg[self.seg_len] = folded;
                    self.seg_len += 1;
                } else if (self.overflow_len < self.overflow.len) {
                    self.overflow[self.overflow_len] = folded;
                    self.overflow_len += 1;
                }
            }
            if (self.seg_len >= self.seg.len) break;
        }
        sortMarks(&self.seg, self.seg_len);
        return self.seg_len > 0;
    }

    fn sortMarks(seg: []u21, len: usize) void {
        if (len <= 2) return;
        for (1..len) |idx| {
            const key = seg[idx];
            const kc = nfd.combiningClass(key);
            var j = idx;
            while (j > 1 and nfd.combiningClass(seg[j - 1]) > kc) {
                seg[j] = seg[j - 1];
                j -= 1;
            }
            seg[j] = key;
        }
    }

    pub fn nextCp(self: *WideFoldIter) ?u21 {
        while (true) {
            if (self.seg_pos < self.seg_len) {
                const cp = self.seg[self.seg_pos];
                self.seg_pos += 1;
                if (self.seg_pos == self.seg_len) {
                    self.seg_len = 0;
                    self.seg_pos = 0;
                }
                return cp;
            }
            if (self.done) return null;
            if (self.overflow_len > 0) {
                @memcpy(self.seg[0..self.overflow_len], self.overflow[0..self.overflow_len]);
                self.seg_len = self.overflow_len;
                self.overflow_len = 0;
                self.seg_pos = 0;
                continue;
            }
            if (!self.fillSegment()) {
                self.done = true;
                return null;
            }
        }
    }
};

/// Case-insensitive wide comparison over folded code points (astral-aware,
/// NFC/NFD-insensitive). Returns -1/0/1 by first differing folded piece,
/// then by length. Both inputs may be NUL-terminated spans or not: the
/// NUL unit ends the string when present.
pub fn eqlWideIgnoreCase(a: []const u16, b: []const u16) i32 {
    // Fast path for pure-ASCII wide strings (overwhelming common case for
    // Win32 filenames, class names, window titles): ASCII units < 0x80 are
    // starters that never decompose or reorder with preceding characters,
    // so a single-pass comparison agrees identically with WideFoldIter and
    // falls back on the first non-ASCII unit.
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ca = a[i];
        const cb = b[i];
        if (ca == 0 or cb == 0) {
            if (ca == 0 and cb == 0) return 0;
            return if (ca == 0) -1 else 1;
        }
        if (ca >= 0x80 or cb >= 0x80) return eqlWideIgnoreCaseFolded(a, b);
        const la = if (ca >= 'A' and ca <= 'Z') ca + 32 else ca;
        const lb = if (cb >= 'A' and cb <= 'Z') cb + 32 else cb;
        if (la != lb) return if (la < lb) -1 else 1;
    }
    if (i < a.len and a[i] != 0) return 1;
    if (i < b.len and b[i] != 0) return -1;
    return 0;
}

fn eqlWideIgnoreCaseFolded(a: []const u16, b: []const u16) i32 {
    const as = stripWideNul(a);
    const bs = stripWideNul(b);
    var ia = WideFoldIter{ .wide = as };
    var ib = WideFoldIter{ .wide = bs };
    while (true) {
        const lhs = ia.nextCp();
        const rhs = ib.nextCp();
        if (lhs == null and rhs == null) return 0;
        if (lhs == null) return -1;
        if (rhs == null) return 1;
        if (lhs.? < rhs.?) return -1;
        if (lhs.? > rhs.?) return 1;
    }
}

/// Drop a trailing NUL unit and anything after it: wide spans handed to
/// the stubs are usually copied out of a fixed buffer past the terminator.
/// Start byte of the last grapheme cluster in `text[0..end]`: the previous
/// code point, extended back over combining marks, variation selectors,
/// skin-tone modifiers, a ZWJ-joined sequence, and a regional-indicator
/// pair (flag). Backspace uses this so one press removes one user-perceived
/// character ("e" + combining acute, a ZWJ family emoji, a flag) instead
/// of leaving half a cluster that no longer renders as typed. Invalid
/// trailing bytes step back one byte at a time.
pub fn prevGraphemeStart(text: []const u8, end: usize) usize {
    if (end == 0 or end > text.len) return 0;
    var start = prevCodepointStart(text, end) orelse return end -| 1;
    while (start > 0) {
        const cp = decodeAt(text, start) orelse break;
        const prev = prevCodepointStart(text, start) orelse break;
        const prev_cp = decodeAt(text, prev) orelse break;
        if (prev_cp == 0x200D) {
            // This code point is joined over a ZWJ to the one before it.
            start = prevCodepointStart(text, prev) orelse break;
            continue;
        }
        if (!joinsPrevious(cp)) break;
        start = prev;
    }
    if (start > 0) {
        const last = decodeAt(text, start) orelse return start;
        if (last >= 0x1F1E6 and last <= 0x1F1FF) {
            // A flag is a PAIR of regional indicators. Count the run
            // ending at `end`: even length means `last` is the second
            // half of a pair (delete both); odd length means it starts
            // a new flag (delete it alone). Checking only the immediate
            // predecessor always deleted two for a 4-RI run.
            var run: usize = 0;
            var cursor: usize = end;
            while (cursor > 0) {
                const at = prevCodepointStart(text, cursor) orelse break;
                const cp = decodeAt(text, at) orelse break;
                if (cp < 0x1F1E6 or cp > 0x1F1FF) break;
                run += 1;
                cursor = at;
            }
            if (run % 2 == 0) {
                if (prevCodepointStart(text, start)) |prev| {
                    if (decodeAt(text, prev)) |before| {
                        if (before >= 0x1F1E6 and before <= 0x1F1FF) start = prev;
                    }
                }
            }
        }
    }
    return start;
}

fn joinsPrevious(cp: u21) bool {
    if (nfd.combiningClass(cp) != 0) return true;
    if (cp >= 0x1F1E6 and cp <= 0x1F1FF) return false; // regional indicators pair up in prevGraphemeStart, not here
    if (cp >= 0x1F188 and cp <= 0x1F1FF) return true; // enclosing marks/keycaps beyond U+036F have CCC 0
    if (cp >= 0x20D0 and cp <= 0x20F0) return true; // enclosing marks (incl. U+20E3 keycap)
    if (cp == 0x200D) return true;
    if (cp >= 0xFE00 and cp <= 0xFE0F) return true;
    if (cp >= 0x1F3FB and cp <= 0x1F3FF) return true;
    if (cp >= 0xE0100 and cp <= 0xE01EF) return true;
    return false;
}

fn prevCodepointStart(text: []const u8, end: usize) ?usize {
    if (end == 0) return null;
    var i = end - 1;
    while (i > 0 and (text[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

fn decodeAt(text: []const u8, at: usize) ?u21 {
    const seq_len = std.unicode.utf8ByteSequenceLength(text[at]) catch return null;
    if (at + seq_len > text.len) return null;
    return std.unicode.utf8Decode(text[at .. at + seq_len]) catch null;
}

pub fn stripWideNul(wide: []const u16) []const u16 {
    for (wide, 0..) |unit, idx| {
        if (unit == 0) return wide[0..idx];
    }
    return wide;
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

test "byteOffsetOfCodepoint and codepointIndexOfByte round trip non-ASCII" {
    // "a" + \u{00E9} (2 bytes, 1 code point) + U+1F600 (4 bytes, 1 code
    // point) + "b": code-point indexes differ from both byte offsets and
    // UTF-16 unit indexes, which is exactly the EM_* boundary confusion.
    const text = "a\u{00e9}\u{1f600}b";
    try testing.expectEqual(@as(usize, 4), utf8CodepointCount(text));
    try testing.expectEqual(@as(usize, 0), byteOffsetOfCodepoint(text, 0));
    try testing.expectEqual(@as(usize, 1), byteOffsetOfCodepoint(text, 1));
    try testing.expectEqual(@as(usize, 3), byteOffsetOfCodepoint(text, 2));
    try testing.expectEqual(@as(usize, 7), byteOffsetOfCodepoint(text, 3));
    try testing.expectEqual(@as(usize, 8), byteOffsetOfCodepoint(text, 99));
    try testing.expectEqual(@as(usize, 2), codepointIndexOfByte(text, 3));
    // A mid-sequence byte offset rounds down to its code point start.
    try testing.expectEqual(@as(usize, 2), codepointIndexOfByte(text, 5));
    try testing.expectEqual(@as(usize, 4), codepointIndexOfByte(text, 8));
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

test "eqlIgnoreCaseName folds CP1252 accented bytes" {
    try testing.expect(eqlIgnoreCaseName("CAFÉ.TXT", "café.txt"));
    var k1: [32]u8 = undefined;
    var k2: [32]u8 = undefined;
    try testing.expectEqualStrings(foldKeyUtf8("café.txt", &k1), foldKeyUtf8("CAFÉ.TXT", &k2));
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
    var buf2: [64]u8 = undefined;
    // NFC and NFD spellings share the decomposed key (registry identity).
    const nfc_key = foldKeyUtf8("CAFÉ.TXT", &buf);
    const nfd_len = foldKeyUtf8("cafe\u{0301}.txt", &buf2).len;
    try testing.expectEqualStrings("cafe\u{0301}.txt", nfc_key);
    try testing.expectEqual(nfc_key.len, nfd_len);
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
    // The key is decomposed, so "héllo" (é = e + combining acute) yields
    // "he" + combining acute in four bytes; the next "l" does not fit.
    const key = foldKeyUtf8("héllo", &buf);
    try testing.expectEqualStrings("he\u{0301}", key);
    _ = try std.unicode.Utf8View.init(key);
}

test "truncateUtf8 keeps invalid input valid" {
    // A lead byte followed by "(" must not survive the cut as "\xC3(".
    try testing.expectEqualStrings("", truncateUtf8("\xC3(zz", 2));
    try testing.expectEqualStrings("ab", truncateUtf8("ab\xC3(zz", 4));
    try testing.expectEqual(@as(usize, 0), truncateUtf8("\xFFa", 1).len);
}

test "truncateUtf8 rejects overlong and surrogate sequences in the head" {
    // utf8Decode accepts C0 80 (overlong NUL) and ED A0 80 (surrogate
    // U+D800); the valid head must stop before either.
    try testing.expectEqualStrings("ab", truncateUtf8("ab\xC0\x80cd", 4));
    try testing.expectEqualStrings("ab", truncateUtf8("ab\xED\xA0\x80cd", 5));
    try testing.expectEqualStrings("", truncateUtf8("\xC0\x80ab", 2));
}

test "prevGraphemeStart removes one cluster on backspace" {
    // Combining sequence: "e" + U+0301 is one cluster (3 bytes).
    try testing.expectEqual(@as(usize, 0), prevGraphemeStart("e\u{0301}", 3));
    try testing.expectEqual(@as(usize, 1), prevGraphemeStart("ae\u{0301}", 4));
    // Plain ASCII and astral: one code point each.
    try testing.expectEqual(@as(usize, 2), prevGraphemeStart("abc", 3));
    try testing.expectEqual(@as(usize, 0), prevGraphemeStart("\u{1F600}", 4));
    // ZWJ family: man + ZWJ + woman is one cluster.
    try testing.expectEqual(@as(usize, 0), prevGraphemeStart("\u{1F468}\u{200D}\u{1F469}", 11));
    // Flag: two regional indicators are one cluster.
    try testing.expectEqual(@as(usize, 0), prevGraphemeStart("\u{1F1FA}\u{1F1F8}", 8));
    // Skin tone joins its emoji.
    try testing.expectEqual(@as(usize, 0), prevGraphemeStart("\u{1F44B}\u{1F3FF}", 8));
    // Four regional indicators are two flags: backspace takes only the
    // second pair, leaving the first flag whole.
    try testing.expectEqual(@as(usize, 8), prevGraphemeStart("\u{1F1FA}\u{1F1F8}\u{1F1E8}\u{1F1E6}", 16));
    // Keycap sequence: '1' + variation selector + U+20E3 is one cluster.
    try testing.expectEqual(@as(usize, 0), prevGraphemeStart("1\u{FE0F}\u{20E3}", 7));
}

test "wide ignore-case folds astral letters and NFC/NFD" {
    // Deseret capital U+10400 vs small U+10428: one name.
    const cap: [2]u16 = .{ 0xD801, 0xDC00 };
    const small: [2]u16 = .{ 0xD801, 0xDC28 };
    const other: [2]u16 = .{ 0xD801, 0xDC01 };
    try testing.expectEqual(@as(i32, 0), eqlWideIgnoreCase(&cap, &small));
    try testing.expect(eqlWideIgnoreCase(&cap, &other) != 0);
    const nfc: [5]u16 = .{ 'c', 'a', 'f', 0x00E9, 0 };
    const nfdw: [6]u16 = .{ 'c', 'a', 'f', 'e', 0x0301, 0 };
    try testing.expectEqual(@as(i32, 0), eqlWideIgnoreCase(&nfc, &nfdw));
    try testing.expectEqual(@as(i32, 0), eqlWideIgnoreCase(&.{ 'A', 0 }, &.{
        'a', 0,
    }));
}

test "eqlIgnoreCase folds astral letters without merging distinct ones" {
    // Deseret capital and small letter are one name; the next capital is not.
    try testing.expect(eqlIgnoreCase("\u{10400}.dll", "\u{10428}.dll"));
    try testing.expect(!eqlIgnoreCase("\u{10400}.dll", "\u{10401}.dll"));
    try testing.expect(!eqlIgnoreCase("\u{10400}.dll", "\u{10429}.dll"));
}

test "eqlIgnoreCase meets Greek Extended and singleton spellings" {
    // U+1F04 (alpha with psili and oxia) against its decomposed spelling,
    // in both cases; the Ohm sign is canonically Omega and the Kelvin sign
    // is canonically K, so each meets the letter it decomposes to.
    try testing.expect(eqlIgnoreCase("\u{1F04}.txt", "\u{03B1}\u{0313}\u{0301}.txt"));
    try testing.expect(eqlIgnoreCase("\u{1F08}.txt", "\u{03B1}\u{0313}.txt"));
    try testing.expect(eqlIgnoreCase("\u{2126}.txt", "\u{03C9}.txt"));
    try testing.expect(eqlIgnoreCase("\u{212A}.txt", "k.txt"));
    // A different Greek Extended letter still differs.
    try testing.expect(!eqlIgnoreCase("\u{1F04}.txt", "\u{1F02}.txt"));
}

test "eqlIgnoreCase meets NFC and NFD spellings of one name" {
    // Precomposed e acute against e + combining acute, in either case.
    try testing.expect(eqlIgnoreCase("caf\u{00E9}.txt", "cafe\u{0301}.txt"));
    try testing.expect(eqlIgnoreCase("CAF\u{00C9}.TXT", "cafe\u{0301}.txt"));
    try testing.expect(eqlIgnoreCaseName("caf\u{00E9}.txt", "cafe\u{0301}.txt"));
    // A different accent stays a different name.
    try testing.expect(!eqlIgnoreCase("caf\u{00E9}.txt", "cafe\u{0300}.txt"));
}

test "astral pairs with reserved code points between the cases fold at their true offset" {
    // Osage capitals U+104B0.. and smalls U+104D8..: digits sit between the
    // ranges, so the offset (0x28) is wider than the capital count (0x24).
    try testing.expectEqual(@as(u21, 0x104D8), lowerCodepoint(0x104B0));
    try testing.expectEqual(@as(u21, 0x104FB), lowerCodepoint(0x104D3));
    try testing.expectEqual(@as(u21, 0x104B0), upperCodepoint(0x104D8));
    try testing.expect(eqlIgnoreCase("\u{104B0}.dll", "\u{104D8}.dll"));
    // Old Hungarian: offset 0x40 over a 0x33-wide capital range.
    try testing.expectEqual(@as(u21, 0x10CC0), lowerCodepoint(0x10C80));
    try testing.expectEqual(@as(u21, 0x10CF2), lowerCodepoint(0x10CB2));
    try testing.expectEqual(@as(u21, 0x10C80), upperCodepoint(0x10CC0));
    try testing.expect(eqlIgnoreCase("\u{10C80}.dll", "\u{10CC0}.dll"));
    // The reserved digits between the cases must not fold onto letters:
    // U+104D4 (Osage digit) and U+10CB3 (Old Hungarian numeral) pass through.
    try testing.expectEqual(@as(u21, 0x104D4), lowerCodepoint(0x104D4));
    try testing.expectEqual(@as(u21, 0x104D4), upperCodepoint(0x104D4));
    try testing.expectEqual(@as(u21, 0x10CB3), lowerCodepoint(0x10CB3));
    try testing.expectEqual(@as(u21, 0x10CB3), upperCodepoint(0x10CB3));
    // Every table row folds its whole capital range onto smalls and back.
    for (astral_pairs) |p| {
        var cp = p.cap_lo;
        while (cp <= p.cap_hi) : (cp += 1) {
            try testing.expectEqual(cp + p.offset, lowerCodepoint(cp));
            try testing.expectEqual(cp, upperCodepoint(cp + p.offset));
        }
    }
}

test "eqlIgnoreCase folds final sigma and sharp s capitals" {
    try testing.expect(eqlIgnoreCase("\u{03A3}.txt", "\u{03C2}.txt"));
    try testing.expect(eqlIgnoreCase("\u{03A3}.txt", "\u{03C3}.txt"));
    try testing.expect(eqlIgnoreCase("\u{1E9E}.txt", "\u{00DF}.txt"));
    try testing.expect(eqlIgnoreCase("\u{212A}.txt", "k.txt"));
}

test "eqlAsciiFold settles ASCII pairs and defers non-ASCII" {
    try testing.expectEqual(@as(?bool, true), eqlAsciiFold("Kernel32.DLL", "kernel32.dll"));
    try testing.expectEqual(@as(?bool, false), eqlAsciiFold("Kernel32.DLL", "user32.dll"));
    try testing.expectEqual(@as(?bool, false), eqlAsciiFold("abcX", "abd"));
    try testing.expectEqual(@as(?bool, null), eqlAsciiFold("readme.txt", "readme.tx"));
    try testing.expectEqual(@as(?bool, null), eqlAsciiFold("abcX", "abc"));
    try testing.expectEqual(@as(?bool, null), eqlAsciiFold("cafe", "cafe\u{0301}"));
    try testing.expectEqual(@as(?bool, null), eqlAsciiFold("caf\xC3\xA9", "caf\xC3\xA9"));
    try testing.expectEqual(@as(?bool, true), eqlAsciiFold("", ""));
}
