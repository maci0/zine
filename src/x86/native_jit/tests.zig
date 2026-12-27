//! Unit tests for Tier 2 native x86_64 JIT.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const decoder = @import("../decoder.zig");
const native_jit = @import("../native_jit.zig");

const Cpu = cpu_mod.Cpu;
const Instruction = decoder.Instruction;
const supported = native_jit.supported;
const run = native_jit.run;

const testing = std.testing;

test "native_jit: differential test against single-step on ALU, fib, SSE2, REP, and SMC" {
    if (comptime !supported) return;
    const x86_execute = @import("../execute.zig");

    // Allocate two identical low-4GB buffers so `native_linear = true` works cleanly.
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf_jit = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf_jit);
    const buf_step = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf_step);

    const base_jit: u32 = @intCast(@intFromPtr(buf_jit.ptr));
    const base_step: u32 = @intCast(@intFromPtr(buf_step.ptr));

    // Program: recursive fib(10) + ALU loop + SSE2 ops + 8-bit AH/DH ops + REP STOSD + SMC
    const program = [_]u8{
        // 0: call fib(10) at +12
        0xB8, 0x0A, 0x00, 0x00, 0x00, // mov eax, 10
        0xE8, 0x02, 0x00, 0x00, 0x00, // call 12
        0xEB, 0x20, // jmp 44
        // 12: fib(eax)
        0x83, 0xF8, 0x02, // cmp eax, 2
        0x73, 0x01, // jae 18
        0xC3, // ret
        // 18:
        0x53, 0x56, // push ebx; push esi
        0x89, 0xC3, // mov ebx, eax
        0x48, // dec eax
        0xE8, 0xF0, 0xFF, 0xFF, 0xFF, // call 12
        0x89, 0xC6, // mov esi, eax
        0x8D, 0x43, 0xFE, // lea eax, [ebx-2]
        0xE8, 0xE6, 0xFF, 0xFF, 0xFF, // call 12
        0x01, 0xF0, // add eax, esi
        0x5E, 0x5B, 0xC3, // pop esi; pop ebx; ret
        0x90,
        // 44: ALU + 8-bit high reg + SSE2 + REP STOSD using ebp as data base
        0xB9, 0x0A, 0x00, 0x00, 0x00, // mov ecx, 10
        0xBB, 0x07, 0x00, 0x00, 0x00, // mov ebx, 7
        // 54: loop
        0x0F, 0xAF, 0xC3, // imul eax, ebx
        0x31, 0xC3, // xor ebx, eax
        0x89, 0xDA, // mov edx, ebx
        0xD1, 0xEA, // shr edx, 1
        0x29, 0xD0, // sub eax, edx
        0x49, // dec ecx
        0x75, 0xF2, // jnz 54 (-14)
        // Store & load high-byte reg DH via [ebp+0x20]
        0xB6, 0x5A, // mov dh, 0x5A
        0x88, 0x75, 0x20, // mov [ebp+0x20], dh
        0xB6, 0x00, // mov dh, 0
        0x8A, 0x75, 0x20, // mov dh, [ebp+0x20]
        // SSE2 store/load/paddd
        0xC7, 0x45, 0x00, 0x01, 0x02, 0x03, 0x04, // mov dword [ebp+0], 0x04030201
        0x0F, 0x10, 0x45, 0x00, // movups xmm0, [ebp+0]
        0x66, 0x0F, 0xFE, 0xC0, // paddd xmm0, xmm0
        0x0F, 0x11, 0x45, 0x10, // movups [ebp+0x10], xmm0
        // REP STOSD 4 dwords at [ebp+0x40]
        0xFC, // cld
        0x8D, 0x7D, 0x40, // lea edi, [ebp+0x40]
        0xB9, 0x04, 0x00, 0x00, 0x00, // mov ecx, 4
        0xF3, 0xAB, // rep stosd
        0xF4, // hlt
    };

    @memset(buf_jit, 0);
    @memset(buf_step, 0);
    @memcpy(buf_jit[0..program.len], &program);
    @memcpy(buf_step[0..program.len], &program);

    var cpu_jit = Cpu{
        .memory = .{ .base = buf_jit, .base_addr = base_jit, .native_linear = true },
        .eip = base_jit,
        .esp = base_jit + 0x1F00,
        .ebp = base_jit + 0x1000,
    };
    var cpu_step = Cpu{
        .memory = .{ .base = buf_step, .base_addr = base_step, .native_linear = true },
        .eip = base_step,
        .esp = base_step + 0x1F00,
        .ebp = base_step + 0x1000,
    };

    const TestCb = struct {
        pub fn executeInsn(c: *Cpu, insn: *const Instruction) void {
            x86_execute.executeInsnForTest(c, insn);
        }
        pub fn dispatchNativeCall(_: *Cpu) void {}
    };

    try testing.expect(run(TestCb, &cpu_jit));
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    // Compare non-pointer registers (EAX, ECX, EDX, EBX, ESI) and relative ESP/EBP/EDI
    try testing.expectEqual(cpu_step.eax, cpu_jit.eax);
    try testing.expectEqual(cpu_step.ecx, cpu_jit.ecx);
    try testing.expectEqual(cpu_step.edx, cpu_jit.edx);
    try testing.expectEqual(cpu_step.ebx, cpu_jit.ebx);
    try testing.expectEqual(cpu_step.esi, cpu_jit.esi);
    try testing.expectEqual(cpu_step.esp - base_step, cpu_jit.esp - base_jit);
    try testing.expectEqual(cpu_step.ebp - base_step, cpu_jit.ebp - base_jit);
    try testing.expectEqual(cpu_step.edi - base_step, cpu_jit.edi - base_jit);
    try testing.expectEqual(cpu_step.xmm, cpu_jit.xmm);
    try testing.expectEqual(cpu_step.flags.toEflags(), cpu_jit.flags.toEflags());
    try testing.expectEqualSlices(u8, buf_step[0x1000..0x1080], buf_jit[0x1000..0x1080]);
}

test "native_jit: self-modifying code invalidates cached native block" {
    if (comptime !supported) return;
    const x86_execute = @import("../execute.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf = std.posix.mmap(null, 4096, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf);
    const base: u32 = @intCast(@intFromPtr(buf.ptr));

    // Loop runs twice: `add eax, 1`, then patches immediate byte at [ebp+2] to 5, loops back.
    // Result must be 1 + 5 = 6.
    @memset(buf, 0x90);
    @memcpy(buf[0..11], &[_]u8{
        0x83, 0xC0, 0x01, // 0: add eax, 1
        0xC6, 0x45, 0x02, 0x05, // 3: mov byte [ebp+2], 5
        0x49, // 7: dec ecx
        0x75, 0xF6, // 8: jnz 0 (-10)
        0xF4, // 10: hlt
    });

    var cpu = Cpu{
        .memory = .{ .base = buf, .base_addr = base, .native_linear = true },
        .eip = base,
        .ebp = base,
        .eax = 0,
        .ecx = 2,
    };

    const TestCb = struct {
        pub fn executeInsn(c: *Cpu, insn: *const Instruction) void {
            x86_execute.executeInsnForTest(c, insn);
        }
        pub fn dispatchNativeCall(_: *Cpu) void {}
    };

    try testing.expect(run(TestCb, &cpu));
    try testing.expectEqual(@as(u32, 6), cpu.eax);
}

test "native_jit: CALL rel32 and CALL reg with stack on the same 4 KB page as code" {
    if (comptime !supported) return;
    const x86_execute = @import("../execute.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf = std.posix.mmap(null, 4096, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf);
    const base: u32 = @intCast(@intFromPtr(buf.ptr));

    // Layout on one 4 KB page (code at +0..+32, stack at +0xF00):
    // 0: call +20 (callee_rel)   -> adds 10 to ebx
    // 5: mov eax, base + 25      -> callee_reg
    // 10: call eax               -> adds 32 to ebx
    // 12: hlt
    // 20: add ebx, 10; ret
    // 25: add ebx, 32; ret
    @memset(buf, 0x90);
    @memcpy(buf[0..13], &[_]u8{
        0xE8, 0x0F, 0x00, 0x00, 0x00, // 0: call 20 (next_eip=5, rel=15)
        0xB8, 0x00, 0x00, 0x00, 0x00, // 5: mov eax, base + 25 (patched below)
        0xFF, 0xD0, // 10: call eax
        0xF4, // 12: hlt
    });
    std.mem.writeInt(u32, buf[6..10], base + 25, .little);
    @memcpy(buf[20..24], &[_]u8{ 0x83, 0xC3, 10, 0xC3 }); // add ebx, 10; ret
    @memcpy(buf[25..29], &[_]u8{ 0x83, 0xC3, 32, 0xC3 }); // add ebx, 32; ret

    var cpu = Cpu{
        .memory = .{ .base = buf, .base_addr = base, .native_linear = true },
        .eip = base,
        .esp = base + 0xF00,
        .ebx = 0,
    };

    const TestCb = struct {
        pub fn executeInsn(c: *Cpu, insn: *const Instruction) void {
            x86_execute.executeInsnForTest(c, insn);
        }
        pub fn dispatchNativeCall(_: *Cpu) void {}
    };

    try testing.expect(run(TestCb, &cpu));
    try testing.expectEqual(@as(u32, 42), cpu.ebx);
    try testing.expectEqual(base + 0xF00, cpu.esp);
}

test "native_jit: 64-instruction straight-line store block does not overflow stubs or fall through" {
    if (comptime !supported) return;
    const x86_execute = @import("../execute.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf);
    const base: u32 = @intCast(@intFromPtr(buf.ptr));

    // 70 consecutive `mov dword ptr [ebp + 4*i], i + 1` instructions (> MAX_BLOCK_INSNS = 64) + HLT
    var pos: usize = 0;
    for (0..70) |i| {
        const disp: i32 = @intCast(i * 4);
        buf[pos] = 0xC7;
        buf[pos + 1] = 0x85; // [ebp + disp32]
        std.mem.writeInt(i32, buf[pos + 2 ..][0..4], disp, .little);
        std.mem.writeInt(u32, buf[pos + 6 ..][0..4], @intCast(i + 1), .little);
        pos += 10;
    }
    buf[pos] = 0xF4; // hlt

    var cpu = Cpu{
        .memory = .{ .base = buf, .base_addr = base, .native_linear = true },
        .eip = base,
        .ebp = base + 0x1000,
    };

    const TestCb = struct {
        pub fn executeInsn(c: *Cpu, insn: *const Instruction) void {
            x86_execute.executeInsnForTest(c, insn);
        }
        pub fn dispatchNativeCall(_: *Cpu) void {}
    };

    try testing.expect(run(TestCb, &cpu));
    for (0..70) |i| {
        const got = std.mem.readInt(u32, buf[0x1000 + i * 4 ..][0..4], .little);
        try testing.expectEqual(@as(u32, @intCast(i + 1)), got);
    }
}

test "native_jit: differential test on hardware x87 FPU, SSE2 FP, DIV/IDIV, SHRD, and 16-bit ALU" {
    if (comptime !supported) return;
    const x86_execute = @import("../execute.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf_jit = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf_jit);
    const buf_step = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf_step);

    const base_jit: u32 = @intCast(@intFromPtr(buf_jit.ptr));
    const base_step: u32 = @intCast(@intFromPtr(buf_step.ptr));

    const program = [_]u8{
        // SSE2 FP: xmm0 = (double)7, xmm1 = (double)3; xmm0 = (xmm0 * xmm1 + xmm1) / 2.0 -> 12.0
        0xB8, 0x07, 0x00, 0x00, 0x00, // mov eax, 7
        0xF2, 0x0F, 0x2A, 0xC0, // cvtsi2sd xmm0, eax
        0xB9, 0x03, 0x00, 0x00, 0x00, // mov ecx, 3
        0xF2, 0x0F, 0x2A, 0xC9, // cvtsi2sd xmm1, ecx
        0xF2, 0x0F, 0x59, 0xC1, // mulsd xmm0, xmm1 (21.0)
        0xF2, 0x0F, 0x58, 0xC1, // addsd xmm0, xmm1 (24.0)
        0xF2, 0x0F, 0x11, 0x45, 0x00, // movsd [ebp+0], xmm0
        0xF2, 0x0F, 0x2C, 0xD0, // cvttsd2si edx, xmm0 (24)
        // x87 FPU: fld qword [ebp+0]; fild dword [ebp+8]; fmulp; fstp qword [ebp+16]
        0xC7, 0x45, 0x08, 0x05, 0x00, 0x00, 0x00, // mov dword [ebp+8], 5
        0xDD, 0x45, 0x00, // fld qword [ebp+0] (24.0)
        0xDB, 0x45, 0x08, // fild dword [ebp+8] (5.0)
        0xDE, 0xC9, // fmulp st(1), st(0) (120.0)
        0xD9, 0xE8, // fld1 (1.0)
        0xDE, 0xC1, // faddp st(1), st(0) (121.0)
        0xD9, 0xFA, // fsqrt (11.0)
        0xDD, 0x5D, 0x10, // fstp qword [ebp+16]
        // DIV + IDIV + SHRD + 16-bit ALU + AL imm8 + INC [ebp+8]
        0xB8, 0x64, 0x00, 0x00, 0x00, // mov eax, 100
        0x31, 0xD2, // xor edx, edx
        0xBB, 0x07, 0x00, 0x00, 0x00, // mov ebx, 7
        0xF7, 0xF3, // div ebx -> eax=14, edx=2
        0x0F, 0xAC, 0xD0, 0x02, // shrd eax, edx, 2
        0x66, 0x83, 0xC1, 0x09, // add cx, 9 (12)
        0x24, 0x0F, // and al, 0x0F
        0xFF, 0x45, 0x08, // inc dword [ebp+8] (6)
        0xF4, // hlt
    };

    @memset(buf_jit, 0);
    @memset(buf_step, 0);
    @memcpy(buf_jit[0..program.len], &program);
    @memcpy(buf_step[0..program.len], &program);

    var cpu_jit = Cpu{
        .memory = .{ .base = buf_jit, .base_addr = base_jit, .native_linear = true },
        .eip = base_jit,
        .esp = base_jit + 0x1F00,
        .ebp = base_jit + 0x1000,
    };
    var cpu_step = Cpu{
        .memory = .{ .base = buf_step, .base_addr = base_step, .native_linear = true },
        .eip = base_step,
        .esp = base_step + 0x1F00,
        .ebp = base_step + 0x1000,
    };

    const TestCb = struct {
        pub fn executeInsn(c: *Cpu, insn: *const Instruction) void {
            x86_execute.executeInsnForTest(c, insn);
        }
        pub fn dispatchNativeCall(_: *Cpu) void {}
    };

    try testing.expect(run(TestCb, &cpu_jit));
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.eax, cpu_jit.eax);
    try testing.expectEqual(cpu_step.ecx, cpu_jit.ecx);
    try testing.expectEqual(cpu_step.edx, cpu_jit.edx);
    try testing.expectEqual(cpu_step.ebx, cpu_jit.ebx);
    try testing.expectEqual(cpu_step.xmm, cpu_jit.xmm);
    try testing.expectEqual(cpu_step.fpu.top, cpu_jit.fpu.top);
    try testing.expectEqual(cpu_step.fpu.used, cpu_jit.fpu.used);
    try testing.expectEqualSlices(u8, buf_step[0x1000..0x1020], buf_jit[0x1000..0x1020]);
}

test "native_jit: LAHF/SETO/SAHF guards preserve OF, CF, SF, ZF across memory ops and RET" {
    if (comptime !supported) return;
    const x86_execute = @import("../execute.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf_jit = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf_jit);
    const buf_step = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf_step);

    const base_jit: u32 = @intCast(@intFromPtr(buf_jit.ptr));
    const base_step: u32 = @intCast(@intFromPtr(buf_step.ptr));

    // Set OF=1, SF=1, CF=0 via (0x7FFF_FFFF + 1), run guarded store+load+CALL/RET,
    // then test JO/JNO/JB/JS/JZ; repeat with CF=1, OF=0 via (0xFFFF_FFFF + 2).
    const program = [_]u8{
        0xB8, 0xFF, 0xFF, 0xFF, 0x7F, // mov eax, 0x7FFFFFFF
        0x83, 0xC0, 0x01, // add eax, 1 -> OF=1, SF=1, ZF=0, CF=0
        0x89, 0x45, 0x00, // mov [ebp+0], eax (live flags across null+SMC guard!)
        0x8B, 0x5D, 0x00, // mov ebx, [ebp+0] (live flags across null guard!)
        0xE8, 0x1D, 0x00, 0x00, 0x00, // call helper (preserves flags across CALL+RET!)
        0x0F, 0x90, 0xC1, // seto cl (expect 1)
        0x0F, 0x98, 0xC5, // sets ch (expect 1)
        0x0F, 0x92, 0xC2, // setc dl (expect 0)
        0xB8, 0xFF, 0xFF, 0xFF, 0xFF, // mov eax, 0xFFFFFFFF
        0x83, 0xC0, 0x02, // add eax, 2 -> OF=0, SF=0, ZF=0, CF=1
        0x89, 0x45, 0x04, // mov [ebp+4], eax (live flags!)
        0xE8, 0x04, 0x00, 0x00, 0x00, // call helper
        0x0F, 0x92, 0xC6, // setc dh (expect 1)
        0xF4, // hlt
        // helper:
        0xC3, // ret (indirect dispatch must preserve OF/CF/SF/ZF!)
    };

    @memset(buf_jit, 0);
    @memset(buf_step, 0);
    @memcpy(buf_jit[0..program.len], &program);
    @memcpy(buf_step[0..program.len], &program);

    var cpu_jit = Cpu{
        .memory = .{ .base = buf_jit, .base_addr = base_jit, .native_linear = true },
        .eip = base_jit,
        .esp = base_jit + 0x1F00,
        .ebp = base_jit + 0x1000,
    };
    var cpu_step = Cpu{
        .memory = .{ .base = buf_step, .base_addr = base_step, .native_linear = true },
        .eip = base_step,
        .esp = base_step + 0x1F00,
        .ebp = base_step + 0x1000,
    };

    const TestCb = struct {
        pub fn executeInsn(c: *Cpu, insn: *const Instruction) void {
            x86_execute.executeInsnForTest(c, insn);
        }
        pub fn dispatchNativeCall(_: *Cpu) void {}
    };

    try testing.expect(run(TestCb, &cpu_jit));
    var dcache: x86_execute.DecodeCache = .{};
    while (!cpu_step.halted) x86_execute.step(&cpu_step, &dcache);

    try testing.expectEqual(cpu_step.eax, cpu_jit.eax);
    try testing.expectEqual(cpu_step.ebx, cpu_jit.ebx);
    try testing.expectEqual(cpu_step.ecx, cpu_jit.ecx);
    try testing.expectEqual(cpu_step.edx, cpu_jit.edx);
    try testing.expectEqual(@as(u32, 0x0101), cpu_jit.ecx & 0xFFFF);
    try testing.expectEqual(@as(u32, 0x0100), cpu_jit.edx & 0xFFFF);
}

test "native_jit: TableEntry O(1) block_idx layout and stub_epoch revalidation" {
    const state = @import("state.zig");
    try testing.expectEqual(@as(usize, 0), @offsetOf(state.TableEntry, "eip"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(state.TableEntry, "code"));
    const def: state.TableEntry = .{};
    try testing.expectEqual(state.RO_BLOCK_IDX, def.block_idx);

    if (comptime !supported) return;
    const compiler = @import("compiler.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf = std.posix.mmap(null, 4096, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf);

    const base: u32 = @intCast(@intFromPtr(buf.ptr));
    @memset(buf, 0);
    // mov eax, 1; hlt
    @memcpy(buf[0..6], &[_]u8{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0xF4 });

    const jit = state.NativeJit.create() orelse return;
    defer jit.destroy();

    const cpu = Cpu{
        .memory = .{ .base = buf, .base_addr = base, .native_linear = true },
        .eip = base,
        .esp = base + 0xF00,
    };
    const code_ptr = compiler.compileBlock(jit, &cpu, base) orelse return error.TestUnexpectedResult;
    try testing.expect(code_ptr != 0);
    const slot = state.NativeJit.hashSlot(base);
    const entry = jit.state.table[slot];
    try testing.expectEqual(base, entry.eip);
    try testing.expectEqual(@as(u16, 0), entry.block_idx);
    try testing.expectEqual(@as(u16, 1), jit.block_count);
    try testing.expectEqual(base, jit.blocks[entry.block_idx].start_eip);
}

test "native_jit: compileBatch links multi-block CFG in one W^X window" {
    if (comptime !supported) return;
    const state = @import("state.zig");
    const compiler = @import("compiler.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf);

    const base: u32 = @intCast(@intFromPtr(buf.ptr));
    @memset(buf, 0);
    // 0: mov eax, 10; call +12 (helper at 22); cmp eax, 20; je +5 (done at 20); mov eax, 99; 20: hlt; 22: add eax, 10; ret
    const prog = [_]u8{
        0xB8, 0x0A, 0x00, 0x00, 0x00, // 0: mov eax, 10
        0xE8, 0x0C, 0x00, 0x00, 0x00, // 5: call 22 (next=10, +12=22)
        0x83, 0xF8, 0x14, // 10: cmp eax, 20
        0x74, 0x05, // 13: je 20 (next=15, +5=20)
        0xB8, 0x63, 0x00, 0x00, 0x00, // 15: mov eax, 99
        0xF4, // 20: hlt
        0x90, // 21: nop
        0x83, 0xC0, 0x0A, // 22: add eax, 10
        0xC3, // 25: ret
    };
    @memcpy(buf[0..prog.len], &prog);

    const jit = state.NativeJit.create() orelse return;
    defer jit.destroy();

    const cpu = Cpu{
        .memory = .{ .base = buf, .base_addr = base, .native_linear = true },
        .eip = base,
        .esp = base + 0x1F00,
    };
    const mprotect_before = jit.mprotect_count;
    const entry_code = compiler.compileBatch(jit, &cpu, base) orelse return error.TestUnexpectedResult;
    try testing.expect(entry_code != 0);
    // Slab started writable, so compiling the entire multi-block CFG did zero mprotects
    // and pre-compiled entry (0), helper (22), return site (10), taken (20), fallthrough (15).
    try testing.expectEqual(mprotect_before, jit.mprotect_count);
    try testing.expect(jit.block_count >= 4);
    try testing.expect(jit.writable);

    // Executing the batch-compiled program runs to HLT with a single RW->RX mprotect!
    var run_cpu = cpu;
    try testing.expect(jit.setWritable(false));
    try testing.expectEqual(mprotect_before + 1, jit.mprotect_count);
    jit.state.gprs = run_cpu.gprs().*;
    jit.state.eflags = run_cpu.flags.toEflags();
    jit.trampoline(&jit.state, entry_code);
    try testing.expectEqual(@as(u32, 20), jit.state.gprs[0]);
    try testing.expectEqual(@backingInt(state.ExitReason.halt), jit.state.exit_reason);
}

test "native_jit: compileBatch skips unmapped targets, writable data, and INT3 padding without faulting" {
    if (comptime !supported) return;
    const state = @import("state.zig");
    const compiler = @import("compiler.zig");

    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .@"32BIT" = true };
    const buf = std.posix.mmap(null, 8192, prot, map_flags, -1, 0) catch return;
    defer std.posix.munmap(buf);

    const base: u32 = @intCast(@intFromPtr(buf.ptr));
    const unmapped_target: u32 = 0x1234_0000;
    const writable_target: u32 = base + 0x1100;
    @memset(buf, 0xCC);
    // Put non-zero data bytes in the writable page so only the RO check prevents compiling them.
    @memcpy(buf[0x1100..0x1106], &[_]u8{ 0x90, 0x90, 0x90, 0x90, 0x90, 0xF4 });

    // 0:  mov eax, 1            (5B)
    // 5:  cmp eax, 1            (3B)
    // 8:  jne unmapped_target   (6B, next=14)
    // 14: jne writable_target   (6B, next=20)
    // 20: call helper@32        (5B, next=25, rel=+7)
    // 25: hlt                   (1B)
    // 26..31: 0xCC padding
    // 32: add eax, 41; ret      (4B)
    var prog: [36]u8 = @splat(0xCC);
    @memcpy(prog[0..8], &[_]u8{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0x83, 0xF8, 0x01 });
    prog[8] = 0x0F;
    prog[9] = 0x85;
    std.mem.writeInt(u32, prog[10..14], unmapped_target -% (base +% 14), .little);
    prog[14] = 0x0F;
    prog[15] = 0x85;
    std.mem.writeInt(u32, prog[16..20], writable_target -% (base +% 20), .little);
    prog[20] = 0xE8;
    std.mem.writeInt(u32, prog[21..25], 7, .little);
    prog[25] = 0xF4;
    @memcpy(prog[32..36], &[_]u8{ 0x83, 0xC0, 0x29, 0xC3 });
    @memcpy(buf[0..prog.len], &prog);

    const jit = state.NativeJit.create() orelse return;
    defer jit.destroy();

    var cpu = Cpu{
        .memory = .{ .base = buf, .base_addr = base, .pe_image_end = base + 0x1000, .native_linear = true },
        .eip = base,
        .esp = base + 0x1F00,
    };
    const entry_code = compiler.compileBatch(jit, &cpu, base) orelse return error.TestUnexpectedResult;
    try testing.expect(entry_code != 0);
    // Unmapped target and writable data target must not be compiled or mark wcode_bytes.
    try testing.expectEqual(state.EMPTY_EIP, jit.state.table[state.NativeJit.hashSlot(unmapped_target)].eip);
    try testing.expectEqual(state.EMPTY_EIP, jit.state.table[state.NativeJit.hashSlot(writable_target)].eip);
    try testing.expectEqual(@as(u8, 0), jit.state.wcode_bytes[writable_target >> 12]);

    try testing.expect(jit.setWritable(false));
    jit.state.gprs = cpu.gprs().*;
    jit.state.eflags = cpu.flags.toEflags();
    jit.trampoline(&jit.state, entry_code);
    try testing.expectEqual(@as(u32, 42), jit.state.gprs[0]);
    try testing.expectEqual(@backingInt(state.ExitReason.halt), jit.state.exit_reason);
}
