//! KERNEL32 error and exception handling functions.

const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const platform = @import("../../platform.zig");
const w32cc = @import("../../calling_convention.zig");
/// SEH handoff state shared with the signal handler. Lives in the platform
/// layer (`platform/seh_state.zig`) so `platform/native.zig` never imports
/// this stub module.
const seh_state = @import("../../platform/seh_state.zig");
const teb_layout = @import("../../teb_layout.zig");

/// Guest exception record / CPU context handed to SEH handlers. Aliases of
/// the canonical layouts in `teb_layout.zig` (the same types the PEB/
/// TEB definitions and `seh_state.saved_hw_context` use), so a handler, the
/// signal-handler stash, and this walk share one definition.
pub const EXCEPTION_RECORD = teb_layout.EXCEPTION_RECORD;
pub const CONTEXT = teb_layout.CONTEXT;

/// Read a u32 the guest can see: on WASM the address is a guest VA (read via
/// guest memory); on native, guest == host (direct pointer read).
pub fn readGuestU32(va: u32) u32 {
    if (comptime platform.uses_guest_memory) {
        if (x86_memory.guest_memory) |gmem| return gmem.read32(va);
        return 0;
    }
    return @as(*align(1) const u32, @ptrFromInt(va)).*;
}

pub fn writeGuestU32(va: u32, value: u32) void {
    if (comptime platform.uses_guest_memory) {
        if (x86_memory.guest_memory) |gmem| gmem.write32(va, value);
        return;
    }
    @as(*align(1) u32, @ptrFromInt(va)).* = value;
}

/// Head of the calling thread's SEH chain (FS:[0]), read from the TEB itself:
/// interpreted code reaches it without going through the FS register.
fn exceptionList() u32 {
    const teb = teb_layout.currentTebAddr();
    return if (teb != 0) readGuestU32(@truncate(teb)) else 0xFFFFFFFF;
}

/// When true, suppress ACCESS_VIOLATION exceptions during form initialization.
/// This prevents Delphi's exception dialog loop from aborting CreateForm.
/// Atomic: written by the window-creating guest thread, cleared by the
/// message pump, read by `RaiseException` on whichever guest thread faults.
/// A plain bool races all three (lost clear leaves AVs suppressed forever).
pub var suppress_access_violations: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn suppressAccessViolations(v: bool) void {
    suppress_access_violations.store(v, .release);
}

/// Atomically clears the flag, returning its previous value: the pump's
/// check-then-clear must be one step or two pumps clearing at once both
/// fire the post-init repaint, and a set landing between check and clear is
/// lost.
pub fn clearAccessViolationSuppression() bool {
    return suppress_access_violations.swap(false, .acq_rel);
}

/// Names the C++ exception whose `_CxxThrowException` arguments are at `args`
/// (magic, object, ThrowInfo). 32-bit MSVC uses absolute pointers throughout.
fn traceThrow(args: u32) void {
    const object = readGuestU32(args + 4);
    const throw_info = readGuestU32(args + 8);
    trace.print("  C++ Exception: magic={x}, throwObj={x}, throwInfo={x}\n", .{ readGuestU32(args), object, throw_info });
    if (throw_info < 0x400000) return;
    const types = readGuestU32(throw_info + 12);
    if (types >= 0x400000 and readGuestU32(types) -% 1 < 19) {
        const first = readGuestU32(types + 4);
        const descriptor = if (first >= 0x400000) readGuestU32(first + 4) else 0;
        // type_descriptor: [vtable, spare, name...]
        if (descriptor >= 0x400000) trace.print("  C++ Exception type: {s}\n", .{trace.c_span(descriptor + 8)});
    }
    if (object <= 0x10000) return;
    // Try as std::exception: [vtable, _Mywhat (char*), _DoFree]
    const what = readGuestU32(object + 4);
    if (what > 0x10000 and what < 0x70000000) trace.print("  Exception what(): {s}\n", .{trace.c_span(what)});
    // Try as UString (7z CMessagePathException): [_chars (wchar_t*), _len, _capacity]
    const chars = readGuestU32(object);
    if (chars > 0x10000 and chars < 0x70000000) {
        var narrow: [256]u8 = undefined;
        trace.print("  UString content: {s}\n", .{@import("../../ansi.zig").narrowWide(trace.c_span_w(chars), &narrow)});
    }
}

/// Raises an exception in the calling thread.
/// Implementation status: Partially implemented (what no handler takes is
/// fatal only for a hardware exception that is no access violation)
pub fn RaiseException(dwExceptionCode: u32, dwExceptionFlags: u32, nNumberOfArguments: u32, lpArguments: usize) callconv(w32cc.WINAPI) void {
    // During Delphi form creation, suppress access violations caused by
    // uninitialized object pointers. This allows CreateForm to complete
    // and connect event handlers, enabling painting and file listing.
    if (suppress_access_violations.load(.acquire) and dwExceptionCode == 0xC0000005) {
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(AV) suppressed during form init\n", .{});
        return;
    }

    // Guard against re-entrant exceptions (e.g., SEH handler itself faults).
    if (seh_state.raise_exception_depth >= 1) {
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(code={x}): NESTED, signaling handler fault\n", .{dwExceptionCode});
        seh_state.handler_faulted = true;
        return;
    }
    seh_state.raise_exception_depth += 1;
    defer seh_state.raise_exception_depth = 0; // RtlUnwind may have ended this dispatch
    if (trace.enable_tracing) {
        trace.print("KERNEL32: RaiseException(code={x}, flags={x}, nArgs={d})\n", .{ dwExceptionCode, dwExceptionFlags, nNumberOfArguments });
        // For MSVC C++ exceptions (0xE06D7363), dump the exception args
        if (dwExceptionCode == 0xE06D7363 and lpArguments != 0 and nNumberOfArguments >= 3) {
            traceThrow(@truncate(lpArguments));
        }
    }

    var local_rec: EXCEPTION_RECORD = undefined;
    var local_ctx: CONTEXT = undefined;
    const rec = guestLocal(EXCEPTION_RECORD, &local_rec);
    const ctx = guestLocal(CONTEXT, &local_ctx);
    const rec_va = guestAddress(rec);
    const ctx_va = guestAddress(ctx);

    rec.* = std.mem.zeroes(EXCEPTION_RECORD);
    rec.ExceptionCode = dwExceptionCode;
    rec.ExceptionFlags = dwExceptionFlags;
    rec.NumberParameters = nNumberOfArguments;
    if (nNumberOfArguments > 0 and lpArguments != 0) {
        for (rec.ExceptionInformation[0..@min(nNumberOfArguments, 15)], 0..) |*info, i| {
            info.* = readGuestU32(@truncate(lpArguments + i * 4));
        }
    }

    // Use saved CONTEXT from signal handler if available (hardware exceptions),
    // otherwise create a zeroed CONTEXT (software exceptions like C++ throw).
    const from_hardware = seh_state.saved_hw_context != null;
    ctx.* = if (seh_state.saved_hw_context) |hwctx|
        @as(*const CONTEXT, @ptrCast(hwctx)).*
    else
        std.mem.zeroes(CONTEXT);
    ctx.ContextFlags = 0x10007; // CONTEXT_FULL
    rec.ExceptionAddress = ctx.Eip; // for ContinueExecution loop detection
    seh_state.saved_hw_context = null; // consume it

    var current_node = exceptionList();
    var seh_walk_count: u32 = 0;
    while (current_node != 0 and current_node != 0xFFFFFFFF) {
        seh_walk_count += 1;
        // Limit SEH walk depth for AV exceptions at known Delphi patterns.
        // The Delphi RTL's exception handler enters SysUtils.Format infinite
        // loop on NULL-page reads (0x476xxx range). For other AVs, let the
        // full SEH chain execute so the game's own handlers can catch them.
        if (dwExceptionCode == 0xC0000005 and seh_walk_count > 1) {
            const eip = ctx.Eip;
            const is_delphi_null_av = (eip >= 0x476000 and eip < 0x477000);
            if (is_delphi_null_av) {
                if (trace.enable_tracing) trace.print("  Skipping remaining handlers for Delphi AV (walk={d}, eip={x})\n", .{ seh_walk_count, eip });
                break;
            }
        }
        if (trace.enable_tracing) trace.print("  SEH Node: {x}\n", .{current_node});
        const handler = readGuestU32(current_node + 4); // EXCEPTION_REGISTRATION_RECORD.Handler

        if (handler != 0) {
            if (trace.enable_tracing) trace.print("  Calling SEH Handler: {x}\n", .{handler});
            seh_state.handler_faulted = false;
            const disp = callHandler(handler, rec_va, current_node, ctx_va) orelse return;
            // If the handler itself faulted (nested exception), skip it
            if (seh_state.handler_faulted) {
                seh_state.handler_faulted = false;
                if (trace.enable_tracing) trace.print("  Handler at {x} faulted, skipping to next\n", .{handler});
                current_node = readGuestU32(current_node); // Next
                continue;
            }
            // On WASM, a host-side _except_handler3 that accepted sets the
            // redirect for the suspended interpreter: stop the walk.
            if (comptime platform.uses_guest_memory) {
                if (seh_state.wasm_seh_redirect != null) {
                    if (trace.enable_tracing) trace.print("  WASM SEH redirect set, stopping walk\n", .{});
                    return;
                }
            }
            if (trace.enable_tracing) trace.print("  Handler returned: {d}\n", .{disp});

            if (disp == 0) { // ExceptionContinueExecution
                // RaiseException returns to its caller.
                if (!from_hardware) return;
                // If the handler didn't change EIP, continuing would re-fault
                // at the same instruction. Treat as ExceptionContinueSearch
                // to avoid infinite loops.
                if (ctx.Eip == rec.ExceptionAddress) {
                    if (trace.enable_tracing) trace.print("  ExceptionContinueExecution: EIP unchanged ({x}), treating as ContinueSearch\n", .{ctx.Eip});
                } else {
                    if (trace.enable_tracing) trace.print("  ExceptionContinueExecution: resuming at EIP={x}\n", .{ctx.Eip});
                    if (comptime !platform.uses_guest_memory) {
                        resumeAt(ctx);
                    }
                    return;
                }
            } else if (disp == 1) { // ExceptionContinueSearch
            } else {
                if (trace.enable_tracing) trace.print("  Unknown disposition or unwound natively.\n", .{});
            }
        }

        current_node = readGuestU32(current_node); // Next
    }

    // If we get here, no SEH handler handled the exception.

    // STATUS_FATAL_APP_EXIT (0x40000015), from _amsg_exit (R6025 pure virtual call, etc.)
    // Return instead of terminating; the calling code may recover.
    if (dwExceptionCode == 0x40000015) {
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(STATUS_FATAL_APP_EXIT) suppressed, returning\n", .{});
        return;
    }

    // Software exceptions (bit 29 set, e.g. 0xE0005031 from MSVC CRT longjmp)
    // are non-fatal control flow mechanisms. Return, as the guest code may be
    // able to continue.
    if (dwExceptionCode & 0x20000000 != 0) {
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(code={x}): software exception, returning\n", .{dwExceptionCode});
        return;
    }

    // For access violations, return instead of terminating.
    // The Delphi exception handler was skipped to prevent an infinite loop
    // in SysUtils.Format. Returning lets the app continue with degraded state.
    if (dwExceptionCode == 0xC0000005) {
        if (trace.enable_tracing) trace.print("KERNEL32: Unhandled AV, returning\n", .{});
        return;
    }

    // Name the terminating exception at the fatal level (with its code) so it
    // groups with the other fatal records; the direct write stays because TLS
    // is unusable here (FS = TEB on x86_64).
    log.fatal("Unhandled guest exception 0x{X}, terminating", .{dwExceptionCode});
    std.debug.print("Unhandled exception, terminating.\n", .{});
    platform.exitProcess(1);
}

const EXCEPTION_UNWINDING = 2;
const EXCEPTION_EXIT_UNWIND = 4;

/// Whether the record at guest address `record` announces an unwind, in which
/// a handler only cleans up its frame, and not an exception.
pub fn isUnwinding(record: u32) bool {
    return readGuestU32(record + 4) & (EXCEPTION_UNWINDING | EXCEPTION_EXIT_UNWIND) != 0;
}

/// Unwinds the SEH chain to TargetFrame, or all of it for 0: each handler above
/// it is called with EXCEPTION_UNWINDING, which runs its __finally blocks and
/// C++ destructors, and then unlinked. As on Windows x86, control goes back to
/// the caller with ReturnValue in EAX and TargetIp is not used.
/// Implementation status: Fully implemented
pub fn RtlUnwind(targetFrame: u32, targetIp: u32, pExceptionRecord: usize, returnValue: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: RtlUnwind(frame={x}, ip={x}, retVal={x})\n", .{ targetFrame, targetIp, returnValue });

    // The dispatch whose handler took the exception never returns, and what
    // the handlers called here raise is a new exception.
    seh_state.raise_exception_depth = 0;

    var local_ctx = std.mem.zeroes(CONTEXT);
    const ctx = guestLocal(CONTEXT, &local_ctx);
    ctx.* = local_ctx;
    ctx.ContextFlags = 0x10007; // CONTEXT_FULL
    var local_rec = std.mem.zeroes(EXCEPTION_RECORD);
    var record: u32 = @truncate(pExceptionRecord);
    if (record == 0) {
        local_rec.ExceptionCode = 0xC0000027; // STATUS_UNWIND
        const rec = guestLocal(EXCEPTION_RECORD, &local_rec);
        rec.* = local_rec;
        record = guestAddress(rec);
    }
    const teb: u32 = @truncate(teb_layout.currentTebAddr());
    var node = exceptionList();
    while (node != 0 and node != 0xFFFFFFFF and node != targetFrame) {
        const handler = readGuestU32(node + 4);
        if (trace.enable_tracing) trace.print("  RtlUnwind: unwinding frame {x}, handler {x}\n", .{ node, handler });
        if (handler != 0) {
            const exit_unwind: u32 = if (targetFrame == 0) EXCEPTION_EXIT_UNWIND else 0;
            writeGuestU32(record + 4, readGuestU32(record + 4) | EXCEPTION_UNWINDING | exit_unwind);
            _ = callHandler(handler, record, node, guestAddress(ctx)) orelse return returnValue;
        }
        node = readGuestU32(node);
        if (teb != 0) writeGuestU32(teb, node);
    }
    if (trace.enable_tracing) trace.print("  RtlUnwind: chain head now {x}\n", .{node});
    return returnValue;
}

/// Storage for a `T` that the guest code this stub calls can read: `local`
/// itself on the guest's stack, or for the WASM interpreter, which gives stubs
/// a stack of their own, space below the guest's.
pub fn guestLocal(comptime T: type, local: *T) *T {
    if (comptime !platform.uses_guest_memory) return local;
    seh_state.seh_current_guest_esp = (seh_state.seh_current_guest_esp -% @sizeOf(T)) & ~@as(u32, 15);
    return @ptrFromInt(trace.addr(seh_state.seh_current_guest_esp));
}

pub fn guestAddress(ptr: anytype) u32 {
    return @truncate(x86_memory.hostToGuest(@intFromPtr(ptr)));
}

/// Calls an SEH handler. Handlers are cdecl, but some Delphi ones pop their
/// arguments. Null when the handler ended the thread: see `interpret`.
noinline fn callHandler(handler: u32, record: u32, frame: u32, context: u32) ?u32 {
    if (comptime platform.is_x86) {
        // Like ntdll this takes either convention: EBP, which both keep,
        // restores ESP.
        return asm volatile (
            \\ pushl %%ebp
            \\ pushl %%ebx
            \\ pushl %%esi
            \\ pushl %%edi
            \\ movl %%esp, %%ebp
            \\ pushl $0
            \\ pushl %%ecx
            \\ pushl %%edx
            \\ pushl %%ebx
            \\ call *%%eax
            \\ movl %%ebp, %%esp
            \\ popl %%edi
            \\ popl %%esi
            \\ popl %%ebx
            \\ popl %%ebp
            : [ret] "={eax}" (-> u32),
            : [handler] "{eax}" (handler),
              [record] "{ebx}" (record),
              [frame] "{edx}" (frame),
              [context] "{ecx}" (context),
            : .{ .ecx = true, .edx = true, .memory = true, .cc = true });
    }
    if (comptime platform.is_x86_64) {
        // The handler runs on a stack outside the TEB's bounds.
        const tib = &@as(*teb_layout.TEB, @ptrFromInt(teb_layout.currentTebAddr())).NtTib;
        const limit, const base = .{ tib.StackLimit, tib.StackBase };
        tib.StackLimit = 0;
        tib.StackBase = 0xFFFFFFFF;
        defer {
            tib.StackLimit = limit;
            tib.StackBase = base;
        }
        return @import("../../x86/compat_thunks.zig").callCompat32_4(handler, record, frame, context, 0);
    }
    if (comptime platform.uses_guest_memory) return interpret(handler, seh_state.seh_current_guest_ebp, 0, &.{ record, frame, context, 0 });
    return 1; // ExceptionContinueSearch
}

/// Calls the part of a guest function that the compiler split off for the
/// exception runtime (a filter, a __finally or catch block, a destructor call),
/// which finds the locals through `ebp`, or a method on `this`, which pops
/// `args`. Null when it ended the thread: see `interpret`.
pub noinline fn callGuestCode(target: u32, ebp: u32, this: u32, args: []const u32) ?u32 {
    if (comptime platform.is_x86) return asm volatile (
        \\ pushl %%ebp
        \\ pushl %%ebx
        \\ pushl %%esi
        \\ pushl %%edi
        \\ movl %%ebx, %%ebp
        \\ 1: decl %%edi
        \\ js 2f
        \\ pushl (%%esi,%%edi,4)
        \\ jmp 1b
        \\ 2: call *%%eax
        \\ popl %%edi
        \\ popl %%esi
        \\ popl %%ebx
        \\ popl %%ebp
        : [ret] "={eax}" (-> u32),
        : [target] "{eax}" (target),
          [ebp] "{ebx}" (ebp),
          [this] "{ecx}" (this),
          [args] "{esi}" (args.ptr),
          [len] "{edi}" (args.len),
        : .{ .ecx = true, .edx = true, .memory = true, .cc = true });
    if (comptime platform.is_x86_64) {
        const compat_thunks = @import("../../x86/compat_thunks.zig");
        var frame: [8]u32 = .{ ebp, this, target } ++ @as([5]u32, @splat(0));
        @memcpy(frame[3..][0..args.len], args);
        return compat_thunks.callCompat32Args(compat_thunks.register_call_stub, frame[0 .. 3 + args.len]);
    }
    if (comptime platform.uses_guest_memory) return interpret(target, ebp, this, args);
    return 0;
}

/// Runs guest code below the stack of the guest code that called this stub and
/// returns its EAX. Null when it did not return, because it jumped into a catch
/// block and the thread ran to its end in there: the CPU that called this stub
/// is then redirected to a HLT with the same EAX.
fn interpret(target: u32, ebp: u32, ecx: u32, args: []const u32) ?u32 {
    const esp, const caller_ebp = .{ seh_state.seh_current_guest_esp, seh_state.seh_current_guest_ebp };
    defer {
        seh_state.seh_current_guest_esp = esp;
        seh_state.seh_current_guest_ebp = caller_ebp;
    }
    var cpu = @import("../../x86/cpu.zig").Cpu{};
    cpu.memory = (x86_memory.guest_memory orelse return 0).*;
    cpu.fs_base = @intCast(teb_layout.currentTebAddr());
    cpu.esp = esp;
    cpu.ebp = ebp;
    cpu.ecx = ecx;
    // The return address is that of a HLT.
    cpu.push32(0xF4);
    const halt = cpu.esp;
    var i = args.len;
    while (i > 0) {
        i -= 1;
        cpu.push32(args[i]);
    }
    cpu.push32(halt);
    cpu.eip = target;
    @import("../../x86/execute.zig").run(&cpu);
    if (cpu.eip == halt +% 1) return cpu.eax;
    cpu.esp -%= 8;
    cpu.memory.write8(cpu.esp, 0xB8); // mov eax, imm32
    cpu.memory.write32(cpu.esp +% 1, cpu.eax);
    cpu.memory.write8(cpu.esp +% 5, 0xF4); // hlt
    seh_state.wasm_seh_redirect = .{ .eip = cpu.esp, .esp = cpu.esp, .ebp = cpu.ebp };
    return null;
}

/// Continues the guest at `ctx`, abandoning every frame of this stub.
fn resumeAt(ctx: *const CONTEXT) noreturn {
    if (comptime !(platform.is_x86 or platform.is_x86_64)) unreachable;
    // popfd; popad; ret on a frame below the new ESP, which nothing owns.
    const words = [_]u32{ ctx.EFlags, ctx.Edi, ctx.Esi, ctx.Ebp, 0, ctx.Ebx, ctx.Edx, ctx.Ecx, ctx.Eax, ctx.Eip };
    const frame = ctx.Esp - @sizeOf(@TypeOf(words));
    @as(*align(1) [words.len]u32, @ptrFromInt(frame)).* = words;
    if (comptime platform.is_x86_64) {
        const compat_thunks = @import("../../x86/compat_thunks.zig");
        compat_thunks.enterCompatMode(compat_thunks.register_load_stub, frame);
    }
    asm volatile (
        \\ movl %[frame], %%esp
        \\ popfl
        \\ popal
        \\ ret
        :
        : [frame] "r" (frame),
    );
    unreachable;
}

/// Continues the guest at `eip` with the stack of a frame that took an
/// exception. On WASM the stub's caller is redirected once the stub returns.
pub fn jumpToGuest(eip: u32, esp: u32, ebp: u32) void {
    if (comptime platform.uses_guest_memory) {
        seh_state.wasm_seh_redirect = .{ .eip = eip, .esp = esp, .ebp = ebp };
        return;
    }
    var ctx = std.mem.zeroes(CONTEXT);
    ctx.Eip = eip;
    ctx.Esp = esp;
    ctx.Ebp = ebp;
    ctx.EFlags = 0x202;
    resumeAt(&ctx);
}

/// Last error code for the calling thread. Win32 scopes this per thread,
/// and guest threads run on host threads, so with a single process-wide slot
/// one thread's failure could overwrite another's before it called
/// GetLastError. One entry per host thread that can run guest code, sized like
/// the TLS table in sync.zig, with an overflow entry whose writes drop (never
/// another thread's slot).
const thread_limits = @import("../thread_limits.zig");
const MAX_LAST_ERROR_THREADS = thread_limits.MAX_GUEST_THREADS + 1;

var last_error_mutex: runtime.Mutex = .{};
const LastErrorEntry = struct { thread_id: u64, value: u32 };
var last_error_threads: [MAX_LAST_ERROR_THREADS]LastErrorEntry = @splat(.{ .thread_id = 0, .value = 0 });
var last_error_overflow: u32 = 0;
/// Set while slot 0 holds a value written on the single-thread fast path
/// (with thread_id == 0). The first multithreaded access stamps slot 0 with
/// `thread_limits.main_thread_id` so the main thread keeps its error code.
var last_error_single_used: bool = false;

fn lastErrorSlot() *u32 {
    if (last_error_single_used) {
        if (last_error_threads[0].thread_id == 0) {
            last_error_threads[0].thread_id = thread_limits.main_thread_id.load(.acquire);
        }
        last_error_single_used = false;
    }
    const tid = runtime.currentThreadId();
    for (&last_error_threads) |*e| {
        if (e.thread_id == tid) return &e.value;
    }
    for (&last_error_threads) |*e| {
        if (e.thread_id == 0) {
            e.thread_id = tid;
            return &e.value;
        }
    }
    return &last_error_overflow;
}

/// Clears the calling thread's entry, so a recycled host thread id starts
/// at zero instead of inheriting a dead thread's error (same hazard the TLS
/// release in sync.zig guards). Called from the guest thread exit path.
pub fn releaseLastErrorForCurrentThread() void {
    if (thread_limits.isSingleThreaded() and last_error_threads[0].thread_id == 0) {
        last_error_threads[0].value = 0;
        last_error_single_used = false;
        return;
    }
    const tid = runtime.currentThreadId();
    last_error_mutex.lock();
    defer last_error_mutex.unlock();
    if (last_error_single_used) {
        if (last_error_threads[0].thread_id == 0) {
            last_error_threads[0].thread_id = thread_limits.main_thread_id.load(.acquire);
        }
        last_error_single_used = false;
    }
    for (&last_error_threads) |*e| {
        if (e.thread_id == tid) {
            e.* = .{ .thread_id = 0, .value = 0 };
            return;
        }
    }
}

/// Sets the last-error code for the calling thread.
/// Implementation status: Partially implemented
pub fn SetLastError(dwErrCode: u32) callconv(w32cc.WINAPI) void {
    if (thread_limits.isSingleThreaded() and last_error_threads[0].thread_id == 0) {
        last_error_threads[0].value = dwErrCode;
        last_error_single_used = true;
        return;
    }
    last_error_mutex.lock();
    defer last_error_mutex.unlock();
    lastErrorSlot().* = dwErrCode;
}

/// Fails a call: sets the last error and returns 0, which fits FALSE, a null
/// handle and a length alike.
pub fn fail(code: u32) u0 {
    SetLastError(code);
    return 0;
}

/// Fails a call whose failure value is all ones, such as INVALID_HANDLE_VALUE
/// and INVALID_FILE_SIZE.
pub fn failOnes(code: u32) u32 {
    SetLastError(code);
    return 0xFFFFFFFF;
}

/// Retrieves the calling thread's last-error code value.
/// Implementation status: Partially implemented
pub fn GetLastError() callconv(w32cc.WINAPI) u32 {
    if (thread_limits.isSingleThreaded() and last_error_threads[0].thread_id == 0) {
        return last_error_threads[0].value;
    }
    last_error_mutex.lock();
    defer last_error_mutex.unlock();
    return lastErrorSlot().*;
}

var unhandled_exception_filter: usize = 0;

/// Enables an application to supersede the top-level exception handler of each thread and process.
/// Implementation status: Partially implemented (stores the filter, never calls it)
pub fn SetUnhandledExceptionFilter(lpTopLevelExceptionFilter: usize) callconv(w32cc.WINAPI) usize {
    const prev = unhandled_exception_filter;
    unhandled_exception_filter = lpTopLevelExceptionFilter;
    return prev;
}

var error_mode: std.atomic.Value(u32) = .init(0);

/// Sets the error mode of the process and returns the previous one.
/// Implementation status: Partially implemented (there are no system error boxes)
pub fn SetErrorMode(uMode: u32) callconv(w32cc.WINAPI) u32 {
    return error_mode.swap(uMode, .monotonic);
}

/// Displays a message and terminates the application.
/// Implementation status: Partially implemented (logs the message)
pub fn FatalAppExitA(uAction: u32, lpMessageText: usize) callconv(w32cc.WINAPI) void {
    _ = uAction;
    log.fatal("FatalAppExit: {s}", .{trace.c_span(lpMessageText)});
    platform.exitProcess(1);
}

/// Sends a string to the debugger for display.
/// Implementation status: Partially implemented
pub fn OutputDebugStringA(lpOutputString: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing and lpOutputString != 0) {
        const s = trace.c_span(lpOutputString);
        trace.print("KERNEL32: OutputDebugStringA('{s}')\n", .{s});
    }
}

/// Unicode twin of `OutputDebugStringA`: the guest string arrives wide.
/// The A form would stop at the first character's trailing NUL.
pub fn OutputDebugStringW(lpOutputString: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing and lpOutputString != 0) {
        const ansi = @import("../../ansi.zig");
        var buf: [1024]u8 = undefined;
        const s = ansi.narrowWide(trace.c_span_w(lpOutputString), buf[0..]);
        trace.print("KERNEL32: OutputDebugStringW('{s}')\n", .{s});
    }
}

/// 64 KiB of guest memory at a fixed address for tests that run guest code:
/// natively on x86, interpreted on WASM. It starts with a TEB whose SEH chain
/// is empty; the guest's stack ends at `stack`.
pub const TestGuest = struct {
    pub const base = 0x20000000;
    const size = 0x10000;
    pub const stack = base + size - 256;
    pub const runs = platform.is_x86 or platform.uses_guest_memory;

    memory: x86_memory.GuestMemory,
    saved_memory: ?*x86_memory.GuestMemory,
    saved_teb: usize,
    bytes: []align(4096) u8,

    pub fn start(self: *TestGuest) !void {
        self.saved_memory = x86_memory.guest_memory;
        self.saved_teb = teb_layout.tebBaseAddr();
        if (comptime platform.uses_guest_memory) {
            self.bytes = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), size);
            @memset(self.bytes, 0);
            self.memory = .{ .base = self.bytes, .base_addr = base };
            x86_memory.guest_memory = &self.memory;
        } else self.bytes = try platform.mmap(@ptrFromInt(base), size, true, -1, 0, false, true);
        teb_layout.setTebBaseAddr(base);
        writeGuestU32(base, 0xFFFFFFFF);
        seh_state.seh_current_guest_esp = stack;
    }

    pub fn stop(self: *TestGuest) void {
        teb_layout.setTebBaseAddr(self.saved_teb);
        x86_memory.guest_memory = self.saved_memory;
        if (comptime platform.uses_guest_memory) std.testing.allocator.free(self.bytes) else platform.munmap(self.bytes);
    }

    pub fn put(self: *TestGuest, offset: u32, comptime T: type, items: []const T) void {
        @memcpy(self.bytes[offset..][0 .. items.len * @sizeOf(T)], std.mem.sliceAsBytes(items));
    }
};

test "RtlUnwind calls the handlers above its target and ends the dispatch" {
    if (comptime !TestGuest.runs) return error.SkipZigTest;
    var guest: TestGuest = undefined;
    try guest.start();
    defer guest.stop();
    const base = TestGuest.base;
    // mov eax, [esp+4]; mov eax, [eax+4]; mov [base+2000h], eax;
    // inc dword [base+2004h]; mov eax, 1; ret
    guest.put(0x1000, u8, "\x8B\x44\x24\x04\x8B\x40\x04\xA3\x00\x20\x00\x20\xFF\x05\x04\x20\x00\x20\xB8\x01\x00\x00\x00\xC3");
    const nodes = [_]u32{ base + 0x3101, base + 0x3202, base + 0x3303 };
    writeGuestU32(base, nodes[0]);
    for (nodes, [_]u32{ nodes[1], nodes[2], 0xFFFFFFFF }) |node, next| {
        writeGuestU32(node, next);
        writeGuestU32(node + 4, base + 0x1000);
    }
    const saved_depth = seh_state.raise_exception_depth;
    defer seh_state.raise_exception_depth = saved_depth;
    seh_state.raise_exception_depth = 1;
    try std.testing.expectEqual(0x1234, RtlUnwind(nodes[1], 0, 0, 0x1234));
    try std.testing.expectEqual(nodes[1], exceptionList());
    try std.testing.expectEqual(1, readGuestU32(base + 0x2004));
    try std.testing.expectEqual(EXCEPTION_UNWINDING, readGuestU32(base + 0x2000));
    // The next exception is a first one again, not nested in this one.
    try std.testing.expectEqual(0, seh_state.raise_exception_depth);

    _ = RtlUnwind(0, 0, 0, 0);
    try std.testing.expectEqual(0xFFFFFFFF, exceptionList());
    try std.testing.expectEqual(3, readGuestU32(base + 0x2004));
    try std.testing.expectEqual(EXCEPTION_UNWINDING | EXCEPTION_EXIT_UNWIND, readGuestU32(base + 0x2000));
}

test "RaiseException returns when a handler continues the execution" {
    if (comptime !TestGuest.runs) return error.SkipZigTest;
    var guest: TestGuest = undefined;
    try guest.start();
    defer guest.stop();
    const base = TestGuest.base;
    guest.put(0x1000, u8, "\x31\xC0\xC3"); // xor eax, eax; ret
    guest.put(0x3000, u32, &.{ 0xFFFFFFFF, base + 0x1000 });
    writeGuestU32(base, base + 0x3000);
    // What a debugger is told a thread's name with. Unhandled it is fatal.
    RaiseException(0x406D1388, 0, 0, 0);
    try std.testing.expectEqual(0, seh_state.raise_exception_depth);
}

test "SetErrorMode returns the previous mode" {
    const saved = SetErrorMode(1);
    defer _ = SetErrorMode(saved);
    try std.testing.expectEqual(1, SetErrorMode(0x8000));
    try std.testing.expectEqual(0x8000, SetErrorMode(0));
}

test "GetLastError/SetLastError preserve main thread value across single-to-multi transition" {
    const saved_threads = last_error_threads;
    const saved_used = last_error_single_used;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        last_error_threads = saved_threads;
        last_error_single_used = saved_used;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }

    last_error_threads = @splat(.{ .thread_id = 0, .value = 0 });
    last_error_single_used = false;
    thread_limits.threads_ever_spawned.store(false, .release);
    thread_limits.main_thread_id.store(0, .release);

    // Single-threaded fast path writes slot 0 without stamping thread_id.
    SetLastError(1234);
    try std.testing.expectEqual(@as(u32, 1234), GetLastError());
    try std.testing.expectEqual(@as(u64, 0), last_error_threads[0].thread_id);

    // Transition to multithreaded mode: main thread keeps 1234, worker gets its own slot.
    thread_limits.markMultithreaded();
    if (comptime platform.is_native) {
        const Worker = struct {
            seen_before: u32 = 99,
            seen_after: u32 = 0,
            fn run(self: *@This()) void {
                self.seen_before = GetLastError();
                SetLastError(5678);
                self.seen_after = GetLastError();
                releaseLastErrorForCurrentThread();
            }
        };
        var w: Worker = .{};
        (try std.Thread.spawn(.{}, Worker.run, .{&w})).join();
        try std.testing.expectEqual(@as(u32, 0), w.seen_before);
        try std.testing.expectEqual(@as(u32, 5678), w.seen_after);
    }
    try std.testing.expectEqual(@as(u32, 1234), GetLastError());
}
