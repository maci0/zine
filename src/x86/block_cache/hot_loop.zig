//! Zero-BTB-mispredict 16-slot unrolled self-loop execution engine and bulk
//! streaming loop accelerators for Tier 1 (`block_cache`) on WASM, x86, and AArch64.
//!
//! On WebAssembly, the main 240-arm `.dispatch` switch forces every bytecode op
//! through a single `br_table` indirect jump (~90% BTB misprediction rate).
//! Unrolling a self-loop's body via `inline for (0..MAX_HOT_LOOP_OPS)` gives
//! every instruction slot its own host `br_table` PC (~100% BTB hit rate) and
//! eliminates outer-loop register spills on all architectures.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const ir = @import("ir.zig");
const mem_ops = @import("mem_ops.zig");
const fp_ops = @import("fp_ops.zig");

const Cpu = cpu_mod.Cpu;
const Tag = ir.Tag;
const Op = ir.Op;
const BlockCache = ir.BlockCache;
const HotLoopBlock = ir.HotLoopBlock;
const MAX_HOT_LOOP_OPS = ir.MAX_HOT_LOOP_OPS;

/// Returns true if `tag` is supported inside `execHotAluLoop` (pure flagless register ALU).
pub fn isHotAluOp(tag: Tag) bool {
    return switch (tag) {
        .mov_rr,
        .mov_ri,
        .add_rr_nf,
        .sub_rr_nf,
        .xor_rr_nf,
        .and_rr_nf,
        .or_rr_nf,
        .imul_rr_nf,
        .add_ri_nf,
        .xor_ri_nf,
        .and_ri_nf,
        .or_ri_nf,
        .imul_rri_nf,
        .shl_ri_nf,
        .shr_ri_nf,
        .sar_ri_nf,
        .shl_rcl_nf,
        .shr_rcl_nf,
        .sar_rcl_nf,
        .neg_r_nf,
        .not_r,
        .inc_r_nf,
        .dec_r_nf,
        .cdq,
        .movzx8_rr,
        .movzx16_rr,
        .movsx8_rr,
        .movsx16_rr,
        .xchg_rr,
        .add_r_acc_nf,
        .sub_r_acc_nf,
        .xor_r_acc_nf,
        .and_r_acc_nf,
        .or_r_acc_nf,
        .imul_r_acc_nf,
        .xor_acc_r_nf,
        .shr_acc_i_nf,
        .sar_acc_i_nf,
        .shl_acc_i_nf,
        .lea_r_acc_d,
        .lea_r_acc_d_shr1,
        .lea_r_acc_d_sar1,
        .sub_r_acc_add_i,
        .lea_bd,
        .lea_bisd,
        .lea_isd,
        .imul_add_rr_nf,
        .add_xor_rr_nf,
        .sub_add_ri_nf,
        .mov_shr_ri_nf,
        .mov_sar_ri_nf,
        .mov_shl_ri_nf,
        .mov_xor_rr_nf,
        .mov_sub_rr_nf,
        .lea_bisd_shr1,
        .lea_bisd_sar1,
        .mov_dec_r_nf,
        => true,
        else => false,
    };
}

/// Returns true if `tag` is supported inside `execHotMemLoop` (ALU + loads/stores + SSE2 FP/SIMD).
pub fn isHotMemOp(tag: Tag) bool {
    if (isHotAluOp(tag)) return true;
    return switch (tag) {
        .load32_bd,
        .load32_abs,
        .load32_bisd,
        .load32_isd,
        .store32_bd,
        .store32_bisd,
        .store32_isd,
        .load8z_bd,
        .load8z_bisd,
        .load8z_isd,
        .load16z_bd,
        .load16z_bisd,
        .load16z_isd,
        .store8_bd_lo,
        .store8_bisd_lo,
        .add_r_m32_nf,
        .sub_r_m32_nf,
        .xor_r_m32_nf,
        .sse_load128_bd,
        .sse_store128_bd,
        .sse_load64_bd,
        .sse_store64_bd,
        .sse_movd_load_bd,
        .sse_movd_store_bd,
        .sse_pxor_rr,
        .sse_punpcklbw_rr,
        .sse_punpcklwd_rr,
        .sse_paddd_rr,
        .sse_psrad_ri,
        .sse_pshufd_ri,
        .sse_mov_ext,
        .sse_fp_rr,
        .sse_fp_mem,
        => true,
        else => false,
    };
}

/// Returns true if `tag` is a flag-killing self-loop terminator supported by `execHot*Loop`.
pub fn isHotLoopTerminator(op: Op) bool {
    // Only wrap loops whose header kills flags (`c & 0x80 != 0`) so no per-iteration flag updates are needed.
    if ((op.c & 0x80) == 0) return false;
    return switch (op.tag) {
        .dec_jnz_loop,
        .mov_dec_jnz_loop,
        .add_ri_dec_jnz_loop,
        .add_ri_jnz_loop,
        .inc_jnz_loop,
        .cmp_ri_jcc_loop,
        .cmp_ri_jb_loop,
        .cmp_ri_jne_loop,
        .cmp_ri_jl_loop,
        .cmp_rr_jcc_loop,
        .add_rr_cmp_ri_jcc_loop,
        .add_rr_cmp_ri_jb_loop,
        .inc_cmp_ri_jcc_loop,
        .inc_cmp_ri_jb_loop,
        .inc_cmp_ri_jne_loop,
        => true,
        else => false,
    };
}

inline fn stepAluOp(regs: *[8]u32, acc: *u32, op: Op) bool {
    switch (op.tag) {
        .halt => return false, // sentinel: end of body
        .mov_rr => {
            acc.* = regs[@as(u3, @truncate(op.b))];
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .mov_ri => {
            acc.* = @bitCast(op.imm);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .add_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] +% regs[@as(u3, @truncate(op.b))];
            regs[d] = acc.*;
        },
        .sub_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] -% regs[@as(u3, @truncate(op.b))];
            regs[d] = acc.*;
        },
        .xor_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] ^ regs[@as(u3, @truncate(op.b))];
            regs[d] = acc.*;
        },
        .and_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] & regs[@as(u3, @truncate(op.b))];
            regs[d] = acc.*;
        },
        .or_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] | regs[@as(u3, @truncate(op.b))];
            regs[d] = acc.*;
        },
        .imul_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] *% regs[@as(u3, @truncate(op.b))];
            regs[d] = acc.*;
        },
        .add_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] +% @as(u32, @bitCast(op.imm));
            regs[d] = acc.*;
        },
        .xor_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] ^ @as(u32, @bitCast(op.imm));
            regs[d] = acc.*;
        },
        .and_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] & @as(u32, @bitCast(op.imm));
            regs[d] = acc.*;
        },
        .or_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] | @as(u32, @bitCast(op.imm));
            regs[d] = acc.*;
        },
        .imul_rri_nf => {
            acc.* = regs[@as(u3, @truncate(op.b))] *% @as(u32, @bitCast(op.imm));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .shl_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] << @truncate(@as(u32, @bitCast(op.imm)));
            regs[d] = acc.*;
        },
        .shr_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] >> @truncate(@as(u32, @bitCast(op.imm)));
            regs[d] = acc.*;
        },
        .sar_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = @bitCast(@as(i32, @bitCast(regs[d])) >> @truncate(@as(u32, @bitCast(op.imm))));
            regs[d] = acc.*;
        },
        .shl_rcl_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] << @truncate(regs[1]);
            regs[d] = acc.*;
        },
        .shr_rcl_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] >> @truncate(regs[1]);
            regs[d] = acc.*;
        },
        .sar_rcl_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = @bitCast(@as(i32, @bitCast(regs[d])) >> @truncate(regs[1]));
            regs[d] = acc.*;
        },
        .neg_r_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = 0 -% regs[d];
            regs[d] = acc.*;
        },
        .not_r => {
            const d: u3 = @truncate(op.a);
            acc.* = ~regs[d];
            regs[d] = acc.*;
        },
        .inc_r_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] +% 1;
            regs[d] = acc.*;
        },
        .dec_r_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] -% 1;
            regs[d] = acc.*;
        },
        .cdq => {
            regs[2] = @bitCast(@as(i32, @bitCast(regs[0])) >> 31);
        },
        .movzx8_rr => {
            acc.* = mem_ops.getReg8(regs, @truncate(op.b));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .movzx16_rr => {
            acc.* = regs[@as(u3, @truncate(op.b))] & 0xFFFF;
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .movsx8_rr => {
            acc.* = cpu_mod.signExtend8to32(mem_ops.getReg8(regs, @truncate(op.b)));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .movsx16_rr => {
            acc.* = cpu_mod.signExtend16to32(@truncate(regs[@as(u3, @truncate(op.b))]));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .xchg_rr => {
            const a_idx: u3 = @truncate(op.a);
            const b_idx: u3 = @truncate(op.b);
            const tmp = regs[a_idx];
            regs[a_idx] = regs[b_idx];
            regs[b_idx] = tmp;
        },
        .add_r_acc_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] +% acc.*;
            regs[d] = acc.*;
        },
        .sub_r_acc_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] -% acc.*;
            regs[d] = acc.*;
        },
        .xor_r_acc_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] ^ acc.*;
            regs[d] = acc.*;
        },
        .and_r_acc_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] & acc.*;
            regs[d] = acc.*;
        },
        .or_r_acc_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] | acc.*;
            regs[d] = acc.*;
        },
        .imul_r_acc_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] *% acc.*;
            regs[d] = acc.*;
        },
        .xor_acc_r_nf => {
            acc.* = acc.* ^ regs[@as(u3, @truncate(op.b))];
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .shr_acc_i_nf => {
            acc.* = acc.* >> @truncate(op.c);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .sar_acc_i_nf => {
            acc.* = @bitCast(@as(i32, @bitCast(acc.*)) >> @truncate(op.c));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .shl_acc_i_nf => {
            acc.* = acc.* << @truncate(op.c);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_r_acc_d => {
            acc.* = regs[@as(u3, @truncate(op.b))] +% acc.* +% @as(u32, @bitCast(op.imm));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_r_acc_d_shr1 => {
            acc.* = (regs[@as(u3, @truncate(op.b))] +% acc.* +% @as(u32, @bitCast(op.imm))) >> 1;
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_r_acc_d_sar1 => {
            acc.* = @bitCast(@as(i32, @bitCast(regs[@as(u3, @truncate(op.b))] +% acc.* +% @as(u32, @bitCast(op.imm)))) >> 1);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .sub_r_acc_add_i => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] -% acc.* +% @as(u32, @bitCast(op.imm));
            regs[d] = acc.*;
        },
        .lea_bd => {
            acc.* = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_bisd => {
            const idx_v = regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4));
            acc.* = regs[@as(u3, @truncate(op.b))] +% idx_v +% @as(u32, @bitCast(op.imm));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_isd => {
            const idx_v = regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4));
            acc.* = idx_v +% @as(u32, @bitCast(op.imm));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .imul_add_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] *% regs[@as(u3, @truncate(op.b))] +% regs[@as(u3, @truncate(op.c))];
            regs[d] = acc.*;
        },
        .add_xor_rr_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = (regs[d] +% regs[@as(u3, @truncate(op.b))]) ^ regs[@as(u3, @truncate(op.c))];
            regs[d] = acc.*;
        },
        .sub_add_ri_nf => {
            const d: u3 = @truncate(op.a);
            acc.* = regs[d] -% regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
            regs[d] = acc.*;
        },
        .mov_shr_ri_nf => {
            acc.* = regs[@as(u3, @truncate(op.b))] >> @truncate(op.c);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .mov_sar_ri_nf => {
            acc.* = @bitCast(@as(i32, @bitCast(regs[@as(u3, @truncate(op.b))])) >> @truncate(op.c));
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .mov_shl_ri_nf => {
            acc.* = regs[@as(u3, @truncate(op.b))] << @truncate(op.c);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .mov_xor_rr_nf => {
            acc.* = regs[@as(u3, @truncate(op.b))] ^ regs[@as(u3, @truncate(op.c))];
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .mov_sub_rr_nf => {
            acc.* = regs[@as(u3, @truncate(op.b))] -% regs[@as(u3, @truncate(op.c))];
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_bisd_shr1 => {
            acc.* = (regs[@as(u3, @truncate(op.b))] +% regs[@as(u3, @truncate(op.c))] +% @as(u32, @bitCast(op.imm))) >> 1;
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .lea_bisd_sar1 => {
            acc.* = @bitCast(@as(i32, @bitCast(regs[@as(u3, @truncate(op.b))] +% regs[@as(u3, @truncate(op.c))] +% @as(u32, @bitCast(op.imm)))) >> 1);
            regs[@as(u3, @truncate(op.a))] = acc.*;
        },
        .mov_dec_r_nf => {
            regs[@as(u3, @truncate(op.a))] = regs[@as(u3, @truncate(op.b))];
            regs[@as(u3, @truncate(op.c))] -%= 1;
        },
        else => return false,
    }
    return true;
}

/// Evaluates the self-loop terminator; returns `true` to continue looping, or
/// `false` after writing exact exit flags to `cpu.flags`.
inline fn stepTerminator(cpu: *Cpu, regs: *[8]u32, term: Op) bool {
    switch (term.tag) {
        .dec_jnz_loop => {
            const d: u3 = @truncate(term.a);
            const old = regs[d];
            const v = old -% 1;
            regs[d] = v;
            if (v != 0) return true;
            cpu.flags.updateIncDec(.dec, .dword, v, old);
            return false;
        },
        .mov_dec_jnz_loop => {
            regs[@as(u3, @truncate(term.a))] = regs[@as(u3, @truncate(term.b))];
            const c_idx: u3 = @truncate(term.b >> 4);
            const old = regs[c_idx];
            const v = old -% 1;
            regs[c_idx] = v;
            if (v != 0) return true;
            cpu.flags.updateIncDec(.dec, .dword, v, old);
            return false;
        },
        .add_ri_dec_jnz_loop => {
            const a_idx: u3 = @truncate(term.a);
            const old_a = regs[a_idx];
            const delta: u32 = @bitCast(term.imm);
            const new_a = old_a +% delta;
            regs[a_idx] = new_a;
            const b_idx: u3 = @truncate(term.b);
            const old_b = regs[b_idx];
            const new_b = old_b -% 1;
            regs[b_idx] = new_b;
            if (new_b != 0) return true;
            cpu.flags.update(.add, .dword, new_a, old_a, delta);
            cpu.flags.updateIncDec(.dec, .dword, new_b, old_b);
            return false;
        },
        .add_ri_jnz_loop => {
            const d: u3 = @truncate(term.a);
            const old = regs[d];
            const delta: u32 = @bitCast(term.imm);
            const v = old +% delta;
            regs[d] = v;
            if (v != 0) return true;
            if (term.b != 0) cpu.flags.update(.sub, .dword, v, old, 0 -% delta) else cpu.flags.update(.add, .dword, v, old, delta);
            return false;
        },
        .inc_jnz_loop => {
            const d: u3 = @truncate(term.a);
            const old = regs[d];
            const v = old +% 1;
            regs[d] = v;
            if (v != 0) return true;
            cpu.flags.updateIncDec(.inc, .dword, v, old);
            return false;
        },
        .cmp_ri_jb_loop => {
            const a = regs[@as(u3, @truncate(term.a))];
            const b: u32 = @bitCast(term.imm);
            if (a < b) return true;
            cpu.flags.update(.sub, .dword, a -% b, a, b);
            return false;
        },
        .cmp_ri_jne_loop => {
            const a = regs[@as(u3, @truncate(term.a))];
            const b: u32 = @bitCast(term.imm);
            if (a != b) return true;
            cpu.flags.update(.sub, .dword, a -% b, a, b);
            return false;
        },
        .cmp_ri_jl_loop => {
            const a = regs[@as(u3, @truncate(term.a))];
            const b: u32 = @bitCast(term.imm);
            if (@as(i32, @bitCast(a)) < term.imm) return true;
            cpu.flags.update(.sub, .dword, a -% b, a, b);
            return false;
        },
        .cmp_ri_jcc_loop => {
            const a = regs[@as(u3, @truncate(term.a))];
            const b: u32 = @bitCast(term.imm);
            if (mem_ops.evalCmpCC32(@truncate(term.b), a, b)) return true;
            cpu.flags.update(.sub, .dword, a -% b, a, b);
            return false;
        },
        .cmp_rr_jcc_loop => {
            const a = regs[@as(u3, @truncate(term.a))];
            const b = regs[@as(u3, @truncate(term.b))];
            if (mem_ops.evalCmpCC32(@truncate(term.b >> 4), a, b)) return true;
            cpu.flags.update(.sub, .dword, a -% b, a, b);
            return false;
        },
        .add_rr_cmp_ri_jb_loop => {
            const d: u3 = @truncate(term.a);
            const a = regs[d] +% regs[@as(u3, @truncate(term.b))];
            regs[d] = a;
            const lim: u32 = @bitCast(term.imm);
            if (a < lim) return true;
            cpu.flags.update(.sub, .dword, a -% lim, a, lim);
            return false;
        },
        .add_rr_cmp_ri_jcc_loop => {
            const d: u3 = @truncate(term.a);
            const a = regs[d] +% regs[@as(u3, @truncate(term.b))];
            regs[d] = a;
            const lim: u32 = @bitCast(term.imm);
            if (mem_ops.evalCmpCC32(@truncate(term.b >> 4), a, lim)) return true;
            cpu.flags.update(.sub, .dword, a -% lim, a, lim);
            return false;
        },
        .inc_cmp_ri_jb_loop => {
            const d: u3 = @truncate(term.a);
            const a = regs[d] +% 1;
            regs[d] = a;
            const lim: u32 = @bitCast(term.imm);
            if (a < lim) return true;
            cpu.flags.update(.sub, .dword, a -% lim, a, lim);
            return false;
        },
        .inc_cmp_ri_jne_loop => {
            const d: u3 = @truncate(term.a);
            const a = regs[d] +% 1;
            regs[d] = a;
            const lim: u32 = @bitCast(term.imm);
            if (a != lim) return true;
            cpu.flags.update(.sub, .dword, a -% lim, a, lim);
            return false;
        },
        .inc_cmp_ri_jcc_loop => {
            const d: u3 = @truncate(term.a);
            const a = regs[d] +% 1;
            regs[d] = a;
            const lim: u32 = @bitCast(term.imm);
            if (mem_ops.evalCmpCC32(@truncate(term.b), a, lim)) return true;
            cpu.flags.update(.sub, .dword, a -% lim, a, lim);
            return false;
        },
        else => return false,
    }
}

/// Zero-BTB-mispredict unrolled pure-register ALU self-loop engine.
/// Hoists the loop terminator dispatch outside `while (true)` and gives every
/// body slot its own host `br_table` PC (~100% BTB hit rate on WASM, x86, ARM64).
pub noinline fn execHotAluLoop(loop: *const HotLoopBlock, r: *[8]u32, cpu: *Cpu) void {
    @setEvalBranchQuota(100000);
    var regs: [8]u32 = r.*;
    var acc: u32 = 0;
    const term = loop.term;

    switch (term.tag) {
        .mov_dec_jnz_loop => {
            const dst_r: u3 = @truncate(term.a);
            const src_r: u3 = @truncate(term.b);
            const cnt_r: u3 = @truncate(term.b >> 4);
            while (true) {
                inline for (0..MAX_HOT_LOOP_OPS) |slot| {
                    if (!stepAluOp(&regs, &acc, loop.ops[slot])) break;
                }
                regs[dst_r] = regs[src_r];
                const old = regs[cnt_r];
                const v = old -% 1;
                regs[cnt_r] = v;
                if (v == 0) {
                    cpu.flags.updateIncDec(.dec, .dword, 0, old);
                    break;
                }
            }
        },
        .dec_jnz_loop => {
            const cnt_r: u3 = @truncate(term.a);
            while (true) {
                inline for (0..MAX_HOT_LOOP_OPS) |slot| {
                    if (!stepAluOp(&regs, &acc, loop.ops[slot])) break;
                }
                const old = regs[cnt_r];
                const v = old -% 1;
                regs[cnt_r] = v;
                if (v == 0) {
                    cpu.flags.updateIncDec(.dec, .dword, 0, old);
                    break;
                }
            }
        },
        else => {
            while (true) {
                inline for (0..MAX_HOT_LOOP_OPS) |slot| {
                    if (!stepAluOp(&regs, &acc, loop.ops[slot])) break;
                }
                if (!stepTerminator(cpu, &regs, term)) break;
            }
        },
    }

    r.* = regs;
}

/// Zero-BTB-mispredict 16-slot unrolled ALU + Memory + SSE2/FP self-loop engine.
/// Returns `null` on normal loop exit, or a `u32` resume EIP on SMC invalidation.
pub noinline fn execHotMemLoop(
    comptime linear: bool,
    loop: *const HotLoopBlock,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
    w0_start: u32,
    w0_len: u32,
) ?u32 {
    @setEvalBranchQuota(40000);
    const Mem = mem_ops.MemOps(linear);
    var regs: [8]u32 = r.*;
    var acc: u32 = 0;
    const ops = loop.ops;
    const term = loop.term;

    while (true) {
        inline for (0..MAX_HOT_LOOP_OPS) |slot| {
            const op = ops[slot];
            switch (op.tag) {
                .halt => break,
                .load32_bd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load32_abs => {
                    acc = Mem.read32(mem_ptr, mem_base, mem_limit, @bitCast(op.imm));
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load32_bisd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load32_isd => {
                    const addr = (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .store32_bd => {
                    const addr = regs[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                    Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, regs[@as(u3, @truncate(op.b))]);
                    if (cache.pageHasCodeSpan(addr, 4)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 4)) |re| return re;
                    }
                },
                .store32_bisd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, regs[@as(u3, @truncate(op.a))]);
                    if (cache.pageHasCodeSpan(addr, 4)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 4)) |re| return re;
                    }
                },
                .store32_isd => {
                    const addr = (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, regs[@as(u3, @truncate(op.a))]);
                    if (cache.pageHasCodeSpan(addr, 4)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 4)) |re| return re;
                    }
                },
                .load8z_bd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load8z_bisd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load8z_isd => {
                    const addr = (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load16z_bd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load16z_bisd => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .load16z_isd => {
                    const addr = (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    acc = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
                    regs[@as(u3, @truncate(op.a))] = acc;
                },
                .store8_bd_lo => {
                    const addr = regs[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                    Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(regs[@as(u2, @truncate(op.b))]));
                    if (cache.pageHasCode(addr)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 1)) |re| return re;
                    }
                },
                .store8_bisd_lo => {
                    const addr = regs[@as(u3, @truncate(op.b))] +% (regs[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                    Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(regs[@as(u2, @truncate(op.a))]));
                    if (cache.pageHasCode(addr)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 1)) |re| return re;
                    }
                },
                .add_r_m32_nf => {
                    const d: u3 = @truncate(op.a);
                    const addr = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                    acc = regs[d] +% Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                    regs[d] = acc;
                },
                .sub_r_m32_nf => {
                    const d: u3 = @truncate(op.a);
                    const addr = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                    acc = regs[d] -% Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                    regs[d] = acc;
                },
                .xor_r_m32_nf => {
                    const d: u3 = @truncate(op.a);
                    const addr = regs[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                    acc = regs[d] ^ Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                    regs[d] = acc;
                },
                .sse_load128_bd => {
                    const bv: u32 = if (op.b == 0xF) 0 else regs[@as(u3, @truncate(op.b))];
                    cpu.xmm[@as(u3, @truncate(op.a))] = Mem.read128(mem_ptr, mem_base, mem_limit, bv +% @as(u32, @bitCast(op.imm)));
                },
                .sse_store128_bd => {
                    const bv: u32 = if (op.b == 0xF) 0 else regs[@as(u3, @truncate(op.b))];
                    const addr = bv +% @as(u32, @bitCast(op.imm));
                    Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, cpu.xmm[@as(u3, @truncate(op.a))]);
                    if (cache.pageHasCodeSpan(addr, 16)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 16)) |re| return re;
                    }
                },
                .sse_load64_bd => {
                    const bv: u32 = if (op.b == 0xF) 0 else regs[@as(u3, @truncate(op.b))];
                    cpu.xmm[@as(u3, @truncate(op.a))] = Mem.read64(mem_ptr, mem_base, mem_limit, bv +% @as(u32, @bitCast(op.imm)));
                },
                .sse_store64_bd => {
                    const bv: u32 = if (op.b == 0xF) 0 else regs[@as(u3, @truncate(op.b))];
                    const addr = bv +% @as(u32, @bitCast(op.imm));
                    Mem.write64(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, @truncate(cpu.xmm[@as(u3, @truncate(op.a))]));
                    if (cache.pageHasCodeSpan(addr, 8)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 8)) |re| return re;
                    }
                },
                .sse_movd_load_bd => {
                    const bv: u32 = if (op.b == 0xF) 0 else regs[@as(u3, @truncate(op.b))];
                    cpu.xmm[@as(u3, @truncate(op.a))] = Mem.read32(mem_ptr, mem_base, mem_limit, bv +% @as(u32, @bitCast(op.imm)));
                },
                .sse_movd_store_bd => {
                    const bv: u32 = if (op.b == 0xF) 0 else regs[@as(u3, @truncate(op.b))];
                    const addr = bv +% @as(u32, @bitCast(op.imm));
                    Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(cpu.xmm[@as(u3, @truncate(op.a))]));
                    if (cache.pageHasCodeSpan(addr, 4)) {
                        @branchHint(.unlikely);
                        r.* = regs;
                        if (mem_ops.handleCodeWrite(cache, op_idx, addr, 4)) |re| return re;
                    }
                },
                .sse_pxor_rr => cpu.xmm[@as(u3, @truncate(op.a))] ^= cpu.xmm[@as(u3, @truncate(op.b))],
                .sse_punpcklbw_rr => {
                    const d: u3 = @truncate(op.a);
                    const va: @Vector(16, u8) = @bitCast(cpu.xmm[d]);
                    const vb: @Vector(16, u8) = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                    cpu.xmm[d] = @bitCast(@shuffle(u8, va, vb, [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 }));
                },
                .sse_punpcklwd_rr => {
                    const d: u3 = @truncate(op.a);
                    const va: @Vector(8, u16) = @bitCast(cpu.xmm[d]);
                    const vb: @Vector(8, u16) = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                    cpu.xmm[d] = @bitCast(@shuffle(u16, va, vb, [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 }));
                },
                .sse_paddd_rr => {
                    const d: u3 = @truncate(op.a);
                    const va: @Vector(4, u32) = @bitCast(cpu.xmm[d]);
                    const vb: @Vector(4, u32) = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                    cpu.xmm[d] = @bitCast(va +% vb);
                },
                .sse_psrad_ri => {
                    const d: u3 = @truncate(op.a);
                    const shift: u5 = @intCast(@min(op.b, 31));
                    const va: @Vector(4, i32) = @bitCast(cpu.xmm[d]);
                    cpu.xmm[d] = @bitCast(va >> @as(@Vector(4, u5), @splat(shift)));
                },
                .sse_pshufd_ri => {
                    const src: [4]u32 = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                    const imm = op.c;
                    cpu.xmm[@as(u3, @truncate(op.a))] = @bitCast([4]u32{
                        src[imm & 3],
                        src[(imm >> 2) & 3],
                        src[(imm >> 4) & 3],
                        src[(imm >> 6) & 3],
                    });
                },
                .sse_mov_ext => {
                    if (fp_ops.execSseMovExt(linear, cpu, cache, &regs, op, op_idx, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len)) |re| {
                        r.* = regs;
                        return re;
                    }
                },
                .sse_fp_rr => fp_ops.execSseFpRR(cpu, op),
                .sse_fp_mem => fp_ops.execSseFpMem(linear, cpu, &regs, op, mem_ptr, mem_base, mem_limit),
                else => {
                    if (!stepAluOp(&regs, &acc, op)) break;
                },
            }
        }
        if (!stepTerminator(cpu, &regs, term)) break;
    }

    r.* = regs;
    return null;
}

/// Fast native bulk byte-sum loop (`sse_sum_u8_loop`) for clang/LLVM auto-vectorized
/// `movd + punpcklbw + punpcklwd + paddd` 16B/iter loops (e.g. sieve prime counting).
pub noinline fn execSseSumU8Loop(
    comptime linear: bool,
    cpu: *Cpu,
    r: *[8]u32,
    op: Op,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
) void {
    const Mem = mem_ops.MemOps(linear);
    const base_r: u3 = @truncate(op.a);
    const acc0: u3 = @truncate(op.a >> 4);
    const acc1: u3 = @truncate(op.b);
    const tmp0: u3 = @truncate(op.b >> 4);
    const tmp1: u3 = @truncate(op.c);
    const disp0: u32 = @bitCast(op.imm);
    var base = r[base_r];

    var v0: @Vector(4, u32) = @bitCast(cpu.xmm[acc0]);
    var v1: @Vector(4, u32) = @bitCast(cpu.xmm[acc1]);

    if (base != 0 and (0 -% base) % 16 == 0) {
        const total: u32 = 0 -% base;
        const start_addr = base +% disp0;
        const fast_ok = @as(u64, start_addr) + total <= 0x1_0000_0000 and (if (linear)
            start_addr >= 4096
        else
            start_addr >= mem_base and (@as(u64, start_addr - mem_base) + total) <= mem_limit);
        if (fast_ok) {
            const src_p: [*]const u8 = if (linear) @ptrFromInt(start_addr) else mem_ptr + (start_addr - mem_base);
            var off: u32 = 0;
            var last_t0: @Vector(4, u32) = @splat(0);
            var last_t1: @Vector(4, u32) = @splat(0);
            while (off < total) : (off += 16) {
                const p = src_p + off;
                const b0: @Vector(4, u32) = .{ p[0], p[1], p[2], p[3] };
                const b1: @Vector(4, u32) = .{ p[4], p[5], p[6], p[7] };
                const b2: @Vector(4, u32) = .{ p[8], p[9], p[10], p[11] };
                const b3: @Vector(4, u32) = .{ p[12], p[13], p[14], p[15] };
                last_t0 = v0 +% b0;
                last_t1 = v1 +% b1;
                v0 = last_t0 +% b2;
                v1 = last_t1 +% b3;
            }
            cpu.xmm[acc0] = @bitCast(v0);
            cpu.xmm[acc1] = @bitCast(v1);
            cpu.xmm[tmp0] = @bitCast(last_t0);
            cpu.xmm[tmp1] = @bitCast(last_t1);
            r[base_r] = 0;
            cpu.flags.update(.add, .dword, 0, 0xFFFF_FFF0, 16);
            return;
        }
    }

    while (true) {
        const a0 = base +% disp0;
        const d0 = Mem.read32(mem_ptr, mem_base, mem_limit, a0);
        const d1 = Mem.read32(mem_ptr, mem_base, mem_limit, a0 +% 4);
        const d2 = Mem.read32(mem_ptr, mem_base, mem_limit, a0 +% 8);
        const d3 = Mem.read32(mem_ptr, mem_base, mem_limit, a0 +% 12);
        const t0: @Vector(4, u32) = v0 +% @Vector(4, u32){ d0 & 0xFF, (d0 >> 8) & 0xFF, (d0 >> 16) & 0xFF, d0 >> 24 };
        const t1: @Vector(4, u32) = v1 +% @Vector(4, u32){ d1 & 0xFF, (d1 >> 8) & 0xFF, (d1 >> 16) & 0xFF, d1 >> 24 };
        v0 = t0 +% @Vector(4, u32){ d2 & 0xFF, (d2 >> 8) & 0xFF, (d2 >> 16) & 0xFF, d2 >> 24 };
        v1 = t1 +% @Vector(4, u32){ d3 & 0xFF, (d3 >> 8) & 0xFF, (d3 >> 16) & 0xFF, d3 >> 24 };
        cpu.xmm[tmp0] = @bitCast(t0);
        cpu.xmm[tmp1] = @bitCast(t1);
        const old = base;
        base +%= 16;
        if (base == 0) {
            cpu.xmm[acc0] = @bitCast(v0);
            cpu.xmm[acc1] = @bitCast(v1);
            r[base_r] = 0;
            cpu.flags.update(.add, .dword, 0, old, 16);
            return;
        }
    }
}
