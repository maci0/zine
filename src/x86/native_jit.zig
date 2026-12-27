//! W^X native x86_64 dynamic binary translator (Tier 2) for `--interpret`.
//!
//! Compiles guest 32-bit x86 basic blocks on demand into native x86_64 machine
//! code inside a 4 MiB W^X `mmap` slab (never simultaneously writable and
//! executable). Submodules under `native_jit/` hold slab/pool state (`state.zig`),
//! x86_64 machine-code encoding (`emitter.zig`), block translation (`compiler.zig`),
//! bulk linear-memory helpers (`helpers.zig`), and unit tests (`tests.zig`).

const builtin = @import("builtin");
const trace = @import("../trace.zig");
const profiler = @import("../profiler.zig");
const log = @import("../log.zig");
const cpu_mod = @import("cpu.zig");
const decoder = @import("decoder.zig");
const thunks = @import("thunks.zig");
const exception = @import("exception.zig");
const state = @import("native_jit/state.zig");
const compiler = @import("native_jit/compiler.zig");
const helpers = @import("native_jit/helpers.zig");

const Cpu = cpu_mod.Cpu;
const NativeJit = state.NativeJit;
const ExitReason = state.ExitReason;
const hashCode = state.hashCode;

pub const supported = state.supported;

fn validateBlocksIfNeeded(jit: *NativeJit, cpu: *const Cpu, slot: u16) bool {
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

/// Runs `cpu` until `cpu.halted` using the W^X native x86_64 dynamic binary translator.
/// Returns `false` if unavailable, if tracing/profiling is enabled, or if `native_linear` is false.
pub fn run(comptime Callbacks: type, cpu: *Cpu) bool {
    if (comptime !supported) return false;
    if (!cpu.memory.native_linear) return false;
    if (trace.enable_instructions or profiler.enabled.load(.monotonic)) return false;

    const lease = state.acquireJit() orelse return false;
    defer state.releaseJit(lease);
    const jit = lease.jit;

    const mem_ptr = @intFromPtr(cpu.memory.base.ptr);
    const mem_len = cpu.memory.base.len;
    if (jit.last_mem_ptr != mem_ptr or jit.last_mem_len != mem_len or jit.last_base_addr != cpu.memory.base_addr) {
        if (jit.used_slot_count > 0 or jit.block_count > 0) jit.reset();
        jit.last_mem_ptr = mem_ptr;
        jit.last_mem_len = mem_len;
        jit.last_base_addr = cpu.memory.base_addr;
    } else if (builtin.is_test and (jit.used_slot_count > 0 or jit.block_count > 0)) {
        jit.reset();
    } else if (jit.block_count > 0) {
        jit.stub_epoch +%= 1;
    }

    var next_eip: u32 = cpu.eip;

    while (!cpu.halted) {
        if (trace.enable_instructions or profiler.enabled.load(.monotonic)) {
            cpu.eip = next_eip;
            return false;
        }

        // Intercept native Zig Win32 stubs before block lookup.
        if (thunks.isNativeImport(next_eip)) {
            cpu.eip = next_eip;
            Callbacks.dispatchNativeCall(cpu);
            next_eip = cpu.eip;
            if (jit.block_count > 0) jit.stub_epoch +%= 1;
            continue;
        }

        // Lookup or compile target block.
        const slot = NativeJit.hashSlot(next_eip);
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

        // W^X: switch slab to RX before executing compiled code.
        if (!jit.setWritable(false)) return false;

        // Sync CPU state -> JitState (including 80-bit x87 + XMM0..7 via FXSAVE area).
        const orig_cw = cpu.fpu.control_word;
        const prev_used = cpu.fpu.used;
        jit.state.gprs = cpu.gprs().*;
        jit.state.eflags = cpu.flags.toEflags();
        jit.state.fs_base = cpu.fs_base;
        jit.state.fpu_unmasked = @intFromBool((orig_cw & 0x3F) != 0x3F);
        state.syncCpuToFxSave(&jit.state.fxsave, cpu);

        jit.trampoline(&jit.state, entry_code);

        // Sync JitState -> CPU state.
        cpu.gprs().* = jit.state.gprs;
        cpu.flags.fromEflags(jit.state.eflags);
        state.syncFxSaveToCpu(&jit.state.fxsave, cpu, orig_cw, prev_used);
        next_eip = jit.state.next_eip;

        const reason: ExitReason = @fromBackingInt(@intCast(jit.state.exit_reason));
        switch (reason) {
            .dispatch => {},
            .patch_jmp, .patch_jcc => {
                // Only patch if target is guest code (not a native Win32 stub) and generation matches.
                if (!thunks.isNativeImport(next_eip)) {
                    const patch_site = jit.state.patch_site;
                    const gen_before = jit.generation;
                    const tslot = NativeJit.hashSlot(next_eip);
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
                            if (jit.setWritable(true)) {
                                const rel: i32 = @intCast(@as(i64, @intCast(target_code)) - @as(i64, @intCast(patch_site + 4)));
                                const dst_ptr: *align(1) i32 = @ptrFromInt(patch_site);
                                dst_ptr.* = rel;
                            }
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
                if (jit.block_count > 0) jit.stub_epoch +%= 1;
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
                if (jit.block_count > 0) jit.stub_epoch +%= 1;
            },
            .rep_stosb, .rep_stosd, .rep_movsb, .rep_movsd, .repnz_scasb => {
                helpers.execLinearRep(jit, cpu, reason);
            },
            .sse_fill_loop => {
                helpers.execLinearSseFill(jit, cpu);
            },
            .sse_copy_loop => {
                helpers.execLinearSseCopy(jit, cpu);
            },
        }
    }

    cpu.eip = next_eip;
    return true;
}
