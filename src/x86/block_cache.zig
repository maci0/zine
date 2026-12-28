//! Basic-block threaded bytecode engine (Tier 1) for the x86 software interpreter.
//!
//! Translates guest x86 basic blocks once into 8-byte ops and executes them via
//! labeled-switch (`sw: switch`) direct threading on native hosts (and a
//! reducible `.dispatch` loop header on WebAssembly). Submodules under
//! `block_cache/` hold the IR/cache/pool (`ir.zig`), block translator and
//! liveness/fusion passes (`compiler.zig`), guarded memory/loop helpers
//! (`mem_ops.zig`), and unit tests (`tests.zig`).

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const runtime = @import("../runtime.zig");
const trace = @import("../trace.zig");
const profiler = @import("../profiler.zig");
const log = @import("../log.zig");
const cpu_mod = @import("cpu.zig");
const decoder = @import("decoder.zig");
const flags_mod = @import("flags.zig");
const thunks = @import("thunks.zig");
const exception = @import("exception.zig");
const ir = @import("block_cache/ir.zig");
const compiler = @import("block_cache/compiler.zig");
const mem_ops = @import("block_cache/mem_ops.zig");
const fp_ops = @import("block_cache/fp_ops.zig");
const hot_loop = @import("block_cache/hot_loop.zig");

const Cpu = cpu_mod.Cpu;
const OpSize = flags_mod.OpSize;
const FlagOp = flags_mod.FlagOp;
pub const Tag = ir.Tag;
pub const BlockCache = ir.BlockCache;
const Op = ir.Op;
const MemTag = ir.MemTag;
const EMPTY_EIP = ir.EMPTY_EIP;
const UNLINKED_OP = ir.UNLINKED_OP;

const can_use_native_linear = !platform.uses_guest_memory or builtin.is_test;

const RsbEntry = struct {
    eip: u32 = EMPTY_EIP,
    op_idx: u16 = 0,
};

/// Runs `cpu` until `cpu.halted` using the basic-block threaded bytecode engine.
/// Returns `false` if tracing/profiling was dynamically enabled (caller resumes
/// with the single-step loop) or if the cache could not be allocated.
pub fn run(comptime Callbacks: type, cpu: *Cpu) bool {
    const lease = ir.acquireCache() orelse return false;
    defer ir.releaseCache(lease);
    const cache = lease.cache;

    const tag = MemTag.fromCpu(cpu);
    if (!tag.eql(cache.mem_tag)) {
        cache.reset();
        cache.mem_tag = tag;
    } else if (cache.wblock_count > 0) {
        if (cpu.memory.pe_image_end == 0 and (!cpu.memory.native_linear or builtin.is_test)) {
            // Stack-backed or test-reused buffers can reuse the same address with new code.
            cache.reset();
        } else {
            cache.stub_epoch +%= 1;
        }
    }

    if (comptime can_use_native_linear) {
        if (cpu.memory.native_linear) {
            return runLoop(Callbacks, true, cpu, cache);
        }
    }
    return runLoop(Callbacks, false, cpu, cache);
}

inline fn nextTag(p: [*]const Op) Tag {
    return if (comptime builtin.cpu.arch.isWasm()) .dispatch else p[0].tag;
}

fn runLoop(comptime Callbacks: type, comptime linear: bool, cpu: *Cpu, cache: *BlockCache) bool {
    @setEvalBranchQuota(10000);
    const Mem = mem_ops.MemOps(linear);
    var r: [8]u32 = cpu.gprs().*;
    var acc: u32 = 0;

    // Memory fast-path parameters kept in host registers (only 3 scalars instead of 10!).
    const mem_ptr: [*]u8 = cpu.memory.base.ptr;
    const mem_base: u32 = cpu.memory.base_addr;
    // Clamp to u32::MAX (and bail out if < 16 bytes, since fetch needs 16 bytes anyway).
    const mem_limit: u32 = if (linear) 0 else blk: {
        const lim = @min(@as(u64, cpu.memory.base.len), @as(u64, 0x1_0000_0000) - @as(u64, mem_base));
        if (lim < 16) return false;
        break :blk @intCast(@min(lim, 0xFFFF_FFFF));
    };
    const writable_tail: u32 = if (linear) 0 else cpu.memory.writableTailStart();
    const primary_w = if (linear) .{ .start = @as(u32, 0), .len = @as(u32, 0) } else cpu.memory.primaryWritableRange();
    const w0_start: u32 = primary_w.start;
    const w0_len: u32 = primary_w.len;

    const ops_base: [*]Op = &cache.ops;
    const links: [*]u32 = &cache.links;

    var rsb: [8]RsbEntry = @splat(.{});
    var rsb_sp: u8 = 0;

    var cur_block_eip: u32 = cpu.eip;
    var next_eip: u32 = cpu.eip;
    var has_wcode: bool = cache.wblock_count != 0;

    // Outer dispatch loop: entered only on unchained jumps, indirect branches,
    // stub calls, fallbacks that branch, or SMC flushes.
    outer: while (!cpu.halted) {
        has_wcode = cache.wblock_count != 0;
        if (trace.enable_instructions or profiler.enabled.load(.monotonic)) {
            cpu.gprs().* = r;
            cpu.eip = next_eip;
            return false;
        }

        // Intercept native Zig stubs (Linux --interpret) and native x86 DLL calls.
        if (comptime !platform.uses_guest_memory) {
            if (thunks.isNativeImport(next_eip)) {
                cpu.gprs().* = r;
                cpu.eip = next_eip;
                Callbacks.dispatchNativeCall(cpu);
                r = cpu.gprs().*;
                next_eip = cpu.eip;
                if (cache.wblock_count > 0) cache.stub_epoch +%= 1;
                rsb = @splat(.{});
                continue :outer;
            }
        }
        if (comptime platform.is_x86 and linear) {
            const is_main_exe = (next_eip >= runtime.app_code_start and next_eip < runtime.app_code_end);
            if (!is_main_exe and next_eip >= 0x10000 and next_eip < 0x70000000) {
                cpu.gprs().* = r;
                cpu.eip = next_eip;
                Callbacks.callDllNative(cpu);
                r = cpu.gprs().*;
                next_eip = cpu.eip;
                if (cache.wblock_count > 0) cache.stub_epoch +%= 1;
                rsb = @splat(.{});
                continue :outer;
            }
        }

        // Lookup block in direct-mapped cache.
        const slot = BlockCache.hashSlot(next_eip);
        const entry = &cache.blocks[slot];
        var pc: [*]Op = undefined;
        if (entry.eip == next_eip) {
            if (entry.wblock_idx != 0xFFFF and cache.wblocks[entry.wblock_idx].validated_epoch != cache.stub_epoch) {
                if (!mem_ops.validateWritableBlock(cache, cpu, entry.wblock_idx)) {
                    rsb = @splat(.{});
                    continue :outer;
                }
            }
            cur_block_eip = next_eip;
            pc = ops_base + entry.first_op;
        } else {
            const first_op = compiler.translateBlock(cache, cpu, next_eip) orelse {
                cpu.gprs().* = r;
                cpu.eip = next_eip;
                if (cpu.memory.readArray(16, next_eip)) |code| {
                    log.err("x86: zero-length instruction at 0x{X} (byte 0x{X:0>2})", .{ next_eip, code[0] });
                    cpu.halted = true;
                } else {
                    exception.raiseAt(cpu, next_eip, exception.access_violation);
                    r = cpu.gprs().*;
                    next_eip = cpu.eip;
                    rsb = @splat(.{});
                    continue :outer;
                }
                break :outer;
            };
            if (cache.op_count == first_op) rsb = @splat(.{}); // cache was reset
            has_wcode = cache.wblock_count != 0;
            cur_block_eip = next_eip;
            pc = ops_base + first_op;
        }

        // === HOT LABELED-SWITCH DIRECT-THREADED EXECUTION ENGINE ===
        sw: switch (pc[0].tag) {
            .dispatch => {
                if (comptime builtin.cpu.arch.isWasm()) {
                    continue :sw pc[0].tag;
                } else {
                    unreachable;
                }
            },
            .halt => {
                cpu.gprs().* = r;
                cpu.eip = @bitCast(pc[0].imm);
                cpu.halted = true;
                return true;
            },

            .jump_abs => {
                pc = ops_base + @as(u32, @bitCast(pc[0].imm));
                continue :sw nextTag(pc);
            },

            .patch_link => {
                const op = pc[0];
                const target_eip: u32 = @bitCast(op.imm);
                // Native import or x86 native DLL cannot be linked as a block.
                if (comptime !platform.uses_guest_memory) {
                    if (thunks.isNativeImport(target_eip)) {
                        next_eip = target_eip;
                        continue :outer;
                    }
                }
                if (comptime platform.is_x86 and linear) {
                    const is_main_exe = (target_eip >= runtime.app_code_start and target_eip < runtime.app_code_end);
                    if (!is_main_exe and target_eip >= 0x10000 and target_eip < 0x70000000) {
                        next_eip = target_eip;
                        continue :outer;
                    }
                }
                const old_op_count = cache.op_count;
                const tslot = BlockCache.hashSlot(target_eip);
                const tentry = &cache.blocks[tslot];
                const target_op: u16 = if (tentry.eip == target_eip) blk: {
                    if (tentry.wblock_idx != 0xFFFF and cache.wblocks[tentry.wblock_idx].validated_epoch != cache.stub_epoch) {
                        if (!mem_ops.validateWritableBlock(cache, cpu, tentry.wblock_idx)) {
                            rsb = @splat(.{});
                            next_eip = target_eip;
                            continue :outer;
                        }
                    }
                    break :blk tentry.first_op;
                } else compiler.translateBlock(cache, cpu, target_eip) orelse {
                    next_eip = target_eip;
                    continue :outer;
                };
                has_wcode = cache.wblock_count != 0;
                // If translateBlock had to reset the cache, do not patch old op slots!
                if (cache.op_count < old_op_count) {
                    rsb = @splat(.{});
                    cur_block_eip = target_eip;
                    pc = ops_base + target_op;
                    continue :sw nextTag(pc);
                }
                const idx16: u16 = @as(u16, op.b) | (@as(u16, op.c) << 8);
                if (op.a == 0xFF) {
                    ops_base[idx16] = .{ .tag = .jump_abs, .imm = target_op };
                } else if (op.a == 0) {
                    links[idx16] = (links[idx16] & 0xFFFF_0000) | target_op;
                } else {
                    links[idx16] = (links[idx16] & 0x0000_FFFF) | (@as(u32, target_op) << 16);
                }
                cur_block_eip = target_eip;
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },

            .dispatch_eip => {
                next_eip = @bitCast(pc[0].imm);
                continue :outer;
            },

            .jcc_link => {
                const op = pc[0];
                const link = links[@as(u32, @bitCast(op.imm))];
                const target_op: u16 = if (cpu.flags.evaluateCC(@truncate(op.a))) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },

            .call_link => {
                const op = pc[0];
                const ret_eip: u32 = @bitCast(op.imm);
                const new_esp = r[4] -% 4;
                r[4] = new_esp;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, new_esp, ret_eip);
                const link_idx: u16 = @as(u16, op.b) | (@as(u16, op.c) << 8);
                const link = links[link_idx];
                const target_op: u16 = @truncate(link);
                const fall_op: u16 = @truncate(link >> 16);
                if (has_wcode and cache.pageHasCodeSpan(new_esp, 4)) {
                    @branchHint(.unlikely);
                    const target_eip: u32 = @bitCast(pc[1].imm);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), new_esp, 4) != null) {
                        rsb = @splat(.{});
                        next_eip = target_eip;
                        continue :outer;
                    }
                }
                rsb[rsb_sp & 7] = .{ .eip = ret_eip, .op_idx = fall_op };
                rsb_sp +%= 1;
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },

            .call_reg => {
                const op = pc[0];
                const ret_eip: u32 = @bitCast(op.imm);
                const target = r[@as(u3, @truncate(op.a))];
                const new_esp = r[4] -% 4;
                r[4] = new_esp;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, new_esp, ret_eip);
                if (has_wcode and cache.pageHasCodeSpan(new_esp, 4)) {
                    @branchHint(.unlikely);
                    _ = mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), new_esp, 4);
                    rsb = @splat(.{});
                }
                next_eip = target;
                continue :outer;
            },

            .call_mem_abs => {
                const addr: u32 = @bitCast(pc[0].imm);
                const ret_eip: u32 = @bitCast(pc[1].imm);
                const target = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                const new_esp = r[4] -% 4;
                r[4] = new_esp;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, new_esp, ret_eip);
                if (has_wcode and cache.pageHasCodeSpan(new_esp, 4)) {
                    @branchHint(.unlikely);
                    _ = mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), new_esp, 4);
                    rsb = @splat(.{});
                }
                next_eip = target;
                continue :outer;
            },

            .call_mem_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                const ret_eip: u32 = @bitCast(pc[1].imm);
                const target = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                const new_esp = r[4] -% 4;
                r[4] = new_esp;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, new_esp, ret_eip);
                if (has_wcode and cache.pageHasCodeSpan(new_esp, 4)) {
                    @branchHint(.unlikely);
                    _ = mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), new_esp, 4);
                    rsb = @splat(.{});
                }
                next_eip = target;
                continue :outer;
            },

            .jmp_reg => {
                next_eip = r[@as(u3, @truncate(pc[0].a))];
                continue :outer;
            },

            .jmp_mem_abs => {
                next_eip = Mem.read32(mem_ptr, mem_base, mem_limit, @bitCast(pc[0].imm));
                continue :outer;
            },

            .jmp_mem_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                next_eip = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                continue :outer;
            },

            .ret => {
                const pop_extra: u32 = @bitCast(pc[0].imm);
                const ret_eip = Mem.read32(mem_ptr, mem_base, mem_limit, r[4]);
                r[4] +%= 4 +% pop_extra;
                const prev = rsb_sp -% 1;
                if (rsb[prev & 7].eip == ret_eip) {
                    rsb_sp = prev;
                    pc = ops_base + rsb[prev & 7].op_idx;
                    continue :sw nextTag(pc);
                }
                next_eip = ret_eip;
                continue :outer;
            },

            .int_fe => {
                cpu.gprs().* = r;
                cpu.eip = @bitCast(pc[0].imm);
                thunks.dispatch(cpu);
                r = cpu.gprs().*;
                next_eip = cpu.eip;
                if (cache.wblock_count > 0) cache.stub_epoch +%= 1;
                rsb = @splat(.{});
                continue :outer;
            },

            .fallback => {
                if (mem_ops.execFallback(Callbacks, cpu, cache, &r, cur_block_eip, pc[0])) |target| {
                    if (cpu.halted) return true;
                    rsb = @splat(.{});
                    next_eip = target;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- 32-bit flagless register ALU ---
            .mov_rr => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))];
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_ri => {
                const op = pc[0];
                acc = @bitCast(op.imm);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] +% r[@as(u3, @truncate(op.b))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] -% r[@as(u3, @truncate(op.b))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] ^ r[@as(u3, @truncate(op.b))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] & r[@as(u3, @truncate(op.b))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] | r[@as(u3, @truncate(op.b))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .imul_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] *% r[@as(u3, @truncate(op.b))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] +% @as(u32, @bitCast(op.imm));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] ^ @as(u32, @bitCast(op.imm));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] & @as(u32, @bitCast(op.imm));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] | @as(u32, @bitCast(op.imm));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .imul_rri_nf => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] *% @as(u32, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shl_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] << @truncate(@as(u32, @bitCast(op.imm)));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shr_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] >> @truncate(@as(u32, @bitCast(op.imm)));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sar_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = @bitCast(@as(i32, @bitCast(r[d_idx])) >> @truncate(@as(u32, @bitCast(op.imm))));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shl_rcl_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] << @truncate(r[1]);
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shr_rcl_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] >> @truncate(r[1]);
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sar_rcl_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = @bitCast(@as(i32, @bitCast(r[d_idx])) >> @truncate(r[1]));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .neg_r_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = 0 -% r[d_idx];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .not_r => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = ~r[d_idx];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .inc_r_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] +% 1;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .dec_r_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] -% 1;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cdq => {
                r[2] = @bitCast(@as(i32, @bitCast(r[0])) >> 31);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .movzx8_rr => {
                const op = pc[0];
                acc = mem_ops.getReg8(&r, @truncate(op.b));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .movzx16_rr => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] & 0xFFFF;
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .movsx8_rr => {
                const op = pc[0];
                acc = cpu_mod.signExtend8to32(mem_ops.getReg8(&r, @truncate(op.b)));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .movsx16_rr => {
                const op = pc[0];
                acc = cpu_mod.signExtend16to32(@truncate(r[@as(u3, @truncate(op.b))]));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xchg_rr => {
                const op = pc[0];
                const a_idx: u3 = @truncate(op.a);
                const b_idx: u3 = @truncate(op.b);
                const tmp = r[a_idx];
                r[a_idx] = r[b_idx];
                r[b_idx] = tmp;
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- Accumulator-forwarded 32-bit flagless ops ---
            .add_r_acc_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] +% acc;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_r_acc_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] -% acc;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_r_acc_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] ^ acc;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and_r_acc_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] & acc;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or_r_acc_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] | acc;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .imul_r_acc_nf => {
                const d_idx: u3 = @truncate(pc[0].a);
                acc = r[d_idx] *% acc;
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_acc_r_nf => {
                const op = pc[0];
                acc = acc ^ r[@as(u3, @truncate(op.b))];
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shr_acc_i_nf => {
                const op = pc[0];
                acc = acc >> @truncate(op.c);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sar_acc_i_nf => {
                const op = pc[0];
                acc = @bitCast(@as(i32, @bitCast(acc)) >> @truncate(op.c));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shl_acc_i_nf => {
                const op = pc[0];
                acc = acc << @truncate(op.c);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_r_acc_d => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] +% acc +% @as(u32, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_r_acc_d_shr1 => {
                const op = pc[0];
                acc = (r[@as(u3, @truncate(op.b))] +% acc +% @as(u32, @bitCast(op.imm))) >> 1;
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_r_acc_d_sar1 => {
                const op = pc[0];
                acc = @bitCast(@as(i32, @bitCast(r[@as(u3, @truncate(op.b))] +% acc +% @as(u32, @bitCast(op.imm)))) >> 1);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_r_acc_add_i => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] -% acc +% @as(u32, @bitCast(op.imm));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- 32-bit flag-updating register ALU ---
            .add_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                acc = a +% b;
                r[d_idx] = acc;
                cpu.flags.update(.add, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                acc = a -% b;
                r[d_idx] = acc;
                cpu.flags.update(.sub, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                acc = a ^ b;
                r[d_idx] = acc;
                cpu.flags.update(.logic, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                acc = a & b;
                r[d_idx] = acc;
                cpu.flags.update(.logic, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                acc = a | b;
                r[d_idx] = acc;
                cpu.flags.update(.logic, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_rr_f => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b = r[@as(u3, @truncate(op.b))];
                cpu.flags.update(.sub, .dword, a -% b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .test_rr_f => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b = r[@as(u3, @truncate(op.b))];
                cpu.flags.update(.logic, .dword, a & b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                acc = a +% b;
                r[d_idx] = acc;
                cpu.flags.update(.add, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                acc = a -% b;
                r[d_idx] = acc;
                cpu.flags.update(.sub, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                acc = a ^ b;
                r[d_idx] = acc;
                cpu.flags.update(.logic, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                acc = a & b;
                r[d_idx] = acc;
                cpu.flags.update(.logic, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                acc = a | b;
                r[d_idx] = acc;
                cpu.flags.update(.logic, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_ri_f => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                cpu.flags.update(.sub, .dword, a -% b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .test_ri_f => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                cpu.flags.update(.logic, .dword, a & b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .inc_r_f => {
                const d_idx: u3 = @truncate(pc[0].a);
                const a = r[d_idx];
                acc = a +% 1;
                r[d_idx] = acc;
                cpu.flags.updateIncDec(.inc, .dword, acc, a);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .dec_r_f => {
                const d_idx: u3 = @truncate(pc[0].a);
                const a = r[d_idx];
                acc = a -% 1;
                r[d_idx] = acc;
                cpu.flags.updateIncDec(.dec, .dword, acc, a);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .inc_r_nocf => {
                const d_idx: u3 = @truncate(pc[0].a);
                const a = r[d_idx];
                acc = a +% 1;
                r[d_idx] = acc;
                cpu.flags.update(.inc, .dword, acc, a, 1);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .dec_r_nocf => {
                const d_idx: u3 = @truncate(pc[0].a);
                const a = r[d_idx];
                acc = a -% 1;
                r[d_idx] = acc;
                cpu.flags.update(.dec, .dword, acc, a, 1);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shl_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const cnt: u5 = @truncate(@as(u32, @bitCast(op.imm)));
                acc = a << cnt;
                r[d_idx] = acc;
                cpu.flags.update(.shl, .dword, acc, a, cnt);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .shr_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const cnt: u5 = @truncate(@as(u32, @bitCast(op.imm)));
                acc = a >> cnt;
                r[d_idx] = acc;
                cpu.flags.update(.shr, .dword, acc, a, cnt);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sar_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const cnt: u5 = @truncate(@as(u32, @bitCast(op.imm)));
                acc = @bitCast(@as(i32, @bitCast(a)) >> cnt);
                r[d_idx] = acc;
                cpu.flags.update(.sar, .dword, acc, a, cnt);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .adc_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                const cf: u32 = @intFromBool(cpu.flags.getCF());
                acc = a +% b +% cf;
                r[d_idx] = acc;
                cpu.flags.updateCarry(.adc, .dword, acc, a, b, cf);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sbb_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b = r[@as(u3, @truncate(op.b))];
                const cf: u32 = @intFromBool(cpu.flags.getCF());
                acc = a -% b -% cf;
                r[d_idx] = acc;
                cpu.flags.updateCarry(.sbb, .dword, acc, a, b, cf);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .adc_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                const cf: u32 = @intFromBool(cpu.flags.getCF());
                acc = a +% b +% cf;
                r[d_idx] = acc;
                cpu.flags.updateCarry(.adc, .dword, acc, a, b, cf);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sbb_ri_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx];
                const b: u32 = @bitCast(op.imm);
                const cf: u32 = @intFromBool(cpu.flags.getCF());
                acc = a -% b -% cf;
                r[d_idx] = acc;
                cpu.flags.updateCarry(.sbb, .dword, acc, a, b, cf);
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- 8-bit register ops ---
            .mov8_ri => {
                const op = pc[0];
                mem_ops.setReg8(&r, @truncate(op.a), @truncate(@as(u32, @bitCast(op.imm))));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov8_rr => {
                const op = pc[0];
                mem_ops.setReg8(&r, @truncate(op.a), mem_ops.getReg8(&r, @truncate(op.b)));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and8_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                mem_ops.setReg8(&r, d_idx, mem_ops.getReg8(&r, d_idx) & mem_ops.getReg8(&r, @truncate(op.b)));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or8_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                mem_ops.setReg8(&r, d_idx, mem_ops.getReg8(&r, d_idx) | op.b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .and8_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a: u32 = mem_ops.getReg8(&r, d_idx);
                const b: u32 = mem_ops.getReg8(&r, @truncate(op.b));
                const res = a & b;
                mem_ops.setReg8(&r, d_idx, @truncate(res));
                cpu.flags.update(.logic, .byte, res, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .or8_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a: u32 = mem_ops.getReg8(&r, d_idx);
                const b: u32 = mem_ops.getReg8(&r, @truncate(op.b));
                const res = a | b;
                mem_ops.setReg8(&r, d_idx, @truncate(res));
                cpu.flags.update(.logic, .byte, res, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor8_rr_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a: u32 = mem_ops.getReg8(&r, d_idx);
                const b: u32 = mem_ops.getReg8(&r, @truncate(op.b));
                const res = a ^ b;
                mem_ops.setReg8(&r, d_idx, @truncate(res));
                cpu.flags.update(.logic, .byte, res, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp8_ri_f => {
                const op = pc[0];
                const a: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                const b: u32 = @as(u8, @truncate(@as(u32, @bitCast(op.imm))));
                cpu.flags.update(.sub, .byte, a -% b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .test8_rr_f => {
                const op = pc[0];
                const a: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                const b: u32 = mem_ops.getReg8(&r, @truncate(op.b));
                cpu.flags.update(.logic, .byte, a & b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .test8_ri_f => {
                const op = pc[0];
                const a: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                const b: u32 = @as(u8, @truncate(@as(u32, @bitCast(op.imm))));
                cpu.flags.update(.logic, .byte, a & b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .setcc_r => {
                const op = pc[0];
                mem_ops.setReg8(&r, @truncate(op.a), @intFromBool(cpu.flags.evaluateCC(@truncate(op.b))));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmovcc_rr => {
                const op = pc[0];
                if (cpu.flags.evaluateCC(@truncate(op.c))) {
                    r[@as(u3, @truncate(op.a))] = r[@as(u3, @truncate(op.b))];
                }
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- LEA ---
            .lea_bd => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_bisd => {
                const op = pc[0];
                const idx_v = r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4));
                acc = r[@as(u3, @truncate(op.b))] +% idx_v +% @as(u32, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_isd => {
                const op = pc[0];
                const idx_v = r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4));
                acc = idx_v +% @as(u32, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- Stack ---
            .push_r => {
                const val = r[@as(u3, @truncate(pc[0].a))];
                const new_esp = r[4] -% 4;
                r[4] = new_esp;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, new_esp, val);
                if (has_wcode and cache.pageHasCodeSpan(new_esp, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), new_esp, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .push_i => {
                const val: u32 = @bitCast(pc[0].imm);
                const new_esp = r[4] -% 4;
                r[4] = new_esp;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, new_esp, val);
                if (has_wcode and cache.pageHasCodeSpan(new_esp, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), new_esp, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .push2_rr => {
                const op = pc[0];
                const esp1 = r[4] -% 4;
                const esp2 = r[4] -% 8;
                r[4] = esp2;
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, esp1, r[@as(u3, @truncate(op.a))]);
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, esp2, r[@as(u3, @truncate(op.b))]);
                if (has_wcode and cache.pageHasCodeSpan(esp2, 8)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), esp2, 8)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .pop_r => {
                const d_idx: u3 = @truncate(pc[0].a);
                const val = Mem.read32(mem_ptr, mem_base, mem_limit, r[4]);
                r[4] +%= 4;
                r[d_idx] = val;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .pop2_rr => {
                const op = pc[0];
                const v0 = Mem.read32(mem_ptr, mem_base, mem_limit, r[4]);
                const v1 = Mem.read32(mem_ptr, mem_base, mem_limit, r[4] +% 4);
                r[4] +%= 8;
                r[@as(u3, @truncate(op.a))] = v0;
                r[@as(u3, @truncate(op.b))] = v1;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .pop_ret => {
                const d_idx: u3 = @truncate(pc[0].a);
                const v0 = Mem.read32(mem_ptr, mem_base, mem_limit, r[4]);
                const ret_eip = Mem.read32(mem_ptr, mem_base, mem_limit, r[4] +% 4);
                r[4] +%= 8;
                r[d_idx] = v0;
                const prev = rsb_sp -% 1;
                if (rsb[prev & 7].eip == ret_eip) {
                    rsb_sp = prev;
                    pc = ops_base + rsb[prev & 7].op_idx;
                    continue :sw nextTag(pc);
                }
                next_eip = ret_eip;
                continue :outer;
            },
            .pop2_ret => {
                const op = pc[0];
                const v0 = Mem.read32(mem_ptr, mem_base, mem_limit, r[4]);
                const v1 = Mem.read32(mem_ptr, mem_base, mem_limit, r[4] +% 4);
                const ret_eip = Mem.read32(mem_ptr, mem_base, mem_limit, r[4] +% 8);
                r[4] +%= 12;
                r[@as(u3, @truncate(op.a))] = v0;
                r[@as(u3, @truncate(op.b))] = v1;
                const prev = rsb_sp -% 1;
                if (rsb[prev & 7].eip == ret_eip) {
                    rsb_sp = prev;
                    pc = ops_base + rsb[prev & 7].op_idx;
                    continue :sw nextTag(pc);
                }
                next_eip = ret_eip;
                continue :outer;
            },
            .leave => {
                const frame = r[5];
                r[5] = Mem.read32(mem_ptr, mem_base, mem_limit, frame);
                r[4] = frame +% 4;
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- Memory loads & stores ---
            .load32_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load32_abs => {
                const op = pc[0];
                acc = Mem.read32(mem_ptr, mem_base, mem_limit, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load32_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load32_fs => {
                const op = pc[0];
                acc = Mem.read32(mem_ptr, mem_base, mem_limit, cpu.fs_base +% @as(u32, @bitCast(op.imm)));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, r[@as(u3, @truncate(op.b))]);
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_abs => {
                const op = pc[0];
                const addr: u32 = @bitCast(op.imm);
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, r[@as(u3, @truncate(op.a))]);
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, r[@as(u3, @truncate(op.a))]);
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_bd_zero => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, 0);
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_bd_i8 => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, cpu_mod.signExtend8to32(op.b));
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_bd_imm32 => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @bitCast(pc[1].imm));
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .store16_bd_imm16 => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                const val: u16 = @as(u16, op.b) | (@as(u16, op.c) << 8);
                Mem.write16(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, val);
                if (has_wcode and cache.pageHasCodeSpan(addr, 2)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 2)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8z_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8z_abs => {
                const op = pc[0];
                acc = Mem.read8(mem_ptr, mem_base, mem_limit, @bitCast(op.imm));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8z_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8s_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = cpu_mod.signExtend8to32(Mem.read8(mem_ptr, mem_base, mem_limit, addr));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8s_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = cpu_mod.signExtend8to32(Mem.read8(mem_ptr, mem_base, mem_limit, addr));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                mem_ops.setReg8(&r, @truncate(op.a), Mem.read8(mem_ptr, mem_base, mem_limit, addr));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                mem_ops.setReg8(&r, @truncate(op.a), Mem.read8(mem_ptr, mem_base, mem_limit, addr));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, mem_ops.getReg8(&r, @truncate(op.b)));
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_bd_lo => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(r[@as(u2, @truncate(op.b))]));
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_abs => {
                const op = pc[0];
                const addr: u32 = @bitCast(op.imm);
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, mem_ops.getReg8(&r, @truncate(op.a)));
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, mem_ops.getReg8(&r, @truncate(op.a)));
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_bisd_lo => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(r[@as(u2, @truncate(op.a))]));
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_bd_imm8 => {
                const op = pc[0];
                const base_val: u32 = if (op.a == 0xF) 0 else r[@as(u3, @truncate(op.a))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, op.b);
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store8_bisd_imm8 => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% r[@as(u3, @truncate(op.c))] +% @as(u32, @bitCast(op.imm));
                Mem.write8(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, op.b);
                if (has_wcode and cache.pageHasCode(addr)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 1)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load16z_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load16z_bisd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load16s_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = cpu_mod.signExtend16to32(Mem.read16(mem_ptr, mem_base, mem_limit, addr));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store16_bd => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                Mem.write16(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(r[@as(u3, @truncate(op.b))]));
                if (has_wcode and cache.pageHasCodeSpan(addr, 2)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 2)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_r_m32_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = r[d_idx] +% Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_r_m32_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = r[d_idx] -% Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .xor_r_m32_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                acc = r[d_idx] ^ Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_r_m32_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                const a = r[d_idx];
                const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                acc = a +% b;
                r[d_idx] = acc;
                cpu.flags.update(.add, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_r_m32_f => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                const a = r[d_idx];
                const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                acc = a -% b;
                r[d_idx] = acc;
                cpu.flags.update(.sub, .dword, acc, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_r_m32_f => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                const a = r[@as(u3, @truncate(op.a))];
                const b = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                cpu.flags.update(.sub, .dword, a -% b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_m8_bd_i_f => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                const a: u32 = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                const b: u32 = op.b;
                cpu.flags.update(.sub, .byte, a -% b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_m8_bisd_i_f => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% r[@as(u3, @truncate(op.c))] +% @as(u32, @bitCast(op.imm));
                const a: u32 = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                const b: u32 = op.b;
                cpu.flags.update(.sub, .byte, a -% b, a, b);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_m32_bd_i_nf => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                const val = Mem.read32(mem_ptr, mem_base, mem_limit, addr) +% cpu_mod.signExtend8to32(op.b);
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, val);
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- Hot SSE2 ops ---
            .sse_load128_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                cpu.xmm[@as(u3, @truncate(op.a))] = Mem.read128(mem_ptr, mem_base, mem_limit, addr);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_store128_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, cpu.xmm[@as(u3, @truncate(op.a))]);
                if (has_wcode and cache.pageHasCodeSpan(addr, 16)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 16)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_load64_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                cpu.xmm[@as(u3, @truncate(op.a))] = Mem.read64(mem_ptr, mem_base, mem_limit, addr);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_store64_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                Mem.write64(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, @truncate(cpu.xmm[@as(u3, @truncate(op.a))]));
                if (has_wcode and cache.pageHasCodeSpan(addr, 8)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 8)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_store256_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                const v = cpu.xmm[@as(u3, @truncate(op.a))];
                Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr, v);
                Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, addr +% 16, v);
                if (has_wcode and cache.pageHasCodeSpan(addr, 32)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 32)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_copy256_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const src = base_val +% @as(u32, @bitCast(op.imm));
                const dst = base_val +% @as(u32, @bitCast(pc[1].imm));
                const v0 = Mem.read128(mem_ptr, mem_base, mem_limit, src);
                const v1 = Mem.read128(mem_ptr, mem_base, mem_limit, src +% 16);
                cpu.xmm[@as(u3, @truncate(op.a))] = v0;
                cpu.xmm[@as(u3, @truncate(op.a >> 4))] = v1;
                Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, dst, v0);
                Mem.write128(cpu, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len, dst +% 16, v1);
                if (has_wcode and cache.pageHasCodeSpan(dst, 32)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), dst, 32)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .sse_movd_load_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                cpu.xmm[@as(u3, @truncate(op.a))] = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_movd_store_bd => {
                const op = pc[0];
                const base_val: u32 = if (op.b == 0xF) 0 else r[@as(u3, @truncate(op.b))];
                const addr = base_val +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, @truncate(cpu.xmm[@as(u3, @truncate(op.a))]));
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_pxor_rr => {
                const op = pc[0];
                cpu.xmm[@as(u3, @truncate(op.a))] ^= cpu.xmm[@as(u3, @truncate(op.b))];
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_punpcklbw_rr => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const va: @Vector(16, u8) = @bitCast(cpu.xmm[d_idx]);
                const vb: @Vector(16, u8) = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                const res = @shuffle(u8, va, vb, [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
                cpu.xmm[d_idx] = @bitCast(res);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_punpcklwd_rr => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const va: @Vector(8, u16) = @bitCast(cpu.xmm[d_idx]);
                const vb: @Vector(8, u16) = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                const res = @shuffle(u16, va, vb, [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 });
                cpu.xmm[d_idx] = @bitCast(res);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_paddd_rr => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const va: @Vector(4, u32) = @bitCast(cpu.xmm[d_idx]);
                const vb: @Vector(4, u32) = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                cpu.xmm[d_idx] = @bitCast(va +% vb);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_psrad_ri => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const shift: u5 = @intCast(@min(op.b, 31));
                const va: @Vector(4, i32) = @bitCast(cpu.xmm[d_idx]);
                cpu.xmm[d_idx] = @bitCast(va >> @as(@Vector(4, u5), @splat(shift)));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_pshufd_ri => {
                const op = pc[0];
                const src: [4]u32 = @bitCast(cpu.xmm[@as(u3, @truncate(op.b))]);
                const imm = op.c;
                const res = [4]u32{
                    src[imm & 3],
                    src[(imm >> 2) & 3],
                    src[(imm >> 4) & 3],
                    src[(imm >> 6) & 3],
                };
                cpu.xmm[@as(u3, @truncate(op.a))] = @bitCast(res);
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- String & DF flag ops ---
            .cld => {
                cpu.flags.clearFlag(flags_mod.FLAG_DF);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .std_flag => {
                cpu.flags.setFlag(flags_mod.FLAG_DF);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .rep_stosb => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execRepStos(linear, false, cpu, cache, &r, op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .rep_stosd => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execRepStos(linear, true, cpu, cache, &r, op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .rep_movsb => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execRepMovs(linear, false, cpu, cache, &r, op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .rep_movsd => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execRepMovs(linear, true, cpu, cache, &r, op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .repnz_scasb => {
                mem_ops.execRepnzScasb(linear, cpu, &r, mem_ptr, mem_base, mem_limit);
                pc += 1;
                continue :sw nextTag(pc);
            },

            // --- Superinstructions ---
            .imul_add_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] *% r[@as(u3, @truncate(op.b))] +% r[@as(u3, @truncate(op.c))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .add_xor_rr_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = (r[d_idx] +% r[@as(u3, @truncate(op.b))]) ^ r[@as(u3, @truncate(op.c))];
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sub_add_ri_nf => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                acc = r[d_idx] -% r[@as(u3, @truncate(op.b))] +% @as(u32, @bitCast(op.imm));
                r[d_idx] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_shr_ri_nf => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] >> @truncate(op.c);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_sar_ri_nf => {
                const op = pc[0];
                acc = @bitCast(@as(i32, @bitCast(r[@as(u3, @truncate(op.b))])) >> @truncate(op.c));
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_shl_ri_nf => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] << @truncate(op.c);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_xor_rr_nf => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] ^ r[@as(u3, @truncate(op.c))];
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_sub_rr_nf => {
                const op = pc[0];
                acc = r[@as(u3, @truncate(op.b))] -% r[@as(u3, @truncate(op.c))];
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_bisd_shr1 => {
                const op = pc[0];
                acc = (r[@as(u3, @truncate(op.b))] +% r[@as(u3, @truncate(op.c))] +% @as(u32, @bitCast(op.imm))) >> 1;
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .lea_bisd_sar1 => {
                const op = pc[0];
                acc = @bitCast(@as(i32, @bitCast(r[@as(u3, @truncate(op.b))] +% r[@as(u3, @truncate(op.c))] +% @as(u32, @bitCast(op.imm)))) >> 1);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .mov_dec_r_nf => {
                const op = pc[0];
                r[@as(u3, @truncate(op.a))] = r[@as(u3, @truncate(op.b))];
                r[@as(u3, @truncate(op.c))] -%= 1;
                pc += 1;
                continue :sw nextTag(pc);
            },

            .cmp_m8_bd_i_setne => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                const v = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                mem_ops.setReg8(&r, @truncate(op.c), @intFromBool(v != op.b));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_m8_bd_i_sete => {
                const op = pc[0];
                const addr = r[@as(u3, @truncate(op.a))] +% @as(u32, @bitCast(op.imm));
                const v = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                mem_ops.setReg8(&r, @truncate(op.c), @intFromBool(v == op.b));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_ri_setcc => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                mem_ops.setReg8(&r, @truncate(op.b), @intFromBool(mem_ops.evalCmpCC32(@truncate(op.c), a, b)));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp_ri_setb => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                mem_ops.setReg8(&r, @truncate(op.b), @intFromBool(a < @as(u32, @bitCast(op.imm))));
                pc += 1;
                continue :sw nextTag(pc);
            },
            .cmp8_ri_jne_link => {
                const op = pc[0];
                const a: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                const b: u32 = op.b;
                const link = links[@as(u32, @bitCast(op.imm))];
                if (a != b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .byte, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .byte, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp8_ri_je_link => {
                const op = pc[0];
                const a: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                const b: u32 = op.b;
                const link = links[@as(u32, @bitCast(op.imm))];
                if (a == b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .byte, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .byte, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .and8_cmp_ri_jne_link => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const res: u8 = mem_ops.getReg8(&r, d_idx) & mem_ops.getReg8(&r, @truncate(op.a >> 3));
                mem_ops.setReg8(&r, d_idx, res);
                const b: u32 = op.b;
                const link = links[@as(u32, @bitCast(op.imm))];
                if (res != op.b) {
                    if (op.a & 0x80 == 0) cpu.flags.update(.sub, .byte, @as(u32, res) -% b, res, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x40 == 0) cpu.flags.update(.sub, .byte, @as(u32, res) -% b, res, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .and8_cmp_ri_je_link => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const res: u8 = mem_ops.getReg8(&r, d_idx) & mem_ops.getReg8(&r, @truncate(op.a >> 3));
                mem_ops.setReg8(&r, d_idx, res);
                const b: u32 = op.b;
                const link = links[@as(u32, @bitCast(op.imm))];
                if (res == op.b) {
                    if (op.a & 0x80 == 0) cpu.flags.update(.sub, .byte, @as(u32, res) -% b, res, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x40 == 0) cpu.flags.update(.sub, .byte, @as(u32, res) -% b, res, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },

            // --- Tight native inner-loop superinstructions ---
            .store8_add_cmp_jb_loop => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execStore8AddCmpJbLoop(linear, cpu, cache, &r, pc[0], @bitCast(pc[1].imm), op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .strcpy_bisd_loop => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execStrcpyBisdLoop(linear, cpu, cache, &r, pc[0], @bitCast(pc[1].imm), op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .sse_fill_loop => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execSseFillLoop(linear, cpu, cache, &r, pc[0], @bitCast(pc[1].imm), op_idx, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .sse_copy_loop => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (mem_ops.execSseCopyLoop(linear, cpu, cache, &r, pc[0], @bitCast(pc[1].imm), @bitCast(pc[2].imm), op_idx, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 3;
                continue :sw nextTag(pc);
            },
            .scan_nonzero_loop => {
                const take_exit = mem_ops.execScanNonZeroLoop(linear, cpu, &r, pc[0], @bitCast(pc[1].imm), @bitCast(pc[2].imm), mem_ptr, mem_base, mem_limit);
                const link = links[@as(u32, @bitCast(pc[3].imm))];
                const target_op: u16 = if (take_exit) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },

            // --- Fused self-loop branch superinstructions ---
            .dec_jnz_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const old = r[d_idx];
                const v = old -% 1;
                r[d_idx] = v;
                if (v != 0) {
                    if (op.c & 0x80 == 0) cpu.flags.updateIncDec(.dec, .dword, v, old);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.updateIncDec(.dec, .dword, v, old);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .mov_dec_jnz_loop => {
                const op = pc[0];
                r[@as(u3, @truncate(op.a))] = r[@as(u3, @truncate(op.b))];
                const c_idx: u3 = @truncate(op.b >> 4);
                const old = r[c_idx];
                const v = old -% 1;
                r[c_idx] = v;
                if (v != 0) {
                    if (op.c & 0x80 == 0) cpu.flags.updateIncDec(.dec, .dword, v, old);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.updateIncDec(.dec, .dword, v, old);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .add_ri_dec_jnz_loop => {
                const op = pc[0];
                const a_idx: u3 = @truncate(op.a);
                const old_a = r[a_idx];
                const delta: u32 = @bitCast(op.imm);
                const new_a = old_a +% delta;
                r[a_idx] = new_a;
                const b_idx: u3 = @truncate(op.b);
                const old_b = r[b_idx];
                const new_b = old_b -% 1;
                r[b_idx] = new_b;
                if (new_b != 0) {
                    if (op.c & 0x80 == 0) {
                        cpu.flags.update(.add, .dword, new_a, old_a, delta);
                        cpu.flags.updateIncDec(.dec, .dword, new_b, old_b);
                    }
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.add, .dword, new_a, old_a, delta);
                    cpu.flags.updateIncDec(.dec, .dword, new_b, old_b);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .add_ri_jnz_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const old = r[d_idx];
                const delta: u32 = @bitCast(op.imm);
                const v = old +% delta;
                r[d_idx] = v;
                if (v != 0) {
                    if (op.c & 0x80 == 0) {
                        if (op.b != 0) cpu.flags.update(.sub, .dword, v, old, 0 -% delta) else cpu.flags.update(.add, .dword, v, old, delta);
                    }
                    pc -= (op.c & 0x7F);
                } else {
                    if (op.b != 0) cpu.flags.update(.sub, .dword, v, old, 0 -% delta) else cpu.flags.update(.add, .dword, v, old, delta);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .inc_jnz_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const old = r[d_idx];
                const v = old +% 1;
                r[d_idx] = v;
                if (v != 0) {
                    if (op.c & 0x80 == 0) cpu.flags.updateIncDec(.inc, .dword, v, old);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.updateIncDec(.inc, .dword, v, old);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jcc_loop => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                if (mem_ops.evalCmpCC32(@truncate(op.b), a, b)) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jb_loop => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                if (a < b) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jne_loop => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                if (a != b) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jl_loop => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                if (@as(i32, @bitCast(a)) < op.imm) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .cmp_rr_jcc_loop => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b = r[@as(u3, @truncate(op.b))];
                if (mem_ops.evalCmpCC32(@truncate(op.b >> 4), a, b)) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .add_rr_cmp_ri_jcc_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% r[@as(u3, @truncate(op.b))];
                r[d_idx] = a;
                const lim: u32 = @bitCast(op.imm);
                if (mem_ops.evalCmpCC32(@truncate(op.b >> 4), a, lim)) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .add_rr_cmp_ri_jb_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% r[@as(u3, @truncate(op.b))];
                r[d_idx] = a;
                const lim: u32 = @bitCast(op.imm);
                if (a < lim) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .inc_cmp_ri_jcc_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% 1;
                r[d_idx] = a;
                const lim: u32 = @bitCast(op.imm);
                if (mem_ops.evalCmpCC32(@truncate(op.b), a, lim)) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .inc_cmp_ri_jb_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% 1;
                r[d_idx] = a;
                const lim: u32 = @bitCast(op.imm);
                if (a < lim) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .inc_cmp_ri_jne_loop => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% 1;
                r[d_idx] = a;
                const lim: u32 = @bitCast(op.imm);
                if (a != lim) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .dword, a -% lim, a, lim);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .test8_r_jnz_loop => {
                const op = pc[0];
                const v: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                if (v != 0) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.logic, .byte, v, v, v);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.logic, .byte, 0, 0, 0);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .inc_test8_r_jnz_loop => {
                const op = pc[0];
                r[@as(u3, @truncate(op.b))] +%= 1;
                const v: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                if (v != 0) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.logic, .byte, v, v, v);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.logic, .byte, 0, 0, 0);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },
            .cmp_m8_bisd_z_inc_jnz_loop => {
                const op = pc[0];
                const idx_reg: u3 = @truncate(op.b);
                const addr = r[@as(u3, @truncate(op.a))] +% r[idx_reg] +% @as(u32, @bitCast(op.imm));
                const v: u32 = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                r[idx_reg] +%= 1;
                if (v != 0) {
                    if (op.c & 0x80 == 0) cpu.flags.update(.sub, .byte, v, v, 0);
                    pc -= (op.c & 0x7F);
                } else {
                    cpu.flags.update(.sub, .byte, 0, 0, 0);
                    pc += 1;
                }
                continue :sw nextTag(pc);
            },

            // --- Fused cross-block branch superinstructions ---
            .cmp_ri_jcc_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                cpu.flags.update(.sub, .dword, a -% b, a, b);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                const target_op: u16 = if (mem_ops.evalCmpCC32(@truncate(op.a >> 4), a, b)) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },
            .cmp_ri_je_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (a == b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jne_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (a != b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jb_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (a < b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jae_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (a >= b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jl_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (@as(i32, @bitCast(a)) < op.imm) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp_ri_jge_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (@as(i32, @bitCast(a)) >= op.imm) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .inc_cmp_ri_jcc_link => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% 1;
                r[d_idx] = a;
                const b: u32 = @bitCast(op.imm);
                cpu.flags.update(.sub, .dword, a -% b, a, b);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                const target_op: u16 = if (mem_ops.evalCmpCC32(@truncate(op.a >> 4), a, b)) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },
            .inc_cmp_ri_je_link => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% 1;
                r[d_idx] = a;
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (a == b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .inc_cmp_ri_jne_link => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const a = r[d_idx] +% 1;
                r[d_idx] = a;
                const b: u32 = @bitCast(op.imm);
                const link = links[@as(u16, op.b) | (@as(u16, op.c) << 8)];
                if (a != b) {
                    if (op.a & 0x10 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link));
                } else {
                    if (op.a & 0x08 == 0) cpu.flags.update(.sub, .dword, a -% b, a, b);
                    pc = ops_base + @as(u16, @truncate(link >> 16));
                }
                continue :sw nextTag(pc);
            },
            .cmp_rr_jcc_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b = r[@as(u3, @truncate(op.b))];
                cpu.flags.update(.sub, .dword, a -% b, a, b);
                const link = links[@as(u32, @bitCast(op.imm))];
                const target_op: u16 = if (mem_ops.evalCmpCC32(@truncate(op.a >> 4), a, b)) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },
            .test_rr_jcc_link => {
                const op = pc[0];
                const a = r[@as(u3, @truncate(op.a))];
                const b = r[@as(u3, @truncate(op.b))];
                const res = a & b;
                cpu.flags.update(.logic, .dword, res, a, b);
                const link = links[@as(u32, @bitCast(op.imm))];
                const target_op: u16 = if (mem_ops.evalLogicCC32(@truncate(op.a >> 4), res)) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },
            .test8_rr_jcc_link => {
                const op = pc[0];
                const a: u32 = mem_ops.getReg8(&r, @truncate(op.a));
                const b: u32 = mem_ops.getReg8(&r, @truncate(op.b));
                const res: u8 = @truncate(a & b);
                cpu.flags.update(.logic, .byte, res, a, b);
                const link = links[@as(u32, @bitCast(op.imm))];
                const target_op: u16 = if (mem_ops.evalLogicCC8(@truncate(op.a >> 4), res)) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },
            .dec_jnz_link => {
                const op = pc[0];
                const d_idx: u3 = @truncate(op.a);
                const old = r[d_idx];
                const v = old -% 1;
                r[d_idx] = v;
                cpu.flags.updateIncDec(.dec, .dword, v, old);
                const link = links[@as(u32, @bitCast(op.imm))];
                const target_op: u16 = if (v != 0) @truncate(link) else @truncate(link >> 16);
                pc = ops_base + target_op;
                continue :sw nextTag(pc);
            },

            // --- Extended indexed loads/stores, integer ALU, SSE/SSE2 FP, inline x87, and unrolled hot loops ---
            .load32_isd => {
                const op = pc[0];
                const addr = (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = Mem.read32(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .store32_isd => {
                const op = pc[0];
                const addr = (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                Mem.write32(cpu, mem_ptr, mem_base, mem_limit, writable_tail, addr, r[@as(u3, @truncate(op.a))]);
                if (has_wcode and cache.pageHasCodeSpan(addr, 4)) {
                    @branchHint(.unlikely);
                    if (mem_ops.handleCodeWrite(cache, @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op)), addr, 4)) |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load8z_isd => {
                const op = pc[0];
                const addr = (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = Mem.read8(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .load16z_isd => {
                const op = pc[0];
                const addr = (r[@as(u3, @truncate(op.c))] << @as(u2, @truncate(op.c >> 4))) +% @as(u32, @bitCast(op.imm));
                acc = Mem.read16(mem_ptr, mem_base, mem_limit, addr);
                r[@as(u3, @truncate(op.a))] = acc;
                pc += 1;
                continue :sw nextTag(pc);
            },
            .alu_ext_nf => {
                acc = fp_ops.execAluExt(cpu, &r, pc[0]);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .div_r => {
                if (!fp_ops.execDivR(&r, pc[0])) {
                    const fb = Op{ .tag = .fallback, .a = pc[1].a, .b = 0, .imm = pc[1].imm };
                    if (mem_ops.execFallback(Callbacks, cpu, cache, &r, cur_block_eip, fb)) |target| {
                        if (cpu.halted) return true;
                        rsb = @splat(.{});
                        next_eip = target;
                        continue :outer;
                    }
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .alu_r_m32_ext => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (fp_ops.execMemExt(linear, cpu, cache, &r, pc[0], op_idx, mem_ptr, mem_base, mem_limit, writable_tail)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .alu8_ext => {
                fp_ops.execAlu8Ext(cpu, &r, pc[0]);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_mov_ext => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (fp_ops.execSseMovExt(linear, cpu, cache, &r, pc[0], op_idx, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_fp_rr => {
                fp_ops.execSseFpRR(cpu, pc[0]);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_fp_mem => {
                fp_ops.execSseFpMem(linear, cpu, &r, pc[0], mem_ptr, mem_base, mem_limit);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_ucomis => {
                fp_ops.execSseUcomis(linear, cpu, &r, pc[0], mem_ptr, mem_base, mem_limit);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_cvt => {
                fp_ops.execSseCvt(linear, cpu, &r, pc[0], mem_ptr, mem_base, mem_limit);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .x87_reg => {
                if (!fp_ops.execX87Reg(cpu, &r, pc[0])) {
                    const fb = Op{ .tag = .fallback, .a = pc[0].b >> 3, .b = 0, .imm = pc[0].imm };
                    if (mem_ops.execFallback(Callbacks, cpu, cache, &r, cur_block_eip, fb)) |target| {
                        if (cpu.halted) return true;
                        rsb = @splat(.{});
                        next_eip = target;
                        continue :outer;
                    }
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .x87_mem => {
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                switch (fp_ops.execX87Mem(linear, cpu, cache, &r, pc[0], op_idx, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len)) {
                    .ok => {},
                    .smc => |re| {
                        rsb = @splat(.{});
                        next_eip = re;
                        continue :outer;
                    },
                    .fallback => {
                        const fb = Op{ .tag = .fallback, .a = pc[1].a, .b = 0, .imm = pc[1].imm };
                        if (mem_ops.execFallback(Callbacks, cpu, cache, &r, cur_block_eip, fb)) |target| {
                            if (cpu.halted) return true;
                            rsb = @splat(.{});
                            next_eip = target;
                            continue :outer;
                        }
                    },
                }
                pc += 2;
                continue :sw nextTag(pc);
            },
            .hot_alu_loop => {
                const hidx: usize = @intCast(@as(u32, @bitCast(pc[0].imm)));
                hot_loop.execHotAluLoop(&cache.hot_loops[hidx], &r, cpu);
                pc += 1;
                continue :sw nextTag(pc);
            },
            .hot_mem_loop => {
                const hidx: usize = @intCast(@as(u32, @bitCast(pc[0].imm)));
                const op_idx: u16 = @intCast((@intFromPtr(pc) - @intFromPtr(ops_base)) / @sizeOf(Op));
                if (hot_loop.execHotMemLoop(linear, &cache.hot_loops[hidx], cpu, cache, &r, op_idx, mem_ptr, mem_base, mem_limit, writable_tail, w0_start, w0_len)) |re| {
                    rsb = @splat(.{});
                    next_eip = re;
                    continue :outer;
                }
                pc += 1;
                continue :sw nextTag(pc);
            },
            .strcpy_ptr_loop => {
                pc += 1;
                continue :sw nextTag(pc);
            },
            .sse_sum_u8_loop => {
                hot_loop.execSseSumU8Loop(linear, cpu, &r, pc[0], mem_ptr, mem_base, mem_limit);
                pc += 1;
                continue :sw nextTag(pc);
            },
            _ => {
                @branchHint(.cold);
                cpu.gprs().* = r;
                cpu.eip = next_eip;
                cpu.halted = true;
                return true;
            },
        }
    }

    cpu.gprs().* = r;
    cpu.eip = next_eip;
    return true;
}
