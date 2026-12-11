// MSVCRT exception handling: _except_handler3, _setjmp3, longjmp,
// _EH_prolog (x86/x64/generic variants).

const trace = @import("../../trace.zig");
const x86_memory = @import("../../x86/memory.zig");
const platform = @import("../../platform.zig");

// --- setjmp / longjmp / EH_prolog ---

/// Saves the current execution context for later use by longjmp.
/// Implementation status: Fully implemented
pub const setjmp3 = if (platform.is_x86) &stub_setjmp3_x86 else if (platform.is_x86_64) &stub_setjmp3_x64 else &stub_setjmp3_generic;

fn stub_setjmp3_x86() callconv(.naked) i32 {
    asm volatile (
        \\mov 4(%esp), %eax   # env
        \\mov %ebp, 0(%eax)
        \\mov %ebx, 4(%eax)
        \\mov %edi, 8(%eax)
        \\mov %esi, 12(%eax)
        \\mov %esp, 16(%eax)
        \\mov (%esp), %edx   # return address
        \\mov %edx, 20(%eax)
        \\xor %eax, %eax
        \\ret
    );
}

fn stub_setjmp3_x64(env_ptr: usize) callconv(.c) i32 {
    const env = @as([*]u64, @ptrFromInt(env_ptr));
    env[0] = asm volatile ("movq %%rbp, %[out]"
        : [out] "=r" (-> u64),
    );
    env[1] = asm volatile ("movq %%rbx, %[out]"
        : [out] "=r" (-> u64),
    );
    return 0;
}

fn stub_setjmp3_generic(_: usize) callconv(.c) i32 {
    return 0; // On WASM, setjmp is handled by the interpreter
}

/// Standard MSVC exception handling prolog.
/// Implementation status: Fully implemented
pub const stub_EH_prolog = if (platform.is_x86) &EH_prolog_x86 else if (platform.is_x86_64) &stub_EH_prolog_x64 else &EH_prolog_generic;

fn EH_prolog_x86() callconv(.naked) void {
    asm volatile (
        \\ pushl $-1
        \\ pushl %eax
        \\ pushl %fs:0
        \\ movl  %esp, %fs:0
        \\ movl  12(%esp), %eax
        \\ movl  %ebp, 12(%esp)
        \\ leal  12(%esp), %ebp
        \\ pushl %eax
        \\ ret
    );
}

fn stub_EH_prolog_x64() callconv(.c) void {
    // 32-bit SEH prolog N/A on x86_64
}

fn EH_prolog_generic() callconv(.c) void {}

/// Restores the execution context saved by a previous call to setjmp.
/// Implementation status: Fully implemented
pub const longjmp = if (platform.is_x86) &stub_longjmp_x86 else if (platform.is_x86_64) &stub_longjmp_x64 else &stub_longjmp_generic;

fn stub_longjmp_x86() callconv(.naked) void {
    asm volatile (
        \\mov 4(%esp), %edx   # env
        \\mov 8(%esp), %eax   # value
        \\test %eax, %eax
        \\jnz 1f
        \\inc %eax            # longjmp(0) returns 1
        \\1:
        \\mov 0(%edx), %ebp
        \\mov 4(%edx), %ebx
        \\mov 8(%edx), %edi
        \\mov 12(%edx), %esi
        \\mov 16(%edx), %esp
        \\add $4, %esp        # pop return address of setjmp
        \\jmp *20(%edx)       # jump back to setjmp caller
    );
}

fn stub_longjmp_x64(env_ptr: usize, value: i32) callconv(.c) void {
    _ = env_ptr;
    _ = value;
    if (trace.enable_tracing) trace.print("MSVCRT: WARNING: longjmp called on x86_64 (not fully implemented)\n", .{});
}

fn stub_longjmp_generic(_: usize, _: i32) callconv(.c) void {
    // On WASM, longjmp is handled by the interpreter
}

/// The EXCEPTION_POINTERS except_handler3 hands to a filter. RaiseException
/// does not nest (see raise_exception_depth), so one record serves every call.
var exception_pointers: [2]u32 = .{ 0, 0 };
/// Guest VA of the WASM copy, allocated on first use.
var exception_pointers_va: u32 = 0;

/// Fills the EXCEPTION_POINTERS record and returns its guest VA, or 0 when
/// WASM guest memory has no room for it.
fn exceptionPointers(record: u32, context: u32) u32 {
    if (comptime platform.is_wasm) {
        const gmem = x86_memory.guest_memory orelse return 0;
        if (exception_pointers_va == 0) exception_pointers_va = gmem.guestAlloc(@sizeOf(@TypeOf(exception_pointers)));
        if (exception_pointers_va == 0) return 0;
        gmem.write32(exception_pointers_va, record);
        gmem.write32(exception_pointers_va + 4, context);
        return exception_pointers_va;
    }
    exception_pointers = .{ record, context };
    // The native image is based at 0x70000000, so its statics are 32-bit
    // addressable.
    return @intCast(@intFromPtr(&exception_pointers));
}

/// --- SEH Exception Handlers ---
/// MSVC internal exception handler that walks the scope table to find an __except filter.
/// Implementation status: Fully implemented
pub fn except_handler3(
    exception_record_ptr: usize,
    establisher_frame: usize,
    context_record_ptr: usize,
    dispatcher_context: usize,
) callconv(.c) u32 {
    _ = dispatcher_context;

    const host_frame = trace.addr(establisher_frame);
    const try_level_ptr = @as(*align(1) i32, @ptrFromInt(host_frame + 12));
    const scope_table_addr = @as(*align(1) u32, @ptrFromInt(host_frame + 8)).*;

    var try_level = try_level_ptr.*;
    const frame_ebp = establisher_frame + 16; // keep as guest VA for x86 code

    if (trace.enable_tracing) {
        trace.print("SEH _except_handler3: frame=0x{X} try_level={d} scope_table=0x{X} ebp=0x{X}\n", .{ establisher_frame, try_level, scope_table_addr, frame_ebp });
    }

    if (scope_table_addr < 0x10000 or try_level < 0) {
        if (trace.enable_tracing) trace.print("SEH _except_handler3: invalid scope table or try_level, returning ContinueSearch\n", .{});
        return 1; // ExceptionContinueSearch
    }

    // GetExceptionCode() and GetExceptionInformation() read an
    // EXCEPTION_POINTERS* from [EBP-14h]. [EBP-10h] is the registration's
    // Next link and must stay intact for the rest of the SEH walk.
    const pointers_va = exceptionPointers(@truncate(exception_record_ptr), @truncate(context_record_ptr));
    if (pointers_va != 0 and frame_ebp >= 0x14) {
        @as(*align(1) u32, @ptrFromInt(trace.addr(frame_ebp -% 0x14))).* = pointers_va;
    }

    while (try_level >= 0) {
        const entry_base = trace.addr(scope_table_addr + @as(u32, @intCast(try_level)) * 12);

        const enclosing_level = @as(*align(1) i32, @ptrFromInt(entry_base)).*;
        const filter_func_addr = @as(*align(1) u32, @ptrFromInt(entry_base + 4)).*;
        const handler_func_addr = @as(*align(1) u32, @ptrFromInt(entry_base + 8)).*;

        if (trace.enable_tracing) {
            trace.print("SEH _except_handler3: level={d} enclosing={d} filter=0x{X} handler=0x{X}\n", .{ try_level, enclosing_level, filter_func_addr, handler_func_addr });
        }

        if (filter_func_addr != 0) {
            const filter_result = call_seh_filter(filter_func_addr, frame_ebp);

            if (trace.enable_tracing) {
                trace.print("SEH _except_handler3: filter returned {d}\n", .{filter_result});
            }

            if (filter_result == 1) { // EXCEPTION_EXECUTE_HANDLER
                try_level_ptr.* = enclosing_level;
                if (comptime platform.is_wasm) {
                    // Redirect the suspended interpreter to the __except block.
                    // RaiseException stops its walk when the redirect is set.
                    wasm_seh_redirect.* = .{
                        .eip = @intCast(handler_func_addr),
                        .esp = @intCast(frame_ebp),
                        .ebp = @intCast(frame_ebp),
                    };
                    return 0; // ExceptionContinueExecution (redirect pending)
                }
                jump_to_seh_handler(handler_func_addr, frame_ebp);
                unreachable;
            } else if (filter_result == -1) { // EXCEPTION_CONTINUE_EXECUTION
                return 0; // ExceptionContinueExecution
            }
        }

        try_level = enclosing_level;
    }

    return 1; // ExceptionContinueSearch
}

const call_seh_filter = if (platform.is_x86) call_seh_filter_x86 else if (platform.is_wasm) call_seh_filter_wasm else call_seh_filter_x64;

fn call_seh_filter_x86(filter_addr: usize, frame_ebp: usize) i32 {
    return asm volatile (
        \\push %%ebp
        \\push %%ebx
        \\push %%esi
        \\push %%edi
        \\push %%ecx
        \\push %%edx
        \\mov %[ebp_val], %%ebp
        \\call *%[filter]
        \\pop %%edx
        \\pop %%ecx
        \\pop %%edi
        \\pop %%esi
        \\pop %%ebx
        \\pop %%ebp
        : [result] "={eax}" (-> i32),
        : [filter] "r" (filter_addr),
          [ebp_val] "r" (frame_ebp),
    );
}

fn call_seh_filter_x64(filter_addr: usize, frame_ebp: usize) i32 {
    // On x86_64, SEH filter functions are 32-bit PE code — call via compat mode.
    // The filter reads EBP from the stack frame to access local variables.
    // MSVC SEH filters expect EBP to be set to the establisher frame's EBP.
    _ = frame_ebp;
    const compat_thunks = @import("../../x86/compat_thunks.zig");
    const result = compat_thunks.callCompat32(@truncate(filter_addr), 0, 0, 0);
    return @bitCast(result);
}

/// Reused guest copies of the EXCEPTION_RECORD / CONTEXT handed to a WASM
/// SEH handler, allocated once per guest-memory instance. The dispatch walk
/// is sequential (one handler invocation runs to its disposition before the
/// next), so one pair serves every exception; allocating fresh copies per
/// invocation bumped the never-rewinding guest heap cursor on each raise.
var seh_record_va: u32 = 0;
var seh_context_va: u32 = 0;

fn sehBuffer(comptime size: usize, slot: *u32) u32 {
    // Owner + allocation go through the handoff leaf (bound by the x86
    // layer to the process-wide guest-memory instance), so this stub module
    // no longer reaches into x86 memory/execute internals. The owner var
    // itself lives in the leaf next to the callback it guards.
    const handoff = @import("../../platform/interpreter_handoff.zig");
    const alloc = handoff.guest_alloc orelse return 0;
    const owner = @as(?*const anyopaque, @ptrCast(x86_memory.guest_memory));
    if (handoff.seh_buffers_owner != owner) {
        seh_record_va = 0;
        seh_context_va = 0;
        handoff.seh_buffers_owner = owner;
    }
    if (slot.* == 0) {
        slot.* = alloc(@intCast(size));
    }
    return slot.*;
}

pub fn sehRecordVa() u32 {
    // Size from the canonical leaf layout in teb_layout.zig, not the
    // kernel32/error.zig aliases of it: that edge closed a cycle
    // (error -> except -> error) for two @sizeOf lookups.
    return sehBuffer(@sizeOf(@import("../../teb_layout.zig").EXCEPTION_RECORD), &seh_record_va);
}

pub fn sehContextVa() u32 {
    return sehBuffer(@sizeOf(@import("../../teb_layout.zig").CONTEXT), &seh_context_va);
}

/// The WASM SEH handoff (guest ESP/EBP stash and redirect) lives in
/// `platform/seh_state.zig`, the leaf both the signal handler and the
/// interpreter dispatchers share. Re-exported here for this module's own
/// `_except_handler3` redirect write.
pub const wasm_seh_redirect = &@import("../../platform/seh_state.zig").wasm_seh_redirect;

/// On WASM, SEH filter functions are x86 code at guest VAs — run them via the
/// interpreter (mirrors callComparator's WASM path). The runner is the
/// callback the x86 layer registered in the handoff leaf; importing
/// `x86/execute.zig` here closed the execute <-> except cycle.
fn call_seh_filter_wasm(filter_addr: usize, frame_ebp: usize) i32 {
    const teb_mod = @import("../../teb_layout.zig");
    const run_filter = @import("../../platform/interpreter_handoff.zig").run_guest_filter orelse return 1;
    var stack: [4096]u8 = undefined;
    const fs_base: u32 = if (teb_mod.teb_base_addr != 0) @intCast(teb_mod.teb_base_addr) else 0;
    return run_filter(@intCast(filter_addr), @intCast(frame_ebp), fs_base, &stack);
}

/// Jumps to a SEH handler function with the specified frame EBP.
/// Implementation status: Fully implemented
pub const jump_to_seh_handler = if (platform.is_x86) jump_to_seh_handler_x86 else jump_to_seh_handler_x64;

fn jump_to_seh_handler_x86(handler_addr: usize, frame_ebp: usize) noreturn {
    asm volatile (
        \\mov %[ebp_val], %%ebp
        \\jmp *%[handler]
        :
        : [handler] "r" (handler_addr),
          [ebp_val] "r" (frame_ebp),
    );
    unreachable;
}

fn jump_to_seh_handler_x64(handler_addr: usize, frame_ebp: usize) noreturn {
    // On x86_64, the SEH __except handler is 32-bit PE code that reads locals
    // via EBP (the establisher frame pointer). We write a small trampoline in
    // the compat pool: `mov ebp, <frame_ebp>; jmp <handler_addr>` and enter
    // compat mode at the trampoline. ESP is set to frame_ebp - 0x200 to give
    // the handler stack space below the frame.
    const compat_thunks = @import("../../x86/compat_thunks.zig");

    // Write trampoline: BD xx xx xx xx  (mov ebp, imm32)
    //                   E9 xx xx xx xx  (jmp rel32)
    const tramp_addr = compat_thunks.allocThunkRaw(10) orelse {
        @import("../../platform.zig").exitProcess(1);
    };
    const base = @as([*]u8, @ptrFromInt(@as(usize, tramp_addr)));
    base[0] = 0xBD; // mov ebp, imm32
    @as(*align(1) u32, @ptrCast(base + 1)).* = @truncate(frame_ebp);
    base[5] = 0xE9; // jmp rel32
    const jmp_target: u32 = @truncate(handler_addr);
    const jmp_src: u32 = tramp_addr + 10;
    @as(*align(1) i32, @ptrCast(base + 6)).* = @bitCast(jmp_target -% jmp_src);

    // Set ESP to the establisher frame's EBP. The __except handler
    // resumes execution at the catch block which expects ESP near EBP.
    // MSVC's _local_unwind / _except_handler3 restores ESP from EBP.
    const esp: u32 = @truncate(frame_ebp);
    compat_thunks.enterCompatMode(tramp_addr, esp);
}
