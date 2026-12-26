//! Out-of-line bulk REP and SSE2 linear-memory helpers for Tier 2 native JIT.

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const state = @import("state.zig");

const Cpu = cpu_mod.Cpu;
const NativeJit = state.NativeJit;
const ExitReason = state.ExitReason;

/// Executes bulk `REP STOSB`/`STOSD`/`MOVSB`/`MOVSD`/`REPNZ SCASB` directly on linear guest memory.
pub fn execLinearRep(jit: *NativeJit, cpu: *Cpu, reason: ExitReason) void {
    const count = cpu.ecx;
    if (count == 0) return;
    const df = cpu.flags.getDF();
    switch (reason) {
        .rep_stosb, .rep_stosd => {
            const is_dword = reason == .rep_stosd;
            const elem: u64 = if (is_dword) 4 else 1;
            const total64: u64 = @as(u64, count) * elem;
            const edi = cpu.edi;
            if (!df and total64 <= 0xFFFF_FFFF and edi >= 4096 and @as(u64, edi) + total64 <= 0x1_0000_0000) {
                const total: u32 = @intCast(total64);
                const dst_u8: [*]u8 = @ptrFromInt(edi);
                if (is_dword) {
                    const dst: [*]align(1) u32 = @ptrCast(dst_u8);
                    @memset(dst[0..count], cpu.eax);
                } else {
                    @memset(dst_u8[0..count], @truncate(cpu.eax));
                }
                cpu.edi = edi +% total;
                cpu.ecx = 0;
                if (jit.pageRangeHasCode(edi, total)) _ = jit.checkSmcOverlap(edi, total);
                return;
            }
            const delta: u32 = if (df) (0 -% @as(u32, @intCast(elem))) else @intCast(elem);
            var cur = edi;
            var n = count;
            var hit_code = false;
            while (n > 0) : (n -= 1) {
                if (cur >= 4096) {
                    if (is_dword) std.mem.writeInt(u32, @as(*[4]u8, @ptrFromInt(cur)), cpu.eax, .little) else @as(*u8, @ptrFromInt(cur)).* = @truncate(cpu.eax);
                    if (jit.pageRangeHasCode(cur, @intCast(elem))) hit_code = true;
                }
                cur +%= delta;
            }
            cpu.edi = cur;
            cpu.ecx = 0;
            if (hit_code) jit.reset();
        },
        .rep_movsb, .rep_movsd => {
            const is_dword = reason == .rep_movsd;
            const elem: u64 = if (is_dword) 4 else 1;
            const total64: u64 = @as(u64, count) * elem;
            const esi = cpu.esi;
            const edi = cpu.edi;
            if (!df and total64 <= 0xFFFF_FFFF and
                esi >= 4096 and @as(u64, esi) + total64 <= 0x1_0000_0000 and
                edi >= 4096 and @as(u64, edi) + total64 <= 0x1_0000_0000)
            {
                const total: u32 = @intCast(total64);
                const src_p: [*]const u8 = @ptrFromInt(esi);
                const dst_p: [*]u8 = @ptrFromInt(edi);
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
            const delta: u32 = if (df) (0 -% @as(u32, @intCast(elem))) else @intCast(elem);
            var s = esi;
            var dst = edi;
            var n = count;
            var hit_code = false;
            while (n > 0) : (n -= 1) {
                if (is_dword) {
                    const v: u32 = if (s >= 4096) std.mem.readInt(u32, @as(*const [4]u8, @ptrFromInt(s)), .little) else 0;
                    if (dst >= 4096) std.mem.writeInt(u32, @as(*[4]u8, @ptrFromInt(dst)), v, .little);
                } else {
                    const v: u8 = if (s >= 4096) @as(*const u8, @ptrFromInt(s)).* else 0;
                    if (dst >= 4096) @as(*u8, @ptrFromInt(dst)).* = v;
                }
                if (jit.pageRangeHasCode(dst, @intCast(elem))) hit_code = true;
                s +%= delta;
                dst +%= delta;
            }
            cpu.esi = s;
            cpu.edi = dst;
            cpu.ecx = 0;
            if (hit_code) jit.reset();
        },
        .repnz_scasb => {
            const al: u8 = @truncate(cpu.eax);
            const edi = cpu.edi;
            if (!df and edi >= 4096 and @as(u64, edi) + count <= 0x1_0000_0000) {
                const p: [*]const u8 = @ptrFromInt(edi);
                const slice = p[0..count];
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
                const b: u32 = if (cur >= 4096) @as(*const u8, @ptrFromInt(cur)).* else 0;
                cpu.flags.update(.sub, .byte, @as(u32, al) -% b, al, b);
                cur +%= delta;
                n -= 1;
                if (b == al) break;
            }
            cpu.edi = cur;
            cpu.ecx = n;
        },
        else => {},
    }
}

pub fn execLinearSseFill(jit: *NativeJit, cpu: *Cpu) void {
    const meta = jit.state.aux0;
    const xmm_a: u3 = @truncate(meta);
    const base_r: u3 = @truncate(meta >> 4);
    const n_stores: u32 = (meta >> 8) & 0xFF;
    const was_sub = (meta & (1 << 16)) != 0;
    const disp0: u32 = jit.state.aux1;
    const step: u32 = jit.state.aux2;
    const v = cpu.xmm[xmm_a];
    var base = cpu.gprs()[base_r];

    if (base != 0 and step != 0 and (0 -% base) % step == 0) {
        const total: u32 = 0 -% base;
        const start_addr = base +% disp0;
        if (start_addr >= 4096 and @as(u64, start_addr) + total <= 0x1_0000_0000 and !jit.pageRangeHasCode(start_addr, total)) {
            const dst_p: [*]u8 = @ptrFromInt(start_addr);
            const b0: u8 = @truncate(v);
            const splat16: u128 = @as(u128, b0) * 0x01010101_01010101_01010101_01010101;
            if (v == splat16) {
                @memset(dst_p[0..total], b0);
            } else {
                const dst128: [*]align(1) u128 = @ptrCast(dst_p);
                @memset(dst128[0 .. total / 16], v);
            }
            cpu.gprs()[base_r] = 0;
            const old = 0 -% step;
            if (was_sub) cpu.flags.update(.sub, .dword, 0, old, 0 -% step) else cpu.flags.update(.add, .dword, 0, old, step);
            return;
        }
    }

    var hit_code = false;
    while (true) {
        var k: u32 = 0;
        while (k < n_stores) : (k += 1) {
            const addr = base +% disp0 +% (k * 16);
            if (addr >= 4096 and addr <= 0xFFFF_FFF0) {
                @as(*align(1) u128, @ptrFromInt(addr)).* = v;
                if (jit.pageRangeHasCode(addr, 16)) hit_code = true;
            }
        }
        const old = base;
        base +%= step;
        if (base == 0) {
            cpu.gprs()[base_r] = 0;
            if (was_sub) cpu.flags.update(.sub, .dword, 0, old, 0 -% step) else cpu.flags.update(.add, .dword, 0, old, step);
            break;
        }
    }
    if (hit_code) jit.reset();
}

pub fn execLinearSseCopy(jit: *NativeJit, cpu: *Cpu) void {
    const meta = jit.state.aux0;
    const xA: u3 = @truncate(meta);
    const xB: u3 = @truncate(meta >> 4);
    const base_r: u3 = @truncate(meta >> 8);
    const m_pairs: u32 = (meta >> 12) & 0xFF;
    const was_sub = (meta & (1 << 20)) != 0;
    const ds0: u32 = jit.state.aux1;
    const dd0: u32 = jit.state.aux2;
    const step: u32 = jit.state.aux3;
    var base = cpu.gprs()[base_r];

    if (base != 0 and step != 0 and (0 -% base) % step == 0) {
        const total: u32 = 0 -% base;
        const src_start = base +% ds0;
        const dst_start = base +% dd0;
        const src_end64: u64 = @as(u64, src_start) + total;
        const dst_end64: u64 = @as(u64, dst_start) + total;
        const disjoint = dst_end64 <= src_start or src_end64 <= dst_start;
        if (disjoint and src_start >= 4096 and dst_start >= 4096 and src_end64 <= 0x1_0000_0000 and dst_end64 <= 0x1_0000_0000 and
            !jit.pageRangeHasCode(dst_start, total))
        {
            const src_p: [*]const u8 = @ptrFromInt(src_start);
            const dst_p: [*]u8 = @ptrFromInt(dst_start);
            @memcpy(dst_p[0..total], src_p[0..total]);
            cpu.xmm[xA] = @as(*align(1) const u128, @ptrCast(src_p + total - 32)).*;
            cpu.xmm[xB] = @as(*align(1) const u128, @ptrCast(src_p + total - 16)).*;
            cpu.gprs()[base_r] = 0;
            const old = 0 -% step;
            if (was_sub) cpu.flags.update(.sub, .dword, 0, old, 0 -% step) else cpu.flags.update(.add, .dword, 0, old, step);
            return;
        }
    }

    var hit_code = false;
    while (true) {
        var k: u32 = 0;
        while (k < m_pairs) : (k += 1) {
            const off = k * 32;
            const src = base +% ds0 +% off;
            const dst = base +% dd0 +% off;
            const v0: u128 = if (src >= 4096 and src <= 0xFFFF_FFF0) @as(*align(1) const u128, @ptrFromInt(src)).* else 0;
            const v1: u128 = if (src +% 16 >= 4096 and src +% 16 <= 0xFFFF_FFF0) @as(*align(1) const u128, @ptrFromInt(src +% 16)).* else 0;
            cpu.xmm[xA] = v0;
            cpu.xmm[xB] = v1;
            if (dst >= 4096 and dst <= 0xFFFF_FFF0) @as(*align(1) u128, @ptrFromInt(dst)).* = v0;
            if (dst +% 16 >= 4096 and dst +% 16 <= 0xFFFF_FFF0) @as(*align(1) u128, @ptrFromInt(dst +% 16)).* = v1;
            if (jit.pageRangeHasCode(dst, 32)) hit_code = true;
        }
        const old = base;
        base +%= step;
        if (base == 0) {
            cpu.gprs()[base_r] = 0;
            if (was_sub) cpu.flags.update(.sub, .dword, 0, old, 0 -% step) else cpu.flags.update(.add, .dword, 0, old, step);
            break;
        }
    }
    if (hit_code) jit.reset();
}
