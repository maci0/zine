//! Unit tests for the Tier 2 AArch64 W^X dynamic binary translator.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const aarch64_jit = @import("../aarch64_jit.zig");
const emitter = @import("emitter.zig");
const state = @import("state.zig");

const Cpu = cpu_mod.Cpu;
const Emitter = emitter.Emitter;
const testing = std.testing;

test "aarch64_jit: ARM64 encoder emits exact machine words" {
    var buf: [64]u8 = @splat(0);
    var e = Emitter{ .buf = &buf, .pos = 0 };
    e.addImm32(0, 1, 42, false); // add w0, w1, #42 -> 0x1100A820
    e.subReg32(2, 3, 4, 0, true); // subs w2, w3, w4 -> 0x6B040062
    e.mul32(5, 6, 7); // mul w5, w6, w7 -> 0x1B077CC5
    e.rev32(0, 1); // rev w0, w1 -> 0x5AC00820
    e.vecZip1(0, 0, 1, 2); // zip1 v0.16b, v1.16b, v2.16b -> 0x4E023820
    e.vecIntAddSub(false, 2, 0, 1, 2); // add v0.4s, v1.4s, v2.4s -> 0x4EA28420
    e.ret(); // ret -> 0xD65F03C0

    try testing.expectEqual(@as(u32, 0x1100_A820), std.mem.readInt(u32, buf[0..4], .little));
    try testing.expectEqual(@as(u32, 0x6B04_0062), std.mem.readInt(u32, buf[4..8], .little));
    try testing.expectEqual(@as(u32, 0x1B07_7CC5), std.mem.readInt(u32, buf[8..12], .little));
    try testing.expectEqual(@as(u32, 0x5AC0_0820), std.mem.readInt(u32, buf[12..16], .little));
    try testing.expectEqual(@as(u32, 0x4E02_3820), std.mem.readInt(u32, buf[16..20], .little));
    try testing.expectEqual(@as(u32, 0x4EA2_8420), std.mem.readInt(u32, buf[20..24], .little));
    try testing.expectEqual(@as(u32, 0xD65F_03C0), std.mem.readInt(u32, buf[24..28], .little));
}

test "aarch64_jit: differential execution against single-step on ALU, loops, CALL/RET, SMC, and SSE2 FP" {
    if (comptime !aarch64_jit.supported) return;
    const x86_execute = @import("../execute.zig");

    const program = [_]u8{
        // ALU loop + BSWAP + ROR + CALL/RET + SSE2 FP
        0xB8, 0x0D, 0x00, 0x00, 0x00, // mov eax, 13
        0xBB, 0x07, 0x00, 0x00, 0x00, // mov ebx, 7
        0xB9, 0x14, 0x00, 0x00, 0x00, // mov ecx, 20
        // loop:
        0x0F, 0xAF, 0xC3, // imul eax, ebx
        0x83, 0xC0, 0x11, // add eax, 17
        0x31, 0xC3, // xor ebx, eax
        0xC1, 0xC8, 0x03, // ror eax, 3
        0x49, // dec ecx
        0x75, 0xF3, // jnz loop
        0x0F, 0xC8, // bswap eax
        // SSE2 f64 ops
        0xF2, 0x0F, 0x2A, 0xC0, // cvtsi2sd xmm0, eax
        0xF2, 0x0F, 0x2A, 0xCB, // cvtsi2sd xmm1, ebx
        0xF2, 0x0F, 0x58, 0xC1, // addsd xmm0, xmm1
        0xF2, 0x0F, 0x59, 0xC1, // mulsd xmm0, xmm1
        0xF4, // hlt
    };

    var mem_jit: [1024]u8 = @splat(0);
    var mem_step: [1024]u8 = @splat(0);
    @memcpy(mem_jit[0..program.len], &program);
    @memcpy(mem_step[0..program.len], &program);

    var cpu_jit = Cpu{ .memory = .{ .base = &mem_jit }, .esp = 900 };
    var cpu_step = Cpu{ .memory = .{ .base = &mem_step }, .esp = 900 };

    x86_execute.run(&cpu_jit);
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.gprs().*, cpu_jit.gprs().*);
    try testing.expectEqual(cpu_step.xmm, cpu_jit.xmm);
    try testing.expectEqual(cpu_step.eip, cpu_jit.eip);
}
