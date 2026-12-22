//! x86 instruction execution loop and dispatcher.
//!
//! This module implements the fetch-decode-execute interpreter loop with
//! several Blink-inspired optimizations:
//!
//! - **Decode cache**: A 1024-entry hash-indexed cache (`decode_cache.zig`)
//!   eliminates redundant instruction decoding in loops.
//! - **Branch fusion**: Short Jcc (0x70–0x7F) and near Jcc (0F 80–8F)
//!   instructions are executed inline after the preceding instruction,
//!   saving a full step() cycle for the common CMP/TEST + Jcc pattern.
//! - **Inline hot paths**: readOperand, writeOperand, Cpu.effectiveAddress
//!   and all register/memory accessors are marked inline.
//!
//! Execution flows through:
//!   1. Instruction fetching from guest memory
//!   2. Decode cache lookup (or decode + cache store on miss)
//!   3. Opcode dispatching to specific execution handlers
//!   4. Flag updates and PC advancement
//!   5. Branch fusion: peek at next instruction for Jcc

const std = @import("std");
const runtime = @import("../runtime.zig");
const cpu_mod = @import("cpu.zig");
const decoder = @import("decoder.zig");
const decode_cache = @import("decode_cache.zig");
const flags_mod = @import("flags.zig");
const thunks = @import("thunks.zig");
const fpu = @import("fpu.zig");
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const profiler = @import("../profiler.zig");
const x86_memory = @import("memory.zig");
const handoff = @import("../platform/interpreter_handoff.zig");
const teb_layout = @import("../teb_layout.zig");

const Cpu = cpu_mod.Cpu;
pub const DecodeCache = decode_cache.DecodeCache;
const Instruction = decoder.Instruction;
const OpKind = decoder.OpKind;
const OpSize = flags_mod.OpSize;
const FlagOp = flags_mod.FlagOp;
const Segment = cpu_mod.Segment;

// Entry point

/// Registers the interpreter-side handoff callbacks the Win32 stub layer
/// reaches through `platform/interpreter_handoff.zig` instead of importing
/// this module upward: the guest-filter runner for MSVCRT SEH, and the
/// guest-heap allocator for its reused SEH buffers. Called lazily on first
/// dispatch (and by every `run` entry) so no startup ordering can leave the
/// slots null while guest code is executing.
fn ensureHandoffRegistered() void {
    if (handoff.run_guest_filter == null) handoff.run_guest_filter = &runGuestFilter;
    if (handoff.guest_alloc == null) handoff.guest_alloc = &guestAllocViaMemory;
}

fn guestAllocViaMemory(size: u32) u32 {
    const gmem = x86_memory.guest_memory orelse return 0;
    return gmem.guestAlloc(size);
}

/// Runs one guest SEH filter on a scratch host stack, mirroring the WASM
/// path MSVCRT's `_except_handler3` used to inline by importing this module.
fn runGuestFilter(filter_addr: u32, frame_ebp: u32, fs_base: u32, stack: []u8) i32 {
    var cpu = Cpu{};
    if (x86_memory.guest_memory) |gm| cpu.memory = gm.*;
    cpu.fs_base = fs_base;
    cpu.esp = @truncate(@intFromPtr(stack.ptr) + stack.len - 16);
    cpu.ebp = frame_ebp;
    cpu.eip = filter_addr;
    run(&cpu);
    if (trace.enable_tracing) trace.print("SEH: wasm filter @{x} -> {d}\n", .{ filter_addr, cpu.eax });
    return @bitCast(cpu.eax);
}

/// Continually executes instructions in the provided CPU context until the `halted` flag is set.
/// The decode cache lives here, not on `Cpu`: cpu.zig is the low-level
/// register/state module every stub imports, and embedding the cache
/// there pulled decoder.zig (via decode_cache.zig) into all of them.
/// Callers that drive `step` directly (runGuestFilter below, tests)
/// pass their own cache; `run` owns one for the whole dispatch.
pub fn run(cpu: *Cpu) void {
    ensureHandoffRegistered();
    var cache: DecodeCache = undefined;
    cache.reset();
    while (!cpu.halted) {
        step(cpu, &cache);
    }
}

/// Executes a single x86 instruction at the current EIP.
pub fn step(cpu: *Cpu, cache: *DecodeCache) void {
    const eip = cpu.eip;

    // Check if EIP points to a native Zig stub (resolved import).
    // Must check BEFORE readSlice because on x86-linux, native stubs
    // share the 32-bit address space and readSlice would succeed,
    // causing the interpreter to execute host machine code as guest instructions.
    // On `uses_guest_memory` targets (WASM and macOS), all imports go through
    // INT 0xFE thunks and host pointers never live in the guest EIP space.
    if (comptime !@import("../platform.zig").uses_guest_memory) {
        if (thunks.isNativeImport(eip)) {
            dispatchNativeCall(cpu);
            return;
        }
    }

    // On native x86 (32-bit): if EIP is in a loaded DLL (not the main exe,
    // not a thunk), execute natively via stack switching. DLL code may use
    // SSE/MMX/FPU instructions that the interpreter cannot handle.
    // On x86_64, this shortcut is disabled because the callDllNative asm is
    // x86-only, and compat thunk stubs in low 4GB must be interpreted.
    if (comptime @import("../platform.zig").is_x86) {
        if (cpu.memory.native_linear) {
            const is_main_exe = (eip >= runtime.app_code_start and eip < runtime.app_code_end);
            if (!is_main_exe and eip >= 0x10000 and eip < 0x70000000) {
                callDllNative(cpu);
                return;
            }
        }
    }

    const code = cpu.memory.readSlice(eip, 16) orelse {
        log.err("x86: EIP 0x{X} out of bounds", .{eip});
        cpu.halted = true;
        return;
    };
    const code16: *const [16]u8 = @ptrCast(code.ptr);

    var decoded_buf: Instruction = undefined;
    const insn: *const Instruction = cache.lookupInsn(eip, code16) orelse blk: {
        decoded_buf = decoder.decode(code);
        if (decoded_buf.length > 0) {
            break :blk cache.storeInsn(eip, code16, decoded_buf);
        }
        break :blk &decoded_buf;
    };

    if (insn.length == 0) {
        log.err("x86: zero-length instruction at 0x{X} (byte 0x{X:0>2})", .{ eip, code[0] });
        cpu.halted = true;
        return;
    }

    // Advance EIP past the instruction before execution —
    // branch instructions will override this.
    const fallthrough_eip = eip +% insn.length;
    cpu.eip = fallthrough_eip;

    if (trace.enable_instructions) {
        trace.print("x86: [EIP={X:0>8}] opcode={X:0>2} len={d} EAX={X}\n", .{ eip, insn.opcode, insn.length, cpu.eax });
    }

    profiler.tickInsn(eip, insn.opcode);

    executeInsn(cpu, insn, eip);

    // Branch fusion: fuse fallthrough instruction + conditional jump.
    // Skip when halted or when the instruction branched away from fallthrough_eip.
    // Reuse the live 16-byte fetch window when it already covers the Jcc bytes
    // instead of paying another readSlice translation on every step.
    if (!cpu.halted and cpu.eip == fallthrough_eip) {
        const next_eip = fallthrough_eip;
        const len: usize = insn.length;
        const peek: ?[]const u8 = if (len + 2 <= 16) code[len..] else cpu.memory.readSlice(next_eip, 2);
        if (peek) |p| {
            const next_byte = p[0];
            // Short Jcc fusion (70-7F): 1-byte opcode + 1-byte rel8
            if (next_byte >= 0x70 and next_byte <= 0x7F) {
                const cc: u4 = @truncate(next_byte);
                cpu.eip = next_eip +% 2;
                const rel8: i32 = @as(i32, @as(i8, @bitCast(p[1])));

                if (trace.enable_instructions) {
                    trace.print("x86: [EIP={X:0>8}] fused short Jcc {X:0>2}\n", .{ next_eip, next_byte });
                }
                profiler.tickInsn(next_eip, @as(u16, next_byte));

                if (cpu.flags.evaluateCC(cc)) {
                    cpu.eip = cpu.eip +% @as(u32, @bitCast(rel8));
                }
            }
            // Near Jcc fusion (0F 80-8F): 2-byte opcode + 4-byte rel32
            else if (next_byte == 0x0F) {
                const next2 = p[1];
                if (next2 >= 0x80 and next2 <= 0x8F) {
                    const rel_bytes: ?[]const u8 = if (p.len >= 6) p[2..6] else cpu.memory.readSlice(next_eip +% 2, 4);
                    if (rel_bytes) |rb| {
                        const cc: u4 = @truncate(next2);
                        cpu.eip = next_eip +% 6;
                        const rel32 = std.mem.readInt(u32, rb[0..4], .little);

                        if (trace.enable_instructions) {
                            trace.print("x86: [EIP={X:0>8}] fused near Jcc 0F {X:0>2}\n", .{ next_eip, next2 });
                        }
                        profiler.tickInsn(next_eip, 0x0F00 | @as(u16, next2));

                        if (cpu.flags.evaluateCC(cc)) {
                            cpu.eip = cpu.eip +% rel32;
                        }
                    }
                }
            }
        }
    }
}

/// Execute DLL code natively by calling through a cdecl trampoline.
/// The trampoline switches to the guest stack, calls the DLL function,
/// and returns with the result.
fn callDllNative(cpu: *Cpu) void {
    const target = cpu.eip;
    const ret_addr = cpu.pop32();

    if (trace.enable_tracing) {
        trace.print("x86: callDllNative target=0x{X:0>8} ret=0x{X:0>8} ESP=0x{X:0>8}\n", .{ target, ret_addr, cpu.esp });
    }

    const result = callWithGuestStack(target, cpu.esp);
    cpu.eax = result.eax;
    cpu.esp = result.esp;
    cpu.eip = ret_addr;

    if (trace.enable_tracing) {
        trace.print("x86: callDllNative returned EAX=0x{X} ESP=0x{X:0>8}\n", .{ cpu.eax, cpu.esp });
    }
}

const NativeCallResult = struct { eax: u32, esp: u32 };

/// Noinline to ensure the compiler doesn't inline the asm into a complex function.
noinline fn callWithGuestStack(target: u32, guest_esp: u32) NativeCallResult {
    var result_eax: u32 = 0;
    var new_esp: u32 = 0;
    if (comptime @import("../platform.zig").is_x86) {
        asm volatile (
        // Save callee-saved regs on host stack
            \\pushl %%ebp
            \\pushl %%ebx
            \\pushl %%esi
            \\pushl %%edi
            // Save host ESP in ESI (callee-saved, will be restored after)
            \\movl %%esp, %%esi
            // Switch to guest stack and call DLL function
            \\movl %%eax, %%esp
            \\call *%%ecx
            // Save new guest ESP to memory (before restoring host stack)
            \\movl %%esp, %[out_esp]
            // Restore host stack
            \\movl %%esi, %%esp
            \\popl %%edi
            \\popl %%esi
            \\popl %%ebx
            \\popl %%ebp
            : [out_eax] "={eax}" (result_eax),
              [out_esp] "=m" (new_esp),
            : [in_esp] "{eax}" (guest_esp),
              [in_target] "{ecx}" (target),
            : .{ .memory = true, .cc = true });
    } else {
        _ = .{ target, guest_esp };
        // This path is never reached on non-x86 because callDllNative is guarded
        // by cpu.memory.native_linear, which is only true on x86.
    }
    return .{ .eax = result_eax, .esp = new_esp };
}

/// Handle the case where EIP points outside guest memory.
/// This happens when x86 code CALLs through the IAT — the IAT contains
/// native function pointers (Zig stubs compiled into the host binary).
///
/// The CALL instruction already pushed the return address onto the guest
/// stack.  We pop it, call the native function with up to 16 arguments
/// from the guest stack, and put the result in EAX.
fn dispatchNativeCall(cpu: *Cpu) void {
    const target_addr = cpu.eip;

    // Null function pointer — unresolved or data-address import
    if (target_addr == 0) {
        log.warn("x86: CALL to null function pointer", .{});
        cpu.eip = cpu.pop32();
        cpu.eax = 0;
        return;
    }

    // The return address was pushed by the CALL instruction
    const ret_addr = cpu.pop32();

    // Read up to 16 dword arguments from guest stack for the native call,
    // in one bounded span: sixteen separate read32 calls paid sixteen
    // bounds checks on every API call for the dwords past the stub's
    // arity. Stdcall/cdecl functions won't read more than they need.
    var args: [16]u32 = undefined;
    _ = cpu.memory.readDwords(cpu.esp, &args);
    // Check if this is a call to the not_implemented stub — decode the guest's
    // CALL instruction to identify which unresolved API is being called.
    // Must happen before the call because not_implemented exits the process.
    // Every unresolved IAT slot holds that one stub address, so the scan
    // runs only for it: gating on the single compare keeps the two
    // readSlice calls and the E8/FF25 thunk chase off every resolved call,
    // which is the per-API-call hot path in --interpret mode.
    if (thunks.isNotImplementedCall(target_addr) and ret_addr >= 6) {
        var iat_slot: ?u32 = null;

        // Pattern 1: CALL dword ptr [IAT_slot] → FF 15 [addr32]
        if (cpu.memory.readSlice(ret_addr - 6, 6)) |bytes| {
            if (bytes[0] == 0xFF and bytes[1] == 0x15) {
                iat_slot = @as(*align(1) const u32, @ptrCast(bytes[2..6])).*;
            }
        }

        // Pattern 2: CALL rel32 (E8) → JMP [IAT_slot] (FF 25)
        // Common PE pattern: E8 calls a thunk that does FF 25 [IAT_slot]
        if (iat_slot == null and ret_addr >= 5) {
            if (cpu.memory.readSlice(ret_addr - 5, 5)) |bytes| {
                if (bytes[0] == 0xE8) {
                    const rel32 = @as(*align(1) const i32, @ptrCast(bytes[1..5])).*;
                    const thunk_addr = @as(u32, @bitCast(@as(i32, @bitCast(ret_addr)) +% rel32));
                    // Guard: only read if thunk_addr is in a plausible PE code range
                    // In native_linear mode, readSlice never returns null and would
                    // SIGSEGV on unmapped memory.
                    if (thunk_addr >= 0x10000 and thunk_addr < 0x70000000) {
                        if (cpu.memory.readSlice(thunk_addr, 6)) |thunk_bytes| {
                            if (thunk_bytes[0] == 0xFF and thunk_bytes[1] == 0x25) {
                                iat_slot = @as(*align(1) const u32, @ptrCast(thunk_bytes[2..6])).*;
                            }
                        }
                    }
                }
            }
        }

        if (iat_slot) |slot| {
            if (thunks.lookupUnresolvedName_bySlot(slot)) |name| {
                log.fatal("Unimplemented Win32 API: {s} (called from guest 0x{X})", .{ name, ret_addr });
            }
        }
    }

    // Special case: _EH_prolog is a naked function with non-standard calling
    // convention — it reads EAX (scope table), manipulates ESP/EBP/FS directly.
    // Can't dispatch through the generic native call mechanism. The stub
    // address arrives via the platform handoff leaf (registered by
    // win32/msvcrt.zig) so this dispatcher never imports the stub layer.
    if (handoff.eh_prolog_addr != 0 and target_addr == handoff.eh_prolog_addr) {
        // Emulate what _EH_prolog does:
        //   push -1             ; try_level = -1
        //   push eax            ; scope table (passed by caller in eax)
        //   push fs:[0]         ; old SEH chain head
        //   mov fs:[0], esp     ; install new SEH frame
        //   mov eax, [esp+12]   ; original return address
        //   mov [esp+12], ebp   ; save caller's EBP
        //   lea ebp, [esp+12]   ; EBP = frame base
        //   push eax            ; push return address
        //   ret                 ; "return" to original caller
        // Net effect: 3 dwords pushed before ret_addr, EBP set to frame base.
        // The 'push eax; ret' at the end jumps back to ret_addr.
        cpu.push32(0xFFFFFFFF); // push -1
        cpu.push32(cpu.eax); // push scope table
        const old_seh = cpu.memory.read32(cpu.fs_base); // fs:[0]
        cpu.push32(old_seh);
        cpu.memory.write32(cpu.fs_base, cpu.esp); // mov fs:[0], esp
        // We already popped ret_addr above in dispatchNativeCall, then
        // pushed 3 values (-1, scope table, old SEH). [ESP+12] is the
        // slot where ret_addr was — now the caller's EBP save slot.
        cpu.memory.write32(cpu.esp +% 12, cpu.ebp);
        cpu.ebp = cpu.esp +% 12;
        cpu.eip = ret_addr;
        if (trace.enable_tracing) {
            trace.print("x86_execute: _EH_prolog emulated (scope_table=0x{X}, old_seh=0x{X}, ebp=0x{X})\n", .{ cpu.eax, old_seh, cpu.ebp });
        }
        return;
    }

    // Special case: _ftol reads from x87 FPU stack (ST0), but in interpreter
    // mode the FPU state is emulated — the real x87 stack is empty. Address
    // via the handoff leaf, as with _EH_prolog above.
    if (handoff.ftol_addr != 0 and target_addr == handoff.ftol_addr) {
        const fval = cpu.fpu.pop();
        const ival = fpu.ftolFromControlWord(cpu.fpu.control_word, fval);
        const uval = @as(u64, @bitCast(ival));
        cpu.eax = @truncate(uval);
        cpu.edx = @truncate(uval >> 32);
        cpu.eip = ret_addr;
        if (trace.enable_tracing) {
            trace.print("x86_execute: _ftol(ST0={d}) -> EDX:EAX={X}:{X}\n", .{ fval, cpu.edx, cpu.eax });
        }
        // _ftol is cdecl (no cleanup)
        return;
    }

    // Call the native function through a generic function pointer.
    // Single lookup to get both calling convention and param count.
    const import_info = thunks.getImportInfo(target_addr);
    // Stash the guest ESP/EBP so RaiseException can run WASM SEH handlers on
    // the app's own stack.
    if (comptime @import("../platform.zig").is_wasm) {
        const seh_state = @import("../platform/seh_state.zig");
        seh_state.seh_current_guest_esp = cpu.esp;
        seh_state.seh_current_guest_ebp = cpu.ebp;
    }

    const call = thunks.callStub(import_info.call_addr, import_info.conv, import_info.param_bytes, args, cpu.ecx);
    const result = call.eax;

    // On WASM, an SEH handler that accepted sets a redirect — apply it to this
    // CPU instead of resuming at the import's return address (the handler's
    // catch block continues the app from there).
    if (comptime @import("../platform.zig").is_wasm) {
        const seh_state = @import("../platform/seh_state.zig");
        if (seh_state.wasm_seh_redirect) |rd| {
            seh_state.wasm_seh_redirect = null;
            cpu.eip = rd.eip;
            cpu.esp = rd.esp;
            cpu.ebp = rd.ebp;
            return;
        }
    }

    cpu.eax = result;
    cpu.eip = ret_addr;

    // Adjust guest ESP for callee cleanup: the PE code expects a stdcall or
    // thiscall callee to have popped its stack parameters.
    const cleanup = call.pop;

    if (trace.enable_tracing) {
        // Try to identify the function name for unresolved imports.
        // The guest code before ret_addr may have FF 15 [IAT_slot].
        var func_name: ?[]const u8 = null;
        if (ret_addr >= 6) {
            const call_bytes = cpu.memory.readSlice(ret_addr - 6, 6);
            if (call_bytes) |bytes| {
                if (bytes[0] == 0xFF and bytes[1] == 0x15) {
                    const iat_slot = @as(*align(1) const u32, @ptrCast(bytes[2..6])).*;
                    func_name = thunks.lookupUnresolvedName_bySlot(iat_slot);
                }
            }
        }
        if (func_name) |name| {
            trace.print("x86_execute: Native call to {X:0>8} [{s}] (cleanup={d} conv={t}) ret={X}\n", .{ target_addr, name, cleanup, import_info.conv, result });
        } else {
            trace.print("x86_execute: Native call to {X:0>8} (cleanup={d} conv={t}) ret={X}\n", .{ target_addr, cleanup, import_info.conv, result });
        }
    }

    // cdecl: the guest's own `add esp, N` cleans up, so `cleanup` is 0.
    cpu.esp +%= cleanup;

    // On WASM, check if _initterm enqueued any guest init functions.
    // If so, build an x86 trampoline in guest memory to execute them.
    if (comptime !@import("../platform.zig").is_native) {
        if (thunks.pending_initterm_count > 0) {
            thunks.buildInittermTrampoline(cpu);
        }
    }
}

/// Executes an x87 FPU instruction.
/// This acts as a secondary dispatcher for opcodes D8 through DF, decoding the
/// ModRM byte to determine the specific FPU operation. It interacts with the
/// 8-register FPU stack and handles both register-to-register and memory-to-register operations.
fn executeFpu(cpu: anytype, insn: anytype) void {
    if (!insn.has_modrm) return;
    const reg: u8 = insn.modrm_reg;
    const mem_addr: ?u32 = if (insn.op0_kind == .mem) cpu.effectiveAddress(insn) else null;
    const is_mem = (insn.op0_kind == .mem);

    switch (insn.opcode) {
        0xD8 => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    const fval: f64 = @floatCast(@as(f32, @bitCast(cpu.memory.read32(addr))));
                    fpuArithMemOp(cpu, reg, fval);
                }
            } else {
                const sti = cpu.fpu.st(insn.op0_reg);
                switch (reg) {
                    0 => cpu.fpu.setSt(0, cpu.fpu.st(0) + sti),
                    1 => cpu.fpu.setSt(0, cpu.fpu.st(0) * sti),
                    2, 3 => {
                        fpuCompare(cpu, cpu.fpu.st(0), sti);
                        if (reg == 3) _ = cpu.fpu.pop();
                    },
                    4 => cpu.fpu.setSt(0, cpu.fpu.st(0) - sti),
                    5 => cpu.fpu.setSt(0, sti - cpu.fpu.st(0)),
                    // Masked x87: division by zero yields +/-inf (ZE flag), not a skipped op.
                    6 => cpu.fpu.setSt(0, cpu.fpu.st(0) / sti),
                    7 => cpu.fpu.setSt(0, sti / cpu.fpu.st(0)),
                    else => {},
                }
            }
        },
        0xD9 => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    switch (reg) {
                        0 => cpu.fpu.push(@floatCast(@as(f32, @bitCast(cpu.memory.read32(addr))))), // FLD m32
                        2 => cpu.memory.write32(addr, @bitCast(@as(f32, @floatCast(cpu.fpu.st(0))))), // FST m32
                        3 => {
                            cpu.memory.write32(addr, @bitCast(@as(f32, @floatCast(cpu.fpu.st(0)))));
                            _ = cpu.fpu.pop();
                        }, // FSTP
                        5 => cpu.fpu.control_word = cpu.memory.read16(addr), // FLDCW
                        7 => cpu.memory.write16(addr, cpu.fpu.control_word), // FNSTCW
                        else => {},
                    }
                }
            } else {
                const rm3: u3 = insn.op0_reg;
                switch (reg) {
                    0 => cpu.fpu.push(cpu.fpu.st(rm3)), // FLD ST(i)
                    1 => {
                        const t = cpu.fpu.st(0);
                        cpu.fpu.setSt(0, cpu.fpu.st(rm3));
                        cpu.fpu.setSt(rm3, t);
                    }, // FXCH
                    4 => switch (insn.op0_reg) {
                        0 => cpu.fpu.setSt(0, -cpu.fpu.st(0)),
                        1 => cpu.fpu.setSt(0, @abs(cpu.fpu.st(0))),
                        else => {},
                    }, // FCHS/FABS
                    5 => switch (insn.op0_reg) {
                        6 => cpu.fpu.push(0.0),
                        0 => cpu.fpu.push(1.0),
                        else => {},
                    }, // FLDZ/FLD1
                    else => {},
                }
            }
        },
        0xDA => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    const ival: f64 = @floatFromInt(@as(i32, @bitCast(cpu.memory.read32(addr))));
                    switch (reg) {
                        0 => cpu.fpu.setSt(0, cpu.fpu.st(0) + ival),
                        1 => cpu.fpu.setSt(0, cpu.fpu.st(0) * ival),
                        2, 3 => {
                            fpuCompare(cpu, cpu.fpu.st(0), ival);
                            if (reg == 3) _ = cpu.fpu.pop();
                        },
                        4 => cpu.fpu.setSt(0, cpu.fpu.st(0) - ival),
                        5 => cpu.fpu.setSt(0, ival - cpu.fpu.st(0)),
                        // Masked x87: division by zero yields +/-inf (ZE flag), not a skipped op.
                        6 => cpu.fpu.setSt(0, cpu.fpu.st(0) / ival),
                        7 => cpu.fpu.setSt(0, ival / cpu.fpu.st(0)),
                        else => {},
                    }
                }
            }
        },
        0xDB => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    switch (reg) {
                        0 => cpu.fpu.push(@floatFromInt(@as(i32, @bitCast(cpu.memory.read32(addr))))), // FILD m32
                        2 => cpu.memory.write32(addr, @bitCast(fistToInt(i32, cpu.fpu.control_word, cpu.fpu.st(0)))), // FIST m32
                        3 => {
                            cpu.memory.write32(addr, @bitCast(fistToInt(i32, cpu.fpu.control_word, cpu.fpu.st(0))));
                            _ = cpu.fpu.pop();
                        }, // FISTP
                        5 => { // FLD m80 (80-bit extended -> f64 stack)
                            const lo = cpu.memory.read32(addr);
                            const hi = cpu.memory.read32(addr +% 4);
                            const se = cpu.memory.read16(addr +% 8);
                            cpu.fpu.push(fpu.decodeExtended(lo, hi, se));
                        },
                        7 => { // FSTP m80
                            var lo: u32 = undefined;
                            var hi: u32 = undefined;
                            var se: u16 = undefined;
                            fpu.encodeExtended(cpu.fpu.st(0), &lo, &hi, &se);
                            cpu.memory.write32(addr, lo);
                            cpu.memory.write32(addr +% 4, hi);
                            cpu.memory.write16(addr +% 8, se);
                            _ = cpu.fpu.pop();
                        },
                        else => {},
                    }
                }
            } else {
                if (reg == 4 and insn.op0_reg == 3) cpu.fpu.init(); // FNINIT (DB E3)
            }
        },
        0xDC => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    const lo = cpu.memory.read32(addr);
                    const hi = cpu.memory.read32(addr +% 4);
                    const fval: f64 = @bitCast(@as(u64, hi) << 32 | lo);
                    fpuArithMemOp(cpu, reg, fval);
                }
            } else {
                const i: u3 = insn.op0_reg;
                switch (reg) {
                    0 => cpu.fpu.setSt(i, cpu.fpu.st(i) + cpu.fpu.st(0)),
                    1 => cpu.fpu.setSt(i, cpu.fpu.st(i) * cpu.fpu.st(0)),
                    4 => cpu.fpu.setSt(i, cpu.fpu.st(i) - cpu.fpu.st(0)),
                    5 => cpu.fpu.setSt(i, cpu.fpu.st(0) - cpu.fpu.st(i)),
                    // Masked x87: division by zero yields +/-inf (ZE flag), not a skipped op.
                    6 => cpu.fpu.setSt(i, cpu.fpu.st(i) / cpu.fpu.st(0)),
                    7 => cpu.fpu.setSt(i, cpu.fpu.st(0) / cpu.fpu.st(i)),
                    else => {},
                }
            }
        },
        0xDD => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    switch (reg) {
                        0 => {
                            const lo = cpu.memory.read32(addr);
                            const hi = cpu.memory.read32(addr +% 4);
                            cpu.fpu.push(@bitCast(@as(u64, hi) << 32 | lo));
                        }, // FLD m64
                        2 => {
                            const b: u64 = @bitCast(cpu.fpu.st(0));
                            cpu.memory.write32(addr, @truncate(b));
                            cpu.memory.write32(addr +% 4, @truncate(b >> 32));
                        }, // FST
                        3 => {
                            const b: u64 = @bitCast(cpu.fpu.st(0));
                            cpu.memory.write32(addr, @truncate(b));
                            cpu.memory.write32(addr +% 4, @truncate(b >> 32));
                            _ = cpu.fpu.pop();
                        }, // FSTP
                        7 => cpu.memory.write16(addr, cpu.fpu.getStatusWord()), // FNSTSW [mem]
                        else => {},
                    }
                }
            } else {
                const i: u3 = insn.op0_reg;
                switch (reg) {
                    0 => cpu.fpu.setSt(i, 0), // FFREE
                    2 => cpu.fpu.setSt(i, cpu.fpu.st(0)), // FST ST(i)
                    3 => {
                        cpu.fpu.setSt(i, cpu.fpu.st(0));
                        _ = cpu.fpu.pop();
                    }, // FSTP ST(i)
                    else => {},
                }
            }
        },
        0xDE => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    const ival: f64 = @floatFromInt(@as(i16, @bitCast(cpu.memory.read16(addr))));
                    switch (reg) {
                        0 => cpu.fpu.setSt(0, cpu.fpu.st(0) + ival),
                        1 => cpu.fpu.setSt(0, cpu.fpu.st(0) * ival),
                        4 => cpu.fpu.setSt(0, cpu.fpu.st(0) - ival),
                        5 => cpu.fpu.setSt(0, ival - cpu.fpu.st(0)),
                        // Masked x87: division by zero yields +/-inf (ZE flag), not a skipped op.
                        6 => cpu.fpu.setSt(0, cpu.fpu.st(0) / ival),
                        7 => cpu.fpu.setSt(0, ival / cpu.fpu.st(0)),
                        else => {},
                    }
                }
            } else {
                const i: u3 = insn.op0_reg;
                switch (reg) {
                    0 => {
                        cpu.fpu.setSt(i, cpu.fpu.st(i) + cpu.fpu.st(0));
                        _ = cpu.fpu.pop();
                    },
                    1 => {
                        cpu.fpu.setSt(i, cpu.fpu.st(i) * cpu.fpu.st(0));
                        _ = cpu.fpu.pop();
                    },
                    4 => {
                        // DE /4 = FSUBRP ST(i), ST(0): ST(i) <- ST(0) - ST(i)
                        cpu.fpu.setSt(i, cpu.fpu.st(0) - cpu.fpu.st(i));
                        _ = cpu.fpu.pop();
                    },
                    5 => {
                        // DE /5 = FSUBP ST(i), ST(0): ST(i) <- ST(i) - ST(0)
                        cpu.fpu.setSt(i, cpu.fpu.st(i) - cpu.fpu.st(0));
                        _ = cpu.fpu.pop();
                    },
                    6 => {
                        // DE /6 = FDIVRP ST(i), ST(0): ST(i) <- ST(0) / ST(i)
                        cpu.fpu.setSt(i, cpu.fpu.st(0) / cpu.fpu.st(i));
                        _ = cpu.fpu.pop();
                    },
                    7 => {
                        // DE /7 = FDIVP ST(i), ST(0): ST(i) <- ST(i) / ST(0)
                        cpu.fpu.setSt(i, cpu.fpu.st(i) / cpu.fpu.st(0));
                        _ = cpu.fpu.pop();
                    },
                    else => {},
                }
            }
        },
        0xDF => {
            if (is_mem) {
                if (mem_addr) |addr| {
                    switch (reg) {
                        0 => cpu.fpu.push(@floatFromInt(@as(i16, @bitCast(cpu.memory.read16(addr))))), // FILD m16
                        2 => cpu.memory.write16(addr, @bitCast(fistToInt(i16, cpu.fpu.control_word, cpu.fpu.st(0)))), // FIST m16
                        3 => {
                            cpu.memory.write16(addr, @bitCast(fistToInt(i16, cpu.fpu.control_word, cpu.fpu.st(0))));
                            _ = cpu.fpu.pop();
                        }, // FISTP
                        5 => { // FILD m64
                            const lo = cpu.memory.read32(addr);
                            const hi = cpu.memory.read32(addr +% 4);
                            cpu.fpu.push(@floatFromInt(@as(i64, @bitCast(@as(u64, hi) << 32 | lo))));
                        },
                        7 => { // FISTP m64
                            const bits: u64 = @bitCast(fistToInt(i64, cpu.fpu.control_word, cpu.fpu.st(0)));
                            cpu.memory.write32(addr, @truncate(bits));
                            cpu.memory.write32(addr +% 4, @truncate(bits >> 32));
                            _ = cpu.fpu.pop();
                        },
                        else => {},
                    }
                }
            } else {
                if (reg == 4 and insn.op0_reg == 0) { // FNSTSW AX (DF E0)
                    cpu.eax = (cpu.eax & 0xFFFF0000) | cpu.fpu.getStatusWord();
                }
            }
        },
        else => {},
    }
}

/// FIST/FISTP conversion: honors the rounding-control field, then applies
/// the same NaN/out-of-range integer-indefinite rule as real hardware.
pub fn fistToInt(comptime T: type, control_word: u16, val: f64) T {
    const rc: u2 = @truncate(control_word >> 10);
    return fpu.safeFloatToInt(T, fpu.roundPerRc(rc, val));
}

/// Helper: set x87 condition codes for comparison (C3,C0).
fn fpuCompare(cpu: anytype, a: f64, b: f64) void {
    cpu.fpu.status_word &= 0xB8FF; // clear C3,C2,C0
    if (a != a or b != b) {
        // NaN: set C3, C2, C0 (unordered)
        cpu.fpu.status_word |= 0x4500;
    } else if (a < b) {
        cpu.fpu.status_word |= 0x0100; // C0
    } else if (a == b) {
        cpu.fpu.status_word |= 0x4000; // C3
    }
    // else: a > b — all clear
}

/// FADD/FSUB/FMUL/FDIV memory forms (opcodes D8/DC): apply `op` to ST(0)
/// according to the instruction's reg field.
fn fpuArithMemOp(cpu: anytype, reg: u8, op: f64) void {
    switch (reg) {
        0 => cpu.fpu.setSt(0, cpu.fpu.st(0) + op),
        1 => cpu.fpu.setSt(0, cpu.fpu.st(0) * op),
        2, 3 => {
            fpuCompare(cpu, cpu.fpu.st(0), op);
            if (reg == 3) _ = cpu.fpu.pop();
        },
        4 => cpu.fpu.setSt(0, cpu.fpu.st(0) - op),
        5 => cpu.fpu.setSt(0, op - cpu.fpu.st(0)),
        // Masked x87: division by zero yields +/-inf (ZE flag), not a skipped op.
        6 => cpu.fpu.setSt(0, cpu.fpu.st(0) / op),
        7 => cpu.fpu.setSt(0, op / cpu.fpu.st(0)),
        else => {},
    }
}

/// Apply a relative jump to EIP from the instruction's rel operand.
inline fn applyRel(cpu: *Cpu, insn: *const Instruction) void {
    if (insn.op0_kind == .rel) {
        cpu.eip = cpu.eip +% insn.imm;
    }
}

/// Dispatch and execute a single decoded instruction.
fn executeInsn(cpu: *Cpu, insn: *const Instruction, eip: u32) void {
    @setEvalBranchQuota(10_000);
    switch (insn.opcode) {
        // NOP
        0x90 => {},

        0xF4 => cpu.halted = true,

        0xCC => {},

        0xCD => {
            if (insn.imm == 0xFE) {
                // Thunk trap — dispatch to Win32 stub
                thunks.dispatch(cpu);
            } else {
                log.warn("x86: INT 0x{X} at 0x{X}, eax={X} ebx={X} ecx={X} edx={X} esi={X} edi={X} ebp={X} esp={X}", .{ insn.imm, eip, cpu.eax, cpu.ebx, cpu.ecx, cpu.edx, cpu.esi, cpu.edi, cpu.ebp, cpu.esp });
            }
        },

        // --- MOV reg, imm (B0-B7 byte, B8-BF dword) ---
        0xB0...0xB7 => {
            const reg: u3 = @truncate(insn.opcode);
            cpu.setReg8(reg, @truncate(insn.imm));
        },
        0xB8...0xBF => {
            const reg: u3 = @truncate(insn.opcode);
            if (insn.op_size == .word) {
                cpu.setReg16(reg, @truncate(insn.imm));
            } else {
                cpu.setReg(@fromBackingInt(@intCast(reg)), insn.imm);
            }
        },

        // --- PUSH reg (50-57) ---
        0x50...0x57 => {
            const reg: u3 = @truncate(insn.opcode);
            if (insn.op_size == .word) {
                cpu.push16(cpu.getReg16(reg));
            } else {
                cpu.push32(cpu.getReg(@fromBackingInt(@intCast(reg))));
            }
        },
        // --- POP reg (58-5F) ---
        0x58...0x5F => {
            const reg: u3 = @truncate(insn.opcode);
            if (insn.op_size == .word) {
                cpu.setReg16(reg, cpu.pop16());
            } else {
                cpu.setReg(@fromBackingInt(@intCast(reg)), cpu.pop32());
            }
        },

        // POP r/m (0x8F /0) — e.g. POP DWORD PTR FS:[0] for SEH epilogue.
        // A 66-prefixed form pops 16 bits (still adding 4 to ESP in 32-bit
        // mode with a 32-bit stack address size).
        0x8F => {
            if (insn.op_size == .word) {
                const val = cpu.pop16();
                writeOperand(cpu, insn, 0, val);
            } else {
                const val = cpu.pop32();
                writeOperand(cpu, insn, 0, val);
            }
        },

        // PUSH imm32/16 (0x68) and PUSH imm8 sign-extended (0x6A)
        0x68 => {
            if (insn.op_size == .word) {
                cpu.push16(@truncate(insn.imm));
            } else {
                cpu.push32(insn.imm);
            }
        },
        0x6A => cpu.push32(insn.imm),

        // --- ALU r/m, reg (direction bit 1 = reg is dest) ---
        // ADD (00-05), OR (08-0D), ADC (10-15), SBB (18-1D),
        // AND (20-25), SUB (28-2D), XOR (30-35), CMP (38-3D)
        0x00...0x05,
        0x08...0x0D,
        0x10...0x15,
        0x18...0x1D,
        0x20...0x25,
        0x28...0x2D,
        0x30...0x35,
        0x38...0x3D,
        => {
            execAlu(cpu, insn);
        },

        // --- INC reg (40-47) ---
        0x40...0x47 => {
            const reg: cpu_mod.RegIndex = @fromBackingInt(@intCast(@as(u3, @truncate(insn.opcode))));
            if (insn.op_size == .word) {
                // INC r16: only the low half changes; CF is preserved.
                const val: u32 = cpu.getReg16(@backingInt(reg));
                const result = (val +% 1) & 0xFFFF;
                cpu.setReg16(@backingInt(reg), @truncate(result));
                cpu.flags.update(.inc, .word, result, val, 1);
            } else {
                const val = cpu.getReg(reg);
                const result = val +% 1;
                cpu.setReg(reg, result);
                cpu.flags.update(.inc, .dword, result, val, 1);
            }
        },
        // --- DEC reg (48-4F) ---
        0x48...0x4F => {
            const reg: cpu_mod.RegIndex = @fromBackingInt(@intCast(@as(u3, @truncate(insn.opcode))));
            if (insn.op_size == .word) {
                const val: u32 = cpu.getReg16(@backingInt(reg));
                const result = (val -% 1) & 0xFFFF;
                cpu.setReg16(@backingInt(reg), @truncate(result));
                cpu.flags.update(.dec, .word, result, val, 1);
            } else {
                const val = cpu.getReg(reg);
                const result = val -% 1;
                cpu.setReg(reg, result);
                cpu.flags.update(.dec, .dword, result, val, 1);
            }
        },

        // --- Group 1: ALU r/m, imm (80, 81, 83) ---
        0x80, 0x81, 0x83 => {
            execGroup1(cpu, insn);
        },

        // TEST r/m, reg (84=8bit, 85=32bit)
        0x84, 0x85 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            const result = a & b;
            cpu.flags.update(.logic, insn.op_size, result, a, b);
        },

        // XCHG r/m, reg (86=8bit, 87=32bit)
        0x86 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            writeOperand8(cpu, insn, 0, @truncate(b));
            writeOperand8(cpu, insn, 1, @truncate(a));
        },
        0x87 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            writeOperand(cpu, insn, 0, b);
            writeOperand(cpu, insn, 1, a);
        },

        // --- MOV r/m, reg and reg, r/m (88-8B) ---
        // Decoder resolves operand direction; executor always writes operand 0.
        0x88, 0x8A => writeOperand8(cpu, insn, 0, @truncate(readOperand(cpu, insn, 1))),
        0x89, 0x8B => writeOperand(cpu, insn, 0, readOperand(cpu, insn, 1)),

        // MOV r/m16, Sreg (8C)
        0x8C => {
            if (insn.has_modrm) {
                const sreg_val: ?u32 = switch (@as(Segment, @fromBackingInt(@intCast(insn.modrm_reg)))) {
                    .es => cpu.es,
                    .cs => cpu.cs,
                    .ss => cpu.ss,
                    .ds => cpu.ds,
                    .fs => cpu.fs,
                    .gs => cpu.gs,
                    .invalid6, .invalid7 => null, // no segment register 6/7 exists
                };
                if (sreg_val) |v| writeOperand(cpu, insn, 0, v);
            }
        },

        // LEA reg, [mem]
        0x8D => {
            if (insn.op1_kind == .mem) {
                const addr = cpu.effectiveAddress(insn);
                if (insn.op_size == .word) {
                    cpu.setReg16(insn.modrm_reg, @truncate(addr));
                } else {
                    cpu.setReg(@fromBackingInt(@intCast(insn.modrm_reg)), addr);
                }
            }
        },

        // MOV Sreg, r/m16 (8E)
        0x8E => {
            if (insn.has_modrm) {
                const val: u16 = @truncate(readOperand(cpu, insn, 1));
                switch (@as(Segment, @fromBackingInt(@intCast(insn.modrm_reg)))) {
                    .es => cpu.es = val,
                    .cs => cpu.cs = val,
                    .ss => cpu.ss = val,
                    .ds => cpu.ds = val,
                    .fs => cpu.fs = val,
                    .gs => cpu.gs = val,
                    .invalid6, .invalid7 => {}, // no segment register 6/7 exists
                }
            }
        },

        // XCHG AX/EAX, reg (91-97)
        0x91...0x97 => {
            const reg: cpu_mod.RegIndex = @fromBackingInt(@intCast(@as(u3, @truncate(insn.opcode))));
            if (insn.op_size == .word) {
                const tmp = cpu.getReg16(0);
                cpu.setReg16(0, cpu.getReg16(@backingInt(reg)));
                cpu.setReg16(@backingInt(reg), tmp);
            } else {
                const tmp = cpu.eax;
                cpu.eax = cpu.getReg(reg);
                cpu.setReg(reg, tmp);
            }
        },

        // CBW/CWDE (98)
        0x98 => {
            if (insn.op_size == .word) {
                // CBW: sign-extend AL into AX
                cpu.setReg16(0, cpu_mod.signExtend8to16(cpu.getReg8(0)));
            } else {
                // CWDE: sign-extend AX into EAX
                cpu.eax = cpu_mod.signExtend16to32(@truncate(cpu.eax));
            }
        },
        // CDQ (99)
        0x99 => {
            if (insn.op_size == .word) {
                // CWD: sign-extend AX into DX:AX, leaving the upper half of
                // EDX alone as hardware does.
                const ext: u32 = if ((cpu.eax & 0x8000) != 0) 0xFFFF else 0;
                cpu.edx = (cpu.edx & 0xFFFF0000) | ext;
            } else {
                // CDQ: sign-extend EAX into EDX:EAX
                cpu.edx = if ((cpu.eax & 0x80000000) != 0) 0xFFFFFFFF else 0;
            }
        },

        // PUSHFD (9C) — a 66 prefix pushes only the low 16 bits (flags).
        0x9C => {
            if (insn.op_size == .word) {
                cpu.push16(@truncate(cpu.flags.toEflags()));
            } else {
                cpu.push32(cpu.flags.toEflags());
            }
        },
        // POPFD (9D)
        0x9D => {
            if (insn.op_size == .word) {
                const lo: u32 = cpu.pop16();
                cpu.flags.fromEflags(lo);
            } else {
                cpu.flags.fromEflags(cpu.pop32());
            }
        },

        // SAHF (9E) — loads SF, ZF, AF, PF, CF from AH
        0x9E => {
            var ef = cpu.flags.toEflags();
            const ah: u32 = cpu.getReg8(4); // AH
            ef = (ef & 0xFFFFFF00) | (ah & 0xD5) | 0x02;
            cpu.flags.fromEflags(ef);
        },
        // LAHF (9F) — loads AH from flags
        0x9F => cpu.setReg8(4, @truncate(cpu.flags.toEflags())),

        // MOV AL/EAX, moffs (A0-A1) and moffs, AL/EAX (A2-A3)
        0xA0 => {
            const addr = readMemAddr(cpu, insn, 0);
            cpu.setReg8(0, cpu.memory.read8(addr));
        },
        0xA1 => {
            const addr = readMemAddr(cpu, insn, 0);
            if (insn.op_size == .word) {
                cpu.setReg16(0, cpu.memory.read16(addr));
            } else {
                cpu.eax = cpu.memory.read32(addr);
            }
        },
        0xA2 => {
            const addr = readMemAddr(cpu, insn, 1);
            cpu.memory.write8(addr, cpu.getReg8(0));
        },
        0xA3 => {
            const addr = readMemAddr(cpu, insn, 1);
            if (insn.op_size == .word) {
                cpu.memory.write16(addr, cpu.getReg16(0));
            } else {
                cpu.memory.write32(addr, cpu.eax);
            }
        },

        // TEST AL, imm8 (A8) / TEST EAX, imm32 (A9)
        0xA8 => {
            const result = cpu.getReg8(0) & @as(u8, @truncate(insn.imm));
            cpu.flags.update(.logic, .byte, result, 0, 0);
        },
        0xA9 => {
            const result = cpu.eax & insn.imm;
            cpu.flags.update(.logic, insn.op_size, result, 0, 0);
        },

        // String ops (A4-AF) — basic single-step implementation
        0xA4 => execMovs(cpu, insn, 1),
        0xA5 => execMovs(cpu, insn, stringElemSize(insn)),
        0xAA => execStosb(cpu, insn),
        0xAB => execStosd(cpu, insn),
        0xAC => { // LODSB
            cpu.setReg8(0, cpu.memory.read8(cpu.esi));
            if (cpu.flags.getDF()) cpu.esi -%= 1 else cpu.esi +%= 1;
        },
        0xAD => { // LODSW/LODSD
            if (insn.op_size == .word) {
                cpu.setReg16(0, cpu.memory.read16(cpu.esi));
                if (cpu.flags.getDF()) cpu.esi -%= 2 else cpu.esi +%= 2;
            } else {
                cpu.eax = cpu.memory.read32(cpu.esi);
                if (cpu.flags.getDF()) cpu.esi -%= 4 else cpu.esi +%= 4;
            }
        },
        0xA6, 0xA7 => { // CMPSB/CMPSW/CMPSD
            const sz: u32 = if (insn.opcode == 0xA6) 1 else stringElemSize(insn);
            const os: OpSize = stringOpSize(sz);
            const df = cpu.flags.getDF();
            if (insn.rep or insn.repne) {
                // Bulk path for forward REPZ CMPSB using SIMD-accelerated indexOfDiff.
                if (sz == 1 and !df and insn.rep and !insn.repne and cpu.ecx > 0 and
                    cpu.memory.readRangeInBounds(cpu.esi, cpu.ecx) and
                    cpu.memory.readRangeInBounds(cpu.edi, cpu.ecx))
                {
                    const n: usize = cpu.ecx;
                    const a_slice = cpu.memory.range(cpu.esi, n);
                    const b_slice = cpu.memory.range(cpu.edi, n);
                    if (std.mem.findDiff(u8, a_slice, b_slice)) |pos| {
                        const a: u32 = a_slice[pos];
                        const b: u32 = b_slice[pos];
                        const step_cnt: u32 = @intCast(pos + 1);
                        cpu.esi +%= step_cnt;
                        cpu.edi +%= step_cnt;
                        cpu.ecx -= step_cnt;
                        cpu.flags.update(.sub, .byte, a -% b, a, b);
                    } else {
                        const last: u32 = a_slice[n - 1];
                        cpu.esi +%= cpu.ecx;
                        cpu.edi +%= cpu.ecx;
                        cpu.ecx = 0;
                        cpu.flags.update(.sub, .byte, 0, last, last);
                    }
                    return;
                }
                // REPZ CMPS: loop while ECX > 0 AND ZF=1 (bytes equal)
                // REPNZ CMPS: loop while ECX > 0 AND ZF=0 (bytes not equal)
                const stop_on_zf = insn.repne; // REPNZ stops when ZF=1
                while (cpu.ecx > 0) {
                    const a = readStringElem(cpu, cpu.esi, sz);
                    const b = readStringElem(cpu, cpu.edi, sz);
                    cpu.flags.update(.sub, os, a -% b, a, b);
                    cpu.ecx -= 1;
                    if (df) {
                        cpu.esi -%= sz;
                        cpu.edi -%= sz;
                    } else {
                        cpu.esi +%= sz;
                        cpu.edi +%= sz;
                    }
                    const zf = cpu.flags.getZF();
                    if (stop_on_zf and zf) break; // REPNZ: stop when equal
                    if (!stop_on_zf and !zf) break; // REPZ: stop when not equal
                }
            } else {
                const a = readStringElem(cpu, cpu.esi, sz);
                const b = readStringElem(cpu, cpu.edi, sz);
                cpu.flags.update(.sub, os, a -% b, a, b);
                if (df) {
                    cpu.esi -%= sz;
                    cpu.edi -%= sz;
                } else {
                    cpu.esi +%= sz;
                    cpu.edi +%= sz;
                }
            }
        },
        0xAE, 0xAF => { // SCASB / SCASD
            const sz: u32 = if (insn.opcode == 0xAE) 1 else stringElemSize(insn);
            const os: OpSize = stringOpSize(sz);
            const df = cpu.flags.getDF();
            if (insn.rep or insn.repne) {
                // Bulk path for forward REPNZ SCASB (strlen/memchr) via SIMD indexOfScalar.
                if (sz == 1 and !df and insn.repne and cpu.ecx > 0 and
                    cpu.memory.readRangeInBounds(cpu.edi, cpu.ecx))
                {
                    const al = cpu.getReg8(0);
                    const n: usize = cpu.ecx;
                    const slice = cpu.memory.range(cpu.edi, n);
                    if (std.mem.findScalar(u8, slice, al)) |pos| {
                        const step_cnt: u32 = @intCast(pos + 1);
                        cpu.edi +%= step_cnt;
                        cpu.ecx -= step_cnt;
                        cpu.flags.update(.sub, .byte, 0, al, al);
                    } else {
                        const last: u32 = slice[n - 1];
                        cpu.edi +%= cpu.ecx;
                        cpu.ecx = 0;
                        cpu.flags.update(.sub, .byte, @as(u32, al) -% last, al, last);
                    }
                    return;
                }
                // REPNZ SCAS: scan until AL/EAX matches [EDI] or ECX=0
                // REPZ SCAS: scan until AL/EAX differs from [EDI] or ECX=0
                const stop_on_zf = insn.repne; // REPNZ stops when ZF=1
                while (cpu.ecx > 0) {
                    const a = readAccumulator(cpu, sz);
                    const b = readStringElem(cpu, cpu.edi, sz);
                    cpu.flags.update(.sub, os, a -% b, a, b);
                    cpu.ecx -= 1;
                    if (df) cpu.edi -%= sz else cpu.edi +%= sz;
                    const zf = cpu.flags.getZF();
                    if (stop_on_zf and zf) break; // REPNZ: found match
                    if (!stop_on_zf and !zf) break; // REPZ: found mismatch
                }
            } else {
                const a = readAccumulator(cpu, sz);
                const b = readStringElem(cpu, cpu.edi, sz);
                cpu.flags.update(.sub, os, a -% b, a, b);
                if (df) cpu.edi -%= sz else cpu.edi +%= sz;
            }
        },

        // RET (C3)
        0xC3 => cpu.eip = cpu.pop32(),
        // RET imm16 (C2)
        0xC2 => {
            cpu.eip = cpu.pop32();
            cpu.esp +%= insn.imm;
        },

        // MOV r/m8, imm8 (C6 /0)
        0xC6 => writeOperandSized(cpu, insn, 0, insn.imm, .byte),
        // MOV r/m32, imm32 (C7 /0)
        0xC7 => writeOperandSized(cpu, insn, 0, insn.imm, insn.op_size),

        // LEAVE (C9)
        0xC9 => {
            cpu.esp = cpu.ebp;
            cpu.ebp = cpu.pop32();
        },

        // Shift/Rotate Group 2 (C0,C1,D0-D3)
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => execShift(cpu, insn),

        // CALL rel32 (E8)
        0xE8 => {
            cpu.push32(cpu.eip);
            applyRel(cpu, insn);
        },

        // JMP rel32 (E9) / JMP rel8 (EB)
        0xE9, 0xEB => applyRel(cpu, insn),

        // Jcc short (70-7F)
        0x70...0x7F => {
            const cc: u4 = @truncate(insn.opcode);
            if (cpu.flags.evaluateCC(cc)) applyRel(cpu, insn);
        },

        // LOOP/LOOPcc/JECXZ (E0-E3)
        0xE0 => { // LOOPNE
            cpu.ecx -%= 1;
            if (cpu.ecx != 0 and !cpu.flags.getZF()) applyRel(cpu, insn);
        },
        0xE1 => { // LOOPE
            cpu.ecx -%= 1;
            if (cpu.ecx != 0 and cpu.flags.getZF()) applyRel(cpu, insn);
        },
        0xE2 => { // LOOP
            cpu.ecx -%= 1;
            if (cpu.ecx != 0) applyRel(cpu, insn);
        },
        0xE3 => { // JECXZ
            if (cpu.ecx == 0) applyRel(cpu, insn);
        },

        // Group 3: F6 (8-bit), F7 (32-bit)
        0xF6, 0xF7 => execGroup3(cpu, insn),

        // Group 5: FF
        0xFF => execGroup5(cpu, insn, eip),
        // Group 4: FE (INC/DEC r/m8)
        0xFE => {
            if (insn.has_modrm) {
                const val = readOperand(cpu, insn, 0);
                if (insn.modrm_reg == 0) { // INC
                    const result = val +% 1;
                    writeOperand8(cpu, insn, 0, @truncate(result));
                    cpu.flags.update(.inc, .byte, result, val, 1);
                } else if (insn.modrm_reg == 1) { // DEC
                    const result = val -% 1;
                    writeOperand8(cpu, insn, 0, @truncate(result));
                    cpu.flags.update(.dec, .byte, result, val, 1);
                }
            }
        },

        // CLC, STC, CLI, STI, CLD, STD
        0xF8 => cpu.flags.clearFlag(flags_mod.FLAG_CF),
        0xF9 => cpu.flags.setFlag(flags_mod.FLAG_CF),
        0xFA => cpu.flags.clearFlag(flags_mod.FLAG_IF),
        0xFB => cpu.flags.setFlag(flags_mod.FLAG_IF),
        0xFC => cpu.flags.clearFlag(flags_mod.FLAG_DF),
        0xFD => cpu.flags.setFlag(flags_mod.FLAG_DF),

        // --- Two-byte opcodes (0x0Fxx) ---

        // Jcc near (0F 80 - 0F 8F)
        0x0F80...0x0F8F => {
            const cc: u4 = @truncate(insn.opcode);
            if (cpu.flags.evaluateCC(cc)) applyRel(cpu, insn);
        },

        // SETcc (0F 90-9F)
        0x0F90...0x0F9F => {
            const cc: u4 = @truncate(insn.opcode);
            const val: u8 = if (cpu.flags.evaluateCC(cc)) 1 else 0;
            writeOperand8(cpu, insn, 0, val);
        },

        // MOVZX r, r/m8 (0F B6) — the 66 prefix narrows the destination to r16.
        0x0FB6 => {
            const val: u32 = readOperandSized(cpu, insn, 1, .byte) & 0xFF;
            writeRegDest(cpu, insn, val);
        },
        // MOVZX r, r/m16 (0F B7)
        0x0FB7 => {
            const val: u32 = readOperandSized(cpu, insn, 1, .word) & 0xFFFF;
            writeRegDest(cpu, insn, val);
        },
        // MOVSX r, r/m8 (0F BE) — a byte source sign-extends through the
        // destination width, so 66 0F BE gives a 16-bit sign extension.
        0x0FBE => {
            const val: u8 = @truncate(readOperandSized(cpu, insn, 1, .byte));
            writeRegDest(cpu, insn, if (insn.operand_size_override)
                @as(u32, cpu_mod.signExtend8to16(val))
            else
                cpu_mod.signExtend8to32(val));
        },
        // MOVSX r, r/m16 (0F BF)
        0x0FBF => {
            const val: u16 = @truncate(readOperandSized(cpu, insn, 1, .word));
            writeRegDest(cpu, insn, if (insn.operand_size_override)
                @as(u32, val)
            else
                cpu_mod.signExtend16to32(val));
        },

        0x0FAF => {
            // IMUL r, r/m: a word operand is 16-bit signed arithmetic whose
            // low 16 bits merge back into the destination register.
            const a: i64 = if (insn.operand_size_override)
                @as(i64, @as(i16, @bitCast(@as(u16, @truncate(cpu.getReg16(insn.op0_reg))))))
            else
                @as(i64, @as(i32, @bitCast(cpu.getReg(@fromBackingInt(@intCast(insn.op0_reg))))));
            const b: i64 = if (insn.operand_size_override)
                @as(i64, @as(i16, @bitCast(@as(u16, @truncate(readOperandSized(cpu, insn, 1, .word))))))
            else
                @as(i64, @as(i32, @bitCast(readOperand(cpu, insn, 1))));
            const result: i64 = a * b;
            const r32: u32 = @truncate(@as(u64, @bitCast(result)));
            writeRegDest(cpu, insn, r32);
            if (insn.operand_size_override) {
                const sext: i64 = @as(i64, @as(i16, @bitCast(@as(u16, @truncate(r32)))));
                setMulOverflow(cpu, result != sext);
            } else {
                setMulOverflow(cpu, result != @as(i64, @as(i32, @bitCast(r32))));
            }
        },

        // CMOVcc (0F 40-4F)
        0x0F40...0x0F4F => {
            const cc: u4 = @truncate(insn.opcode);
            if (cpu.flags.evaluateCC(cc)) {
                const val = readOperand(cpu, insn, 1);
                writeRegDest(cpu, insn, val);
            }
        },

        // RDTSC (0F 31) — read timestamp counter
        0x0F31 => {
            // A real TSC is monotonic; guests diff consecutive readings, so
            // feed the monotonic clock instead of the steppable wall clock.
            const tsc: u64 = @intCast(@as(i128, runtime.monoNanoTimestamp()));
            cpu.eax = @truncate(tsc);
            cpu.edx = @truncate(tsc >> 32);
        },

        // PUSH FS (0F A0) / POP FS (0F A1)
        0x0FA0 => cpu.push32(cpu.fs),
        0x0FA1 => cpu.fs = @truncate(cpu.pop32()),
        // CPUID (0F A2)
        0x0FA2 => {
            const leaf = cpu.eax;
            switch (leaf) {
                0 => {
                    // Max basic CPUID leaf + vendor "GenuineIntel"
                    cpu.eax = 2; // max supported leaf
                    cpu.ebx = 0x756E6547; // "Genu"
                    cpu.edx = 0x49656E69; // "ineI"
                    cpu.ecx = 0x6C65746E; // "ntel"
                },
                1 => {
                    // Processor info: Family 6, Model 3, Stepping 3 (Pentium II-ish)
                    cpu.eax = 0x00000633;
                    cpu.ebx = 0x00010800; // CLFLUSH=8, LogicalProcessors=1
                    cpu.ecx = 0; // no SSE3/etc
                    // Feature flags: FPU, TSC, MSR, CX8, SEP, CMOV, MMX, FXSR, SSE, SSE2
                    cpu.edx = (1 << 0) | // FPU
                        (1 << 4) | // TSC
                        (1 << 5) | // MSR
                        (1 << 8) | // CX8
                        (1 << 11) | // SEP
                        (1 << 15) | // CMOV
                        (1 << 23) | // MMX
                        (1 << 24) | // FXSR
                        (1 << 25) | // SSE
                        (1 << 26); // SSE2
                },
                2 => {
                    // Cache descriptors - minimal
                    cpu.eax = 0x00000001; // 1 call needed
                    cpu.ebx = 0;
                    cpu.ecx = 0;
                    cpu.edx = 0;
                },
                0x80000000 => {
                    // Max extended CPUID leaf
                    cpu.eax = 0x80000004;
                    cpu.ebx = 0;
                    cpu.ecx = 0;
                    cpu.edx = 0;
                },
                0x80000001 => {
                    cpu.eax = 0;
                    cpu.ebx = 0;
                    cpu.ecx = 0;
                    cpu.edx = 0;
                },
                // Processor brand string "Intel Pentium II"
                0x80000002 => {
                    cpu.eax = 0x65746E49; // "Inte"
                    cpu.ebx = 0x6E65206C; // "l en"
                    cpu.ecx = 0x756C6174; // "talu"
                    cpu.edx = 0x4950206D; // "m PI"
                },
                0x80000003 => {
                    cpu.eax = 0x00000000;
                    cpu.ebx = 0x00000000;
                    cpu.ecx = 0x00000000;
                    cpu.edx = 0x00000000;
                },
                0x80000004 => {
                    cpu.eax = 0x00000000;
                    cpu.ebx = 0x00000000;
                    cpu.ecx = 0x00000000;
                    cpu.edx = 0x00000000;
                },
                else => {
                    // Unknown leaf — return zeros
                    cpu.eax = 0;
                    cpu.ebx = 0;
                    cpu.ecx = 0;
                    cpu.edx = 0;
                },
            }
        },
        0x0FA8 => cpu.push32(cpu.gs),
        0x0FA9 => cpu.gs = @truncate(cpu.pop32()),

        // BSF (0F BC)
        0x0FBC => {
            const val = readOperand(cpu, insn, 1);
            if (val == 0) {
                cpu.flags.update(.logic, .dword, 0, 0, 0); // sets ZF
            } else {
                const bit: u32 = @ctz(val);
                writeRegDest(cpu, insn, bit);
                cpu.flags.update(.logic, .dword, 1, 0, 0); // clears ZF
            }
        },
        // BSR (0F BD)
        0x0FBD => {
            const val = readOperand(cpu, insn, 1);
            if (val == 0) {
                cpu.flags.update(.logic, .dword, 0, 0, 0);
            } else {
                const bit: u32 = 31 - @as(u32, @clz(val));
                writeRegDest(cpu, insn, bit);
                cpu.flags.update(.logic, .dword, 1, 0, 0);
            }
        },

        // BT/BTS/BTR/BTC (0F A3/AB/B3/BB)
        0x0FA3, 0x0FAB, 0x0FB3, 0x0FBB => {
            if (insn.op0_kind == .mem) {
                // If base is memory and index is a register, indexing spans arbitrary bytes!
                const orig_addr = cpu.effectiveAddress(insn);
                const bit_index_raw = readOperand(cpu, insn, 1);
                // Index is a signed offset for memory bit ops
                const bit_index: i32 = if (insn.op_size == .word)
                    @as(i32, @bitCast(cpu_mod.signExtend16to32(@truncate(bit_index_raw))))
                else
                    @as(i32, @bitCast(bit_index_raw));

                const byte_offset: i32 = @divFloor(bit_index, 8);
                const bit_in_byte: u3 = @intCast(@mod(bit_index, 8));

                const target_addr = orig_addr +% @as(u32, @bitCast(byte_offset));
                const val = cpu.memory.read8(target_addr);

                var ef = cpu.flags.toEflags();
                if ((val >> bit_in_byte) & 1 != 0) ef |= flags_mod.FLAG_CF else ef &= ~flags_mod.FLAG_CF;
                cpu.flags.fromEflags(ef);

                const new_val: u8 = switch (insn.opcode) {
                    0x0FA3 => val,
                    0x0FAB => val | (@as(u8, 1) << bit_in_byte),
                    0x0FB3 => val & ~(@as(u8, 1) << bit_in_byte),
                    0x0FBB => val ^ (@as(u8, 1) << bit_in_byte),
                    else => unreachable,
                };
                if (insn.opcode != 0x0FA3) cpu.memory.write8(target_addr, new_val);
            } else {
                const val = readOperand(cpu, insn, 0);
                const raw_bit = readOperand(cpu, insn, 1);
                // For register base, index is wrapped to operand size
                const bit: u5 = if (insn.op_size == .word) @truncate(raw_bit & 15) else @truncate(raw_bit);
                var ef = cpu.flags.toEflags();
                if ((val >> bit) & 1 != 0) ef |= flags_mod.FLAG_CF else ef &= ~flags_mod.FLAG_CF;
                cpu.flags.fromEflags(ef);

                const new_val: u32 = switch (insn.opcode) {
                    0x0FA3 => val, // BT — test only
                    0x0FAB => val | (@as(u32, 1) << bit), // BTS
                    0x0FB3 => val & ~(@as(u32, 1) << bit), // BTR
                    0x0FBB => val ^ (@as(u32, 1) << bit), // BTC
                    else => unreachable,
                };
                if (insn.opcode != 0x0FA3) writeOperand(cpu, insn, 0, new_val);
            }
        },

        // BSWAP (0F C8-CF) — word forms byte-swap only the low 16 bits.
        0x0FC8...0x0FCF => {
            const reg: cpu_mod.RegIndex = @fromBackingInt(@intCast(@as(u3, @truncate(insn.opcode))));
            if (insn.op_size == .word) {
                const val: u16 = cpu.getReg16(@backingInt(reg));
                cpu.setReg16(@backingInt(reg), @byteSwap(val));
            } else {
                const val = cpu.getReg(reg);
                cpu.setReg(reg, @byteSwap(val));
            }
        },

        // SHLD imm8 (0F A4) / SHLD CL (0F A5)
        0x0FA4, 0x0FA5 => {
            const dst = readOperand(cpu, insn, 0);
            const src = readOperand(cpu, insn, 1);
            const count: u5 = if (insn.opcode == 0x0FA4) @truncate(insn.imm) else @truncate(cpu.ecx);
            if (count != 0) {
                if (insn.op_size == .word) {
                    // A 16-bit form counts in 0 to 15 and shifts a pair of
                    // 16-bit values, not of 32-bit ones.
                    const n: u4 = @truncate(count & 15);
                    if (n != 0) {
                        const d16: u32 = dst & 0xFFFF;
                        const s16: u32 = src & 0xFFFF;
                        const result: u32 = ((d16 << n) | (s16 >> @as(u5, 16 - @as(u5, n)))) & 0xFFFF;
                        writeOperand(cpu, insn, 0, result);
                        // CF is the last bit of the destination to leave.
                        const cf = ((d16 >> @as(u5, 16 - @as(u5, n))) & 1) != 0;
                        cpu.flags.updateWithCF(.shl, .word, result, d16, @as(u32, n), cf);
                    }
                } else {
                    const wide: u64 = (@as(u64, dst) << 32) | @as(u64, src);
                    const shifted = wide << count;
                    const result: u32 = @truncate(shifted >> 32);
                    writeOperand(cpu, insn, 0, result);
                    // CF is the last bit of the source to leave, at bit
                    // 32-count of it, not the bit a single-precision shift
                    // picks out of the destination.
                    const cf = ((src << @as(u5, count - 1)) & 0x8000_0000) != 0;
                    cpu.flags.updateWithCF(.shl, insn.op_size, result, dst, @as(u32, count), cf);
                }
            }
        },
        // SHRD imm8 (0F AC) / SHRD CL (0F AD)
        0x0FAC, 0x0FAD => {
            const dst = readOperand(cpu, insn, 0);
            const src = readOperand(cpu, insn, 1);
            const count: u5 = if (insn.opcode == 0x0FAC) @truncate(insn.imm) else @truncate(cpu.ecx);
            if (count != 0) {
                if (insn.op_size == .word) {
                    // A 16-bit form counts in 0 to 15 and shifts a pair of
                    // 16-bit values, not of 32-bit ones.
                    const n: u4 = @truncate(count & 15);
                    if (n != 0) {
                        const d16: u32 = dst & 0xFFFF;
                        const s16: u32 = src & 0xFFFF;
                        const result: u32 = ((d16 >> n) | (s16 << @as(u5, 16 - @as(u5, n)))) & 0xFFFF;
                        writeOperand(cpu, insn, 0, result);
                        cpu.flags.update(.shr, .word, result, d16, @as(u32, n));
                    }
                } else {
                    const wide: u64 = (@as(u64, src) << 32) | @as(u64, dst);
                    const shifted = wide >> count;
                    const result: u32 = @truncate(shifted);
                    writeOperand(cpu, insn, 0, result);
                    cpu.flags.update(.shr, insn.op_size, result, dst, @as(u32, count));
                }
            }
        },

        // IMUL r, r/m, imm32 (69) / IMUL r, r/m, imm8 (6B)
        0x69, 0x6B => {
            // Word forms multiply 16-bit signed operands; the immediate is
            // already sign-extended to 32 bits by the decoder for 6B.
            // Each operand is sign-extended from its own width first:
            // ANDing a negative 32-bit source with the word mask keeps
            // the sign bit set, which traps on the signed AND in debug
            // builds (the 0F AF form above sign-extends per width).
            const src_raw: i64 = if (insn.op_size == .word)
                @as(i64, @as(i16, @bitCast(@as(u16, @truncate(readOperand(cpu, insn, 1))))))
            else
                @as(i64, @as(i32, @bitCast(readOperand(cpu, insn, 1))));
            const imm: i64 = if (insn.op_size == .word)
                @as(i64, @as(i16, @bitCast(@as(u16, @truncate(insn.imm)))))
            else
                @as(i64, @as(i32, @bitCast(insn.imm)));
            const result: i64 = src_raw * imm;
            const r32: u32 = @truncate(@as(u64, @bitCast(result)));
            writeRegDest(cpu, insn, r32);
            if (insn.op_size == .word) {
                const sext: i64 = @as(i64, @as(i16, @bitCast(@as(u16, @truncate(r32)))));
                setMulOverflow(cpu, result != sext);
            } else {
                setMulOverflow(cpu, result != @as(i64, @as(i32, @bitCast(r32))));
            }
        },

        // --- Legacy segment PUSH/POP ---
        0x06 => cpu.push32(cpu.es), // PUSH ES
        0x07 => cpu.es = @truncate(cpu.pop32()), // POP ES
        0x0E => cpu.push32(cpu.cs), // PUSH CS
        0x16 => cpu.push32(cpu.ss), // PUSH SS
        0x17 => cpu.ss = @truncate(cpu.pop32()), // POP SS
        0x1E => cpu.push32(cpu.ds), // PUSH DS
        0x1F => cpu.ds = @truncate(cpu.pop32()), // POP DS

        // BCD adjust (stub: update flags minimally).
        0x27, 0x2F, 0x37, 0x3F => {
            // DAA/DAS/AAA/AAS — rarely used, stub as no-op
            log.warn("x86: BCD adjust 0x{X:0>2} stubbed at 0x{X}", .{ insn.opcode, eip });
        },

        // PUSHAD (0x60)
        0x60 => {
            const tmp = cpu.esp;
            cpu.push32(cpu.eax);
            cpu.push32(cpu.ecx);
            cpu.push32(cpu.edx);
            cpu.push32(cpu.ebx);
            cpu.push32(tmp);
            cpu.push32(cpu.ebp);
            cpu.push32(cpu.esi);
            cpu.push32(cpu.edi);
        },
        // POPAD (0x61)
        0x61 => {
            cpu.edi = cpu.pop32();
            cpu.esi = cpu.pop32();
            cpu.ebp = cpu.pop32();
            _ = cpu.pop32();
            cpu.ebx = cpu.pop32();
            cpu.edx = cpu.pop32();
            cpu.ecx = cpu.pop32();
            cpu.eax = cpu.pop32();
        },

        // BOUND (0x62): no-op in user mode.
        0x62 => {},

        // INS/OUTS — I/O port opcodes, no-op in emulation
        0x6C, 0x6D, 0x6E, 0x6F => {
            log.warn("x86: I/O port instruction 0x{X:0>2} stubbed at 0x{X}", .{ insn.opcode, eip });
        },

        // 0x82 — alias for Group 1 byte (same as 0x80)
        0x82 => execGroup1(cpu, insn),

        // --- FPU instructions (D8-DF) ---
        0xD8, 0xD9, 0xDA, 0xDB, 0xDC, 0xDD, 0xDE, 0xDF => {
            executeFpu(cpu, insn);
        },

        // ENTER imm16, imm8 (C8)
        0xC8 => {
            const frame_size: u16 = @truncate(insn.imm);
            // nesting level is the 3rd byte, but we only handle level 0
            cpu.push32(cpu.ebp);
            cpu.ebp = cpu.esp;
            cpu.esp -%= frame_size;
        },

        // LES/LDS (C4/C5) — rarely used, stub
        0xC4, 0xC5 => {
            log.warn("x86: LES/LDS stubbed at 0x{X}", .{eip});
        },

        // IN/OUT (E4-E7, EC-EF) — I/O port, stub
        0xE4, 0xE5, 0xE6, 0xE7, 0xEC, 0xED, 0xEE, 0xEF => {
            log.warn("x86: I/O port instruction 0x{X:0>2} stubbed at 0x{X}", .{ insn.opcode, eip });
        },

        // CMC (F5)
        0xF5 => cpu.flags.toggleFlag(flags_mod.FLAG_CF),
        // WAIT/FWAIT (9B) — no-op
        0x9B => {},
        // INT1/ICEBP (F1) — treat like NOP
        0xF1 => {},

        // XLAT (D7)
        0xD7 => {
            const addr = cpu.ebx +% @as(u32, cpu.getReg8(0));
            cpu.setReg8(0, cpu.memory.read8(addr));
        },

        // AAM/AAD (D4/D5) — stub
        0xD4, 0xD5 => {
            log.warn("x86: AAM/AAD stubbed at 0x{X}", .{eip});
        },

        // Multi-byte NOP (0F 1F and 0F 18-1E)
        0x0F18, 0x0F19, 0x0F1A, 0x0F1B, 0x0F1C, 0x0F1D, 0x0F1E, 0x0F1F => {},

        // XADD (0F C0/C1)
        0x0FC0, 0x0FC1 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            const result = a +% b;
            if (insn.opcode == 0x0FC0) {
                writeOperand8(cpu, insn, 1, @truncate(a));
                writeOperand8(cpu, insn, 0, @truncate(result));
            } else {
                writeOperand(cpu, insn, 1, a);
                writeOperand(cpu, insn, 0, result);
            }
            cpu.flags.update(.add, insn.op_size, result, a, b);
        },

        // CMPXCHG (0F B0/B1)
        0x0FB0 => {
            const dst = readOperand(cpu, insn, 0);
            const al: u32 = cpu.getReg8(0);
            if (al == (dst & 0xFF)) {
                writeOperand8(cpu, insn, 0, @truncate(readOperandSized(cpu, insn, 1, .byte)));
            } else {
                cpu.setReg8(0, @truncate(dst));
            }
            cpu.flags.update(.sub, .byte, al -% dst, al, dst);
        },
        0x0FB1 => {
            // A 66-prefixed form compares against AX and writes r/m16.
            const dst = readOperand(cpu, insn, 0);
            const acc: u32 = if (insn.op_size == .word) cpu.getReg16(0) else cpu.eax;
            if (acc == (dst & insn.op_size.mask())) {
                writeOperand(cpu, insn, 0, readOperand(cpu, insn, 1));
            } else if (insn.op_size == .word) {
                cpu.setReg16(0, @truncate(dst));
            } else {
                cpu.eax = dst;
            }
            // The flags come from the accumulator as it was before the
            // mismatch path overwrote it.
            cpu.flags.update(.sub, insn.op_size, acc -% dst, acc, dst);
        },

        // BT/BTS/BTR/BTC imm8 (0F BA)
        0x0FBA => {
            if (insn.has_modrm) {
                const val = readOperand(cpu, insn, 0);
                // The immediate index is masked to the operand size, so on a
                // 16-bit operand bits 16 and up fold into bits 0 to 15.
                const bit: u5 = if (insn.op_size == .word) @truncate(insn.imm & 15) else @truncate(insn.imm);
                var ef = cpu.flags.toEflags();
                if ((val >> bit) & 1 != 0) ef |= flags_mod.FLAG_CF else ef &= ~flags_mod.FLAG_CF;
                cpu.flags.fromEflags(ef);
                switch (insn.modrm_reg) {
                    5 => writeOperand(cpu, insn, 0, val | (@as(u32, 1) << bit)), // BTS
                    6 => writeOperand(cpu, insn, 0, val & ~(@as(u32, 1) << bit)), // BTR
                    7 => writeOperand(cpu, insn, 0, val ^ (@as(u32, 1) << bit)), // BTC
                    else => {}, // BT (4): test only, no writeback.
                }
            }
        },

        // LSL/LAR (0F 02/03) — stub
        0x0F02, 0x0F03 => {
            log.warn("x86: LSL/LAR stubbed at 0x{X}", .{eip});
        },

        // SSE / SSE2 / MMX — dispatch to sse.zig
        0x0F10,
        0x0F11,
        0x0F12,
        0x0F13,
        0x0F14,
        0x0F15,
        0x0F16,
        0x0F17, // MOV* / UNPCK*
        0x0F28,
        0x0F29,
        0x0F2A,
        0x0F2B,
        0x0F2C,
        0x0F2D,
        0x0F2E,
        0x0F2F, // MOV* / CVT* / UCOMI*
        0x0F50,
        0x0F51,
        0x0F52,
        0x0F53,
        0x0F54,
        0x0F55,
        0x0F56,
        0x0F57, // MOVMSK / SQRT / AND / OR / XOR
        0x0F58,
        0x0F59,
        0x0F5A,
        0x0F5B,
        0x0F5C,
        0x0F5D,
        0x0F5E,
        0x0F5F, // ADD / MUL / CVT / SUB / MIN / DIV / MAX
        0x0F60,
        0x0F61,
        0x0F62,
        0x0F63,
        0x0F64,
        0x0F65,
        0x0F66,
        0x0F67, // PUNPCK / PACK / PCMPGT
        0x0F68,
        0x0F69,
        0x0F6A,
        0x0F6B,
        0x0F6C,
        0x0F6D,
        0x0F6E,
        0x0F6F, // PUNPCK / PACK / MOVD / MOVQ
        0x0F70,
        0x0F71,
        0x0F72,
        0x0F73,
        0x0F74,
        0x0F75,
        0x0F76,
        0x0F77, // PSHUF / PSxx / PCMPEQ / EMMS
        0x0F7E,
        0x0F7F, // MOVD/MOVQ store / MOVDQA/MOVDQU store
        0x0FC2,
        0x0FC3,
        0x0FC4,
        0x0FC5,
        0x0FC6, // CMP* / MOVNTI / PINSRW / PEXTRW / SHUF*
        0x0FD0,
        0x0FD1,
        0x0FD2,
        0x0FD3,
        0x0FD4,
        0x0FD5,
        0x0FD6,
        0x0FD7, // PSRL / PADDQ / PMULL / MOVQ / PMOVMSKB
        0x0FD8,
        0x0FD9,
        0x0FDA,
        0x0FDB,
        0x0FDC,
        0x0FDD,
        0x0FDE,
        0x0FDF, // PSUBUS / PMIN / PAND / PADDUS / PMAX / PANDN
        0x0FE0,
        0x0FE1,
        0x0FE2,
        0x0FE3,
        0x0FE4,
        0x0FE5,
        0x0FE6,
        0x0FE7, // PAVG / PSRA / PMULH / CVT / MOVNTDQ
        0x0FE8,
        0x0FE9,
        0x0FEA,
        0x0FEB,
        0x0FEC,
        0x0FED,
        0x0FEE,
        0x0FEF, // PSUBS / PMIN / POR / PADDS / PMAX / PXOR
        0x0FF0,
        0x0FF1,
        0x0FF2,
        0x0FF3,
        0x0FF4,
        0x0FF5,
        0x0FF6,
        0x0FF7, // PSLL / PMULUDQ / PMADDWD / PSADBW
        0x0FF8,
        0x0FF9,
        0x0FFA,
        0x0FFB,
        0x0FFC,
        0x0FFD,
        0x0FFE, // PSUB / PADD
        0x0FAE, // LDMXCSR / STMXCSR / LFENCE / MFENCE / SFENCE
        => @import("sse.zig").execute(cpu, insn, eip),

        else => {
            @branchHint(.cold);
            handleUnimplementedOpcode(cpu, insn, eip);
        },
    }
}

/// Cold path for unimplemented opcodes: factored out of `executeInsn` so the
/// 796-byte SEH `EXCEPTION_RECORD` + `CONTEXT` stack locals do not bloat the
/// interpreter hot frame on every instruction.
noinline fn handleUnimplementedOpcode(cpu: *Cpu, insn: *const Instruction, eip: u32) void {
    // Check if guest has an SEH handler — if so, this is likely a deliberate
    // CPU feature probe (e.g., cpuidsdk uses 0F 3F to trigger #UD and catch
    // it via SEH). Dispatch the exception to SEH so the handler runs properly.
    const teb_mod = teb_layout;
    var seh_head: u32 = 0;
    if (teb_mod.tebBaseAddr() != 0) {
        seh_head = @as(*const u32, @ptrFromInt(teb_mod.tebBaseAddr())).*;
    }
    if (seh_head != 0 and seh_head != 0xFFFFFFFF) {
        log.info("x86: unimplemented opcode 0x{X:0>2} at 0x{X}, dispatching to SEH", .{ insn.opcode, eip });
        // Build EXCEPTION_RECORD and CONTEXT from interpreter CPU state
        var record = std.mem.zeroes(teb_mod.EXCEPTION_RECORD);
        record.ExceptionCode = 0xC000001D; // EXCEPTION_ILLEGAL_INSTRUCTION
        record.ExceptionAddress = eip;
        var context = std.mem.zeroes(teb_mod.CONTEXT);
        context.ContextFlags = 0x10007; // CONTEXT_FULL
        context.Eax = cpu.eax;
        context.Ecx = cpu.ecx;
        context.Edx = cpu.edx;
        context.Ebx = cpu.ebx;
        context.Esi = cpu.esi;
        context.Edi = cpu.edi;
        context.Ebp = cpu.ebp;
        context.Esp = cpu.esp;
        context.Eip = eip; // faulting instruction address
        // Walk SEH chain — on x86-linux, handler code is native x86
        var node = seh_head;
        while (node != 0 and node != 0xFFFFFFFF) {
            const handler_addr = @as(*const u32, @ptrFromInt(@as(usize, node) + 4)).*;
            if (handler_addr != 0) {
                const HandlerFn = *const fn (*teb_mod.EXCEPTION_RECORD, u32, *teb_mod.CONTEXT, u32) callconv(.c) u32;
                const handler_fn = @as(HandlerFn, @ptrFromInt(@as(usize, handler_addr)));
                const disp = handler_fn(&record, node, &context, 0);
                if (disp == 0) { // ExceptionContinueExecution
                    cpu.eax = context.Eax;
                    cpu.ecx = context.Ecx;
                    cpu.edx = context.Edx;
                    cpu.ebx = context.Ebx;
                    cpu.esi = context.Esi;
                    cpu.edi = context.Edi;
                    cpu.ebp = context.Ebp;
                    cpu.esp = context.Esp;
                    cpu.eip = context.Eip;
                    if (trace.enable_tracing) {
                        trace.print("x86: SEH handler ContinueExecution, EIP=0x{X}\n", .{cpu.eip});
                    }
                    return;
                }
            }
            node = @as(*const u32, @ptrFromInt(@as(usize, node))).*;
        }
        // No handler handled it
        log.err("x86: unimplemented opcode 0x{X:0>2} at 0x{X}, SEH chain exhausted", .{ insn.opcode, eip });
        cpu.halted = true;
    } else {
        log.err("x86: unimplemented opcode 0x{X:0>2} at 0x{X} (byte: 0x{X:0>2})", .{ insn.opcode, eip, if (insn.length > 0) cpu.memory.read8(eip) else 0 });
        cpu.halted = true;
    }
}

// Operand read/write helpers

/// Write a full-register destination (the ModR/M `reg` field) at the
/// instruction's destination width: a 66-prefixed form writes only the low
/// 16 bits and preserves the upper half, as hardware does for r16.
fn writeRegDest(cpu: *Cpu, insn: *const Instruction, val: u32) void {
    // Destination is the ModR/M `reg` operand (op0 for these opcodes);
    // modrm_reg is the same field, kept here so the width rule reads once.
    if (insn.operand_size_override) {
        cpu.setReg16(insn.op0_reg, @truncate(val));
    } else {
        cpu.setReg(@fromBackingInt(@intCast(insn.op0_reg)), val);
    }
}

/// Read an operand at an explicit size, for the two-width opcodes whose
/// single `op_size` carries only the source width (MOVZX/MOVSX). The
/// destination width is the 66 prefix, read from `operand_size_override`.
fn readOperandSized(cpu: *Cpu, insn: *const Instruction, idx: u1, size: OpSize) u32 {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    return switch (kind) {
        .none => 0,
        .reg => if (size == .byte)
            @as(u32, cpu.getReg8(reg))
        else if (size == .word)
            @as(u32, cpu.getReg16(reg))
        else
            cpu.getReg(@fromBackingInt(@intCast(reg))),
        .mem => blk: {
            const addr = cpu.effectiveAddress(insn);
            break :blk switch (size) {
                .byte => @as(u32, cpu.memory.read8(addr)),
                .word => @as(u32, cpu.memory.read16(addr)),
                .dword => cpu.memory.read32(addr),
            };
        },
        .imm, .rel => insn.imm,
    };
}

inline fn readOperand(cpu: *Cpu, insn: *const Instruction, idx: u1) u32 {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    return switch (kind) {
        .none => 0,
        .reg => if (insn.op_size == .byte)
            @as(u32, cpu.getReg8(reg))
        else if (insn.op_size == .word)
            @as(u32, cpu.getReg16(reg))
        else
            cpu.getReg(@fromBackingInt(@intCast(reg))),
        .mem => blk: {
            const addr = cpu.effectiveAddress(insn);
            break :blk switch (insn.op_size) {
                .byte => @as(u32, cpu.memory.read8(addr)),
                .word => @as(u32, cpu.memory.read16(addr)),
                .dword => cpu.memory.read32(addr),
            };
        },
        .imm, .rel => insn.imm,
    };
}

inline fn writeOperand(cpu: *Cpu, insn: *const Instruction, idx: u1, val: u32) void {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    switch (kind) {
        .reg => {
            if (insn.op_size == .byte) {
                cpu.setReg8(reg, @truncate(val));
            } else if (insn.op_size == .word) {
                cpu.setReg16(reg, @truncate(val));
            } else {
                cpu.setReg(@fromBackingInt(@intCast(reg)), val);
            }
        },
        .mem => {
            const addr = cpu.effectiveAddress(insn);
            switch (insn.op_size) {
                .byte => cpu.memory.write8(addr, @truncate(val)),
                .word => cpu.memory.write16(addr, @truncate(val)),
                .dword => cpu.memory.write32(addr, val),
            }
        },
        else => {},
    }
}

inline fn writeOperand8(cpu: *Cpu, insn: *const Instruction, idx: u1, val: u8) void {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    switch (kind) {
        .reg => cpu.setReg8(reg, val),
        .mem => {
            const addr = cpu.effectiveAddress(insn);
            cpu.memory.write8(addr, val);
        },
        else => {},
    }
}

inline fn writeOperandSized(cpu: *Cpu, insn: *const Instruction, idx: u1, val: u32, size: OpSize) void {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    switch (kind) {
        .reg => {
            switch (size) {
                .byte => cpu.setReg8(reg, @truncate(val)),
                .word => cpu.setReg16(reg, @truncate(val)),
                .dword => cpu.setReg(@fromBackingInt(@intCast(reg)), val),
            }
        },
        .mem => {
            const addr = cpu.effectiveAddress(insn);
            switch (size) {
                .byte => cpu.memory.write8(addr, @truncate(val)),
                .word => cpu.memory.write16(addr, @truncate(val)),
                .dword => cpu.memory.write32(addr, val),
            }
        },
        else => {},
    }
}

inline fn readMemAddr(cpu: *const Cpu, insn: *const Instruction, idx: u1) u32 {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    return if (kind == .mem) cpu.effectiveAddress(insn) else 0;
}

/// MUL and IMUL report overflow the same way: CF and OF both take the
/// overflowed value, and both are left untouched otherwise.
fn setMulOverflow(cpu: *Cpu, overflowed: bool) void {
    const mask = flags_mod.FLAG_CF | flags_mod.FLAG_OF;
    var ef = cpu.flags.toEflags();
    if (overflowed) ef |= mask else ef &= ~mask;
    cpu.flags.fromEflags(ef);
}

// ALU execution

/// Executes a generic ALU instruction (ADD, OR, ADC, SBB, AND, SUB, XOR, CMP).
/// Updates flags based on the operation and operand size.
fn execAlu(cpu: *Cpu, insn: *const Instruction) void {
    // Decode which ALU operation from the opcode
    // Opcodes are grouped: 00-05=ADD, 08-0D=OR, 10-15=ADC, 18-1D=SBB,
    //                      20-25=AND, 28-2D=SUB, 30-35=XOR, 38-3D=CMP
    const group: u3 = @truncate(insn.opcode >> 3);
    const a = readOperand(cpu, insn, 0);
    const b = readOperand(cpu, insn, 1);

    const result: u32 = switch (group) {
        0 => blk: {
            const r = a +% b;
            cpu.flags.update(.add, insn.op_size, r, a, b);
            break :blk r;
        },
        1 => blk: {
            const r = a | b;
            cpu.flags.update(.logic, insn.op_size, r, a, b);
            break :blk r;
        },
        2 => blk: {
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const r = a +% b +% cf;
            cpu.flags.updateCarry(.adc, insn.op_size, r, a, b, cf);
            break :blk r;
        },
        3 => blk: {
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const r = a -% b -% cf;
            cpu.flags.updateCarry(.sbb, insn.op_size, r, a, b, cf);
            break :blk r;
        },
        4 => blk: {
            const r = a & b;
            cpu.flags.update(.logic, insn.op_size, r, a, b);
            break :blk r;
        },
        5 => blk: {
            const r = a -% b;
            cpu.flags.update(.sub, insn.op_size, r, a, b);
            break :blk r;
        },
        6 => blk: {
            const r = a ^ b;
            cpu.flags.update(.logic, insn.op_size, r, a, b);
            break :blk r;
        },
        7 => {
            cpu.flags.update(.sub, insn.op_size, a -% b, a, b);
            return;
        },
    };

    if (insn.op_size == .byte) {
        writeOperand8(cpu, insn, 0, @truncate(result));
    } else {
        writeOperand(cpu, insn, 0, result);
    }
}

/// Executes Group 1 ALU instructions with immediate operands (80, 81, 83).
fn execGroup1(cpu: *Cpu, insn: *const Instruction) void {
    if (!insn.has_modrm) return;
    const sub_op = insn.modrm_reg;
    const val = readOperand(cpu, insn, 0);
    const imm = insn.imm;

    const result: u32 = switch (sub_op) {
        0 => blk: {
            const r = val +% imm;
            cpu.flags.update(.add, insn.op_size, r, val, imm);
            break :blk r;
        },
        1 => blk: {
            const r = val | imm;
            cpu.flags.update(.logic, insn.op_size, r, val, imm);
            break :blk r;
        },
        2 => blk: {
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const r = val +% imm +% cf;
            cpu.flags.updateCarry(.adc, insn.op_size, r, val, imm, cf);
            break :blk r;
        },
        3 => blk: {
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const r = val -% imm -% cf;
            cpu.flags.updateCarry(.sbb, insn.op_size, r, val, imm, cf);
            break :blk r;
        },
        4 => blk: {
            const r = val & imm;
            cpu.flags.update(.logic, insn.op_size, r, val, imm);
            break :blk r;
        },
        5 => blk: {
            const r = val -% imm;
            cpu.flags.update(.sub, insn.op_size, r, val, imm);
            break :blk r;
        },
        6 => blk: {
            const r = val ^ imm;
            cpu.flags.update(.logic, insn.op_size, r, val, imm);
            break :blk r;
        },
        7 => {
            cpu.flags.update(.sub, insn.op_size, val -% imm, val, imm);
            return;
        },
    };

    if (insn.op_size == .byte) {
        writeOperand8(cpu, insn, 0, @truncate(result));
    } else {
        writeOperand(cpu, insn, 0, result);
    }
}

/// Executes Group 3 unary/arithmetic instructions (F6, F7).
/// Handles TEST, NOT, NEG, MUL, IMUL, DIV, IDIV.
fn execGroup3(cpu: *Cpu, insn: *const Instruction) void {
    if (!insn.has_modrm) return;
    const sub_op = insn.modrm_reg;
    const val = readOperand(cpu, insn, 0);
    const is_byte = insn.opcode == 0xF6;
    const os: OpSize = if (is_byte) .byte else insn.op_size;

    switch (sub_op) {
        0, 1 => { // TEST r/m, imm
            const result = val & insn.imm;
            cpu.flags.update(.logic, os, result, val, insn.imm);
        },
        2 => { // NOT
            const result = ~val;
            if (is_byte) writeOperand8(cpu, insn, 0, @truncate(result)) else writeOperand(cpu, insn, 0, result);
        },
        3 => { // NEG
            const result = 0 -% val;
            if (is_byte) writeOperand8(cpu, insn, 0, @truncate(result)) else writeOperand(cpu, insn, 0, result);
            cpu.flags.update(.neg, os, result, 0, val);
        },
        4 => { // MUL
            if (is_byte) {
                const result: u16 = @as(u16, @truncate(cpu.eax & 0xFF)) * @as(u16, @truncate(val));
                cpu.eax = (cpu.eax & 0xFFFF0000) | result;
                setMulOverflow(cpu, (result & 0xFF00) != 0);
            } else if (os == .word) {
                // MUL r/m16: DX:AX = AX * r/m16; upper halves stay put.
                const result: u32 = @as(u32, cpu.getReg16(0)) * @as(u32, @as(u16, @truncate(val)));
                cpu.setReg16(0, @truncate(result));
                cpu.setReg16(2, @truncate(result >> 16));
                setMulOverflow(cpu, (result >> 16) != 0);
            } else {
                const result: u64 = @as(u64, cpu.eax) * @as(u64, val);
                cpu.eax = @truncate(result);
                cpu.edx = @truncate(result >> 32);
                setMulOverflow(cpu, (result >> 32) != 0);
            }
        },
        5 => { // IMUL (one-operand form)
            if (is_byte) {
                const a: i16 = @as(i8, @bitCast(@as(u8, @truncate(cpu.eax))));
                const b: i16 = @as(i8, @bitCast(@as(u8, @truncate(val))));
                const result: u16 = @bitCast(a * b);
                cpu.eax = (cpu.eax & 0xFFFF0000) | result;
                const sext: i16 = @as(i8, @bitCast(@as(u8, @truncate(result))));
                setMulOverflow(cpu, result != @as(u16, @bitCast(sext)));
            } else if (os == .word) {
                // IMUL r/m16: DX:AX = AX * r/m16 (signed).
                const a: i32 = @as(i16, @bitCast(cpu.getReg16(0)));
                const b: i32 = @as(i16, @bitCast(@as(u16, @truncate(val))));
                const result: i32 = a * b;
                cpu.setReg16(0, @truncate(@as(u32, @bitCast(result))));
                cpu.setReg16(2, @truncate(@as(u32, @bitCast(result)) >> 16));
                const sext: i32 = @as(i16, @bitCast(@as(u16, @truncate(@as(u32, @bitCast(result))))));
                setMulOverflow(cpu, result != sext);
            } else {
                const a: i64 = @as(i32, @bitCast(cpu.eax));
                const b: i64 = @as(i32, @bitCast(val));
                const result: u64 = @bitCast(a * b);
                cpu.eax = @truncate(result);
                cpu.edx = @truncate(result >> 32);
                const sext: i64 = @as(i32, @bitCast(@as(u32, @truncate(result))));
                setMulOverflow(cpu, result != @as(u64, @bitCast(sext)));
            }
        },
        6 => { // DIV
            if (is_byte) {
                const dividend: u16 = @truncate(cpu.eax);
                if (val == 0) {
                    cpu.halted = true;
                    return;
                }
                const v16: u16 = @truncate(val);
                // A quotient wider than AL raises #DE, so compute wide enough
                // to see it (AX/1) instead of truncating it to zero.
                const quot: u32 = dividend / v16;
                if (quot > std.math.maxInt(u8)) {
                    cpu.halted = true;
                    return;
                }
                cpu.setReg8(0, @truncate(quot));
                cpu.setReg8(4, @truncate(dividend % v16));
            } else if (os == .word) {
                // DIV r/m16: quotient in AX, remainder in DX.
                const dividend: u32 = (@as(u32, cpu.getReg16(2)) << 16) | cpu.getReg16(0);
                if (val == 0) {
                    cpu.halted = true;
                    return;
                }
                const divisor: u32 = @as(u16, @truncate(val));
                const quot: u32 = dividend / divisor;
                if (quot > std.math.maxInt(u16)) {
                    cpu.halted = true;
                    return;
                }
                cpu.setReg16(0, @truncate(quot));
                cpu.setReg16(2, @truncate(dividend % divisor));
            } else {
                const dividend: u64 = (@as(u64, cpu.edx) << 32) | cpu.eax;
                if (val == 0) {
                    cpu.halted = true;
                    return;
                }
                const quot: u64 = dividend / val;
                if (quot > std.math.maxInt(u32)) {
                    cpu.halted = true;
                    return;
                }
                cpu.eax = @truncate(quot);
                cpu.edx = @truncate(dividend % val);
            }
        },
        7 => { // IDIV
            if (is_byte) {
                const dividend: i16 = @bitCast(@as(u16, @truncate(cpu.eax)));
                const divisor: i8 = @bitCast(@as(u8, @truncate(val)));
                if (divisor == 0) {
                    cpu.halted = true;
                    return;
                }
                // A quotient wider than AL raises #DE, so compute wide enough
                // to see it (INT16_MIN / -1) instead of truncating it to 0x80.
                const quot: i32 = @divTrunc(@as(i32, dividend), @as(i32, divisor));
                if (quot < std.math.minInt(i8) or quot > std.math.maxInt(i8)) {
                    cpu.halted = true;
                    return;
                }
                const rem_val: i32 = @rem(@as(i32, dividend), @as(i32, divisor));
                cpu.setReg8(0, @bitCast(@as(i8, @truncate(quot))));
                cpu.setReg8(4, @bitCast(@as(i8, @truncate(rem_val))));
            } else if (os == .word) {
                // IDIV r/m16: quotient in AX, remainder in DX (full DX:AX).
                const dividend: i32 = @bitCast((@as(u32, cpu.getReg16(2)) << 16) | cpu.getReg16(0));
                const divisor: i16 = @bitCast(@as(u16, @truncate(val)));
                if (divisor == 0) {
                    cpu.halted = true;
                    return;
                }
                const quot = @divTrunc(dividend, @as(i32, divisor));
                if (quot < std.math.minInt(i16) or quot > std.math.maxInt(i16)) {
                    cpu.halted = true;
                    return;
                }
                const rem_val = @rem(dividend, @as(i32, divisor));
                cpu.setReg16(0, @bitCast(@as(i16, @truncate(quot))));
                cpu.setReg16(2, @bitCast(@as(i16, @truncate(rem_val))));
            } else {
                const dividend: i64 = @bitCast((@as(u64, cpu.edx) << 32) | cpu.eax);
                const divisor: i32 = @bitCast(val);
                if (divisor == 0) {
                    cpu.halted = true;
                    return;
                }
                const quot = @divTrunc(dividend, @as(i64, divisor));
                if (quot < std.math.minInt(i32) or quot > std.math.maxInt(i32)) {
                    cpu.halted = true;
                    return;
                }
                const rem_val = @rem(dividend, @as(i64, divisor));
                cpu.eax = @bitCast(@as(i32, @truncate(quot)));
                cpu.edx = @bitCast(@as(i32, @truncate(rem_val)));
            }
        },
    }
}

/// Executes Group 5 indirect control flow and arithmetic (FF).
/// Handles INC, DEC, CALL, JMP, PUSH.
fn execGroup5(cpu: *Cpu, insn: *const Instruction, eip: u32) void {
    if (!insn.has_modrm) return;
    const sub_op = insn.modrm_reg;
    switch (sub_op) {
        0 => { // INC r/m32
            const val = readOperand(cpu, insn, 0);
            const result = val +% 1;
            writeOperand(cpu, insn, 0, result);
            cpu.flags.update(.inc, insn.op_size, result, val, 1);
        },
        1 => { // DEC r/m32
            const val = readOperand(cpu, insn, 0);
            const result = val -% 1;
            writeOperand(cpu, insn, 0, result);
            cpu.flags.update(.dec, insn.op_size, result, val, 1);
        },
        2 => { // CALL r/m32 (indirect)
            const target = readOperand(cpu, insn, 0);
            cpu.push32(cpu.eip);
            cpu.eip = target;
        },
        4 => { // JMP r/m32 (indirect)
            cpu.eip = readOperand(cpu, insn, 0);
        },
        6 => { // PUSH r/m32
            cpu.push32(readOperand(cpu, insn, 0));
        },
        else => {
            // `eip` is the instruction address (cpu.eip already advanced past
            // it); log the real address so a halt names where it stopped.
            log.err("x86: unimplemented Group 5 sub-op {d} at 0x{X}", .{ sub_op, eip });
            cpu.halted = true;
        },
    }
}

/// Executes Group 2 shift and rotate instructions (C0, C1, D0-D3).
fn execShift(cpu: *Cpu, insn: *const Instruction) void {
    if (!insn.has_modrm) return;
    const sub_op = insn.modrm_reg;
    const val = readOperand(cpu, insn, 0);
    const count: u5 = switch (insn.opcode) {
        0xD0, 0xD1 => 1,
        0xD2, 0xD3 => @truncate(cpu.ecx),
        0xC0, 0xC1 => @truncate(insn.imm),
        else => 0,
    };
    if (count == 0) return;

    switch (sub_op) {
        // ROL, ROR, RCL, RCR: the rotated-in source differs from a shift's,
        // so they carry their own CF/OF handling.
        0, 1, 2, 3 => {
            execRotate(cpu, insn, sub_op, val, count);
            return;
        },
        // /6 is the undocumented SAL alias of /4.
        4, 5, 6, 7 => {},
    }

    const result: u32 = switch (sub_op) {
        4, 6 => val << count, // SHL
        5 => val >> count, // SHR
        7 => blk: {
            // A byte or word operand arrives zero-extended, so shifting it as
            // i32 would fill with zeros and make SAR behave like SHR. Extend
            // the sign through the top of the 32-bit register first; the write
            // below narrows the result back to the operand width.
            const width = insn.op_size.bits();
            const signed_val: i32 = @bitCast(val << @as(u5, @intCast(32 - width)));
            break :blk @as(u32, @bitCast(signed_val >> count)) & insn.op_size.mask();
        },
        else => unreachable,
    };

    if (insn.op_size == .byte) writeOperand8(cpu, insn, 0, @truncate(result)) else writeOperand(cpu, insn, 0, result);

    const fop: FlagOp = switch (sub_op) {
        4, 6 => .shl,
        5 => .shr,
        7 => .sar,
        else => unreachable,
    };
    cpu.flags.update(fop, insn.op_size, result, val, @as(u32, count));
}

/// Executes the Group 2 rotate instructions (ROL, ROR, RCL, RCR).
///
/// The rotation width is the operand width, one bit wider for the
/// through-carry forms, so an 8-bit rotate must not be computed over 32 bits
/// and truncated (0x81 ROL 1 is 0x03, not 0x02). The count is masked to the
/// rotation width, so `ROL EAX, 32` is a no-op that still updates the flags
/// from the unchanged value.
fn execRotate(cpu: *Cpu, insn: *const Instruction, sub_op: u3, val: u32, count: u5) void {
    const size = insn.op_size;
    const width: u6 = size.bits();
    const mask: u32 = size.mask();
    const through_carry = sub_op >= 2;
    const rot_width: u6 = if (through_carry) width + 1 else width;
    const rot_mask: u64 = (@as(u64, 1) << rot_width) - 1;

    const carry_in: u32 = @intFromBool(cpu.flags.getCF());
    const prev_cf = cpu.flags.getCF();
    const prev_of = cpu.flags.getOF();
    const src = val & mask;

    // RCL/RCR rotate the value and the carry flag as one field of
    // width + 1 bits, with the value in the low bits and CF above it; ROL/ROR
    // keep CF out of the rotation.
    const wide: u64 = if (through_carry)
        @as(u64, src) | (@as(u64, carry_in) << width)
    else
        src;

    const n: u6 = @as(u6, count) % rot_width;
    // The bits that wrap past the far end land in the low `n` bits, so the
    // wrap term of a left rotate is masked to `n` bits: the others are
    // already carried by the left shift.
    const wrap_mask: u64 = if (n == 0) 0 else (@as(u64, 1) << n) - 1;
    const rotated: u64 = if (n == 0)
        wide
    else switch (sub_op) {
        0, 2 => ((wide << n) | ((wide >> (rot_width - n)) & wrap_mask)) & rot_mask,
        else => ((wide >> n) | (wide << (rot_width - n))) & rot_mask,
    };
    const result: u32 = @truncate(rotated);

    if (size == .byte) writeOperand8(cpu, insn, 0, @truncate(result)) else writeOperand(cpu, insn, 0, result);

    // CF is the last bit rotated out: bit width-n of the source for a left
    // rotate, bit n-1 for a right one. A count that is a whole number of
    // rotations moves nothing and leaves CF alone.
    const cf: bool = if (n == 0)
        (if (through_carry) carry_in != 0 else prev_cf)
    else if (sub_op == 0 or sub_op == 2)
        ((@as(u64, src) << n) >> width) & 1 != 0
    else
        ((@as(u64, src) >> (n - 1)) & 1) != 0;
    // OF is only architecturally defined for a count of one: the new MSB xor
    // the carry the rotation took in (RCL) or the bit rotated out (ROL), and
    // the original MSB for the right rotates.
    const of: ?bool = if (n == 1) switch (sub_op) {
        0 => ((result & size.signBit()) != 0) != cf,
        2 => ((result & size.signBit()) != 0) != (carry_in != 0),
        else => ((result & size.signBit()) != 0) != ((src & size.signBit()) != 0),
    } else null;

    cpu.flags.updateWithCF(.logic, size, result, src, 0, cf);
    const of_final = of orelse prev_of;
    if (of_final) cpu.flags.setFlag(flags_mod.FLAG_OF) else cpu.flags.clearFlag(flags_mod.FLAG_OF);
}

/// Executes a MOVS variant: MOVSB, MOVSW, or MOVSD copies sz bytes
/// from ESI to EDI.
fn execMovs(cpu: *Cpu, insn: *const Instruction, sz: u32) void {
    const df = cpu.flags.getDF();
    if (insn.rep) {
        // Bulk path for the common forward case: one copy replaces ECX
        // checked elements. Disjoint ranges use @memcpy and backward-shift
        // overlaps (edi <= esi) use @memmove; only true forward overlaps
        // (esi < edi < esi + total) need the ascending byte loop to preserve
        // REP MOVS prefix-replication semantics.
        if (!df) {
            const total: u64 = @as(u64, cpu.ecx) * sz;
            if (cpu.memory.readRangeInBounds(cpu.esi, total) and
                cpu.memory.writeRangeAllowed(cpu.edi, total))
            {
                const dst = cpu.memory.mutRange(cpu.edi, @intCast(total));
                const src = cpu.memory.range(cpu.esi, @intCast(total));
                const esi64: u64 = cpu.esi;
                const edi64: u64 = cpu.edi;
                if (edi64 + total <= esi64 or edi64 >= esi64 + total) {
                    @memcpy(dst, src);
                } else if (edi64 <= esi64) {
                    @memmove(dst, src);
                } else {
                    for (dst, src) |*d, s| d.* = s;
                }
                cpu.esi +%= @as(u32, @truncate(total));
                cpu.edi +%= @as(u32, @truncate(total));
                cpu.ecx = 0;
                return;
            }
        }
        while (cpu.ecx > 0) : (cpu.ecx -= 1) {
            execMovsElement(cpu, cpu.edi, cpu.esi, sz);
            if (df) {
                cpu.esi -%= sz;
                cpu.edi -%= sz;
            } else {
                cpu.esi +%= sz;
                cpu.edi +%= sz;
            }
        }
    } else {
        execMovsElement(cpu, cpu.edi, cpu.esi, sz);
        if (df) {
            cpu.esi -%= sz;
            cpu.edi -%= sz;
        } else {
            cpu.esi +%= sz;
            cpu.edi +%= sz;
        }
    }
}

/// Moves one element of a MOVS variant, at the operand size the 0x66
/// prefix selected (2 for MOVSW, 4 for MOVSD).
fn execMovsElement(cpu: *Cpu, dst: u32, src: u32, sz: u32) void {
    switch (sz) {
        1 => cpu.memory.write8(dst, cpu.memory.read8(src)),
        2 => cpu.memory.write16(dst, cpu.memory.read16(src)),
        else => cpu.memory.write32(dst, cpu.memory.read32(src)),
    }
}

/// Element size of a string instruction: 2 for the W forms under a 0x66
/// prefix, 4 for the D forms.
fn stringElemSize(insn: *const Instruction) u32 {
    return if (insn.op_size == .word) 2 else 4;
}

/// Reads one element of a string instruction at the given width.
fn readStringElem(cpu: *Cpu, addr: u32, sz: u32) u32 {
    return switch (sz) {
        1 => @as(u32, cpu.memory.read8(addr)),
        2 => @as(u32, cpu.memory.read16(addr)),
        else => cpu.memory.read32(addr),
    };
}

/// Reads the accumulator a SCAS variant compares against: AL at 1 byte,
/// AX at 2, EAX at 4.
fn readAccumulator(cpu: *Cpu, sz: u32) u32 {
    return switch (sz) {
        1 => @as(u32, cpu.getReg8(0)),
        2 => @as(u32, cpu.getReg16(0)),
        else => cpu.eax,
    };
}

/// Flag-mask width matching an element size, for the flag helpers.
fn stringOpSize(sz: u32) OpSize {
    return switch (sz) {
        1 => .byte,
        2 => .word,
        else => .dword,
    };
}

/// Executes the STOSB string instruction (store AL at EDI).
fn execStosb(cpu: *Cpu, insn: *const Instruction) void {
    const df = cpu.flags.getDF();
    const val = cpu.getReg8(0);
    if (insn.rep) {
        // Bulk path: forward REP STOSB is a memset.
        if (!df and cpu.memory.writeRangeAllowed(cpu.edi, cpu.ecx)) {
            @memset(cpu.memory.mutRange(cpu.edi, @intCast(cpu.ecx)), val);
            cpu.edi +%= cpu.ecx;
            cpu.ecx = 0;
            return;
        }
        while (cpu.ecx > 0) : (cpu.ecx -= 1) {
            cpu.memory.write8(cpu.edi, val);
            if (df) cpu.edi -%= 1 else cpu.edi +%= 1;
        }
    } else {
        cpu.memory.write8(cpu.edi, val);
        if (df) cpu.edi -%= 1 else cpu.edi +%= 1;
    }
}

/// Executes a STOS variant: STOSW or STOSD stores sz bytes from the
/// accumulator at EDI.
fn execStosd(cpu: *Cpu, insn: *const Instruction) void {
    const sz = stringElemSize(insn);
    const df = cpu.flags.getDF();
    if (insn.rep) {
        // Bulk path: forward REP STOS fills with the repeated accumulator.
        if (!df) {
            const total: u64 = @as(u64, cpu.ecx) * sz;
            if (total > 0 and cpu.memory.writeRangeAllowed(cpu.edi, total)) {
                const buf = cpu.memory.mutRange(cpu.edi, @intCast(total));
                if (sz == 2) {
                    const ax = cpu.getReg16(0);
                    const lo: u8 = @truncate(ax);
                    const hi: u8 = @truncate(ax >> 8);
                    if (lo == hi) {
                        @memset(buf, lo);
                    } else {
                        std.mem.writeInt(u16, buf[0..2], ax, .little);
                        var off: usize = 2;
                        while (off < buf.len) {
                            const chunk = @min(off, buf.len - off);
                            @memcpy(buf[off..][0..chunk], buf[0..chunk]);
                            off += chunk;
                        }
                    }
                } else {
                    const b0: u8 = @truncate(cpu.eax);
                    if (cpu.eax == @as(u32, b0) * 0x01010101) {
                        @memset(buf, b0);
                    } else {
                        std.mem.writeInt(u32, buf[0..4], cpu.eax, .little);
                        var off: usize = 4;
                        while (off < buf.len) {
                            const chunk = @min(off, buf.len - off);
                            @memcpy(buf[off..][0..chunk], buf[0..chunk]);
                            off += chunk;
                        }
                    }
                }
                cpu.edi +%= @as(u32, @truncate(total));
                cpu.ecx = 0;
                return;
            }
        }
        while (cpu.ecx > 0) : (cpu.ecx -= 1) {
            execStosElement(cpu, sz);
            if (df) cpu.edi -%= sz else cpu.edi +%= sz;
        }
    } else {
        execStosElement(cpu, sz);
        if (df) cpu.edi -%= sz else cpu.edi +%= sz;
    }
}

/// Stores one element of a STOS variant, at the width the 0x66 prefix
/// selected (AX at 2 bytes, EAX at 4).
fn execStosElement(cpu: *Cpu, sz: u32) void {
    switch (sz) {
        2 => cpu.memory.write16(cpu.edi, cpu.getReg16(0)),
        else => cpu.memory.write32(cpu.edi, cpu.eax),
    }
}

// Tests

const testing = std.testing;
const GuestMemory = cpu_mod.GuestMemory;

test "fistToInt: honors control-word rounding field" {
    const cw_default: u16 = 0x037F; // RC=00 nearest-even
    const cw_down: u16 = 0x077F; // RC=01 down
    const cw_up: u16 = 0x0B7F; // RC=10 up
    const cw_trunc: u16 = 0x0F7F; // RC=11 toward zero

    try testing.expectEqual(@as(i32, 2), fistToInt(i32, cw_default, 1.5));
    try testing.expectEqual(@as(i32, 2), fistToInt(i32, cw_default, 2.5)); // tie → even
    try testing.expectEqual(@as(i32, 1), fistToInt(i32, cw_down, 1.9));
    try testing.expectEqual(@as(i32, 2), fistToInt(i32, cw_up, 1.1));
    try testing.expectEqual(@as(i32, 1), fistToInt(i32, cw_trunc, 1.9));
    try testing.expectEqual(@as(i32, -1), fistToInt(i32, cw_trunc, -1.9));
}

test "fistToInt: NaN and out-of-range yield integer indefinite" {
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), fistToInt(i32, 0x037F, std.math.nan(f64)));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), fistToInt(i64, 0x037F, 1e19));
    try testing.expectEqual(@as(i16, std.math.minInt(i16)), fistToInt(i16, 0x037F, 40000.0));
}

fn makeCpu(mem: []u8) Cpu {
    return Cpu{ .memory = GuestMemory{ .base = mem } };
}

fn step1(cpu: *Cpu) void {
    var cache: DecodeCache = .{};
    step(cpu, &cache);
}

test "execute: MOV EAX, 0x12345678 + NOP + HLT" {
    // B8 78 56 34 12 = MOV EAX, 0x12345678
    // 90             = NOP
    // F4             = HLT
    var mem: [256]u8 = @splat(0);
    mem[0] = 0xB8;
    mem[1] = 0x78;
    mem[2] = 0x56;
    mem[3] = 0x34;
    mem[4] = 0x12;
    mem[5] = 0x90;
    mem[6] = 0xF4;

    var cpu = makeCpu(&mem);
    cpu.esp = 200;
    run(&cpu);

    try testing.expectEqual(@as(u32, 0x12345678), cpu.eax);
    try testing.expect(cpu.halted);
}

test "execute: cached instruction observes a changed immediate tail" {
    var mem: [32]u8 = @splat(0x90);
    @memcpy(mem[0..5], &[_]u8{ 0xB8, 0x78, 0x56, 0x34, 0x12 });
    var cpu = makeCpu(&mem);
    var cache: DecodeCache = .{};

    step(&cpu, &cache);
    try testing.expectEqual(@as(u32, 0x12345678), cpu.eax);
    cpu.memory.write8(4, 0x56);
    cpu.eip = 0;
    step(&cpu, &cache);
    try testing.expectEqual(@as(u32, 0x56345678), cpu.eax);
}

test "execute: shifts retain the last bit shifted out in carry" {
    const cases = [_]struct { modrm: u8, input: u32, result: u32, carry: bool }{
        .{ .modrm = 0xE0, .input = 0x80000000, .result = 0, .carry = true },
        .{ .modrm = 0xE0, .input = 0x40000000, .result = 0x80000000, .carry = false },
        .{ .modrm = 0xE8, .input = 1, .result = 0, .carry = true },
        .{ .modrm = 0xE8, .input = 2, .result = 1, .carry = false },
        .{ .modrm = 0xF8, .input = 0x80000001, .result = 0xC0000000, .carry = true },
        .{ .modrm = 0xF8, .input = 0x80000002, .result = 0xC0000001, .carry = false },
    };
    for (cases) |case| {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0xC1, case.modrm, 1, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = case.input;
        run(&cpu);
        try testing.expectEqual(case.result, cpu.eax);
        try testing.expectEqual(case.carry, cpu.flags.getCF());
    }
}

test "execute: rotates use the operand width" {
    // C0 C0 01 = ROL AL, 1; C0 C8 01 = ROR AL, 1
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0xC0, 0xC0, 0x01, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x81;
        run(&cpu);
        // 0x81 rotated left within 8 bits is 0x03, not the low byte of the
        // 32-bit rotation (0x02).
        try testing.expectEqual(@as(u32, 0x03), cpu.eax & 0xFF);
        try testing.expect(cpu.flags.getCF());
    }
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0xC0, 0xC8, 0x01, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x03;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x81), cpu.eax & 0xFF);
        try testing.expect(cpu.flags.getCF());
    }

    // C1 C0 01 = ROL EAX, 1 with a full-width rotation and CF from the bit
    // rotated out.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0xC1, 0xC0, 0x01, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x80000001;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x00000003), cpu.eax);
        try testing.expect(cpu.flags.getCF());
    }
}

test "execute: rotates through carry" {
    // D1 D0 = RCL EAX, 1; D1 D8 = RCR EAX, 1
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..3], &[_]u8{ 0xD1, 0xD0, 0xF4 });
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x80000000;
        cpu.flags.setFlag(flags_mod.FLAG_CF);
        run(&cpu);
        // The carry rotates into bit 0 and the old MSB leaves into CF.
        try testing.expectEqual(@as(u32, 0x00000001), cpu.eax);
        try testing.expect(cpu.flags.getCF());
    }
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x00000000;
        cpu.flags.setFlag(flags_mod.FLAG_CF);
        run(&cpu);
        // The carry rotates in at the bottom, and the vacated top is 0.
        try testing.expectEqual(@as(u32, 0x00000001), cpu.eax);
        try testing.expect(!cpu.flags.getCF());
    }

    @memcpy(mem[0..3], &[_]u8{ 0xD1, 0xD8, 0xF4 });
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x00000001;
        cpu.flags.setFlag(flags_mod.FLAG_CF);
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x80000000), cpu.eax);
        try testing.expect(cpu.flags.getCF());
    }
}

test "execute: SHL alias /6 and SHLD carry" {
    // C0 /6 is the SAL alias of /4: SHL AL, 1.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..4], &[_]u8{ 0xC0, 0xF0, 0x01, 0xF4 });
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x03;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x06), cpu.eax & 0xFF);
    }

    // 0F A4 C8 02 = SHL EAX, ECX, 2. CF is bit 30 of the source.
    @memcpy(mem[0..5], &[_]u8{ 0x0F, 0xA4, 0xC8, 0x02, 0xF4 });
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x00000001;
        cpu.ecx = 0x40000000;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x00000005), cpu.eax);
        try testing.expect(cpu.flags.getCF());
    }
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x00000001;
        cpu.ecx = 0x00000003; // bit 30 clear: CF comes out of the source
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x00000004), cpu.eax);
        try testing.expect(!cpu.flags.getCF());
    }
}

test "execute: IDIV truncates toward zero and halts on a quotient overflow" {
    // F7 F9 = IDIV ECX
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..3], &[_]u8{ 0xF7, 0xF9, 0xF4 });

    // -7 / 2: the quotient truncates toward zero and the remainder keeps the
    // sign of the dividend, as on real hardware.
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0xFFFFFFF9; // -7
        cpu.edx = 0xFFFFFFFF; // sign-extended dividend, as CDQ leaves it
        cpu.ecx = 2;
        run(&cpu);
        try testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), cpu.eax);
        try testing.expectEqual(@as(u32, @bitCast(@as(i32, -1))), cpu.edx);
    }

    // INT32_MIN / -1 cannot be represented in EAX, so the CPU raises #DE and
    // stops instead of wrapping.
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x80000000;
        cpu.edx = 0xFFFFFFFF;
        cpu.ecx = 0xFFFFFFFF;
        run(&cpu);
        try testing.expect(cpu.halted);
    }
}

test "execute: PUSH/POP" {
    var mem: [256]u8 = @splat(0);
    mem[0] = 0x50;
    mem[1] = 0x5B;
    mem[2] = 0xF4;

    var cpu = makeCpu(&mem);
    cpu.eax = 0xDEAD;
    cpu.esp = 200;
    run(&cpu);

    try testing.expectEqual(@as(u32, 0xDEAD), cpu.ebx);
}

test "execute: ADD and flags" {
    const status_mask = flags_mod.FLAG_CF | flags_mod.FLAG_PF | flags_mod.FLAG_AF |
        flags_mod.FLAG_ZF | flags_mod.FLAG_SF | flags_mod.FLAG_OF;
    const cases = [_]struct { lhs: u32, rhs: u32, result: u32, flags: u32 }{
        .{ .lhs = 2, .rhs = 5, .result = 7, .flags = 0 },
        .{ .lhs = 0x7FFFFFFF, .rhs = 0x7FFFFFFF, .result = 0xFFFFFFFE, .flags = flags_mod.FLAG_OF | flags_mod.FLAG_SF | flags_mod.FLAG_AF },
        .{ .lhs = 0x80000000, .rhs = 0x80000000, .result = 0, .flags = flags_mod.FLAG_OF | flags_mod.FLAG_CF | flags_mod.FLAG_ZF | flags_mod.FLAG_PF },
    };

    for (cases) |case| {
        var mem: [256]u8 = @splat(0);
        mem[0] = 0x05;
        std.mem.writeInt(u32, mem[1..5], case.rhs, .little);
        mem[5] = 0x3D;
        std.mem.writeInt(u32, mem[6..10], case.result, .little);
        mem[10] = 0xF4;

        var cpu = makeCpu(&mem);
        cpu.eax = case.lhs;
        cpu.esp = 200;
        cpu.flags.fromEflags(status_mask ^ case.flags);
        step1(&cpu);

        try testing.expectEqual(@as(u32, 5), cpu.eip);
        try testing.expectEqual(case.result, cpu.eax);
        try testing.expectEqual(case.flags, cpu.flags.toEflags() & status_mask);

        step1(&cpu);
        try testing.expectEqual(@as(u32, 10), cpu.eip);
        try testing.expectEqual(case.result, cpu.eax);
        try testing.expectEqual(flags_mod.FLAG_ZF | flags_mod.FLAG_PF, cpu.flags.toEflags() & status_mask);

        step1(&cpu);
        try testing.expect(cpu.halted);
        try testing.expectEqual(@as(u32, 11), cpu.eip);
    }
}

test "execute: CALL and RET" {
    var mem: [256]u8 = @splat(0);
    // 0x00: CALL +5 (E8 05 00 00 00) — target = 0x00 + 5 + 5 = 0x0A
    mem[0] = 0xE8;
    mem[1] = 0x05;
    mem[2] = 0x00;
    mem[3] = 0x00;
    mem[4] = 0x00;
    // 0x05: HLT (this is where we return to)
    mem[5] = 0xF4;
    // 0x0A: MOV EAX, 42 (B8 2A 00 00 00)
    mem[10] = 0xB8;
    mem[11] = 0x2A;
    mem[12] = 0x00;
    mem[13] = 0x00;
    mem[14] = 0x00;
    // 0x0F: RET (C3)
    mem[15] = 0xC3;

    var cpu = makeCpu(&mem);
    cpu.esp = 200;
    run(&cpu);

    try testing.expectEqual(@as(u32, 42), cpu.eax);
    try testing.expectEqual(@as(u32, 6), cpu.eip); // stopped at HLT (0x05), eip advanced to 0x06
}

test "execute: conditional jump" {
    const cases = [_]struct { rhs: u32, zero: bool, result: u32 }{
        .{ .rhs = 42, .zero = true, .result = 42 },
        .{ .rhs = 43, .zero = false, .result = 1 },
    };
    for (cases) |case| {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..10], &[_]u8{ 0x39, 0xD8, 0x74, 0x05, 0xB8, 0x01, 0x00, 0x00, 0x00, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 42;
        cpu.ebx = case.rhs;
        cpu.esp = 200;

        for (0..4) |_| {
            if (cpu.halted) break;
            step1(&cpu);
        }
        try testing.expect(cpu.halted);
        try testing.expectEqual(@as(u32, 10), cpu.eip);
        try testing.expectEqual(case.result, cpu.eax);
        try testing.expectEqual(case.zero, cpu.flags.getZF());
    }
}

test "execute: LEA" {
    var mem: [256]u8 = @splat(0);
    // LEA EAX, [EBX+ECX*4+0x10]  =>  8D 44 8B 10
    mem[0] = 0x8D;
    mem[1] = 0x44;
    mem[2] = 0x8B;
    mem[3] = 0x10;
    mem[4] = 0xF4;

    var cpu = makeCpu(&mem);
    cpu.ebx = 0x100;
    cpu.ecx = 0x08;
    cpu.esp = 200;
    run(&cpu);

    // Expected: 0x100 + 0x08*4 + 0x10 = 0x100 + 0x20 + 0x10 = 0x130
    try testing.expectEqual(@as(u32, 0x130), cpu.eax);
}

test "execute: DIV stops on a quotient wider than the destination" {
    // F6 F1 = DIV CL. AX / CL with CL = 1 and AX = 0xFFFF has a quotient of
    // 0xFFFF, which does not fit in AL, so hardware raises #DE.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..8], &[_]u8{ 0xB9, 0x01, 0x00, 0x00, 0x00, 0xF6, 0xF1, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.eax = 0xFFFF;
    run(&cpu);
    try testing.expect(cpu.halted);
    // Stopped on the DIV itself, not on the HLT that follows it at 7.
    try testing.expectEqual(@as(u32, 7), cpu.eip);
    try testing.expectEqual(@as(u32, 0xFFFF), cpu.eax & 0xFFFF);

    // The in-range case still divides: AX = 0x0100, CL = 2 gives AL = 0x80.
    var mem2: [256]u8 = @splat(0);
    @memcpy(mem2[0..8], &[_]u8{ 0xB9, 0x02, 0x00, 0x00, 0x00, 0xF6, 0xF1, 0xF4 });
    var cpu2 = makeCpu(&mem2);
    cpu2.eax = 0x0100;
    run(&cpu2);
    try testing.expectEqual(@as(u32, 0x80), cpu2.eax & 0xFF);
    try testing.expectEqual(@as(u32, 0x00), (cpu2.eax >> 8) & 0xFF);
}

test "execute: CWD writes only DX" {
    // 66 99 = CWD, which sign-extends AX into DX and leaves the upper half
    // of EDX alone.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..3], &[_]u8{ 0x66, 0x99, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.eax = 0x00008000;
    cpu.edx = 0xDEADBEEF;
    run(&cpu);
    try testing.expectEqual(@as(u32, 0xDEADFFFF), cpu.edx);
}

test "execute: BT r/m16, imm8 masks the bit index to 16" {
    // 66 0F BA F0 11 = BTR AX, 17, which addresses bit 1 of a 16-bit operand.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..6], &[_]u8{ 0x66, 0x0F, 0xBA, 0xF0, 0x11, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.eax = 0x0000FFFF;
    run(&cpu);
    try testing.expectEqual(@as(u32, 0x0000FFFD), cpu.eax);
}

test "execute: SHLD word form counts in 0 to 15" {
    // 66 0F A4 C8 14 = SHLD AX, CX, 20. A 16-bit form masks the count to 4.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..6], &[_]u8{ 0x66, 0x0F, 0xA4, 0xC8, 0x14, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.eax = 0x00001234;
    cpu.ecx = 0x000000FF;
    run(&cpu);
    // (AX << 4) | (CX >> 12) = 0x2340.
    try testing.expectEqual(@as(u32, 0x00002340), cpu.eax);
}

test "execute: REP MOVSB with EDI one past ESI replicates the first byte" {
    // F3 A4 = REP MOVSB. Byte-at-a-time order makes an overlapping forward
    // copy a fill, which guest code relies on; a memmove would shift instead.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..3], &[_]u8{ 0xF3, 0xA4, 0xF4 });
    mem[0x10] = 0xAB;
    var cpu = makeCpu(&mem);
    cpu.esi = 0x10;
    cpu.edi = 0x11;
    cpu.ecx = 4;
    run(&cpu);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xAB, 0xAB, 0xAB, 0xAB, 0xAB }, mem[0x10..0x15]);
    try testing.expectEqual(@as(u32, 0), cpu.ecx);
}

test "execute: MOVSW moves a word, not a dword" {
    // 66 A5 = MOVSW. The 0x66 prefix halves the element size.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..3], &[_]u8{ 0x66, 0xA5, 0xF4 });
    mem[0x10] = 0xBB;
    mem[0x11] = 0xAA;
    var cpu = makeCpu(&mem);
    cpu.esi = 0x10;
    cpu.edi = 0x20;
    cpu.ecx = 1;
    run(&cpu);
    try testing.expectEqual(@as(u8, 0xBB), mem[0x20]);
    try testing.expectEqual(@as(u8, 0xAA), mem[0x21]);
    // The third and fourth source bytes must not be copied.
    try testing.expectEqual(@as(u8, 0x00), mem[0x22]);
    try testing.expectEqual(@as(u32, 0x12), cpu.esi);
    try testing.expectEqual(@as(u32, 0x22), cpu.edi);
    // Without a REP prefix MOVSW does not touch ECX.
    try testing.expectEqual(@as(u32, 1), cpu.ecx);
}

test "execute: 66-prefixed MOVZX/MOVSX/CMOV/BSF narrow only the destination" {
    // 66 0F B6 C0 = MOVZX AX, AL. Upper half of EAX survives.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..5], &[_]u8{ 0x66, 0x0F, 0xB6, 0xC0, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD12FF;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEAD00FF), cpu.eax);
    }
    // 66 0F BE C0 = MOVSX AX, AL on 0x80 -> 0xFF80 in AX only.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..5], &[_]u8{ 0x66, 0x0F, 0xBE, 0xC0, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD1280;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEADFF80), cpu.eax);
    }
    // 66 0F BF D8 = MOVSX BX, AX on AX=0x8000 -> BX=0x8000, EAX untouched.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..5], &[_]u8{ 0x66, 0x0F, 0xBF, 0xD8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD8000;
        cpu.ebx = 0x12345678;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x12348000), cpu.ebx);
        try testing.expectEqual(@as(u32, 0xDEAD8000), cpu.eax);
    }
    // 31 D2 = XOR EDX,EDX (ZF=1); 66 0F 44 C8 = CMOVZ CX, EAX. Only CX
    // changes; the upper half of ECX and all of EAX survive.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..7], &[_]u8{ 0x31, 0xD2, 0x66, 0x0F, 0x44, 0xC8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD1234;
        cpu.ecx = 0xBEEF5678;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xBEEF1234), cpu.ecx);
    }
    // 66 0F BC C0 = BSF AX, EAX on 0xF0 -> AX=4, upper EAX preserved.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..5], &[_]u8{ 0x66, 0x0F, 0xBC, 0xC0, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD00F0;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEAD0004), cpu.eax);
    }
    // 0F B7 C8 = MOVZX ECX, AX (no 66): only AX feeds the zero-extension,
    // so the upper half of EAX must not leak into ECX.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0x0F, 0xB7, 0xC8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD00F0;
        cpu.ecx = 0x11112222;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x000000F0), cpu.ecx);
    }
}

test "execute: 66-prefixed IMUL reg, r/m, imm sign-extends per width" {
    // 66 69 C1 02 00 = IMUL AX, CX, 2 on CX=0xFFFF (-1 as i16):
    // result 0xFFFE in AX only; upper halves preserved. The signed
    // AND this form used to do trapped in debug builds.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..6], &[_]u8{ 0x66, 0x69, 0xC1, 0x02, 0x00, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD1234;
        cpu.ecx = 0xBEEFFFFF;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEADFFFE), cpu.eax);
    }
    // 69 C1 FF FF FF FF = IMUL EAX, ECX, -1 on ECX=2 -> EAX=0xFFFFFFFE.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..7], &[_]u8{ 0x69, 0xC1, 0xFF, 0xFF, 0xFF, 0xFF, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD1234;
        cpu.ecx = 2;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xFFFFFFFE), cpu.eax);
    }
}

test "execute: word ALU reads and writes only the low 16 bits" {
    // 66 01 C8 = ADD AX, CX. CX upper bits and EAX upper bits stay out.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0x66, 0x01, 0xC8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD0001;
        cpu.ecx = 0xBEEF0002;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEAD0003), cpu.eax);
        try testing.expectEqual(@as(u32, 0xBEEF0002), cpu.ecx);
    }
    // 66 F7 F1 = DIV CX. DX:AX=0x00010000 / 2 -> AX=0x8000, DX=0; the
    // upper halves of EAX/EDX are untouched.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0x66, 0xF7, 0xF1, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD0000;
        cpu.edx = 0xBEEF0001;
        cpu.ecx = 0xCAFE0002;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEAD8000), cpu.eax);
        try testing.expectEqual(@as(u32, 0xBEEF0000), cpu.edx);
    }
}

test "execute: 66-prefixed INC/XCHG/BSWAP/CMPXCHG narrow to 16 bits" {
    // 66 41 = INC CX (0xFFFF -> 0x0000), upper ECX preserved.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x66, 0x41, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.ecx = 0xBEEFFFFF;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xBEEF0000), cpu.ecx);
    }
    // 66 91 = XCHG AX, CX.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x66, 0x91, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xDEAD1234;
        cpu.ecx = 0xBEEF5678;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xDEAD5678), cpu.eax);
        try testing.expectEqual(@as(u32, 0xBEEF1234), cpu.ecx);
    }
    // 66 0F C9 = BSWAP CX swaps only CX.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..4], &[_]u8{ 0x66, 0x0F, 0xC9, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.ecx = 0xBEEF1234;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xBEEF3412), cpu.ecx);
    }
    // 66 0F B1 C8 = CMPXCHG AX, CX with AX == CX-low matches: writes CX low.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..5], &[_]u8{ 0x66, 0x0F, 0xB1, 0xC8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xAAAA1234;
        cpu.ecx = 0xBBBB1234;
        run(&cpu);
        // Match writes the source value; registers keep their upper halves.
        try testing.expectEqual(@as(u32, 0xAAAA1234), cpu.eax);
    }
}

test "execute: MOV segment register transfers cover FS/GS and ignore invalid encodings" {
    // 8C E8 = MOV AX, GS (ModRM reg=5); 8C E0 = MOV AX, FS (reg=4).
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x8C, 0xE8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.gs = 0xBEEF;
        cpu.eax = 0xFFFF0000;
        run(&cpu);
        // Operand is 16-bit (decoder sets op_size=.word for 8C): AX gets
        // GS, upper half of EAX preserved.
        try testing.expectEqual(@as(u32, 0xFFFFBEEF), cpu.eax);
    }
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x8C, 0xE0, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.fs = 0xCAFE;
        cpu.eax = 0xFFFF0000;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0xFFFFCAFE), cpu.eax);
    }
    // 8C F0 = MOV AX, <reg=6> is an invalid segment encoding: no-op.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x8C, 0xF0, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x1234;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x1234), cpu.eax);
        try testing.expect(cpu.halted);
    }
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x8C, 0xF8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x1234;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x1234), cpu.eax);
        try testing.expect(cpu.halted);
    }
    // 8E E8 = MOV GS, AX (reg=5).
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x8E, 0xE8, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x0BAD;
        run(&cpu);
        try testing.expectEqual(@as(u16, 0x0BAD), cpu.gs);
    }
    // 8E F0 = MOV <reg=6>, AX is invalid: GS unchanged.
    {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0x8E, 0xF0, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0x0BAD;
        cpu.gs = 0x1111;
        run(&cpu);
        try testing.expectEqual(@as(u16, 0x1111), cpu.gs);
        try testing.expect(cpu.halted);
    }
}

test "execute: REP STOSW handles ECX=1 and repeated AX without out-of-bounds" {
    // 66 F3 AB = REP STOSW; F4 = HLT
    var mem: [64]u8 = @splat(0xAA);
    @memcpy(mem[0..4], &[_]u8{ 0x66, 0xF3, 0xAB, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.eax = 0xDEADBEEF;
    cpu.edi = 16;
    cpu.ecx = 1;
    run(&cpu);
    try testing.expectEqual(@as(u32, 0), cpu.ecx);
    try testing.expectEqual(@as(u32, 18), cpu.edi);
    try testing.expectEqual(@as(u8, 0xEF), mem[16]);
    try testing.expectEqual(@as(u8, 0xBE), mem[17]);
    try testing.expectEqual(@as(u8, 0xAA), mem[18]);

    // Multi-word non-uniform fill: writes repeated AX (not EAX).
    cpu = makeCpu(&mem);
    cpu.eax = 0x11223344;
    cpu.edi = 20;
    cpu.ecx = 3;
    run(&cpu);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x44, 0x33, 0x44, 0x33, 0x44, 0x33 }, mem[20..26]);
    try testing.expectEqual(@as(u8, 0xAA), mem[26]);
}

test "execute: REPNZ SCASB and REPZ CMPSB bulk paths match exact flags and pointers" {
    // F2 AE = REPNZ SCASB; F4 = HLT
    {
        var mem: [64]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0xF2, 0xAE, 0xF4 });
        @memcpy(mem[16..22], "hello\x00");
        var cpu = makeCpu(&mem);
        cpu.eax = 0;
        cpu.edi = 16;
        cpu.ecx = 32;
        run(&cpu);
        try testing.expectEqual(@as(u32, 22), cpu.edi);
        try testing.expectEqual(@as(u32, 26), cpu.ecx);
        try testing.expect(cpu.flags.getZF());
    }
    // Not found case: scans all ECX bytes, clears ZF, sets flags from last byte.
    {
        var mem: [64]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0xF2, 0xAE, 0xF4 });
        @memcpy(mem[16..20], "abcd");
        var cpu = makeCpu(&mem);
        cpu.eax = 'z';
        cpu.edi = 16;
        cpu.ecx = 4;
        run(&cpu);
        try testing.expectEqual(@as(u32, 20), cpu.edi);
        try testing.expectEqual(@as(u32, 0), cpu.ecx);
        try testing.expect(!cpu.flags.getZF());
    }
    // F3 A6 = REPZ CMPSB; F4 = HLT (mismatch at index 3)
    {
        var mem: [64]u8 = @splat(0);
        @memcpy(mem[0..3], &[_]u8{ 0xF3, 0xA6, 0xF4 });
        @memcpy(mem[16..22], "abcXef");
        @memcpy(mem[32..38], "abcYef");
        var cpu = makeCpu(&mem);
        cpu.esi = 16;
        cpu.edi = 32;
        cpu.ecx = 6;
        run(&cpu);
        try testing.expectEqual(@as(u32, 20), cpu.esi);
        try testing.expectEqual(@as(u32, 36), cpu.edi);
        try testing.expectEqual(@as(u32, 2), cpu.ecx);
        try testing.expect(!cpu.flags.getZF());
        try testing.expect(cpu.flags.getCF()); // 'X' < 'Y'
    }
}
