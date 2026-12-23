//! Formatted I/O — printf / sprintf / fprintf / sscanf family.

const std = @import("std");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const io = @import("io.zig");
const state = @import("state.zig");
const host_io = @import("../host_io.zig");
const string = @import("string.zig");
const ansi = @import("../../ansi.zig");
const platform = @import("../../platform.zig");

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

/// Fold one printed digit into a width or precision, saturating instead of
/// overflowing. A guest format string can spell out an arbitrarily long run
/// ("%99999999999d"), and the padding loops stop at the output buffer anyway.
fn appendDigit(val: usize, digit: u8) usize {
    const scaled = std.math.mul(usize, val, 10) catch return std.math.maxInt(usize);
    return std.math.add(usize, scaled, digit) catch std.math.maxInt(usize);
}

/// Field width, justification and fill of one conversion.
const Field = struct { width: usize, zero_fill: bool, left: bool };

/// Writes one field at `buf[oi]` and returns the new offset, leaving the
/// terminator slot free: `prefix` (sign or radix), `zeros` leading zeroes,
/// then `text`. A '0' fill goes after the prefix, a space fill before it or,
/// left-justified, after the text (where C ignores the '0' flag).
fn emitPadded(comptime Char: type, buf: [*]Char, oi: usize, max: usize, field: Field, prefix: []const u8, zeros: usize, text: anytype) usize {
    const end = max - 1;
    const fill = field.width -| (prefix.len +| zeros +| text.len);
    const zero_fill = field.zero_fill and !field.left;
    var o = oi;
    if (!field.left and !zero_fill) o = emitRun(Char, buf, o, end, ' ', fill);
    o = emitText(Char, buf, o, end, prefix);
    o = emitRun(Char, buf, o, end, '0', if (zero_fill) fill +| zeros else zeros);
    o = emitText(Char, buf, o, end, text);
    if (field.left) o = emitRun(Char, buf, o, end, ' ', fill);
    return o;
}

fn emitRun(comptime Char: type, buf: [*]Char, o: usize, end: usize, c: u8, count: usize) usize {
    const n = @min(count, end - o);
    @memset(buf[o..][0..n], c);
    return o + n;
}

/// Copies `text`, converting through CP1252 when its width is not `Char`'s.
fn emitText(comptime Char: type, buf: [*]Char, o: usize, end: usize, text: anytype) usize {
    const n = @min(text.len, end - o);
    for (buf[o..][0..n], text[0..n]) |*out, unit| {
        out.* = if (@TypeOf(unit) == Char)
            unit
        else if (Char == u16)
            @intCast(ansi.byteToCodepoint(unit))
        else
            ansi.codepointToByte(unit) orelse ansi.default_char;
    }
    return o + n;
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
/// the length written, which is also what %n stores.
/// Implementation status: Partially implemented
pub fn x86_vsnprintf(buf: [*]u8, max: usize, format: [*:0]const u8, args_ptr: usize) usize {
    return formatInto(u8, buf, max, format, args_ptr);
}

/// The wide form of `x86_vsnprintf`, where %s and %c take wide text and %S
/// and %C narrow, the reverse of the narrow functions.
/// Implementation status: Partially implemented
pub fn formatWide(buf: [*]u16, max: usize, format: [*:0]const u16, args_ptr: usize) usize {
    return formatInto(u16, buf, max, format, args_ptr);
}

fn formatInto(comptime Char: type, buf: [*]Char, max: usize, format: [*:0]const Char, args_ptr: usize) usize {
    if (max == 0) return 0;
    // Guest args are always 32-bit values on the x86 stack, even on x86_64 hosts.
    // args_ptr is ALREADY a host pointer: variadic stubs receive it via
    // addBuiltinExportComptimeVA (translated guest stack address) or via a typed
    // pointer param (auto-translated). Do NOT run it through trace.addr again —
    // host pointers fall inside the guest VA range on WASM, so a second
    // translation turns them into garbage (e.g. printf %s reading 0xCCCCCCCC).
    const args = @as([*]const u32, @ptrFromInt(args_ptr));
    var ai: usize = 0;
    var oi: usize = 0;
    var ii: usize = 0;
    // Output bound first: testing the format byte first reads past a
    // format string that ends exactly at the output cap.
    while (oi < max - 1 and format[ii] != 0) : (ii += 1) {
        if (format[ii] == '%') {
            ii += 1;
            if (format[ii] == 0) break;

            // Flags. '-' left-justifies; '0' pads with zeroes unless '-'
            // is also given; '+' and ' ' prefix a sign; '#' keeps the 0x of
            // %x/%X and the decimal point of %f.
            var left = false;
            var zero_fill = false;
            var force_sign = false;
            var space_sign = false;
            var alt = false;
            flag_loop: while (true) {
                switch (format[ii]) {
                    '-' => left = true,
                    '0' => zero_fill = true,
                    '+' => force_sign = true,
                    ' ' => space_sign = true,
                    '#' => alt = true,
                    else => break :flag_loop,
                }
                ii += 1;
            }
            // A width or precision the guest spells out runs no bound; both
            // grow as `x * 10 + digit`, so they saturate instead of trapping
            // the formatter on "%99999999999d".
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
            while (format[ii] >= '0' and format[ii] <= '9') {
                width = appendDigit(width, @intCast(format[ii] - '0'));
                ii += 1;
            }
            // Parse precision (.N). A bare "." is precision 0, which C treats
            // as a request for no fractional digits.
            var precision: usize = 0;
            var precision_given = false;
            if (format[ii] == '.') {
                precision_given = true;
                ii += 1;
                if (format[ii] == '*') {
                    const p: i32 = @bitCast(args[ai]);
                    ai += 1;
                    ii += 1;
                    precision_given = p >= 0;
                    precision = @max(p, 0);
                }
                while (format[ii] >= '0' and format[ii] <= '9') {
                    precision = appendDigit(precision, @intCast(format[ii] - '0'));
                    ii += 1;
                }
            }
            const length = parseLength(Char, format, &ii);
            if (format[ii] == 0) break;
            const c = std.math.cast(u8, format[ii]) orelse 0;
            var field: Field = .{ .width = width, .zero_fill = zero_fill, .left = left };
            if (c == 's' or c == 'S' or c == 'c' or c == 'C') {
                const wide = switch (length) {
                    .char, .short => false,
                    .long, .long_long => true,
                    .none => (Char == u16) == (c == 's' or c == 'c'),
                };
                const arg = args[ai];
                ai += 1;
                if (c == 'c' or c == 'C') {
                    oi = if (wide)
                        emitPadded(Char, buf, oi, max, field, "", 0, &[1]u16{@truncate(arg)})
                    else
                        emitPadded(Char, buf, oi, max, field, "", 0, &[1]u8{@truncate(arg)});
                } else {
                    const limit = if (precision_given) precision else std.math.maxInt(usize);
                    oi = if (wide)
                        emitPadded(Char, buf, oi, max, field, "", 0, guestText(u16, arg, limit))
                    else
                        emitPadded(Char, buf, oi, max, field, "", 0, guestText(u8, arg, limit));
                }
            } else if (std.mem.findScalar(u8, "diuoxXp", c) != null) {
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
                if (c == 'p') {
                    precision_given = true;
                    precision = 8;
                }
                // C: a precision is the minimum digit count, turns the '0'
                // flag off, and at zero prints no digit for a zero value.
                if (precision_given) field.zero_fill = false;
                var nb: [22]u8 = undefined;
                const base: u8 = switch (c) {
                    'o' => 8,
                    'x', 'X', 'p' => 16,
                    else => 10,
                };
                const no_digits = precision_given and precision == 0 and magnitude == 0;
                const text = nb[0..if (no_digits) 0 else std.fmt.printInt(&nb, magnitude, base, if (c == 'x') .lower else .upper, .{})];
                // '#' gives a nonzero hex value its radix prefix, and raises
                // the octal precision so that the first digit is a zero.
                const prefix = if (signed)
                    signPrefix(negative, force_sign, space_sign)
                else if (!alt or base != 16 or magnitude == 0)
                    ""
                else if (c == 'x') "0x" else "0X";
                var zeros = if (precision_given) precision -| text.len else 0;
                if (alt and c == 'o' and zeros == 0 and (no_digits or magnitude != 0)) zeros = 1;
                oi = emitPadded(Char, buf, oi, max, field, prefix, zeros, text);
            } else if (std.mem.findScalar(u8, "fFeEgGaA", c) != null) {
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
                const prec: usize = if (precision_given) @min(precision, 512) else if (hex) 13 else 6;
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
                oi = emitPadded(Char, buf, oi, max, field, prefix, 0, text);
            } else if (c == '%') {
                if (oi < max - 1) {
                    buf[oi] = '%';
                    oi += 1;
                }
            } else if (c == 'n') {
                if (args[ai] >= 0x10000) storeInteger(trace.addr(args[ai]), length, oi);
                ai += 1;
            } else if (c == 'Z') {
                oi = if (length == .long)
                    emitPadded(Char, buf, oi, max, field, "", 0, countedText(u16, args[ai]))
                else
                    emitPadded(Char, buf, oi, max, field, "", 0, countedText(u8, args[ai]));
                ai += 1;
            } else {
                // An unsupported conversion still consumes its argument, or
                // every conversion after it reads one slot too early.
                ai += 1;
            }
        } else {
            buf[oi] = format[ii];
            oi += 1;
        }
    }
    buf[oi] = 0;
    return oi;
}

/// Prints formatted output to the standard output stream.
/// Implementation status: Fully implemented
// On x86_64 compat mode, use the WASM-style stub (positional fmt + ap args)
// because the compat thunk dispatcher passes the va_list as a positional arg,
// not through the C variadic mechanism.
pub const printf = if (!platform.is_x86) stub_printf_wasm else stub_printf_native;

fn stub_printf_wasm(fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return printf_impl(fmt, ap);
}

fn stub_printf_native(fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printf_impl(@ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

fn printf_impl(fmt: [*:0]const u8, ap: usize) i32 {
    return printStdout("printf", fmt, ap);
}

/// Prints formatted output to the standard output stream using a pointer to a list of arguments.
/// Implementation status: Fully implemented
pub fn vprintf(fmt: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    return printStdout("vprintf", fmt, @intFromPtr(ap));
}

fn printStdout(comptime name: []const u8, fmt: [*:0]const u8, ap: usize) i32 {
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, ap);
    if (trace.enable_tracing) trace.print("MSVCRT: " ++ name ++ " '{s}'\n", .{buf[0..len]});
    host_io.writeAllToFile(host_io.fileFromFd(1), buf[0..len]) catch |err| {
        // -1 signals failure; log and set errno so the cause is not lost
        // (puts/fputs do the same for their writes).
        log.err("MSVCRT: " ++ name ++ " write to stdout failed, {d} bytes lost: {t}", .{ len, err });
        state.setErrno(5); // EIO
        return -1;
    };
    return @intCast(len);
}

/// Writes formatted output to a stream using a pointer to a list of arguments.
/// Implementation status: Fully implemented
pub fn vfprintf(stream: ?*anyopaque, fmt: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, @intFromPtr(ap));
    if (trace.enable_tracing) trace.print("MSVCRT: vfprintf '{s}'\n", .{buf[0..len]});

    const out_file = io.getFile(stream) orelse host_io.fileFromFd(1);
    host_io.writeAllToFile(out_file, buf[0..len]) catch |err| {
        // Match fwrite: set the _IOERR indicator (and errno) so ferror()
        // agrees with the -1 return instead of reporting a clean stream
        // over lost output.
        io.setStreamError(stream, "vfprintf", err);
        state.setErrno(5); // EIO
        return -1;
    };
    return @intCast(len);
}

/// Writes formatted data to a string using a pointer to a list of arguments.
/// Implementation status: Fully implemented
pub fn vsnprintf(out: [*]u8, max: usize, fmt: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    return printBounded("_vsnprintf", out, max, fmt, @intFromPtr(ap));
}

fn printBounded(comptime name: []const u8, out: [*]u8, max: usize, fmt: [*:0]const u8, ap: usize) i32 {
    const len = formatBounded(name, out, max, fmt, ap);
    // The counted `_s` family reports -1 when the output did not fit; it does
    // not report the truncated count, which a guest would read as success.
    return if (len > max -| 1) -1 else @intCast(len);
}

/// Stores as much of the output as `max` bytes hold with a terminator, and
/// returns the length of all of it.
fn formatBounded(comptime name: []const u8, out: ?[*]u8, max: usize, fmt: [*:0]const u8, ap: usize) usize {
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, ap);
    if (trace.enable_tracing) trace.print("MSVCRT: " ++ name ++ " '{s}'\n", .{buf[0..len]});
    const dest = out orelse return len;
    if (max > 0) {
        const copy_len = @min(len, max - 1);
        @memcpy(dest[0..copy_len], buf[0..copy_len]);
        dest[copy_len] = 0;
    }
    return len;
}

/// Writes formatted data to a string.
/// Implementation status: Fully implemented
pub const snprintf = if (!platform.is_x86) stub_snprintf_wasm else stub_snprintf_native;

// `max` is a count, not an address: the variadic registration path translates
// every usize fixed parameter, so it has to be typed u32 to survive intact.
fn stub_snprintf_wasm(out: [*]u8, max: u32, fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return printBounded("_snprintf", out, @as(usize, max), fmt, ap);
}

fn stub_snprintf_native(buf_ptr: usize, max: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return printBounded("_snprintf", @ptrFromInt(buf_ptr), max, @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

/// Writes formatted data to a wide-character string.
/// Implementation status: Partially implemented
pub const swprintf = if (!platform.is_x86) stub_swprintf_wasm else stub_swprintf_native;

/// `_vsnwprintf`: the counted wide form. The guest buffer holds `u16`
/// characters, so the narrow `_vsnprintf` result cannot be written into it.
/// Returns the number of wide characters written, or -1 when the output did
/// not fit in `max` characters (always NUL-terminated).
pub fn vsnwprintf(out: [*]u16, max: usize, fmt: [*:0]const u16, ap: [*]const u32) callconv(.c) i32 {
    if (max == 0) return -1;
    var buf: [4096]u16 = undefined;
    const len = formatWide(&buf, 4096, fmt, @intFromPtr(ap));
    if (trace.enable_tracing) trace.print("MSVCRT: _vsnwprintf '{f}'\n", .{std.unicode.fmtUtf16Le(buf[0..len])});

    const written = @min(len, max - 1);
    @memcpy(out[0..written], buf[0..written]);
    out[written] = 0;
    return if (len >= max) -1 else @as(i32, @intCast(written));
}

/// `_snwprintf`: the counted wide form taking a variadic argument list.
pub const snwprintf = if (!platform.is_x86) stub_snwprintf_wasm else stub_snwprintf_native;

fn stub_snwprintf_wasm(out: [*]u16, max: u32, fmt: [*:0]const u16, ap: usize) callconv(.c) i32 {
    return vsnwprintf(out, @as(usize, max), fmt, @ptrFromInt(ap));
}

fn stub_snwprintf_native(buf_ptr: usize, max: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return vsnwprintf(@ptrFromInt(buf_ptr), max, @ptrFromInt(fmt_ptr), @ptrFromInt(va_list_to_usize(ap)));
}

fn stub_swprintf_wasm(out: [*]u16, fmt_w: [*]const u16, ap: usize) callconv(.c) i32 {
    return swprintf_impl(out, fmt_w, ap);
}

fn stub_swprintf_native(buf_ptr: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return swprintf_impl(@ptrFromInt(buf_ptr), @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

/// Exposed for the fuzz harness (see `src/fuzz/wide_printf.zig`), like
/// `sscanf_impl`.
pub fn swprintf_impl(out: [*]u16, fmt_w: [*]const u16, ap: usize) i32 {
    var buf: [4096]u16 = undefined;
    const len = formatWide(&buf, 4096, @ptrCast(fmt_w), ap);
    if (trace.enable_tracing) trace.print("MSVCRT: swprintf '{f}'\n", .{std.unicode.fmtUtf16Le(buf[0..len])});

    @memcpy(out[0..len], buf[0..len]);
    out[len] = 0;
    return @intCast(len);
}

/// Writes formatted data to a string.
/// Implementation status: Fully implemented
pub const sprintf = if (!platform.is_x86) stub_sprintf_wasm else stub_sprintf_native;

fn stub_sprintf_wasm(out: [*]u8, fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return sprintf_impl(out, fmt, ap);
}

fn stub_sprintf_native(buf_ptr: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return sprintf_impl(@ptrFromInt(buf_ptr), @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

/// Exposed for the fuzz harness (see `src/fuzz/wide_printf.zig`), like
/// `sscanf_impl`.
pub fn sprintf_impl(out: [*]u8, fmt: [*:0]const u8, ap: usize) i32 {
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, ap);
    if (trace.enable_tracing) trace.print("MSVCRT: sprintf '{s}'\n", .{buf[0..len]});
    @memcpy(out[0..len], buf[0..len]);
    out[len] = 0;
    return @intCast(len);
}

/// Writes a string to the standard output stream and appends a newline character.
/// Implementation status: Fully implemented
pub fn puts(str: [*:0]const u8) callconv(.c) i32 {
    const s = std.mem.span(str);
    const f = host_io.fileFromFd(1);
    // Emit the string and its newline in a single write so a failure cannot
    // leave a stray newline on stdout, and report the failure: returning 0
    // told the guest the text had been written when nothing was.
    var line_buf: [1024]u8 = undefined;
    if (s.len < line_buf.len) {
        @memcpy(line_buf[0..s.len], s);
        line_buf[s.len] = '\n';
        host_io.writeAllToFile(f, line_buf[0 .. s.len + 1]) catch |err| {
            log.err("MSVCRT: puts write to stdout failed: {t}", .{err});
            return -1;
        };
        return 0;
    }
    host_io.writeAllToFile(f, s) catch |err| {
        log.err("MSVCRT: puts write to stdout failed: {t}", .{err});
        return -1;
    };
    host_io.writeAllToFile(f, "\n") catch |err| {
        log.err("MSVCRT: puts newline write to stdout failed: {t}", .{err});
        return -1;
    };
    return 0;
}

/// Writes a string to a stream.
pub fn fputs(str: [*:0]const u8, file_ptr: ?*anyopaque) callconv(.c) i32 {
    const s = std.mem.span(str);
    if (trace.enable_tracing) trace.print("MSVCRT: fputs '{s}'\n", .{s});
    if (io.getFile(file_ptr)) |file| {
        host_io.writeAllToFile(file, s) catch |err| {
            log.err("MSVCRT: fputs write failed, {d} bytes lost: {t}", .{ s.len, err });
            return -1;
        };
        return 0;
    }
    return -1;
}

/// Reads formatted data from a string.
/// Implementation status: Partially implemented
pub const sscanf = if (!platform.is_x86) stub_sscanf_wasm else stub_sscanf_native;

fn stub_sscanf_wasm(input: [*:0]const u8, fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return sscanf_impl(input, fmt, ap);
}

fn stub_sscanf_native(buf_ptr: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return sscanf_impl(@ptrFromInt(buf_ptr), @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

/// Reads formatted data from a wide-character string.
/// Implementation status: Partially implemented
pub const swscanf = if (!platform.is_x86) stub_swscanf_wasm else stub_swscanf_native;

fn stub_swscanf_wasm(input: [*:0]const u16, fmt: [*:0]const u16, ap: usize) callconv(.c) i32 {
    return swscanf_impl(input, fmt, ap);
}

fn stub_swscanf_native(buf_ptr: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return swscanf_impl(@ptrFromInt(buf_ptr), @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

fn swscanf_impl(input: [*:0]const u16, fmt: [*:0]const u16, ap: usize) i32 {
    var source: TextSource(u16) = .{ .text = std.mem.span(input) };
    return scan(u16, &source, fmt, ap);
}

/// Reads formatted data from a stream.
/// Implementation status: Partially implemented
pub const fscanf = if (!platform.is_x86) fscanf_impl else stub_fscanf_native;

fn stub_fscanf_native(stream: ?*anyopaque, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return fscanf_impl(stream, @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

fn fscanf_impl(stream: ?*anyopaque, fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    var source = io.StreamSource.open(stream) orelse return -1;
    return scan(u8, &source, fmt, ap);
}

/// Reads formatted data from stdin.
/// Implementation status: Partially implemented
pub const scanf = if (!platform.is_x86) stub_scanf_wasm else stub_scanf_native;

fn stub_scanf_wasm(fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return fscanf_impl(io.stdinStream(), fmt, ap);
}

fn stub_scanf_native(fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return fscanf_impl(io.stdinStream(), @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

/// Accumulate one digit into a parsed number, saturating instead of
/// overflowing. sscanf keeps consuming digits past the type's range and
/// stores the clamped value, so a long digit run must not trap.
fn accumulateDigit(comptime T: type, val: T, base: T, digit: T) T {
    const scaled = std.math.mul(T, val, base) catch return std.math.maxInt(T);
    return std.math.add(T, scaled, digit) catch std.math.maxInt(T);
}

/// The rest of a string under scan. `io.StreamSource` is its stream twin.
fn TextSource(comptime Char: type) type {
    return struct {
        text: []const Char,
        taken: usize = 0,

        const Self = @This();

        /// The unit `ahead` places past the next one, or null past the end.
        fn at(self: *const Self, ahead: usize) ?Char {
            return if (ahead < self.text.len) self.text[ahead] else null;
        }

        fn skip(self: *Self, count: usize) void {
            self.text = self.text[count..];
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
        val = accumulateDigit(u64, val, base, digit);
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

pub fn sscanf_impl(input: [*:0]const u8, fmt: [*:0]const u8, ap: usize) i32 {
    var source: TextSource(u8) = .{ .text = std.mem.span(input) };
    return scan(u8, &source, fmt, ap);
}

/// The scanf family over a source of `Char`s, the unit of the format as well:
/// text conversions without a length modifier store `Char`s and %S and %C the
/// other width. Returns the fields stored, or EOF when the input ends before
/// the first conversion completes.
fn scan(comptime Char: type, source: anytype, format: [*:0]const Char, ap: usize) i32 {
    // ap is a HOST pointer (variadic stubs receive it via addBuiltinExportComptimeVA).
    // Do NOT run it through trace.addr — a second translation turns it into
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
pub fn stdio_common_vfprintf(_options: u64, stream: ?*anyopaque, fmt: [*:0]const u8, _locale: usize, ap: [*]const u32) callconv(.c) i32 {
    _ = _options;
    _ = _locale;
    return vfprintf(stream, fmt, ap);
}

/// UCRT common vsprintf wrapper. `snprintf` sets option bit 1
/// (_CRT_INTERNAL_PRINTF_STANDARD_SNPRINTF_BEHAVIOR) for C's result, the
/// length the whole output needs; a null buffer asks for it too.
pub fn stdio_common_vsprintf(options: u64, out: ?[*]u8, buf_size: usize, fmt: [*:0]const u8, _locale: usize, ap: [*]const u32) callconv(.c) i32 {
    _ = _locale;
    if (options & 2 != 0 or out == null) return @intCast(formatBounded("snprintf", out, buf_size, fmt, @intFromPtr(ap)));
    return vsnprintf(out.?, buf_size, fmt, ap);
}

/// UCRT common vfscanf wrapper.
/// Implementation status: Partially implemented
pub fn stdio_common_vfscanf(_options: u64, stream: ?*anyopaque, fmt: [*:0]const u8, _locale: usize, ap: [*]const u32) callconv(.c) i32 {
    _ = _options;
    _ = _locale;
    return fscanf_impl(stream, fmt, @intFromPtr(ap));
}

/// UCRT common vsscanf wrapper. The input ends at `buf_size` units even
/// without a terminator.
/// Implementation status: Partially implemented
pub fn stdio_common_vsscanf(_options: u64, input: [*]const u8, buf_size: usize, fmt: [*:0]const u8, _locale: usize, ap: [*]const u32) callconv(.c) i32 {
    _ = _options;
    _ = _locale;
    var len: usize = 0;
    while (len < buf_size and input[len] != 0) len += 1;
    var source: TextSource(u8) = .{ .text = input[0..len] };
    return scan(u8, &source, fmt, @intFromPtr(ap));
}

// Tests

const testing = std.testing;

test "sscanf digit accumulation saturates instead of overflowing" {
    // A decimal or hex run longer than the target type can hold must clamp,
    // not trap: sscanf keeps consuming digits past the range.
    try testing.expectEqual(@as(i32, 1234), accumulateDigit(i32, 123, 10, 4));
    try testing.expectEqual(std.math.maxInt(i32), accumulateDigit(i32, 2147483647, 10, 9));
    try testing.expectEqual(std.math.maxInt(u32), accumulateDigit(u32, 0xFFFFFFFF, 16, 0xF));
    try testing.expectEqual(@as(u32, 0), accumulateDigit(u32, 0, 16, 0));
}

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

    // A width the old formatter dropped for every float conversion.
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
    try testing.expectEqual(1, swscanf_impl(&input, wide("%*4999s%s"), @intFromPtr(&base)));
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
    // shortest-repr formatting broke them away from zero.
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

    // A string longer than the old 4096-byte scan prints instead of vanishing.
    @memset(page[4096..][0..5000], 'z');
    var long = [_]u32{base + 4096};
    try testing.expectEqual(@as(usize, 5000), x86_vsnprintf(&buf, buf.len, "%s", @intFromPtr(&long)));
    // A precision bounds the read: this text ends at the mapping, unterminated.
    @memset(page[3 * 4096 - 4 ..], 'e');
    var edge = [_]u32{base + 3 * 4096 - 4};
    try testing.expectEqualStrings("eeee", buf[0..x86_vsnprintf(&buf, 64, "%.4s", @intFromPtr(&edge))]);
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
    try testing.expectEqual(@as(i32, 2), swscanf_impl(input, std.unicode.utf8ToUtf16LeStringLiteral("%s %S"), @intFromPtr(&args)));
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
