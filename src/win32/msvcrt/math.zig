const std = @import("std");

/// Implementation status: Partially implemented
pub fn controlfp(new: u32, mask: u32) callconv(.c) u32 {
    _ = new;
    _ = mask;
    return 0x9001f;
}

/// Implementation status: Stub
pub fn stub_setusermatherr(handler: *anyopaque) callconv(.c) void {
    _ = handler;
}

const platform = @import("../../platform.zig");

pub const ftol = if (platform.is_x86)
    &stub_ftol_x86
else if (platform.is_x86_64)
    &stub_ftol_x64
else
    &stub_ftol_generic;

/// Converts ST(0) as a C cast does, toward zero: FISTP rounds by the control
/// word, whose default is to nearest, so the store runs under its own.
fn stub_ftol_x86() callconv(.naked) void {
    asm volatile (
        \\  push %%ebp
        \\  mov %%esp, %%ebp
        \\  sub $12, %%esp
        \\  fnstcw -2(%%ebp)
        \\  movw -2(%%ebp), %%ax
        \\  orb $0x0C, %%ah
        \\  movw %%ax, -4(%%ebp)
        \\  fldcw -4(%%ebp)
        \\  fistpll -12(%%ebp)
        \\  fldcw -2(%%ebp)
        \\  mov -12(%%ebp), %%eax
        \\  mov -8(%%ebp), %%edx
        \\  mov %%ebp, %%esp
        \\  pop %%ebp
        \\  ret
    );
}

fn stub_ftol_x64() callconv(.c) i64 {
    // On x86_64 the _ftol thunk is called from the interpreter which
    // passes the f64 value as a regular C argument.
    // Native x87-calling-convention path only applies to 32-bit.
    return 0;
}

fn stub_ftol_generic() callconv(.c) i64 {
    // On WASM, _ftol is never called directly by native code.
    // The x86 interpreter handles it via the thunk mechanism.
    return 0;
}

/// `@ceil` and `@floor` are wrong here on x86: without SSE they call
/// compiler_rt, which rounds with `x + 2^52 - 2^52`, and the x87 keeps the
/// fraction in that sum. `@trunc` clears mantissa bits instead.
/// Implementation status: Fully implemented
pub fn ceil(x: f64) callconv(.c) f64 {
    const whole = @trunc(x);
    return if (whole < x) whole + 1 else whole;
}

/// Implementation status: Fully implemented
pub fn floor(x: f64) callconv(.c) f64 {
    const whole = @trunc(x);
    return if (whole > x) whole - 1 else whole;
}

/// Implementation status: Fully implemented
pub fn fmod(x: f64, y: f64) callconv(.c) f64 {
    return @rem(x, y);
}

/// Implementation status: Fully implemented
pub fn modf(x: f64, whole: *align(1) f64) callconv(.c) f64 {
    whole.* = @trunc(x);
    return std.math.copysign(if (std.math.isInf(x)) 0 else x - whole.*, x);
}

/// Implementation status: Fully implemented
pub fn frexp(x: f64, exponent: *align(1) i32) callconv(.c) f64 {
    const parts = std.math.frexp(x);
    exponent.* = parts.exponent;
    return parts.significand;
}

/// Implementation status: Fully implemented
pub fn ldexp(x: f64, exponent: i32) callconv(.c) f64 {
    return std.math.ldexp(x, exponent);
}

/// Calculates the value of base raised to the power of exp.
/// Implementation status: Fully implemented (wraps std.math.pow)
pub fn pow(base: f64, exp: f64) callconv(.c) f64 {
    return std.math.pow(f64, base, exp);
}

/// Calls the stub under test through a pointer the compiler cannot see
/// through: folding the call would hide what the target computes.
fn opaquely(f: anytype) @TypeOf(f) {
    var ptr = f;
    std.mem.doNotOptimizeAway(&ptr);
    return @as(*volatile @TypeOf(f), &ptr).*;
}

test "floor and ceil round every fraction on the x87 as well" {
    const inf = std.math.inf(f64);
    const cases = [_][3]f64{
        .{ -1.5, -2, -1 },                                           .{ 1.5, 1, 2 },     .{ -0.5, -1, -0.0 },
        .{ 0.5, 0, 1 },                                              .{ 2.7, 2, 3 },     .{ -2.7, -3, -2 },
        .{ -2, -2, -2 },                                             .{ 0.0, 0.0, 0.0 }, .{ -0.0, -0.0, -0.0 },
        .{ 1e300, 1e300, 1e300 },                                    .{ inf, inf, inf }, .{ -inf, -inf, -inf },
        .{ 4503599627370495.5, 4503599627370495, 4503599627370496 },
    };
    for (cases) |case| {
        // Bits, so that the sign of zero counts.
        try std.testing.expectEqual(@as(u64, @bitCast(case[1])), @as(u64, @bitCast(opaquely(&floor)(case[0]))));
        try std.testing.expectEqual(@as(u64, @bitCast(case[2])), @as(u64, @bitCast(opaquely(&ceil)(case[0]))));
    }
    try std.testing.expect(std.math.isNan(floor(std.math.nan(f64))) and std.math.isNan(ceil(std.math.nan(f64))));
}

test "_ftol truncates whatever the control word rounds to" {
    if (comptime !platform.is_x86) return error.SkipZigTest;
    for ([_]f64{ 2.7, -2.7, 1.5, -0.5, 5_000_000_000.9 }, [_]i64{ 2, -2, 1, 0, 5_000_000_000 }) |x, want| {
        const got = asm volatile ("fldl (%[x]); call *%[f]"
            : [got] "=A" (-> i64),
            : [x] "r" (&x),
              [f] "r" (&stub_ftol_x86),
            : .{ .st0 = true, .st1 = true, .cc = true, .memory = true });
        try std.testing.expectEqual(want, got);
    }
}

test "fmod, modf, frexp and ldexp split and scale doubles" {
    const inf = std.math.inf(f64);
    try std.testing.expectEqual(-1.5, fmod(-7.5, 2));
    try std.testing.expectEqual(1, fmod(0x1p900, 3));
    try std.testing.expectEqual(5, fmod(5, inf));
    try std.testing.expect(std.math.isNan(fmod(5, 0)) and std.math.isNan(fmod(inf, 2)));

    var whole: f64 = undefined;
    try std.testing.expectEqual(-0.25, modf(-3.25, &whole));
    try std.testing.expectEqual(-3, whole);
    try std.testing.expectEqual(0, modf(inf, &whole));
    try std.testing.expectEqual(inf, whole);
    try std.testing.expect(std.math.signbit(modf(-2, &whole)));

    var exponent: i32 = undefined;
    try std.testing.expectEqual(-0.75, frexp(-48, &exponent));
    try std.testing.expectEqual(6, exponent);
    try std.testing.expectEqual(0, frexp(0, &exponent));
    try std.testing.expectEqual(0, exponent);
    try std.testing.expectEqual(24, ldexp(0.75, 5));
    try std.testing.expectEqual(inf, ldexp(1, 5000));
}
