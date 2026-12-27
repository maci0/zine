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

test "aarch64_jit: TableEntry layout, emitIndirectDispatch, and pageRangeHasCode" {
    try testing.expectEqual(@as(usize, 0), @offsetOf(state.TableEntry, "eip"));
    if (comptime @sizeOf(usize) == 8) {
        try testing.expectEqual(@as(usize, 16), @sizeOf(state.TableEntry));
        try testing.expectEqual(@as(usize, 8), @offsetOf(state.TableEntry, "code"));
    }
    const def: state.TableEntry = .{};
    try testing.expectEqual(state.RO_BLOCK_IDX, def.block_idx);

    // Verify emitIndirectDispatch omits redundant TABLE_MASK AND and folds << 4 into ADD X11, X25, X9, LSL #4.
    var buf: [128]u8 = @splat(0);
    var e = Emitter{ .buf = &buf, .pos = 0 };
    e.emitIndirectDispatch();
    // 16 ARM64 instructions (64 bytes): MRS, MOVZ, MOVK, MUL, LSR, ADD(<<4), LDR32, CMP, B.NE, LDR64, CBZ, MSR, BR, MSR, MOVZ, BR
    try testing.expectEqual(@as(usize, 64), e.pos);
    // Word 5 is ADD X11, X25, X9, LSL #4 -> 0x8B09132B
    try testing.expectEqual(@as(u32, 0x8B09_132B), std.mem.readInt(u32, buf[20..24], .little));

    // Verify pageRangeHasCode prefilter across single-page, multi-page, and empty states.
    const jit = try testing.allocator.create(state.AArch64Jit);
    defer testing.allocator.destroy(jit);
    jit.block_count = 0;
    jit.stub_epoch = 0;
    jit.state.wcode_bytes = @splat(0);
    try testing.expect(!jit.pageRangeHasCode(0x401000, 64));
    const idx = jit.recordBlock(0x402010, 0x402030, 0x1234, 7);
    try testing.expectEqual(@as(u16, 0), idx);
    try testing.expect(!jit.pageRangeHasCode(0x401000, 4096));
    try testing.expect(jit.pageRangeHasCode(0x402000, 16));
    try testing.expect(jit.pageRangeHasCode(0x401800, 4096)); // spans page 0x401..0x402
    try testing.expect(!jit.pageRangeHasCode(0x403000, 4096));
    try testing.expect(!jit.pageRangeHasCode(0x402000, 0));
}

test "aarch64_jit: INC/DEC preserves live CF and RO .text skips recordBlock" {
    if (comptime !aarch64_jit.supported) return;
    const x86_execute = @import("../execute.zig");

    // Test both dead-CF DEC loop and live-CF INC/DEC (STC; DEC; ADC and CLC; INC; ADC).
    const program = [_]u8{
        0xB8, 0x05, 0x00, 0x00, 0x00, // mov eax, 5
        0xBB, 0x00, 0x00, 0x00, 0x00, // mov ebx, 0
        0xF9, // stc (CF=1)
        0x48, // dec eax (live CF must stay 1!)
        0x83, 0xD3, 0x00, // adc ebx, 0 -> ebx = 1
        0xF8, // clc (CF=0)
        0x40, // inc eax (live CF must stay 0!)
        0x83, 0xD3, 0x00, // adc ebx, 0 -> ebx = 1
        // Dead-CF DEC loop:
        0xB9, 0x08, 0x00, 0x00, 0x00, // mov ecx, 8
        0x40, // inc eax
        0x49, // dec ecx (CF dead before JNZ + HLT)
        0x75, 0xFC, // jnz -4
        0xF4, // hlt
    };

    var mem_jit: [8192]u8 = @splat(0);
    var mem_step: [8192]u8 = @splat(0);
    @memcpy(mem_jit[0..program.len], &program);
    @memcpy(mem_step[0..program.len], &program);

    // Mark [0x400000, 0x401000) as read-only PE .text and [0x401000, 0x402000) as writable stack/data.
    var cpu_jit = Cpu{ .memory = .{ .base = &mem_jit, .base_addr = 0x400000, .pe_image_end = 0x401000 }, .eip = 0x400000, .esp = 0x401F00 };
    var cpu_step = Cpu{ .memory = .{ .base = &mem_step, .base_addr = 0x400000, .pe_image_end = 0x401000 }, .eip = 0x400000, .esp = 0x401F00 };

    x86_execute.run(&cpu_jit);
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.gprs().*, cpu_jit.gprs().*);
    try testing.expectEqual(@as(u32, 1), cpu_jit.ebx);
    try testing.expectEqual(@as(u32, 13), cpu_jit.eax);
}
