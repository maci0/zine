//! Fuzz harness for the Win32 code-page conversion boundary behind
//! `MultiByteToWideChar`/`WideCharToMultiByte` in
//! `win32/kernel32/locale.zig`.
//!
//! One input is one guest-chosen string in both directions at once: the
//! first half is read as CP1252/UTF-8 bytes, the second half as
//! little-endian UTF-16 units. Both split halves also carry a trailing
//! segment selecting the code page, the declared lengths, and the output
//! capacities, so mutations reach the `-1` (NUL-terminated) lengths, the
//! size queries, the too-small-buffer failures, and the invalid code
//! page rejection — shapes `text_conv` never drives, because it calls
//! the `ansi.zig`/`text_utils.zig` helpers directly and stores results
//! in slices whose returned length is the contract. Here the contract
//! is Win32's: the size query must agree with the conversion, a short
//! buffer fails with 0/122 and writes nothing, and a successful
//! conversion round-trips across the persistence boundary (see below).
//!
//! Layout: `data` splits at the first NUL (when present) into the
//! multibyte half and the wide half; one extra byte after the split
//! selects the code page (0 = CP1252, nonzero = CP_UTF8), and the
//! harness derives the remaining selectors from the bytes themselves.
//! Without a NUL the whole input is the multibyte half and the wide
//! half is derived from it, so structureless mutations still reach
//! both directions. Explicit-length calls use the byte counts the
//! buffers actually hold; the `-1` calls read the NUL the harness
//! plants after each half, which is exactly the guest C string the
//! stub's `trace.c_span` scans.
//!
//! Contracts checked, beyond absence of crashes:
//!
//! - size query: with a null output pointer the stub returns the exact
//!   count the buffered call writes, and a repeat query agrees;
//! - insufficient buffer: a capacity one short of the query, and a
//!   negative capacity, fail with 0 and last-error 122, writing
//!   nothing (sentinel-checked);
//! - success: the returned count equals the query, bytes past the
//!   written prefix keep their sentinel, and a repeat conversion
//!   reproduces the first byte-for-byte;
//! - pair across the trust boundary: multibyte -> wide -> multibyte
//!   reproduces the convertible text (CP1252: byte-identical except
//!   the five undefined bytes, which become `?`; UTF-8: the valid
//!   text, with each invalid byte replaced by U+FFFD on the way in and
//!   therefore `?` on the way back), and wide -> multibyte -> wide
//!   reproduces the wide text modulo the documented replacements
//!   (lone surrogates become U+FFFD/`?`, unmappable code points become
//!   `?` in CP1252);
//! - `lpUsedDefaultChar` (CP1252 wide side) is set exactly when the
//!   output holds a `?` that came from an unmappable or lone-surrogate
//!   code point, and is always 0 on the UTF-8 side;
//! - a zero length and an unsupported code page return 0 with
//!   ERROR_INVALID_PARAMETER and write nothing.
//!
//! Guest pointers are host pointers here (`trace.addr` is the identity
//! on native hosts), as in the locale unit tests.

const std = @import("std");
const locale = @import("../win32/kernel32/locale.zig");
const kernel32_error = @import("../win32/kernel32/error.zig");
const ansi = @import("../ansi.zig");

/// Seed corpus: CP1252 text with an undefined byte, UTF-8 text with an
/// astral character and an invalid byte, a wide surrogate pair beside an
/// unmappable CJK unit, a lone high surrogate, a truncated UTF-8 tail,
/// control and NUL bytes, and the empty/degenerate shapes.
pub const seeds = [_][]const u8{
    // CP1252 half ("caf\xE9 \x80\x81", euro + e-acute + undefined 0x81),
    // NUL split, selector 0, wide half mirroring it.
    &.{ 'c', 'a', 'f', 0xE9, ' ', 0x80, 0x81, 0, 0, 'c', 0, 'a', 0, 'f', 0, 0xE9, 0, 0xAC, 0x20 },
    // UTF-8 half: e-acute, CJK, astral emoji, invalid 0xFF; selector 1.
    &.{ 0xC3, 0xA9, 0xE4, 0xBD, 0xA0, 0xF0, 0x9F, 0x98, 0x80, 0xFF, 0, 1, 0x3D, 0xD8, 0x00, 0xDE, 0x60, 0x4F, 0xE9, 0x00 },
    // Wide: lone high, lone low, 'a'; multibyte: truncated UTF-8 tail.
    &.{ 'a', 'b', 0xC3, 0, 1, 0x00, 0xD8, 0x00, 0xDC, 'a', 0 },
    // Multibyte controls and an embedded NUL past the split.
    &.{ 'a', 0x0D, 0x0A, 'b', 'c', 0x07, 0, 0, 0x0D, 0, 0x0A, 0, 0 },
    // No NUL: the whole input is multibyte; the wide half is derived.
    "plain caf\xC3\xA9 text",
    &.{},
    &.{0xFF},
    &.{0x00},
};

/// Errors that mean a converter broke its stated contract.
pub const Failure = error{
    /// Size query and buffered call disagree on the required count.
    SizeQueryMismatch,
    /// A successful call returned a count past the output window, or
    /// wrote past the bytes it reported (sentinel clobbered).
    OutputOutOfWindow,
    /// A too-small or negative capacity reported success or wrote.
    ShortBufferAccepted,
    /// A failed call left last-error other than the documented code.
    WrongLastError,
    /// The same conversion twice produced different bytes.
    ConversionNotRepeatable,
    /// multibyte -> wide -> multibyte did not reproduce the text the
    /// documented replacements predict.
    MultibyteRoundTripMismatch,
    /// wide -> multibyte -> wide did not reproduce the units the
    /// documented replacements predict.
    WideRoundTripMismatch,
    /// `lpUsedDefaultChar` disagrees with the unmappable code points
    /// the conversion actually contained.
    UsedDefaultMismatch,
    /// An unsupported code page was accepted or wrote output.
    BadCodePageAccepted,
    /// Reported by the allocator, not by a converter contract violation.
    OutOfMemory,
};

const canary_u8: u8 = 0xA5;
const canary_u16: u16 = 0xA5A5;
const cp_utf8: u32 = 65001;
const cp1252: u32 = 1252;

/// Split `data` at the first NUL into the multibyte and wide halves.
/// The byte after the NUL, when present, selects the code page; without
/// a NUL the wide half is derived from the whole input so it still
/// converts, and the CP1252-CP selector comes from the byte sum.
fn split(data: []const u8) struct { mb: []const u8, wide_bytes: []const u8, is_utf8: bool } {
    if (std.mem.indexOfScalar(u8, data, 0)) |nul| {
        const after = data[nul + 1 ..];
        const is_utf8 = after.len > 0 and after[0] != 0;
        const wide_bytes = if (after.len > 1) after[1..] else after[0..0];
        return .{ .mb = data[0..nul], .wide_bytes = wide_bytes, .is_utf8 = is_utf8 };
    }
    var sum: u32 = 0;
    for (data) |b| sum +%= b;
    return .{ .mb = data, .wide_bytes = data, .is_utf8 = sum % 2 == 1 };
}

fn wideUnits(wide_bytes: []const u8, out: []u16) []const u16 {
    const n = wide_bytes.len / 2;
    for (0..n) |i| {
        out[i] = std.mem.readInt(u16, wide_bytes[i * 2 ..][0..2], .little);
    }
    return out[0..n];
}

/// Sentinel check for a byte window past the reported length.
fn checkByteCanary(buf: []const u8, written: usize) Failure!void {
    if (written > buf.len) return error.OutputOutOfWindow;
    for (buf[written..]) |b| {
        if (b != canary_u8) return error.OutputOutOfWindow;
    }
}

/// Allocate a canary-filled output window of `need + slack` units: the
/// stub's exact-capacity contract is checked against the window the
/// query sized, and the slack past `need` catches writes past the
/// reported length. Inputs reach 4096 bytes and a UTF-8 byte can widen
/// to two units, so fixed windows overflow — size from the query.
fn wideWindow(allocator: std.mem.Allocator, need: usize) Failure!?[]u16 {
    const buf = allocator.alloc(u16, need + 16) catch return error.OutOfMemory;
    @memset(buf, canary_u16);
    return buf;
}

fn byteWindow(allocator: std.mem.Allocator, need: usize) Failure!?[]u8 {
    const buf = allocator.alloc(u8, need + 16) catch return error.OutOfMemory;
    @memset(buf, canary_u8);
    return buf;
}

/// One direction of the pair assertions for the multibyte side: convert
/// `mb` (explicit length, then `-1` over the planted NUL) to wide,
/// verify query/exact/short/negative against each other, then convert
/// back and compare with the documented replacement text.
fn checkMultibyte(allocator: std.mem.Allocator, mb: []const u8, mb_nul: []const u8, is_utf8: bool) Failure!void {
    const cp: u32 = if (is_utf8) cp_utf8 else cp1252;

    // Explicit length: size query first (null output).
    const need = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb.ptr), @intCast(mb.len), 0, 0);
    if (need < 0) return error.SizeQueryMismatch;
    const need_usize: usize = @intCast(need);

    const out1 = (try wideWindow(allocator, need_usize)).?;
    defer allocator.free(out1);
    const got = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(out1.ptr), @intCast(out1.len));
    if (got != need) return error.SizeQueryMismatch;
    for (out1[need_usize..]) |u| {
        if (u != canary_u16) return error.OutputOutOfWindow;
    }

    // Repeatable, byte-for-byte.
    const out2 = (try wideWindow(allocator, need_usize)).?;
    defer allocator.free(out2);
    const got2 = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(out2.ptr), @intCast(out2.len));
    if (got2 != got) return error.ConversionNotRepeatable;
    if (!std.mem.eql(u16, out1[0..need_usize], out2[0..need_usize])) return error.ConversionNotRepeatable;

    // One short (and negative) capacity fails with 122, writing nothing.
    // Capacity 0 is the size-query sentinel, not a short buffer, so the
    // one-short check needs need >= 2 to pass a nonzero capacity.
    if (need_usize > 1) {
        const tiny = (try wideWindow(allocator, need_usize)).?;
        defer allocator.free(tiny);
        kernel32_error.SetLastError(0);
        const rc = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(tiny.ptr), @intCast(need_usize - 1));
        if (rc != 0) return error.ShortBufferAccepted;
        if (kernel32_error.GetLastError() != 122) return error.WrongLastError;
        for (tiny) |u| {
            if (u != canary_u16) return error.ShortBufferAccepted;
        }
    }
    // Negative capacity with empty text is a zero-length success (nothing
    // to write needs no buffer); only nonempty text must refuse it.
    if (need_usize > 0) {
        var neg: [16]u16 = @splat(canary_u16);
        kernel32_error.SetLastError(0);
        const rc = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(&neg), -1);
        if (rc != 0) return error.ShortBufferAccepted;
        if (kernel32_error.GetLastError() != 122) return error.WrongLastError;
        for (neg) |u| {
            if (u != canary_u16) return error.ShortBufferAccepted;
        }
    }

    // `-1` form over the NUL-terminated copy: the count includes the
    // terminator, so it is the explicit count plus one.
    const need_nul = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb_nul.ptr), -1, 0, 0);
    if (need_nul != need + 1) return error.SizeQueryMismatch;
    const out_nul = (try wideWindow(allocator, need_usize + 1)).?;
    defer allocator.free(out_nul);
    const got_nul = locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb_nul.ptr), -1, @intFromPtr(out_nul.ptr), @intCast(out_nul.len));
    if (got_nul != need_nul) return error.SizeQueryMismatch;
    if (out_nul[need_usize] != 0) return error.OutputOutOfWindow;
    if (!std.mem.eql(u16, out1[0..need_usize], out_nul[0..need_usize])) return error.ConversionNotRepeatable;

    // Pair across the boundary: wide back to multibyte must reproduce
    // the text the documented replacements predict.
    const back = (try byteWindow(allocator, need_usize * 4)).?;
    defer allocator.free(back);
    var used: i32 = -1;
    const back_n = locale.WideCharToMultiByte(cp, 0, @intFromPtr(out1.ptr), @intCast(need_usize), @intFromPtr(back.ptr), @intCast(back.len), null, &used);
    if (back_n < 0 or @as(usize, @intCast(back_n)) > back.len) return error.OutputOutOfWindow;
    try checkByteCanary(back, @intCast(back_n));
    const expected = expectedMultibyteRoundTrip(allocator, mb, is_utf8) catch return error.OutOfMemory;
    defer allocator.free(expected);
    if (!std.mem.eql(u8, back[0..@intCast(back_n)], expected)) return error.MultibyteRoundTripMismatch;
}

/// The multibyte text a round trip must reproduce: CP1252 bytes map to
/// the same byte except the five undefined ones, which become `?`
/// (their C1 code points have no CP1252 byte); UTF-8 decodes per byte
/// (invalid -> U+FFFD) and re-encodes, so invalid bytes become `?`
/// (U+FFFD has no CP1252 byte on the way back if the return code page
/// were 1252 — here the return uses the same page, so U+FFFD encodes
/// EF BF BD; valid sequences reproduce exactly).
fn expectedMultibyteRoundTrip(allocator: std.mem.Allocator, mb: []const u8, is_utf8: bool) Failure![]u8 {
    if (!is_utf8) {
        const out = allocator.alloc(u8, mb.len) catch return error.OutOfMemory;
        for (mb, 0..) |b, i| {
            out[i] = switch (b) {
                0x81, 0x8D, 0x8F, 0x90, 0x9D => ansi.default_char,
                else => b,
            };
        }
        return out;
    }
    // UTF-8: valid sequences reproduce; each invalid byte -> U+FFFD.
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    while (i < mb.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(mb[i]) catch {
            list.appendSlice(allocator, "\u{FFFD}") catch return error.OutOfMemory;
            i += 1;
            continue;
        };
        if (i + seq_len > mb.len) {
            // Truncated tail: one U+FFFD, advance one byte, retry —
            // the stub's decodeUtf8At step, so a following ASCII byte
            // still decodes as itself.
            list.appendSlice(allocator, "\u{FFFD}") catch return error.OutOfMemory;
            i += 1;
            continue;
        }
        if (std.unicode.utf8Decode(mb[i .. i + seq_len])) |cp| {
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch unreachable;
            list.appendSlice(allocator, enc[0..n]) catch return error.OutOfMemory;
            i += seq_len;
        } else |_| {
            list.appendSlice(allocator, "\u{FFFD}") catch return error.OutOfMemory;
            i += 1;
        }
    }
    return list.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// The wide side: convert `wide` to multibyte, verify query/exact/
/// short/negative and `lpUsedDefaultChar`, then widen back and compare
/// with the documented replacements.
fn checkWide(allocator: std.mem.Allocator, wide: []const u16, wide_nul: []const u16, is_utf8: bool) Failure!void {
    const cp: u32 = if (is_utf8) cp_utf8 else cp1252;

    var used_query: i32 = -1;
    const need = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide.ptr), @intCast(wide.len), 0, 0, null, &used_query);
    if (need < 0) return error.SizeQueryMismatch;
    if (is_utf8 and used_query != 0) return error.UsedDefaultMismatch;
    const need_usize: usize = @intCast(need);

    const out1 = (try byteWindow(allocator, need_usize)).?;
    defer allocator.free(out1);
    var used: i32 = -1;
    const got = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide.ptr), @intCast(wide.len), @intFromPtr(out1.ptr), @intCast(out1.len), null, &used);
    if (got != need) return error.SizeQueryMismatch;
    try checkByteCanary(out1, need_usize);
    if (is_utf8) {
        if (used != 0) return error.UsedDefaultMismatch;
        if (std.unicode.Utf8View.init(out1[0..need_usize]) catch null == null)
            return error.WideRoundTripMismatch;
    } else {
        // CP1252: used_default exactly when some code point (surrogate
        // pairs counted once) had no CP1252 byte.
        const want_used: i32 = if (wideHasUnmappable(wide)) 1 else 0;
        if (used != want_used) return error.UsedDefaultMismatch;
    }

    // Repeatable.
    const out2 = (try byteWindow(allocator, need_usize)).?;
    defer allocator.free(out2);
    var used2: i32 = -1;
    const got2 = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide.ptr), @intCast(wide.len), @intFromPtr(out2.ptr), @intCast(out2.len), null, &used2);
    if (got2 != got or used2 != used) return error.ConversionNotRepeatable;
    if (!std.mem.eql(u8, out1[0..need_usize], out2[0..need_usize])) return error.ConversionNotRepeatable;

    // One short (and negative) capacity fails with 122, writing nothing.
    // Capacity 0 is the size-query sentinel (see checkMultibyte).
    if (need_usize > 1) {
        const tiny = (try byteWindow(allocator, need_usize)).?;
        defer allocator.free(tiny);
        kernel32_error.SetLastError(0);
        const rc = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide.ptr), @intCast(wide.len), @intFromPtr(tiny.ptr), @intCast(need_usize - 1), null, null);
        if (rc != 0) return error.ShortBufferAccepted;
        if (kernel32_error.GetLastError() != 122) return error.WrongLastError;
        for (tiny) |b| {
            if (b != canary_u8) return error.ShortBufferAccepted;
        }
    }
    // Negative capacity with empty text is a zero-length success (nothing
    // to write needs no buffer); only nonempty text must refuse it.
    if (need_usize > 0) {
        var neg: [16]u8 = @splat(canary_u8);
        kernel32_error.SetLastError(0);
        const rc = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide.ptr), @intCast(wide.len), @intFromPtr(&neg), -1, null, null);
        if (rc != 0) return error.ShortBufferAccepted;
        if (kernel32_error.GetLastError() != 122) return error.WrongLastError;
        for (neg) |b| {
            if (b != canary_u8) return error.ShortBufferAccepted;
        }
    }

    // `-1` form: the stub scans to the first NUL unit (embedded zeros
    // end the string), so the count is the query over that prefix plus
    // the terminator's single byte — equal to need+1 only when the
    // wide text holds no embedded NUL.
    const wide_prefix_len = std.mem.indexOfScalar(u16, wide, 0) orelse wide.len;
    const prefix_need = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide.ptr), @intCast(wide_prefix_len), 0, 0, null, null);
    const need_nul = locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide_nul.ptr), -1, 0, 0, null, null);
    if (need_nul != prefix_need + 1) return error.SizeQueryMismatch;

    // Pair across the boundary: back to wide must reproduce the
    // documented replacements.
    const back = (try wideWindow(allocator, need_usize * 2)).?;
    defer allocator.free(back);
    const back_n = locale.MultiByteToWideChar(cp, 0, @intFromPtr(out1.ptr), @intCast(need_usize), @intFromPtr(back.ptr), @intCast(back.len));
    if (back_n < 0 or @as(usize, @intCast(back_n)) > back.len) return error.OutputOutOfWindow;
    for (back[@intCast(back_n)..]) |u| {
        if (u != canary_u16) return error.OutputOutOfWindow;
    }
    const expected = expectedWideRoundTrip(allocator, wide, is_utf8) catch return error.OutOfMemory;
    defer allocator.free(expected);
    if (!std.mem.eql(u16, back[0..@intCast(back_n)], expected)) return error.WideRoundTripMismatch;
}

/// Whether any code point of `wide` (pairs combined) has no CP1252 byte
/// or is a lone surrogate half (which decodes to U+FFFD, unmappable).
fn wideHasUnmappable(wide: []const u16) bool {
    var i: usize = 0;
    while (i < wide.len) {
        const unit = wide[i];
        if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < wide.len and wide[i + 1] >= 0xDC00 and wide[i + 1] < 0xE000) {
            // Astral code points never exist in CP1252.
            return true;
        }
        if (unit >= 0xD800 and unit < 0xE000) return true; // lone half -> U+FFFD
        if (ansi.codepointToByte(unit) == null) return true;
        i += 1;
    }
    return false;
}

/// The wide units a round trip must reproduce. UTF-8: pairs combine and
/// re-split, lone halves become U+FFFD. CP1252: each code point becomes
/// its byte (or `?`), then widens back: mappable points reproduce,
/// unmappable and lone halves become `?`.
fn expectedWideRoundTrip(allocator: std.mem.Allocator, wide: []const u16, is_utf8: bool) Failure![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    while (i < wide.len) {
        const unit = wide[i];
        if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < wide.len and wide[i + 1] >= 0xDC00 and wide[i + 1] < 0xE000) {
            if (is_utf8) {
                list.appendSlice(allocator, wide[i .. i + 2]) catch return error.OutOfMemory;
            } else {
                list.append(allocator, ansi.default_char) catch return error.OutOfMemory;
            }
            i += 2;
            continue;
        }
        if (unit >= 0xD800 and unit < 0xE000) {
            // Lone half: U+FFFD in UTF-8, `?` in CP1252.
            list.append(allocator, if (is_utf8) @as(u16, 0xFFFD) else ansi.default_char) catch return error.OutOfMemory;
            i += 1;
            continue;
        }
        if (is_utf8) {
            list.append(allocator, unit) catch return error.OutOfMemory;
        } else if (ansi.codepointToByte(unit)) |b| {
            list.append(allocator, @as(u16, @intCast(ansi.byteToCodepoint(b)))) catch return error.OutOfMemory;
        } else {
            list.append(allocator, ansi.default_char) catch return error.OutOfMemory;
        }
        i += 1;
    }
    return list.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// Runs one input through both directions of the code-page boundary.
/// Malformed guest text is not a failure (the converters replace,
/// never reject); only a broken size/short-buffer/pair contract is.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    const parts = split(data);
    const mb = parts.mb;

    // NUL-terminated copies with the terminator planted: the `-1` forms
    // scan for it, and the input slice itself may hold no NUL within
    // the stub's 64 KiB scan window past its end. Both scans read in
    // blocks (`trace.c_span`/`c_span_w` copy `[0..block_len]` chunks),
    // so the copies carry zero slack past the terminator — an exact-fit
    // allocation faults when a block copy straddles its end.
    const mb_nul = try allocator.alloc(u8, mb.len + 65);
    defer allocator.free(mb_nul);
    @memset(mb_nul, 0);
    @memcpy(mb_nul[0..mb.len], mb);

    const wide_storage = try allocator.alloc(u16, parts.wide_bytes.len / 2);
    defer allocator.free(wide_storage);
    const wide = wideUnits(parts.wide_bytes, wide_storage);
    const wide_nul_storage = try allocator.alloc(u16, wide.len + 65);
    defer allocator.free(wide_nul_storage);
    @memset(wide_nul_storage, 0);
    @memcpy(wide_nul_storage[0..wide.len], wide);
    const wide_nul = wide_nul_storage[0 .. wide.len + 1];

    const cp: u32 = if (parts.is_utf8) cp_utf8 else cp1252;
    if (mb.len > 0) try checkMultibyte(allocator, mb, mb_nul, parts.is_utf8) else {
        kernel32_error.SetLastError(0);
        if (locale.MultiByteToWideChar(cp, 0, @intFromPtr(mb_nul.ptr), 0, 0, 0) != 0) return error.SizeQueryMismatch;
        if (kernel32_error.GetLastError() != 87) return error.WrongLastError;
    }
    if (wide.len > 0) try checkWide(allocator, wide, wide_nul, parts.is_utf8) else {
        kernel32_error.SetLastError(0);
        if (locale.WideCharToMultiByte(cp, 0, @intFromPtr(wide_nul.ptr), 0, 0, 0, null, null) != 0) return error.SizeQueryMismatch;
        if (kernel32_error.GetLastError() != 87) return error.WrongLastError;
    }

    // Unsupported code pages are rejected and write nothing, in both
    // directions, whatever the text holds.
    const bad_cp: u32 = 9999;
    {
        var out: [16]u16 = @splat(canary_u16);
        kernel32_error.SetLastError(0);
        const rc = locale.MultiByteToWideChar(bad_cp, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(&out), @intCast(out.len));
        if (rc != 0) return error.BadCodePageAccepted;
        if (kernel32_error.GetLastError() != 87) return error.WrongLastError;
        for (out) |u| {
            if (u != canary_u16) return error.BadCodePageAccepted;
        }
    }
    {
        var out: [16]u8 = @splat(canary_u8);
        kernel32_error.SetLastError(0);
        const rc = locale.WideCharToMultiByte(bad_cp, 0, @intFromPtr(wide.ptr), @intCast(wide.len), @intFromPtr(&out), @intCast(out.len), null, null);
        if (rc != 0) return error.BadCodePageAccepted;
        if (kernel32_error.GetLastError() != 87) return error.WrongLastError;
        for (out) |b| {
            if (b != canary_u8) return error.BadCodePageAccepted;
        }
    }
}
