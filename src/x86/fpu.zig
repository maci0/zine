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

    /// Reset FPU to initial state (FNINIT).
    pub fn init(self: *FpuState) void {
        self.top = 0;
        self.status_word = 0;
        self.control_word = 0x037F;
        self.tag_word = 0xFFFF;
        self.stack = @splat(0);
    }

    /// Push a value onto the FPU stack.
    pub fn push(self: *FpuState, val: f64) void {
        self.top -%= 1;
        self.stack[self.top] = val;
    }

    /// Pop the top of the FPU stack.
    pub fn pop(self: *FpuState) f64 {
        const val = self.stack[self.top];
        self.stack[self.top] = 0;
        self.top +%= 1;
        return val;
    }

    pub fn st(self: *const FpuState, i: u3) f64 {
        return self.stack[self.top +% i];
    }

    pub fn setSt(self: *FpuState, i: u3, val: f64) void {
        self.stack[self.top +% i] = val;
    }

    /// Get the status word with TOP field embedded.
    pub fn getStatusWord(self: *const FpuState) u16 {
        return (self.status_word & 0xC7FF) | (@as(u16, self.top) << 11);
    }
};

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
        if ((mant & 0x7FFF_FFFF_FFFF_FFFF) != 0) return std.math.nan(f64);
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
        lo_out.* = 0;
        hi_out.* = 0xC000_0000;
        se_out.* = 0x7FFF;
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
