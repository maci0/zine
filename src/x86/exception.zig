//! Exceptions that guest instructions raise: finds a handler on the guest's SEH
//! chain, as ntdll's KiUserExceptionDispatcher does. The handlers run as guest
//! code on the CPU that faulted, so one that unwinds to its `__except` block
//! simply never comes back here.

const std = @import("std");
const log = @import("../log.zig");
const teb_layout = @import("../teb_layout.zig");
const Cpu = @import("cpu.zig").Cpu;
const Instruction = @import("decoder.zig").Instruction;

pub const breakpoint: u32 = 0x80000003;
pub const single_step: u32 = 0x80000004;
pub const access_violation: u32 = 0xC0000005;
pub const illegal_instruction: u32 = 0xC000001D;
pub const array_bounds_exceeded: u32 = 0xC000008C;
pub const integer_divide_by_zero: u32 = 0xC0000094;
pub const integer_overflow: u32 = 0xC0000095;

/// INT 0xFD, at the return address of a handler, ends in `handlerReturned`.
const return_code align(16) = [_]u8{ 0xCD, 0xFD } ++ @as([14]u8, @splat(0x90));

/// What `raise` leaves on the guest stack while a handler runs. EBP points to
/// it then: handlers keep EBP, but some Delphi ones pop their arguments.
const Frame = extern struct {
    code: [return_code.len]u8 = return_code,
    /// The EXCEPTION_REGISTRATION_RECORD whose handler runs.
    node: u32,
    record: teb_layout.EXCEPTION_RECORD,
    context: teb_layout.CONTEXT,
};

/// Raises `code` for `insn`, which must not have changed any register but EIP.
pub noinline fn raise(cpu: *Cpu, insn: *const Instruction, code: u32) void {
    log.info("x86: exception 0x{X} at 0x{X}, opcode 0x{X:0>2}", .{ code, cpu.eip -% insn.length, insn.opcode });
    raiseAt(cpu, cpu.eip -% insn.length, code);
}

/// Raises `code` with the CPU's state, but for an EIP of `eip`. The guest
/// halts when nothing handles it, with `code` as its exit status.
pub fn raiseAt(cpu: *Cpu, eip: u32, code: u32) void {
    @branchHint(.cold);
    var context = std.mem.zeroes(teb_layout.CONTEXT);
    context.ContextFlags = 0x10007; // CONTEXT_FULL
    inline for (register_fields) |field| @field(context, field[0]) = @field(cpu, field[1]);
    context.Eip = eip;
    context.EFlags = cpu.flags.toEflags();
    var record = std.mem.zeroes(teb_layout.EXCEPTION_RECORD);
    record.ExceptionCode = code;
    record.ExceptionAddress = eip;
    if (code == access_violation) {
        // The unmapped address it ran into; a general protection fault names
        // none.
        record.NumberParameters = 2;
        record.ExceptionInformation[1] = if (cpu.memory.readRangeInBounds(eip, 16)) 0xFFFFFFFF else eip;
    }
    // Without a TEB there is no chain to look at.
    if (cpu.fs_base == 0) return unhandled(cpu, code, eip);
    const frame = cpu.esp -% @sizeOf(Frame) & ~@as(u32, 15);
    const stack_limit = cpu.memory.read32(cpu.fs_base +% @offsetOf(teb_layout.NT_TIB, "StackLimit"));
    const bytes = if (frame < stack_limit) null else cpu.memory.writeSlice(frame, @sizeOf(Frame));
    if (bytes == null) {
        log.err("x86: no stack left for an exception handler", .{});
        return unhandled(cpu, code, eip);
    }
    const node = cpu.memory.read32(cpu.fs_base);
    @memcpy(bytes.?, std.mem.asBytes(&Frame{ .node = node, .record = record, .context = context }));
    cpu.ebp = frame;
    callHandler(cpu, node);
}

const register_fields = .{
    .{ "Eax", "eax" },  .{ "Ecx", "ecx" },  .{ "Edx", "edx" },  .{ "Ebx", "ebx" },  .{ "Esp", "esp" },  .{ "Ebp", "ebp" },
    .{ "Esi", "esi" },  .{ "Edi", "edi" },  .{ "Eip", "eip" },  .{ "SegCs", "cs" }, .{ "SegDs", "ds" }, .{ "SegEs", "es" },
    .{ "SegSs", "ss" }, .{ "SegFs", "fs" }, .{ "SegGs", "gs" },
};

/// Enters the handler of `node` for the frame at EBP.
fn callHandler(cpu: *Cpu, node: u32) void {
    const frame = cpu.ebp;
    const record = frame +% @offsetOf(Frame, "record");
    if (node == 0 or node == 0xFFFFFFFF) {
        return unhandled(cpu, cpu.memory.read32(record), cpu.memory.read32(record +% @offsetOf(teb_layout.EXCEPTION_RECORD, "ExceptionAddress")));
    }
    cpu.memory.write32(frame +% @offsetOf(Frame, "node"), node);
    cpu.esp = frame;
    for ([_]u32{ 0, frame +% @offsetOf(Frame, "context"), node, record, returnAddress(cpu, frame) }) |arg| cpu.push32(arg);
    cpu.eip = cpu.memory.read32(node +% 4);
}

/// The host's own copy of `return_code` serves where the guest can address it:
/// an x86 host would run one on the stack natively.
fn returnAddress(cpu: *const Cpu, frame: u32) u32 {
    return if (cpu.memory.native_linear) @truncate(@intFromPtr(&return_code)) else frame;
}

/// INT 0xFD: acts on the disposition a handler returned in EAX. False when it
/// is not at the return address of one.
pub fn handlerReturned(cpu: *Cpu) bool {
    const frame = cpu.ebp;
    if (cpu.eip -% 2 != returnAddress(cpu, frame)) return false;
    if (cpu.eax != 0) { // not ExceptionContinueExecution
        callHandler(cpu, cpu.memory.read32(cpu.memory.read32(frame +% @offsetOf(Frame, "node"))));
        return true;
    }
    const bytes = cpu.memory.readArray(@sizeOf(teb_layout.CONTEXT), frame +% @offsetOf(Frame, "context")) orelse return false;
    const context = std.mem.bytesToValue(teb_layout.CONTEXT, bytes);
    inline for (register_fields) |field| @field(cpu, field[1]) = @truncate(@field(context, field[0]));
    cpu.flags.fromEflags(context.EFlags);
    return true;
}

fn unhandled(cpu: *Cpu, code: u32, eip: u32) void {
    log.err("x86: unhandled exception 0x{X} at 0x{X}", .{ code, eip });
    if (cpu.fs_base != 0) cpu.eax = code;
    cpu.halted = true;
}

// Tests

const testing = std.testing;
const step = struct {
    fn run(cpu: *Cpu) void {
        @import("execute.zig").run(cpu);
    }
}.run;

/// A guest with its TEB at 0x100, a stack below 0x4000 and, at 0x200, `code`
/// followed by MOV ESI, 7 and HLT.
fn makeGuest(mem: *[0x4000]u8, code: []const u8) Cpu {
    mem.* = @splat(0);
    @memcpy(mem[0x200..][0..code.len], code);
    @memcpy(mem[0x200 + code.len ..][0..6], &[_]u8{ 0xBE, 7, 0, 0, 0, 0xF4 });
    var cpu = Cpu{ .memory = .{ .base = mem }, .fs_base = 0x100, .eip = 0x200, .esp = 0x3000, .ebp = 0x1234 };
    cpu.memory.write32(0x100, 0xFFFFFFFF);
    cpu.memory.write32(0x108, 0x1000); // StackLimit
    return cpu;
}

/// Puts a handler in front of the chain.
fn addHandler(cpu: *Cpu, node: u32, code_at: u32, code: []const u8) void {
    cpu.memory.write32(node, cpu.memory.read32(0x100));
    cpu.memory.write32(node + 4, code_at);
    cpu.memory.write32(0x100, node);
    @memcpy(@constCast(cpu.memory.readSlice(code_at, @intCast(code.len)).?), code);
}

/// Notes the exception's code at 0x40 and its address at 0x44, and continues
/// past an instruction of `skip` bytes:
///   mov edx, [esp+4]; mov eax, [edx]; mov [0x40], eax; mov eax, [edx+12]
///   mov [0x44], eax; mov edx, [esp+12]; add dword [edx+0xB8], skip
///   xor eax, eax; ret
fn skipHandler(comptime skip: u8) []const u8 {
    return &.{ 0x8B, 0x54, 0x24, 4, 0x8B, 0x02, 0xA3, 0x40, 0, 0, 0, 0x8B, 0x42, 12, 0xA3, 0x44, 0, 0, 0, 0x8B, 0x54, 0x24, 12, 0x83, 0x82, 0xB8, 0, 0, 0, skip, 0x31, 0xC0, 0xC3 };
}
const search = [_]u8{ 0xB8, 1, 0, 0, 0, 0xC3 }; // mov eax, 1; ret

test "exception: a guest handler sees the fault and continues after it" {
    const Case = struct { code: []const u8, want: u32, edx: u32 = 0 };
    inline for ([_]Case{
        .{ .code = &.{ 0xF7, 0xF1 }, .want = integer_divide_by_zero }, // div ecx
        .{ .code = &.{ 0xF7, 0xF9 }, .want = integer_divide_by_zero }, // idiv ecx
        .{ .code = &.{ 0xF7, 0xF3 }, .want = integer_overflow, .edx = 5 }, // div ebx
        .{ .code = &.{ 0xD4, 0 }, .want = integer_divide_by_zero }, // aam 0
        .{ .code = &.{ 0x0F, 0x3F, 7, 0x0B }, .want = illegal_instruction }, // the Virtual PC probe
        .{ .code = &.{ 0x0F, 0x38, 0, 0 }, .want = illegal_instruction }, // SSSE3
        .{ .code = &.{0xCC}, .want = breakpoint },
        .{ .code = &.{ 0xCD, 3 }, .want = breakpoint },
        .{ .code = &.{ 0xCD, 0x2E }, .want = access_violation },
        .{ .code = &.{ 0xCD, 0xFD }, .want = access_violation }, // not at a return address
        .{ .code = &.{ 0x62, 0x05, 0, 1, 0, 0 }, .want = array_bounds_exceeded }, // bound eax, [0x100]
    }) |case| {
        var mem: [0x4000]u8 = undefined;
        var cpu = makeGuest(&mem, case.code);
        addHandler(&cpu, 0x3000, 0x300, skipHandler(case.code.len));
        addHandler(&cpu, 0x3010, 0x380, &search);
        cpu.eax = 0x80;
        cpu.ebx = 5;
        cpu.edx = case.edx;
        cpu.flags.fromEflags(0xAD7);
        step(&cpu);
        errdefer std.debug.print("instruction {x}\n", .{case.code});
        try testing.expectEqual(case.want, cpu.memory.read32(0x40));
        try testing.expectEqual(@as(u32, 0x200), cpu.memory.read32(0x44));
        // Everything but EIP is as it was, and the guest went on.
        try testing.expectEqual([8]u32{ 0x80, 0, case.edx, 5, 0x3000, 0x1234, 7, 0 }, cpu.gprs().*);
        try testing.expectEqual(@as(u32, 0xAD7), cpu.flags.toEflags());
    }
}

test "exception: INTO and INT1 are traps" {
    var mem: [0x4000]u8 = undefined;
    var cpu = makeGuest(&mem, &.{ 0xCE, 0xF1 });
    addHandler(&cpu, 0x3000, 0x300, skipHandler(0));
    step(&cpu);
    try testing.expectEqual(single_step, cpu.memory.read32(0x40));
    try testing.expectEqual(@as(u32, 0x202), cpu.memory.read32(0x44));
    try testing.expectEqual(@as(u32, 7), cpu.esi);

    cpu = makeGuest(&mem, &.{0xCE});
    addHandler(&cpu, 0x3000, 0x300, skipHandler(1));
    cpu.flags.fromEflags(0x802);
    step(&cpu);
    try testing.expectEqual(integer_overflow, cpu.memory.read32(0x40));
}

test "exception: a handler that jumps to its __except block abandons the fault" {
    // div ecx; the handler: mov esp, 0x2000; jmp 0x202
    var mem: [0x4000]u8 = undefined;
    var cpu = makeGuest(&mem, &.{ 0xF7, 0xF1 });
    addHandler(&cpu, 0x3000, 0x300, &.{ 0xBC, 0, 0x20, 0, 0, 0xE9, 0xF8, 0xFE, 0xFF, 0xFF });
    step(&cpu);
    try testing.expectEqual(@as(u32, 7), cpu.esi);
    try testing.expectEqual(@as(u32, 0x2000), cpu.esp);
}

test "exception: without a handler the guest ends with the code as its status" {
    for ([_]bool{ false, true }) |declines| {
        var mem: [0x4000]u8 = undefined;
        var cpu = makeGuest(&mem, &.{ 0xF7, 0xF1 });
        if (declines) addHandler(&cpu, 0x3000, 0x300, &search);
        step(&cpu);
        try testing.expect(cpu.halted);
        try testing.expectEqual(integer_divide_by_zero, cpu.eax);
        try testing.expectEqual(@as(u32, 0), cpu.esi);
    }
}

test "exception: a handler that faults itself runs out of stack" {
    var mem: [0x4000]u8 = undefined;
    var cpu = makeGuest(&mem, &.{0xCC});
    addHandler(&cpu, 0x3000, 0x300, &.{0xCC});
    step(&cpu);
    try testing.expectEqual(breakpoint, cpu.eax);
    try testing.expect(cpu.esp >= 0x1000);
}
