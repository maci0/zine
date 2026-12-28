//! x86_64 compatibility mode thunk pool and signal-based dispatcher.
//!
//! On x86_64 hosts, 32-bit PE code runs in CPU compatibility mode (CS=0x23).
//! API calls use INT 0xFE which triggers SIGSEGV; the signal handler runs in
//! 64-bit mode, marshals 32-bit args from the guest stack, calls the 64-bit
//! Zig stub, writes the result to EAX in the ucontext, and resumes the guest.
//!
//! This module provides:
//!   - A thunk pool: executable memory in the low 4GB (MAP_32BIT) containing
//!     INT 0xFE + thunk_id stubs (6 bytes each).
//!   - allocThunk(): write a stub and return its 32-bit address for IAT patching.
//!   - allocData(): copy data exports into the pool (must be < 4GB for guest).
//!   - makeExitStub(): thunk that calls std.process.exit.
//!   - dispatchFromSignal(): called from the SIGSEGV handler to service INT 0xFE.
//!   - enterCompatMode(): iretq trampoline to switch CS to 0x23 and start the PE.

const std = @import("std");
const platform = @import("../platform.zig");
const thunks = @import("thunks.zig");
const log = @import("../log.zig");
const compat_handoff = @import("../platform/compat_handoff.zig");
const trace = @import("../trace.zig");
const profiler = @import("../profiler.zig");
const signal_context = @import("../platform/signal_context.zig");
const Cpu = @import("cpu.zig").Cpu;
const REG = signal_context.REG;

const POOL_SIZE = 256 * 1024; // 256KB

var pool_base: ?[*]align(4096) u8 = null;
var pool_cursor: u32 = 0;

/// Exit thunk ID, registered during init().
var exit_thunk_id: u32 = 0;

/// Called with (EBP, ECX, target, args...), calls the target with those.
pub var register_call_stub: u32 = 0;
/// Entered with ESP at EFLAGS, a PUSHAD block and EIP, loads them.
pub var register_load_stub: u32 = 0;

/// Returns the pool address range [start, end) for range checks.
pub fn getPoolRange() ?[2]usize {
    if (pool_base) |base| {
        const start = @intFromPtr(base);
        return .{ start, start + POOL_SIZE };
    }
    return null;
}

/// Initialize the thunk pool. Must be called before any allocThunk/allocData.
pub fn init() !void {
    const mem = try platform.mmap(null, POOL_SIZE, true, -1, 0, false, false);
    pool_base = mem.ptr;
    pool_cursor = 0;
    // Publish for the signal handler through the leaf, so
    // platform/native.zig never imports this module (cycle).
    compat_handoff.pool_range = getPoolRange();
    compat_handoff.dispatch_from_signal = &dispatchFromSignal;

    // Register the exit thunk
    exit_thunk_id = thunks.registerThunk(.{
        .name = "__compat_exit",
        .param_count = null,
        .handler = &exitHandler,
    });

    // Everything callCompat32Args needs is set up here, before a second guest
    // thread exists.
    return_thunk_id = thunks.registerThunk(.{
        .name = "__compat_return",
        .param_count = null,
        .handler = &struct {
            fn handler(_: *Cpu) void {}
        }.handler,
    });
    return_stub = allocThunk(return_thunk_id) orelse return error.OutOfMemory;
    // pop eax; pop ebp; pop ecx; pop edx; push eax; jmp edx
    register_call_stub = allocData("\x58\x5D\x59\x5A\x50\xFF\xE2", 7) orelse return error.OutOfMemory;
    // popfd; popad; ret
    register_load_stub = allocData("\x9D\x61\xC3", 3) orelse return error.OutOfMemory;
    call_stacks = try platform.mmap(null, MAX_COMPAT_CALLS * CALL_STACK_SIZE, true, -1, 0, false, false);
}

fn exitHandler(cpu: *Cpu) void {
    exitWith(cpu.eax);
}

/// The guest's entry point returned `eax` to the exit stub.
fn exitWith(eax: u32) noreturn {
    log.info("guest exited: entry point returned (EAX={d})", .{eax});
    profiler.dump();
    std.process.exit(0);
}

/// Allocate a thunk stub (INT 0xFE + thunk_id) in the pool.
/// Returns the 32-bit address of the stub, suitable for writing into an IAT slot.
pub fn allocThunk(thunk_id: u32) ?u32 {
    var code = [_]u8{ 0xCD, 0xFE, 0, 0, 0, 0 };
    std.mem.writeInt(u32, code[2..], thunk_id, .little);
    return allocCopy(&code, 2);
}

/// Copy data into the pool so it has a 32-bit address accessible to the guest.
/// Returns the 32-bit address of the copied data.
pub fn allocData(src: [*]const u8, size: u32) ?u32 {
    return allocCopy(src[0..size], 8);
}

fn allocCopy(src: []const u8, alignment: u32) ?u32 {
    const base = pool_base orelse return null;
    const offset = std.mem.alignForward(u32, pool_cursor, alignment);
    if (offset + src.len > POOL_SIZE) return null;
    @memcpy(base[offset..][0..src.len], src);
    pool_cursor = @intCast(offset + src.len);
    return @intCast(@intFromPtr(base) + offset);
}

/// Returns the 32-bit address of an exit stub. When the PE's entry point
/// returns, it will hit this address which triggers INT 0xFE -> exit.
pub fn makeExitStub() u32 {
    return allocThunk(exit_thunk_id) orelse 0;
}

/// Dispatch an INT 0xFE thunk from the SIGSEGV signal handler.
/// Called when the signal handler detects `CD FE` at the faulting IP.
///
/// Reads the guest stack (32-bit ESP from ucontext), calls the 64-bit
/// Zig stub, writes the return value to EAX, adjusts ESP for stdcall,
/// and sets RIP to the return address so the guest resumes after the CALL.
pub fn dispatchFromSignal(uctx: *signal_context.ucontext_t, thunk_id: u32) void {
    if (thunk_id >= thunks.MAX_THUNKS) {
        log.err("compat_thunks: invalid thunk ID {d}", .{thunk_id});
        std.process.exit(1);
    }

    const regs = signal_context.gregs(uctx);

    // Check if this is the return thunk from callCompat32.
    // The 32-bit function returned via RET to our stub. EAX holds the result.
    if (return_thunk_id != 0 and thunk_id == return_thunk_id) {
        if (trace.enable_tracing) {
            trace.print("compat: return thunk fired, slot={?d} eax=0x{X}\n", .{
                callSlotOf(uctx), @as(usize, @bitCast(regs[REG.RAX])),
            });
        }
        returnFromCompat(uctx);
        return; // return to kernel which will restore the modified ucontext
    }

    const entry = thunks.getEntry(thunk_id) orelse {
        log.err("compat_thunks: unregistered thunk ID {d}", .{thunk_id});
        std.process.exit(1);
    };

    // Guest ESP is in the low 32 bits of RSP
    var guest_esp: u32 = @truncate(@as(usize, @bitCast(regs[REG.RSP])));

    // The CALL instruction pushed a 32-bit return address onto the guest stack
    const ret_addr = @as(*align(1) const u32, @ptrFromInt(@as(usize, guest_esp))).*;
    guest_esp += 4; // pop return address

    const target_addr = entry.native_addr;

    // This thunk has no native address, and entry.handler only runs on the
    // interpreter path.
    if (thunk_id == exit_thunk_id) exitWith(@truncate(@as(usize, @bitCast(regs[REG.RAX]))));

    if (target_addr == 0) {
        log.warn("compat_thunks: null native address for thunk {d} ({s})", .{ thunk_id, entry.name });
        regs[REG.RAX] = 0;
        regs[REG.RSP] = @as(usize, guest_esp);
        regs[REG.RIP] = @as(usize, ret_addr);
        return;
    }

    if (target_addr == @intFromPtr(&thunks.not_implemented_stub)) thunks.exitUnimplemented(ret_addr);

    if (entry.helper) |helper| return runHelper(uctx, helper, guest_esp, ret_addr);

    // Only what the stub takes: the guest's stack may end right after it.
    var args: [16]u32 = undefined;
    const arg_count = @min(entry.native_param_bytes / 4, 16);
    for (args[0..arg_count], 0..) |*arg, i| {
        arg.* = @as(*align(1) const u32, @ptrFromInt(@as(usize, guest_esp) + i * 4)).*;
    }
    if (arg_count < 16) @memset(args[arg_count..], 0);

    // For variadic functions (printf, sprintf, etc.), the native stub expects
    // the last parameter to be a pointer to the remaining args on the guest stack.
    // Replace args[va_fixed] with the guest stack address of the variadic args.
    if (entry.native_va_fixed > 0) {
        const va_idx = entry.native_va_fixed;
        args[va_idx] = guest_esp + @as(u32, va_idx) * 4;
    }

    if (trace.enable_tracing) {
        trace.print("compat: thunk {d} ({s}) ret=0x{X} esp=0x{X} args=[{X},{X},{X},{X}] va={d}\n", .{ thunk_id, entry.name, ret_addr, guest_esp, args[0], args[1], args[2], args[3], entry.native_va_fixed });
    }

    // Call the 64-bit stub
    const guest_ecx: u32 = @truncate(@as(usize, @bitCast(regs[REG.RCX])));
    const result = thunks.callStub(target_addr, entry.typed_call, entry.native_conv, entry.native_param_bytes, &args, guest_ecx);
    guest_esp += result.pop;

    // Set return value and resume guest at the return address
    regs[REG.RAX] = @as(usize, result.value.eax);
    if (result.value.edx) |edx| regs[REG.RDX] = @as(usize, edx);
    if (result.value.st0) |st0| pushSt0(signal_context.fpregs64(uctx), st0);
    regs[REG.RSP] = @as(usize, guest_esp);
    regs[REG.RIP] = @as(usize, ret_addr);
}

/// Runs a register helper on the guest state that sigreturn restores.
/// `guest_esp` is the stack pointer above `ret_addr`.
fn runHelper(uctx: *signal_context.ucontext_t, helper: thunks.RegisterHelper, guest_esp: u32, ret_addr: u32) void {
    const gregs = signal_context.gregs(uctx);
    // In the order of `Cpu.gprs`.
    const registers = [_]usize{ REG.RAX, REG.RCX, REG.RDX, REG.RBX, REG.RSP, REG.RBP, REG.RSI, REG.RDI };
    var cpu: Cpu = .{ .memory = .{ .base = &.{}, .native_linear = true } };
    for (cpu.gprs(), registers) |*value, register| value.* = @truncate(gregs[register]);
    cpu.esp = guest_esp;
    if (helper == ._EH_prolog) {
        // The TEB's own address, the base of the guest's FS.
        cpu.fs_base = @intCast(@import("../teb_layout.zig").currentTebAddr());
    }
    const fp = signal_context.fpregs64(uctx);
    var operands: [2]f80 = undefined;
    for (operands[0..helper.x87Operands()]) |*operand| operand.* = popSt0(fp);
    for (0..helper.x87Operands()) |i| cpu.fpu.push(operands[helper.x87Operands() - 1 - i]);
    const from_slot = if (helper == .longjmp) stackSlot(guest_esp) else null;
    helper.run(&cpu, ret_addr);
    if (from_slot != null and stackSlot(cpu.esp) != from_slot) {
        const used = slots_used.load(.monotonic);
        if (used != 0) _ = slot_maybe_stale.fetchOr(used, .release);
    }
    if (cpu.fpu.top != 0) pushSt0(fp, cpu.fpu.pop()); // a result
    for (cpu.gprs(), registers) |value, register| gregs[register] = value;
    gregs[REG.RIP] = cpu.eip;
}

const FpRegs = signal_context.FpRegs64;

/// Pushes `value` on the x87 stack that sigreturn restores. FXSAVE keeps the
/// registers in stack order, so the other seven move, and one tag bit per
/// physical register, set when it is in use.
fn pushSt0(fp: *align(1) FpRegs, value: f80) void {
    const top = @as(u3, @truncate(fp.swd >> 11)) -% 1;
    fp.swd = fp.swd & ~@as(u16, 7 << 11) | @as(u16, top) << 11;
    fp.ftw |= @as(u16, 1) << top;
    @memmove(fp.st[1..], fp.st[0..7]);
    @as(*align(1) f80, @ptrCast(&fp.st[0])).* = value;
}

/// Undoes `pushSt0`.
fn popSt0(fp: *align(1) FpRegs) f80 {
    const value = @as(*align(1) const f80, @ptrCast(&fp.st[0])).*;
    const top: u3 = @truncate(fp.swd >> 11);
    fp.swd = fp.swd & ~@as(u16, 7 << 11) | @as(u16, top +% 1) << 11;
    fp.ftw &= ~(@as(u16, 1) << top);
    @memmove(fp.st[0..7], fp.st[1..]);
    return value;
}

// callCompat32: call a 32-bit function from 64-bit mode and return

/// Saved state for returning from one compat mode call. Calls nest (DllMain
/// -> _initterm -> callCompat32 for each init function) and run on several
/// guest threads at once, so each claims its own slot: a state entry and the
/// stack of the same index. The return thunk finds the slot from ESP.
/// The callee-saved registers are not held here: the asm block pushes and
/// pops them on the stack, so only the two addresses it takes by name and the
/// returned value live in the struct.
const SavedState = extern struct {
    rsp: u64,
    rip: u64,
    /// FS selector for the guest code; the asm reads it at offset 16.
    guest_fs: u32,
    result: u32,
    /// The control word Windows starts a thread with, which the asm loads
    /// from offset 24: 53-bit precision, exceptions masked.
    control_word: u16 = 0x027F,
    /// 32-bit compat CS selector; the asm reads it at offset 26.
    compat_cs: u16 = 0x23,
    /// 32-bit compat DS/ES/SS selector; the asm reads it at offset 28.
    compat_ds: u16 = 0x2B,
};

const MAX_COMPAT_CALLS = 32;
const CALL_STACK_SIZE = 1024 * 1024;
var saved_states: [MAX_COMPAT_CALLS]SavedState = undefined;
var call_stacks: []align(4096) u8 = &.{};
/// One bit per claimed slot.
var slots_used: std.atomic.Value(u32) = .init(0);
/// Bitmask of slots that may have been abandoned by a non-local exit
/// (`leaveThread`, `enterCompatMode`, or `longjmp`). Gates the 32-atomic
/// `ownedSlots` scan in `claimCallSlot`.
var slot_maybe_stale: std.atomic.Value(u32) = .init(0);
/// Host thread id that claimed each slot, 0 while it is free.
var slot_owners: [MAX_COMPAT_CALLS]std.atomic.Value(u64) = @splat(.init(0));
var return_thunk_id: u32 = 0;
var return_stub: u32 = 0;
threadlocal var cached_tid: u64 = 0;

inline fn currentTid() u64 {
    if (comptime !platform.is_x86_64) return 0;
    var tid = cached_tid;
    if (tid == 0) {
        @branchHint(.unlikely);
        tid = platform.threadId();
        cached_tid = tid;
    }
    return tid;
}

fn claimCallSlot() ?u5 {
    const tid = currentTid();
    var used = slots_used.load(.monotonic);
    if (used != 0 and ((slot_maybe_stale.load(.acquire) & used) != 0 or used == std.math.maxInt(u32))) {
        @branchHint(.unlikely);
        releaseStaleSlotsOf(tid);
        used = slots_used.load(.monotonic);
    }
    while (used != std.math.maxInt(u32)) {
        const slot: u5 = @intCast(@ctz(~used));
        const bit = @as(u32, 1) << slot;
        used = slots_used.cmpxchgWeak(used, used | bit, .acquire, .monotonic) orelse {
            if ((slot_maybe_stale.load(.monotonic) & bit) != 0) {
                @branchHint(.unlikely);
                _ = slot_maybe_stale.fetchAnd(~bit, .monotonic);
            }
            slot_owners[slot].store(tid, .monotonic);
            return slot;
        };
    }
    return null;
}

fn ownedSlots(tid: u64) u32 {
    var mask: u32 = 0;
    for (&slot_owners, 0..) |*owner, slot| {
        if (owner.load(.monotonic) == tid) mask |= @as(u32, 1) << @intCast(slot);
    }
    return mask;
}

/// The calls the calling thread is inside: its stack pointer is on the
/// innermost one's stack, and each saved RSP on the stack of the call around
/// it. Guest code can leave a call without returning (an SEH handler jumps to
/// its catch block, ExitThread), so an owned slot not among these is stale.
fn activeSlots(sp: usize) struct { mask: u32, outermost: ?usize } {
    var mask: u32 = 0;
    var outermost: ?usize = null;
    var at = sp;
    while (stackSlot(at)) |slot| {
        const bit = @as(u32, 1) << @intCast(slot);
        if (mask & bit != 0) break;
        mask |= bit;
        outermost = slot;
        at = saved_states[slot].rsp;
    }
    return .{ .mask = mask, .outermost = outermost };
}

fn releaseCallSlots(mask: u32) void {
    if (mask == 0) return;
    var left = mask;
    while (left != 0) : (left &= left - 1) slot_owners[@ctz(left)].store(0, .monotonic);
    if ((slot_maybe_stale.load(.monotonic) & mask) != 0) {
        @branchHint(.unlikely);
        _ = slot_maybe_stale.fetchAnd(~mask, .monotonic);
    }
    _ = slots_used.fetchAnd(~mask, .release);
}

/// Ends the guest thread the caller runs in: its outermost `callCompat32`
/// returns `exit_code`. The caller there releases the inner slots, once RSP is
/// off their stacks (`releaseStaleSlots`). The abandoned signal frames need no
/// return: the handler runs with nothing blocked, on the guest's own stack.
pub fn leaveThread(exit_code: u32) noreturn {
    const active = activeSlots(@frameAddress());
    const slot = active.outermost orelse {
        log.err("compat_thunks: thread exit outside the compat call stacks", .{});
        std.process.exit(1);
    };
    const abandoned = active.mask & ~(@as(u32, 1) << @intCast(slot));
    if (abandoned != 0) _ = slot_maybe_stale.fetchOr(abandoned, .release);
    const state = &saved_states[slot];
    state.result = exit_code;
    asm volatile (
        \\ movq %[rsp], %%rsp
        \\ jmpq *%[rip]
        :
        : [rsp] "r" (state.rsp),
          [rip] "r" (state.rip),
        : .{ .memory = true });
    unreachable;
}

/// Frees the calls this thread left without returning.
pub fn releaseStaleSlots() void {
    if (slots_used.load(.monotonic) == 0) return;
    releaseStaleSlotsOf(currentTid());
}

fn releaseStaleSlotsOf(tid: u64) void {
    releaseCallSlots(ownedSlots(tid) & ~activeSlots(@frameAddress()).mask);
}

/// The slot whose stack holds the guest ESP, or null when it is on none.
fn callSlotOf(uctx: *signal_context.ucontext_t) ?usize {
    const regs = signal_context.gregs(uctx);
    return stackSlot(@as(u32, @truncate(@as(usize, @bitCast(regs[REG.RSP])))));
}

fn stackSlot(address: usize) ?usize {
    const offset = address -% @intFromPtr(call_stacks.ptr);
    return if (offset < call_stacks.len) offset / CALL_STACK_SIZE else null;
}

/// Signal-level return handler. Called by dispatchFromSignal for the return thunk.
/// Restores 64-bit mode by modifying the ucontext.
fn returnFromCompat(uctx: *signal_context.ucontext_t) void {
    const slot = callSlotOf(uctx) orelse {
        log.err("compat_thunks: return with ESP outside the compat call stacks", .{});
        std.process.exit(1);
    };
    const regs = signal_context.gregs(uctx);
    const s = &saved_states[slot];
    s.result = @truncate(@as(usize, @bitCast(regs[REG.RAX])));
    // Restore RSP to the point where callee-saved regs were pushed.
    // The landing label (s.rip) will pop them and continue in callCompat32.
    regs[REG.RSP] = @bitCast(s.rsp);
    regs[REG.RIP] = @bitCast(s.rip);
    // Set CS back to 64-bit long mode (0x33 on Linux, 0x2B on macOS).
    signal_context.setCs(uctx, platform.hostCs());
}

/// Call a 32-bit function with up to 4 u32 arguments via compat mode (CS=0x23).
/// Uses iretq to enter 32-bit mode. The function's RET hits a return thunk
/// (INT 0xFE) which modifies the ucontext to resume at a landing label here.
pub noinline fn callCompat32(target: u32, arg0: u32, arg1: u32, arg2: u32) u32 {
    return callCompat32_4(target, arg0, arg1, arg2, 0);
}

pub noinline fn callCompat32_4(target: u32, arg0: u32, arg1: u32, arg2: u32, arg3: u32) u32 {
    return callCompat32Args(target, &.{ arg0, arg1, arg2, arg3 });
}

/// callCompat32 for any argument count the space above the entry ESP holds:
/// the frame starts 64 bytes below the slot's top, so 14 dwords fit after the
/// return address.
pub noinline fn callCompat32Args(target: u32, args: []const u32) u32 {
    if (comptime !platform.is_x86_64) return 0;
    std.debug.assert(args.len <= 14);
    // Each guard below reports itself: the caller records this return value as
    // a thread exit code, so with a plain 0 a thread that never ran would look
    // like a clean exit.
    if (pool_base == null) {
        log.err("compat: no thunk pool, cannot call a 32-bit target", .{});
        return 0;
    }
    const slot = claimCallSlot() orelse {
        log.err("compat: more than {d} 32-bit calls at once", .{MAX_COMPAT_CALLS});
        return 0;
    };
    const esp: u32 = @intCast(@intFromPtr(call_stacks.ptr) + (@as(usize, slot) + 1) * CALL_STACK_SIZE - 64);

    // Build stdcall frame: [ret_stub] [args...]
    const stack_ptr = @as([*]u32, @ptrFromInt(@as(usize, esp)));
    stack_ptr[0] = return_stub;
    @memcpy(stack_ptr[1..][0..args.len], args);

    const save_entry = &saved_states[slot];
    save_entry.* = .{
        .rsp = 0,
        .rip = 0,
        .guest_fs = platform.guestFs(),
        .result = 0,
        .compat_cs = platform.compatCs(),
        .compat_ds = platform.compatDs(),
    };

    // Use inline asm to: save callee-saved regs, do iretq into compat mode,
    // and provide a landing label for returnFromCompat to jump to.
    asm volatile (
    // Save callee-saved registers on the current stack
        \\ pushq %%rbx
        \\ pushq %%r12
        \\ pushq %%r13
        \\ pushq %%r14
        \\ pushq %%r15
        \\ pushq %%rbp
        // and the inputs, which 32-bit code or leaveThread's caller changes
        \\ pushq %%rcx
        \\ pushq %%rdx
        \\ pushq %%rsi
        \\ pushq %%rdi
        // Save RSP so returnFromCompat can restore it
        \\ movq %%rsp, (%%rsi)
        // Save the landing address (label after iretq)
        \\ leaq 1f(%%rip), %%rax
        \\ movq %%rax, (%%rdi)
        // Build iretq frame
        \\ movzwq 28(%%rsi), %%rax
        \\ movw %%ax, %%ds
        \\ movw %%ax, %%es
        \\ subq $40, %%rsp
        \\ movq %%rax, 32(%%rsp)
        \\ movq %%rcx, 24(%%rsp)
        \\ movq $0x202, %%rax
        \\ movq %%rax, 16(%%rsp)
        \\ movzwq 26(%%rsi), %%rax
        \\ movq %%rax, 8(%%rsp)
        \\ movq %%rdx, (%%rsp)
        \\ fldcw 24(%%rsi)
        // Last, as host thread-locals are out of reach from here on. The
        // return thunk's signal handler puts FS back.
        \\ movl 16(%%rsi), %%eax
        \\ testl %%eax, %%eax
        \\ jz 2f
        \\ movw %%ax, %%fs
        \\ 2:
        \\ iretq
        // Landing: returnFromCompat restored RSP here and set RIP to 1:
        // The host computes with the ABI's 64-bit precision.
        \\ 1:
        \\ fninit
        \\ popq %%rdi
        \\ popq %%rsi
        \\ popq %%rdx
        \\ popq %%rcx
        \\ popq %%rbp
        \\ popq %%r15
        \\ popq %%r14
        \\ popq %%r13
        \\ popq %%r12
        \\ popq %%rbx
        :
        : [save_rsp_ptr] "{rsi}" (&save_entry.rsp),
          [save_rip_ptr] "{rdi}" (&save_entry.rip),
          [guest_esp] "{rcx}" (@as(u64, esp)),
          [guest_eip] "{rdx}" (@as(u64, target)),
        : .{ .rax = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .memory = true, .cc = true, .fpsr = true, .mxcsr = true, .xmm0 = true, .xmm1 = true, .xmm2 = true, .xmm3 = true, .xmm4 = true, .xmm5 = true, .xmm6 = true, .xmm7 = true, .xmm8 = true, .xmm9 = true, .xmm10 = true, .xmm11 = true, .xmm12 = true, .xmm13 = true, .xmm14 = true, .xmm15 = true });

    // returnFromCompat wrote the result and restored RSP/RIP to land here
    const result = save_entry.result;
    releaseCallSlots(@as(u32, 1) << slot);
    return result;
}

/// Switch from 64-bit long mode to 32-bit compatibility mode and jump to the PE
/// entry point. Uses iretq to change CS to the 32-bit compat selector.
///
/// `entry_point`: 32-bit VA of the PE entry point
/// `guest_esp`: 32-bit VA of the guest stack (with exit stub pushed)
pub fn enterCompatMode(entry_point: u32, guest_esp: u32) noreturn {
    // iretq stack frame (pushed in reverse order):
    //   SS     = compatDs() (user data segment, 32-bit compat)
    //   RSP    = guest_esp
    //   RFLAGS = 0x202 (IF set)
    //   CS     = compatCs() (user code segment, 32-bit compat)
    //   RIP    = entry_point
    //
    // Build the iretq frame in memory rather than using push instructions,
    // to avoid Zig's x86_64 encoder issues with push operand sizing.
    if (comptime !platform.is_x86_64) unreachable;
    const used = slots_used.load(.monotonic);
    if (used != 0) _ = slot_maybe_stale.fetchOr(used, .release);
    asm volatile (
        \\ movw %%r9w, %%ds
        \\ movw %%r9w, %%es
        \\ subq $40, %%rsp
        \\ movq %%r9, 32(%%rsp)
        \\ movq %%rcx, 24(%%rsp)
        \\ movq $0x202, %%rax
        \\ movq %%rax, 16(%%rsp)
        \\ movq %%r8, 8(%%rsp)
        \\ movq %%rdx, (%%rsp)
        \\ pushq %%rax
        \\ movw $0x027F, %%ax
        \\ pushw %%ax
        \\ fldcw (%%rsp)
        \\ popw %%ax
        \\ popq %%rax
        \\ xorq %%rbp, %%rbp
        \\ testl %%esi, %%esi
        \\ jz 2f
        \\ movw %%si, %%fs
        \\ 2:
        \\ iretq
        :
        : [guest_fs] "{esi}" (@as(u32, platform.guestFs())),
          [esp_val] "{rcx}" (@as(u64, guest_esp)),
          [eip] "{rdx}" (@as(u64, entry_point)),
          [cs_val] "{r8}" (@as(u64, platform.compatCs())),
          [ds_val] "{r9}" (@as(u64, platform.compatDs())),
        : .{ .rax = true, .rbp = true, .memory = true });
    unreachable;
}

test "a 32-bit call starts with the control word of Windows and gives the host's back" {
    if (comptime !platform.is_x86_64) return error.SkipZigTest;
    const signals = if (comptime platform.is_macos)
        [_]std.posix.SIG{ .SEGV, .BUS, .FPE, .ILL }
    else
        [_]std.posix.SIG{ .SEGV, .FPE, .ILL };
    var saved: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &saved) |sig, *action| std.posix.sigaction(sig, null, action);
    platform.installSegfaultHandler();
    defer for (signals, &saved) |sig, *action| std.posix.sigaction(sig, action, null);
    try init();

    // push 0; fnstcw [esp]; pop eax; ret 16
    const code = allocData("\x6A\x00\xD9\x3C\x24\x58\xC2\x10\x00", 9).?;
    try std.testing.expectEqual(@as(u32, 0x027F), callCompat32(code, 0, 0, 0));
    var control_word: u16 = 0;
    asm volatile ("fnstcw %[word]"
        : [word] "=m" (control_word),
    );
    try std.testing.expectEqual(@as(u16, 0x037F), control_word);
}

test "compat_thunks: stale slot gating reclaims abandoned slots without leaking" {
    if (comptime !platform.is_x86_64) return error.SkipZigTest;
    if (pool_base == null) try init();

    // Claim a slot as if abandoned on this thread (RSP is not on its call stack).
    const abandoned = claimCallSlot() orelse return error.TestUnexpectedResult;
    const abandoned_bit = @as(u32, 1) << abandoned;
    // Without slot_maybe_stale set, claiming a second slot skips the stale scan.
    const second = claimCallSlot() orelse return error.TestUnexpectedResult;
    try std.testing.expect(second != abandoned);
    releaseCallSlots(@as(u32, 1) << second);

    // Marking the slot stale causes the next claimCallSlot() to reclaim it.
    _ = slot_maybe_stale.fetchOr(abandoned_bit, .release);
    const reclaimed = claimCallSlot() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(abandoned, reclaimed);
    releaseCallSlots(@as(u32, 1) << reclaimed);
    try std.testing.expectEqual(@as(u32, 0), slots_used.load(.monotonic));
}
