//! MSVC C++ exception handling: __CxxFrameHandler and what it needs to find a
//! catch block, run destructors and enter the block. The structures are the
//! compiler's: FuncInfo, its unwind and try block maps, and ThrowInfo.

const std = @import("std");
const platform = @import("../../platform.zig");
const trace = @import("../../trace.zig");
const seh = @import("../kernel32/error.zig");
const read = seh.readGuestU32;

pub const cxx_exception = 0xE06D7363; // "msc"

/// The exception whose catch block runs on this thread, for `throw;`.
const Thrown = struct { object: u32 = 0, info: u32 = 0 };
threadlocal var caught: Thrown = .{};

/// The arguments `_CxxThrowException` raises: `throw;` passes no ThrowInfo.
pub fn throwArguments(object: usize, info: usize) [3]u32 {
    const thrown: Thrown = if (info == 0) caught else .{ .object = @truncate(object), .info = @truncate(info) };
    return .{ 0x19930520, thrown.object, thrown.info };
}

fn readInt(va: u32) i32 {
    return @bitCast(read(va));
}

fn bytes(va: u32) [*]u8 {
    return @ptrFromInt(trace.addr(va));
}

/// The handler of a function with C++ objects or try blocks. Destroys the
/// frame's objects when an outer frame unwinds it; otherwise enters the first
/// catch block that takes the exception. Exceptions other than C++ ones are
/// left to the next frame, also when there is a catch (...).
/// Implementation status: Partially implemented
pub fn CxxFrameHandler(record_va: usize, establisher_frame: usize, _: usize, _: usize) callconv(.c) u32 {
    const search = 1; // ExceptionContinueSearch
    const record: u32 = @truncate(record_va);
    const frame: u32 = @truncate(establisher_frame);
    // The registered handler passes the FuncInfo in EAX, which a stub does not
    // see, so read it off that code: mov eax, imm32; jmp __CxxFrameHandler.
    const handler = read(frame + 4);
    if (handler < 0x10000 or bytes(handler)[0] != 0xB8) return search;
    const func = read(handler + 1);
    if (func < 0x10000 or read(func) -% 0x19930520 > 2) return search;
    if (seh.isUnwinding(record)) {
        _ = unwindTo(frame, func, -1);
        return search;
    }
    if (read(record) != cxx_exception) return search;
    const thrown: Thrown = .{ .object = read(record + 24), .info = read(record + 28) };

    const state = readInt(frame + 8);
    // TryBlockMapEntry: { tryLow, tryHigh, catchHigh, catch count, catches }
    for (0..read(func + 12)) |i| {
        const block = read(func + 16) + @as(u32, @intCast(i)) * 20;
        if (state < readInt(block) or state > readInt(block + 4)) continue;
        for (0..read(block + 12)) |j| {
            const clause = read(block + 16) + @as(u32, @intCast(j)) * 16;
            const catchable = catchableType(clause, thrown.info) orelse continue;
            const slot = read(clause + 8);
            if (catchable != 0 and slot != 0) {
                if (!copyObject(frame + 12 +% slot, thrown.object, clause, catchable)) return 0;
            }
            _ = seh.RtlUnwind(frame, 0, record, 0);
            if (!unwindTo(frame, func, readInt(block))) return 0;
            seh.writeGuestU32(frame + 8, read(block + 4) + 1);
            enterCatch(frame, read(clause + 12), thrown);
            return 0;
        }
    }
    return search;
}

/// Runs a catch block and continues the function where the block says.
fn enterCatch(frame: u32, block: u32, thrown: Thrown) void {
    if (trace.enable_tracing) trace.print("MSVCRT: __CxxFrameHandler: entering catch at {x}\n", .{block});
    const outer = caught;
    caught = thrown;
    const next = seh.callGuestCode(block, frame + 12, 0, &.{}) orelse return;
    caught = outer;
    const destructor = if (thrown.info != 0) read(thrown.info + 4) else 0;
    if (destructor != 0) _ = seh.callGuestCode(destructor, 0, thrown.object, &.{}) orelse return;
    // The function's prolog keeps ESP below the registration.
    seh.jumpToGuest(next, read(frame - 4), frame + 12);
}

/// Destroys the frame's objects until it is in state `target`. False when a
/// destructor ended the thread.
fn unwindTo(frame: u32, func: u32, target: i32) bool {
    while (readInt(frame + 8) >= 0 and readInt(frame + 8) != target) {
        // UnwindMapEntry: { next state, code that destroys one object }
        const entry = read(func + 8) + read(frame + 8) * 8;
        seh.writeGuestU32(frame + 8, read(entry));
        if (read(entry + 4) != 0) _ = seh.callGuestCode(read(entry + 4), frame + 12, 0, &.{}) orelse return false;
    }
    return true;
}

/// The CatchableType of `info` that the HandlerType `clause` takes: 0 for
/// catch (...), null for none.
fn catchableType(clause: u32, info: u32) ?u32 {
    const wanted = read(clause + 4);
    if (wanted == 0 or bytes(wanted + 8)[0] == 0) return 0;
    if (info == 0) return null;
    const adjectives = read(clause); // 1: const, 2: volatile, 8: reference
    if (read(info) & 3 & ~adjectives != 0) return null;
    const types = read(info + 12);
    for (0..read(types)) |i| {
        const candidate = read(types + 4 + @as(u32, @intCast(i)) * 4);
        const descriptor = read(candidate + 4);
        if (descriptor != wanted and !std.mem.eql(u8, trace.c_span(descriptor + 8), trace.c_span(wanted + 8))) continue;
        // Some types are caught by reference only.
        if (read(candidate) & 2 == 0 or adjectives & 8 != 0) return candidate;
    }
    return null;
}

/// Initializes a catch block's variable at `slot`. False when the copy
/// constructor ended the thread.
fn copyObject(slot: u32, object: u32, clause: u32, catchable: u32) bool {
    const properties = read(catchable); // 1: simple type, 4: virtual base
    const size = read(catchable + 20);
    const constructor = read(catchable + 24);
    if (read(clause) & 8 != 0) {
        seh.writeGuestU32(slot, baseOf(object, catchable));
    } else if (properties & 1 != 0) {
        @memcpy(bytes(slot)[0..size], bytes(object)[0..size]);
        // A pointer to a derived class becomes one to its base.
        if (size == 4 and read(slot) != 0) seh.writeGuestU32(slot, baseOf(read(slot), catchable));
    } else if (constructor == 0) {
        @memcpy(bytes(slot)[0..size], bytes(baseOf(object, catchable))[0..size]);
    } else {
        const args = [_]u32{ baseOf(object, catchable), 1 };
        _ = seh.callGuestCode(constructor, 0, slot, args[0..if (properties & 4 != 0) 2 else 1]) orelse return false;
    }
    return true;
}

/// Applies the pointer-to-member displacement of a CatchableType: { member,
/// virtual base table, entry in it }.
fn baseOf(object: u32, catchable: u32) u32 {
    const table = readInt(catchable + 12);
    const base = object +% read(catchable + 8);
    if (table < 0) return base;
    const entry = object +% read(catchable + 12);
    return base +% read(catchable + 12) +% read(read(entry) +% read(catchable + 16));
}

test "__CxxFrameHandler destroys the objects it unwinds and enters the catch block that fits" {
    if (comptime !seh.TestGuest.runs) return error.SkipZigTest;
    var guest: seh.TestGuest = undefined;
    try guest.start();
    defer guest.stop();
    const base = seh.TestGuest.base;
    const minus_one: u32 = 0xFFFFFFFF;
    // shl dword [base+2000h], 4; or [base+2000h], n; ret
    for ([_]u8{ 1, 2, 3 }) |n| guest.put(0x1000 + @as(u32, n) * 32, u8, "\xC1\x25\x00\x20\x00\x20\x04\x83\x0D\x00\x20\x00\x20" ++ [_]u8{n} ++ "\xC3");
    // The catch block: mov eax, [ebp-20h]; mov [base+2004h], eax;
    // mov eax, base+1100h; ret
    guest.put(0x1080, u8, "\x8B\x45\xE0\xA3\x04\x20\x00\x20\xB8\x00\x11\x00\x20\xC3");
    // Where it continues: mov eax, ebp; mov esp, [base+2008h]; ret
    guest.put(0x1100, u8, "\x89\xE8\x8B\x25\x08\x20\x00\x20\xC3");
    // The handler: mov eax, FuncInfo; jmp
    guest.put(0x1200, u8, "\xB8\x00\x22\x00\x20\xE9");

    // void f() { A a; try { B b; throw 7; } catch (char) {} catch (int i) {} }
    const frame = base + 0x3000;
    guest.put(0x2200, u32, &.{ 0x19930520, 4, base + 0x2220, 1, base + 0x2240 });
    guest.put(0x2220, u32, &.{ minus_one, base + 0x1020, 0, 0, 1, base + 0x1040 });
    guest.put(0x2240, u32, &.{ 1, 2, 3, 2, base + 0x2260 });
    guest.put(0x2260, u32, &.{ 0, base + 0x2280, minus_one - 31, 0xBAD, 0, base + 0x2290, minus_one - 31, base + 0x1080 });
    guest.put(0x2288, u8, ".D");
    guest.put(0x2298, u8, ".H");
    guest.put(0x22A8, u8, ".H"); // the thrower's own copy of the name
    guest.put(0x2300, u32, &.{ 0, base + 0x1060, 0, base + 0x2310 }); // ThrowInfo
    guest.put(0x2310, u32, &.{ 1, base + 0x2320 });
    guest.put(0x2320, u32, &.{ 1, base + 0x22A0, 0, minus_one, 0, 4, 0 });
    guest.put(0x2400, u32, &.{7});
    guest.put(0x2500, u32, &([_]u32{ cxx_exception, 1, 0, 0, 3 } ++ throwArguments(base + 0x2400, base + 0x2300)));
    guest.put(0x2FFC, u32, &.{ base + 0x2F00, minus_one, base + 0x1200, 2 });
    seh.writeGuestU32(base, frame);

    if (comptime platform.is_x86) {
        // mov [base+2008h], esp; push 0; push 0; push frame; push record;
        // call CxxFrameHandler
        guest.put(0x1300, u8, "\x89\x25\x08\x20\x00\x20\x6A\x00\x6A\x00\x68\x00\x30\x00\x20\x68\x00\x25\x00\x20\xE8");
        guest.put(0x1315, u8, std.mem.asBytes(&(@intFromPtr(&CxxFrameHandler) -% (base + 0x1319))));
        try std.testing.expectEqual(frame + 12, seh.callGuestCode(base + 0x1300, 0, 0, &.{}).?);
    } else {
        _ = CxxFrameHandler(base + 0x2500, frame, 0, 0);
        const seh_state = @import("../../platform/seh_state.zig");
        const redirect = seh_state.wasm_seh_redirect.?;
        seh_state.wasm_seh_redirect = null;
        try std.testing.expectEqual(.{ base + 0x1100, base + 0x2F00, frame + 12 }, .{ redirect.eip, redirect.esp, redirect.ebp });
    }
    // The block saw the 7, after b's destructor and before the exception's.
    try std.testing.expectEqual(7, read(base + 0x2004));
    try std.testing.expectEqual(0x23, read(base + 0x2000));
    try std.testing.expectEqual(3, read(frame + 8));

    // An outer frame unwinds this one: a is destroyed.
    seh.writeGuestU32(base + 0x2504, 3);
    seh.writeGuestU32(frame + 8, 0);
    try std.testing.expectEqual(1, CxxFrameHandler(base + 0x2500, frame, 0, 0));
    try std.testing.expectEqual(0x231, read(base + 0x2000));
    try std.testing.expectEqual(-1, readInt(frame + 8));
}
