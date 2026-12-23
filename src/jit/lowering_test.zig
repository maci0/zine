//! Runs compiled blocks in a small evaluator for the WebAssembly subset the
//! JIT emits and compares the result with what an x86 CPU did.
const std = @import("std");
const testing = std.testing;
const wasm = @import("wasm.zig");
const JitCompiler = @import("compiler.zig").JitCompiler;
const JitCpuState = @import("host.zig").JitCpuState;
const GuestMemory = @import("../x86/memory.zig").GuestMemory;

/// Guest and Wasm addresses of the data window, and of the state struct.
const guest_base: u32 = 0x500000;
const data_base: u32 = 0x100;
const state_addr: u32 = 0x40;
const code_eip: u32 = 0x401000;

const Memory = [0x200]u8;

const Evaluator = struct {
    code: []const u8,
    memory: *Memory,
    pc: usize = 0,
    locals: [32]u32 = @splat(0),
    stack: [32]u64 = undefined,
    sp: usize = 0,
    /// Branch target and `loop` marker of each open block.
    labels: [8]struct { start: usize, loop: bool } = undefined,
    depth: usize = 0,

    fn push(self: *Evaluator, value: u64) void {
        self.stack[self.sp] = value;
        self.sp += 1;
    }

    fn pop(self: *Evaluator) u64 {
        self.sp -= 1;
        return self.stack[self.sp];
    }

    fn pop32(self: *Evaluator) u32 {
        return @truncate(self.pop());
    }

    fn leb(self: *Evaluator, comptime T: type) !T {
        var reader: std.Io.Reader = .fixed(self.code[self.pc..]);
        const value = try reader.takeLeb128(T);
        self.pc += reader.seek;
        return value;
    }

    fn nextOpcode(self: *Evaluator) !wasm.Opcode {
        defer self.pc += 1;
        return std.enums.fromInt(wasm.Opcode, self.code[self.pc]) orelse error.UnknownOpcode;
    }

    /// Skips forward past the `end` that closes `levels` open blocks.
    fn skipBlocks(self: *Evaluator, levels: usize) !void {
        var open = levels;
        while (open > 0) switch (try self.nextOpcode()) {
            .block, .loop, .if_ => {
                self.pc += 1;
                open += 1;
            },
            .end => open -= 1,
            .br, .br_if, .local_get, .local_set, .local_tee => _ = try self.leb(u32),
            .i32_const => _ = try self.leb(i32),
            .i32_load, .i32_load8_u, .i32_load16_u, .i32_store, .i32_store8, .i32_store16 => {
                _ = try self.leb(u32);
                _ = try self.leb(u32);
            },
            else => {},
        };
    }

    fn branch(self: *Evaluator, level: u32) !void {
        const target = self.labels[self.depth - 1 - level];
        if (target.loop) {
            self.pc = target.start;
            self.depth -= level;
        } else {
            try self.skipBlocks(level + 1);
            self.depth -= level + 1;
        }
    }

    fn address(self: *Evaluator, base: u32) !u32 {
        _ = try self.leb(u32); // alignment hint
        return base + try self.leb(u32);
    }

    fn run(self: *Evaluator) !void {
        while (true) switch (try self.nextOpcode()) {
            .block, .loop => |op| {
                self.pc += 1;
                self.labels[self.depth] = .{ .start = self.pc, .loop = op == .loop };
                self.depth += 1;
            },
            .if_ => {
                self.pc += 1;
                if (self.pop32() != 0) {
                    self.labels[self.depth] = .{ .start = self.pc, .loop = false };
                    self.depth += 1;
                } else try self.skipBlocks(1);
            },
            .end => {
                if (self.depth == 0) return;
                self.depth -= 1;
            },
            .br => try self.branch(try self.leb(u32)),
            .br_if => {
                const level = try self.leb(u32);
                if (self.pop32() != 0) try self.branch(level);
            },
            .drop => _ = self.pop(),
            .select => {
                const condition = self.pop32();
                const if_zero = self.pop();
                if (condition == 0) self.stack[self.sp - 1] = if_zero;
            },
            .local_get => self.push(self.locals[try self.leb(u32)]),
            .local_set => self.locals[try self.leb(u32)] = self.pop32(),
            .local_tee => self.locals[try self.leb(u32)] = @truncate(self.stack[self.sp - 1]),
            .i32_const => self.push(@as(u32, @bitCast(try self.leb(i32)))),
            inline .i32_load, .i32_load8_u, .i32_load16_u => |op| {
                const T = switch (op) {
                    .i32_load => u32,
                    .i32_load16_u => u16,
                    else => u8,
                };
                const at = try self.address(self.pop32());
                self.push(std.mem.readInt(T, self.memory[at..][0..@sizeOf(T)], .little));
            },
            inline .i32_store, .i32_store8, .i32_store16 => |op| {
                const T = switch (op) {
                    .i32_store => u32,
                    .i32_store16 => u16,
                    else => u8,
                };
                const value = self.pop32();
                const at = try self.address(self.pop32());
                std.mem.writeInt(T, self.memory[at..][0..@sizeOf(T)], @truncate(value), .little);
            },
            .i32_eqz => self.push(@intFromBool(self.pop32() == 0)),
            .i32_clz => self.push(@clz(self.pop32())),
            .i32_ctz => self.push(@ctz(self.pop32())),
            .i32_popcnt => self.push(@popCount(self.pop32())),
            .i32_wrap_i64, .i64_extend_i32_u => self.push(self.pop32()),
            .i64_extend_i32_s => self.push(@bitCast(@as(i64, @as(i32, @bitCast(self.pop32()))))),
            .i64_mul => self.push(self.pop() *% self.pop()),
            .i64_ne => self.push(@intFromBool(self.pop() != self.pop())),
            .i64_shr_u => {
                const count = self.pop();
                self.push(self.pop() >> @truncate(count));
            },
            else => |op| {
                const b = self.pop32();
                const a = self.pop32();
                const sa: i32 = @bitCast(a);
                const sb: i32 = @bitCast(b);
                const shift: u5 = @truncate(b);
                const result: u32 = switch (op) {
                    .i32_add => a +% b,
                    .i32_sub => a -% b,
                    .i32_mul => a *% b,
                    .i32_div_u => try std.math.divTrunc(u32, a, b),
                    .i32_rem_u => try std.math.rem(u32, a, b),
                    .i32_div_s => @bitCast(try std.math.divTrunc(i32, sa, sb)),
                    .i32_rem_s => @bitCast(sa - sb * try std.math.divTrunc(i32, sa, sb)),
                    .i32_and => a & b,
                    .i32_or => a | b,
                    .i32_xor => a ^ b,
                    .i32_shl => a << shift,
                    .i32_shr_u => a >> shift,
                    .i32_shr_s => @bitCast(sa >> shift),
                    .i32_rotl => std.math.rotl(u32, a, b),
                    .i32_rotr => std.math.rotr(u32, a, b),
                    .i32_eq => @intFromBool(a == b),
                    .i32_ne => @intFromBool(a != b),
                    .i32_lt_u => @intFromBool(a < b),
                    .i32_lt_s => @intFromBool(sa < sb),
                    .i32_gt_u => @intFromBool(a > b),
                    .i32_ge_u => @intFromBool(a >= b),
                    else => return error.UnknownOpcode,
                };
                self.push(result);
            },
        };
    }
};

/// Compiles `code` as one block and runs it, checking accesses against `guest`.
fn runBlock(code: []const u8, state: *JitCpuState, memory: *Memory, guest: ?*const GuestMemory) !void {
    var jit = JitCompiler.init(testing.allocator, state_addr);
    defer jit.deinit();
    jit.body.memory = guest;
    const module = try jit.compile(code_eip, code);
    defer testing.allocator.free(module);
    try testing.expectEqual(code.len, jit.block_len);

    var eval: Evaluator = .{ .code = module, .memory = memory, .pc = 8 };
    while (true) { // the code section is the last thing before the body
        const id = eval.code[eval.pc];
        eval.pc += 1;
        const size = try eval.leb(u32);
        if (id == @backingInt(wasm.SectionId.code)) break;
        eval.pc += size;
    }
    _ = try eval.leb(u32); // one body
    _ = try eval.leb(u32); // its size
    for (0..try eval.leb(u32)) |_| {
        _ = try eval.leb(u32);
        eval.pc += 1;
    }

    const state_bytes = memory[state_addr..][0..@sizeOf(JitCpuState)];
    state_bytes.* = std.mem.toBytes(state.*);
    try eval.run();
    state.* = std.mem.bytesToValue(JitCpuState, state_bytes);
}

/// EFLAGS bits.
const CF = 0x1;
const PF = 0x4;
const AF = 0x10;
const ZF = 0x40;
const SF = 0x80;
const DF = 0x400;
const OF = 0x800;
const status_flags = CF | PF | AF | ZF | SF | OF;

const Case = struct {
    name: []const u8,
    code: []const u8,
    /// EAX, ECX, EDX, EBX before and after. ESP starts at 0x500080, EBP at
    /// 0x500050, ESI at 0x500040 and EDI at 0x500060.
    in: [4]u32,
    out: [4]u32,
    flags_in: u32 = 0,
    flags_out: u32,
    /// Flags the architecture leaves undefined.
    undefined_flags: u32 = 0,
    esp: u32 = 0x500080,
    ebp: u32 = 0x500050,
    esi: u32 = 0x500040,
    edi: u32 = 0x500060,
    /// Dwords of the window that change, as offset and value. Every byte
    /// starts out as its offset times 0x1D plus 0x83.
    stores: []const [2]u32 = &.{},
};

fn initialWindow() [0x100]u8 {
    var window: [0x100]u8 = undefined;
    for (&window, 0..) |*byte, i| byte.* = @truncate(i * 0x1D + 0x83);
    return window;
}

fn initialState(in: [4]u32, flags: u32) JitCpuState {
    return .{
        .eax = in[0],
        .ecx = in[1],
        .edx = in[2],
        .ebx = in[3],
        .esp = 0x500080,
        .ebp = 0x500050,
        .esi = 0x500040,
        .edi = 0x500060,
        .eip = code_eip,
        .eflags = flags | 0x202,
        // What a finished block reports, so inputs and results compare whole.
        .status = JitCpuState.STATUS_EXIT_TO_INTERP,
        .mem_base = @as(i32, @intCast(data_base)) - @as(i32, @intCast(guest_base)),
    };
}

test "each lowering does what the instruction does on a CPU" {
    var failed: usize = 0;
    var unused: Memory = undefined;
    const window_only: GuestMemory = .{ .base = unused[data_base..], .base_addr = guest_base };
    for (cases) |case| for ([_]?*const GuestMemory{ null, &window_only }) |guest| {
        var memory: Memory = @splat(0);
        memory[data_base..].* = initialWindow();
        var state = initialState(case.in, case.flags_in);
        runBlock(case.code, &state, &memory, guest) catch |err| {
            std.debug.print("{s}: {}\n", .{ case.name, err });
            failed += 1;
            continue;
        };

        var want = initialState(case.out, case.flags_out);
        want.esp = case.esp;
        want.ebp = case.ebp;
        want.esi = case.esi;
        want.edi = case.edi;
        want.eip = code_eip + @as(u32, @intCast(case.code.len));
        var window = initialWindow();
        for (case.stores) |store| std.mem.writeInt(u32, window[store[0]..][0..4], store[1], .little);

        state.eflags &= ~case.undefined_flags;
        want.eflags &= ~case.undefined_flags;
        if (!std.meta.eql(state, want) or !std.mem.eql(u8, &window, memory[data_base..])) {
            std.debug.print("{s}:\n  want {any}\n  got  {any}\n", .{ case.name, want, state });
            failed += 1;
        }
    };
    try testing.expectEqual(@as(usize, 0), failed);
}

test "DIV and IDIV leave the forms they do not handle to the interpreter" {
    const Handed = struct { code: []const u8, in: [4]u32 };
    for ([_]Handed{
        .{ .code = &.{ 0xF7, 0xF1 }, .in = .{ 5, 0, 0, 0 } }, // DIV by zero: #DE
        .{ .code = &.{ 0xF7, 0xF1 }, .in = .{ 5, 3, 1, 0 } }, // 64-bit dividend
        .{ .code = &.{ 0xF7, 0xF9 }, .in = .{ 0x80000000, 0xFFFFFFFF, 0xFFFFFFFF, 0 } }, // quotient overflow: #DE
        .{ .code = &.{ 0xF7, 0xF9 }, .in = .{ 0xFFFFFFF9, 2, 0, 0 } }, // EDX is not EAX's sign
        .{ .code = &.{ 0xF6, 0xF1 }, .in = .{ 0x1234, 3, 0, 0 } }, // quotient over 8 bits: #DE
        .{ .code = &.{ 0x66, 0xF7, 0xF1 }, .in = .{ 5, 3, 1, 0 } },
    }) |handed| {
        var memory: Memory = @splat(0);
        // INC EBX runs first: the block stops at the division, not at its start.
        var state = initialState(handed.in, 0);
        var code: [8]u8 = undefined;
        code[0] = 0x43;
        @memcpy(code[1..][0..handed.code.len], handed.code);
        try runBlock(code[0 .. handed.code.len + 1], &state, &memory, null);
        var want = initialState(handed.in, 0);
        want.ebx += 1;
        want.eip = code_eip + 1;
        try testing.expectEqual(want, state);
    }
}

test "an access the guest memory rules may refuse is left to the interpreter" {
    var unused: Memory = undefined;
    // Image 0x500000-0x500060, writable only at 0x500020-0x500030.
    var guest: GuestMemory = .{ .base = unused[data_base..], .base_addr = guest_base, .pe_image_end = 0x500060 };
    try testing.expect(guest.addWritableSection(0x500020, 0x500030));

    const Access = struct { code: []const u8, ecx: u32, esp: u32 = 0x500080, runs: bool = false };
    for ([_]Access{
        .{ .code = &.{ 0x8B, 0x01 }, .ecx = 0 }, // MOV EAX, [ECX]: null
        .{ .code = &.{ 0x8B, 0x01 }, .ecx = 0x4FFFFF },
        .{ .code = &.{ 0x8B, 0x01 }, .ecx = 0x500000, .runs = true },
        .{ .code = &.{ 0x8B, 0x01 }, .ecx = 0x5000FC, .runs = true },
        .{ .code = &.{ 0x8B, 0x01 }, .ecx = 0x5000FD }, // last byte is outside
        .{ .code = &.{ 0x8A, 0x01 }, .ecx = 0x5000FF, .runs = true },
        .{ .code = &.{ 0x8A, 0x01 }, .ecx = 0xFFFFFFFF },
        .{ .code = &.{ 0x89, 0x01 }, .ecx = 0x500010 }, // MOV [ECX], EAX: read-only
        .{ .code = &.{ 0x89, 0x01 }, .ecx = 0x500020, .runs = true },
        .{ .code = &.{ 0x89, 0x01 }, .ecx = 0x500030 },
        .{ .code = &.{ 0x89, 0x01 }, .ecx = 0x500060, .runs = true },
        .{ .code = &.{ 0x89, 0x01 }, .ecx = 0x5000FD },
        .{ .code = &.{ 0x89, 0x01 }, .ecx = 0 },
        .{ .code = &.{ 0x01, 0x01 }, .ecx = 0x500010 }, // ADD [ECX], EAX: readable only
        .{ .code = &.{ 0xD3, 0x21 }, .ecx = 0x500011 }, // SHL [ECX], CL: inside an `if`
        .{ .code = &.{ 0x87, 0x01 }, .ecx = 0x500010 }, // XCHG [ECX], EAX
        .{ .code = &.{0x50}, .ecx = 0, .esp = 0x500060 }, // PUSH EAX
        .{ .code = &.{0x50}, .ecx = 0, .esp = 0x500064, .runs = true },
        .{ .code = &.{0x58}, .ecx = 0, .esp = 0x500100 }, // POP EAX
        .{ .code = &.{0x60}, .ecx = 0, .esp = 0x50007C }, // PUSHAD
        .{ .code = &.{0x60}, .ecx = 0, .esp = 0x500080, .runs = true },
        .{ .code = &.{0x61}, .ecx = 0, .esp = 0x5000E4 }, // POPAD
        .{ .code = &.{0x61}, .ecx = 0, .esp = 0x5000E0, .runs = true },
    }) |access| {
        var memory: Memory = @splat(0);
        memory[data_base..].* = initialWindow();
        var state = initialState(.{ 1, access.ecx, 2, 3 }, CF);
        state.esp = access.esp;
        var want = state;
        try runBlock(access.code, &state, &memory, &guest);
        if (access.runs) {
            try testing.expectEqual(code_eip + @as(u32, @intCast(access.code.len)), state.eip);
        } else {
            want.eip = code_eip;
            try testing.expectEqual(want, state);
            try testing.expectEqualSlices(u8, &initialWindow(), memory[data_base..]);
        }
    }

    // REP STOSD stops between two elements, so resuming it is exact.
    var memory: Memory = @splat(0);
    var state = initialState(.{ 7, 5, 0, 0 }, 0);
    state.edi = 0x5000F8;
    try runBlock(&.{ 0xF3, 0xAB }, &state, &memory, &guest);
    try testing.expectEqual(code_eip, state.eip);
    try testing.expectEqual(@as(u32, 3), state.ecx);
    try testing.expectEqual(@as(u32, 0x500100), state.edi);
}

test "encodings without a lowering are refused, not mistranslated" {
    for ([_][]const u8{
        &.{ 0xD1, 0xD0 }, // RCL EAX, 1
        &.{ 0xD1, 0xD8 }, // RCR EAX, 1
        &.{ 0xFE, 0xD0 }, // FE /2
        &.{ 0xFF, 0x1D, 0, 0, 0x50, 0 }, // CALL FAR [mem]
        &.{ 0xFF, 0x2D, 0, 0, 0x50, 0 }, // JMP FAR [mem]
        &.{ 0xFF, 0xF8 }, // FF /7
        &.{ 0xC7, 0xC8, 1, 0, 0, 0 }, // C7 /1
        &.{ 0x8D, 0xC1 }, // LEA EAX, ECX
        &.{ 0x66, 0x60 }, // PUSHA
        &.{ 0x66, 0x61 }, // POPA
        &.{ 0x66, 0xC9 }, // LEAVE with a 16-bit pop
        &.{ 0x64, 0xA4 }, // MOVSB from FS
        &.{ 0x67, 0x8D, 0x00 }, // LEA EAX, [BX+SI]
        &.{ 0x67, 0xAA }, // STOSB to [DI]
    }) |code| {
        var jit = JitCompiler.init(testing.allocator, state_addr);
        defer jit.deinit();
        try testing.expectError(error.UnsupportedOpcode, jit.compile(code_eip, code));
    }
}

/// Recorded by running each instruction on an x86 CPU.
const cases = [_]Case{
    .{ .name = "add al, cl: carry out of a byte", .code = &.{ 0x00, 0xC8 }, .in = .{ 0x112233FF, 0x1, 0x0, 0x0 }, .out = .{ 0x11223300, 0x1, 0x0, 0x0 }, .flags_out = CF | PF | AF | ZF },
    .{ .name = "add ax, cx: signed overflow", .code = &.{ 0x66, 0x01, 0xC8 }, .in = .{ 0x11227FFF, 0x1, 0x0, 0x0 }, .out = .{ 0x11228000, 0x1, 0x0, 0x0 }, .flags_out = PF | AF | SF | OF },
    .{ .name = "add eax, ecx: carry", .code = &.{ 0x01, 0xC8 }, .in = .{ 0xFFFFFFFF, 0x1, 0x0, 0x0 }, .out = .{ 0x0, 0x1, 0x0, 0x0 }, .flags_out = CF | PF | AF | ZF },
    .{ .name = "add [ebp], eax", .code = &.{ 0x01, 0x45, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = PF | SF, .stores = &.{.{ 0x50, 0xFBEFE3D7 }} },
    .{ .name = "adc eax, ecx: operand plus carry wraps", .code = &.{ 0x11, 0xC8 }, .in = .{ 0x5, 0xFFFFFFFF, 0x0, 0x0 }, .out = .{ 0x5, 0xFFFFFFFF, 0x0, 0x0 }, .flags_in = CF, .flags_out = CF | PF | AF },
    .{ .name = "adc al, cl", .code = &.{ 0x10, 0xC8 }, .in = .{ 0x7F, 0x80, 0x0, 0x0 }, .out = .{ 0x0, 0x80, 0x0, 0x0 }, .flags_in = CF, .flags_out = CF | PF | AF | ZF },
    .{ .name = "adc eax, imm8", .code = &.{ 0x83, 0xD0, 0xFF }, .in = .{ 0x7, 0x0, 0x0, 0x0 }, .out = .{ 0x7, 0x0, 0x0, 0x0 }, .flags_in = CF, .flags_out = CF | AF },
    .{ .name = "sbb eax, eax: spreads CF", .code = &.{ 0x19, 0xC0 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0xFFFFFFFF, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = CF, .flags_out = CF | PF | AF | SF },
    .{ .name = "sbb eax, ecx: equal operands with borrow", .code = &.{ 0x19, 0xC8 }, .in = .{ 0x7, 0x7, 0x0, 0x0 }, .out = .{ 0xFFFFFFFF, 0x7, 0x0, 0x0 }, .flags_in = CF, .flags_out = CF | PF | AF | SF },
    .{ .name = "sbb al, cl", .code = &.{ 0x18, 0xC8 }, .in = .{ 0x80, 0x1, 0x0, 0x0 }, .out = .{ 0x7E, 0x1, 0x0, 0x0 }, .flags_in = CF, .flags_out = PF | AF | OF },
    .{ .name = "sub al, cl: borrow", .code = &.{ 0x28, 0xC8 }, .in = .{ 0x11223300, 0x1, 0x0, 0x0 }, .out = .{ 0x112233FF, 0x1, 0x0, 0x0 }, .flags_out = CF | PF | AF | SF },
    .{ .name = "sub ax, imm8 sign-extended", .code = &.{ 0x66, 0x83, 0xE8, 0xFF }, .in = .{ 0x11220000, 0x0, 0x0, 0x0 }, .out = .{ 0x11220001, 0x0, 0x0, 0x0 }, .flags_out = CF | AF },
    .{ .name = "cmp eax, ecx: overflow", .code = &.{ 0x39, 0xC8 }, .in = .{ 0x80000000, 0x1, 0x0, 0x0 }, .out = .{ 0x80000000, 0x1, 0x0, 0x0 }, .flags_out = PF | AF | OF },
    .{ .name = "cmp ax, imm8 sign-extended", .code = &.{ 0x66, 0x83, 0xF8, 0xFF }, .in = .{ 0x1122FFFF, 0x0, 0x0, 0x0 }, .out = .{ 0x1122FFFF, 0x0, 0x0, 0x0 }, .flags_out = PF | ZF },
    .{ .name = "and eax, ecx", .code = &.{ 0x21, 0xC8 }, .in = .{ 0xF0, 0x3F, 0x0, 0x0 }, .out = .{ 0x30, 0x3F, 0x0, 0x0 }, .flags_in = CF | OF, .flags_out = PF, .undefined_flags = AF },
    .{ .name = "or ax, imm8 sign-extended", .code = &.{ 0x66, 0x83, 0xC8, 0xF0 }, .in = .{ 0x11220001, 0x0, 0x0, 0x0 }, .out = .{ 0x1122FFF1, 0x0, 0x0, 0x0 }, .flags_in = CF | OF, .flags_out = SF, .undefined_flags = AF },
    .{ .name = "xor eax, eax", .code = &.{ 0x31, 0xC0 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x0, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = CF | SF | OF, .flags_out = PF | ZF, .undefined_flags = AF },
    .{ .name = "inc eax: overflow, CF kept", .code = &.{0x40}, .in = .{ 0x7FFFFFFF, 0x0, 0x0, 0x0 }, .out = .{ 0x80000000, 0x0, 0x0, 0x0 }, .flags_in = CF, .flags_out = CF | PF | AF | SF | OF },
    .{ .name = "dec eax: overflow, CF kept", .code = &.{0x48}, .in = .{ 0x80000000, 0x0, 0x0, 0x0 }, .out = .{ 0x7FFFFFFF, 0x0, 0x0, 0x0 }, .flags_in = CF, .flags_out = CF | PF | AF | OF },
    .{ .name = "inc ax", .code = &.{ 0x66, 0x40 }, .in = .{ 0x1122FFFF, 0x0, 0x0, 0x0 }, .out = .{ 0x11220000, 0x0, 0x0, 0x0 }, .flags_out = PF | AF | ZF },
    .{ .name = "dec cx", .code = &.{ 0x66, 0x49 }, .in = .{ 0x0, 0x11220000, 0x0, 0x0 }, .out = .{ 0x0, 0x1122FFFF, 0x0, 0x0 }, .flags_out = PF | AF | SF },
    .{ .name = "inc bl", .code = &.{ 0xFE, 0xC3 }, .in = .{ 0x0, 0x0, 0x0, 0x112233FF }, .out = .{ 0x0, 0x0, 0x0, 0x11223300 }, .flags_out = PF | AF | ZF },
    .{ .name = "dec byte [ebp]", .code = &.{ 0xFE, 0x4D, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = SF, .stores = &.{.{ 0x50, 0xEACDB092 }} },
    .{ .name = "inc dword [ebp]", .code = &.{ 0xFF, 0x45, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = SF, .stores = &.{.{ 0x50, 0xEACDB094 }} },
    .{ .name = "dec ax (FF /1)", .code = &.{ 0x66, 0xFF, 0xC8 }, .in = .{ 0x11228000, 0x0, 0x0, 0x0 }, .out = .{ 0x11227FFF, 0x0, 0x0, 0x0 }, .flags_out = PF | AF | OF },
    .{ .name = "neg eax", .code = &.{ 0xF7, 0xD8 }, .in = .{ 0x5, 0x0, 0x0, 0x0 }, .out = .{ 0xFFFFFFFB, 0x0, 0x0, 0x0 }, .flags_out = CF | AF | SF },
    .{ .name = "neg eax: zero clears CF", .code = &.{ 0xF7, 0xD8 }, .in = .{ 0x0, 0x0, 0x0, 0x0 }, .out = .{ 0x0, 0x0, 0x0, 0x0 }, .flags_in = CF, .flags_out = PF | ZF },
    .{ .name = "neg al: overflow", .code = &.{ 0xF6, 0xD8 }, .in = .{ 0x11223380, 0x0, 0x0, 0x0 }, .out = .{ 0x11223380, 0x0, 0x0, 0x0 }, .flags_out = CF | SF | OF },
    .{ .name = "not al", .code = &.{ 0xF6, 0xD0 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x112233BB, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = CF | ZF, .flags_out = CF | ZF },
    .{ .name = "test al, imm8", .code = &.{ 0xA8, 0x80 }, .in = .{ 0x11223380, 0x0, 0x0, 0x0 }, .out = .{ 0x11223380, 0x0, 0x0, 0x0 }, .flags_in = CF, .flags_out = SF, .undefined_flags = AF },
    .{ .name = "test ax, imm16", .code = &.{ 0x66, 0xA9, 0x00, 0x80 }, .in = .{ 0x11228000, 0x0, 0x0, 0x0 }, .out = .{ 0x11228000, 0x0, 0x0, 0x0 }, .flags_in = CF, .flags_out = PF | SF, .undefined_flags = AF },
    .{ .name = "test cl, imm8", .code = &.{ 0xF6, 0xC1, 0x0F }, .in = .{ 0x0, 0xF0, 0x0, 0x0 }, .out = .{ 0x0, 0xF0, 0x0, 0x0 }, .flags_in = OF, .flags_out = PF | ZF, .undefined_flags = AF },
    .{ .name = "mul ecx: high half in EDX", .code = &.{ 0xF7, 0xE1 }, .in = .{ 0x89ABCDEF, 0x12345678, 0x55, 0x0 }, .out = .{ 0xE242D208, 0x12345678, 0x9CA39E0, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "mul ecx: high half zero", .code = &.{ 0xF7, 0xE1 }, .in = .{ 0x7, 0x6, 0x55, 0x0 }, .out = .{ 0x2A, 0x6, 0x0, 0x0 }, .flags_in = CF | OF, .flags_out = 0, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "mul cx", .code = &.{ 0x66, 0xF7, 0xE1 }, .in = .{ 0x1122FFFF, 0x3344FFFF, 0x55660000, 0x0 }, .out = .{ 0x11220001, 0x3344FFFF, 0x5566FFFE, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "mul cl", .code = &.{ 0xF6, 0xE1 }, .in = .{ 0x112233FF, 0xFF, 0x55, 0x0 }, .out = .{ 0x1122FE01, 0xFF, 0x55, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul ecx: negative product", .code = &.{ 0xF7, 0xE9 }, .in = .{ 0xFFFFFFF9, 0x6, 0x55, 0x0 }, .out = .{ 0xFFFFFFD6, 0x6, 0xFFFFFFFF, 0x0 }, .flags_in = CF | OF, .flags_out = 0, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul ecx: wide product", .code = &.{ 0xF7, 0xE9 }, .in = .{ 0x80000000, 0x80000000, 0x55, 0x0 }, .out = .{ 0x0, 0x80000000, 0x40000000, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul cx", .code = &.{ 0x66, 0xF7, 0xE9 }, .in = .{ 0x11228000, 0x2, 0x55660000, 0x0 }, .out = .{ 0x11220000, 0x2, 0x5566FFFF, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul cl", .code = &.{ 0xF6, 0xE9 }, .in = .{ 0x112233FF, 0x2, 0x0, 0x0 }, .out = .{ 0x1122FFFE, 0x2, 0x0, 0x0 }, .flags_in = CF | OF, .flags_out = 0, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul eax, ecx: overflow", .code = &.{ 0x0F, 0xAF, 0xC1 }, .in = .{ 0x10000, 0x10000, 0x0, 0x0 }, .out = .{ 0x0, 0x10000, 0x0, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul ax, cx", .code = &.{ 0x66, 0x0F, 0xAF, 0xC1 }, .in = .{ 0x11220100, 0x100, 0x0, 0x0 }, .out = .{ 0x11220000, 0x100, 0x0, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul eax, ecx, -1", .code = &.{ 0x6B, 0xC1, 0xFF }, .in = .{ 0x0, 0x5, 0x0, 0x0 }, .out = .{ 0xFFFFFFFB, 0x5, 0x0, 0x0 }, .flags_in = CF | OF, .flags_out = 0, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "imul ax, cx, imm16", .code = &.{ 0x66, 0x69, 0xC1, 0xFE, 0xFF }, .in = .{ 0x11220000, 0x7FFF, 0x0, 0x0 }, .out = .{ 0x11220002, 0x7FFF, 0x0, 0x0 }, .flags_out = CF | OF, .undefined_flags = PF | AF | ZF | SF },
    .{ .name = "div ecx", .code = &.{ 0xF7, 0xF1 }, .in = .{ 0x64, 0x7, 0x0, 0x0 }, .out = .{ 0xE, 0x7, 0x2, 0x0 }, .flags_out = 0, .undefined_flags = CF | PF | AF | ZF | SF | OF },
    .{ .name = "div cx", .code = &.{ 0x66, 0xF7, 0xF1 }, .in = .{ 0x11220064, 0x7, 0x55660000, 0x0 }, .out = .{ 0x1122000E, 0x7, 0x55660002, 0x0 }, .flags_out = 0, .undefined_flags = CF | PF | AF | ZF | SF | OF },
    .{ .name = "div cl", .code = &.{ 0xF6, 0xF1 }, .in = .{ 0x11220064, 0x7, 0x0, 0x0 }, .out = .{ 0x1122020E, 0x7, 0x0, 0x0 }, .flags_out = 0, .undefined_flags = CF | PF | AF | ZF | SF | OF },
    .{ .name = "idiv ecx: negative dividend", .code = &.{ 0xF7, 0xF9 }, .in = .{ 0xFFFFFF9C, 0x7, 0xFFFFFFFF, 0x0 }, .out = .{ 0xFFFFFFF2, 0x7, 0xFFFFFFFE, 0x0 }, .flags_out = 0, .undefined_flags = CF | PF | AF | ZF | SF | OF },
    .{ .name = "idiv cx", .code = &.{ 0x66, 0xF7, 0xF9 }, .in = .{ 0x1122FF9C, 0x7, 0x5566FFFF, 0x0 }, .out = .{ 0x1122FFF2, 0x7, 0x5566FFFE, 0x0 }, .flags_out = 0, .undefined_flags = CF | PF | AF | ZF | SF | OF },
    .{ .name = "idiv cl", .code = &.{ 0xF6, 0xF9 }, .in = .{ 0x1122FF9C, 0x7, 0x0, 0x0 }, .out = .{ 0x1122FEF2, 0x7, 0x0, 0x0 }, .flags_out = 0, .undefined_flags = CF | PF | AF | ZF | SF | OF },
    .{ .name = "cbw", .code = &.{ 0x66, 0x98 }, .in = .{ 0x11223380, 0x0, 0x0, 0x0 }, .out = .{ 0x1122FF80, 0x0, 0x0, 0x0 }, .flags_out = 0 },
    .{ .name = "cwde", .code = &.{0x98}, .in = .{ 0x11228000, 0x0, 0x0, 0x0 }, .out = .{ 0xFFFF8000, 0x0, 0x0, 0x0 }, .flags_out = 0 },
    .{ .name = "cwd", .code = &.{ 0x66, 0x99 }, .in = .{ 0x8000, 0x0, 0x55667788, 0x0 }, .out = .{ 0x8000, 0x0, 0x5566FFFF, 0x0 }, .flags_out = 0 },
    .{ .name = "cdq", .code = &.{0x99}, .in = .{ 0x80000000, 0x0, 0x1, 0x0 }, .out = .{ 0x80000000, 0x0, 0xFFFFFFFF, 0x0 }, .flags_out = 0 },
    .{ .name = "movsx eax, cl", .code = &.{ 0x0F, 0xBE, 0xC1 }, .in = .{ 0x0, 0x1180, 0x0, 0x0 }, .out = .{ 0xFFFFFF80, 0x1180, 0x0, 0x0 }, .flags_out = 0 },
    .{ .name = "movsx ax, cl", .code = &.{ 0x66, 0x0F, 0xBE, 0xC1 }, .in = .{ 0x11223344, 0x80, 0x0, 0x0 }, .out = .{ 0x1122FF80, 0x80, 0x0, 0x0 }, .flags_out = 0 },
    .{ .name = "movsx eax, cx", .code = &.{ 0x0F, 0xBF, 0xC1 }, .in = .{ 0x0, 0x8001, 0x0, 0x0 }, .out = .{ 0xFFFF8001, 0x8001, 0x0, 0x0 }, .flags_out = 0 },
    .{ .name = "movzx eax, byte [ebp]", .code = &.{ 0x0F, 0xB6, 0x45, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x93, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "xchg al, ah", .code = &.{ 0x86, 0xE0 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11224433, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "xchg [ebp], ecx", .code = &.{ 0x87, 0x4D, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0xEACDB093, 0x55667788, 0x99AABBCC }, .flags_out = 0, .stores = &.{.{ 0x50, 0x2 }} },
    .{ .name = "xchg [ecx], ecx", .code = &.{ 0x87, 0x09 }, .in = .{ 0x0, 0x500010, 0x0, 0x0 }, .out = .{ 0x0, 0xAA8D7053, 0x0, 0x0 }, .flags_out = 0, .stores = &.{.{ 0x10, 0x500010 }} },
    .{ .name = "xchg cl, [ebp]", .code = &.{ 0x86, 0x4D, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x93, 0x55667788, 0x99AABBCC }, .flags_out = 0, .stores = &.{.{ 0x50, 0xEACDB002 }} },
    .{ .name = "xchg ax, cx", .code = &.{ 0x66, 0x91 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11220002, 0x3344, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "mov ax, imm16", .code = &.{ 0x66, 0xB8, 0x34, 0x12 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11221234, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "mov ah, imm8", .code = &.{ 0xB4, 0x7F }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11227F44, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "lea ax, [ecx+edx]", .code = &.{ 0x66, 0x8D, 0x04, 0x11 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x1122778A, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "push cx", .code = &.{ 0x66, 0x51 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x50007E, .stores = &.{.{ 0x7C, 0x2AC8F }} },
    .{ .name = "push word -2", .code = &.{ 0x66, 0x6A, 0xFE }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x50007E, .stores = &.{.{ 0x7C, 0xFFFEAC8F }} },
    .{ .name = "pop cx", .code = &.{ 0x66, 0x59 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2003, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x500082 },
    .{ .name = "push esp", .code = &.{0x54}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x50007C, .stores = &.{.{ 0x7C, 0x500080 }} },
    .{ .name = "pop esp", .code = &.{0x5C}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x5A3D2003 },
    .{ .name = "push word [ebp]", .code = &.{ 0x66, 0xFF, 0x75, 0x00 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x50007E, .stores = &.{.{ 0x7C, 0xB093AC8F }} },
    .{ .name = "pushad saves the first ESP", .code = &.{0x60}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esp = 0x500060, .stores = &.{ .{ 0x60, 0x500060 }, .{ 0x64, 0x500040 }, .{ 0x68, 0x500050 }, .{ 0x6C, 0x500080 }, .{ 0x70, 0x99AABBCC }, .{ 0x74, 0x55667788 }, .{ 0x78, 0x2 }, .{ 0x7C, 0x11223344 } } },
    .{ .name = "popad", .code = &.{0x61}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x86694C2F, 0x12F5D8BB, 0x9E816447, 0x2A0DF0D3 }, .flags_out = 0, .esp = 0x5000A0, .ebp = 0x422508EB, .esi = 0xCEB19477, .edi = 0x5A3D2003 },
    .{ .name = "pushfd includes PF and AF", .code = &.{0x9C}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = CF | PF | AF | ZF | SF, .flags_out = CF | PF | AF | ZF | SF, .esp = 0x50007C, .stores = &.{.{ 0x7C, 0x2D7 }} },
    .{ .name = "popfd", .code = &.{ 0x31, 0xC0, 0x50, 0x9D }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x0, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = CF | PF | AF | ZF | SF | DF | OF, .flags_out = 0, .stores = &.{.{ 0x7C, 0x0 }} },
    .{ .name = "setp al", .code = &.{ 0x0F, 0x9A, 0xC0 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223301, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = PF, .flags_out = PF },
    .{ .name = "parity of the low byte only", .code = &.{ 0x01, 0xC8, 0x0F, 0x9A, 0xC1 }, .in = .{ 0x10000, 0x3, 0x0, 0x0 }, .out = .{ 0x10003, 0x1, 0x0, 0x0 }, .flags_out = PF },
    .{ .name = "cmovne ax, cx", .code = &.{ 0x66, 0x0F, 0x45, 0xC1 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11220002, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0 },
    .{ .name = "bsf eax, ecx: zero source", .code = &.{ 0x0F, 0xBC, 0xC1 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x1, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .undefined_flags = CF | PF | AF | SF | OF },
    .{ .name = "bsf eax, ecx", .code = &.{ 0x0F, 0xBC, 0xC1 }, .in = .{ 0x0, 0x100, 0x0, 0x0 }, .out = .{ 0x8, 0x100, 0x0, 0x0 }, .flags_in = ZF, .flags_out = 0, .undefined_flags = CF | PF | AF | SF | OF },
    .{ .name = "bsr ax, cx", .code = &.{ 0x66, 0x0F, 0xBD, 0xC1 }, .in = .{ 0x11220000, 0x11220100, 0x0, 0x0 }, .out = .{ 0x11220008, 0x11220100, 0x0, 0x0 }, .flags_in = ZF, .flags_out = 0, .undefined_flags = CF | PF | AF | SF | OF },
    .{ .name = "shl eax, 1: CF and OF", .code = &.{ 0xD1, 0xE0 }, .in = .{ 0xC0000000, 0x0, 0x0, 0x0 }, .out = .{ 0x80000000, 0x0, 0x0, 0x0 }, .flags_out = CF | PF | SF, .undefined_flags = AF },
    .{ .name = "shl al, cl", .code = &.{ 0xD2, 0xE0 }, .in = .{ 0x11223381, 0x1, 0x0, 0x0 }, .out = .{ 0x11223302, 0x1, 0x0, 0x0 }, .flags_out = CF | OF, .undefined_flags = AF },
    .{ .name = "shl ax, 9", .code = &.{ 0x66, 0xC1, 0xE0, 0x09 }, .in = .{ 0x11220080, 0x0, 0x0, 0x0 }, .out = .{ 0x11220000, 0x0, 0x0, 0x0 }, .flags_out = CF | PF | ZF, .undefined_flags = AF | OF },
    .{ .name = "shl (/6)", .code = &.{ 0xD1, 0xF0 }, .in = .{ 0x40000001, 0x0, 0x0, 0x0 }, .out = .{ 0x80000002, 0x0, 0x0, 0x0 }, .flags_out = SF | OF, .undefined_flags = AF },
    .{ .name = "shr eax, 1", .code = &.{ 0xD1, 0xE8 }, .in = .{ 0x80000001, 0x0, 0x0, 0x0 }, .out = .{ 0x40000000, 0x0, 0x0, 0x0 }, .flags_out = CF | PF | OF, .undefined_flags = AF },
    .{ .name = "shr al, 4", .code = &.{ 0xC0, 0xE8, 0x04 }, .in = .{ 0xFFFF8F, 0x0, 0x0, 0x0 }, .out = .{ 0xFFFF08, 0x0, 0x0, 0x0 }, .flags_out = CF, .undefined_flags = AF | OF },
    .{ .name = "sar al, 1", .code = &.{ 0xD0, 0xF8 }, .in = .{ 0x11223381, 0x0, 0x0, 0x0 }, .out = .{ 0x112233C0, 0x0, 0x0, 0x0 }, .flags_out = CF | PF | SF, .undefined_flags = AF },
    .{ .name = "sar ax, cl", .code = &.{ 0x66, 0xD3, 0xF8 }, .in = .{ 0x11228000, 0x14, 0x0, 0x0 }, .out = .{ 0x1122FFFF, 0x14, 0x0, 0x0 }, .flags_out = PF | SF, .undefined_flags = CF | AF | OF },
    .{ .name = "sar eax, 31", .code = &.{ 0xC1, 0xF8, 0x1F }, .in = .{ 0xC0000000, 0x0, 0x0, 0x0 }, .out = .{ 0xFFFFFFFF, 0x0, 0x0, 0x0 }, .flags_out = CF | PF | SF, .undefined_flags = AF | OF },
    .{ .name = "shl eax, cl: count 32 changes nothing", .code = &.{ 0xD3, 0xE0 }, .in = .{ 0x5, 0x20, 0x0, 0x0 }, .out = .{ 0x5, 0x20, 0x0, 0x0 }, .flags_in = CF | PF | ZF | OF, .flags_out = CF | PF | ZF | OF },
    .{ .name = "shr eax, 0 changes nothing", .code = &.{ 0xC1, 0xE8, 0x00 }, .in = .{ 0x5, 0x0, 0x0, 0x0 }, .out = .{ 0x5, 0x0, 0x0, 0x0 }, .flags_in = CF | PF | ZF | OF, .flags_out = CF | PF | ZF | OF },
    .{ .name = "rol al, 1", .code = &.{ 0xD0, 0xC0 }, .in = .{ 0x11223381, 0x0, 0x0, 0x0 }, .out = .{ 0x11223303, 0x0, 0x0, 0x0 }, .flags_in = PF | AF | ZF | SF, .flags_out = CF | PF | AF | ZF | SF | OF },
    .{ .name = "rol al, 9", .code = &.{ 0xC0, 0xC0, 0x09 }, .in = .{ 0x11223381, 0x0, 0x0, 0x0 }, .out = .{ 0x11223303, 0x0, 0x0, 0x0 }, .flags_in = ZF, .flags_out = CF | ZF, .undefined_flags = OF },
    .{ .name = "rol al, 8 sets CF from bit 0", .code = &.{ 0xC0, 0xC0, 0x08 }, .in = .{ 0x11223301, 0x0, 0x0, 0x0 }, .out = .{ 0x11223301, 0x0, 0x0, 0x0 }, .flags_out = CF, .undefined_flags = OF },
    .{ .name = "ror ax, 1", .code = &.{ 0x66, 0xD1, 0xC8 }, .in = .{ 0x11220001, 0x0, 0x0, 0x0 }, .out = .{ 0x11228000, 0x0, 0x0, 0x0 }, .flags_out = CF | OF },
    .{ .name = "ror al, cl", .code = &.{ 0xD2, 0xC8 }, .in = .{ 0x11223301, 0x4, 0x0, 0x0 }, .out = .{ 0x11223310, 0x4, 0x0, 0x0 }, .flags_in = SF, .flags_out = SF, .undefined_flags = OF },
    .{ .name = "rol eax, cl", .code = &.{ 0xD3, 0xC0 }, .in = .{ 0x80000001, 0x4, 0x0, 0x0 }, .out = .{ 0x18, 0x4, 0x0, 0x0 }, .flags_out = 0, .undefined_flags = OF },
    .{ .name = "ror eax, 1", .code = &.{ 0xD1, 0xC8 }, .in = .{ 0x1, 0x0, 0x0, 0x0 }, .out = .{ 0x80000000, 0x0, 0x0, 0x0 }, .flags_in = PF, .flags_out = CF | PF | OF },
    .{ .name = "movsb", .code = &.{0xA4}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esi = 0x500041, .edi = 0x500061, .stores = &.{.{ 0x60, 0xBA9D80C3 }} },
    .{ .name = "movsw", .code = &.{ 0x66, 0xA5 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esi = 0x500042, .edi = 0x500062, .stores = &.{.{ 0x60, 0xBA9DE0C3 }} },
    .{ .name = "rep movsd", .code = &.{ 0xF3, 0xA5 }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x0, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esi = 0x500048, .edi = 0x500068, .stores = &.{ .{ 0x60, 0x1AFDE0C3 }, .{ 0x64, 0x8E715437 } } },
    .{ .name = "movsd backwards", .code = &.{0xA5}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_in = DF, .flags_out = DF, .esi = 0x50003C, .edi = 0x50005C, .stores = &.{.{ 0x60, 0x1AFDE0C3 }} },
    .{ .name = "stosb", .code = &.{0xAA}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .edi = 0x500061, .stores = &.{.{ 0x60, 0xBA9D8044 }} },
    .{ .name = "stosw", .code = &.{ 0x66, 0xAB }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .edi = 0x500062, .stores = &.{.{ 0x60, 0xBA9D3344 }} },
    .{ .name = "rep stosd", .code = &.{ 0xF3, 0xAB }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x0, 0x55667788, 0x99AABBCC }, .flags_out = 0, .edi = 0x500068, .stores = &.{ .{ 0x60, 0x11223344 }, .{ 0x64, 0x11223344 } } },
    .{ .name = "repne stosb repeats regardless of ZF", .code = &.{ 0xF2, 0xAA }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x0, 0x55667788, 0x99AABBCC }, .flags_in = ZF, .flags_out = ZF, .edi = 0x500062, .stores = &.{.{ 0x60, 0xBA9D4444 }} },
    .{ .name = "lodsb", .code = &.{0xAC}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x112233C3, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esi = 0x500041 },
    .{ .name = "lodsw", .code = &.{ 0x66, 0xAD }, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x1122E0C3, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = 0, .esi = 0x500042 },
    .{ .name = "scasb compares AL only", .code = &.{0xAE}, .in = .{ 0x11223363, 0x0, 0x0, 0x0 }, .out = .{ 0x11223363, 0x0, 0x0, 0x0 }, .flags_out = PF | ZF, .edi = 0x500061 },
    .{ .name = "repne scasb stops on a match", .code = &.{ 0xF2, 0xAE }, .in = .{ 0x11223380, 0x9, 0x0, 0x0 }, .out = .{ 0x11223380, 0x7, 0x0, 0x0 }, .flags_out = PF | ZF, .edi = 0x500062 },
    .{ .name = "scasw", .code = &.{ 0x66, 0xAF }, .in = .{ 0x1122FFFF, 0x0, 0x0, 0x0 }, .out = .{ 0x1122FFFF, 0x0, 0x0, 0x0 }, .flags_out = PF, .edi = 0x500062 },
    .{ .name = "cmpsb", .code = &.{0xA6}, .in = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .out = .{ 0x11223344, 0x2, 0x55667788, 0x99AABBCC }, .flags_out = PF | OF, .esi = 0x500041, .edi = 0x500061 },
    .{ .name = "repe cmpsd stops on a mismatch", .code = &.{ 0xF3, 0xA7 }, .in = .{ 0x0, 0x5, 0x0, 0x0 }, .out = .{ 0x0, 0x4, 0x0, 0x0 }, .flags_out = CF | PF, .esi = 0x500044, .edi = 0x500064 },
    .{ .name = "rep movsb with ECX 0", .code = &.{ 0xF3, 0xA4 }, .in = .{ 0x1, 0x0, 0x0, 0x0 }, .out = .{ 0x1, 0x0, 0x0, 0x0 }, .flags_in = CF | ZF, .flags_out = CF | ZF },
};
