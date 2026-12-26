//! Extended integer ALU, native SSE/SSE2 floating-point, and inline fast-path
//! x87 FPU execution helpers for the Tier 1 basic-block bytecode engine.

const std = @import("std");
const builtin = @import("builtin");
const cpu_mod = @import("../cpu.zig");
const flags_mod = @import("../flags.zig");
const sse_mod = @import("../sse.zig");
const ir = @import("ir.zig");
const mem_ops = @import("mem_ops.zig");

const Cpu = cpu_mod.Cpu;
const Op = ir.Op;
const BlockCache = ir.BlockCache;

pub const AluExtSub = enum(u8) {
    bswap = 0,
    cwde = 1,
    sahf = 2,
    rol_ri = 3,
    ror_ri = 4,
    rol_rcl = 5,
    ror_rcl = 6,
    shld_ri = 7,
    shrd_ri = 8,
    shld_rcl = 9,
    shrd_rcl = 10,
    mul_r = 11,
    imul1_r = 12,
    bt_ri = 13,
    bt_rr = 14,
    bsf_rr = 15,
    bsr_rr = 16,
    mov16_rr = 17,
    mov16_ri = 18,
    neg_r_f = 19,
    imul_rr_f = 20,
    imul_rri_f = 21,
};

pub const MemExtSub = enum(u5) {
    add_nf = 0,
    or_nf = 1,
    and_nf = 2,
    sub_nf = 3,
    xor_nf = 4,
    add_f = 5,
    or_f = 6,
    adc_f = 7,
    sbb_f = 8,
    and_f = 9,
    sub_f = 10,
    xor_f = 11,
    cmp_f = 12,
    imul_nf = 13,
    load16 = 14,
    store16 = 15,
    store8 = 16,
    inc_m32_nf = 17,
    dec_m32_nf = 18,
    inc_m32_f = 19,
    dec_m32_f = 20,
    add_m32_r_nf = 21,
    sub_m32_r_nf = 22,
    xor_m32_r_nf = 23,
    or_m32_r_nf = 24,
    and_m32_r_nf = 25,
    cmp_m32_r_f = 26,
    test_m32_r_f = 27,
    load8s = 28,
    load16s = 29,
};

pub const SseMovSub = enum(u8) {
    movss_rr = 0,
    movss_load = 1,
    movss_store = 2,
    movsd_rr = 3,
    movaps_rr = 4,
    movups_load = 5,
    movups_store = 6,
    movsd_load = 7,
    movsd_store = 8,
};

pub const SseCvtSub = enum(u8) {
    cvtsi2ss_r = 0,
    cvtsi2sd_r = 1,
    cvtsi2ss_m = 2,
    cvtsi2sd_m = 3,
    cvttss2si_r = 4,
    cvttsd2si_r = 5,
    cvttss2si_m = 6,
    cvttsd2si_m = 7,
    cvtss2sd_r = 8,
    cvtsd2ss_r = 9,
    cvtss2sd_m = 10,
    cvtsd2ss_m = 11,
    cvtdq2ps_r = 12,
    cvtps2pd_r = 13,
    cvtpd2ps_r = 14,
};

pub inline fn calcEa(r: *const [8]u32, base_enc: u8, idx_enc: u8, disp: i32) u32 {
    const base_v: u32 = if (base_enc == 0xF) 0 else r[@as(u3, @truncate(base_enc))];
    const idx_v: u32 = if (idx_enc == 0xFF) 0 else (r[@as(u3, @truncate(idx_enc))] << @as(u2, @truncate(idx_enc >> 4)));
    return base_v +% idx_v +% @as(u32, @bitCast(disp));
}

/// Executes extended register integer ops (`alu_ext_nf`).
pub noinline fn execAluExt(cpu: *Cpu, r: *[8]u32, op: Op) u32 {
    const sub: AluExtSub = @fromBackingInt(@intCast(op.c));
    const d_idx: u3 = @truncate(op.a);
    const s_idx: u3 = @truncate(op.b);
    switch (sub) {
        .bswap => {
            const v = @byteSwap(r[d_idx]);
            r[d_idx] = v;
            return v;
        },
        .cwde => {
            const v = cpu_mod.signExtend16to32(@truncate(r[0]));
            r[0] = v;
            return v;
        },
        .sahf => {
            const ah = mem_ops.getReg8(r, 4);
            const mask: u32 = flags_mod.FLAG_SF | flags_mod.FLAG_ZF | flags_mod.FLAG_AF | flags_mod.FLAG_PF | flags_mod.FLAG_CF;
            const cur = cpu.flags.toEflags();
            cpu.flags.fromEflags((cur & ~mask) | (@as(u32, ah) & mask));
            return r[0];
        },
        .rol_ri => {
            const v = std.math.rotl(u32, r[d_idx], @as(u5, @truncate(@as(u32, @bitCast(op.imm)))));
            r[d_idx] = v;
            return v;
        },
        .ror_ri => {
            const v = std.math.rotr(u32, r[d_idx], @as(u5, @truncate(@as(u32, @bitCast(op.imm)))));
            r[d_idx] = v;
            return v;
        },
        .rol_rcl => {
            const v = std.math.rotl(u32, r[d_idx], @as(u5, @truncate(r[1])));
            r[d_idx] = v;
            return v;
        },
        .ror_rcl => {
            const v = std.math.rotr(u32, r[d_idx], @as(u5, @truncate(r[1])));
            r[d_idx] = v;
            return v;
        },
        .shld_ri, .shld_rcl => {
            const cnt: u5 = if (sub == .shld_ri) @truncate(@as(u32, @bitCast(op.imm))) else @truncate(r[1]);
            if (cnt != 0) {
                const combined: u64 = (@as(u64, r[d_idx]) << 32) | r[s_idx];
                r[d_idx] = @truncate(combined >> (32 - @as(u6, cnt)));
            }
            return r[d_idx];
        },
        .shrd_ri, .shrd_rcl => {
            const cnt: u5 = if (sub == .shrd_ri) @truncate(@as(u32, @bitCast(op.imm))) else @truncate(r[1]);
            if (cnt != 0) {
                const combined: u64 = (@as(u64, r[s_idx]) << 32) | r[d_idx];
                r[d_idx] = @truncate(combined >> cnt);
            }
            return r[d_idx];
        },
        .mul_r => {
            const prod: u64 = @as(u64, r[0]) * @as(u64, r[d_idx]);
            r[0] = @truncate(prod);
            r[2] = @truncate(prod >> 32);
            if (op.b != 0) {
                const ovf = r[2] != 0;
                cpu.flags.forceCarryOverflow(ovf, ovf);
            }
            return r[0];
        },
        .imul1_r => {
            const prod: i64 = @as(i64, @as(i32, @bitCast(r[0]))) * @as(i64, @as(i32, @bitCast(r[d_idx])));
            const lo: i32 = @truncate(prod);
            r[0] = @bitCast(lo);
            r[2] = @truncate(@as(u64, @bitCast(prod)) >> 32);
            if (op.b != 0) {
                const ovf = prod != @as(i64, lo);
                cpu.flags.forceCarryOverflow(ovf, ovf);
            }
            return r[0];
        },
        .bt_ri => {
            const bit: u5 = @truncate(@as(u32, @bitCast(op.imm)));
            cpu.flags.assignFlags(flags_mod.FLAG_CF, ((r[d_idx] >> bit) & 1) != 0);
            return r[d_idx];
        },
        .bt_rr => {
            const bit: u5 = @truncate(r[s_idx]);
            cpu.flags.assignFlags(flags_mod.FLAG_CF, ((r[d_idx] >> bit) & 1) != 0);
            return r[d_idx];
        },
        .bsf_rr => {
            const src = r[s_idx];
            if (src == 0) {
                cpu.flags.assignFlags(flags_mod.FLAG_ZF, true);
            } else {
                cpu.flags.assignFlags(flags_mod.FLAG_ZF, false);
                r[d_idx] = @ctz(src);
            }
            return r[d_idx];
        },
        .bsr_rr => {
            const src = r[s_idx];
            if (src == 0) {
                cpu.flags.assignFlags(flags_mod.FLAG_ZF, true);
            } else {
                cpu.flags.assignFlags(flags_mod.FLAG_ZF, false);
                r[d_idx] = 31 - @clz(src);
            }
            return r[d_idx];
        },
        .mov16_rr => {
            r[d_idx] = (r[d_idx] & 0xFFFF_0000) | (r[s_idx] & 0xFFFF);
            return r[d_idx];
        },
        .mov16_ri => {
            r[d_idx] = (r[d_idx] & 0xFFFF_0000) | (@as(u32, @bitCast(op.imm)) & 0xFFFF);
            return r[d_idx];
        },
        .neg_r_f => {
            const a = r[d_idx];
            const res = 0 -% a;
            r[d_idx] = res;
            cpu.flags.update(.sub, .dword, res, 0, a);
            return res;
        },
        .imul_rr_f => {
            const a: i32 = @bitCast(r[d_idx]);
            const b: i32 = @bitCast(r[s_idx]);
            const prod: i64 = @as(i64, a) * @as(i64, b);
            const lo: i32 = @truncate(prod);
            r[d_idx] = @bitCast(lo);
            const ovf = prod != @as(i64, lo);
            cpu.flags.forceCarryOverflow(ovf, ovf);
            return r[d_idx];
        },
        .imul_rri_f => {
            const a: i32 = @bitCast(r[s_idx]);
            const prod: i64 = @as(i64, a) * @as(i64, op.imm);
            const lo: i32 = @truncate(prod);
            r[d_idx] = @bitCast(lo);
            const ovf = prod != @as(i64, lo);
            cpu.flags.forceCarryOverflow(ovf, ovf);
            return r[d_idx];
        },
    }
}

/// Guarded 32-bit `DIV`/`IDIV r32`. Returns `false` if `/0` or quotient overflow
/// (caller falls back to `execFallback` for exact x86 `#DE` exception).
pub inline fn execDivR(r: *[8]u32, op: Op) bool {
    const divisor = r[@as(u3, @truncate(op.a))];
    if (divisor == 0) return false;
    if (op.b == 0) {
        // Unsigned DIV
        if (r[2] >= divisor) return false;
        const dividend: u64 = (@as(u64, r[2]) << 32) | r[0];
        r[0] = @intCast(dividend / divisor);
        r[2] = @intCast(dividend % divisor);
        return true;
    } else {
        // Signed IDIV
        const sdiv: i64 = @as(i32, @bitCast(divisor));
        const dividend: i64 = @bitCast((@as(u64, r[2]) << 32) | r[0]);
        if (dividend == std.math.minInt(i64) and sdiv == -1) return false;
        const q = @divTrunc(dividend, sdiv);
        if (q < std.math.minInt(i32) or q > std.math.maxInt(i32)) return false;
        const rem = @rem(dividend, sdiv);
        r[0] = @bitCast(@as(i32, @intCast(q)));
        r[2] = @bitCast(@as(i32, @intCast(rem)));
        return true;
    }
}

/// Executes extended reg-mem32/16/8 and mem-dest ALU ops (`alu_r_m32_ext`).
/// Returns `null` on normal completion, or a `u32` resume EIP on SMC invalidation.
pub noinline fn execMemExt(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op: Op,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
) ?u32 {
    const Mem = mem_ops.MemOps(linear);
    const reg: u3 = @truncate(op.a);
    const sub: MemExtSub = @fromBackingInt(@intCast(@as(u5, @truncate(op.a >> 3))));
    const addr = calcEa(r, op.b, op.c, op.imm);

    switch (sub) {
        .add_nf => r[reg] +%= Mem.read32(mem_ptr, mem_base, mem_limit, addr),
        .or_nf => r[reg] |= Mem.read32(mem_ptr, mem_base, mem_limit, addr),
        .and_nf => r[reg] &= Mem.read32(mem_ptr, mem_base, mem_limit, addr),
        .sub_nf => r[reg] -%= Mem.read32(mem_ptr, mem_base, mem_limit, addr),
        .xor_nf => r[reg] ^= Mem.read32(mem_ptr, mem_base, mem_limit, addr),
        .imul_nf => r[reg] *%= Mem.read32(mem_ptr, mem_base, mem_limit, addr),
        .add_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const res = a +% b;
            r[reg] = res;
            cpu.flags.update(.add, .dword, res, a, b);
        },
        .or_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const res = a | b;
            r[reg] = res;
            cpu.flags.update(.logic, .dword, res, a, b);
        },
        .adc_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const res = a +% b +% cf;
            r[reg] = res;
            cpu.flags.updateCarry(.adc, .dword, res, a, b, cf);
        },
        .sbb_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const res = a -% b -% cf;
            r[reg] = res;
            cpu.flags.updateCarry(.sbb, .dword, res, a, b, cf);
        },
        .and_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const res = a & b;
            r[reg] = res;
            cpu.flags.update(.logic, .dword, res, a, b);
        },
        .sub_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const res = a -% b;
            r[reg] = res;
            cpu.flags.update(.sub, .dword, res, a, b);
        },
        .xor_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const res = a ^ b;
            r[reg] = res;
            cpu.flags.update(.logic, .dword, res, a, b);
        },
        .cmp_f => {
            const a = r[reg];
            const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            cpu.flags.update(.sub, .dword, a -% b, a, b);
        },
        .cmp_m32_r_f => {
            const a = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const b = r[reg];
            cpu.flags.update(.sub, .dword, a -% b, a, b);
        },
        .test_m32_r_f => {
            const a = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const b = r[reg];
            cpu.flags.update(.logic, .dword, a & b, a, b);
        },
        .load16 => {
            const v = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
            r[reg] = (r[reg] & 0xFFFF_0000) | v;
        },
        .load8s => {
            r[reg] = cpu_mod.signExtend8to32(Mem.read8(mem_ptr, mem_base, mem_limit, addr));
        },
        .load16s => {
            r[reg] = cpu_mod.signExtend16to32(Mem.read16(mem_ptr, mem_base, mem_limit, addr));
        },
        .store16 => {
            Mem.write16(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(r[reg]));
            if (cache.pageHasCodeSpan(addr, 2)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 2);
            }
        },
        .store8 => {
            Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, mem_ops.getReg8(r, reg));
            if (cache.pageHasCode(addr)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 1);
            }
        },
        .inc_m32_nf, .dec_m32_nf, .inc_m32_f, .dec_m32_f => {
            const old = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const is_inc = (sub == .inc_m32_nf or sub == .inc_m32_f);
            const res = if (is_inc) old +% 1 else old -% 1;
            Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, res);
            if (sub == .inc_m32_f) {
                cpu.flags.updateIncDec(.inc, .dword, res, old);
            } else if (sub == .dec_m32_f) {
                cpu.flags.updateIncDec(.dec, .dword, res, old);
            }
            if (cache.pageHasCodeSpan(addr, 4)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 4);
            }
        },
        .add_m32_r_nf, .sub_m32_r_nf, .xor_m32_r_nf, .or_m32_r_nf, .and_m32_r_nf => {
            const old = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
            const b = r[reg];
            const res = switch (sub) {
                .add_m32_r_nf => old +% b,
                .sub_m32_r_nf => old -% b,
                .xor_m32_r_nf => old ^ b,
                .or_m32_r_nf => old | b,
                .and_m32_r_nf => old & b,
                else => unreachable,
            };
            Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, res);
            if (cache.pageHasCodeSpan(addr, 4)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 4);
            }
        },
    }
    return null;
}

/// Executes extended 8-bit ALU/CMP ops (`alu8_ext`):
/// `op.a` = dst reg8, `op.b` = src reg8 (if reg-reg) or imm8 (if reg-imm),
/// `op.c` = `grp | (is_imm << 3) | (need_flags << 4)`.
pub noinline fn execAlu8Ext(cpu: *Cpu, r: *[8]u32, op: Op) void {
    const d_idx: u3 = @truncate(op.a);
    const a: u32 = mem_ops.getReg8(r, d_idx);
    const b: u32 = if ((op.c & 0x08) != 0) op.b else mem_ops.getReg8(r, @truncate(op.b));
    const need_flags = (op.c & 0x10) != 0;
    const grp: u3 = @truncate(op.c);
    switch (grp) {
        0 => { // ADD
            const res = (a +% b) & 0xFF;
            mem_ops.setReg8(r, d_idx, @truncate(res));
            if (need_flags) cpu.flags.update(.add, .byte, res, a, b);
        },
        1 => { // OR
            const res = a | b;
            mem_ops.setReg8(r, d_idx, @truncate(res));
            if (need_flags) cpu.flags.update(.logic, .byte, res, a, b);
        },
        4 => { // AND
            const res = a & b;
            mem_ops.setReg8(r, d_idx, @truncate(res));
            if (need_flags) cpu.flags.update(.logic, .byte, res, a, b);
        },
        5 => { // SUB
            const res = (a -% b) & 0xFF;
            mem_ops.setReg8(r, d_idx, @truncate(res));
            if (need_flags) cpu.flags.update(.sub, .byte, res, a, b);
        },
        6 => { // XOR
            const res = a ^ b;
            mem_ops.setReg8(r, d_idx, @truncate(res));
            if (need_flags) cpu.flags.update(.logic, .byte, res, a, b);
        },
        7 => { // CMP
            const res = (a -% b) & 0xFF;
            cpu.flags.update(.sub, .byte, res, a, b);
        },
        else => {},
    }
}

/// Executes extended SSE/SSE2 moves (`sse_mov_ext`).
/// For reg-reg: `a = dst`, `b = src`, `c = SseMovSub`.
/// For mem: `a = xmm | (base << 4)`, `b = idx|(scale<<4) or 0xFF`, `c = SseMovSub`, `imm = disp`.
pub inline fn execSseMovExt(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *const [8]u32,
    op: Op,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
    w0_start: u32,
    w0_len: u32,
) ?u32 {
    const Mem = mem_ops.MemOps(linear);
    const sub: SseMovSub = @fromBackingInt(@intCast(op.c));
    const xm: u3 = @truncate(op.a);
    switch (sub) {
        .movss_rr => {
            const lo: u32 = @truncate(cpu.xmm[@as(u3, @truncate(op.b))]);
            cpu.xmm[xm] = (cpu.xmm[xm] & ~@as(u128, 0xFFFF_FFFF)) | lo;
        },
        .movsd_rr => {
            const lo: u64 = @truncate(cpu.xmm[@as(u3, @truncate(op.b))]);
            cpu.xmm[xm] = (cpu.xmm[xm] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | lo;
        },
        .movaps_rr => {
            cpu.xmm[xm] = cpu.xmm[@as(u3, @truncate(op.b))];
        },
        .movss_load => {
            const addr = calcEa(r, op.a >> 4, op.b, op.imm);
            cpu.xmm[xm] = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
        },
        .movss_store => {
            const addr = calcEa(r, op.a >> 4, op.b, op.imm);
            Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(cpu.xmm[xm]));
            if (cache.pageHasCodeSpan(addr, 4)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 4);
            }
        },
        .movsd_load => {
            const addr = calcEa(r, op.a >> 4, op.b, op.imm);
            cpu.xmm[xm] = Mem.read64(mem_ptr, mem_base, mem_limit, addr);
        },
        .movsd_store => {
            const addr = calcEa(r, op.a >> 4, op.b, op.imm);
            Mem.write64(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, @truncate(cpu.xmm[xm]));
            if (cache.pageHasCodeSpan(addr, 8)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 8);
            }
        },
        .movups_load => {
            const addr = calcEa(r, op.a >> 4, op.b, op.imm);
            cpu.xmm[xm] = Mem.read128(mem_ptr, mem_base, mem_limit, addr);
        },
        .movups_store => {
            const addr = calcEa(r, op.a >> 4, op.b, op.imm);
            Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, cpu.xmm[xm]);
            if (cache.pageHasCodeSpan(addr, 16)) {
                @branchHint(.unlikely);
                return mem_ops.handleCodeWrite(cache, op_idx, addr, 16);
            }
        },
    }
    return null;
}

inline fn applyScalarF32(kind: u4, a: f32, b: f32) f32 {
    return switch (kind) {
        0 => a + b,
        1 => a - b,
        2 => a * b,
        3 => a / b,
        4 => if (a < b) a else b, // x86 MINSS returns b on NaN/equal
        5 => if (a > b) a else b, // x86 MAXSS returns b on NaN/equal
        6 => @sqrt(b),
        else => a,
    };
}

inline fn applyScalarF64(kind: u4, a: f64, b: f64) f64 {
    return switch (kind) {
        0 => a + b,
        1 => a - b,
        2 => a * b,
        3 => a / b,
        4 => if (a < b) a else b,
        5 => if (a > b) a else b,
        6 => @sqrt(b),
        else => a,
    };
}

inline fn applyVecF32(kind: u4, va: @Vector(4, f32), vb: @Vector(4, f32)) @Vector(4, f32) {
    return switch (kind) {
        0 => va + vb,
        1 => va - vb,
        2 => va * vb,
        3 => va / vb,
        4 => @select(f32, va < vb, va, vb),
        5 => @select(f32, va > vb, va, vb),
        6 => @sqrt(vb),
        else => va,
    };
}

inline fn applyVecF64(kind: u4, va: @Vector(2, f64), vb: @Vector(2, f64)) @Vector(2, f64) {
    return switch (kind) {
        0 => va + vb,
        1 => va - vb,
        2 => va * vb,
        3 => va / vb,
        4 => @select(f64, va < vb, va, vb),
        5 => @select(f64, va > vb, va, vb),
        6 => @sqrt(vb),
        else => va,
    };
}

/// Executes reg-reg SSE/SSE2 FP, bitwise, and shuffle ops (`sse_fp_rr`).
pub inline fn execSseFpRR(cpu: *Cpu, op: Op) void {
    const dst: u3 = @truncate(op.a);
    const src: u3 = @truncate(op.b);
    const kind: u4 = @truncate(op.c);
    const variant: u2 = @truncate(op.c >> 4);
    if (kind <= 6) {
        switch (variant) {
            0 => { // SS (f32)
                const a: f32 = @bitCast(@as(u32, @truncate(cpu.xmm[dst])));
                const b: f32 = @bitCast(@as(u32, @truncate(cpu.xmm[src])));
                const res: u32 = @bitCast(applyScalarF32(kind, a, b));
                cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF)) | res;
            },
            1 => { // SD (f64)
                const a: f64 = @bitCast(@as(u64, @truncate(cpu.xmm[dst])));
                const b: f64 = @bitCast(@as(u64, @truncate(cpu.xmm[src])));
                const res: u64 = @bitCast(applyScalarF64(kind, a, b));
                cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | res;
            },
            2 => { // PS (4xf32)
                const va: @Vector(4, f32) = @bitCast(cpu.xmm[dst]);
                const vb: @Vector(4, f32) = @bitCast(cpu.xmm[src]);
                cpu.xmm[dst] = @bitCast(applyVecF32(kind, va, vb));
            },
            3 => { // PD (2xf64)
                const va: @Vector(2, f64) = @bitCast(cpu.xmm[dst]);
                const vb: @Vector(2, f64) = @bitCast(cpu.xmm[src]);
                cpu.xmm[dst] = @bitCast(applyVecF64(kind, va, vb));
            },
        }
        return;
    }
    switch (kind) {
        7 => cpu.xmm[dst] ^= cpu.xmm[src], // XORPS/PD / PXOR
        8 => cpu.xmm[dst] &= cpu.xmm[src], // ANDPS/PD / PAND
        9 => cpu.xmm[dst] |= cpu.xmm[src], // ORPS/PD / POR
        10 => cpu.xmm[dst] = (~cpu.xmm[dst]) & cpu.xmm[src], // ANDNPS/PD / PANDN
        11 => { // SHUFPS
            const imm: u8 = @truncate(@as(u32, @bitCast(op.imm)));
            const a: [4]u32 = @bitCast(cpu.xmm[dst]);
            const b: [4]u32 = @bitCast(cpu.xmm[src]);
            cpu.xmm[dst] = @bitCast([4]u32{ a[imm & 3], a[(imm >> 2) & 3], b[(imm >> 4) & 3], b[(imm >> 6) & 3] });
        },
        12 => { // SHUFPD
            const imm: u8 = @truncate(@as(u32, @bitCast(op.imm)));
            const a: [2]u64 = @bitCast(cpu.xmm[dst]);
            const b: [2]u64 = @bitCast(cpu.xmm[src]);
            cpu.xmm[dst] = @bitCast([2]u64{ a[imm & 1], b[(imm >> 1) & 1] });
        },
        13 => { // UNPCKLPS
            const a: [4]u32 = @bitCast(cpu.xmm[dst]);
            const b: [4]u32 = @bitCast(cpu.xmm[src]);
            cpu.xmm[dst] = @bitCast([4]u32{ a[0], b[0], a[1], b[1] });
        },
        14 => { // UNPCKHPS
            const a: [4]u32 = @bitCast(cpu.xmm[dst]);
            const b: [4]u32 = @bitCast(cpu.xmm[src]);
            cpu.xmm[dst] = @bitCast([4]u32{ a[2], b[2], a[3], b[3] });
        },
        15 => { // UNPCKLPD (imm==0) / UNPCKHPD (imm==1)
            const a: [2]u64 = @bitCast(cpu.xmm[dst]);
            const b: [2]u64 = @bitCast(cpu.xmm[src]);
            cpu.xmm[dst] = if (op.imm == 0) @bitCast([2]u64{ a[0], b[0] }) else @bitCast([2]u64{ a[1], b[1] });
        },
        else => {},
    }
}

/// Executes reg-mem SSE/SSE2 FP & bitwise ops (`sse_fp_mem`).
pub inline fn execSseFpMem(
    comptime linear: bool,
    cpu: *Cpu,
    r: *const [8]u32,
    op: Op,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
) void {
    const Mem = mem_ops.MemOps(linear);
    const dst: u3 = @truncate(op.a);
    const addr = calcEa(r, op.a >> 4, op.b, op.imm);
    const kind: u4 = @truncate(op.c);
    const variant: u2 = @truncate(op.c >> 4);
    if (kind <= 6) {
        switch (variant) {
            0 => {
                const a: f32 = @bitCast(@as(u32, @truncate(cpu.xmm[dst])));
                const b: f32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, addr));
                const res: u32 = @bitCast(applyScalarF32(kind, a, b));
                cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF)) | res;
            },
            1 => {
                const a: f64 = @bitCast(@as(u64, @truncate(cpu.xmm[dst])));
                const b: f64 = @bitCast(Mem.read64(mem_ptr, mem_base, mem_limit, addr));
                const res: u64 = @bitCast(applyScalarF64(kind, a, b));
                cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | res;
            },
            2 => {
                const va: @Vector(4, f32) = @bitCast(cpu.xmm[dst]);
                const vb: @Vector(4, f32) = @bitCast(Mem.read128(mem_ptr, mem_base, mem_limit, addr));
                cpu.xmm[dst] = @bitCast(applyVecF32(kind, va, vb));
            },
            3 => {
                const va: @Vector(2, f64) = @bitCast(cpu.xmm[dst]);
                const vb: @Vector(2, f64) = @bitCast(Mem.read128(mem_ptr, mem_base, mem_limit, addr));
                cpu.xmm[dst] = @bitCast(applyVecF64(kind, va, vb));
            },
        }
        return;
    }
    const m = Mem.read128(mem_ptr, mem_base, mem_limit, addr);
    switch (kind) {
        7 => cpu.xmm[dst] ^= m,
        8 => cpu.xmm[dst] &= m,
        9 => cpu.xmm[dst] |= m,
        10 => cpu.xmm[dst] = (~cpu.xmm[dst]) & m,
        else => {},
    }
}

/// Executes `UCOMISS`/`UCOMISD`/`COMISS`/`COMISD` (`sse_ucomis`).
/// `c` bit 0 = is_f64, bit 1 = is_mem.
/// Reg-reg: `a = dst`, `b = src`. Mem: `a = dst | (base << 4)`, `b = idx|(scale<<4) or 0xFF`, `imm = disp`.
pub noinline fn execSseUcomis(
    comptime linear: bool,
    cpu: *Cpu,
    r: *const [8]u32,
    op: Op,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
) void {
    const Mem = mem_ops.MemOps(linear);
    const dst: u3 = @truncate(op.a);
    const is_f64 = (op.c & 1) != 0;
    const is_mem = (op.c & 2) != 0;
    if (is_f64) {
        const a: f64 = @bitCast(@as(u64, @truncate(cpu.xmm[dst])));
        const b: f64 = if (is_mem)
            @bitCast(Mem.read64(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)))
        else
            @bitCast(@as(u64, @truncate(cpu.xmm[@as(u3, @truncate(op.b))])));
        sse_mod.compareToFlags(cpu, f64, a, b);
    } else {
        const a: f32 = @bitCast(@as(u32, @truncate(cpu.xmm[dst])));
        const b: f32 = if (is_mem)
            @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)))
        else
            @bitCast(@as(u32, @truncate(cpu.xmm[@as(u3, @truncate(op.b))])));
        sse_mod.compareToFlags(cpu, f32, a, b);
    }
}

inline fn truncFloatToI32(comptime T: type, x: T) u32 {
    if (std.math.isNan(x) or x < -2147483648.0 or x >= 2147483648.0) return 0x8000_0000;
    return @bitCast(@as(i32, @intFromFloat(@trunc(x))));
}

/// Executes SSE/SSE2 conversions (`sse_cvt`).
pub noinline fn execSseCvt(
    comptime linear: bool,
    cpu: *Cpu,
    r: *[8]u32,
    op: Op,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
) void {
    const Mem = mem_ops.MemOps(linear);
    const sub: SseCvtSub = @fromBackingInt(@intCast(op.c));
    const dst: u3 = @truncate(op.a);
    switch (sub) {
        .cvtsi2ss_r => {
            const f: f32 = @floatFromInt(@as(i32, @bitCast(r[@as(u3, @truncate(op.b))])));
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF)) | @as(u32, @bitCast(f));
        },
        .cvtsi2sd_r => {
            const f: f64 = @floatFromInt(@as(i32, @bitCast(r[@as(u3, @truncate(op.b))])));
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | @as(u64, @bitCast(f));
        },
        .cvtsi2ss_m => {
            const v: i32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)));
            const f: f32 = @floatFromInt(v);
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF)) | @as(u32, @bitCast(f));
        },
        .cvtsi2sd_m => {
            const v: i32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)));
            const f: f64 = @floatFromInt(v);
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | @as(u64, @bitCast(f));
        },
        .cvttss2si_r => {
            const f: f32 = @bitCast(@as(u32, @truncate(cpu.xmm[@as(u3, @truncate(op.b))])));
            r[dst] = truncFloatToI32(f32, f);
        },
        .cvttsd2si_r => {
            const f: f64 = @bitCast(@as(u64, @truncate(cpu.xmm[@as(u3, @truncate(op.b))])));
            r[dst] = truncFloatToI32(f64, f);
        },
        .cvttss2si_m => {
            const f: f32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)));
            r[dst] = truncFloatToI32(f32, f);
        },
        .cvttsd2si_m => {
            const f: f64 = @bitCast(Mem.read64(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)));
            r[dst] = truncFloatToI32(f64, f);
        },
        .cvtss2sd_r => {
            const f: f32 = @bitCast(@as(u32, @truncate(cpu.xmm[@as(u3, @truncate(op.b))])));
            const d: f64 = @floatCast(f);
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | @as(u64, @bitCast(d));
        },
        .cvtsd2ss_r => {
            const d: f64 = @bitCast(@as(u64, @truncate(cpu.xmm[@as(u3, @truncate(op.b))])));
            const f: f32 = @floatCast(d);
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF)) | @as(u32, @bitCast(f));
        },
        .cvtss2sd_m => {
            const f: f32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)));
            const d: f64 = @floatCast(f);
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF_FFFF_FFFF)) | @as(u64, @bitCast(d));
        },
        .cvtsd2ss_m => {
            const d: f64 = @bitCast(Mem.read64(mem_ptr, mem_base, mem_limit, calcEa(r, op.a >> 4, op.b, op.imm)));
            const f: f32 = @floatCast(d);
            cpu.xmm[dst] = (cpu.xmm[dst] & ~@as(u128, 0xFFFF_FFFF)) | @as(u32, @bitCast(f));
        },
        .cvtdq2ps_r => {
            const ints: [4]i32 = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
            cpu.xmm[dst] = @bitCast([4]f32{ @floatFromInt(ints[0]), @floatFromInt(ints[1]), @floatFromInt(ints[2]), @floatFromInt(ints[3]) });
        },
        .cvtps2pd_r => {
            const fs: [4]f32 = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
            cpu.xmm[dst] = @bitCast([2]f64{ @floatCast(fs[0]), @floatCast(fs[1]) });
        },
        .cvtpd2ps_r => {
            const ds: [2]f64 = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
            cpu.xmm[dst] = @bitCast([4]f32{ @floatCast(ds[0]), @floatCast(ds[1]), 0.0, 0.0 });
        },
    }
}

// --- Inline Fast-Path x87 FPU (53-bit f64 Windows default & 64-bit f80 RN masked) ---

inline fn x87ArithFast(comptime T: type, grp: u3, a: T, b: T) ?T {
    const res: T = switch (grp) {
        0 => a + b, // FADD
        1 => a * b, // FMUL
        4 => a - b, // FSUB
        5 => b - a, // FSUBR
        6 => if (b == 0) return null else a / b, // FDIV
        7 => if (a == 0) return null else b / a, // FDIVR
        else => return null,
    };
    if (!std.math.isFinite(res)) return null;
    return res;
}

/// Inline fast-path x87 register/stack/compare/FNSTSW (`x87_reg`).
/// `op.a` = `(op8 - 0xD8) | (modrm_reg << 3)`, `op.b` = `reg | (insn_len << 3)`.
/// Returns `true` if handled, `false` to fall back to `fpu.zig` for exact edge cases.
pub noinline fn execX87Reg(cpu: *Cpu, r: *[8]u32, op: Op) bool {
    const cw = cpu.fpu.control_word;
    if ((cw & 0x0C3F) != 0x003F) return false; // non-RN or unmasked exceptions
    const prec = cw & 0x0300;
    const is_f64 = prec == 0x0200;
    if (comptime builtin.cpu.arch.isWasm()) {
        // Avoid software f80 compiler_rt calls on WebAssembly (and wasm64 __ltxf2 ABI mismatch).
        if (!is_f64) return false;
    } else {
        if (!is_f64 and prec != 0x0300) return false;
    }

    const op8: u8 = 0xD8 + (op.a & 7);
    const mreg: u3 = @truncate(op.a >> 3);
    const st_i: u3 = @truncate(op.b);

    switch (op8) {
        0xD8 => { // FADD/FMUL/FCOM/FCOMP/FSUB/FSUBR/FDIV/FDIVR ST(0), ST(i)
            if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(st_i)) return false;
            if (mreg == 2 or mreg == 3) {
                cpu.fpu.compare(cpu.fpu.st(st_i), false);
                if (mreg == 3) cpu.fpu.drop();
                return true;
            }
            if ((cpu.fpu.status_word & 0x20) == 0) return false; // let fpu.zig set sticky PE on first inexact op
            const a80 = cpu.fpu.st(0);
            const b80 = cpu.fpu.st(st_i);
            const res: f80 = if (comptime builtin.cpu.arch.isWasm())
                x87ArithFast(f64, mreg, @floatCast(a80), @floatCast(b80)) orelse return false
            else if (is_f64)
                x87ArithFast(f64, mreg, @floatCast(a80), @floatCast(b80)) orelse return false
            else
                x87ArithFast(f80, mreg, a80, b80) orelse return false;
            cpu.fpu.setSt(0, res);
            return true;
        },
        0xD9 => {
            if (mreg == 0) { // FLD ST(i)
                if (cpu.fpu.isEmpty(st_i) or !cpu.fpu.isEmpty(7)) return false;
                const val = cpu.fpu.st(st_i);
                cpu.fpu.top -%= 1;
                cpu.fpu.setSt(0, val);
                return true;
            }
            if (mreg == 1) { // FXCH ST(i)
                if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(st_i)) return false;
                const a = cpu.fpu.st(0);
                cpu.fpu.setSt(0, cpu.fpu.st(st_i));
                cpu.fpu.setSt(st_i, a);
                return true;
            }
            if (mreg == 4 and st_i == 0) { // FCHS
                if (cpu.fpu.isEmpty(0)) return false;
                cpu.fpu.setSt(0, -cpu.fpu.st(0));
                return true;
            }
            if (mreg == 4 and st_i == 1) { // FABS
                if (cpu.fpu.isEmpty(0)) return false;
                cpu.fpu.setSt(0, @abs(cpu.fpu.st(0)));
                return true;
            }
            if (mreg == 5 and (st_i == 0 or st_i == 6)) { // FLD1 / FLDZ
                if (!cpu.fpu.isEmpty(7)) return false;
                cpu.fpu.top -%= 1;
                cpu.fpu.setSt(0, if (st_i == 0) 1.0 else 0.0);
                return true;
            }
            if (mreg == 7 and st_i == 2) { // FSQRT
                if (cpu.fpu.isEmpty(0) or (cpu.fpu.status_word & 0x20) == 0) return false;
                const a80 = cpu.fpu.st(0);
                if (comptime builtin.cpu.arch.isWasm()) {
                    const a64: f64 = @floatCast(a80);
                    if (a64 < 0 or !std.math.isFinite(a64)) return false;
                    cpu.fpu.setSt(0, @floatCast(@sqrt(a64)));
                } else {
                    if (a80 < 0 or !std.math.isFinite(a80)) return false;
                    const res: f80 = if (is_f64) @sqrt(@as(f64, @floatCast(a80))) else @sqrt(a80);
                    cpu.fpu.setSt(0, res);
                }
                return true;
            }
            return false;
        },
        0xDA => {
            if (mreg == 5 and st_i == 1) { // FUCOMPP
                if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(1)) return false;
                cpu.fpu.compare(cpu.fpu.st(1), true);
                cpu.fpu.drop();
                cpu.fpu.drop();
                return true;
            }
            return false;
        },
        0xDB => {
            if (mreg == 5 or mreg == 6) { // FUCOMI / FCOMI
                if (comptime builtin.cpu.arch.isWasm()) return false;
                if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(st_i)) return false;
                const a = cpu.fpu.st(0);
                const b = cpu.fpu.st(st_i);
                cpu.fpu.signalCompare(a, b, mreg == 5);
                sse_mod.compareToFlags(cpu, f80, a, b);
                return true;
            }
            return false;
        },
        0xDC, 0xDE => { // FADD/FMUL/FSUBR/FSUB/FDIVR/FDIV ST(i), ST(0) [+ pop for DE]
            if (op8 == 0xDE and mreg == 3 and st_i == 1) { // FCOMPP
                if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(1)) return false;
                cpu.fpu.compare(cpu.fpu.st(1), false);
                cpu.fpu.drop();
                cpu.fpu.drop();
                return true;
            }
            if (mreg == 2 or mreg == 3) return false;
            if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(st_i) or (cpu.fpu.status_word & 0x20) == 0) return false;
            const a80 = cpu.fpu.st(st_i);
            const b80 = cpu.fpu.st(0);
            // Note: in DC/DE, /4 is FSUBR (ST(0)-ST(i)) and /5 is FSUB (ST(i)-ST(0)), /6 FDIVR, /7 FDIV!
            const mapped_grp: u3 = switch (mreg) {
                0 => 0,
                1 => 1,
                4 => 5,
                5 => 4,
                6 => 7,
                7 => 6,
                else => return false,
            };
            const res: f80 = if (comptime builtin.cpu.arch.isWasm())
                x87ArithFast(f64, mapped_grp, @floatCast(a80), @floatCast(b80)) orelse return false
            else if (is_f64)
                x87ArithFast(f64, mapped_grp, @floatCast(a80), @floatCast(b80)) orelse return false
            else
                x87ArithFast(f80, mapped_grp, a80, b80) orelse return false;
            cpu.fpu.setSt(st_i, res);
            if (op8 == 0xDE) cpu.fpu.drop();
            return true;
        },
        0xDD => {
            if (mreg == 2 or mreg == 3) { // FST / FSTP ST(i)
                if (cpu.fpu.isEmpty(0)) return false;
                cpu.fpu.setSt(st_i, cpu.fpu.st(0));
                if (mreg == 3) cpu.fpu.drop();
                return true;
            }
            if (mreg == 4 or mreg == 5) { // FUCOM / FUCOMP ST(i)
                if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(st_i)) return false;
                cpu.fpu.compare(cpu.fpu.st(st_i), true);
                if (mreg == 5) cpu.fpu.drop();
                return true;
            }
            return false;
        },
        0xDF => {
            if (mreg == 4 and st_i == 0) { // FNSTSW AX
                const sw = cpu.fpu.getStatusWord();
                r[0] = (r[0] & 0xFFFF_0000) | sw;
                return true;
            }
            if (mreg == 5 or mreg == 6) { // FUCOMIP / FCOMIP
                if (comptime builtin.cpu.arch.isWasm()) return false;
                if (cpu.fpu.isEmpty(0) or cpu.fpu.isEmpty(st_i)) return false;
                const a = cpu.fpu.st(0);
                const b = cpu.fpu.st(st_i);
                cpu.fpu.signalCompare(a, b, mreg == 5);
                sse_mod.compareToFlags(cpu, f80, a, b);
                cpu.fpu.drop();
                return true;
            }
            return false;
        },
        else => return false,
    }
}

pub const X87MemResult = union(enum) {
    ok,
    fallback,
    smc: u32,
};

/// Inline fast-path x87 memory ops (`x87_mem`): `FLD`/`FST`/`FSTP`/`FADD`/`FMUL`/`FSUB`/`FDIV` m32/m64, `FILD`/`FISTP` m32.
pub noinline fn execX87Mem(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *const [8]u32,
    op: Op,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
    w0_start: u32,
    w0_len: u32,
) X87MemResult {
    const Mem = mem_ops.MemOps(linear);
    const cw = cpu.fpu.control_word;
    if ((cw & 0x0C3F) != 0x003F) return .fallback;
    const prec = cw & 0x0300;
    const is_f64 = prec == 0x0200;
    if (comptime builtin.cpu.arch.isWasm()) {
        if (!is_f64) return .fallback;
    } else {
        if (!is_f64 and prec != 0x0300) return .fallback;
    }

    const op8: u8 = 0xD8 + (op.a & 7);
    const mreg: u3 = @truncate(op.a >> 3);
    const addr = calcEa(r, op.b, op.c, op.imm);

    switch (op8) {
        0xD8, 0xDC => { // m32/m64 arithmetic/compare with ST(0)
            if (cpu.fpu.isEmpty(0)) return .fallback;
            const mval_f64: f64 = if (op8 == 0xD8)
                @floatCast(@as(f32, @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, addr))))
            else
                @bitCast(Mem.read64(mem_ptr, mem_base, mem_limit, addr));
            if (!std.math.isFinite(mval_f64)) return .fallback;
            if (mreg == 2 or mreg == 3) {
                cpu.fpu.compare(@floatCast(mval_f64), false);
                if (mreg == 3) cpu.fpu.drop();
                return .ok;
            }
            if ((cpu.fpu.status_word & 0x20) == 0) return .fallback;
            const a80 = cpu.fpu.st(0);
            const res: f80 = if (comptime builtin.cpu.arch.isWasm())
                x87ArithFast(f64, mreg, @floatCast(a80), mval_f64) orelse return .fallback
            else if (is_f64)
                x87ArithFast(f64, mreg, @floatCast(a80), mval_f64) orelse return .fallback
            else
                x87ArithFast(f80, mreg, a80, @floatCast(mval_f64)) orelse return .fallback;
            cpu.fpu.setSt(0, res);
            return .ok;
        },
        0xD9 => { // FLD m32 (/0), FST m32 (/2), FSTP m32 (/3)
            if (mreg == 0) {
                if (!cpu.fpu.isEmpty(7)) return .fallback;
                const f: f32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, addr));
                if (!std.math.isFinite(f)) return .fallback;
                cpu.fpu.top -%= 1;
                cpu.fpu.setSt(0, @floatCast(f));
                return .ok;
            }
            if (mreg == 2 or mreg == 3) {
                if (cpu.fpu.isEmpty(0) or (cpu.fpu.status_word & 0x20) == 0) return .fallback;
                const f: f32 = @floatCast(cpu.fpu.st(0));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @bitCast(f));
                if (mreg == 3) cpu.fpu.drop();
                if (cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, op_idx, addr, 4)) |re| return .{ .smc = re };
                }
                return .ok;
            }
            return .fallback;
        },
        0xDD => { // FLD m64 (/0), FST m64 (/2), FSTP m64 (/3)
            if (mreg == 0) {
                if (!cpu.fpu.isEmpty(7)) return .fallback;
                const d: f64 = @bitCast(Mem.read64(mem_ptr, mem_base, mem_limit, addr));
                if (!std.math.isFinite(d)) return .fallback;
                cpu.fpu.top -%= 1;
                cpu.fpu.setSt(0, @floatCast(d));
                return .ok;
            }
            if (mreg == 2 or mreg == 3) {
                if (cpu.fpu.isEmpty(0) or (cpu.fpu.status_word & 0x20) == 0) return .fallback;
                const d: f64 = @floatCast(cpu.fpu.st(0));
                Mem.write64(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, @bitCast(d));
                if (mreg == 3) cpu.fpu.drop();
                if (cache.pageHasCodeSpan(addr, 8)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, op_idx, addr, 8)) |re| return .{ .smc = re };
                }
                return .ok;
            }
            return .fallback;
        },
        0xDB => { // FILD m32 (/0), FIST m32 (/2), FISTP m32 (/3)
            if (mreg == 0) {
                if (!cpu.fpu.isEmpty(7)) return .fallback;
                const iv: i32 = @bitCast(Mem.read32(mem_ptr, mem_base, mem_limit, addr));
                cpu.fpu.top -%= 1;
                cpu.fpu.setSt(0, @floatFromInt(iv));
                return .ok;
            }
            if (mreg == 2 or mreg == 3) {
                if (cpu.fpu.isEmpty(0) or (cpu.fpu.status_word & 0x20) == 0) return .fallback;
                const v: f64 = @floatCast(cpu.fpu.st(0));
                if (!std.math.isFinite(v) or v < -2147483648.0 or v >= 2147483648.0) return .fallback;
                // Round-to-nearest-even matches RN control word.
                const rounded = @round(v);
                var iv_f = rounded;
                if (@abs(v - rounded) == 0.5) {
                    const even = @rem(rounded, 2.0);
                    if (even != 0.0) iv_f = rounded - std.math.sign(rounded);
                }
                if (iv_f < -2147483648.0 or iv_f >= 2147483648.0) return .fallback;
                const iv: i32 = @intFromFloat(iv_f);
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @bitCast(iv));
                if (mreg == 3) cpu.fpu.drop();
                if (cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, op_idx, addr, 4)) |re| return .{ .smc = re };
                }
                return .ok;
            }
            return .fallback;
        },
        else => return .fallback,
    }
}
