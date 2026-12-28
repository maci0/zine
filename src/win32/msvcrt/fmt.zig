//! Formatted I/O: printf / sprintf / fprintf / sscanf family.

const std = @import("std");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const io = @import("io.zig");
const state = @import("state.zig");
const host_io = @import("../host_io.zig");
const string = @import("string.zig");
const ansi = @import("../../ansi.zig");
const platform = @import("../../platform.zig");
const x86_memory = @import("../../x86/memory.zig");

/// Converts a C va_list to a raw usize address.
/// Implementation status: Fully implemented
pub inline fn va_list_to_usize(ap: anytype) usize {
    const T = @TypeOf(ap);
    const info = @typeInfo(T);
    if (info == .pointer) {
        return @intFromPtr(ap);
    } else {
        return @intFromPtr(&ap);
    }
}

/// Fold one printed digit into a width or precision, both of which are ints
/// in C, saturating instead of overflowing: a guest format string can spell
/// out an arbitrarily long run ("%99999999999d").
fn appendDigit(val: usize, digit: u8) usize {
    return @intCast(@min(@as(u64, val) * 10 + digit, std.math.maxInt(i32)));
}

/// Where formatted text goes: a buffer of `cap` units, which also takes the
/// output of a stream in chunks when `file` is set. What does not fit counts
/// in `total` but is not stored.
fn Output(comptime Unit: type) type {
    return struct {
        buf: [*]Unit,
        cap: usize,
        used: usize = 0,
        total: usize = 0,
        file: ?std.Io.File = null,
        failed: bool = false,

        const Self = @This();

        /// The next free units, at most `want`; none when the buffer is full
        /// for good.
        fn take(self: *Self, want: usize) []Unit {
            if (self.used == self.cap) self.flush();
            const out = self.buf[self.used..][0..@min(want, self.cap - self.used)];
            self.used += out.len;
            return out;
        }

        fn flush(self: *Self) void {
            const file = self.file orelse return;
            if (Unit != u8) unreachable; // text streams are narrow
            if (self.failed) return;
            const text = self.buf[0..self.used];
            if (trace.enable_tracing) trace.print("MSVCRT: stream output '{s}'\n", .{text});
            host_io.writeAllToFile(file, text) catch {
                self.failed = true;
                return;
            };
            self.used = 0;
        }

        fn fill(self: *Self, unit: u8, count: usize) void {
            self.total +|= count;
            var left = count;
            while (left > 0) {
                const out = self.take(left);
                if (out.len == 0) return;
                @memset(out, unit);
                left -= out.len;
            }
        }

        /// Copies `text`, converting through CP1252 when its width is not
        /// `Unit`'s. Front to back, because guests append to a string by
        /// printing it onto itself: sprintf(buf, "%s, %s", buf, more).
        fn put(self: *Self, text: anytype) void {
            self.total +|= text.len;
            var rest: usize = 0;
            while (rest < text.len) {
                const out = self.take(text.len - rest);
                if (out.len == 0) return;
                for (out, text[rest..][0..out.len]) |*to, unit| {
                    to.* = if (@TypeOf(unit) == Unit)
                        unit
                    else if (Unit == u16)
                        @intCast(ansi.byteToCodepoint(unit))
                    else
                        ansi.codepointToByte(unit) orelse ansi.default_char;
                }
                rest += out.len;
            }
        }

        /// One field: `prefix` (sign or radix), `zeros` leading zeroes, then
        /// `text`. A '0' fill goes after the prefix, a space fill before it or,
        /// left-justified, after the text (where C ignores the '0' flag).
        fn pad(self: *Self, field: Field, prefix: []const u8, zeros: usize, text: anytype) void {
            const space = field.width -| (prefix.len + zeros + text.len);
            const zero_fill = field.zero_fill and !field.left;
            if (!field.left and !zero_fill) self.fill(' ', space);
            self.put(prefix);
            self.fill('0', if (zero_fill) space + zeros else zeros);
            self.put(text);
            if (field.left) self.fill(' ', space);
        }
    };
}

/// Field width, justification and fill of one conversion.
const Field = struct { width: usize, zero_fill: bool, left: bool };

/// The units a buffer at host address `out` can take without a terminator
/// when the guest named no size: up to the end of guest memory, past which a
/// runaway width ("%2000000000d") would reach host memory. A native guest
/// shares the host's address space, and faults at the first unmapped page.
fn unboundedRoom(comptime Unit: type, out: [*]Unit) usize {
    const memory = x86_memory.guest_memory orelse return std.math.maxInt(i32);
    const offset = @intFromPtr(out) -% @intFromPtr(memory.base.ptr);
    if (offset >= memory.base.len) return std.math.maxInt(i32);
    return (memory.base.len - offset) / @sizeOf(Unit) -| 1;
}

fn signPrefix(negative: bool, force: bool, space: bool) []const u8 {
    return if (negative) "-" else if (force) "+" else if (space) " " else "";
}

/// Size a length modifier gives an integer; `long` also marks wide text and
/// `short`/`char` narrow text.
const Length = enum { none, char, short, long, long_long };

/// Consumes the length modifiers at `format[ii.*]`. MSVC's I64 and I32 select
/// the integer size and w means l; L, z, t and q change nothing on Win32.
fn parseLength(comptime Char: type, format: [*:0]const Char, ii: *usize) Length {
    var length: Length = .none;
    while (true) : (ii.* += 1) {
        const at = format[ii.*..];
        switch (at[0]) {
            'h' => length = if (length == .short) .char else .short,
            'l' => length = if (length == .long) .long_long else .long,
            'w' => length = .long,
            'j' => length = .long_long,
            'I' => if (at[1] == '6' and at[2] == '4') {
                length = .long_long;
                ii.* += 2;
            } else if (at[1] == '3' and at[2] == '2') {
                ii.* += 2;
            },
            'L', 'z', 't', 'q' => {},
            else => return length,
        }
    }
}

/// The guest string a %s argument names, at most `limit` units and read no
/// further: with a precision it need not be terminated. NULL prints "(null)",
/// as the CRT does, and any other address in the guarded first 64 KiB nothing.
fn guestText(comptime T: type, arg: u32, limit: usize) []align(1) const T {
    const text: [*]align(1) const T = if (arg == 0)
        if (T == u8) "(null)" else std.unicode.utf8ToUtf16LeStringLiteral("(null)")
    else if (arg < 0x10000)
        return &.{}
    else
        @ptrFromInt(trace.addr(arg));
    if (T == u8 and limit == std.math.maxInt(usize)) return std.mem.span(@as([*:0]const u8, @ptrCast(text)));
    var len: usize = 0;
    while (len < limit and text[len] != 0) len += 1;
    return text[0..len];
}

/// Exact decimal expansion of a non-negative finite f64: value is
/// `0.digits * 10^dec_exp` with digits most-significant first and no
/// trailing zeros (zero is the single digit 0). C's `%f`/`%e` round the exact
/// binary value (round-half-even), whereas Zig's `{d:.prec}` pads the shortest
/// repr (0.1 at prec 20 reads `0.10000000000000000000`) and breaks ties away
/// from zero (2.5 -> "3", C -> "2"; 2.675 -> "2.68", exact binary 2.67499...
/// -> "2.67").
const ExactDecimal = struct { digits: [EXACT_LIMBS * 9]u8, len: usize, dec_exp: i32 };

/// Base-1e9 limbs for the longest expansion: the largest subnormal has 767
/// significant digits.
const EXACT_LIMBS = 86;

fn exactDecimal(mag: f64) ExactDecimal {
    var result: ExactDecimal = .{ .digits = undefined, .len = 1, .dec_exp = 1 };
    if (mag == 0) {
        result.digits[0] = 0;
        return result;
    }
    const bits: u64 = @bitCast(mag);
    const exp_field: i32 = @intCast(bits >> 52);
    var mant: u64 = bits & ((1 << 52) - 1);
    if (exp_field != 0) mant |= 1 << 52;
    const shift = @ctz(mant);
    mant >>= @intCast(shift);
    // mag = mant * 2^e, and for e < 0 that is mant * 5^-e / 10^-e: either way
    // the digits are an integer product, built here little-endian.
    const e = @as(i32, @max(exp_field, 1)) - 1075 + shift;
    var limbs: [EXACT_LIMBS]u32 = undefined;
    var n: usize = 0;
    var carry = mant;
    while (carry > 0) : (n += 1) {
        limbs[n] = @intCast(carry % 1_000_000_000);
        carry /= 1_000_000_000;
    }
    var left: u32 = @abs(e);
    while (left > 0) {
        const step = @min(left, 13); // 5^13 is the largest power of 5 in a u32
        left -= step;
        const factor = std.math.pow(u64, if (e < 0) 5 else 2, step);
        for (limbs[0..n]) |*limb| {
            carry += limb.* * factor;
            limb.* = @intCast(carry % 1_000_000_000);
            carry /= 1_000_000_000;
        }
        while (carry > 0) : (n += 1) {
            limbs[n] = @intCast(carry % 1_000_000_000);
            carry /= 1_000_000_000;
        }
    }
    // Digits most-significant first, without the top limb's leading zeros.
    result.len = 0;
    while (n > 0) {
        n -= 1;
        var unit: u32 = 100_000_000;
        while (unit > 0) : (unit /= 10) {
            const digit: u8 = @intCast(limbs[n] / unit % 10);
            if (result.len == 0 and digit == 0) continue;
            result.digits[result.len] = digit;
            result.len += 1;
        }
    }
    result.dec_exp = @as(i32, @intCast(result.len)) + @min(e, 0);
    while (result.digits[result.len - 1] == 0) result.len -= 1;
    return result;
}

/// Round an exact expansion to `n` significant digits, ties to even, with
/// the discarded tail as the sticky bit. Digits past `len` read as zero. With
/// `n` zero the value becomes 0 or one unit in the place above its first digit.
fn roundExactToSig(ex: *ExactDecimal, n: usize) void {
    if (ex.len <= n) return;
    // The expansion has no trailing zeros, so any digit after a 5 breaks the tie.
    const tie = ex.digits[n] == 5 and ex.len == n + 1;
    const up = if (tie) n > 0 and ex.digits[n - 1] % 2 == 1 else ex.digits[n] >= 5;
    ex.len = n;
    if (!up) return;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        if (ex.digits[i] != 9) {
            ex.digits[i] += 1;
            return;
        }
        ex.digits[i] = 0;
    }
    // 999.. rounds to 1000..
    ex.len = @max(n, 1);
    ex.digits[0] = 1;
    ex.dec_exp += 1;
}

fn emitByte(buf: []u8, idx: *usize, c: u8) void {
    if (idx.* < buf.len) {
        buf[idx.*] = c;
        idx.* += 1;
    }
}

/// %f of a non-negative magnitude, with C's "always keep the point under #"
/// rule handled by the caller-visible `alt` flag.
fn formatFixed(exact: ExactDecimal, prec: usize, alt: bool, out: []u8) []u8 {
    var ex = exact;
    const need_i: i64 = @as(i64, ex.dec_exp) + @as(i64, @intCast(@min(prec, 100000)));
    if (need_i >= 0) roundExactToSig(&ex, @intCast(need_i));
    var o: usize = 0;
    if (ex.dec_exp <= 0) {
        emitByte(out, &o, '0');
    } else {
        const int_digits: usize = @intCast(ex.dec_exp);
        for (0..int_digits) |i| {
            emitByte(out, &o, if (i < ex.len) '0' + ex.digits[i] else '0');
        }
    }
    if (prec > 0 or alt) emitByte(out, &o, '.');
    for (0..prec) |i| {
        const pos: i64 = @as(i64, ex.dec_exp) + @as(i64, @intCast(i));
        var c: u8 = '0';
        if (pos >= 0 and pos < @as(i64, @intCast(ex.len))) c = '0' + ex.digits[@intCast(pos)];
        emitByte(out, &o, c);
    }
    return out[0..o];
}

/// %e/%E: a mantissa in [1, 10) and an explicitly signed exponent of at least
/// two digits, which is what C prints and what Zig's `{e}` does not.
fn formatSci(exact: ExactDecimal, prec: usize, upper: bool, alt: bool, out: []u8) []u8 {
    var ex = exact;
    roundExactToSig(&ex, prec + 1);
    var o: usize = 0;
    emitByte(out, &o, '0' + ex.digits[0]);
    if (prec > 0 or alt) emitByte(out, &o, '.');
    for (0..prec) |i| {
        emitByte(out, &o, '0' + if (i + 1 < ex.len) ex.digits[i + 1] else 0);
    }
    const exp = ex.dec_exp - 1;
    const suffix = std.mem.print(out[o..], "{c}{c}{d:0>2}", .{
        @as(u8, if (upper) 'E' else 'e'), @as(u8, if (exp < 0) '-' else '+'), @abs(exp),
    }) catch "";
    return out[0 .. o + suffix.len];
}

/// %g/%G: the shorter of %e and %f at precision P-1, with trailing zeros
/// dropped unless '#' asked to keep them.
fn formatGeneral(exact: ExactDecimal, prec_in: usize, upper: bool, alt: bool, out: []u8) []u8 {
    const p: usize = if (prec_in == 0) 1 else prec_in;
    // The style depends on the exponent %e would print, so after rounding.
    var ex = exact;
    roundExactToSig(&ex, p);
    const exp = ex.dec_exp - 1;
    const text = if (exp < -4 or exp >= @as(i32, @intCast(p)))
        formatSci(ex, p - 1, upper, alt, out)
    else
        formatFixed(ex, @intCast(@as(i32, @intCast(p)) - 1 - exp), alt, out);
    if (alt) return text;
    // Strip trailing fractional zeros, then a bare trailing point. In the
    // exponent form they sit before the 'e'.
    const at_e = std.mem.findAny(u8, text, "eE") orelse text.len;
    var mant_end = at_e;
    if (std.mem.findScalar(u8, text[0..mant_end], '.') != null) {
        while (mant_end > 0 and text[mant_end - 1] == '0') mant_end -= 1;
        if (mant_end > 0 and text[mant_end - 1] == '.') mant_end -= 1;
    }
    // Compact in place: the mantissa shrinks and the exponent suffix moves
    // left over it, so the result still lives in the caller's buffer.
    if (mant_end == at_e) return text;
    const tail_len = text.len - at_e;
    for (text[at_e..], 0..) |byte, i| {
        text[mant_end + i] = byte;
    }
    return text[0 .. mant_end + tail_len];
}

/// %a/%A of a non-negative magnitude, without its 0x: one integer digit, `prec`
/// fractional ones (13 hold a double exactly) and a binary exponent.
fn formatHexFloat(mag: f64, prec: usize, upper: bool, alt: bool, out: []u8) []u8 {
    const bits: u64 = @bitCast(mag);
    const exp_field: i32 = @intCast(bits >> 52);
    var mant = bits & ((1 << 52) - 1);
    if (exp_field != 0) mant |= 1 << 52;
    if (prec < 13) {
        // Round half to even at the last digit kept.
        const drop: u6 = @intCast(4 * (13 - prec));
        const rest = mant & ((@as(u64, 1) << drop) - 1);
        const half = @as(u64, 1) << (drop - 1);
        mant >>= drop;
        if (rest > half or (rest == half and mant % 2 == 1)) mant += 1;
        mant <<= drop;
    }
    var o: usize = 0;
    emitByte(out, &o, '0' + @as(u8, @intCast(mant >> 52)));
    if (prec > 0 or alt) emitByte(out, &o, '.');
    for (0..prec) |i| {
        const digit: u4 = if (i < 13) @truncate(mant >> @intCast(48 - 4 * i)) else 0;
        emitByte(out, &o, std.fmt.digitToChar(digit, if (upper) .upper else .lower));
    }
    const exp = if (mag == 0) 0 else @as(i32, @max(exp_field, 1)) - 1023;
    const suffix = std.mem.print(out[o..], "{c}{c}{d}", .{
        @as(u8, if (upper) 'P' else 'p'), @as(u8, if (exp < 0) '-' else '+'), @abs(exp),
    }) catch "";
    return out[0 .. o + suffix.len];
}

/// The text of the ANSI_STRING or UNICODE_STRING a %Z argument points to: a
/// byte length, a capacity and a buffer that need not be terminated.
fn countedText(comptime T: type, arg: u32) []align(1) const T {
    if (arg != 0 and arg < 0x10000) return &.{};
    const header: *align(1) const extern struct { length: u16, capacity: u16, buffer: u32 } =
        if (arg == 0) return guestText(T, 0, 6) else @ptrFromInt(trace.addr(arg));
    if (header.buffer < 0x10000) return guestText(T, header.buffer, 6);
    return @as([*]align(1) const T, @ptrFromInt(trace.addr(header.buffer)))[0 .. header.length / @sizeOf(T)];
}

/// Stores the low bytes of `bits` in an integer of the size `length` selects.
fn storeInteger(out: usize, length: Length, bits: u64) void {
    const dest: [*]u8 = @ptrFromInt(out);
    const size: usize = switch (length) {
        .char => 1,
        .short => 2,
        .none, .long => 4,
        .long_long => 8,
    };
    @memcpy(dest[0..size], std.mem.asBytes(&bits)[0..size]);
}

/// Formats into `buf`, at most `max` bytes with the terminator, and returns
/// the length stored.
/// Implementation status: Partially implemented
pub fn x86_vsnprintf(buf: [*]u8, max: usize, format: [*:0]const u8, args_ptr: usize) usize {
    return @min(formatBounded(u8, buf, max, format, args_ptr), max -| 1);
}

/// Stores as much of the output as `max` units hold with a terminator, and
/// returns the length of all of it.
fn formatBounded(comptime Char: type, buf: [*]Char, max: usize, format: [*:0]const Char, args_ptr: usize) usize {
    var out: Output(Char) = .{ .buf = buf, .cap = max -| 1 };
    formatInto(Char, &out, format, args_ptr);
    if (max > 0) buf[out.used] = 0;
    if (trace.enable_tracing) trace.print("MSVCRT: printf -> " ++ (if (Char == u8) "'{s}'\n" else "'{f}'\n"), .{
        if (Char == u8) buf[0..out.used] else std.unicode.fmtUtf16Le(buf[0..out.used]),
    });
    return out.total;
}

/// Formats into `out`, a pointer to an `Output`. %n stores the length so far,
/// what the buffer did not hold included. In a wide format %s and %c take
/// wide text and %S and %C narrow, the reverse of the narrow functions.
fn formatInto(comptime Char: type, out: anytype, format: [*:0]const Char, args_ptr: usize) void {
    // Guest args are always 32-bit values on the x86 stack, even on x86_64 hosts.
    // args_ptr is ALREADY a host pointer: variadic stubs receive it via
    // addBuiltinExportComptimeVA (translated guest stack address) or via a typed
    // pointer param (auto-translated). Do NOT run it through trace.addr again:
    // host pointers fall inside the guest VA range on WASM, so a second
    // translation turns them into garbage (e.g. printf %s reading 0xCCCCCCCC).
    const args = @as([*]const u32, @ptrFromInt(args_ptr));
    var ai: usize = 0;
    var ii: usize = 0;
    while (true) : (ii += 1) {
        const literal = ii;
        while (format[ii] != '%' and format[ii] != 0) ii += 1;
        if (ii > literal) out.put(format[literal..ii]);
        if (format[ii] == 0) return;
        ii += 1;

        // Flags. '-' left-justifies; '0' pads with zeroes unless '-'
        // is also given; '+' and ' ' prefix a sign; '#' keeps the 0x of
        // %x/%X and the decimal point of %f.
        var left = false;
        var zero_fill = false;
        var force_sign = false;
        var space_sign = false;
        var alt = false;
        while (true) : (ii += 1) {
            switch (format[ii]) {
                '-' => left = true,
                '0' => zero_fill = true,
                '+' => force_sign = true,
                ' ' => space_sign = true,
                '#' => alt = true,
                else => break,
            }
        }
        // A '*' width or precision comes from the next argument; a
        // negative width left-justifies and a negative precision is none.
        var width: usize = 0;
        if (format[ii] == '*') {
            const w: i32 = @bitCast(args[ai]);
            ai += 1;
            ii += 1;
            if (w < 0) left = true;
            width = @abs(w);
        }
        while (format[ii] >= '0' and format[ii] <= '9') : (ii += 1) width = appendDigit(width, @intCast(format[ii] - '0'));
        // A bare "." is precision 0, which C treats as a request for no
        // fractional digits.
        var precision: ?usize = null;
        if (format[ii] == '.') {
            ii += 1;
            var digits: usize = 0;
            var given = true;
            if (format[ii] == '*') {
                const p: i32 = @bitCast(args[ai]);
                ai += 1;
                ii += 1;
                given = p >= 0;
                digits = @max(p, 0);
            }
            while (format[ii] >= '0' and format[ii] <= '9') : (ii += 1) digits = appendDigit(digits, @intCast(format[ii] - '0'));
            if (given) precision = digits;
        }
        const length = parseLength(Char, format, &ii);
        if (format[ii] == 0) return;
        const c = std.math.cast(u8, format[ii]) orelse 0;
        var field: Field = .{ .width = width, .zero_fill = zero_fill, .left = left };
        switch (c) {
            '%' => out.put("%"),
            's', 'S', 'c', 'C' => {
                const wide = switch (length) {
                    .char, .short => false,
                    .long, .long_long => true,
                    .none => (Char == u16) == (c == 's' or c == 'c'),
                };
                const arg = args[ai];
                ai += 1;
                if (c == 'c' or c == 'C') {
                    if (wide) out.pad(field, "", 0, &[1]u16{@truncate(arg)}) else out.pad(field, "", 0, &[1]u8{@truncate(arg)});
                } else {
                    const limit = precision orelse std.math.maxInt(usize);
                    if (wide) out.pad(field, "", 0, guestText(u16, arg, limit)) else out.pad(field, "", 0, guestText(u8, arg, limit));
                }
            },
            'd', 'i', 'u', 'o', 'x', 'X', 'p' => {
                var bits: u64 = args[ai];
                ai += 1;
                if (length == .long_long) {
                    bits |= @as(u64, args[ai]) << 32;
                    ai += 1;
                }
                // Drop the bits above the argument's size, keeping its sign.
                const spare: u6 = switch (length) {
                    .char => 56,
                    .short => 48,
                    .none, .long => 32,
                    .long_long => 0,
                };
                bits <<= spare;
                const signed = c == 'd' or c == 'i';
                const negative = signed and bits >> 63 != 0;
                const magnitude: u64 = if (negative) @abs(@as(i64, @bitCast(bits)) >> spare) else bits >> spare;

                // A pointer prints as eight uppercase digits, as in the CRT.
                if (c == 'p') precision = 8;
                // C: a precision is the minimum digit count, turns the '0'
                // flag off, and at zero prints no digit for a zero value.
                if (precision != null) field.zero_fill = false;
                var nb: [22]u8 = undefined;
                const base: u8 = switch (c) {
                    'o' => 8,
                    'x', 'X', 'p' => 16,
                    else => 10,
                };
                const case: std.fmt.Case = if (c == 'x') .lower else .upper;
                const no_digits = precision == 0 and magnitude == 0;
                const text = nb[0..if (no_digits)
                    0
                else if (std.math.cast(u32, magnitude)) |small| // no 64-bit division on x86
                    std.fmt.printInt(&nb, small, base, case, .{})
                else
                    std.fmt.printInt(&nb, magnitude, base, case, .{})];
                // '#' gives a nonzero hex value its radix prefix, and raises
                // the octal precision so that the first digit is a zero.
                const prefix = if (signed)
                    signPrefix(negative, force_sign, space_sign)
                else if (!alt or base != 16 or magnitude == 0)
                    ""
                else if (c == 'x') "0x" else "0X";
                var zeros = (precision orelse 0) -| text.len;
                if (alt and c == 'o' and zeros == 0 and (no_digits or magnitude != 0)) zeros = 1;
                out.pad(field, prefix, zeros, text);
            },
            'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => {
                // Floating point: double is 8 bytes (2 x u32 on stack)
                const bits: u64 = (@as(u64, args[ai + 1]) << 32) | args[ai];
                ai += 2;
                const val: f64 = @bitCast(bits);
                const mag = @abs(val);
                const upper = std.ascii.isUpper(c);
                // A float with no precision prints six fractional digits,
                // and an explicit one (including ".0") prints exactly
                // that many, so "$%.0f" of 3.5 reads "4" and not "3.5".
                // The CRT caps it at 512. %a defaults to all its digits.
                const hex = c == 'a' or c == 'A';
                const prec: usize = @min(precision orelse @as(usize, if (hex) 13 else 6), 512);
                // Room for the 309 integer digits of a huge %f, the
                // precision and an exponent.
                var nb: [1200]u8 = undefined;
                // NaN and infinity have no C exponent form, so they pass
                // through spelled out, with the sign in the field and never
                // filled with zeroes.
                const finite = std.math.isFinite(val);
                if (!finite) field.zero_fill = false;
                const text: []const u8 = if (std.math.isNan(mag))
                    if (upper) "NAN" else "nan"
                else if (std.math.isInf(mag))
                    if (upper) "INF" else "inf"
                else switch (c) {
                    'f', 'F' => formatFixed(exactDecimal(mag), prec, alt, &nb),
                    'e', 'E' => formatSci(exactDecimal(mag), prec, upper, alt, &nb),
                    'a', 'A' => formatHexFloat(mag, prec, upper, alt, &nb),
                    else => formatGeneral(exactDecimal(mag), prec, upper, alt, &nb),
                };
                const sign = signPrefix(std.math.signbit(val), force_sign, space_sign);
                var prefix_buf: [3]u8 = undefined;
                const prefix = if (hex and finite)
                    std.mem.print(&prefix_buf, "{s}{s}", .{ sign, if (upper) "0X" else "0x" }) catch unreachable
                else
                    sign;
                out.pad(field, prefix, 0, text);
            },
            'n' => {
                if (args[ai] >= 0x10000) storeInteger(trace.addr(args[ai]), length, out.total);
                ai += 1;
            },
            'Z' => {
                if (length == .long)
                    out.pad(field, "", 0, countedText(u16, args[ai]))
                else
                    out.pad(field, "", 0, countedText(u8, args[ai]));
                ai += 1;
            },
            // An unsupported conversion still consumes its argument, or
            // every conversion after it reads one slot too early.
            else => ai += 1,
        }
    }
}

/// The printf result for `length` characters.
fn printedLength(length: usize) i32 {
    return std.math.cast(i32, length) orelse -1;
}

/// The variadic stub of `function`, whose last parameter is the address of the
/// variadic arguments. Every dispatcher passes that address itself; native x86
/// code calls the stub with the arguments on its stack.
pub fn Variadic(comptime function: anytype) type {
    const Params = @typeInfo(@TypeOf(function)).@"fn".param_types;
    return struct {
        pub const stub = if (!platform.is_x86) function else switch (Params.len) {
            2 => after1,
            3 => after2,
            4 => after3,
            else => unreachable,
        };
        fn after1(a: Params[0].?, ...) callconv(.c) i32 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return function(a, va_list_to_usize(ap));
        }
        fn after2(a: Params[0].?, b: Params[1].?, ...) callconv(.c) i32 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return function(a, b, va_list_to_usize(ap));
        }
        fn after3(a: Params[0].?, b: Params[1].?, c: Params[2].?, ...) callconv(.c) i32 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return function(a, b, c, va_list_to_usize(ap));
        }
    };
}

/// Implementation status: Fully implemented
pub const printf = Variadic(printfTo).stub;

fn printfTo(format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return printStream(u8, io.standardStream(1), "printf", format, ap);
}

/// Implementation status: Fully implemented
pub fn vprintf(format: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    return printfTo(format, @intFromPtr(ap));
}

/// Implementation status: Fully implemented
pub const fprintf = Variadic(fprintfTo).stub;

fn fprintfTo(stream: ?*anyopaque, format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return printStream(u8, stream, "fprintf", format, ap);
}

/// Implementation status: Fully implemented
pub fn vfprintf(stream: ?*anyopaque, format: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    return fprintfTo(stream, format, @intFromPtr(ap));
}

/// Writes wide text narrowed to the ANSI code page, as a text stream does.
/// Implementation status: Fully implemented
pub const fwprintf = Variadic(fwprintfTo).stub;

fn fwprintfTo(stream: ?*anyopaque, format: [*:0]const u16, ap: usize) callconv(.c) i32 {
    return printStream(u16, stream, "fwprintf", format, ap);
}

/// A stream over a 4 KiB buffer, or null and EBADF when it is not open.
fn streamOutput(stream: ?*anyopaque, buf: *[4096]u8) ?Output(u8) {
    const file = io.getFile(stream) orelse {
        state.setErrno(9); // EBADF
        return null;
    };
    return .{ .buf = buf, .cap = buf.len, .file = file };
}

fn printStream(comptime Char: type, stream: ?*anyopaque, comptime name: []const u8, format: [*:0]const Char, ap: usize) i32 {
    var buf: [4096]u8 = undefined;
    var out = streamOutput(stream, &buf) orelse return -1;
    formatInto(Char, &out, format, ap);
    return finishStream(&out, stream, name);
}

/// Writes what `out` still holds and returns the length printed, or -1 with
/// ferror() and errno set when a write failed.
fn finishStream(out: *Output(u8), stream: ?*anyopaque, comptime name: []const u8) i32 {
    out.flush();
    if (!out.failed) return printedLength(out.total);
    io.setStreamError(stream, name, error.WriteFailed);
    state.setErrno(5); // EIO
    return -1;
}

/// `_vsnprintf`: at most `max` characters with the terminator, and -1 when
/// the output did not fit; the truncated count would read as success.
/// Implementation status: Partially implemented
pub fn vsnprintf(out: [*]u8, max: usize, format: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    return printBounded(u8, out, max, format, @intFromPtr(ap));
}

/// Implementation status: Partially implemented
pub fn vsprintf(out: [*]u8, format: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    return sprintf_impl(out, format, @intFromPtr(ap));
}

/// The wide form of `vsnprintf`, counting UTF-16 units.
/// Implementation status: Partially implemented
pub fn vsnwprintf(out: [*]u16, max: usize, format: [*:0]const u16, ap: [*]const u32) callconv(.c) i32 {
    return printBounded(u16, out, max, format, @intFromPtr(ap));
}

fn printBounded(comptime Char: type, out: [*]Char, max: usize, format: [*:0]const Char, ap: usize) i32 {
    const len = formatBounded(Char, out, max, format, ap);
    return if (len > max -| 1) -1 else printedLength(len);
}

/// Implementation status: Partially implemented
pub const snprintf = Variadic(CountedTo(u8).print).stub;
/// Implementation status: Partially implemented
pub const snwprintf = Variadic(CountedTo(u16).print).stub;
/// Implementation status: Fully implemented
pub const sprintf = Variadic(sprintf_impl).stub;
/// Implementation status: Fully implemented
pub const swprintf = Variadic(swprintf_impl).stub;

// `max` is a count, not an address: the variadic registration path translates
// every usize fixed parameter, so it has to be typed u32 to survive intact.
fn CountedTo(comptime Char: type) type {
    return struct {
        fn print(out: [*]Char, max: u32, format: [*:0]const Char, ap: usize) callconv(.c) i32 {
            return printBounded(Char, out, max, format, ap);
        }
    };
}

/// Public, with its wide form, for the fuzz harness (`src/fuzz/wide_printf.zig`).
pub fn sprintf_impl(out: [*]u8, format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return printedLength(formatBounded(u8, out, unboundedRoom(u8, out) + 1, format, ap));
}

pub fn swprintf_impl(out: [*]u16, format: [*:0]const u16, ap: usize) callconv(.c) i32 {
    return printedLength(formatBounded(u16, out, unboundedRoom(u16, out) + 1, format, ap));
}

/// Writes a string and a newline to stdout, in one write when both fit the
/// buffer, so that a failure leaves no stray newline.
/// Implementation status: Fully implemented
pub fn puts(str: [*:0]const u8) callconv(.c) i32 {
    return putStream(io.standardStream(1), "puts", &.{ std.mem.span(str), "\n" });
}

/// Implementation status: Fully implemented
pub fn fputs(str: [*:0]const u8, stream: ?*anyopaque) callconv(.c) i32 {
    if (io.getFile(stream) == null) return -1;
    return putStream(stream, "fputs", &.{std.mem.span(str)});
}

fn putStream(stream: ?*anyopaque, comptime name: []const u8, parts: []const []const u8) i32 {
    var buf: [4096]u8 = undefined;
    var out = streamOutput(stream, &buf) orelse return -1;
    for (parts) |part| out.put(part);
    return @min(finishStream(&out, stream, name), 0);
}

/// Implementation status: Partially implemented
pub const sscanf = Variadic(sscanf_impl).stub;
/// Implementation status: Partially implemented
pub const swscanf = Variadic(swscanfFrom).stub;
/// Implementation status: Partially implemented
pub const fscanf = Variadic(fscanfFrom).stub;
/// Implementation status: Partially implemented
pub const scanf = Variadic(scanfFrom).stub;

/// Public for the fuzz harness (`src/fuzz/printf_fmt.zig`).
pub fn sscanf_impl(input: [*:0]const u8, format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    var source: TextSource(u8) = .{ .ptr = input };
    return scan(u8, &source, format, ap);
}

fn swscanfFrom(input: [*:0]const u16, format: [*:0]const u16, ap: usize) callconv(.c) i32 {
    var source: TextSource(u16) = .{ .ptr = input };
    return scan(u16, &source, format, ap);
}

fn fscanfFrom(stream: ?*anyopaque, format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    var source = io.StreamSource.open(stream) orelse return -1;
    return scan(u8, &source, format, ap);
}

fn scanfFrom(format: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return fscanfFrom(io.standardStream(0), format, ap);
}

/// The rest of a string under scan. `io.StreamSource` is its stream twin.
/// Scans lazily to NUL (or `limit`) so repeated `sscanf` calls over slices of
/// a large buffer stay O(consumed) instead of O(N^2) eager `strlen`.
fn TextSource(comptime Char: type) type {
    return struct {
        ptr: [*]const Char,
        limit: usize = std.math.maxInt(usize),
        known: usize = 0,
        hit_end: bool = false,
        taken: usize = 0,

        const Self = @This();

        /// The unit `ahead` places past the next one, or null past the end.
        fn at(self: *Self, ahead: usize) ?Char {
            if (ahead < self.known) return self.ptr[ahead];
            if (self.hit_end) return null;
            while (self.known <= ahead) {
                if (self.known == self.limit or self.ptr[self.known] == 0) {
                    self.hit_end = true;
                    return null;
                }
                self.known += 1;
            }
            return self.ptr[ahead];
        }

        fn skip(self: *Self, count: usize) void {
            self.ptr += count;
            self.limit -|= count;
            self.known -|= count;
            self.taken += count;
        }
    };
}

/// `source.at(ahead)` as a byte, or 0 at the end, past the field's `width` or
/// for a wide unit no number contains.
fn numberByte(source: anytype, ahead: usize, width: usize) u8 {
    if (ahead >= width) return 0;
    return std.math.cast(u8, source.at(ahead) orelse return 0) orelse 0;
}

/// Consumes one %d, %i, %u, %o, %x, %X or %p field of at most `width` units and
/// returns its low 32 or, with `long_long`, 64 bits; null, consuming nothing,
/// when no digit matches. %i takes base 16 from a `0x` prefix and base 8 from
/// a leading `0`. A magnitude out of range saturates at the signed limits for
/// %d and %i and the unsigned maximum otherwise; a leading `-` then negates
/// modulo 2^bits, as the CRT does for %u.
fn scanInteger(source: anytype, width: usize, specifier: u8, long_long: bool) ?u64 {
    var i: usize = 0;
    const sign = numberByte(source, 0, width);
    if (sign == '-' or sign == '+') i += 1;

    var base: u8 = switch (specifier) {
        'o' => 8,
        'x', 'X', 'p' => 16,
        else => 10,
    };
    if (numberByte(source, i, width) == '0' and (base == 16 or specifier == 'i')) {
        if (numberByte(source, i + 1, width) | 0x20 == 'x' and std.ascii.isHex(numberByte(source, i + 2, width))) {
            base = 16;
            i += 2;
        } else if (specifier == 'i') base = 8;
    }

    const digits_start = i;
    var val: u64 = 0;
    while (std.fmt.charToDigit(numberByte(source, i, width), base) catch null) |digit| : (i += 1) {
        val = val *| base +| digit;
    }
    if (i == digits_start) return null;
    source.skip(i);

    const unsigned_max: u64 = if (long_long) std.math.maxInt(u64) else std.math.maxInt(u32);
    const negative = sign == '-';
    // LONG_MIN's magnitude is one past LONG_MAX: "-2147483648" is no overflow.
    val = @min(val, if (specifier == 'd' or specifier == 'i') (unsigned_max >> 1) + @intFromBool(negative) else unsigned_max);
    return if (negative) 0 -% val else val;
}

/// Consumes one floating-point field of at most `width` units by strtod's
/// longest-prefix rule. Overflow yields an infinity, as in C.
fn scanFloat(source: anytype, width: usize) ?f64 {
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) : (len += 1) {
        const c = numberByte(source, len, width);
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '+' and c != '-') break;
        buf[len] = c;
    }
    const scanned = string.scanFloatPrefix(f64, buf[0..len], 0) orelse return null;
    source.skip(scanned.end);
    return scanned.value;
}

/// Whether the scan set between a %[ and its ] names `unit`. `a-z` is a range
/// whichever end comes first; a '-' at either end is itself.
fn inScanSet(comptime Char: type, set: []const Char, unit: Char) bool {
    var i: usize = 0;
    while (i < set.len) : (i += 1) {
        const first = set[i];
        if (i + 2 < set.len and set[i + 1] == '-') {
            i += 2;
            if (unit >= @min(first, set[i]) and unit <= @max(first, set[i])) return true;
        } else if (unit == first) return true;
    }
    return false;
}

fn isScanSpace(unit: anytype) bool {
    return unit == ' ' or (unit >= '\t' and unit <= '\r');
}

/// The scanf family over a source of `Char`s, the unit of the format as well:
/// text conversions without a length modifier store `Char`s and %S and %C the
/// other width. Returns the fields stored, or EOF when the input ends before
/// the first conversion completes.
fn scan(comptime Char: type, source: anytype, format: [*:0]const Char, ap: usize) i32 {
    // ap is a HOST pointer (variadic stubs receive it via addBuiltinExportComptimeVA).
    // Do NOT run it through trace.addr: a second translation turns it into
    // garbage on WASM, corrupting the parsed output pointers.
    const args = @as([*]const u32, @ptrFromInt(ap));
    var arg_idx: usize = 0;
    var i: usize = 0;
    var stored: i32 = 0;
    var converted = false;

    const input_ended = while (format[i] != 0) {
        if (isScanSpace(format[i])) {
            while (isScanSpace(source.at(0) orelse 0)) source.skip(1);
            i += 1;
            continue;
        }
        if (format[i] != '%' or format[i + 1] == '%') {
            const unit = source.at(0) orelse break true;
            if (unit != format[i]) break false;
            source.skip(1);
            i += if (format[i] == '%') 2 else 1;
            continue;
        }
        i += 1;
        const suppress = format[i] == '*';
        if (suppress) i += 1;
        var width: usize = 0;
        while (format[i] >= '0' and format[i] <= '9') : (i += 1) width = appendDigit(width, @intCast(format[i] - '0'));
        const length = parseLength(Char, format, &i);
        const specifier = std.math.cast(u8, format[i]) orelse 0;
        if (specifier == 0) break false;
        const single = specifier == 'c' or specifier == 'C';
        if (width == 0) width = if (single) 1 else std.math.maxInt(usize);
        i += 1;

        var set: []const Char = &.{};
        const negated = specifier == '[' and format[i] == '^';
        if (specifier == '[') {
            if (negated) i += 1;
            const start = i;
            // A ']' right after the opening belongs to the set.
            if (format[i] == ']') i += 1;
            while (format[i] != ']' and format[i] != 0) i += 1;
            if (format[i] == 0) break false;
            set = format[start..i];
            i += 1;
        }

        const out: ?usize = if (suppress or args[arg_idx] == 0) null else trace.addr(args[arg_idx]);
        if (!suppress) arg_idx += 1;

        if (specifier == 'n') {
            if (out) |dest| storeInteger(dest, length, source.taken);
            continue;
        }
        if (!single and specifier != '[') while (isScanSpace(source.at(0) orelse 0)) source.skip(1);
        if (source.at(0) == null) break true;

        switch (specifier) {
            'd', 'i', 'u', 'o', 'x', 'X', 'p' => {
                const bits = scanInteger(source, width, specifier, length == .long_long) orelse break false;
                if (out) |dest| storeInteger(dest, length, bits);
            },
            'f', 'e', 'g', 'a', 'F', 'E', 'G', 'A' => {
                const value = scanFloat(source, width) orelse break false;
                // l, and the 64-bit modifiers, widen the target to double.
                if (out) |dest| if (length == .long or length == .long_long)
                    storeInteger(dest, .long_long, @bitCast(value))
                else
                    storeInteger(dest, .none, @as(u32, @bitCast(@as(f32, @floatCast(value)))));
            },
            's', 'S', 'c', 'C', '[' => {
                const wide = switch (length) {
                    .char, .short => false,
                    .long, .long_long => true,
                    .none => (Char == u16) == (specifier != 'S' and specifier != 'C'),
                };
                var len: usize = 0;
                while (len < width) : (len += 1) {
                    const unit = source.at(0) orelse break;
                    if (specifier == '[') {
                        if (inScanSet(Char, set, unit) == negated) break;
                    } else if (!single and isScanSpace(unit)) break;
                    source.skip(1);
                    if (out) |dest| storeUnit(dest, len, wide, unit);
                }
                if (len == 0) break false;
                if (out) |dest| if (!single) storeUnit(dest, len, wide, @as(Char, 0));
            },
            else => {
                if (trace.enable_tracing) trace.print("  -> unhandled sscanf format '{c}'!\n", .{specifier});
                break false;
            },
        }
        converted = true;
        if (out != null) stored += 1;
    } else false;

    if (trace.enable_tracing) trace.print("MSVCRT: scanf stored {d} fields\n", .{stored});
    return if (input_ended and !converted) -1 else stored;
}

/// Stores `unit` as character `index` of the text at host address `out`,
/// converting through CP1252 when the widths differ.
fn storeUnit(out: usize, index: usize, wide: bool, unit: anytype) void {
    if (wide) {
        const dest: [*]align(1) u16 = @ptrFromInt(out);
        dest[index] = if (@TypeOf(unit) == u8) @intCast(ansi.byteToCodepoint(unit)) else unit;
    } else {
        const dest: [*]u8 = @ptrFromInt(out);
        dest[index] = if (@TypeOf(unit) == u8) unit else ansi.codepointToByte(unit) orelse ansi.default_char;
    }
}

/// UCRT common vfprintf wrapper.
/// Implementation status: Fully implemented
pub fn stdio_common_vfprintf(_: u64, stream: ?*anyopaque, fmt: [*:0]const u8, _: usize, ap: [*]const u32) callconv(.c) i32 {
    return vfprintf(stream, fmt, ap);
}

/// UCRT common vsprintf wrapper. `snprintf` sets option bit 1
/// (_CRT_INTERNAL_PRINTF_STANDARD_SNPRINTF_BEHAVIOR) for C's result, the
/// length the whole output needs; a null buffer asks for it too.
pub fn stdio_common_vsprintf(options: u64, out: ?[*]u8, buf_size: usize, format: [*:0]const u8, _: usize, ap: [*]const u32) callconv(.c) i32 {
    const buf = out orelse return printedLength(formatBounded(u8, undefined, 0, format, @intFromPtr(ap)));
    if (options & 2 != 0) return printedLength(formatBounded(u8, buf, buf_size, format, @intFromPtr(ap)));
    return vsnprintf(buf, buf_size, format, ap);
}

/// UCRT common vfscanf wrapper.
/// Implementation status: Partially implemented
pub fn stdio_common_vfscanf(_: u64, stream: ?*anyopaque, fmt: [*:0]const u8, _: usize, ap: [*]const u32) callconv(.c) i32 {
    return fscanfFrom(stream, fmt, @intFromPtr(ap));
}

/// UCRT common vsscanf wrapper. The input ends at `buf_size` units even
/// without a terminator.
/// Implementation status: Partially implemented
pub fn stdio_common_vsscanf(_: u64, input: [*]const u8, buf_size: usize, fmt: [*:0]const u8, _: usize, ap: [*]const u32) callconv(.c) i32 {
    var source: TextSource(u8) = .{ .ptr = input, .limit = buf_size };
    return scan(u8, &source, fmt, @intFromPtr(ap));
}

// Tests

const testing = std.testing;

test "vsnprintf rounds to the requested precision and survives a huge width" {
    // A double reaches the formatter as two 32-bit halves, low word first.
    const doubleArg = struct {
        fn of(v: f64) [2]u32 {
            const bits: u64 = @bitCast(v);
            return .{ @truncate(bits), @truncate(bits >> 32) };
        }
    }.of;

    var buf: [64]u8 = undefined;
    // A truncated conversion stops at the terminator: bytes past it are
    // not format text, so a garbage-filled tail cannot leak into output.
    var tail_fmt: [16]u8 = @splat(0x41);
    @memcpy(tail_fmt[0..3], "%99");
    tail_fmt[3] = 0;
    const tail: [*:0]const u8 = @ptrCast(&tail_fmt);
    var tail_args = [_]u32{7};
    try testing.expectEqual(@as(usize, 0), x86_vsnprintf(&buf, 64, tail, @intFromPtr(&tail_args)));

    var args = doubleArg(3.5);
    try testing.expectEqualStrings("4", buf[0..x86_vsnprintf(&buf, 64, "%.0f", @intFromPtr(&args))]);

    args = doubleArg(3.14159);
    try testing.expectEqualStrings("3.14", buf[0..x86_vsnprintf(&buf, 64, "%.2f", @intFromPtr(&args))]);
    try testing.expectEqualStrings("3.141590", buf[0..x86_vsnprintf(&buf, 64, "%f", @intFromPtr(&args))]);

    // A width longer than usize can hold saturates instead of trapping; the
    // padding loop still stops at the buffer. The padding goes out first and
    // never fits alongside the digits, so the buffer comes back full of
    // spaces with the number cut off after it.
    var int_args = [_]u32{std.math.maxInt(i32)};
    try testing.expectEqual(@as(usize, 63), x86_vsnprintf(&buf, 64, "%99999999999d", @intFromPtr(&int_args)));
    // The count alone would pass with a missing terminator or with the
    // saturation dropped, so pin both.
    try testing.expectEqual(@as(u8, 0), buf[63]);
    for (buf[0..63]) |pad| try testing.expectEqual(@as(u8, ' '), pad);

    // A width that does fit keeps the digits after the padding, and "%0"
    // moves the padding to the left of them.
    try testing.expectEqualStrings("      2147483647", buf[0..x86_vsnprintf(&buf, 64, "%16d", @intFromPtr(&int_args))]);
    try testing.expectEqualStrings("0000002147483647", buf[0..x86_vsnprintf(&buf, 64, "%016d", @intFromPtr(&int_args))]);
}

test "vsnprintf honours flags, signs, and the exponent conversions" {
    const doubleArg = struct {
        fn of(v: f64) [2]u32 {
            const bits: u64 = @bitCast(v);
            return .{ @truncate(bits), @truncate(bits >> 32) };
        }
    }.of;

    var buf: [64]u8 = undefined;
    var int_args = [_]u32{ @bitCast(@as(i32, -42)), 255 };
    try testing.expectEqualStrings("-42     ", buf[0..x86_vsnprintf(&buf, 64, "%-8d", @intFromPtr(&int_args))]);
    try testing.expectEqualStrings("     -42", buf[0..x86_vsnprintf(&buf, 64, "%8d", @intFromPtr(&int_args))]);
    try testing.expectEqualStrings("-0000042", buf[0..x86_vsnprintf(&buf, 64, "%08d", @intFromPtr(&int_args))]);
    var pos_args = [_]u32{42};
    try testing.expectEqualStrings("      42", buf[0..x86_vsnprintf(&buf, 64, "%+8u", @intFromPtr(&pos_args))]);
    try testing.expectEqualStrings("+42", buf[0..x86_vsnprintf(&buf, 64, "%+d", @intFromPtr(&pos_args))]);
    var hex_args = [_]u32{255};
    try testing.expectEqualStrings("    0xff", buf[0..x86_vsnprintf(&buf, 64, "%#8x", @intFromPtr(&hex_args))]);

    // A width applies to every float conversion.
    var fargs = doubleArg(3.14);
    try testing.expectEqualStrings("    3.14", buf[0..x86_vsnprintf(&buf, 64, "%8.2f", @intFromPtr(&fargs))]);
    try testing.expectEqualStrings("0003.140", buf[0..x86_vsnprintf(&buf, 64, "%08.3f", @intFromPtr(&fargs))]);
    fargs = doubleArg(-3.14);
    try testing.expectEqualStrings("-0003.14", buf[0..x86_vsnprintf(&buf, 64, "%08.2f", @intFromPtr(&fargs))]);
    try testing.expectEqualStrings("  -3.14", buf[0..x86_vsnprintf(&buf, 64, "%7.2f", @intFromPtr(&fargs))]);

    fargs = doubleArg(1234.5);
    try testing.expectEqualStrings("1.234500e+03", buf[0..x86_vsnprintf(&buf, 64, "%e", @intFromPtr(&fargs))]);
    try testing.expectEqualStrings("1.23E+03", buf[0..x86_vsnprintf(&buf, 64, "%.2E", @intFromPtr(&fargs))]);
    try testing.expectEqualStrings("1234.5", buf[0..x86_vsnprintf(&buf, 64, "%g", @intFromPtr(&fargs))]);
    fargs = doubleArg(0.00012345);
    try testing.expectEqualStrings("0.00012345", buf[0..x86_vsnprintf(&buf, 64, "%g", @intFromPtr(&fargs))]);
    fargs = doubleArg(0.000012345);
    try testing.expectEqualStrings("1.2345e-05", buf[0..x86_vsnprintf(&buf, 64, "%g", @intFromPtr(&fargs))]);

    // An unsupported conversion still takes its argument, so the one after
    // it prints its own value instead of the abandoned one.
    var mixed = [_]u32{ 7, 5 };
    try testing.expectEqualStrings(" 5", buf[0..x86_vsnprintf(&buf, 64, "%y %d", @intFromPtr(&mixed))]);

    // %e always carries an exponent, with a sign and at least two digits.
    var args = doubleArg(12345.0);
    try testing.expectEqualStrings("1.234500e+04", buf[0..x86_vsnprintf(&buf, 64, "%e", @intFromPtr(&args))]);
    try testing.expectEqualStrings("1.234500E+04", buf[0..x86_vsnprintf(&buf, 64, "%E", @intFromPtr(&args))]);

    args = doubleArg(0.000012345);
    try testing.expectEqualStrings("1.234500e-05", buf[0..x86_vsnprintf(&buf, 64, "%e", @intFromPtr(&args))]);

    // %g picks fixed-point for an exponent inside [-4, precision) and drops
    // trailing fractional zeros.
    args = doubleArg(1234.5);
    try testing.expectEqualStrings("1234.5", buf[0..x86_vsnprintf(&buf, 64, "%g", @intFromPtr(&args))]);
    try testing.expectEqualStrings("1.23e+03", buf[0..x86_vsnprintf(&buf, 64, "%.3g", @intFromPtr(&args))]);
    args = doubleArg(12345.0);
    try testing.expectEqualStrings("1.23e+04", buf[0..x86_vsnprintf(&buf, 64, "%.3g", @intFromPtr(&args))]);
    try testing.expectEqualStrings("1.23E+04", buf[0..x86_vsnprintf(&buf, 64, "%.3G", @intFromPtr(&args))]);

    // A zero has no exponent, so %g keeps it in plain fixed-point.
    args = doubleArg(0.0);
    try testing.expectEqualStrings("0", buf[0..x86_vsnprintf(&buf, 64, "%g", @intFromPtr(&args))]);

    // The float branch pads to the field width, like the integer branches.
    args = doubleArg(3.14159);
    try testing.expectEqualStrings("      3.14", buf[0..x86_vsnprintf(&buf, 64, "%10.2f", @intFromPtr(&args))]);
}

test "vsnprintf takes * width and precision from the arguments" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    // A guest string lives below 4 GiB, so the argument slot can hold it.
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    @memcpy(page[0..7], "55 8BEC");
    page[7] = 0;
    const str: u32 = @intCast(@intFromPtr(page.ptr));

    // DUMPBIN /DISASM pads the byte column with "%-*s %s".
    var cols = [_]u32{ 6, str, str };
    try testing.expectEqualStrings("55 8BEC 55 8BEC", buf[0..x86_vsnprintf(&buf, 64, "%-*s %s", @intFromPtr(&cols))]);
    cols[0] = 9;
    try testing.expectEqualStrings("55 8BEC   55 8BEC", buf[0..x86_vsnprintf(&buf, 64, "%-*s %s", @intFromPtr(&cols))]);
    // A negative * width left-justifies; "%.*s" cuts the string.
    var neg = [_]u32{ @bitCast(@as(i32, -4)), 7 };
    try testing.expectEqualStrings("7   |", buf[0..x86_vsnprintf(&buf, 64, "%*d|", @intFromPtr(&neg))]);
    var cut = [_]u32{ 2, str };
    try testing.expectEqualStrings("55:", buf[0..x86_vsnprintf(&buf, 64, "%.*s:", @intFromPtr(&cut))]);
    // "%*c" indents by the width.
    var indent = [_]u32{ 3, ' ', str };
    try testing.expectEqualStrings("   55 8BEC", buf[0..x86_vsnprintf(&buf, 64, "%*c%s", @intFromPtr(&indent))]);
}

test "swscanf reads input of any length and keeps text outside CP1252" {
    if (comptime !platform.host_pointers_fit_u32 or !platform.is_native) return error.SkipZigTest;
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    var input: [5000:0]u16 = @splat('x');
    input[4999] = 0x4F60;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    try testing.expectEqual(1, swscanfFrom(&input, wide("%*4999s%s"), @intFromPtr(&base)));
    try testing.expectEqualSlices(u8, &.{ 0x60, 0x4F, 0, 0 }, page[0..4]);
}

test "sscanf integer conversions honour length modifiers and %i base prefixes" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    // Output pointers travel as 32-bit guest addresses, so they must lie
    // below 4 GiB on an x86_64 test host.
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    const word = struct {
        fn at(p: []align(4096) u8, off: usize) u32 {
            return std.mem.readInt(u32, p[off..][0..4], .little);
        }
    }.at;

    // LINK /VERSION:0.0 reads each part with "%li".
    @memset(page, 0xEE);
    var args = [_]u32{ base, base + 8 };
    try testing.expectEqual(@as(i32, 2), sscanf_impl("1.25", "%li.%li", @intFromPtr(&args)));
    try testing.expectEqual(@as(u32, 1), word(page, 0));
    try testing.expectEqual(@as(u32, 25), word(page, 8));
    try testing.expectEqual(@as(u32, 0xEEEEEEEE), word(page, 4));

    // %i takes its base from the prefix; %hd stores 16 bits and leaves the rest.
    @memset(page, 0xEE);
    var args3 = [_]u32{ base, base + 4, base + 8, base + 12 };
    try testing.expectEqual(@as(i32, 4), sscanf_impl("0x1F 017 -9 -2", "%i %i %i %hd", @intFromPtr(&args3)));
    try testing.expectEqual(@as(u32, 31), word(page, 0));
    try testing.expectEqual(@as(u32, 15), word(page, 4));
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -9))), word(page, 8));
    try testing.expectEqual(@as(u32, 0xEEEEFFFE), word(page, 12));

    // Exact LONG_MIN: magnitude 2^31 negated is 0x80000000, not -1 past it.
    @memset(page, 0xEE);
    var args_min = [_]u32{ base, base + 4 };
    try testing.expectEqual(@as(i32, 2), sscanf_impl("-2147483648 -2147483649", "%d %d", @intFromPtr(&args_min)));
    try testing.expectEqual(@as(u32, 0x8000_0000), word(page, 0));
    try testing.expectEqual(@as(u32, 0x8000_0000), word(page, 4));

    // %I64u and %llx store 64 bits; %o reads octal; %u reads unsigned.
    @memset(page, 0xEE);
    var args64 = [_]u32{ base, base + 8, base + 16, base + 20 };
    try testing.expectEqual(@as(i32, 4), sscanf_impl("4294967296 ff 755 4000000000", "%I64u %llx %o %u", @intFromPtr(&args64)));
    try testing.expectEqual(@as(u64, 1 << 32), std.mem.readInt(u64, page[0..8], .little));
    try testing.expectEqual(@as(u64, 0xff), std.mem.readInt(u64, page[8..16], .little));
    try testing.expectEqual(@as(u32, 0o755), word(page, 16));
    try testing.expectEqual(@as(u32, 4000000000), word(page, 20));
}

test "sscanf float conversions honour %f/%lf and strtod prefix rules" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    // %f stores a float, %lf a double, %e/%g share the same scan; a
    // dangling exponent ("1e") converts 1 leaving 'e' unread, and an
    // overflowing exponent yields HUGE_VAL rather than failing.
    @memset(page, 0xEE);
    var fargs = [_]u32{ base, base + 8, base + 16 };
    try testing.expectEqual(@as(i32, 3), sscanf_impl("3.5 -2.5e2 1.25", "%f %lf %g", @intFromPtr(&fargs)));
    try testing.expectEqual(@as(f32, 3.5), @as(f32, @bitCast(std.mem.readInt(u32, page[0..4], .little))));
    try testing.expectEqual(@as(f64, -250.0), @as(f64, @bitCast(std.mem.readInt(u64, page[8..16], .little))));
    try testing.expectEqual(@as(f32, 1.25), @as(f32, @bitCast(std.mem.readInt(u32, page[16..20], .little))));
    @memset(page, 0xEE);
    var eargs = [_]u32{base};
    try testing.expectEqual(@as(i32, 1), sscanf_impl("1e", "%lf", @intFromPtr(&eargs)));
    try testing.expectEqual(@as(f64, 1.0), @as(f64, @bitCast(std.mem.readInt(u64, page[0..8], .little))));
    @memset(page, 0xEE);
    try testing.expectEqual(@as(i32, 1), sscanf_impl("1e9999", "%lf", @intFromPtr(&eargs)));
    try testing.expect(std.math.isPositiveInf(@as(f64, @bitCast(std.mem.readInt(u64, page[0..8], .little)))));
    @memset(page, 0xEE);
    try testing.expectEqual(@as(i32, 0), sscanf_impl("abc", "%lf", @intFromPtr(&eargs)));
    try testing.expectEqual(@as(u8, 0xEE), page[0]);
    // Hex float via %a.
    @memset(page, 0xEE);
    try testing.expectEqual(@as(i32, 1), sscanf_impl("0x1.8p1", "%lf", @intFromPtr(&eargs)));
    try testing.expectEqual(@as(f64, 3.0), @as(f64, @bitCast(std.mem.readInt(u64, page[0..8], .little))));
}

test "vsnprintf float conversions round the exact binary value, ties to even" {
    var buf: [1200]u8 = undefined;
    const check = struct {
        fn run(out_buf: []u8, fmt: [*:0]const u8, v: f64) []u8 {
            const bits: u64 = @bitCast(v);
            var a = [_]u32{ @truncate(bits), @truncate(bits >> 32) };
            return out_buf[0..x86_vsnprintf(out_buf.ptr, out_buf.len, fmt, @intFromPtr(&a))];
        }
    }.run;
    // Exact ties go to the even neighbour, as C printf does; Zig's
    // shortest-repr formatting breaks them away from zero.
    try std.testing.expectEqualStrings("0", check(&buf, "%.0f", 0.5));
    try std.testing.expectEqualStrings("2", check(&buf, "%.0f", 1.5));
    try std.testing.expectEqualStrings("2", check(&buf, "%.0f", 2.5));
    try std.testing.expectEqualStrings("4", check(&buf, "%.0f", 3.5));
    try std.testing.expectEqualStrings("4", check(&buf, "%.0f", 4.5));
    try std.testing.expectEqualStrings("0.12", check(&buf, "%.2f", 0.125));
    try std.testing.expectEqualStrings("0.38", check(&buf, "%.2f", 0.375));
    // The exact binary value, not the shortest repr: 2.675 is stored below
    // the decimal, 0.1 is stored above it.
    try std.testing.expectEqualStrings("2.67", check(&buf, "%.2f", 2.675));
    try std.testing.expectEqualStrings("1.00", check(&buf, "%.2f", 1.005));
    try std.testing.expectEqualStrings("0.10000000000000000555", check(&buf, "%.20f", 0.1));
    try std.testing.expectEqualStrings("2e+00", check(&buf, "%.0e", 2.5));
    try std.testing.expectEqualStrings("4e+00", check(&buf, "%.0e", 3.5));
    try std.testing.expectEqualStrings("0.000000e+00", check(&buf, "%e", 0.0));
    // %g picks its form from the exponent after rounding: 999.9 at three
    // significant digits rounds to 1000, which belongs in exponent form.
    try std.testing.expectEqualStrings("1e+03", check(&buf, "%.3g", 999.9));
    try std.testing.expectEqualStrings("100", check(&buf, "%.3g", 99.99));
    // The '#' point rule survives the exact path.
    try std.testing.expectEqualStrings("2.", check(&buf, "%#.0f", 2.5));
    try std.testing.expectEqualStrings("0.e+00", check(&buf, "%#.0e", 0.0));
}

test "vsnprintf integer sizes, precision, radix and fill follow C" {
    var buf: [64]u8 = undefined;
    const minus_two = [_]u32{ 0xFFFF_FFFE, 0xFFFF_FFFF, 7 };
    const big = [_]u32{ 0x89AB_CDEF, 0x0123_4567, 7 };
    const small = [_]u32{ 42, 7 };
    const minus = [_]u32{ @bitCast(@as(i32, -42)), 7 };
    const zero = [_]u32{ 0, 7 };
    const narrow = [_]u32{ 0x0001_FFFE, 7 };
    const cases = [_]struct { [*:0]const u8, []const u32, []const u8 }{
        // A 64-bit argument takes two slots, and the next one follows it.
        .{ "%I64d %d", &minus_two, "-2 7" },
        .{ "%lld %d", &minus_two, "-2 7" },
        .{ "%I64u %d", &minus_two, "18446744073709551614 7" },
        .{ "%I64x %d", &big, "123456789abcdef 7" },
        .{ "%llX %d", &big, "123456789ABCDEF 7" },
        .{ "%I32d %d", &small, "42 7" },
        .{ "%hd %d", &narrow, "-2 7" },
        .{ "%hu %d", &narrow, "65534 7" },
        .{ "%hhx %d", &narrow, "fe 7" },
        .{ "%.5d", &small, "00042" },
        .{ "%.5d", &minus, "-00042" },
        .{ "%8.5d|", &minus, "  -00042|" },
        .{ "%-8.5d|", &minus, "-00042  |" },
        .{ "%08.3d", &small, "     042" },
        .{ "%.0d|", &zero, "|" },
        .{ "%d", &zero, "0" },
        .{ "%.4x", &small, "002a" },
        .{ "%o", &small, "52" },
        .{ "%#o", &small, "052" },
        .{ "%#o", &zero, "0" },
        .{ "%#.0o", &zero, "0" },
        .{ "%#08x", &small, "0x00002a" },
        .{ "%#.4X", &small, "0X002A" },
        .{ "%#x", &zero, "0" },
        // '0' does nothing once '-' left-justifies, and '+' and ' ' apply to
        // signed conversions only.
        .{ "%-05d|", &small, "42   |" },
        .{ "%+u", &small, "42" },
        .{ "% u", &small, "42" },
        .{ "% d", &small, " 42" },
        // The CRT prints a pointer as eight uppercase digits.
        .{ "%p", &small, "0000002A" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[2], buf[0..x86_vsnprintf(&buf, 64, case[0], @intFromPtr(case[1].ptr))]);
    }

    const inf: [2]u32 = @bitCast(-std.math.inf(f64));
    try testing.expectEqualStrings("    -inf", buf[0..x86_vsnprintf(&buf, 64, "%08f", @intFromPtr(&inf))]);
    try testing.expectEqualStrings("-INF", buf[0..x86_vsnprintf(&buf, 64, "%G", @intFromPtr(&inf))]);
}

test "printf text conversions pick narrow or wide text as MSVC documents" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const page = try platform.mmap(null, 3 * 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    @memset(page, 0);
    @memcpy(page[0..4], "caf\xe9");
    const wide_text = std.unicode.utf8ToUtf16LeStringLiteral("p\u{20ac}x\u{4f60}");
    @memcpy(page[64..][0..8], std.mem.sliceAsBytes(wide_text));
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    var args = [_]u32{ base, base + 64 };

    var buf: [8192]u8 = undefined;
    try testing.expectEqualStrings("caf\xe9 p\x80x?", buf[0..x86_vsnprintf(&buf, 64, "%s %S", @intFromPtr(&args))]);
    try testing.expectEqualStrings("caf\xe9 p\x80x?", buf[0..x86_vsnprintf(&buf, 64, "%hs %ls", @intFromPtr(&args))]);
    var wbuf: [64]u16 = undefined;
    const want = std.unicode.utf8ToUtf16LeStringLiteral("caf\u{e9} p\u{20ac}x\u{4f60}");
    const wide_native = std.unicode.utf8ToUtf16LeStringLiteral("%S %s");
    const wide_sized = std.unicode.utf8ToUtf16LeStringLiteral("%hs %ls");
    try testing.expectEqualSlices(u16, want, wbuf[0..@intCast(swprintf_impl(&wbuf, wide_native, @intFromPtr(&args)))]);
    try testing.expectEqualSlices(u16, want, wbuf[0..@intCast(vsnwprintf(&wbuf, 64, wide_sized, &args))]);
    // Text of the format itself passes through, CP1252 or not.
    const literal = std.unicode.utf8ToUtf16LeStringLiteral("\u{20ac}\u{4f60}");
    try testing.expectEqualSlices(u16, literal, wbuf[0..@intCast(swprintf_impl(&wbuf, literal, @intFromPtr(&args)))]);

    var chars = [_]u32{ 0x20AC, 0x80 };
    try testing.expectEqualStrings("\x80\x80", buf[0..x86_vsnprintf(&buf, 64, "%C%c", @intFromPtr(&chars))]);
    const wide_chars = std.unicode.utf8ToUtf16LeStringLiteral("%c%C");
    try testing.expectEqualSlices(u16, &.{ 0x20AC, 0x20AC }, wbuf[0..@intCast(swprintf_impl(&wbuf, wide_chars, @intFromPtr(&chars)))]);

    var none = [_]u32{ 0, 0 };
    try testing.expectEqualStrings("(null) (nu", buf[0..x86_vsnprintf(&buf, 64, "%s %.3s", @intFromPtr(&none))]);

    // A string longer than 4096 bytes prints whole.
    @memset(page[4096..][0..5000], 'z');
    var long = [_]u32{base + 4096};
    try testing.expectEqual(@as(usize, 5000), x86_vsnprintf(&buf, buf.len, "%s", @intFromPtr(&long)));
    // A precision bounds the read: this text ends at the mapping, unterminated.
    @memset(page[3 * 4096 - 4 ..], 'e');
    var edge = [_]u32{base + 3 * 4096 - 4};
    try testing.expectEqualStrings("eeee", buf[0..x86_vsnprintf(&buf, 64, "%.4s", @intFromPtr(&edge))]);
}

test "printf to a string stores output of any length" {
    var narrow: [10002]u8 = undefined;
    var wide: [10002]u16 = undefined;
    const wide_format = std.unicode.utf8ToUtf16LeStringLiteral("%*d");
    for ([_]u32{ 4095, 4096, 10000 }) |len| {
        const args = [_]u32{ len, 7 };
        const want: i32 = @intCast(len);
        inline for (.{ u8, u16 }, .{ &narrow, &wide }, .{ "%*d", wide_format }) |Char, buf, format| {
            // sprintf, then _snprintf with room for all and for one less.
            for ([_]?usize{ null, len + 1, len }) |max| {
                @memset(buf, 'x');
                const returned = if (max) |m| printBounded(Char, buf, m, format, @intFromPtr(&args)) else if (Char == u8)
                    sprintf_impl(buf, format, @intFromPtr(&args))
                else
                    swprintf_impl(buf, format, @intFromPtr(&args));
                const fits = max == null or max.? > len;
                const stored = if (fits) len else len - 1;
                try testing.expectEqual(if (fits) want else -1, returned);
                try testing.expect(std.mem.allEqual(Char, buf[0 .. len - 1], ' '));
                if (fits) try testing.expectEqual('7', buf[len - 1]);
                try testing.expectEqual(0, buf[stored]);
                try testing.expectEqual('x', buf[stored + 1]);
            }
        }
    }
}

test "sprintf appends to the string it prints from" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    const old = "a prefix longer than one vector register, 0123456789";
    const args = [_]u32{ base, 7 };
    @memcpy(page[0..old.len], old);
    page[old.len] = 0;
    try testing.expectEqual(old.len + 5, @as(usize, @intCast(sprintf_impl(page.ptr, "%s, %dx", @intFromPtr(&args)))) + 1);
    try testing.expectEqualStrings(old ++ ", 7x", std.mem.sliceTo(page, 0));

    const wide: []u16 = @ptrCast(page);
    const wide_old = std.unicode.utf8ToUtf16LeStringLiteral(old);
    @memcpy(wide[0..old.len], wide_old);
    wide[old.len] = 0;
    _ = swprintf_impl(wide.ptr, std.unicode.utf8ToUtf16LeStringLiteral("%s, %dx"), @intFromPtr(&args));
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(old ++ ", 7x"), std.mem.sliceTo(wide, 0));
}

test "sprintf stops a runaway width at the end of guest memory" {
    const saved = x86_memory.guest_memory;
    defer x86_memory.guest_memory = saved;
    var bytes: [64]u8 = @splat('x');
    var memory: x86_memory.GuestMemory = .{ .base = bytes[0..48], .base_addr = 0x10000 };
    x86_memory.guest_memory = &memory;
    const args = [_]u32{7};
    try testing.expectEqual(2000000000, sprintf_impl(bytes[8..], "%2000000000d", @intFromPtr(&args)));
    try testing.expect(std.mem.allEqual(u8, bytes[8..47], ' '));
    try testing.expectEqualStrings("\x00x", bytes[47..49]);
}

test "UCRT snprintf reports the length the whole output needs" {
    const args = [_]u32{12345};
    var out: [4]u8 = undefined;
    try testing.expectEqual(@as(i32, 5), stdio_common_vsprintf(2, &out, out.len, "%d", 0, &args));
    try testing.expectEqualStrings("123", std.mem.sliceTo(&out, 0));
    try testing.expectEqual(@as(i32, 5), stdio_common_vsprintf(2, null, 0, "%d", 0, &args));
    try testing.expectEqual(@as(i32, -1), stdio_common_vsprintf(0, &out, out.len, "%d", 0, &args));
    // _snprintf: a count of zero holds nothing, so any output is an overflow.
    try testing.expectEqual(@as(i32, -1), vsnprintf(&out, 0, "%d", &args));
    try testing.expectEqual(@as(i32, 0), vsnprintf(&out, 0, "", &args));
}

test "vsnprintf %f rounds up when every kept digit is zero" {
    var buf: [64]u8 = undefined;
    // Each expected string is glibc's; MSVC agrees except on exact ties.
    const cases = [_]struct { [*:0]const u8, f64, []const u8 }{
        .{ "%.6f", 1e-6, "0.000001" },                         .{ "%.6f", 9e-7, "0.000001" },
        .{ "%.6f", 5e-8, "0.000000" },                         .{ "%.0f", 0.6, "1" },
        .{ "%.0f", 0.4, "0" },                                 .{ "%.0f", 0.5, "0" },
        .{ "%.1f", 0.06, "0.1" },                              .{ "%.2f", 0.004, "0.00" },
        .{ "%.2f", -0.006, "-0.01" },                          .{ "%#.0f", 0.75, "1." },
        .{ "%.30f", 0.5, "0.500000000000000000000000000000" }, .{ "%.25f", 0.1, "0.1000000000000000055511151" },
    };
    for (cases) |case| {
        const bits: [2]u32 = @bitCast(case[1]);
        try testing.expectEqualStrings(case[2], buf[0..x86_vsnprintf(&buf, 64, case[0], @intFromPtr(&bits))]);
    }
}

test "swscanf stores wide text for %s and narrow text for %S" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    @memset(page, 0xEE);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    var args = [_]u32{ base, base + 64 };
    const input = std.unicode.utf8ToUtf16LeStringLiteral("\u{20ac}5 ok");
    try testing.expectEqual(@as(i32, 2), swscanfFrom(input, std.unicode.utf8ToUtf16LeStringLiteral("%s %S"), @intFromPtr(&args)));
    try testing.expectEqualSlices(u8, &.{ 0xAC, 0x20, '5', 0, 0, 0, 0xEE }, page[0..7]);
    try testing.expectEqualSlices(u8, &.{ 'o', 'k', 0, 0xEE }, page[64..68]);
}

test "sprintf %a prints the exact binary value, %n the count and %Z a counted string" {
    if (comptime !platform.host_pointers_fit_u32 or !platform.is_native) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    const expectFloat = struct {
        fn f(out: []u8, want: []const u8, format: [*:0]const u8, value: f64) !void {
            try testing.expectEqualStrings(want, out[0..x86_vsnprintf(out.ptr, out.len, format, @intFromPtr(&value))]);
        }
    }.f;
    try expectFloat(&buf, "0x1.8000000000000p+0", "%a", 1.5);
    try expectFloat(&buf, "-0X1.999999999999AP-4", "%A", -0.1);
    try expectFloat(&buf, "0x0.0000000000000p+0", "%a", 0);
    try expectFloat(&buf, "0x0.0000000000001p-1022", "%a", 5e-324);
    try expectFloat(&buf, "0x1p+1", "%.0a", 2.5);
    try expectFloat(&buf, "0x2p+0", "%.0a", 1.5);
    try expectFloat(&buf, "+0x001.4p+3", "%+011.1a", 10);
    try expectFloat(&buf, "   inf", "%06a", std.math.inf(f64));

    const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(page);
    @memset(page, 0xEE);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    var args = [_]u32{ 42, base, base + 8, 0, 7 };
    try testing.expectEqualStrings("42 7", buf[0..x86_vsnprintf(&buf, buf.len, "%d%n%hn%n %d", @intFromPtr(&args))]);
    try testing.expectEqual(2, std.mem.readInt(u32, page[0..4], .little));
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0xEE }, page[8..11]);

    // {Length, MaximumLength, Buffer}, with no terminator after the text.
    std.mem.writeInt(u16, page[16..18], 3, .little);
    std.mem.writeInt(u32, page[20..24], base + 32, .little);
    @memcpy(page[32..38], "abcXYZ");
    std.mem.writeInt(u16, page[48..50], 4, .little);
    std.mem.writeInt(u32, page[52..56], base + 64, .little);
    @memcpy(page[64..70], "h\x00i\x00!\x00");
    var strings = [_]u32{ base + 16, base + 48, 0 };
    try testing.expectEqualStrings("  abc|hi|(null)", buf[0..x86_vsnprintf(&buf, buf.len, "%5Z|%wZ|%Z", @intFromPtr(&strings))]);
}

/// Scans `input` with every output 64 bytes apart in one page of 0xEE.
const ScanCheck = struct {
    page: []align(std.heap.page_size_min) u8,
    args: [8]u32,

    fn init() !ScanCheck {
        if (comptime !platform.host_pointers_fit_u32 or !platform.is_native) return error.SkipZigTest;
        const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
        var args: [8]u32 = undefined;
        for (&args, 0..) |*arg, i| arg.* = @intCast(@intFromPtr(page.ptr) + i * 64);
        return .{ .page = page, .args = args };
    }

    fn deinit(self: ScanCheck) void {
        platform.munmap(self.page);
    }

    fn expect(self: *ScanCheck, want: i32, input: [:0]const u8, format: [:0]const u8) !void {
        @memset(self.page, 0xEE);
        try testing.expectEqual(want, sscanf_impl(input, format, @intFromPtr(&self.args)));
    }

    fn out(self: *const ScanCheck, index: usize) [*]const u8 {
        return self.page[index * 64 ..].ptr;
    }

    fn int(self: *const ScanCheck, index: usize) i32 {
        return std.mem.readInt(i32, self.out(index)[0..4], .little);
    }
};

test "sscanf saturates integers of any length" {
    var check: ScanCheck = try .init();
    defer check.deinit();
    try check.expect(4, "1234 21474836479999999999999999 FFFFFFFFFFFFFFFFFFFF 0000", "%d %d %x %x");
    try testing.expectEqual(1234, check.int(0));
    try testing.expectEqual(std.math.maxInt(i32), check.int(1));
    try testing.expectEqual(-1, check.int(2));
    try testing.expectEqual(0, check.int(3));
}

test "sscanf %c, scan sets, %n, suppression and field widths" {
    var check: ScanCheck = try .init();
    defer check.deinit();

    // %c keeps white space and adds no terminator; %5c takes what is left.
    try check.expect(3, " a b", "%c%2c%5c");
    try testing.expectEqualStrings(" \xEE", check.out(0)[0..2]);
    try testing.expectEqualStrings("a \xEE", check.out(1)[0..3]);
    try testing.expectEqualStrings("b\xEE", check.out(2)[0..2]);

    try check.expect(4, "key-1 = value]x;", "%[a-z0-9-]%*[ =]%[^];]%[]x]%n%c");
    try testing.expectEqualStrings("key-1\x00\xEE", check.out(0)[0..7]);
    try testing.expectEqualStrings("value\x00", check.out(1)[0..6]);
    try testing.expectEqualStrings("]x\x00", check.out(2)[0..3]);
    try testing.expectEqual(15, check.int(3));
    try testing.expectEqual(';', check.out(4)[0]);
    // A set matching nothing fails; one with no closing bracket is no conversion.
    try check.expect(0, "abc", "%[0-9]");
    try check.expect(0, "abc", "%[abc");
    try testing.expectEqual(0xEE, check.out(0)[0]);
    // A reversed range is the same range.
    try check.expect(1, "bcd", "%[c-a]");
    try testing.expectEqualStrings("bc\x00", check.out(0)[0..3]);

    try check.expect(3, "20240131 word", "%4d%2d%2d");
    try testing.expectEqual(2024, check.int(0));
    try testing.expectEqual(1, check.int(1));
    try testing.expectEqual(31, check.int(2));
    try check.expect(2, "1 2 3 4", "%*d %d %*s %d%n");
    try testing.expectEqual(2, check.int(0));
    try testing.expectEqual(4, check.int(1));
    try testing.expectEqual(7, check.int(2));
    try check.expect(3, "-12.5e3 wording 0xFF", "%4f%*s%3s%*s%3i");
    try testing.expectEqual(@as(f32, -12), @as(f32, @bitCast(check.int(0))));
    try testing.expectEqualStrings("wor\x00", check.out(1)[0..4]);
    try testing.expectEqual(15, check.int(2));
    // %n stores by its modifier and counts for nothing.
    try check.expect(1, "50% off", "%d%% %hn%n");
    try testing.expectEqualSlices(u8, &.{ 4, 0, 0xEE, 0xEE }, check.out(1)[0..4]);
    try testing.expectEqual(4, check.int(2));
    // %hd keeps the low half; %hhd one byte.
    try check.expect(2, "65537 258", "%hd %hhd");
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0xEE }, check.out(0)[0..3]);
    try testing.expectEqualSlices(u8, &.{ 2, 0xEE }, check.out(1)[0..2]);
}

test "sscanf returns EOF only when input ends before the first conversion" {
    var check: ScanCheck = try .init();
    defer check.deinit();
    try check.expect(-1, "", "%d");
    try check.expect(-1, "  ", "%s");
    try check.expect(-1, "ab", "abc%d");
    try check.expect(0, "x", "%d");
    try check.expect(0, "ab", "ax%d");
    try check.expect(0, "", "");
    try check.expect(0, "7", "%*d%d");
    try check.expect(1, "7", "%d%d");
}

test "TextSource scans lazily without exceeding NUL or explicit limit" {
    var src: TextSource(u8) = .{ .ptr = "12 34\x00XXXX", .limit = 10 };
    try testing.expectEqual(@as(?u8, '1'), src.at(0));
    try testing.expectEqual(@as(usize, 1), src.known);
    try testing.expectEqual(@as(?u8, '2'), src.at(1));
    src.skip(3);
    try testing.expectEqual(@as(usize, 3), src.taken);
    try testing.expectEqual(@as(?u8, '3'), src.at(0));
    try testing.expectEqual(@as(?u8, null), src.at(2)); // NUL terminator stops scan
    try testing.expectEqual(@as(?u8, null), src.at(5));

    // Bounded without NUL (stdio_common_vsscanf).
    const raw = [_]u8{ '9', '8', '7', '6' };
    var bounded: TextSource(u8) = .{ .ptr = &raw, .limit = 2 };
    try testing.expectEqual(@as(?u8, '9'), bounded.at(0));
    try testing.expectEqual(@as(?u8, '8'), bounded.at(1));
    try testing.expectEqual(@as(?u8, null), bounded.at(2));
}
