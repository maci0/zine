//! Bytecode IR, basic-block cache, exact SMC chunk bitmap, and slab pool.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../../runtime.zig");
const cpu_mod = @import("../cpu.zig");

const Cpu = cpu_mod.Cpu;

pub const MAX_BLOCKS = 2048;
pub const BLOCK_MASK = MAX_BLOCKS - 1;
pub const MAX_OPS = 32768;
pub const MAX_LINKS = 8192;
pub const MAX_WBLOCKS = 512;
pub const MAX_HOT_LOOPS = 128;
pub const MAX_HOT_LOOP_OPS = 16;
pub const MAX_BLOCK_INSNS = 64;
pub const EMPTY_EIP: u32 = 0xFFFF_FFFF;
pub const UNLINKED_OP: u16 = 0xFFFF;

/// Bytecode operation tags. Every hot x86 op has a dedicated tag; rare ops
/// use `.fallback` which delegates to `execute.executeInsn`.
pub const Tag = enum(u8) {
    // --- Control / linking / fallback ---
    /// Reducible loop-header dispatcher used only on WebAssembly targets
    /// (avoids O(N^2) irreducible CFG edges in LLVM's wasm CFGStackify).
    dispatch,
    halt,
    /// Unconditional chained jump: `imm` = packed (target_op: u16).
    jump_abs,
    /// Resolves `target_eip` (`imm`), patches `ops[patch_idx]` or `links[link_idx]`,
    /// and transfers control to the resolved block.
    patch_link,
    /// Generic dynamic EIP dispatch (`cpu.eip = target`, lookup/translate).
    dispatch_eip,
    /// Conditional jump reading `cpu.flags` (linked via `links[link_idx]`).
    jcc_link,
    /// Direct relative call: pushes `ret_eip`, pushes RSB, jumps via `links[link_idx]`.
    call_link,
    /// Indirect call via register (`r[a]`).
    call_reg,
    /// Indirect call via `[disp32]` (`imm`, IAT pattern `FF 15 [disp32]`).
    call_mem_abs,
    /// Indirect call via `[base + disp32]`.
    call_mem_bd,
    /// Indirect jump via register (`r[a]`).
    jmp_reg,
    /// Indirect jump via `[base + disp32]`.
    jmp_mem_bd,
    /// Indirect jump via `[disp32]`.
    jmp_mem_abs,
    /// Return (`RET` / `RET imm16`). `imm` = pop bytes (0 for `C3`).
    ret,
    /// `INT 0xFE` thunk dispatch at `imm` = eip past `CD FE`.
    int_fe,
    /// Fallback to `execute.executeInsn` for a single decoded x86 instruction.
    /// `imm` = guest EIP of the instruction, `a` = insn.length, `b` = flags (bit 0 = may_branch).
    fallback,

    // --- 32-bit flagless register ALU (also sets `acc = res`) ---
    mov_rr, // r[a] = r[b]; acc = res
    mov_ri, // r[a] = imm; acc = res
    add_rr_nf, // r[a] += r[b]
    sub_rr_nf, // r[a] -= r[b]
    xor_rr_nf, // r[a] ^= r[b]
    and_rr_nf, // r[a] &= r[b]
    or_rr_nf, // r[a] |= r[b]
    imul_rr_nf, // r[a] *= r[b]
    add_ri_nf, // r[a] += imm
    xor_ri_nf, // r[a] ^= imm
    and_ri_nf, // r[a] &= imm
    or_ri_nf, // r[a] |= imm
    imul_rri_nf, // r[a] = r[b] * imm
    shl_ri_nf, // r[a] <<= imm
    shr_ri_nf, // r[a] >>= imm
    sar_ri_nf, // r[a] = ashr(r[a], imm)
    shl_rcl_nf, // r[a] <<= cl
    shr_rcl_nf, // r[a] >>= cl
    sar_rcl_nf, // r[a] = ashr(r[a], cl)
    neg_r_nf, // r[a] = -r[a]
    not_r, // r[a] = ~r[a]
    inc_r_nf, // r[a] += 1
    dec_r_nf, // r[a] -= 1
    cdq, // edx = sign_mask(eax)
    movzx8_rr, // r[a] = reg8(b)
    movzx16_rr, // r[a] = r[b] & 0xFFFF
    movsx8_rr, // r[a] = sext8(reg8(b))
    movsx16_rr, // r[a] = sext16(r[b])
    xchg_rr, // swap(r[a], r[b])

    // --- Accumulator-forwarded 32-bit flagless ops (reads `acc` instead of r[src]!) ---
    add_r_acc_nf, // acc = r[a] +% acc; r[a] = acc
    sub_r_acc_nf, // acc = r[a] -% acc; r[a] = acc
    xor_r_acc_nf, // acc = r[a] ^ acc; r[a] = acc
    and_r_acc_nf, // acc = r[a] & acc; r[a] = acc
    or_r_acc_nf, // acc = r[a] | acc; r[a] = acc
    imul_r_acc_nf, // acc = r[a] *% acc; r[a] = acc
    xor_acc_r_nf, // acc = acc ^ r[b]; r[a] = acc
    shr_acc_i_nf, // acc = acc >> c; r[a] = acc
    sar_acc_i_nf, // acc = ashr(acc, c); r[a] = acc
    shl_acc_i_nf, // acc = acc << c; r[a] = acc
    lea_r_acc_d, // acc = r[b] +% acc +% imm; r[a] = acc
    lea_r_acc_d_shr1, // acc = (r[b] +% acc +% imm) >> 1; r[a] = acc
    lea_r_acc_d_sar1, // acc = ashr(r[b] +% acc +% imm, 1); r[a] = acc
    sub_r_acc_add_i, // acc = r[a] -% acc +% imm; r[a] = acc

    // --- 32-bit flag-updating register ALU ---
    add_rr_f,
    sub_rr_f,
    xor_rr_f,
    and_rr_f,
    or_rr_f,
    cmp_rr_f,
    test_rr_f,
    add_ri_f,
    sub_ri_f,
    xor_ri_f,
    and_ri_f,
    or_ri_f,
    cmp_ri_f,
    test_ri_f,
    inc_r_f, // preserves CF via updateIncDec
    dec_r_f, // preserves CF via updateIncDec
    inc_r_nocf, // updates flags without preserving CF (when CF is dead!)
    dec_r_nocf, // updates flags without preserving CF (when CF is dead!)
    shl_ri_f,
    shr_ri_f,
    sar_ri_f,
    adc_rr_f,
    sbb_rr_f,
    adc_ri_f,
    sbb_ri_f,

    // --- 8-bit register ALU / MOV / TEST / CMP ---
    mov8_ri, // reg8(a) = imm8
    mov8_rr, // reg8(a) = reg8(b)
    and8_rr_nf, // reg8(a) &= reg8(b)
    or8_ri_nf, // reg8(a) |= imm8
    and8_rr_f,
    or8_rr_f,
    xor8_rr_f,
    cmp8_ri_f,
    test8_rr_f,
    test8_ri_f,
    setcc_r, // reg8(a) = evalCC(b)
    cmovcc_rr, // if (evalCC(c)) r[a] = r[b]

    // --- LEA ---
    lea_bd, // r[a] = r[b] +% imm
    lea_bisd, // r[a] = r[b] +% (r[c & 7] << (c >> 4)) +% imm
    lea_isd, // r[a] = (r[c & 7] << (c >> 4)) +% imm

    // --- Stack ---
    push_r, // push32(r[a])
    push_i, // push32(imm)
    push2_rr, // push32(r[a]); push32(r[b])
    pop_r, // r[a] = pop32()
    pop2_rr, // r[a] = pop32(); r[b] = pop32()
    pop_ret, // r[a] = pop32(); ret
    pop2_ret, // r[a] = pop32(); r[b] = pop32(); ret
    leave, // esp = ebp; ebp = pop32()

    // --- Memory loads & stores (32-bit, 16-bit, 8-bit) ---
    // Addressing mode `bd`: `[r[b] + disp32]`; if `b == 0xF`, `[disp32]`.
    // Addressing mode `bisd`: `[r[b & 7] + (r[c & 7] << (c >> 4)) + disp32]`.
    load32_bd, // r[a] = mem32[bd]
    load32_abs, // r[a] = mem32[imm]
    load32_bisd, // r[a] = mem32[bisd]
    load32_fs, // r[a] = mem32[fs_base + imm]
    store32_bd, // mem32[r[a] + imm] = r[b]
    store32_abs, // mem32[imm] = r[a]
    store32_bisd, // mem32[bisd] = r[a]
    store32_bd_zero, // mem32[r[a] + imm] = 0
    store32_bd_i8, // mem32[r[a] + imm] = sext8(b)
    store32_bd_imm32, // 2-slot: mem32[r[a] + imm] = pc[1].imm
    store16_bd_imm16, // mem16[r[a] + imm] = b | (c << 8)
    load8z_bd, // r[a] = mem8[r[b] + imm]
    load8z_abs, // r[a] = mem8[imm]
    load8z_bisd, // r[a] = mem8[bisd]
    load8s_bd, // r[a] = sext8(mem8[r[b] + imm])
    load8s_bisd, // r[a] = sext8(mem8[bisd])
    load8_bd, // reg8(a) = mem8[r[b] + imm]
    load8_bisd, // reg8(a) = mem8[bisd]
    store8_bd, // mem8[r[a] + imm] = reg8(b) (b in 0..7)
    store8_bd_lo, // mem8[r[a] + imm] = @truncate(r[b]) (b in 0..3: AL/CL/DL/BL)
    store8_abs, // mem8[imm] = reg8(a)
    store8_bisd, // mem8[bisd] = reg8(a)
    store8_bisd_lo, // mem8[bisd] = @truncate(r[a]) (a in 0..3)
    store8_bd_imm8, // mem8[r[a] + imm] = b
    store8_bisd_imm8, // mem8[r[a & 7] + r[c & 7] + imm] = b (scale 0)
    load16z_bd, // r[a] = mem16[r[b] + imm]
    load16z_bisd, // r[a] = mem16[bisd]
    load16s_bd, // r[a] = sext16(mem16[r[b] + imm])
    store16_bd, // mem16[r[a] + imm] = r[b]
    // Memory-source ALU (32-bit, very common for `[ebp-N]` locals!)
    add_r_m32_nf, // r[a] += mem32[r[b] + imm]
    sub_r_m32_nf, // r[a] -= mem32[r[b] + imm]
    xor_r_m32_nf, // r[a] ^= mem32[r[b] + imm]
    add_r_m32_f, // r[a] += mem32[r[b] + imm] (flags)
    sub_r_m32_f, // r[a] -= mem32[r[b] + imm] (flags)
    cmp_r_m32_f, // cmp r[a], mem32[r[b] + imm]
    cmp_m8_bd_i_f, // cmp byte [r[a] + imm], b
    cmp_m8_bisd_i_f, // cmp byte [r[a & 7] + r[c & 7] + imm], b
    add_m32_bd_i_nf, // mem32[r[a] + imm] += sext8(b) (or imm if b=0? see below)

    // --- Hot SSE2 ops (used by compiler auto-vectorization!) ---
    sse_load128_bd, // xmm[a] = mem128[r[b] + imm] (b=0xF => abs)
    sse_store128_bd, // mem128[r[b] + imm] = xmm[a]
    sse_load64_bd, // xmm[a] = mem64[r[b] + imm] (zero-extended to 128-bit)
    sse_store64_bd, // mem64[r[b] + imm] = low64(xmm[a])
    sse_store256_bd, // mem128[r[b]+imm] = mem128[r[b]+imm+16] = xmm[a]
    sse_copy256_bd, // 2-slot: xmm[a&7],xmm[a>>4] = mem256[r[b]+imm]; mem256[r[b]+pc[1].imm] = ...
    sse_movd_load_bd, // xmm[a] = mem32[r[b] + imm]
    sse_movd_store_bd, // mem32[r[b] + imm] = low32(xmm[a])
    sse_pxor_rr, // xmm[a] ^= xmm[b]
    sse_punpcklbw_rr, // xmm[a] = punpcklbw(xmm[a], xmm[b])
    sse_punpcklwd_rr, // xmm[a] = punpcklwd(xmm[a], xmm[b])
    sse_paddd_rr, // xmm[a] = paddd(xmm[a], xmm[b])
    sse_psrad_ri, // xmm[a] = psrad(xmm[a], b)
    sse_pshufd_ri, // xmm[a] = pshufd(xmm[b], c)

    // --- String & flag ops (fast bulk paths, no fallback/SMC-hash churn) ---
    cld,
    std_flag,
    rep_movsb,
    rep_movsd,
    rep_stosb,
    rep_stosd,
    repnz_scasb,

    // --- General-purpose Superinstructions (2-3 x86 insns -> 1 op) ---
    imul_add_rr_nf, // r[a] = r[a] * r[b] + r[c]; acc = res
    add_xor_rr_nf, // r[a] = (r[a] + r[b]) ^ r[c]; acc = res
    sub_add_ri_nf, // r[a] = r[a] - r[b] + imm; acc = res
    mov_shr_ri_nf, // r[a] = r[b] >> c; acc = res
    mov_sar_ri_nf, // r[a] = ashr(r[b], c); acc = res
    mov_shl_ri_nf, // r[a] = r[b] << c; acc = res
    mov_xor_rr_nf, // r[a] = r[b] ^ r[c]; acc = res
    mov_sub_rr_nf, // r[a] = r[b] - r[c]; acc = res
    lea_bisd_shr1, // r[a] = (r[b] + r[c] + imm) >> 1; acc = res
    lea_bisd_sar1, // r[a] = ashr(r[b] + r[c] + imm, 1); acc = res
    mov_dec_r_nf, // r[a] = r[b]; r[c] -= 1

    // --- Fused CMP+SETcc & CMP8+Jcc superinstructions ---
    cmp_m8_bd_i_setne, // reg8(c) = (mem8[r[a] + imm] != b)
    cmp_m8_bd_i_sete, // reg8(c) = (mem8[r[a] + imm] == b)
    cmp_ri_setcc, // reg8(b) = evalCmpCC32(c, r[a], imm) (flagless when flags dead!)
    cmp_ri_setb, // reg8(b) = (r[a] < imm)
    cmp8_ri_jne_link, // cmp reg8(a&7), b; jne via links[imm]
    cmp8_ri_je_link,
    and8_cmp_ri_jne_link, // reg8(a&7) &= reg8((a>>3)&7); cmp b; jne via links[imm]
    and8_cmp_ri_je_link,

    // --- Tight native inner-loop superinstructions (zero dispatch per iteration) ---
    store8_add_cmp_jb_loop, // 2-slot: do { mem8[r[a&7]+imm]=b; r[a&7]+=r[a>>4]; } while (r[a&7] < pc[1].imm)
    strcpy_bisd_loop, // 2-slot: do { mem8[rB+rI+imm]=rLo; rLo=mem8[rB+rI+pc[1].imm]; rI++; } while (rLo != 0)
    sse_fill_loop, // 2-slot: N contiguous movdqu/movups stores + add/sub base, 16*N; jne self
    sse_copy_loop, // 3-slot: M contiguous 32B SSE2 copies + add/sub base, 32*M; jne self
    scan_nonzero_loop, // 4-slot: inc rI; cmp lim1; je exit; cmpb [rI+disp], imm8; setne; cmp lim2; setb; and; cmp 1; jne self

    // --- Fused Branch Superinstructions (self-loops: `pc -= back`, and cross-block: `links[idx]`) ---
    // Self-loop ops: `c = back_offset | (kills_flags << 7)`. On exit, writes exact flags and falls to `pc += 1`.
    dec_jnz_loop, // r[a] -= 1; if (res != 0) pc -= back
    mov_dec_jnz_loop, // r[a] = r[b & 7]; r[b >> 4] -= 1; if (res != 0) pc -= back
    add_ri_dec_jnz_loop, // r[a] += imm; r[b] -= 1; if (res != 0) pc -= back
    add_ri_jnz_loop, // r[a] += imm; if (res != 0) pc -= back  (b bit 0: was_sub for exit flags!)
    inc_jnz_loop, // r[a] += 1; if (res != 0) pc -= back
    cmp_ri_jcc_loop, // cmp r[a], imm; if (evalCC(b)) pc -= back
    cmp_ri_jb_loop, // cmp r[a], imm; if (a < imm) pc -= back
    cmp_ri_jne_loop, // cmp r[a], imm; if (a != imm) pc -= back
    cmp_ri_jl_loop, // cmp r[a], imm; if (signed a < imm) pc -= back
    cmp_rr_jcc_loop, // cmp r[a], r[b & 7]; if (evalCC(b >> 4)) pc -= back
    add_rr_cmp_ri_jcc_loop, // r[a] += r[b & 7]; cmp r[a], imm; if (evalCC(b >> 4)) pc -= back
    add_rr_cmp_ri_jb_loop, // r[a] += r[b]; if (r[a] < imm) pc -= back
    inc_cmp_ri_jcc_loop, // r[a] += 1; cmp r[a], imm; if (evalCC(b)) pc -= back
    inc_cmp_ri_jb_loop, // r[a] += 1; if (r[a] < imm) pc -= back
    inc_cmp_ri_jne_loop, // r[a] += 1; if (r[a] != imm) pc -= back
    test8_r_jnz_loop, // if (reg8(a) != 0) pc -= back
    inc_test8_r_jnz_loop, // r[b] += 1; if (reg8(a) != 0) pc -= back
    cmp_m8_bisd_z_inc_jnz_loop, // b = mem8[r[a&7] + r[b&7] + imm]; r[b&7] += 1; if (b != 0) pc -= back

    // Cross-block fused branch ops: `a = reg | (cc << 4)`, `b|c<<8 = link_idx`, `imm = imm32`.
    // When `a` bit 3 is set on specialized `cmp_ri_*_link` ops, flags are dead on both exits!
    cmp_ri_jcc_link, // cmp r[a&7], imm; jcc(a>>4) via links[b|c<<8]
    cmp_ri_je_link,
    cmp_ri_jne_link,
    cmp_ri_jb_link,
    cmp_ri_jae_link,
    cmp_ri_jl_link,
    cmp_ri_jge_link,
    inc_cmp_ri_jcc_link, // r[a&7] += 1; cmp r[a&7], imm; jcc(a>>4) via links[b|c<<8]
    inc_cmp_ri_je_link,
    inc_cmp_ri_jne_link,
    cmp_rr_jcc_link, // cmp r[a&7], r[b&7]; jcc(a>>4) via links[imm]
    test_rr_jcc_link, // test r[a&7], r[b&7]; jcc(a>>4) via links[imm]
    test8_rr_jcc_link, // test reg8(a&7), reg8(b&7); jcc(a>>4) via links[imm]
    dec_jnz_link, // r[a&7] -= 1; jnz via links[imm]

    // --- Extended indexed loads/stores, integer ALU, SSE/SSE2 FP, inline x87, and unrolled hot loops ---
    load32_isd, // r[a] = mem32[(r[c&7] << (c>>4)) + imm]
    store32_isd, // mem32[(r[c&7] << (c>>4)) + imm] = r[a]
    load8z_isd, // r[a] = mem8[(r[c&7] << (c>>4)) + imm]
    load16z_isd, // r[a] = mem16[(r[c&7] << (c>>4)) + imm]
    alu_ext_nf, // extended reg ops (sub-op in c): bswap, cwde, sahf, rol/ror, shld/shrd, mul/imul1, bt/bsf/bsr, mov16
    div_r, // 2-slot guarded DIV/IDIV r32/m32 (falls back on /0 or overflow)
    alu_r_m32_ext, // extended reg-mem32/16/8 ALU & mem-dest ALU (sub-op in c/b)
    alu8_ext, // extended 8-bit ALU/CMP (r8, imm8 and r8, r8)
    sse_mov_ext, // scalar/packed SSE moves (movss, movsd rr, movaps rr, indexed mem loads/stores)
    sse_fp_rr, // scalar & packed SSE/SSE2 f32/f64 arithmetic, bitwise, shuffle (reg-reg)
    sse_fp_mem, // scalar & packed SSE/SSE2 f32/f64 arithmetic (reg-mem)
    sse_ucomis, // UCOMISS/UCOMISD/COMISS/COMISD (reg or mem)
    sse_cvt, // CVTSI2SS/SD, CVTTSS2SI/SD, CVTSS2SD/SD2SS, CVTDQ2PS, CVTPS2PD/PD2PS
    x87_reg, // inline fast f64/f80 x87 register/stack/compare/fnstsw (imm = insn_eip for fallback)
    x87_mem, // 2-slot inline fast f64/f80 x87 memory load/store/arith/fild/fistp
    hot_alu_loop, // unrolled 16-slot zero-BTB-mispredict pure-reg ALU self-loop (imm = hot_loop_idx)
    hot_mem_loop, // unrolled 16-slot zero-BTB-mispredict ALU+Mem+SSE2 self-loop (imm = hot_loop_idx)
    strcpy_ptr_loop, // native pointer-increment strcpy/strlen loop
    sse_sum_u8_loop, // native contiguous byte-sum / f64-stream loop
    _,
};

/// 8-byte byte-aligned bytecode op (no 64-bit bitfield shifts on wasm32/x86).
pub const Op = extern struct {
    tag: Tag,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    imm: i32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Op) == 8);
}

pub const HotLoopBlock = struct {
    ops: [MAX_HOT_LOOP_OPS]Op = @splat(.{ .tag = .halt }),
    term: Op = .{ .tag = .halt },
    body_len: u8 = 0,
};

pub const BlockEntry = struct {
    eip: u32 = EMPTY_EIP,
    first_op: u16 = 0,
    wblock_idx: u16 = 0xFFFF, // 0xFFFF = read-only block
};

pub const WritableBlock = struct {
    start_eip: u32 = 0,
    end_eip: u32 = 0,
    code_hash: u64 = 0,
    validated_epoch: u32 = 0,
    slot: u16 = 0,
};

pub const MemTag = struct {
    ptr: usize = 0,
    len: usize = 0,
    base_addr: u32 = 0,
    pe_image_end: u32 = 0,
    native_linear: bool = false,

    pub fn fromCpu(cpu: *const Cpu) MemTag {
        return .{
            .ptr = @intFromPtr(cpu.memory.base.ptr),
            .len = cpu.memory.base.len,
            .base_addr = cpu.memory.base_addr,
            .pe_image_end = cpu.memory.pe_image_end,
            .native_linear = cpu.memory.native_linear,
        };
    }

    pub fn eql(a: MemTag, b: MemTag) bool {
        return a.ptr == b.ptr and a.len == b.len and a.base_addr == b.base_addr and
            a.pe_image_end == b.pe_image_end and a.native_linear == b.native_linear;
    }
};

pub const BlockCache = struct {
    blocks: [MAX_BLOCKS]BlockEntry,
    used_slots: [MAX_BLOCKS]u16,
    used_slot_count: u16,
    ops: [MAX_OPS]Op,
    /// Exact guest EIP after each op completes (used only on cold SMC bailout).
    op_next_eip: [MAX_OPS]u32,
    op_count: u16,
    /// Packed (taken_op: u16, fall_op: u16) for cross-block branches.
    links: [MAX_LINKS]u32,
    link_count: u16,
    wblocks: [MAX_WBLOCKS]WritableBlock,
    wblock_count: u16,
    hot_loops: [MAX_HOT_LOOPS]HotLoopBlock,
    hot_loop_count: u16,
    /// Exact 4 KiB page bitmap covering all 4 GiB (1,048,576 bits = 128 KiB, zero SMC aliasing).
    /// Lazily zeroed on the first `recordWritableBlock` so read-only `.text` workloads never
    /// fault or touch these 128 KiB.
    wcode_pages: [16384]u64,
    wcode_pages_initialized: bool,
    stub_epoch: u32,
    mem_tag: MemTag,

    pub fn initInPlace(self: *BlockCache) void {
        for (&self.blocks) |*b| b.* = .{};
        self.used_slot_count = 0;
        self.op_count = 0;
        self.link_count = 0;
        self.wblock_count = 0;
        self.hot_loop_count = 0;
        self.wcode_pages_initialized = false;
        self.stub_epoch = 0;
        self.mem_tag = .{};
    }

    pub fn reset(self: *BlockCache) void {
        for (self.used_slots[0..self.used_slot_count]) |slot| {
            self.blocks[slot].eip = EMPTY_EIP;
        }
        self.used_slot_count = 0;
        self.op_count = 0;
        self.link_count = 0;
        for (self.wblocks[0..self.wblock_count]) |wb| {
            const first_page = wb.start_eip >> 12;
            const last_page = (wb.end_eip -| 1) >> 12;
            var p = first_page;
            while (p <= last_page) : (p += 1) {
                self.wcode_pages[p >> 6] = 0;
                if (p == 0xF_FFFF) break;
            }
        }
        self.wblock_count = 0;
        self.hot_loop_count = 0;
    }

    pub inline fn hashSlot(eip: u32) u16 {
        return @intCast(((eip *% 0x9E37_79B1) >> 21) & BLOCK_MASK);
    }

    pub inline fn emit(self: *BlockCache, op: Op, next_eip: u32) u16 {
        const idx = self.op_count;
        self.ops[idx] = op;
        self.op_next_eip[idx] = next_eip;
        self.op_count = idx + 1;
        return idx;
    }

    pub inline fn allocLink(self: *BlockCache, taken_op: u16, fall_op: u16) u16 {
        const idx = self.link_count;
        self.links[idx] = @as(u32, taken_op) | (@as(u32, fall_op) << 16);
        self.link_count = idx + 1;
        return idx;
    }

    pub fn recordWritableBlock(self: *BlockCache, start_eip: u32, end_eip: u32, code_hash: u64, slot: u16) u16 {
        if (!self.wcode_pages_initialized) {
            self.wcode_pages = @splat(0);
            self.wcode_pages_initialized = true;
        }
        const idx = self.wblock_count;
        self.wblocks[idx] = .{
            .start_eip = start_eip,
            .end_eip = end_eip,
            .code_hash = code_hash,
            .validated_epoch = self.stub_epoch,
            .slot = slot,
        };
        self.wblock_count = idx + 1;
        // Mark every 4KB page touched by `[start_eip, end_eip - 1]`.
        const first_page = start_eip >> 12;
        const last_page = (end_eip -| 1) >> 12;
        var p = first_page;
        while (p <= last_page) : (p += 1) {
            self.wcode_pages[p >> 6] |= @as(u64, 1) << @truncate(p);
            if (p == 0xF_FFFF) break;
        }
        return idx;
    }

    pub inline fn pageHasCode(self: *const BlockCache, addr: u32) bool {
        if (self.wblock_count == 0) return false;
        const p = addr >> 12;
        return (self.wcode_pages[p >> 6] & (@as(u64, 1) << @truncate(p))) != 0;
    }

    pub inline fn pageHasCodeSpan(self: *const BlockCache, addr: u32, comptime size: u32) bool {
        if (self.wblock_count == 0) return false;
        const p0 = addr >> 12;
        if ((self.wcode_pages[p0 >> 6] & (@as(u64, 1) << @truncate(p0))) != 0) return true;
        if (comptime size > 1) {
            const p1 = (addr +% (size - 1)) >> 12;
            if (p1 != p0) {
                @branchHint(.unlikely);
                return (self.wcode_pages[p1 >> 6] & (@as(u64, 1) << @truncate(p1))) != 0;
            }
        }
        return false;
    }

    pub fn pageRangeHasCode(self: *const BlockCache, addr: u32, len: u32) bool {
        if (self.wblock_count == 0 or len == 0) return false;
        const first_page = addr >> 12;
        const last_page = (addr +% (len - 1)) >> 12;
        if (last_page < first_page) return true; // wrapped 32-bit space
        var p = first_page;
        while (p <= last_page) : (p += 1) {
            if ((self.wcode_pages[p >> 6] & (@as(u64, 1) << @truncate(p))) != 0) return true;
            if (p == 0xF_FFFF) break;
        }
        return false;
    }
};

// Thread-safe pool of 4 lazily-allocated BlockCache slabs.
// Avoids 64 KiB stack allocation / ReleaseSafe 0xAA memset on every `run()`,
// supports recursive `run()` calls (WndProc, qsort, DllMain, SEH) and
// multi-threaded guests, and keeps warm blocks across re-entries.
const POOL_SIZE = 4;
var pool_mutex: runtime.Mutex = .{};
var pool_slabs: [POOL_SIZE]?*BlockCache = @splat(null);
var pool_busy: [POOL_SIZE]bool = @splat(false);

pub const PoolLease = struct {
    cache: *BlockCache,
    slot: ?usize,
};

const use_anon_mmap = builtin.os.tag == .linux or builtin.os.tag == .macos;
const page_align = std.heap.page_size_min;

fn allocCache() ?*BlockCache {
    if (comptime use_anon_mmap) {
        const len = std.mem.alignForward(usize, @sizeOf(BlockCache), page_align);
        const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
        const bytes = std.posix.mmap(null, len, prot, flags, -1, 0) catch return null;
        const ptr: *BlockCache = @ptrCast(bytes.ptr);
        ptr.initInPlace();
        return ptr;
    }
    const ptr = std.heap.page_allocator.create(BlockCache) catch return null;
    ptr.initInPlace();
    return ptr;
}

fn freeCache(ptr: *BlockCache) void {
    if (comptime use_anon_mmap) {
        const len = std.mem.alignForward(usize, @sizeOf(BlockCache), page_align);
        const raw: [*]align(page_align) u8 = @ptrCast(@alignCast(ptr));
        std.posix.munmap(raw[0..len]);
        return;
    }
    std.heap.page_allocator.destroy(ptr);
}

pub fn acquireCache() ?PoolLease {
    pool_mutex.lock();
    defer pool_mutex.unlock();
    for (0..POOL_SIZE) |i| {
        if (!pool_busy[i]) {
            const slab = pool_slabs[i] orelse blk: {
                const ptr = allocCache() orelse return null;
                pool_slabs[i] = ptr;
                break :blk ptr;
            };
            pool_busy[i] = true;
            return .{ .cache = slab, .slot = i };
        }
    }
    const temp = allocCache() orelse return null;
    return .{ .cache = temp, .slot = null };
}

pub fn releaseCache(lease: PoolLease) void {
    if (lease.slot) |i| {
        pool_mutex.lock();
        defer pool_mutex.unlock();
        pool_busy[i] = false;
    } else {
        freeCache(lease.cache);
    }
}

/// FNV-1a 64-bit hash of guest code bytes for writable-block validation.
pub fn hashCode(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}
