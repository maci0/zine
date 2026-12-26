//! Basic-block decoder, backward flag-liveness analysis, and superinstruction lowering.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const decoder = @import("../decoder.zig");
const flags_mod = @import("../flags.zig");
const ir = @import("ir.zig");
const fp_ops = @import("fp_ops.zig");
const hot_loop = @import("hot_loop.zig");

const Cpu = cpu_mod.Cpu;
const Instruction = decoder.Instruction;
const OpKind = decoder.OpKind;
const OpSize = flags_mod.OpSize;
const Tag = ir.Tag;
const Op = ir.Op;
const BranchLink = ir.BranchLink;
const BlockCache = ir.BlockCache;
const hashCode = ir.hashCode;
const MAX_OPS = ir.MAX_OPS;
const MAX_LINKS = ir.MAX_LINKS;
const MAX_WBLOCKS = ir.MAX_WBLOCKS;
const MAX_HOT_LOOPS = ir.MAX_HOT_LOOPS;
const MAX_HOT_LOOP_OPS = ir.MAX_HOT_LOOP_OPS;
const MAX_BLOCK_INSNS = ir.MAX_BLOCK_INSNS;
const EMPTY_EIP = ir.EMPTY_EIP;
const UNLINKED_OP = ir.UNLINKED_OP;

// --- Instruction classification & flag liveness ---

const DecodedInsn = struct {
    eip: u32,
    next_eip: u32,
    insn: Instruction,
    /// True if status flags (ZF/SF/OF/PF/AF) are read before next full overwrite.
    flags_live: bool = true,
    /// True if CF is read before next CF overwrite.
    cf_live: bool = true,
    /// True if this instruction is handled natively (not fallback).
    native: bool = false,
};

/// Returns true if `insn` reads any status flag (ZF/SF/OF/PF/AF/CF).
fn insnReadsFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x10...0x15, 0x18...0x1D => true, // ADC, SBB
        0x70...0x7F, 0x0F80...0x0F8F => true, // Jcc
        0x0F90...0x0F9F, 0x0F40...0x0F4F => true, // SETcc, CMOVcc
        0x80, 0x81, 0x82, 0x83 => insn.modrm_reg == 2 or insn.modrm_reg == 3, // ADC/SBB imm
        0x9C, 0x9F, 0xCE, 0xE0, 0xE1 => true, // PUSHFD, LAHF, INTO, LOOPNE, LOOPE
        0x27, 0x2F, 0x37, 0x3F => true, // DAA, DAS, AAA, AAS
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => insn.modrm_reg == 2 or insn.modrm_reg == 3, // RCL/RCR
        0xF5 => true, // CMC
        else => false,
    };
}

/// Returns true if `insn` unconditionally overwrites ALL 6 status flags (CF,PF,AF,ZF,SF,OF).
fn insnKillsAllFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x00...0x05,
        0x08...0x0D,
        0x20...0x25,
        0x28...0x2D,
        0x30...0x35,
        0x38...0x3D,
        => true, // ADD, OR, AND, SUB, XOR, CMP
        0x80, 0x81, 0x82, 0x83 => insn.has_modrm and insn.modrm_reg != 2 and insn.modrm_reg != 3,
        0x84, 0x85, 0xA8, 0xA9 => true, // TEST
        0xF6, 0xF7 => insn.has_modrm and (insn.modrm_reg == 0 or insn.modrm_reg == 1 or insn.modrm_reg == 3), // TEST/NEG
        0xC0, 0xC1 => insn.has_modrm and insn.modrm_reg >= 4 and (insn.imm & 31) != 0,
        0xD0, 0xD1 => insn.has_modrm and insn.modrm_reg >= 4,
        else => false,
    };
}

/// Returns true if `insn` preserves all status flags and cannot fault/branch.
fn insnPreservesFlags(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x88...0x8B, 0xB0...0xBF, 0xA0...0xA3, 0xC6, 0xC7 => true, // MOV
        0x8D, 0x90, 0x98, 0x99 => true, // LEA, NOP, CBW/CWDE, CDQ
        0x50...0x5F, 0x68, 0x6A, 0x86, 0x87, 0x91...0x97, 0xC9 => true, // PUSH/POP/XCHG/LEAVE
        0x0FB6, 0x0FB7, 0x0FBE, 0x0FBF, 0x0FC8...0x0FCF => true, // MOVZX/MOVSX/BSWAP
        0x0F18...0x0F1F => true, // multi-byte NOP
        0xF6, 0xF7 => insn.has_modrm and insn.modrm_reg == 2, // NOT
        // Pure SSE data/FP/integer ops (excluding UCOMI/COMI) and DF flag ops
        0x0F10...0x0F17, 0x0F28...0x0F2D, 0x0F50...0x0F76, 0x0F7E, 0x0F7F, 0x0FC2, 0x0FC6, 0x0FD1...0x0FFE, 0xFC, 0xFD => true,
        // x87 FPU ops that never touch EFLAGS
        0xD8, 0xD9, 0xDC, 0xDD, 0xDE => true,
        else => false,
    };
}

fn isIncDec(insn: *const Instruction) bool {
    return (insn.opcode >= 0x40 and insn.opcode <= 0x4F) or
        ((insn.opcode == 0xFE or insn.opcode == 0xFF) and insn.has_modrm and insn.modrm_reg <= 1);
}

fn isImulMulti(insn: *const Instruction) bool {
    return insn.opcode == 0x0FAF or insn.opcode == 0x69 or insn.opcode == 0x6B;
}

pub fn isBlockTerminator(insn: *const Instruction) bool {
    return switch (insn.opcode) {
        0x70...0x7F, 0x0F80...0x0F8F => true, // Jcc
        0xE0...0xE3, 0xE8, 0xE9, 0xEB => true, // LOOPcc, JECXZ, CALL, JMP
        0xC2, 0xC3 => true, // RET
        0xF4, 0xCC, 0xCD, 0xCE, 0xF1 => true, // HLT, INT3, INT, INTO, INT1
        0xFF => insn.has_modrm and (insn.modrm_reg >= 2 and insn.modrm_reg <= 5), // CALL/JMP r/m
        else => false,
    };
}

/// Returns true if this memory operand uses flat DS/SS segment and 32-bit addressing.
inline fn isFlatMem(insn: *const Instruction) bool {
    return !insn.address16 and insn.mem_seg != .fs and insn.mem_seg != .gs;
}

inline fn isBdMem(insn: *const Instruction) bool {
    return isFlatMem(insn) and insn.mem_index == 0xF and insn.mem_base != 0xF;
}

inline fn isAbsMem(insn: *const Instruction) bool {
    return isFlatMem(insn) and insn.mem_index == 0xF and insn.mem_base == 0xF;
}

inline fn isBisdMem(insn: *const Instruction) bool {
    return isFlatMem(insn) and insn.mem_base != 0xF and insn.mem_index != 0xF;
}

inline fn isIsdMem(insn: *const Instruction) bool {
    return isFlatMem(insn) and insn.mem_base == 0xF and insn.mem_index != 0xF;
}

/// Peeks up to 4 instructions at `eip` to check whether execution starting at
/// `eip` unconditionally overwrites all status flags before reading any or
/// terminating/faulting. Sound for cross-block dead-flag elimination.
fn peekTargetKillsFlags(cpu: *const Cpu, start_eip: u32) bool {
    var eip = start_eip;
    for (0..4) |_| {
        const code = cpu.memory.readArray(16, eip) orelse return false;
        const insn = decoder.decode(code);
        if (insn.length == 0) return false;
        if (insnKillsAllFlags(&insn)) return true;
        if (insnReadsFlags(&insn)) return false;
        if (insnPreservesFlags(&insn) or isImulMulti(&insn)) {
            eip +%= insn.length;
            continue;
        }
        return false;
    }
    return false;
}

/// Checks whether a block's entry overwrites all status flags before reading any.
fn blockHeaderKillsFlags(insns: []const DecodedInsn) bool {
    for (insns) |*d| {
        const insn = &d.insn;
        if (insnKillsAllFlags(insn)) return true;
        if (insnReadsFlags(insn)) return false;
        if (insnPreservesFlags(insn) or isImulMulti(insn) or isIncDec(insn)) continue;
        return false;
    }
    return false;
}

/// Backward flag-liveness pass over the decoded basic block.
fn computeFlagLiveness(insns: []DecodedInsn, exit_kills_flags: bool) void {
    var flags_live = !exit_kills_flags;
    var cf_live = !exit_kills_flags;
    var i: usize = insns.len;
    while (i > 0) {
        i -= 1;
        const insn = &insns[i].insn;
        insns[i].flags_live = flags_live;
        insns[i].cf_live = cf_live;

        if (insnKillsAllFlags(insn)) {
            flags_live = false;
            cf_live = false;
        } else if (insn.opcode == 0x10 or insn.opcode == 0x11 or insn.opcode == 0x12 or insn.opcode == 0x13 or
            insn.opcode == 0x14 or insn.opcode == 0x15 or insn.opcode == 0x18 or insn.opcode == 0x19 or
            insn.opcode == 0x1A or insn.opcode == 0x1B or insn.opcode == 0x1C or insn.opcode == 0x1D or
            ((insn.opcode == 0x80 or insn.opcode == 0x81 or insn.opcode == 0x82 or insn.opcode == 0x83) and
                insn.has_modrm and (insn.modrm_reg == 2 or insn.modrm_reg == 3)))
        {
            // ADC / SBB: writes all flags, reads CF.
            flags_live = false;
            cf_live = true;
        } else if (isIncDec(insn)) {
            // INC / DEC: kills ZF/SF/OF/PF/AF, preserves CF.
            flags_live = false;
        } else if (isImulMulti(insn)) {
            // IMUL multi-op: writes CF & OF only.
            cf_live = false;
        } else if (insn.opcode >= 0x70 and insn.opcode <= 0x7F or
            (insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F) or
            (insn.opcode >= 0x0F90 and insn.opcode <= 0x0F9F) or
            (insn.opcode >= 0x0F40 and insn.opcode <= 0x0F4F))
        {
            const cc: u4 = @truncate(insn.opcode);
            switch (cc >> 1) {
                1 => cf_live = true, // B / AE
                3 => { // BE / A
                    cf_live = true;
                    flags_live = true;
                },
                else => flags_live = true,
            }
        } else if (insnPreservesFlags(insn)) {
            // unchanged
        } else {
            // Conservative: fallback / CALL / RET / shifts by CL / etc.
            flags_live = true;
            cf_live = true;
        }
    }
}

/// Checks whether a register-only 32-bit ALU/MOV instruction is a pure 32-bit
/// register op (`op0 == .reg, op_size == .dword`).
fn isReg32(insn: *const Instruction, idx: u1) bool {
    return insn.op_size == .dword and (if (idx == 0) insn.op0_kind else insn.op1_kind) == .reg;
}

/// Returns ALU group (0=ADD,1=OR,2=ADC,3=SBB,4=AND,5=SUB,6=XOR,7=CMP) if `insn`
/// is a standard 32-bit reg-reg ALU op (`r[dst] op= r[src]`).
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

/// Returns ALU group if `insn` is a 32-bit reg-imm ALU op (`r[dst] op= imm`).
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

fn isMovRR32(insn: *const Instruction) bool {
    return (insn.opcode == 0x89 or insn.opcode == 0x8B) and
        insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg;
}

fn isJcc(insn: *const Instruction) ?u4 {
    if ((insn.opcode >= 0x70 and insn.opcode <= 0x7F) or (insn.opcode >= 0x0F80 and insn.opcode <= 0x0F8F)) {
        if (insn.op0_kind == .rel and !insn.operand_size_override) return @truncate(insn.opcode);
    }
    return null;
}

fn isSseLoad128Bd(insn: *const Instruction) bool {
    const ok_op = ((insn.opcode == 0x0F10 or insn.opcode == 0x0F28) and !insn.rep and !insn.repne and !insn.operand_size_override) or
        (insn.opcode == 0x0F6F and (insn.rep or insn.operand_size_override) and !insn.repne);
    return ok_op and insn.op0_kind == .reg and insn.op1_kind == .mem and (isBdMem(insn) or isAbsMem(insn));
}

fn isSseStore128Bd(insn: *const Instruction) bool {
    const ok_op = ((insn.opcode == 0x0F11 or insn.opcode == 0x0F29) and !insn.rep and !insn.repne and !insn.operand_size_override) or
        (insn.opcode == 0x0F7F and (insn.rep or insn.operand_size_override) and !insn.repne);
    return ok_op and insn.op0_kind == .mem and insn.op1_kind == .reg and (isBdMem(insn) or isAbsMem(insn));
}

/// Translates a basic block starting at `start_eip` into `cache` and returns
/// its `first_op` index, or null if `start_eip` is unmapped / zero-length.
pub fn translateBlock(cache: *BlockCache, cpu: *const Cpu, start_eip: u32) ?u16 {
    // Ensure enough room for a worst-case block (~2 ops/insn + links).
    if (cache.op_count > MAX_OPS - 256 or cache.link_count > MAX_LINKS - 64 or
        cache.wblock_count >= MAX_WBLOCKS - 2 or cache.hot_loop_count >= MAX_HOT_LOOPS - 1)
    {
        cache.reset();
    }

    var decoded: [MAX_BLOCK_INSNS]DecodedInsn = undefined;
    var count: usize = 0;
    var cur_eip = start_eip;

    while (count < MAX_BLOCK_INSNS) {
        const code = cpu.memory.readArray(16, cur_eip) orelse break;
        const insn = decoder.decode(code);
        if (insn.length == 0) break;
        const next_eip = cur_eip +% insn.length;
        decoded[count] = .{
            .eip = cur_eip,
            .next_eip = next_eip,
            .insn = insn,
        };
        count += 1;
        cur_eip = next_eip;
        if (isBlockTerminator(&insn)) break;
    }

    if (count == 0) return null;

    var end_eip = cur_eip;
    var code_len = end_eip -% start_eip;
    const insns = decoded[0..count];

    const first_op = cache.op_count;

    // Whole-superblock 10-insn scan loop (`inc rI; cmp rI, lim1; je exit;
    // cmpb [rI+disp], imm8; setne r8_1; cmp rI, lim2; setb r8_2; and r8_2, r8_1;
    // cmp r8_2, 1; jne start_eip`). Extends `end_eip` to cover all 10 insns for SMC.
    if (count == 3 and
        insns[0].insn.opcode >= 0x40 and insns[0].insn.opcode <= 0x47 and insns[0].insn.op_size == .dword and
        regImmAlu32(&insns[1].insn) == @as(?u3, 7) and insns[1].insn.op0_reg == insns[0].insn.op0_reg and
        isJcc(&insns[2].insn) == @as(?u4, 0x4))
    {
        const rI = insns[0].insn.op0_reg;
        const exit_eip = insns[2].next_eip +% insns[2].insn.imm;
        if (exit_eip != start_eip) {
            var ext: [7]DecodedInsn = undefined;
            var ext_eip = insns[2].next_eip;
            var ext_ok = true;
            for (0..7) |k| {
                const c = cpu.memory.readArray(16, ext_eip) orelse {
                    ext_ok = false;
                    break;
                };
                const di = decoder.decode(c);
                if (di.length == 0) {
                    ext_ok = false;
                    break;
                }
                ext[k] = .{ .eip = ext_eip, .next_eip = ext_eip +% di.length, .insn = di };
                ext_eip +%= di.length;
            }
            if (ext_ok and
                ext[0].insn.opcode == 0x80 and ext[0].insn.has_modrm and ext[0].insn.modrm_reg == 7 and
                ext[0].insn.op0_kind == .mem and isBdMem(&ext[0].insn) and ext[0].insn.mem_base == rI and
                ext[1].insn.opcode == 0x0F95 and ext[1].insn.op0_kind == .reg and
                regImmAlu32(&ext[2].insn) == @as(?u3, 7) and ext[2].insn.op0_reg == rI and
                ext[3].insn.opcode == 0x0F92 and ext[3].insn.op0_kind == .reg and
                (ext[4].insn.opcode == 0x20 or ext[4].insn.opcode == 0x22) and
                ext[4].insn.op0_kind == .reg and ext[4].insn.op1_kind == .reg and
                ext[4].insn.op0_reg == ext[3].insn.op0_reg and ext[4].insn.op1_reg == ext[1].insn.op0_reg and
                ext[3].insn.op0_reg != ext[1].insn.op0_reg and
                (ext[1].insn.op0_reg & 3) != rI and (ext[3].insn.op0_reg & 3) != rI and
                ext[5].insn.opcode == 0x80 and ext[5].insn.has_modrm and ext[5].insn.modrm_reg == 7 and
                ext[5].insn.op0_kind == .reg and ext[5].insn.op0_reg == ext[3].insn.op0_reg and ext[5].insn.imm == 1 and
                isJcc(&ext[6].insn) == @as(?u4, 0x5) and (ext[6].next_eip +% ext[6].insn.imm) == start_eip)
            {
                const body_fall = ext[6].next_eip;
                end_eip = body_fall;
                code_len = end_eip -% start_eip;
                const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                _ = cache.emit(.{
                    .tag = .scan_nonzero_loop,
                    .a = rI | (@as(u8, ext[1].insn.op0_reg) << 4),
                    .b = ext[3].insn.op0_reg,
                    .c = @truncate(ext[0].insn.imm),
                    .imm = ext[0].insn.mem_disp,
                }, body_fall);
                _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(insns[1].insn.imm) }, body_fall);
                _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(ext[2].insn.imm) }, body_fall);
                _ = cache.emit(.{ .tag = .halt, .imm = link_idx }, body_fall);
                emitLinkStubs(cache, link_idx, exit_eip, body_fall, body_fall);
                const slot = BlockCache.hashSlot(start_eip);
                if (cache.blocks[slot].eip == EMPTY_EIP) {
                    cache.used_slots[cache.used_slot_count] = slot;
                    cache.used_slot_count += 1;
                }
                const is_ro = cpu.memory.isReadOnlyRange(start_eip, code_len);
                const widx: u16 = if (is_ro) 0xFFFF else blk: {
                    const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
                    break :blk cache.recordWritableBlock(start_eip, end_eip, hashCode(bytes), slot);
                };
                cache.blocks[slot] = .{ .eip = start_eip, .first_op = first_op, .wblock_idx = widx };
                return first_op;
            }
        }
    }

    // Whole-block SSE2 contiguous fill loop:
    // N * `sse_store128 [rB + d0 + 16*k], xmmA`; `add/sub rB, 16*N`; `jne start_eip`
    if (count >= 3 and count <= 34 and isSseStore128Bd(&insns[0].insn) and insns[0].insn.mem_base != 0xF) {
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
                        const fall = d_jcc.next_eip;
                        _ = cache.emit(.{
                            .tag = .sse_fill_loop,
                            .a = xmm_a | (@as(u8, base_r) << 4),
                            .b = @intCast(n_stores),
                            .c = if (grp == 5) 1 else 0,
                            .imm = disp0,
                        }, insns[0].next_eip);
                        _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(step_bytes) }, fall);
                        emitPatchJump(cache, fall, fall);
                        const slot = BlockCache.hashSlot(start_eip);
                        if (cache.blocks[slot].eip == EMPTY_EIP) {
                            cache.used_slots[cache.used_slot_count] = slot;
                            cache.used_slot_count += 1;
                        }
                        const is_ro = cpu.memory.isReadOnlyRange(start_eip, code_len);
                        const widx: u16 = if (is_ro) 0xFFFF else blk: {
                            const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
                            break :blk cache.recordWritableBlock(start_eip, end_eip, hashCode(bytes), slot);
                        };
                        cache.blocks[slot] = .{ .eip = start_eip, .first_op = first_op, .wblock_idx = widx };
                        return first_op;
                    }
                }
            }
        }
    }

    // Whole-block SSE2 contiguous 32B copy loop:
    // M * (`load128 xA,[rB+ds+32k]; load128 xB,[rB+ds+32k+16]; store128 [rB+dd+32k],xA; store128 [rB+dd+32k+16],xB`);
    // `add/sub rB, 32*M`; `jne start_eip`
    if (count >= 6 and (count - 2) % 4 == 0 and isSseLoad128Bd(&insns[0].insn) and insns[0].insn.mem_base != 0xF) {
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
                        const fall = d_jcc.next_eip;
                        _ = cache.emit(.{
                            .tag = .sse_copy_loop,
                            .a = xA | (@as(u8, xB) << 4),
                            .b = base_r | (if (grp == 5) @as(u8, 0x10) else 0),
                            .c = @intCast(m_pairs),
                            .imm = ds0,
                        }, fall);
                        _ = cache.emit(.{ .tag = .halt, .imm = dd0 }, fall);
                        _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(step_bytes) }, fall);
                        emitPatchJump(cache, fall, fall);
                        const slot = BlockCache.hashSlot(start_eip);
                        if (cache.blocks[slot].eip == EMPTY_EIP) {
                            cache.used_slots[cache.used_slot_count] = slot;
                            cache.used_slot_count += 1;
                        }
                        const is_ro = cpu.memory.isReadOnlyRange(start_eip, code_len);
                        const widx: u16 = if (is_ro) 0xFFFF else blk: {
                            const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
                            break :blk cache.recordWritableBlock(start_eip, end_eip, hashCode(bytes), slot);
                        };
                        cache.blocks[slot] = .{ .eip = start_eip, .first_op = first_op, .wblock_idx = widx };
                        return first_op;
                    }
                }
            }
        }
    }

    // Whole-block SSE2 16B/iter byte-sum loop (`movd + punpcklbw + punpcklwd + paddd` x4 + `add rB, 16; jne self`).
    if (count == 18 and isJcc(&insns[17].insn) == @as(?u4, 0x5) and (insns[17].next_eip +% insns[17].insn.imm) == start_eip) {
        const d_step = &insns[16];
        const l0 = &insns[0].insn;
        const l1 = &insns[1].insn;
        const l2 = &insns[8].insn;
        const l3 = &insns[9].insn;
        const is_movd_bd = struct {
            fn ok(ins: *const Instruction) bool {
                return ins.operand_size_override and !ins.rep and !ins.repne and ins.opcode == 0x0F6E and
                    ins.op0_kind == .reg and ins.op1_kind == .mem and isBdMem(ins);
            }
        }.ok;
        const is_sse66_rr = struct {
            fn ok(ins: *const Instruction, opc: u16) bool {
                return ins.operand_size_override and !ins.rep and !ins.repne and ins.opcode == opc and
                    ins.op0_kind == .reg and ins.op1_kind == .reg;
            }
        }.ok;
        if (is_movd_bd(l0) and is_movd_bd(l1) and is_movd_bd(l2) and is_movd_bd(l3) and
            regImmAlu32(&d_step.insn) == @as(?u3, 0) and d_step.insn.imm == 16 and
            d_step.insn.op0_reg == l0.mem_base and
            l1.mem_base == l0.mem_base and l2.mem_base == l0.mem_base and l3.mem_base == l0.mem_base and
            l1.mem_disp == l0.mem_disp +% 4 and l2.mem_disp == l0.mem_disp +% 8 and l3.mem_disp == l0.mem_disp +% 12 and
            is_sse66_rr(&insns[2].insn, 0x0F60) and is_sse66_rr(&insns[3].insn, 0x0F61) and is_sse66_rr(&insns[4].insn, 0x0FFE) and
            is_sse66_rr(&insns[5].insn, 0x0F60) and is_sse66_rr(&insns[6].insn, 0x0F61) and is_sse66_rr(&insns[7].insn, 0x0FFE) and
            is_sse66_rr(&insns[10].insn, 0x0F60) and is_sse66_rr(&insns[11].insn, 0x0F61) and is_sse66_rr(&insns[12].insn, 0x0FFE) and
            is_sse66_rr(&insns[13].insn, 0x0F60) and is_sse66_rr(&insns[14].insn, 0x0F61) and is_sse66_rr(&insns[15].insn, 0x0FFE))
        {
            const tmp0 = l0.op0_reg;
            const tmp1 = l1.op0_reg;
            const acc0 = l2.op0_reg;
            const acc1 = l3.op0_reg;
            const zreg = insns[2].insn.op1_reg;
            if (tmp0 != tmp1 and acc0 != acc1 and tmp0 != acc0 and tmp0 != acc1 and tmp1 != acc0 and tmp1 != acc1 and
                zreg != tmp0 and zreg != tmp1 and zreg != acc0 and zreg != acc1 and
                insns[2].insn.op0_reg == tmp0 and insns[3].insn.op0_reg == tmp0 and insns[3].insn.op1_reg == zreg and
                insns[4].insn.op0_reg == tmp0 and insns[4].insn.op1_reg == acc0 and
                insns[5].insn.op0_reg == tmp1 and insns[5].insn.op1_reg == zreg and
                insns[6].insn.op0_reg == tmp1 and insns[6].insn.op1_reg == zreg and
                insns[7].insn.op0_reg == tmp1 and insns[7].insn.op1_reg == acc1 and
                insns[10].insn.op0_reg == acc0 and insns[10].insn.op1_reg == zreg and
                insns[11].insn.op0_reg == acc0 and insns[11].insn.op1_reg == zreg and
                insns[12].insn.op0_reg == acc0 and insns[12].insn.op1_reg == tmp0 and
                insns[13].insn.op0_reg == acc1 and insns[13].insn.op1_reg == zreg and
                insns[14].insn.op0_reg == acc1 and insns[14].insn.op1_reg == zreg and
                insns[15].insn.op0_reg == acc1 and insns[15].insn.op1_reg == tmp1)
            {
                const fall = insns[17].next_eip;
                const base_r: u3 = @intCast(l0.mem_base);
                _ = cache.emit(.{
                    .tag = .sse_sum_u8_loop,
                    .a = base_r | (@as(u8, acc0) << 4),
                    .b = acc1 | (@as(u8, tmp0) << 4),
                    .c = tmp1,
                    .imm = l0.mem_disp,
                }, fall);
                emitPatchJump(cache, fall, fall);
                const slot = BlockCache.hashSlot(start_eip);
                if (cache.blocks[slot].eip == EMPTY_EIP) {
                    cache.used_slots[cache.used_slot_count] = slot;
                    cache.used_slot_count += 1;
                }
                const is_ro = cpu.memory.isReadOnlyRange(start_eip, code_len);
                const widx: u16 = if (is_ro) 0xFFFF else blk: {
                    const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
                    break :blk cache.recordWritableBlock(start_eip, end_eip, hashCode(bytes), slot);
                };
                cache.blocks[slot] = .{ .eip = start_eip, .first_op = first_op, .wblock_idx = widx };
                return first_op;
            }
        }
    }

    // Check if the block ends with a conditional self-loop back to `start_eip`
    // whose entry overwrites all status flags before reading any.
    const last = &insns[count - 1];
    const ends_with_self_jcc = blk: {
        if (isJcc(&last.insn) != null) {
            const target = last.next_eip +% last.insn.imm;
            if (target == start_eip) break :blk true;
        }
        break :blk false;
    };
    const header_kills = if (ends_with_self_jcc) blockHeaderKillsFlags(insns) else false;
    // Cross-block exit flag kill: if block ends in CALL rel32 or JMP rel whose
    // target immediately kills all flags, flags are dead on exit!
    const exit_kills_flags = blk: {
        if ((last.insn.opcode == 0xE8 or last.insn.opcode == 0xE9 or last.insn.opcode == 0xEB) and
            last.insn.op0_kind == .rel and !last.insn.operand_size_override)
        {
            const target = last.next_eip +% last.insn.imm;
            if (peekTargetKillsFlags(cpu, target)) break :blk true;
        }
        break :blk false;
    };
    computeFlagLiveness(insns, exit_kills_flags);

    // Track which guest GPR currently mirrors the host-register accumulator `acc`.
    var acc_reg: ?u3 = null;

    var idx: usize = 0;
    while (idx < count) {
        const d = &insns[idx];
        const insn = &d.insn;
        const eip_off: u32 = d.next_eip;
        const rem = count - idx;

        // === 1. FUSED TERMINATOR SUPERINSTRUCTIONS (last 2-5 instructions of block) ===

        // Whole-block 5-insn tight `strcpy` loop:
        // `mov [rBd+rI+d1], rLo; movzx/mov rLo, byte [(rBs+)rI+d2]; inc/add rI,1; test rLo, rLo; jne start_eip`
        if (idx == 0 and rem == 5) {
            const d1 = &insns[1];
            const d2 = &insns[2];
            const d3 = &insns[3];
            const d4 = &insns[4];
            const dst_ok = insn.opcode == 0x88 and insn.op0_kind == .mem and insn.op1_kind == .reg and insn.op1_reg < 4 and
                isBisdMem(insn) and insn.mem_scale == 0;
            const src_is_movzx = d1.insn.opcode == 0x0FB6 and !d1.insn.operand_size_override and d1.insn.op0_kind == .reg;
            const src_is_mov8 = d1.insn.opcode == 0x8A and d1.insn.op0_kind == .reg;
            const src_mem_ok = d1.insn.op1_kind == .mem and d1.insn.mem_scale == 0 and
                ((isBisdMem(&d1.insn) and d1.insn.mem_index == insn.mem_index) or
                    (isIsdMem(&d1.insn) and d1.insn.mem_index == insn.mem_index) or
                    (isBdMem(&d1.insn) and d1.insn.mem_base == insn.mem_index));
            const inc_ok = (d2.insn.opcode >= 0x40 and d2.insn.opcode <= 0x47 and d2.insn.op_size == .dword and d2.insn.op0_reg == insn.mem_index) or
                (regImmAlu32(&d2.insn) == @as(?u3, 0) and d2.insn.op0_reg == insn.mem_index and d2.insn.imm == 1);
            if (isJcc(&d4.insn) == @as(?u4, 0x5) and (d4.next_eip +% d4.insn.imm) == start_eip and
                dst_ok and (src_is_movzx or src_is_mov8) and src_mem_ok and
                d1.insn.op0_reg == insn.op1_reg and inc_ok and
                d2.insn.op0_reg != insn.mem_base and d2.insn.op0_reg != insn.op1_reg and
                d3.insn.opcode == 0x84 and d3.insn.op0_kind == .reg and d3.insn.op1_kind == .reg and
                d3.insn.op0_reg == insn.op1_reg and d3.insn.op1_reg == insn.op1_reg)
            {
                const src_base: u8 = if (isBisdMem(&d1.insn)) @intCast(d1.insn.mem_base) else 0xF;
                if (src_base == 0xF or src_base != insn.mem_index) {
                    const fall = d4.next_eip;
                    const base_reg: u8 = @intCast(insn.mem_base);
                    const idx_reg: u8 = @intCast(insn.mem_index);
                    _ = cache.emit(.{
                        .tag = .strcpy_bisd_loop,
                        .a = base_reg | (idx_reg << 4),
                        .b = insn.op1_reg | (if (src_is_mov8) @as(u8, 0x80) else 0),
                        .c = src_base,
                        .imm = insn.mem_disp,
                    }, d.next_eip);
                    _ = cache.emit(.{ .tag = .halt, .imm = d1.insn.mem_disp }, fall);
                    emitPatchJump(cache, fall, fall);
                    idx += 5;
                    break;
                }
            }
        }

        // Whole-block 4-insn tight stride-fill loop:
        // `mov byte [rA+disp], imm8; add rA, rB; cmp rA, lim; jb start_eip`
        if (idx == 0 and rem == 4) {
            const d1 = &insns[1];
            const d2 = &insns[2];
            const d3 = &insns[3];
            if (isJcc(&d3.insn) == @as(?u4, 0x2) and (d3.next_eip +% d3.insn.imm) == start_eip and
                insn.opcode == 0xC6 and insn.has_modrm and insn.modrm_reg == 0 and
                insn.op0_kind == .mem and isBdMem(insn) and
                regRegAlu32(&d1.insn) == @as(?u3, 0) and d1.insn.op0_reg == insn.mem_base and d1.insn.op1_reg != insn.mem_base and
                regImmAlu32(&d2.insn) == @as(?u3, 7) and d2.insn.op0_reg == insn.mem_base)
            {
                const fall = d3.next_eip;
                const idx_reg: u8 = @intCast(insn.mem_base);
                _ = cache.emit(.{
                    .tag = .store8_add_cmp_jb_loop,
                    .a = idx_reg | (@as(u8, d1.insn.op1_reg) << 4),
                    .b = @truncate(insn.imm),
                    .imm = insn.mem_disp,
                }, d.next_eip);
                _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(d2.insn.imm) }, fall);
                emitPatchJump(cache, fall, fall);
                idx += 4;
                break;
            }
        }

        // 3-insn self-loop / cross-block patterns:
        // (a) `add rA, rB; cmp rA, imm; jcc target` (e.g., Sieve inner loop!)
        // (b) `inc rA; cmp rA, imm; jcc target` (e.g., counted for-loop!)
        // (c) `dec rA; mov rD, rS; jnz target` (hoisted mov across dec!)
        // (d) `inc rB; test r8, r8; jne self` (string copy loop!)
        // (e) `cmp byte [base+idx+disp], 0; lea idx, [idx+1]; jne self` (strlen loop!)
        if (rem == 3) {
            const d1 = &insns[idx + 1];
            const d2 = &insns[idx + 2];
            if (isJcc(&d2.insn)) |cc| {
                const target = d2.next_eip +% d2.insn.imm;
                const fall = d2.next_eip;
                const last_off: u32 = d2.next_eip;

                // (a) `add rA, rB; cmp rA, imm32; jcc self`
                if (target == start_eip and regRegAlu32(insn) == @as(?u3, 0) and
                    regImmAlu32(&d1.insn) == @as(?u3, 7) and d1.insn.op0_reg == insn.op0_reg)
                {
                    const back = cache.op_count - first_op;
                    if (back < 128) {
                        const kills_bit: u8 = if (header_kills) 0x80 else 0;
                        if (cc == 0x2) {
                            _ = cache.emit(.{
                                .tag = .add_rr_cmp_ri_jb_loop,
                                .a = insn.op0_reg,
                                .b = insn.op1_reg,
                                .c = @as(u8, @intCast(back)) | kills_bit,
                                .imm = @bitCast(d1.insn.imm),
                            }, last_off);
                        } else {
                            _ = cache.emit(.{
                                .tag = .add_rr_cmp_ri_jcc_loop,
                                .a = insn.op0_reg,
                                .b = insn.op1_reg | (@as(u8, cc) << 4),
                                .c = @as(u8, @intCast(back)) | kills_bit,
                                .imm = @bitCast(d1.insn.imm),
                            }, last_off);
                        }
                        emitPatchJump(cache, fall, last_off);
                        idx += 3;
                        break;
                    }
                }

                // (b) `inc rA; cmp rA, imm32; jcc target`
                if (insn.opcode >= 0x40 and insn.opcode <= 0x47 and insn.op_size == .dword and
                    regImmAlu32(&d1.insn) == @as(?u3, 7) and d1.insn.op0_reg == insn.op0_reg)
                {
                    if (target == start_eip) {
                        const back = cache.op_count - first_op;
                        if (back < 128) {
                            const kills_bit: u8 = if (header_kills) 0x80 else 0;
                            const tag: Tag = switch (cc) {
                                0x2 => .inc_cmp_ri_jb_loop,
                                0x5 => .inc_cmp_ri_jne_loop,
                                else => .inc_cmp_ri_jcc_loop,
                            };
                            _ = cache.emit(.{
                                .tag = tag,
                                .a = insn.op0_reg,
                                .b = cc,
                                .c = @as(u8, @intCast(back)) | kills_bit,
                                .imm = @bitCast(d1.insn.imm),
                            }, last_off);
                            emitPatchJump(cache, fall, last_off);
                            idx += 3;
                            break;
                        }
                    } else {
                        const taken_kills = peekTargetKillsFlags(cpu, target);
                        const fall_kills = peekTargetKillsFlags(cpu, fall);
                        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                        const tag: Tag, const is_spec: bool = switch (cc) {
                            0x4 => .{ .inc_cmp_ri_je_link, true },
                            0x5 => .{ .inc_cmp_ri_jne_link, true },
                            else => .{ .inc_cmp_ri_jcc_link, false },
                        };
                        const flags_bits: u8 = if (is_spec)
                            (if (fall_kills) @as(u8, 0x08) else 0) | (if (taken_kills) @as(u8, 0x10) else 0)
                        else
                            (@as(u8, cc) << 4);
                        _ = cache.emit(.{
                            .tag = tag,
                            .a = insn.op0_reg | flags_bits,
                            .b = @truncate(link_idx),
                            .c = @truncate(link_idx >> 8),
                            .imm = @bitCast(d1.insn.imm),
                        }, last_off);
                        emitLinkStubs(cache, link_idx, target, fall, last_off);
                        idx += 3;
                        break;
                    }
                }

                // (b2) `add rA, imm32; dec rB; jnz self` (when rA != rB: eliminates CF-live flag write on add!)
                if (target == start_eip and cc == 0x5 and
                    regImmAlu32(insn) == @as(?u3, 0) and
                    d1.insn.opcode >= 0x48 and d1.insn.opcode <= 0x4F and d1.insn.op_size == .dword and
                    insn.op0_reg != d1.insn.op0_reg)
                {
                    const back = cache.op_count - first_op;
                    if (back < 128) {
                        const kills_bit: u8 = if (header_kills) 0x80 else 0;
                        _ = cache.emit(.{
                            .tag = .add_ri_dec_jnz_loop,
                            .a = insn.op0_reg,
                            .b = d1.insn.op0_reg,
                            .c = @as(u8, @intCast(back)) | kills_bit,
                            .imm = @bitCast(insn.imm),
                        }, last_off);
                        emitPatchJump(cache, fall, last_off);
                        idx += 3;
                        break;
                    }
                }

                // (c) `dec rC; mov rA, rB; jnz self` (e.g., `cpubench_fixed` run_alu!)
                if (target == start_eip and cc == 0x5 and
                    insn.opcode >= 0x48 and insn.opcode <= 0x4F and insn.op_size == .dword and
                    isMovRR32(&d1.insn) and d1.insn.op0_reg != insn.op0_reg and d1.insn.op1_reg != insn.op0_reg)
                {
                    const back = cache.op_count - first_op;
                    if (back < 128) {
                        const kills_bit: u8 = if (header_kills) 0x80 else 0;
                        _ = cache.emit(.{
                            .tag = .mov_dec_jnz_loop,
                            .a = d1.insn.op0_reg,
                            .b = d1.insn.op1_reg | (@as(u8, insn.op0_reg) << 4),
                            .c = @as(u8, @intCast(back)) | kills_bit,
                        }, last_off);
                        emitPatchJump(cache, fall, last_off);
                        idx += 3;
                        break;
                    }
                }

                // (d) `inc rB; test r8, r8; jne self` (e.g., `run_strings`!)
                if (target == start_eip and cc == 0x5 and
                    insn.opcode >= 0x40 and insn.opcode <= 0x47 and insn.op_size == .dword and
                    d1.insn.opcode == 0x84 and d1.insn.op0_kind == .reg and d1.insn.op1_kind == .reg and
                    d1.insn.op0_reg == d1.insn.op1_reg and (d1.insn.op0_reg & 3) != insn.op0_reg)
                {
                    const back = cache.op_count - first_op;
                    if (back < 128) {
                        const kills_bit: u8 = if (header_kills) 0x80 else 0;
                        _ = cache.emit(.{
                            .tag = .inc_test8_r_jnz_loop,
                            .a = d1.insn.op0_reg,
                            .b = insn.op0_reg,
                            .c = @as(u8, @intCast(back)) | kills_bit,
                        }, last_off);
                        emitPatchJump(cache, fall, last_off);
                        idx += 3;
                        break;
                    }
                }

                // (e) `cmp byte [base+idx+disp], 0; lea idx, [idx+1]; jne self` (strlen loop!)
                if (target == start_eip and cc == 0x5 and
                    insn.opcode == 0x80 and insn.has_modrm and insn.modrm_reg == 7 and
                    insn.op0_kind == .mem and isBisdMem(insn) and insn.mem_scale == 0 and insn.imm == 0 and
                    d1.insn.opcode == 0x8D and d1.insn.op_size == .dword and d1.insn.op0_kind == .reg and
                    d1.insn.op1_kind == .mem and isBdMem(&d1.insn) and
                    d1.insn.op0_reg == d1.insn.mem_base and d1.insn.mem_disp == 1 and
                    d1.insn.op0_reg == insn.mem_index and insn.mem_base != insn.mem_index)
                {
                    const back = cache.op_count - first_op;
                    if (back < 128) {
                        const kills_bit: u8 = if (header_kills) 0x80 else 0;
                        _ = cache.emit(.{
                            .tag = .cmp_m8_bisd_z_inc_jnz_loop,
                            .a = @intCast(insn.mem_base),
                            .b = @intCast(insn.mem_index),
                            .c = @as(u8, @intCast(back)) | kills_bit,
                            .imm = insn.mem_disp,
                        }, last_off);
                        emitPatchJump(cache, fall, last_off);
                        idx += 3;
                        break;
                    }
                }

                // (f) `and r8A, r8B; cmp r8A, imm8; je/jne target` (e.g., Sieve outer loop!)
                if ((cc == 0x4 or cc == 0x5) and target != start_eip and
                    (insn.opcode == 0x20 or insn.opcode == 0x22) and insn.op0_kind == .reg and insn.op1_kind == .reg and
                    d1.insn.opcode == 0x80 and d1.insn.has_modrm and d1.insn.modrm_reg == 7 and
                    d1.insn.op0_kind == .reg and d1.insn.op0_reg == insn.op0_reg)
                {
                    const taken_kills = peekTargetKillsFlags(cpu, target);
                    const fall_kills = peekTargetKillsFlags(cpu, fall);
                    const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                    const kill_bits: u8 = (if (fall_kills) @as(u8, 0x40) else 0) | (if (taken_kills) @as(u8, 0x80) else 0);
                    _ = cache.emit(.{
                        .tag = if (cc == 0x4) .and8_cmp_ri_je_link else .and8_cmp_ri_jne_link,
                        .a = insn.op0_reg | (@as(u8, insn.op1_reg) << 3) | kill_bits,
                        .b = @truncate(d1.insn.imm),
                        .imm = link_idx,
                    }, last_off);
                    emitLinkStubs(cache, link_idx, target, fall, last_off);
                    idx += 3;
                    break;
                }
            } else if (insn.opcode >= 0x58 and insn.opcode <= 0x5F and insn.op_size == .dword and
                d1.insn.opcode >= 0x58 and d1.insn.opcode <= 0x5F and d1.insn.op_size == .dword and
                d2.insn.opcode == 0xC3 and d2.insn.op_size == .dword)
            {
                const last_off: u32 = d2.next_eip;
                _ = cache.emit(.{
                    .tag = .pop2_ret,
                    .a = insn.op0_reg,
                    .b = d1.insn.op0_reg,
                }, last_off);
                idx += 3;
                break;
            }
        }

        // 2-insn terminator patterns:
        if (rem == 2) {
            const d1 = &insns[idx + 1];
            const last_off: u32 = d1.next_eip;

            // `pop rA; ret`
            if (insn.opcode >= 0x58 and insn.opcode <= 0x5F and insn.op_size == .dword and
                d1.insn.opcode == 0xC3 and d1.insn.op_size == .dword)
            {
                _ = cache.emit(.{ .tag = .pop_ret, .a = insn.op0_reg }, last_off);
                idx += 2;
                break;
            }

            if (isJcc(&d1.insn)) |cc| {
                const target = d1.next_eip +% d1.insn.imm;
                const fall = d1.next_eip;

                // `dec rA; jnz target`
                if (cc == 0x5 and insn.opcode >= 0x48 and insn.opcode <= 0x4F and insn.op_size == .dword) {
                    if (target == start_eip) {
                        const back = cache.op_count - first_op;
                        if (back < 128) {
                            const kills_bit: u8 = if (header_kills) 0x80 else 0;
                            _ = cache.emit(.{
                                .tag = .dec_jnz_loop,
                                .a = insn.op0_reg,
                                .c = @as(u8, @intCast(back)) | kills_bit,
                            }, last_off);
                            emitPatchJump(cache, fall, last_off);
                            idx += 2;
                            break;
                        }
                    } else {
                        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                        _ = cache.emit(.{
                            .tag = .dec_jnz_link,
                            .a = insn.op0_reg,
                            .imm = link_idx,
                        }, last_off);
                        emitLinkStubs(cache, link_idx, target, fall, last_off);
                        idx += 2;
                        break;
                    }
                }

                // `inc rA; jnz self`
                if (target == start_eip and cc == 0x5 and insn.opcode >= 0x40 and insn.opcode <= 0x47 and insn.op_size == .dword) {
                    const back = cache.op_count - first_op;
                    if (back < 128) {
                        const kills_bit: u8 = if (header_kills) 0x80 else 0;
                        _ = cache.emit(.{
                            .tag = .inc_jnz_loop,
                            .a = insn.op0_reg,
                            .c = @as(u8, @intCast(back)) | kills_bit,
                        }, last_off);
                        emitPatchJump(cache, fall, last_off);
                        idx += 2;
                        break;
                    }
                }

                // `add/sub rA, imm32; jnz self`
                if (target == start_eip and cc == 0x5) {
                    if (regImmAlu32(insn)) |grp| {
                        if (grp == 0 or grp == 5) {
                            const back = cache.op_count - first_op;
                            if (back < 128) {
                                const kills_bit: u8 = if (header_kills) 0x80 else 0;
                                _ = cache.emit(.{
                                    .tag = .add_ri_jnz_loop,
                                    .a = insn.op0_reg,
                                    .b = if (grp == 5) 1 else 0,
                                    .c = @as(u8, @intCast(back)) | kills_bit,
                                    .imm = @bitCast(if (grp == 5) 0 -% insn.imm else insn.imm),
                                }, last_off);
                                emitPatchJump(cache, fall, last_off);
                                idx += 2;
                                break;
                            }
                        }
                    }
                }

                // `cmp rA, imm32; jcc target`
                if (regImmAlu32(insn) == @as(?u3, 7)) {
                    if (target == start_eip) {
                        const back = cache.op_count - first_op;
                        if (back < 128) {
                            const kills_bit: u8 = if (header_kills) 0x80 else 0;
                            const tag: Tag = switch (cc) {
                                0x2 => .cmp_ri_jb_loop,
                                0x5 => .cmp_ri_jne_loop,
                                0xC => .cmp_ri_jl_loop,
                                else => .cmp_ri_jcc_loop,
                            };
                            _ = cache.emit(.{
                                .tag = tag,
                                .a = insn.op0_reg,
                                .b = cc,
                                .c = @as(u8, @intCast(back)) | kills_bit,
                                .imm = @bitCast(insn.imm),
                            }, last_off);
                            emitPatchJump(cache, fall, last_off);
                            idx += 2;
                            break;
                        }
                    } else {
                        const taken_kills = peekTargetKillsFlags(cpu, target);
                        const fall_kills = peekTargetKillsFlags(cpu, fall);
                        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                        const tag: Tag, const is_spec: bool = switch (cc) {
                            0x2 => .{ .cmp_ri_jb_link, true },
                            0x3 => .{ .cmp_ri_jae_link, true },
                            0x4 => .{ .cmp_ri_je_link, true },
                            0x5 => .{ .cmp_ri_jne_link, true },
                            0xC => .{ .cmp_ri_jl_link, true },
                            0xD => .{ .cmp_ri_jge_link, true },
                            else => .{ .cmp_ri_jcc_link, false },
                        };
                        const flags_bits: u8 = if (is_spec)
                            (if (fall_kills) @as(u8, 0x08) else 0) | (if (taken_kills) @as(u8, 0x10) else 0)
                        else
                            (@as(u8, cc) << 4);
                        _ = cache.emit(.{
                            .tag = tag,
                            .a = insn.op0_reg | flags_bits,
                            .b = @truncate(link_idx),
                            .c = @truncate(link_idx >> 8),
                            .imm = @bitCast(insn.imm),
                        }, last_off);
                        emitLinkStubs(cache, link_idx, target, fall, last_off);
                        idx += 2;
                        break;
                    }
                }

                // `cmp rA, rB; jcc target`
                if (regRegAlu32(insn) == @as(?u3, 7)) {
                    if (target == start_eip) {
                        const back = cache.op_count - first_op;
                        if (back < 128) {
                            const kills_bit: u8 = if (header_kills) 0x80 else 0;
                            _ = cache.emit(.{
                                .tag = .cmp_rr_jcc_loop,
                                .a = insn.op0_reg,
                                .b = insn.op1_reg | (@as(u8, cc) << 4),
                                .c = @as(u8, @intCast(back)) | kills_bit,
                            }, last_off);
                            emitPatchJump(cache, fall, last_off);
                            idx += 2;
                            break;
                        }
                    } else {
                        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                        _ = cache.emit(.{
                            .tag = .cmp_rr_jcc_link,
                            .a = insn.op0_reg | (@as(u8, cc) << 4),
                            .b = insn.op1_reg,
                            .imm = link_idx,
                        }, last_off);
                        emitLinkStubs(cache, link_idx, target, fall, last_off);
                        idx += 2;
                        break;
                    }
                }

                // `test rA, rB; jcc target` (32-bit)
                if (insn.opcode == 0x85 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
                    const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                    _ = cache.emit(.{
                        .tag = .test_rr_jcc_link,
                        .a = insn.op0_reg | (@as(u8, cc) << 4),
                        .b = insn.op1_reg,
                        .imm = link_idx,
                    }, last_off);
                    emitLinkStubs(cache, link_idx, target, fall, last_off);
                    idx += 2;
                    break;
                }

                // `cmp r8, imm8; je/jne target`
                if ((cc == 0x4 or cc == 0x5) and target != start_eip and
                    insn.opcode == 0x80 and insn.has_modrm and insn.modrm_reg == 7 and insn.op0_kind == .reg)
                {
                    const taken_kills = peekTargetKillsFlags(cpu, target);
                    const fall_kills = peekTargetKillsFlags(cpu, fall);
                    const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                    const kill_bits: u8 = (if (fall_kills) @as(u8, 0x08) else 0) | (if (taken_kills) @as(u8, 0x10) else 0);
                    _ = cache.emit(.{
                        .tag = if (cc == 0x4) .cmp8_ri_je_link else .cmp8_ri_jne_link,
                        .a = insn.op0_reg | kill_bits,
                        .b = @truncate(insn.imm),
                        .imm = link_idx,
                    }, last_off);
                    emitLinkStubs(cache, link_idx, target, fall, last_off);
                    idx += 2;
                    break;
                }

                // `test r8, r8; jcc target` (8-bit)
                if (insn.opcode == 0x84 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
                    if (target == start_eip and cc == 0x5 and insn.op0_reg == insn.op1_reg) {
                        const back = cache.op_count - first_op;
                        if (back < 128) {
                            const kills_bit: u8 = if (header_kills) 0x80 else 0;
                            _ = cache.emit(.{
                                .tag = .test8_r_jnz_loop,
                                .a = insn.op0_reg,
                                .c = @as(u8, @intCast(back)) | kills_bit,
                            }, last_off);
                            emitPatchJump(cache, fall, last_off);
                            idx += 2;
                            break;
                        }
                    } else {
                        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
                        _ = cache.emit(.{
                            .tag = .test8_rr_jcc_link,
                            .a = insn.op0_reg | (@as(u8, cc) << 4),
                            .b = insn.op1_reg,
                            .imm = link_idx,
                        }, last_off);
                        emitLinkStubs(cache, link_idx, target, fall, last_off);
                        idx += 2;
                        break;
                    }
                }
            }
        }

        // === 2. GENERAL-PURPOSE 2..4-INSN PEEPHOLE SUPERINSTRUCTIONS ===
        // 4-insn SSE2 32-byte copy:
        // `load128 xA, [rB+d1]; load128 xB, [rB+d1+16]; store128 [rB+d2], xA; store128 [rB+d2+16], xB`
        if (rem >= 4 and isSseLoad128Bd(insn)) {
            const insn1 = &insns[idx + 1].insn;
            const insn2 = &insns[idx + 2].insn;
            const insn3 = &insns[idx + 3].insn;
            if (isSseLoad128Bd(insn1) and isSseStore128Bd(insn2) and isSseStore128Bd(insn3) and
                insn.op0_reg != insn1.op0_reg and
                insn.mem_base == insn1.mem_base and insn.mem_base == insn2.mem_base and insn.mem_base == insn3.mem_base and
                insn2.op1_reg == insn.op0_reg and insn3.op1_reg == insn1.op0_reg and
                insn1.mem_disp == insn.mem_disp +% 16 and insn3.mem_disp == insn2.mem_disp +% 16)
            {
                const quad_off = insns[idx + 3].next_eip;
                _ = cache.emit(.{
                    .tag = .sse_copy256_bd,
                    .a = insn.op0_reg | (@as(u8, insn1.op0_reg) << 4),
                    .b = insn.mem_base,
                    .imm = insn.mem_disp,
                }, quad_off);
                _ = cache.emit(.{ .tag = .halt, .imm = insn2.mem_disp }, quad_off);
                idx += 4;
                continue;
            }
        }

        if (rem >= 2) {
            const d1 = &insns[idx + 1];
            const insn1 = &d1.insn;
            const pair_off: u32 = d1.next_eip;

            // 2-insn SSE2 32-byte store: `store128 [rB+d], xA; store128 [rB+d+16], xA`
            if (isSseStore128Bd(insn) and isSseStore128Bd(insn1) and
                insn.op1_reg == insn1.op1_reg and insn.mem_base == insn1.mem_base and
                insn1.mem_disp == insn.mem_disp +% 16)
            {
                _ = cache.emit(.{
                    .tag = .sse_store256_bd,
                    .a = insn.op1_reg,
                    .b = insn.mem_base,
                    .imm = insn.mem_disp,
                }, pair_off);
                idx += 2;
                continue;
            }

            // `push rA; push rB`
            if (insn.opcode >= 0x50 and insn.opcode <= 0x57 and insn.op_size == .dword and
                insn1.opcode >= 0x50 and insn1.opcode <= 0x57 and insn1.op_size == .dword)
            {
                _ = cache.emit(.{ .tag = .push2_rr, .a = insn.op0_reg, .b = insn1.op0_reg }, pair_off);
                idx += 2;
                continue;
            }

            // `pop rA; pop rB`
            if (insn.opcode >= 0x58 and insn.opcode <= 0x5F and insn.op_size == .dword and
                insn1.opcode >= 0x58 and insn1.opcode <= 0x5F and insn1.op_size == .dword)
            {
                _ = cache.emit(.{ .tag = .pop2_rr, .a = insn.op0_reg, .b = insn1.op0_reg }, pair_off);
                acc_reg = null;
                idx += 2;
                continue;
            }

            // Flagless 2-op ALU fusions:
            if (!d1.flags_live and !d1.cf_live) {
                // `cmp byte [base+disp], imm8; sete/setne r8` (when flags dead after setcc!)
                if (insn.opcode == 0x80 and insn.has_modrm and insn.modrm_reg == 7 and
                    insn.op0_kind == .mem and isBdMem(insn) and
                    (insn1.opcode == 0x0F94 or insn1.opcode == 0x0F95) and insn1.op0_kind == .reg)
                {
                    _ = cache.emit(.{
                        .tag = if (insn1.opcode == 0x0F95) .cmp_m8_bd_i_setne else .cmp_m8_bd_i_sete,
                        .a = @intCast(insn.mem_base),
                        .b = @truncate(insn.imm),
                        .c = insn1.op0_reg,
                        .imm = insn.mem_disp,
                    }, pair_off);
                    if (acc_reg != null and acc_reg.? == (insn1.op0_reg & 3)) acc_reg = null;
                    idx += 2;
                    continue;
                }

                // `cmp r32, imm32; setcc r8` (when flags dead after setcc!)
                if (regImmAlu32(insn) == @as(?u3, 7) and
                    insn1.opcode >= 0x0F90 and insn1.opcode <= 0x0F9F and insn1.op0_kind == .reg)
                {
                    const cc: u4 = @truncate(insn1.opcode);
                    _ = cache.emit(.{
                        .tag = if (cc == 0x2) .cmp_ri_setb else .cmp_ri_setcc,
                        .a = insn.op0_reg,
                        .b = insn1.op0_reg,
                        .c = cc,
                        .imm = @bitCast(insn.imm),
                    }, pair_off);
                    if (acc_reg != null and acc_reg.? == (insn1.op0_reg & 3)) acc_reg = null;
                    idx += 2;
                    continue;
                }

                // `imul rD, rS1; add rD, rS2` -> `imul_add_rr_nf`
                if (insn.opcode == 0x0FAF and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg and
                    regRegAlu32(insn1) == @as(?u3, 0) and insn1.op0_reg == insn.op0_reg)
                {
                    _ = cache.emit(.{ .tag = .imul_add_rr_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = insn1.op1_reg }, pair_off);
                    acc_reg = insn.op0_reg;
                    idx += 2;
                    continue;
                }

                // `add rD, rS1; xor rD, rS2` -> `add_xor_rr_nf`
                if (regRegAlu32(insn) == @as(?u3, 0) and regRegAlu32(insn1) == @as(?u3, 6) and insn1.op0_reg == insn.op0_reg) {
                    _ = cache.emit(.{ .tag = .add_xor_rr_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = insn1.op1_reg }, pair_off);
                    acc_reg = insn.op0_reg;
                    idx += 2;
                    continue;
                }

                // `sub rD, rS; add rD, imm32` -> `sub_add_ri_nf` (or `sub_r_acc_add_i`!)
                if (regRegAlu32(insn) == @as(?u3, 5) and regImmAlu32(insn1) == @as(?u3, 0) and insn1.op0_reg == insn.op0_reg) {
                    if (acc_reg != null and acc_reg.? == insn.op1_reg and insn.op0_reg != insn.op1_reg) {
                        _ = cache.emit(.{ .tag = .sub_r_acc_add_i, .a = insn.op0_reg, .imm = @bitCast(insn1.imm) }, pair_off);
                    } else {
                        _ = cache.emit(.{ .tag = .sub_add_ri_nf, .a = insn.op0_reg, .b = insn.op1_reg, .imm = @bitCast(insn1.imm) }, pair_off);
                    }
                    acc_reg = insn.op0_reg;
                    idx += 2;
                    continue;
                }

                // `mov rD, rS; shr/sar/shl rD, imm`
                if (isMovRR32(insn) and (insn1.opcode == 0xC1 or insn1.opcode == 0xD1) and
                    insn1.op_size == .dword and insn1.op0_kind == .reg and insn1.op0_reg == insn.op0_reg and
                    insn1.has_modrm and (insn1.modrm_reg == 4 or insn1.modrm_reg == 5 or insn1.modrm_reg == 7))
                {
                    const cnt: u5 = @truncate(insn1.imm);
                    if (acc_reg != null and acc_reg.? == insn.op1_reg) {
                        const tag: Tag = switch (insn1.modrm_reg) {
                            4 => .shl_acc_i_nf,
                            5 => .shr_acc_i_nf,
                            else => .sar_acc_i_nf,
                        };
                        _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .c = cnt }, pair_off);
                    } else {
                        const tag: Tag = switch (insn1.modrm_reg) {
                            4 => .mov_shl_ri_nf,
                            5 => .mov_shr_ri_nf,
                            else => .mov_sar_ri_nf,
                        };
                        _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .b = insn.op1_reg, .c = cnt }, pair_off);
                    }
                    acc_reg = insn.op0_reg;
                    idx += 2;
                    continue;
                }

                // `mov rD, rS; xor/sub rD, r2`
                if (isMovRR32(insn)) {
                    if (regRegAlu32(insn1)) |grp| {
                        if ((grp == 6 or grp == 5) and insn1.op0_reg == insn.op0_reg and insn1.op1_reg != insn.op0_reg) {
                            if (grp == 6 and acc_reg != null and acc_reg.? == insn.op1_reg) {
                                _ = cache.emit(.{ .tag = .xor_acc_r_nf, .a = insn.op0_reg, .b = insn1.op1_reg }, pair_off);
                            } else {
                                _ = cache.emit(.{
                                    .tag = if (grp == 6) .mov_xor_rr_nf else .mov_sub_rr_nf,
                                    .a = insn.op0_reg,
                                    .b = insn.op1_reg,
                                    .c = insn1.op1_reg,
                                }, pair_off);
                            }
                            acc_reg = insn.op0_reg;
                            idx += 2;
                            continue;
                        }
                    }
                    // `mov rD, rS; dec rC` (e.g., `mov ebx, eax; dec eax` in fib30!)
                    if (insn1.opcode >= 0x48 and insn1.opcode <= 0x4F and insn1.op_size == .dword and insn1.op0_reg != insn.op0_reg) {
                        _ = cache.emit(.{ .tag = .mov_dec_r_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = insn1.op0_reg }, pair_off);
                        acc_reg = null;
                        idx += 2;
                        continue;
                    }
                }

                // `lea rD, [rB + rI + disp]; shr/sar rD, 1`
                if (insn.opcode == 0x8D and insn.op_size == .dword and insn.op0_kind == .reg and
                    insn.op1_kind == .mem and isBisdMem(insn) and insn.mem_scale == 0 and
                    insn1.opcode == 0xD1 and insn1.op_size == .dword and insn1.op0_kind == .reg and
                    insn1.op0_reg == insn.op0_reg and insn1.has_modrm and (insn1.modrm_reg == 5 or insn1.modrm_reg == 7))
                {
                    const base: u3 = @intCast(insn.mem_base);
                    const index: u3 = @intCast(insn.mem_index);
                    const is_sar = insn1.modrm_reg == 7;
                    if (acc_reg != null and (acc_reg.? == base or acc_reg.? == index)) {
                        const other = if (acc_reg.? == base) index else base;
                        _ = cache.emit(.{
                            .tag = if (is_sar) .lea_r_acc_d_sar1 else .lea_r_acc_d_shr1,
                            .a = insn.op0_reg,
                            .b = other,
                            .imm = insn.mem_disp,
                        }, pair_off);
                    } else {
                        _ = cache.emit(.{
                            .tag = if (is_sar) .lea_bisd_sar1 else .lea_bisd_shr1,
                            .a = insn.op0_reg,
                            .b = base,
                            .c = index,
                            .imm = insn.mem_disp,
                        }, pair_off);
                    }
                    acc_reg = insn.op0_reg;
                    idx += 2;
                    continue;
                }
            }
        }

        // === 3. SINGLE-INSTRUCTION TRANSLATION ===
        acc_reg = emitSingleInsn(cache, d, start_eip, eip_off, acc_reg);
        idx += 1;
    }

    // If the block didn't end with a terminator (hit MAX_BLOCK_INSNS or read boundary),
    // emit a chained jump to `end_eip`.
    if (!isBlockTerminator(&insns[count - 1].insn)) {
        emitPatchJump(cache, end_eip, end_eip);
    } else if (ends_with_self_jcc and cache.hot_loop_count < MAX_HOT_LOOPS and cache.op_count >= first_op + 3) {
        // Promote eligible self-loop blocks (body <= 16 ops) to the zero-BTB-mispredict
        // 16-slot unrolled hot-loop engine (`hot_alu_loop` / `hot_mem_loop`).
        const patch_idx = cache.op_count - 1;
        const term_idx = cache.op_count - 2;
        const patch_op = cache.ops[patch_idx];
        const term_op = cache.ops[term_idx];
        const body_len = term_idx - first_op;
        if (patch_op.tag == .patch_link and patch_op.a == 0xFF and
            hot_loop.isHotLoopTerminator(term_op) and
            (term_op.c & 0x7F) == body_len and
            body_len >= 1 and body_len <= MAX_HOT_LOOP_OPS)
        {
            var all_alu = true;
            var all_mem = true;
            for (cache.ops[first_op..term_idx]) |bop| {
                if (!hot_loop.isHotAluOp(bop.tag)) all_alu = false;
                if (!hot_loop.isHotMemOp(bop.tag)) {
                    all_mem = false;
                    break;
                }
            }
            if (all_alu or all_mem) {
                const hidx = cache.hot_loop_count;
                var hblk: ir.HotLoopBlock = .{ .term = term_op, .body_len = @intCast(body_len) };
                for (cache.ops[first_op..term_idx], 0..) |bop, bi| {
                    hblk.ops[bi] = bop;
                }
                cache.hot_loops[hidx] = hblk;
                cache.hot_loop_count = hidx + 1;
                const fall_eip: u32 = @bitCast(patch_op.imm);
                const next_eip_val = cache.op_next_eip[term_idx];
                cache.op_count = first_op;
                _ = cache.emit(.{
                    .tag = if (all_alu) .hot_alu_loop else .hot_mem_loop,
                    .imm = @intCast(hidx),
                }, next_eip_val);
                emitPatchJump(cache, fall_eip, next_eip_val);
            }
        }
    }

    // Insert into block hash table.
    const slot = BlockCache.hashSlot(start_eip);
    if (cache.blocks[slot].eip == EMPTY_EIP) {
        cache.used_slots[cache.used_slot_count] = slot;
        cache.used_slot_count += 1;
    }
    const is_ro = cpu.memory.isReadOnlyRange(start_eip, code_len);
    const widx: u16 = if (is_ro) 0xFFFF else blk: {
        const bytes = cpu.memory.readSlice(start_eip, code_len) orelse &.{};
        break :blk cache.recordWritableBlock(start_eip, end_eip, hashCode(bytes), slot);
    };
    cache.blocks[slot] = .{
        .eip = start_eip,
        .first_op = first_op,
        .wblock_idx = widx,
    };
    return first_op;
}

fn emitPatchJump(cache: *BlockCache, target_eip: u32, next_eip: u32) void {
    const self_op = cache.op_count;
    _ = cache.emit(.{
        .tag = .patch_link,
        .a = 0xFF, // mode 0xFF: patch `ops[self_op]` in-place to `.jump_abs`
        .b = @truncate(self_op),
        .c = @truncate(self_op >> 8),
        .imm = @bitCast(target_eip),
    }, next_eip);
}

fn emitLinkStubs(cache: *BlockCache, link_idx: u16, target_eip: u32, fall_eip: u32, next_eip: u32) void {
    const taken_stub = cache.emit(.{
        .tag = .patch_link,
        .a = 0, // patch low u16 (taken) of links[link_idx]
        .b = @truncate(link_idx),
        .c = @truncate(link_idx >> 8),
        .imm = @bitCast(target_eip),
    }, next_eip);
    const fall_stub = cache.emit(.{
        .tag = .patch_link,
        .a = 1, // patch high u16 (fall) of links[link_idx]
        .b = @truncate(link_idx),
        .c = @truncate(link_idx >> 8),
        .imm = @bitCast(fall_eip),
    }, next_eip);
    cache.links[link_idx] = @as(u32, taken_stub) | (@as(u32, fall_stub) << 16);
}

fn emitSingleInsn(cache: *BlockCache, d: *const DecodedInsn, start_eip: u32, eip_off: u32, acc_in: ?u3) ?u3 {
    _ = start_eip;
    const insn = &d.insn;
    const need_flags = d.flags_live or d.cf_live;

    // NOP / multi-byte NOP
    if (insn.opcode == 0x90 or (insn.opcode >= 0x0F18 and insn.opcode <= 0x0F1F)) return acc_in;

    // HLT
    if (insn.opcode == 0xF4) {
        _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(d.next_eip) }, eip_off);
        return null;
    }

    // INT 0xFE (WASM/macOS thunk)
    if (insn.opcode == 0xCD and insn.imm == 0xFE) {
        _ = cache.emit(.{ .tag = .int_fe, .imm = @bitCast(d.next_eip) }, eip_off);
        return null;
    }

    // JMP rel8 / rel32
    if ((insn.opcode == 0xEB or insn.opcode == 0xE9) and insn.op0_kind == .rel and !insn.operand_size_override) {
        emitPatchJump(cache, d.next_eip +% insn.imm, eip_off);
        return null;
    }

    // Jcc rel8 / rel32
    if (isJcc(insn)) |cc| {
        const target = d.next_eip +% insn.imm;
        const fall = d.next_eip;
        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
        _ = cache.emit(.{ .tag = .jcc_link, .a = cc, .imm = link_idx }, eip_off);
        emitLinkStubs(cache, link_idx, target, fall, eip_off);
        return null;
    }

    // CALL rel32
    if (insn.opcode == 0xE8 and insn.op0_kind == .rel and insn.op_size == .dword) {
        const target = d.next_eip +% insn.imm;
        const ret_eip = d.next_eip;
        const link_idx = cache.allocLink(UNLINKED_OP, UNLINKED_OP);
        _ = cache.emit(.{ .tag = .call_link, .b = @truncate(link_idx), .c = @truncate(link_idx >> 8), .imm = @bitCast(ret_eip) }, eip_off);
        emitLinkStubs(cache, link_idx, target, ret_eip, eip_off);
        return null;
    }

    // RET / RET imm16 (32-bit)
    if ((insn.opcode == 0xC3 or insn.opcode == 0xC2) and insn.op_size == .dword) {
        _ = cache.emit(.{ .tag = .ret, .imm = if (insn.opcode == 0xC2) @bitCast(insn.imm) else 0 }, eip_off);
        return null;
    }

    // Group 5 (FF): CALL/JMP/PUSH/INC/DEC (32-bit)
    if (insn.opcode == 0xFF and insn.has_modrm and insn.op_size == .dword) {
        switch (insn.modrm_reg) {
            2 => { // CALL r/m32
                if (insn.op0_kind == .reg) {
                    _ = cache.emit(.{ .tag = .call_reg, .a = insn.op0_reg, .imm = @bitCast(d.next_eip) }, eip_off);
                    return null;
                }
                if (insn.op0_kind == .mem and isAbsMem(insn)) {
                    _ = cache.emit(.{ .tag = .call_mem_abs, .imm = insn.mem_disp }, eip_off);
                    // Store ret_eip in following dummy word? Better: put next_eip in a second op slot.
                    // Wait: call_mem_abs needs BOTH mem_disp AND ret_eip! Store ret_eip in next op's imm!
                    _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(d.next_eip) }, eip_off);
                    return null;
                }
                if (insn.op0_kind == .mem and isBdMem(insn)) {
                    _ = cache.emit(.{ .tag = .call_mem_bd, .a = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                    _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(d.next_eip) }, eip_off);
                    return null;
                }
            },
            4 => { // JMP r/m32
                if (insn.op0_kind == .reg) {
                    _ = cache.emit(.{ .tag = .jmp_reg, .a = insn.op0_reg }, eip_off);
                    return null;
                }
                if (insn.op0_kind == .mem and isAbsMem(insn)) {
                    _ = cache.emit(.{ .tag = .jmp_mem_abs, .imm = insn.mem_disp }, eip_off);
                    return null;
                }
                if (insn.op0_kind == .mem and isBdMem(insn)) {
                    _ = cache.emit(.{ .tag = .jmp_mem_bd, .a = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                    return null;
                }
            },
            else => {},
        }
    }

    // PUSH / POP / LEAVE (32-bit)
    if (insn.op_size == .dword) {
        if (insn.opcode >= 0x50 and insn.opcode <= 0x57) {
            _ = cache.emit(.{ .tag = .push_r, .a = insn.op0_reg }, eip_off);
            return acc_in;
        }
        if (insn.opcode == 0x68 or insn.opcode == 0x6A) {
            _ = cache.emit(.{ .tag = .push_i, .imm = @bitCast(insn.imm) }, eip_off);
            return acc_in;
        }
        if (insn.opcode >= 0x58 and insn.opcode <= 0x5F) {
            _ = cache.emit(.{ .tag = .pop_r, .a = insn.op0_reg }, eip_off);
            return if (acc_in != null and acc_in.? == insn.op0_reg) null else acc_in;
        }
        if (insn.opcode == 0xC9) {
            _ = cache.emit(.{ .tag = .leave }, eip_off);
            return null;
        }
    }

    // MOV reg, imm32 (B8-BF) and MOV reg8, imm8 (B0-B7)
    if (insn.opcode >= 0xB8 and insn.opcode <= 0xBF and insn.op_size == .dword) {
        _ = cache.emit(.{ .tag = .mov_ri, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
        return insn.op0_reg;
    }
    if (insn.opcode >= 0xB0 and insn.opcode <= 0xB7) {
        _ = cache.emit(.{ .tag = .mov8_ri, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
        return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
    }

    // MOV r/m32, imm32 (C7 /0)
    if (insn.opcode == 0xC7 and insn.op_size == .dword and insn.has_modrm and insn.modrm_reg == 0) {
        if (insn.op0_kind == .reg) {
            _ = cache.emit(.{ .tag = .mov_ri, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
            return insn.op0_reg;
        }
        if (insn.op0_kind == .mem and isBdMem(insn)) {
            if (insn.imm == 0) {
                _ = cache.emit(.{ .tag = .store32_bd_zero, .a = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            const signed: i32 = @bitCast(insn.imm);
            if (signed >= -128 and signed <= 127) {
                _ = cache.emit(.{ .tag = .store32_bd_i8, .a = @intCast(insn.mem_base), .b = @bitCast(@as(i8, @intCast(signed))), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            _ = cache.emit(.{ .tag = .store32_bd_imm32, .a = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
            _ = cache.emit(.{ .tag = .halt, .imm = @bitCast(insn.imm) }, eip_off);
            return acc_in;
        }
    }
    // MOV word [base+disp], imm16 (66 C7 /0)
    if (insn.opcode == 0xC7 and insn.op_size == .word and insn.has_modrm and insn.modrm_reg == 0 and
        insn.op0_kind == .mem and isBdMem(insn))
    {
        _ = cache.emit(.{
            .tag = .store16_bd_imm16,
            .a = @intCast(insn.mem_base),
            .b = @truncate(insn.imm),
            .c = @truncate(insn.imm >> 8),
            .imm = insn.mem_disp,
        }, eip_off);
        return acc_in;
    }

    // MOV r/m8, imm8 (C6 /0)
    if (insn.opcode == 0xC6 and insn.has_modrm and insn.modrm_reg == 0) {
        if (insn.op0_kind == .reg) {
            _ = cache.emit(.{ .tag = .mov8_ri, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
            return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
        }
        if (insn.op0_kind == .mem and isBdMem(insn)) {
            _ = cache.emit(.{ .tag = .store8_bd_imm8, .a = @intCast(insn.mem_base), .b = @truncate(insn.imm), .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
        if (insn.op0_kind == .mem and isAbsMem(insn)) {
            _ = cache.emit(.{ .tag = .store8_bd_imm8, .a = 0xF, .b = @truncate(insn.imm), .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
        if (insn.op0_kind == .mem and isBisdMem(insn) and insn.mem_scale == 0) {
            _ = cache.emit(.{ .tag = .store8_bisd_imm8, .a = @intCast(insn.mem_base), .b = @truncate(insn.imm), .c = @intCast(insn.mem_index), .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
    }

    // MOV r32, r32 / MOV r32, mem32 / MOV mem32, r32 (89, 8B, A1, A3)
    if ((insn.opcode == 0x89 or insn.opcode == 0x8B) and insn.op_size == .dword) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .mov_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
            return insn.op0_reg;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (isBdMem(insn)) {
                _ = cache.emit(.{ .tag = .load32_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                return insn.op0_reg;
            }
            if (isAbsMem(insn)) {
                _ = cache.emit(.{ .tag = .load32_abs, .a = insn.op0_reg, .imm = insn.mem_disp }, eip_off);
                return insn.op0_reg;
            }
            if (isBisdMem(insn)) {
                _ = cache.emit(.{ .tag = .load32_bisd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                return insn.op0_reg;
            }
            if (isIsdMem(insn)) {
                _ = cache.emit(.{ .tag = .load32_isd, .a = insn.op0_reg, .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                return insn.op0_reg;
            }
            if (!insn.address16 and insn.mem_seg == .fs and insn.mem_base == 0xF and insn.mem_index == 0xF) {
                _ = cache.emit(.{ .tag = .load32_fs, .a = insn.op0_reg, .imm = insn.mem_disp }, eip_off);
                return insn.op0_reg;
            }
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (isBdMem(insn)) {
                _ = cache.emit(.{ .tag = .store32_bd, .a = @intCast(insn.mem_base), .b = insn.op1_reg, .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            if (isAbsMem(insn)) {
                _ = cache.emit(.{ .tag = .store32_abs, .a = insn.op1_reg, .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            if (isBisdMem(insn)) {
                _ = cache.emit(.{ .tag = .store32_bisd, .a = insn.op1_reg, .b = @intCast(insn.mem_base), .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            if (isIsdMem(insn)) {
                _ = cache.emit(.{ .tag = .store32_isd, .a = insn.op1_reg, .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
        }
    }
    // MOV 16-bit (66 89 / 66 8B / 66 B8..BF)
    if (insn.op_size == .word and insn.operand_size_override) {
        if (insn.opcode >= 0xB8 and insn.opcode <= 0xBF) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .c = @backingInt(fp_ops.AluExtSub.mov16_ri), .imm = @bitCast(insn.imm) }, eip_off);
            return if (acc_in != null and acc_in.? == insn.op0_reg) null else acc_in;
        }
        if ((insn.opcode == 0x89 or insn.opcode == 0x8B)) {
            if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
                _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.AluExtSub.mov16_rr) }, eip_off);
                return if (acc_in != null and acc_in.? == insn.op0_reg) null else acc_in;
            }
            if (insn.op0_kind == .reg and insn.op1_kind == .mem and isFlatMem(insn)) {
                const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op0_reg | (@as(u8, @backingInt(fp_ops.MemExtSub.load16)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
                return if (acc_in != null and acc_in.? == insn.op0_reg) null else acc_in;
            }
            if (insn.op0_kind == .mem and insn.op1_kind == .reg and isFlatMem(insn)) {
                const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op1_reg | (@as(u8, @backingInt(fp_ops.MemExtSub.store16)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
        }
    }
    if (insn.opcode == 0xA1 and insn.op_size == .dword and insn.op0_kind == .mem and isAbsMem(insn)) {
        _ = cache.emit(.{ .tag = .load32_abs, .a = 0, .imm = insn.mem_disp }, eip_off);
        return 0;
    }
    if (insn.opcode == 0xA3 and insn.op_size == .dword and insn.op1_kind == .mem and isAbsMem(insn)) {
        _ = cache.emit(.{ .tag = .store32_abs, .a = 0, .imm = insn.mem_disp }, eip_off);
        return acc_in;
    }

    // MOV 8-bit (88, 8A)
    if (insn.opcode == 0x88 or insn.opcode == 0x8A) {
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .mov8_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
            return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .mem) {
            if (isBdMem(insn)) {
                _ = cache.emit(.{ .tag = .load8_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
            }
            if (isBisdMem(insn)) {
                _ = cache.emit(.{ .tag = .load8_bisd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
            }
        }
        if (insn.op0_kind == .mem and insn.op1_kind == .reg) {
            if (isBdMem(insn)) {
                _ = cache.emit(.{
                    .tag = if (insn.op1_reg < 4) .store8_bd_lo else .store8_bd,
                    .a = @intCast(insn.mem_base),
                    .b = insn.op1_reg,
                    .imm = insn.mem_disp,
                }, eip_off);
                return acc_in;
            }
            if (isAbsMem(insn)) {
                _ = cache.emit(.{ .tag = .store8_abs, .a = insn.op1_reg, .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            if (isBisdMem(insn)) {
                _ = cache.emit(.{
                    .tag = if (insn.op1_reg < 4) .store8_bisd_lo else .store8_bisd,
                    .a = insn.op1_reg,
                    .b = @intCast(insn.mem_base),
                    .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4),
                    .imm = insn.mem_disp,
                }, eip_off);
                return acc_in;
            }
        }
    }

    // MOVZX / MOVSX (0F B6, 0F B7, 0F BE, 0F BF) -> 32-bit destination
    if (!insn.operand_size_override and (insn.opcode == 0x0FB6 or insn.opcode == 0x0FB7 or insn.opcode == 0x0FBE or insn.opcode == 0x0FBF) and insn.op0_kind == .reg) {
        if (insn.op1_kind == .reg) {
            const tag: Tag = switch (insn.opcode) {
                0x0FB6 => .movzx8_rr,
                0x0FB7 => .movzx16_rr,
                0x0FBE => .movsx8_rr,
                else => .movsx16_rr,
            };
            _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
            return insn.op0_reg;
        }
        if (insn.op1_kind == .mem) {
            if (insn.opcode == 0x0FB6) {
                if (isBdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load8z_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isAbsMem(insn)) {
                    _ = cache.emit(.{ .tag = .load8z_abs, .a = insn.op0_reg, .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isBisdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load8z_bisd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isIsdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load8z_isd, .a = insn.op0_reg, .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
            } else if (insn.opcode == 0x0FBE) {
                if (isBdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load8s_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isBisdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load8s_bisd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isFlatMem(insn)) {
                    const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                    _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op0_reg | (@as(u8, @backingInt(fp_ops.MemExtSub.load8s)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
                    return null;
                }
            } else if (insn.opcode == 0x0FB7) {
                if (isBdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load16z_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isBisdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load16z_bisd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isIsdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load16z_isd, .a = insn.op0_reg, .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
            } else if (insn.opcode == 0x0FBF) {
                if (isBdMem(insn)) {
                    _ = cache.emit(.{ .tag = .load16s_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
                    return insn.op0_reg;
                }
                if (isFlatMem(insn)) {
                    const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                    _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op0_reg | (@as(u8, @backingInt(fp_ops.MemExtSub.load16s)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
                    return null;
                }
            }
        }
    }

    // LEA r32, [mem]
    if (insn.opcode == 0x8D and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and isFlatMem(insn)) {
        if (isBdMem(insn)) {
            _ = cache.emit(.{ .tag = .lea_bd, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
            return insn.op0_reg;
        }
        if (isBisdMem(insn)) {
            const base: u3 = @intCast(insn.mem_base);
            const index: u3 = @intCast(insn.mem_index);
            if (insn.mem_scale == 0 and acc_in != null and (acc_in.? == base or acc_in.? == index)) {
                const other = if (acc_in.? == base) index else base;
                _ = cache.emit(.{ .tag = .lea_r_acc_d, .a = insn.op0_reg, .b = other, .imm = insn.mem_disp }, eip_off);
            } else {
                _ = cache.emit(.{ .tag = .lea_bisd, .a = insn.op0_reg, .b = base, .c = @as(u8, index) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
            }
            return insn.op0_reg;
        }
        if (isIsdMem(insn)) {
            _ = cache.emit(.{ .tag = .lea_isd, .a = insn.op0_reg, .c = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4), .imm = insn.mem_disp }, eip_off);
            return insn.op0_reg;
        }
    }

    // 32-bit reg-reg ALU (ADD, OR, ADC, SBB, AND, SUB, XOR, CMP)
    if (regRegAlu32(insn)) |grp| {
        if (!need_flags and grp != 2 and grp != 3 and grp != 7) {
            // Check accumulator forwarding when `src == acc_in` and `dst != src`!
            if (acc_in != null and acc_in.? == insn.op1_reg and insn.op0_reg != insn.op1_reg) {
                const tag: Tag = switch (grp) {
                    0 => .add_r_acc_nf,
                    1 => .or_r_acc_nf,
                    4 => .and_r_acc_nf,
                    5 => .sub_r_acc_nf,
                    6 => .xor_r_acc_nf,
                    else => unreachable,
                };
                _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg }, eip_off);
                return insn.op0_reg;
            }
            const tag: Tag = switch (grp) {
                0 => .add_rr_nf,
                1 => .or_rr_nf,
                4 => .and_rr_nf,
                5 => .sub_rr_nf,
                6 => .xor_rr_nf,
                else => unreachable,
            };
            _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
            return insn.op0_reg;
        }
        const tag: Tag = switch (grp) {
            0 => .add_rr_f,
            1 => .or_rr_f,
            2 => .adc_rr_f,
            3 => .sbb_rr_f,
            4 => .and_rr_f,
            5 => .sub_rr_f,
            6 => .xor_rr_f,
            7 => .cmp_rr_f,
        };
        _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return if (grp == 7) acc_in else insn.op0_reg;
    }

    // 32-bit reg-imm ALU (ADD, OR, ADC, SBB, AND, SUB, XOR, CMP)
    if (regImmAlu32(insn)) |grp| {
        if (!need_flags and grp != 2 and grp != 3 and grp != 7) {
            const tag: Tag, const imm: u32 = switch (grp) {
                0 => .{ .add_ri_nf, insn.imm },
                1 => .{ .or_ri_nf, insn.imm },
                4 => .{ .and_ri_nf, insn.imm },
                5 => .{ .add_ri_nf, 0 -% insn.imm },
                6 => .{ .xor_ri_nf, insn.imm },
                else => unreachable,
            };
            _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .imm = @bitCast(imm) }, eip_off);
            return insn.op0_reg;
        }
        const tag: Tag = switch (grp) {
            0 => .add_ri_f,
            1 => .or_ri_f,
            2 => .adc_ri_f,
            3 => .sbb_ri_f,
            4 => .and_ri_f,
            5 => .sub_ri_f,
            6 => .xor_ri_f,
            7 => .cmp_ri_f,
        };
        _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
        return if (grp == 7) acc_in else insn.op0_reg;
    }

    // 32-bit ALU reg, [base+disp] (03 ADD, 2B SUB, 33 XOR, 3B CMP)
    if (insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and isBdMem(insn)) {
        if (insn.opcode == 0x03) {
            _ = cache.emit(.{ .tag = if (need_flags) .add_r_m32_f else .add_r_m32_nf, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
            return insn.op0_reg;
        }
        if (insn.opcode == 0x2B) {
            _ = cache.emit(.{ .tag = if (need_flags) .sub_r_m32_f else .sub_r_m32_nf, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
            return insn.op0_reg;
        }
        if (insn.opcode == 0x33 and !need_flags) {
            _ = cache.emit(.{ .tag = .xor_r_m32_nf, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
            return insn.op0_reg;
        }
        if (insn.opcode == 0x3B) {
            _ = cache.emit(.{ .tag = .cmp_r_m32_f, .a = insn.op0_reg, .b = @intCast(insn.mem_base), .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
    }

    // 8-bit ALU / CMP / TEST (reg & mem)
    if (insn.opcode == 0x80 and insn.has_modrm) {
        if (insn.modrm_reg == 7) { // CMP r/m8, imm8
            if (insn.op0_kind == .reg) {
                _ = cache.emit(.{ .tag = .cmp8_ri_f, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
                return acc_in;
            }
            if (insn.op0_kind == .mem and isBdMem(insn)) {
                _ = cache.emit(.{ .tag = .cmp_m8_bd_i_f, .a = @intCast(insn.mem_base), .b = @truncate(insn.imm), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
            if (insn.op0_kind == .mem and isBisdMem(insn) and insn.mem_scale == 0) {
                _ = cache.emit(.{ .tag = .cmp_m8_bisd_i_f, .a = @intCast(insn.mem_base), .b = @truncate(insn.imm), .c = @intCast(insn.mem_index), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
        }
        if (insn.modrm_reg == 1 and insn.op0_kind == .reg and !need_flags) { // OR r8, imm8
            _ = cache.emit(.{ .tag = .or8_ri_nf, .a = insn.op0_reg, .b = @truncate(insn.imm) }, eip_off);
            return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
        }
    }
    if ((insn.opcode == 0x20 or insn.opcode == 0x22) and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = if (need_flags) .and8_rr_f else .and8_rr_nf, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
    }
    if ((insn.opcode == 0x08 or insn.opcode == 0x0A) and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = .or8_rr_f, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
    }
    if ((insn.opcode == 0x30 or insn.opcode == 0x32) and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = .xor8_rr_f, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
    }

    // TEST (84, 85, A8, A9, F6/0, F7/0)
    if (insn.opcode == 0x85 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = .test_rr_f, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return acc_in;
    }
    if (insn.opcode == 0x84 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = .test8_rr_f, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return acc_in;
    }
    if ((insn.opcode == 0xA9 or (insn.opcode == 0xF7 and insn.has_modrm and insn.modrm_reg <= 1)) and
        insn.op_size == .dword and insn.op0_kind == .reg)
    {
        _ = cache.emit(.{ .tag = .test_ri_f, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
        return acc_in;
    }
    if ((insn.opcode == 0xA8 or (insn.opcode == 0xF6 and insn.has_modrm and insn.modrm_reg <= 1)) and insn.op0_kind == .reg) {
        _ = cache.emit(.{ .tag = .test8_ri_f, .a = insn.op0_reg, .imm = @bitCast(insn.imm) }, eip_off);
        return acc_in;
    }

    // INC / DEC reg32 (40-4F)
    if (insn.opcode >= 0x40 and insn.opcode <= 0x47 and insn.op_size == .dword) {
        const tag: Tag = if (!d.flags_live) .inc_r_nf else if (!d.cf_live) .inc_r_nocf else .inc_r_f;
        _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg }, eip_off);
        return insn.op0_reg;
    }
    if (insn.opcode >= 0x48 and insn.opcode <= 0x4F and insn.op_size == .dword) {
        const tag: Tag = if (!d.flags_live) .dec_r_nf else if (!d.cf_live) .dec_r_nocf else .dec_r_f;
        _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg }, eip_off);
        return insn.op0_reg;
    }

    // IMUL r32, r32 (0F AF) and IMUL r32, r32, imm (69, 6B) when flags are dead
    if (!need_flags and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        if (insn.opcode == 0x0FAF) {
            if (acc_in != null and acc_in.? == insn.op1_reg and insn.op0_reg != insn.op1_reg) {
                _ = cache.emit(.{ .tag = .imul_r_acc_nf, .a = insn.op0_reg }, eip_off);
            } else {
                _ = cache.emit(.{ .tag = .imul_rr_nf, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
            }
            return insn.op0_reg;
        }
        if (insn.opcode == 0x69 or insn.opcode == 0x6B) {
            _ = cache.emit(.{ .tag = .imul_rri_nf, .a = insn.op0_reg, .b = insn.op1_reg, .imm = @bitCast(insn.imm) }, eip_off);
            return insn.op0_reg;
        }
    }

    // Shifts on r32 (C1, D1, D3: SHL /4,6; SHR /5; SAR /7)
    if ((insn.opcode == 0xC1 or insn.opcode == 0xD1 or insn.opcode == 0xD3) and
        insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm and insn.modrm_reg >= 4)
    {
        if (insn.opcode == 0xD3) {
            if (!need_flags) {
                const tag: Tag = switch (insn.modrm_reg) {
                    5 => .shr_rcl_nf,
                    7 => .sar_rcl_nf,
                    else => .shl_rcl_nf,
                };
                _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg }, eip_off);
                return insn.op0_reg;
            }
        } else {
            const cnt: u5 = @truncate(insn.imm);
            if (cnt == 0) return acc_in;
            if (!need_flags) {
                if (acc_in != null and acc_in.? == insn.op0_reg) {
                    const tag: Tag = switch (insn.modrm_reg) {
                        5 => .shr_acc_i_nf,
                        7 => .sar_acc_i_nf,
                        else => .shl_acc_i_nf,
                    };
                    _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .c = cnt }, eip_off);
                } else {
                    const tag: Tag = switch (insn.modrm_reg) {
                        5 => .shr_ri_nf,
                        7 => .sar_ri_nf,
                        else => .shl_ri_nf,
                    };
                    _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .imm = cnt }, eip_off);
                }
                return insn.op0_reg;
            }
            const tag: Tag = switch (insn.modrm_reg) {
                5 => .shr_ri_f,
                7 => .sar_ri_f,
                else => .shl_ri_f,
            };
            _ = cache.emit(.{ .tag = tag, .a = insn.op0_reg, .imm = cnt }, eip_off);
            return insn.op0_reg;
        }
    }

    // NOT r32 / NEG r32 (F7 /2, /3)
    if (insn.opcode == 0xF7 and insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm) {
        if (insn.modrm_reg == 2) {
            _ = cache.emit(.{ .tag = .not_r, .a = insn.op0_reg }, eip_off);
            return insn.op0_reg;
        }
        if (insn.modrm_reg == 3 and !need_flags) {
            _ = cache.emit(.{ .tag = .neg_r_nf, .a = insn.op0_reg }, eip_off);
            return insn.op0_reg;
        }
    }

    // CDQ (99, 32-bit)
    if (insn.opcode == 0x99 and insn.op_size == .dword) {
        _ = cache.emit(.{ .tag = .cdq }, eip_off);
        return if (acc_in != null and acc_in.? == 2) null else acc_in;
    }

    // XCHG r32, r32 (87, 91-97)
    if (insn.opcode >= 0x91 and insn.opcode <= 0x97 and insn.op_size == .dword) {
        _ = cache.emit(.{ .tag = .xchg_rr, .a = 0, .b = insn.op0_reg }, eip_off);
        return null;
    }
    if (insn.opcode == 0x87 and insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = .xchg_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
        return null;
    }

    // SETcc r8 (0F 90-9F)
    if (insn.opcode >= 0x0F90 and insn.opcode <= 0x0F9F and insn.op0_kind == .reg) {
        _ = cache.emit(.{ .tag = .setcc_r, .a = insn.op0_reg, .b = @truncate(insn.opcode) }, eip_off);
        return if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) null else acc_in;
    }

    // CMOVcc r32, r32 (0F 40-4F)
    if (insn.opcode >= 0x0F40 and insn.opcode <= 0x0F4F and !insn.operand_size_override and insn.op0_kind == .reg and insn.op1_kind == .reg) {
        _ = cache.emit(.{ .tag = .cmovcc_rr, .a = insn.op0_reg, .b = insn.op1_reg, .c = @truncate(insn.opcode) }, eip_off);
        return if (acc_in != null and acc_in.? == insn.op0_reg) null else acc_in;
    }

    // Hot SSE2 ops (compiler auto-vectorization!)
    // MOVUPS / MOVAPS / MOVDQU / MOVDQA load/store 128-bit
    if (isSseLoad128Bd(insn)) {
        _ = cache.emit(.{ .tag = .sse_load128_bd, .a = insn.op0_reg, .b = insn.mem_base, .imm = insn.mem_disp }, eip_off);
        return acc_in;
    }
    if (isSseStore128Bd(insn)) {
        _ = cache.emit(.{ .tag = .sse_store128_bd, .a = insn.op1_reg, .b = insn.mem_base, .imm = insn.mem_disp }, eip_off);
        return acc_in;
    }
    // MOVSD / MOVQ 64-bit load/store (`F2 0F 10/11`, `F3 0F 7E`, `66 0F D6`)
    if (((insn.opcode == 0x0F10 and insn.repne and !insn.rep and !insn.operand_size_override) or
        (insn.opcode == 0x0F7E and insn.rep and !insn.repne and !insn.operand_size_override)) and
        insn.op0_kind == .reg and insn.op1_kind == .mem and (isBdMem(insn) or isAbsMem(insn)))
    {
        _ = cache.emit(.{ .tag = .sse_load64_bd, .a = insn.op0_reg, .b = insn.mem_base, .imm = insn.mem_disp }, eip_off);
        return acc_in;
    }
    if (((insn.opcode == 0x0F11 and insn.repne and !insn.rep and !insn.operand_size_override) or
        (insn.opcode == 0x0FD6 and insn.operand_size_override and !insn.rep and !insn.repne)) and
        insn.op0_kind == .mem and insn.op1_kind == .reg and (isBdMem(insn) or isAbsMem(insn)))
    {
        _ = cache.emit(.{ .tag = .sse_store64_bd, .a = insn.op1_reg, .b = insn.mem_base, .imm = insn.mem_disp }, eip_off);
        return acc_in;
    }
    if (insn.operand_size_override and !insn.rep and !insn.repne) {
        if (insn.opcode == 0x0F6E and insn.op0_kind == .reg and insn.op1_kind == .mem and (isBdMem(insn) or isAbsMem(insn))) {
            _ = cache.emit(.{ .tag = .sse_movd_load_bd, .a = insn.op0_reg, .b = insn.mem_base, .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
        if (insn.opcode == 0x0F7E and insn.op0_kind == .mem and insn.op1_kind == .reg and (isBdMem(insn) or isAbsMem(insn))) {
            _ = cache.emit(.{ .tag = .sse_movd_store_bd, .a = insn.op1_reg, .b = insn.mem_base, .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
        if (insn.opcode == 0x0F72 and insn.has_modrm and insn.modrm_reg == 4 and insn.op0_kind == .reg) {
            _ = cache.emit(.{ .tag = .sse_psrad_ri, .a = insn.op0_reg, .b = @truncate(insn.imm) }, eip_off);
            return acc_in;
        }
        if (insn.opcode == 0x0F70 and insn.op0_kind == .reg and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .sse_pshufd_ri, .a = insn.op0_reg, .b = insn.op1_reg, .c = @truncate(insn.imm) }, eip_off);
            return acc_in;
        }
        if (insn.op0_kind == .reg and insn.op1_kind == .reg) {
            if (insn.opcode == 0x0FEF) {
                _ = cache.emit(.{ .tag = .sse_pxor_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
                return acc_in;
            }
            if (insn.opcode == 0x0F60) {
                _ = cache.emit(.{ .tag = .sse_punpcklbw_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
                return acc_in;
            }
            if (insn.opcode == 0x0F61) {
                _ = cache.emit(.{ .tag = .sse_punpcklwd_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
                return acc_in;
            }
            if (insn.opcode == 0x0FFE) {
                _ = cache.emit(.{ .tag = .sse_paddd_rr, .a = insn.op0_reg, .b = insn.op1_reg }, eip_off);
                return acc_in;
            }
        }
    }

    // CLD / STD and flat 32-bit REP string instructions
    if (insn.opcode == 0xFC) {
        _ = cache.emit(.{ .tag = .cld }, eip_off);
        return acc_in;
    }
    if (insn.opcode == 0xFD) {
        _ = cache.emit(.{ .tag = .std_flag }, eip_off);
        return acc_in;
    }
    if (!insn.address16 and insn.seg_override == null) {
        if ((insn.rep or insn.repne) and insn.opcode == 0xA4) {
            _ = cache.emit(.{ .tag = .rep_movsb }, eip_off);
            return null;
        }
        if ((insn.rep or insn.repne) and insn.opcode == 0xA5 and insn.op_size == .dword) {
            _ = cache.emit(.{ .tag = .rep_movsd }, eip_off);
            return null;
        }
        if ((insn.rep or insn.repne) and insn.opcode == 0xAA) {
            _ = cache.emit(.{ .tag = .rep_stosb }, eip_off);
            return null;
        }
        if ((insn.rep or insn.repne) and insn.opcode == 0xAB and insn.op_size == .dword) {
            _ = cache.emit(.{ .tag = .rep_stosd }, eip_off);
            return null;
        }
        if (insn.repne and !insn.rep and insn.opcode == 0xAE) {
            _ = cache.emit(.{ .tag = .repnz_scasb }, eip_off);
            return null;
        }
    }

    // Fallback: execute this instruction via `execute.executeInsn`.
    // First check extended integer, SSE/SSE2 FP, and inline fast-path x87 FPU ops!
    if (emitExtendedInsn(cache, d, eip_off, acc_in)) |new_acc| {
        return new_acc;
    }

    _ = cache.emit(.{
        .tag = .fallback,
        .a = insn.length,
        .b = if (isBlockTerminator(insn)) 1 else 0,
        .imm = @bitCast(d.eip),
    }, eip_off);
    return null;
}

/// Lowers extended integer ALU/mem, full SSE/SSE2 FP, and fast-path x87 FPU ops.
/// Returns `null` if not handled (caller emits `.fallback`), or `??u3` (wrapped
/// `acc_reg` update) when emitted natively.
fn emitExtendedInsn(cache: *BlockCache, d: *const DecodedInsn, eip_off: u32, acc_in: ?u3) ??u3 {
    const insn = &d.insn;
    const need_flags = d.flags_live or d.cf_live;

    // BSWAP r32 (0F C8..CF), CWDE (98), SAHF (9E)
    if (insn.opcode >= 0x0FC8 and insn.opcode <= 0x0FCF and insn.op_size == .dword) {
        _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .c = @backingInt(fp_ops.AluExtSub.bswap) }, eip_off);
        return @as(?u3, insn.op0_reg);
    }
    if (insn.opcode == 0x98 and insn.op_size == .dword) {
        _ = cache.emit(.{ .tag = .alu_ext_nf, .c = @backingInt(fp_ops.AluExtSub.cwde) }, eip_off);
        return @as(?u3, 0);
    }
    if (insn.opcode == 0x9E) {
        _ = cache.emit(.{ .tag = .alu_ext_nf, .c = @backingInt(fp_ops.AluExtSub.sahf) }, eip_off);
        return acc_in;
    }

    // ROL / ROR r32 (C1/D1/D3 /0, /1) when flags are dead
    if (!need_flags and (insn.opcode == 0xC1 or insn.opcode == 0xD1 or insn.opcode == 0xD3) and
        insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm and insn.modrm_reg <= 1)
    {
        const sub: fp_ops.AluExtSub = if (insn.opcode == 0xD3)
            (if (insn.modrm_reg == 0) .rol_rcl else .ror_rcl)
        else
            (if (insn.modrm_reg == 0) .rol_ri else .ror_ri);
        _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .c = @backingInt(sub), .imm = @bitCast(insn.imm) }, eip_off);
        return @as(?u3, insn.op0_reg);
    }

    // SHLD / SHRD r32, r32 (0F A4/A5/AC/AD) when flags are dead
    if (!need_flags and (insn.opcode == 0x0FA4 or insn.opcode == 0x0FA5 or insn.opcode == 0x0FAC or insn.opcode == 0x0FAD) and
        insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .reg)
    {
        const sub: fp_ops.AluExtSub = switch (insn.opcode) {
            0x0FA4 => .shld_ri,
            0x0FA5 => .shld_rcl,
            0x0FAC => .shrd_ri,
            else => .shrd_rcl,
        };
        _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(sub), .imm = @bitCast(insn.imm) }, eip_off);
        return @as(?u3, insn.op0_reg);
    }

    // NEG r32 (with flags), MUL/IMUL1 r32 (F7 /4,/5), guarded DIV/IDIV r32 (F7 /6,/7)
    if (insn.opcode == 0xF7 and insn.op_size == .dword and insn.op0_kind == .reg and insn.has_modrm) {
        if (insn.modrm_reg == 3) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .c = @backingInt(fp_ops.AluExtSub.neg_r_f) }, eip_off);
            return @as(?u3, insn.op0_reg);
        }
        if (insn.modrm_reg == 4 or insn.modrm_reg == 5) {
            _ = cache.emit(.{
                .tag = .alu_ext_nf,
                .a = insn.op0_reg,
                .b = @intFromBool(need_flags),
                .c = @backingInt(if (insn.modrm_reg == 4) fp_ops.AluExtSub.mul_r else fp_ops.AluExtSub.imul1_r),
            }, eip_off);
            return @as(?u3, null);
        }
        if (insn.modrm_reg == 6 or insn.modrm_reg == 7) {
            _ = cache.emit(.{ .tag = .div_r, .a = insn.op0_reg, .b = if (insn.modrm_reg == 7) 1 else 0 }, eip_off);
            _ = cache.emit(.{ .tag = .halt, .a = insn.length, .imm = @bitCast(d.eip) }, eip_off);
            return @as(?u3, null);
        }
    }

    // IMUL r32, r32/imm (with flags) and IMUL r32, m32 (flagless)
    if (insn.op_size == .dword and insn.op0_kind == .reg) {
        if (insn.opcode == 0x0FAF and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.AluExtSub.imul_rr_f) }, eip_off);
            return @as(?u3, insn.op0_reg);
        }
        if ((insn.opcode == 0x69 or insn.opcode == 0x6B) and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.AluExtSub.imul_rri_f), .imm = @bitCast(insn.imm) }, eip_off);
            return @as(?u3, insn.op0_reg);
        }
        if (insn.opcode == 0x0FAF and insn.op1_kind == .mem and !need_flags and isFlatMem(insn)) {
            const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
            _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op0_reg | (@as(u8, @backingInt(fp_ops.MemExtSub.imul_nf)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
            return @as(?u3, null);
        }
    }

    // BT (0F A3, 0F BA /4), BSF (0F BC), BSR (0F BD) on r32
    if (insn.op_size == .dword and insn.op0_kind == .reg) {
        if (insn.opcode == 0x0FA3 and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.AluExtSub.bt_rr) }, eip_off);
            return acc_in;
        }
        if (insn.opcode == 0x0FBA and insn.has_modrm and insn.modrm_reg == 4) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .c = @backingInt(fp_ops.AluExtSub.bt_ri), .imm = @bitCast(insn.imm) }, eip_off);
            return acc_in;
        }
        if ((insn.opcode == 0x0FBC or insn.opcode == 0x0FBD) and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .alu_ext_nf, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(if (insn.opcode == 0x0FBC) fp_ops.AluExtSub.bsf_rr else fp_ops.AluExtSub.bsr_rr) }, eip_off);
            return @as(?u3, null);
        }
    }

    // Extended 32-bit reg-mem ALU (any flat addressing mode: bd, abs, bisd, isd!)
    if (insn.op_size == .dword and insn.op0_kind == .reg and insn.op1_kind == .mem and isFlatMem(insn)) {
        const sub_opt: ?fp_ops.MemExtSub = switch (insn.opcode) {
            0x03 => if (need_flags) .add_f else .add_nf,
            0x0B => if (need_flags) .or_f else .or_nf,
            0x13 => .adc_f,
            0x1B => .sbb_f,
            0x23 => if (need_flags) .and_f else .and_nf,
            0x2B => if (need_flags) .sub_f else .sub_nf,
            0x33 => if (need_flags) .xor_f else .xor_nf,
            0x3B => .cmp_f,
            else => null,
        };
        if (sub_opt) |sub| {
            const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
            _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op0_reg | (@as(u8, @backingInt(sub)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
            return if (sub == .cmp_f) acc_in else @as(?u3, null);
        }
    }
    // Extended 32-bit mem-reg ALU / CMP / TEST / INC / DEC
    if (insn.op_size == .dword and insn.op0_kind == .mem and isFlatMem(insn)) {
        const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
        if (insn.opcode == 0xFF and insn.has_modrm and insn.modrm_reg <= 1) {
            const sub: fp_ops.MemExtSub = if (insn.modrm_reg == 0)
                (if (need_flags) .inc_m32_f else .inc_m32_nf)
            else
                (if (need_flags) .dec_m32_f else .dec_m32_nf);
            _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = @as(u8, @backingInt(sub)) << 3, .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
        if (insn.op1_kind == .reg) {
            const sub_opt: ?fp_ops.MemExtSub = switch (insn.opcode) {
                0x01 => if (!need_flags) .add_m32_r_nf else null,
                0x09 => if (!need_flags) .or_m32_r_nf else null,
                0x21 => if (!need_flags) .and_m32_r_nf else null,
                0x29 => if (!need_flags) .sub_m32_r_nf else null,
                0x31 => if (!need_flags) .xor_m32_r_nf else null,
                0x39 => .cmp_m32_r_f,
                0x85 => .test_m32_r_f,
                else => null,
            };
            if (sub_opt) |sub| {
                _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op1_reg | (@as(u8, @backingInt(sub)) << 3), .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
        }
    }
    // MOV mem8(isd), r8
    if (insn.opcode == 0x88 and insn.op0_kind == .mem and insn.op1_kind == .reg and isIsdMem(insn)) {
        const idx_enc: u8 = @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
        _ = cache.emit(.{ .tag = .alu_r_m32_ext, .a = insn.op1_reg | (@as(u8, @backingInt(fp_ops.MemExtSub.store8)) << 3), .b = 0xF, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
        return acc_in;
    }

    // Extended 8-bit ALU/CMP (AL, imm8; r8, imm8; r8, r8)
    if (insn.opcode == 0x04 or insn.opcode == 0x0C or insn.opcode == 0x24 or insn.opcode == 0x2C or insn.opcode == 0x34 or insn.opcode == 0x3C) {
        const grp: u8 = @truncate(insn.opcode >> 3);
        _ = cache.emit(.{ .tag = .alu8_ext, .a = 0, .b = @truncate(insn.imm), .c = grp | 0x08 | (if (need_flags or grp == 7) @as(u8, 0x10) else 0) }, eip_off);
        return if (grp == 7) acc_in else if (acc_in != null and acc_in.? == 0) @as(?u3, null) else acc_in;
    }
    if (insn.opcode == 0x80 and insn.has_modrm and insn.op0_kind == .reg and insn.modrm_reg != 2 and insn.modrm_reg != 3) {
        const grp: u8 = insn.modrm_reg;
        _ = cache.emit(.{ .tag = .alu8_ext, .a = insn.op0_reg, .b = @truncate(insn.imm), .c = grp | 0x08 | (if (need_flags or grp == 7) @as(u8, 0x10) else 0) }, eip_off);
        return if (grp == 7) acc_in else if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) @as(?u3, null) else acc_in;
    }
    if ((insn.opcode == 0x00 or insn.opcode == 0x02 or insn.opcode == 0x28 or insn.opcode == 0x2A or insn.opcode == 0x38 or insn.opcode == 0x3A) and
        insn.op0_kind == .reg and insn.op1_kind == .reg)
    {
        const grp: u8 = @truncate(insn.opcode >> 3);
        _ = cache.emit(.{ .tag = .alu8_ext, .a = insn.op0_reg, .b = insn.op1_reg, .c = grp | (if (need_flags or grp == 7) @as(u8, 0x10) else 0) }, eip_off);
        return if (grp == 7) acc_in else if (acc_in != null and acc_in.? == (insn.op0_reg & 3)) @as(?u3, null) else acc_in;
    }

    // --- Full SSE / SSE2 Scalar & Packed FP & Moves ---
    // Moves: MOVSS, MOVSD, MOVAPS/APD/UPS/UPD/DQA/DQU (reg-reg and ANY flat mem!)
    if ((insn.opcode == 0x0F10 or insn.opcode == 0x0F28 or (insn.opcode == 0x0F6F and (insn.rep or insn.operand_size_override) and !insn.repne)) and insn.op0_kind == .reg) {
        if (insn.op1_kind == .reg) {
            const sub: fp_ops.SseMovSub = if (insn.opcode == 0x0F10 and insn.rep and !insn.repne)
                .movss_rr
            else if (insn.opcode == 0x0F10 and insn.repne and !insn.rep)
                .movsd_rr
            else
                .movaps_rr;
            _ = cache.emit(.{ .tag = .sse_mov_ext, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(sub) }, eip_off);
            return acc_in;
        }
        if (insn.op1_kind == .mem and isFlatMem(insn)) {
            const sub: fp_ops.SseMovSub = if (insn.opcode == 0x0F10 and insn.rep and !insn.repne)
                .movss_load
            else if (insn.opcode == 0x0F10 and insn.repne and !insn.rep)
                .movsd_load
            else
                .movups_load;
            const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
            _ = cache.emit(.{ .tag = .sse_mov_ext, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = @backingInt(sub), .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
    }
    if ((insn.opcode == 0x0F11 or insn.opcode == 0x0F29 or insn.opcode == 0x0F2B or
        (insn.opcode == 0x0F7F and (insn.rep or insn.operand_size_override) and !insn.repne) or
        (insn.opcode == 0x0FE7 and insn.operand_size_override and !insn.rep and !insn.repne)) and insn.op1_kind == .reg)
    {
        if (insn.op0_kind == .reg) {
            const sub: fp_ops.SseMovSub = if (insn.opcode == 0x0F11 and insn.rep and !insn.repne)
                .movss_rr
            else if (insn.opcode == 0x0F11 and insn.repne and !insn.rep)
                .movsd_rr
            else
                .movaps_rr;
            _ = cache.emit(.{ .tag = .sse_mov_ext, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(sub) }, eip_off);
            return acc_in;
        }
        if (insn.op0_kind == .mem and isFlatMem(insn)) {
            const sub: fp_ops.SseMovSub = if (insn.opcode == 0x0F11 and insn.rep and !insn.repne)
                .movss_store
            else if (insn.opcode == 0x0F11 and insn.repne and !insn.rep)
                .movsd_store
            else
                .movups_store;
            const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
            _ = cache.emit(.{ .tag = .sse_mov_ext, .a = insn.op1_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = @backingInt(sub), .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
    }

    // UCOMISS/UCOMISD/COMISS/COMISD (0F 2E, 0F 2F)
    if ((insn.opcode == 0x0F2E or insn.opcode == 0x0F2F) and insn.op0_kind == .reg) {
        const is_f64: u8 = if (insn.operand_size_override or insn.repne) 1 else 0;
        if (insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .sse_ucomis, .a = insn.op0_reg, .b = insn.op1_reg, .c = is_f64 }, eip_off);
            return acc_in;
        }
        if (insn.op1_kind == .mem and isFlatMem(insn)) {
            const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
            _ = cache.emit(.{ .tag = .sse_ucomis, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = is_f64 | 2, .imm = insn.mem_disp }, eip_off);
            return acc_in;
        }
    }

    // SSE/SSE2 FP arithmetic, bitwise, shuffles (0F 51, 54..59, 5C..5F, C6, 14, 15, DB, DF, EB)
    if (insn.op0_kind == .reg) {
        const variant: u8 = if (insn.rep) 0 else if (insn.repne) 1 else if (insn.operand_size_override) 3 else 2;
        const fp_kind: ?u8 = switch (insn.opcode) {
            0x0F58 => 0, // ADD
            0x0F5C => 1, // SUB
            0x0F59 => 2, // MUL
            0x0F5E => 3, // DIV
            0x0F5D => 4, // MIN
            0x0F5F => 5, // MAX
            0x0F51 => 6, // SQRT
            0x0F57 => if (!insn.rep and !insn.repne) 7 else null, // XORPS/PD
            0x0F54 => if (!insn.rep and !insn.repne) 8 else null, // ANDPS/PD
            0x0F56 => if (!insn.rep and !insn.repne) 9 else null, // ORPS/PD
            0x0F55 => if (!insn.rep and !insn.repne) 10 else null, // ANDNPS/PD
            0x0FDB => if (insn.operand_size_override and !insn.rep and !insn.repne) 8 else null, // PAND
            0x0FEB => if (insn.operand_size_override and !insn.rep and !insn.repne) 9 else null, // POR
            0x0FDF => if (insn.operand_size_override and !insn.rep and !insn.repne) 10 else null, // PANDN
            else => null,
        };
        if (fp_kind) |k| {
            if (insn.op1_kind == .reg) {
                _ = cache.emit(.{ .tag = .sse_fp_rr, .a = insn.op0_reg, .b = insn.op1_reg, .c = k | (variant << 4) }, eip_off);
                return acc_in;
            }
            if (insn.op1_kind == .mem and isFlatMem(insn)) {
                const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                _ = cache.emit(.{ .tag = .sse_fp_mem, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = k | (variant << 4), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
        }
        if (insn.op1_kind == .reg and !insn.rep and !insn.repne) {
            if (insn.opcode == 0x0FC6) {
                _ = cache.emit(.{ .tag = .sse_fp_rr, .a = insn.op0_reg, .b = insn.op1_reg, .c = if (insn.operand_size_override) 12 else 11, .imm = @bitCast(insn.imm) }, eip_off);
                return acc_in;
            }
            if (insn.opcode == 0x0F14 or insn.opcode == 0x0F15) {
                const is_hi = insn.opcode == 0x0F15;
                if (insn.operand_size_override) {
                    _ = cache.emit(.{ .tag = .sse_fp_rr, .a = insn.op0_reg, .b = insn.op1_reg, .c = 15, .imm = @intFromBool(is_hi) }, eip_off);
                } else {
                    _ = cache.emit(.{ .tag = .sse_fp_rr, .a = insn.op0_reg, .b = insn.op1_reg, .c = if (is_hi) 14 else 13 }, eip_off);
                }
                return acc_in;
            }
        }
    }

    // SSE/SSE2 conversions (0F 2A, 0F 2C, 0F 5A, 0F 5B)
    if (insn.op0_kind == .reg) {
        if (insn.opcode == 0x0F2A and (insn.rep or insn.repne) and !insn.operand_size_override) {
            if (insn.op1_kind == .reg) {
                _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(if (insn.rep) fp_ops.SseCvtSub.cvtsi2ss_r else fp_ops.SseCvtSub.cvtsi2sd_r) }, eip_off);
                return acc_in;
            }
            if (insn.op1_kind == .mem and isFlatMem(insn)) {
                const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = @backingInt(if (insn.rep) fp_ops.SseCvtSub.cvtsi2ss_m else fp_ops.SseCvtSub.cvtsi2sd_m), .imm = insn.mem_disp }, eip_off);
                return acc_in;
            }
        }
        if (insn.opcode == 0x0F2C and (insn.rep or insn.repne) and !insn.operand_size_override) {
            if (insn.op1_kind == .reg) {
                _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(if (insn.rep) fp_ops.SseCvtSub.cvttss2si_r else fp_ops.SseCvtSub.cvttsd2si_r) }, eip_off);
                return @as(?u3, null);
            }
            if (insn.op1_kind == .mem and isFlatMem(insn)) {
                const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = @backingInt(if (insn.rep) fp_ops.SseCvtSub.cvttss2si_m else fp_ops.SseCvtSub.cvttsd2si_m), .imm = insn.mem_disp }, eip_off);
                return @as(?u3, null);
            }
        }
        if (insn.opcode == 0x0F5A) {
            if (insn.rep and !insn.repne and !insn.operand_size_override) {
                if (insn.op1_kind == .reg) {
                    _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.SseCvtSub.cvtss2sd_r) }, eip_off);
                    return acc_in;
                }
                if (insn.op1_kind == .mem and isFlatMem(insn)) {
                    const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                    _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = @backingInt(fp_ops.SseCvtSub.cvtss2sd_m), .imm = insn.mem_disp }, eip_off);
                    return acc_in;
                }
            }
            if (insn.repne and !insn.rep and !insn.operand_size_override) {
                if (insn.op1_kind == .reg) {
                    _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.SseCvtSub.cvtsd2ss_r) }, eip_off);
                    return acc_in;
                }
                if (insn.op1_kind == .mem and isFlatMem(insn)) {
                    const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                    _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg | (@as(u8, insn.mem_base) << 4), .b = idx_enc, .c = @backingInt(fp_ops.SseCvtSub.cvtsd2ss_m), .imm = insn.mem_disp }, eip_off);
                    return acc_in;
                }
            }
            if (!insn.rep and !insn.repne and insn.op1_kind == .reg) {
                _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(if (insn.operand_size_override) fp_ops.SseCvtSub.cvtpd2ps_r else fp_ops.SseCvtSub.cvtps2pd_r) }, eip_off);
                return acc_in;
            }
        }
        if (insn.opcode == 0x0F5B and !insn.rep and !insn.repne and !insn.operand_size_override and insn.op1_kind == .reg) {
            _ = cache.emit(.{ .tag = .sse_cvt, .a = insn.op0_reg, .b = insn.op1_reg, .c = @backingInt(fp_ops.SseCvtSub.cvtdq2ps_r) }, eip_off);
            return acc_in;
        }
    }

    // --- Inline Fast-Path x87 FPU (0xD8..0xDF) ---
    if (insn.opcode >= 0xD8 and insn.opcode <= 0xDF and insn.has_modrm) {
        const op_off: u8 = @intCast(insn.opcode - 0xD8);
        const enc_a: u8 = op_off | (@as(u8, insn.modrm_reg) << 3);
        if (insn.op0_kind == .reg) {
            const ok = switch (insn.opcode) {
                0xD8 => true,
                0xD9 => (insn.modrm_reg <= 1) or (insn.modrm_reg == 4 and insn.op0_reg <= 1) or
                    (insn.modrm_reg == 5 and (insn.op0_reg == 0 or insn.op0_reg == 6)) or
                    (insn.modrm_reg == 7 and insn.op0_reg == 2),
                0xDA => insn.modrm_reg == 5 and insn.op0_reg == 1,
                0xDB => insn.modrm_reg == 5 or insn.modrm_reg == 6,
                0xDC => insn.modrm_reg != 2 and insn.modrm_reg != 3,
                0xDD => insn.modrm_reg >= 2 and insn.modrm_reg <= 5,
                0xDE => (insn.modrm_reg != 2 and insn.modrm_reg != 3) or (insn.modrm_reg == 3 and insn.op0_reg == 1),
                0xDF => (insn.modrm_reg == 4 and insn.op0_reg == 0) or insn.modrm_reg == 5 or insn.modrm_reg == 6,
                else => false,
            };
            if (ok) {
                _ = cache.emit(.{ .tag = .x87_reg, .a = enc_a, .b = insn.op0_reg | (insn.length << 3), .imm = @bitCast(d.eip) }, eip_off);
                return if (insn.opcode == 0xDF and insn.modrm_reg == 4) @as(?u3, null) else acc_in;
            }
        } else if (insn.op0_kind == .mem and isFlatMem(insn)) {
            const ok = switch (insn.opcode) {
                0xD8, 0xDC => true,
                0xD9, 0xDB, 0xDD => insn.modrm_reg == 0 or insn.modrm_reg == 2 or insn.modrm_reg == 3,
                else => false,
            };
            if (ok) {
                const idx_enc: u8 = if (insn.mem_index == 0xF) 0xFF else @as(u8, @intCast(insn.mem_index)) | (@as(u8, insn.mem_scale) << 4);
                _ = cache.emit(.{ .tag = .x87_mem, .a = enc_a, .b = insn.mem_base, .c = idx_enc, .imm = insn.mem_disp }, eip_off);
                _ = cache.emit(.{ .tag = .halt, .a = insn.length, .imm = @bitCast(d.eip) }, eip_off);
                return acc_in;
            }
        }
    }

    return null;
}
