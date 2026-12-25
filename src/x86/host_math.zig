//! Math functions of the x86 host, replacing those of compiler_rt.
//!
//! The x86 build has no SSE, so `f32` and `f64` expressions carry the 64-bit
//! mantissa of the x87. compiler_rt rounds to an integer by adding and
//! subtracting 2^52 (or 2^23), which then keeps fraction bits: `@floor(-1.5)`
//! gives -1.5 and `@cos(100.25)` -0.0002. Its `f80` versions have no excess
//! precision, so the builtins go through those. compiler_rt exports its names
//! weakly; the strong ones here win.

const builtin = @import("builtin");
const std = @import("std");

const Function = enum { floor, ceil, round, sin, cos, tan, exp2 };

fn Wrapper(comptime T: type, comptime function: Function) type {
    return struct {
        fn call(x: T) callconv(.c) T {
            // Volatile, or LLVM shrinks the f80 call back to this function.
            var slot: f80 = x;
            const wide = @as(*volatile f80, &slot).*;
            return @floatCast(switch (function) {
                .floor => @floor(wide),
                .ceil => @ceil(wide),
                .round => @round(wide),
                .sin => @sin(wide),
                .cos => @cos(wide),
                .tan => @tan(wide),
                .exp2 => @exp2(wide),
            });
        }
    };
}

/// `sincos` and `sincosf`, which a sine and a cosine of one angle become.
fn SinCos(comptime T: type) type {
    return struct {
        fn call(x: T, sin: *T, cos: *T) callconv(.c) void {
            sin.* = Wrapper(T, .sin).call(x);
            cos.* = Wrapper(T, .cos).call(x);
        }
    };
}

comptime {
    if (builtin.cpu.arch == .x86) {
        for (.{ f32, f64 }, .{ "f", "" }) |T, suffix| {
            for (@typeInfo(Function).@"enum".field_names) |name| {
                @export(&Wrapper(T, @field(Function, name)).call, .{ .name = name ++ suffix });
            }
            @export(&SinCos(T).call, .{ .name = "sincos" ++ suffix });
        }
    }
}

test "host math: the builtins agree with exact values" {
    // Fails on x86 with compiler_rt's functions; other hosts use those.
    const Case = struct { function: Function, x: f64, want: f64 };
    const cases = [_]Case{
        .{ .function = .floor, .x = -1.5, .want = -2 },
        .{ .function = .floor, .x = 100.25, .want = 100 },
        .{ .function = .ceil, .x = -1.5, .want = -1 },
        .{ .function = .ceil, .x = 2.25, .want = 3 },
        .{ .function = .round, .x = 2.5, .want = 3 },
        .{ .function = .round, .x = -0.25, .want = -0.0 },
        .{ .function = .sin, .x = 100.25, .want = -0.27728285645485 },
        .{ .function = .cos, .x = 100.25, .want = 0.96078833127606 },
        .{ .function = .tan, .x = 2, .want = -2.18503986326152 },
        .{ .function = .exp2, .x = 2.5, .want = 5.65685424949238 },
    };
    inline for (.{ f32, f64 }) |T| {
        for (cases) |case| {
            errdefer std.debug.print("{t}({d}) as {s}\n", .{ case.function, case.x, @typeName(T) });
            var slot: T = @floatCast(case.x);
            const x = @as(*volatile T, &slot).*;
            const got: [2]T = switch (case.function) {
                inline else => |function| .{ Wrapper(T, function).call(x), switch (function) {
                    .floor => @floor(x),
                    .ceil => @ceil(x),
                    .round => @round(x),
                    .sin => @sin(x),
                    .cos => @cos(x),
                    .tan => @tan(x),
                    .exp2 => @exp2(x),
                } },
            };
            for (got) |value| try std.testing.expectApproxEqRel(@as(T, @floatCast(case.want)), value, if (T == f32) 1e-6 else 1e-12);
        }
    }
}
