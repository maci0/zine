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

/// Calculates the value of base raised to the power of exponent.
/// Implementation status: Fully implemented (wraps std.math.pow)
pub fn pow(base: f64, exponent: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64, w: f64) f64 {
            return std.math.pow(f64, v, w);
        }
    }.f, .{ base, exponent });
}

/// Calls `function` with the x87 rounding to 53 bits, as Windows starts every
/// process. The polynomials and argument reductions of the library functions
/// rely on it: with 64 bits, sin(100000) comes out as 0.99999996.
fn inDoublePrecision(comptime function: anytype, args: anytype) f64 {
    if (comptime !platform.is_x86) return @call(.auto, function, args);
    var control: u16 = undefined;
    asm volatile ("fnstcw (%[control])"
        :
        : [control] "r" (&control),
        : .{ .memory = true });
    defer asm volatile ("fldcw (%[control])"
        :
        : [control] "r" (&control),
        : .{ .memory = true });
    const double: u16 = 0x027F;
    // The target goes through the asm so that the call stays after it.
    const target = asm volatile ("fldcw (%[double])"
        : [target] "=r" (-> *const @TypeOf(function)),
        : [double] "r" (&double),
          [function] "0" (&function),
        : .{ .memory = true });
    return @call(.auto, target, args);
}

/// Implementation status: Fully implemented
pub fn sqrt(x: f64) callconv(.c) f64 {
    return @sqrt(x);
}

/// Implementation status: Fully implemented
pub fn sin(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return @sin(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn cos(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return @cos(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn tan(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return @tan(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn asin(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return std.math.asin(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn acos(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return std.math.acos(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn atan(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return std.math.atan(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn atan2(y: f64, x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64, w: f64) f64 {
            return std.math.atan2(v, w);
        }
    }.f, .{ y, x });
}

/// Implementation status: Fully implemented
pub fn exp(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return @exp(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn log(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return @log(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn log10(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return @log10(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn sinh(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return std.math.sinh(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn cosh(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return std.math.cosh(v);
        }
    }.f, .{x});
}

/// Implementation status: Fully implemented
pub fn tanh(x: f64) callconv(.c) f64 {
    return inDoublePrecision(struct {
        fn f(v: f64) f64 {
            return std.math.tanh(v);
        }
    }.f, .{x});
}

/// What MSVC calls for a maths function under /Oi: the operands, last in
/// ST(0), are replaced by the result. Exported as `intrinsicEntry`.
pub const intrinsics = .{
    ._CIpow = pow,
    ._CIfmod = fmod,
    ._CIatan2 = atan2,
    ._CIsqrt = sqrt,
    ._CIsin = sin,
    ._CIcos = cos,
    ._CItan = tan,
    ._CIasin = asin,
    ._CIacos = acos,
    ._CIatan = atan,
    ._CIexp = exp,
    ._CIlog = log,
    ._CIlog10 = log10,
    ._CIsinh = sinh,
    ._CIcosh = cosh,
    ._CItanh = tanh,
};

pub fn isBinary(comptime function: anytype) bool {
    return @typeInfo(@TypeOf(function)).@"fn".param_types.len == 2;
}

/// The address to export for an intrinsic. Native x86 code calls it; elsewhere
/// the dispatchers serve the name (RegisterHelper in x86/thunks.zig).
/// Implementation status: Fully implemented
pub fn intrinsicEntry(comptime function: anytype) usize {
    if (comptime !platform.is_x86) return @intFromPtr(&function);
    const unary =
        \\  sub $8, %%esp
        \\  fstpl (%%esp)
        \\  call %[function:P]
        \\  add $8, %%esp
        \\  ret
    ;
    const binary =
        \\  sub $16, %%esp
        \\  fstpl 8(%%esp)
        \\  fstpl (%%esp)
        \\  call %[function:P]
        \\  add $16, %%esp
        \\  ret
    ;
    return @intFromPtr(&struct {
        fn entry() callconv(.naked) void {
            asm volatile (if (isBinary(function)) binary else unary
                :
                : [function] "X" (&function),
            );
        }
    }.entry);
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

test "maths functions reach their values with the x87 as well" {
    const Case = struct { f: *const fn (f64) callconv(.c) f64, x: f64, want: f64 };
    const pi = std.math.pi;
    const inf = std.math.inf(f64);
    for ([_]Case{
        .{ .f = &sqrt, .x = 2, .want = 1.4142135623730951 },
        .{ .f = &sin, .x = 1, .want = 0.8414709848078965 },
        .{ .f = &sin, .x = 100000, .want = 0.035748797972016510 },
        .{ .f = &sin, .x = -1e22, .want = 0.8522008497671888 },
        .{ .f = &cos, .x = 2.5, .want = -0.8011436155469337 },
        .{ .f = &cos, .x = 100000, .want = -0.9993608074382125 },
        .{ .f = &cos, .x = 1e22, .want = 0.5232147853951389 },
        .{ .f = &tan, .x = 1, .want = 1.5574077246549023 },
        .{ .f = &tan, .x = 100, .want = -0.5872139151569290 },
        .{ .f = &asin, .x = 0.5, .want = pi / 6.0 },
        .{ .f = &asin, .x = -0.99, .want = -1.4292568534704693 },
        .{ .f = &acos, .x = -0.5, .want = 2.0 * pi / 3.0 },
        .{ .f = &acos, .x = 0.99, .want = 0.1415394733244273 },
        .{ .f = &atan, .x = -1, .want = -pi / 4.0 },
        .{ .f = &atan, .x = 1000, .want = 1.5697963271282298 },
        .{ .f = &exp, .x = 1, .want = std.math.e },
        .{ .f = &exp, .x = -50, .want = 1.9287498479639178e-22 },
        .{ .f = &exp, .x = 710, .want = inf },
        .{ .f = &log, .x = 10, .want = 2.302585092994046 },
        .{ .f = &log, .x = 1.0001, .want = 9.999500033329732e-05 },
        .{ .f = &log, .x = 0, .want = -inf },
        .{ .f = &log10, .x = 1000, .want = 3 },
        .{ .f = &log10, .x = 2, .want = 0.3010299956639812 },
        .{ .f = &sinh, .x = 1, .want = 1.1752011936438014 },
        .{ .f = &sinh, .x = -20, .want = -242582597.70489514 },
        .{ .f = &cosh, .x = 1, .want = 1.5430806348152437 },
        .{ .f = &tanh, .x = 0.5, .want = 0.46211715726000973 },
        .{ .f = &tanh, .x = -30, .want = -1 },
    }) |case| {
        const got = opaquely(case.f)(case.x);
        if (!std.math.approxEqRel(f64, case.want, got, 4e-16)) {
            std.debug.print("f({e}) = {e}, want {e}\n", .{ case.x, got, case.want });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(2.356194490192345, opaquely(&atan2)(1, -1));
    try std.testing.expectEqual(1.4142135623730951, opaquely(&pow)(2, 0.5));
    try std.testing.expectApproxEqRel(1.0715086071862673e301, opaquely(&pow)(2, 1000), 1e-15);
    for ([_]f64{ sqrt(-1), log(-1), asin(2), acos(2), sin(inf) }) |nan| try std.testing.expect(std.math.isNan(nan));
}

test "an intrinsic replaces its x87 operands" {
    if (comptime !platform.is_x86) return error.SkipZigTest;
    const operands = [_]f64{ 7, 3, 4 };
    var left: f64 = undefined;
    // 7 stays below pow(3, 4)
    const power = asm volatile (
        \\ fldl (%[x]); fldl 8(%[x]); fldl 16(%[x]); call *%[f]; fxch; fstpl (%[left])
        : [ret] "={st}" (-> f64),
        : [x] "{esi}" (&operands),
          [left] "{edi}" (&left),
          [f] "{ebx}" (intrinsicEntry(pow)),
        : .{ .eax = true, .ecx = true, .edx = true, .st1 = true, .st2 = true, .st3 = true, .st4 = true, .st5 = true, .st6 = true, .st7 = true, .cc = true, .memory = true });
    try std.testing.expectEqual(81, power);
    try std.testing.expectEqual(7, left);
}
