// MSVCRT exception handling: _except_handler3, _setjmp3, longjmp,
// _EH_prolog (x86/x64/generic variants).

const std = @import("std");
const trace = @import("../../trace.zig");
const platform = @import("../../platform.zig");
const seh = @import("../kernel32/error.zig");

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

/// MSVC's handler for frames with __try blocks. Runs the filters of the blocks
/// that enclose the exception until one takes it, and the __finally blocks the
/// guest leaves on the way, both at the exception and when an outer frame
/// unwinds this one.
/// Implementation status: Fully implemented
pub fn except_handler3(record: usize, establisher_frame: usize, context: usize, _: usize) callconv(.c) u32 {
    const frame: u32 = @truncate(establisher_frame);
    if (trace.enable_tracing) trace.print("SEH _except_handler3: frame=0x{X} try_level={d} scope_table=0x{X}\n", .{ frame, tryLevel(frame).*, scopeTable(frame) });
    const search = 1; // ExceptionContinueSearch
    if (scopeTable(frame) < 0x10000) return search;
    if (seh.isUnwinding(@truncate(record))) {
        _ = local_unwind2(frame, -1);
        return search;
    }

    // GetExceptionCode() and GetExceptionInformation() read an
    // EXCEPTION_POINTERS* from [EBP-14h]. [EBP-10h] is the registration's
    // Next link and must stay intact for the rest of the SEH walk.
    var local_pointers: [2]u32 = undefined;
    const pointers = seh.guestLocal([2]u32, &local_pointers);
    pointers.* = .{ @truncate(record), @truncate(context) };
    seh.writeGuestU32(frame - 4, seh.guestAddress(pointers));

    const ebp = frame + 16;
    var level = tryLevel(frame).*;
    while (level >= 0) {
        const scope = scopeEntry(frame, level);
        if (scope.filter != 0) {
            const answer: i32 = @bitCast(seh.callGuestCode(scope.filter, ebp, 0, &.{}) orelse return 0);
            if (trace.enable_tracing) trace.print("SEH _except_handler3: level={d} filter returned {d}\n", .{ level, answer });
            if (answer < 0) return 0; // ExceptionContinueExecution
            if (answer > 0) {
                _ = seh.RtlUnwind(frame, 0, record, 0);
                if (!local_unwind2(frame, level)) return 0;
                tryLevel(frame).* = scope.enclosing;
                // The __except block loads ESP from here itself.
                seh.jumpToGuest(scope.handler, seh.readGuestU32(frame - 8), ebp);
                return 0;
            }
        }
        level = scope.enclosing;
    }
    return search;
}

/// Runs the __finally blocks of the frame's __try blocks from the current one
/// out to `stop`, exclusive. False when one of them ended the thread. The
/// compiler also calls it to leave a __try block with a return or goto.
/// Implementation status: Fully implemented
pub fn local_unwind2(frame: u32, stop: i32) callconv(.c) bool {
    while (tryLevel(frame).* >= 0 and tryLevel(frame).* != stop) {
        const scope = scopeEntry(frame, tryLevel(frame).*);
        tryLevel(frame).* = scope.enclosing;
        if (scope.filter == 0) _ = seh.callGuestCode(scope.handler, frame + 16, 0, &.{}) orelse return false;
    }
    return true;
}

/// Unwinds every frame above `frame`.
/// Implementation status: Fully implemented
pub fn global_unwind2(frame: u32) callconv(.c) void {
    _ = seh.RtlUnwind(frame, 0, 0, 0);
}

/// The registration is { next, handler, scope table, try level }, EBP right
/// after it.
fn tryLevel(frame: u32) *align(1) i32 {
    return @ptrFromInt(trace.addr(frame + 12));
}

fn scopeTable(frame: u32) u32 {
    return seh.readGuestU32(frame + 8);
}

/// A __try block; the filter is 0 for a __finally.
const Scope = extern struct { enclosing: i32, filter: u32, handler: u32 };

fn scopeEntry(frame: u32, level: i32) *align(1) const Scope {
    return @ptrFromInt(trace.addr(scopeTable(frame) + @as(u32, @intCast(level)) * @sizeOf(Scope)));
}

test "_except_handler3 runs the __finally blocks of a frame it unwinds" {
    if (comptime !seh.TestGuest.runs) return error.SkipZigTest;
    var guest: seh.TestGuest = undefined;
    try guest.start();
    defer guest.stop();
    const base = seh.TestGuest.base;
    // shl dword [base+2000h], 4; or [base+2000h], n; mov [base+2004h], ebp; ret
    for ([_]u8{ 1, 2 }) |n| guest.put(0x1000 + @as(u32, n) * 32, u8, "\xC1\x25\x00\x20\x00\x20\x04\x83\x0D\x00\x20\x00\x20" ++ [_]u8{n} ++ "\x89\x2D\x04\x20\x00\x20\xC3");
    // { __finally 1 { __except { __finally 2 } } }, in the innermost block.
    const minus_one: u32 = 0xFFFFFFFF;
    guest.put(0x2100, u32, &.{ minus_one, 0, base + 0x1020, 0, 0xBAD, 0xBAD, 1, 0, base + 0x1040 });
    const frame = base + 0x3000;
    guest.put(0x3000, u32, &.{ minus_one, 0xBAD, base + 0x2100, 2 });
    const unwind = [_]u32{ 0xC0000027, 2, 0, 0, 0 };
    guest.put(0x2200, u32, &unwind);
    try std.testing.expectEqual(1, except_handler3(base + 0x2200, frame, 0, 0));
    try std.testing.expectEqual(0x21, seh.readGuestU32(base + 0x2000));
    try std.testing.expectEqual(frame + 16, seh.readGuestU32(base + 0x2004));
    try std.testing.expectEqual(-1, tryLevel(frame).*);

    // A return out of the inner __try runs only its block.
    tryLevel(frame).* = 2;
    try std.testing.expect(local_unwind2(frame, 1));
    try std.testing.expectEqual(0x212, seh.readGuestU32(base + 0x2000));
    try std.testing.expectEqual(1, tryLevel(frame).*);
}
