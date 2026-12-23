//! x86 FPU emulation.

// x87 FPU state for the x86 interpreter.
//
// Supports a broad set of x87 instructions including arithmetic (FADD,
// FMUL, FSUB, FDIV), loads/stores (FLD, FST, FILD, FISTP), comparisons
// (FCOM, FUCOM), and control (FNINIT, FNSTCW, FLDCW, FXCH, FCHS, FABS).

const std = @import("std");

pub const FpuState = struct {
    /// 8-entry register stack (ST(0)..ST(7)) stored as f64.
    stack: [8]f64 = @splat(0),

    /// Top of stack pointer (0-7).  ST(0) = stack[top].
    top: u3 = 0,

    /// FPU status word.
    status_word: u16 = 0,

    /// FPU control word.  Default: round to nearest, all exceptions masked.
    control_word: u16 = 0x037F,

    /// FPU tag word.  All entries initially empty (0xFFFF).
    tag_word: u16 = 0xFFFF,

    /// FILD m64 operands, by physical register, for those whose bit in
    /// `exact` is set. An f64 cannot hold every i64, and guests copy memory
    /// with FILD/FISTP pairs.
    ints: [8]i64 = @splat(0),
    exact: u8 = 0,

    /// Reset FPU to initial state (FNINIT).
    pub fn init(self: *FpuState) void {
        self.top = 0;
        self.status_word = 0;
        self.control_word = 0x037F;
        self.tag_word = 0xFFFF;
        self.stack = @splat(0);
        self.exact = 0;
    }

    /// Push a value onto the FPU stack.
    pub fn push(self: *FpuState, val: f64) void {
        self.top -%= 1;
        self.setSt(0, val);
    }

    /// Push an integer that `topInt` can give back exactly.
    pub fn pushInt(self: *FpuState, val: i64) void {
        self.push(@floatFromInt(val));
        self.ints[self.top] = val;
        self.exact |= @as(u8, 1) << self.top;
    }

    /// ST(0) as FILD loaded it; null once it holds anything else.
    pub fn topInt(self: *const FpuState) ?i64 {
        return if (self.exact >> self.top & 1 != 0) self.ints[self.top] else null;
    }

    /// Pop the top of the FPU stack.
    pub fn pop(self: *FpuState) f64 {
        const val = self.stack[self.top];
        self.free(0);
        self.top +%= 1;
        return val;
    }

    pub fn st(self: *const FpuState, i: u3) f64 {
        return self.stack[self.top +% i];
    }

    pub fn setSt(self: *FpuState, i: u3, val: f64) void {
        self.set(self.top +% i, val, 0b00);
    }

    /// Marks ST(i) empty (FFREE).
    pub fn free(self: *FpuState, i: u3) void {
        self.set(self.top +% i, 0, 0b11);
    }

    inline fn set(self: *FpuState, slot: u3, val: f64, tag: u16) void {
        self.stack[slot] = val;
        self.exact &= ~(@as(u8, 1) << slot);
        const shift = @as(u4, slot) * 2;
        self.tag_word = (self.tag_word & ~(@as(u16, 0b11) << shift)) | tag << shift;
    }

    /// The tag word as FNSTENV writes it: registers in use are told apart as
    /// valid (0), zero (1) and special (2).
    pub fn fullTagWord(self: *const FpuState) u16 {
        var tags = self.tag_word;
        for (self.stack, 0..) |val, slot| {
            const shift: u4 = @intCast(slot * 2);
            if (tags >> shift & 0b11 == 0b11) continue;
            const kind: u16 = if (val == 0) 1 else if (std.math.isNormal(val)) 0 else 2;
            tags = (tags & ~(@as(u16, 0b11) << shift)) | kind << shift;
        }
        return tags;
    }

    /// Replaces the condition codes C3, C2, C1 and C0 (status bits 14, 10, 9
    /// and 8).
    fn setConditions(self: *FpuState, c3: bool, c2: bool, c1: bool, c0: bool) void {
        self.status_word = (self.status_word & 0xB8FF) | @as(u16, @intFromBool(c3)) << 14 |
            @as(u16, @intFromBool(c2)) << 10 | @as(u16, @intFromBool(c1)) << 9 | @as(u16, @intFromBool(c0)) << 8;
    }

    /// FXAM: classifies ST(0), with its sign in C1.
    pub fn examine(self: *FpuState) void {
        const val = self.st(0);
        const empty = self.tag_word >> (@as(u4, self.top) * 2) & 0b11 == 0b11;
        const subnormal = val != 0 and @abs(val) < std.math.floatMin(f64);
        self.setConditions(
            empty or val == 0 or subnormal,
            !empty and val == val and val != 0,
            std.math.signbit(val),
            empty or !std.math.isFinite(val),
        );
    }

    /// D9 F0 to D9 FF: F2XM1 to FINCSTP, then (`high`) FPREM to FCOS.
    pub fn transcendental(self: *FpuState, high: bool, i: u3) void {
        const x = self.st(0);
        const y = self.st(1);
        if (high) switch (i) {
            0 => self.remainder(false), // FPREM
            1 => self.replaceTwo(y * (std.math.log1p(x) / std.math.ln2)), // FYL2XP1
            2 => self.setSt(0, sqrt(f64, self.rounding(), x)), // FSQRT
            3 => if (self.trigInRange(x)) { // FSINCOS
                self.setSt(0, @sin(x));
                self.push(@cos(x));
            },
            4 => self.setSt(0, roundPerRc(self.rounding(), x)), // FRNDINT
            5 => { // FSCALE: a power beyond +/-32767 saturates any f64
                const power: i32 = @intFromFloat(std.math.clamp(@trunc(y), -32768, 32768));
                self.setSt(0, if (y != y) y else if (x == 0) x else std.math.scalbn(x, power));
            },
            6 => if (self.trigInRange(x)) self.setSt(0, @sin(x)), // FSIN
            7 => if (self.trigInRange(x)) self.setSt(0, @cos(x)), // FCOS
        } else switch (i) {
            0 => self.setSt(0, std.math.expm1(x * std.math.ln2)), // F2XM1
            1 => self.replaceTwo(y * @log2(x)), // FYL2X
            2 => if (self.trigInRange(x)) { // FPTAN
                self.setSt(0, @tan(x));
                self.push(1);
            },
            3 => self.replaceTwo(std.math.atan2(y, x)), // FPATAN
            4 => { // FXTRACT
                const finite = std.math.isFinite(x) and x != 0;
                const exponent: f64 = if (finite) @floatFromInt(std.math.ilogb(x)) else if (x == 0) -std.math.inf(f64) else @abs(x);
                self.setSt(0, exponent);
                self.push(if (finite) std.math.scalbn(x, -std.math.ilogb(x)) else x);
            },
            5 => self.remainder(true), // FPREM1
            6 => self.top -%= 1, // FDECSTP
            7 => self.top +%= 1, // FINCSTP
        }
    }

    /// Rounding-control field of the control word.
    pub fn rounding(self: *const FpuState) u2 {
        return @truncate(self.control_word >> 10);
    }

    /// Pops ST(0) and overwrites the ST(1) below it.
    fn replaceTwo(self: *FpuState, val: f64) void {
        _ = self.pop();
        self.setSt(0, val);
    }

    /// The trigonometric operand range: outside it C2 is set and the stack is
    /// left alone.
    fn trigInRange(self: *FpuState, x: f64) bool {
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
        var rem = @rem(a, b);
        // The quotient modulo 8; the division is exact but for rounding.
        var quotient: u8 = if (rem != rem or std.math.isInf(b)) 0 else @intFromFloat(@round((@rem(a, 8 * b) - rem) / b));
        if (nearest and (rem > b - rem or rem == b - rem and quotient & 1 != 0)) {
            rem -= b;
            quotient += 1;
        }
        self.setSt(0, if (std.math.signbit(self.st(0))) -rem else rem);
        self.setConditions(quotient & 2 != 0, false, quotient & 1 != 0, quotient & 4 != 0);
    }

    /// Get the status word with TOP field embedded.
    pub fn getStatusWord(self: *const FpuState) u16 {
        return (self.status_word & 0xC7FF) | (@as(u16, self.top) << 11);
    }
};

/// FLD1, FLDL2T, FLDL2E, FLDPI, FLDLG2, FLDLN2 and FLDZ (D9 E8 to D9 EE).
pub const constants = [_]f64{ 1, 3.321928094887362347870319429489390176, std.math.log2e, std.math.pi, 0.301029995663981195213738894724493027, std.math.ln2, 0 };

/// Round to integer per an x87/SSE rounding-control field: 00 nearest-even
/// (the default), 01 down, 10 up, 11 toward zero.
pub fn roundPerRc(rc: u2, val: f64) f64 {
    return switch (rc) {
        0b00 => roundHalfEven(val),
        0b01 => @floor(val),
        0b10 => @ceil(val),
        0b11 => @trunc(val),
    };
}

/// Convert per an x87 control word's rounding-control field (bits 10-11):
/// the guest's FLDCW setting governs FISTP and `_ftol` alike. Routing
/// `_ftol` through the bare truncating conversion below dropped the RC:
/// with RC=up a ST(0) of 1.9 read back 1 where the hardware stub's
/// `fistpll` gives 2, and a 3.5 tie under the default RC=nearest-even
/// read back 3 instead of 4. NaN/out-of-range still yield the integer
/// indefinite (most-negative), never a clamp.
pub fn ftolFromControlWord(control_word: u16, val: f64) i64 {
    const rc: u2 = @truncate(control_word >> 10);
    return safeFloatToInt(i64, roundPerRc(rc, val));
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

/// Decode an x87 80-bit extended-precision value (64-bit mantissa with
/// explicit integer bit, u16 sign+exponent biased by 16383) to the f64
/// the stack holds. FLD m80 of 1.0L (mantissa 0x8000...0, exponent field
/// 0x3FFF) read as an f64 bit pattern gave -0.0 before this. Scaling by
/// powers of two is exact, and scalbn saturates to Inf/0 for exponents
/// beyond the f64 range exactly as the nearest f64 result requires.
pub fn decodeExtended(lo: u32, hi: u32, se: u16) f64 {
    const mant: u64 = (@as(u64, hi) << 32) | lo;
    if (mant == 0) return if ((se & 0x8000) != 0) -@as(f64, 0.0) else 0.0;
    const exp_field: i32 = se & 0x7FFF;
    if (exp_field == 0x7FFF) {
        // A NaN keeps its sign and the top of its payload, made quiet.
        if ((mant & 0x7FFF_FFFF_FFFF_FFFF) != 0) return @bitCast(@as(u64, se & 0x8000) << 48 | 0x7FF8 << 48 | (mant & 0x7FFF_FFFF_FFFF_FFFF) >> 11);
        return if ((se & 0x8000) != 0) -std.math.inf(f64) else std.math.inf(f64);
    }
    // mant / 2^63 in [1, 2) for normals, built from exact chunks so no
    // rounding is lost beyond the final f64 conversion.
    var result: f64 = @as(f64, @floatFromInt(mant >> 32)) * 0x1p-31 + @as(f64, @floatFromInt(mant & 0xFFFF_FFFF)) * 0x1p-63;
    result = std.math.scalbn(result, exp_field - 16383);
    return if ((se & 0x8000) != 0) -result else result;
}

/// Encode an f64 stack value as 80-bit extended precision (explicit
/// integer bit, exponent biased by 16383). FSTP m80 wrote the raw f64
/// bits plus a zero exponent field, turning 1.0 into +0.0L on read-back.
pub fn encodeExtended(val: f64, lo_out: *u32, hi_out: *u32, se_out: *u16) void {
    if (std.math.isNan(val)) {
        const payload = @as(u64, @bitCast(val)) << 11 | 0xC000 << 48;
        lo_out.* = @truncate(payload);
        hi_out.* = @truncate(payload >> 32);
        se_out.* = if (std.math.signbit(val)) 0xFFFF else 0x7FFF;
        return;
    }
    if (std.math.isInf(val)) {
        lo_out.* = 0;
        hi_out.* = 0x8000_0000;
        se_out.* = if (val < 0) 0xFFFF else 0x7FFF;
        return;
    }
    if (val == 0) {
        lo_out.* = 0;
        hi_out.* = 0;
        se_out.* = if (std.math.signbit(val)) 0x8000 else 0;
        return;
    }
    const bits: u64 = @bitCast(@abs(val));
    const exp_field: i32 = @intCast((bits >> 52) & 0x7FF);
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    var mant: u64 = undefined;
    var exp: i32 = undefined;
    if (exp_field == 0) {
        // Invariant: value == (mant / 2^63) * 2^exp. Subnormal f64 is
        // frac * 2^-1074, so exp starts at -1011; each left shift of mant
        // costs one exponent step to keep the invariant (exact).
        mant = frac;
        exp = -1011;
        while ((mant & (@as(u64, 1) << 63)) == 0) : (mant <<= 1) exp -= 1;
    } else {
        mant = (frac | (@as(u64, 1) << 52)) << 11;
        exp = exp_field - 1023;
    }
    lo_out.* = @truncate(mant);
    hi_out.* = @truncate(mant >> 32);
    const biased: u16 = @intCast(exp + 16383);
    se_out.* = if (std.math.signbit(val)) biased | 0x8000 else biased;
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

/// Holds a product of two `T`s exactly.
fn Wide(comptime T: type) type {
    return if (T == f32) f64 else f128;
}

pub const ArithOp = enum { add, sub, mul, div };

/// One arithmetic operation under rounding control `rc`.
pub inline fn arith(comptime T: type, rc: u2, op: ArithOp, a: T, b: T) T {
    const r = switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
    };
    return if (rc == 0) r else arithDirected(T, rc, op, a, b, r);
}

noinline fn arithDirected(comptime T: type, rc: u2, op: ArithOp, a: T, b: T, r: T) T {
    if (!std.math.isFinite(a) or !std.math.isFinite(b)) return r;
    const exact: std.math.Order = switch (op) {
        .add, .sub => blk: {
            const addend = if (op == .add) b else -b;
            if (std.math.isInf(r)) break :blk std.math.order(0, r);
            // An exact zero from operands of opposite sign is -0 only when
            // rounding down.
            if (r == 0 and rc == 0b01 and std.math.signbit(a) != std.math.signbit(addend)) return -0.0;
            const taken = r - a;
            break :blk std.math.order((a - (r - taken)) + (addend - taken), 0);
        },
        .mul => std.math.order(@as(Wide(T), a) * b, r),
        .div => blk: {
            if (b == 0) return r;
            const order = std.math.order(a, @as(Wide(T), r) * b);
            break :blk if (b < 0) order.invert() else order;
        },
    };
    return redirect(T, rc, r, exact);
}

/// Square root under rounding control `rc`.
pub fn sqrt(comptime T: type, rc: u2, x: T) T {
    const r = @sqrt(x);
    if (rc == 0 or !std.math.isFinite(r)) return r;
    return redirect(T, rc, r, std.math.order(x, @as(Wide(T), r) * r));
}

/// Narrows to single precision under rounding control `rc`.
pub fn toSingle(rc: u2, x: f64) f32 {
    const r: f32 = @floatCast(x);
    if (rc == 0 or !std.math.isFinite(x)) return r;
    return redirect(f32, rc, r, std.math.order(x, r));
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

test "fpu: 80-bit extended decode/encode round-trips real values" {
    try testing.expectEqual(@as(f64, 1.0), decodeExtended(0, 0x8000_0000, 0x3FFF));
    try testing.expectEqual(@as(f64, -2.0), decodeExtended(0, 0x8000_0000, 0xC000));
    try testing.expectEqual(@as(f64, 0.5), decodeExtended(0, 0x8000_0000, 0x3FFE));
    try testing.expectApproxEqAbs(@as(f64, 3.141592653589793), decodeExtended(0x2168C000, 0xC90F_DAA2, 0x4000), 1e-15);
    try testing.expectEqual(@as(f64, 0.0), decodeExtended(0, 0, 0));
    const neg_zero = decodeExtended(0, 0, 0x8000);
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(neg_zero)));
    try testing.expectEqual(std.math.inf(f64), decodeExtended(0, 0x8000_0000, 0x7FFF));
    try testing.expect(std.math.isNan(decodeExtended(0, 0xC000_0000, 0x7FFF)));
    try testing.expectEqual(std.math.inf(f64), decodeExtended(0, 0x8000_0000, 0x7FFE));
    try testing.expectEqual(@as(f64, 0.0), decodeExtended(0, 0x8000_0000, 0));
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    var se: u16 = undefined;
    encodeExtended(1.0, &lo, &hi, &se);
    try testing.expectEqual(@as(u32, 0), lo);
    try testing.expectEqual(@as(u32, 0x8000_0000), hi);
    try testing.expectEqual(@as(u16, 0x3FFF), se);
    const samples = [_]f64{ 0.0, -0.0, 1.0, -1.0, 0.5, -2.5, 3.141592653589793, 1e300, 1e-300, 5e-324, 1.7976931348623157e308 };
    for (samples) |x| {
        encodeExtended(x, &lo, &hi, &se);
        try testing.expectEqual(@as(u64, @bitCast(x)), @as(u64, @bitCast(decodeExtended(lo, hi, se))));
    }
    encodeExtended(std.math.inf(f64), &lo, &hi, &se);
    try testing.expect(std.math.isPositiveInf(decodeExtended(lo, hi, se)));
    encodeExtended(std.math.nan(f64), &lo, &hi, &se);
    try testing.expect(std.math.isNan(decodeExtended(lo, hi, se)));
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
    try testing.expectEqual(@as(f64, 2.0), fpu.st(0));
    try testing.expectEqual(@as(f64, 1.0), fpu.st(1));
    try testing.expectEqual(@as(f64, 2.0), fpu.pop());
    try testing.expectEqual(@as(f64, 1.0), fpu.st(0));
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
    try testing.expectEqual(@as(f64, 42.0), fpu.st(1));
    try testing.expectEqual(@as(f64, 0.0), fpu.st(0));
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
    try testing.expectEqual(@as(f64, 7.0), fpu.st(0));
    // Pop all 8
    var j: u3 = 0;
    while (true) {
        _ = fpu.pop();
        if (j == 7) break;
        j += 1;
    }
    try testing.expectEqual(@as(u3, 0), fpu.top);
}
