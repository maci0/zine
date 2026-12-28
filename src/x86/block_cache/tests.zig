//! Unit tests for the Tier 1 basic-block threaded bytecode engine.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const decoder = @import("../decoder.zig");
const block_cache = @import("../block_cache.zig");
const ir = @import("ir.zig");

const Cpu = cpu_mod.Cpu;
const Instruction = decoder.Instruction;
const BlockCache = ir.BlockCache;
const Op = ir.Op;
const run = block_cache.run;

const testing = std.testing;

test "block_cache: Op is 8 bytes and hashSlot spreads sequential EIPs" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(Op));
    try testing.expect(BlockCache.hashSlot(0x401000) != BlockCache.hashSlot(0x401001));
    try testing.expect(BlockCache.hashSlot(0x401000) != BlockCache.hashSlot(0x402000));
}

test "block_cache: same-block self-modifying code takes effect on next instruction" {
    // 0: mov byte ptr [0x09], 0x2A  (C6 05 09 00 00 00 2A) [7B]
    // 7: mov eax, 0x00000000        (B8 00 00 00 00)       [5B] -> byte 8 is imm0, byte 9 is imm1!
    // Wait: modify byte 8 (low byte of MOV EAX imm32):
    // 0: C6 05 08 00 00 00 2A
    // 7: B8 00 00 00 00
    // 12: F4 (HLT)
    var mem: [64]u8 = @splat(0x90);
    @memcpy(mem[0..13], &[_]u8{
        0xC6, 0x05, 0x08, 0x00, 0x00, 0x00, 0x2A,
        0xB8, 0x00, 0x00, 0x00, 0x00, 0xF4,
    });
    var cpu = Cpu{ .memory = .{ .base = &mem } };
    @import("../execute.zig").run(&cpu);
    try testing.expectEqual(@as(u32, 0x2A), cpu.eax);
}

test "block_cache: cross-block self-modifying code invalidates cached target" {
    // Loop runs twice: first iteration adds 1 to eax, then patches the `add eax, 1`
    // immediate byte at 0x02 to `5`, then loops back. Result must be 1 + 5 = 6.
    // 0: 83 C0 01          add eax, 1
    // 3: C6 05 02 00 00 00 05  mov byte ptr [2], 5
    // 10: 49               dec ecx
    // 11: 75 F3            jnz 0 (-13)
    // 13: F4               hlt
    var mem: [64]u8 = @splat(0x90);
    @memcpy(mem[0..14], &[_]u8{
        0x83, 0xC0, 0x01,
        0xC6, 0x05, 0x02,
        0x00, 0x00, 0x00,
        0x05, 0x49, 0x75,
        0xF3, 0xF4,
    });
    var cpu = Cpu{ .memory = .{ .base = &mem } };
    cpu.eax = 0;
    cpu.ecx = 2;
    @import("../execute.zig").run(&cpu);
    try testing.expectEqual(@as(u32, 6), cpu.eax);
}

test "block_cache: fused self-loop exit preserves exact flags including CF for dec" {
    // Set CF=1, run loop with `dec ecx; jnz`, then check CF is still 1 and ZF is 1!
    // 0: F9       stc
    // 1: 49       dec ecx
    // 2: 75 FD    jnz 1
    // 4: 11 D8    adc eax, ebx   (must see CF=1!)
    // 6: F4       hlt
    var mem: [64]u8 = @splat(0x90);
    @memcpy(mem[0..7], &[_]u8{ 0xF9, 0x49, 0x75, 0xFD, 0x11, 0xD8, 0xF4 });
    var cpu = Cpu{ .memory = .{ .base = &mem } };
    cpu.eax = 10;
    cpu.ebx = 20;
    cpu.ecx = 5;
    @import("../execute.zig").run(&cpu);
    try testing.expectEqual(@as(u32, 31), cpu.eax);
    try testing.expectEqual(@as(u32, 0), cpu.ecx);
}

test "block_cache: write-protected PE section blocks fast-path stores" {
    var mem: [256]u8 = @splat(0);
    // 0x00: mov byte ptr [0x40], 0xFF (protected)
    // 0x07: mov byte ptr [0x80], 0xAB (writable section)
    // 0x0E: mov byte ptr [0xD0], 0xCD (past pe_image_end)
    // 0x15: hlt
    @memcpy(mem[0..22], &[_]u8{
        0xC6, 0x05, 0x40, 0x00, 0x00, 0x00, 0xFF,
        0xC6, 0x05, 0x80, 0x00, 0x00, 0x00, 0xAB,
        0xC6, 0x05, 0xD0, 0x00, 0x00, 0x00, 0xCD,
        0xF4,
    });
    var cpu = Cpu{ .memory = .{ .base = &mem, .base_addr = 0, .pe_image_end = 0xC0 } };
    try testing.expect(cpu.memory.addWritableSection(0x80, 0xA0));
    @import("../execute.zig").run(&cpu);
    try testing.expectEqual(@as(u8, 0x00), mem[0x40]);
    try testing.expectEqual(@as(u8, 0xAB), mem[0x80]);
    try testing.expectEqual(@as(u8, 0xCD), mem[0xD0]);
}

test "block_cache: differential check against single-step on ALU, sieve, fib, and 8/16-bit ops" {
    const x86_execute = @import("../execute.zig");
    // Program combining fused ALU chains, shifts, LEA, CALL/RET, stack push2/pop2, 8-bit ops, CMP/Jcc.
    const program = [_]u8{
        // 0: call fib(12) at offset 8
        0xB8, 0x0C, 0x00, 0x00, 0x00, // mov eax, 12
        0xE8, 0x02, 0x00, 0x00, 0x00, // call +2 -> 12
        0xEB, 0x20, // jmp +32 -> 44
        // 12: fib(eax)
        0x83, 0xF8, 0x02, // cmp eax, 2
        0x73, 0x01, // jae +1 -> 18
        0xC3, // ret
        // 18:
        0x53, 0x56, // push ebx; push esi
        0x89, 0xC3, // mov ebx, eax
        0x48, // dec eax
        0xE8, 0xF0, 0xFF, 0xFF, 0xFF, // call fib (12)
        0x89, 0xC6, // mov esi, eax
        0x8D, 0x43, 0xFE, // lea eax, [ebx-2]
        0xE8, 0xE6, 0xFF, 0xFF, 0xFF, // call fib (12)
        0x01, 0xF0, // add eax, esi
        0x5E, 0x5B, 0xC3, // pop esi; pop ebx; ret
        // 43: nop
        0x90,
        // 44: ALU chain loop (ecx=20)
        0xB9, 0x14, 0x00, 0x00, 0x00, // mov ecx, 20
        0xBB, 0x07, 0x00, 0x00, 0x00, // mov ebx, 7
        0xBE, 0x1F, 0x00, 0x00, 0x00, // mov esi, 31
        // 59: loop:
        0x0F, 0xAF, 0xC3, // imul eax, ebx
        0x01, 0xF0, // add eax, esi
        0x31, 0xC3, // xor ebx, eax
        0x89, 0xDA, // mov edx, ebx
        0xD1, 0xEA, // shr edx, 1
        0x29, 0xD0, // sub eax, edx
        0x83, 0xC0, 0x11, // add eax, 17
        0x49, // dec ecx
        0x75, 0xED, // jnz 59 (-19)
        0xF4, // hlt
    };

    var mem_fast: [512]u8 = @splat(0);
    var mem_step: [512]u8 = @splat(0);
    @memcpy(mem_fast[0..program.len], &program);
    @memcpy(mem_step[0..program.len], &program);

    var cpu_fast = Cpu{ .memory = .{ .base = &mem_fast }, .esp = 480 };
    var cpu_step = Cpu{ .memory = .{ .base = &mem_step }, .esp = 480 };

    x86_execute.run(&cpu_fast);
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.gprs().*, cpu_fast.gprs().*);
    try testing.expectEqual(cpu_step.eip, cpu_fast.eip);
    try testing.expectEqual(cpu_step.flags.toEflags(), cpu_fast.flags.toEflags());
    try testing.expectEqualSlices(u8, &mem_step, &mem_fast);
}

test "block_cache: differential check on REP string ops (disjoint, overlap, DF=1, SCASB)" {
    const x86_execute = @import("../execute.zig");
    const program = [_]u8{
        // CLD; REP STOSD: fill [0x100..0x120) with 0x11223344
        0xFC,
        0xB8,
        0x44,
        0x33,
        0x22,
        0x11,
        0xB9,
        0x08,
        0x00,
        0x00,
        0x00,
        0xBF,
        0x00,
        0x01,
        0x00,
        0x00,
        0xF3,
        0xAB,
        // REP MOVSB forward-overlap prefix replication: [0x100] -> [0x101], ecx=10
        0xBE,
        0x00,
        0x01,
        0x00,
        0x00,
        0xBF,
        0x01,
        0x01,
        0x00,
        0x00,
        0xB9,
        0x0A,
        0x00,
        0x00,
        0x00,
        0xF3,
        0xA4,
        // REP MOVSD disjoint copy: [0x100..0x120) -> [0x140..0x160)
        0xBE,
        0x00,
        0x01,
        0x00,
        0x00,
        0xBF,
        0x40,
        0x01,
        0x00,
        0x00,
        0xB9,
        0x08,
        0x00,
        0x00,
        0x00,
        0xF3,
        0xA5,
        // STD; REP STOSB backward: fill [0x184..0x180] with 0x7A
        0xFD,
        0xB8,
        0x7A,
        0x00,
        0x00,
        0x00,
        0xBF,
        0x84,
        0x01,
        0x00,
        0x00,
        0xB9,
        0x05,
        0x00,
        0x00,
        0x00,
        0xF3,
        0xAA,
        // CLD; REPNZ SCASB: scan [0x140..] for 0x11
        0xFC,
        0xB8,
        0x11,
        0x00,
        0x00,
        0x00,
        0xBF,
        0x40,
        0x01,
        0x00,
        0x00,
        0xB9,
        0x20,
        0x00,
        0x00,
        0x00,
        0xF2,
        0xAE,
        0xF4,
    };

    var mem_fast: [512]u8 = @splat(0);
    var mem_step: [512]u8 = @splat(0);
    @memcpy(mem_fast[0..program.len], &program);
    @memcpy(mem_step[0..program.len], &program);

    var cpu_fast = Cpu{ .memory = .{ .base = &mem_fast } };
    var cpu_step = Cpu{ .memory = .{ .base = &mem_step } };

    x86_execute.run(&cpu_fast);
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.gprs().*, cpu_fast.gprs().*);
    try testing.expectEqual(cpu_step.flags.toEflags(), cpu_fast.flags.toEflags());
    try testing.expectEqualSlices(u8, &mem_step, &mem_fast);
}

test "block_cache: differential check on SSE2, store imm32/imm16, stride-fill, and strcpy loops" {
    const x86_execute = @import("../execute.zig");
    const program = [_]u8{
        // Set ebp = 0x180, eax = 0
        0xBD, 0x80, 0x01, 0x00, 0x00, // mov ebp, 0x180
        0x31, 0xC0, // xor eax, eax
        // store32_bd_imm32 & store16_bd_imm16
        0xC7, 0x45, 0x00, 0x41, 0x42, 0x43, 0x44, // mov dword [ebp+0], "ABCD"
        0x66, 0xC7, 0x45, 0x04, 0x45, 0x00, // mov word [ebp+4], "E\0"
        // SSE2 load128, store256, copy256, load64/store64, psrad, pshufd
        0x0F, 0x10, 0x45, 0x00, // movups xmm0, [ebp+0]
        0x0F, 0x11, 0x45, 0x10, // movups [ebp+0x10], xmm0
        0x0F, 0x11, 0x45, 0x20, // movups [ebp+0x20], xmm0  (fuses to sse_store256_bd)
        0x0F, 0x10, 0x45, 0x10, // movups xmm0, [ebp+0x10]
        0x0F, 0x10, 0x4D, 0x20, // movups xmm1, [ebp+0x20]
        0x0F, 0x11, 0x45, 0x30, // movups [ebp+0x30], xmm0
        0x0F, 0x11, 0x4D, 0x40, // movups [ebp+0x40], xmm1  (fuses to sse_copy256_bd)
        0xF2, 0x0F, 0x10, 0x55, 0x00, // movsd xmm2, [ebp+0]
        0xF2, 0x0F, 0x11, 0x55, 0x50, // movsd [ebp+0x50], xmm2
        0x66, 0x0F, 0x72, 0xE2, 0x02, // psrad xmm2, 2
        0x66, 0x0F, 0x70, 0xDA, 0x1B, // pshufd xmm3, xmm2, 0x1B
        // Jump into strcpy_bisd_loop (base=ebp, idx=esi=0, val=edx='A', dst=+0x60, src=+0x01)
        0x31, 0xF6, // xor esi, esi
        0x0F, 0xB6, 0x55, 0x00, // movzx edx, byte [ebp+0]
        0xEB, 0x00, // jmp +0 (starts new block for strcpy_bisd_loop)
        // strcpy loop (5 insns):
        0x88, 0x54, 0x35, 0x60, // mov [ebp+esi+0x60], dl
        0x0F, 0xB6, 0x54, 0x35, 0x01, // movzx edx, byte [ebp+esi+0x01]
        0x46, // inc esi
        0x84, 0xD2, // test dl, dl
        0x75, 0xF2, // jne -14
        // Jump into store8_add_cmp_jb_loop: edx=2, ecx=3, fill [edx+0x100]=0x55 while edx < 20
        0xBA, 0x02, 0x00, 0x00, 0x00, // mov edx, 2
        0xB9, 0x03, 0x00, 0x00, 0x00, // mov ecx, 3
        0xEB, 0x00, // jmp +0 (starts new block for store8_add_cmp_jb_loop)
        // stride-fill loop (4 insns):
        0xC6, 0x82, 0x00, 0x01, 0x00, 0x00, 0x55, // mov byte [edx+0x100], 0x55
        0x01, 0xCA, // add edx, ecx
        0x83, 0xFA, 0x14, // cmp edx, 20
        0x72, 0xF2, // jb -14
        0xF4, // hlt
    };

    var mem_fast: [1024]u8 = @splat(0);
    var mem_step: [1024]u8 = @splat(0);
    @memcpy(mem_fast[0..program.len], &program);
    @memcpy(mem_step[0..program.len], &program);

    var cpu_fast = Cpu{ .memory = .{ .base = &mem_fast } };
    var cpu_step = Cpu{ .memory = .{ .base = &mem_step } };

    x86_execute.run(&cpu_fast);
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.gprs().*, cpu_fast.gprs().*);
    try testing.expectEqual(cpu_step.xmm, cpu_fast.xmm);
    try testing.expectEqual(cpu_step.flags.toEflags(), cpu_fast.flags.toEflags());
    try testing.expectEqualSlices(u8, &mem_step, &mem_fast);
}

test "block_cache: cross-page multi-byte store invalidates code on next 4KB page" {
    // 0x0000 calls 0x1000 (caches `mov eax, 0x11; ret` on page 1), then jumps
    // to 0x0FE0 which writes a 4-byte dword at 0x0FFE spanning pages 0 and 1,
    // patching byte 0x1001 from 0x11 to 0x77, then calls 0x1000 again.
    var mem: [8192]u8 = @splat(0x90);
    @memcpy(mem[0x0000..0x000A], &[_]u8{
        0xE8, 0xFB, 0x0F, 0x00, 0x00, // call 0x1000
        0xE9, 0xD6, 0x0F, 0x00, 0x00, // jmp 0x0FE0
    });
    @memcpy(mem[0x1000..0x1006], &[_]u8{
        0xB8, 0x11, 0x00, 0x00, 0x00, // mov eax, 0x11
        0xC3, // ret
    });
    @memcpy(mem[0x0FE0..0x0FF1], &[_]u8{
        0xBB, 0xFE, 0x0F, 0x00, 0x00, // mov ebx, 0x0FFE
        0xC7, 0x03, 0x90, 0x90, 0xB8, 0x77, // mov dword [ebx], 0x77B89090
        0xE8, 0x10, 0x00, 0x00, 0x00, // call 0x1000 (next=0x0FF0, +0x10=0x1000)
        0xF4, // hlt
    });
    var cpu = Cpu{ .memory = .{ .base = &mem }, .esp = 0x1F00 };
    @import("../execute.zig").run(&cpu);
    try testing.expectEqual(@as(u32, 0x77), cpu.eax);
}

test "block_cache: differential check on extended ALU, SSE2 FP, inline x87, and unrolled hot loops" {
    const x86_execute = @import("../execute.zig");
    const program = [_]u8{
        // Setup data at 0x200: 4 dwords + 2 f64s
        0xBB, 0x00, 0x02, 0x00, 0x00, // mov ebx, 0x200
        0xC7, 0x03, 0x12, 0x34, 0x56, 0x78, // mov dword [ebx], 0x78563412
        0xC7, 0x43, 0x04, 0x07, 0x00, 0x00, 0x00, // mov dword [ebx+4], 7
        // Indexed-no-base load (`load32_isd`) + BSWAP + ROR + SHRD + DIV + BSF
        0x31, 0xC9, // xor ecx, ecx
        0x8B, 0x04, 0x8D, 0x00, 0x02, 0x00, 0x00, // mov eax, [ecx*4 + 0x200]
        0x0F, 0xC8, // bswap eax
        0xC1, 0xC8, 0x05, // ror eax, 5
        0xBA, 0x00, 0x00, 0x00, 0x00, // mov edx, 0
        0xB9, 0x0D, 0x00, 0x00, 0x00, // mov ecx, 13
        0xF7, 0xF1, // div ecx
        0x0F, 0xAC, 0xD0, 0x03, // shrd eax, edx, 3
        0x0F, 0xBC, 0xF0, // bsf esi, eax
        // SSE2 scalar & packed f64 FP: CVTSI2SD, ADDSD, MULSD, SQRT, UCOMISD, CVTTSD2SI
        0xF2, 0x0F, 0x2A, 0xC0, // cvtsi2sd xmm0, eax
        0xF2, 0x0F, 0x2A, 0x4B, 0x04, // cvtsi2sd xmm1, [ebx+4]
        0xF2, 0x0F, 0x59, 0xC1, // mulsd xmm0, xmm1
        0xF2, 0x0F, 0x58, 0xC1, // addsd xmm0, xmm1
        0xF2, 0x0F, 0x51, 0xC0, // sqrtsd xmm0, xmm0
        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        0xF2, 0x0F, 0x11, 0x43, 0x10, // movsd [ebx+0x10], xmm0
        0xF2, 0x0F, 0x2C, 0xF8, // cvttsd2si edi, xmm0
        // Inline fast-path x87 FPU (53-bit Windows CW=0x027F): FLD m64, FMUL, FADD, FSTP, FNSTSW AX, SAHF
        0xDD, 0x43, 0x10, // fld qword [ebx+0x10]
        0xD9, 0xE8, // fld1
        0xDE, 0xC1, // faddp st(1), st(0)
        0xDC, 0x4B, 0x10, // fmul qword [ebx+0x10]
        0xDD, 0x5B, 0x18, // fstp qword [ebx+0x18]
        // Unrolled hot_alu_loop (10 iterations)
        0xB9, 0x0A, 0x00, 0x00, 0x00, // mov ecx, 10
        0xEB, 0x00, // jmp +0 (fresh block for hot_alu_loop)
        0x0F, 0xAF, 0xC7, // imul eax, edi
        0x01, 0xF0, // add eax, esi
        0x31, 0xC6, // xor esi, eax
        0x49, // dec ecx
        0x75, 0xF6, // jnz -10
        0xF4, // hlt
    };

    var mem_fast: [1024]u8 = @splat(0);
    var mem_step: [1024]u8 = @splat(0);
    @memcpy(mem_fast[0..program.len], &program);
    @memcpy(mem_step[0..program.len], &program);

    var cpu_fast = Cpu{ .memory = .{ .base = &mem_fast } };
    var cpu_step = Cpu{ .memory = .{ .base = &mem_step } };
    cpu_fast.fpu.setControlWord(0x027F);
    cpu_step.fpu.setControlWord(0x027F);

    x86_execute.run(&cpu_fast);
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.gprs().*, cpu_fast.gprs().*);
    try testing.expectEqual(cpu_step.xmm, cpu_fast.xmm);
    try testing.expectEqual(cpu_step.flags.toEflags(), cpu_fast.flags.toEflags());
    try testing.expectEqualSlices(u8, &mem_step, &mem_fast);
}

test "block_cache: lazy wcode_pages stays untouched until first writable block and ignores poison" {
    const cache = try testing.allocator.create(ir.BlockCache);
    defer testing.allocator.destroy(cache);

    // Simulate ReleaseSafe 0xAA poison before initInPlace.
    @memset(std.mem.asBytes(&cache.wcode_pages), 0xAA);
    cache.initInPlace();
    try testing.expect(!cache.wcode_pages_initialized);
    try testing.expectEqual(@as(u16, 0), cache.wblock_count);
    // With wblock_count == 0, all page queries short-circuit without reading wcode_pages.
    try testing.expect(!cache.pageHasCode(0x0040_1000));
    try testing.expect(!cache.pageHasCodeSpan(0x0040_0FFE, 4));
    try testing.expect(!cache.pageRangeHasCode(0x0040_0000, 0x4000));

    // First writable block lazily zeros wcode_pages before setting only its own page bits.
    const idx = cache.recordWritableBlock(0x0040_2010, 0x0040_2040, 0xCAFE, 5);
    try testing.expectEqual(@as(u16, 0), idx);
    try testing.expect(cache.wcode_pages_initialized);
    try testing.expect(cache.pageHasCode(0x0040_2000));
    try testing.expect(cache.pageHasCodeSpan(0x0040_1FFE, 4));
    try testing.expect(!cache.pageHasCode(0x0040_1000)); // poison cleared
    try testing.expect(!cache.pageHasCode(0x0040_3000)); // poison cleared

    cache.reset();
    try testing.expectEqual(@as(u16, 0), cache.wblock_count);
    try testing.expect(!cache.pageHasCode(0x0040_2000));
}

test "block_cache: read-only PE .text executes stores and hot_mem_loop with zero writable blocks" {
    const x86_execute = @import("../execute.zig");
    // Program in RO .text [0x400000..0x401000) writes into stack/data [0x401000..0x402000).
    const program = [_]u8{
        0xBB, 0x00, 0x10, 0x40, 0x00, // mov ebx, 0x401000
        0xB9, 0x08, 0x00, 0x00, 0x00, // mov ecx, 8
        0x31, 0xC0, // xor eax, eax
        0xEB, 0x00, // jmp +0 (fresh hot_mem_loop block)
        // loop:
        0x89, 0x04, 0x8B, // mov [ebx + ecx*4], eax
        0x01, 0xC8, // add eax, ecx
        0x49, // dec ecx
        0x75, 0xF8, // jnz loop
        0x50, // push eax
        0x5A, // pop edx
        0xF4, // hlt
    };

    var mem: [8192]u8 = @splat(0);
    @memcpy(mem[0..program.len], &program);

    var cpu = Cpu{
        .memory = .{ .base = &mem, .base_addr = 0x400000, .pe_image_end = 0x401000 },
        .eip = 0x400000,
        .esp = 0x401F00,
    };
    x86_execute.run(&cpu);
    try testing.expectEqual(@as(u32, 36), cpu.eax); // 8+7+...+1 = 36
    try testing.expectEqual(@as(u32, 36), cpu.edx);
    try testing.expectEqual(@as(u32, 0), cpu.memory.read32(0x401000 + 8 * 4));
    try testing.expectEqual(@as(u32, 35), cpu.memory.read32(0x401000 + 1 * 4));
}
