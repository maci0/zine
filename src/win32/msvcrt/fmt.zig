//! Formatted I/O — printf / sprintf / fprintf / sscanf family.

const std = @import("std");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const io = @import("io.zig");
const string = @import("string.zig");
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

/// Pads `text` to `width` with `pad_char`, copies it into `buf`, and returns
/// the new write offset. The NUL terminator slot is left free. A '-' flag
/// left-justifies; a '0' flag right-justifies with zeroes.
fn emitPadded(buf: [*]u8, oi: usize, max: usize, width: usize, pad_char: u8, left: bool, sign: ?u8, text: []const u8) usize {
    const sign_len: usize = if (sign != null) 1 else 0;
    const content = text.len + sign_len;
    var pad: usize = if (width > content) width - content else 0;
    var o = oi;
    const zero_pad = !left and pad_char == '0';
    if (!left) {
        // A '0' pad fills after the sign, a space pad before the whole field.
        if (zero_pad) {
            if (sign) |s| {
                if (o < max - 1) {
                    buf[o] = s;
                    o += 1;
                }
            }
        }
        while (pad > 0 and o < max - 1) : (pad -= 1) {
            buf[o] = if (zero_pad) '0' else pad_char;
            o += 1;
        }
        if (!zero_pad) {
            if (sign) |s| {
                if (o < max - 1) {
                    buf[o] = s;
                    o += 1;
                }
            }
        }
    } else if (sign) |s| {
        if (o < max - 1) {
            buf[o] = s;
            o += 1;
        }
    }
    const n = @min(text.len, max - 1 - o);
    @memcpy(buf[o .. o + n], text[0..n]);
    o += n;
    if (left) {
        while (pad > 0 and o < max - 1) : (pad -= 1) {
            buf[o] = pad_char;
            o += 1;
        }
    }
    return o;
}

/// Exact decimal expansion of a non-negative finite f64: value is
/// `0.digits * 10^dec_exp` with digits most-significant first. C's `%f`/`%e`
/// round the exact binary value (round-half-even), whereas Zig's `{d:.prec}`
/// pads the shortest repr (0.1 at prec 20 reads `0.10000000000000000000`)
/// and breaks ties away from zero (2.5 -> "3", C -> "2"; 2.675 -> "2.68",
/// exact binary 2.67499... -> "2.67"). Generation starts from the integer
/// mantissa and multiplies/divides by 2: an odd division step appends an
/// exact decimal 5 digit, so the digit array is the exact value, never a
/// shortest-round-trip approximation.
const EXACT_MAX_DIGITS = 800;

const ExactDecimal = struct { digits: [EXACT_MAX_DIGITS]u8, len: usize, dec_exp: i32 };

fn exactDecimal(mag: f64) ExactDecimal {
    const bits: u64 = @bitCast(mag);
    const exp_field: i64 = @intCast((bits >> 52) & 0x7FF);
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    var mant: u64 = undefined;
    var e: i32 = undefined;
    if (exp_field == 0) {
        mant = frac;
        e = -1074;
    } else {
        mant = frac | (@as(u64, 1) << 52);
        e = @intCast(exp_field - 1075);
    }
    var d: [EXACT_MAX_DIGITS]u8 = undefined;
    var nd: usize = 0;
    var t = mant;
    if (t == 0) {
        d[0] = 0;
        nd = 1;
    }
    while (t > 0) {
        d[nd] = @intCast(t % 10);
        nd += 1;
        t /= 10;
    }
    var exp10: i32 = 0;
    if (e >= 0) {
        var k: i32 = 0;
        while (k < e) : (k += 1) {
            var carry: u32 = 0;
            for (d[0..nd]) |*x| {
                const v: u32 = @as(u32, x.*) * 2 + carry;
                x.* = @intCast(v % 10);
                carry = v / 10;
            }
            if (carry > 0 and nd < EXACT_MAX_DIGITS) {
                d[nd] = @intCast(carry);
                nd += 1;
            }
        }
    } else {
        var k: i32 = 0;
        const steps = -e;
        while (k < steps) : (k += 1) {
            var rem: u32 = 0;
            var idx: usize = nd;
            while (idx > 0) {
                idx -= 1;
                const cur: u32 = rem * 10 + d[idx];
                d[idx] = @intCast(cur / 2);
                rem = cur % 2;
            }
            while (nd > 1 and d[nd - 1] == 0) nd -= 1;
            if (rem == 1 and nd < EXACT_MAX_DIGITS) {
                exp10 -= 1;
                var i: usize = nd;
                while (i > 0) {
                    i -= 1;
                    d[i + 1] = d[i];
                }
                d[0] = 5;
                nd += 1;
            }
        }
    }
    while (nd > 1 and d[0] == 0) {
        var i: usize = 0;
        while (i + 1 < nd) : (i += 1) d[i] = d[i + 1];
        nd -= 1;
        exp10 += 1;
    }
    var result: ExactDecimal = .{ .digits = undefined, .len = nd, .dec_exp = @as(i32, @intCast(nd)) + exp10 };
    for (0..nd) |i| result.digits[i] = d[nd - 1 - i];
    return result;
}

/// Round an exact expansion to `n` significant digits, ties to even, with
/// the discarded tail as the sticky bit.
fn roundExactToSig(ex: *ExactDecimal, n: usize) void {
    var len = ex.len;
    while (len > 1 and ex.digits[len - 1] == 0) len -= 1;
    ex.len = len;
    if (len <= n or n == 0) return;
    const first_disc = ex.digits[n];
    var sticky = false;
    for (ex.digits[n + 1 .. len]) |dig| {
        if (dig != 0) sticky = true;
    }
    var up = false;
    if (first_disc > 5 or (first_disc == 5 and sticky)) {
        up = true;
    } else if (first_disc == 5 and !sticky and ex.digits[n - 1] % 2 == 1) {
        up = true;
    }
    ex.len = n;
    if (!up) return;
    var i: usize = n;
    var carry = true;
    while (carry and i > 0) {
        i -= 1;
        if (ex.digits[i] == 9) {
            ex.digits[i] = 0;
        } else {
            ex.digits[i] += 1;
            carry = false;
        }
    }
    if (carry) {
        // 999.. rounds to 1000..: length and decimal exponent both grow.
        var j: usize = ex.len;
        while (j > 0) {
            j -= 1;
            ex.digits[j + 1] = ex.digits[j];
        }
        ex.digits[0] = 1;
        ex.len += 1;
        ex.dec_exp += 1;
    }
}

fn emitByte(buf: []u8, idx: *usize, c: u8) void {
    if (idx.* < buf.len) {
        buf[idx.*] = c;
        idx.* += 1;
    }
}

/// %f of a non-negative magnitude, with C's "always keep the point under #"
/// rule handled by the caller-visible `alt` flag.
fn formatFixed(mag: f64, prec: usize, alt: bool, out: []u8) []u8 {
    var ex = exactDecimal(mag);
    const need_i: i64 = @as(i64, ex.dec_exp) + @as(i64, @intCast(@min(prec, 100000)));
    if (need_i > 0) roundExactToSig(&ex, @intCast(need_i));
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

/// Decimal exponent of a magnitude rounded to `prec + 1` significant
/// digits (the `%e` exponent), from the exact expansion.
fn exactSciExp(mag: f64, prec: usize) i32 {
    var ex = exactDecimal(mag);
    if (ex.len == 1 and ex.digits[0] == 0) return 0;
    roundExactToSig(&ex, prec + 1);
    return ex.dec_exp - 1;
}

/// %e/%E: a mantissa in [1, 10) and an explicitly signed exponent of at least
/// two digits, which is what C prints and what Zig's `{e}` does not.
fn formatSci(mag: f64, prec: usize, upper: bool, alt: bool, out: []u8) []u8 {
    var ex = exactDecimal(mag);
    roundExactToSig(&ex, prec + 1);
    var o: usize = 0;
    const d0: u8 = if (ex.len > 0) ex.digits[0] else 0;
    emitByte(out, &o, '0' + d0);
    if (prec > 0 or alt) emitByte(out, &o, '.');
    for (0..prec) |i| {
        emitByte(out, &o, '0' + if (i + 1 < ex.len) ex.digits[i + 1] else 0);
    }
    emitByte(out, &o, if (upper) 'E' else 'e');
    const exp: i32 = if (ex.len == 1 and ex.digits[0] == 0) 0 else ex.dec_exp - 1;
    emitByte(out, &o, if (exp < 0) '-' else '+');
    var aexp: u32 = if (exp < 0) @intCast(-@as(i64, exp)) else @intCast(exp);
    var tmp_rev: [12]u8 = undefined;
    var tn: usize = 0;
    if (aexp == 0) {
        tmp_rev[0] = '0';
        tn = 1;
    }
    while (aexp > 0) {
        tmp_rev[tn] = '0' + @as(u8, @intCast(aexp % 10));
        tn += 1;
        aexp /= 10;
    }
    if (tn == 1) emitByte(out, &o, '0');
    var ri: usize = tn;
    while (ri > 0) {
        ri -= 1;
        emitByte(out, &o, tmp_rev[ri]);
    }
    return out[0..o];
}

/// %g/%G: the shorter of %e and %f at precision P-1, with trailing zeros
/// dropped unless '#' asked to keep them.
fn formatGeneral(mag: f64, prec_in: usize, upper: bool, alt: bool, out: []u8) []u8 {
    const p: usize = if (prec_in == 0) 1 else prec_in;
    const exp = exactSciExp(mag, p - 1);
    var text: []u8 = undefined;
    if (exp < -4 or exp >= @as(i32, @intCast(p)))
        text = formatSci(mag, p - 1, upper, alt, out)
    else {
        const fixed_prec = @as(i32, @intCast(p)) - 1 - exp;
        text = formatFixed(mag, @intCast(@max(fixed_prec, 0)), alt, out);
    }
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

/// Internal helper for vsnprintf implementation.
/// Implementation status: Partially implemented
pub fn x86_vsnprintf(buf: [*]u8, max: usize, format: [*:0]const u8, args_ptr: usize) usize {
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
            var pad_char: u8 = ' ';
            var force_sign = false;
            var space_sign = false;
            var alt = false;
            flag_loop: while (true) {
                switch (format[ii]) {
                    '-' => left = true,
                    '0' => pad_char = '0',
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
                width = appendDigit(width, format[ii] - '0');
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
                    precision = appendDigit(precision, format[ii] - '0');
                    ii += 1;
                }
            }
            // Skip length modifiers (l, ll, h, w, I64, z)
            while (format[ii] == 'w' or format[ii] == 'l' or format[ii] == 'h' or
                format[ii] == 'I' or format[ii] == 'z' or format[ii] == 'j' or
                format[ii] == 't' or format[ii] == 'q') ii += 1;
            if (ii > 0 and format[ii - 1] == 'I' and format[ii] == '6' and format[ii + 1] == '4') ii += 2;
            if (format[ii] == 0) break;
            const c = format[ii];
            if (c == 's') {
                if (args[ai] >= 0x10000) {
                    const s = @as([*:0]const u8, @ptrFromInt(trace.addr(args[ai])));
                    const len = std.mem.findScalar(u8, s[0..4096], 0) orelse 0;
                    const shown = if (precision_given) @min(len, precision) else len;
                    oi = emitPadded(buf, oi, max, width, pad_char, left, null, s[0..shown]);
                }
                ai += 1;
            } else if (c == 'd' or c == 'i') {
                const v = @as(i32, @bitCast(@as(u32, @truncate(args[ai]))));
                ai += 1;
                var nb: [32]u8 = undefined;
                const sign: ?u8 = if (v < 0)
                    '-'
                else if (force_sign)
                    '+'
                else if (space_sign)
                    ' '
                else
                    null;
                // A negative value prints its magnitude, so the sign lands
                // where the field expects it rather than inside the digits.
                const mag: u32 = if (v < 0) @as(u32, @bitCast(~@as(u32, @bitCast(v)) +% 1)) else @as(u32, @bitCast(v));
                oi = emitPadded(buf, oi, max, width, pad_char, left, sign, std.mem.print(&nb, "{d}", .{mag}) catch "");
            } else if (c == 'x' or c == 'X' or c == 'p') {
                const v = args[ai];
                ai += 1;
                var nb: [32]u8 = undefined;
                var prefix: []const u8 = "";
                if (c != 'p' and alt and v != 0) prefix = if (c == 'x') "0x" else "0X";
                const ns = if (c == 'X')
                    std.mem.print(&nb, "{X}", .{v}) catch ""
                else
                    std.mem.print(&nb, "{x}", .{v}) catch "";
                var pb: [34]u8 = undefined;
                @memcpy(pb[0..prefix.len], prefix);
                @memcpy(pb[prefix.len .. prefix.len + ns.len], ns);
                oi = emitPadded(buf, oi, max, width, pad_char, left, null, pb[0 .. prefix.len + ns.len]);
            } else if (c == 'u') {
                const v = @as(u32, @truncate(args[ai]));
                ai += 1;
                var nb: [32]u8 = undefined;
                const sign: ?u8 = if (force_sign) '+' else if (space_sign) ' ' else null;
                oi = emitPadded(buf, oi, max, width, pad_char, left, sign, std.mem.print(&nb, "{d}", .{v}) catch "");
            } else if (c == 'c') {
                const ch = [1]u8{@truncate(args[ai])};
                oi = emitPadded(buf, oi, max, width, pad_char, left, null, &ch);
                ai += 1;
            } else if (c == 'f' or c == 'e' or c == 'E' or c == 'g' or c == 'G') {
                // Floating point: double is 8 bytes (2 x u32 on stack)
                {
                    const lo: u32 = @truncate(args[ai]);
                    const hi: u32 = @truncate(args[ai + 1]);
                    ai += 2;
                    const bits: u64 = (@as(u64, hi) << 32) | @as(u64, lo);
                    const val: f64 = @bitCast(bits);
                    // A float with no precision prints six fractional digits,
                    // and an explicit one (including ".0") prints exactly
                    // that many, so "$%.0f" of 3.5 reads "4" and not "3.5".
                    const prec: usize = if (precision_given) @min(precision, 20) else 6;
                    // The exact %f of a huge magnitude (1e300 needs 309
                    // integer digits) exceeds the old 512-byte scratch only
                    // at the margins; 1200 covers 309 + precision + exponent.
                    const sign: ?u8 = if (val < 0 or std.math.signbit(val))
                        '-'
                    else if (force_sign)
                        '+'
                    else if (space_sign)
                        ' '
                    else
                        null;
                    const mag = if (val < 0) -val else val;
                    var nb: [1200]u8 = undefined;
                    const text: []const u8 = if (std.math.isNan(mag) or std.math.isInf(mag))
                        // Neither has a C exponent form, so it passes through
                        // spelled out, with the sign in the field.
                        if (std.math.isNan(mag)) "nan" else "inf"
                    else switch (c) {
                        'f' => formatFixed(mag, prec, alt, &nb),
                        'e', 'E' => formatSci(mag, prec, c == 'E', alt, &nb),
                        else => formatGeneral(mag, prec, c == 'G', alt, &nb),
                    };
                    oi = emitPadded(buf, oi, max, width, pad_char, left, sign, text);
                }
            } else if (c == '%') {
                if (oi < max - 1) {
                    buf[oi] = '%';
                    oi += 1;
                }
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
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, ap);
    if (trace.enable_tracing) trace.print("MSVCRT: printf '{s}'\n", .{buf[0..len]});
    const out_file = @import("../host_io.zig").fileFromFd(1); // stdout
    @import("../../win32/host_io.zig").writeAllToFile(out_file, buf[0..len]) catch |err| {
        // -1 signals failure; log and set errno so the cause is not lost
        // (puts/fputs do the same for their writes).
        log.err("MSVCRT: printf write to stdout failed, {d} bytes lost: {t}", .{ len, err });
        @import("state.zig").setErrno(5); // EIO
        return -1;
    };
    return @intCast(len);
}

/// Prints formatted output to the standard output stream using a pointer to a list of arguments.
/// Implementation status: Fully implemented
pub fn vprintf(fmt: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, @intFromPtr(ap));
    if (trace.enable_tracing) trace.print("MSVCRT: vprintf '{s}'\n", .{buf[0..len]});
    const out_file = @import("../host_io.zig").fileFromFd(1);
    @import("../../win32/host_io.zig").writeAllToFile(out_file, buf[0..len]) catch |err| {
        log.err("MSVCRT: vprintf write to stdout failed, {d} bytes lost: {t}", .{ len, err });
        @import("state.zig").setErrno(5); // EIO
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

    // Detect stdout/stderr by comparing stream pointer to known FILE addresses
    const iob_base = @intFromPtr(&io.msvcrt_iob);
    const iob_end = iob_base + @sizeOf(@TypeOf(io.msvcrt_iob));
    const stream_addr = if (stream) |s| @intFromPtr(s) else 0;
    const out_file = if (stream_addr >= iob_base and stream_addr < iob_end)
        @import("../host_io.zig").fileFromFd(@intCast((stream_addr - iob_base) / @sizeOf(io.MSVCRT_FILE)))
    else if (stream != null)
        io.getFile(stream) orelse @import("../host_io.zig").fileFromFd(1)
    else
        @import("../host_io.zig").fileFromFd(1);
    @import("../../win32/host_io.zig").writeAllToFile(out_file, buf[0..len]) catch |err| {
        // Match fwrite: set the _IOERR indicator (and errno) so ferror()
        // agrees with the -1 return instead of reporting a clean stream
        // over lost output.
        io.setStreamError(stream, "vfprintf", err);
        @import("state.zig").setErrno(5); // EIO
        return -1;
    };
    return @intCast(len);
}

/// Writes formatted data to a string using a pointer to a list of arguments.
/// Implementation status: Fully implemented
pub fn vsnprintf(out: [*]u8, max: usize, fmt: [*:0]const u8, ap: [*]const u32) callconv(.c) i32 {
    if (max == 0) return 0;
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, @intFromPtr(ap));
    if (trace.enable_tracing) trace.print("MSVCRT: _vsnprintf '{s}'\n", .{buf[0..len]});
    const copy_len = @min(len, max - 1);
    @memcpy(out[0..copy_len], buf[0..copy_len]);
    out[copy_len] = 0;
    // The counted `_s` family reports -1 when the output did not fit; it does
    // not report the truncated count, which a guest would read as success.
    return if (len >= max) -1 else @as(i32, @intCast(copy_len));
}

/// Writes formatted data to a string.
/// Implementation status: Fully implemented
pub const snprintf = if (!platform.is_x86) stub_snprintf_wasm else stub_snprintf_native;

// `max` is a count, not an address: the variadic registration path translates
// every usize fixed parameter, so it has to be typed u32 to survive intact.
fn stub_snprintf_wasm(out: [*]u8, max: u32, fmt: [*:0]const u8, ap: usize) callconv(.c) i32 {
    return snprintf_impl(out, @as(usize, max), fmt, ap);
}

fn stub_snprintf_native(buf_ptr: usize, max: usize, fmt_ptr: usize, ...) callconv(.c) i32 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return snprintf_impl(@ptrFromInt(buf_ptr), max, @ptrFromInt(fmt_ptr), va_list_to_usize(ap));
}

fn snprintf_impl(out: [*]u8, max: usize, fmt: [*:0]const u8, ap: usize) i32 {
    if (max == 0) return 0;
    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt, ap);
    if (trace.enable_tracing) trace.print("MSVCRT: _snprintf '{s}'\n", .{buf[0..len]});
    const copy_len = @min(len, max - 1);
    @memcpy(out[0..copy_len], buf[0..copy_len]);
    out[copy_len] = 0;
    // -1 signals truncation to the caller; the copied length would look like
    // a complete write.
    return if (len >= max) -1 else @as(i32, @intCast(copy_len));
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
    var fmt_buf: [4096]u8 = undefined;
    const fmt_narrow = narrowWide(fmt, &fmt_buf);

    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt_narrow, @intFromPtr(ap));
    if (trace.enable_tracing) trace.print("MSVCRT: _vsnwprintf '{s}'\n", .{buf[0..len]});

    const written = @min(len, max - 1);
    for (0..written) |i| {
        out[i] = buf[i];
    }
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
    // Convert wide format to narrow
    var fmt_buf: [4096]u8 = undefined;
    const fmt_narrow = narrowWide(fmt_w, &fmt_buf);

    var buf: [4096]u8 = undefined;
    const len = x86_vsnprintf(&buf, 4096, fmt_narrow, ap);
    if (trace.enable_tracing) trace.print("MSVCRT: swprintf '{s}' -> '{s}'\n", .{ fmt_narrow, buf[0..len] });

    for (0..len) |i| {
        out[i] = buf[i];
    }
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
    const host_io = @import("../host_io.zig");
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
        @import("../host_io.zig").writeAllToFile(file, s) catch |err| {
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
///
/// The input and the format are narrowed before reaching `sscanf_impl`, which
/// only speaks narrow characters. The va_list is shared with the narrow form,
/// so `%s` and `%c` still write narrow bytes into what the guest sized as
/// `wchar_t` buffers; the guest must not read those back as wide strings.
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
    var input_buf: [4096]u8 = undefined;
    var fmt_buf: [4096]u8 = undefined;
    return sscanf_impl(narrowWide(input, &input_buf), narrowWide(fmt, &fmt_buf), ap);
}

/// Copies a wide string into `buf` as narrow characters, truncating and always
/// terminating. Format handling downstream is single-byte, matching the rest of
/// this module's wide support.
fn narrowWide(w: [*]const u16, buf: *[4096]u8) [*:0]const u8 {
    // CP1252 narrowing (surrogate pairs combined), not low-byte truncation:
    // @truncate(w[i]) turned U+20AC into 0xAC and U+4F60 into '`'.
    const ansi = @import("../../ansi.zig");
    const w_len = std.mem.findScalar(u16, w[0..4096], 0) orelse 4096;
    const converted = ansi.wideToAnsi(w[0..w_len], buf[0..4095]);
    buf[converted.len] = 0;
    return @ptrCast(buf);
}

/// Accumulate one digit into a parsed number, saturating instead of
/// overflowing. sscanf keeps consuming digits past the type's range and
/// stores the clamped value, so a long digit run must not trap.
fn accumulateDigit(comptime T: type, val: T, base: T, digit: T) T {
    const scaled = std.math.mul(T, val, base) catch return std.math.maxInt(T);
    return std.math.add(T, scaled, digit) catch std.math.maxInt(T);
}

/// Parses one %d, %i, %u, %o, %x or %X field at `buf[idx.*]` and returns the
/// bits to store in a `size`-byte target, or null when no digit matches (then
/// `idx` is unchanged). %i takes base 16 from a `0x` prefix and base 8 from a
/// leading `0`. A magnitude past the target's range saturates at the signed
/// maximum for %d and %i and the unsigned maximum otherwise; a leading `-`
/// then negates modulo 2^(8 * size), as the CRT does for %u.
fn scanInteger(buf: []const u8, idx: *usize, specifier: u8, size: u8) ?u64 {
    var i = idx.*;
    var negative = false;
    if (i < buf.len and (buf[i] == '-' or buf[i] == '+')) {
        negative = buf[i] == '-';
        i += 1;
    }

    var base: u8 = switch (specifier) {
        'o' => 8,
        'x', 'X' => 16,
        else => 10,
    };
    const hex_prefix = i + 2 < buf.len and buf[i] == '0' and (buf[i + 1] == 'x' or buf[i + 1] == 'X') and
        std.ascii.isHex(buf[i + 2]);
    if (hex_prefix and (base == 16 or specifier == 'i')) {
        base = 16;
        i += 2;
    } else if (specifier == 'i' and i < buf.len and buf[i] == '0') {
        base = 8;
    }

    const digits_start = i;
    var val: u64 = 0;
    while (i < buf.len) : (i += 1) {
        const digit = std.fmt.charToDigit(buf[i], base) catch break;
        val = accumulateDigit(u64, val, base, digit);
    }
    if (i == digits_start) return null;
    idx.* = i;

    const unsigned_max: u64 = switch (size) {
        2 => std.math.maxInt(u16),
        4 => std.math.maxInt(u32),
        else => std.math.maxInt(u64),
    };
    const signed = specifier == 'd' or specifier == 'i';
    if (signed and negative) {
        // Magnitude 2^(bits-1) is LONG_MIN itself, not an overflow: "-2147483648"
        // must yield 0x80000000. Clamping to signed-max first made it 0x80000001.
        const neg_limit: u64 = (@as(u64, 1) << @as(u6, @intCast(@as(u32, size) * 8 - 1)));
        val = @min(val, neg_limit);
    } else {
        val = @min(val, if (signed) unsigned_max >> 1 else unsigned_max);
    }
    return if (negative) 0 -% val else val;
}

pub fn sscanf_impl(input: [*:0]const u8, fmt_str: [*:0]const u8, ap: usize) i32 {
    const buf = std.mem.span(input);
    const fmt = std.mem.span(fmt_str);
    if (trace.enable_tracing) trace.print("MSVCRT: sscanf('{s}', '{s}')\n", .{ buf, fmt });

    // ap is a HOST pointer (variadic stubs receive it via addBuiltinExportComptimeVA).
    // Do NOT run it through trace.addr — a second translation turns it into
    // garbage on WASM, corrupting the parsed output pointers.
    const args = @as([*]const u32, @ptrFromInt(ap));
    var arg_idx: usize = 0;
    var buf_idx: usize = 0;
    var fmt_idx: usize = 0;
    var match_count: i32 = 0;

    while (fmt_idx < fmt.len) {
        const fc = fmt[fmt_idx];
        if (fc == '%') {
            fmt_idx += 1;
            if (fmt_idx >= fmt.len) break;

            // Skip whitespaces in buf before parsing formatted types
            while (buf_idx < buf.len and std.ascii.isWhitespace(buf[buf_idx])) {
                buf_idx += 1;
            }
            if (buf_idx >= buf.len) break; // End of input

            // Length modifier: h stores 16 bits, ll and I64 store 64, l and
            // I32 the default 32 (long is 32 bits on Win32).
            var size: u8 = 4;
            const rest = fmt[fmt_idx..];
            if (std.mem.startsWith(u8, rest, "I64") or std.mem.startsWith(u8, rest, "ll")) {
                size = 8;
                fmt_idx += if (rest[0] == 'I') 3 else 2;
            } else if (std.mem.startsWith(u8, rest, "I32")) {
                fmt_idx += 3;
            } else if (rest[0] == 'h') {
                size = 2;
                fmt_idx += 1;
            } else if (rest[0] == 'l') {
                fmt_idx += 1;
            }
            if (fmt_idx >= fmt.len) break;

            const specifier = fmt[fmt_idx];
            const out_addr = trace.addr(args[arg_idx]);
            arg_idx += 1;

            if (std.mem.findScalar(u8, "diuoxX", specifier) != null) {
                const bits = scanInteger(buf, &buf_idx, specifier, size) orelse break;
                if (out_addr != 0) {
                    const out: [*]u8 = @ptrFromInt(out_addr);
                    switch (size) {
                        2 => std.mem.writeInt(u16, out[0..2], @truncate(bits), .little),
                        4 => std.mem.writeInt(u32, out[0..4], @truncate(bits), .little),
                        else => std.mem.writeInt(u64, out[0..8], bits, .little),
                    }
                    match_count += 1;
                }
            } else if (specifier == 'f' or specifier == 'e' or specifier == 'g' or specifier == 'a' or specifier == 'E' or specifier == 'G' or specifier == 'A') {
                // %f/%e/%g (and hex %a) share strtod's longest-prefix scan.
                // Default target is float (4 bytes); 'l' widens to double.
                // Overflow yields +/-HUGE_VAL (Inf here) per C, which
                // parseFloat already produces for "1e9999".
                const scanned = @import("string.zig").scanFloatPrefix(f64, buf, buf_idx) orelse break;
                if (out_addr != 0) {
                    const out: [*]u8 = @ptrFromInt(out_addr);
                    // 'l' was consumed above without touching `size` (for
                    // integers l means 32-bit long), but for %f it widens
                    // the target to double; so does an explicit 64-bit
                    // modifier. Plain %f stores a float.
                    if (size >= 8 or rest[0] == 'l') {
                        std.mem.writeInt(u64, out[0..8], @bitCast(scanned.value), .little);
                    } else {
                        std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, @floatCast(scanned.value))), .little);
                    }
                    match_count += 1;
                }
                buf_idx = scanned.end;
            } else if (specifier == 's') {
                if (out_addr != 0) {
                    var out_ptr = @as([*]u8, @ptrFromInt(out_addr));
                    var copied: usize = 0;
                    while (buf_idx < buf.len and !std.ascii.isWhitespace(buf[buf_idx])) {
                        out_ptr[copied] = buf[buf_idx];
                        copied += 1;
                        buf_idx += 1;
                    }
                    if (copied > 0) {
                        out_ptr[copied] = 0;
                        match_count += 1;
                    } else {
                        break;
                    }
                }
            } else {
                if (trace.enable_tracing) trace.print("  -> unhandled sscanf format '{c}'!\n", .{specifier});
                break;
            }
            fmt_idx += 1;
        } else if (std.ascii.isWhitespace(fc)) {
            // Space in format matches any whitespace in input
            while (buf_idx < buf.len and std.ascii.isWhitespace(buf[buf_idx])) {
                buf_idx += 1;
            }
            fmt_idx += 1;
        } else {
            // Exact match
            if (buf_idx < buf.len and buf[buf_idx] == fc) {
                buf_idx += 1;
                fmt_idx += 1;
            } else {
                break; // Mismatch
            }
        }
    }

    return match_count;
}

/// UCRT common vfprintf wrapper.
/// Implementation status: Fully implemented
pub fn stdio_common_vfprintf(_options: u64, stream: ?*anyopaque, fmt: [*:0]const u8, _locale: usize, ap: [*]const u32) callconv(.c) i32 {
    _ = _options;
    _ = _locale;
    return vfprintf(stream, fmt, ap);
}

/// UCRT common vsprintf wrapper.
pub fn stdio_common_vsprintf(_options: u64, out: [*]u8, buf_size: usize, fmt: [*:0]const u8, _locale: usize, ap: [*]const u32) callconv(.c) i32 {
    _ = _options;
    _ = _locale;
    return vsnprintf(out, buf_size, fmt, ap);
}

/// UCRT common vfscanf wrapper.
/// Implementation status: Stub
pub fn stdio_common_vfscanf(_options: u64, _stream: usize, _fmt: usize, _locale: usize, _ap: usize) callconv(.c) i32 {
    _ = .{ _options, _stream, _fmt, _locale, _ap };
    return 0;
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
    try testing.expectEqualStrings("     +42", buf[0..x86_vsnprintf(&buf, 64, "%+8u", @intFromPtr(&pos_args))]);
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

test "narrowWide truncates and always terminates" {
    var buf: [4096]u8 = undefined;

    const short_in = [_]u16{ 'a', 'b', 'c', 0 };
    const short_out: [*:0]const u8 = narrowWide(&short_in, &buf);
    try testing.expectEqualStrings("abc", std.mem.span(short_out));

    // A wide string with no terminator inside the window is cut to the
    // buffer size minus one, and the result stays NUL-terminated.
    var long_in: [4096]u16 = undefined;
    @memset(&long_in, 'x');
    const long_out: [*:0]const u8 = narrowWide(&long_in, &buf);
    try testing.expectEqual(@as(usize, 4095), std.mem.span(long_out).len);
    try testing.expectEqual(@as(u8, 0), long_out[4095]);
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
