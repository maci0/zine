//! Basic-block translator and native loop emitters for Tier 2 x86_64 JIT.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const decoder = @import("../decoder.zig");
const state = @import("state.zig");
const emitter = @import("emitter.zig");

const Cpu = cpu_mod.Cpu;
const Instruction = decoder.Instruction;
const NativeJit = state.NativeJit;
const ExitReason = state.ExitReason;
const Emitter = emitter.Emitter;
const g2h = emitter.g2h;
const hashCode = state.hashCode;
const CODE_SLAB_SIZE = state.CODE_SLAB_SIZE;
const MAX_BLOCKS = state.MAX_BLOCKS;
const MAX_BLOCK_INSNS = state.MAX_BLOCK_INSNS;
const EMPTY_EIP = state.EMPTY_EIP;
const OFF_SMC_ADDR = state.OFF_SMC_ADDR;
const OFF_SMC_SIZE = state.OFF_SMC_SIZE;
const OFF_AUX0 = state.OFF_AUX0;
const OFF_PATCH_SITE = state.OFF_PATCH_SITE;
const OFF_FS_BASE = state.OFF_FS_BASE;
const OFF_AUX1 = state.OFF_AUX1;
const OFF_AUX2 = state.OFF_AUX2;
const OFF_AUX3 = state.OFF_AUX3;
const OFF_WCODE_BYTES = state.OFF_WCODE_BYTES;

// --- Cold Stub Tracking (appended after block body) ---

const ColdStub = struct {
    kind: enum { fallback, smc, smc_r15, patch_jmp, patch_jcc },
    branch_off: usize, // rel32 placeholder in block body
    patch_site_off: usize = 0, // for patch_jmp/patch_jcc: offset of rel32 to patch
    eip: u32,
    size: u32 = 0,
    popfq: bool = false,
};

const MAX_STUBS = 256;

const DecodedInsn = struct {
    eip: u32,
    next_eip: u32,
    insn: Instruction,
    flags_live_before: bool = true,
    flags_live_after: bool = true,
};

fn isBlockTerminator(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x70...0x7F, 0x0F80...0x0F8F => true, // Jcc
        0xE0...0xE3, 0xE8, 0xE9, 0xEB => true, // LOOP/JECXZ/CALL/JMP
        0xC2, 0xC3, 0xCA, 0xCB, 0xCF => true, // RET/IRET
        0xCC, 0xCD, 0xCE, 0xF4 => true, // INT/HLT
        0xFF => insn.has_modrm and (insn.modrm_reg == 2 or insn.modrm_reg == 4), // CALL/JMP r/m
        else => false,
    };
}

fn insnReadsFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x10...0x15, 0x18...0x1D => true, // ADC/SBB
        0x70...0x7F, 0x0F80...0x0F8F => true, // Jcc
        0x0F90...0x0F9F, 0x0F40...0x0F4F => true, // SETcc/CMOVcc
        0x80, 0x81, 0x82, 0x83 => insn.modrm_reg == 2 or insn.modrm_reg == 3,
        0x9C, 0x9F, 0xCE, 0xE0, 0xE1 => true,
        0x27, 0x2F, 0x37, 0x3F => true,
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => insn.modrm_reg == 2 or insn.modrm_reg == 3,
        0xF5 => true,
        else => false,
    };
}

fn insnKillsAllFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x00...0x05, 0x08...0x0D, 0x20...0x25, 0x28...0x2D, 0x30...0x35, 0x38...0x3D => true,
        0x80, 0x81, 0x82, 0x83 => insn.has_modrm and insn.modrm_reg != 2 and insn.modrm_reg != 3,
        0x84, 0x85, 0xA8, 0xA9 => true,
        0xF6, 0xF7 => insn.has_modrm and (insn.modrm_reg == 0 or insn.modrm_reg == 1 or insn.modrm_reg == 3),
        else => false,
    };
}

fn computeFlagLiveness(insns: []DecodedInsn) void {
    var live = true;
    var i = insns.len;
    while (i > 0) {
        i -= 1;
        insns[i].flags_live_after = live;
        if (insnKillsAllFlags(&insns[i].insn)) live = false;
        if (insnReadsFlags(&insns[i].insn)) live = true;
        insns[i].flags_live_before = live;
    }
}

fn isSseLoad128Bd(insn: *const Instruction) bool {
    const ok_op = ((insn.opcode == 0x0F10 or insn.opcode == 0x0F28) and !insn.rep and !insn.repne and !insn.operand_size_override) or
        (insn.opcode == 0x0F6F and (insn.rep or insn.operand_size_override) and !insn.repne);
    return ok_op and insn.op0_kind == .reg and insn.op1_kind == .mem and
        !insn.address16 and (insn.mem_seg == .ds or insn.mem_seg == .ss or insn.mem_seg == .es) and
        insn.mem_base != 0xF and insn.mem_index == 0xF;
}

fn isSseStore128Bd(insn: *const Instruction) bool {
    const ok_op = ((insn.opcode == 0x0F11 or insn.opcode == 0x0F29) and !insn.rep and !insn.repne and !insn.operand_size_override) or
        (insn.opcode == 0x0F7F and (insn.rep or insn.operand_size_override) and !insn.repne);
    return ok_op and insn.op0_kind == .mem and insn.op1_kind == .reg and
        !insn.address16 and (insn.mem_seg == .ds or insn.mem_seg == .ss or insn.mem_seg == .es) and
        insn.mem_base != 0xF and insn.mem_index == 0xF;
}

fn isJcc(insn: *const Instruction) ?u4 {
    if ((insn.opcode >= 0x70 and insn.opcode <= 0x7F) or (insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F)) {
        if (insn.op0_kind == .rel and !insn.operand_size_override) return @truncate(insn.opcode);
    }
    return null;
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

fn aluGrpOpcodeRegRm(grp: u3) u8 {
    return (@as(u8, grp) << 3) | 0x03; // ADD=03, OR=0B, ADC=13, SBB=1B, AND=23, SUB=2B, XOR=33, CMP=3B
}

fn aluGrpOpcodeRmReg(grp: u3) u8 {
    return (@as(u8, grp) << 3) | 0x01; // ADD=01, OR=09, ADC=11, SBB=19, AND=21, SUB=29, XOR=31, CMP=39
}

fn emitNullGuard(e: *Emitter, d: *const DecodedInsn, size: u32, stubs: *[MAX_STUBS]ColdStub, stub_count: *usize) bool {
    if (stub_count.* + 2 > MAX_STUBS) return false;
    const preserve = d.flags_live_before;
    if (preserve) e.b1(0x9C); // pushfq
    // cmp r10d, 0x1000
    e.b(&.{ 0x41, 0x81, 0xFA, 0x00, 0x10, 0x00, 0x00 });
    const jb_site = e.jccRel32Placeholder(0x2); // jb
    stubs[stub_count.*] = .{ .kind = .fallback, .branch_off = jb_site, .eip = d.eip, .popfq = preserve };
    stub_count.* += 1;
    if (size > 4) {
        // cmp r10d, 0x1_0000_0000 - size; ja fallback
        e.b(&.{ 0x41, 0x81, 0xFA });
        e.u32le(@intCast(@as(u64, 0x1_0000_0000) - size));
        const ja_site = e.jccRel32Placeholder(0x7); // ja
        stubs[stub_count.*] = .{ .kind = .fallback, .branch_off = ja_site, .eip = d.eip, .popfq = preserve };
        stub_count.* += 1;
    }
    if (preserve) e.b1(0x9D); // popfq
    return true;
}

fn emitSmcGuard(e: *Emitter, d: *const DecodedInsn, size: u32, stubs: *[MAX_STUBS]ColdStub, stub_count: *usize) bool {
    return emitSmcGuardAt(e, d, size, d.next_eip, false, stubs, stub_count);
}

fn emitSmcGuardAt(
    e: *Emitter,
    d: *const DecodedInsn,
    size: u32,
    resume_eip: u32,
    use_r15: bool,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    if (stub_count.* + 1 > MAX_STUBS) return false;
    const preserve = d.flags_live_after;
    if (preserve) e.b1(0x9C); // pushfq
    // Single exact 4 KiB page lookup covers stores up to 16 B with zero
    // aliasing because `recordBlock` marks `[start_eip - 15, end_eip - 1]`.
    e.b(&.{ 0x45, 0x89, 0xD3 }); // mov r11d, r10d
    e.b(&.{ 0x41, 0xC1, 0xEB, 12 }); // shr r11d, 12
    // cmp byte ptr [r13 + r11 + OFF_WCODE_BYTES], 0; jne smc
    e.b(&.{ 0x43, 0x80, 0xBC, 0x1D });
    e.i32le(OFF_WCODE_BYTES);
    e.b1(0x00);
    const jne0 = e.jccRel32Placeholder(0x5); // jne
    stubs[stub_count.*] = .{
        .kind = if (use_r15) .smc_r15 else .smc,
        .branch_off = jne0,
        .eip = resume_eip,
        .size = size,
        .popfq = preserve,
    };
    stub_count.* += 1;
    if (preserve) e.b1(0x9D); // popfq
    return true;
}

/// Emits a branch (direct JMP or Jcc) to `target_eip`: self-loop, already-compiled
/// target, or cold patch stub.
fn emitBranchTo(
    jit: *const NativeJit,
    e: *Emitter,
    cc_opt: ?u4,
    start_eip: u32,
    block_start_addr: usize,
    target_eip: u32,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    if (target_eip == start_eip) {
        if (cc_opt) |cc| e.jccRel32To(cc, block_start_addr) else e.jmpRel32To(block_start_addr);
        return true;
    }
    const tslot = NativeJit.hashSlot(target_eip);
    const tentry = jit.state.table[tslot];
    if (tentry.eip == target_eip and tentry.code != 0) {
        if (cc_opt) |cc| e.jccRel32To(cc, tentry.code) else e.jmpRel32To(tentry.code);
        return true;
    }
    if (stub_count.* >= MAX_STUBS) {
        if (cc_opt == null) {
            e.movImm32(14, @backingInt(ExitReason.dispatch));
            e.movImm32(15, target_eip);
            e.jmpRel32To(jit.epilogue_addr);
            return true;
        }
        return false;
    }
    const site = if (cc_opt) |cc| e.jccRel32Placeholder(cc) else e.jmpRel32Placeholder();
    stubs[stub_count.*] = .{
        .kind = if (cc_opt != null) .patch_jcc else .patch_jmp,
        .branch_off = site,
        .patch_site_off = site,
        .eip = target_eip,
    };
    stub_count.* += 1;
    return true;
}

/// Compiles a single guest x86-32 instruction into native x86_64 code.
/// Returns `true` if emitted natively, `false` to emit a fallback exit at `d.eip`.
fn emitInsn(
    jit: *const NativeJit,
    e: *Emitter,
    d: *const DecodedInsn,
    start_eip: u32,
    block_start_addr: usize,
    stubs: *[MAX_STUBS]ColdStub,
    stub_count: *usize,
) bool {
    const insn = &d.insn;

    // LOCK-prefixed atomic instructions fall back to exact single-step execution.
    if (insn.lock) return false;

    // NOP / multi-byte NOP / PAUSE
    if (insn.opcode == 0x90 or (insn.opcode >= 0x0F18 and insn.opcode <= 0x0F1F)) {
        return true;
    }

    // HLT
    if (insn.opcode == 0xF4) {
        e.movImm32(14, @backingInt(ExitReason.halt));
        e.movImm32(15, d.next_eip);
        e.jmpRel32To(jit.epilogue_addr);
        return true;
    }

    // INT 0xFE (thunk hypercall)
    if (insn.opcode == 0xCD and insn.imm == 0xFE) {
        e.movImm32(14, @backingInt(ExitReason.int_fe));
        e.movImm32(15, d.next_eip);
        e.jmpRel32To(jit.epilogue_addr);
        return true;
    }

    // CLD / STD
    if (insn.opcode == 0xFC) {
        e.b1(0xFC);
        return true;
    }
    if (insn.opcode == 0xFD) {
        e.b1(0xFD);
        return true;
    }

    // Flat 32-bit REP string ops -> fast bulk Zig helper exits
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
            e.movImm32(14, @backingInt(reason));
            e.movImm32(15, d.next_eip);
            e.jmpRel32To(jit.epilogue_addr);
            return true;
        }
    }

    // --- Control Flow ---
    // JMP rel8 / rel32
    if ((insn.opcode == 0xEB or insn.opcode == 0xE9) and insn.op0_kind == .rel and !insn.operand_size_override) {
        return emitBranchTo(jit, e, null, start_eip, block_start_addr, d.next_eip +% insn.imm, stubs, stub_count);
    }

    // Jcc rel8 / rel32
    if (isJcc(insn)) |cc| {
        const target = d.next_eip +% insn.imm;
        if (!emitBranchTo(jit, e, cc, start_eip, block_start_addr, target, stubs, stub_count)) return false;
        return emitBranchTo(jit, e, null, start_eip, block_start_addr, d.next_eip, stubs, stub_count);
    }

    // CALL rel32
    if (insn.opcode == 0xE8 and insn.op0_kind == .rel and !insn.operand_size_override) {
        // lea r10d, [r8 - 4]
        e.b(&.{ 0x45, 0x8D, 0x50, 0xFC });
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        // mov dword ptr [r10], ret_eip
        e.b(&.{ 0x41, 0xC7, 0x02 });
        e.u32le(d.next_eip);
        // mov r8d, r10d
        e.b(&.{ 0x45, 0x89, 0xD0 });
        const target = d.next_eip +% insn.imm;
        if (!emitSmcGuardAt(e, d, 4, target, false, stubs, stub_count)) return false;
        return emitBranchTo(jit, e, null, start_eip, block_start_addr, target, stubs, stub_count);
    }

    // RET / RET imm16
    if ((insn.opcode == 0xC3 or insn.opcode == 0xC2) and !insn.operand_size_override) {
        const extra: u32 = if (insn.opcode == 0xC2) (insn.imm & 0xFFFF) else 0;
        // mov r10d, r8d
        e.b(&.{ 0x45, 0x89, 0xC2 });
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        // mov r15d, [r10]
        e.b(&.{ 0x45, 0x8B, 0x3A });
        // lea r8d, [r8 + 4 + extra]
        e.b(&.{ 0x45, 0x8D, 0x80 });
        e.u32le(4 + extra);
        e.emitIndirectDispatch(jit.epilogue_addr);
        return true;
    }

    // CALL/JMP r/m32 (FF /2, FF /4)
    if (insn.opcode == 0xFF and insn.has_modrm and !insn.operand_size_override and (insn.modrm_reg == 2 or insn.modrm_reg == 4)) {
        const is_call = insn.modrm_reg == 2;
        if (insn.op0_kind == .reg) {
            e.movRegReg32(15, g2h(insn.op0_reg));
        } else if (insn.op0_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            // mov r15d, [r10]
            e.b(&.{ 0x45, 0x8B, 0x3A });
        } else return false;
        if (is_call) {
            e.b(&.{ 0x45, 0x8D, 0x50, 0xFC }); // lea r10d, [r8 - 4]
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.b(&.{ 0x41, 0xC7, 0x02 });
            e.u32le(d.next_eip);
            e.b(&.{ 0x45, 0x89, 0xD0 }); // mov r8d, r10d
            if (!emitSmcGuardAt(e, d, 4, 0, true, stubs, stub_count)) return false;
        }
        e.emitIndirectDispatch(jit.epilogue_addr);
        return true;
    }

    // --- Stack: PUSH / POP / LEAVE ---
    if (insn.op_size == .dword and !insn.operand_size_override) {
        if (insn.opcode >= 0x50 and insn.opcode <= 0x57) {
            const hs = g2h(insn.op0_reg);
            e.b(&.{ 0x45, 0x8D, 0x50, 0xFC }); // lea r10d, [r8 - 4]
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.rex(false, hs >= 8, false, true);
            e.b1(0x89);
            e.modrm(0, @truncate(hs), 2); // mov [r10], hs
            e.b(&.{ 0x45, 0x89, 0xD0 }); // mov r8d, r10d
            return emitSmcGuard(e, d, 4, stubs, stub_count);
        }
        if (insn.opcode == 0x68 or insn.opcode == 0x6A) {
            e.b(&.{ 0x45, 0x8D, 0x50, 0xFC });
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.b(&.{ 0x41, 0xC7, 0x02 });
            e.u32le(insn.imm);
            e.b(&.{ 0x45, 0x89, 0xD0 });
            return emitSmcGuard(e, d, 4, stubs, stub_count);
        }
        if (insn.opcode == 0xFF and insn.has_modrm and insn.modrm_reg == 6 and insn.op0_kind == .mem) {
            // PUSH m32
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.b(&.{ 0x45, 0x8B, 0x1A }); // mov r11d, [r10]
            e.b(&.{ 0x45, 0x8D, 0x50, 0xFC }); // lea r10d, [r8 - 4]
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.b(&.{ 0x45, 0x89, 0x1A }); // mov [r10], r11d
            e.b(&.{ 0x45, 0x89, 0xD0 });
            return emitSmcGuard(e, d, 4, stubs, stub_count);
        }
        if (insn.opcode >= 0x58 and insn.opcode <= 0x5F) {
            const hd = g2h(insn.op0_reg);
            e.b(&.{ 0x45, 0x89, 0xC2 }); // mov r10d, r8d
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.b(&.{ 0x45, 0x8B, 0x1A }); // mov r11d, [r10]
            e.b(&.{ 0x45, 0x8D, 0x40, 0x04 }); // lea r8d, [r8 + 4]
            e.movRegReg32(hd, 11);
            return true;
        }
        if (insn.opcode == 0xC9) {
            // LEAVE: esp = ebp; ebp = pop32
            e.b(&.{ 0x45, 0x89, 0xCA }); // mov r10d, r9d
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.b(&.{ 0x45, 0x8B, 0x0A }); // mov r9d, [r10]
            e.b(&.{ 0x45, 0x8D, 0x42, 0x04 }); // lea r8d, [r10 + 4]
            return true;
        }
    }

    // --- MOV 32-bit / 16-bit / 8-bit ---
    if (insn.opcode >= 0xB8 and insn.opcode <= 0xBF and insn.op_size == .dword) {
        e.movImm32(g2h(insn.op0_reg), insn.imm);
        return true;
    }
    if (insn.opcode >= 0xB0 and insn.opcode <= 0xB7) {
        // MOV r8, imm8 (no REX: 0..7 = AL..BL, AH..BH 1:1!)
        e.b(&.{ 0xB0 + @as(u8, insn.op0_reg), @truncate(insn.imm) });
        return true;
    }

    // MOV r/m32, imm32 (C7 /0) & MOV r/m16, imm16 (66 C7 /0)
    if (insn.opcode == 0xC7 and insn.has_modrm and insn.modrm_reg == 0) {
        if (insn.op_size == .dword) {
            if (insn.op0_kind == .reg) {
                e.movImm32(g2h(insn.op0_reg), insn.imm);
                return true;
            }
            if (insn.op0_kind == .mem) {
                if (!e.leaGuestMem(10, insn)) return false;
                if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
                e.b(&.{ 0x41, 0xC7, 0x02 });
                e.u32le(insn.imm);
                return emitSmcGuard(e, d, 4, stubs, stub_count);
            }
        } else if (insn.op_size == .word and insn.op0_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 2, stubs, stub_count)) return false;
            e.b(&.{ 0x66, 0x41, 0xC7, 0x02 });
            e.u16le(@truncate(insn.imm));
            return emitSmcGuard(e, d, 2, stubs, stub_count);
        }
    }

    // MOV r/m8, imm8 (C6 /0)
    if (insn.opcode == 0xC6 and insn.has_modrm and insn.modrm_reg == 0) {
        if (insn.op0_kind == .reg) {
            e.b(&.{ 0xB0 + @as(u8, insn.op0_reg), @truncate(insn.imm) });
            return true;
        }
        if (insn.op0_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 1, stubs, stub_count)) return false;
            e.b(&.{ 0x41, 0xC6, 0x02, @truncate(insn.imm) });
            return emitSmcGuard(e, d, 1, stubs, stub_count);
        }
    }

    // MOV 32-bit reg/mem (89, 8B, A1, A3)
    if ((insn.opcode == 0x89 or insn.opcode == 0x8B) and insn.op_size == .dword) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            e.movRegReg32(g2h(insn.op0_reg), g2h(insn.op1_reg));
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            const hd = g2h(insn.op0_reg);
            e.rex(false, hd >= 8, false, true);
            e.b1(0x8B);
            e.modrm(0, @truncate(hd), 2);
            return true;
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            const hs = g2h(insn.op1_reg);
            e.rex(false, hs >= 8, false, true);
            e.b1(0x89);
            e.modrm(0, @truncate(hs), 2);
            return emitSmcGuard(e, d, 4, stubs, stub_count);
        }
    }
    if (insn.opcode == 0xA1 and insn.op_size == .dword and insn.op0_kind == .mem) {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        e.b(&.{ 0x41, 0x8B, 0x02 }); // mov eax, [r10]
        return true;
    }
    if (insn.opcode == 0xA3 and insn.op_size == .dword and insn.op1_kind == .mem) {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        e.b(&.{ 0x41, 0x89, 0x02 }); // mov [r10], eax
        return emitSmcGuard(e, d, 4, stubs, stub_count);
    }

    // MOV 16-bit reg/mem (66 89 / 66 8B)
    if ((insn.opcode == 0x89 or insn.opcode == 0x8B) and insn.op_size == .word) {
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 2, stubs, stub_count)) return false;
            const hs = g2h(insn.op1_reg);
            e.b1(0x66);
            e.rex(false, hs >= 8, false, true);
            e.b1(0x89);
            e.modrm(0, @truncate(hs), 2);
            return emitSmcGuard(e, d, 2, stubs, stub_count);
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 2, stubs, stub_count)) return false;
            const hd = g2h(insn.op0_reg);
            e.b1(0x66);
            e.rex(false, hd >= 8, false, true);
            e.b1(0x8B);
            e.modrm(0, @truncate(hd), 2);
            return true;
        }
    }

    // MOV 8-bit (88, 8A)
    if (insn.opcode == 0x88 or insn.opcode == 0x8A) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            // No REX: AL..BL, AH..BH 1:1
            e.b1(0x88);
            e.modrm(3, insn.op1_reg, insn.op0_reg);
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 1, stubs, stub_count)) return false;
            if (insn.op0_reg < 4) {
                e.b(&.{ 0x41, 0x8A, (@as(u8, insn.op0_reg) << 3) | 2 });
            } else {
                e.loadHighReg8FromR10(insn.op0_reg);
            }
            return true;
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 1, stubs, stub_count)) return false;
            if (insn.op1_reg < 4) {
                e.b(&.{ 0x41, 0x88, (@as(u8, insn.op1_reg) << 3) | 2 });
            } else {
                e.storeHighReg8ToR10(insn.op1_reg);
            }
            return emitSmcGuard(e, d, 1, stubs, stub_count);
        }
    }

    // MOVZX / MOVSX (0F B6, 0F B7, 0F BE, 0F BF) -> 32-bit dest
    if (!insn.operand_size_override and (insn.opcode == 0x0FB6 or insn.opcode == 0x0FB7 or insn.opcode == 0x0FBE or insn.opcode == 0x0FBF) and insn.op0_kind == .reg) {
        const hd = g2h(insn.op0_reg);
        const op2: u8 = @truncate(insn.opcode);
        const is_byte = (op2 == 0xB6 or op2 == 0xBE);
        if (insn.op1_kind == .reg) {
            if (is_byte) {
                if (insn.op1_reg >= 4 and hd >= 8) {
                    // Bounce AH..BH via [rsp] to avoid REX turning AH..BH into SPL..DIL
                    const p: u3 = @truncate(insn.op1_reg & 3);
                    e.b(&.{ 0x89, (@as(u8, p) << 3) | 4, 0x24 });
                    e.rex(false, true, false, false);
                    e.b(&.{ 0x0F, op2 });
                    e.modrm(1, @truncate(hd), 4);
                    e.b(&.{ 0x24, 0x01 });
                } else {
                    e.rex(false, hd >= 8, false, false);
                    e.b(&.{ 0x0F, op2 });
                    e.modrm(3, @truncate(hd), insn.op1_reg);
                }
            } else {
                const hs = g2h(insn.op1_reg);
                e.rex(false, hd >= 8, false, hs >= 8);
                e.b(&.{ 0x0F, op2 });
                e.modrm(3, @truncate(hd), @truncate(hs));
            }
            return true;
        }
        if (insn.op1_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, if (is_byte) 1 else 2, stubs, stub_count)) return false;
            e.rex(false, hd >= 8, false, true);
            e.b(&.{ 0x0F, op2 });
            e.modrm(0, @truncate(hd), 2);
            return true;
        }
    }

    // LEA r32, [mem] (8D)
    if (insn.opcode == 0x8D and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and
        insn.mem_seg != .fs)
    {
        return e.leaGuestMem(g2h(insn.op0_reg), insn);
    }

    // --- 32-bit ALU ---
    if (regRegAlu32(insn)) |grp| {
        const hd = g2h(insn.op0_reg);
        const hs = g2h(insn.op1_reg);
        e.rex(false, hs >= 8, false, hd >= 8);
        e.b1(aluGrpOpcodeRmReg(grp));
        e.modrm(3, @truncate(hs), @truncate(hd));
        return true;
    }
    if (regImmAlu32(insn)) |grp| {
        const hd = g2h(insn.op0_reg);
        const signed: i32 = @bitCast(insn.imm);
        e.rex(false, false, false, hd >= 8);
        if (signed >= -128 and signed <= 127) {
            e.b1(0x83);
            e.modrm(3, grp, @truncate(hd));
            e.b1(@bitCast(@as(i8, @intCast(signed))));
        } else {
            e.b1(0x81);
            e.modrm(3, grp, @truncate(hd));
            e.u32le(insn.imm);
        }
        return true;
    }
    // 32-bit ALU r32, m32 (03, 0B, 13, 1B, 23, 2B, 33, 3B)
    if (insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and
        (insn.opcode == 0x03 or insn.opcode == 0x0B or insn.opcode == 0x13 or insn.opcode == 0x1B or
            insn.opcode == 0x23 or insn.opcode == 0x2B or insn.opcode == 0x33 or insn.opcode == 0x3B))
    {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        const hd = g2h(insn.op0_reg);
        e.rex(false, hd >= 8, false, true);
        e.b1(@truncate(insn.opcode));
        e.modrm(0, @truncate(hd), 2);
        return true;
    }
    // 32-bit ALU m32, r32 (01, 09, 11, 19, 21, 29, 31, 39)
    if (insn.op_size == .dword and insn.op0_kind == .mem and insn.op1_kind == .reg and
        (insn.opcode == 0x01 or insn.opcode == 0x09 or insn.opcode == 0x11 or insn.opcode == 0x19 or
            insn.opcode == 0x21 or insn.opcode == 0x29 or insn.opcode == 0x31 or insn.opcode == 0x39))
    {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        const hs = g2h(insn.op1_reg);
        e.rex(false, hs >= 8, false, true);
        e.b1(@truncate(insn.opcode));
        e.modrm(0, @truncate(hs), 2);
        if (insn.opcode == 0x39) return true; // CMP doesn't write memory
        return emitSmcGuard(e, d, 4, stubs, stub_count);
    }
    // 32-bit ALU m32, imm32 (81, 83)
    if ((insn.opcode == 0x81 or insn.opcode == 0x83) and insn.op_size == .dword and insn.has_modrm and insn.op0_kind == .mem) {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
        const signed: i32 = @bitCast(insn.imm);
        e.rex(false, false, false, true);
        if (signed >= -128 and signed <= 127) {
            e.b1(0x83);
            e.modrm(0, insn.modrm_reg, 2);
            e.b1(@bitCast(@as(i8, @intCast(signed))));
        } else {
            e.b1(0x81);
            e.modrm(0, insn.modrm_reg, 2);
            e.u32le(insn.imm);
        }
        if (insn.modrm_reg == 7) return true; // CMP
        return emitSmcGuard(e, d, 4, stubs, stub_count);
    }

    // INC / DEC r32 (40-4F -> FF /0, FF /1 in x86_64!)
    if (insn.opcode >= 0x40 and insn.opcode <= 0x4F and insn.op_size == .dword) {
        const hd = g2h(insn.op0_reg);
        e.rex(false, false, false, hd >= 8);
        e.b1(0xFF);
        e.modrm(3, if (insn.opcode < 0x48) 0 else 1, @truncate(hd));
        return true;
    }

    // 8-bit ALU reg-reg (00,02, 08,0A, 20,22, 28,2A, 30,32, 38,3A)
    if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
        const alu8_op: ?u8 = switch (insn.opcode) {
            0x00, 0x02 => 0x00,
            0x08, 0x0A => 0x08,
            0x20, 0x22 => 0x20,
            0x28, 0x2A => 0x28,
            0x30, 0x32 => 0x30,
            0x38, 0x3A => 0x38,
            else => null,
        };
        if (alu8_op) |op| {
            // No REX: AL..BL, AH..BH 1:1
            e.b1(op);
            e.modrm(3, insn.op1_reg, insn.op0_reg);
            return true;
        }
    }
    // 8-bit ALU r8, m8 (02 ADD, 0A OR, 22 AND, 2A SUB, 32 XOR, 3A CMP) when r8 < 4
    if (insn.op0_kind == .reg and insn.op1_kind == .mem and insn.op0_reg < 4 and
        (insn.opcode == 0x02 or insn.opcode == 0x0A or insn.opcode == 0x22 or
            insn.opcode == 0x2A or insn.opcode == 0x32 or insn.opcode == 0x3A))
    {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 1, stubs, stub_count)) return false;
        e.b(&.{ 0x41, @truncate(insn.opcode), (@as(u8, insn.op0_reg) << 3) | 2 });
        return true;
    }
    // 8-bit ALU r/m8, imm8 (80 /grp)
    if (insn.opcode == 0x80 and insn.has_modrm) {
        if (insn.op0_kind == .reg) {
            e.b1(0x80);
            e.modrm(3, insn.modrm_reg, insn.op0_reg);
            e.b1(@truncate(insn.imm));
            return true;
        }
        if (insn.op0_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 1, stubs, stub_count)) return false;
            e.b(&.{ 0x41, 0x80 });
            e.modrm(0, insn.modrm_reg, 2);
            e.b1(@truncate(insn.imm));
            if (insn.modrm_reg == 7) return true; // CMP
            return emitSmcGuard(e, d, 1, stubs, stub_count);
        }
    }

    // TEST (84, 85, A8, A9, F6/0, F7/0)
    if (insn.opcode == 0x85 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        const hd = g2h(insn.op0_reg);
        const hs = g2h(insn.op1_reg);
        e.rex(false, hs >= 8, false, hd >= 8);
        e.b1(0x85);
        e.modrm(3, @truncate(hs), @truncate(hd));
        return true;
    }
    if (insn.opcode == 0x84 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        e.b1(0x84);
        e.modrm(3, insn.op1_reg, insn.op0_reg);
        return true;
    }
    if ((insn.opcode == 0xA9 or (insn.opcode == 0xF7 and insn.has_modrm and insn.modrm_reg <= 1)) and
        insn.op_size == .dword and insn.op0_kind == .reg)
    {
        const hd = g2h(insn.op0_reg);
        e.rex(false, false, false, hd >= 8);
        e.b1(0xF7);
        e.modrm(3, 0, @truncate(hd));
        e.u32le(insn.imm);
        return true;
    }
    if ((insn.opcode == 0xA8 or (insn.opcode == 0xF6 and insn.has_modrm and insn.modrm_reg <= 1)) and insn.op0_kind == .reg) {
        e.b1(0xF6);
        e.modrm(3, 0, insn.op0_reg);
        e.b1(@truncate(insn.imm));
        return true;
    }

    // Shifts / Rotates r32 (C1, D1, D3)
    if ((insn.opcode == 0xC1 or insn.opcode == 0xD1 or insn.opcode == 0xD3) and insn.op_size == .dword and
        insn.op0_kind == .reg and insn.has_modrm and (insn.modrm_reg != 2 and insn.modrm_reg != 3))
    {
        const hd = g2h(insn.op0_reg);
        e.rex(false, false, false, hd >= 8);
        e.b1(@truncate(insn.opcode));
        e.modrm(3, insn.modrm_reg, @truncate(hd));
        if (insn.opcode == 0xC1) e.b1(@truncate(insn.imm));
        return true;
    }

    // IMUL 2/3-operand (0F AF, 69, 6B)
    if (insn.opcode == 0x0FAF and insn.op_size == .dword and insn.op0_kind == .reg) {
        const hd = g2h(insn.op0_reg);
        if (insn.op1_kind == .reg) {
            const hs = g2h(insn.op1_reg);
            e.rex(false, hd >= 8, false, hs >= 8);
            e.b(&.{ 0x0F, 0xAF });
            e.modrm(3, @truncate(hd), @truncate(hs));
            return true;
        }
        if (insn.op1_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
            e.rex(false, hd >= 8, false, true);
            e.b(&.{ 0x0F, 0xAF });
            e.modrm(0, @truncate(hd), 2);
            return true;
        }
    }
    if ((insn.opcode == 0x69 or insn.opcode == 0x6B) and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        const hd = g2h(insn.op0_reg);
        const hs = g2h(insn.op1_reg);
        e.rex(false, hd >= 8, false, hs >= 8);
        e.b1(@truncate(insn.opcode));
        e.modrm(3, @truncate(hd), @truncate(hs));
        if (insn.opcode == 0x6B) e.b1(@truncate(insn.imm)) else e.u32le(insn.imm);
        return true;
    }

    // NOT / NEG / MUL / IMUL r32 (F7 /2, /3, /4, /5)
    if (insn.opcode == 0xF7 and insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm and
        insn.modrm_reg >= 2 and insn.modrm_reg <= 5)
    {
        const hd = g2h(insn.op0_reg);
        e.rex(false, false, false, hd >= 8);
        e.b1(0xF7);
        e.modrm(3, insn.modrm_reg, @truncate(hd));
        return true;
    }

    // CDQ (99), BSWAP r32 (0F C8..CF)
    if (insn.opcode == 0x99 and insn.op_size == .dword) {
        e.b1(0x99);
        return true;
    }
    if (insn.opcode >= 0x0FC8 and insn.opcode <= 0x0FCF and insn.op_size == .dword) {
        const hd = g2h(insn.op0_reg);
        e.rex(false, false, false, hd >= 8);
        e.b(&.{ 0x0F, 0xC8 + @as(u8, hd & 7) });
        return true;
    }

    // XCHG r32, r32 (87, 91-97)
    if (insn.opcode >= 0x91 and insn.opcode <= 0x97 and insn.op_size == .dword) {
        const hs = g2h(insn.op0_reg);
        e.rex(false, false, false, hs >= 8);
        e.b1(0x87);
        e.modrm(3, 0, @truncate(hs));
        return true;
    }
    if (insn.opcode == 0x87 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        const hd = g2h(insn.op0_reg);
        const hs = g2h(insn.op1_reg);
        e.rex(false, hs >= 8, false, hd >= 8);
        e.b1(0x87);
        e.modrm(3, @truncate(hs), @truncate(hd));
        return true;
    }

    // SETcc r8 (0F 90-9F) — no REX so AL..BL, AH..BH 1:1!
    if (insn.opcode >= 0x0F90 and insn.opcode <= 0x0F9F and insn.op0_kind == .reg) {
        e.b(&.{ 0x0F, @truncate(insn.opcode) });
        e.modrm(3, 0, insn.op0_reg);
        return true;
    }

    // CMOVcc r32, r32 (0F 40-4F)
    if (insn.opcode >= 0x0F40 and insn.opcode <= 0x0F4F and !insn.operand_size_override and
        insn.op0_kind == .reg and insn.op1_kind == .reg)
    {
        const hd = g2h(insn.op0_reg);
        const hs = g2h(insn.op1_reg);
        e.rex(false, hd >= 8, false, hs >= 8);
        e.b(&.{ 0x0F, @truncate(insn.opcode) });
        e.modrm(3, @truncate(hd), @truncate(hs));
        return true;
    }

    // --- Hot SSE2 ops (1:1 native XMM0..XMM7!) ---
    // MOVUPS / MOVAPS / MOVDQU / MOVDQA 128-bit load (emit movups/movdqu for unaligned safety)
    if (((insn.opcode == 0x0F10 or insn.opcode == 0x0F28) and !insn.rep and !insn.repne and !insn.operand_size_override) or
        (insn.opcode == 0x0F6F and (insn.rep or insn.operand_size_override) and !insn.repne))
    {
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 16, stubs, stub_count)) return false;
            e.b(&.{ 0x41, 0x0F, 0x10 }); // movups xmm, [r10]
            e.modrm(0, insn.op0_reg, 2);
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            e.b(&.{ 0x0F, 0x10 });
            e.modrm(3, insn.op0_reg, insn.op1_reg);
            return true;
        }
    }
    // MOVUPS / MOVAPS / MOVDQU / MOVDQA 128-bit store
    if (((insn.opcode == 0x0F11 or insn.opcode == 0x0F29) and !insn.rep and !insn.repne and !insn.operand_size_override) or
        (insn.opcode == 0x0F7F and (insn.rep or insn.operand_size_override) and !insn.repne))
    {
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (!e.leaGuestMem(10, insn)) return false;
            if (!emitNullGuard(e, d, 16, stubs, stub_count)) return false;
            e.b(&.{ 0x41, 0x0F, 0x11 }); // movups [r10], xmm
            e.modrm(0, insn.op1_reg, 2);
            return emitSmcGuard(e, d, 16, stubs, stub_count);
        }
    }
    // MOVSD / MOVQ 64-bit load/store
    if (((insn.opcode == 0x0F10 and insn.repne and !insn.rep and !insn.operand_size_override) or
        (insn.opcode == 0x0F7E and insn.rep and !insn.repne and !insn.operand_size_override)) and
        insn.op0_kind == .reg and insn.op1_kind == .mem)
    {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 8, stubs, stub_count)) return false;
        e.b(&.{ 0xF2, 0x41, 0x0F, 0x10 }); // movsd xmm, [r10] (zero-extends upper 64 bits!)
        e.modrm(0, insn.op0_reg, 2);
        return true;
    }
    if (((insn.opcode == 0x0F11 and insn.repne and !insn.rep and !insn.operand_size_override) or
        (insn.opcode == 0x0FD6 and insn.operand_size_override and !insn.rep and !insn.repne)) and
        insn.op0_kind == .mem and insn.op1_kind == .reg)
    {
        if (!e.leaGuestMem(10, insn)) return false;
        if (!emitNullGuard(e, d, 8, stubs, stub_count)) return false;
        e.b(&.{ 0xF2, 0x41, 0x0F, 0x11 }); // movsd [r10], xmm
        e.modrm(0, insn.op1_reg, 2);
        return emitSmcGuard(e, d, 8, stubs, stub_count);
    }
    // 66-prefixed SSE2 integer ops
    if (insn.operand_size_override and !insn.rep and !insn.repne) {
        if (insn.opcode == 0x0F6E and insn.op0_kind == .reg) {
            if (insn.op1_kind == .mem) {
                if (!e.leaGuestMem(10, insn)) return false;
                if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
                e.b(&.{ 0x66, 0x41, 0x0F, 0x6E }); // movd xmm, [r10]
                e.modrm(0, insn.op0_reg, 2);
                return true;
            }
            if (insn.op1_kind == .reg) {
                const hs = g2h(insn.op1_reg);
                e.b1(0x66);
                e.rex(false, false, false, hs >= 8);
                e.b(&.{ 0x0F, 0x6E });
                e.modrm(3, insn.op0_reg, @truncate(hs));
                return true;
            }
        }
        if (insn.opcode == 0x0F7E and insn.op1_kind == .reg) {
            if (insn.op0_kind == .mem) {
                if (!e.leaGuestMem(10, insn)) return false;
                if (!emitNullGuard(e, d, 4, stubs, stub_count)) return false;
                e.b(&.{ 0x66, 0x41, 0x0F, 0x7E }); // movd [r10], xmm
                e.modrm(0, insn.op1_reg, 2);
                return emitSmcGuard(e, d, 4, stubs, stub_count);
            }
            if (insn.op0_kind == .reg) {
                const hd = g2h(insn.op0_reg);
                e.b1(0x66);
                e.rex(false, false, false, hd >= 8);
                e.b(&.{ 0x0F, 0x7E });
                e.modrm(3, insn.op1_reg, @truncate(hd));
                return true;
            }
        }
        if (insn.opcode == 0x0F72 and insn.has_modrm and insn.op0_kind == .reg and
            (insn.modrm_reg == 2 or insn.modrm_reg == 4 or insn.modrm_reg == 6))
        {
            e.b(&.{ 0x66, 0x0F, 0x72 });
            e.modrm(3, insn.modrm_reg, insn.op0_reg);
            e.b1(@truncate(insn.imm));
            return true;
        }
        if (insn.opcode == 0x0F70 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
            e.b(&.{ 0x66, 0x0F, 0x70 });
            e.modrm(3, insn.op0_reg, insn.op1_reg);
            e.b1(@truncate(insn.imm));
            return true;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .reg and
            (insn.opcode == 0x0FEF or insn.opcode == 0x0FEB or insn.opcode == 0x0FDB or
                insn.opcode == 0x0F60 or insn.opcode == 0x0F61 or insn.opcode == 0x0FFE or insn.opcode == 0x0FFA))
        {
            e.b(&.{ 0x66, 0x0F, @truncate(insn.opcode) });
            e.modrm(3, insn.op0_reg, insn.op1_reg);
            return true;
        }
    }

    return false;
}

/// Compiles a guest basic block starting at `start_eip` into `jit`'s W^X slab
/// and returns its native entry pointer, or `null` if unmapped / zero-length.
pub fn compileBlock(jit: *NativeJit, cpu: *const Cpu, start_eip: u32) ?usize {
    if (jit.pos > CODE_SLAB_SIZE - 16384 or jit.block_count >= MAX_BLOCKS - 2) {
        jit.reset();
    }
    if (!jit.setWritable(true)) return null;

    var decoded: [MAX_BLOCK_INSNS]DecodedInsn = undefined;
    var count: usize = 0;
    var cur_eip = start_eip;

    while (count < MAX_BLOCK_INSNS) {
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
    computeFlagLiveness(insns);

    // Align block entry to 16 bytes for optimal front-end fetch.
    var e = Emitter{ .buf = jit.slab, .pos = (jit.pos + 15) & ~@as(usize, 15) };
    const block_start_addr = e.curAddr();

    var stubs: [MAX_STUBS]ColdStub = undefined;
    var stub_count: usize = 0;

    // Whole-block contiguous SSE2 fill loop -> bulk AVX2/ERMS `@memset` exit.
    var bulk_emitted = false;
    if (count >= 3 and count <= 34 and isSseStore128Bd(&insns[0].insn)) {
        const n_stores = count - 2;
        const xmm_a = insns[0].insn.op1_reg;
        const base_r: u3 = @intCast(insns[0].insn.mem_base);
        const disp0 = insns[0].insn.mem_disp;
        const step_bytes: u32 = @intCast(n_stores * 16);
        const d_step = &insns[n_stores];
        const d_jcc = &insns[n_stores + 1];
        if (isJcc(&d_jcc.insn) == @as(?u4, 0x5) and (d_jcc.next_eip +% d_jcc.insn.imm) == start_eip) {
            if (regImmAlu32(&d_step.insn)) |grp| {
                const eff_step: u32 = if (grp == 5) 0 -% d_step.insn.imm else d_step.insn.imm;
                if ((grp == 0 or grp == 5) and d_step.insn.op0_reg == base_r and eff_step == step_bytes) {
                    var all_match = true;
                    for (1..n_stores) |k| {
                        const s = &insns[k].insn;
                        if (!isSseStore128Bd(s) or s.op1_reg != xmm_a or s.mem_base != base_r or
                            s.mem_disp != disp0 +% @as(i32, @intCast(k * 16)))
                        {
                            all_match = false;
                            break;
                        }
                    }
                    if (all_match) {
                        const packed_meta: u32 = @as(u32, xmm_a) | (@as(u32, base_r) << 4) | (@as(u32, @intCast(n_stores)) << 8) | (if (grp == 5) @as(u32, 1 << 16) else 0);
                        e.movStoreStateImm32(OFF_AUX0, packed_meta);
                        e.movStoreStateImm32(OFF_AUX1, @bitCast(disp0));
                        e.movStoreStateImm32(OFF_AUX2, step_bytes);
                        e.movImm32(14, @backingInt(ExitReason.sse_fill_loop));
                        e.movImm32(15, d_jcc.next_eip);
                        e.jmpRel32To(jit.epilogue_addr);
                        bulk_emitted = true;
                    }
                }
            }
        }
    }

    // Whole-block contiguous SSE2 32B copy loop -> bulk AVX2/ERMS `@memcpy` exit.
    if (!bulk_emitted and count >= 6 and (count - 2) % 4 == 0 and isSseLoad128Bd(&insns[0].insn)) {
        const m_pairs = (count - 2) / 4;
        const xA = insns[0].insn.op0_reg;
        const xB = insns[1].insn.op0_reg;
        const base_r: u3 = @intCast(insns[0].insn.mem_base);
        const ds0 = insns[0].insn.mem_disp;
        const dd0 = insns[2].insn.mem_disp;
        const step_bytes: u32 = @intCast(m_pairs * 32);
        const d_step = &insns[count - 2];
        const d_jcc = &insns[count - 1];
        if (xA != xB and isJcc(&d_jcc.insn) == @as(?u4, 0x5) and (d_jcc.next_eip +% d_jcc.insn.imm) == start_eip) {
            if (regImmAlu32(&d_step.insn)) |grp| {
                const eff_step: u32 = if (grp == 5) 0 -% d_step.insn.imm else d_step.insn.imm;
                if ((grp == 0 or grp == 5) and d_step.insn.op0_reg == base_r and eff_step == step_bytes) {
                    var all_match = true;
                    for (0..m_pairs) |k| {
                        const off: i32 = @intCast(k * 32);
                        const l0 = &insns[k * 4].insn;
                        const l1 = &insns[k * 4 + 1].insn;
                        const s0 = &insns[k * 4 + 2].insn;
                        const s1 = &insns[k * 4 + 3].insn;
                        if (!isSseLoad128Bd(l0) or !isSseLoad128Bd(l1) or !isSseStore128Bd(s0) or !isSseStore128Bd(s1) or
                            l0.op0_reg != xA or l1.op0_reg != xB or s0.op1_reg != xA or s1.op1_reg != xB or
                            l0.mem_base != base_r or l1.mem_base != base_r or s0.mem_base != base_r or s1.mem_base != base_r or
                            l0.mem_disp != ds0 +% off or l1.mem_disp != ds0 +% off +% 16 or
                            s0.mem_disp != dd0 +% off or s1.mem_disp != dd0 +% off +% 16)
                        {
                            all_match = false;
                            break;
                        }
                    }
                    if (all_match) {
                        const packed_meta: u32 = @as(u32, xA) | (@as(u32, xB) << 4) | (@as(u32, base_r) << 8) | (@as(u32, @intCast(m_pairs)) << 12) | (if (grp == 5) @as(u32, 1 << 20) else 0);
                        e.movStoreStateImm32(OFF_AUX0, packed_meta);
                        e.movStoreStateImm32(OFF_AUX1, @bitCast(ds0));
                        e.movStoreStateImm32(OFF_AUX2, @bitCast(dd0));
                        e.movStoreStateImm32(OFF_AUX3, step_bytes);
                        e.movImm32(14, @backingInt(ExitReason.sse_copy_loop));
                        e.movImm32(15, d_jcc.next_eip);
                        e.jmpRel32To(jit.epilogue_addr);
                        bulk_emitted = true;
                    }
                }
            }
        }
    }

    // Whole-block 5-insn null-terminated byte copy (`strcpy`) loop:
    // `mov [rB+rI+d1], rLo; movzx rLo32, byte [rB+rI+d2]; inc rI; test rLo, rLo; jne start_eip`
    // Emits a pure-native page-hoisted loop (zero per-byte null/SMC guards, zero trampoline exit!)
    // with fallback to the standard 5-insn guarded sequence on null/SMC pages.
    if (!bulk_emitted and count == 5 and
        isJcc(&insns[4].insn) == @as(?u4, 0x5) and (insns[4].next_eip +% insns[4].insn.imm) == start_eip and
        insns[0].insn.opcode == 0x88 and insns[0].insn.op0_kind == .mem and insns[0].insn.op1_kind == .reg and
        insns[0].insn.op1_reg < 4 and !insns[0].insn.address16 and
        (insns[0].insn.mem_seg == .ds or insns[0].insn.mem_seg == .ss or insns[0].insn.mem_seg == .es) and
        insns[0].insn.mem_base != 0xF and insns[0].insn.mem_index != 0xF and insns[0].insn.mem_scale == 0 and
        insns[1].insn.opcode == 0x0FB6 and !insns[1].insn.operand_size_override and insns[1].insn.op0_kind == .reg and
        insns[1].insn.op1_kind == .mem and !insns[1].insn.address16 and
        (insns[1].insn.mem_seg == .ds or insns[1].insn.mem_seg == .ss or insns[1].insn.mem_seg == .es) and
        insns[1].insn.mem_base == insns[0].insn.mem_base and insns[1].insn.mem_index == insns[0].insn.mem_index and
        insns[1].insn.mem_scale == 0 and insns[1].insn.op0_reg == insns[0].insn.op1_reg and
        insns[2].insn.opcode >= 0x40 and insns[2].insn.opcode <= 0x47 and insns[2].insn.op_size == .dword and
        insns[2].insn.op0_reg == insns[0].insn.mem_index and insns[2].insn.op0_reg != insns[0].insn.mem_base and
        insns[2].insn.op0_reg != insns[0].insn.op1_reg and
        insns[3].insn.opcode == 0x84 and insns[3].insn.op0_kind == .reg and insns[3].insn.op1_kind == .reg and
        insns[3].insn.op0_reg == insns[0].insn.op1_reg and insns[3].insn.op1_reg == insns[0].insn.op1_reg)
    {
        const vr: u3 = insns[0].insn.op1_reg; // 0..3 (AL..BL)
        const hi = g2h(@intCast(insns[0].insn.mem_index));

        const outer_addr = e.curAddr();
        _ = e.leaGuestMem(10, &insns[0].insn); // r10d = dst
        _ = e.leaGuestMem(11, &insns[1].insn); // r11d = src
        // Null-page checks
        e.b(&.{ 0x41, 0x81, 0xFA, 0x00, 0x10, 0x00, 0x00 }); // cmp r10d, 0x1000
        const slow0 = e.jccRel32Placeholder(0x2); // jb slow
        e.b(&.{ 0x41, 0x81, 0xFB, 0x00, 0x10, 0x00, 0x00 }); // cmp r11d, 0x1000
        const slow1 = e.jccRel32Placeholder(0x2); // jb slow
        // Exact 4 KiB SMC page check on dst (r10d)
        e.b(&.{ 0x45, 0x89, 0xD6 }); // mov r14d, r10d
        e.b(&.{ 0x41, 0xC1, 0xEE, 12 }); // shr r14d, 12
        // cmp byte ptr [r13 + r14 + OFF_WCODE_BYTES], 0; jne slow
        e.b(&.{ 0x43, 0x80, 0xBC, 0x35 });
        e.i32le(OFF_WCODE_BYTES);
        e.b1(0x00);
        const slow2 = e.jccRel32Placeholder(0x5); // jne slow
        // r14d = min(4096 - (r10d & 0xFFF), 4096 - (r11d & 0xFFF))
        e.b(&.{ 0x45, 0x89, 0xD6 }); // mov r14d, r10d
        e.b(&.{ 0x41, 0x81, 0xE6, 0xFF, 0x0F, 0x00, 0x00 }); // and r14d, 0xFFF
        e.b(&.{ 0x45, 0x89, 0xDF }); // mov r15d, r11d
        e.b(&.{ 0x41, 0x81, 0xE7, 0xFF, 0x0F, 0x00, 0x00 }); // and r15d, 0xFFF
        e.b(&.{ 0x45, 0x39, 0xFE }); // cmp r14d, r15d
        e.b(&.{ 0x45, 0x0F, 0x42, 0xF7 }); // cmovb r14d, r15d (r14d = max)
        e.b(&.{ 0x41, 0xF7, 0xDE }); // neg r14d
        e.b(&.{ 0x41, 0x81, 0xC6, 0x00, 0x10, 0x00, 0x00 }); // add r14d, 4096

        const inner_addr = e.curAddr();
        // mov byte ptr [r10], rLo
        e.b(&.{ 0x41, 0x88, (@as(u8, vr) << 3) | 2 });
        // movzx rLo32, byte ptr [r11]
        e.b(&.{ 0x41, 0x0F, 0xB6, (@as(u8, vr) << 3) | 3 });
        // inc hi
        e.rex(false, false, false, hi >= 8);
        e.b1(0xFF);
        e.modrm(3, 0, @truncate(hi));
        // inc r10d; inc r11d
        e.b(&.{ 0x41, 0xFF, 0xC2, 0x41, 0xFF, 0xC3 });
        // test rLo, rLo; jz done
        e.b(&.{ 0x84, 0xC0 | (@as(u8, vr) << 3) | vr });
        const done_br = e.jccRel32Placeholder(0x4); // jz done
        // dec r14d; jnz inner; jmp outer
        e.b(&.{ 0x41, 0xFF, 0xCE });
        e.jccRel32To(0x5, inner_addr);
        e.jmpRel32To(outer_addr);

        // Slow path: standard per-byte guarded 5-insn translation
        e.patchRel32Here(slow0);
        e.patchRel32Here(slow1);
        e.patchRel32Here(slow2);
        for (insns) |*d| {
            _ = emitInsn(jit, &e, d, start_eip, block_start_addr, &stubs, &stub_count);
        }

        // Done: flags already exact from `test rLo, rLo`!
        e.patchRel32Here(done_br);
        _ = emitBranchTo(jit, &e, null, start_eip, block_start_addr, insns[4].next_eip, &stubs, &stub_count);
        bulk_emitted = true;
    }

    // Whole-block 4-insn stride-fill loop (`mov byte [rA+disp], imm8; add rA, rB; cmp rA, lim; jb start_eip`):
    // Hoists bounds, wrap, and SMC page checks once outside the loop, leaving a 4-insn bare native loop!
    if (!bulk_emitted and count == 4 and
        isJcc(&insns[3].insn) == @as(?u4, 0x2) and (insns[3].next_eip +% insns[3].insn.imm) == start_eip and
        insns[0].insn.opcode == 0xC6 and insns[0].insn.has_modrm and insns[0].insn.modrm_reg == 0 and
        insns[0].insn.op0_kind == .mem and !insns[0].insn.address16 and
        (insns[0].insn.mem_seg == .ds or insns[0].insn.mem_seg == .ss or insns[0].insn.mem_seg == .es) and
        insns[0].insn.mem_base != 0xF and insns[0].insn.mem_index == 0xF and
        regRegAlu32(&insns[1].insn) == @as(?u3, 0) and
        insns[1].insn.op0_reg == insns[0].insn.mem_base and insns[1].insn.op1_reg != insns[0].insn.mem_base and
        regImmAlu32(&insns[2].insn) == @as(?u3, 7) and insns[2].insn.op0_reg == insns[0].insn.mem_base)
    {
        const disp: u32 = @bitCast(insns[0].insn.mem_disp);
        const lim: u32 = insns[2].insn.imm;
        const imm8: u8 = @truncate(insns[0].insn.imm);
        const first_p = disp >> 12;
        const last_p = (disp +% (lim -| 1)) >> 12;
        if (disp >= 4096 and lim > 0 and @as(u64, disp) + lim <= 0x1_0000_0000 and
            last_p >= first_p and (last_p - first_p) < 8)
        {
            const ha = g2h(@intCast(insns[0].insn.mem_base));
            const hb = g2h(insns[1].insn.op1_reg);
            var slow_brs: [12]usize = undefined;
            var slow_n: usize = 0;

            // Check ha < lim
            e.rex(false, false, false, ha >= 8);
            e.b1(0x81);
            e.modrm(3, 7, @truncate(ha));
            e.u32le(lim);
            slow_brs[slow_n] = e.jccRel32Placeholder(0x3); // jae slow
            slow_n += 1;

            // Check hb != 0
            e.rex(false, hb >= 8, false, hb >= 8);
            e.b1(0x85);
            e.modrm(3, @truncate(hb), @truncate(hb));
            slow_brs[slow_n] = e.jccRel32Placeholder(0x4); // jz slow
            slow_n += 1;

            // Check lim + hb <= 0xFFFF_FFFF (no u32 wrap)
            e.movRegReg32(14, hb);
            e.b(&.{ 0x41, 0x81, 0xC6 }); // add r14d, lim
            e.u32le(lim);
            slow_brs[slow_n] = e.jccRel32Placeholder(0x2); // jc slow
            slow_n += 1;

            // Check static exact 4 KiB SMC pages [first_p .. last_p]
            var p = first_p;
            while (p <= last_p) : (p += 1) {
                // cmp byte ptr [r13 + OFF_WCODE_BYTES + p], 0; jne slow
                e.rex(false, false, false, true);
                e.b1(0x80);
                e.r13Mem(7, OFF_WCODE_BYTES + @as(i32, @intCast(p)));
                e.b1(0x00);
                slow_brs[slow_n] = e.jccRel32Placeholder(0x5); // jne slow
                slow_n += 1;
            }

            // mov r10d, disp (zero-extends to 64-bit r10)
            e.movImm32(10, disp);

            // Bare 4-instruction native inner loop:
            const inner_addr = e.curAddr();
            // mov byte ptr [r10 + ha], imm8
            e.rex(false, false, ha >= 8, true);
            e.b1(0xC6);
            e.modrm(0, 0, 4);
            e.sib(0, @truncate(ha), 2);
            e.b1(imm8);
            // add ha, hb
            e.rex(false, hb >= 8, false, ha >= 8);
            e.b1(0x01);
            e.modrm(3, @truncate(hb), @truncate(ha));
            // cmp ha, lim
            e.rex(false, false, false, ha >= 8);
            e.b1(0x81);
            e.modrm(3, 7, @truncate(ha));
            e.u32le(lim);
            // jb inner
            e.jccRel32To(0x2, inner_addr);
            // Exit: flags exact from `cmp ha, lim`!
            _ = emitBranchTo(jit, &e, null, start_eip, block_start_addr, insns[3].next_eip, &stubs, &stub_count);

            // Slow path: standard per-iteration guarded translation
            for (slow_brs[0..slow_n]) |br| e.patchRel32Here(br);
            for (insns) |*d| {
                _ = emitInsn(jit, &e, d, start_eip, block_start_addr, &stubs, &stub_count);
            }
            bulk_emitted = true;
        }
    }

    var ended = bulk_emitted;
    if (!bulk_emitted) {
        for (insns) |*d| {
            const saved_pos = e.pos;
            const saved_stubs = stub_count;
            if (!emitInsn(jit, &e, d, start_eip, block_start_addr, &stubs, &stub_count)) {
                // Rewind any partial emission / stubs from this instruction before exiting.
                e.pos = saved_pos;
                stub_count = saved_stubs;
                e.movImm32(14, @backingInt(ExitReason.fallback));
                e.movImm32(15, d.eip);
                e.jmpRel32To(jit.epilogue_addr);
                ended = true;
                break;
            }
            if (isBlockTerminator(&d.insn)) {
                ended = true;
                break;
            }
            // Flat REP ops terminate the JIT block via exit stub.
            if (!d.insn.address16 and d.insn.seg_override == null and
                ((d.insn.rep or d.insn.repne) and (d.insn.opcode == 0xA4 or d.insn.opcode == 0xA5 or d.insn.opcode == 0xAA or d.insn.opcode == 0xAB) or
                    (d.insn.repne and !d.insn.rep and d.insn.opcode == 0xAE)))
            {
                ended = true;
                break;
            }
        }
    }

    if (!ended) {
        _ = emitBranchTo(jit, &e, null, start_eip, block_start_addr, end_eip, &stubs, &stub_count);
    }

    // Emit cold stubs at the end of the block (never pollute hot instruction cache!).
    for (stubs[0..stub_count]) |st| {
        e.patchRel32Here(st.branch_off);
        switch (st.kind) {
            .fallback => {
                if (st.popfq) e.b1(0x9D);
                e.movImm32(14, @backingInt(ExitReason.fallback));
                e.movImm32(15, st.eip);
                e.jmpRel32To(jit.epilogue_addr);
            },
            .smc, .smc_r15 => {
                if (st.popfq) e.b1(0x9D);
                e.movStoreState32(OFF_SMC_ADDR, 10);
                e.movStoreStateImm32(OFF_SMC_SIZE, st.size);
                e.movImm32(14, @backingInt(ExitReason.smc_write));
                if (st.kind == .smc) e.movImm32(15, st.eip);
                e.jmpRel32To(jit.epilogue_addr);
            },
            .patch_jmp, .patch_jcc => {
                const site_addr = @intFromPtr(jit.slab.ptr) + st.patch_site_off;
                e.movImm64(11, site_addr);
                e.movStoreState64(OFF_PATCH_SITE, 11);
                e.movImm32(14, @backingInt(if (st.kind == .patch_jmp) ExitReason.patch_jmp else ExitReason.patch_jcc));
                e.movImm32(15, st.eip);
                e.jmpRel32To(jit.epilogue_addr);
            },
        }
    }

    if (e.overflow) {
        jit.reset();
        return null;
    }

    jit.pos = e.pos;
    const slot = NativeJit.hashSlot(start_eip);
    if (jit.state.table[slot].eip == EMPTY_EIP) {
        jit.used_slots[jit.used_slot_count] = slot;
        jit.used_slot_count += 1;
    }
    jit.state.table[slot] = .{ .eip = start_eip, .code = block_start_addr };
    const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
    jit.recordBlock(start_eip, end_eip, hashCode(bytes), slot);
    return block_start_addr;
}
