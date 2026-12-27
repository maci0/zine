//! Basic-block x86-32 -> ARM64 (AArch64) translator for Tier 2 native JIT.
//!
//! Tracks ARM64 carry polarity (`FlagsMode`: `.x86_cf` vs `.arm_sub_cf`) so
//! `CMP`/`SUB + Jcc` emits zero extra instructions while `ADC`/`SBB` and block
//! exits canonicalize `NZCV` to x86 carry convention (`C = x86 CF`).

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const decoder = @import("../decoder.zig");
const state = @import("state.zig");
const emitter = @import("emitter.zig");

const Cpu = cpu_mod.Cpu;
const Instruction = decoder.Instruction;
const AArch64Jit = state.AArch64Jit;
const ExitReason = state.ExitReason;
const Emitter = emitter.Emitter;
const Cond = emitter.Cond;
const hashCode = state.hashCode;
const CODE_SLAB_SIZE = state.CODE_SLAB_SIZE;
const MAX_BLOCKS = state.MAX_BLOCKS;
const MAX_BLOCK_INSNS = state.MAX_BLOCK_INSNS;
const EMPTY_EIP = state.EMPTY_EIP;

const FlagsMode = enum { x86_cf, arm_sub_cf };

const ColdStub = struct {
    kind: enum { fallback, smc, smc_w17, patch_b, patch_bcond },
    branch_off: usize,
    patch_site_off: usize = 0,
    eip: u32,
    size: u32 = 0,
    restore_nzcv: bool = false,
    invert_cf_on_exit: bool = false,
};

const MAX_STUBS = 256;

const DecodedInsn = struct {
    eip: u32,
    next_eip: u32,
    insn: Instruction,
    flags_live_before: bool = true,
    flags_live_after: bool = true,
    cf_live_after: bool = true,
};

fn isBlockTerminator(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x70...0x7F, 0x0F80...0x0F8F => true,
        0xE0...0xE3, 0xE8, 0xE9, 0xEB => true,
        0xC2, 0xC3, 0xCA, 0xCB, 0xCF => true,
        0xCC, 0xCD, 0xCE, 0xF4 => true,
        0xFF => insn.has_modrm and (insn.modrm_reg == 2 or insn.modrm_reg == 4),
        else => false,
    };
}

fn insnReadsFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x10...0x15, 0x18...0x1D => true,
        0x70...0x7F, 0x0F80...0x0F8F => true,
        0x0F90...0x0F9F, 0x0F40...0x0F4F => true,
        0x80, 0x81, 0x82, 0x83 => insn.modrm_reg == 2 or insn.modrm_reg == 3,
        0x9C, 0x9F, 0xCE, 0xE0, 0xE1, 0xF5 => true,
        0x27, 0x2F, 0x37, 0x3F => true,
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => insn.modrm_reg == 2 or insn.modrm_reg == 3,
        else => false,
    };
}

fn insnKillsAllFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x00...0x05, 0x08...0x0D, 0x20...0x25, 0x28...0x2D, 0x30...0x35, 0x38...0x3D => true,
        0x80, 0x81, 0x82, 0x83 => insn.has_modrm and insn.modrm_reg != 2 and insn.modrm_reg != 3,
        0x84, 0x85, 0xA8, 0xA9 => true,
        0x0F2E, 0x0F2F => true,
        0xF6, 0xF7 => insn.has_modrm and (insn.modrm_reg == 0 or insn.modrm_reg == 1 or insn.modrm_reg == 3),
        else => false,
    };
}

fn insnPreservesFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x88...0x8B, 0xB0...0xBF, 0xA0...0xA3, 0xC6, 0xC7 => true,
        0x8D, 0x8F, 0x90, 0x98, 0x99, 0x50...0x5F, 0x68, 0x6A, 0x86, 0x87, 0x91...0x97, 0xC9 => true,
        0xE8, 0xE9, 0xEB => true,
        0xFF => insn.has_modrm and (insn.modrm_reg == 2 or insn.modrm_reg == 4 or insn.modrm_reg == 6),
        0x0FB6, 0x0FB7, 0x0FBE, 0x0FBF, 0x0FC8...0x0FCF, 0x0F18...0x0F1F => true,
        0x0F10...0x0F17, 0x0F28...0x0F2D, 0x0F51...0x0F76, 0x0F7E, 0x0F7F, 0x0FD1...0x0FFE => true,
        else => false,
    };
}

fn insnIsIncDec(insn: *const Instruction) bool {
    return insn.opcode >= 0x40 and insn.opcode <= 0x4F;
}

const FlagUse = struct { other: bool, cf: bool };

fn jccFlagUse(cc: u4) FlagUse {
    return switch (cc >> 1) {
        1 => .{ .other = false, .cf = true },
        3 => .{ .other = true, .cf = true },
        else => .{ .other = true, .cf = false },
    };
}

fn stepForwardFlagUse(insn: *const Instruction, other_killed: *bool, cf_killed: *bool, need_other: *bool, need_cf: *bool) bool {
    if (insnKillsAllFlags(insn)) {
        other_killed.* = true;
        cf_killed.* = true;
        return false;
    }
    if ((insn.opcode >= 0x70 and insn.opcode <= 0x7F) or
        (insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F) or
        (insn.opcode >= 0x0F90 and insn.opcode <= 0x0F9F) or
        (insn.opcode >= 0x0F40 and insn.opcode <= 0x0F4F))
    {
        const u = jccFlagUse(@truncate(insn.opcode));
        if (u.other and !other_killed.*) need_other.* = true;
        if (u.cf and !cf_killed.*) need_cf.* = true;
        return insn.opcode >= 0x0F40 and insn.opcode <= 0x0F9F and !(insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F);
    }
    if (insnIsIncDec(insn)) {
        other_killed.* = true;
        return true;
    }
    if (insn.opcode == 0x10 or insn.opcode == 0x11 or insn.opcode == 0x12 or insn.opcode == 0x13 or
        insn.opcode == 0x14 or insn.opcode == 0x15 or insn.opcode == 0x18 or insn.opcode == 0x19 or
        insn.opcode == 0x1A or insn.opcode == 0x1B or insn.opcode == 0x1C or insn.opcode == 0x1D or
        ((insn.opcode == 0x80 or insn.opcode == 0x81 or insn.opcode == 0x82 or insn.opcode == 0x83) and
            insn.has_modrm and (insn.modrm_reg == 2 or insn.modrm_reg == 3)))
    {
        if (!cf_killed.*) need_cf.* = true;
        other_killed.* = true;
        cf_killed.* = true;
        return false;
    }
    if (insn.opcode == 0x0FAF or insn.opcode == 0x69 or insn.opcode == 0x6B) {
        cf_killed.* = true;
        return true;
    }
    if (insnPreservesFlags(insn)) return !isBlockTerminator(insn);
    if (!other_killed.*) need_other.* = true;
    if (!cf_killed.*) need_cf.* = true;
    return false;
}

fn peekTargetFlagUse(cpu: *const Cpu, start_eip: u32) FlagUse {
    var other_killed = false;
    var cf_killed = false;
    var need_other = false;
    var need_cf = false;
    var eip = start_eip;
    for (0..16) |_| {
        const code = cpu.memory.readArray(16, eip) orelse break;
        const insn = decoder.decode(code);
        if (insn.length == 0) break;
        if (!stepForwardFlagUse(&insn, &other_killed, &cf_killed, &need_other, &need_cf)) {
            if (other_killed and cf_killed) break;
            if (!other_killed) need_other = true;
            if (!cf_killed) need_cf = true;
            break;
        }
        eip +%= insn.length;
    }
    if (!other_killed) need_other = true;
    if (!cf_killed) need_cf = true;
    return .{ .other = need_other, .cf = need_cf };
}

fn computeFlagLiveness(cpu: *const Cpu, start_eip: u32, insns: []DecodedInsn) void {
    const last = &insns[insns.len - 1];
    var other_live = true;
    var cf_live = true;

    if (isJcc(&last.insn)) |_| {
        const target = last.next_eip +% last.insn.imm;
        const fall = last.next_eip;
        const fall_use = peekTargetFlagUse(cpu, fall);
        if (target == start_eip) {
            var other_killed = false;
            var cf_killed = false;
            var body_other = false;
            var body_cf = false;
            for (insns) |*d| {
                if (!stepForwardFlagUse(&d.insn, &other_killed, &cf_killed, &body_other, &body_cf)) break;
            }
            other_live = fall_use.other or body_other;
            cf_live = fall_use.cf or body_cf;
        } else {
            const taken_use = peekTargetFlagUse(cpu, target);
            other_live = taken_use.other or fall_use.other;
            cf_live = taken_use.cf or fall_use.cf;
        }
    } else if ((last.insn.opcode == 0xE8 or last.insn.opcode == 0xE9 or last.insn.opcode == 0xEB) and
        last.insn.op0_kind == .rel and !last.insn.operand_size_override)
    {
        const target = last.next_eip +% last.insn.imm;
        const use = peekTargetFlagUse(cpu, target);
        other_live = use.other;
        cf_live = use.cf;
    }

    var i = insns.len;
    while (i > 0) {
        i -= 1;
        const insn = &insns[i].insn;
        insns[i].flags_live_after = other_live or cf_live;
        insns[i].cf_live_after = cf_live;
        if (insnKillsAllFlags(insn)) {
            other_live = false;
            cf_live = false;
        } else if (insn.opcode == 0x10 or insn.opcode == 0x11 or insn.opcode == 0x12 or insn.opcode == 0x13 or
            insn.opcode == 0x14 or insn.opcode == 0x15 or insn.opcode == 0x18 or insn.opcode == 0x19 or
            insn.opcode == 0x1A or insn.opcode == 0x1B or insn.opcode == 0x1C or insn.opcode == 0x1D or
            ((insn.opcode == 0x80 or insn.opcode == 0x81 or insn.opcode == 0x82 or insn.opcode == 0x83) and
                insn.has_modrm and (insn.modrm_reg == 2 or insn.modrm_reg == 3)))
        {
            other_live = false;
            cf_live = true;
        } else if (insnIsIncDec(insn)) {
            other_live = false;
        } else if (insn.opcode == 0x0FAF or insn.opcode == 0x69 or insn.opcode == 0x6B) {
            cf_live = false;
        } else if ((insn.opcode >= 0x70 and insn.opcode <= 0x7F) or
            (insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F) or
            (insn.opcode >= 0x0F90 and insn.opcode <= 0x0F9F) or
            (insn.opcode >= 0x0F40 and insn.opcode <= 0x0F4F))
        {
            const u = jccFlagUse(@truncate(insn.opcode));
            if (u.other) other_live = true;
            if (u.cf) cf_live = true;
        } else if (insnReadsFlags(insn) or !insnPreservesFlags(insn)) {
            other_live = true;
            cf_live = true;
        }
        insns[i].flags_live_before = other_live or cf_live;
    }
}

fn isJcc(insn: *const Instruction) ?u4 {
    if ((insn.opcode >= 0x70 and insn.opcode <= 0x7F) or (insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F)) {
        if (insn.op0_kind == .rel and !insn.operand_size_override) return @truncate(insn.opcode);
    }
    return null;
}

/// Maps x86 condition code `cc` to ARM64 `Cond` given current carry polarity.
/// Returns `null` for parity conditions (`JP`/`JNP`: 0xA/0xB) which fall back.
fn x86CcToArm(cc: u4, mode: FlagsMode) ?Cond {
    return switch (cc) {
        0x0 => .vs, // O
        0x1 => .vc, // NO
        0x2 => if (mode == .arm_sub_cf) .cc else .cs, // B / CF=1
        0x3 => if (mode == .arm_sub_cf) .cs else .cc, // AE / CF=0
        0x4 => .eq, // E / ZF=1
        0x5 => .ne, // NE / ZF=0
        0x6 => if (mode == .arm_sub_cf) .ls else null, // BE / CF=1 || ZF=1
        0x7 => if (mode == .arm_sub_cf) .hi else null, // A / CF=0 && ZF=0
        0x8 => .mi, // S
        0x9 => .pl, // NS
        0xA, 0xB => null, // P / NP (not tracked in ARM NZCV)
        0xC => .lt, // L
        0xD => .ge, // GE
        0xE => .le, // LE
        0xF => .gt, // G
    };
}

fn regRegAlu32(insn: *const Instruction) ?u3 {
    if (insn.op_size != .dword or insn.op0_kind != .reg or insn.op1_kind != .reg) return null;
    return switch (insn.opcode) {
        0x01, 0x03 => 0,
        0x09, 0x0B => 1,
        0x11, 0x13 => 2,
        0x19, 0x1B => 3,
        0x21, 0x23 => 4,
        0x29, 0x2B => 5,
        0x31, 0x33 => 6,
        0x39, 0x3B => 7,
        else => null,
    };
}

fn regImmAlu32(insn: *const Instruction) ?u3 {
    if (insn.op_size != .dword or insn.op0_kind != .reg) return null;
    return switch (insn.opcode) {
        0x05 => 0,
        0x0D => 1,
        0x15 => 2,
        0x1D => 3,
        0x25 => 4,
        0x2D => 5,
        0x35 => 6,
        0x3D => 7,
        0x81, 0x83 => if (insn.has_modrm) insn.modrm_reg else null,
        else => null,
    };
}

/// Computes guest offset `W10 = W9 - W22` and guards `W10 <= W21 - size` (and
/// `W9 >= W23` when `is_write`). Preserves NZCV if `d.flags_live_before`.
fn emitBoundsGuard(
    e: *Emitter,
    d: *const DecodedInsn,
    size: u32,
    is_write: bool,
    fmode: FlagsMode,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    if (stub_count.* + 3 > MAX_STUBS) return false;
    const preserve = d.flags_live_before;
    if (preserve) e.mrsNzcv(15);

    // W10 = W9 - W22 (zero-extended into X10 for `[X20, X10]`)
    e.subReg32(10, 9, 22, 0, false);
    // W11 = W21 - size; if (W10 > W11) -> fallback  (note: mem_limit >= 16 verified in run())
    e.subImm32(11, 21, @intCast(size), false);
    e.cmpReg32(10, 11);
    const br0 = e.bCondPlaceholder(.hi);
    stubs[stub_count.*] = .{
        .kind = .fallback,
        .branch_off = br0,
        .eip = d.eip,
        .restore_nzcv = preserve,
        .invert_cf_on_exit = fmode == .arm_sub_cf,
    };
    stub_count.* += 1;

    if (is_write) {
        // Fast path 1: addr >= writable_tail (heap / stack above PE image).
        e.cmpReg32(9, 23);
        const write_ok = e.bCondPlaceholder(.cs);
        // Fast path 2: addr in primaryWritableRange (PE `.data`/`.bss`: [W27, W27 + w0_len)).
        e.subReg32(11, 9, 27, 0, false);
        e.ldr32Off(12, 19, state.OFF_W0_LEN);
        e.subImm32(12, 12, @intCast(size), true);
        const br1 = e.bCondPlaceholder(.cc);
        e.cmpReg32(11, 12);
        const br2 = e.bCondPlaceholder(.hi);
        stubs[stub_count.*] = .{
            .kind = .fallback,
            .branch_off = br1,
            .eip = d.eip,
            .restore_nzcv = preserve,
            .invert_cf_on_exit = fmode == .arm_sub_cf,
        };
        stub_count.* += 1;
        stubs[stub_count.*] = .{
            .kind = .fallback,
            .branch_off = br2,
            .eip = d.eip,
            .restore_nzcv = preserve,
            .invert_cf_on_exit = fmode == .arm_sub_cf,
        };
        stub_count.* += 1;
        e.patchBranchHere(write_ok);
    }

    if (preserve) e.msrNzcv(15);
    return true;
}

/// Emits exact 4 KiB SMC page check on `[W9, W9 + size - 1]` (does not modify NZCV!).
/// Checking both endpoints instead of over-marking `start_eip - 15` prevents false
/// SMC hits when the guest stack sits immediately below page-aligned thunk stubs.
fn emitSmcGuardAt(
    e: *Emitter,
    size: u32,
    resume_eip: u32,
    use_w17: bool,
    fmode: FlagsMode,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    const need: usize = if (size > 1) 2 else 1;
    if (stub_count.* + need > MAX_STUBS) return false;
    // Check start page: LSR W11, W9, #12; LDRB W11, [X24, X11]; CBNZ W11, smc
    e.lsrImm32(11, 9, 12);
    e.ldrbReg(11, 24, 11);
    const br0 = e.cbzPlaceholder(11, true, false);
    stubs[stub_count.*] = .{
        .kind = if (use_w17) .smc_w17 else .smc,
        .branch_off = br0,
        .eip = resume_eip,
        .size = size,
        .invert_cf_on_exit = fmode == .arm_sub_cf,
    };
    stub_count.* += 1;
    if (size > 1) {
        // Check end page `(W9 + size - 1) >> 12` for cross-page stores.
        e.addImm32(11, 9, @intCast(size - 1), false);
        e.lsrImm32(11, 11, 12);
        e.ldrbReg(11, 24, 11);
        const br1 = e.cbzPlaceholder(11, true, false);
        stubs[stub_count.*] = .{
            .kind = if (use_w17) .smc_w17 else .smc,
            .branch_off = br1,
            .eip = resume_eip,
            .size = size,
            .invert_cf_on_exit = fmode == .arm_sub_cf,
        };
        stub_count.* += 1;
    }
    return true;
}

fn emitBranchTo(
    jit: *const AArch64Jit,
    e: *Emitter,
    cond_opt: ?Cond,
    start_eip: u32,
    block_start_addr: usize,
    target_eip: u32,
    fmode: FlagsMode,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    if (target_eip == start_eip) {
        if (cond_opt) |c| e.bCondTo(c, block_start_addr) else e.bTo(block_start_addr);
        return true;
    }
    const tslot = AArch64Jit.hashSlot(target_eip);
    const tentry = jit.state.table[tslot];
    if (tentry.eip == target_eip and tentry.code != 0) {
        if (cond_opt) |c| e.bCondTo(c, tentry.code) else e.bTo(tentry.code);
        return true;
    }
    if (stub_count.* >= MAX_STUBS) {
        if (cond_opt == null) {
            if (fmode == .arm_sub_cf) e.invertCarry();
            e.movImm32(16, @backingInt(ExitReason.dispatch));
            e.movImm32(17, target_eip);
            e.br(26);
            return true;
        }
        return false;
    }
    const site = if (cond_opt) |c| e.bCondPlaceholder(c) else e.bPlaceholder();
    stubs[stub_count.*] = .{
        .kind = if (cond_opt != null) .patch_bcond else .patch_b,
        .branch_off = site,
        .patch_site_off = site,
        .eip = target_eip,
        .invert_cf_on_exit = fmode == .arm_sub_cf,
    };
    stub_count.* += 1;
    return true;
}

/// Reads guest 8-bit register `reg8` (0..3 = AL..BL, 4..7 = AH..BH) into `dst`.
fn emitReadReg8(e: *Emitter, dst: u5, reg8: u3) void {
    const parent: u5 = reg8 & 3;
    if (reg8 < 4) {
        e.ubfm32(dst, parent, 0, 7);
    } else {
        e.ubfm32(dst, parent, 8, 15);
    }
}

/// Writes low 8 bits of `src` into guest 8-bit register `reg8`.
fn emitWriteReg8(e: *Emitter, reg8: u3, src: u5) void {
    const parent: u5 = reg8 & 3;
    if (reg8 < 4) {
        e.bfm32(parent, src, 0, 7);
    } else {
        // BFI parent, src, #8, #8 -> immr = 24, imms = 7
        e.bfm32(parent, src, 24, 7);
    }
}

/// Compiles one x86-32 instruction into native ARM64 instructions.
fn emitInsn(
    jit: *const AArch64Jit,
    e: *Emitter,
    d: *const DecodedInsn,
    start_eip: u32,
    block_start_addr: usize,
    fmode: *FlagsMode,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    const insn = &d.insn;
    if (insn.lock) return false;

    // NOP / multi-byte NOP
    if (insn.opcode == 0x90 or (insn.opcode >= 0x0F18 and insn.opcode <= 0x0F1F)) return true;

    // HLT
    if (insn.opcode == 0xF4) {
        if (fmode.* == .arm_sub_cf) e.invertCarry();
        e.movImm32(16, @backingInt(ExitReason.halt));
        e.movImm32(17, d.next_eip);
        e.br(26);
        return true;
    }

    // INT 0xFE (WASM/AArch64 Win32 stub thunk)
    if (insn.opcode == 0xCD and insn.imm == 0xFE) {
        if (fmode.* == .arm_sub_cf) e.invertCarry();
        e.movImm32(16, @backingInt(ExitReason.int_fe));
        e.movImm32(17, d.next_eip);
        e.br(26);
        return true;
    }

    // Flat 32-bit REP string ops -> bulk Zig helpers
    if (!insn.address16 and insn.seg_override == null) {
        const rep_exit: ?ExitReason = blk: {
            if ((insn.rep or insn.repne) and insn.opcode == 0xA4) break :blk .rep_movsb;
            if ((insn.rep or insn.repne) and insn.opcode == 0xA5 and insn.op_size == .dword) break :blk .rep_movsd;
            if ((insn.rep or insn.repne) and insn.opcode == 0xAA) break :blk .rep_stosb;
            if ((insn.rep or insn.repne) and insn.opcode == 0xAB and insn.op_size == .dword) break :blk .rep_stosd;
            if (insn.repne and !insn.rep and insn.opcode == 0xAE) break :blk .repnz_scasb;
            break :blk null;
        };
        if (rep_exit) |reason| {
            if (fmode.* == .arm_sub_cf) e.invertCarry();
            e.movImm32(16, @backingInt(reason));
            e.movImm32(17, d.next_eip);
            e.br(26);
            return true;
        }
    }

    // --- Control Flow ---
    // JMP rel8 / rel32
    if ((insn.opcode == 0xEB or insn.opcode == 0xE9) and insn.op0_kind == .rel and !insn.operand_size_override) {
        if (d.flags_live_after and fmode.* == .arm_sub_cf) {
            e.invertCarry();
            fmode.* = .x86_cf;
        }
        return emitBranchTo(jit, e, null, start_eip, block_start_addr, d.next_eip +% insn.imm, fmode.*, stubs, stub_count);
    }

    // Jcc rel8 / rel32
    if (isJcc(insn)) |cc| {
        // For BE/A in x86_cf mode, normalize to arm_sub_cf first so ARM HI/LS match!
        if ((cc == 0x6 or cc == 0x7) and fmode.* == .x86_cf) {
            e.invertCarry();
            fmode.* = .arm_sub_cf;
        }
        const cond = x86CcToArm(cc, fmode.*) orelse return false;
        const target = d.next_eip +% insn.imm;
        // If jumping to a non-self block with live flags in arm_sub_cf mode, canonicalize before branching.
        if (d.flags_live_after and target != start_eip and fmode.* == .arm_sub_cf) {
            // Canonicalize on both exits by inverting carry AFTER branch or using a simple branch:
            if (!emitBranchTo(jit, e, cond, start_eip, block_start_addr, target, fmode.*, stubs, stub_count)) return false;
            e.invertCarry();
            fmode.* = .x86_cf;
            return emitBranchTo(jit, e, null, start_eip, block_start_addr, d.next_eip, fmode.*, stubs, stub_count);
        }
        if (!emitBranchTo(jit, e, cond, start_eip, block_start_addr, target, fmode.*, stubs, stub_count)) return false;
        if (d.flags_live_after and fmode.* == .arm_sub_cf) {
            e.invertCarry();
            fmode.* = .x86_cf;
        }
        return emitBranchTo(jit, e, null, start_eip, block_start_addr, d.next_eip, fmode.*, stubs, stub_count);
    }

    // CALL rel32
    if (insn.opcode == 0xE8 and insn.op0_kind == .rel and !insn.operand_size_override) {
        e.subImm32(9, 4, 4, false); // W9 = ESP - 4
        if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
        e.movImm32(12, d.next_eip);
        e.str32Reg(12, 20, 10);
        e.movReg32(4, 9); // ESP = W9
        const target = d.next_eip +% insn.imm;
        if (!emitSmcGuardAt(e, 4, target, false, fmode.*, stubs, stub_count)) return false;
        if (d.flags_live_after and fmode.* == .arm_sub_cf) {
            e.invertCarry();
            fmode.* = .x86_cf;
        }
        return emitBranchTo(jit, e, null, start_eip, block_start_addr, target, fmode.*, stubs, stub_count);
    }

    // RET / RET imm16
    if ((insn.opcode == 0xC3 or insn.opcode == 0xC2) and !insn.operand_size_override) {
        const extra: u32 = if (insn.opcode == 0xC2) (insn.imm & 0xFFFF) else 0;
        e.movReg32(9, 4); // W9 = ESP
        if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
        e.ldr32Reg(17, 20, 10); // W17 = ret_eip
        if (4 + extra <= 4095) {
            e.addImm32(4, 4, @intCast(4 + extra), false);
        } else {
            e.movImm32(12, 4 + extra);
            e.addReg32(4, 4, 12, 0, false);
        }
        if (fmode.* == .arm_sub_cf) {
            e.invertCarry();
            fmode.* = .x86_cf;
        }
        e.emitIndirectDispatch();
        return true;
    }

    // CALL/JMP r/m32 (FF /2, /4)
    if (insn.opcode == 0xFF and insn.has_modrm and !insn.operand_size_override and (insn.modrm_reg == 2 or insn.modrm_reg == 4)) {
        const is_call = insn.modrm_reg == 2;
        if (insn.op0_kind == .reg) {
            e.movReg32(17, insn.op0_reg);
        } else if (insn.op0_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
            e.ldr32Reg(17, 20, 10);
        } else return false;
        if (is_call) {
            e.subImm32(9, 4, 4, false);
            if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
            e.movImm32(12, d.next_eip);
            e.str32Reg(12, 20, 10);
            e.movReg32(4, 9);
            if (!emitSmcGuardAt(e, 4, 0, true, fmode.*, stubs, stub_count)) return false;
        }
        if (fmode.* == .arm_sub_cf) {
            e.invertCarry();
            fmode.* = .x86_cf;
        }
        e.emitIndirectDispatch();
        return true;
    }

    // --- Stack: PUSH / POP / LEAVE ---
    if (insn.op_size == .dword and !insn.operand_size_override) {
        if (insn.opcode >= 0x50 and insn.opcode <= 0x57) {
            e.subImm32(9, 4, 4, false);
            if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
            e.str32Reg(insn.op0_reg, 20, 10);
            e.movReg32(4, 9);
            return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
        }
        if (insn.opcode == 0x68 or insn.opcode == 0x6A) {
            e.subImm32(9, 4, 4, false);
            if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
            e.movImm32(12, insn.imm);
            e.str32Reg(12, 20, 10);
            e.movReg32(4, 9);
            return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
        }
        if (insn.opcode == 0xFF and insn.has_modrm and insn.modrm_reg == 6 and insn.op0_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
            e.ldr32Reg(13, 20, 10);
            e.subImm32(9, 4, 4, false);
            if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
            e.str32Reg(13, 20, 10);
            e.movReg32(4, 9);
            return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
        }
        if (insn.opcode >= 0x58 and insn.opcode <= 0x5F) {
            e.movReg32(9, 4);
            if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
            e.ldr32Reg(12, 20, 10);
            e.addImm32(4, 4, 4, false);
            e.movReg32(insn.op0_reg, 12);
            return true;
        }
        if (insn.opcode == 0xC9) { // LEAVE
            e.movReg32(9, 5); // W9 = EBP
            if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
            e.ldr32Reg(5, 20, 10); // EBP = [old_ebp]
            e.addImm32(4, 9, 4, false); // ESP = old_ebp + 4
            return true;
        }
    }

    // --- MOV 32-bit / 16-bit / 8-bit ---
    if (insn.opcode >= 0xB8 and insn.opcode <= 0xBF and insn.op_size == .dword) {
        e.movImm32(insn.op0_reg, insn.imm);
        return true;
    }
    if (insn.opcode >= 0xB0 and insn.opcode <= 0xB7) {
        e.movImm32(12, insn.imm & 0xFF);
        emitWriteReg8(e, insn.op0_reg, 12);
        return true;
    }
    if (insn.opcode == 0xC7 and insn.has_modrm and insn.modrm_reg == 0 and insn.op_size == .dword) {
        if (insn.op0_kind == .reg) {
            e.movImm32(insn.op0_reg, insn.imm);
            return true;
        }
        if (insn.op0_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
            e.movImm32(12, insn.imm);
            e.str32Reg(12, 20, 10);
            return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    if (insn.opcode == 0xC7 and insn.has_modrm and insn.modrm_reg == 0 and insn.op_size == .word) {
        if (insn.op0_kind == .reg) {
            e.movImm32(12, insn.imm & 0xFFFF);
            e.bfm32(insn.op0_reg, 12, 0, 15);
            return true;
        }
        if (insn.op0_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 2, true, fmode.*, stubs, stub_count)) return false;
            e.movImm32(12, insn.imm & 0xFFFF);
            e.strhReg(12, 20, 10);
            return emitSmcGuardAt(e, 2, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    if ((insn.opcode == 0x89 or insn.opcode == 0x8B) and insn.op_size == .word) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            e.bfm32(insn.op0_reg, insn.op1_reg, 0, 15);
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 2, false, fmode.*, stubs, stub_count)) return false;
            e.ldrhReg(12, 20, 10);
            e.bfm32(insn.op0_reg, 12, 0, 15);
            return true;
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 2, true, fmode.*, stubs, stub_count)) return false;
            e.strhReg(insn.op1_reg, 20, 10);
            return emitSmcGuardAt(e, 2, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    if (insn.opcode == 0xC6 and insn.has_modrm and insn.modrm_reg == 0) {
        if (insn.op0_kind == .reg) {
            e.movImm32(12, insn.imm & 0xFF);
            emitWriteReg8(e, insn.op0_reg, 12);
            return true;
        }
        if (insn.op0_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 1, true, fmode.*, stubs, stub_count)) return false;
            e.movImm32(12, insn.imm & 0xFF);
            e.strbReg(12, 20, 10);
            return emitSmcGuardAt(e, 1, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    if ((insn.opcode == 0x89 or insn.opcode == 0x8B) and insn.op_size == .dword) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            e.movReg32(insn.op0_reg, insn.op1_reg);
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
            e.ldr32Reg(insn.op0_reg, 20, 10);
            return true;
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
            e.str32Reg(insn.op1_reg, 20, 10);
            return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    if (insn.opcode == 0xA1 and insn.op_size == .dword and insn.op0_kind == .mem) {
        if (!e.computeGuestEa(9, insn)) return false;
        if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
        e.ldr32Reg(0, 20, 10);
        return true;
    }
    if (insn.opcode == 0xA3 and insn.op_size == .dword and insn.op1_kind == .mem) {
        if (!e.computeGuestEa(9, insn)) return false;
        if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
        e.str32Reg(0, 20, 10);
        return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
    }
    // MOV 8-bit (88, 8A)
    if (insn.opcode == 0x88 or insn.opcode == 0x8A) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            emitReadReg8(e, 12, insn.op1_reg);
            emitWriteReg8(e, insn.op0_reg, 12);
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 1, false, fmode.*, stubs, stub_count)) return false;
            e.ldrbReg(12, 20, 10);
            emitWriteReg8(e, insn.op0_reg, 12);
            return true;
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 1, true, fmode.*, stubs, stub_count)) return false;
            emitReadReg8(e, 12, insn.op1_reg);
            e.strbReg(12, 20, 10);
            return emitSmcGuardAt(e, 1, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    // MOVZX / MOVSX (0F B6, 0F B7, 0F BE, 0F BF) -> 32-bit dest
    if (!insn.operand_size_override and (insn.opcode == 0x0FB6 or insn.opcode == 0x0FB7 or insn.opcode == 0x0FBE or insn.opcode == 0x0FBF) and insn.op0_kind == .reg) {
        const is_byte = insn.opcode == 0x0FB6 or insn.opcode == 0x0FBE;
        const is_signed = insn.opcode == 0x0FBE or insn.opcode == 0x0FBF;
        if (insn.op1_kind == .reg) {
            if (is_byte) {
                emitReadReg8(e, 12, insn.op1_reg);
                if (is_signed) e.sbfm32(insn.op0_reg, 12, 0, 7) else e.movReg32(insn.op0_reg, 12);
            } else {
                if (is_signed) e.sbfm32(insn.op0_reg, insn.op1_reg, 0, 15) else e.ubfm32(insn.op0_reg, insn.op1_reg, 0, 15);
            }
            return true;
        }
        if (insn.op1_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, if (is_byte) 1 else 2, false, fmode.*, stubs, stub_count)) return false;
            if (is_byte) {
                if (is_signed) e.ldrsbReg32(insn.op0_reg, 20, 10) else e.ldrbReg(insn.op0_reg, 20, 10);
            } else {
                if (is_signed) e.ldrshReg32(insn.op0_reg, 20, 10) else e.ldrhReg(insn.op0_reg, 20, 10);
            }
            return true;
        }
    }

    // LEA r32, [mem] (8D)
    if (insn.opcode == 0x8D and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and insn.mem_seg != .fs) {
        return e.computeGuestEa(insn.op0_reg, insn);
    }

    // --- 32-bit ALU (reg-reg, reg-imm, reg-mem) ---
    if (regRegAlu32(insn)) |grp| {
        const set_f = d.flags_live_after or grp == 7;
        return emitAlu32(e, grp, insn.op0_reg, insn.op1_reg, set_f, fmode);
    }
    if (regImmAlu32(insn)) |grp| {
        const set_f = d.flags_live_after or grp == 7;
        if ((grp == 0 or grp == 5 or grp == 7) and insn.imm <= 4095) {
            const imm12: u12 = @intCast(insn.imm);
            if (grp == 0) {
                e.addImm32(insn.op0_reg, insn.op0_reg, imm12, set_f);
                if (set_f) fmode.* = .x86_cf;
            } else if (grp == 5) {
                e.subImm32(insn.op0_reg, insn.op0_reg, imm12, set_f);
                if (set_f) fmode.* = .arm_sub_cf;
            } else {
                e.cmpImm32(insn.op0_reg, imm12);
                fmode.* = .arm_sub_cf;
            }
            return true;
        }
        e.movImm32(12, insn.imm);
        return emitAlu32(e, grp, insn.op0_reg, 12, set_f, fmode);
    }
    // 32-bit ALU r32, m32 (03, 0B, 13, 1B, 23, 2B, 33, 3B)
    if (insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and
        (insn.opcode == 0x03 or insn.opcode == 0x0B or insn.opcode == 0x13 or insn.opcode == 0x1B or
            insn.opcode == 0x23 or insn.opcode == 0x2B or insn.opcode == 0x33 or insn.opcode == 0x3B))
    {
        if (!e.computeGuestEa(9, insn)) return false;
        if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
        e.ldr32Reg(12, 20, 10);
        const grp: u3 = @truncate(insn.opcode >> 3);
        const set_f = d.flags_live_after or grp == 7;
        return emitAlu32(e, grp, insn.op0_reg, 12, set_f, fmode);
    }

    // --- 8-bit ALU & CMP (80 /0,1,4,5,6,7; 00/02/08/0A/20/22/28/2A/30/32/38/3A; 04/0C/24/2C/34/3C) ---
    {
        const alu8_info: ?struct { grp: u3, is_imm: bool, dst_is_mem: bool, src_is_mem: bool } = blk: {
            if ((insn.opcode == 0x80 or insn.opcode == 0x82) and insn.has_modrm and insn.modrm_reg != 2 and insn.modrm_reg != 3) {
                if (insn.op0_kind == .reg) break :blk .{ .grp = insn.modrm_reg, .is_imm = true, .dst_is_mem = false, .src_is_mem = false };
                if (insn.op0_kind == .mem and insn.modrm_reg == 7) break :blk .{ .grp = 7, .is_imm = true, .dst_is_mem = true, .src_is_mem = false };
            }
            if (insn.opcode == 0x04 or insn.opcode == 0x0C or insn.opcode == 0x24 or insn.opcode == 0x2C or insn.opcode == 0x34 or insn.opcode == 0x3C) {
                break :blk .{ .grp = @truncate(insn.opcode >> 3), .is_imm = true, .dst_is_mem = false, .src_is_mem = false };
            }
            if (insn.opcode == 0x00 or insn.opcode == 0x02 or insn.opcode == 0x08 or insn.opcode == 0x0A or
                insn.opcode == 0x20 or insn.opcode == 0x22 or insn.opcode == 0x28 or insn.opcode == 0x2A or
                insn.opcode == 0x30 or insn.opcode == 0x32 or insn.opcode == 0x38 or insn.opcode == 0x3A)
            {
                const grp: u3 = @truncate(insn.opcode >> 3);
                if (insn.op0_kind == .reg and insn.op1_kind == .reg) break :blk .{ .grp = grp, .is_imm = false, .dst_is_mem = false, .src_is_mem = false };
                if (insn.op0_kind == .reg and insn.op1_kind == .mem) break :blk .{ .grp = grp, .is_imm = false, .dst_is_mem = false, .src_is_mem = true };
                if (insn.op0_kind == .mem and insn.op1_kind == .reg and grp == 7) break :blk .{ .grp = 7, .is_imm = false, .dst_is_mem = true, .src_is_mem = false };
            }
            break :blk null;
        };
        if (alu8_info) |info| {
            // Load LHS (8-bit zero-extended) into W12 and RHS (8-bit zero-extended) into W13.
            if (info.dst_is_mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 1, false, fmode.*, stubs, stub_count)) return false;
                e.ldrbReg(12, 20, 10);
            } else {
                const dreg: u3 = if (info.is_imm and insn.opcode != 0x80 and insn.opcode != 0x82) 0 else insn.op0_reg;
                emitReadReg8(e, 12, dreg);
            }
            if (info.is_imm) {
                e.movImm32(13, insn.imm & 0xFF);
            } else if (info.src_is_mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 1, false, fmode.*, stubs, stub_count)) return false;
                e.ldrbReg(13, 20, 10);
            } else {
                emitReadReg8(e, 13, insn.op1_reg);
            }
            const set_f = d.flags_live_after or info.grp == 7;
            switch (info.grp) {
                0 => { // ADD
                    e.lslImm32(12, 12, 24);
                    e.lslImm32(13, 13, 24);
                    e.addReg32(12, 12, 13, 0, set_f);
                    if (set_f) fmode.* = .x86_cf;
                    e.lsrImm32(12, 12, 24);
                },
                1 => { // OR
                    e.orrReg32(12, 12, 13);
                    if (set_f) {
                        e.lslImm32(14, 12, 24);
                        e.tstReg32(14, 14);
                        fmode.* = .x86_cf;
                    }
                },
                4 => { // AND
                    e.andReg32(12, 12, 13, false);
                    if (set_f) {
                        e.lslImm32(14, 12, 24);
                        e.tstReg32(14, 14);
                        fmode.* = .x86_cf;
                    }
                },
                5 => { // SUB
                    e.lslImm32(12, 12, 24);
                    e.lslImm32(13, 13, 24);
                    e.subReg32(12, 12, 13, 0, set_f);
                    if (set_f) fmode.* = .arm_sub_cf;
                    e.lsrImm32(12, 12, 24);
                },
                6 => { // XOR
                    e.eorReg32(12, 12, 13);
                    if (set_f) {
                        e.lslImm32(14, 12, 24);
                        e.tstReg32(14, 14);
                        fmode.* = .x86_cf;
                    }
                },
                7 => { // CMP
                    e.lslImm32(12, 12, 24);
                    e.lslImm32(13, 13, 24);
                    e.cmpReg32(12, 13);
                    fmode.* = .arm_sub_cf;
                },
                else => return false,
            }
            if (info.grp != 7) {
                const dreg: u3 = if (info.is_imm and insn.opcode != 0x80 and insn.opcode != 0x82) 0 else insn.op0_reg;
                emitWriteReg8(e, dreg, 12);
            }
            return true;
        }
    }

    // INC / DEC r32 (40-4F)
    if (insn.opcode >= 0x40 and insn.opcode <= 0x4F and insn.op_size == .dword) {
        const is_inc = insn.opcode < 0x48;
        if (!d.flags_live_after) {
            if (is_inc) e.addImm32(insn.op0_reg, insn.op0_reg, 1, false) else e.subImm32(insn.op0_reg, insn.op0_reg, 1, false);
            return true;
        }
        if (!d.cf_live_after) {
            // CF is dead: emit 1-insn ADDS/SUBS without MRS/MSR NZCV stalls.
            if (is_inc) e.addImm32(insn.op0_reg, insn.op0_reg, 1, true) else e.subImm32(insn.op0_reg, insn.op0_reg, 1, true);
            fmode.* = .x86_cf;
            return true;
        }
        // CF is live: preserve bit 29 across ADDS/SUBS via BFI (BFM).
        if (fmode.* == .arm_sub_cf) {
            e.invertCarry();
            fmode.* = .x86_cf;
        }
        e.mrsNzcv(15);
        if (is_inc) e.addImm32(insn.op0_reg, insn.op0_reg, 1, true) else e.subImm32(insn.op0_reg, insn.op0_reg, 1, true);
        e.mrsNzcv(14);
        e.lsrImm32(15, 15, 29);
        e.bfm32(14, 15, 3, 0);
        e.msrNzcv(14);
        fmode.* = .x86_cf;
        return true;
    }

    // TEST r32, r32 / imm32 (85, A9, F7 /0)
    if (insn.opcode == 0x85 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        e.tstReg32(insn.op0_reg, insn.op1_reg);
        fmode.* = .x86_cf;
        return true;
    }
    if ((insn.opcode == 0xA9 or (insn.opcode == 0xF7 and insn.has_modrm and insn.modrm_reg <= 1)) and
        insn.op_size == .dword and insn.op0_kind == .reg)
    {
        e.movImm32(12, insn.imm);
        e.tstReg32(insn.op0_reg, 12);
        fmode.* = .x86_cf;
        return true;
    }
    // TEST r8, r8 (84) / TEST r8, imm8 (A8, F6 /0)
    if (insn.opcode == 0x84 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        emitReadReg8(e, 12, insn.op0_reg);
        emitReadReg8(e, 13, insn.op1_reg);
        e.andReg32(12, 12, 13, false);
        e.lslImm32(12, 12, 24);
        e.tstReg32(12, 12); // sets Z & N accurately for byte!
        fmode.* = .x86_cf;
        return true;
    }
    if ((insn.opcode == 0xA8 or (insn.opcode == 0xF6 and insn.has_modrm and insn.modrm_reg <= 1)) and insn.op0_kind == .reg) {
        emitReadReg8(e, 12, insn.op0_reg);
        e.movImm32(13, insn.imm & 0xFF);
        e.andReg32(12, 12, 13, false);
        e.lslImm32(12, 12, 24);
        e.tstReg32(12, 12);
        fmode.* = .x86_cf;
        return true;
    }

    // Shifts & Rotates r32 (C1, D1, D3) when flags are dead
    if (!d.flags_live_after and (insn.opcode == 0xC1 or insn.opcode == 0xD1 or insn.opcode == 0xD3) and
        insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm and
        insn.modrm_reg != 2 and insn.modrm_reg != 3)
    {
        const rd = insn.op0_reg;
        if (insn.opcode == 0xD3) {
            switch (insn.modrm_reg) {
                4, 6 => e.shiftReg32(0, rd, rd, 1), // SHL by CL
                5 => e.shiftReg32(1, rd, rd, 1), // SHR by CL
                7 => e.shiftReg32(2, rd, rd, 1), // SAR by CL
                1 => e.shiftReg32(3, rd, rd, 1), // ROR by CL
                0 => { // ROL by CL = ROR by (32 - CL)
                    e.subReg32(12, 31, 1, 0, false);
                    e.shiftReg32(3, rd, rd, 12);
                },
                else => return false,
            }
            return true;
        }
        const cnt: u5 = @truncate(insn.imm);
        if (cnt == 0) return true;
        switch (insn.modrm_reg) {
            4, 6 => e.lslImm32(rd, rd, cnt),
            5 => e.lsrImm32(rd, rd, cnt),
            7 => e.asrImm32(rd, rd, cnt),
            1 => e.rorImm32(rd, rd, cnt),
            0 => e.rorImm32(rd, rd, 0 -% cnt),
            else => return false,
        }
        return true;
    }

    // IMUL 2/3-op (0F AF, 69, 6B) when flags are dead
    if (!d.flags_live_after and insn.op_size == .dword and insn.op0_kind == .reg) {
        if (insn.opcode == 0x0FAF and insn.op1_kind == .reg) {
            e.mul32(insn.op0_reg, insn.op0_reg, insn.op1_reg);
            return true;
        }
        if ((insn.opcode == 0x69 or insn.opcode == 0x6B) and insn.op1_kind == .reg) {
            e.movImm32(12, insn.imm);
            e.mul32(insn.op0_reg, insn.op1_reg, 12);
            return true;
        }
    }

    // NOT / NEG / MUL / IMUL1 r32 (F7 /2..5)
    if (insn.opcode == 0xF7 and insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm) {
        if (insn.modrm_reg == 2) {
            e.mvnReg32(insn.op0_reg, insn.op0_reg);
            return true;
        }
        if (insn.modrm_reg == 3) {
            const set_f = d.flags_live_after;
            e.subReg32(insn.op0_reg, 31, insn.op0_reg, 0, set_f);
            if (set_f) fmode.* = .arm_sub_cf;
            return true;
        }
        if (!d.flags_live_after and (insn.modrm_reg == 4 or insn.modrm_reg == 5)) {
            if (insn.modrm_reg == 4) e.umull(12, 0, insn.op0_reg) else e.smull(12, 0, insn.op0_reg);
            e.movReg32(0, 12);
            e.lsrImm64(2, 12, 32);
            return true;
        }
    }

    // CDQ (99), CWDE (98), BSWAP (0F C8..CF), XCHG (87, 91..97)
    if (insn.opcode == 0x99 and insn.op_size == .dword) {
        e.asrImm32(2, 0, 31);
        return true;
    }
    if (insn.opcode == 0x98 and insn.op_size == .dword) {
        e.sbfm32(0, 0, 0, 15);
        return true;
    }
    if (insn.opcode >= 0x0FC8 and insn.opcode <= 0x0FCF and insn.op_size == .dword) {
        e.rev32(insn.op0_reg, insn.op0_reg);
        return true;
    }
    if (insn.opcode >= 0x91 and insn.opcode <= 0x97 and insn.op_size == .dword) {
        e.movReg32(12, 0);
        e.movReg32(0, insn.op0_reg);
        e.movReg32(insn.op0_reg, 12);
        return true;
    }
    if (insn.opcode == 0x87 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        e.movReg32(12, insn.op0_reg);
        e.movReg32(insn.op0_reg, insn.op1_reg);
        e.movReg32(insn.op1_reg, 12);
        return true;
    }

    // SETcc r8 (0F 90..9F) & CMOVcc r32, r32 (0F 40..4F)
    if (insn.opcode >= 0x0F90 and insn.opcode <= 0x0F9F and insn.op0_kind == .reg) {
        const cc: u4 = @truncate(insn.opcode);
        if ((cc == 0x6 or cc == 0x7) and fmode.* == .x86_cf) {
            e.invertCarry();
            fmode.* = .arm_sub_cf;
        }
        const cond = x86CcToArm(cc, fmode.*) orelse return false;
        e.cset32(12, cond);
        emitWriteReg8(e, insn.op0_reg, 12);
        return true;
    }
    if (insn.opcode >= 0x0F40 and insn.opcode <= 0x0F4F and !insn.operand_size_override and
        insn.op0_kind == .reg and insn.op1_kind == .reg)
    {
        const cc: u4 = @truncate(insn.opcode);
        if ((cc == 0x6 or cc == 0x7) and fmode.* == .x86_cf) {
            e.invertCarry();
            fmode.* = .arm_sub_cf;
        }
        const cond = x86CcToArm(cc, fmode.*) orelse return false;
        e.csel32(insn.op0_reg, insn.op1_reg, insn.op0_reg, cond);
        return true;
    }

    // --- Hardware ARM64 Scalar & Vector SSE / SSE2 FP (1:1 V0..V7!) ---
    // Moves: MOVSS, MOVSD, MOVAPS/APD/UPS/UPD/DQA/DQU
    if ((insn.opcode == 0x0F10 or insn.opcode == 0x0F28 or
        (insn.opcode == 0x0F6F and (insn.rep or insn.operand_size_override) and !insn.repne)) and insn.op0_kind == .reg)
    {
        const is_ss = insn.opcode == 0x0F10 and insn.rep and !insn.repne;
        const is_sd = insn.opcode == 0x0F10 and insn.repne and !insn.rep;
        if (insn.op1_kind == .reg) {
            if (is_ss) e.vecInsLow(false, insn.op0_reg, insn.op1_reg) else if (is_sd) e.vecInsLow(true, insn.op0_reg, insn.op1_reg) else e.vecMov16B(insn.op0_reg, insn.op1_reg);
            return true;
        }
        if (insn.op1_kind == .mem) {
            const sz: u32 = if (is_ss) 4 else if (is_sd) 8 else 16;
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, sz, false, fmode.*, stubs, stub_count)) return false;
            if (is_ss) e.ldrSReg(insn.op0_reg, 20, 10) else if (is_sd) e.ldrDReg(insn.op0_reg, 20, 10) else e.ldrQReg(insn.op0_reg, 20, 10);
            return true;
        }
    }
    if ((insn.opcode == 0x0F11 or insn.opcode == 0x0F29 or insn.opcode == 0x0F2B or
        (insn.opcode == 0x0F7F and (insn.rep or insn.operand_size_override) and !insn.repne)) and insn.op1_kind == .reg)
    {
        const is_ss = insn.opcode == 0x0F11 and insn.rep and !insn.repne;
        const is_sd = insn.opcode == 0x0F11 and insn.repne and !insn.rep;
        if (insn.op0_kind == .mem) {
            const sz: u32 = if (is_ss) 4 else if (is_sd) 8 else 16;
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, sz, true, fmode.*, stubs, stub_count)) return false;
            if (is_ss) e.strSReg(insn.op1_reg, 20, 10) else if (is_sd) e.strDReg(insn.op1_reg, 20, 10) else e.strQReg(insn.op1_reg, 20, 10);
            return emitSmcGuardAt(e, sz, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }

    // Scalar & Packed FP Arithmetic (ADD, SUB, MUL, DIV, SQRT) + Bitwise (XOR/AND/OR/ANDN)
    if (insn.op0_kind == .reg and (insn.op1_kind == .reg or insn.op1_kind == .mem)) {
        const is_ss = insn.rep and !insn.repne;
        const is_sd = insn.repne and !insn.rep;
        const is_pd = !insn.rep and !insn.repne and insn.operand_size_override;
        const is_ps = !insn.rep and !insn.repne and !insn.operand_size_override;
        const fp_bin: ?u2 = switch (insn.opcode) {
            0x0F59 => 0, // FMUL
            0x0F5E => 1, // FDIV
            0x0F58 => 2, // FADD
            0x0F5C => 3, // FSUB
            else => null,
        };
        if (fp_bin) |op| {
            var src_v: u5 = insn.op1_reg;
            if (insn.op1_kind == .mem) {
                const sz: u32 = if (is_ss) 4 else if (is_sd) 8 else 16;
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, sz, false, fmode.*, stubs, stub_count)) return false;
                src_v = 16; // V16 scratch
                if (is_ss) e.ldrSReg(16, 20, 10) else if (is_sd) e.ldrDReg(16, 20, 10) else e.ldrQReg(16, 20, 10);
            }
            if (is_ss or is_sd) {
                // Scalar FP writes low 32/64 bits into V17, then inserts preserving upper lanes of Vd!
                e.fpScalarBin(if (is_sd) 1 else 0, op, 17, insn.op0_reg, src_v);
                e.vecInsLow(is_sd, insn.op0_reg, 17);
                return true;
            }
            if (is_ps or is_pd) {
                const vop: u2 = switch (op) {
                    2 => 0, // FADD
                    3 => 1, // FSUB
                    0 => 2, // FMUL
                    1 => 3, // FDIV
                };
                e.vecFpBin(is_pd, vop, insn.op0_reg, insn.op0_reg, src_v);
                return true;
            }
        }
        if (insn.opcode == 0x0F51) { // SQRT
            var src_v: u5 = insn.op1_reg;
            if (insn.op1_kind == .mem) {
                const sz: u32 = if (is_ss) 4 else if (is_sd) 8 else 16;
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, sz, false, fmode.*, stubs, stub_count)) return false;
                src_v = 16;
                if (is_ss) e.ldrSReg(16, 20, 10) else if (is_sd) e.ldrDReg(16, 20, 10) else e.ldrQReg(16, 20, 10);
            }
            if (is_ss or is_sd) {
                e.fpScalarSqrt(if (is_sd) 1 else 0, 17, src_v);
                e.vecInsLow(is_sd, insn.op0_reg, 17);
                return true;
            }
            e.vecFpSqrt(is_pd, insn.op0_reg, src_v);
            return true;
        }
        // Bitwise 128-bit (XORPS/PD/PXOR, ANDPS/PD/PAND, ORPS/PD/POR, ANDNPS/PD/PANDN)
        if (!insn.rep and !insn.repne) {
            const bw_kind: ?u2 = switch (insn.opcode) {
                0x0F57, 0x0FEF => 0, // EOR
                0x0F54, 0x0FDB => 1, // AND
                0x0F56, 0x0FEB => 2, // ORR
                0x0F55, 0x0FDF => 3, // ANDN (src & ~dst)
                else => null,
            };
            if (bw_kind) |k| {
                if ((insn.opcode == 0x0FEF or insn.opcode == 0x0FDB or insn.opcode == 0x0FEB or insn.opcode == 0x0FDF) and !insn.operand_size_override) return false;
                var src_v: u5 = insn.op1_reg;
                if (insn.op1_kind == .mem) {
                    if (!e.computeGuestEa(9, insn)) return false;
                    if (!emitBoundsGuard(e, d, 16, false, fmode.*, stubs, stub_count)) return false;
                    src_v = 16;
                    e.ldrQReg(16, 20, 10);
                }
                if (k == 3) {
                    e.vecBitwise16B(3, insn.op0_reg, src_v, insn.op0_reg); // src & ~dst
                } else {
                    e.vecBitwise16B(k, insn.op0_reg, insn.op0_reg, src_v);
                }
                return true;
            }
        }
    }

    // UCOMISS / UCOMISD (0F 2E / 66 0F 2E) -> hardware FCMP + NaN fallback
    if ((insn.opcode == 0x0F2E or insn.opcode == 0x0F2F) and !insn.rep and !insn.repne and
        insn.op0_kind == .reg and (insn.op1_kind == .reg or insn.op1_kind == .mem))
    {
        if (stub_count.* + 1 > MAX_STUBS) return false;
        const is_sd = insn.operand_size_override;
        var src_v: u5 = insn.op1_reg;
        if (insn.op1_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, if (is_sd) 8 else 4, false, fmode.*, stubs, stub_count)) return false;
            src_v = 16;
            if (is_sd) e.ldrDReg(16, 20, 10) else e.ldrSReg(16, 20, 10);
        }
        e.fpScalarCmp(if (is_sd) 1 else 0, insn.op0_reg, src_v);
        const vs_nan = e.bCondPlaceholder(.vs); // unordered (NaN) -> fallback for exact PF=ZF=CF=1
        stubs[stub_count.*] = .{ .kind = .fallback, .branch_off = vs_nan, .eip = d.eip };
        stub_count.* += 1;
        fmode.* = .arm_sub_cf; // ARM FCMP ordered flags match x86 C=!CF, Z=ZF!
        return true;
    }

    // SSE2 integer MOVD (66 0F 6E/7E), MOVQ (F3 0F 7E, 66 0F D6), PUNPCKL* (66 0F 60/61/62),
    // PADDB/W/D + PSUBB/W/D (66 0F FC..FE / F8..FA), PSRAD/PSRLD/PSLLD imm8 (66 0F 72), PSHUFD (66 0F 70)
    if (insn.opcode == 0x0F7E and insn.rep and !insn.repne and !insn.operand_size_override and insn.op0_kind == .reg) {
        if (insn.op1_kind == .reg) {
            e.fpScalarMov(1, insn.op0_reg, insn.op1_reg); // MOVQ xmm, xmm (zero-ext upper 64)
            return true;
        }
        if (insn.op1_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 8, false, fmode.*, stubs, stub_count)) return false;
            e.ldrDReg(insn.op0_reg, 20, 10);
            return true;
        }
    }
    if (insn.opcode == 0x0FD6 and insn.operand_size_override and !insn.rep and !insn.repne and insn.op1_kind == .reg) {
        if (insn.op0_kind == .mem) {
            if (!e.computeGuestEa(9, insn)) return false;
            if (!emitBoundsGuard(e, d, 8, true, fmode.*, stubs, stub_count)) return false;
            e.strDReg(insn.op1_reg, 20, 10);
            return emitSmcGuardAt(e, 8, d.next_eip, false, fmode.*, stubs, stub_count);
        }
    }
    if (insn.operand_size_override and !insn.rep and !insn.repne) {
        if (insn.opcode == 0x0F6E and insn.op0_kind == .reg) {
            if (insn.op1_kind == .reg) {
                e.fmovSFromW(insn.op0_reg, insn.op1_reg);
                return true;
            }
            if (insn.op1_kind == .mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
                e.ldrSReg(insn.op0_reg, 20, 10);
                return true;
            }
        }
        if (insn.opcode == 0x0F7E and insn.op1_kind == .reg) {
            if (insn.op0_kind == .reg) {
                e.fmovWFromS(insn.op0_reg, insn.op1_reg);
                return true;
            }
            if (insn.op0_kind == .mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 4, true, fmode.*, stubs, stub_count)) return false;
                e.strSReg(insn.op1_reg, 20, 10);
                return emitSmcGuardAt(e, 4, d.next_eip, false, fmode.*, stubs, stub_count);
            }
        }
        if ((insn.opcode == 0x0F60 or insn.opcode == 0x0F61 or insn.opcode == 0x0F62 or
            insn.opcode == 0x0F68 or insn.opcode == 0x0F69 or insn.opcode == 0x0F6A) and
            insn.op0_kind == .reg and (insn.op1_kind == .reg or insn.op1_kind == .mem))
        {
            var src_v: u5 = insn.op1_reg;
            if (insn.op1_kind == .mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 16, false, fmode.*, stubs, stub_count)) return false;
                src_v = 16;
                e.ldrQReg(16, 20, 10);
            }
            const sz: u2 = @intCast((insn.opcode - 0x0F60) & 3);
            if (insn.opcode >= 0x0F68) {
                e.vecZip2(sz, insn.op0_reg, insn.op0_reg, src_v);
            } else {
                e.vecZip1(sz, insn.op0_reg, insn.op0_reg, src_v);
            }
            return true;
        }
        if ((insn.opcode == 0x0FFC or insn.opcode == 0x0FFD or insn.opcode == 0x0FFE or
            insn.opcode == 0x0FF8 or insn.opcode == 0x0FF9 or insn.opcode == 0x0FFA) and
            insn.op0_kind == .reg and (insn.op1_kind == .reg or insn.op1_kind == .mem))
        {
            var src_v: u5 = insn.op1_reg;
            if (insn.op1_kind == .mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 16, false, fmode.*, stubs, stub_count)) return false;
                src_v = 16;
                e.ldrQReg(16, 20, 10);
            }
            const is_sub = insn.opcode <= 0x0FFA;
            const sz: u2 = @intCast(if (is_sub) (insn.opcode - 0x0FF8) else (insn.opcode - 0x0FFC));
            e.vecIntAddSub(is_sub, sz, insn.op0_reg, insn.op0_reg, src_v);
            return true;
        }
        if (insn.opcode == 0x0F72 and insn.has_modrm and insn.op0_kind == .reg and
            (insn.modrm_reg == 2 or insn.modrm_reg == 4 or insn.modrm_reg == 6))
        {
            const imm8: u8 = @truncate(insn.imm);
            if (imm8 == 0) return true;
            if (imm8 < 32) {
                const shift: u5 = @intCast(imm8);
                if (insn.modrm_reg == 2) e.vecShift4S(.ushr, insn.op0_reg, insn.op0_reg, shift) else if (insn.modrm_reg == 4) e.vecShift4S(.sshr, insn.op0_reg, insn.op0_reg, shift) else e.vecShift4S(.shl, insn.op0_reg, insn.op0_reg, shift);
                return true;
            }
            if (insn.modrm_reg == 4) {
                e.vecShift4S(.sshr, insn.op0_reg, insn.op0_reg, 31);
                return true;
            }
            e.vecBitwise16B(0, insn.op0_reg, insn.op0_reg, insn.op0_reg); // zero
            return true;
        }
        if (insn.opcode == 0x0F70 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
            const imm8: u8 = @truncate(insn.imm);
            e.vecMov16B(16, insn.op1_reg);
            inline for (0..4) |lane| {
                e.vecInsLaneS(insn.op0_reg, @intCast(lane), 16, @truncate(imm8 >> (lane * 2)));
            }
            return true;
        }
    }

    // CVTSI2SS/SD (0F 2A), CVTTSS2SI/SD (0F 2C), CVTSS2SD/SD2SS (0F 5A)
    if (insn.op0_kind == .reg and (insn.rep or insn.repne) and !insn.operand_size_override) {
        const is_sd = insn.repne;
        if (insn.opcode == 0x0F2A and (insn.op1_kind == .reg or insn.op1_kind == .mem)) {
            var src_r: u5 = insn.op1_reg;
            if (insn.op1_kind == .mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, 4, false, fmode.*, stubs, stub_count)) return false;
                e.ldr32Reg(12, 20, 10);
                src_r = 12;
            }
            e.scvtf32(if (is_sd) 1 else 0, 17, src_r);
            e.vecInsLow(is_sd, insn.op0_reg, 17);
            return true;
        }
        if (insn.opcode == 0x0F5A and (insn.op1_kind == .reg or insn.op1_kind == .mem)) {
            var src_v: u5 = insn.op1_reg;
            if (insn.op1_kind == .mem) {
                if (!e.computeGuestEa(9, insn)) return false;
                if (!emitBoundsGuard(e, d, if (is_sd) 8 else 4, false, fmode.*, stubs, stub_count)) return false;
                src_v = 16;
                if (is_sd) e.ldrDReg(16, 20, 10) else e.ldrSReg(16, 20, 10);
            }
            if (insn.rep) {
                e.fcvtS2D(17, src_v);
                e.vecInsLow(true, insn.op0_reg, 17);
            } else {
                e.fcvtD2S(17, src_v);
                e.vecInsLow(false, insn.op0_reg, 17);
            }
            return true;
        }
    }

    return false;
}

fn emitAlu32(e: *Emitter, grp: u3, rd: u5, rm: u5, set_f: bool, fmode: *FlagsMode) bool {
    switch (grp) {
        0 => { // ADD
            e.addReg32(rd, rd, rm, 0, set_f);
            if (set_f) fmode.* = .x86_cf;
        },
        1 => { // OR
            e.orrReg32(rd, rd, rm);
            if (set_f) {
                e.tstReg32(rd, rd);
                fmode.* = .x86_cf;
            }
        },
        2 => { // ADC (needs ARM C == x86 CF!)
            if (fmode.* == .arm_sub_cf) {
                e.invertCarry();
                fmode.* = .x86_cf;
            }
            e.adcReg32(rd, rd, rm, set_f);
            if (set_f) fmode.* = .x86_cf;
        },
        3 => { // SBB (needs ARM C == !x86 CF!)
            if (fmode.* == .x86_cf) {
                e.invertCarry();
                fmode.* = .arm_sub_cf;
            }
            e.sbcReg32(rd, rd, rm, set_f);
            if (set_f) fmode.* = .arm_sub_cf;
        },
        4 => { // AND
            e.andReg32(rd, rd, rm, set_f);
            if (set_f) fmode.* = .x86_cf;
        },
        5 => { // SUB
            e.subReg32(rd, rd, rm, 0, set_f);
            if (set_f) fmode.* = .arm_sub_cf;
        },
        6 => { // XOR
            e.eorReg32(rd, rd, rm);
            if (set_f) {
                e.tstReg32(rd, rd);
                fmode.* = .x86_cf;
            }
        },
        7 => { // CMP
            e.cmpReg32(rd, rm);
            fmode.* = .arm_sub_cf;
        },
    }
    return true;
}

const MAX_BATCH_BLOCKS = 16;
const MAX_BATCH_PATCHES = 32;

const PendingPatch = struct {
    site_off: usize,
    target_eip: u32,
    is_cond: bool,
};

const BatchCtx = struct {
    queue: [MAX_BATCH_BLOCKS]u32 = undefined,
    q_tail: usize = 0,
    patches: [MAX_BATCH_PATCHES]PendingPatch = undefined,
    patch_count: usize = 0,

    fn enqueue(self: *BatchCtx, eip: u32) void {
        if (self.q_tail >= MAX_BATCH_BLOCKS) return;
        for (self.queue[0..self.q_tail]) |existing| {
            if (existing == eip) return;
        }
        self.queue[self.q_tail] = eip;
        self.q_tail += 1;
    }

    fn recordPatch(self: *BatchCtx, site_off: usize, target_eip: u32, is_cond: bool) void {
        if (self.patch_count >= MAX_BATCH_PATCHES) return;
        self.patches[self.patch_count] = .{
            .site_off = site_off,
            .target_eip = target_eip,
            .is_cond = is_cond,
        };
        self.patch_count += 1;
    }
};

/// Compiles `root_eip` and up to `MAX_BATCH_BLOCKS - 1` statically reachable
/// neighbor blocks in a single W^X writable window, backpatches intra-batch
/// branches, and flushes I-cache once before returning to RX execution.
pub fn compileBatch(jit: *AArch64Jit, cpu: *const Cpu, root_eip: u32) ?usize {
    if (jit.pos > CODE_SLAB_SIZE - 65536 or jit.block_count >= MAX_BLOCKS - 2) {
        jit.reset();
    }
    if (!jit.setWritable(true)) return null;

    const batch_start_pos = (jit.pos + 15) & ~@as(usize, 15);
    var batch: BatchCtx = .{};
    batch.enqueue(root_eip);
    const root_code = compileBlockInternal(jit, cpu, root_eip, &batch, true, false, false) orelse return null;
    const gen = jit.generation;
    const root_ro = cpu.memory.pe_image_end != 0 and cpu.memory.isWriteProtected(root_eip);

    var q_idx: usize = 1;
    while (q_idx < batch.q_tail) : (q_idx += 1) {
        if (jit.generation != gen) break;
        if (jit.pos > CODE_SLAB_SIZE - 32768 or jit.block_count >= MAX_BLOCKS - 2) break;
        const eip = batch.queue[q_idx];
        if (root_ro and !cpu.memory.isWriteProtected(eip)) continue;
        // Skip already-compiled targets and occupied slots to avoid speculative eviction.
        if (jit.state.table[AArch64Jit.hashSlot(eip)].eip != EMPTY_EIP) continue;
        const probe = cpu.memory.readArray(16, eip) orelse continue;
        if ((probe[0] == 0 and probe[1] == 0) or probe[0] == 0xCC) continue;
        _ = compileBlockInternal(jit, cpu, eip, &batch, false, false, root_ro);
    }

    if (jit.generation == gen) {
        const slab_start = @intFromPtr(jit.slab.ptr);
        for (batch.patches[0..batch.patch_count]) |p| {
            const tentry = jit.state.table[AArch64Jit.hashSlot(p.target_eip)];
            if (tentry.eip == p.target_eip and tentry.code != 0 and p.site_off + 4 <= jit.slab.len) {
                const site_addr = slab_start + p.site_off;
                const delta: i64 = @as(i64, @intCast(tentry.code)) - @as(i64, @intCast(site_addr));
                const word_delta: i32 = @intCast(delta >> 2);
                const in_range = if (!p.is_cond)
                    (word_delta >= -0x0200_0000 and word_delta < 0x0200_0000)
                else
                    (word_delta >= -0x0004_0000 and word_delta < 0x0004_0000);
                if (in_range) {
                    const dst_ptr: *align(1) u32 = @ptrFromInt(site_addr);
                    const orig = std.mem.littleToNative(u32, dst_ptr.*);
                    const patched: u32 = if (!p.is_cond)
                        0x1400_0000 | (@as(u32, @bitCast(word_delta)) & 0x03FF_FFFF)
                    else
                        (orig & 0xFF00_001F) | ((@as(u32, @bitCast(word_delta)) & 0x7_FFFF) << 5);
                    dst_ptr.* = std.mem.nativeToLittle(u32, patched);
                }
            }
        }
        if (jit.pos > batch_start_pos) {
            state.flushICache(jit.slab.ptr + batch_start_pos, jit.pos - batch_start_pos);
        }
    }

    return root_code;
}

/// Compiles a guest x86-32 basic block starting at `start_eip` into `jit`'s W^X slab.
pub fn compileBlock(jit: *AArch64Jit, cpu: *const Cpu, start_eip: u32) ?usize {
    if (jit.pos > CODE_SLAB_SIZE - 32768 or jit.block_count >= MAX_BLOCKS - 2) {
        jit.reset();
    }
    if (!jit.setWritable(true)) return null;
    return compileBlockInternal(jit, cpu, start_eip, null, true, true, false);
}

fn compileBlockInternal(
    jit: *AArch64Jit,
    cpu: *const Cpu,
    start_eip: u32,
    batch: ?*BatchCtx,
    allow_reset: bool,
    flush_icache: bool,
    require_ro: bool,
) ?usize {
    var decoded: [MAX_BLOCK_INSNS]DecodedInsn = undefined;
    var count: usize = 0;
    var cur_eip = start_eip;

    while (count < MAX_BLOCK_INSNS) {
        if (require_ro and !cpu.memory.isWriteProtected(cur_eip)) break;
        const code = cpu.memory.readArray(16, cur_eip) orelse break;
        const insn = decoder.decode(code);
        if (insn.length == 0) break;
        const next_eip = cur_eip +% insn.length;
        decoded[count] = .{ .eip = cur_eip, .next_eip = next_eip, .insn = insn };
        count += 1;
        cur_eip = next_eip;
        if (isBlockTerminator(&insn)) break;
    }
    if (count == 0) return null;

    const end_eip = cur_eip;
    const code_len = end_eip -% start_eip;
    const insns = decoded[0..count];
    computeFlagLiveness(cpu, start_eip, insns);

    const start_pos = (jit.pos + 15) & ~@as(usize, 15);
    var e = Emitter{ .buf = jit.slab, .pos = start_pos };
    const block_start_addr = e.curAddr();

    var stubs: [MAX_STUBS]ColdStub = undefined;
    var stub_count: usize = 0;
    var fmode: FlagsMode = .x86_cf;
    var ended = false;

    for (insns) |*d| {
        const saved_pos = e.pos;
        const saved_stubs = stub_count;
        const saved_fmode = fmode;
        if (!emitInsn(jit, &e, d, start_eip, block_start_addr, &fmode, &stubs, &stub_count)) {
            e.pos = saved_pos;
            stub_count = saved_stubs;
            fmode = saved_fmode;
            if (fmode == .arm_sub_cf) e.invertCarry();
            e.movImm32(16, @backingInt(ExitReason.fallback));
            e.movImm32(17, d.eip);
            e.br(26);
            ended = true;
            break;
        }
        if (isBlockTerminator(&d.insn)) {
            ended = true;
            break;
        }
        if (!d.insn.address16 and d.insn.seg_override == null and
            ((d.insn.rep or d.insn.repne) and (d.insn.opcode == 0xA4 or d.insn.opcode == 0xA5 or d.insn.opcode == 0xAA or d.insn.opcode == 0xAB) or
                (d.insn.repne and !d.insn.rep and d.insn.opcode == 0xAE)))
        {
            ended = true;
            break;
        }
    }

    if (!ended) {
        if (fmode == .arm_sub_cf) {
            e.invertCarry();
            fmode = .x86_cf;
        }
        _ = emitBranchTo(jit, &e, null, start_eip, block_start_addr, end_eip, fmode, &stubs, &stub_count);
    }

    // Emit cold stubs at the end of the block.
    for (stubs[0..stub_count]) |st| {
        e.patchBranchHere(st.branch_off);
        switch (st.kind) {
            .fallback => {
                if (st.restore_nzcv) e.msrNzcv(15);
                if (st.invert_cf_on_exit) e.invertCarry();
                e.movImm32(16, @backingInt(ExitReason.fallback));
                e.movImm32(17, st.eip);
                e.br(26);
            },
            .smc, .smc_w17 => {
                if (st.invert_cf_on_exit) e.invertCarry();
                e.str32Off(9, 19, state.OFF_SMC_ADDR);
                e.movImm32(12, st.size);
                e.str32Off(12, 19, state.OFF_SMC_SIZE);
                e.movImm32(16, @backingInt(ExitReason.smc_write));
                if (st.kind == .smc) e.movImm32(17, st.eip);
                e.br(26);
            },
            .patch_b, .patch_bcond => {
                if (st.invert_cf_on_exit) e.invertCarry();
                const site_addr = @intFromPtr(jit.slab.ptr) + st.patch_site_off;
                e.movImm64(12, site_addr);
                e.str64Off(12, 19, state.OFF_PATCH_SITE);
                e.movImm32(16, @backingInt(if (st.kind == .patch_b) ExitReason.patch_b else ExitReason.patch_bcond));
                e.movImm32(17, st.eip);
                e.br(26);
            },
        }
    }

    if (e.overflow) {
        if (allow_reset) jit.reset();
        return null;
    }

    if (batch) |b| {
        for (stubs[0..stub_count]) |st| {
            if (st.kind == .patch_b or st.kind == .patch_bcond) {
                b.recordPatch(st.patch_site_off, st.eip, st.kind == .patch_bcond);
                b.enqueue(st.eip);
            }
        }
        const last = &insns[insns.len - 1];
        if (last.insn.opcode == 0xE8 and last.insn.op0_kind == .rel and !last.insn.operand_size_override) {
            b.enqueue(last.next_eip);
        }
    }

    if (flush_icache) state.flushICache(jit.slab.ptr + start_pos, e.pos - start_pos);
    jit.pos = e.pos;

    const slot = AArch64Jit.hashSlot(start_eip);
    if (jit.state.table[slot].eip == EMPTY_EIP) {
        jit.used_slots[jit.used_slot_count] = slot;
        jit.used_slot_count += 1;
    }
    const is_ro = cpu.memory.isReadOnlyRange(start_eip, code_len);
    const block_idx: u16 = if (is_ro) state.RO_BLOCK_IDX else blk: {
        const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
        break :blk jit.recordBlock(start_eip, end_eip, hashCode(bytes), slot);
    };
    jit.state.table[slot] = .{ .eip = start_eip, .block_idx = block_idx, .code = block_start_addr };
    return block_start_addr;
}
