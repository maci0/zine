//! x86 FPU emulation.

// x87 FPU state for the x86 interpreter, and the arithmetic of its
// instructions. Registers hold the 80-bit format, and results round to the
// precision and direction the control word selects. The exception flags of the
// status word are not modelled: every exception acts as masked.

const builtin = @import("builtin");
const std = @import("std");
const Order = std.math.Order;

comptime {
    _ = @import("host_math.zig");
}

pub const FpuState = struct {
    /// 8-entry register stack in the 80-bit format. ST(0) = stack[top]. The
    /// low 64 bits of each entry are its MMX register.
    stack: [8]u80 = @splat(0),

    /// Top of stack pointer (0-7).
    top: u3 = 0,

    /// FPU status word.
    status_word: u16 = 0,

    /// FPU control word.  Default: round to nearest, all exceptions masked.
    control_word: u16 = 0x037F,

    /// FPU tag word: 0b11 for each empty physical register, 0b00 otherwise.
    tag_word: u16 = 0xFFFF,

    /// Reset FPU to initial state (FNINIT).
    pub fn init(self: *FpuState) void {
        self.* = .{};
    }

    /// Push a value onto the FPU stack.
    pub fn push(self: *FpuState, val: f80) void {
        self.top -%= 1;
        self.setSt(0, val);
    }

    /// Pop the top of the FPU stack.
    pub fn pop(self: *FpuState) f80 {
        const val = self.st(0);
        self.set(0, 0, 0b11);
        self.top +%= 1;
        return val;
    }

    pub fn st(self: *const FpuState, i: u3) f80 {
        return @bitCast(self.stack[self.top +% i]);
    }

    pub fn setSt(self: *FpuState, i: u3, val: f80) void {
        self.set(i, @bitCast(val), 0b00);
    }

    /// Marks ST(i) empty (FFREE).
    pub fn free(self: *FpuState, i: u3) void {
        self.set(i, self.stack[self.top +% i], 0b11);
    }

    fn set(self: *FpuState, i: u3, bits: u80, tag: u16) void {
        const slot = self.top +% i;
        self.stack[slot] = bits;
        const shift = @as(u4, slot) * 2;
        self.tag_word = (self.tag_word & ~(@as(u16, 0b11) << shift)) | tag << shift;
    }

    fn isEmpty(self: *const FpuState, slot: u3) bool {
        return self.tag_word >> (@as(u4, slot) * 2) & 0b11 == 0b11;
    }

    /// The tag word as FNSTENV writes it: registers in use are told apart as
    /// valid (0), zero (1) and special (2).
    pub fn fullTagWord(self: *const FpuState) u16 {
        var tags: u16 = 0;
        for (self.stack, 0..) |bits, slot| {
            const mantissa: u64 = @truncate(bits);
            const exponent: u15 = @truncate(bits >> 64);
            const tag: u16 = if (self.isEmpty(@intCast(slot))) 3 else if (exponent == 0 and mantissa == 0) 1 else if (exponent == 0 or exponent == 0x7FFF or mantissa >> 63 == 0) 2 else 0;
            tags |= tag << @intCast(slot * 2);
        }
        return tags;
    }

    /// The tag word of FXSAVE: one bit per physical register in use.
    pub fn abridgedTagWord(self: *const FpuState) u8 {
        var used: u8 = 0;
        for (0..8) |slot| used |= @as(u8, @intFromBool(!self.isEmpty(@intCast(slot)))) << @intCast(slot);
        return used;
    }

    pub fn setAbridgedTagWord(self: *FpuState, used: u8) void {
        for (0..8) |slot| {
            const mask = @as(u16, 0b11) << @intCast(slot * 2);
            if (used >> @intCast(slot) & 1 != 0) self.tag_word &= ~mask else self.tag_word |= mask;
        }
    }

    /// Get the status word with TOP field embedded.
    pub fn getStatusWord(self: *const FpuState) u16 {
        return (self.status_word & 0xC7FF) | (@as(u16, self.top) << 11);
    }

    pub fn setStatusWord(self: *FpuState, val: u16) void {
        self.status_word = val;
        self.top = @truncate(val >> 11);
    }

    /// Replaces the condition codes C3, C2, C1 and C0 (status bits 14, 10, 9
    /// and 8).
    fn setConditions(self: *FpuState, c3: bool, c2: bool, c1: bool, c0: bool) void {
        self.status_word = (self.status_word & 0xB8FF) | @as(u16, @intFromBool(c3)) << 14 |
            @as(u16, @intFromBool(c2)) << 10 | @as(u16, @intFromBool(c1)) << 9 | @as(u16, @intFromBool(c0)) << 8;
    }

    /// FCOM and its kin: C3, C2 and C0 tell how ST(0) relates to `b`.
    pub fn compare(self: *FpuState, b: f80) void {
        const a = self.st(0);
        const unordered = a != a or b != b;
        self.setConditions(unordered or a == b, unordered, false, unordered or a < b);
    }

    /// FXAM: classifies ST(0), with its sign in C1.
    pub fn examine(self: *FpuState) void {
        const bits = self.stack[self.top];
        const mantissa: u64 = @truncate(bits);
        const exponent: u15 = @truncate(bits >> 64);
        const c3, const c2, const c0 = if (self.isEmpty(self.top))
            .{ true, false, true }
        else if (exponent == 0)
            .{ true, mantissa != 0, false } // zero or denormal
        else if (mantissa >> 63 == 0)
            .{ false, false, false } // unsupported
        else if (exponent == 0x7FFF)
            .{ false, mantissa << 1 == 0, true } // infinity or NaN
        else
            .{ false, true, false };
        self.setConditions(c3, c2, bits >> 79 != 0, c0);
    }

    /// Rounding-control field of the control word.
    pub fn rounding(self: *const FpuState) u2 {
        return @truncate(self.control_word >> 10);
    }

    /// FADD, FSUB, FMUL and FDIV under the control word's rounding and
    /// precision.
    pub fn arith(self: *const FpuState, op: ArithOp, a: f80, b: f80) f80 {
        // The 53-bit precision Windows runs with is the host's f64 as long as
        // no value needs the wider exponent or mantissa; an x86 host computes
        // f64 in the x87 and would round twice.
        if (builtin.cpu.arch != .x86 and self.control_word & 0x0F00 == 0x0200) {
            const x: f64 = @floatCast(a);
            const y: f64 = @floatCast(b);
            if (x == a and y == b) {
                const r = compute(f64, op, x, y);
                if (std.math.isNormal(r)) return r;
            }
        }
        const r = compute(f80, op, a, b);
        if (self.control_word & 0x0F00 == 0x0300 or r != r) return r;
        if (r == 0 and self.rounding() == 0b01 and isCancellation(op, a, b)) return -0.0;
        const exact = std.math.isInf(a) or std.math.isInf(b) or op == .div and b == 0;
        return self.roundPrecision(r, if (exact) .eq else exactOrder(f80, op, a, b, r));
    }

    /// `nearest`, the exact value's f80 neighbor, at the control word's
    /// precision.
    fn roundPrecision(self: *const FpuState, nearest: f80, exact: Order) f80 {
        const bits: u7 = switch (@as(u2, @truncate(self.control_word >> 8))) {
            0b00 => 24,
            0b01, 0b11 => 64,
            0b10 => 53,
        };
        if (exact == .eq and (nearest == 0 or std.math.isInf(nearest))) return nearest;
        return roundBits(nearest, bits, self.rounding(), exact);
    }

    /// D9 F0 to D9 FF: F2XM1 to FINCSTP, then (`high`) FPREM to FCOS.
    pub fn transcendental(self: *FpuState, high: bool, i: u3) void {
        const x = self.st(0);
        const y = self.st(1);
        if (high) switch (i) {
            0 => self.remainder(false), // FPREM
            1 => self.replaceTwo(y * log2p1(x)), // FYL2XP1
            2 => { // FSQRT
                const r = @sqrt(x);
                self.setSt(0, if (r != r or std.math.isInf(r)) r else self.roundPrecision(r, sqrtOrder(f80, x, r)));
            },
            3 => if (self.trigInRange(x)) { // FSINCOS
                self.setSt(0, @sin(x));
                self.push(@cos(x));
            },
            4 => self.setSt(0, roundIntegral(self.rounding(), x)), // FRNDINT
            5 => self.setSt(0, scale(self.rounding(), x, y)), // FSCALE
            6 => if (self.trigInRange(x)) self.setSt(0, @sin(x)), // FSIN
            7 => if (self.trigInRange(x)) self.setSt(0, @cos(x)), // FCOS
        } else switch (i) {
            0 => self.setSt(0, exp2m1(x)), // F2XM1
            1 => self.replaceTwo(y * log2(x)), // FYL2X
            2 => if (self.trigInRange(x)) { // FPTAN
                const r = @tan(x);
                self.setSt(0, r);
                self.push(if (r != r) r else 1);
            },
            3 => self.replaceTwo(atan2(y, x)), // FPATAN
            4 => { // FXTRACT
                const finite = std.math.isFinite(x) and x != 0;
                const exponent = std.math.ilogb(x);
                self.setSt(0, if (finite) @floatFromInt(exponent) else if (x == 0) -std.math.inf(f80) else @abs(x));
                self.push(if (finite) std.math.scalbn(x, -exponent) else x);
            },
            5 => self.remainder(true), // FPREM1
            6 => self.top -%= 1, // FDECSTP
            7 => self.top +%= 1, // FINCSTP
        }
    }

    /// Pops ST(0) and overwrites the ST(1) below it.
    fn replaceTwo(self: *FpuState, val: f80) void {
        _ = self.pop();
        self.setSt(0, val);
    }

    /// The trigonometric operand range: outside it C2 is set and the stack is
    /// left alone.
    fn trigInRange(self: *FpuState, x: f80) bool {
        const out = @abs(x) >= 0x1p63 and !std.math.isInf(x);
        self.setConditions(false, out, false, false);
        return !out;
    }

    /// FPREM, whose quotient truncates, and FPREM1 (`nearest`), whose
    /// quotient rounds to nearest even. The reduction is always complete
    /// (C2 clear); C0, C3 and C1 are quotient bits 2, 1 and 0.
    fn remainder(self: *FpuState, nearest: bool) void {
        const a = @abs(self.st(0));
        const b = @abs(self.st(1));
        if (std.math.isInf(a) or b == 0 or a != a or b != b) {
            self.setConditions(false, false, false, false);
            return self.setSt(0, if (a != a or b != b) self.st(0) + self.st(1) else -std.math.nan(f80));
        }
        var rem = @rem(a, b);
        // The quotient modulo 8; the division is exact but for rounding.
        var quotient: u8 = if (std.math.isInf(b)) 0 else @intFromFloat(@as(f64, @floatCast((@rem(a, 8 * b) - rem) / b)) + 0.5);
        if (nearest and (rem > b - rem or rem == b - rem and quotient & 1 != 0)) {
            rem -= b;
            quotient += 1;
        }
        self.setSt(0, if (std.math.signbit(self.st(0))) -rem else rem);
        self.setConditions(quotient & 2 != 0, false, quotient & 1 != 0, quotient & 4 != 0);
    }
};

/// FLD1, FLDL2T, FLDL2E, FLDPI, FLDLG2, FLDLN2 and FLDZ (D9 E8 to D9 EE) under
/// rounding control `rc`.
pub fn constant(i: u3, rc: u2) f80 {
    // Each value rounded down, and whether the nearest one is the next up.
    const below = [_]struct { u80, bool }{
        .{ 0x3FFF_8000000000000000, false },
        .{ 0x4000_D49A784BCD1B8AFE, false },
        .{ 0x3FFF_B8AA3B295C17F0BB, true },
        .{ 0x4000_C90FDAA22168C234, true },
        .{ 0x3FFD_9A209A84FBCFF798, true },
        .{ 0x3FFE_B17217F7D1CF79AB, true },
        .{ 0, false },
    };
    const bits, const nearest_up = below[i];
    const inexact = i != 0 and i != 6;
    const up = inexact and switch (rc) {
        0b00 => nearest_up,
        0b10 => true,
        0b01, 0b11 => false,
    };
    return @bitCast(bits + @intFromBool(up));
}

/// Rounds `x` to `keep` significant bits per `rc`, given
/// how the exact value compares to it.
fn roundBits(x: f80, keep: i32, rc: u2, exact: Order) f80 {
    const bits: u80 = @bitCast(x);
    const negative = bits >> 79 != 0;
    var exponent: u15 = @truncate(bits >> 64);
    var mantissa: u64 = @truncate(bits);
    if (exact == .eq and keep >= 64) return x;
    // Restate the exact magnitude as `mantissa` plus, when `sticky`, a
    // fraction of its last bit.
    const sticky = exact != .eq;
    if (keep >= 64 and rc == 0) return x;
    if (exact == if (negative) Order.gt else Order.lt) {
        if (mantissa == 1 << 63) exponent -= 1; // the binade below, all ones
        mantissa -= 1;
        if (exponent != 0) mantissa |= 1 << 63;
    }
    const drop: u7 = @intCast(std.math.clamp(64 - keep, 0, 66));
    const unit = @as(u128, 1) << drop;
    const low = mantissa & (unit - 1);
    var kept = mantissa - low;
    if (low == 0 and !sticky) return x;
    if (switch (rc) {
        0b00 => 2 * low > unit or (2 * low == unit and (sticky or kept & unit != 0)),
        0b01 => negative,
        0b10 => !negative,
        0b11 => false,
    }) kept += unit;
    const sign = @as(u80, @intFromBool(negative)) << 79;
    if (kept == 0) return @bitCast(sign);
    // A carry out of the top, or a unit above every bit of `x`.
    while (kept >> 64 != 0) : (kept >>= 1) exponent += 1;
    if (exponent == 0 and kept >> 63 != 0) exponent = 1; // no longer denormal
    return @bitCast(sign | @as(u80, exponent) << 64 | @as(u64, @intCast(kept)));
}

/// `x` rounded to an integer per `rc`.
fn roundIntegral(rc: u2, x: f80) f80 {
    const exponent = @as(i32, @as(u15, @truncate(@as(u80, @bitCast(x)) >> 64))) - 16383;
    if (exponent >= 63 or x == 0) return x;
    // Below 1/2 only the fact that something is left over counts.
    const val: f80 = if (exponent < -2) std.math.copysign(@as(f80, 0.25), x) else x;
    return roundBits(val, @max(exponent, -2) + 1, rc, .eq);
}

/// FSCALE: x * 2^trunc(y).
fn scale(rc: u2, x: f80, y: f80) f80 {
    if (x != x or y != y) return x + y;
    if (x == 0 and y != std.math.inf(f80) or std.math.isInf(x) and y != -std.math.inf(f80)) return x;
    if (std.math.isInf(y)) return if (x == 0 or std.math.isInf(x)) -std.math.nan(f80) else std.math.copysign(if (y < 0) 0 else y, x);
    // A power past +/-65535 saturates.
    const power: i32 = @intFromFloat(std.math.clamp(@as(f64, @floatCast(y)), -65535, 65535));
    const r = std.math.scalbn(x, power);
    if (std.math.isNormal(r)) return r;
    return roundBits(r, 64, rc, if (r == 0 or std.math.isInf(r)) inexactOrder(r) else std.math.order(x, std.math.scalbn(r, -power)));
}

const ln2: f80 = 0.693147180559945309417232121458176568;

/// 2^x - 1 for the F2XM1 range of -1 to 1; other operands, for which the
/// result is undefined, are returned.
fn exp2m1(x: f80) f80 {
    if (!(@abs(x) <= 1)) return x;
    if (x == 1) return 1;
    // Taylor series of e^(x ln 2) - 1, Horner form.
    const t = x * ln2;
    var sum: f80 = 1;
    var n: f80 = 23;
    while (n > 1) : (n -= 1) sum = 1 + sum * t / n;
    return sum * t;
}

/// log2(1 + z), for 1 + z between 1/2 and 2.
fn log2p1(z: f80) f80 {
    // 2 atanh(s) = 2 (s + s^3/3 + ...), s = z / (2 + z).
    const s = z / (2 + z);
    const square = s * s;
    var sum: f80 = 0;
    var n: f80 = 41;
    while (n > 0) : (n -= 2) sum = sum * square + 1 / n;
    return sum * s * (2 / ln2);
}

fn log2(x: f80) f80 {
    if (x != x or x == std.math.inf(f80)) return x;
    if (x == 0) return -std.math.inf(f80);
    if (x < 0) return -std.math.nan(f80);
    var exponent = std.math.ilogb(x);
    var mantissa = std.math.scalbn(x, -exponent);
    if (mantissa > std.math.sqrt2) {
        mantissa /= 2;
        exponent += 1;
    }
    return log2p1(mantissa - 1) + @as(f80, @floatFromInt(exponent));
}

/// Stands in for `x` next to a zero or an infinity: any finite value is 1.
fn sketch(x: f80) f80 {
    return if (x == 0 or std.math.isInf(x)) x else std.math.copysign(@as(f80, 1), x);
}

fn atan2(y: f80, x: f80) f80 {
    if (x != x or y != y) return x + y;
    // Bring the larger operand near 1, so both fit an f64.
    const larger = @max(@abs(x), @abs(y));
    const regular = x != 0 and y != 0 and std.math.isFinite(larger);
    const shift = if (regular) -std.math.ilogb(larger) else 0;
    const a = if (regular) std.math.scalbn(y, shift) else sketch(y);
    const b = if (regular) std.math.scalbn(x, shift) else sketch(x);
    const near: f80 = std.math.atan2(@as(f64, @floatCast(a)), @as(f64, @floatCast(b)));
    // An axis or an infinity gives a multiple of pi/4.
    const quarter: f80 = 0.785398163397448309615660845819875721;
    if (!regular) return if (near == 0) near else @as(f80, @round(@as(f64, @floatCast(near / quarter)))) * quarter;
    if (near == 0) return a / b;
    // One Newton step takes the f64 estimate to full precision.
    const sin = @sin(near);
    const cos = @cos(near);
    return near + (a * cos - b * sin) / (b * cos + a * sin);
}

/// Round to integer per an x87/SSE rounding-control field: 00 nearest-even
/// (the default), 01 down, 10 up, 11 toward zero.
pub fn roundPerRc(rc: u2, val: f64) f64 {
    return switch (rc) {
        0b00 => roundHalfEven(val),
        // Not @floor and @ceil: without SSE those call compiler_rt, which on
        // the x87 returns fractions unrounded.
        0b01, 0b10, 0b11 => {
            const whole = @trunc(val);
            if (rc == 0b01 and whole > val) return whole - 1;
            if (rc == 0b10 and whole < val) return whole + 1;
            return whole;
        },
    };
}

/// Convert per an x87 control word's rounding-control field (bits 10-11):
/// the guest's FLDCW setting governs FISTP and `_ftol` alike. Routing
/// `_ftol` through the bare truncating conversion below dropped the RC:
/// with RC=up a ST(0) of 1.9 read back 1 where the hardware stub's
/// `fistpll` gives 2, and a 3.5 tie under the default RC=nearest-even
/// read back 3 instead of 4. NaN/out-of-range still yield the integer
/// indefinite (most-negative), never a clamp.
pub fn ftolFromControlWord(control_word: u16, val: f80) i64 {
    return toInt(i64, @truncate(control_word >> 10), val);
}

/// `val` rounded per `rc`; NaN and out-of-range values yield the integer
/// indefinite (most-negative), as FIST does.
pub fn toInt(comptime T: type, rc: u2, val: f80) T {
    const rounded = roundIntegral(rc, val);
    const limit = -@as(f80, @floatFromInt(std.math.minInt(T)));
    return if (rounded >= -limit and rounded < limit) @intFromFloat(rounded) else std.math.minInt(T);
}

/// Safe float-to-int conversion with masked-x87 semantics: truncate toward
/// zero; NaN and out-of-range inputs produce the integer indefinite value
/// (most-negative), matching real FISTP/_ftol instead of saturating.
pub fn safeFloatToInt(comptime T: type, val: f64) T {
    comptime std.debug.assert(@typeInfo(T).int.signedness == .signed);
    if (!std.math.isFinite(val)) return std.math.minInt(T);
    const t = @trunc(val);
    const min_f: f64 = @floatFromInt(std.math.minInt(T));
    // Exact power-of-two upper bound above maxInt avoids f64 rounding
    // ambiguity near maxInt for wide types.
    const max_excl: f64 = @floatFromInt(@as(u64, 1) << (@bitSizeOf(T) - 1));
    if (t < min_f or t >= max_excl) return std.math.minInt(T);
    return @intFromFloat(t);
}

/// The host rounds to nearest. `redirect` turns such a result into the one
/// rounding control `rc` asks for, given how the exact value compares to it.
/// An overflow to infinity steps back to the largest finite value.
fn redirect(comptime T: type, rc: u2, nearest: T, exact: std.math.Order) T {
    const inf = std.math.inf(T);
    const wanted: std.math.Order = switch (rc) {
        0b00 => return nearest,
        0b01 => .lt,
        0b10 => .gt,
        // Toward zero: down from a positive value, up from a negative one.
        0b11 => if (std.math.signbit(nearest)) .gt else .lt,
    };
    if (exact != wanted) return nearest;
    return std.math.nextAfter(T, nearest, if (wanted == .gt) inf else -inf);
}

pub const ArithOp = enum { add, sub, mul, div };

inline fn compute(comptime T: type, op: ArithOp, a: T, b: T) T {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
    };
}

/// `x` without the excess precision an x87 register of an x86 host gives it.
inline fn stored(comptime T: type, x: T) T {
    if (builtin.cpu.arch != .x86) return x;
    var slot = x;
    return @as(*volatile T, &slot).*;
}

/// Rounds an f80 result to `T` once, for x86 hosts, whose f64 expressions
/// round twice. Null outside the normal range of `T`.
inline fn roundOnce(comptime T: type, rc: u2, r: f80, exact: Order) ?T {
    if (!(@abs(r) >= std.math.floatMin(T) and @abs(r) < std.math.floatMax(T) / 2)) return null;
    return @floatCast(roundBits(r, std.math.floatFractionalBits(T) + 1, rc, exact));
}

/// One arithmetic operation under rounding control `rc`.
pub inline fn arith(comptime T: type, rc: u2, op: ArithOp, a: T, b: T) T {
    if (builtin.cpu.arch == .x86 and T == f64) {
        const wide = compute(f80, op, a, b);
        // Infinite operands give a zero, an infinity or a NaN.
        if (roundOnce(T, rc, wide, if (@abs(wide) < 0x1p1023) exactOrder(f80, op, a, b, wide) else .eq)) |r| return r;
    }
    const r = stored(T, compute(T, op, a, b));
    return if (rc == 0) r else arithDirected(T, rc, op, a, b, r);
}

noinline fn arithDirected(comptime T: type, rc: u2, op: ArithOp, a: T, b: T, r: T) T {
    if (!std.math.isFinite(a) or !std.math.isFinite(b) or op == .div and b == 0) return r;
    if (r == 0 and rc == 0b01 and isCancellation(op, a, b)) return -0.0;
    return redirect(T, rc, r, exactOrder(T, op, a, b, r));
}

/// An exact zero from operands of opposite sign is -0 when rounding down.
fn isCancellation(op: ArithOp, a: anytype, b: @TypeOf(a)) bool {
    return switch (op) {
        .add => std.math.signbit(a) != std.math.signbit(b),
        .sub => std.math.signbit(a) == std.math.signbit(b),
        .mul, .div => false,
    };
}

/// How the exact result of an operation on finite operands compares to `r`,
/// its nearest `T`.
fn exactOrder(comptime T: type, op: ArithOp, a: T, b: T, r: T) Order {
    // Holds a product of two `T`s exactly, except of f80s; those have a
    // fused multiply to tell the difference.
    const Wide = if (T == f32) f64 else f128;
    if (std.math.isInf(r)) return inexactOrder(r);
    switch (op) {
        .add, .sub => {
            const addend = if (op == .add) b else -b;
            const taken = r - a;
            return std.math.order((a - (r - taken)) + (addend - taken), 0);
        },
        .mul => {
            if (a == 0 or b == 0) return .eq;
            if (r == 0) return inexactOrder(r);
            if (T != f80) return std.math.order(@as(Wide, a) * b, r);
            // Scaled up, the residue of a tiny product does not underflow.
            const up: f80 = if (@abs(r) < 0x1p-16000) 0x1p200 else 1;
            return std.math.order(@mulAdd(f80, @max(@abs(a), @abs(b)), @min(@abs(a), @abs(b)) * up, -@abs(r) * up) * std.math.copysign(@as(f80, 1), r), 0);
        },
        .div => {
            if (a == 0) return .eq;
            if (r == 0) return inexactOrder(r);
            const order = if (T != f80) std.math.order(a, @as(Wide, r) * b) else order: {
                const up: f80 = if (@abs(a) < 0x1p-16000) 0x1p200 else 1;
                const small, const large = if (@abs(r) < @abs(b)) .{ r, b } else .{ b, r };
                break :order std.math.order(-@mulAdd(f80, small * up, large, -a * up), 0);
            };
            return if (b < 0) order.invert() else order;
        },
    }
}

/// How the exact value compares to a zero it underflowed to or an infinity it
/// overflowed to.
fn inexactOrder(r: anytype) Order {
    return if ((r == 0) != std.math.signbit(r)) .gt else .lt;
}

fn sqrtOrder(comptime T: type, x: T, r: T) Order {
    if (T == f80) {
        const up: f80 = if (x < 0x1p-16000) 0x1p100 else 1;
        return std.math.order(-@mulAdd(f80, r * up, r * up, -x * up * up), 0);
    }
    return std.math.order(x, @as(if (T == f32) f64 else f128, r) * r);
}

/// Square root under rounding control `rc`.
pub fn sqrt(comptime T: type, rc: u2, x: T) T {
    if (builtin.cpu.arch == .x86 and T == f64) {
        const wide = @sqrt(@as(f80, x));
        if (roundOnce(T, rc, wide, if (std.math.isFinite(wide)) sqrtOrder(f80, x, wide) else .eq)) |r| return r;
    }
    const r = stored(T, @sqrt(x));
    if (rc == 0 or !std.math.isFinite(r)) return r;
    return redirect(T, rc, r, sqrtOrder(T, x, r));
}

/// Narrows a wider float to `T` under rounding control `rc`.
pub fn narrow(comptime T: type, rc: u2, x: anytype) T {
    const r = stored(T, @floatCast(x));
    if (rc == 0 or !std.math.isFinite(x)) return r;
    return redirect(T, rc, r, std.math.order(x, r));
}

fn roundHalfEven(x: f64) f64 {
    const t = @trunc(x);
    const diff = x - t;
    const adiff = @abs(diff);
    if (adiff < 0.5) return t;
    if (adiff > 0.5) return t + std.math.sign(diff);
    // Exact tie: choose the even neighbor.
    if (@mod(t, 2.0) == 0) return t;
    return t + std.math.sign(diff);
}

// Tests

const testing = std.testing;

test "fpu: float-to-int truncates and returns integer indefinite" {
    inline for (.{ i16, i32, i64 }) |T| {
        const min = std.math.minInt(T);
        const min_f: f64 = @floatFromInt(min);
        const max_excl = -min_f;
        try testing.expectEqual(@as(T, 0), safeFloatToInt(T, 0.0));
        try testing.expectEqual(@as(T, 0), safeFloatToInt(T, -0.0));
        try testing.expectEqual(@as(T, 1), safeFloatToInt(T, 1.9));
        try testing.expectEqual(@as(T, -1), safeFloatToInt(T, -1.9));
        try testing.expectEqual(@as(T, min), safeFloatToInt(T, min_f));
        try testing.expectEqual(@as(T, min), safeFloatToInt(T, min_f * 2));
        try testing.expectEqual(@as(T, min), safeFloatToInt(T, max_excl));
        try testing.expectEqual(@as(T, min), safeFloatToInt(T, std.math.nan(f64)));
        try testing.expectEqual(@as(T, min), safeFloatToInt(T, std.math.inf(f64)));
        try testing.expectEqual(@as(T, min), safeFloatToInt(T, -std.math.inf(f64)));
    }
    try testing.expectEqual(@as(i16, 32767), safeFloatToInt(i16, 32767.9));
    try testing.expectEqual(@as(i32, 2147483647), safeFloatToInt(i32, 2147483647.9));
    try testing.expectEqual(@as(i64, 9223372036854774784), safeFloatToInt(i64, 9223372036854774784.0));
}

test "ftolFromControlWord honors the x87 rounding-control field" {
    // RC=00 nearest-even (default 0x037F): 3.5 ties to 4, 2.5 ties to 2.
    try testing.expectEqual(@as(i64, 4), ftolFromControlWord(0x037F, 3.5));
    try testing.expectEqual(@as(i64, 2), ftolFromControlWord(0x037F, 2.5));
    try testing.expectEqual(@as(i64, -2), ftolFromControlWord(0x037F, -2.5));
    // RC=10 up (0x0B7F): 1.9 -> 2, -1.9 -> -1.
    try testing.expectEqual(@as(i64, 2), ftolFromControlWord(0x0B7F, 1.9));
    try testing.expectEqual(@as(i64, -1), ftolFromControlWord(0x0B7F, -1.9));
    // RC=01 down (0x077F) and RC=11 toward zero (0x0F7F).
    try testing.expectEqual(@as(i64, 1), ftolFromControlWord(0x077F, 1.9));
    try testing.expectEqual(@as(i64, 1), ftolFromControlWord(0x0F7F, 1.9));
    try testing.expectEqual(@as(i64, -1), ftolFromControlWord(0x0F7F, -1.9));
    // NaN/out-of-range stay the integer indefinite under every RC.
    try testing.expectEqual(std.math.minInt(i64), ftolFromControlWord(0x0B7F, std.math.nan(f64)));
    try testing.expectEqual(std.math.minInt(i64), ftolFromControlWord(0x037F, 1e19));
}

test "fpu: init resets state" {
    var fpu = FpuState{};
    fpu.push(3.14);
    fpu.init();
    try testing.expectEqual(@as(u3, 0), fpu.top);
    try testing.expectEqual(@as(u16, 0x037F), fpu.control_word);
}

test "fpu: push and pop" {
    var fpu = FpuState{};
    fpu.push(1.0);
    fpu.push(2.0);
    try testing.expectEqual(@as(f80, 2.0), fpu.st(0));
    try testing.expectEqual(@as(f80, 1.0), fpu.st(1));
    try testing.expectEqual(@as(f80, 2.0), fpu.pop());
    try testing.expectEqual(@as(f80, 1.0), fpu.st(0));
}

test "fpu: getStatusWord embeds TOP field" {
    var fpu = FpuState{};
    // Initial TOP = 0, status_word = 0 → bits 11-13 should be 000
    try testing.expectEqual(@as(u16, 0), fpu.getStatusWord());

    fpu.push(1.0); // TOP decrements to 7
    const sw = fpu.getStatusWord();
    // TOP field is bits 11-13
    const top_bits = (sw >> 11) & 0x7;
    try testing.expectEqual(@as(u16, 7), top_bits);
}

test "fpu: setSt modifies specific register" {
    var fpu = FpuState{};
    fpu.push(0.0);
    fpu.push(0.0);
    fpu.setSt(1, 42.0);
    try testing.expectEqual(@as(f80, 42.0), fpu.st(1));
    try testing.expectEqual(@as(f80, 0.0), fpu.st(0));
}

test "fpu: stack wraps around" {
    var fpu = FpuState{};
    // Push 8 values (fills the stack)
    var i: u3 = 0;
    while (true) {
        fpu.push(@floatFromInt(i));
        if (i == 7) break;
        i += 1;
    }
    // ST(0) should be the last pushed value (7)
    try testing.expectEqual(@as(f80, 7.0), fpu.st(0));
    // Pop all 8
    var j: u3 = 0;
    while (true) {
        _ = fpu.pop();
        if (j == 7) break;
        j += 1;
    }
    try testing.expectEqual(@as(u3, 0), fpu.top);
}

test "fpu: registers hold the 80-bit format" {
    // Its largest value, a 64-bit integer and a payload-carrying NaN survive
    // unchanged; an f64 holds none of them.
    var fpu = FpuState{};
    for ([_]u80{ 0x7FFE_FFFFFFFFFFFFFFFF, 0xC03D_9234567890ABCDEF, 0xFFFF_C000000000000001, 0x3FFF_8000000000000000 }) |bits| {
        fpu.push(@bitCast(bits));
        try testing.expectEqual(bits, @as(u80, @bitCast(fpu.st(0))));
        try testing.expectEqual(bits, @as(u80, @bitCast(fpu.pop())));
    }
}

test "fpu: precision and rounding control shape a quotient" {
    // 1/3 = 0.0101..b: 0xAAAA... with a mantissa of 24, 53 or 64 bits.
    const down: [3]u64 = .{ 0xAAAAAA0000000000, 0xAAAAAAAAAAAAA800, 0xAAAAAAAAAAAAAAAA };
    const up: [3]u64 = .{ 0xAAAAAB0000000000, 0xAAAAAAAAAAAAB000, 0xAAAAAAAAAAAAAAAB };
    for ([_]u16{ 0x007F, 0x027F, 0x037F }, down, up, 0..) |precision, low, high, i| {
        // To nearest, 24 and 64 bits go up and 53 bits down.
        for ([_]u64{ if (i == 1) low else high, low, high, low }, 0..) |want, rc| {
            const fpu = FpuState{ .control_word = precision | @as(u16, @intCast(rc)) << 10 };
            const r: u80 = @bitCast(fpu.arith(.div, 1, 3));
            try testing.expectEqual(@as(u80, 0x3FFD) << 64 | want, r);
        }
    }
}
