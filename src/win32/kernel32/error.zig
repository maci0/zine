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

/// Represents an entry in the structured exception handling (SEH) chain.
pub const EXCEPTION_REGISTRATION_RECORD = extern struct {
    Next: u32,
    Handler: u32,
};

/// Read a u32 the guest can see: on WASM the address is a guest VA (read via
/// guest memory); on native, guest == host (direct pointer read).
fn readGuestU32(va: u32) u32 {
    if (comptime platform.is_wasm) {
        if (x86_memory.guest_memory) |gmem| return gmem.read32(va);
        return 0;
    }
    return @as(*const u32, @ptrFromInt(va)).*;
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
    defer seh_state.raise_exception_depth -= 1;
    if (trace.enable_tracing) {
        trace.print("KERNEL32: RaiseException(code={x}, flags={x}, nArgs={d})\n", .{ dwExceptionCode, dwExceptionFlags, nNumberOfArguments });
        // For MSVC C++ exceptions (0xE06D7363), dump the exception args
        if (dwExceptionCode == 0xE06D7363 and lpArguments != 0 and nNumberOfArguments >= 3) {
            const args = @as([*]const u32, @ptrFromInt(lpArguments));
            trace.print("  C++ Exception: magic={x}, throwObj={x}, throwInfo={x}\n", .{ args[0], args[1], args[2] });
            // Try to read the thrown object's type from ThrowInfo
            const throw_info = args[2];
            if (throw_info >= 0x400000) {
                // 32-bit MSVC uses absolute pointers in ThrowInfo
                const catchable_array_ptr = @as(*const u32, @ptrFromInt(throw_info + 12)).*;
                if (catchable_array_ptr >= 0x400000) {
                    const count = @as(*const u32, @ptrFromInt(catchable_array_ptr)).*;
                    if (count > 0 and count < 20) {
                        const first_ptr = @as(*const u32, @ptrFromInt(catchable_array_ptr + 4)).*;
                        if (first_ptr >= 0x400000) {
                            // CatchableType: pType is at offset 4
                            const type_desc_ptr = @as(*const u32, @ptrFromInt(first_ptr + 4)).*;
                            if (type_desc_ptr >= 0x400000) {
                                // type_descriptor: [vtable, spare, name...]
                                const name_ptr = type_desc_ptr + 8;
                                trace.print("  C++ Exception type: {s}\n", .{trace.c_span(name_ptr)});
                            }
                        }
                    }
                }
                // Read thrown object contents
                const obj = args[1];
                if (obj > 0x10000) {
                    // Try as std::exception: [vtable, _Mywhat (char*), _DoFree]
                    const msg_ptr = @as(*const u32, @ptrFromInt(obj + 4)).*;
                    if (msg_ptr > 0x10000 and msg_ptr < 0x70000000) {
                        trace.print("  Exception what(): {s}\n", .{trace.c_span(msg_ptr)});
                    }
                    // Try as UString (7z CMessagePathException): [_chars (wchar_t*), _len, _capacity]
                    const wptr = @as(*const u32, @ptrFromInt(obj)).*;
                    if (wptr > 0x10000 and wptr < 0x70000000) {
                        const wsrc = @as([*]const u16, @ptrFromInt(wptr));
                        var wbuf: [256]u8 = undefined;
                        var wlen: usize = 0;
                        while (wlen < 255 and wsrc[wlen] != 0) : (wlen += 1) {
                            wbuf[wlen] = @truncate(wsrc[wlen]);
                        }
                        if (wlen > 0) {
                            trace.print("  UString content: {s}\n", .{wbuf[0..wlen]});
                        }
                    }
                }
            }
        }
    }

    var exception_list: u32 = platform.readExceptionList();
    // In interpret mode, FS:[0] might not reflect the guest's SEH chain
    // because the interpreter writes through native_linear memory (direct
    // pointer dereference) but readExceptionList uses the FS segment register.
    // If the result is 0 or 0xFFFFFFFF (empty), try reading directly from TEB.
    if (exception_list == 0 or exception_list == 0xFFFFFFFF) {
        const teb_mod = @import("../../teb_layout.zig");
        if (teb_mod.tebBaseAddr() != 0) {
            const teb_val = readGuestU32(@intCast(teb_mod.tebBaseAddr()));
            if (teb_val != 0 and teb_val != 0xFFFFFFFF) {
                exception_list = teb_val;
            }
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
        const args = @as([*]u32, @ptrFromInt(lpArguments));
        const limit = @min(nNumberOfArguments, 15);
        for (0..limit) |i| {
            rec.ExceptionInformation[i] = args[i];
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

    var current_node = exception_list;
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
                const teb = @import("../../teb_layout.zig");
                const teb_ptr = @as(*teb.TEB, @ptrFromInt(teb.tebBaseAddr()));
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
                // cdecl: push args right-to-left, then a halt return address.
                cpu.push32(0); // dispatcherContext (arg4)
                cpu.push32(ctx_va); // arg3
                cpu.push32(current_node); // arg2 (establisher frame)
                cpu.push32(rec_va); // arg1
                cpu.push32(0);
                cpu.eip = handler;
                x86_execute.run(&cpu);
                break :blk @as(i32, @bitCast(cpu.eax)); // disposition if it returned
            } else blk: {
                const HandlerFn = *const fn (record: *EXCEPTION_RECORD, establisherFrame: u32, contextRecord: *CONTEXT, dispatcherContext: u32) callconv(w32cc.WINAPI) u32;
                const func = @as(HandlerFn, @ptrFromInt(handler));
                break :blk func(rec, current_node, ctx, 0);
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

/// Unwinds the stack to TargetFrame, calling SEH handlers along the way, then transfer control to TargetIp.
/// Implementation status: Partially implemented
pub fn RtlUnwind(targetFrame: u32, targetIp: u32, pExceptionRecord: usize, returnValue: u32) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: RtlUnwind(frame={x}, ip={x}, retVal={x})\n", .{ targetFrame, targetIp, returnValue });

    // Walk the SEH chain and call handlers with EXCEPTION_UNWIND (0x2)
    var exception_list: u32 = platform.readExceptionList();
    if (exception_list == 0 or exception_list == 0xFFFFFFFF) {
        const teb_mod = @import("../../teb_layout.zig");
        if (teb_mod.tebBaseAddr() != 0) {
            const teb_val = @as(*const u32, @ptrFromInt(teb_mod.tebBaseAddr())).*;
            if (teb_val != 0 and teb_val != 0xFFFFFFFF) {
                exception_list = teb_val;
            }
        }
    }

    _ = pExceptionRecord;

    // Remove SEH frames from the chain up to (but not including) targetFrame.
    // We do NOT call the handlers with EXCEPTION_UNWINDING because we're
    // already inside a handler call from RaiseException — calling handlers
    // re-entrantly corrupts the stack. The MSVC C++ exception handler
    // (__CxxFrameHandler) that called us will handle the control transfer.
    const teb_mod = @import("../../teb_layout.zig");
    var current_node = exception_list;
    while (current_node != 0 and current_node != 0xFFFFFFFF) {
        if (targetFrame != 0 and current_node == targetFrame) break;
        const next = @as(*const u32, @ptrFromInt(current_node)).*;
        if (trace.enable_tracing) trace.print("  RtlUnwind: removing frame {x}\n", .{current_node});
        current_node = next;
    }
    // Update FS:[0] / TEB to point to the target frame (or the frame we stopped at)
    if (teb_mod.tebBaseAddr() != 0) {
        @as(*u32, @ptrFromInt(teb_mod.tebBaseAddr())).* = current_node;
    }
    if (trace.enable_tracing) trace.print("  RtlUnwind: chain head now {x}\n", .{current_node});

    // If called from within signal handler's SEH dispatch, modify the signal
    // context to resume at targetIp with EBP set to the target frame.
    // This prevents the handler from jumping out of the signal handler context.
    if (seh_state.signal_context) |uctx| {
        if (targetIp != 0 and comptime platform.is_native) {
            const REG = @import("../../platform/signal_context.zig").REG;
            const frame_ebp = targetFrame +% 8;
            if (comptime platform.is_x86) {
                uctx.mcontext.gregs[REG.EIP] = targetIp;
                uctx.mcontext.gregs[REG.EBP] = frame_ebp;
                uctx.mcontext.gregs[REG.EAX] = returnValue;
            } else if (comptime platform.is_x86_64) {
                uctx.mcontext.gregs[REG.RIP] = targetIp;
                uctx.mcontext.gregs[REG.RBP] = frame_ebp;
                uctx.mcontext.gregs[REG.RAX] = returnValue;
            }
            if (trace.enable_tracing) trace.print("  RtlUnwind: modified signal context EIP={x} EBP={x}\n", .{ targetIp, frame_ebp });
        }
    }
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
    const tid = std.Thread.getCurrentId();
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

/// Legacy process-wide slot, kept for existing readers. New per-thread
/// access goes through SetLastError/GetLastError.
pub var last_error: u32 = 0;

/// Clears the calling thread's entry, so a recycled host thread id starts
/// at zero instead of inheriting a dead thread's error (same hazard the TLS
/// release in sync.zig guards). Called from the guest thread exit path.
pub fn releaseLastErrorForCurrentThread() void {
    const tid = std.Thread.getCurrentId();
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
    last_error = dwErrCode;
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
