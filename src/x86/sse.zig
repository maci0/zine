//! SSE/SSE2/MMX instruction execution for the x86 interpreter.
//!
//! Handles all SIMD instructions dispatched from execute.zig.
//! Prefix determines variant:
//!   - No prefix: PS (packed single) or MMX
//!   - 66 prefix: PD (packed double) or XMM integer
//!   - F3 prefix: SS (scalar single)
//!   - F2 prefix: SD (scalar double)

const std = @import("std");
const cpu_mod = @import("cpu.zig");
const decoder = @import("decoder.zig");
const flags_mod = @import("flags.zig");
const fpu = @import("fpu.zig");
const log = @import("../log.zig");

const Cpu = cpu_mod.Cpu;
const Instruction = decoder.Instruction;

// Operand access

/// Reads an operand at the width of `T` (u32, u64 or u128); a register
/// operand supplies its low bits.
fn readXmm(comptime T: type, cpu: *const Cpu, insn: *const Instruction, op_idx: u1) T {
    const kind = if (op_idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (op_idx == 0) insn.op0_reg else insn.op1_reg;
    return switch (kind) {
        .reg => @truncate(cpu.xmm[reg]),
        .mem => cpu.memory.load(T, cpu.effectiveAddress(insn)),
        .none, .imm, .rel => 0,
    };
}

/// Writes operand 0 at the width of `T`. A register keeps its upper bits for
/// u32 and has them cleared for u64.
fn writeXmm(comptime T: type, cpu: *Cpu, insn: *const Instruction, val: T) void {
    switch (insn.op0_kind) {
        .reg => if (T == u32) setLow(cpu, insn.op0_reg, val) else {
            cpu.xmm[insn.op0_reg] = val;
        },
        .mem => cpu.memory.store(T, cpu.effectiveAddress(insn), val),
        .none, .imm, .rel => {},
    }
}

/// Replaces the low bits of an XMM register, keeping the rest.
fn setLow(cpu: *Cpu, reg: u3, val: anytype) void {
    cpu.xmm[reg] = (cpu.xmm[reg] & ~@as(u128, std.math.maxInt(@TypeOf(val)))) | val;
}

/// MOVSS/MOVSD load: a memory source clears the upper bits, a register
/// source keeps them.
fn loadScalar(comptime T: type, cpu: *Cpu, insn: *const Instruction) void {
    const val = readXmm(T, cpu, insn, 1);
    if (insn.op1_kind == .mem) cpu.xmm[insn.op0_reg] = val else setLow(cpu, insn.op0_reg, val);
}

// Prefix helpers

const SsePrefix = enum { none, p66, pF3, pF2 };

fn getPrefix(insn: *const Instruction) SsePrefix {
    if (insn.repne) return .pF2;
    if (insn.rep) return .pF3;
    if (insn.operand_size_override) return .p66;
    return .none;
}

// Float comparison helpers

fn cmpFloat(comptime T: type, a: T, b: T, pred: u3) bool {
    return switch (pred) {
        0 => a == b, // EQ
        1 => a < b, // LT
        2 => a <= b, // LE
        3 => std.math.isNan(a) or std.math.isNan(b), // UNORD
        4 => a != b, // NEQ
        5 => !(a < b), // NLT
        6 => !(a <= b), // NLE
        7 => !std.math.isNan(a) and !std.math.isNan(b), // ORD
    };
}

/// COMISS, FCOMI and their kin: ZF, PF and CF tell the relation and the other
/// status flags are cleared.
pub fn compareToFlags(cpu: *Cpu, comptime T: type, a: T, b: T) void {
    var ef: u32 = 0;
    if (std.math.isNan(a) or std.math.isNan(b)) {
        ef |= flags_mod.FLAG_ZF | flags_mod.FLAG_PF | flags_mod.FLAG_CF;
    } else if (a == b) {
        ef |= flags_mod.FLAG_ZF;
    } else if (a < b) {
        ef |= flags_mod.FLAG_CF;
    }
    // else a > b: all clear
    cpu.flags.assignFlags(flags_mod.FLAG_ZF | flags_mod.FLAG_PF | flags_mod.FLAG_CF | flags_mod.FLAG_OF | flags_mod.FLAG_SF | flags_mod.FLAG_AF, false);
    cpu.flags.assignFlags(ef, true);
}

// Main dispatch

pub fn execute(cpu: *Cpu, insn: *const Instruction) void {
    const pfx = getPrefix(insn);
    const dst = insn.op0_reg;
    const src = insn.op1_reg;

    switch (insn.opcode) {
        // Data Movement (0F 10-17, 28-2F)

        0x0F10 => switch (pfx) {
            .none, .p66 => cpu.xmm[dst] = readXmm(u128, cpu, insn, 1), // MOVUPS/MOVUPD
            .pF3 => loadScalar(u32, cpu, insn), // MOVSS
            .pF2 => loadScalar(u64, cpu, insn), // MOVSD
        },
        0x0F11 => switch (pfx) { // stores
            .none, .p66 => writeXmm(u128, cpu, insn, cpu.xmm[src]),
            .pF3 => writeXmm(u32, cpu, insn, @truncate(cpu.xmm[src])),
            .pF2 => writeXmm(u64, cpu, insn, @truncate(cpu.xmm[src])),
        },

        0x0F12 => switch (pfx) {
            .none, .p66 => { // MOVLPS/MOVLPD xmm, m64; MOVHLPS xmm, xmm
                const from_high = pfx == .none and insn.op1_kind != .mem;
                setLow(cpu, dst, if (from_high) @as(u64, @truncate(cpu.xmm[src] >> 64)) else readXmm(u64, cpu, insn, 1));
            },
            .pF3, .pF2 => cpu.xmm[dst] = readXmm(u128, cpu, insn, 1), // MOVSLDUP/MOVDDUP: copy
        },
        // MOVLPS/MOVLPD store (m64, xmm)
        0x0F13 => writeXmm(u64, cpu, insn, @truncate(cpu.xmm[src])),
        // UNPCKLPS/UNPCKLPD, UNPCKHPS/UNPCKHPD: XMM in both forms
        0x0F14 => if (pfx == .p66)
            execPacked(cpu, insn, .p66, interleave, .{ 8, false })
        else
            execPacked(cpu, insn, .p66, interleave, .{ 4, false }),
        0x0F15 => if (pfx == .p66)
            execPacked(cpu, insn, .p66, interleave, .{ 8, true })
        else
            execPacked(cpu, insn, .p66, interleave, .{ 4, true }),
        0x0F16 => switch (pfx) {
            .none, .p66 => { // MOVHPS/MOVHPD xmm, m64; MOVLHPS xmm, xmm
                const val: u64 = if (insn.op1_kind == .mem) readXmm(u64, cpu, insn, 1) else @truncate(cpu.xmm[src]);
                cpu.xmm[dst] = @as(u64, @truncate(cpu.xmm[dst])) | @as(u128, val) << 64;
            },
            .pF3, .pF2 => cpu.xmm[dst] = readXmm(u128, cpu, insn, 1), // MOVSHDUP: copy
        },
        // MOVHPS/MOVHPD store (m64, xmm)
        0x0F17 => writeXmm(u64, cpu, insn, @truncate(cpu.xmm[src] >> 64)),

        // MOVAPS/MOVAPD, and LDDQU, whose unaligned load is the same here
        0x0F28, 0x0FF0 => cpu.xmm[dst] = readXmm(u128, cpu, insn, 1),
        // MOVAPS/MOVAPD and the non-temporal MOVNTPS/MOVNTPD stores
        0x0F29, 0x0F2B => writeXmm(u128, cpu, insn, cpu.xmm[src]),

        0x0F2A => switch (pfx) {
            .pF3 => { // CVTSI2SS
                const f: f32 = @floatFromInt(@as(i32, @bitCast(readXmm(u32, cpu, insn, 1))));
                setLow(cpu, dst, @as(u32, @bitCast(f)));
            },
            .pF2 => { // CVTSI2SD
                const f: f64 = @floatFromInt(@as(i32, @bitCast(readXmm(u32, cpu, insn, 1))));
                setLow(cpu, dst, @as(u64, @bitCast(f)));
            },
            // CVTPI2PS: two packed MMX i32s become the low two f32 lanes.
            // The decoder records an MM source as `.reg`, and `readXmm`
            // would read an XMM there, so a register source comes from the
            // MMX alias the other MMX arms use.
            else => {
                const ints: [2]i32 = @bitCast(if (insn.op1_kind == .mem) readXmm(u64, cpu, insn, 1) else cpu.getMmx(src));
                setLow(cpu, dst, @as(u64, @bitCast([2]f32{ @floatFromInt(ints[0]), @floatFromInt(ints[1]) })));
            },
        },

        // CVTTPS2PI/CVTTSS2SI/CVTTSD2SI truncate; CVTPS2PI/CVTSS2SI/CVTSD2SI
        // round per MXCSR.
        0x0F2C, 0x0F2D => {
            const rc = if (insn.opcode == 0x0F2C) 0b11 else mxcsrRc(cpu);
            switch (pfx) {
                .pF3 => cpu.gprs()[dst] = floatToI32(f32, rc, @bitCast(readXmm(u32, cpu, insn, 1))),
                .pF2 => cpu.gprs()[dst] = floatToI32(f64, rc, @bitCast(readXmm(u64, cpu, insn, 1))),
                // The two low f32 lanes become a packed MMX pair.
                else => {
                    const lanes: [2]f32 = @bitCast(readXmm(u64, cpu, insn, 1));
                    cpu.setMmx(dst, @truncate(floatsToI32(f32, rc, &lanes)));
                },
            }
        },

        0x0F2E, 0x0F2F => { // UCOMISS/UCOMISD, COMISS/COMISD
            if (pfx == .p66 or pfx == .pF2) // *SD
                compareToFlags(cpu, f64, @bitCast(readXmm(u64, cpu, insn, 0)), @bitCast(readXmm(u64, cpu, insn, 1)))
            else // *SS
                compareToFlags(cpu, f32, @bitCast(readXmm(u32, cpu, insn, 0)), @bitCast(readXmm(u32, cpu, insn, 1)));
        },

        // Arithmetic & Logic (0F 50-5F)

        // MOVMSKPD/MOVMSKPS
        0x0F50 => cpu.gprs()[dst] = if (pfx == .p66) signMask(u64, cpu.xmm[src]) else signMask(u32, cpu.xmm[src]),

        0x0F51 => execUnaryFloat(cpu, insn, pfx, .sqrt),
        0x0F52 => execUnaryFloat(cpu, insn, pfx, .rsqrt),
        0x0F53 => execUnaryFloat(cpu, insn, pfx, .rcp),
        0x0F54 => execBitwise128(cpu, insn, .@"and"), // ANDPS/ANDPD
        0x0F55 => execBitwise128(cpu, insn, .andn), // ANDNPS/ANDNPD
        0x0F56 => execBitwise128(cpu, insn, .@"or"), // ORPS/ORPD
        0x0F57 => execBitwise128(cpu, insn, .xor), // XORPS/XORPD
        0x0F58 => execBinFloat(cpu, insn, pfx, .add),
        0x0F59 => execBinFloat(cpu, insn, pfx, .mul),
        0x0F5A => execConvertFloat(cpu, insn, pfx), // CVT*2*
        0x0F5B => execConvertDqPs(cpu, insn, pfx), // CVTDQ2PS/CVTPS2DQ/CVTTPS2DQ
        0x0F5C => execBinFloat(cpu, insn, pfx, .sub),
        0x0F5D => execBinFloat(cpu, insn, pfx, .min),
        0x0F5E => execBinFloat(cpu, insn, pfx, .div),
        0x0F5F => execBinFloat(cpu, insn, pfx, .max),

        // Integer SIMD (0F 60-6F, 70-7F, D0-FF)

        0x0F60 => execPacked(cpu, insn, pfx, interleave, .{ 1, false }), // PUNPCKLBW
        0x0F61 => execPacked(cpu, insn, pfx, interleave, .{ 2, false }), // PUNPCKLWD
        0x0F62 => execPacked(cpu, insn, pfx, interleave, .{ 4, false }), // PUNPCKLDQ
        0x0F63 => execPacked(cpu, insn, pfx, narrow, .{ i16, i8 }), // PACKSSWB
        0x0F64 => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .gt }), // PCMPGTB
        0x0F65 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .gt }), // PCMPGTW
        0x0F66 => execPacked(cpu, insn, pfx, intBinOp, .{ 4, .gt }), // PCMPGTD
        0x0F67 => execPacked(cpu, insn, pfx, narrow, .{ i16, u8 }), // PACKUSWB
        0x0F68 => execPacked(cpu, insn, pfx, interleave, .{ 1, true }), // PUNPCKHBW
        0x0F69 => execPacked(cpu, insn, pfx, interleave, .{ 2, true }), // PUNPCKHWD
        0x0F6A => execPacked(cpu, insn, pfx, interleave, .{ 4, true }), // PUNPCKHDQ
        0x0F6B => execPacked(cpu, insn, pfx, narrow, .{ i32, i16 }), // PACKSSDW
        0x0F6C => execPacked(cpu, insn, pfx, interleave, .{ 8, false }), // PUNPCKLQDQ
        0x0F6D => execPacked(cpu, insn, pfx, interleave, .{ 8, true }), // PUNPCKHQDQ

        0x0F6E => { // MOVD xmm/mm, r/m32
            const val = readXmm(u32, cpu, insn, 1);
            if (pfx == .p66) cpu.xmm[dst] = val else cpu.setMmx(dst, val);
        },
        0x0F6F => switch (pfx) {
            .p66, .pF3 => cpu.xmm[dst] = readXmm(u128, cpu, insn, 1), // MOVDQA/MOVDQU
            .none, .pF2 => cpu.setMmx(dst, readXmm(u64, cpu, insn, 1)), // MOVQ mm
        },

        0x0F70 => {
            const imm: u8 = @truncate(insn.imm);
            switch (pfx) {
                .p66 => cpu.xmm[dst] = @bitCast(shuffle4(u32, @bitCast(readXmm(u128, cpu, insn, 1)), imm)), // PSHUFD
                .pF3, .pF2 => { // PSHUFLW, PSHUFHW
                    var words: [8]u16 = @bitCast(readXmm(u128, cpu, insn, 1));
                    const half = if (pfx == .pF3) words[0..4] else words[4..8];
                    half.* = shuffle4(u16, half.*, imm);
                    cpu.xmm[dst] = @bitCast(words);
                },
                .none => cpu.setMmx(dst, @bitCast(shuffle4(u16, @bitCast(readXmm(u64, cpu, insn, 1)), imm))), // PSHUFW mm
            }
        },

        0x0F71 => execGroupShift(cpu, insn, pfx, 2), // PSxxW imm8
        0x0F72 => execGroupShift(cpu, insn, pfx, 4), // PSxxD imm8
        0x0F73 => execGroupShift(cpu, insn, pfx, 8), // PSxxQ imm8

        0x0F74 => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .eq }), // PCMPEQB
        0x0F75 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .eq }), // PCMPEQW
        0x0F76 => execPacked(cpu, insn, pfx, intBinOp, .{ 4, .eq }), // PCMPEQD

        0x0F77 => cpu.fpu.tag_word = 0xFFFF, // EMMS

        0x0F7E => switch (pfx) {
            .p66 => writeXmm(u32, cpu, insn, @truncate(cpu.xmm[src])), // MOVD r/m32, xmm
            .pF3 => cpu.xmm[dst] = readXmm(u64, cpu, insn, 1), // MOVQ xmm, xmm/m64
            .none, .pF2 => writeXmm(u32, cpu, insn, @truncate(cpu.getMmx(src))), // MOVD r/m32, mm
        },
        0x0F7F => switch (pfx) {
            .p66, .pF3 => writeXmm(u128, cpu, insn, cpu.xmm[src]), // MOVDQA/MOVDQU store
            .none, .pF2 => writeXmm(u64, cpu, insn, cpu.getMmx(src)), // MOVQ store
        },

        // --- Compare + misc (0F C2-C6) ---
        0x0FC2 => execCmpFloat(cpu, insn, pfx),
        // MOVNTI m32, r32 — normal store
        0x0FC3 => if (insn.op0_kind == .mem) cpu.memory.write32(cpu.effectiveAddress(insn), cpu.gprs()[src]),
        0x0FC4 => { // PINSRW
            const val: u16 = @truncate(readXmm(u32, cpu, insn, 1));
            const sel: u3 = @truncate(insn.imm);
            if (pfx == .p66) {
                var words: [8]u16 = @bitCast(cpu.xmm[dst]);
                words[sel] = val;
                cpu.xmm[dst] = @bitCast(words);
            } else {
                var words: [4]u16 = @bitCast(cpu.getMmx(dst));
                words[sel & 3] = val;
                cpu.setMmx(dst, @bitCast(words));
            }
        },
        0x0FC5 => { // PEXTRW
            const sel: u3 = @truncate(insn.imm);
            cpu.gprs()[dst] = if (pfx == .p66)
                @as([8]u16, @bitCast(cpu.xmm[src]))[sel]
            else
                @truncate(cpu.getMmx(src) >> (@as(u6, sel & 3) * 16));
        },
        0x0FC6 => { // SHUFPS/SHUFPD
            const imm: u8 = @truncate(insn.imm);
            const val = readXmm(u128, cpu, insn, 1);
            if (pfx == .p66) { // SHUFPD
                const a: [2]u64 = @bitCast(cpu.xmm[dst]);
                const b: [2]u64 = @bitCast(val);
                cpu.xmm[dst] = @bitCast([2]u64{ a[imm & 1], b[(imm >> 1) & 1] });
            } else { // SHUFPS
                const a: [4]u32 = @bitCast(cpu.xmm[dst]);
                const b: [4]u32 = @bitCast(val);
                cpu.xmm[dst] = @bitCast([4]u32{ a[imm & 3], a[(imm >> 2) & 3], b[(imm >> 4) & 3], b[(imm >> 6) & 3] });
            }
        },

        // --- Integer SIMD ops (0F D0-FF) ---
        0x0FD1 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 2, .srl), // PSRLW
        0x0FD2 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 4, .srl), // PSRLD
        0x0FD3 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 8, .srl), // PSRLQ
        0x0FD4 => execPacked(cpu, insn, pfx, intBinOp, .{ 8, .add }), // PADDQ
        0x0FD5 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .mullo }), // PMULLW
        // MOVQ store (66 prefix: xmm/m64, xmm)
        0x0FD6 => writeXmm(u64, cpu, insn, @truncate(cpu.xmm[src])),
        // PMOVMSKB
        0x0FD7 => cpu.gprs()[dst] = if (pfx == .p66) signMask(u8, cpu.xmm[src]) else signMask(u8, cpu.getMmx(src)),
        0x0FD8 => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .subus }), // PSUBUSB
        0x0FD9 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .subus }), // PSUBUSW
        0x0FDA => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .minu }), // PMINUB
        0x0FDB => execBitwise128(cpu, insn, .@"and"), // PAND
        0x0FDC => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .addus }), // PADDUSB
        0x0FDD => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .addus }), // PADDUSW
        0x0FDE => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .maxu }), // PMAXUB
        0x0FDF => execBitwise128(cpu, insn, .andn), // PANDN
        0x0FE0 => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .avg }), // PAVGB
        0x0FE1 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 2, .sra), // PSRAW
        0x0FE2 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 4, .sra), // PSRAD
        0x0FE3 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .avg }), // PAVGW
        0x0FE4 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .mulhu }), // PMULHUW
        0x0FE5 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .mulhi }), // PMULHW
        0x0FE6 => execConvertE6(cpu, insn, pfx), // CVT*
        // MOVNTDQ/MOVNTQ — non-temporal store
        0x0FE7 => if (pfx == .p66) writeXmm(u128, cpu, insn, cpu.xmm[src]) else writeXmm(u64, cpu, insn, cpu.getMmx(src)),
        0x0FE8 => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .subs }), // PSUBSB
        0x0FE9 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .subs }), // PSUBSW
        0x0FEA => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .mins }), // PMINSW
        0x0FEB => execBitwise128(cpu, insn, .@"or"), // POR
        0x0FEC => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .adds }), // PADDSB
        0x0FED => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .adds }), // PADDSW
        0x0FEE => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .maxs }), // PMAXSW
        0x0FEF => execBitwise128(cpu, insn, .xor), // PXOR
        0x0FF1 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 2, .sll), // PSLLW
        0x0FF2 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 4, .sll), // PSLLD
        0x0FF3 => execShift(cpu, pfx, dst, readXmm(u64, cpu, insn, 1), 8, .sll), // PSLLQ
        0x0FF4 => execPacked(cpu, insn, pfx, mulEven, .{}), // PMULUDQ
        0x0FF5 => execPacked(cpu, insn, pfx, mulAdd, .{}), // PMADDWD
        0x0FF6 => execPacked(cpu, insn, pfx, sumAbsDiff, .{}), // PSADBW
        0x0FF7 => execMaskmov(cpu, insn, pfx), // MASKMOVDQU/MASKMOVQ
        0x0FF8 => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .sub }), // PSUBB
        0x0FF9 => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .sub }), // PSUBW
        0x0FFA => execPacked(cpu, insn, pfx, intBinOp, .{ 4, .sub }), // PSUBD
        0x0FFB => execPacked(cpu, insn, pfx, intBinOp, .{ 8, .sub }), // PSUBQ
        0x0FFC => execPacked(cpu, insn, pfx, intBinOp, .{ 1, .add }), // PADDB
        0x0FFD => execPacked(cpu, insn, pfx, intBinOp, .{ 2, .add }), // PADDW
        0x0FFE => execPacked(cpu, insn, pfx, intBinOp, .{ 4, .add }), // PADDD

        // --- Group 15: LDMXCSR/STMXCSR/LFENCE/MFENCE/SFENCE ---
        // The fences (/5-/7) order nothing in an interpreter.
        0x0FAE => if (insn.has_modrm and insn.op0_kind == .mem) switch (insn.modrm_reg) {
            2 => cpu.mxcsr = cpu.memory.read32(cpu.effectiveAddress(insn)),
            3 => cpu.memory.write32(cpu.effectiveAddress(insn), cpu.mxcsr),
            else => {},
        },

        0x0FD0 => execAddsub(cpu, insn, pfx), // ADDSUBPD/ADDSUBPS

        else => {
            log.warn("sse: unhandled opcode 0x{X:0>4} (pfx={s})", .{ insn.opcode, @tagName(pfx) });
        },
    }
}

// Float helpers

/// SSE float→i32 conversion with hardware semantics: convert per the given
/// rounding mode (MXCSR RC bits 13-14, same encoding as x87); NaN and
/// out-of-range results produce the integer indefinite value (0x80000000)
/// instead of saturating.
fn floatToI32(comptime T: type, rc: u2, f: T) u32 {
    const t = fpu.roundPerRc(rc, @as(f64, @floatCast(f)));
    const min_f: f64 = @floatFromInt(@as(i64, std.math.minInt(i32)));
    // Exact power-of-two bound above maxInt avoids f64 rounding ambiguity
    // near maxInt.
    const max_excl: f64 = 2147483648.0;
    if (!std.math.isFinite(t) or t < min_f or t >= max_excl) return 0x8000_0000;
    return @bitCast(@as(i32, @intFromFloat(t)));
}

/// Rounding-control field from MXCSR (bits 13-14), matching the x87 encoding.
fn mxcsrRc(cpu: *const Cpu) u2 {
    return @truncate(cpu.mxcsr >> 13);
}

/// `floatToI32` of each lane, packed from the low end with zeros above.
fn floatsToI32(comptime T: type, rc: u2, lanes: []const T) u128 {
    var r: [4]u32 = @splat(0);
    for (r[0..lanes.len], lanes) |*d, f| d.* = floatToI32(T, rc, f);
    return @bitCast(r);
}

/// How a prefix shapes a float instruction: PS and PD work on every lane of
/// the register, SS and SD on lane 0 with the others passed through.
fn FloatForm(comptime pfx: SsePrefix) type {
    return struct {
        const Lane = if (pfx == .none or pfx == .pF3) f32 else f64;
        const Bits = @Int(.unsigned, @bitSizeOf(Lane));
        const Lanes = [128 / @bitSizeOf(Lane)]Lane;
        const scalar = pfx == .pF3 or pfx == .pF2;
        const active = if (scalar) 1 else 128 / @bitSizeOf(Lane);

        /// The source operand, read only as wide as the form uses.
        inline fn source(cpu: *const Cpu, insn: *const Instruction) Lanes {
            return @bitCast(@as(u128, readXmm(if (scalar) Bits else u128, cpu, insn, 1)));
        }
    };
}

const UnaryOp = enum { sqrt, rsqrt, rcp };

fn execUnaryFloat(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix, op: UnaryOp) void {
    switch (pfx) {
        inline else => |p| {
            const form = FloatForm(p);
            // Known bug: the PD form reads a register even when the source is
            // memory.
            const src: form.Lanes = if (p == .p66) @bitCast(cpu.xmm[insn.op1_reg]) else form.source(cpu, insn);
            var r: form.Lanes = @bitCast(cpu.xmm[insn.op0_reg]);
            // Plain IEEE division: rcp/rsqrt of +/-0 is +/-Inf on hardware
            // (sign preserved), never 0; a zero branch here turned it into a
            // finite 0 a guest's comparisons then treat as a real value.
            for (r[0..form.active], src[0..form.active]) |*d, f| d.* = switch (op) {
                .sqrt => @sqrt(f),
                .rsqrt => 1.0 / @sqrt(f),
                .rcp => 1.0 / f,
            };
            cpu.xmm[insn.op0_reg] = @bitCast(r);
        },
    }
}

const BinOp = enum { add, sub, mul, div, min, max };

fn execBinFloat(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix, op: BinOp) void {
    switch (pfx) {
        inline else => |p| {
            const form = FloatForm(p);
            const src = form.source(cpu, insn);
            var r: form.Lanes = @bitCast(cpu.xmm[insn.op0_reg]);
            for (r[0..form.active], src[0..form.active]) |*d, b| d.* = applyBinOp(form.Lane, d.*, b, op);
            cpu.xmm[insn.op0_reg] = @bitCast(r);
        },
    }
}

fn applyBinOp(comptime T: type, a: T, b: T, op: BinOp) T {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        // MINPS/MAXPS (and PD twins) return the SECOND operand when either
        // is NaN or they compare equal: MIN is `(a < b) ? a : b`, MAX is
        // `(a > b) ? a : b`. Either form yields b whenever the comparison
        // is false, which covers NaN in either slot and the equal case,
        // so a NaN source propagates instead of being silently dropped.
        // Zig's @min/@max return the non-NaN operand either way.
        .min => if (a < b) a else b,
        .max => if (a > b) a else b,
    };
}

fn execConvertFloat(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix) void {
    const dst = insn.op0_reg;
    switch (pfx) {
        .pF3 => { // CVTSS2SD
            const f: f32 = @bitCast(readXmm(u32, cpu, insn, 1));
            setLow(cpu, dst, @as(u64, @bitCast(@as(f64, f))));
        },
        .pF2 => { // CVTSD2SS
            const d: f64 = @bitCast(readXmm(u64, cpu, insn, 1));
            setLow(cpu, dst, @as(u32, @bitCast(@as(f32, @floatCast(d)))));
        },
        .p66 => { // CVTPD2PS
            const d: [2]f64 = @bitCast(readXmm(u128, cpu, insn, 1));
            cpu.xmm[dst] = @bitCast([4]f32{ @floatCast(d[0]), @floatCast(d[1]), 0, 0 });
        },
        .none => { // CVTPS2PD
            const f: [4]f32 = @bitCast(readXmm(u128, cpu, insn, 1));
            cpu.xmm[dst] = @bitCast([2]f64{ f[0], f[1] });
        },
    }
}

fn execConvertDqPs(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix) void {
    const src = readXmm(u128, cpu, insn, 1);
    const fs: [4]f32 = @bitCast(src);
    cpu.xmm[insn.op0_reg] = switch (pfx) {
        .none => blk: { // CVTDQ2PS
            const ints: [4]i32 = @bitCast(src);
            break :blk @bitCast([4]f32{ @floatFromInt(ints[0]), @floatFromInt(ints[1]), @floatFromInt(ints[2]), @floatFromInt(ints[3]) });
        },
        .p66 => floatsToI32(f32, mxcsrRc(cpu), &fs), // CVTPS2DQ (round per MXCSR)
        .pF3 => floatsToI32(f32, 0b11, &fs), // CVTTPS2DQ (truncate)
        .pF2 => return,
    };
}

fn execConvertE6(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix) void {
    const src = readXmm(u128, cpu, insn, 1);
    const ds: [2]f64 = @bitCast(src);
    cpu.xmm[insn.op0_reg] = switch (pfx) {
        .p66 => floatsToI32(f64, mxcsrRc(cpu), &ds), // CVTPD2DQ (round per MXCSR)
        .pF2 => floatsToI32(f64, 0b11, &ds), // CVTTPD2DQ (truncate)
        .pF3 => blk: { // CVTDQ2PD
            const ints: [4]i32 = @bitCast(src);
            break :blk @bitCast([2]f64{ @floatFromInt(ints[0]), @floatFromInt(ints[1]) });
        },
        .none => return,
    };
}

/// CMPPS/CMPPD/CMPSS/CMPSD: all ones in each lane where the predicate holds.
fn execCmpFloat(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix) void {
    const pred: u3 = @truncate(insn.imm);
    switch (pfx) {
        inline else => |p| {
            const form = FloatForm(p);
            const a: form.Lanes = @bitCast(cpu.xmm[insn.op0_reg]);
            const b = form.source(cpu, insn);
            var r: [a.len]form.Bits = @bitCast(cpu.xmm[insn.op0_reg]);
            for (r[0..form.active], a[0..form.active], b[0..form.active]) |*d, x, y| {
                d.* = if (cmpFloat(form.Lane, x, y, pred)) std.math.maxInt(form.Bits) else 0;
            }
            cpu.xmm[insn.op0_reg] = @bitCast(r);
        },
    }
}

// Bitwise 128-bit ops

const BitwiseOp = enum { @"and", @"or", xor, andn };

fn execBitwise128(cpu: *Cpu, insn: *const Instruction, op: BitwiseOp) void {
    const dst = insn.op0_reg;
    switch (getPrefix(insn)) {
        .none, .p66 => cpu.xmm[dst] = bitwise(cpu.xmm[dst], readXmm(u128, cpu, insn, 1), op),
        .pF3, .pF2 => cpu.setMmx(dst, bitwise(cpu.getMmx(dst), readXmm(u64, cpu, insn, 1), op)), // MMX
    }
}

fn bitwise(a: anytype, b: @TypeOf(a), op: BitwiseOp) @TypeOf(a) {
    return switch (op) {
        .@"and" => a & b,
        .@"or" => a | b,
        .xor => a ^ b,
        .andn => ~a & b,
    };
}

// Packed integer operations

/// Applies `op(total, dst, src, args...)` to the operands' `total` bytes: 16
/// from XMM under a 66 prefix, 8 from MMX otherwise.
inline fn execPacked(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix, comptime op: anytype, args: anytype) void {
    const dst = insn.op0_reg;
    if (pfx == .p66) {
        const a: [16]u8 = @bitCast(cpu.xmm[dst]);
        const b: [16]u8 = @bitCast(readXmm(u128, cpu, insn, 1));
        cpu.xmm[dst] = @bitCast(@call(.auto, op, .{ 16, a, b } ++ args));
    } else {
        const a: [8]u8 = @bitCast(cpu.getMmx(dst));
        const b: [8]u8 = @bitCast(readXmm(u64, cpu, insn, 1));
        cpu.setMmx(dst, @bitCast(@call(.auto, op, .{ 8, a, b } ++ args)));
    }
}

const IntOp = enum { add, sub, mullo, mulhi, mulhu, adds, subs, addus, subus, minu, maxu, mins, maxs, avg, eq, gt };

fn intBinOp(comptime total: comptime_int, a_bytes: [total]u8, b_bytes: [total]u8, comptime elem: comptime_int, op: IntOp) [total]u8 {
    const U = @Int(.unsigned, elem * 8);
    const S = @Int(.signed, elem * 8);
    const WideU = @Int(.unsigned, elem * 16);
    const WideS = @Int(.signed, elem * 16);
    const a_lanes: [total / elem]U = @bitCast(a_bytes);
    const b_lanes: [total / elem]U = @bitCast(b_bytes);
    var r: [total / elem]U = undefined;
    for (&r, a_lanes, b_lanes) |*d, a, b| {
        const sa: S = @bitCast(a);
        const sb: S = @bitCast(b);
        d.* = switch (op) {
            .add => a +% b,
            .sub => a -% b,
            .mullo => a *% b,
            .mulhi => @truncate(@as(WideU, @bitCast(@as(WideS, sa) * sb)) >> (elem * 8)),
            .mulhu => @truncate((@as(WideU, a) * b) >> (elem * 8)),
            .adds => @bitCast(sa +| sb),
            .subs => @bitCast(sa -| sb),
            .addus => a +| b,
            .subus => a -| b,
            .minu => @min(a, b),
            .maxu => @max(a, b),
            .mins => @bitCast(@min(sa, sb)),
            .maxs => @bitCast(@max(sa, sb)),
            .avg => @truncate((@as(WideU, a) + b + 1) >> 1),
            .eq => if (a == b) std.math.maxInt(U) else 0,
            .gt => if (sa > sb) std.math.maxInt(U) else 0,
        };
    }
    return @bitCast(r);
}

/// PACKSS/PACKUS: the lanes of `a` then `b`, saturated from `From` to `To`.
fn narrow(comptime total: comptime_int, a: [total]u8, b: [total]u8, comptime From: type, comptime To: type) [total]u8 {
    const wide: [2 * total / @sizeOf(From)]From = @bitCast(a ++ b);
    var r: [wide.len]To = undefined;
    for (&r, wide) |*d, v| d.* = std.math.lossyCast(To, v);
    return @bitCast(r);
}

/// PUNPCKL/PUNPCKH: alternates `elem`-byte lanes from the low or high halves.
fn interleave(comptime total: comptime_int, a: [total]u8, b: [total]u8, comptime elem: comptime_int, comptime high: bool) [total]u8 {
    const pairs = total / (elem * 2);
    const offset = if (high) pairs * elem else 0;
    var result: [total]u8 = undefined;
    for (0..pairs) |i| {
        const dst_off = i * elem * 2;
        @memcpy(result[dst_off..][0..elem], a[offset + i * elem ..][0..elem]);
        @memcpy(result[dst_off + elem ..][0..elem], b[offset + i * elem ..][0..elem]);
    }
    return result;
}

/// PMULUDQ: full product of the even dword lanes.
fn mulEven(comptime total: comptime_int, a: [total]u8, b: [total]u8) [total]u8 {
    var r: [total / 8]u64 = @bitCast(a);
    const src: [total / 8]u64 = @bitCast(b);
    for (&r, src) |*d, y| d.* = @as(u64, @as(u32, @truncate(d.*))) * @as(u32, @truncate(y));
    return @bitCast(r);
}

/// PMADDWD: sums of adjacent word products.
fn mulAdd(comptime total: comptime_int, a: [total]u8, b: [total]u8) [total]u8 {
    const x: [total / 2]i16 = @bitCast(a);
    const y: [total / 2]i16 = @bitCast(b);
    var r: [total / 4]i32 = undefined;
    for (&r, 0..) |*d, i| d.* = @as(i32, x[i * 2]) * y[i * 2] + @as(i32, x[i * 2 + 1]) * y[i * 2 + 1];
    return @bitCast(r);
}

/// PSADBW: sum of absolute byte differences in each quadword.
fn sumAbsDiff(comptime total: comptime_int, a: [total]u8, b: [total]u8) [total]u8 {
    var r: [total / 8]u64 = @splat(0);
    for (a, b, 0..) |x, y, i| r[i / 8] += @max(x, y) - @min(x, y);
    return @bitCast(r);
}

/// The sign bit of each `Lane`, gathered from bit 0 up.
fn signMask(comptime Lane: type, val: anytype) u32 {
    const lanes: [@sizeOf(@TypeOf(val)) / @sizeOf(Lane)]Lane = @bitCast(val);
    var mask: u32 = 0;
    for (lanes, 0..) |v, i| mask |= @as(u32, @intCast(v >> (@bitSizeOf(Lane) - 1))) << @intCast(i);
    return mask;
}

/// Picks four lanes by the 2-bit fields of `imm`.
fn shuffle4(comptime T: type, src: [4]T, imm: u8) [4]T {
    return .{ src[imm & 3], src[(imm >> 2) & 3], src[(imm >> 4) & 3], src[(imm >> 6) & 3] };
}

// Shift operations

const ShiftKind = enum { sll, srl, sra };

/// PSLL/PSRL/PSRA of a register by one count for every lane.
fn execShift(cpu: *Cpu, pfx: SsePrefix, dst: u3, count: u64, comptime elem: comptime_int, kind: ShiftKind) void {
    if (pfx == .p66) {
        cpu.xmm[dst] = @bitCast(shiftImpl(16, elem, @bitCast(cpu.xmm[dst]), count, kind));
    } else {
        cpu.setMmx(dst, @bitCast(shiftImpl(8, elem, @bitCast(cpu.getMmx(dst)), count, kind)));
    }
}

fn execGroupShift(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix, comptime elem: comptime_int) void {
    if (!insn.has_modrm or insn.op0_kind != .reg) return;
    const kind: ShiftKind = switch (insn.modrm_reg) {
        2 => .srl,
        4 => .sra,
        6 => .sll,
        else => return,
    };
    execShift(cpu, pfx, insn.op0_reg, insn.imm, elem, kind);
}

fn shiftImpl(comptime total: comptime_int, comptime elem: comptime_int, data: [total]u8, count: u64, kind: ShiftKind) [total]u8 {
    const bits = elem * 8;
    const S = @Int(.signed, bits);
    var lanes: [total / elem]@Int(.unsigned, bits) = @bitCast(data);
    // A count of the lane width or more leaves zero, or the sign for SRA.
    for (&lanes) |*v| v.* = switch (kind) {
        .sll => if (count < bits) v.* << @intCast(count) else 0,
        .srl => if (count < bits) v.* >> @intCast(count) else 0,
        .sra => @bitCast(@as(S, @bitCast(v.*)) >> @intCast(@min(count, bits - 1))),
    };
    return @bitCast(lanes);
}

/// ADDSUBPD (66 0F D0) / ADDSUBPS (F2 0F D0): even lanes dst+src, odd lanes
/// dst-src — the alternating pair the `.add`/`.sub` arms of execBinFloat use.
fn execAddsub(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix) void {
    const dst = insn.op0_reg;
    if (pfx == .pF2) { // ADDSUBPS
        const a: [4]f32 = @bitCast(cpu.xmm[dst]);
        const b: [4]f32 = @bitCast(readXmm(u128, cpu, insn, 1));
        cpu.xmm[dst] = @bitCast([4]f32{ a[0] + b[0], a[1] - b[1], a[2] + b[2], a[3] - b[3] });
    } else { // ADDSUBPD
        const a: [2]f64 = @bitCast(cpu.xmm[dst]);
        const b: [2]f64 = @bitCast(readXmm(u128, cpu, insn, 1));
        cpu.xmm[dst] = @bitCast([2]f64{ a[0] + b[0], a[1] - b[1] });
    }
}

/// MASKMOVDQU (66 0F F7) / MASKMOVQ (0F F7): store to DS:EDI each byte of
/// src where the matching mask byte's sign bit is set. Source is the ModRM
/// reg operand (op0), mask is the r/m operand (op1). EDI resolves through
/// mem_seg like the string ops in execute.zig resolve theirs.
fn execMaskmov(cpu: *Cpu, insn: *const Instruction, pfx: SsePrefix) void {
    const addr = cpu.resolveSegmentAddress(insn.mem_seg, cpu.edi);
    const xmm = pfx == .p66;
    const src: [16]u8 = @bitCast(if (xmm) cpu.xmm[insn.op0_reg] else @as(u128, cpu.getMmx(insn.op0_reg)));
    const mask: [16]u8 = @bitCast(if (xmm) readXmm(u128, cpu, insn, 1) else @as(u128, readXmm(u64, cpu, insn, 1)));
    for (0..if (xmm) 16 else 8) |i| {
        if (mask[i] & 0x80 != 0) cpu.memory.write8(addr +% @as(u32, @intCast(i)), src[i]);
    }
}

// Tests

const testing = std.testing;

test "floatToI32: rounding modes" {
    try testing.expectEqual(@as(u32, 2), floatToI32(f64, 0b00, 1.5)); // nearest-even
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), floatToI32(f64, 0b01, -2.1)); // down
    try testing.expectEqual(@as(u32, 3), floatToI32(f64, 0b10, 2.1)); // up
    try testing.expectEqual(@as(u32, 2), floatToI32(f64, 0b11, 2.9)); // truncate
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -2))), floatToI32(f64, 0b11, -2.9));
}

test "floatToI32: NaN and out-of-range yield integer indefinite" {
    const indefinite: u32 = 0x8000_0000;
    try testing.expectEqual(indefinite, floatToI32(f64, 0b00, std.math.nan(f64)));
    try testing.expectEqual(indefinite, floatToI32(f64, 0b00, std.math.inf(f64)));
    try testing.expectEqual(indefinite, floatToI32(f64, 0b00, 2147483648.0));
    try testing.expectEqual(indefinite, floatToI32(f64, 0b00, -2147483649.0));
    try testing.expectEqual(indefinite, floatToI32(f32, 0b11, 3e9));
}

test "applyBinOp: division by zero follows IEEE, not zero" {
    // Hardware DIVPS/DIVPD: x/+0 is +/-Inf (sign of x), 0/0 is NaN. A guest
    // branching on `result == HUGE_VAL` or an infinity check never fires on
    // a fabricated 0, and a later reciprocal reads 0 as a real value.
    try testing.expectEqual(std.math.inf(f32), applyBinOp(f32, 5.0, 0.0, .div));
    try testing.expectEqual(-std.math.inf(f64), applyBinOp(f64, -5.0, 0.0, .div));
    try testing.expectEqual(@as(f32, 2.5), applyBinOp(f32, 5.0, 2.0, .div));
    try testing.expect(std.math.isNan(applyBinOp(f32, 0.0, 0.0, .div)));
}

test "applyBinOp: MIN/MAX return the second operand on NaN, like hardware" {
    const nan32 = std.math.nan(f32);
    const nan64 = std.math.nan(f64);
    // MINPS/MAXPS: a NaN in either operand yields the second operand, so a
    // NaN source lane propagates and a NaN destination lane is replaced by
    // the source. Zig @min/@max returned the finite operand in both slots,
    // silently erasing NaN -- a guest branching on NaN took the wrong path.
    try testing.expect(std.math.isNan(applyBinOp(f32, 1.0, nan32, .min)));
    try testing.expectEqual(@as(f32, 1.0), applyBinOp(f32, nan32, 1.0, .min));
    try testing.expect(std.math.isNan(applyBinOp(f32, 1.0, nan32, .max)));
    try testing.expectEqual(@as(f32, 1.0), applyBinOp(f32, nan32, 1.0, .max));
    try testing.expect(std.math.isNan(applyBinOp(f64, 1.0, nan64, .min)));
    try testing.expectEqual(@as(f64, 1.0), applyBinOp(f64, nan64, 1.0, .max));
    try testing.expectEqual(@as(f32, 1.0), applyBinOp(f32, 2.0, 1.0, .min));
    try testing.expectEqual(@as(f32, 1.0), applyBinOp(f32, 1.0, 2.0, .min));
    try testing.expectEqual(@as(f32, 2.0), applyBinOp(f32, 1.0, 2.0, .max));
    try testing.expectEqual(@as(f32, 2.0), applyBinOp(f32, 2.0, 1.0, .max));
    const neg_zero: f32 = -@as(f32, 0.0);
    try testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(applyBinOp(f32, neg_zero, 0.0, .min))));
    try testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(applyBinOp(f32, 0.0, neg_zero, .min))));
    try testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(applyBinOp(f32, neg_zero, 0.0, .max))));
}

test "execUnaryFloat: reciprocal of zero is IEEE infinity, not zero" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    // The PS path reads its source through op1_reg, so the source register
    // has to be named here or the lane under test comes from the destination register.
    const insn = &decoder.Instruction{
        .opcode = 0x0F53,
        .length = 4,
        .has_modrm = true,
        .modrm_reg = 1,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    cpu.xmm[1] = @bitCast(@as(u128, 0)); // all-zero source: +0.0 in every lane
    // The destination is written in full, so seeding it proves the
    // infinities come from the division rather than a register never touched.
    cpu.xmm[0] = @bitCast([4]f32{ std.math.nan(f32), 1.0, 2.0, 3.0 });
    execUnaryFloat(&cpu, insn, .none, .rcp);
    const r: [4]f32 = @bitCast(cpu.xmm[0]);
    for (r) |lane| try testing.expectEqual(std.math.inf(f32), lane);
    execUnaryFloat(&cpu, insn, .none, .rsqrt);
    const q: [4]f32 = @bitCast(cpu.xmm[0]);
    for (q) |lane| try testing.expectEqual(std.math.inf(f32), lane);
}

test "execUnaryFloat SD and PD: scalar lanes and untouched lanes" {
    // SD: only lane 0 of the f64 pair changes; rcp/rsqrt of -0 is -Inf
    // (sign preserved), matching hardware.
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    const insn = &decoder.Instruction{
        .opcode = 0x0F53,
        .length = 4,
        .has_modrm = true,
        .modrm_reg = 1,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    cpu.xmm[1] = @bitCast([2]f64{ -0.0, 0 }); // -0.0 in lane 0
    cpu.xmm[0] = @bitCast([2]f64{ 9.0, 7.0 });
    execUnaryFloat(&cpu, insn, .pF2, .rcp);
    var r: [2]f64 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(-std.math.inf(f64), r[0]);
    try testing.expectEqual(@as(f64, 7.0), r[1]); // high lane untouched
    execUnaryFloat(&cpu, insn, .pF2, .rsqrt);
    r = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(-std.math.inf(f64), r[0]);
    try testing.expectEqual(@as(f64, 7.0), r[1]);

    // PD: lane 0 = 4 (rcp 0.25, rsqrt 0.5), lane 1 = -0.25 (rcp -4, rsqrt NaN).
    const src = [2]f64{ 4.0, -0.25 };
    cpu.xmm[1] = @bitCast(src);
    execUnaryFloat(&cpu, insn, .p66, .rcp);
    var q: [2]f64 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f64, 0.25), q[0]);
    try testing.expectEqual(@as(f64, -4.0), q[1]);
    execUnaryFloat(&cpu, insn, .p66, .rsqrt);
    q = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f64, 0.5), q[0]);
    try testing.expect(std.math.isNan(q[1]));
}

test "execUnaryFloat SS: scalar lane only, high lanes untouched" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    const insn = &decoder.Instruction{
        .opcode = 0x0F53,
        .length = 4,
        .has_modrm = true,
        .modrm_reg = 1,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    cpu.xmm[1] = @bitCast([4]f32{ 0, 0, 0, 0 }); // +0.0 scalar
    cpu.xmm[0] = @bitCast([4]f32{ 9.0, 7.0, 5.0, 3.0 });
    execUnaryFloat(&cpu, insn, .pF3, .rcp);
    const r: [4]f32 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(std.math.inf(f32), r[0]);
    try testing.expectEqual(@as(f32, 7.0), r[1]);
    try testing.expectEqual(@as(f32, 5.0), r[2]);
    try testing.expectEqual(@as(f32, 3.0), r[3]);
}

test "execBinFloat SS and SD: scalar lane only, high lanes untouched" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    const insn = &decoder.Instruction{
        .opcode = 0x0F58,
        .length = 4,
        .has_modrm = true,
        .modrm_reg = 1,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    // SS add: lane 0 = 1.5 + 2.25; lanes 1..3 keep their seeded values.
    cpu.xmm[0] = @bitCast([4]f32{ 1.5, 7.0, 5.0, 3.0 });
    cpu.xmm[1] = @bitCast([4]f32{ 2.25, 100.0, 100.0, 100.0 });
    execBinFloat(&cpu, insn, .pF3, .add);
    const rf: [4]f32 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f32, 3.75), rf[0]);
    try testing.expectEqual(@as(f32, 7.0), rf[1]);
    try testing.expectEqual(@as(f32, 5.0), rf[2]);
    try testing.expectEqual(@as(f32, 3.0), rf[3]);

    // SD mul: lane 0 = 1.5 * 4; lane 1 untouched.
    cpu.xmm[0] = @bitCast([2]f64{ 1.5, 7.0 });
    cpu.xmm[1] = @bitCast([2]f64{ 4.0, 100.0 });
    execBinFloat(&cpu, insn, .pF2, .mul);
    const rd: [2]f64 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f64, 6.0), rd[0]);
    try testing.expectEqual(@as(f64, 7.0), rd[1]);
}

test "execUnaryFloat: reciprocal and rsqrt of a non-zero lane compute it" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    const insn = &decoder.Instruction{
        .opcode = 0x0F53,
        .length = 4,
        .has_modrm = true,
        .modrm_reg = 1,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    const src = [4]f32{ 4.0, -0.5, 0.25, 16.0 };
    cpu.xmm[1] = @bitCast(src);
    cpu.xmm[0] = 0;

    execUnaryFloat(&cpu, insn, .none, .rcp);
    const r: [4]f32 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f32, 0.25), r[0]);
    try testing.expectEqual(@as(f32, -2.0), r[1]);
    try testing.expectEqual(@as(f32, 4.0), r[2]);
    try testing.expectEqual(@as(f32, 0.0625), r[3]);

    execUnaryFloat(&cpu, insn, .none, .rsqrt);
    const q: [4]f32 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f32, 0.5), q[0]);
    try testing.expect(std.math.isNan(q[1])); // 1/sqrt of a negative is NaN
    try testing.expectEqual(@as(f32, 2.0), q[2]);
    try testing.expectEqual(@as(f32, 0.25), q[3]);
}

test "CVTPI2PS converts both packed MMX i32 lanes and leaves the high lanes" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    const insn = &decoder.Instruction{
        .opcode = 0x0F2A,
        .length = 3,
        .has_modrm = true,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    cpu.setMmx(1, @bitCast([2]i32{ -2, 7 }));
    cpu.xmm[0] = @bitCast([4]f32{ 9.0, 9.0, 3.5, -1.25 });
    execute(&cpu, insn);
    const r: [4]f32 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f32, -2.0), r[0]);
    try testing.expectEqual(@as(f32, 7.0), r[1]);
    try testing.expectEqual(@as(f32, 3.5), r[2]);
    try testing.expectEqual(@as(f32, -1.25), r[3]);
}

test "MASKMOVDQU stores only mask-sign bytes to EDI and LDDQU loads unaligned" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0xEE);
    cpu.memory = .{ .base = &mem };
    cpu.edi = 4;
    // MASKMOVDQU xmm1, xmm2 (66 0F F7): src=op0 reg 1, mask=op1 reg 2.
    const mm = &decoder.Instruction{
        .opcode = 0x0FF7,
        .length = 4,
        .has_modrm = true,
        .operand_size_override = true,
        .op0_kind = .reg,
        .op0_reg = 1,
        .op1_kind = .reg,
        .op1_reg = 2,
    };
    cpu.xmm[1] = @bitCast([16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });
    cpu.xmm[2] = @bitCast([16]u8{ 0x80, 0, 0xFF, 0, 0x80, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x80 });
    execute(&cpu, mm);
    try testing.expectEqual(@as(u8, 1), mem[4]);
    try testing.expectEqual(@as(u8, 0xEE), mem[5]);
    try testing.expectEqual(@as(u8, 3), mem[6]);
    try testing.expectEqual(@as(u8, 0xEE), mem[7]);
    try testing.expectEqual(@as(u8, 5), mem[8]);
    try testing.expectEqual(@as(u8, 0xEE), mem[9]);
    try testing.expectEqual(@as(u8, 0xEE), mem[10]);
    try testing.expectEqual(@as(u8, 8), mem[11]);
    try testing.expectEqual(@as(u8, 16), mem[19]);

    // LDDQU xmm0, m128 at odd address 5 (F2 0F F0): unaligned load via read128.
    @memset(&mem, 0);
    @memcpy(mem[5..9], "abcd");
    const lddqu = &decoder.Instruction{
        .opcode = 0x0FF0,
        .length = 5,
        .has_modrm = true,
        .repne = true,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .mem,
        .op1_reg = 0,
        .mem_base = 0xF,
        .mem_disp = 5,
    };
    execute(&cpu, lddqu);
    const loaded: [16]u8 = @bitCast(cpu.xmm[0]);
    try testing.expectEqualSlices(u8, "abcd", loaded[0..4]);
}

test "ADDSUBPS/ADDSUBPD alternate add and sub per lane" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    cpu.xmm[0] = @bitCast([4]f32{ 10, 10, 10, 10 });
    cpu.xmm[1] = @bitCast([4]f32{ 1, 2, 3, 4 });
    const ps = &decoder.Instruction{
        .opcode = 0x0FD0,
        .length = 4,
        .has_modrm = true,
        .repne = true,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    execute(&cpu, ps);
    const r: [4]f32 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f32, 11), r[0]);
    try testing.expectEqual(@as(f32, 8), r[1]);
    try testing.expectEqual(@as(f32, 13), r[2]);
    try testing.expectEqual(@as(f32, 6), r[3]);

    cpu.xmm[0] = @bitCast([2]f64{ 10, 10 });
    cpu.xmm[1] = @bitCast([2]f64{ 1, 2 });
    const pd = &decoder.Instruction{
        .opcode = 0x0FD0,
        .length = 5,
        .has_modrm = true,
        .operand_size_override = true,
        .op0_kind = .reg,
        .op0_reg = 0,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    execute(&cpu, pd);
    const d: [2]f64 = @bitCast(cpu.xmm[0]);
    try testing.expectEqual(@as(f64, 11), d[0]);
    try testing.expectEqual(@as(f64, 8), d[1]);
}

test "CVTPS2PI rounds and CVTTPS2PI truncates the two low lanes into MMX" {
    var cpu = Cpu{ .memory = undefined };
    var mem: [64]u8 = @splat(0);
    cpu.memory = .{ .base = &mem };
    const round = &decoder.Instruction{
        .opcode = 0x0F2D,
        .length = 3,
        .has_modrm = true,
        .op0_kind = .reg,
        .op0_reg = 2,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    cpu.xmm[1] = @bitCast([4]f32{ 1.9, -1.9, 100.0, 100.0 });
    cpu.setMmx(2, 0);
    execute(&cpu, round);
    const rounded: [2]i32 = @bitCast(cpu.getMmx(2));
    try testing.expectEqual(@as(i32, 2), rounded[0]);
    try testing.expectEqual(@as(i32, -2), rounded[1]);

    const trunc = &decoder.Instruction{
        .opcode = 0x0F2C,
        .length = 3,
        .has_modrm = true,
        .op0_kind = .reg,
        .op0_reg = 2,
        .op1_kind = .reg,
        .op1_reg = 1,
    };
    cpu.setMmx(2, 0);
    execute(&cpu, trunc);
    const truncated: [2]i32 = @bitCast(cpu.getMmx(2));
    try testing.expectEqual(@as(i32, 1), truncated[0]);
    try testing.expectEqual(@as(i32, -1), truncated[1]);
}
