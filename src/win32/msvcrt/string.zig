const std = @import("std");
const trace = @import("../../trace.zig");
const x86_memory = @import("../../x86/memory.zig");
const msvcrt = @import("state.zig");
const unicase = @import("../../unicase.zig");
const text_utils = @import("../../text_utils.zig");

/// Implementation status: Partially implemented
pub fn strlen(str: [*:0]const u8) callconv(.c) usize {
    const len = std.mem.span(str).len;
    if (trace.enable_tracing) trace.print("MSVCRT: _strlen('{s}') -> {d}\n", .{ std.mem.span(str), len });
    return len;
}

/// Implementation status: Partially implemented
pub fn strcpy(dest: [*]u8, src: [*:0]const u8) callconv(.c) [*]u8 {
    const src_span = std.mem.span(src);
    @memmove(dest[0..src_span.len], src_span);
    dest[src_span.len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _strcpy('{s}', '{s}')\n", .{ std.mem.span(@as([*:0]const u8, @ptrCast(dest))), src_span });
    return dest;
}

/// Implementation status: Partially implemented
pub fn strncpy(dest: [*]u8, src: [*]const u8, count: usize) callconv(.c) [*]u8 {
    return copyPadded(u8, dest, src, count);
}

fn copyPadded(comptime T: type, dest: [*]T, src: [*]const T, count: usize) [*]T {
    // VC6 LINK.EXE copies within a single buffer: finish the move before
    // padding can overwrite the source.
    const len = boundedLen(T, src, count);
    @memmove(dest[0..len], src[0..len]);
    @memset(dest[len..count], 0);
    return dest;
}

pub fn strcat(dest: [*]u8, src: [*:0]const u8) callconv(.c) [*]u8 {
    const dest_len = std.mem.span(@as([*:0]const u8, @ptrCast(dest))).len;
    const src_span = std.mem.span(src);
    @memmove(dest[dest_len..][0..src_span.len], src_span);
    dest[dest_len + src_span.len] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: _strcat('{s}', '{s}')\n", .{ std.mem.span(@as([*:0]const u8, @ptrCast(dest))), src_span });
    return dest;
}

pub fn strncat(dest: [*]u8, src: [*]const u8, count: usize) callconv(.c) [*]u8 {
    const dest_len = std.mem.span(@as([*:0]const u8, @ptrCast(dest))).len;
    const n = boundedLen(u8, src, count);
    @memmove(dest[dest_len..][0..n], src[0..n]);
    dest[dest_len + n] = 0;
    return dest;
}

/// Units before the terminator, reading `count` at most: the source of a
/// counted copy need not have one.
fn boundedLen(comptime T: type, str: [*]const T, count: usize) usize {
    var len: usize = 0;
    while (len < count and str[len] != 0) len += 1;
    return len;
}

/// Difference of the first units that differ within `count`, stopping at a
/// shared NUL: nothing past either terminator is read.
fn compareUnits(comptime T: type, s1: [*]const T, s2: [*]const T, count: usize) i32 {
    var i: usize = 0;
    while (i < count and s1[i] == s2[i] and s1[i] != 0) : (i += 1) {}
    if (i == count) return 0;
    return @as(i32, s1[i]) - @as(i32, s2[i]);
}

/// Implementation status: Partially implemented
pub fn strcmp(s1: [*:0]const u8, s2: [*:0]const u8) callconv(.c) i32 {
    return compareUnits(u8, s1, s2, std.math.maxInt(usize));
}

pub fn strncmp(s1: [*:0]const u8, s2: [*:0]const u8, count: usize) callconv(.c) i32 {
    if (trace.enable_tracing) trace.print("MSVCRT: _strncmp('{s}', '{s}', {d})\n", .{ std.mem.span(s1), std.mem.span(s2), count });
    return compareUnits(u8, s1, s2, count);
}

/// Implementation status: Partially implemented
pub fn stricmp(s1: [*:0]const u8, s2: [*:0]const u8) callconv(.c) i32 {
    const ret = strnicmp(s1, s2, std.math.maxInt(usize));
    if (trace.enable_tracing) trace.print("MSVCRT: stricmp('{s}', '{s}') = {d}\n", .{ std.mem.span(s1), std.mem.span(s2), ret });
    return ret;
}

pub fn strnicmp(s1: [*:0]const u8, s2: [*:0]const u8, count: usize) callconv(.c) i32 {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const b1 = s1[i];
        const b2 = s2[i];
        if (b1 == 0 or b2 == 0) {
            if (b1 == b2) return 0;
            return if (b1 == 0) -1 else 1;
        }
        if (b1 == b2) continue;
        const c1 = unicase.toLowerAnsiByte(b1);
        const c2 = unicase.toLowerAnsiByte(b2);
        if (c1 != c2) return @as(i32, c1) - @as(i32, c2);
    }
    return 0;
}

/// 256-bit byte membership table (prompt §5.1; crossover |set| > 4 vs linear
/// scan of `set`). Lets `strpbrk`/`strcspn`/`strspn` test membership in O(1)
/// while scanning `s1` lazily to NUL (eliminating eager `strlen` O(N^2) in
/// tokenizer loops).
const ByteSet = struct {
    bits: [4]u64 = @splat(0),

    fn init(set: []const u8) ByteSet {
        var bs: ByteSet = .{};
        for (set) |b| bs.bits[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
        return bs;
    }

    inline fn contains(self: ByteSet, b: u8) bool {
        return (self.bits[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) != 0;
    }
};

/// Bytes of `s` before NUL or the first byte matching (or not matching) `set`.
/// Scans lazily to NUL so repeated calls advancing through a large buffer stay
/// O(N) total instead of O(N^2).
fn spanLenByte(s: [*:0]const u8, set: []const u8, comptime stop_in_set: bool) usize {
    if (set.len == 0) return if (stop_in_set) std.mem.span(s).len else 0;
    var i: usize = 0;
    if (set.len <= 4) {
        while (s[i] != 0) : (i += 1) {
            const b = s[i];
            const found = switch (set.len) {
                1 => b == set[0],
                2 => b == set[0] or b == set[1],
                3 => b == set[0] or b == set[1] or b == set[2],
                else => b == set[0] or b == set[1] or b == set[2] or b == set[3],
            };
            if (found == stop_in_set) return i;
        }
        return i;
    }
    const bs = ByteSet.init(set);
    while (s[i] != 0) : (i += 1) {
        if (bs.contains(s[i]) == stop_in_set) return i;
    }
    return i;
}

/// Adaptive chunked substring search over a NUL-terminated haystack: avoids
/// eager `strlen` (O(N^2) in `while ((p = strstr(p, needle)))` loops) while
/// delegating each chunk to `std.mem.find` (Two-Way O(H+N) worst case).
fn findSubstringLazy(comptime T: type, haystack: [*]const T, needle: []const T) ?[*]const T {
    if (needle.len == 0) return haystack;
    var p = haystack;
    const min_chunk = @max(@as(usize, 64), needle.len +| needle.len);
    const max_chunk = @max(@as(usize, 65536), min_chunk);
    var chunk: usize = min_chunk;
    while (true) {
        const avail = boundedLen(T, p, chunk);
        if (avail < needle.len) return null;
        if (std.mem.find(T, p[0..avail], needle)) |idx| return p + idx;
        if (avail < chunk) return null;
        p += avail - (needle.len - 1);
        chunk = @min(chunk +| chunk, max_chunk);
    }
}

pub fn strchr(s: [*:0]const u8, c: i32) callconv(.c) ?[*:0]const u8 {
    const target: u8 = @intCast(c & 0xFF);
    if (target == 0) return @ptrCast(s + std.mem.span(s).len);
    var i: usize = 0;
    // Align to 8 bytes so SWAR word loads never cross a 4 KiB page boundary.
    while ((@intFromPtr(s + i) & 7) != 0) : (i += 1) {
        const b = s[i];
        if (b == target) return @ptrCast(s + i);
        if (b == 0) return null;
    }
    const ones: u64 = 0x0101_0101_0101_0101;
    const highs: u64 = 0x8080_8080_8080_8080;
    const mask: u64 = @as(u64, target) *% ones;
    while (true) : (i += 8) {
        const word = @as(*const u64, @ptrCast(@alignCast(s + i))).*;
        const z0 = (word -% ones) & ~word & highs;
        const x = word ^ mask;
        const z1 = (x -% ones) & ~x & highs;
        if ((z0 | z1) != 0) {
            for (0..8) |k| {
                const b = s[i + k];
                if (b == target) return @ptrCast(s + i + k);
                if (b == 0) return null;
            }
        }
    }
}

pub fn strrchr(s: [*:0]const u8, c: i32) callconv(.c) ?[*:0]const u8 {
    const target = @as(u8, @intCast(c & 0xFF));
    const span = std.mem.span(s);
    if (target == 0) return @ptrCast(s + span.len);
    if (std.mem.findScalarLast(u8, span, target)) |idx| return @ptrCast(s + idx);
    return null;
}

pub fn strstr(haystack: [*:0]const u8, needle: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const n = std.mem.span(needle);
    if (n.len == 0) return haystack;
    if (n.len == 1) return strchr(haystack, n[0]);
    const found = findSubstringLazy(u8, haystack, n) orelse return null;
    return @ptrCast(found);
}

pub fn strpbrk(s1: [*:0]const u8, s2: [*:0]const u8) callconv(.c) ?[*]u8 {
    const idx = spanLenByte(s1, std.mem.span(s2), true);
    if (s1[idx] == 0) return null;
    return @ptrFromInt(@intFromPtr(s1) + idx);
}

pub fn strcspn(s1: [*:0]const u8, s2: [*:0]const u8) callconv(.c) usize {
    return spanLenByte(s1, std.mem.span(s2), true);
}

pub fn strspn(s1: [*:0]const u8, s2: [*:0]const u8) callconv(.c) usize {
    return spanLenByte(s1, std.mem.span(s2), false);
}

fn spanLenWide(s: [*:0]const u16, set: []const u16, comptime stop_in_set: bool) usize {
    if (set.len == 0) return if (stop_in_set) std.mem.span(s).len else 0;
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) {
        if ((std.mem.findScalar(u16, set, s[i]) != null) == stop_in_set) return i;
    }
    return i;
}

pub fn wcsspn(s1: [*:0]const u16, s2: [*:0]const u16) callconv(.c) usize {
    return spanLenWide(s1, std.mem.span(s2), false);
}

pub fn wcsrev(s: [*:0]u16) callconv(.c) [*:0]u16 {
    std.mem.reverse(u16, std.mem.span(s));
    return s;
}

/// Copies byte pairs swapped; the last byte of an odd count is left alone.
pub fn swab(src: [*]const u8, dest: [*]u8, count: i32) callconv(.c) void {
    var i: usize = 0;
    while (i + 1 < @max(count, 0)) : (i += 2) dest[i..][0..2].* = .{ src[i + 1], src[i] };
}

pub fn strdup(s: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const span = std.mem.span(s);
    return @ptrCast(dupBytes(u8, span));
}

fn dupBytes(comptime T: type, bytes: []const T) ?[*]T {
    const raw = @import("../shared.zig").raw_alloc((bytes.len + 1) * @sizeOf(T)) orelse return null;
    const ptr = @as([*]T, @ptrCast(@alignCast(raw)));
    @memcpy(ptr[0..bytes.len], bytes);
    ptr[bytes.len] = 0;
    return ptr;
}

/// Implementation status: Partially implemented
pub fn wcsdup(str: [*]const u16) callconv(.c) ?[*]u16 {
    return dupBytes(u16, str[0..wcslen(str)]);
}

/// _itoa and _ltoa.
/// Implementation status: Fully implemented
pub fn itoa(value: i32, buffer: [*]u8, radix: i32) callconv(.c) [*]u8 {
    if (trace.enable_tracing) trace.print("MSVCRT: _itoa(value={d}, radix={d})\n", .{ value, radix });
    return formatLong(u8, value, buffer, radix);
}

/// Implementation status: Fully implemented
pub fn ultoa(value: u32, buffer: [*]u8, radix: i32) callconv(.c) [*]u8 {
    if (trace.enable_tracing) trace.print("MSVCRT: _ultoa(value={d}, radix={d})\n", .{ value, radix });
    return formatLong(u8, value, buffer, radix);
}

/// _itow and _ltow.
/// Implementation status: Fully implemented
pub fn itow(value: i32, buffer: [*]u16, radix: i32) callconv(.c) [*]u16 {
    if (trace.enable_tracing) trace.print("MSVCRT: _itow(value={d}, radix={d})\n", .{ value, radix });
    return formatLong(u16, value, buffer, radix);
}

/// Implementation status: Fully implemented
pub fn i64toa(value: i64, buffer: [*]u8, radix: i32) callconv(.c) [*]u8 {
    return formatLong(u8, value, buffer, radix);
}

/// Implementation status: Fully implemented
pub fn ui64toa(value: u64, buffer: [*]u8, radix: i32) callconv(.c) [*]u8 {
    return formatLong(u8, value, buffer, radix);
}

/// Implementation status: Fully implemented
pub fn i64tow(value: i64, buffer: [*]u16, radix: i32) callconv(.c) [*]u16 {
    return formatLong(u16, value, buffer, radix);
}

/// Implementation status: Fully implemented
pub fn ui64tow(value: u64, buffer: [*]u16, radix: i32) callconv(.c) [*]u16 {
    return formatLong(u16, value, buffer, radix);
}

/// Only radix 10 signs a negative value; any other prints its two's
/// complement bits. The caller's buffer holds the longest result, one digit per
/// bit and the terminator.
fn formatLong(comptime Char: type, value: anytype, buffer: [*]Char, radix: i32) [*]Char {
    // MSVCRT accepts any radix in 2..36; a value outside that has no digit
    // set, and the empty string is the only result the caller can use.
    if (radix < 2 or radix > 36) {
        buffer[0] = 0;
        return buffer;
    }
    const Unsigned = @Int(.unsigned, @bitSizeOf(@TypeOf(value)));
    var text: [@bitSizeOf(Unsigned)]u8 = undefined;
    const n = if (radix == 10)
        std.fmt.printInt(&text, value, 10, .lower, .{})
    else
        std.fmt.printInt(&text, @as(Unsigned, @bitCast(value)), @intCast(radix), .lower, .{});
    for (buffer[0..n], text[0..n]) |*out, c| out.* = c;
    buffer[n] = 0;
    return buffer;
}

/// Implementation status: Partially implemented
pub fn strtoul(str_ptr: usize, end_ptr: usize, radix: i32) callconv(.c) u32 {
    // Saturate instead of overflowing: a long digit run keeps consuming
    // and pins the result at ULONG_MAX, which is what the C library
    // reports. Wrapping arithmetic would fold "99999999999" to a small
    // positive value.
    const final_val = parseNarrowLong(str_ptr, end_ptr, radix).toUnsigned(u32);
    if (trace.enable_tracing) trace.print("MSVCRT: strtoul('{s}', {d}) -> {d}\n", .{ trace.c_span(str_ptr), radix, final_val });
    return final_val;
}

/// One parsed integer. `magnitude` is meaningless once `overflow` is set.
const ParsedLong = struct {
    magnitude: u64 = 0,
    overflow: bool = false,
    negative: bool = false,
    /// Units consumed; zero when nothing converted.
    end: usize = 0,

    /// strtoul: saturates at the type's maximum, then negates modulo 2^bits.
    fn toUnsigned(self: ParsedLong, comptime T: type) T {
        const val = self.clamp(T, std.math.maxInt(T));
        return if (self.negative) 0 -% val else val;
    }

    /// strtol: saturates at the type's limits. A bit-cast of the unsigned
    /// result folds "99999999999" to 1215752191 and "-99999999999" to 1.
    fn toSigned(self: ParsedLong, comptime T: type) T {
        const Unsigned = @Int(.unsigned, @bitSizeOf(T));
        const val = self.clamp(Unsigned, @as(Unsigned, std.math.maxInt(T)) + @intFromBool(self.negative));
        return @bitCast(if (self.negative) 0 -% val else val);
    }

    fn clamp(self: ParsedLong, comptime T: type, limit: T) T {
        if (!self.overflow and self.magnitude <= limit) return @intCast(self.magnitude);
        msvcrt.setErrno(34); // ERANGE
        return limit;
    }
};

/// Parses the integer at the start of a NUL-terminated string of bytes or
/// UTF-16 units. Wide units are never masked to a byte: that would skip
/// U+0109 (low byte tab) and read U+0131 as digit 1.
fn parseLong(comptime T: type, str: [*]const T, radix: i32) ParsedLong {
    var parsed: ParsedLong = .{};
    var i: usize = 0;
    while (str[i] == ' ' or (str[i] >= 0x09 and str[i] <= 0x0D)) i += 1;
    if (str[i] == '-' or str[i] == '+') {
        parsed.negative = str[i] == '-';
        i += 1;
    }
    // A radix outside 2..36 has no digit set to convert with; C falls back to
    // base 10.
    var base: u8 = if (radix >= 2 and radix <= 36) @intCast(radix) else 10;
    if (radix == 0 or radix == 16) {
        // A "0x" prefix is consumed only when a hex digit follows; a bare
        // "0x" converts as the lone "0" like C (end after the 0, not at start).
        if (str[i] == '0' and (str[i + 1] == 'x' or str[i + 1] == 'X') and digitOf(str[i + 2], 16) != null) {
            base = 16;
            i += 2;
        } else if (radix == 0 and str[i] == '0') base = 8;
    }
    // A long digit run keeps consuming and pins the result instead of
    // wrapping "99999999999" to a small positive value.
    while (digitOf(str[i], base)) |digit| {
        const scaled, const over = @mulWithOverflow(parsed.magnitude, base);
        parsed.magnitude, const carry = @addWithOverflow(scaled, digit);
        parsed.overflow = parsed.overflow or over | carry != 0;
        i += 1;
        parsed.end = i;
    }
    return parsed;
}

fn digitOf(unit: u16, base: u8) ?u8 {
    if (unit >= 128) return null;
    return std.fmt.charToDigit(@intCast(unit), base) catch null;
}

/// `parseLong` on a guest string address, storing the guest end address.
fn parseNarrowLong(str_ptr: usize, end_ptr: usize, radix: i32) ParsedLong {
    if (str_ptr == 0) return .{};
    const parsed = parseLong(u8, @ptrFromInt(trace.addr(str_ptr)), radix);
    if (end_ptr != 0) @as(*u32, @ptrFromInt(trace.addr(end_ptr))).* = @truncate(str_ptr + parsed.end);
    return parsed;
}

/// Implementation status: Partially implemented
pub fn strtol(str_ptr: usize, end_ptr: usize, radix: i32) callconv(.c) i32 {
    const val = parseNarrowLong(str_ptr, end_ptr, radix).toSigned(i32);
    if (trace.enable_tracing) {
        trace.print("MSVCRT: strtol('{s}', {d}) -> {d}\n", .{ trace.c_span(str_ptr), radix, val });
    }
    return val;
}

/// Implementation status: Partially implemented
pub fn strtoi64(str_ptr: usize, end_ptr: usize, radix: i32) callconv(.c) i64 {
    return parseNarrowLong(str_ptr, end_ptr, radix).toSigned(i64);
}

/// Implementation status: Partially implemented
pub fn strtoui64(str_ptr: usize, end_ptr: usize, radix: i32) callconv(.c) u64 {
    return parseNarrowLong(str_ptr, end_ptr, radix).toUnsigned(u64);
}

/// Implementation status: Partially implemented
pub fn atoi64(str_ptr: usize) callconv(.c) i64 {
    return parseNarrowLong(str_ptr, 0, 10).toSigned(i64);
}

/// Implementation status: Partially implemented
pub fn atoi(str_ptr: usize) callconv(.c) i32 {
    const val = parseNarrowLong(str_ptr, 0, 10).toSigned(i32);
    if (trace.enable_tracing) {
        if (str_ptr != 0) {
            trace.print("MSVCRT: atoi('{s}') -> {d} from {x}\n", .{ trace.c_span(str_ptr), val, @returnAddress() });
        }
    }
    return val;
}

/// --- Wide String ---
pub fn wcslen(str: [*]const u16) callconv(.c) usize {
    return std.mem.sliceTo(str, 0).len;
}

/// _wcsupr. Case mapping is the same one towupper applies, so a string
/// uppercased here compares equal to one uppercased there. Astral letters
/// map as whole code points: a surrogate pair is rewritten in place, never
/// one half at a time.
pub fn wcsupr(str: [*]u16) callconv(.c) [*]u16 {
    mapWideCodePoints(str, true);
    return str;
}

/// _wcslwr
pub fn wcslwr(str: [*]u16) callconv(.c) [*]u16 {
    mapWideCodePoints(str, false);
    return str;
}

fn mapWideCodePoints(str: [*]u16, upper: bool) void {
    const len = wcslen(str);
    const span = str[0..len];
    var i: usize = 0;
    while (i < len) {
        const unit = span[i];
        if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < len and span[i + 1] >= 0xDC00 and span[i + 1] < 0xE000) {
            const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, span[i + 1]) - 0xDC00);
            const mapped = if (upper) text_utils.upperCodepoint(cp) else text_utils.lowerCodepoint(cp);
            if (mapped != cp) {
                const v = mapped - 0x10000;
                str[i] = @intCast(0xD800 + (v >> 10));
                str[i + 1] = @intCast(0xDC00 + (v & 0x3FF));
            }
            i += 2;
            continue;
        }
        if (unit < 0xD800 or unit >= 0xE000) str[i] = if (upper) unicase.toUpper(unit) else unicase.toLower(unit);
        // Lone surrogate halves pass through untouched.
        i += 1;
    }
}

pub fn wcscpy(dst: [*]u16, src: [*]const u16) callconv(.c) [*]u16 {
    // sliceTo already stops at the NUL, so no second scan through wideSpanLen.
    const src_span = std.mem.sliceTo(src, 0);
    @memmove(dst[0..src_span.len], src_span);
    dst[src_span.len] = 0;
    return dst;
}

pub fn wcsncpy(dst: [*]u16, src: [*]const u16, count: usize) callconv(.c) [*]u16 {
    return copyPadded(u16, dst, src, count);
}

pub fn wcscat(dst: [*]u16, src: [*]const u16) callconv(.c) [*]u16 {
    const dst_len = std.mem.sliceTo(dst, 0).len;
    const src_span = std.mem.sliceTo(src, 0);
    @memmove(dst[dst_len..][0..src_span.len], src_span);
    dst[dst_len + src_span.len] = 0;
    return dst;
}

pub fn wcscmp(s1: [*]const u16, s2: [*]const u16) callconv(.c) i32 {
    return compareUnits(u16, s1, s2, std.math.maxInt(usize));
}

pub fn wcsncmp(s1: [*]const u16, s2: [*]const u16, count: usize) callconv(.c) i32 {
    return compareUnits(u16, s1, s2, count);
}

pub fn wcsicmp(s1: [*]const u16, s2: [*]const u16) callconv(.c) i32 {
    // Fold whole code points (astral-aware, NFC/NFD-insensitive), never
    // surrogate halves: Deseret U+10400 must equal U+10428.
    return text_utils.eqlWideIgnoreCase(std.mem.sliceTo(s1, 0), std.mem.sliceTo(s2, 0));
}

pub fn wcsnicmp(s1: [*]const u16, s2: [*]const u16, count: usize) callconv(.c) i32 {
    if (count == 0) return 0;
    // `count` limits compared code units, but each unit pair is compared as
    // code points: strip any surrogate pair the count cut in half.
    return text_utils.eqlWideIgnoreCase(countedUnits(s1, count), countedUnits(s2, count));
}

fn countedUnits(str: [*]const u16, count: usize) []const u16 {
    var n = boundedLen(u16, str, count);
    // A trailing high surrogate whose pair the count cut off decodes to
    // U+FFFD in the iterator; drop the dangling half instead.
    if (n > 0 and str[n - 1] >= 0xD800 and str[n - 1] < 0xDC00) n -= 1;
    return str[0..n];
}

pub fn wcschr(str: [*]const u16, c: i32) callconv(.c) ?[*]const u16 {
    const target: u16 = @intCast(c & 0xFFFF);
    if (target == 0) return str + wcslen(str);
    var i: usize = 0;
    while (true) : (i += 1) {
        const u = str[i];
        if (u == target) return str + i;
        if (u == 0) return null;
    }
}

pub fn wcsrchr(str: [*]const u16, c: i32) callconv(.c) ?[*]const u16 {
    const target = @as(u16, @intCast(c & 0xFFFF));
    const len = wcslen(str);
    if (target == 0) return str + len;
    if (std.mem.findScalarLast(u16, str[0..len], target)) |idx| return str + idx;
    return null;
}

pub fn wcsstr(haystack: [*]const u16, needle: [*]const u16) callconv(.c) ?[*]const u16 {
    const n = needle[0..wcslen(needle)];
    if (n.len == 0) return haystack;
    if (n.len == 1) return wcschr(haystack, n[0]);
    return findSubstringLazy(u16, haystack, n);
}

/// `parseLong` on the host view of a guest string, storing the guest end
/// address in the slot at guest address `end_ptr`.
fn parseWideLong(str: [*]const u16, end_ptr: usize, radix: i32) ParsedLong {
    const parsed = parseLong(u16, str, radix);
    if (end_ptr != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(end_ptr))).* = @truncate(x86_memory.hostToGuest(@intFromPtr(str + parsed.end)));
    return parsed;
}

/// Implementation status: Partially implemented
pub fn wcstol(str: [*]const u16, end_ptr: usize, radix: i32) callconv(.c) i32 {
    return parseWideLong(str, end_ptr, radix).toSigned(i32);
}

/// wcstoul: unsigned twin: negate modulo 2^32 and saturate at ULONG_MAX,
/// like strtoul. The signed parser would fold "2147483648" to LONG_MAX.
pub fn wcstoul(str: [*]const u16, end_ptr: usize, radix: i32) callconv(.c) u32 {
    return parseWideLong(str, end_ptr, radix).toUnsigned(u32);
}

/// Implementation status: Partially implemented
pub fn wcstoi64(str: [*]const u16, end_ptr: usize, radix: i32) callconv(.c) i64 {
    return parseWideLong(str, end_ptr, radix).toSigned(i64);
}

/// Implementation status: Partially implemented
pub fn wcstoui64(str: [*]const u16, end_ptr: usize, radix: i32) callconv(.c) u64 {
    return parseWideLong(str, end_ptr, radix).toUnsigned(u64);
}

/// Implementation status: Partially implemented
pub fn wtoi64(str: [*]const u16) callconv(.c) i64 {
    return parseLong(u16, str, 10).toSigned(i64);
}

pub fn wtoi(str: [*]const u16) callconv(.c) i32 {
    return parseLong(u16, str, 10).toSigned(i32);
}

/// The `_pctype` bits of `c` under `mask`. EOF (-1) has its own table slot;
/// anything else outside a byte has no class.
fn pctypeBits(c: i32, mask: u16) i32 {
    if (c < -1 or c > 255) return 0;
    return msvcrt.ctype[@intCast(c + 1)] & mask;
}

/// An `is*` function: whether a byte or EOF has a class in `mask`.
fn Class(comptime mask: u16) type {
    return struct {
        fn is(c: i32) callconv(.c) i32 {
            return pctypeBits(c, mask);
        }

        /// The wide function of the same class.
        fn isWide(c: i32) callconv(.c) i32 {
            return iswClass(c, mask);
        }
    };
}

// _UPPER 1, _LOWER 2, _DIGIT 4, _SPACE 8, _PUNCT 0x10, _CONTROL 0x20,
// _BLANK 0x40, _HEX 0x80, _ALPHA 0x100.
pub const isalnum = Class(0x0107).is;
pub const isalpha = Class(0x0103).is;
pub const isdigit = Class(0x0004).is;
pub const isupper = Class(0x0001).is;
pub const islower = Class(0x0002).is;
pub const isspace = Class(0x0008).is;
pub const isxdigit = Class(0x0080).is;
pub const isprint = Class(0x0157).is;
pub const ispunct = Class(0x0010).is;
pub const iscntrl = Class(0x0020).is;
pub const iswalpha = Class(0x0103).isWide;
pub const iswspace = Class(0x0008).isWide;
pub const iswdigit = Class(0x0004).isWide;
pub const iswxdigit = Class(0x0080).isWide;

/// Implementation status: Partially implemented
pub fn isctype(c: i32, mask: i32) callconv(.c) i32 {
    return @intFromBool(pctypeBits(c, @intCast(mask & 0xFFFF)) != 0);
}

/// Implementation status: Partially implemented
pub fn tolower(c: i32) callconv(.c) i32 {
    // Pass the argument through unchanged past 255; masking to a byte would
    // fold U+14141 as 'A'.
    if (c < 0 or c > 255) return c;
    return unicase.toLowerAnsiByte(@intCast(c));
}

/// Implementation status: Partially implemented
pub fn toupper(c: i32) callconv(.c) i32 {
    if (c < 0 or c > 255) return c;
    return unicase.toUpperAnsiByte(@intCast(c));
}

/// Wide (`wint_t`) classification mask for one code unit, the MSVCRT
/// `_wctype` bits. ASCII reads the narrow table; above it, unicase
/// answers, mirroring
/// `GetStringTypeW` in kernel32. The digit/space/punct sets mirror
/// kernel32/locale.zig (`isDecimalDigit`/`isUnicodeSpace`/`getCharTypeW`)
/// so MSVCRT and KERNEL32 cannot disagree on the same code point.
fn widePctype(wc: u16) u16 {
    if (wc <= 0x7F) return msvcrt.ctype[@as(usize, wc) + 1];
    var m: u16 = 0;
    if (wc >= 0xD800 and wc < 0xE000) return 0;
    if (unicase.isUpper(wc)) m |= 0x0001; // _UPPER
    if (unicase.isLower(wc)) m |= 0x0002; // _LOWER
    const is_digit = isWideDigitBlock(wc);
    if (is_digit) m |= 0x0004; // _DIGIT
    if (isWideSpaceUnit(wc)) m |= 0x0008; // _SPACE
    if (unicase.isAlphabetic(wc)) m |= 0x0100; // _ALPHA
    if (is_digit or (wc >= 'A' and wc <= 'F') or (wc >= 'a' and wc <= 'f')) m |= 0x0080; // _XDIGIT
    if (isWidePunct(wc)) m |= 0x0010; // _PUNCT
    if (wc < 0x20 or wc == 0x7F or (wc >= 0x80 and wc < 0xA0)) m |= 0x0020; // _CONTROL
    if (wc == ' ' or wc == 0x09 or wc == 0x00A0) m |= 0x0040; // _BLANK
    return m;
}

fn isWideDigitBlock(wc: u16) bool {
    return switch (wc) {
        '0'...'9', 0x0660...0x0669, 0x06F0...0x06F9, 0x07C0...0x07C9, 0x0966...0x096F, 0x09E6...0x09EF, 0x0A66...0x0A6F, 0x0AE6...0x0AEF, 0x0B66...0x0B6F, 0x0BE6...0x0BEF, 0x0C66...0x0C6F, 0x0CE6...0x0CEF, 0x0D66...0x0D6F, 0x0E50...0x0E59, 0x0ED0...0x0ED9, 0x0F20...0x0F29, 0x1040...0x1049, 0x1090...0x1099, 0x17E0...0x17E9, 0x1810...0x1819, 0x1946...0x194F, 0x19D0...0x19D9, 0x1A80...0x1A89, 0x1A90...0x1A99, 0x1B50...0x1B59, 0x1BB0...0x1BB9, 0x1C40...0x1C49, 0x1C50...0x1C59, 0xA620...0xA629, 0xA8D0...0xA8D9, 0xA900...0xA909, 0xA9D0...0xA9D9, 0xA9F0...0xA9F9, 0xAA50...0xAA59, 0xABF0...0xABF9, 0xFF10...0xFF19 => true,
        else => false,
    };
}

fn isWideSpaceUnit(wc: u16) bool {
    return switch (wc) {
        0x0009...0x000D, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

fn isWidePunct(wc: u16) bool {
    return ((wc >= 0x21 and wc <= 0x2F) or (wc >= 0x3A and wc <= 0x40) or
        (wc >= 0x5B and wc <= 0x60) or (wc >= 0x7B and wc <= 0x7E) or
        (wc >= 0xA1 and wc <= 0xF7 and !unicase.isAlphabetic(wc)) or
        (wc >= 0x2000 and wc <= 0x206F and !isWideSpaceUnit(wc)) or
        (wc >= 0x3001 and wc <= 0x303F) or (wc >= 0xFF01 and wc <= 0xFF0F) or
        (wc >= 0xFF1A and wc <= 0xFF20) or (wc >= 0xFF3B and wc <= 0xFF40) or
        (wc >= 0xFF5B and wc <= 0xFF65));
}

/// Implementation status: Partially implemented
pub fn iswctype(c: i32, desc: i32) callconv(.c) i32 {
    const mask: u16 = @intCast(desc & 0xFFFF);
    const res = if (c == -1) @intFromBool(pctypeBits(c, mask) != 0) else iswClass(c, mask);
    if (trace.enable_tracing) trace.print("MSVCRT: iswctype({d}, {x}) -> {d}\n", .{ c, desc, res });
    return res;
}

fn iswClass(c: i32, mask: u16) i32 {
    if (c < 0 or c > 0xFFFF) return 0;
    return if ((widePctype(@intCast(c)) & mask) != 0) 1 else 0;
}

/// Implementation status: Partially implemented
pub fn towupper(c: i32) callconv(.c) i32 {
    // The input is a whole code point (the guest passes wchar values);
    // astral capitals map through the code point helper, BMP through
    // unicase. A lone surrogate half is returned unchanged. The full
    // i32 is taken as the code point: masking to 16 bits would turn U+11041 and
    // U+41041 into U+1041, and a value past U+10FFFF must pass through.
    if (c < 0 or c > 0x10FFFF) return c;
    const cp: u21 = @intCast(c);
    if (cp >= 0xD800 and cp < 0xE000) return c;
    return @intCast(text_utils.upperCodepoint(cp));
}

/// Implementation status: Partially implemented
pub fn towlower(c: i32) callconv(.c) i32 {
    if (c < 0 or c > 0x10FFFF) return c;
    const cp: u21 = @intCast(c);
    if (cp >= 0xD800 and cp < 0xE000) return c;
    return @intCast(text_utils.lowerCodepoint(cp));
}

/// Implementation status: Partially implemented
pub fn ismbcspace(c: i32) callconv(.c) i32 {
    return @intFromBool(isspace(c) != 0);
}

/// Implementation status: Partially implemented
pub fn mbsinc(str: ?[*]const u8) callconv(.c) ?[*]const u8 {
    if (str) |s| {
        if (s[0] == 0) return null;
        return s + 1;
    }
    return null;
}

/// Implementation status: Partially implemented
pub fn mbccpy(dest: [*]u8, src: [*]const u8) callconv(.c) void {
    dest[0] = src[0];
}

/// Implementation status: Partially implemented
pub fn mbclen(c_ptr: usize) callconv(.c) usize {
    return if (c_ptr == 0) 0 else 1;
}

/// Implementation status: Partially implemented
pub fn mbsdec(start: ?[*]const u8, current: ?[*]const u8) callconv(.c) ?[*]const u8 {
    if (start == null or current == null or @intFromPtr(current.?) <= @intFromPtr(start.?)) return null;
    if (trace.enable_tracing) trace.print("MSVCRT: _mbsdec(start={x}, current={x}) -> {x}\n", .{ @intFromPtr(start.?), @intFromPtr(current.?), @intFromPtr(current.?) - 1 });
    return current.? - 1;
}

/// Longest valid C floating-point prefix of `s` starting at `start`
/// (leading whitespace already skipped), and its value; null when no
/// conversion is possible. Shared by _atoldbl, atof and sscanf's %f/%e/%g, which
/// must agree on what "3.5abc", "1e" and "0x" mean.
pub fn scanFloatPrefix(comptime T: type, s: []const u8, start: usize) ?struct { end: usize, value: T } {
    const i = start;
    // C's strtod consumes the longest valid numeric prefix: "3.5abc" is 3.5,
    // "  -2.5xyz" is -2.5, and "1e" is 1.0 (the dangling exponent is not part
    // of the number). parseFloat rejects all of those as a whole. Find that
    // prefix, then let parseFloat convert it; back off over a trailing
    // incomplete exponent or hex exponent.
    var j = i;
    if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
    const rest = s[j..];
    // inf/infinity/nan[(...)] are the longest valid spellings parseFloat
    // accepts whole; anything shorter ("infi", "nan(") converts nothing.
    // parseFloat already handles the full forms, so try the remainder first
    // in that case, extending only as far as it accepts.
    if (std.ascii.eqlIgnoreCase(rest, "inf") or std.ascii.eqlIgnoreCase(rest, "infinity") or
        std.ascii.eqlIgnoreCase(rest, "nan"))
    {
        const v = std.fmt.parseFloat(T, s[i..]) catch return null;
        return .{ .end = s.len, .value = v };
    }
    var end = j;
    var seen_digit = false;
    if (rest.len >= 2 and rest[0] == '0' and (rest[1] == 'x' or rest[1] == 'X')) {
        // Hex float: hex digits with an optional binary exponent. A bare
        // "0x" converts the leading 0 only ("0x" -> 0, end at 'x').
        var k = j + 2;
        var hex_digit = false;
        while (k < s.len and std.ascii.isHex(s[k])) : (k += 1) hex_digit = true;
        if (k < s.len and s[k] == '.') {
            var m = k + 1;
            var frac_digit = false;
            while (m < s.len and std.ascii.isHex(s[m])) : (m += 1) frac_digit = true;
            if (hex_digit or frac_digit) {
                k = m;
                hex_digit = true;
            }
        }
        if (!hex_digit) {
            // Bare "0x" converts the leading 0 only, so the 'x' stays.
            const zero_end = j + 1;
            const v = std.fmt.parseFloat(T, s[i..zero_end]) catch return null;
            return .{ .end = zero_end, .value = v };
        }
        end = k;
        if (end < s.len and (s[end] == 'p' or s[end] == 'P')) {
            var m = end + 1;
            if (m < s.len and (s[m] == '+' or s[m] == '-')) m += 1;
            var exp_digit = false;
            while (m < s.len and std.ascii.isDigit(s[m])) : (m += 1) exp_digit = true;
            if (exp_digit) end = m;
        }
        const v = std.fmt.parseFloat(T, s[i..end]) catch return null;
        return .{ .end = end, .value = v };
    }
    while (end < s.len and std.ascii.isDigit(s[end])) : (end += 1) seen_digit = true;
    if (end < s.len and s[end] == '.') {
        end += 1;
        while (end < s.len and std.ascii.isDigit(s[end])) : (end += 1) seen_digit = true;
    }
    if (!seen_digit) return null;
    if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
        var m = end + 1;
        if (m < s.len and (s[m] == '+' or s[m] == '-')) m += 1;
        var exp_digit = false;
        while (m < s.len and std.ascii.isDigit(s[m])) : (m += 1) exp_digit = true;
        if (exp_digit) end = m;
    }
    const v = std.fmt.parseFloat(T, s[i..end]) catch return null;
    return .{ .end = end, .value = v };
}

/// Parses the longest numeric prefix of `str` without scanning past the prefix
/// (avoids O(N^2) eager `strlen` when parsing numbers in a loop over a large
/// buffer), storing the guest end address. ERANGE and infinity on overflow.
fn parseDouble(comptime Char: type, str: [*:0]const Char, end_ptr: ?*align(1) u32) f64 {
    // No numeral needs more characters than this to round correctly.
    var buf: [1024]u8 = undefined;
    var start: usize = 0;
    while (true) : (start += 1) {
        const ch = str[start];
        if (ch != ' ' and ch -% '\t' > '\r' - '\t') break;
    }
    var len: usize = 0;
    while (len < buf.len) : (len += 1) {
        const ch = str[start + len];
        if (ch == 0 or ch >= 0x80) break;
        buf[len] = @intCast(ch);
    }
    const scanned = scanFloatPrefix(f64, buf[0..len], 0);
    if (end_ptr) |end| end.* = @truncate(x86_memory.hostToGuest(@intFromPtr(str + if (scanned) |found| start + found.end else 0)));
    const value = if (scanned) |found| found.value else return 0;
    if (std.math.isInf(value)) msvcrt.setErrno(34); // ERANGE
    return value;
}

/// Implementation status: Partially implemented (HUGE_VAL is an infinity)
pub fn strtod(str: [*:0]const u8, end_ptr: ?*align(1) u32) callconv(.c) f64 {
    return parseDouble(u8, str, end_ptr);
}

/// Implementation status: Partially implemented (HUGE_VAL is an infinity)
pub fn wcstod(str: [*:0]const u16, end_ptr: ?*align(1) u32) callconv(.c) f64 {
    return parseDouble(u16, str, end_ptr);
}

pub fn atof(str: [*:0]const u8) callconv(.c) f64 {
    var start: usize = 0;
    while (str[start] != 0 and std.ascii.isWhitespace(str[start])) start += 1;
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) : (len += 1) {
        const ch = str[start + len];
        if (ch == 0) break;
        buf[len] = ch;
    }
    if (scanFloatPrefix(f64, buf[0..len], 0)) |scanned| return scanned.value;
    return 0.0;
}

/// Partially implemented. VC6 _LDOUBLE is a packed 10-byte x87 number.
/// CL reads the significand and exponent directly when checking literals.
pub fn atoldbl(out: *[10]u8, str: [*:0]const u8) callconv(.c) i32 {
    const s = std.mem.trimStart(u8, std.mem.span(str), std.ascii.whitespace[0..]);
    const parsed = scanFloatPrefix(f80, s, 0) orelse {
        out.* = @splat(0);
        return 0;
    };
    const bits: u80 = @bitCast(parsed.value);
    std.mem.writeInt(u80, out, bits, .little);
    if (std.math.isInf(parsed.value)) return 3; // _OVERFLOW
    if (bits & 0x7fff_0000_0000_0000_0000 == 0) {
        // Distinguish a nonzero significand rounded to zero from e.g. 0e-99.
        const token = s[0..parsed.end];
        const hex = std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, token, "+-"), "0x");
        for (token) |c| {
            if (c == 'p' or c == 'P' or (!hex and (c == 'e' or c == 'E'))) break;
            if (c != '0' and std.ascii.isHex(c)) return 4; // _UNDERFLOW
        }
    }
    return 0;
}

test "_atoldbl writes the packed x87 literal and reports range errors" {
    var out: [10]u8 = undefined;
    try std.testing.expectEqual(0, atoldbl(&out, " -1.0e30f"));
    try std.testing.expectEqual(@as(u80, @bitCast(@as(f80, -1e30))), std.mem.readInt(u80, &out, .little));
    try std.testing.expectEqual(0, atoldbl(&out, "9007199254740993"));
    try std.testing.expectEqual(@as(u80, 0x4034_8000_0000_0000_0400), std.mem.readInt(u80, &out, .little));
    try std.testing.expectEqual(3, atoldbl(&out, "1e5000"));
    try std.testing.expectEqual(4, atoldbl(&out, "1e-5000"));
    try std.testing.expectEqual(0, atoldbl(&out, "0e-5000"));
    try std.testing.expectEqual(0, std.mem.readInt(u80, &out, .little));
}

/// _strlwr. Folds CP1252 bytes through the same mapping tolower applies, so
/// a string lowercased here matches the same string compared by stricmp.
pub fn strlwr(str: ?[*:0]u8) callconv(.c) ?[*:0]u8 {
    const s = str orelse return null;
    for (std.mem.span(s)) |*c| c.* = unicase.toLowerAnsiByte(c.*);
    return s;
}

/// _strupr
pub fn strupr(str: ?[*:0]u8) callconv(.c) ?[*:0]u8 {
    const s = str orelse return null;
    for (std.mem.span(s)) |*c| c.* = unicase.toUpperAnsiByte(c.*);
    return s;
}

/// The state of strtok or wcstok: where the next call resumes. Two threads
/// tokenizing at once share it, by contract, but each call's update must be
/// indivisible. The lock is a leaf, held across no guest call.
fn Tokenizer(comptime T: type) type {
    return struct {
        var state: ?[*:0]T = null;
        var mutex: @import("../../runtime.zig").Mutex = .{};

        fn next(str: ?[*:0]T, delimiters: ?[*:0]const T) ?[*:0]T {
            mutex.lock();
            defer mutex.unlock();
            const base: [*:0]T = str orelse state orelse return null;
            const set = std.mem.span(delimiters orelse return null);
            state = null;
            const start = if (T == u8) spanLenByte(base, set, false) else spanLenWide(base, set, false);
            if (base[start] == 0) return null;
            const tok: [*:0]T = @ptrCast(base + start);
            const tok_len = if (T == u8) spanLenByte(tok, set, true) else spanLenWide(tok, set, true);
            if (tok[tok_len] != 0) {
                tok[tok_len] = 0;
                state = @ptrCast(tok + tok_len + 1);
            }
            return tok;
        }
    };
}

/// Implementation status: Fully implemented (one state for all threads)
pub fn strtok(str: ?[*:0]u8, delimiters: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    return Tokenizer(u8).next(str, delimiters);
}

/// Implementation status: Fully implemented (one state for all threads)
pub fn wcstok(str: ?[*:0]u16, delimiters: ?[*:0]const u16) callconv(.c) ?[*:0]u16 {
    return Tokenizer(u16).next(str, delimiters);
}

// --- narrow string copy/concat ---

test "strcpy and strcat keep the terminator and the return value" {
    var buf: [16]u8 = undefined;
    const dest: [*]u8 = @ptrCast(&buf);

    try std.testing.expectEqual(dest, strcpy(dest, "hello"));
    try std.testing.expectEqualStrings("hello", std.mem.span(@as([*:0]u8, @ptrCast(&buf))));

    try std.testing.expectEqual(dest, strcat(dest, " world"));
    try std.testing.expectEqualStrings("hello world", std.mem.span(@as([*:0]u8, @ptrCast(&buf))));
}

test "strncpy accepts the overlapping buffers used by VC6 LINK" {
    var buf = "xxabc\x00xx".*;
    _ = strncpy(&buf, @ptrCast(buf[2..].ptr), 6);
    try std.testing.expectEqualSlices(u8, "abc\x00\x00\x00xx", &buf);
}

test "strncpy pads with NUL and truncates without one" {
    var buf: [8]u8 = @splat(0xAB);
    const dest: [*]u8 = @ptrCast(&buf);

    // Source shorter than count: the remainder is zero-filled.
    _ = strncpy(dest, "ab", 6);
    try std.testing.expectEqualSlices(u8, "ab\x00\x00\x00\x00", buf[0..6]);

    // Source longer than count: exactly count bytes land, no terminator.
    _ = strncpy(dest, "abcdef", 3);
    try std.testing.expectEqualSlices(u8, "abc\x00", buf[0..4]);

    // count == 0 touches nothing.
    const untouched: [8]u8 = @splat(0x5A);
    buf = untouched;
    _ = strncpy(dest, "xyz", 0);
    try std.testing.expectEqualSlices(u8, &untouched, &buf);
}

test "strncat appends at most count bytes" {
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..3], "ab\x00");
    _ = strncat(@ptrCast(&buf), "cdef", 2);
    try std.testing.expectEqualStrings("abcd", std.mem.span(@as([*:0]u8, @ptrCast(&buf))));

    // A count past the source end stops at the source's NUL, not at count.
    _ = strncat(@ptrCast(&buf), "gh", 9);
    try std.testing.expectEqualStrings("abcdgh", std.mem.span(@as([*:0]u8, @ptrCast(&buf))));
}

test "strlen measures the span up to the first NUL" {
    var buf: [8]u8 = undefined;
    @memcpy(buf[0..4], "abc\x00");
    buf[4] = 'X'; // must not be counted
    try std.testing.expectEqual(@as(usize, 3), strlen(@ptrCast(&buf)));
    try std.testing.expectEqual(@as(usize, 0), strlen(""));
}

// --- narrow comparison ---

test "strcmp sign and magnitude follow the first differing byte" {
    try std.testing.expect(strcmp("abc", "abc") == 0);
    try std.testing.expect(strcmp("abc", "abd") < 0);
    try std.testing.expect(strcmp("abd", "abc") > 0);
    // A prefix sorts before the longer string.
    try std.testing.expect(strcmp("ab", "abc") < 0);
    try std.testing.expect(strcmp("abc", "ab") > 0);
    try std.testing.expectEqual(@as(i32, 'a' - 'A'), strcmp("a", "A"));
    try std.testing.expectEqual(@as(i32, 'a' - 'b'), strcmp("a", "b"));
}

test "strncmp stops at count and treats count 0 as equal" {
    try std.testing.expect(strncmp("abcdef", "abcxyz", 3) == 0);
    try std.testing.expect(strncmp("abcdef", "abcxyz", 4) < 0);
    try std.testing.expect(strncmp("abc", "ab", 2) == 0);
    // Comparing up to the shorter string's NUL still reports a difference.
    try std.testing.expect(strncmp("abc", "ab", 5) > 0);
    try std.testing.expect(strncmp("anything", "different", 0) == 0);
}

test "stricmp folds case and still orders by length" {
    try std.testing.expect(stricmp("Hello", "hELLO") == 0);
    try std.testing.expect(stricmp("abc", "abd") < 0);
    try std.testing.expect(stricmp("ab", "ABC") < 0);
    try std.testing.expect(stricmp("ABC", "ab") > 0);
    try std.testing.expectEqual(@as(i32, 'a' - 'b'), stricmp("A", "b"));
}

test "strnicmp folds case within count and orders by length past it" {
    try std.testing.expect(strnicmp("Hello", "hELLOxyz", 5) == 0);
    try std.testing.expect(strnicmp("Hello", "hELLOxyz", 6) < 0);
    try std.testing.expect(strnicmp("ab", "ABC", 5) < 0);
    try std.testing.expect(strnicmp("ABC", "ab", 5) > 0);
    try std.testing.expect(strnicmp("same", "diff", 0) == 0);
}

// --- narrow search ---

test "strchr finds the first and last occurrence and the terminator" {
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(strchr("abcabc", 'b').?) - @intFromPtr("abcabc"));
    const r = strrchr("abcabc", 'b');
    try std.testing.expectEqual(@as(usize, 4), @intFromPtr(r.?) - @intFromPtr("abcabc"));
    // Searching for NUL yields the terminator, not a null pointer.
    try std.testing.expectEqual(@as(usize, 6), @intFromPtr(strchr("abcdef", 0).?) - @intFromPtr("abcdef"));
    try std.testing.expectEqual(@as(usize, 6), @intFromPtr(strrchr("abcdef", 0).?) - @intFromPtr("abcdef"));
    try std.testing.expect(strchr("abcdef", 'z') == null);
    try std.testing.expect(strrchr("abcdef", 'z') == null);
}

test "strstr returns the haystack for an empty needle and null when absent" {
    var hay = "abcabc".*;
    try std.testing.expectEqual(@intFromPtr(&hay), @intFromPtr(strstr(&hay, "").?));
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(strstr(&hay, "abc").?) - @intFromPtr(&hay));
    try std.testing.expectEqual(@as(usize, 2), @intFromPtr(strstr(&hay, "cab").?) - @intFromPtr(&hay));
    try std.testing.expect(strstr("abcabc", "abd") == null);
    // A needle longer than the haystack cannot match.
    try std.testing.expect(strstr("ab", "abc") == null);
}

test "strpbrk and strcspn use the first byte present in the reject set" {
    const s = "hello world";
    try std.testing.expectEqual(@as(usize, 4), @intFromPtr(strpbrk(s, "ow").?) - @intFromPtr(s));
    try std.testing.expect(strpbrk(s, "xyz") == null);

    try std.testing.expectEqual(@as(usize, 4), strcspn(s, "ow"));
    try std.testing.expectEqual(@as(usize, 11), strcspn(s, "xyz"));
    try std.testing.expectEqual(@as(usize, 0), strcspn(s, "h"));
}

test "strdup copies the span and terminates it" {
    const dup = strdup("hello").?;
    try std.testing.expectEqualStrings("hello", std.mem.span(dup));
    // The copy is independent of the source buffer.
    var src: [5]u8 = "hello".*;
    try std.testing.expect(dup != @as([*]u8, @ptrCast(&src)));
}

test "strlwr and strupr return the same pointer and leave non-letters alone" {
    var buf: [8]u8 = "MiXeD9\x00\x00".*;
    const p: [*:0]u8 = @ptrCast(&buf);
    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(strlwr(p).?));
    try std.testing.expectEqualStrings("mixed9", std.mem.span(p));
    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(strupr(p).?));
    try std.testing.expectEqualStrings("MIXED9", std.mem.span(p));

    try std.testing.expect(strlwr(null) == null);
    try std.testing.expect(strupr(null) == null);
}

// --- numeric parsing ---

test "itoa formats any radix in 2..36 and rejects the rest" {
    var buf: [33]u8 = undefined;
    try std.testing.expectEqualStrings("-42", std.mem.span(@as([*:0]u8, @ptrCast(itoa(-42, @ptrCast(&buf), 10)))));
    try std.testing.expectEqualStrings("ff", std.mem.span(@as([*:0]u8, @ptrCast(itoa(255, @ptrCast(&buf), 16)))));
    try std.testing.expectEqualStrings("5", std.mem.span(@as([*:0]u8, @ptrCast(itoa(5, @ptrCast(&buf), 8)))));
    try std.testing.expectEqualStrings("377", std.mem.span(@as([*:0]u8, @ptrCast(itoa(255, @ptrCast(&buf), 8)))));
    try std.testing.expectEqualStrings("11111111111111111111111111110110", std.mem.span(@as([*:0]u8, @ptrCast(itoa(-10, @ptrCast(&buf), 2)))));
    try std.testing.expectEqualStrings("zz", std.mem.span(@as([*:0]u8, @ptrCast(itoa(1295, @ptrCast(&buf), 36)))));
    buf[1] = 'X';
    _ = itoa(5, @ptrCast(&buf), 1);
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
    _ = itoa(5, @ptrCast(&buf), 37);
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
}

test "strtoul honours the radix, sign, and 0x prefix" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const check = struct {
        fn parse(text: [*:0]const u8, radix: i32) !struct { val: u32, end: u32 } {
            var end: u32 = 0xDEAD_BEEF;
            const val = strtoul(@intFromPtr(text), @intFromPtr(&end), radix);
            return .{ .val = val, .end = end };
        }
    }.parse;

    const dec = try check("  42xyz", 10);
    try std.testing.expectEqual(@as(u32, 42), dec.val);
    try std.testing.expectEqual(@as(u32, 4), dec.end - @intFromPtr("  42xyz"));

    const hex = try check("0x1F", 16);
    try std.testing.expectEqual(@as(u32, 0x1F), hex.val);
    try std.testing.expectEqual(@as(u32, 4), hex.end - @intFromPtr("0x1F"));

    // radix 16 also tolerates the prefix when asked explicitly.
    const hex2 = try check("0x10", 16);
    try std.testing.expectEqual(@as(u32, 0x10), hex2.val);

    // A leading '-' is folded into the two's complement result.
    const neg = try check("-1", 10);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), neg.val);

    const plus = try check("+7", 10);
    try std.testing.expectEqual(@as(u32, 7), plus.val);
}

test "strtoul infers the radix from the prefix when radix is 0" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const check = struct {
        fn parse(text: [*:0]const u8) !struct { val: u32, end: u32 } {
            var end: u32 = 0xDEAD_BEEF;
            const val = strtoul(@intFromPtr(text), @intFromPtr(&end), 0);
            return .{ .val = val, .end = end };
        }
    }.parse;

    const octal = try check("0755");
    try std.testing.expectEqual(@as(u32, 493), octal.val); // 0755 octal
    try std.testing.expectEqual(@as(u32, 4), octal.end - @intFromPtr("0755"));

    const auto_hex = try check("0x20");
    try std.testing.expectEqual(@as(u32, 0x20), auto_hex.val);
    try std.testing.expectEqual(@as(u32, 4), auto_hex.end - @intFromPtr("0x20"));

    const decimal = try check("12");
    try std.testing.expectEqual(@as(u32, 12), decimal.val);

    // A lone "0" is a complete conversion of one digit, not an empty one.
    const zero = try check("0");
    try std.testing.expectEqual(@as(u32, 0), zero.val);
    try std.testing.expectEqual(@as(u32, 1), zero.end - @intFromPtr("0"));

    // A bare "0x" with no hex digit converts as the lone "0": end after it.
    const bare_hex = try check("0x");
    try std.testing.expectEqual(@as(u32, 0), bare_hex.val);
    try std.testing.expectEqual(@as(u32, 1), bare_hex.end - @intFromPtr("0x"));
    var hex_end: u32 = 0xDEAD_BEEF;
    try std.testing.expectEqual(@as(u32, 0), strtoul(@intFromPtr("0x"), @intFromPtr(&hex_end), 16));
    try std.testing.expectEqual(@as(u32, 1), hex_end - @as(u32, @truncate(@intFromPtr("0x"))));
}

test "strtoul reports an unparsable string by leaving end at the start" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    var end: u32 = 0xDEAD_BEEF;
    const text = "  nope";
    try std.testing.expectEqual(@as(u32, 0), strtoul(@intFromPtr(text), @intFromPtr(&end), 10));
    try std.testing.expectEqual(@intFromPtr(text), @as(usize, end));

    // Digits before a non-digit are still consumed.
    try std.testing.expectEqual(@as(u32, 12), strtoul(@intFromPtr("12!"), 0, 10));
    try std.testing.expectEqual(@as(u32, 0), strtoul(0, 0, 10));
}

test "strtol and atoi share strtoul's parsing with a signed result" {
    try std.testing.expectEqual(@as(i32, -42), strtol(@intFromPtr("-42"), 0, 10));
    try std.testing.expectEqual(@as(i32, 0x7FFFFFFF), strtol(@intFromPtr("2147483647"), 0, 10));
    try std.testing.expectEqual(@as(i32, 123), atoi(@intFromPtr("  123")));
    try std.testing.expectEqual(@as(i32, -7), atoi(@intFromPtr("-7")));
    try std.testing.expectEqual(@as(i32, 0), atoi(@intFromPtr("junk")));
    try std.testing.expectEqual(@as(i32, 0), atoi(0));
}

test "strtoul saturates a long digit run and rejects a bad radix" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    var end: u32 = 0xDEAD_BEEF;
    // Ten digits of 9 overflows u32; the result pins at ULONG_MAX and every
    // digit is still consumed.
    try std.testing.expectEqual(
        @as(u32, std.math.maxInt(u32)),
        strtoul(@intFromPtr("99999999999"), @intFromPtr(&end), 10),
    );
    try std.testing.expectEqual(@as(u32, 11), end - @intFromPtr("99999999999"));
    // Hexadecimal overflow takes the same path.
    try std.testing.expectEqual(
        @as(u32, std.math.maxInt(u32)),
        strtoul(@intFromPtr("1FFFFFFFFF"), 0, 16),
    );
    // A radix with no digit set converts as base 10.
    try std.testing.expectEqual(@as(u32, 42), strtoul(@intFromPtr("42"), 0, 300));
    try std.testing.expectEqual(@as(u32, 10), strtoul(@intFromPtr("10"), 0, 1));
    // The signed conversion saturates at the long edges instead of folding
    // the saturated ULONG_MAX back through a bit-cast.
    try std.testing.expectEqual(std.math.maxInt(i32), strtol(@intFromPtr("99999999999"), 0, 10));
    try std.testing.expectEqual(std.math.minInt(i32), strtol(@intFromPtr("-99999999999"), 0, 10));
    try std.testing.expectEqual(std.math.maxInt(i32), strtol(@intFromPtr("2147483648"), 0, 10));
    try std.testing.expectEqual(std.math.minInt(i32), strtol(@intFromPtr("-2147483648"), 0, 10));
    try std.testing.expectEqual(std.math.minInt(i32), strtol(@intFromPtr("-2147483649"), 0, 10));
    try std.testing.expectEqual(std.math.maxInt(i32), atoi(@intFromPtr("99999999999")));
    try std.testing.expectEqual(std.math.minInt(i32), atoi(@intFromPtr("-99999999999")));
}

test "atof parses a float and yields zero for junk" {
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), atof("3.5"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -0.25), atof("-0.25"), 1e-12);
    try std.testing.expectEqual(@as(f64, 0.0), atof("not a number"));
    // strtod consumes the longest valid prefix: trailing junk, leading
    // blanks, and a dangling exponent must not zero the conversion.
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), atof("3.5abc"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), atof("  3.5"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -2.5), atof("  -2.5xyz"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), atof("1e"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), atof("1e+"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), atof("5e-"), 1e-12);
    try std.testing.expectEqual(@as(f64, 0.0), atof(".e3"));
    try std.testing.expectEqual(@as(f64, 0.0), atof("."));
    try std.testing.expectEqual(@as(f64, 0.0), atof("+"));
    try std.testing.expectApproxEqAbs(@as(f64, 16.0), atof("0x10"), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), atof("0x1.8p1"), 1e-12);
    try std.testing.expectEqual(@as(f64, 0.0), atof("0x"));
    try std.testing.expect(std.math.isPositiveInf(atof("inf")));
    try std.testing.expect(std.math.isPositiveInf(atof("infinity")));
    try std.testing.expect(std.math.isNegativeInf(atof("-inf")));
    try std.testing.expect(std.math.isNan(atof("nan")));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), atof("1_000"), 1e-12);
}

// --- wide strings ---

/// Widens an ASCII literal into a NUL-terminated u16 array for the wide stubs.
fn wide(comptime text: []const u8) [text.len + 1]u16 {
    comptime var out: [text.len + 1]u16 = undefined;
    inline for (text, 0..) |c, i| out[i] = c;
    out[text.len] = 0;
    return out;
}

test "wcslen, wcscpy, wcsncpy, and wcscat round trip wide text" {
    var buf: [16]u16 = undefined;
    const dst: [*]u16 = @ptrCast(&buf);

    var src = wide("wide");
    try std.testing.expectEqual(dst, wcscpy(dst, &src));
    try std.testing.expectEqual(@as(usize, 4), wcslen(dst));
    try std.testing.expectEqualSlices(u16, &src, buf[0..5]);

    // A source longer than count leaves the unit at count untouched, C style:
    // wcsncpy only guarantees a terminator when the source fits.
    var long_src = wide("abcdef");
    _ = wcsncpy(dst, &long_src, 3);
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c' }, buf[0..3]);
    try std.testing.expectEqual(@as(u16, 'e'), buf[3]);

    // A source shorter than count is NUL-padded out to count.
    var short_src = wide("ab");
    _ = wcsncpy(dst, &short_src, 5);
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 0, 0, 0 }, buf[0..5]);
    try std.testing.expectEqual(@as(usize, 2), wcslen(dst));

    var tail = wide("cat");
    try std.testing.expectEqual(dst, wcscat(dst, &tail));
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c', 'a', 't', 0 }, buf[0..6]);
    try std.testing.expectEqual(@as(usize, 5), wcslen(dst));
}

test "wcsupr uppercases ASCII in place" {
    var buf: [8]u16 = .{ 'M', 'i', 'X', 'e', 'D', '9', 0, 0 };
    const p: [*]u16 = @ptrCast(&buf);
    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(wcsupr(p)));
    try std.testing.expectEqualSlices(u16, &.{ 'M', 'I', 'X', 'E', 'D', '9', 0 }, buf[0..7]);
}

test "wcsupr and wcslwr fold the same characters towupper and towlower do" {
    // A guest that normalizes with the wide APIs must not be left with the
    // string unchanged: 0x00E9 (e acute) and 0x0430 (Cyrillic a) both fold.
    var buf: [8]u16 = .{ 0x00E9, 0x0430, 'a', '9', 0, 0, 0, 0 };
    const p: [*]u16 = @ptrCast(&buf);
    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(wcslwr(p)));
    try std.testing.expectEqualSlices(u16, &.{ 0x00E9, 0x0430, 'a', '9', 0 }, buf[0..5]);

    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(wcsupr(p)));
    try std.testing.expectEqualSlices(u16, &.{ 0x00C9, 0x0410, 'A', '9', 0 }, buf[0..5]);

    // An emoji surrogate pair has no case and is left alone; a Deseret
    // pair maps as one code point.
    var astral: [4]u16 = .{ 0xD83D, 0xDE00, 0, 0 };
    const ap: [*]u16 = @ptrCast(&astral);
    _ = wcsupr(ap);
    _ = wcslwr(ap);
    try std.testing.expectEqualSlices(u16, &.{ 0xD83D, 0xDE00, 0 }, astral[0..3]);
    var des: [4]u16 = .{ 0xD801, 0xDC28, 0, 0 };
    const dp: [*]u16 = @ptrCast(&des);
    _ = wcsupr(dp);
    try std.testing.expectEqualSlices(u16, &.{ 0xD801, 0xDC00, 0 }, des[0..3]);
    _ = wcslwr(dp);
    try std.testing.expectEqualSlices(u16, &.{ 0xD801, 0xDC28, 0 }, des[0..3]);
    try std.testing.expectEqual(@as(i32, 0x10428), towlower(0x10400));
    try std.testing.expectEqual(@as(i32, 0x10400), towupper(0x10428));
}

test "strlwr and strupr fold CP1252 the way tolower and toupper do" {
    // "É" is 0xC9 in CP1252. ASCII-only folding would leave it uppercase.
    var buf: [5]u8 = "CAF\xC9\x00".*;
    const p: [*:0]u8 = @ptrCast(&buf);
    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(strlwr(p).?));
    try std.testing.expectEqualSlices(u8, &.{ 'c', 'a', 'f', 0xE9 }, buf[0..4]);
    try std.testing.expectEqual(@as(i32, 0), stricmp(@ptrCast(&buf), "caf\xE9"));

    try std.testing.expectEqual(@intFromPtr(p), @intFromPtr(strupr(p).?));
    try std.testing.expectEqualSlices(u8, &.{ 'C', 'A', 'F', 0xC9 }, buf[0..4]);
    try std.testing.expectEqual(@as(i32, 0), stricmp(@ptrCast(&buf), "CAF\xC9"));

    // The euro sign has no simple case mapping and survives both directions.
    var euro: [4]u8 = .{ 0x80, 0, 0, 0 };
    const ep: [*:0]u8 = @ptrCast(&euro);
    _ = strlwr(ep);
    _ = strupr(ep);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0 }, euro[0..2]);
}

test "wcs family comparisons fold case per code point" {
    var a = wide("abc");
    var a2 = wide("abc");
    var abd = wide("abd");
    var prefix = wide("ab");
    var mixed = wide("Hello");
    var folded = wide("hELLO");
    var longer = wide("hELLOxyz");

    try std.testing.expect(wcscmp(&a, &a2) == 0);
    try std.testing.expect(wcscmp(&a, &abd) < 0);
    try std.testing.expect(wcscmp(&prefix, &a) < 0);
    try std.testing.expectEqual(@as(i32, 'a' - 'A'), wcscmp(&.{ 'a', 0 }, &.{ 'A', 0 }));

    try std.testing.expect(wcsncmp(&a, &abd, 2) == 0);
    try std.testing.expect(wcsncmp(&a, &abd, 3) < 0);
    try std.testing.expect(wcsncmp(&a, &abd, 0) == 0);

    try std.testing.expect(wcsicmp(&mixed, &folded) == 0);
    try std.testing.expect(wcsicmp(&prefix, &folded) < 0);
    try std.testing.expectEqual(@as(i32, 'a' - 'b'), wcsicmp(&.{ 'A', 0 }, &.{ 'b', 0 }));
    // Cyrillic folds per code point: capital A (0x0410) equals small a.
    const high_a = [_]u16{ 0x0410, 0 };
    const high_b = [_]u16{ 0x0430, 0 };
    try std.testing.expectEqual(@as(i32, 0), wcsicmp(&high_a, &high_b));
    // Astral letters fold as whole code points, not surrogate halves:
    // Deseret capital U+10400 equals small U+10428, differs from U+10401.
    const des_cap = [_]u16{ 0xD801, 0xDC00, 0 };
    const des_small = [_]u16{ 0xD801, 0xDC28, 0 };
    const des_next = [_]u16{ 0xD801, 0xDC01, 0 };
    try std.testing.expectEqual(@as(i32, 0), wcsicmp(&des_cap, &des_small));
    try std.testing.expect(wcsicmp(&des_cap, &des_next) != 0);
    try std.testing.expectEqual(@as(i32, 0), wcsnicmp(&des_cap, &des_small, 2));
    // NFC and NFD spellings meet.
    const nfcw = [_]u16{ 'c', 'a', 'f', 0x00E9, 0 };
    const nfdw = [_]u16{ 'c', 'a', 'f', 'e', 0x0301, 0 };
    try std.testing.expectEqual(@as(i32, 0), wcsicmp(&nfcw, &nfdw));

    try std.testing.expect(wcsnicmp(&mixed, &longer, 5) == 0);
    try std.testing.expect(wcsnicmp(&mixed, &longer, 6) < 0);
    try std.testing.expect(wcsnicmp(&prefix, &folded, 5) < 0);
    try std.testing.expect(wcsnicmp(&prefix, &folded, 0) == 0);
}

test "wcschr, wcsrchr, and wcsstr search by code unit" {
    var buf = wide("abcabc");
    const s: [*]const u16 = @ptrCast(&buf);
    // Pointer arithmetic yields bytes, so each code unit counts twice.
    const unit = @sizeOf(u16);
    try std.testing.expectEqual(@as(usize, 1 * unit), @intFromPtr(wcschr(s, 'b').?) - @intFromPtr(s));
    try std.testing.expectEqual(@as(usize, 4 * unit), @intFromPtr(wcsrchr(s, 'b').?) - @intFromPtr(s));
    try std.testing.expectEqual(@as(usize, 6 * unit), @intFromPtr(wcschr(s, 0).?) - @intFromPtr(s));
    try std.testing.expectEqual(@as(usize, 6 * unit), @intFromPtr(wcsrchr(s, 0).?) - @intFromPtr(s));
    try std.testing.expect(wcschr(s, 'z') == null);
    try std.testing.expect(wcsrchr(s, 'z') == null);

    var empty = wide("");
    try std.testing.expectEqual(@intFromPtr(s), @intFromPtr(wcsstr(s, &empty).?));
    var needle = wide("cab");
    try std.testing.expectEqual(@as(usize, 2 * unit), @intFromPtr(wcsstr(s, &needle).?) - @intFromPtr(s));
    var absent = wide("abd");
    try std.testing.expect(wcsstr(s, &absent) == null);
    var short_hay = wide("ab");
    var longer_needle = wide("abc");
    try std.testing.expect(wcsstr(&short_hay, &longer_needle) == null);
}

test "wtoi and wcstol parse decimal and hexadecimal text" {
    var padded = wide("  123");
    var neg = wide("-7");
    var trailing = wide("12abc");
    var junk = wide("abc");
    try std.testing.expectEqual(@as(i32, 123), wtoi(&padded));
    try std.testing.expectEqual(@as(i32, -7), wtoi(&neg));
    try std.testing.expectEqual(@as(i32, 12), wtoi(&trailing));
    try std.testing.expectEqual(@as(i32, 0), wtoi(&junk));

    var hex = wide("0x1F");
    var end: u32 = 0xDEAD_BEEF;
    try std.testing.expectEqual(@as(i32, 0x1F), wcstol(&hex, @intFromPtr(&end), 0));
    // end is a u32 guest VA, so compare in u32: 4 u16 = 8 bytes past the start.
    try std.testing.expectEqual(@as(u32, 8), end - @as(u32, @truncate(@intFromPtr(&hex))));

    var dec = wide("-42");
    try std.testing.expectEqual(@as(i32, -42), wcstol(&dec, 0, 10));
    try std.testing.expectEqual(@as(i32, 0), wcstol(&junk, 0, 10));
}

test "wcsdup copies the wide span and terminates it" {
    var src = wide("wide");
    const dup = wcsdup(&src).?;
    try std.testing.expectEqual(@as(usize, 4), wcslen(dup));
    try std.testing.expectEqualSlices(u16, &src, dup[0..5]);
    try std.testing.expect(dup != @as([*]u16, @ptrCast(&src)));
}

// --- character classification ---

test "isalpha and friends classify digits, letters, and punctuation" {
    inline for (.{ '0', '5', '9' }) |c| {
        try std.testing.expect(isdigit(c) != 0);
        try std.testing.expect(isxdigit(c) != 0);
        try std.testing.expect(isalnum(c) != 0);
        try std.testing.expectEqual(@as(i32, 0), isalpha(c));
        try std.testing.expectEqual(@as(i32, 0), isupper(c));
        try std.testing.expectEqual(@as(i32, 0), islower(c));
    }
    inline for (.{ 'A', 'M', 'Z' }) |c| {
        try std.testing.expect(isalpha(c) != 0);
        try std.testing.expect(isupper(c) != 0);
        try std.testing.expect(isalnum(c) != 0);
        try std.testing.expectEqual(@as(i32, 0), islower(c));
    }
    inline for (.{ 'a', 'm', 'z' }) |c| {
        try std.testing.expect(isalpha(c) != 0);
        try std.testing.expect(islower(c) != 0);
        try std.testing.expect(isalnum(c) != 0);
        try std.testing.expectEqual(@as(i32, 0), isupper(c));
    }
    inline for (.{ ' ', '\t', '\n' }) |c| {
        try std.testing.expect(isspace(c) != 0);
        try std.testing.expectEqual(@as(i32, 0), isalnum(c));
    }
    inline for (.{ '!', '+', '/' }) |c| {
        try std.testing.expect(ispunct(c) != 0);
        try std.testing.expect(isprint(c) != 0);
        try std.testing.expectEqual(@as(i32, 0), isalnum(c));
    }
    inline for (.{ 'a', 'F', '9' }) |c| try std.testing.expect(isxdigit(c) != 0);
    // Control characters are the only non-printing non-space characters.
    try std.testing.expect(iscntrl(0x01) != 0);
    try std.testing.expectEqual(@as(i32, 0), iscntrl('a'));
}

test "classification rejects codes outside the 0..255 table and EOF" {
    inline for (.{ isalpha, isalnum, isdigit, isupper, islower, isspace, isxdigit, isprint, ispunct, iscntrl }) |f| {
        try std.testing.expectEqual(@as(i32, 0), f(-1));
        try std.testing.expectEqual(@as(i32, 0), f(256));
        try std.testing.expectEqual(@as(i32, 0), f(0x10000));
    }
    try std.testing.expectEqual(@as(i32, 0), isctype(256, 0xFFFF));
    // The wide tables are 0..0xFFFF code units: U+0100 is past the narrow
    // table but a valid wide unit, so a mask matching nothing in it (a
    // symbol carries no bits) is the out-of-range wide check; a code
    // point past one unit and EOF both classify as nothing.
    try std.testing.expectEqual(@as(i32, 0), iswctype(0x20AC, 0xFFFF)); // euro sign: no bits
    try std.testing.expectEqual(@as(i32, 0), iswctype(0x10000, 0xFFFF));
    try std.testing.expectEqual(@as(i32, 0), iswctype(-2, 0xFFFF));
}

test "isctype and iswctype consult the mask the caller passes" {
    try std.testing.expectEqual(@as(i32, 1), isctype('0', 0x0004)); // _DIGIT
    try std.testing.expectEqual(@as(i32, 0), isctype('0', 0x0002)); // _LOWER
    try std.testing.expectEqual(@as(i32, 1), iswctype('A', 0x0001)); // _UPPER
    try std.testing.expectEqual(@as(i32, 0), iswctype('A', 0x0002));
}

test "the narrow case mappers are identity past 255, the wide ones fold" {
    try std.testing.expectEqual(@as(i32, 'a'), tolower('A'));
    try std.testing.expectEqual(@as(i32, 'a'), tolower('a'));
    try std.testing.expectEqual(@as(i32, '5'), tolower('5'));
    try std.testing.expectEqual(@as(i32, 'A'), toupper('a'));
    // A byte argument has no non-ANSI case, so the narrow mappers pass 0x0410
    // through; towlower and towupper map the full code point.
    try std.testing.expectEqual(@as(i32, 0x0410), toupper(0x0410));
    try std.testing.expectEqual(@as(i32, 0x0410), tolower(0x0410));
    try std.testing.expectEqual(@as(i32, 'A'), towupper('a'));
    try std.testing.expectEqual(@as(i32, 'a'), towlower('A'));
    try std.testing.expectEqual(@as(i32, 0x0430), towlower(0x0410));
    try std.testing.expectEqual(@as(i32, 0x0410), towupper(0x0430));
    // A code point with no case partner is its own answer.
    try std.testing.expectEqual(@as(i32, 0x4E2D), towupper(0x4E2D));
    try std.testing.expectEqual(@as(i32, 0x4E2D), towlower(0x4E2D));
}

test "wcstol and wtoi do not alias non-ASCII units through their low byte" {
    // U+0109 (c with caron) has low byte 0x09, U+0131 low byte 0x31 ('1'):
    // masking to a byte would skip the first as whitespace and fold the
    // second into a digit.
    const alien_ws = [_:0]u16{ 0x0109, '4', '2', 0 };
    try std.testing.expectEqual(@as(i32, 0), wcstol(&alien_ws, 0, 10));
    try std.testing.expectEqual(@as(i32, 0), wtoi(&alien_ws));
    const alien_digit = [_:0]u16{ 0x0131, 0 };
    try std.testing.expectEqual(@as(i32, 0), wcstol(&alien_digit, 0, 10));
    // The real ASCII forms still parse.
    const padded = [_:0]u16{ '\t', ' ', '-', '4', '2', 0 };
    try std.testing.expectEqual(@as(i32, -42), wcstol(&padded, 0, 10));
    try std.testing.expectEqual(@as(i32, -42), wtoi(&padded));
    const hex = [_:0]u16{ 'f', 'f', 0 };
    try std.testing.expectEqual(@as(i32, 255), wcstol(&hex, 0, 16));
}

test "wcstol reports a bare zero and wcstoul saturates unsigned" {
    // Wide twin of the narrow bare-0 fix: radix 0 "0" is one digit.
    const zero = [_:0]u16{ '0', 0 };
    var end: u32 = 0xDEAD_BEEF;
    try std.testing.expectEqual(@as(i32, 0), wcstol(@ptrCast(&zero), @intFromPtr(&end), 0));
    try std.testing.expectEqual(@as(u32, 2), end - @as(u32, @truncate(@intFromPtr(&zero))));
    const bare_hex = [_:0]u16{ '0', 'x', 0 };
    var end2: u32 = 0xDEAD_BEEF;
    try std.testing.expectEqual(@as(i32, 0), wcstol(@ptrCast(&bare_hex), @intFromPtr(&end2), 0));
    try std.testing.expectEqual(@as(u32, 2), end2 - @as(u32, @truncate(@intFromPtr(&bare_hex))));
    // Unsigned twin: above LONG_MAX stays, long runs pin at ULONG_MAX,
    // and a leading minus negates modulo 2^32 like strtoul.
    const mid = wide("2147483648");
    try std.testing.expectEqual(@as(u32, 2147483648), wcstoul(&mid, 0, 10));
    try std.testing.expectEqual(std.math.maxInt(i32), wcstol(&mid, 0, 10));
    const big = wide("99999999999");
    try std.testing.expectEqual(std.math.maxInt(u32), wcstoul(&big, 0, 10));
    const neg = wide("-1");
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), wcstoul(&neg, 0, 10));
}

test "ismbcspace accepts only the six whitespace code points" {
    inline for (.{ ' ', '\t', '\n', '\r', 0x0B, 0x0C }) |c| try std.testing.expectEqual(@as(i32, 1), ismbcspace(c));
    inline for (.{ 'a', '0', 0x00, 0x0D + 1, 0x20 + 1, -1, 256, 0x120, 0x10020 }) |c| try std.testing.expectEqual(@as(i32, 0), ismbcspace(c));
}

test "mbsinc, mbccpy, mbclen, and mbsdec step one byte at a time" {
    var buf: [4]u8 = "ab\x00\x00".*;
    const s: [*]const u8 = @ptrCast(&buf);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(mbsinc(s).?) - @intFromPtr(s));
    // A NUL or absent pointer ends the walk instead of advancing.
    try std.testing.expect(mbsinc(@as(?[*]const u8, @ptrCast(&buf[2]))) == null);
    try std.testing.expect(mbsinc(null) == null);

    var dst: [2]u8 = undefined;
    mbccpy(&dst, s);
    try std.testing.expectEqualSlices(u8, s[0..1], dst[0..1]);

    try std.testing.expectEqual(@as(usize, 0), mbclen(0));
    try std.testing.expectEqual(@as(usize, 1), mbclen(@intFromPtr(&s)));

    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(mbsdec(s, @ptrCast(&buf[1])).?) - @intFromPtr(s));
    // Decrementing at or before the start is rejected rather than underflowing.
    try std.testing.expect(mbsdec(s, s) == null);
    try std.testing.expect(mbsdec(s, null) == null);
    try std.testing.expect(mbsdec(null, @ptrCast(&buf[1])) == null);
}

test "strtok splits on delimiters and continues from saved state" {
    var buf: [6]u8 = "a,,bc\x00".*;
    const s: [*:0]u8 = @ptrCast(&buf);
    const d = ",";

    try std.testing.expectEqualStrings("a", std.mem.span(strtok(s, d).?));
    try std.testing.expectEqualStrings("bc", std.mem.span(strtok(null, d).?));
    try std.testing.expect(strtok(null, d) == null);

    // Leading and trailing delimiters produce no empty tokens.
    var buf2: [6]u8 = ",,x,,\x00".*;
    const s2: [*:0]u8 = @ptrCast(&buf2);
    try std.testing.expectEqualStrings("x", std.mem.span(strtok(s2, ",").?));
    try std.testing.expect(strtok(null, ",") == null);

    // Without a delimiter set the state is left alone and null is returned.
    var buf3: [4]u8 = .{ 'a', 'b', 0, 0 };
    try std.testing.expect(strtok(@ptrCast(&buf3), null) == null);
    try std.testing.expect(strtok(null, null) == null);
}

test "wide classification reads past 255 and narrow mappers pass through" {
    const testing = std.testing;
    // Cyrillic small letter zhe (U+0436) and em space (U+2003) are past the
    // narrow table; the one-argument isw* stubs must still classify them.
    try testing.expect(iswalpha(0x0436) != 0);
    try testing.expect(iswalpha(0x0416) != 0);
    try testing.expect(iswspace(0x2003) != 0);
    try testing.expect(iswspace(0x3000) != 0);
    try testing.expect(iswdigit(0x0660) != 0); // Arabic-Indic zero
    // Digit blocks KERNEL32's GetStringTypeW reports must match here:
    // Bengali (U+09E6) and Thai (U+0E50) zeros were the drift.
    try testing.expect(iswdigit(0x09E6) != 0);
    try testing.expect(iswdigit(0x0E50) != 0);
    try testing.expect(iswxdigit('F') != 0);
    try testing.expectEqual(@as(i32, 0), iswalpha(0x20AC)); // euro sign: symbol
    try testing.expectEqual(@as(i32, 0), iswctype(0x0436, 0x0001)); // not _UPPER
    try testing.expect(iswctype(0x0436, 0x0100) != 0); // _ALPHA
    // A narrow mapper must not mask its argument to a byte: tolower of
    // U+14141 (low byte 'A') is itself, not 'a'.
    try testing.expectEqual(@as(i32, 0x14141), tolower(0x14141));
    try testing.expectEqual(@as(i32, 0x14161), toupper(0x14161));
    try testing.expectEqual(@as(i32, 'a'), tolower('A'));
    // Wide mappers take the whole code point: masking to 16 bits would turn
    // U+11041 and U+41041 into U+1041.
    try testing.expectEqual(@as(i32, 0x11041), towupper(0x11041));
    try testing.expectEqual(@as(i32, 0x11041), towlower(0x11041));
    try testing.expectEqual(@as(i32, 0x41041), towupper(0x41041));
    try testing.expectEqual(@as(i32, 0x10428), towlower(0x10400));
    try testing.expectEqual(@as(i32, 0x10400), towupper(0x10428));
}

test "string copies within one buffer shift it as the CRT does" {
    // strcpy(p, p + 1) is the usual in-place trim.
    var buf = "  trim me\x00".*;
    _ = strcpy(&buf, @ptrCast(buf[2..].ptr));
    try std.testing.expectEqualStrings("trim me", std.mem.sliceTo(&buf, 0));
    var cat = "ab\x00\x00\x00\x00\x00\x00".*;
    _ = strcat(&cat, @ptrCast(cat[1..].ptr));
    try std.testing.expectEqualStrings("abb", std.mem.sliceTo(&cat, 0));
    _ = strncat(&cat, @ptrCast(cat[0..].ptr), 3);
    try std.testing.expectEqualStrings("abbabb", cat[0..6]);

    var units = [_:0]u16{ ' ', 'a', 'b', 'c', 0, 0, 0, 0, 0 };
    _ = wcscpy(&units, units[1..].ptr);
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c', 0 }, units[0..4]);
    _ = wcsncpy(&units, units[1..].ptr, 3);
    try std.testing.expectEqualSlices(u16, &.{ 'b', 'c', 0 }, units[0..3]);
    _ = wcscat(&units, units[1..].ptr);
    try std.testing.expectEqualSlices(u16, &.{ 'b', 'c', 'c', 0 }, units[0..4]);
}

test "_itoa family: sign, unsigned and wide forms at the 32-bit limits" {
    var buf: [33]u8 = undefined;
    const min = std.math.minInt(i32);
    const ones: [31]u8 = @splat('0');
    try std.testing.expectEqualStrings("1" ++ ones, std.mem.span(@as([*:0]u8, @ptrCast(itoa(min, &buf, 2)))));
    try std.testing.expectEqualStrings("-2147483648", std.mem.span(@as([*:0]u8, @ptrCast(itoa(min, &buf, 10)))));
    try std.testing.expectEqualStrings("ffffffff", std.mem.span(@as([*:0]u8, @ptrCast(itoa(-1, &buf, 16)))));
    try std.testing.expectEqualStrings("4294967295", std.mem.span(@as([*:0]u8, @ptrCast(ultoa(0xFFFF_FFFF, &buf, 10)))));
    try std.testing.expectEqualStrings("37777777777", std.mem.span(@as([*:0]u8, @ptrCast(ultoa(0xFFFF_FFFF, &buf, 8)))));
    var units: [33]u16 = undefined;
    try std.testing.expectEqualSlices(u16, &.{ '-', '4', '2', 0 }, itow(-42, &units, 10)[0..4]);
    try std.testing.expectEqualSlices(u16, &.{ 'f', 'e', 0 }, itow(254, &units, 16)[0..3]);
}

test "the 64-bit integer conversions keep all 64 bits and saturate at their limits" {
    const at = struct {
        fn of(text: [:0]const u8) usize {
            return @intFromPtr(text.ptr);
        }
    }.of;
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    try std.testing.expectEqual(81985529216486895, atoi64(at("81985529216486895")));
    try std.testing.expectEqual(max, atoi64(at("9223372036854775808")));
    try std.testing.expectEqual(min, atoi64(at(" -9223372036854775808x")));
    try std.testing.expectEqual(min, atoi64(at("-99999999999999999999999")));
    try std.testing.expectEqual(-0x123456789, strtoi64(at("-0x123456789"), 0, 0));
    try std.testing.expectEqual(std.math.maxInt(u64), strtoui64(at("18446744073709551615"), 0, 10));
    try std.testing.expectEqual(std.math.maxInt(u64), strtoui64(at("18446744073709551616"), 0, 10));
    try std.testing.expectEqual(1, strtoui64(at("-18446744073709551615"), 0, 10));
    // The 32-bit forms still saturate at their own limits past 2^64.
    try std.testing.expectEqual(std.math.maxInt(i32), strtol(at("18446744073709551617"), 0, 10));
    try std.testing.expectEqual(std.math.maxInt(u32), strtoul(at("18446744073709551617"), 0, 10));

    const units = wide("-4294967297;");
    var end: u32 = undefined;
    try std.testing.expectEqual(-4294967297, wtoi64(&units));
    try std.testing.expectEqual(-4294967297, wcstoi64(&units, @intFromPtr(&end), 10));
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&units))) +% 22, end);
    try std.testing.expectEqual(0 -% @as(u64, 4294967297), wcstoui64(&units, 0, 10));

    var buf: [65]u8 = undefined;
    const text: [*:0]const u8 = @ptrCast(&buf);
    _ = i64toa(min, &buf, 10);
    try std.testing.expectEqualStrings("-9223372036854775808", std.mem.span(text));
    _ = i64toa(-1, &buf, 2);
    try std.testing.expectEqualStrings(&@as([64]u8, @splat('1')), std.mem.span(text));
    _ = ui64toa(std.math.maxInt(u64), &buf, 10);
    try std.testing.expectEqualStrings("18446744073709551615", std.mem.span(text));
    var wide_buf: [65]u16 = undefined;
    try std.testing.expectEqualSlices(u16, &wide("-5000000000"), i64tow(-5_000_000_000, &wide_buf, 10)[0..12]);
    try std.testing.expectEqualSlices(u16, &wide("12a05f200"), ui64tow(5_000_000_000, &wide_buf, 16)[0..10]);
}

test "wcstol stores the guest address of the end, not the host's" {
    var units = wide("12x") ++ [1]u16{0};
    var gmem: x86_memory.GuestMemory = .{ .base = std.mem.sliceAsBytes(&units), .base_addr = 0x40_0000 };
    const saved = x86_memory.guest_memory;
    defer x86_memory.guest_memory = saved;
    x86_memory.guest_memory = &gmem;
    var end: u32 = undefined;
    try std.testing.expectEqual(12, wcstol(&units, @intFromPtr(&end), 10));
    try std.testing.expectEqual(0x40_0004, end);
}

const utf16 = std.unicode.utf8ToUtf16LeStringLiteral;

test "the counted copies and compares read no source past count" {
    // Without a terminator inside the count, a read past it leaves the array.
    var narrow: [8]u8 = @splat(0);
    _ = strncat(&narrow, &[_]u8{ 'a', 'b' }, 2);
    try std.testing.expectEqualStrings("ab", std.mem.sliceTo(&narrow, 0));
    const pages = std.heap.pageSize();
    const mapping = try std.posix.mmap(null, 2 * pages, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mapping);
    try @import("../../platform.zig").mprotect(@intFromPtr(mapping[pages..].ptr), pages, false, false, false);
    const last: *[2]u16 = @ptrCast(@alignCast(mapping[pages - 4 ..][0..4]));
    last.* = .{ 'a', 'b' };
    var copied: [4]u16 = @splat(0xFFFF);
    _ = wcsncpy(&copied, last, 2);
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 0xFFFF, 0xFFFF }, &copied);
    try std.testing.expectEqual(0, wcsnicmp(last, last, 2));
}

test "wide strings have no length limit" {
    const text = try std.testing.allocator.alloc(u16, 70_000);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    text[text.len - 1] = 0;
    text[text.len - 2] = 'y';
    try std.testing.expectEqual(text.len - 1, wcslen(text.ptr));
    try std.testing.expectEqual(text.ptr + text.len - 2, wcschr(text.ptr, 'y'));
}

test "strtol reports a value out of range in errno" {
    msvcrt.setErrno(0);
    try std.testing.expectEqual(2147483647, strtol(@intFromPtr("2147483647"), 0, 10));
    try std.testing.expectEqual(0, msvcrt.getErrno());
    try std.testing.expectEqual(std.math.minInt(i32), strtol(@intFromPtr("-2147483649"), 0, 10));
    try std.testing.expectEqual(34, msvcrt.getErrno());
}

test "strspn, wcsspn, wcstok, _wcsrev and _swab" {
    try std.testing.expectEqual(3, strspn("abcd", "cba"));
    try std.testing.expectEqual(2, strspn("ab", "ab"));
    try std.testing.expectEqual(0, strspn("ab", ""));
    try std.testing.expectEqual(2, wcsspn(utf16("ab\u{131}"), utf16("ab1")));

    var text = utf16(" one,\u{2028}two").*;
    const delimiters = utf16(" ,\u{2028}");
    const first = wcstok(&text, delimiters).?;
    try std.testing.expectEqualSlices(u16, utf16("one"), std.mem.span(first));
    try std.testing.expectEqualSlices(u16, utf16("eno"), std.mem.span(wcsrev(first)));
    try std.testing.expectEqualSlices(u16, utf16("two"), std.mem.span(wcstok(null, delimiters).?));
    try std.testing.expectEqual(null, wcstok(null, delimiters));

    var swapped = "....".*;
    swab("abc", &swapped, 3);
    try std.testing.expectEqualStrings("ba..", &swapped);
    swab("abc", &swapped, -2);
    try std.testing.expectEqualStrings("ba..", &swapped);
}

test "strtod and wcstod report where the number ends" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    var end: u32 = 0;
    const narrow = " \t-1.5e3xyz";
    try std.testing.expectEqual(-1500, strtod(narrow, &end));
    try std.testing.expectEqual(@intFromPtr(narrow) + 8, end);
    const text = utf16("0.25\u{e9}");
    try std.testing.expectEqual(0.25, wcstod(text, &end));
    try std.testing.expectEqual(@intFromPtr(text) + 8, end);
    const none = utf16(" x");
    try std.testing.expectEqual(0, wcstod(none, &end));
    try std.testing.expectEqual(@intFromPtr(none), end);
    msvcrt.setErrno(0);
    try std.testing.expectEqual(std.math.inf(f64), strtod("1e999", null));
    try std.testing.expectEqual(34, msvcrt.getErrno());
}

test "the wide classes hold for ASCII letters too" {
    for ([_]i32{ 'A', 'z', 0xE9, 0x416 }) |c| try std.testing.expect(iswalpha(c) != 0);
    for ([_]i32{ '1', ' ', 0x20AC, -1 }) |c| try std.testing.expectEqual(0, iswalpha(c));
}

test "strchr, strpbrk, strcspn, strspn, strstr and wcsstr handle alignment, bitset crossover and chunk boundaries" {
    // Exercise strchr across all 8 alignment offsets, NUL search, high bytes, and misses.
    var aligned_buf: [64:0]u8 align(8) = @splat('x');
    aligned_buf[31] = 0xFE;
    aligned_buf[32] = '\n';
    for (0..8) |off| {
        const p: [*:0]const u8 = @ptrCast(aligned_buf[off..].ptr);
        try std.testing.expectEqual(@intFromPtr(&aligned_buf[32]), @intFromPtr(strchr(p, '\n').?));
        try std.testing.expectEqual(@intFromPtr(&aligned_buf[31]), @intFromPtr(strchr(p, 0xFE).?));
        try std.testing.expectEqual(@intFromPtr(&aligned_buf[64]), @intFromPtr(strchr(p, 0).?));
        try std.testing.expect(strchr(p, 'z') == null);
    }

    // Exercise ByteSet crossover (|set| <= 4 vs |set| > 4) including high bytes.
    const small_set: [:0]const u8 = ",;\t";
    const big_set: [:0]const u8 = " ,;\t\r\n:=\xE9";
    const sample: [:0]const u8 = "alpha\xE9beta,gamma";
    try std.testing.expectEqual(@as(usize, 10), strcspn(sample, small_set));
    try std.testing.expectEqual(@as(usize, 5), strcspn(sample, big_set));
    try std.testing.expectEqual(@intFromPtr(sample.ptr + 5), @intFromPtr(strpbrk(sample, big_set).?));
    try std.testing.expectEqual(@as(usize, 0), strspn(sample, big_set));
    try std.testing.expectEqual(@as(usize, 5), strspn(" ,:=\xE9abc", big_set));
    try std.testing.expect(strpbrk("abc", "") == null);
    try std.testing.expectEqual(@as(usize, 3), strcspn("abc", ""));

    // Exercise adaptive chunk boundary crossing in strstr and wcsstr (64-byte initial chunk).
    var long_hay: [200:0]u8 = @splat('a');
    @memcpy(long_hay[62..68], "needle");
    try std.testing.expectEqual(@intFromPtr(&long_hay[62]), @intFromPtr(strstr(&long_hay, "needle").?));
    try std.testing.expect(strstr(&long_hay, "missing") == null);
    try std.testing.expectEqual(@intFromPtr(&long_hay[62]), @intFromPtr(strstr(&long_hay, "n").?));

    var wide_hay: [200:0]u16 = @splat('a');
    for ("needle", 0..) |ch, k| wide_hay[62 + k] = ch;
    try std.testing.expectEqual(@intFromPtr(&wide_hay[62]), @intFromPtr(wcsstr(&wide_hay, utf16("needle")).?));
    try std.testing.expect(wcsstr(&wide_hay, utf16("missing")) == null);
    try std.testing.expectEqual(@intFromPtr(&wide_hay[62]), @intFromPtr(wcschr(&wide_hay, 'n').?));

    // Exercise needles >= 64 KiB across multiple chunk iterations.
    const big_n = 70000;
    const big_needle = try std.testing.allocator.allocSentinel(u8, big_n, 0);
    defer std.testing.allocator.free(big_needle);
    @memset(big_needle, 'b');
    big_needle[big_n - 1] = 'z';

    const match_off = 150000;
    const big_hay = try std.testing.allocator.allocSentinel(u8, match_off + big_n + 16, 0);
    defer std.testing.allocator.free(big_hay);
    @memset(big_hay, 'b');
    big_hay[match_off + big_n - 1] = 'z';
    try std.testing.expectEqual(@intFromPtr(big_hay.ptr + match_off), @intFromPtr(strstr(big_hay.ptr, big_needle.ptr).?));
    big_hay[match_off + big_n - 1] = 'b';
    try std.testing.expect(strstr(big_hay.ptr, big_needle.ptr) == null);
}
