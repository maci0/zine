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
const sse = @import("sse.zig");
const fpu = @import("fpu.zig");
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const profiler = @import("../profiler.zig");
const x86_memory = @import("memory.zig");
const exception = @import("exception.zig");

const Cpu = cpu_mod.Cpu;
pub const DecodeCache = decode_cache.DecodeCache(Handler, selectHandler);
const Instruction = decoder.Instruction;
const OpKind = decoder.OpKind;
const OpSize = flags_mod.OpSize;
const FlagOp = flags_mod.FlagOp;
const Segment = cpu_mod.Segment;

// Entry point

/// Continually executes instructions in the provided CPU context until the `halted` flag is set.
/// The decode cache lives here, not on `Cpu`: cpu.zig is the low-level
/// register/state module every stub imports, and embedding the cache
/// there pulled decoder.zig (via decode_cache.zig) into all of them.
/// Callers that drive `step` directly (tests)
/// pass their own cache; `run` owns one for the whole dispatch.
pub fn run(cpu: *Cpu) void {
    var cache: DecodeCache = undefined;
    cache.reset();
    while (!cpu.halted) stepInline(cpu, &cache);
}

/// Executes a single x86 instruction at the current EIP.
pub fn step(cpu: *Cpu, cache: *DecodeCache) void {
    stepInline(cpu, cache);
}

inline fn stepInline(cpu: *Cpu, cache: *DecodeCache) void {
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

    const code = cpu.memory.readArray(16, eip) orelse return haltUnmapped(cpu, eip);
    const entry = cache.lookupEntry(eip, code) orelse decodeInto(cache, eip, code) orelse {
        log.err("x86: zero-length instruction at 0x{X} (byte 0x{X:0>2})", .{ eip, code[0] });
        cpu.halted = true;
        return;
    };
    const insn = &entry.insn;

    // Advance EIP past the instruction before execution —
    // branch instructions will override this.
    const fallthrough_eip = eip +% insn.length;
    cpu.eip = fallthrough_eip;

    if (trace.enable_instructions) {
        trace.print("x86: [EIP={X:0>8}] opcode={X:0>2} len={d} EAX={X}\n", .{ eip, insn.opcode, insn.length, cpu.eax });
    }

    profiler.tickInsn(eip, insn.opcode);

    entry.handler(cpu, insn);

    // Branch fusion: fuse fallthrough instruction + conditional jump.
    // Skip when halted or when the instruction branched away from fallthrough_eip.
    // Reuse the live 16-byte fetch window when it already covers the Jcc bytes
    // instead of paying another readSlice translation on every step.
    if (cpu.halted or cpu.eip != fallthrough_eip) return;
    const len: usize = insn.length;
    const next = if (len + 2 <= 16) code[len..][0..2] else cpu.memory.readArray(2, fallthrough_eip) orelse return;
    // Short form: 7x rel8. Near form: 0F 8x rel32.
    const near = next[0] == 0x0F;
    const cc_byte = if (near) next[1] else next[0];
    if (cc_byte & 0xF0 != if (near) @as(u8, 0x80) else 0x70) return;
    const rel: u32 = if (!near)
        @bitCast(@as(i32, @as(i8, @bitCast(next[1]))))
    else blk: {
        const bytes = if (len + 6 <= 16) code[len + 2 ..][0..4] else cpu.memory.readArray(4, fallthrough_eip +% 2) orelse return;
        break :blk std.mem.readInt(u32, bytes, .little);
    };
    cpu.eip = fallthrough_eip +% if (near) @as(u32, 6) else 2;

    if (trace.enable_instructions) {
        trace.print("x86: [EIP={X:0>8}] fused {s} {X:0>2}\n", .{ fallthrough_eip, if (near) "near Jcc 0F" else "short Jcc", cc_byte });
    }
    profiler.tickInsn(fallthrough_eip, if (near) 0x0F00 | @as(u16, cc_byte) else cc_byte);

    if (cpu.flags.evaluateCC(@truncate(cc_byte))) cpu.eip +%= rel;
}

noinline fn haltUnmapped(cpu: *Cpu, eip: u32) void {
    log.err("x86: EIP 0x{X} out of bounds", .{eip});
    cpu.halted = true;
}

/// Decodes the instruction at `eip` into its cache slot; null when nothing
/// decodes there.
noinline fn decodeInto(cache: *DecodeCache, eip: u32, code: *const [16]u8) ?*const DecodeCache.Entry {
    const insn = decoder.decode(code);
    return if (insn.length > 0) cache.storeInsn(eip, code, insn) else null;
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
        // Pattern 1: CALL dword ptr [IAT_slot] → FF 15 [addr32]
        const iat_slot = indirectSlot(cpu, ret_addr - 6, 0x15) orelse blk: {
            // Pattern 2: CALL rel32 (E8) → JMP [IAT_slot] (FF 25)
            // Common PE pattern: E8 calls a thunk that does FF 25 [IAT_slot]
            const bytes = cpu.memory.readSlice(ret_addr - 5, 5) orelse break :blk null;
            if (bytes[0] != 0xE8) break :blk null;
            const thunk_addr = ret_addr +% std.mem.readInt(u32, bytes[1..5], .little);
            // Guard: only read if thunk_addr is in a plausible PE code range
            // In native_linear mode, readSlice never returns null and would
            // SIGSEGV on unmapped memory.
            if (thunk_addr < 0x10000 or thunk_addr >= 0x70000000) break :blk null;
            break :blk indirectSlot(cpu, thunk_addr, 0x25);
        };
        if (iat_slot) |slot| {
            if (thunks.lookupUnresolvedName_bySlot(slot)) |name| {
                log.fatal("Unimplemented Win32 API: {s} (called from guest 0x{X})", .{ name, ret_addr });
            }
        }
    }

    // Call the native function through a generic function pointer.
    // Single lookup to get both calling convention and param count.
    const import_info = thunks.getImportInfo(target_addr);
    if (import_info.helper) |helper| return helper.run(cpu, ret_addr);
    const call = thunks.callStub(import_info.call_addr, import_info.typed_call, import_info.conv, import_info.param_bytes, args, cpu.ecx);
    const result = call.value.eax;

    call.value.store(cpu);
    cpu.eip = ret_addr;

    // Adjust guest ESP for callee cleanup: the PE code expects a stdcall or
    // thiscall callee to have popped its stack parameters.
    const cleanup = call.pop;

    if (trace.enable_tracing) {
        // Try to identify the function name for unresolved imports.
        // The guest code before ret_addr may have FF 15 [IAT_slot].
        const slot = if (ret_addr >= 6) indirectSlot(cpu, ret_addr - 6, 0x15) else null;
        const func_name = if (slot) |s| thunks.lookupUnresolvedName_bySlot(s) else null;
        if (func_name) |name| {
            trace.print("x86_execute: Native call to {X:0>8} [{s}] (cleanup={d} conv={t}) ret={X}\n", .{ target_addr, name, cleanup, import_info.conv, result });
        } else {
            trace.print("x86_execute: Native call to {X:0>8} (cleanup={d} conv={t}) ret={X}\n", .{ target_addr, cleanup, import_info.conv, result });
        }
    }

    // cdecl: the guest's own `add esp, N` cleans up, so `cleanup` is 0.
    cpu.esp +%= cleanup;
}

/// The address operand of the `FF modrm [addr32]` instruction at `addr`
/// (`FF 15` CALL, `FF 25` JMP); null when another one is there.
fn indirectSlot(cpu: *const Cpu, addr: u32, modrm: u8) ?u32 {
    const bytes = cpu.memory.readSlice(addr, 6) orelse return null;
    if (bytes[0] != 0xFF or bytes[1] != modrm) return null;
    return std.mem.readInt(u32, bytes[2..6], .little);
}

/// Executes an x87 instruction (D8 to DF).
inline fn executeFpu(cpu: *Cpu, insn: *const Instruction, comptime opcode: u8, comptime reg: u3, comptime memory: bool) void {
    const st = &cpu.fpu;
    // FNSTENV, FNSTCW, FNSAVE, FNSTSW and DB E0 to DB E4 (FNCLEX, FNINIT) leave
    // a pending exception for later.
    const waits = switch (opcode) {
        0xD9, 0xDD => !memory or reg < 6,
        0xDB, 0xDF => memory or reg != 4,
        else => true,
    };
    if (waits and st.status_word & 0x80 != 0) return raiseX87(cpu, insn);
    if (memory) {
        const addr = cpu.effectiveAddress(insn);
        switch (@as(u6, @truncate(opcode)) << 3 | reg) {
            // D8, DA, DC, DE: arithmetic with m32, i32, m64 and i16
            0x00...0x07 => fpuArithSt0(cpu, reg, st.load(f32, cpu.memory.read32(addr))),
            0x10...0x17 => fpuArithSt0(cpu, reg, @floatFromInt(@as(i32, @bitCast(cpu.memory.read32(addr))))),
            0x20...0x27 => fpuArithSt0(cpu, reg, st.load(f64, readDwordPair(cpu, addr))),
            0x30...0x37 => fpuArithSt0(cpu, reg, @floatFromInt(@as(i16, @bitCast(cpu.memory.read16(addr))))),
            // D9
            0x08 => st.push(st.load(f32, cpu.memory.read32(addr))), // FLD m32
            0x0A, 0x0B => { // FST/FSTP m32
                cpu.memory.write32(addr, @bitCast(st.store(f32, st.operand(0))));
                if (reg == 3) st.drop();
            },
            0x0C => loadFpuEnv(cpu, addr), // FLDENV
            0x0D => st.setControlWord(cpu.memory.read16(addr)), // FLDCW
            0x0E => { // FNSTENV
                storeFpuEnv(cpu, addr);
                st.setControlWord(st.control_word | 0x3F);
            },
            0x0F => cpu.memory.write16(addr, st.control_word), // FNSTCW
            // DB
            0x18 => st.push(@floatFromInt(@as(i32, @bitCast(cpu.memory.read32(addr))))), // FILD m32
            0x19...0x1B => cpu.memory.write32(addr, @bitCast(fpuStoreInt(i32, st, reg))), // FISTTP/FIST/FISTP m32
            0x1D => st.push(readExtended(cpu, addr)), // FLD m80
            0x1F => writeExtended(cpu, addr, st.pop()), // FSTP m80
            // DD
            0x28 => st.push(st.load(f64, readDwordPair(cpu, addr))), // FLD m64
            0x29 => writeDwordPair(cpu, addr, @bitCast(fpuStoreInt(i64, st, reg))), // FISTTP m64
            0x2A, 0x2B => { // FST/FSTP m64
                writeDwordPair(cpu, addr, @bitCast(st.store(f64, st.operand(0))));
                if (reg == 3) st.drop();
            },
            0x2C => { // FRSTOR
                loadFpuEnv(cpu, addr);
                for (0..8) |i| st.stack[st.top +% @as(u3, @intCast(i))] = @bitCast(readExtended(cpu, addr +% 28 +% @as(u32, @intCast(i * 10))));
            },
            0x2E => { // FNSAVE
                storeFpuEnv(cpu, addr);
                for (0..8) |i| writeExtended(cpu, addr +% 28 +% @as(u32, @intCast(i * 10)), st.st(@intCast(i)));
                st.init();
            },
            0x2F => cpu.memory.write16(addr, st.getStatusWord()), // FNSTSW [mem]
            // DF
            0x38 => st.push(@floatFromInt(@as(i16, @bitCast(cpu.memory.read16(addr))))), // FILD m16
            0x39...0x3B => cpu.memory.write16(addr, @bitCast(fpuStoreInt(i16, st, reg))), // FISTTP/FIST/FISTP m16
            0x3C => st.push(readPackedDecimal(cpu, addr)), // FBLD
            0x3D => st.push(@floatFromInt(@as(i64, @bitCast(readDwordPair(cpu, addr))))), // FILD m64
            0x3E => writePackedDecimal(cpu, addr, st.pop()), // FBSTP
            0x3F => writeDwordPair(cpu, addr, @bitCast(fpuStoreInt(i64, st, reg))), // FISTP m64
            else => exception.raise(cpu, insn, exception.illegal_instruction), // D9 /1, DB /4 and /6, DD /5
        }
        return;
    }

    const i = insn.op0_reg;
    switch (@as(u6, @truncate(opcode)) << 3 | reg) {
        0x00...0x07 => fpuArithSt0(cpu, reg, st.operand(i)), // D8
        // D9
        0x08 => st.push(st.operand(i)), // FLD ST(i)
        0x09, 0x29, 0x39 => { // FXCH, and its DD C8 and DF C8 aliases
            const t = st.operand(0);
            st.setSt(0, st.operand(i));
            st.setSt(i, t);
        },
        0x0A => if (i != 0) exception.raise(cpu, insn, exception.illegal_instruction), // FNOP (D9 D0)
        0x0C => switch (i) {
            0 => st.setSt(0, -st.operand(0)), // FCHS
            1 => st.setSt(0, @abs(st.operand(0))), // FABS
            4 => st.compare(0, false), // FTST
            5 => st.examine(), // FXAM
            else => exception.raise(cpu, insn, exception.illegal_instruction),
        },
        0x0D => if (i < 7) st.push(fpu.constant(i, st.rounding())) else exception.raise(cpu, insn, exception.illegal_instruction), // FLD1 to FLDZ
        0x0E, 0x0F => st.transcendental(@as(u4, @intFromBool(reg == 7)) << 3 | i),
        // FCMOVcc on B, E, BE, U (DA) and their negations (DB)
        0x10...0x13 => fpuMoveIf(cpu, i, reg, true),
        0x18...0x1B => fpuMoveIf(cpu, i, reg, false),
        0x15 => if (i == 1) { // FUCOMPP
            st.compare(st.operand(1), true);
            st.drop();
            st.drop();
        } else exception.raise(cpu, insn, exception.illegal_instruction),
        // DB
        0x1C => switch (i) {
            0, 1, 4 => {}, // FENI, FDISI and FSETPM act only on an 8087 or 287
            2 => st.status_word &= 0x7F00, // FNCLEX
            3 => st.init(), // FNINIT
            else => exception.raise(cpu, insn, exception.illegal_instruction),
        },
        0x1D, 0x1E => fpuCompareToFlags(cpu, i, reg == 5), // FUCOMI, FCOMI
        // DC and DE store ST(0) op ST(i) in ST(i): /4 is FSUBR and /5 FSUB,
        // /6 FDIVR and /7 FDIV. DE pops. /2 and /3 alias FCOM and FCOMP,
        // except for FCOMPP (DE D9).
        0x20...0x27, 0x30...0x32, 0x34...0x37 => if (fpuArith(st, reg, st.operand(0), st.operand(i))) |r| {
            st.setSt(i, r);
            if (opcode == 0xDE) st.drop();
        } else {
            fpuArithSt0(cpu, if (opcode == 0xDE) 3 else reg, st.operand(i));
        },
        0x33 => if (i == 1) {
            fpuArithSt0(cpu, 3, st.operand(1));
            st.drop();
        } else exception.raise(cpu, insn, exception.illegal_instruction),
        // DD, and the FSTP aliases D9 D8, DF D0 and DF D8
        0x28 => st.free(i), // FFREE
        0x0B, 0x2A, 0x2B, 0x3A, 0x3B => { // FST/FSTP ST(i)
            // D9 D8 (FSTPNCE) is the one that takes an empty register.
            st.setSt(i, if (opcode == 0xD9) st.st(0) else st.operand(0));
            if (opcode != 0xDD or reg == 3) st.drop();
        },
        0x2C, 0x2D => { // FUCOM/FUCOMP
            st.compare(st.operand(i), true);
            if (reg == 5) st.drop();
        },
        // DF
        0x38 => { // FFREEP
            st.free(i);
            st.drop();
        },
        0x3C => if (i == 0) cpu.setReg16(0, st.getStatusWord()) else exception.raise(cpu, insn, exception.illegal_instruction), // FNSTSW AX
        0x3D, 0x3E => { // FUCOMIP, FCOMIP
            fpuCompareToFlags(cpu, i, reg == 5);
            st.drop();
        },
        else => exception.raise(cpu, insn, exception.illegal_instruction),
    }
}

/// FIST (/2) leaves ST(0); FISTP (/3, /7) and FISTTP (/1), which truncates,
/// pop it.
fn fpuStoreInt(comptime T: type, st: *fpu.FpuState, reg: u3) T {
    const val = st.storeInt(T, if (reg == 1) 0b11 else st.rounding(), st.operand(0));
    if (reg != 2) st.drop();
    return val;
}

/// FCMOVcc: copies ST(i) to ST(0) when the condition reads as `wanted`, and
/// faults on an empty one either way. The low two bits of the opcode extension
/// select B, E, BE and U.
fn fpuMoveIf(cpu: *Cpu, i: u3, condition: u3, wanted: bool) void {
    const cc = [_]u4{ 0x2, 0x4, 0x6, 0xA };
    const st = &cpu.fpu;
    if (st.isEmpty(0) or st.isEmpty(i)) st.setSt(0, st.stackFault(false)) else if (cpu.flags.evaluateCC(cc[condition]) == wanted) st.setSt(0, st.st(i));
}

fn fpuCompareToFlags(cpu: *Cpu, i: u3, quiet: bool) void {
    const a = cpu.fpu.operand(0);
    const b = cpu.fpu.operand(i);
    cpu.fpu.signalCompare(a, b, quiet);
    sse.compareToFlags(cpu, f80, a, b);
}

/// #MF: the exceptions that the control word unmasks, as Windows ranks them.
fn raiseX87(cpu: *Cpu, insn: *const Instruction) void {
    const unmasked = cpu.fpu.status_word & ~cpu.fpu.control_word & 0x3F;
    // Invalid, denormal, zero divide, overflow, underflow, inexact
    const codes = [_]u32{ 0xC0000090, 0xC000008D, 0xC000008E, 0xC0000091, 0xC0000093, 0xC000008F };
    const stack_check = 0xC0000092;
    exception.raise(cpu, insn, if (unmasked & 1 != 0 and cpu.fpu.status_word & 0x40 != 0) stack_check else codes[@ctz(unmasked)]);
}

fn readExtended(cpu: *const Cpu, addr: u32) f80 {
    return @bitCast(@as(u80, cpu.memory.read16(addr +% 8)) << 64 | readDwordPair(cpu, addr));
}

fn writeExtended(cpu: *Cpu, addr: u32, val: f80) void {
    const bits: u80 = @bitCast(val);
    writeDwordPair(cpu, addr, @truncate(bits));
    cpu.memory.write16(addr +% 8, @truncate(bits >> 64));
}

/// The 28-byte protected-mode environment: control, status and tag words,
/// then the last instruction and operand pointers, which are not tracked.
fn storeFpuEnv(cpu: *Cpu, addr: u32) void {
    const words = [_]u16{ cpu.fpu.control_word, cpu.fpu.getStatusWord(), cpu.fpu.fullTagWord() };
    for (0..7) |i| {
        cpu.memory.write32(addr +% @as(u32, @intCast(i * 4)), if (i < words.len) 0xFFFF0000 | @as(u32, words[i]) else 0);
    }
}

fn loadFpuEnv(cpu: *Cpu, addr: u32) void {
    cpu.fpu.setStatusWord(cpu.memory.read16(addr +% 4));
    cpu.fpu.setControlWord(cpu.memory.read16(addr));
    // Only the empty tag is told apart from the others.
    const tags = cpu.memory.read16(addr +% 8);
    cpu.fpu.used = 0;
    for (0..8) |slot| cpu.fpu.used |= @as(u8, @intFromBool(tags >> @intCast(slot * 2) & 3 != 3)) << @intCast(slot);
}

/// FBLD operand: 18 decimal digits, two to a byte, with the sign in the top
/// bit of the tenth.
fn readPackedDecimal(cpu: *const Cpu, addr: u32) f80 {
    var val: i64 = 0;
    for (0..9) |i| {
        const pair = cpu.memory.read8(addr +% 8 -% @as(u32, @intCast(i)));
        val = val * 100 + @as(i64, pair >> 4) * 10 + (pair & 0xF);
    }
    const f: f80 = @floatFromInt(val);
    return if (cpu.memory.read8(addr +% 9) & 0x80 != 0) -f else f;
}

/// FBSTP operand; a value past 18 digits stores the packed indefinite.
fn writePackedDecimal(cpu: *Cpu, addr: u32, st0: f80) void {
    const val = if (@abs(st0) < 1e18) cpu.fpu.storeInt(i64, cpu.fpu.rounding(), st0) else std.math.minInt(i64);
    const indefinite = @abs(val) >= 1_000_000_000_000_000_000;
    if (indefinite) cpu.fpu.signal(1); // invalid operation
    var rest = @abs(val);
    for (0..9) |i| {
        const pair: u8 = @intCast(rest % 100);
        rest /= 100;
        cpu.memory.write8(addr +% @as(u32, @intCast(i)), if (indefinite) (if (i == 7) 0xC0 else if (i == 8) 0xFF else 0) else pair / 10 << 4 | pair % 10);
    }
    cpu.memory.write8(addr +% 9, if (indefinite) 0xFF else if (std.math.signbit(st0)) 0x80 else 0);
}

/// Reads an m64 operand as two dwords, each bounds-checked on its own.
fn readDwordPair(cpu: *const Cpu, addr: u32) u64 {
    const lo = cpu.memory.read32(addr);
    return @as(u64, cpu.memory.read32(addr +% 4)) << 32 | lo;
}

/// Writes an m64 operand as two dwords, each bounds-checked on its own.
fn writeDwordPair(cpu: *Cpu, addr: u32, val: u64) void {
    cpu.memory.write32(addr, @truncate(val));
    cpu.memory.write32(addr +% 4, @truncate(val >> 32));
}

/// The x87 arithmetic a ModR/M `reg` field selects: FADD, FMUL, FSUB, FSUBR,
/// FDIV and FDIVR. Null for the comparisons (/2, /3).
inline fn fpuArith(st: *fpu.FpuState, reg: u3, a: f80, b: f80) ?f80 {
    return switch (reg) {
        0 => st.arith(.add, a, b),
        1 => st.arith(.mul, a, b),
        2, 3 => null,
        4 => st.arith(.sub, a, b),
        5 => st.arith(.sub, b, a),
        6 => st.arith(.div, a, b),
        7 => st.arith(.div, b, a),
    };
}

/// The forms whose destination is ST(0) (D8, and the memory forms of DA, DC
/// and DE): arithmetic, or FCOM (/2) and FCOMP (/3).
inline fn fpuArithSt0(cpu: *Cpu, reg: u3, op: f80) void {
    if (reg != 2 and reg != 3) return cpu.fpu.setSt(0, fpuArith(&cpu.fpu, reg, cpu.fpu.operand(0), op).?);
    cpu.fpu.compare(op, false);
    if (reg == 3) cpu.fpu.drop();
}

/// Applies a relative jump; a 66 prefix leaves a 16-bit EIP.
inline fn applyRel(cpu: *Cpu, insn: *const Instruction) void {
    if (insn.op0_kind == .rel) cpu.eip = (cpu.eip +% insn.imm) & insn.op_size.mask();
}

/// Runs one decoded instruction: `executeInsn` with some of the decoded
/// fields fixed at comptime, or `executeAny` with none.
const Handler = *const fn (*Cpu, *const Instruction) void;

fn executeAny(cpu: *Cpu, insn: *const Instruction) void {
    executeInsn(cpu, insn, insn.opcode);
}

/// `executeInsn` compiled for instructions whose opcode, operand kinds and
/// operand size match `shape`, so none of them is tested at run time.
fn specialized(comptime shape: Instruction) Handler {
    return struct {
        fn handler(cpu: *Cpu, insn: *const Instruction) void {
            var known = insn.*;
            known.op_size = shape.op_size;
            known.op0_kind = shape.op0_kind;
            known.op1_kind = shape.op1_kind;
            known.has_modrm = shape.has_modrm;
            known.operand_size_override = shape.operand_size_override;
            known.address16 = shape.address16;
            executeInsn(cpu, &known, shape.opcode);
        }
    }.handler;
}

/// Picks the handler for a freshly decoded instruction. The opcodes compilers
/// emit most have one per operand shape; the rest, and a 66- or 67-prefixed or
/// truncated encoding of these, share `executeAny`.
fn selectHandler(insn: *const Instruction) Handler {
    @setEvalBranchQuota(100_000);
    switch (insn.opcode) {
        inline 0x00...0x05,
        0x08...0x0D,
        0x10...0x15,
        0x18...0x1D,
        0x20...0x25,
        0x28...0x2D,
        0x30...0x35,
        0x38...0x3D,
        0x40...0x5F,
        0x68...0x6B,
        0x70...0x7F,
        0x80,
        0x81,
        0x83...0x85,
        0x88...0x8B,
        0x8D,
        0x99,
        0xA1,
        0xA3,
        0xA8,
        0xA9,
        0xB0...0xBF,
        0xC0,
        0xC1,
        0xC3,
        0xC6,
        0xC7,
        0xC9,
        0xD0,
        0xD1,
        0xD3,
        0xE8,
        0xE9,
        0xEB,
        0xF6,
        0xF7,
        0xFF,
        0x0F90...0x0F9F,
        0x0FAF,
        0x0FB6,
        0x0FB7,
        0x0FBE,
        0x0FBF,
        => |opcode| {
            // One encoding with a memory r/m operand and one with a register.
            inline for (.{ 0x00, 0xC0 }) |modrm| {
                const shape = comptime decoder.decode(&if (opcode > 0xFF)
                    .{ 0x0F, @as(u8, @truncate(opcode)), modrm } ++ @as([8]u8, @splat(0))
                else
                    .{ @as(u8, opcode), modrm } ++ @as([8]u8, @splat(0)));
                if (insn.op0_kind == shape.op0_kind and insn.op1_kind == shape.op1_kind and
                    insn.op_size == shape.op_size and insn.has_modrm == shape.has_modrm and
                    insn.operand_size_override == shape.operand_size_override and
                    insn.address16 == shape.address16) return specialized(shape);
            }
        },
        // One handler for each opcode and extension, with a memory operand and
        // with a register.
        0xD8...0xDF => if (insn.has_modrm) switch (@as(u7, @truncate(insn.opcode << 4)) | @as(u7, insn.modrm_reg) << 1 | @intFromBool(insn.op0_kind == .mem)) {
            inline else => |key| return struct {
                fn handler(cpu: *Cpu, known: *const Instruction) void {
                    executeFpu(cpu, known, 0xD8 + @as(u8, key >> 4), key >> 1 & 7, key & 1 != 0);
                }
            }.handler,
        },
        else => {},
    }
    return executeAny;
}

/// Executes one decoded instruction. `opcode` is `insn.opcode`, passed on its
/// own so `specialized` can make it comptime-known and compile a single arm.
inline fn executeInsn(cpu: *Cpu, insn: *const Instruction, opcode: u16) void {
    @setEvalBranchQuota(10_000);
    switch (opcode) {
        // NOP
        0x90 => {},

        0xF4 => cpu.halted = true,

        // INT3, INT1, INT imm8 and INTO
        0xCC => exception.raise(cpu, insn, exception.breakpoint),
        0xF1 => exception.raiseAt(cpu, cpu.eip, exception.single_step),
        0xCD => execInterrupt(cpu, insn),
        0xCE => if (cpu.flags.getOF()) exception.raise(cpu, insn, exception.integer_overflow),

        // PUSH reg (50-57), PUSH imm32/16 (68)
        0x50...0x57 => pushSized(cpu, insn.op_size, readOperand(cpu, insn, 0)),
        0x68 => pushSized(cpu, insn.op_size, insn.imm),
        // PUSH imm8 sign-extended (6A)
        0x6A => pushSized(cpu, insn.op_size, insn.imm),
        // POP reg (58-5F), POP r/m (8F /0) — e.g. POP DWORD PTR FS:[0] for
        // SEH epilogue.
        0x58...0x5F, 0x8F => writeOperand(cpu, insn, 0, popSized(cpu, insn.op_size)),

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
            execAlu(cpu, insn, @truncate(opcode >> 3), readOperand(cpu, insn, 1));
        },

        // INC reg (40-47), DEC reg (48-4F)
        0x40...0x47 => execIncDec(cpu, insn, .inc),
        0x48...0x4F => execIncDec(cpu, insn, .dec),

        // --- Group 1: ALU r/m, imm (80, 81, 83) ---
        // 0x82 is an alias of the byte form 0x80.
        0x80, 0x81, 0x82, 0x83 => if (insn.has_modrm) execAlu(cpu, insn, insn.modrm_reg, insn.imm),

        // TEST r/m, reg (84, 85) and AL/EAX, imm (A8, A9)
        0x84, 0x85, 0xA8, 0xA9 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            cpu.flags.update(.logic, insn.op_size, a & b, a, b);
        },

        // XCHG r/m, reg (86, 87)
        0x86, 0x87 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            writeOperand(cpu, insn, 0, b);
            writeOperand(cpu, insn, 1, a);
        },

        // MOV r/m, reg and reg, r/m (88-8B), MOV reg, imm (B0-BF)
        // Decoder resolves operand direction; executor always writes operand 0.
        0x88...0x8B, 0xB0...0xBF => writeOperand(cpu, insn, 0, readOperand(cpu, insn, 1)),

        // MOV r/m16, Sreg (8C)
        0x8C => if (insn.has_modrm) {
            const sreg = segmentRegister(cpu, insn.modrm_reg) orelse return exception.raise(cpu, insn, exception.illegal_instruction);
            writeOperand(cpu, insn, 0, sreg.*);
        },
        // MOV Sreg, r/m16 (8E), but for CS
        0x8E => if (insn.has_modrm) {
            const sreg = segmentRegister(cpu, insn.modrm_reg);
            if (sreg == null or sreg == &cpu.cs) return exception.raise(cpu, insn, exception.illegal_instruction);
            sreg.?.* = @truncate(readOperand(cpu, insn, 1));
        },

        // LEA reg, [mem]
        0x8D => if (insn.op1_kind == .mem) writeOperand(cpu, insn, 0, cpu.effectiveAddress(insn)) else exception.raise(cpu, insn, exception.illegal_instruction),

        // XCHG AX/EAX, reg (91-97)
        0x91...0x97 => {
            const val = readOperand(cpu, insn, 0);
            writeOperand(cpu, insn, 0, readAccumulator(cpu, insn.op_size));
            writeAccumulator(cpu, insn.op_size, val);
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
        // CDQ, and CWD, which leaves the upper half of EDX alone (99)
        0x99 => {
            const negative = readAccumulator(cpu, insn.op_size) & insn.op_size.signBit() != 0;
            writeRegSized(cpu, 2, if (negative) 0xFFFFFFFF else 0, insn.op_size);
        },

        // PUSHFD (9C), POPFD (9D) — a 66 prefix moves only the low 16 bits.
        0x9C => pushSized(cpu, insn.op_size, cpu.flags.toEflags()),
        0x9D => cpu.flags.fromEflags(popSized(cpu, insn.op_size)),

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
        0xA0, 0xA1 => writeAccumulator(cpu, insn.op_size, readMem(cpu, readMemAddr(cpu, insn, 0), insn.op_size)),
        0xA2, 0xA3 => writeMem(cpu, readMemAddr(cpu, insn, 1), readAccumulator(cpu, insn.op_size), insn.op_size),

        // String ops (A4-AF): the even opcodes are the byte forms.
        0xA4...0xA7, 0xAA...0xAF => execString(cpu, insn, if (opcode & 1 == 0) .byte else insn.op_size),

        // RET (C3)
        0xC3 => cpu.eip = popSized(cpu, insn.op_size),
        // RET imm16 (C2)
        0xC2 => {
            cpu.eip = popSized(cpu, insn.op_size);
            cpu.esp +%= insn.imm;
        },

        // MOV r/m, imm (C6 /0, C7 /0)
        0xC6, 0xC7 => writeOperand(cpu, insn, 0, insn.imm),

        // LEAVE (C9)
        0xC9 => {
            cpu.esp = cpu.ebp;
            writeRegSized(cpu, 5, popSized(cpu, insn.op_size), insn.op_size);
        },

        // Shift/Rotate Group 2 (C0,C1,D0-D3)
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => execShift(cpu, insn),

        // CALL rel32 (E8)
        0xE8 => {
            pushSized(cpu, insn.op_size, cpu.eip);
            applyRel(cpu, insn);
        },

        // JMP rel32 (E9) / JMP rel8 (EB)
        0xE9, 0xEB => applyRel(cpu, insn),

        // Jcc short (70-7F)
        0x70...0x7F => {
            const cc: u4 = @truncate(opcode);
            if (cpu.flags.evaluateCC(cc)) applyRel(cpu, insn);
        },

        // LOOPNE, LOOPE, LOOP (E0-E2): a 67 prefix counts in CX.
        0xE0...0xE2 => {
            const size: OpSize = if (insn.address16) .word else .dword;
            const count = (readRegSized(cpu, 1, size) -% 1) & size.mask();
            writeRegSized(cpu, 1, count, size);
            if (count != 0 and (opcode == 0xE2 or cpu.flags.getZF() == (opcode == 0xE1))) applyRel(cpu, insn);
        },
        // JECXZ, or JCXZ under a 67 prefix (E3)
        0xE3 => if (readRegSized(cpu, 1, if (insn.address16) .word else .dword) == 0) applyRel(cpu, insn),

        // Group 3: F6 (8-bit), F7 (32-bit)
        0xF6, 0xF7 => execGroup3(cpu, insn),

        // Group 5: FF
        0xFF => execGroup5(cpu, insn),
        // Group 4: FE (INC/DEC r/m8)
        0xFE => if (insn.has_modrm) switch (insn.modrm_reg) {
            0 => execIncDec(cpu, insn, .inc),
            1 => execIncDec(cpu, insn, .dec),
            else => exception.raise(cpu, insn, exception.illegal_instruction),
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
            const cc: u4 = @truncate(opcode);
            if (cpu.flags.evaluateCC(cc)) applyRel(cpu, insn);
        },

        // SETcc (0F 90-9F)
        0x0F90...0x0F9F => {
            const cc: u4 = @truncate(opcode);
            const val: u8 = if (cpu.flags.evaluateCC(cc)) 1 else 0;
            writeOperand(cpu, insn, 0, val);
        },

        // MOVZX r, r/m8 (0F B6) and r, r/m16 (0F B7) — `op_size` is the source
        // width; the 66 prefix narrows the destination to r16.
        0x0FB6, 0x0FB7 => writeRegDest(cpu, insn, readOperand(cpu, insn, 1)),
        // MOVSX r, r/m8 (0F BE) and r, r/m16 (0F BF)
        0x0FBE, 0x0FBF => writeRegDest(cpu, insn, @bitCast(signExtend(readOperand(cpu, insn, 1), insn.op_size))),

        // IMUL r, r/m (0F AF), IMUL r, r/m, imm32 (69) and imm8 (6B): a word
        // operand is 16-bit signed arithmetic whose low 16 bits merge back
        // into the destination register.
        0x0FAF => execImulReg(cpu, insn, readOperand(cpu, insn, 0)),
        0x69, 0x6B => execImulReg(cpu, insn, insn.imm),

        // CMOVcc (0F 40-4F)
        0x0F40...0x0F4F => {
            const cc: u4 = @truncate(opcode);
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

        // CPUID (0F A2)
        0x0FA2 => {
            cpu.eax, cpu.ebx, cpu.ecx, cpu.edx = cpuid(cpu.eax);
        },

        // BSF (0F BC), BSR (0F BD): ZF reports a zero source.
        0x0FBC, 0x0FBD => {
            const val = readOperand(cpu, insn, 1);
            if (val != 0) writeRegDest(cpu, insn, if (opcode == 0x0FBC) @ctz(val) else 31 - @as(u32, @clz(val)));
            cpu.flags.update(.logic, .dword, @intFromBool(val != 0), 0, 0);
        },

        // BT/BTS/BTR/BTC (0F A3/AB/B3/BB)
        0x0FA3, 0x0FAB, 0x0FB3, 0x0FBB => {
            const op: u2 = @truncate(opcode >> 3);
            const index = readOperand(cpu, insn, 1);
            if (insn.op0_kind == .mem) {
                // With a register index, a memory bit string spans arbitrary
                // bytes: the index is a signed offset from the operand.
                const offset = signExtend(index, insn.op_size);
                const addr = cpu.effectiveAddress(insn) +% @as(u32, @bitCast(offset >> 3));
                const result = execBitTest(cpu, op, cpu.memory.read8(addr), @truncate(index & 7));
                if (op != 0) cpu.memory.write8(addr, @truncate(result));
            } else {
                execBitTestOperand(cpu, insn, op, index);
            }
        },
        // BT/BTS/BTR/BTC r/m, imm8 (0F BA /4-7)
        0x0FBA => if (insn.has_modrm) {
            execBitTestOperand(cpu, insn, if (insn.modrm_reg < 4) 0 else @truncate(insn.modrm_reg), insn.imm);
        },

        // BSWAP (0F C8-CF) — word forms byte-swap only the low 16 bits.
        0x0FC8...0x0FCF => {
            const val = readOperand(cpu, insn, 0);
            writeOperand(cpu, insn, 0, if (insn.op_size == .word) @byteSwap(@as(u16, @truncate(val))) else @byteSwap(val));
        },

        // SHLD imm8 (0F A4) / CL (0F A5), SHRD imm8 (0F AC) / CL (0F AD)
        0x0FA4, 0x0FAC => execDoubleShift(cpu, insn, opcode == 0x0FA4, insn.imm),
        0x0FA5, 0x0FAD => execDoubleShift(cpu, insn, opcode == 0x0FA5, cpu.ecx),

        // PUSH and POP of ES, CS (PUSH alone), SS, DS, FS and GS
        0x06, 0x0E, 0x16, 0x1E, 0x0FA0, 0x0FA8 => pushSized(cpu, insn.op_size, segmentRegister(cpu, @truncate(opcode >> 3)).?.*),
        0x07, 0x17, 0x1F, 0x0FA1, 0x0FA9 => segmentRegister(cpu, @truncate(opcode >> 3)).?.* = @truncate(popSized(cpu, insn.op_size)),

        // DAA, DAS, AAA, AAS (27, 2F, 37, 3F), AAM, AAD (D4, D5)
        0x27, 0x2F => execDecimalAdjust(cpu, opcode == 0x2F),
        0x37, 0x3F => execAsciiAdjust(cpu, opcode == 0x3F),
        0xD4, 0xD5 => execAsciiScale(cpu, insn, opcode == 0xD5),

        // PUSHAD, PUSHAW (60): EAX to EDI, with ESP as it was before
        0x60 => {
            const regs = cpu.gprs().*;
            for (regs) |val| pushSized(cpu, insn.op_size, val);
        },
        // POPAD, POPAW (61): the ESP slot is skipped
        0x61 => {
            var i: u3 = 7;
            while (true) : (i -= 1) {
                const val = popSized(cpu, insn.op_size);
                if (i != 4) writeRegSized(cpu, i, val, insn.op_size);
                if (i == 0) break;
            }
        },

        // BOUND (62): the signed index must lie between the two bounds.
        0x62 => if (insn.op1_kind == .mem) {
            const addr = cpu.effectiveAddress(insn);
            const index = signExtend(readOperand(cpu, insn, 0), insn.op_size);
            const lower = signExtend(readMem(cpu, addr, insn.op_size), insn.op_size);
            const upper = signExtend(readMem(cpu, addr +% insn.op_size.bits() / 8, insn.op_size), insn.op_size);
            if (index < lower or index > upper) exception.raise(cpu, insn, exception.array_bounds_exceeded);
        } else exception.raise(cpu, insn, exception.illegal_instruction),

        // INS/OUTS — I/O port opcodes, no-op in emulation
        0x6C, 0x6D, 0x6E, 0x6F => {
            log.warn("x86: I/O port instruction 0x{X:0>2} skipped at 0x{X}", .{ opcode, cpu.eip -% insn.length });
        },

        // ENTER imm16, imm8 (C8)
        0xC8 => {
            pushSized(cpu, insn.op_size, cpu.ebp);
            const frame = cpu.esp;
            // Each nested level copies one of the caller's frame pointers.
            const level: u5 = @truncate(insn.imm >> 16);
            var outer = cpu.ebp;
            for (0..level) |i| {
                if (i + 1 == level) {
                    pushSized(cpu, insn.op_size, frame);
                } else {
                    outer -%= if (insn.op_size == .word) 2 else 4;
                    pushSized(cpu, insn.op_size, readMem(cpu, outer, insn.op_size));
                }
            }
            writeRegSized(cpu, 5, frame, insn.op_size);
            cpu.esp -%= @as(u16, @truncate(insn.imm));
        },

        // LES, LDS, LSS, LFS, LGS: an offset, then a selector
        0xC4, 0xC5, 0x0FB2, 0x0FB4, 0x0FB5 => if (insn.op1_kind == .mem) {
            const addr = cpu.effectiveAddress(insn);
            const offset = readMem(cpu, addr, insn.op_size);
            const segment = switch (opcode) {
                0xC4 => &cpu.es,
                0xC5 => &cpu.ds,
                0x0FB2 => &cpu.ss,
                0x0FB4 => &cpu.fs,
                else => &cpu.gs,
            };
            segment.* = cpu.memory.read16(addr +% insn.op_size.bits() / 8);
            writeOperand(cpu, insn, 0, offset);
        } else exception.raise(cpu, insn, exception.illegal_instruction),

        // IN/OUT (E4-E7, EC-EF) — I/O port, stub
        0xE4, 0xE5, 0xE6, 0xE7, 0xEC, 0xED, 0xEE, 0xEF => {
            log.warn("x86: I/O port instruction 0x{X:0>2} skipped at 0x{X}", .{ opcode, cpu.eip -% insn.length });
        },

        // CMC (F5)
        0xF5 => cpu.flags.toggleFlag(flags_mod.FLAG_CF),
        // WAIT/FWAIT (9B)
        0x9B => if (cpu.fpu.status_word & 0x80 != 0) raiseX87(cpu, insn),

        // XLAT (D7)
        0xD7 => {
            const addr = cpu.resolveSegmentAddress(insn.seg_override orelse .ds, (cpu.ebx +% cpu.getReg8(0)) & if (insn.address16) @as(u32, 0xFFFF) else 0xFFFFFFFF);
            cpu.setReg8(0, cpu.memory.read8(addr));
        },

        // Multi-byte NOP (0F 1F and 0F 18-1E)
        0x0F18, 0x0F19, 0x0F1A, 0x0F1B, 0x0F1C, 0x0F1D, 0x0F1E, 0x0F1F => {},

        // XADD (0F C0/C1)
        0x0FC0, 0x0FC1 => {
            const a = readOperand(cpu, insn, 0);
            const b = readOperand(cpu, insn, 1);
            const result = a +% b;
            // A memory operand is addressed with the register as it was, and
            // the sum wins when both operands are the same register.
            if (insn.op0_kind == .mem) writeOperand(cpu, insn, 0, result);
            writeOperand(cpu, insn, 1, a);
            if (insn.op0_kind == .reg) writeOperand(cpu, insn, 0, result);
            cpu.flags.update(.add, insn.op_size, result, a, b);
        },

        // CMPXCHG (0F B0/B1)
        0x0FB0, 0x0FB1 => {
            const dst = readOperand(cpu, insn, 0);
            const acc = readAccumulator(cpu, insn.op_size);
            if (acc == dst) {
                writeOperand(cpu, insn, 0, readOperand(cpu, insn, 1));
            } else {
                writeAccumulator(cpu, insn.op_size, dst);
            }
            // The flags come from the accumulator as it was before the
            // mismatch path overwrote it.
            cpu.flags.update(.sub, insn.op_size, acc -% dst, acc, dst);
        },

        // CMPXCHG8B (0F C7 /1): changes ZF alone.
        0x0FC7 => if (insn.modrm_reg == 1 and insn.op0_kind == .mem) {
            const addr = cpu.effectiveAddress(insn);
            const old = cpu.memory.load(u64, addr);
            const equal = old == readWideAccumulator(cpu, .dword);
            if (equal) {
                cpu.memory.store(u64, addr, @as(u64, cpu.ecx) << 32 | cpu.ebx);
            } else {
                writeWideAccumulator(cpu, .dword, old);
            }
            cpu.flags.assignFlags(flags_mod.FLAG_ZF, equal);
        } else exception.raise(cpu, insn, exception.illegal_instruction),

        // LAR (0F 02), LSL (0F 03): ZF tells whether the selector is one
        // user mode may look at.
        0x0F02, 0x0F03 => {
            const selector: u16 = @truncate(if (insn.op1_kind == .mem) cpu.memory.read16(cpu.effectiveAddress(insn)) else readOperand(cpu, insn, 1));
            const descriptor = describeSegment(selector);
            if (descriptor) |d| writeOperand(cpu, insn, 0, d[opcode & 1]);
            cpu.flags.assignFlags(flags_mod.FLAG_ZF, descriptor != null);
        },

        // SSE / SSE2 / MMX — dispatch to sse.zig
        // Moves, unpacks, conversions, compares, arithmetic, logic, packs
        0x0F10...0x0F17, 0x0F28...0x0F2F, 0x0F50...0x0F77, 0x0F7E, 0x0F7F => sse.execute(cpu, insn),
        // Group 15, CMPxx, shuffles, integer SIMD
        0x0FAE, 0x0FC2...0x0FC6, 0x0FD0...0x0FFE => sse.execute(cpu, insn),

        else => {
            @branchHint(.cold);
            exception.raise(cpu, insn, exception.illegal_instruction);
        },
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

inline fn readMem(cpu: *const Cpu, addr: u32, size: OpSize) u32 {
    return switch (size) {
        .byte => cpu.memory.read8(addr),
        .word => cpu.memory.read16(addr),
        .dword => cpu.memory.read32(addr),
    };
}

inline fn writeMem(cpu: *Cpu, addr: u32, val: u32, size: OpSize) void {
    switch (size) {
        .byte => cpu.memory.write8(addr, @truncate(val)),
        .word => cpu.memory.write16(addr, @truncate(val)),
        .dword => cpu.memory.write32(addr, val),
    }
}

inline fn readRegSized(cpu: *const Cpu, reg: u3, size: OpSize) u32 {
    return switch (size) {
        .byte => cpu.getReg8(reg),
        .word => cpu.getReg16(reg),
        .dword => cpu.getReg(@fromBackingInt(@intCast(reg))),
    };
}

inline fn writeRegSized(cpu: *Cpu, reg: u3, val: u32, size: OpSize) void {
    switch (size) {
        .byte => cpu.setReg8(reg, @truncate(val)),
        .word => cpu.setReg16(reg, @truncate(val)),
        .dword => cpu.setReg(@fromBackingInt(@intCast(reg)), val),
    }
}

/// AL, AX or EAX.
inline fn readAccumulator(cpu: *const Cpu, size: OpSize) u32 {
    return readRegSized(cpu, 0, size);
}

inline fn writeAccumulator(cpu: *Cpu, size: OpSize, val: u32) void {
    writeRegSized(cpu, 0, val, size);
}

/// Reads operand `idx` at `op_size`, zero-extended.
inline fn readOperand(cpu: *const Cpu, insn: *const Instruction, idx: u1) u32 {
    return switch (if (idx == 0) insn.op0_kind else insn.op1_kind) {
        .none => 0,
        .reg => readRegSized(cpu, if (idx == 0) insn.op0_reg else insn.op1_reg, insn.op_size),
        .mem => readMem(cpu, cpu.effectiveAddress(insn), insn.op_size),
        .imm, .rel => insn.imm,
    };
}

/// Writes operand `idx` at `op_size`; an immediate or absent operand is dropped.
inline fn writeOperand(cpu: *Cpu, insn: *const Instruction, idx: u1, val: u32) void {
    switch (if (idx == 0) insn.op0_kind else insn.op1_kind) {
        .reg => writeRegSized(cpu, if (idx == 0) insn.op0_reg else insn.op1_reg, val, insn.op_size),
        .mem => writeMem(cpu, cpu.effectiveAddress(insn), val, insn.op_size),
        else => {},
    }
}

/// Pushes 2 bytes for a 66-prefixed form and 4 otherwise.
inline fn pushSized(cpu: *Cpu, size: OpSize, val: u32) void {
    if (size == .word) cpu.push16(@truncate(val)) else cpu.push32(val);
}

inline fn popSized(cpu: *Cpu, size: OpSize) u32 {
    return if (size == .word) cpu.pop16() else cpu.pop32();
}

/// The segment register a ModR/M `reg` field names; null for 6 and 7.
fn segmentRegister(cpu: *Cpu, reg: u3) ?*u16 {
    return switch (@as(Segment, @fromBackingInt(reg))) {
        .es => &cpu.es,
        .cs => &cpu.cs,
        .ss => &cpu.ss,
        .ds => &cpu.ds,
        .fs => &cpu.fs,
        .gs => &cpu.gs,
        .invalid6, .invalid7 => null,
    };
}

/// The access rights and the limit of a Windows 2000 user-mode selector: flat
/// code and data, and the page of the TEB.
fn describeSegment(selector: u16) ?[2]u32 {
    return switch (selector | 3) {
        0x1B => .{ 0x00CFFB00, 0xFFFFFFFF },
        0x23 => .{ 0x00CFF300, 0xFFFFFFFF },
        0x3B => .{ 0x0040F300, 0xFFF },
        else => null,
    };
}

/// Sign-extends the low `size` bits of `val`.
inline fn signExtend(val: u32, size: OpSize) i32 {
    const unused: u5 = @intCast(32 - size.bits());
    return @as(i32, @bitCast(val << unused)) >> unused;
}

inline fn readMemAddr(cpu: *const Cpu, insn: *const Instruction, idx: u1) u32 {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    return if (kind == .mem) cpu.effectiveAddress(insn) else 0;
}

/// MUL and IMUL report overflow the same way: CF and OF both take the
/// overflowed value, and the other flags are left untouched.
fn setMulOverflow(cpu: *Cpu, overflowed: bool) void {
    cpu.flags.forceCarryOverflow(overflowed, overflowed);
}

// ALU execution

/// Executes `op0 <group> b` for the eight ALU operations, numbered as in both
/// the one-byte opcodes (bits 3-5) and Group 1's ModR/M `reg` field: ADD, OR,
/// ADC, SBB, AND, SUB, XOR, CMP. Updates flags for the operand size.
inline fn execAlu(cpu: *Cpu, insn: *const Instruction, group: u3, b: u32) void {
    const a = readOperand(cpu, insn, 0);
    const result: u32 = switch (group) {
        0 => a +% b,
        1 => a | b,
        2, 3 => blk: {
            const cf: u32 = @intFromBool(cpu.flags.getCF());
            const r = if (group == 2) a +% b +% cf else a -% b -% cf;
            cpu.flags.updateCarry(if (group == 2) .adc else .sbb, insn.op_size, r, a, b, cf);
            break :blk r;
        },
        4 => a & b,
        5, 7 => a -% b,
        6 => a ^ b,
    };
    switch (group) {
        0 => cpu.flags.update(.add, insn.op_size, result, a, b),
        1, 4, 6 => cpu.flags.update(.logic, insn.op_size, result, a, b),
        2, 3 => {}, // recorded above with the carry they consumed
        5, 7 => cpu.flags.update(.sub, insn.op_size, result, a, b),
    }
    if (group != 7) writeOperand(cpu, insn, 0, result);
}

/// INC and DEC, which leave CF alone.
inline fn execIncDec(cpu: *Cpu, insn: *const Instruction, comptime op: FlagOp) void {
    const val = readOperand(cpu, insn, 0);
    const result = if (op == .inc) val +% 1 else val -% 1;
    writeOperand(cpu, insn, 0, result);
    cpu.flags.updateIncDec(op, insn.op_size, result, val);
}

/// Signed multiply of the r/m operand by `factor` into the `reg` operand.
inline fn execImulReg(cpu: *Cpu, insn: *const Instruction, factor: u32) void {
    const product = @as(i64, signExtend(readOperand(cpu, insn, 1), insn.op_size)) * signExtend(factor, insn.op_size);
    const low: u32 = @truncate(@as(u64, @bitCast(product)));
    writeRegDest(cpu, insn, low);
    setMulOverflow(cpu, product != signExtend(low, insn.op_size));
}

/// Applies BT (0), BTS (1), BTR (2) or BTC (3) to one bit, whose old value
/// goes to CF.
fn execBitTest(cpu: *Cpu, op: u2, val: u32, bit: u5) u32 {
    const mask = @as(u32, 1) << bit;
    cpu.flags.assignFlags(flags_mod.FLAG_CF, val & mask != 0);
    return switch (op) {
        0 => val,
        1 => val | mask,
        2 => val & ~mask,
        3 => val ^ mask,
    };
}

/// Bit test within operand 0, where the index wraps at the operand size.
fn execBitTestOperand(cpu: *Cpu, insn: *const Instruction, op: u2, index: u32) void {
    const bit = index & (insn.op_size.bits() - 1);
    const result = execBitTest(cpu, op, readOperand(cpu, insn, 0), @intCast(bit));
    if (op != 0) writeOperand(cpu, insn, 0, result);
}

/// SHLD (`left`) and SHRD: shifts operand 0 by `count`, filling from operand 1.
fn execDoubleShift(cpu: *Cpu, insn: *const Instruction, left: bool, count: u32) void {
    const size = insn.op_size;
    const width = size.bits();
    // Counts of 17 to 31 are undefined for a 16-bit form and wrap to 1 to 15.
    const masked: u5 = @truncate(count);
    const n = if (size == .word and masked > 16) masked - 16 else masked;
    if (n == 0) return;
    const dst = readOperand(cpu, insn, 0);
    const src = readOperand(cpu, insn, 1);
    // CF is the last bit to leave the destination.
    if (left) {
        const pair = (@as(u64, dst) << width) | src;
        const result: u32 = @as(u32, @truncate((pair << n) >> width)) & size.mask();
        writeOperand(cpu, insn, 0, result);
        cpu.flags.updateWithCF(.shl, size, result, dst, n, dst >> @intCast(width - n) & 1 != 0);
    } else {
        const pair = (@as(u64, src) << width) | dst;
        const result: u32 = @as(u32, @truncate(pair >> n)) & size.mask();
        writeOperand(cpu, insn, 0, result);
        cpu.flags.updateWithCF(.shr, size, result, dst, n, dst >> (n - 1) & 1 != 0);
        // A count of 1 sets OF when the bit shifted in changed the sign.
        if (n == 1) cpu.flags.forceCarryOverflow(dst & 1 != 0, (dst ^ result) & size.signBit() != 0);
    }
}

/// CPUID results in EAX, EBX, ECX, EDX order; zeros for unknown leaves.
fn cpuid(leaf: u32) [4]u32 {
    return switch (leaf) {
        // Max basic CPUID leaf + vendor "GenuineIntel"
        0 => .{ 2, 0x756E6547, 0x6C65746E, 0x49656E69 },
        // Family 6, Model 3, Stepping 3 (Pentium II-ish);
        // CLFLUSH=8, LogicalProcessors=1; no SSE3/etc
        1 => .{
            0x00000633, 0x00010800, 0,
            (1 << 0) | // FPU
                (1 << 4) | // TSC
                (1 << 5) | // MSR
                (1 << 8) | // CX8
                (1 << 11) | // SEP
                (1 << 15) | // CMOV
                (1 << 23) | // MMX
                (1 << 24) | // FXSR
                (1 << 25) | // SSE
                (1 << 26), // SSE2
        },
        2 => .{ 1, 0, 0, 0 }, // Cache descriptors: one call needed
        0x80000000 => .{ 0x80000004, 0, 0, 0 }, // Max extended CPUID leaf
        0x80000002 => .{ 0x65746E49, 0x6E65206C, 0x756C6174, 0x4950206D }, // Brand string
        else => .{ 0, 0, 0, 0 },
    };
}

/// #DE, which Windows tells apart by the divisor.
fn raiseDivide(cpu: *Cpu, insn: *const Instruction, divisor: u32) void {
    exception.raise(cpu, insn, if (divisor == 0) exception.integer_divide_by_zero else exception.integer_overflow);
}

/// INT imm8. User mode reaches only the gates of 3 and 4; the others raise a
/// general protection fault, but for the two that trap into this program.
fn execInterrupt(cpu: *Cpu, insn: *const Instruction) void {
    switch (insn.imm) {
        0xFE => thunks.dispatch(cpu),
        0xFD => if (!exception.handlerReturned(cpu)) exception.raise(cpu, insn, exception.access_violation),
        3 => exception.raise(cpu, insn, exception.breakpoint),
        4 => exception.raise(cpu, insn, exception.integer_overflow),
        else => exception.raise(cpu, insn, exception.access_violation),
    }
}

/// Executes Group 3 unary/arithmetic instructions (F6, F7).
/// Handles TEST, NOT, NEG, MUL, IMUL, DIV, IDIV.
fn execGroup3(cpu: *Cpu, insn: *const Instruction) void {
    if (!insn.has_modrm) return;
    const size = insn.op_size;
    const val = readOperand(cpu, insn, 0);
    switch (insn.modrm_reg) {
        0, 1 => cpu.flags.update(.logic, size, val & insn.imm, val, insn.imm), // TEST r/m, imm
        2 => writeOperand(cpu, insn, 0, ~val), // NOT
        3 => { // NEG
            const result = 0 -% val;
            writeOperand(cpu, insn, 0, result);
            cpu.flags.update(.neg, size, result, val, 0);
        },
        4 => { // MUL
            const product = @as(u64, readAccumulator(cpu, size)) * val;
            writeWideAccumulator(cpu, size, product);
            setMulOverflow(cpu, product >> size.bits() != 0);
        },
        5 => { // IMUL (one-operand form)
            const product = @as(i64, signExtend(readAccumulator(cpu, size), size)) * signExtend(val, size);
            writeWideAccumulator(cpu, size, @bitCast(product));
            setMulOverflow(cpu, product != signExtend(@truncate(@as(u64, @bitCast(product))), size));
        },
        // A zero divisor or a quotient wider than the accumulator raises #DE;
        // the quotient is computed wide enough to see the latter.
        6 => { // DIV
            const dividend = readWideAccumulator(cpu, size);
            if (val == 0 or dividend / val > size.mask()) return raiseDivide(cpu, insn, val);
            writeWideAccumulator(cpu, size, ((dividend % val) << size.bits()) | (dividend / val));
        },
        7 => { // IDIV
            const unused: u6 = @intCast(64 - 2 * @as(u7, size.bits()));
            const dividend = @as(i64, @bitCast(readWideAccumulator(cpu, size) << unused)) >> unused;
            const divisor: i64 = signExtend(val, size);
            // Fails for a zero divisor and for INT64_MIN / -1.
            const quot = std.math.divTrunc(i64, dividend, divisor) catch std.math.maxInt(i64);
            const low: u32 = @truncate(@as(u64, @bitCast(quot)));
            if (quot != signExtend(low, size)) return raiseDivide(cpu, insn, val);
            const rem: u64 = @bitCast(@rem(dividend, divisor));
            writeWideAccumulator(cpu, size, (rem << size.bits()) | (low & size.mask()));
        },
    }
}

/// The double-width accumulator of MUL and DIV: AX, DX:AX or EDX:EAX.
fn readWideAccumulator(cpu: *const Cpu, size: OpSize) u64 {
    return switch (size) {
        .byte => cpu.getReg16(0),
        .word => @as(u32, cpu.getReg16(2)) << 16 | cpu.getReg16(0),
        .dword => @as(u64, cpu.edx) << 32 | cpu.eax,
    };
}

fn writeWideAccumulator(cpu: *Cpu, size: OpSize, val: u64) void {
    if (size == .byte) return cpu.setReg16(0, @truncate(val));
    writeRegSized(cpu, 0, @truncate(val), size);
    writeRegSized(cpu, 2, @truncate(val >> size.bits()), size);
}

/// DAA and DAS: packs AL back to two decimal digits after an addition or a
/// subtraction (`negate`) of packed values.
fn execDecimalAdjust(cpu: *Cpu, negate: bool) void {
    const al = cpu.getReg8(0);
    const low = al & 0xF > 9 or cpu.flags.getAF();
    const high = al > 0x99 or cpu.flags.getCF();
    const adjust = (if (low) @as(u8, 0x06) else 0) + (if (high) @as(u8, 0x60) else 0);
    const result = if (negate) al -% adjust else al +% adjust;
    cpu.setReg8(0, result);
    // The low digit's own carry counts even when the high one is in range.
    const cf = high or (low and if (negate) al < 0x06 else al > 0xF9);
    cpu.flags.update(.logic, .byte, result, 0, 0);
    cpu.flags.assignFlags(flags_mod.FLAG_AF, low);
    cpu.flags.assignFlags(flags_mod.FLAG_CF, cf);
}

/// AAA and AAS: leaves one decimal digit in AL and carries into AH after an
/// addition or a subtraction (`negate`).
fn execAsciiAdjust(cpu: *Cpu, negate: bool) void {
    const ax = cpu.getReg16(0);
    const carry = ax & 0xF > 9 or cpu.flags.getAF();
    const adjusted = if (!carry) ax else if (negate) ax -% 0x106 else ax +% 0x106;
    cpu.setReg16(0, adjusted & 0xFF0F);
    cpu.flags.assignFlags(flags_mod.FLAG_AF | flags_mod.FLAG_CF, carry);
}

/// AAM splits AL into digits of `base` in AH and AL, AAD (`join`) puts them
/// back together. AAM with a zero base raises #DE.
fn execAsciiScale(cpu: *Cpu, insn: *const Instruction, join: bool) void {
    const base: u8 = @truncate(insn.imm);
    if (!join and base == 0) return raiseDivide(cpu, insn, 0);
    const al = cpu.getReg8(0);
    const result: u8 = if (join) al +% cpu.getReg8(4) *% base else al % base;
    cpu.setReg8(4, if (join) 0 else al / base);
    cpu.setReg8(0, result);
    cpu.flags.update(.logic, .byte, result, 0, 0);
}

/// Executes Group 5 (FF): INC, DEC, CALL, JMP and PUSH.
fn execGroup5(cpu: *Cpu, insn: *const Instruction) void {
    if (!insn.has_modrm) return;
    switch (insn.modrm_reg) {
        0 => execIncDec(cpu, insn, .inc),
        1 => execIncDec(cpu, insn, .dec),
        2 => { // CALL r/m
            const target = readOperand(cpu, insn, 0);
            pushSized(cpu, insn.op_size, cpu.eip);
            cpu.eip = target;
        },
        4 => cpu.eip = readOperand(cpu, insn, 0), // JMP r/m
        6 => pushSized(cpu, insn.op_size, readOperand(cpu, insn, 0)),
        // Far CALL and JMP load CS, which flat code has no use for.
        3, 5, 7 => exception.raise(cpu, insn, exception.illegal_instruction),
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

    // ROL, ROR, RCL, RCR: the rotated-in source differs from a shift's,
    // so they carry their own CF/OF handling.
    if (sub_op < 4) return execRotate(cpu, insn, sub_op, val, count);

    const op: FlagOp, const result: u32 = switch (sub_op) {
        5 => .{ .shr, val >> count },
        7 => {
            const wide = signExtend(val, insn.op_size);
            const result: u32 = @as(u32, @bitCast(wide >> count));
            writeOperand(cpu, insn, 0, result);
            return cpu.flags.update(.sar, insn.op_size, result, @bitCast(wide), count);
        },
        else => .{ .shl, val << count }, // /6 is the undocumented SAL alias of /4.
    };
    writeOperand(cpu, insn, 0, result);
    cpu.flags.update(op, insn.op_size, result, val, count);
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

    const carry_in = cpu.flags.getCF();
    const prev_of = cpu.flags.getOF();
    const src = val & mask;

    // RCL/RCR rotate the value and the carry flag as one field of
    // width + 1 bits, with the value in the low bits and CF above it; ROL/ROR
    // keep CF out of the rotation.
    const wide: u64 = if (through_carry)
        @as(u64, src) | (@as(u64, @intFromBool(carry_in)) << width)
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

    writeOperand(cpu, insn, 0, result);

    // CF is the last bit rotated out: bit width-n of the source for a left
    // rotate, bit n-1 for a right one. A count that is a whole number of
    // rotations moves nothing: ROL and ROR still copy the bit that would have
    // wrapped last, and the carry is back in place for RCL and RCR.
    const cf: bool = if (n == 0) switch (sub_op) {
        0 => src & 1 != 0,
        1 => src & size.signBit() != 0,
        else => carry_in,
    } else if (sub_op == 0 or sub_op == 2)
        ((@as(u64, src) << n) >> width) & 1 != 0
    else
        ((@as(u64, src) >> (n - 1)) & 1) != 0;
    // OF is only architecturally defined for a count of one: the new MSB xor
    // the bit rotated out for a left rotate, and xor the original MSB for a
    // right one.
    const of: ?bool = if (n == 1) switch (sub_op) {
        0, 2 => ((result & size.signBit()) != 0) != cf,
        else => ((result & size.signBit()) != 0) != ((src & size.signBit()) != 0),
    } else null;

    cpu.flags.forceCarryOverflow(cf, of orelse prev_of);
}

/// Executes the string instructions (MOVS, CMPS, STOS, LODS, SCAS), one
/// element or, under a repeat prefix, ECX of them.
fn execString(cpu: *Cpu, insn: *const Instruction, size: OpSize) void {
    if (insn.address16) return execString16(cpu, insn, size);
    const elem: u32 = size.bits() / 8;
    const delta: u32 = if (cpu.flags.getDF()) 0 -% elem else elem;
    // MOVS, STOS and LODS repeat under either prefix.
    const repeated = insn.rep or insn.repne;
    // An override moves the source segment; only FS and GS have a base.
    const base = if (insn.seg_override) |seg| cpu.resolveSegmentAddress(seg, 0) else 0;
    cpu.esi +%= base;
    defer cpu.esi -%= base;
    switch (insn.opcode) {
        0xA4, 0xA5 => execMovs(cpu, repeated, size, delta),
        0xAA, 0xAB => execStos(cpu, repeated, size, delta),
        0xAC, 0xAD => {
            const count = if (repeated) cpu.ecx else 1;
            // Only the last element of a repeat stays in the accumulator.
            cpu.esi +%= count *% delta;
            if (repeated) cpu.ecx = 0;
            if (count != 0) writeAccumulator(cpu, size, readMem(cpu, cpu.esi -% delta, size));
        },
        else => execCmpsScas(cpu, insn, size, delta),
    }
}

/// `execString` under a 67 prefix, where SI, DI and CX serve and wrap on
/// their own: one element at a time, with the upper halves put back after it.
fn execString16(cpu: *Cpu, insn: *const Instruction, size: OpSize) void {
    var single = insn.*;
    single.address16 = false;
    single.rep = false;
    single.repne = false;
    const repeated = insn.rep or insn.repne;
    while (!repeated or cpu.getReg16(1) != 0) {
        const upper = [2]u32{ cpu.esi & 0xFFFF0000, cpu.edi & 0xFFFF0000 };
        cpu.esi &= 0xFFFF;
        cpu.edi &= 0xFFFF;
        execString(cpu, &single, size);
        cpu.esi = upper[0] | (cpu.esi & 0xFFFF);
        cpu.edi = upper[1] | (cpu.edi & 0xFFFF);
        if (!repeated) return;
        cpu.setReg16(1, cpu.getReg16(1) - 1);
        const compares = switch (insn.opcode) {
            0xA6, 0xA7, 0xAE, 0xAF => true,
            else => false,
        };
        if (compares and cpu.flags.getZF() == insn.repne) return;
    }
}

/// CMPS ([ESI] against [EDI]) and SCAS (the accumulator against [EDI]).
/// REPZ runs while the elements are equal, REPNZ while they differ.
fn execCmpsScas(cpu: *Cpu, insn: *const Instruction, size: OpSize, delta: u32) void {
    const scas = insn.opcode >= 0xAE;
    // Bulk path for forward REPZ CMPSB and REPNZ SCASB (strlen/memchr), which
    // std scans with SIMD.
    const bulk = if (scas) insn.repne else insn.rep and !insn.repne;
    if (bulk and size == .byte and delta == 1 and cpu.ecx > 0 and
        (scas or cpu.memory.readRangeInBounds(cpu.esi, cpu.ecx)) and
        cpu.memory.readRangeInBounds(cpu.edi, cpu.ecx))
    {
        const n: usize = cpu.ecx;
        const right = cpu.memory.range(cpu.edi, n);
        const stop = if (scas)
            std.mem.findScalar(u8, right, cpu.getReg8(0))
        else
            std.mem.findDiff(u8, cpu.memory.range(cpu.esi, n), right);
        const last = stop orelse n - 1;
        const a: u32 = if (scas) cpu.getReg8(0) else cpu.memory.range(cpu.esi, n)[last];
        const b: u32 = right[last];
        const done: u32 = @intCast(last + 1);
        if (!scas) cpu.esi +%= done;
        cpu.edi +%= done;
        cpu.ecx -= done;
        cpu.flags.update(.sub, .byte, a -% b, a, b);
        return;
    }
    const repeated = insn.rep or insn.repne;
    while (!repeated or cpu.ecx > 0) {
        const a = if (scas) readAccumulator(cpu, size) else readMem(cpu, cpu.esi, size);
        const b = readMem(cpu, cpu.edi, size);
        cpu.flags.update(.sub, size, a -% b, a, b);
        if (!scas) cpu.esi +%= delta;
        cpu.edi +%= delta;
        if (!repeated) return;
        cpu.ecx -= 1;
        if (cpu.flags.getZF() == insn.repne) return;
    }
}

fn execMovs(cpu: *Cpu, repeated: bool, size: OpSize, delta: u32) void {
    // Bulk path for the common forward case: one copy replaces ECX
    // checked elements. Disjoint ranges use @memcpy and backward-shift
    // overlaps (edi <= esi) use @memmove; only true forward overlaps
    // (esi < edi < esi + total) need the ascending element loop to preserve
    // REP MOVS prefix-replication semantics.
    if (repeated and !cpu.flags.getDF()) {
        const total: u64 = @as(u64, cpu.ecx) * delta;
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
                // Whole elements: one that overlaps its own source is read
                // before it is written.
                const elem: usize = delta;
                var off: usize = 0;
                while (off < dst.len) : (off += elem) @memmove(dst[off..][0..elem], src[off..][0..elem]);
            }
            cpu.esi +%= @as(u32, @truncate(total));
            cpu.edi +%= @as(u32, @truncate(total));
            cpu.ecx = 0;
            return;
        }
    }
    while (!repeated or cpu.ecx > 0) {
        writeMem(cpu, cpu.edi, readMem(cpu, cpu.esi, size), size);
        cpu.esi +%= delta;
        cpu.edi +%= delta;
        if (!repeated) return;
        cpu.ecx -= 1;
    }
}

fn execStos(cpu: *Cpu, repeated: bool, size: OpSize, delta: u32) void {
    const val = readAccumulator(cpu, size);
    // Bulk path: forward REP STOS fills with the repeated accumulator.
    if (repeated and !cpu.flags.getDF()) {
        const total: u64 = @as(u64, cpu.ecx) * delta;
        if (total > 0 and cpu.memory.writeRangeAllowed(cpu.edi, total)) {
            const buf = cpu.memory.mutRange(cpu.edi, @intCast(total));
            const low: u8 = @truncate(val);
            if (val == (@as(u32, low) * 0x01010101) & size.mask()) {
                @memset(buf, low);
            } else {
                // One element, then doubling copies of what is filled so far.
                writeMem(cpu, cpu.edi, val, size);
                var off: usize = delta;
                while (off < buf.len) {
                    const chunk = @min(off, buf.len - off);
                    @memcpy(buf[off..][0..chunk], buf[0..chunk]);
                    off += chunk;
                }
            }
            cpu.edi +%= @as(u32, @truncate(total));
            cpu.ecx = 0;
            return;
        }
    }
    while (!repeated or cpu.ecx > 0) {
        writeMem(cpu, cpu.edi, val, size);
        cpu.edi +%= delta;
        if (!repeated) return;
        cpu.ecx -= 1;
    }
}

// Tests

const testing = std.testing;
const GuestMemory = cpu_mod.GuestMemory;

test "toInt: honors control-word rounding field" {
    const cw_default: u16 = 0x037F; // RC=00 nearest-even
    const cw_down: u16 = 0x077F; // RC=01 down
    const cw_up: u16 = 0x0B7F; // RC=10 up
    const cw_trunc: u16 = 0x0F7F; // RC=11 toward zero

    try testing.expectEqual(@as(i32, 2), fpu.toInt(i32, @truncate(@as(u16, cw_default) >> 10), 1.5));
    try testing.expectEqual(@as(i32, 2), fpu.toInt(i32, @truncate(@as(u16, cw_default) >> 10), 2.5)); // tie → even
    try testing.expectEqual(@as(i32, 1), fpu.toInt(i32, @truncate(@as(u16, cw_down) >> 10), 1.9));
    try testing.expectEqual(@as(i32, 2), fpu.toInt(i32, @truncate(@as(u16, cw_up) >> 10), 1.1));
    try testing.expectEqual(@as(i32, 1), fpu.toInt(i32, @truncate(@as(u16, cw_trunc) >> 10), 1.9));
    try testing.expectEqual(@as(i32, -1), fpu.toInt(i32, @truncate(@as(u16, cw_trunc) >> 10), -1.9));
}

test "toInt: NaN and out-of-range yield integer indefinite" {
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), fpu.toInt(i32, @truncate(@as(u16, 0x037F) >> 10), std.math.nan(f64)));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), fpu.toInt(i64, @truncate(@as(u16, 0x037F) >> 10), 1e19));
    try testing.expectEqual(@as(i16, std.math.minInt(i16)), fpu.toInt(i16, @truncate(@as(u16, 0x037F) >> 10), 40000.0));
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

    // 0F A4 C8 02 = SHLD EAX, ECX, 2. CF is bit 30 of the destination.
    @memcpy(mem[0..5], &[_]u8{ 0x0F, 0xA4, 0xC8, 0x02, 0xF4 });
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x40000001;
        cpu.ecx = 0x40000000;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x00000005), cpu.eax);
        try testing.expect(cpu.flags.getCF());
    }
    {
        var cpu = makeCpu(&mem);
        cpu.eax = 0x00000001; // bit 30 clear
        cpu.ecx = 0x40000003;
        run(&cpu);
        try testing.expectEqual(@as(u32, 0x00000005), cpu.eax);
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

test "execute: SHLD word form wraps an undefined count" {
    // 66 0F A4 C8 14 = SHLD AX, CX, 20. Counts past 16 are undefined for a
    // 16-bit form; they act as the count less 16.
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

const status_flags = flags_mod.FLAG_CF | flags_mod.FLAG_PF | flags_mod.FLAG_AF | flags_mod.FLAG_ZF |
    flags_mod.FLAG_SF | flags_mod.FLAG_OF;

/// One instruction with EAX, ECX and EDX before and after it, and the status
/// flags in `mask`. The expected values are what an x86 CPU gave for the same
/// bytes and inputs.
const HardwareCase = struct {
    code: []const u8,
    eax: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    ef: u32 = 0,
    out: [3]u32,
    ef_out: u32 = 0,
    mask: u32 = 0,
};

fn expectHardware(cases: []const HardwareCase) !void {
    for (cases) |case| {
        errdefer std.debug.print("instruction {x}\n", .{case.code});
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..case.code.len], case.code);
        mem[case.code.len] = 0xF4;
        var cpu = makeCpu(&mem);
        cpu.eax = case.eax;
        cpu.ecx = case.ecx;
        cpu.edx = case.edx;
        cpu.flags.fromEflags(case.ef);
        run(&cpu);
        try testing.expectEqual(case.out, [3]u32{ cpu.eax, cpu.ecx, cpu.edx });
        try testing.expectEqual(case.ef_out, cpu.flags.toEflags() & case.mask);
    }
}

test "execute: INC and DEC leave CF as it was" {
    try expectHardware(&.{
        .{ .code = &.{0x40}, .eax = 1, .ef = 1, .out = .{ 2, 0, 0 }, .ef_out = 0x01, .mask = status_flags },
        .{ .code = &.{0x40}, .eax = 0xFFFFFFFF, .out = .{ 0, 0, 0 }, .ef_out = 0x54, .mask = status_flags },
        .{ .code = &.{0x48}, .eax = 1, .ef = 1, .out = .{ 0, 0, 0 }, .ef_out = 0x45, .mask = status_flags },
        .{ .code = &.{ 0xFE, 0xC0 }, .eax = 0x7F, .ef = 1, .out = .{ 0x80, 0, 0 }, .ef_out = 0x891, .mask = status_flags },
        .{ .code = &.{ 0x66, 0xFF, 0xC8 }, .eax = 0x8000, .ef = 1, .out = .{ 0x7FFF, 0, 0 }, .ef_out = 0x815, .mask = status_flags },
        // A borrow left by SUB reaches the SBB past a DEC: the loop of a
        // multi-word subtraction. SUB EAX, 1; DEC ECX; SBB EDX, 0.
        .{ .code = &.{ 0x83, 0xE8, 0x01, 0x49, 0x83, 0xDA, 0x00 }, .ecx = 5, .edx = 9, .out = .{ 0xFFFFFFFF, 4, 8 } },
    });
}

test "execute: byte and word shifts, SAR above all, shift within the operand" {
    try expectHardware(&.{
        // SAR AL, 1; SAR AL, 3; SAR AX, 1; SAR AX, CL
        .{ .code = &.{ 0xD0, 0xF8 }, .eax = 0x81, .out = .{ 0xC0, 0, 0 }, .ef_out = 0x085, .mask = status_flags },
        .{ .code = &.{ 0xC0, 0xF8, 3 }, .eax = 0x80, .out = .{ 0xF0, 0, 0 }, .ef_out = 0x84, .mask = 0xC5 },
        .{ .code = &.{ 0x66, 0xD1, 0xF8 }, .eax = 0x12348002, .out = .{ 0x1234C001, 0, 0 }, .ef_out = 0x080, .mask = status_flags },
        .{ .code = &.{ 0x66, 0xD3, 0xF8 }, .eax = 0x4000, .ecx = 4, .out = .{ 0x0400, 4, 0 }, .ef_out = 0x04, .mask = 0xC5 },
        // A count past the width leaves the sign everywhere, CF included.
        .{ .code = &.{ 0xC0, 0xF8, 9 }, .eax = 0x80, .out = .{ 0xFF, 0, 0 }, .ef_out = 0x85, .mask = 0xC5 },
        .{ .code = &.{ 0x66, 0xC1, 0xF8, 20 }, .eax = 0x7FFF, .out = .{ 0, 0, 0 }, .ef_out = 0x44, .mask = 0xC5 },
    });
}

test "execute: rotates change CF and OF alone" {
    const kept = 0xD4; // SF, ZF, AF, PF
    try expectHardware(&.{
        .{ .code = &.{ 0xD1, 0xC0 }, .eax = 0x40000000, .ef = kept, .out = .{ 0x80000000, 0, 0 }, .ef_out = 0x800 | kept, .mask = status_flags },
        .{ .code = &.{ 0xD1, 0xC8 }, .eax = 2, .ef = kept, .out = .{ 1, 0, 0 }, .ef_out = kept, .mask = status_flags },
        // RCL takes OF from the carry it leaves, not the one it consumed.
        .{ .code = &.{ 0xD1, 0xD0 }, .eax = 0x80000000, .ef = 1, .out = .{ 1, 0, 0 }, .ef_out = 0x801, .mask = status_flags },
        .{ .code = &.{ 0xD1, 0xD0 }, .eax = 0x20, .ef = 1, .out = .{ 0x41, 0, 0 }, .ef_out = 0, .mask = status_flags },
        // A whole turn still sets CF from the bit at the end.
        .{ .code = &.{ 0xC0, 0xC0, 8 }, .eax = 0x01, .out = .{ 0x01, 0, 0 }, .ef_out = 1, .mask = 1 },
        .{ .code = &.{ 0xC0, 0xC8, 8 }, .eax = 0x7F, .ef = 1, .out = .{ 0x7F, 0, 0 }, .ef_out = 0, .mask = 1 },
    });
}

test "execute: SHLD and SHRD take CF from the destination and count to 16" {
    try expectHardware(&.{
        // SHLD EAX, ECX, 1; SHRD EAX, ECX, 1
        .{ .code = &.{ 0x0F, 0xA4, 0xC8, 1 }, .eax = 0x80000000, .out = .{ 0, 0, 0 }, .ef_out = 0x845, .mask = 0x8C5 },
        .{ .code = &.{ 0x0F, 0xAC, 0xC8, 1 }, .eax = 0x80000000, .ecx = 1, .out = .{ 0xC0000000, 1, 0 }, .ef_out = 0x084, .mask = 0x8C5 },
        .{ .code = &.{ 0x0F, 0xAC, 0xC8, 1 }, .eax = 1, .ecx = 1, .out = .{ 0x80000000, 1, 0 }, .ef_out = 0x885, .mask = 0x8C5 },
        // SHLD AX, CX, 16; SHRD AX, CX, 16
        .{ .code = &.{ 0x66, 0x0F, 0xA4, 0xC8, 16 }, .eax = 0x1235, .ecx = 0xABCD, .out = .{ 0xABCD, 0xABCD, 0 }, .ef_out = 0x81, .mask = 0xC5 },
        .{ .code = &.{ 0x66, 0x0F, 0xAC, 0xC8, 16 }, .eax = 0x8235, .ecx = 0x2BCD, .out = .{ 0x2BCD, 0x2BCD, 0 }, .ef_out = 0x01, .mask = 0xC5 },
    });
}

test "execute: NEG overflows on the most negative value" {
    try expectHardware(&.{
        .{ .code = &.{ 0xF7, 0xD8 }, .eax = 0x80000000, .out = .{ 0x80000000, 0, 0 }, .ef_out = 0x885, .mask = status_flags },
        .{ .code = &.{ 0xF6, 0xD8 }, .eax = 0x80, .out = .{ 0x80, 0, 0 }, .ef_out = 0x881, .mask = status_flags },
        .{ .code = &.{ 0xF7, 0xD8 }, .eax = 5, .out = .{ 0xFFFFFFFB, 0, 0 }, .ef_out = 0x91, .mask = status_flags },
    });
}

test "execute: IDIV raises #DE when the quotient does not fit, at every width" {
    const cases = [_]struct { code: []const u8, eax: u32, ecx: u32, edx: u32 = 0 }{
        .{ .code = &.{ 0xF7, 0xF9 }, .eax = 0, .edx = 0x80000000, .ecx = 0xFFFFFFFF }, // INT64_MIN / -1
        .{ .code = &.{ 0x66, 0xF7, 0xF9 }, .eax = 0, .edx = 0x8000, .ecx = 0xFFFF }, // INT32_MIN / -1
        .{ .code = &.{ 0x66, 0xF7, 0xF9 }, .eax = 0x8000, .edx = 0xFFFF, .ecx = 0xFFFF }, // INT16_MIN / -1
        .{ .code = &.{ 0xF6, 0xF9 }, .eax = 0x8000, .ecx = 0xFF }, // INT16_MIN / -1
        .{ .code = &.{ 0xF7, 0xF9 }, .eax = 1, .ecx = 0 },
    };
    for (cases) |case| {
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..case.code.len], case.code);
        // Reached only when IDIV does not stop: MOV AL, 0x55; HLT.
        @memcpy(mem[case.code.len..][0..3], &[_]u8{ 0xB0, 0x55, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.eax = case.eax;
        cpu.ecx = case.ecx;
        cpu.edx = case.edx;
        run(&cpu);
        try testing.expect(cpu.halted);
        try testing.expectEqual(case.eax, cpu.eax);
        try testing.expectEqual(case.edx, cpu.edx);
    }
    // The word form divides DX:AX: -7 / 2 = -3 remainder -1.
    try expectHardware(&.{
        .{ .code = &.{ 0x66, 0xF7, 0xF9 }, .eax = 0x1234FFF9, .ecx = 2, .edx = 0x5678FFFF, .out = .{ 0x1234FFFD, 2, 0x5678FFFF } },
    });
}

test "execute: decimal and ASCII adjusts" {
    try expectHardware(&.{
        .{ .code = &.{0x27}, .eax = 0xAE, .out = .{ 0x14, 0, 0 }, .ef_out = 0x15, .mask = 0xD5 }, // DAA
        .{ .code = &.{0x27}, .eax = 0x35, .ef = 1, .out = .{ 0x95, 0, 0 }, .ef_out = 0x85, .mask = 0xD5 },
        .{ .code = &.{0x2F}, .eax = 0xEE, .ef = 0x11, .out = .{ 0x88, 0, 0 }, .ef_out = 0x95, .mask = 0xD5 }, // DAS
        .{ .code = &.{0x37}, .eax = 0x020C, .out = .{ 0x0302, 0, 0 }, .ef_out = 0x11, .mask = 0x11 }, // AAA
        .{ .code = &.{0x3F}, .eax = 0x02FE, .ef = 0x10, .out = .{ 0x0108, 0, 0 }, .ef_out = 0x11, .mask = 0x11 }, // AAS
        .{ .code = &.{ 0xD4, 0x0A }, .eax = 0x3F, .out = .{ 0x0603, 0, 0 }, .ef_out = 0x04, .mask = 0xC4 }, // AAM
        .{ .code = &.{ 0xD5, 0x0A }, .eax = 0x0603, .out = .{ 0x003F, 0, 0 }, .ef_out = 0x04, .mask = 0xC4 }, // AAD
    });
}

test "execute: memory XADD addresses with the register before it is loaded" {
    // 0F C1 48 40 = XADD [EAX+0x40], ECX and 0F C1 00 = XADD [EAX], EAX
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..5], &[_]u8{ 0x0F, 0xC1, 0x40, 0x40, 0xF4 });
    mem[0x50] = 5;
    var cpu = makeCpu(&mem);
    cpu.eax = 0x10;
    run(&cpu);
    try testing.expectEqual(@as(u32, 5), cpu.eax);
    try testing.expectEqual(@as(u32, 0x15), cpu.memory.read32(0x50));
}

test "execute: 66-prefixed PUSH imm8, PUSH m16, PUSHA, POPA and LEAVE move words" {
    // PUSH -2; PUSHA; POPA; PUSH word [0x40]; LEAVE
    var mem: [256]u8 = @splat(0);
    const code = [_]u8{ 0x66, 0x6A, 0xFE, 0x66, 0x60, 0x66, 0x61, 0x66, 0xFF, 0x35, 0x40, 0, 0, 0, 0xF4 };
    @memcpy(mem[0..code.len], &code);
    mem[0x40] = 0x34;
    mem[0x41] = 0x12;
    var cpu = makeCpu(&mem);
    cpu.gprs().* = .{ 0xAAAA0001, 0xBBBB0002, 0xCCCC0003, 0xDDDD0004, 0xF0, 0xEEEE0006, 0x11110007, 0x22220008 };
    run(&cpu);
    try testing.expectEqual([8]u32{ 0xAAAA0001, 0xBBBB0002, 0xCCCC0003, 0xDDDD0004, 0xEC, 0xEEEE0006, 0x11110007, 0x22220008 }, cpu.gprs().*);
    try testing.expectEqual(@as(u32, 0xFFFE1234), cpu.memory.read32(0xEC));

    @memcpy(mem[0..3], &[_]u8{ 0x66, 0xC9, 0xF4 });
    cpu = makeCpu(&mem);
    cpu.ebp = 0xEC;
    run(&cpu);
    try testing.expectEqual(@as(u32, 0x1234), cpu.ebp);
    try testing.expectEqual(@as(u32, 0xEE), cpu.esp);
}

test "execute: ENTER with a nesting level copies the enclosing frame pointers" {
    // ENTER 8, 2
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..5], &[_]u8{ 0xC8, 8, 0, 2, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.esp = 0xF0;
    cpu.ebp = 0x80;
    cpu.memory.write32(0x7C, 0x1234);
    run(&cpu);
    try testing.expectEqual(@as(u32, 0xEC), cpu.ebp);
    try testing.expectEqual(@as(u32, 0xEC - 8 - 8), cpu.esp);
    try testing.expectEqual(@as(u32, 0x80), cpu.memory.read32(0xEC));
    try testing.expectEqual(@as(u32, 0x1234), cpu.memory.read32(0xE8));
    try testing.expectEqual(@as(u32, 0xEC), cpu.memory.read32(0xE4));
}

test "execute: CMPXCHG8B exchanges on a match and loads otherwise" {
    // 0F C7 0D 40 00 00 00 = CMPXCHG8B [0x40]
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..8], &[_]u8{ 0x0F, 0xC7, 0x0D, 0x40, 0, 0, 0, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.memory.write32(0x40, 1);
    cpu.memory.write32(0x44, 2);
    cpu.ebx = 3;
    cpu.ecx = 4;
    run(&cpu);
    try testing.expect(!cpu.flags.getZF());
    try testing.expectEqual([2]u32{ 1, 2 }, [2]u32{ cpu.eax, cpu.edx });
    cpu.halted = false;
    cpu.eip = 0;
    run(&cpu);
    try testing.expect(cpu.flags.getZF());
    try testing.expectEqual(@as(u32, 3), cpu.memory.read32(0x40));
    try testing.expectEqual(@as(u32, 4), cpu.memory.read32(0x44));
}

test "execute: MOVS, STOS and LODS repeat under either prefix" {
    var mem: [256]u8 = @splat(0);
    for ([_]u8{ 0xF2, 0xF3 }) |prefix| {
        // MOVSD, STOSB and LODSW, each with ECX = 3
        for ([_][3]u8{ .{ prefix, 0xA5, 0xF4 }, .{ prefix, 0xAA, 0xF4 } }) |code| {
            @memset(mem[0x60..0x80], 0);
            @memcpy(mem[0..3], &code);
            for (mem[0x40..0x4C], 1..) |*b, i| b.* = @intCast(i);
            var cpu = makeCpu(&mem);
            cpu.eax = 0x77;
            cpu.esi = 0x40;
            cpu.edi = 0x60;
            cpu.ecx = 3;
            run(&cpu);
            try testing.expectEqual(@as(u32, 0), cpu.ecx);
            if (code[1] == 0xA5) {
                try testing.expectEqualSlices(u8, mem[0x40..0x4C], mem[0x60..0x6C]);
            } else {
                try testing.expectEqualSlices(u8, &.{ 0x77, 0x77, 0x77, 0 }, mem[0x60..0x64]);
            }
        }
        @memcpy(mem[0..4], &[_]u8{ prefix, 0x66, 0xAD, 0xF4 });
        var cpu = makeCpu(&mem);
        cpu.esi = 0x40;
        cpu.ecx = 3;
        run(&cpu);
        try testing.expectEqual([3]u32{ 0x0605, 0, 0x46 }, [3]u32{ cpu.eax, cpu.ecx, cpu.esi });
    }
}

test "execute: REP MOVSD over an overlap shorter than an element" {
    // The first dword is read whole before EDI = ESI + 2 is written.
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..3], &[_]u8{ 0xF3, 0xA5, 0xF4 });
    for (mem[0x40..0x4A], 1..) |*b, i| b.* = @intCast(i);
    var cpu = makeCpu(&mem);
    cpu.esi = 0x40;
    cpu.edi = 0x42;
    cpu.ecx = 2;
    run(&cpu);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 1, 2, 3, 4, 3, 4, 7, 8 }, mem[0x40..0x4A]);
}

test "execute: a segment override reaches the source of string ops and XLAT" {
    // LODS DWORD PTR FS:[ESI]; XLAT FS:[EBX+AL]
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..5], &[_]u8{ 0x64, 0xAD, 0x64, 0xD7, 0xF4 });
    mem[0x80] = 3;
    mem[0x83] = 0x99;
    var cpu = makeCpu(&mem);
    cpu.fs_base = 0x80;
    run(&cpu);
    try testing.expectEqual(@as(u32, 0x99000099), cpu.eax);
    try testing.expectEqual(@as(u32, 4), cpu.esi);
}

/// Runs `code` with `stack` in ST(0) up and checks ST(0) up afterwards. TOP
/// must have moved by the difference in depth.
fn expectX87(code: []const u8, stack: []const f80, out: []const f80, conditions: u16) !Cpu {
    errdefer std.debug.print("instruction {x}\n", .{code});
    const S = struct {
        var mem: [256]u8 = undefined;
    };
    @memset(&S.mem, 0);
    @memcpy(S.mem[0..code.len], code);
    S.mem[code.len] = 0xF4;
    var cpu = makeCpu(&S.mem);
    cpu.fpu.init(); // to full precision
    for (0..stack.len) |i| cpu.fpu.push(stack[stack.len - 1 - i]);
    run(&cpu);
    for (out, 0..) |want, i| {
        const got = cpu.fpu.st(@intCast(i));
        // Transcendentals are good to the last few bits.
        if (std.math.isInf(want) or std.math.isInf(got)) {
            try testing.expectEqual(want, got);
        } else if (!(std.math.isNan(want) and std.math.isNan(got)))
            try testing.expectApproxEqRel(want, got, 0x1p-61);
    }
    try testing.expectEqual(0 -% @as(u3, @truncate(out.len)), cpu.fpu.top);
    try testing.expectEqual(conditions, cpu.fpu.status_word & 0x4700);
    return cpu;
}

test "x87: FSUB ST(i), ST(0) and FDIV ST(i), ST(0) keep their operand order" {
    _ = try expectX87(&.{ 0xDC, 0xE1 }, &.{ 2, 10 }, &.{ 2, -8 }, 0); // FSUBR ST(1), ST(0)
    _ = try expectX87(&.{ 0xDC, 0xE9 }, &.{ 2, 10 }, &.{ 2, 8 }, 0); // FSUB ST(1), ST(0)
    _ = try expectX87(&.{ 0xDC, 0xF1 }, &.{ 2, 10 }, &.{ 2, 0.2 }, 0); // FDIVR ST(1), ST(0)
    _ = try expectX87(&.{ 0xDC, 0xF9 }, &.{ 2, 10 }, &.{ 2, 5 }, 0); // FDIV ST(1), ST(0)
}

test "x87: every comparison form" {
    const nan = std.math.nan(f80);
    _ = try expectX87(&.{ 0xD9, 0xE4 }, &.{-1}, &.{-1}, 0x0100); // FTST
    _ = try expectX87(&.{ 0xDD, 0xE1 }, &.{ 1, 1 }, &.{ 1, 1 }, 0x4000); // FUCOM
    _ = try expectX87(&.{ 0xDD, 0xE9 }, &.{ 1, nan }, &.{nan}, 0x4500); // FUCOMP
    _ = try expectX87(&.{ 0xDE, 0xD9 }, &.{ 1, 2, 3 }, &.{3}, 0x0100); // FCOMPP
    _ = try expectX87(&.{ 0xDA, 0xE9 }, &.{ 2, 1, 3 }, &.{3}, 0); // FUCOMPP
    // FICOM word [0]: the instruction's own bytes DE 15 as an i16
    _ = try expectX87(&.{ 0xDE, 0x15, 0, 0, 0, 0 }, &.{0x15DE}, &.{0x15DE}, 0x4000);
    _ = try expectX87(&.{ 0xDE, 0x1D, 0, 0, 0, 0 }, &.{ 0, 7 }, &.{7}, 0x0100); // FICOMP
    // FCOMI, FUCOMIP: EFLAGS as COMISS sets them
    const flags = flags_mod.FLAG_CF | flags_mod.FLAG_PF | flags_mod.FLAG_ZF;
    var cpu = try expectX87(&.{ 0xDB, 0xF1 }, &.{ 1, 2 }, &.{ 1, 2 }, 0);
    try testing.expectEqual(flags_mod.FLAG_CF, cpu.flags.toEflags() & flags);
    cpu = try expectX87(&.{ 0xDF, 0xE9 }, &.{ 1, nan }, &.{nan}, 0);
    try testing.expectEqual(flags, cpu.flags.toEflags() & flags);
}

test "x87: FCMOVcc follows EFLAGS" {
    // STC; FCMOVB ST(0), ST(1) then FCMOVNB
    _ = try expectX87(&.{ 0xF9, 0xDA, 0xC1 }, &.{ 1, 2 }, &.{ 2, 2 }, 0);
    _ = try expectX87(&.{ 0xF9, 0xDB, 0xC1 }, &.{ 1, 2 }, &.{ 1, 2 }, 0);
    // XOR EAX, EAX leaves ZF and PF: FCMOVE, FCMOVU and FCMOVNU
    _ = try expectX87(&.{ 0x31, 0xC0, 0xDA, 0xC9 }, &.{ 1, 2 }, &.{ 2, 2 }, 0);
    _ = try expectX87(&.{ 0x31, 0xC0, 0xDA, 0xD9 }, &.{ 1, 2 }, &.{ 2, 2 }, 0);
    _ = try expectX87(&.{ 0x31, 0xC0, 0xDB, 0xD9 }, &.{ 1, 2 }, &.{ 1, 2 }, 0);
}

test "x87: FXAM classifies ST(0)" {
    const inf = std.math.inf(f80);
    _ = try expectX87(&.{ 0xD9, 0xE5 }, &.{1.5}, &.{1.5}, 0x0400);
    _ = try expectX87(&.{ 0xD9, 0xE5 }, &.{-0.0}, &.{-0.0}, 0x4200);
    _ = try expectX87(&.{ 0xD9, 0xE5 }, &.{-inf}, &.{-inf}, 0x0700);
    _ = try expectX87(&.{ 0xD9, 0xE5 }, &.{std.math.nan(f80)}, &.{std.math.nan(f80)}, 0x0100);
    _ = try expectX87(&.{ 0xD9, 0xE5 }, &.{}, &.{}, 0x4100);
}

test "x87: constants, roots, remainders and transcendentals" {
    const l2t: f80 = 3.321928094887362347870319429489390176;
    const lg2: f80 = 0.301029995663981195213738894724493027;
    for ([_]f80{ 1, l2t, 1 / @as(f80, std.math.ln2), std.math.pi, lg2, std.math.ln2, 0 }, 0..) |want, i| {
        _ = try expectX87(&.{ 0xD9, 0xE8 + @as(u8, @intCast(i)) }, &.{}, &.{want}, 0);
    }
    _ = try expectX87(&.{ 0xD9, 0xFA }, &.{ 9, 5 }, &.{ 3, 5 }, 0); // FSQRT
    _ = try expectX87(&.{ 0xD9, 0xFC }, &.{ 2.5, 5 }, &.{ 2, 5 }, 0); // FRNDINT
    _ = try expectX87(&.{ 0xD9, 0xF8 }, &.{ -7, 2 }, &.{ -1, 2 }, 0x4200); // FPREM: quotient 3
    _ = try expectX87(&.{ 0xD9, 0xF5 }, &.{ -7, 2 }, &.{ 1, 2 }, 0x0100); // FPREM1: quotient 4
    _ = try expectX87(&.{ 0xD9, 0xFD }, &.{ 1.5, 3.9 }, &.{ 12, 3.9 }, 0); // FSCALE
    _ = try expectX87(&.{ 0xD9, 0xF4 }, &.{12}, &.{ 1.5, 3 }, 0); // FXTRACT
    _ = try expectX87(&.{ 0xD9, 0xF0 }, &.{0.5}, &.{std.math.sqrt2 - 1.0}, 0); // F2XM1
    _ = try expectX87(&.{ 0xD9, 0xF1 }, &.{ 8, 2 }, &.{6}, 0); // FYL2X
    _ = try expectX87(&.{ 0xD9, 0xF9 }, &.{ 0.25, 3 }, &.{0.965784284662087043610958}, 0); // FYL2XP1
    _ = try expectX87(&.{ 0xD9, 0xF3 }, &.{ -1, 1 }, &.{0.75 * std.math.pi}, 0); // FPATAN
    _ = try expectX87(&.{ 0xD9, 0xF2 }, &.{0.5}, &.{ 1, 0.546302489843790513255179465780 }, 0); // FPTAN
    _ = try expectX87(&.{ 0xD9, 0xFB }, &.{0.5}, &.{ 0.877582561890372716116281582604, 0.479425538604203000273287935216 }, 0); // FSINCOS
    _ = try expectX87(&.{ 0xD9, 0xFE }, &.{0x1p64}, &.{0x1p64}, 0x0400); // FSIN out of range
}

test "x87: FILD and FISTP carry a qword that no f64 holds" {
    // FILD qword [0x40]; FILD qword [0x48]; FISTP [0x58]; FISTP [0x50]
    var mem: [256]u8 = @splat(0);
    const code = [_]u8{ 0xDF, 0x2D, 0x40, 0, 0, 0, 0xDF, 0x2D, 0x48, 0, 0, 0, 0xDF, 0x3D, 0x58, 0, 0, 0, 0xDF, 0x3D, 0x50, 0, 0, 0, 0xF4 };
    @memcpy(mem[0..code.len], &code);
    for (mem[0x40..0x50], 0x31..) |*b, i| b.* = @intCast(i);
    var cpu = makeCpu(&mem);
    run(&cpu);
    try testing.expectEqualSlices(u8, mem[0x40..0x50], mem[0x50..0x60]);

    // FILD; FCHS; FISTP
    @memcpy(mem[0..15], &[_]u8{ 0xDF, 0x2D, 0x40, 0, 0, 0, 0xD9, 0xE0, 0xDF, 0x3D, 0x50, 0, 0, 0, 0xF4 });
    @memset(mem[0x40..0x48], 0);
    mem[0x40] = 5;
    cpu = makeCpu(&mem);
    run(&cpu);
    try testing.expectEqual(@as(u64, 0) -% 5, cpu.memory.load(u64, 0x50));
}

test "x87: FNSAVE and FRSTOR round trip, FBSTP and FBLD pack decimals" {
    var mem: [512]u8 = @splat(0);
    // FNSAVE [0x80]; FRSTOR [0x80]
    @memcpy(mem[0..13], &[_]u8{ 0xDD, 0x35, 0x80, 0, 0, 0, 0xDD, 0x25, 0x80, 0, 0, 0, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.fpu.control_word = 0x0C7F;
    cpu.fpu.push(-1.5);
    cpu.fpu.push(42);
    run(&cpu);
    try testing.expectEqual(@as(u16, 0x0C7F), cpu.fpu.control_word);
    try testing.expectEqual(@as(u3, 6), cpu.fpu.top);
    try testing.expectEqual(@as(u8, 0xC0), cpu.fpu.used);
    try testing.expectEqual(@as(f80, 42), cpu.fpu.st(0));
    try testing.expectEqual(@as(f80, -1.5), cpu.fpu.st(1));

    // FBSTP [0x40]; FBLD [0x40]
    @memcpy(mem[0..13], &[_]u8{ 0xDF, 0x35, 0x40, 0, 0, 0, 0xDF, 0x25, 0x40, 0, 0, 0, 0xF4 });
    cpu = makeCpu(&mem);
    cpu.fpu.push(-1234567);
    run(&cpu);
    try testing.expectEqualSlices(u8, &.{ 0x67, 0x45, 0x23, 0x01, 0, 0, 0, 0, 0, 0x80 }, mem[0x40..0x4A]);
    try testing.expectEqual(@as(f80, -1234567), cpu.fpu.st(0));
}

test "x87: rounding control governs arithmetic and FST m32" {
    // FLDCW [0x40]; FDIVP ST(1), ST(0); FST dword [0x44]
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..15], &[_]u8{ 0xD9, 0x2D, 0x40, 0, 0, 0, 0xDE, 0xF9, 0xD9, 0x15, 0x44, 0, 0, 0, 0xF4 });
    const third: f80 = @as(f64, 1.0 / 3.0); // nearest is below 1/3
    for ([_]struct { u16, f80, u32 }{
        .{ 0x027F, third, 0x3EAAAAAB },
        .{ 0x067F, third, 0x3EAAAAAA }, // down
        .{ 0x0A7F, third + 0x1p-54, 0x3EAAAAAB }, // up
        .{ 0x0E7F, third, 0x3EAAAAAA }, // toward zero
    }) |case| {
        var cpu = makeCpu(&mem);
        cpu.memory.write16(0x40, case[0]);
        cpu.fpu.push(1);
        cpu.fpu.push(3);
        run(&cpu);
        try testing.expectEqual(case[1], cpu.fpu.st(0));
        try testing.expectEqual(case[2], cpu.memory.read32(0x44));
    }
}

test "execute: a 67 prefix addresses with 16-bit registers and offsets" {
    const cases = [_]struct { []const u8, u32 }{
        .{ &.{ 0x67, 0x8D, 0x00 }, 0x0101 }, // LEA EAX, [BX+SI], wrapping at 16 bits
        .{ &.{ 0x67, 0x8D, 0x01 }, 0x0201 }, // [BX+DI]
        .{ &.{ 0x67, 0x8D, 0x02 }, 0x0200 }, // [BP+SI]
        .{ &.{ 0x67, 0x8D, 0x03 }, 0x0300 }, // [BP+DI]
        .{ &.{ 0x67, 0x8D, 0x04 }, 0x0102 }, // [SI]
        .{ &.{ 0x67, 0x8D, 0x45, 0xFF }, 0x0201 }, // [DI-1]
        .{ &.{ 0x67, 0x8D, 0x06, 0x34, 0x92 }, 0x9234 }, // [disp16]
        .{ &.{ 0x67, 0x8D, 0x46, 0x02 }, 0x0100 }, // [BP+2]
        .{ &.{ 0x67, 0x8D, 0x87, 0x03, 0x00 }, 0x0002 }, // [BX+disp16]
        .{ &.{ 0x67, 0xA0, 0x40, 0x00 }, 0xABCD00C3 }, // MOV AL, [0x40]
        .{ &.{ 0x67, 0xD7 }, 0xABCD0077 }, // XLAT [BX+AL] reads 0x00FF
    };
    for (cases) |case| {
        errdefer std.debug.print("instruction {x}\n", .{case[0]});
        var mem: [256]u8 = @splat(0);
        @memcpy(mem[0..case[0].len], case[0]);
        mem[case[0].len] = 0xF4;
        mem[0x40] = 0xC3;
        mem[0xFF] = 0x77;
        var cpu = makeCpu(&mem);
        cpu.eax = 0xABCD0000;
        cpu.ebx = 0x1111FFFF;
        cpu.ebp = 0x222200FE;
        cpu.esi = 0x33330102;
        cpu.edi = 0x44440202;
        if (case[0][1] == 0xD7) cpu.ebx = 0x111100FF;
        run(&cpu);
        try testing.expectEqual(@as(u32, @intCast(case[0].len + 1)), cpu.eip);
        try testing.expectEqual(case[1], cpu.eax);
    }
}

test "execute: a 67 prefix counts LOOP, JCXZ and string ops in CX" {
    var mem: [256]u8 = @splat(0);
    // JCXZ +1; HLT
    @memcpy(mem[0..5], &[_]u8{ 0x67, 0xE3, 0x01, 0xF4, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.ecx = 0x10000;
    run(&cpu);
    try testing.expectEqual(@as(u32, 5), cpu.eip);
    // LOOP +1 falls through as CX reaches 0
    mem[1] = 0xE2;
    cpu = makeCpu(&mem);
    cpu.ecx = 0x10001;
    run(&cpu);
    try testing.expectEqual(@as(u32, 4), cpu.eip);
    try testing.expectEqual(@as(u32, 0x10000), cpu.ecx);

    // REP MOVSW with CX = 2
    @memcpy(mem[0..5], &[_]u8{ 0xF3, 0x67, 0x66, 0xA5, 0xF4 });
    for (mem[0x40..0x48], 1..) |*b, i| b.* = @intCast(i);
    cpu = makeCpu(&mem);
    cpu.esi = 0x00110040;
    cpu.edi = 0x00220060;
    cpu.ecx = 0x00330002;
    run(&cpu);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 0, 0 }, mem[0x60..0x66]);
    try testing.expectEqual([3]u32{ 0x00110044, 0x00220064, 0x00330000 }, [3]u32{ cpu.esi, cpu.edi, cpu.ecx });

    // REPNE SCASB stops past the match with CX counted down
    @memcpy(mem[0..4], &[_]u8{ 0xF2, 0x67, 0xAE, 0xF4 });
    cpu = makeCpu(&mem);
    cpu.eax = 3;
    cpu.edi = 0x00220040;
    cpu.ecx = 0x00330008;
    run(&cpu);
    try testing.expect(cpu.flags.getZF());
    try testing.expectEqual([2]u32{ 0x00220043, 0x00330005 }, [2]u32{ cpu.edi, cpu.ecx });
}

test "x87: FISTTP truncates whatever the rounding control" {
    // FISTTP dword [0x40]
    var mem: [256]u8 = @splat(0);
    @memcpy(mem[0..7], &[_]u8{ 0xDB, 0x0D, 0x40, 0, 0, 0, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.fpu.control_word = 0x0B7F; // up
    cpu.fpu.push(2.9);
    run(&cpu);
    try testing.expectEqual(@as(u32, 2), cpu.memory.read32(0x40));
    try testing.expectEqual(@as(u3, 0), cpu.fpu.top);
}

test "x87: reserved encodings stop the guest" {
    for ([_][2]u8{ .{ 0xD9, 0xD1 }, .{ 0xD9, 0xE2 }, .{ 0xD9, 0xEF }, .{ 0xDA, 0xE0 }, .{ 0xDB, 0xE5 }, .{ 0xDE, 0xD8 }, .{ 0xDF, 0xE1 }, .{ 0xD9, 0x08 }, .{ 0xDB, 0x20 }, .{ 0xDB, 0x30 }, .{ 0xDD, 0x28 } }) |code| {
        var mem: [256]u8 = @splat(0x90);
        @memcpy(mem[0..2], &code);
        var cpu = makeCpu(&mem);
        step1(&cpu);
        try testing.expect(cpu.halted);
    }
}

test "execute: a 16-bit ENTER keeps the upper half of EBP" {
    // ENTER 0, 2, whose walk over the outer frames leaves the 64K of EBP
    var mem: [0x10100]u8 = @splat(0);
    @memcpy(mem[0..6], &[_]u8{ 0x66, 0xC8, 0, 0, 2, 0xF4 });
    var cpu = makeCpu(&mem);
    cpu.esp = 0x8000;
    cpu.ebp = 0x10000;
    run(&cpu);
    try testing.expectEqual([2]u32{ 0x17FFE, 0x7FFA }, [2]u32{ cpu.ebp, cpu.esp });
}

test "x87: a masked FXTRACT, FSCALE and FPATAN cover zeros and infinities" {
    const inf = std.math.inf(f80);
    _ = try expectX87(&.{ 0xD9, 0xF4 }, &.{0}, &.{ 0, -inf }, 0);
    _ = try expectX87(&.{ 0xD9, 0xF4 }, &.{-inf}, &.{ -inf, inf }, 0);
    _ = try expectX87(&.{ 0xD9, 0xFD }, &.{ 0, -inf }, &.{ 0, -inf }, 0);
    _ = try expectX87(&.{ 0xD9, 0xFD }, &.{ 0, inf }, &.{ std.math.nan(f80), inf }, 0);
    _ = try expectX87(&.{ 0xD9, 0xF3 }, &.{ 0, 0x1p-9000 }, &.{std.math.pi / 2.0}, 0);
    _ = try expectX87(&.{ 0xD9, 0xF3 }, &.{ 0x1p9000, inf }, &.{std.math.pi / 2.0}, 0);
}

test "x87: directed rounding holds at the ends of the range" {
    const largest: f80 = std.math.floatMax(f80);
    const smallest: f80 = std.math.floatTrueMin(f80);
    var st = fpu.FpuState{ .control_word = 0x0F7F }; // toward zero
    try testing.expectEqual(largest, st.arith(.mul, largest, 2));
    try testing.expectEqual(@as(f80, 0), st.arith(.mul, smallest, 0.75));
    st.control_word = 0x0B7F; // up
    try testing.expectEqual(smallest, st.arith(.mul, smallest, 0x1p-9));
    try testing.expectEqual(std.math.inf(f80), st.arith(.mul, largest, 2));
    st.control_word = 0x077F; // down: x - x is -0
    try testing.expect(std.math.signbit(st.arith(.sub, 3, 3)));
}

test "execute: LES and its kin load the offset and the selector" {
    // [0x40] holds 12345678 and the selector 0x23
    for ([_]struct { []const u8, u32, u16 }{
        .{ &.{ 0xC4, 0x05, 0x40, 0, 0, 0 }, 0x12345678, 0x23 },
        .{ &.{ 0xC5, 0x05, 0x40, 0, 0, 0 }, 0x12345678, 0x23 },
        .{ &.{ 0x0F, 0xB2, 0x05, 0x40, 0, 0, 0 }, 0x12345678, 0x23 },
        .{ &.{ 0x0F, 0xB4, 0x05, 0x40, 0, 0, 0 }, 0x12345678, 0x23 },
        .{ &.{ 0x0F, 0xB5, 0x05, 0x40, 0, 0, 0 }, 0x12345678, 0x23 },
        .{ &.{ 0x66, 0xC4, 0x05, 0x40, 0, 0, 0 }, 0xFFFF5678, 0x1234 },
    }, [_]Segment{ .es, .ds, .ss, .fs, .gs, .es }) |case, segment| {
        var mem: [256]u8 = @splat(0xF4);
        @memcpy(mem[0..case[0].len], case[0]);
        @memcpy(mem[0x40..0x46], &[_]u8{ 0x78, 0x56, 0x34, 0x12, 0x23, 0 });
        var cpu = makeCpu(&mem);
        cpu.eax = 0xFFFFFFFF;
        const before = cpu;
        run(&cpu);
        try testing.expectEqual(case[1], cpu.eax);
        for (0..6) |i| {
            const loaded = i == @backingInt(segment);
            try testing.expectEqual(if (loaded) case[2] else segmentRegister(@constCast(&before), @intCast(i)).?.*, segmentRegister(&cpu, @intCast(i)).?.*);
        }
    }
}

test "execute: LAR and LSL describe the selectors of user mode" {
    try expectHardware(&.{
        // LAR EAX, CX; LSL EAX, CX
        .{ .code = &.{ 0x0F, 0x02, 0xC1 }, .ecx = 0x1B, .out = .{ 0x00CFFB00, 0x1B, 0 }, .ef_out = 0x40, .mask = 0x40 },
        .{ .code = &.{ 0x0F, 0x02, 0xC1 }, .ecx = 0x23, .out = .{ 0x00CFF300, 0x23, 0 }, .ef_out = 0x40, .mask = 0x40 },
        .{ .code = &.{ 0x0F, 0x03, 0xC1 }, .ecx = 0x23, .out = .{ 0xFFFFFFFF, 0x23, 0 }, .ef_out = 0x40, .mask = 0x40 },
        .{ .code = &.{ 0x0F, 0x03, 0xC1 }, .ecx = 0x3B, .out = .{ 0xFFF, 0x3B, 0 }, .ef_out = 0x40, .mask = 0x40 },
        .{ .code = &.{ 0x66, 0x0F, 0x02, 0xC1 }, .eax = 0x12345678, .ecx = 0x23, .out = .{ 0x1234F300, 0x23, 0 }, .ef_out = 0x40, .mask = 0x40 },
        // The null selector, and one of the kernel's
        .{ .code = &.{ 0x0F, 0x03, 0xC1 }, .eax = 5, .out = .{ 5, 0, 0 }, .ef = 0x40, .mask = 0x40 },
        .{ .code = &.{ 0x0F, 0x02, 0xC1 }, .eax = 5, .ecx = 8, .out = .{ 5, 8, 0 }, .ef = 0x40, .mask = 0x40 },
    });
}

test "execute: BOUND lets an index within its signed bounds pass" {
    for ([_]struct { i32, bool }{ .{ -3, true }, .{ -2, false }, .{ 5, false }, .{ 6, true } }) |case| {
        var mem: [256]u8 = @splat(0xF4);
        @memcpy(mem[0..6], &[_]u8{ 0x62, 0x05, 0x40, 0, 0, 0 });
        var cpu = makeCpu(&mem);
        cpu.memory.write32(0x40, @bitCast(@as(i32, -2)));
        cpu.memory.write32(0x44, 5);
        cpu.eax = @bitCast(case[0]);
        step1(&cpu);
        try testing.expectEqual(case[1], cpu.halted);
    }
}

test "execute: a 66 prefix truncates EIP on near branches" {
    // Each runs at 0x10000, with ECX 0x87654321 and 0x12345678 on the stack.
    for ([_]struct { []const u8, u32, u32 }{
        .{ &.{ 0x66, 0xE8, 0x10, 0x00 }, 0x0014, 0x8FFE },
        .{ &.{ 0x66, 0xE9, 0xF0, 0xFF }, 0xFFF4, 0x9000 },
        .{ &.{ 0x66, 0xEB, 0x10 }, 0x0013, 0x9000 },
        .{ &.{ 0x66, 0x0F, 0x84, 0x10, 0x00 }, 0x0015, 0x9000 },
        .{ &.{ 0x66, 0x74, 0x10 }, 0x0013, 0x9000 },
        .{ &.{ 0x66, 0xC3 }, 0x5678, 0x9002 },
        .{ &.{ 0x66, 0xC2, 4, 0 }, 0x5678, 0x9006 },
        .{ &.{ 0x66, 0xFF, 0xE1 }, 0x4321, 0x9000 },
        .{ &.{ 0x66, 0xFF, 0xD1 }, 0x4321, 0x8FFE },
    }) |case| {
        errdefer std.debug.print("instruction {x}\n", .{case[0]});
        var mem: [0x10100]u8 = @splat(0);
        @memcpy(mem[0x10000..][0..case[0].len], case[0]);
        var cpu = makeCpu(&mem);
        cpu.eip = 0x10000;
        cpu.esp = 0x9000;
        cpu.ecx = 0x87654321;
        cpu.flags.setFlag(flags_mod.FLAG_ZF);
        cpu.memory.write32(0x9000, 0x12345678);
        step1(&cpu);
        try testing.expectEqual([2]u32{ case[1], case[2] }, [2]u32{ cpu.eip, cpu.esp });
    }
}

test "execute: encodings with no meaning raise an illegal instruction" {
    for ([_][2]u8{
        .{ 0x8D, 0xC0 }, .{ 0x62, 0xC0 }, .{ 0xC4, 0xC0 }, .{ 0x8C, 0xF0 }, .{ 0x8E, 0xF8 }, .{ 0x8E, 0xC8 }, .{ 0xFE, 0xF0 }, .{ 0xFF, 0xF8 },
    }) |code| {
        var mem: [256]u8 = @splat(0x90);
        @memcpy(mem[0..2], &code);
        var cpu = makeCpu(&mem);
        step1(&cpu);
        try testing.expect(cpu.halted);
    }
}

test "x87: the status word collects exceptions until FNCLEX" {
    const inf = std.math.inf(f80);
    const nan = std.math.nan(f80);
    const signaling: f80 = @bitCast(@as(u80, 0x7FFF_A000000000000000));
    const denormal = std.math.floatTrueMin(f80);
    // The values a CPU gave: IE 01, DE 02, ZE 04, OE 08, UE 10, PE 20.
    for ([_]struct { []const u8, []const f80, u16 }{
        .{ &.{ 0xD8, 0xF1 }, &.{ 1, 0 }, 0x04 }, // FDIV
        .{ &.{ 0xD8, 0xF1 }, &.{ 0, 0 }, 0x01 },
        .{ &.{ 0xD8, 0xF1 }, &.{ 6, 3 }, 0x00 },
        .{ &.{ 0xD8, 0xF1 }, &.{ 1, 3 }, 0x20 },
        .{ &.{ 0xD8, 0xF1 }, &.{ inf, 0 }, 0x00 },
        .{ &.{ 0xD8, 0xC1 }, &.{ inf, -inf }, 0x01 }, // FADD
        .{ &.{ 0xD8, 0xC1 }, &.{ nan, 1 }, 0x00 },
        .{ &.{ 0xD8, 0xC1 }, &.{ signaling, 1 }, 0x01 },
        .{ &.{ 0xD8, 0xC1 }, &.{ 1, denormal }, 0x22 },
        .{ &.{ 0xD8, 0xC9 }, &.{ 0x1p16000, 0x1p16000 }, 0x28 }, // FMUL
        .{ &.{ 0xD8, 0xC9 }, &.{ 0x1p-16000, 0x1p-16000 }, 0x30 },
        .{ &.{ 0xD9, 0xFA }, &.{-1}, 0x01 }, // FSQRT
        .{ &.{ 0xD9, 0xFA }, &.{2}, 0x20 },
        .{ &.{ 0xD9, 0xFC }, &.{1.5}, 0x20 }, // FRNDINT
        .{ &.{ 0xD9, 0xF1 }, &.{ 0, 1 }, 0x04 }, // FYL2X
        .{ &.{ 0xD9, 0xF4 }, &.{0}, 0x04 }, // FXTRACT
        .{ &.{ 0xD8, 0xD1 }, &.{ nan, 1 }, 0x01 }, // FCOM
        .{ &.{ 0xDD, 0xE1 }, &.{ nan, 1 }, 0x00 }, // FUCOM
        .{ &.{ 0xDD, 0xE1 }, &.{ signaling, 1 }, 0x01 },
        .{ &.{ 0xDB, 0xF1 }, &.{ nan, 1 }, 0x01 }, // FCOMI
        .{ &.{ 0xDB, 0xE9 }, &.{ nan, 1 }, 0x00 }, // FUCOMI
        .{ &.{ 0xDB, 0x15, 0x40, 0, 0, 0 }, &.{0x1p40}, 0x01 }, // FIST
        .{ &.{ 0xDB, 0x15, 0x40, 0, 0, 0 }, &.{1.5}, 0x20 },
        .{ &.{ 0xDD, 0x15, 0x40, 0, 0, 0 }, &.{0x1p2000}, 0x28 }, // FST m64
        .{ &.{ 0xDD, 0x15, 0x40, 0, 0, 0 }, &.{0x1p-2000}, 0x30 },
        .{ &.{ 0xDF, 0x35, 0x40, 0, 0, 0 }, &.{1e19}, 0x01 }, // FBSTP
        .{ &.{ 0xD9, 0x05, 0x44, 0, 0, 0 }, &.{}, 0x01 }, // FLD m32 of a signaling NaN
        // What an exception left stays through an exact operation, and goes
        // with FNCLEX.
        .{ &.{ 0xD8, 0xF1, 0xD9, 0xC0, 0xD8, 0xC0 }, &.{ 1, 0 }, 0x04 },
        .{ &.{ 0xD8, 0xF1, 0xDB, 0xE2 }, &.{ 1, 0 }, 0x00 },
    }) |case| {
        errdefer std.debug.print("instruction {x} of {any}\n", .{ case[0], case[1] });
        var mem: [256]u8 = @splat(0xF4);
        @memcpy(mem[0..case[0].len], case[0]);
        var cpu = makeCpu(&mem);
        cpu.memory.write32(0x44, 0x7F800001);
        for (0..case[1].len) |i| cpu.fpu.push(case[1][case[1].len - 1 - i]);
        run(&cpu);
        try testing.expectEqual(case[2], cpu.fpu.status_word & 0xFF);
    }
}

test "x87: a stack fault gives the indefinite NaN and tells its direction in C1" {
    const indefinite: u80 = 0xFFFF_C000000000000000;
    // Nine loads; the ninth finds its register in use.
    var mem: [256]u8 = @splat(0xF4);
    for (0..9) |i| mem[i * 2 ..][0..2].* = .{ 0xD9, 0xE8 }; // FLD1
    var cpu = makeCpu(&mem);
    run(&cpu);
    try testing.expectEqual(@as(u16, 0x241), cpu.fpu.status_word & 0x2FF);
    try testing.expectEqual(indefinite, @as(u80, @bitCast(cpu.fpu.st(0))));

    for ([_][]const u8{
        &.{ 0xD8, 0xC1 }, // FADD ST(0), ST(1)
        &.{ 0xD9, 0xC1 }, // FLD ST(1)
        &.{ 0xD9, 0xFE }, // FSIN
        &.{ 0xD9, 0xFB }, // FSINCOS
        &.{ 0xDA, 0xC1 }, // FCMOVB, whose condition does not hold
    }) |code| {
        errdefer std.debug.print("instruction {x}\n", .{code});
        mem = @splat(0xF4);
        @memcpy(mem[0..code.len], code);
        cpu = makeCpu(&mem);
        run(&cpu);
        try testing.expectEqual(@as(u16, 0x41), cpu.fpu.status_word & 0x2FF);
        try testing.expectEqual(indefinite, @as(u80, @bitCast(cpu.fpu.st(0))));
    }
}

test "x87: an unmasked exception reaches the guest at the next waiting instruction" {
    // FNCLEX and FNSTSW AX do not wait; FWAIT and FLD1 do.
    for ([_]struct { u16, []const f80, []const u8, u32 }{
        .{ 0x1332, &.{ 1, 0 }, &.{0x9B}, 0xC000008E }, // the control word of Delphi
        .{ 0x1332, &.{ 0, 0 }, &.{ 0xDF, 0xE0, 0xD9, 0xE8 }, 0xC0000090 },
        .{ 0x1332, &.{}, &.{ 0xD9, 0xE8 }, 0xC0000092 },
        .{ 0x1332, &.{ 0x1p16000, 0x1p-16000 }, &.{0x9B}, 0xC0000091 },
        .{ 0x1332, &.{ 1, 3 }, &.{0x9B}, 0 }, // inexact, which it masks
        .{ 0x1332, &.{ 1, 0 }, &.{ 0xDB, 0xE2, 0xD9, 0xE8 }, 0 },
        .{ 0x027F, &.{ 1, 0 }, &.{0x9B}, 0 },
    }) |case| {
        errdefer std.debug.print("control word {x}, {any}\n", .{ case[0], case[1] });
        var mem: [256]u8 = @splat(0xF4);
        mem[0..2].* = .{ 0xD8, 0xF1 }; // FDIV ST(0), ST(1)
        @memcpy(mem[2..][0..case[2].len], case[2]);
        // The TEB, for the exit status that names the exception
        @memset(mem[0x80..], 0);
        var cpu = makeCpu(&mem);
        cpu.fs_base = 0x80;
        cpu.memory.write32(0x80, 0xFFFFFFFF);
        cpu.fpu.setControlWord(case[0]);
        cpu.esp = 0x10;
        for (0..case[1].len) |i| cpu.fpu.push(case[1][case[1].len - 1 - i]);
        run(&cpu);
        if (case[3] != 0) try testing.expectEqual(case[3], cpu.eax) else try testing.expect(cpu.eax < 0x10000);
    }
}

test "x87: FSIN, FCOS and FPTAN reduce with 66 bits of pi" {
    const cpu_values = [_]struct { u80, [3]u80 }{
        .{ 0x4000_C90FDAA22168C000, .{ 0x3FCA_8D30000000000000, 0xBFFF_8000000000000000, 0xBFCA_8D30000000000000 } }, // pi as an f64
        .{ 0x4013_C90FDAA22168C000, .{ 0xBFDD_8D30000000000000, 0x3FFF_8000000000000000, 0xBFDD_8D30000000000000 } },
        .{ 0xC01C_EE6B280000000000, .{ 0xBFFE_8BBC65741F647991, 0x3FFE_D67FC639B14BCF40, 0xBFFE_A6C5924F20E15F4A } }, // -1e9
        .{ 0x403A_DE0B6B3A76400000, .{ 0xBFFE_FE293239D98B5DC4, 0x3FFB_F50B31631BCFD88C, 0xC002_84C32E183A850C22 } }, // 1e18
    };
    for (cpu_values) |case| {
        for ([_]u8{ 0xFE, 0xFF, 0xF2 }, case[1]) |op, want| {
            var mem = [_]u8{ 0xD9, op } ++ @as([30]u8, @splat(0xF4));
            var cpu = makeCpu(&mem);
            cpu.fpu.push(@bitCast(case[0]));
            run(&cpu);
            const got = cpu.fpu.st(if (op == 0xF2) 1 else 0);
            try testing.expectApproxEqRel(@as(f80, @bitCast(want)), got, 0x1p-61);
        }
    }
}
