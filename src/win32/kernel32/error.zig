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
/// TEB definitions and `seh_state.saved_hw_context` use), so a handler,
/// the signal-handler stash, and this walk all share one definition instead
/// of drifting copies with identical field order.
pub const EXCEPTION_RECORD = teb_layout.EXCEPTION_RECORD;
pub const CONTEXT = teb_layout.CONTEXT;

/// Read a u32 the guest can see: on WASM the address is a guest VA (read via
/// guest memory); on native, guest == host (direct pointer read).
fn readGuestU32(va: u32) u32 {
    if (comptime platform.is_wasm) {
        if (x86_memory.guest_memory) |gmem| return gmem.read32(va);
        return 0;
    }
    return @as(*align(1) const u32, @ptrFromInt(va)).*;
}

fn writeGuestU32(va: u32, value: u32) void {
    if (comptime platform.is_wasm) {
        if (x86_memory.guest_memory) |gmem| gmem.write32(va, value);
        return;
    }
    @as(*align(1) u32, @ptrFromInt(va)).* = value;
}

/// TEB of the guest thread running on this host thread, 0 for the main one.
threadlocal var thread_teb: usize = 0;

/// Gives a starting guest thread its own SEH chain and dispatch state. On
/// x86_64 thread-locals live below the TEB, which the next thread reuses with
/// whatever the last one left there.
pub fn startThreadExceptions(teb_addr: usize) void {
    thread_teb = teb_addr;
    seh_state.raise_exception_depth = 0;
    seh_state.handler_faulted = false;
    seh_state.saved_hw_context = null;
}

fn currentTebAddr() usize {
    return if (thread_teb != 0) thread_teb else teb_layout.tebBaseAddr();
}

/// Head of the calling thread's SEH chain (FS:[0]), read from the TEB itself:
/// interpreted code reaches it without going through the FS register.
fn exceptionList() u32 {
    const teb = currentTebAddr();
    return if (teb != 0) readGuestU32(@truncate(teb)) else 0xFFFFFFFF;
}

/// Raises an exception in the calling thread.
/// Implementation status: Partially implemented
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
/// fire the post-init repaint, and a set landing between check and clear
/// is silently dropped.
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
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(code={x}) — NESTED, signaling handler fault\n", .{dwExceptionCode});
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

    // On x86_64, EXCEPTION_RECORD and CONTEXT must be in low 4GB because
    // 32-bit SEH handlers receive pointers to them as u32 arguments.
    // Use static buffers (which on x86_64 are in the .bss of the Zig binary,
    // potentially above 4GB) — so use the compat thunk pool for allocation.
    const RecCtx = struct {
        // threadlocal: two guest threads dispatching exceptions at once
        // overwrote one shared record/context, so a handler saw (or
        // resumed with) another thread's exception.
        threadlocal var rec_buf: EXCEPTION_RECORD = std.mem.zeroes(EXCEPTION_RECORD);
        threadlocal var ctx_buf: CONTEXT = std.mem.zeroes(CONTEXT);
        // Low-4GB copies (allocated via mmap)
        threadlocal var low_rec: ?*EXCEPTION_RECORD = null;
        threadlocal var low_ctx: ?*CONTEXT = null;

        fn getLow() struct { rec: *EXCEPTION_RECORD, ctx: *CONTEXT } {
            if (comptime platform.is_x86_64) {
                if (low_rec == null) {
                    const size = @sizeOf(EXCEPTION_RECORD) + @sizeOf(CONTEXT) + 64;
                    const mem = platform.mmap(null, size, false, -1, 0, false, false) catch
                        return .{ .rec = &rec_buf, .ctx = &ctx_buf };
                    low_rec = @ptrCast(@alignCast(mem.ptr));
                    low_ctx = @ptrCast(@alignCast(mem.ptr + @sizeOf(EXCEPTION_RECORD)));
                }
                return .{ .rec = low_rec.?, .ctx = low_ctx.? };
            }
            return .{ .rec = &rec_buf, .ctx = &ctx_buf };
        }
    };
    const ptrs = RecCtx.getLow();
    const rec = ptrs.rec;
    const ctx = ptrs.ctx;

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
            const disp = if (comptime platform.is_x86_64) blk: {
                // On x86_64, SEH handlers are 32-bit PE code — call via compat mode
                const compat_thunks = @import("../../x86/compat_thunks.zig");
                const teb_ptr = @as(*teb_layout.TEB, @ptrFromInt(currentTebAddr()));
                const old_limit = teb_ptr.NtTib.StackLimit;
                const old_base = teb_ptr.NtTib.StackBase;
                teb_ptr.NtTib.StackBase = 0xFFFFFFFF;
                teb_ptr.NtTib.StackLimit = 0;

                const disp_res = compat_thunks.callCompat32_4(
                    handler,
                    @truncate(@intFromPtr(rec)),
                    current_node,
                    @truncate(@intFromPtr(ctx)),
                    0, // dispatcherContext
                );

                teb_ptr.NtTib.StackBase = old_base;
                teb_ptr.NtTib.StackLimit = old_limit;
                break :blk disp_res;
            } else if (comptime platform.is_wasm) blk: {
                // WASM: the SEH handler is guest x86 code at a guest VA — run it
                // via the interpreter on the app's own stack. If the handler
                // accepts, it jumps into the __except block and the nested run
                // continues the app (never returns). If it declines it returns a
                // disposition for the walk. rec/ctx must live in guest memory so
                // the interpreted handler can read them.
                const except_mod = @import("../msvcrt/except.zig");
                const teb_mod = @import("../../teb_layout.zig");
                // Reused buffers: a fresh pair per handler walk bumped the
                // never-rewinding guest heap cursor on every exception, so an
                // app raising exceptions in a loop exhausted it. Sequential
                // walks share one copy (the handler runs to completion or
                // jumps away before the next dispatch).
                var rec_va: u32 = 0;
                var ctx_va: u32 = 0;
                if (x86_memory.guest_memory) |gmem| {
                    rec_va = except_mod.sehRecordVa();
                    ctx_va = except_mod.sehContextVa();
                    if (gmem.writeSlice(rec_va, @sizeOf(EXCEPTION_RECORD))) |dst| {
                        @memcpy(dst, @as([*]const u8, @ptrCast(rec))[0..@sizeOf(EXCEPTION_RECORD)]);
                    }
                    if (gmem.writeSlice(ctx_va, @sizeOf(CONTEXT))) |dst| {
                        @memcpy(dst, @as([*]const u8, @ptrCast(ctx))[0..@sizeOf(CONTEXT)]);
                    }
                }
                const x86_cpu = @import("../../x86/cpu.zig");
                const x86_execute = @import("../../x86/execute.zig");
                var cpu = x86_cpu.Cpu{};
                if (x86_memory.guest_memory) |gm| cpu.memory = gm.*;
                if (teb_mod.tebBaseAddr() != 0) cpu.fs_base = @intCast(teb_mod.tebBaseAddr());
                cpu.esp = seh_state.seh_current_guest_esp;
                cpu.ebp = seh_state.seh_current_guest_ebp;
                // cdecl: push args right-to-left, then the address of a HLT.
                cpu.push32(0xF4);
                const halt = cpu.esp;
                cpu.push32(0); // dispatcherContext (arg4)
                cpu.push32(ctx_va); // arg3
                cpu.push32(current_node); // arg2 (establisher frame)
                cpu.push32(rec_va); // arg1
                cpu.push32(halt);
                cpu.eip = handler;
                x86_execute.run(&cpu);
                if (cpu.eip != halt +% 1) {
                    // The handler jumped to its catch block and the thread ran
                    // to its end in there. Stop the CPU that raised the
                    // exception as well, with the same EAX.
                    cpu.esp -%= 8;
                    cpu.memory.write8(cpu.esp, 0xB8); // mov eax, imm32
                    cpu.memory.write32(cpu.esp +% 1, cpu.eax);
                    cpu.memory.write8(cpu.esp +% 5, 0xF4); // hlt
                    seh_state.wasm_seh_redirect = .{ .eip = cpu.esp, .esp = cpu.esp, .ebp = cpu.ebp };
                    return;
                }
                break :blk @as(i32, @bitCast(cpu.eax)); // disposition if it returned
            } else blk: {
                break :blk callHandler(handler, rec, current_node, ctx);
            };
            // If the handler itself faulted (nested exception), skip it
            if (seh_state.handler_faulted) {
                seh_state.handler_faulted = false;
                if (trace.enable_tracing) trace.print("  Handler at {x} faulted, skipping to next\n", .{handler});
                current_node = readGuestU32(current_node); // Next
                continue;
            }
            // On WASM, a host-side _except_handler3 that accepted sets the
            // redirect for the suspended interpreter — stop the walk.
            if (comptime platform.is_wasm) {
                if (seh_state.wasm_seh_redirect != null) {
                    if (trace.enable_tracing) trace.print("  WASM SEH redirect set — stopping walk\n", .{});
                    return;
                }
            }
            if (trace.enable_tracing) trace.print("  Handler returned: {d}\n", .{disp});

            if (disp == 0) { // ExceptionContinueExecution
                // If the handler didn't change EIP, continuing would re-fault
                // at the same instruction. Treat as ExceptionContinueSearch
                // to avoid infinite loops.
                if (ctx.Eip == rec.ExceptionAddress) {
                    if (trace.enable_tracing) trace.print("  ExceptionContinueExecution: EIP unchanged ({x}), treating as ContinueSearch\n", .{ctx.Eip});
                } else {
                    if (trace.enable_tracing) trace.print("  ExceptionContinueExecution: resuming at EIP={x}\n", .{ctx.Eip});
                    if (comptime platform.is_native) {
                        resumeAtEip(ctx.Eip, ctx.Esp, ctx.Ebp, ctx.Eax, ctx.Ebx, ctx.Ecx, ctx.Edx, ctx.Esi, ctx.Edi);
                        unreachable;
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

    // STATUS_FATAL_APP_EXIT (0x40000015) — from _amsg_exit (R6025 pure virtual call, etc.)
    // Instead of terminating, return gracefully. The calling code may recover.
    if (dwExceptionCode == 0x40000015) {
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(STATUS_FATAL_APP_EXIT) — suppressed, returning\n", .{});
        return;
    }

    // Software exceptions (bit 29 set, e.g. 0xE0005031 from MSVC CRT longjmp)
    // are non-fatal control flow mechanisms.  Return gracefully instead of
    // crashing — the guest code may be able to continue.
    if (dwExceptionCode & 0x20000000 != 0) {
        if (trace.enable_tracing) trace.print("KERNEL32: RaiseException(code={x}) — software exception, returning\n", .{dwExceptionCode});
        return;
    }

    // For access violations, return gracefully instead of terminating.
    // The Delphi exception handler was skipped to prevent an infinite loop
    // in SysUtils.Format. Returning lets the app continue with degraded state.
    if (dwExceptionCode == 0xC0000005) {
        if (trace.enable_tracing) trace.print("KERNEL32: Unhandled AV — returning gracefully\n", .{});
        return;
    }

    // Name the terminating exception at the fatal level (with its code) so
    // it groups with the other fatal records instead of standing alone as
    // an unlevelled stderr line; the direct write stays because TLS is
    // unusable here (FS = TEB on x86_64).
    log.fatal("Unhandled guest exception 0x{X}, terminating", .{dwExceptionCode});
    std.debug.print("Unhandled exception, terminating.\n", .{});
    platform.exitProcess(1);
}

/// Unwinds the SEH chain to TargetFrame. As on Windows x86, control goes back
/// to the caller with ReturnValue in EAX and TargetIp is not used.
/// Implementation status: Partially implemented (the frames it removes do not
/// get their EXCEPTION_UNWINDING call)
pub fn RtlUnwind(targetFrame: u32, targetIp: u32, pExceptionRecord: usize, returnValue: u32) callconv(w32cc.WINAPI) u32 {
    _ = pExceptionRecord;
    if (trace.enable_tracing) trace.print("KERNEL32: RtlUnwind(frame={x}, ip={x}, retVal={x})\n", .{ targetFrame, targetIp, returnValue });

    // Remove SEH frames from the chain up to (but not including) targetFrame.
    // We do NOT call the handlers with EXCEPTION_UNWINDING because we're
    // already inside a handler call from RaiseException — calling handlers
    // re-entrantly corrupts the stack. The MSVC C++ exception handler
    // (__CxxFrameHandler) that called us will handle the control transfer.
    var current_node = exceptionList();
    while (current_node != 0 and current_node != 0xFFFFFFFF) {
        if (targetFrame != 0 and current_node == targetFrame) break;
        if (trace.enable_tracing) trace.print("  RtlUnwind: removing frame {x}\n", .{current_node});
        current_node = readGuestU32(current_node);
    }
    if (currentTebAddr() != 0) writeGuestU32(@truncate(currentTebAddr()), current_node);
    if (trace.enable_tracing) trace.print("  RtlUnwind: chain head now {x}\n", .{current_node});

    // The handler took the exception and jumps to its catch block next, so
    // the dispatch that called it never returns.
    seh_state.raise_exception_depth = 0;
    return returnValue;
}

/// Calls an SEH handler on native x86. Handlers are cdecl, but some Delphi
/// ones pop their arguments, and like ntdll this takes either: EBP, which both
/// keep, restores ESP.
noinline fn callHandler(handler: u32, rec: *EXCEPTION_RECORD, frame: u32, ctx: *CONTEXT) u32 {
    if (comptime !platform.is_x86) return 1; // ExceptionContinueSearch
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
          [rec] "{ebx}" (rec),
          [frame] "{edx}" (frame),
          [ctx] "{ecx}" (ctx),
        : .{ .ecx = true, .edx = true, .memory = true, .cc = true });
}

/// Resume execution at a new EIP with specified register state.
noinline fn resumeAtEip(eip: u32, esp_val: u32, ebp_val: u32, eax: u32, ebx: u32, ecx: u32, edx: u32, esi: u32, edi: u32) void {
    _ = .{ eax, ebx, ecx, edx, esi, edi }; // passed in regs but asm accesses via stack
    if (comptime platform.is_x86) {
        asm volatile (
            \\movl %[ebp_r], %%ebp
            \\movl %[esp_r], %%esp
            \\jmp *%[eip_r]
            :
            : [eip_r] "r" (eip),
              [esp_r] "r" (esp_val),
              [ebp_r] "r" (ebp_val),
        );
    } else if (comptime platform.is_x86_64) {
        // On x86_64, resume execution in 32-bit compat mode at the given EIP.
        const compat_thunks = @import("../../x86/compat_thunks.zig");
        compat_thunks.enterCompatMode(eip, esp_val);
    }
}

/// Last error code for the calling thread. Win32 scopes this per thread,
/// and guest threads run on host threads, so a single process-wide slot let
/// one thread's failure overwrite another's before it called GetLastError
/// (silently wrong error propagation under load). One entry per host thread
/// that can run guest code — sized like the TLS table in sync.zig, with an
/// overflow entry whose writes drop (never another thread's slot).
const MAX_LAST_ERROR_THREADS = @import("../thread_limits.zig").MAX_GUEST_THREADS + 1;

var last_error_mutex: runtime.Mutex = .{};
const LastErrorEntry = struct { thread_id: u64, value: u32 };
var last_error_threads: [MAX_LAST_ERROR_THREADS]LastErrorEntry = @splat(.{ .thread_id = 0, .value = 0 });
var last_error_overflow: u32 = 0;

fn lastErrorSlot() *u32 {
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
    const tid = runtime.currentThreadId();
    last_error_mutex.lock();
    defer last_error_mutex.unlock();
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
    last_error_mutex.lock();
    defer last_error_mutex.unlock();
    lastErrorSlot().* = dwErrCode;
}

/// Retrieves the calling thread's last-error code value.
/// Implementation status: Partially implemented
pub fn GetLastError() callconv(w32cc.WINAPI) u32 {
    last_error_mutex.lock();
    defer last_error_mutex.unlock();
    return lastErrorSlot().*;
}

/// Top-level exception filter.
pub var unhandled_exception_filter: usize = 0;

/// Enables an application to supersede the top-level exception handler of each thread and process.
/// Implementation status: Partially implemented
pub fn SetUnhandledExceptionFilter(lpTopLevelExceptionFilter: usize) callconv(w32cc.WINAPI) usize {
    const prev = unhandled_exception_filter;
    unhandled_exception_filter = lpTopLevelExceptionFilter;
    return prev;
}

/// Controls whether the system will handle the specified types of serious errors or whether the process will handle them.
/// Implementation status: Stub
pub fn stub_SetErrorMode(uMode: u32) callconv(w32cc.WINAPI) u32 {
    _ = uMode;
    return 0; // Return old mode
}

/// Displays a message box and terminates the application.
/// Implementation status: Partially implemented
pub fn FatalAppExitA(uAction: u32, lpMessageText: usize) callconv(w32cc.WINAPI) void {
    _ = uAction;
    if (lpMessageText != 0) {
        const msg = trace.c_span(lpMessageText);
        trace.print("KERNEL32: FatalAppExitA: {s}\n", .{msg});
    }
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
/// Registering the A form read UTF-16 bytes as narrow text, so the trace
/// stopped at the first character's trailing NUL.
pub fn OutputDebugStringW(lpOutputString: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing and lpOutputString != 0) {
        const ansi = @import("../../ansi.zig");
        var buf: [1024]u8 = undefined;
        const s = ansi.narrowWide(trace.c_span_w(lpOutputString), buf[0..]);
        trace.print("KERNEL32: OutputDebugStringW('{s}')\n", .{s});
    }
}

test "RtlUnwind drops the frames above its target and ends the dispatch" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    // Guest addresses are 32-bit, and nodes sit wherever the guest's ESP was.
    const mem = try platform.mmap(null, 4096, false, -1, 0, false, false);
    defer platform.munmap(mem);
    const base: u32 = @intCast(@intFromPtr(mem.ptr));
    const saved_teb = teb_layout.tebBaseAddr();
    const saved_depth = seh_state.raise_exception_depth;
    defer {
        teb_layout.setTebBaseAddr(saved_teb);
        seh_state.raise_exception_depth = saved_depth;
    }
    teb_layout.setTebBaseAddr(base);
    const nodes = [_]u32{ base + 101, base + 202, base + 303 };
    writeGuestU32(base, nodes[0]);
    writeGuestU32(nodes[0], nodes[1]);
    writeGuestU32(nodes[1], nodes[2]);
    writeGuestU32(nodes[2], 0xFFFFFFFF);
    seh_state.raise_exception_depth = 1;
    try std.testing.expectEqual(0x1234, RtlUnwind(nodes[1], 0, 0, 0x1234));
    try std.testing.expectEqual(nodes[1], exceptionList());
    // The next exception is a first one again, not nested in this one.
    try std.testing.expectEqual(0, seh_state.raise_exception_depth);
}
