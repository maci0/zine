//! W^X native AArch64 (ARM64) dynamic binary translator (Tier 2) for
//! `aarch64-linux` (`mprotect` RW<->RX) and `aarch64-macos` (`MAP_JIT` +
//! `pthread_jit_write_protect_np`).
//!
//! Compiles guest 32-bit x86 basic blocks on demand into native ARM64 + NEON/FP
//! machine code inside a 4 MiB W^X slab, operating directly on `GuestMemory`
//! with bounds, write-protection, and exact 4 KiB SMC page guards.

const std = @import("std");
const builtin = @import("builtin");
const trace = @import("../trace.zig");
const profiler = @import("../profiler.zig");
const log = @import("../log.zig");
const cpu_mod = @import("cpu.zig");
const decoder = @import("decoder.zig");
const flags_mod = @import("flags.zig");
const thunks = @import("thunks.zig");
const exception = @import("exception.zig");
const state = @import("aarch64_jit/state.zig");
const emitter = @import("aarch64_jit/emitter.zig");
const compiler = @import("aarch64_jit/compiler.zig");

const Cpu = cpu_mod.Cpu;
const AArch64Jit = state.AArch64Jit;
const ExitReason = state.ExitReason;
const hashCode = state.hashCode;

pub const supported = state.supported;

inline fn eflagsToNzcv(ef: u32) u32 {
    var nzcv: u32 = 0;
    if ((ef & flags_mod.FLAG_SF) != 0) nzcv |= 1 << 31;
    if ((ef & flags_mod.FLAG_ZF) != 0) nzcv |= 1 << 30;
    if ((ef & flags_mod.FLAG_CF) != 0) nzcv |= 1 << 29;
    if ((ef & flags_mod.FLAG_OF) != 0) nzcv |= 1 << 28;
    return nzcv;
}

inline fn nzcvToEflags(prev_ef: u32, nzcv: u32) u32 {
    const mask = flags_mod.FLAG_SF | flags_mod.FLAG_ZF | flags_mod.FLAG_CF | flags_mod.FLAG_OF;
    var ef = prev_ef & ~mask;
    if ((nzcv & (1 << 31)) != 0) ef |= flags_mod.FLAG_SF;
    if ((nzcv & (1 << 30)) != 0) ef |= flags_mod.FLAG_ZF;
    if ((nzcv & (1 << 29)) != 0) ef |= flags_mod.FLAG_CF;
    if ((nzcv & (1 << 28)) != 0) ef |= flags_mod.FLAG_OF;
    return ef;
}

fn validateBlocksIfNeeded(jit: *AArch64Jit, cpu: *const Cpu, slot: u16) bool {
    const entry = jit.state.table[slot];
    if (entry.block_idx == state.RO_BLOCK_IDX) return true;
    if (entry.block_idx >= jit.block_count) {
        jit.reset();
        return false;
    }
    const blk = &jit.blocks[entry.block_idx];
    if (blk.validated_epoch == jit.stub_epoch) return true;
    const len = blk.end_eip -% blk.start_eip;
    const bytes = cpu.memory.readSlice(blk.start_eip, len) orelse {
        jit.reset();
        return false;
    };
    if (hashCode(bytes) != blk.code_hash) {
        jit.reset();
        return false;
    }
    blk.validated_epoch = jit.stub_epoch;
    return true;
}

fn execGuestRep(jit: *AArch64Jit, cpu: *Cpu, reason: ExitReason) void {
    const count = cpu.ecx;
    if (count == 0) return;
    const df = cpu.flags.getDF();
    const is_dword = reason == .rep_stosd or reason == .rep_movsd;
    const elem: u64 = if (is_dword) 4 else 1;
    const total64 = @as(u64, count) * elem;
    const mem_ptr = cpu.memory.base.ptr;
    const mem_base = cpu.memory.base_addr;
    const mem_limit = jit.state.mem_limit;
    const wtail = jit.state.writable_tail;

    if (reason == .rep_stosb or reason == .rep_stosd) {
        const edi = cpu.edi;
        if (!df and total64 <= 0xFFFF_FFFF and edi >= mem_base and
            (@as(u64, edi - mem_base) + total64) <= mem_limit and
            (edi >= wtail or cpu.memory.writeRangeAllowed(edi, total64)))
        {
            const total: u32 = @intCast(total64);
            const dst = mem_ptr + (edi - mem_base);
            if (is_dword) {
                const d32: [*]align(1) u32 = @ptrCast(dst);
                @memset(d32[0..count], std.mem.nativeToLittle(u32, cpu.eax));
            } else {
                @memset(dst[0..count], @truncate(cpu.eax));
            }
            cpu.edi = edi +% total;
            cpu.ecx = 0;
            if (jit.pageRangeHasCode(edi, total)) _ = jit.checkSmcOverlap(edi, total);
            return;
        }
        const elem32: u32 = @intCast(elem);
        const delta: u32 = if (df) (0 -% elem32) else elem32;
        var cur = edi;
        var n = count;
        var hit_code = false;
        while (n > 0) : (n -= 1) {
            if (is_dword) cpu.memory.write32(cur, cpu.eax) else cpu.memory.write8(cur, @truncate(cpu.eax));
            if (jit.pageRangeHasCode(cur, elem32)) hit_code = true;
            cur +%= delta;
        }
        cpu.edi = cur;
        cpu.ecx = 0;
        if (hit_code) jit.reset();
        return;
    }

    if (reason == .rep_movsb or reason == .rep_movsd) {
        const esi = cpu.esi;
        const edi = cpu.edi;
        if (!df and total64 <= 0xFFFF_FFFF and
            esi >= mem_base and (@as(u64, esi - mem_base) + total64) <= mem_limit and
            edi >= mem_base and (@as(u64, edi - mem_base) + total64) <= mem_limit and
            (edi >= wtail or cpu.memory.writeRangeAllowed(edi, total64)))
        {
            const total: u32 = @intCast(total64);
            const src_p = mem_ptr + (esi - mem_base);
            const dst_p = mem_ptr + (edi - mem_base);
            if (@as(u64, edi) + total <= esi or @as(u64, esi) + total <= edi) {
                @memcpy(dst_p[0..total], src_p[0..total]);
            } else if (edi <= esi) {
                @memmove(dst_p[0..total], src_p[0..total]);
            } else if (is_dword) {
                const s32: [*]align(1) const u32 = @ptrCast(src_p);
                const d32: [*]align(1) u32 = @ptrCast(dst_p);
                for (0..count) |k| d32[k] = s32[k];
            } else {
                for (0..count) |k| dst_p[k] = src_p[k];
            }
            cpu.esi = esi +% total;
            cpu.edi = edi +% total;
            cpu.ecx = 0;
            if (jit.pageRangeHasCode(edi, total)) _ = jit.checkSmcOverlap(edi, total);
            return;
        }
        const elem32: u32 = @intCast(elem);
        const delta: u32 = if (df) (0 -% elem32) else elem32;
        var s = esi;
        var d = edi;
        var n = count;
        var hit_code = false;
        while (n > 0) : (n -= 1) {
            if (is_dword) cpu.memory.write32(d, cpu.memory.read32(s)) else cpu.memory.write8(d, cpu.memory.read8(s));
            if (jit.pageRangeHasCode(d, elem32)) hit_code = true;
            s +%= delta;
            d +%= delta;
        }
        cpu.esi = s;
        cpu.edi = d;
        cpu.ecx = 0;
        if (hit_code) jit.reset();
        return;
    }

    // REPNZ SCASB
    const al: u8 = @truncate(cpu.eax);
    const edi = cpu.edi;
    if (!df and edi >= mem_base and (@as(u64, edi - mem_base) + count) <= mem_limit) {
        const slice = (mem_ptr + (edi - mem_base))[0..count];
        const stop = std.mem.findScalar(u8, slice, al);
        const last = stop orelse (count - 1);
        const b: u32 = slice[last];
        const done: u32 = @intCast(last + 1);
        cpu.edi = edi +% done;
        cpu.ecx = count - done;
        cpu.flags.update(.sub, .byte, @as(u32, al) -% b, al, b);
        return;
    }
    const delta: u32 = if (df) 0xFFFF_FFFF else 1;
    var cur = edi;
    var n = count;
    while (n > 0) {
        const b: u32 = cpu.memory.read8(cur);
        cpu.flags.update(.sub, .byte, @as(u32, al) -% b, al, b);
        cur +%= delta;
        n -= 1;
        if (b == al) break;
    }
    cpu.edi = cur;
    cpu.ecx = n;
}

/// Runs `cpu` until `cpu.halted` using the W^X native AArch64 dynamic binary translator.
/// Returns `false` if unavailable, tracing/profiling is enabled, or `GuestMemory` is too small.
pub fn run(comptime Callbacks: type, cpu: *Cpu) bool {
    if (comptime !supported) return false;
    if (cpu.memory.native_linear) return false;
    if (trace.enable_instructions or profiler.enabled.load(.monotonic)) return false;

    const mem_base = cpu.memory.base_addr;
    const lim64 = @min(@as(u64, cpu.memory.base.len), @as(u64, 0x1_0000_0000) - @as(u64, mem_base));
    if (lim64 < 16) return false;
    const mem_limit: u32 = @intCast(@min(lim64, 0xFFFF_FFFF));

    const lease = state.acquireJit(emitter.emitTrampolineAndEpilogue) orelse return false;
    defer state.releaseJit(lease);
    const jit = lease.jit;

    const mem_ptr = @intFromPtr(cpu.memory.base.ptr);
    const mem_len = cpu.memory.base.len;
    if (jit.last_mem_ptr != mem_ptr or jit.last_mem_len != mem_len or
        jit.last_base_addr != mem_base or jit.last_pe_end != cpu.memory.pe_image_end)
    {
        if (jit.used_slot_count > 0 or jit.block_count > 0) jit.reset();
        jit.last_mem_ptr = mem_ptr;
        jit.last_mem_len = mem_len;
        jit.last_base_addr = mem_base;
        jit.last_pe_end = cpu.memory.pe_image_end;
    } else if (builtin.is_test and (jit.used_slot_count > 0 or jit.block_count > 0)) {
        jit.reset();
    } else if (jit.block_count > 0) {
        jit.stub_epoch +%= 1;
    }

    jit.state.mem_base = mem_base;
    jit.state.mem_limit = mem_limit;
    jit.state.mem_ptr = mem_ptr;
    const init_primary_w = cpu.memory.primaryWritableRange();
    jit.state.writable_tail = cpu.memory.writableTailStart();
    jit.state.w0_start = init_primary_w.start;
    jit.state.w0_len = init_primary_w.len;

    var next_eip: u32 = cpu.eip;

    while (!cpu.halted) {
        if (trace.enable_instructions or profiler.enabled.load(.monotonic)) {
            cpu.eip = next_eip;
            return false;
        }

        const slot = AArch64Jit.hashSlot(next_eip);
        var entry_code: usize = 0;
        if (jit.state.table[slot].eip == next_eip and jit.state.table[slot].code != 0) {
            if (validateBlocksIfNeeded(jit, cpu, slot)) {
                entry_code = jit.state.table[slot].code;
            }
        }
        if (entry_code == 0) {
            entry_code = compiler.compileBatch(jit, cpu, next_eip) orelse {
                cpu.eip = next_eip;
                if (cpu.memory.readArray(16, next_eip)) |code| {
                    log.err("x86: zero-length instruction at 0x{X} (byte 0x{X:0>2})", .{ next_eip, code[0] });
                    cpu.halted = true;
                } else {
                    exception.raiseAt(cpu, next_eip, exception.access_violation);
                    next_eip = cpu.eip;
                    continue;
                }
                break;
            };
        }

        if (!jit.setWritable(false)) return false;

        const orig_ef = cpu.flags.toEflags();
        jit.state.gprs = cpu.gprs().*;
        jit.state.nzcv = eflagsToNzcv(orig_ef);
        jit.state.fs_base = cpu.fs_base;
        jit.state.xmm = cpu.xmm;

        jit.trampoline(
            &jit.state,
            entry_code,
            @intFromPtr(&jit.state.wcode_bytes),
            @intFromPtr(&jit.state.table),
            jit.epilogue_addr,
        );

        cpu.gprs().* = jit.state.gprs;
        cpu.flags.fromEflags(nzcvToEflags(orig_ef, jit.state.nzcv));
        cpu.xmm = jit.state.xmm;
        next_eip = jit.state.next_eip;

        const reason: ExitReason = @fromBackingInt(@intCast(jit.state.exit_reason));
        switch (reason) {
            .dispatch => {},
            .patch_b, .patch_bcond => {
                const patch_site = jit.state.patch_site;
                const gen_before = jit.generation;
                const tslot = AArch64Jit.hashSlot(next_eip);
                var target_code: usize = 0;
                if (jit.state.table[tslot].eip == next_eip and jit.state.table[tslot].code != 0) {
                    if (validateBlocksIfNeeded(jit, cpu, tslot)) target_code = jit.state.table[tslot].code;
                }
                if (target_code == 0) {
                    target_code = compiler.compileBatch(jit, cpu, next_eip) orelse 0;
                }
                if (target_code != 0 and jit.generation == gen_before and patch_site != 0) {
                    const slab_start = @intFromPtr(jit.slab.ptr);
                    if (patch_site >= slab_start and patch_site + 4 <= slab_start + jit.slab.len) {
                        const delta: i64 = @as(i64, @intCast(target_code)) - @as(i64, @intCast(patch_site));
                        const word_delta: i32 = @intCast(delta >> 2);
                        const in_range = if (reason == .patch_b)
                            (word_delta >= -0x0200_0000 and word_delta < 0x0200_0000)
                        else
                            (word_delta >= -0x0004_0000 and word_delta < 0x0004_0000);
                        if (in_range and jit.setWritable(true)) {
                            const dst_ptr: *align(1) u32 = @ptrFromInt(patch_site);
                            const orig = std.mem.littleToNative(u32, dst_ptr.*);
                            const patched: u32 = if (reason == .patch_b)
                                0x1400_0000 | (@as(u32, @bitCast(word_delta)) & 0x03FF_FFFF)
                            else
                                (orig & 0xFF00_001F) | ((@as(u32, @bitCast(word_delta)) & 0x7_FFFF) << 5);
                            dst_ptr.* = std.mem.nativeToLittle(u32, patched);
                            state.flushICache(@ptrFromInt(patch_site), 4);
                        }
                    }
                }
            },
            .fallback => {
                const insn_eip = next_eip;
                const code = cpu.memory.readArray(16, insn_eip) orelse {
                    exception.raiseAt(cpu, insn_eip, exception.access_violation);
                    next_eip = cpu.eip;
                    continue;
                };
                const insn = decoder.decode(code);
                cpu.eip = insn_eip +% insn.length;
                Callbacks.executeInsn(cpu, &insn);
                next_eip = cpu.eip;
                // Only bump validation epoch if fallback could have written guest memory.
                const read_only = insn.opcode == 0xFC or insn.opcode == 0xFD or
                    (insn.op0_kind != .mem and insn.opcode != 0xA4 and insn.opcode != 0xA5 and
                        insn.opcode != 0xAA and insn.opcode != 0xAB and insn.opcode != 0xC8 and
                        insn.opcode != 0xE8 and (insn.opcode < 0x50 or insn.opcode > 0x57) and
                        insn.opcode != 0x68 and insn.opcode != 0x6A);
                if (!read_only and jit.block_count > 0) jit.stub_epoch +%= 1;
            },
            .smc_write => {
                _ = jit.checkSmcOverlap(jit.state.smc_addr, jit.state.smc_size);
            },
            .halt => {
                cpu.eip = next_eip;
                cpu.halted = true;
                return true;
            },
            .int_fe => {
                cpu.eip = next_eip;
                thunks.dispatch(cpu);
                next_eip = cpu.eip;
                const primary_w = cpu.memory.primaryWritableRange();
                jit.state.writable_tail = cpu.memory.writableTailStart();
                jit.state.w0_start = primary_w.start;
                jit.state.w0_len = primary_w.len;
                if (jit.block_count > 0) jit.stub_epoch +%= 1;
            },
            .rep_stosb, .rep_stosd, .rep_movsb, .rep_movsd, .repnz_scasb => {
                execGuestRep(jit, cpu, reason);
            },
        }
    }

    cpu.eip = next_eip;
    return true;
}
