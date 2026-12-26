//! Guarded memory accessors, condition/reg8 helpers, SMC validation, and out-of-line loop helpers.

const std = @import("std");
const builtin = @import("builtin");
const cpu_mod = @import("../cpu.zig");
const decoder = @import("../decoder.zig");
const exception = @import("../exception.zig");
const flags_mod = @import("../flags.zig");
const ir = @import("ir.zig");

const Cpu = cpu_mod.Cpu;
const Op = ir.Op;
const BlockCache = ir.BlockCache;
const hashCode = ir.hashCode;

// --- Condition code evaluation helpers ---

pub inline fn evalCmpCC32(cc: u4, a: u32, b: u32) bool {
    return switch (cc) {
        0x0 => @subWithOverflow(@as(i32, @bitCast(a)), @as(i32, @bitCast(b)))[1] != 0,
        0x1 => @subWithOverflow(@as(i32, @bitCast(a)), @as(i32, @bitCast(b)))[1] == 0,
        0x2 => a < b,
        0x3 => a >= b,
        0x4 => a == b,
        0x5 => a != b,
        0x6 => a <= b,
        0x7 => a > b,
        0x8 => @as(i32, @bitCast(a -% b)) < 0,
        0x9 => @as(i32, @bitCast(a -% b)) >= 0,
        0xA => (@popCount(@as(u8, @truncate(a -% b))) & 1) == 0,
        0xB => (@popCount(@as(u8, @truncate(a -% b))) & 1) != 0,
        0xC => @as(i32, @bitCast(a)) < @as(i32, @bitCast(b)),
        0xD => @as(i32, @bitCast(a)) >= @as(i32, @bitCast(b)),
        0xE => @as(i32, @bitCast(a)) <= @as(i32, @bitCast(b)),
        0xF => @as(i32, @bitCast(a)) > @as(i32, @bitCast(b)),
    };
}

pub inline fn evalLogicCC32(cc: u4, res: u32) bool {
    return switch (cc) {
        0x0, 0x2 => false, // O, B
        0x1, 0x3 => true, // NO, AE
        0x4, 0x6 => res == 0, // E, BE (CF=0)
        0x5, 0x7 => res != 0, // NE, A (CF=0)
        0x8, 0xC => @as(i32, @bitCast(res)) < 0, // S, L (OF=0)
        0x9, 0xD => @as(i32, @bitCast(res)) >= 0, // NS, GE (OF=0)
        0xA => (@popCount(@as(u8, @truncate(res))) & 1) == 0,
        0xB => (@popCount(@as(u8, @truncate(res))) & 1) != 0,
        0xE => @as(i32, @bitCast(res)) <= 0, // LE (OF=0)
        0xF => @as(i32, @bitCast(res)) > 0, // G (OF=0)
    };
}

pub inline fn evalLogicCC8(cc: u4, res: u8) bool {
    return switch (cc) {
        0x0, 0x2 => false,
        0x1, 0x3 => true,
        0x4, 0x6 => res == 0,
        0x5, 0x7 => res != 0,
        0x8, 0xC => @as(i8, @bitCast(res)) < 0,
        0x9, 0xD => @as(i8, @bitCast(res)) >= 0,
        0xA => (@popCount(res) & 1) == 0,
        0xB => (@popCount(res) & 1) != 0,
        0xE => @as(i8, @bitCast(res)) <= 0,
        0xF => @as(i8, @bitCast(res)) > 0,
    };
}

pub inline fn getReg8(r: *const [8]u32, idx: u3) u8 {
    if (comptime builtin.cpu.arch.endian() == .little) {
        const bytes: *const [32]u8 = @ptrCast(r);
        return bytes[((@as(usize, idx) & 3) << 2) | (idx >> 2)];
    }
    const shift: u5 = @as(u5, idx >> 2) * 8;
    return @truncate(r[idx & 3] >> shift);
}

pub inline fn setReg8(r: *[8]u32, idx: u3, val: u8) void {
    if (comptime builtin.cpu.arch.endian() == .little) {
        const bytes: *[32]u8 = @ptrCast(r);
        bytes[((@as(usize, idx) & 3) << 2) | (idx >> 2)] = val;
        return;
    }
    const shift: u5 = @as(u5, idx >> 2) * 8;
    const slot = &r[idx & 3];
    slot.* = (slot.* & ~(@as(u32, 0xFF) << shift)) | (@as(u32, val) << shift);
}

/// Checks if a guest store to `[addr, addr+size)` overlaps any cached writable
/// block; if so, flushes the cache and returns the guest EIP to resume from
/// (`op_next_eip[cur_op_idx]`), or null if no cached block was hit.
pub noinline fn handleCodeWrite(cache: *BlockCache, cur_op_idx: u16, addr: u32, size: u32) ?u32 {
    @branchHint(.cold);
    const w_end: u64 = @as(u64, addr) + size;
    var hit_any = false;
    for (cache.wblocks[0..cache.wblock_count]) |wb| {
        if (@as(u64, wb.start_eip) < w_end and @as(u64, wb.end_eip) > addr) {
            hit_any = true;
            break;
        }
    }
    if (!hit_any) return null;
    const resume_eip = cache.op_next_eip[cur_op_idx];
    cache.reset();
    return resume_eip;
}

/// Validates a writable block's bytes after a stub call; flushes cache if modified.
pub noinline fn validateWritableBlock(cache: *BlockCache, cpu: *const Cpu, widx: u16) bool {
    @branchHint(.cold);
    const wb = &cache.wblocks[widx];
    const len = wb.end_eip -% wb.start_eip;
    const bytes = cpu.memory.readSlice(wb.start_eip, len) orelse {
        cache.reset();
        return false;
    };
    if (hashCode(bytes) != wb.code_hash) {
        cache.reset();
        return false;
    }
    wb.validated_epoch = cache.stub_epoch;
    return true;
}

/// Fast memory accessors comptime-specialized on `linear` (native direct
/// guest pointers vs bounds-checked `GuestMemory` buffer).
pub fn MemOps(comptime linear: bool) type {
    return struct {
        pub inline fn read32(ptr: [*]u8, base: u32, lim: u32, addr: u32) u32 {
            if (linear) {
                if (addr < 4096) return 0;
                return std.mem.readInt(u32, @as(*const [4]u8, @ptrFromInt(addr)), .little);
            }
            const off = addr -% base;
            if (off <= lim - 4) return std.mem.readInt(u32, @ptrCast(ptr + off), .little);
            return 0;
        }

        pub inline fn read16(ptr: [*]u8, base: u32, lim: u32, addr: u32) u16 {
            if (linear) {
                if (addr < 4096) return 0;
                return std.mem.readInt(u16, @as(*const [2]u8, @ptrFromInt(addr)), .little);
            }
            const off = addr -% base;
            if (off <= lim - 2) return std.mem.readInt(u16, @ptrCast(ptr + off), .little);
            return 0;
        }

        pub inline fn read8(ptr: [*]u8, base: u32, lim: u32, addr: u32) u8 {
            if (linear) {
                if (addr < 4096) return 0;
                return @as(*const u8, @ptrFromInt(addr)).*;
            }
            const off = addr -% base;
            if (off <= lim - 1) return ptr[off];
            return 0;
        }

        pub inline fn read64(ptr: [*]u8, base: u32, lim: u32, addr: u32) u64 {
            if (linear) {
                if (addr < 4096 or addr > 0xFFFF_FFF8) return 0;
                return std.mem.littleToNative(u64, @as(*align(1) const u64, @ptrFromInt(addr)).*);
            }
            const off = addr -% base;
            if (off <= lim - 8) return std.mem.littleToNative(u64, @as(*align(1) const u64, @ptrCast(ptr + off)).*);
            return 0;
        }

        pub inline fn read128(ptr: [*]u8, base: u32, lim: u32, addr: u32) u128 {
            if (linear) {
                if (addr < 4096 or addr > 0xFFFF_FFF0) return 0;
                return std.mem.littleToNative(u128, @as(*align(1) const u128, @ptrFromInt(addr)).*);
            }
            const off = addr -% base;
            if (off <= lim - 16) return std.mem.littleToNative(u128, @as(*align(1) const u128, @ptrCast(ptr + off)).*);
            return 0;
        }

        pub inline fn write32(c: *Cpu, ptr: [*]u8, base: u32, lim: u32, wtail: u32, addr: u32, val: u32) void {
            if (linear) {
                if (addr < 4096) return;
                std.mem.writeInt(u32, @as(*[4]u8, @ptrFromInt(addr)), val, .little);
                return;
            }
            if (addr < wtail and c.memory.isWriteProtected(addr)) return;
            const off = addr -% base;
            if (off <= lim - 4) std.mem.writeInt(u32, @ptrCast(ptr + off), val, .little);
        }

        pub inline fn write16(c: *Cpu, ptr: [*]u8, base: u32, lim: u32, wtail: u32, addr: u32, val: u16) void {
            if (linear) {
                if (addr < 4096) return;
                std.mem.writeInt(u16, @as(*[2]u8, @ptrFromInt(addr)), val, .little);
                return;
            }
            if (addr < wtail and c.memory.isWriteProtected(addr)) return;
            const off = addr -% base;
            if (off <= lim - 2) std.mem.writeInt(u16, @ptrCast(ptr + off), val, .little);
        }

        pub inline fn write8(c: *Cpu, ptr: [*]u8, base: u32, lim: u32, wtail: u32, addr: u32, val: u8) void {
            if (linear) {
                if (addr < 4096) return;
                @as(*u8, @ptrFromInt(addr)).* = val;
                return;
            }
            if (addr < wtail and c.memory.isWriteProtected(addr)) return;
            const off = addr -% base;
            if (off <= lim - 1) ptr[off] = val;
        }

        pub inline fn write64(c: *Cpu, ptr: [*]u8, base: u32, lim: u32, wtail: u32, w0s: u32, w0l: u32, addr: u32, val: u64) void {
            const v = std.mem.nativeToLittle(u64, val);
            if (linear) {
                if (addr < 4096 or addr > 0xFFFF_FFF8) return;
                @as(*align(1) u64, @ptrFromInt(addr)).* = v;
                return;
            }
            if (addr < wtail) {
                const woff = addr -% w0s;
                if (w0l < 8 or woff > w0l - 8) {
                    if (!c.memory.writeRangeAllowed(addr, 8)) return;
                }
            }
            const off = addr -% base;
            if (off <= lim - 8) @as(*align(1) u64, @ptrCast(ptr + off)).* = v;
        }

        pub inline fn write128(c: *Cpu, ptr: [*]u8, base: u32, lim: u32, wtail: u32, w0s: u32, w0l: u32, addr: u32, val: u128) void {
            const v = std.mem.nativeToLittle(u128, val);
            if (linear) {
                if (addr < 4096 or addr > 0xFFFF_FFF0) return;
                @as(*align(1) u128, @ptrFromInt(addr)).* = v;
                return;
            }
            if (addr < wtail) {
                const woff = addr -% w0s;
                if (w0l < 16 or woff > w0l - 16) {
                    if (!c.memory.writeRangeAllowed(addr, 16)) return;
                }
            }
            const off = addr -% base;
            if (off <= lim - 16) @as(*align(1) u128, @ptrCast(ptr + off)).* = v;
        }
    };
}

/// Out-of-line helper for `.fallback` so `runLoop` stays compact with zero register spills.
/// Returns `null` to continue inline at `pc += 1`, or a `u32` target EIP to dispatch via `outer`.
pub noinline fn execFallback(
    comptime Callbacks: type,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    cur_block_eip: u32,
    op: Op,
) ?u32 {
    @branchHint(.cold);
    const insn_eip: u32 = @bitCast(op.imm);
    const expected_next = insn_eip +% op.a;
    cpu.gprs().* = r.*;
    cpu.eip = expected_next;
    const code = cpu.memory.readArray(16, insn_eip) orelse {
        exception.raiseAt(cpu, insn_eip, exception.access_violation);
        r.* = cpu.gprs().*;
        return cpu.eip;
    };
    const insn = decoder.decode(code);
    Callbacks.executeInsn(cpu, &insn);
    r.* = cpu.gprs().*;
    if (cpu.halted) return cpu.eip;
    if (cache.wblock_count > 0) {
        cache.stub_epoch +%= 1;
        if (cpu.eip == expected_next and op.b == 0) {
            const cslot = BlockCache.hashSlot(cur_block_eip);
            const centry = &cache.blocks[cslot];
            if (centry.eip == cur_block_eip and centry.wblock_idx != 0xFFFF) {
                if (!validateWritableBlock(cache, cpu, centry.wblock_idx)) {
                    return expected_next;
                }
            }
        }
    }
    if (cpu.eip != expected_next or op.b != 0) return cpu.eip;
    return null;
}

/// Out-of-line helper for `REP STOSB`/`REP STOSD` (keeps nested loops out of `sw: switch`).
pub noinline fn execRepStos(
    comptime linear: bool,
    comptime is_dword: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
) ?u32 {
    const Mem = MemOps(linear);
    const count = r[1];
    if (count == 0) return null;
    const edi = r[7];
    const df = cpu.flags.getDF();
    const elem: u64 = if (is_dword) 4 else 1;
    const total64: u64 = @as(u64, count) * elem;
    const fast_ok = !df and total64 <= 0xFFFF_FFFF and (if (linear)
        edi >= 4096 and @as(u64, edi) + total64 <= 0x1_0000_0000
    else
        edi >= mem_base and (@as(u64, edi - mem_base) + total64) <= mem_limit and
            (edi >= writable_tail or cpu.memory.writeRangeAllowed(edi, total64)));
    if (fast_ok) {
        const total: u32 = @intCast(total64);
        const dst_u8: [*]u8 = if (linear) @ptrFromInt(edi) else mem_ptr + (edi - mem_base);
        if (is_dword) {
            const dst: [*]align(1) u32 = @ptrCast(dst_u8);
            @memset(dst[0..count], std.mem.nativeToLittle(u32, r[0]));
        } else {
            @memset(dst_u8[0..count], @truncate(r[0]));
        }
        r[7] = edi +% total;
        r[1] = 0;
        if (cache.pageRangeHasCode(edi, total)) {
            @branchHint(.unlikely);
            return handleCodeWrite(cache, op_idx, edi, total);
        }
        return null;
    }
    const delta: u32 = if (df) (0 -% @as(u32, @intCast(elem))) else @intCast(elem);
    var cur = edi;
    var n = count;
    var hit_code = false;
    while (n > 0) : (n -= 1) {
        if (is_dword) {
            Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, cur, r[0]);
        } else {
            Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, cur, @truncate(r[0]));
        }
        if (cache.pageHasCodeSpan(cur, if (is_dword) 4 else 1)) hit_code = true;
        cur +%= delta;
    }
    r[7] = cur;
    r[1] = 0;
    if (hit_code) {
        @branchHint(.unlikely);
        const re = cache.op_next_eip[op_idx];
        cache.reset();
        return re;
    }
    return null;
}

/// Out-of-line helper for `REP MOVSB`/`REP MOVSD`.
pub noinline fn execRepMovs(
    comptime linear: bool,
    comptime is_dword: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
) ?u32 {
    const Mem = MemOps(linear);
    const count = r[1];
    if (count == 0) return null;
    const esi = r[6];
    const edi = r[7];
    const df = cpu.flags.getDF();
    const elem: u64 = if (is_dword) 4 else 1;
    const total64: u64 = @as(u64, count) * elem;
    const fast_ok = !df and total64 <= 0xFFFF_FFFF and (if (linear)
        esi >= 4096 and @as(u64, esi) + total64 <= 0x1_0000_0000 and
            edi >= 4096 and @as(u64, edi) + total64 <= 0x1_0000_0000
    else
        esi >= mem_base and (@as(u64, esi - mem_base) + total64) <= mem_limit and
            edi >= mem_base and (@as(u64, edi - mem_base) + total64) <= mem_limit and
            (edi >= writable_tail or cpu.memory.writeRangeAllowed(edi, total64)));
    if (fast_ok) {
        const total: u32 = @intCast(total64);
        const src_p: [*]const u8 = if (linear) @ptrFromInt(esi) else mem_ptr + (esi - mem_base);
        const dst_p: [*]u8 = if (linear) @ptrFromInt(edi) else mem_ptr + (edi - mem_base);
        const src64: u64 = esi;
        const dst64: u64 = edi;
        if (dst64 + total <= src64 or dst64 >= src64 + total) {
            @memcpy(dst_p[0..total], src_p[0..total]);
        } else if (dst64 <= src64) {
            @memmove(dst_p[0..total], src_p[0..total]);
        } else if (is_dword) {
            const s32: [*]align(1) const u32 = @ptrCast(src_p);
            const d32: [*]align(1) u32 = @ptrCast(dst_p);
            for (0..count) |k| d32[k] = s32[k];
        } else {
            for (0..count) |k| dst_p[k] = src_p[k];
        }
        r[6] = esi +% total;
        r[7] = edi +% total;
        r[1] = 0;
        if (cache.pageRangeHasCode(edi, total)) {
            @branchHint(.unlikely);
            return handleCodeWrite(cache, op_idx, edi, total);
        }
        return null;
    }
    const delta: u32 = if (df) (0 -% @as(u32, @intCast(elem))) else @intCast(elem);
    var s = esi;
    var d = edi;
    var n = count;
    var hit_code = false;
    while (n > 0) : (n -= 1) {
        if (is_dword) {
            Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, d, Mem.read32(mem_ptr, mem_base, mem_limit, s));
        } else {
            Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, d, Mem.read8(mem_ptr, mem_base, mem_limit, s));
        }
        if (cache.pageHasCodeSpan(d, if (is_dword) 4 else 1)) hit_code = true;
        s +%= delta;
        d +%= delta;
    }
    r[6] = s;
    r[7] = d;
    r[1] = 0;
    if (hit_code) {
        @branchHint(.unlikely);
        const re = cache.op_next_eip[op_idx];
        cache.reset();
        return re;
    }
    return null;
}

/// Out-of-line helper for `REPNZ SCASB`.
pub noinline fn execRepnzScasb(
    comptime linear: bool,
    cpu: *Cpu,
    r: *[8]u32,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
) void {
    const Mem = MemOps(linear);
    const count = r[1];
    if (count == 0) return;
    const al: u8 = @truncate(r[0]);
    const edi = r[7];
    const df = cpu.flags.getDF();
    const fast_ok = !df and (if (linear)
        edi >= 4096 and @as(u64, edi) + count <= 0x1_0000_0000
    else
        edi >= mem_base and (@as(u64, edi - mem_base) + count) <= mem_limit);
    if (fast_ok) {
        const p: [*]const u8 = if (linear) @ptrFromInt(edi) else mem_ptr + (edi - mem_base);
        const slice = p[0..count];
        const stop = std.mem.findScalar(u8, slice, al);
        const last = stop orelse (count - 1);
        const b: u32 = slice[last];
        const done: u32 = @intCast(last + 1);
        r[7] = edi +% done;
        r[1] = count - done;
        cpu.flags.update(.sub, .byte, @as(u32, al) -% b, al, b);
        return;
    }
    const delta: u32 = if (df) 0xFFFF_FFFF else 1;
    var cur = edi;
    var n = count;
    while (n > 0) {
        const b: u32 = Mem.read8(mem_ptr, mem_base, mem_limit, cur);
        cpu.flags.update(.sub, .byte, @as(u32, al) -% b, al, b);
        cur +%= delta;
        n -= 1;
        if (b == al) break;
    }
    r[7] = cur;
    r[1] = n;
}

/// Out-of-line native loop helper for `store8_add_cmp_jb_loop`.
pub noinline fn execStore8AddCmpJbLoop(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op: Op,
    lim: u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
) ?u32 {
    const Mem = MemOps(linear);
    const idx_reg: u3 = @truncate(op.a);
    const step_reg: u3 = @truncate(op.a >> 4);
    const val: u8 = op.b;
    const disp: u32 = @bitCast(op.imm);
    var cur = r[idx_reg];
    const step = r[step_reg];
    const first_addr = cur +% disp;
    const span_end64: u64 = @as(u64, disp) + @as(u64, lim);
    const fast_ok = step != 0 and cur < lim and
        (@as(u64, lim) + @as(u64, step) <= 0x1_0000_0000) and
        span_end64 <= 0x1_0000_0000 and
        (first_addr < span_end64) and
        !cache.pageRangeHasCode(first_addr, @intCast(span_end64 - first_addr)) and
        (if (linear)
            disp >= 4096 and first_addr >= 4096
        else
            disp >= mem_base and (span_end64 - mem_base) <= mem_limit and
                (first_addr >= writable_tail or cpu.memory.writeRangeAllowed(first_addr, span_end64 - first_addr)));
    if (fast_ok) {
        if (linear) {
            const base_p: [*]u8 = @ptrFromInt(disp);
            while (true) {
                base_p[cur] = val;
                cur +%= step;
                if (cur >= lim) break;
            }
        } else {
            const base_p = mem_ptr + (disp - mem_base);
            while (true) {
                base_p[cur] = val;
                cur +%= step;
                if (cur >= lim) break;
            }
        }
    } else {
        while (true) {
            const addr = cur +% disp;
            Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, val);
            if (cache.pageHasCode(addr)) {
                @branchHint(.unlikely);
                r[idx_reg] = cur;
                if (handleCodeWrite(cache, op_idx, addr, 1)) |re| return re;
            }
            cur +%= step;
            if (cur >= lim) break;
        }
    }
    r[idx_reg] = cur;
    cpu.flags.update(.sub, .dword, cur -% lim, cur, lim);
    return null;
}

/// Out-of-line native loop helper for `strcpy_bisd_loop`.
pub noinline fn execStrcpyBisdLoop(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op: Op,
    disp_src: u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
) ?u32 {
    const Mem = MemOps(linear);
    const base_reg: u3 = @truncate(op.a);
    const idx_reg: u3 = @truncate(op.a >> 4);
    const val_reg: u2 = @truncate(op.b);
    const is_mov8 = (op.b & 0x80) != 0;
    const dst_base_v = r[base_reg];
    const src_base_v: u32 = if (op.c == 0xF) 0 else r[@as(u3, @truncate(op.c))];
    const disp_dst: u32 = @bitCast(op.imm);
    var i = r[idx_reg];
    var val32 = r[val_reg];
    var ch: u8 = @truncate(val32);
    done: while (true) {
        const dst_addr = dst_base_v +% i +% disp_dst;
        const src_addr = src_base_v +% i +% disp_src;
        const dst_rem = 4096 - (dst_addr & 0xFFF);
        const src_rem = 4096 - (src_addr & 0xFFF);
        const chunk = @min(dst_rem, src_rem);
        const fast_page = !cache.pageHasCode(dst_addr) and (if (linear)
            dst_addr >= 4096 and src_addr >= 4096 and
                @as(u64, dst_addr) + chunk <= 0x1_0000_0000 and
                @as(u64, src_addr) + chunk <= 0x1_0000_0000
        else
            dst_addr >= mem_base and src_addr >= mem_base and
                (@as(u64, dst_addr - mem_base) + chunk) <= mem_limit and
                (@as(u64, src_addr - mem_base) + chunk) <= mem_limit and
                (dst_addr >= writable_tail or cpu.memory.writeRangeAllowed(dst_addr, chunk)));
        if (fast_page) {
            const dst_p: [*]u8 = if (linear) @ptrFromInt(dst_addr) else mem_ptr + (dst_addr - mem_base);
            const src_p: [*]const u8 = if (linear) @ptrFromInt(src_addr) else mem_ptr + (src_addr - mem_base);
            var k: u32 = 0;
            while (k + 4 <= chunk) {
                const c0 = src_p[k];
                dst_p[k] = ch;
                if (c0 == 0) {
                    i +%= k + 1;
                    ch = 0;
                    break :done;
                }
                const c1 = src_p[k + 1];
                dst_p[k + 1] = c0;
                if (c1 == 0) {
                    i +%= k + 2;
                    ch = 0;
                    break :done;
                }
                const c2 = src_p[k + 2];
                dst_p[k + 2] = c1;
                if (c2 == 0) {
                    i +%= k + 3;
                    ch = 0;
                    break :done;
                }
                const c3 = src_p[k + 3];
                dst_p[k + 3] = c2;
                if (c3 == 0) {
                    i +%= k + 4;
                    ch = 0;
                    break :done;
                }
                ch = c3;
                k += 4;
            }
            while (k < chunk) : (k += 1) {
                dst_p[k] = ch;
                ch = src_p[k];
                if (ch == 0) {
                    i +%= k + 1;
                    break :done;
                }
            }
            val32 = if (is_mov8) ((val32 & 0xFFFF_FF00) | ch) else ch;
            i +%= chunk;
        } else {
            Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, dst_addr, ch);
            if (cache.pageHasCode(dst_addr)) {
                @branchHint(.unlikely);
                r[idx_reg] = i;
                r[val_reg] = val32;
                if (handleCodeWrite(cache, op_idx, dst_addr, 1)) |re| return re;
            }
            ch = Mem.read8(mem_ptr, mem_base, mem_limit, src_addr);
            val32 = if (is_mov8) ((val32 & 0xFFFF_FF00) | ch) else ch;
            i +%= 1;
            if (ch == 0) break :done;
        }
    }
    r[idx_reg] = i;
    r[val_reg] = if (is_mov8) ((val32 & 0xFFFF_FF00) | ch) else ch;
    cpu.flags.update(.logic, .byte, 0, 0, 0);
    return null;
}

/// Out-of-line native loop helper for `sse_fill_loop`.
pub noinline fn execSseFillLoop(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op: Op,
    step: u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
    w0_start: u32,
    w0_len: u32,
) ?u32 {
    const Mem = MemOps(linear);
    const xmm_a: u3 = @truncate(op.a);
    const base_r: u3 = @truncate(op.a >> 4);
    const n_stores: u32 = op.b;
    const was_sub = op.c != 0;
    const disp0: u32 = @bitCast(op.imm);
    const v = cpu.xmm[xmm_a];
    var base = r[base_r];

    if (base != 0 and step != 0 and (0 -% base) % step == 0) {
        const total: u32 = 0 -% base;
        const start_addr = base +% disp0;
        const fast_ok = @as(u64, start_addr) + total <= 0x1_0000_0000 and
            !cache.pageRangeHasCode(start_addr, total) and
            (if (linear)
                start_addr >= 4096
            else
                start_addr >= mem_base and (@as(u64, start_addr - mem_base) + total) <= mem_limit and
                    (start_addr >= writable_tail or cpu.memory.writeRangeAllowed(start_addr, total)));
        if (fast_ok) {
            const dst_p: [*]u8 = if (linear) @ptrFromInt(start_addr) else mem_ptr + (start_addr - mem_base);
            const b0: u8 = @truncate(v);
            const splat16: u128 = @as(u128, b0) * 0x01010101_01010101_01010101_01010101;
            if (v == splat16) {
                @memset(dst_p[0..total], b0);
            } else {
                const dst128: [*]align(1) u128 = @ptrCast(dst_p);
                @memset(dst128[0 .. total / 16], std.mem.nativeToLittle(u128, v));
            }
            r[base_r] = 0;
            const old = 0 -% step;
            if (was_sub) {
                cpu.flags.update(.sub, .dword, 0, old, 0 -% step);
            } else {
                cpu.flags.update(.add, .dword, 0, old, step);
            }
            return null;
        }
    }

    var hit_code = false;
    while (true) {
        var k: u32 = 0;
        while (k < n_stores) : (k += 1) {
            const addr = base +% disp0 +% (k * 16);
            Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, v);
            if (cache.pageHasCodeSpan(addr, 16)) hit_code = true;
        }
        const old = base;
        base +%= step;
        if (base == 0) {
            r[base_r] = 0;
            if (was_sub) {
                cpu.flags.update(.sub, .dword, 0, old, 0 -% step);
            } else {
                cpu.flags.update(.add, .dword, 0, old, step);
            }
            break;
        }
        if (hit_code) {
            r[base_r] = base;
            const re = cache.op_next_eip[op_idx + 1];
            cache.reset();
            return re;
        }
    }
    if (hit_code) {
        @branchHint(.unlikely);
        const re = cache.op_next_eip[op_idx + 1];
        cache.reset();
        return re;
    }
    return null;
}

/// Out-of-line native loop helper for `sse_copy_loop`.
pub noinline fn execSseCopyLoop(
    comptime linear: bool,
    cpu: *Cpu,
    cache: *BlockCache,
    r: *[8]u32,
    op: Op,
    dd0: u32,
    step: u32,
    op_idx: u16,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
    writable_tail: u32,
    w0_start: u32,
    w0_len: u32,
) ?u32 {
    const Mem = MemOps(linear);
    const xA: u3 = @truncate(op.a);
    const xB: u3 = @truncate(op.a >> 4);
    const base_r: u3 = @truncate(op.b);
    const was_sub = (op.b & 0x10) != 0;
    const m_pairs: u32 = op.c;
    const ds0: u32 = @bitCast(op.imm);
    var base = r[base_r];

    if (base != 0 and step != 0 and (0 -% base) % step == 0) {
        const total: u32 = 0 -% base;
        const src_start = base +% ds0;
        const dst_start = base +% dd0;
        const src_end64: u64 = @as(u64, src_start) + total;
        const dst_end64: u64 = @as(u64, dst_start) + total;
        const disjoint = dst_end64 <= src_start or src_end64 <= dst_start;
        const fast_ok = disjoint and src_end64 <= 0x1_0000_0000 and dst_end64 <= 0x1_0000_0000 and
            !cache.pageRangeHasCode(dst_start, total) and
            (if (linear)
                src_start >= 4096 and dst_start >= 4096
            else
                src_start >= mem_base and (@as(u64, src_start - mem_base) + total) <= mem_limit and
                    dst_start >= mem_base and (@as(u64, dst_start - mem_base) + total) <= mem_limit and
                    (dst_start >= writable_tail or cpu.memory.writeRangeAllowed(dst_start, total)));
        if (fast_ok) {
            const src_p: [*]const u8 = if (linear) @ptrFromInt(src_start) else mem_ptr + (src_start - mem_base);
            const dst_p: [*]u8 = if (linear) @ptrFromInt(dst_start) else mem_ptr + (dst_start - mem_base);
            @memcpy(dst_p[0..total], src_p[0..total]);
            cpu.xmm[xA] = std.mem.littleToNative(u128, @as(*align(1) const u128, @ptrCast(src_p + total - 32)).*);
            cpu.xmm[xB] = std.mem.littleToNative(u128, @as(*align(1) const u128, @ptrCast(src_p + total - 16)).*);
            r[base_r] = 0;
            const old = 0 -% step;
            if (was_sub) {
                cpu.flags.update(.sub, .dword, 0, old, 0 -% step);
            } else {
                cpu.flags.update(.add, .dword, 0, old, step);
            }
            return null;
        }
    }

    var hit_code = false;
    while (true) {
        var k: u32 = 0;
        while (k < m_pairs) : (k += 1) {
            const off = k * 32;
            const src = base +% ds0 +% off;
            const dst = base +% dd0 +% off;
            const v0 = Mem.read128(mem_ptr, mem_base, mem_limit, src);
            const v1 = Mem.read128(mem_ptr, mem_base, mem_limit, src +% 16);
            cpu.xmm[xA] = v0;
            cpu.xmm[xB] = v1;
            Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, dst, v0);
            Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, dst +% 16, v1);
            if (cache.pageHasCodeSpan(dst, 32)) hit_code = true;
        }
        const old = base;
        base +%= step;
        if (base == 0) {
            r[base_r] = 0;
            if (was_sub) {
                cpu.flags.update(.sub, .dword, 0, old, 0 -% step);
            } else {
                cpu.flags.update(.add, .dword, 0, old, step);
            }
            break;
        }
    }
    if (hit_code) {
        @branchHint(.unlikely);
        const re = cache.op_next_eip[op_idx];
        cache.reset();
        return re;
    }
    return null;
}

/// Out-of-line native scan loop helper for `scan_nonzero_loop`.
/// Returns `true` to take `exit_eip` (`cur == lim1`), `false` to fall into loop body.
pub noinline fn execScanNonZeroLoop(
    comptime linear: bool,
    cpu: *Cpu,
    r: *[8]u32,
    op: Op,
    lim1: u32,
    lim2: u32,
    mem_ptr: [*]u8,
    mem_base: u32,
    mem_limit: u32,
) bool {
    const Mem = MemOps(linear);
    const idx_reg: u3 = @truncate(op.a);
    const r8_1: u3 = @truncate(op.a >> 4);
    const r8_2: u3 = @truncate(op.b);
    const cmp_imm8: u8 = op.c;
    const disp: u32 = @bitCast(op.imm);
    var cur = r[idx_reg];

    const span_end64: u64 = @as(u64, disp) + @as(u64, lim1);
    const fast_ok = cur < lim1 and span_end64 <= 0x1_0000_0000 and (if (linear)
        disp >= 4096
    else
        disp >= mem_base and (span_end64 - mem_base) <= mem_limit);

    if (fast_ok) {
        const base_p: [*]const u8 = if (linear) @ptrFromInt(disp) else mem_ptr + (disp - mem_base);
        const scan_lim = @min(lim1, lim2);
        const cur0 = cur;
        cur +%= 1;
        if (cur == lim1) {
            r[idx_reg] = lim1;
            cpu.flags.update(.sub, .dword, 0, lim1, lim1);
            return true;
        }
        while (cur < scan_lim) : (cur += 1) {
            if (base_p[cur] != cmp_imm8) {
                r[idx_reg] = cur;
                setReg8(r, r8_1, 1);
                setReg8(r, r8_2, 1);
                cpu.flags.update(.sub, .byte, 0, 1, 1);
                return false;
            }
        }
        // No match in [cur0 + 1, scan_lim). Remaining iterations up to lim1 - 1
        // all yield `setb == 0` (when cur >= lim2), so only the last iteration's
        // r8_1/r8_2 survive when cur reaches lim1.
        if (lim1 > cur0 + 1) {
            const last = lim1 - 1;
            setReg8(r, r8_1, @intFromBool(base_p[last] != cmp_imm8));
            setReg8(r, r8_2, @intFromBool(last < lim2 and base_p[last] != cmp_imm8));
        }
        r[idx_reg] = lim1;
        cpu.flags.update(.sub, .dword, 0, lim1, lim1);
        return true;
    }

    while (true) {
        cur +%= 1;
        if (cur == lim1) {
            r[idx_reg] = cur;
            cpu.flags.update(.sub, .dword, 0, cur, lim1);
            return true;
        }
        const b = Mem.read8(mem_ptr, mem_base, mem_limit, cur +% disp);
        const v1: u8 = @intFromBool(b != cmp_imm8);
        const v2: u8 = @intFromBool(cur < lim2) & v1;
        setReg8(r, r8_1, v1);
        setReg8(r, r8_2, v2);
        if (v2 == 1) {
            r[idx_reg] = cur;
            cpu.flags.update(.sub, .byte, 0, 1, 1);
            return false;
        }
    }
}
