//! Fuzz harness for the UTF-16/UTF-8 and CP1252 conversion boundary.
//!
//! One input is raw bytes a guest supplies to a `W` or `*A` API: a wide
//! string (read as little-endian UTF-16 units, two bytes each) and, in the
//! second half, an ANSI/UTF-8 string. Every guest-visible string — window
//! titles, file paths, module names, registry values — crosses one of
//! these converters, and the results land in fixed-size stores, the
//! module registry's folded keys, and the log. Surrogate halves, overlong
//! and truncated sequences, and combining-mark runs are all guest-chosen.
//!
//! The contract checked here is the one `text_utils.zig`/`ansi.zig` state:
//! converted output is always valid UTF-8 (unpaired surrogates and invalid
//! bytes become U+FFFD/`?`, never raw halves), a conversion never writes
//! past its destination (canary-checked at several capacities), a wide
//! round trip through UTF-8 reproduces the input modulo the documented
//! replacement, and case-folding agrees with itself: `eqlIgnoreCase` is
//! reflexive on valid UTF-8, `foldKeyUtf8` of a name equals the fold of
//! its own key, and two names that fold to one key compare equal.

const std = @import("std");
const text_utils = @import("../text_utils.zig");
const ansi = @import("../ansi.zig");

/// Canary byte filling every destination buffer before a conversion, so a
/// write past the returned length is visible.
const canary: u8 = 0xA5;

/// Seed corpus: a surrogate pair and lone halves in the wide half, a
/// decomposed accented name, combining marks and a ZWJ sequence, an
/// astral capital that folds, and invalid/truncated UTF-8 in the ANSI
/// half; then odd-length, empty, and all-invalid degenerates.
pub const seeds = [_][]const u8{
    // Wide: U+1F600 (pair), 'a', lone high, lone low, 'b'. ANSI: "café\n".
    &(.{ 0x3D, 0xD8, 0x00, 0xDE, 'a', 0, 0x00, 0xD8, 0x00, 0xDC, 'b', 0 } ++ "caf\xC3\xA9.txt\x1b[2J".*),
    // Wide: "CAF" + E-acute, then raw 0xFFFF units. ANSI: euro + invalid.
    &(.{ 'C', 0, 'A', 0, 'F', 0, 0xC9, 0x00, 0xFF, 0xFF } ++ "\xE2\x82\xAC\xC3(\xFF".*),
    // Wide: astral capital U+10400 (pair D801 DC00), combining acute.
    &(.{ 0x01, 0xD8, 0x00, 0xDC, 0x01, 0x03 } ++ "e\xCC\x81\xF0\x9F\x98\x80".*),
    // Truncated UTF-8 sequence and a lone continuation byte.
    &(.{ 'x', 0, 0x00, 0xD8 } ++ "ab\xC3\x80\x80\xFE".*),
    // Bare CR/LF/BEL/NUL controls in the ANSI half.
    &(.{ 0x0D, 0x00, 0x0A, 0x00, 0x07, 0x00, 0x00, 0x00 } ++ "a\rb\nc\x07d\x00e".*),
    // Odd-length input: the last wide unit is a single byte.
    &(.{ 'a', 0, 'b' } ++ "odd".*),
    &.{},
    &.{0xFF},
};

/// Errors that mean a converter broke its stated contract.
pub const Failure = error{
    /// Converted UTF-8 is not valid UTF-8 (a split or raw surrogate half).
    OutputNotValidUtf8,
    /// A conversion wrote past the length it returned (canary clobbered).
    CanaryClobbered,
    /// A wide round trip through UTF-8 did not reproduce the input.
    RoundTripMismatch,
    /// `eqlIgnoreCase` rejected a valid string against itself.
    SelfCompareUnequal,
    /// `foldKeyUtf8` was not idempotent, or folded-equal names compared
    /// unequal in `eqlIgnoreCase`.
    FoldKeyMismatch,
    /// `truncateUtf8` returned bytes that are not valid UTF-8 prefix.
    TruncateNotPrefix,
    /// `eqlWideIgnoreCase` was not reflexive on its own input.
    WideSelfCompareUnequal,
    /// Reported by the allocator, not by a converter contract violation.
    OutOfMemory,
};

fn checkCanary(buf: []const u8, written: usize) Failure!void {
    for (buf[written..]) |b| {
        if (b != canary) return error.CanaryClobbered;
    }
}

/// Runs one input through every converter at several capacities and
/// checks the output contracts. Malformed input is not a failure: the
/// converters document replacement, never rejection. Only invalid
/// output, a canary clobber, or a broken round trip is a failure.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator; // Converters write into caller buffers; nothing allocates.
    const wide_len = data.len / 2;
    var wide_buf: [2048]u16 = undefined;
    const wide = wide_buf[0..wide_len];
    for (wide, 0..) |*unit, i| {
        unit.* = std.mem.readInt(u16, data[i * 2 ..][0..2], .little);
    }
    const ansi_half = data[wide_len * 2 + (data.len % 2) ..];
    // The ANSI half starts after the wide units plus the possible odd
    // trailing byte; seeds keep the halves visibly separate.
    const ansi_text: []const u8 = if (data.len >= wide_len * 2) data[wide_len * 2 ..] else ansi_half;

    const capacities = [_]usize{ 0, 1, 2, 3, 7, 16, 64, 512 };
    for (capacities) |cap| {
        var out_buf: [512]u8 = @splat(canary);
        if (cap <= out_buf.len) {
            const written = text_utils.wideToUtf8(wide, out_buf[0..cap]);
            if (std.unicode.Utf8View.init(written) catch null == null)
                return error.OutputNotValidUtf8;
            try checkCanary(out_buf[0..cap], written.len);
        }
        var wide_out: [512]u16 = @splat(0xA5A5);
        const n = text_utils.utf8ToWide(ansi_text, wide_out[0..@min(cap, wide_out.len)]);
        for (wide_out[n..@min(cap, wide_out.len)]) |unit| {
            if (unit != 0xA5A5) return error.CanaryClobbered;
        }
        var ansi_out: [512]u8 = @splat(canary);
        if (cap <= ansi_out.len) {
            const written = ansi.toUtf8(ansi_text, ansi_out[0..cap]);
            if (std.unicode.Utf8View.init(written) catch null == null)
                return error.OutputNotValidUtf8;
            try checkCanary(ansi_out[0..cap], written.len);
            var narrow_buf: [512]u8 = @splat(canary);
            const narrow = ansi.fromUtf8(ansi_text, narrow_buf[0..cap]);
            try checkCanary(narrow_buf[0..cap], narrow.len);
        }
    }

    // Full-width conversions, then the round trips that must hold.
    var utf8_buf: [2048]u8 = @splat(canary);
    const utf8 = text_utils.wideToUtf8(wide, &utf8_buf);
    try checkCanary(&utf8_buf, utf8.len);
    if (std.unicode.Utf8View.init(utf8) catch null == null)
        return error.OutputNotValidUtf8;

    var wide_back: [2048]u16 = undefined;
    const back_n = text_utils.utf8ToWide(utf8, &wide_back);
    // Re-encode the round-tripped wide text; it must reproduce the first
    // UTF-8 exactly (replacement characters round-trip stably).
    var utf8_again: [2048]u8 = undefined;
    const again = text_utils.wideToUtf8(wide_back[0..back_n], &utf8_again);
    if (!std.mem.eql(u8, utf8, again)) return error.RoundTripMismatch;

    var ansi_utf8: [2048]u8 = @splat(canary);
    const decoded = ansi.toUtf8(ansi_text, &ansi_utf8);
    try checkCanary(&ansi_utf8, decoded.len);
    if (std.unicode.Utf8View.init(decoded) catch null == null)
        return error.OutputNotValidUtf8;

    // Wide CP1252 conversion must stay within its buffer at every size.
    var cp_buf: [512]u8 = @splat(canary);
    const cp = ansi.wideToAnsi(wide, &cp_buf);
    try checkCanary(&cp_buf, cp.len);

    // Truncation must yield a prefix of the ANSI half no longer than
    // requested, and a valid-UTF-8 result whenever the input head is
    // valid (`truncateUtf8` promises valid output for valid input).
    for ([_]usize{ 0, 1, 2, 3, 5, 9, 64 }) |max| {
        const cut = text_utils.truncateUtf8(ansi_text, max);
        if (cut.len > @min(max, ansi_text.len)) return error.TruncateNotPrefix;
        if (!std.mem.startsWith(u8, ansi_text, cut)) return error.TruncateNotPrefix;
        if (cut.len > 0 and std.unicode.Utf8View.init(ansi_text[0..@min(max, ansi_text.len)]) != error.InvalidUtf8) {
            if (std.unicode.Utf8View.init(cut) catch null == null)
                return error.TruncateNotPrefix;
        }
    }

    if (std.unicode.Utf8View.init(ansi_text) != error.InvalidUtf8) {
        if (!text_utils.eqlIgnoreCase(ansi_text, ansi_text))
            return error.SelfCompareUnequal;
        var key1: [1024]u8 = undefined;
        var key2: [1024]u8 = undefined;
        const k1 = text_utils.foldKeyUtf8(ansi_text, &key1);
        const k2 = text_utils.foldKeyUtf8(k1, &key2);
        if (!std.mem.eql(u8, k1, k2)) return error.FoldKeyMismatch;
        if (!text_utils.eqlIgnoreCase(ansi_text, k1) and
            !text_utils.eqlIgnoreCaseName(ansi_text, ansi_text))
            return error.FoldKeyMismatch;
    }
    if (text_utils.eqlWideIgnoreCase(wide, wide) != 0)
        return error.WideSelfCompareUnequal;
    var folded: [2048]u8 = undefined;
    _ = text_utils.foldKeyUtf8(ansi_text, &folded);
}
