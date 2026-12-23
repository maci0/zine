//! x87 FPU state for the x86 interpreter, and the arithmetic of its
//! instructions. Registers hold the 80-bit format, and results round to the
//! precision and direction the control word selects. The status word collects
//! the exceptions, as masked ones do; `executeFpu` raises those the control
//! word unmasks at the next waiting instruction, as the CPU does. C1 tells a
//! stack overflow from an underflow but not whether a result was rounded up.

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

    /// A bit for each physical register in use: the tag byte of FXSAVE.
    used: u8 = 0,

    /// Reset FPU to initial state (FNINIT).
    pub fn init(self: *FpuState) void {
        self.* = .{};
    }

    /// Push a value onto the FPU stack.
    pub fn push(self: *FpuState, val: f80) void {
        self.top -%= 1;
        self.setSt(0, if (self.isEmpty(0)) val else self.stackFault(true));
    }

    /// Pop the top of the FPU stack.
    pub fn pop(self: *FpuState) f80 {
        const val = self.operand(0);
        self.drop();
        return val;
    }

    /// Pops without looking at the register.
    pub fn drop(self: *FpuState) void {
        self.free(0);
        self.top +%= 1;
    }

    /// The bits of ST(i), whether it is in use or not.
    pub fn st(self: *const FpuState, i: u3) f80 {
        return @bitCast(self.stack[self.top +% i]);
    }

    /// ST(i) as an instruction's operand: an empty register is a stack fault.
    pub fn operand(self: *FpuState, i: u3) f80 {
        return if (self.isEmpty(i)) self.stackFault(false) else self.st(i);
    }

    pub fn setSt(self: *FpuState, i: u3, val: f80) void {
        const slot = self.top +% i;
        self.stack[slot] = @bitCast(val);
        self.used |= @as(u8, 1) << slot;
    }

    /// Marks ST(i) empty (FFREE).
    pub fn free(self: *FpuState, i: u3) void {
        self.used &= ~(@as(u8, 1) << (self.top +% i));
    }

    pub fn isEmpty(self: *const FpuState, i: u3) bool {
        return self.used >> (self.top +% i) & 1 == 0;
    }

    /// A push onto a register in use (`overflow`) or a read of an empty one:
    /// C1 tells which, and the masked response is the indefinite NaN.
    pub noinline fn stackFault(self: *FpuState, overflow: bool) f80 {
        @branchHint(.cold);
        self.status_word = self.status_word & ~@as(u16, 0x200) | @as(u16, @intFromBool(overflow)) << 9;
        self.signal(IE | SF);
        return indefinite;
    }

    /// Records exceptions. ES and B tell that one of them is not masked.
    pub fn signal(self: *FpuState, flags: u16) void {
        self.status_word |= flags;
        const pending = self.status_word & ~self.control_word & 0x3F != 0;
        self.status_word = self.status_word & 0x7F7F | if (pending) @as(u16, 0x8080) else 0;
    }

    pub fn setControlWord(self: *FpuState, val: u16) void {
        self.control_word = val;
        self.signal(0);
    }

    /// The tag word as FNSTENV writes it: registers in use are told apart as
    /// valid (0), zero (1) and special (2).
    pub fn fullTagWord(self: *const FpuState) u16 {
        var tags: u16 = 0;
        for (self.stack, 0..) |bits, slot| {
            const mantissa: u64 = @truncate(bits);
            const exponent: u15 = @truncate(bits >> 64);
            const tag: u16 = if (self.used >> @intCast(slot) & 1 == 0) 3 else if (exponent == 0 and mantissa == 0) 1 else if (exponent == 0 or exponent == 0x7FFF or mantissa >> 63 == 0) 2 else 0;
            tags |= tag << @intCast(slot * 2);
        }
        return tags;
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

    /// The exceptions of comparing `a` with `b`: `quiet` ones (FUCOM) let a
    /// quiet NaN pass.
    pub fn signalCompare(self: *FpuState, a: f80, b: f80, quiet: bool) void {
        const flags = operandFlags(a) | operandFlags(b);
        self.signal(if (a == a and b == b) flags else if (quiet) flags & IE else IE);
    }

    /// FCOM and its kin: C3, C2 and C0 tell how ST(0) relates to `b`.
    pub fn compare(self: *FpuState, b: f80, quiet: bool) void {
        const a = self.operand(0);
        const unordered = a != a or b != b;
        self.signalCompare(a, b, quiet);
        self.setConditions(unordered or a == b, unordered, false, unordered or a < b);
    }

    /// FXAM: classifies ST(0), with its sign in C1.
    pub fn examine(self: *FpuState) void {
        const bits = self.stack[self.top];
        const mantissa: u64 = @truncate(bits);
        const exponent: u15 = @truncate(bits >> 64);
        const c3, const c2, const c0 = if (self.isEmpty(0))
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
    pub fn arith(self: *FpuState, op: ArithOp, a: f80, b: f80) f80 {
        // The 53-bit precision Windows runs with is the host's f64 as long as
        // no value needs the wider exponent or mantissa; an x86 host computes
        // f64 in the x87 and would round twice.
        if (builtin.cpu.arch != .x86 and self.control_word & 0x0F00 == 0x0200) {
            const x: f64 = @floatCast(a);
            const y: f64 = @floatCast(b);
            if (x == a and y == b) {
                const r = compute(f64, op, x, y);
                // PE stays until the guest clears it, so most results need no
                // look at what rounding took from them.
                if (std.math.isNormal(r)) {
                    if (self.status_word & PE == 0 and exactOrder(op, a, b, r) != .eq) self.signal(PE);
                    return r;
                }
            }
        }
        const r = compute(f80, op, a, b);
        if (self.control_word & 0x0F00 == 0x0300 and self.status_word & PE != 0 and std.math.isNormal(r)) return r;
        return self.settle(op, a, b, r);
    }

    /// Rounds and records the exceptions of `r`, the f80 nearest to the
    /// result.
    noinline fn settle(self: *FpuState, op: ArithOp, a: f80, b: f80, r: f80) f80 {
        if (r != r or std.math.isInf(a) or std.math.isInf(b)) {
            self.signal(resultFlags(a, b, r, false));
            return r;
        }
        if (op == .div and b == 0) {
            self.signal(ZE);
            return r;
        }
        const exact = exactOrder(op, a, b, r);
        const rounded = if (r == 0 and exact == .eq and self.rounding() == 0b01 and isCancellation(op, a, b)) -0.0 else self.roundPrecision(r, exact);
        const flags = resultFlags(a, b, rounded, exact != .eq or rounded != r);
        self.signal(if (std.math.isInf(r)) flags | OE else flags);
        return rounded;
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

    /// D9 F0 to D9 FF: F2XM1 to FINCSTP, then FPREM to FCOS.
    pub fn transcendental(self: *FpuState, op: u4) void {
        if (op == 6 or op == 7) { // FDECSTP, FINCSTP
            self.top = if (op == 6) self.top -% 1 else self.top +% 1;
            return;
        }
        // FPTAN, FXTRACT and FSINCOS leave a second result.
        if ((op == 2 or op == 4 or op == 11) and (self.isEmpty(0) or !self.isEmpty(7))) {
            const nan = self.stackFault(!self.isEmpty(0));
            self.setSt(0, nan);
            self.top -%= 1;
            return self.setSt(0, nan);
        }
        const x = self.operand(0);
        const y: f80 = switch (op) {
            1, 3, 5, 8, 9, 13 => self.operand(1),
            else => 1,
        };
        switch (op) {
            0 => self.finish(x, y, exp2m1(x), x != 0), // F2XM1
            1, 3, 9 => { // FYL2X, FPATAN, FYL2XP1
                self.drop();
                if (op == 1 and x == 0 and std.math.isFinite(y) and y != 0) {
                    self.setSt(0, std.math.copysign(std.math.inf(f80), -y));
                    return self.signal(ZE);
                }
                self.finish(x, y, switch (op) {
                    1 => y * log2(x),
                    3 => atan2(y, x),
                    else => y * log2p1(x),
                }, y != 0 and (op == 3 and std.math.isFinite(x) or op != 3 and x != @as(f80, if (op == 1) 1 else 0)) or op == 3 and x < 0);
            },
            4 => { // FXTRACT
                const finite = std.math.isFinite(x) and x != 0;
                const exponent = std.math.ilogb(x);
                self.signal(operandFlags(x) | if (x == 0) ZE else 0);
                self.setSt(0, if (finite) @floatFromInt(exponent) else if (x == 0) -std.math.inf(f80) else @abs(x));
                self.push(if (finite) std.math.scalbn(x, -exponent) else x);
            },
            5, 8 => self.remainder(x, y, op == 5), // FPREM1, FPREM
            10 => { // FSQRT
                const r = @sqrt(x);
                const exact: Order = if (r == 0 or !std.math.isFinite(r)) .eq else exactOrder(.div, x, r, r);
                const rounded = if (r != r) r else self.roundPrecision(r, exact);
                self.setSt(0, rounded);
                self.signal(resultFlags(x, 1, rounded, exact != .eq or rounded != r));
            },
            12 => { // FRNDINT
                const r = roundIntegral(self.rounding(), x);
                self.setSt(0, r);
                self.signal(resultFlags(x, 1, r, r != x) & ~UE);
            },
            13 => self.scale(x, y), // FSCALE
            // FPTAN, FSINCOS, FSIN and FCOS set C2 and leave ST(0) alone when
            // it is out of range.
            2, 11, 14, 15 => {
                const out = @abs(x) >= 0x1p63 and !std.math.isInf(x);
                self.setConditions(false, out, false, false);
                if (out) return;
                const angle, const quadrant = reduce(x);
                self.finish(x, y, switch (op) {
                    2 => if (quadrant & 1 == 0) @tan(angle) else -1 / @tan(angle),
                    15 => sine(angle, quadrant +% 1),
                    else => sine(angle, quadrant),
                }, x != 0);
                if (op == 11) self.push(sine(angle, quadrant +% 1));
                if (op == 2) self.push(if (x - x == 0) 1 else self.st(0));
            },
            6, 7 => unreachable,
        }
    }

    /// Stores `r`, the value of a function at `x` and `y`.
    fn finish(self: *FpuState, x: f80, y: f80, r: f80, inexact: bool) void {
        self.setSt(0, r);
        // An infinity from an infinite operand is exact.
        self.signal(resultFlags(x, y, r, inexact and (std.math.isFinite(r) or std.math.isFinite(x) and std.math.isFinite(y))));
    }

    /// FSCALE: x * 2^trunc(y).
    fn scale(self: *FpuState, x: f80, y: f80) void {
        const inf = std.math.inf(f80);
        // A power past +/-65535 saturates.
        const power: i32 = if (y != y) 0 else @intFromFloat(std.math.clamp(@as(f64, @floatCast(y)), -65535, 65535));
        var exact = Order.eq;
        var overflow = false;
        const r = if (x != x or y != y)
            x + y
        else if (x == 0 or std.math.isInf(x))
            (if (std.math.isInf(y) and (x == 0) == (y > 0)) indefinite else x)
        else if (std.math.isInf(y))
            std.math.copysign(if (y < 0) 0 else inf, x)
        else scaled: {
            const nearest = std.math.scalbn(x, power);
            if (std.math.isNormal(nearest)) break :scaled nearest;
            overflow = std.math.isInf(nearest);
            exact = if (nearest == 0 or overflow) inexactOrder(nearest) else std.math.order(x, std.math.scalbn(nearest, -power));
            break :scaled roundBits(nearest, 64, self.rounding(), exact);
        };
        self.setSt(0, r);
        const flags = resultFlags(x, y, r, exact != .eq);
        self.signal(if (overflow) flags | OE else flags);
    }

    /// Reads a memory operand from its bits: a host float would lose the
    /// signaling NaNs.
    pub fn load(self: *FpuState, comptime T: type, bits: @Int(.unsigned, @bitSizeOf(T))) f80 {
        const magnitude = bits << 1;
        const quiet_bit = @as(@TypeOf(bits), 1) << (std.math.floatFractionalBits(T) - 1);
        const smallest = @as(@TypeOf(bits), @bitCast(std.math.floatMin(T))) << 1;
        if (magnitude -% 1 < smallest - 1) self.signal(DE);
        if (magnitude > @as(@TypeOf(bits), @bitCast(std.math.inf(T))) << 1 and bits & quiet_bit == 0) self.signal(IE);
        return @as(T, @bitCast(bits));
    }

    /// The value FST stores.
    pub fn store(self: *FpuState, comptime T: type, val: f80) T {
        const r = narrow(T, self.rounding(), val);
        if (r == val) return r;
        var flags = resultFlags(val, 1, r, true) & ~(DE | UE);
        if (@abs(r) < std.math.floatMin(T)) flags |= UE;
        if (std.math.isFinite(val) and @abs(val) >= comptime std.math.scalbn(@as(f80, 1), std.math.floatExponentMax(T) + 1)) flags |= OE;
        self.signal(flags);
        return r;
    }

    /// The value FIST stores. `rc` is the rounding it uses.
    pub fn storeInt(self: *FpuState, comptime T: type, rc: u2, val: f80) T {
        const r = toInt(T, rc, val);
        const stored_val: f80 = @floatFromInt(r);
        if (stored_val != val) self.signal(if (stored_val == roundIntegral(rc, val)) PE else IE);
        return r;
    }

    /// FPREM, whose quotient truncates, and FPREM1 (`nearest`), whose
    /// quotient rounds to nearest even. The reduction is always complete
    /// (C2 clear); C0, C3 and C1 are quotient bits 2, 1 and 0.
    fn remainder(self: *FpuState, x: f80, y: f80, nearest: bool) void {
        const a = @abs(x);
        const b = @abs(y);
        if (std.math.isInf(a) or b == 0 or a != a or b != b) {
            self.setConditions(false, false, false, false);
            const r = if (a != a or b != b) x + y else indefinite;
            self.signal(resultFlags(x, y, r, false));
            return self.setSt(0, r);
        }
        var rem = @rem(a, b);
        // The quotient modulo 8; the division is exact but for rounding.
        var quotient: u8 = if (std.math.isInf(b)) 0 else @intFromFloat(@as(f64, @floatCast((@rem(a, 8 * b) - rem) / b)) + 0.5);
        if (nearest and (rem > b - rem or rem == b - rem and quotient & 1 != 0)) {
            rem -= b;
            quotient += 1;
        }
        self.setSt(0, if (std.math.signbit(x)) -rem else rem);
        self.signal(operandFlags(x) | operandFlags(y));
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

/// Exception flags of the status word: invalid operation, denormal operand,
/// zero divide, overflow, underflow and precision, and the stack fault that
/// comes with an invalid operation.
const IE: u16 = 0x01;
const DE: u16 = 0x02;
const ZE: u16 = 0x04;
const OE: u16 = 0x08;
const UE: u16 = 0x10;
const PE: u16 = 0x20;
const SF: u16 = 0x40;

const indefinite: f80 = @bitCast(@as(u80, 0xFFFF_C000000000000000));

/// IE for a signaling NaN and for the encodings a 387 dropped, DE for a
/// denormal.
fn operandFlags(x: f80) u16 {
    const bits: u80 = @bitCast(x);
    const mantissa: u64 = @truncate(bits);
    const exponent: u15 = @truncate(bits >> 64);
    if (exponent == 0) return if (mantissa != 0) DE else 0;
    if (mantissa >> 63 == 0) return IE;
    return if (exponent == 0x7FFF and mantissa >> 62 == 0b10 and mantissa << 2 != 0) IE else 0;
}

/// The exceptions of an operation on `a` and `b` that gave `r`.
fn resultFlags(a: f80, b: f80, r: f80, inexact: bool) u16 {
    const flags = operandFlags(a) | operandFlags(b);
    if (a != a or b != b) return flags & IE;
    if (r != r) return IE;
    if (!inexact) return flags;
    if (std.math.isInf(r)) return flags | OE | PE;
    return flags | PE | if (@abs(r) < std.math.floatMin(f80)) UE else 0;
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
    if (std.math.isInf(z)) return z;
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

/// `x` less a multiple of pi/2, and that multiple modulo 4. As the CPU does,
/// this takes pi to 66 bits, which shows in large angles and near multiples
/// of pi.
fn reduce(x: f80) struct { f80, u2 } {
    if (!(@abs(x) > std.math.pi / 4.0) or std.math.isInf(x)) return .{ x, 0 };
    const bits: u80 = @bitCast(x);
    // In units of 2^-67.
    const half_pi: u128 = 0xC90FDAA22168C234C;
    var rest: u128 = @as(u64, @truncate(bits));
    var shift = @as(u15, @truncate(bits >> 64)) - 16379;
    while (shift != 0) {
        const part: u7 = @min(shift, 57);
        rest = (rest << part) % (4 * half_pi);
        shift -= part;
    }
    var quadrant: u2 = @intCast(rest / half_pi);
    var angle: i128 = @intCast(rest - quadrant * half_pi);
    if (angle > half_pi / 2) {
        angle -= half_pi;
        quadrant +%= 1;
    }
    const r = @as(f80, @floatFromInt(angle)) * 0x1p-67;
    return if (x < 0) .{ -r, 0 -% quadrant } else .{ r, quadrant };
}

/// The sine of `quadrant` right angles more than `angle`.
fn sine(angle: f80, quadrant: u2) f80 {
    const r = if (quadrant & 1 == 0) @sin(angle) else @cos(angle);
    return if (quadrant & 2 == 0) r else -r;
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
        if (roundOnce(T, rc, wide, if (@abs(wide) < 0x1p1023) exactOrder(op, a, b, wide) else .eq)) |r| return r;
    }
    const r = stored(T, compute(T, op, a, b));
    return if (rc == 0) r else arithDirected(T, rc, op, a, b, r);
}

noinline fn arithDirected(comptime T: type, rc: u2, op: ArithOp, a: T, b: T, r: T) T {
    if (!std.math.isFinite(a) or !std.math.isFinite(b) or op == .div and b == 0) return r;
    if (r == 0 and rc == 0b01 and isCancellation(op, a, b)) return -0.0;
    return redirect(T, rc, r, exactOrder(op, a, b, r));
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
/// what the host rounded it to.
fn exactOrder(op: ArithOp, a: f80, b: f80, r: f80) Order {
    const nearest = compute(f80, op, a, b);
    if (nearest != r) return std.math.order(nearest, r);
    if (a == 0 or b == 0) return .eq;
    if (r == 0 and op != .add and op != .sub or std.math.isInf(r)) return inexactOrder(r);
    switch (op) {
        .add, .sub => {
            const addend = if (op == .add) b else -b;
            const taken = r - a;
            return std.math.order((a - (r - taken)) + (addend - taken), 0);
        },
        .mul, .div => {
            // a / b is above r where b * r is below a.
            const magnitude = if (op == .mul) compareProduct(a, b, r) else compareProduct(b, r, a).invert();
            return if (std.math.signbit(r)) magnitude.invert() else magnitude;
        },
    }
}

/// How |a * b| compares to |near|, which a rounding error separates at most.
fn compareProduct(a: f80, b: f80, near: f80) Order {
    var mantissas: [3]u64 = undefined;
    var exponents: [3]i32 = undefined;
    for ([_]f80{ a, b, near }, &mantissas, &exponents) |x, *mantissa, *exponent| {
        const bits: u80 = @bitCast(x);
        mantissa.* = @truncate(bits);
        exponent.* = @max(@as(u15, @truncate(bits >> 64)), 1);
    }
    const product = @as(u128, mantissas[0]) * mantissas[1];
    // The unit of `near` in units of the product.
    const shift = exponents[2] - exponents[0] - exponents[1] + 16383 + 63;
    if (shift < 0 or shift > 127) return if (shift < 0) .eq else .lt;
    const whole = std.math.order(product >> @intCast(shift), mantissas[2]);
    return if (whole == .eq and product & ((@as(u128, 1) << @intCast(shift)) - 1) != 0) .gt else whole;
}

/// How the exact value compares to a zero it underflowed to or an infinity it
/// overflowed to.
fn inexactOrder(r: anytype) Order {
    return if ((r == 0) != std.math.signbit(r)) .gt else .lt;
}

/// Square root under rounding control `rc`.
pub fn sqrt(comptime T: type, rc: u2, x: T) T {
    if (builtin.cpu.arch == .x86 and T == f64) {
        const wide = @sqrt(@as(f80, x));
        if (roundOnce(T, rc, wide, if (std.math.isFinite(wide) and wide != 0) exactOrder(.div, x, wide, wide) else .eq)) |r| return r;
    }
    const r = stored(T, @sqrt(x));
    if (rc == 0 or !std.math.isFinite(r) or r == 0) return r;
    return redirect(T, rc, r, exactOrder(.div, x, r, r));
}

/// Narrows a wider float to `T` under rounding control `rc`.
pub fn narrow(comptime T: type, rc: u2, x: anytype) T {
    const r = stored(T, @floatCast(x));
    if (rc == 0 or !std.math.isFinite(x)) return r;
    return redirect(T, rc, r, std.math.order(x, r));
}

// Tests

const testing = std.testing;

test "fpu: float-to-int truncates and returns integer indefinite" {
    inline for (.{ i16, i32, i64 }) |T| {
        const min = std.math.minInt(T);
        const min_f: f64 = @floatFromInt(min);
        const max_excl = -min_f;
        try testing.expectEqual(@as(T, 0), toInt(T, 0b11, 0.0));
        try testing.expectEqual(@as(T, 0), toInt(T, 0b11, -0.0));
        try testing.expectEqual(@as(T, 1), toInt(T, 0b11, 1.9));
        try testing.expectEqual(@as(T, -1), toInt(T, 0b11, -1.9));
        try testing.expectEqual(@as(T, min), toInt(T, 0b11, min_f));
        try testing.expectEqual(@as(T, min), toInt(T, 0b11, min_f * 2));
        try testing.expectEqual(@as(T, min), toInt(T, 0b11, max_excl));
        try testing.expectEqual(@as(T, min), toInt(T, 0b11, std.math.nan(f64)));
        try testing.expectEqual(@as(T, min), toInt(T, 0b11, std.math.inf(f64)));
        try testing.expectEqual(@as(T, min), toInt(T, 0b11, -std.math.inf(f64)));
    }
    try testing.expectEqual(@as(i16, 32767), toInt(i16, 0b11, 32767.9));
    try testing.expectEqual(@as(i32, 2147483647), toInt(i32, 0b11, 2147483647.9));
    try testing.expectEqual(@as(i64, 9223372036854774784), toInt(i64, 0b11, 9223372036854774784.0));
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
            var fpu = FpuState{ .control_word = precision | @as(u16, @intCast(rc)) << 10 };
            const r: u80 = @bitCast(fpu.arith(.div, 1, 3));
            try testing.expectEqual(@as(u80, 0x3FFD) << 64 | want, r);
        }
    }
}
