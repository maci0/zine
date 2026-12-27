//! JIT instruction translation helpers.
//! Factored out of compiler.zig to keep individual files manageable.

const std = @import("std");
const wasm = @import("wasm.zig");
const emitter = @import("emitter.zig");
const decoder = @import("../x86/decoder.zig");
const cpu_mod = @import("../x86/cpu.zig");

const Body = emitter.Buffer;
pub const OpSize = cpu_mod.OpSize;

/// Carry Flag (CF) local variable index.
pub const LOCAL_CF: u32 = 8;
/// Zero Flag (ZF) local variable index.
pub const LOCAL_ZF: u32 = 9;
/// Sign Flag (SF) local variable index.
pub const LOCAL_SF: u32 = 10;
/// Overflow Flag (OF) local variable index.
pub const LOCAL_OF: u32 = 11;
/// Scratch local variable index.
pub const LOCAL_SCRATCH: u32 = 12;
/// Direction Flag (DF) local variable index.
pub const LOCAL_DF: u32 = 13;
/// Parity Flag (PF) local variable index.
pub const LOCAL_PF: u32 = 14;
/// Memory base local variable index.
pub const LOCAL_MEM_BASE: u32 = 15;
/// FS segment base local variable index.
pub const LOCAL_FS_BASE: u32 = 16;
/// Scratch local 2 (ALU operand A for CF/OF computation).
pub const LOCAL_SCRATCH2: u32 = 17;
/// Scratch local 3 (ALU operand B for CF/OF computation).
pub const LOCAL_SCRATCH3: u32 = 18;
/// Auxiliary Carry Flag (AF) local variable index. Only bit 4 counts, the
/// flag's own EFLAGS position; the other bits are whatever `A ^ B ^ result` left.
pub const LOCAL_AF: u32 = 19;
/// Guest address of the access being checked.
pub const LOCAL_ADDR: u32 = 20;
/// Guest EIP the block stops at.
pub const LOCAL_EIP: u32 = 21;
/// Total number of local variables.
pub const LOCAL_COUNT: u32 = 22;

/// EAX register index.
pub const REG_EAX: u32 = 0;
/// ECX register index.
pub const REG_ECX: u32 = 1;
/// EDX register index.
pub const REG_EDX: u32 = 2;
/// ESP register index.
pub const REG_ESP: u32 = 4;
/// EBP register index.
pub const REG_EBP: u32 = 5;
/// ESI register index.
pub const REG_ESI: u32 = 6;
/// EDI register index.
pub const REG_EDI: u32 = 7;

/// Emit code to push the effective address of a memory operand onto the Wasm stack.
pub fn emitEffectiveAddress(body: *Body, insn: *const decoder.Instruction, idx: u1) !void {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    if (kind != .mem) return body.i32Const(0);

    var has_value = false;
    if (insn.mem_base != 0xF) {
        try body.localGet(@as(u3, @truncate(insn.mem_base)));
        has_value = true;
    }
    if (insn.mem_index != 0xF) {
        try body.localGet(@as(u3, @truncate(insn.mem_index)));
        if (insn.mem_scale > 0) try body.opConst(.i32_mul, @as(i32, 1) << insn.mem_scale);
        if (has_value) try body.appendOpcode(.i32_add);
        has_value = true;
    }
    if (insn.mem_disp != 0 or !has_value) {
        try body.i32Const(insn.mem_disp);
        if (has_value) try body.appendOpcode(.i32_add);
    }
}

const Access = enum { read, write };

/// Push the WASM linear memory address of a memory operand.
fn emitHostAddress(body: *Body, insn: *const decoder.Instruction, idx: u1, access: Access) !void {
    try emitEffectiveAddress(body, insn, idx);
    // FS-relative operand: add guest FS base (TEB) to the address.
    // Other segments are flat (base 0) in this emulator.
    if (insn.mem_seg == .fs) {
        try body.localGet(LOCAL_FS_BASE);
        try body.appendOpcode(.i32_add);
    }
    try emitTranslateAddress(body, insn.op_size, access);
}

/// Check the guest VA on the Wasm stack, then translate it to a WASM linear
/// memory address.
fn emitTranslateAddress(body: *Body, op_size: OpSize, access: Access) !void {
    try emitCheckAddress(body, op_size, access);
    try body.localGet(LOCAL_MEM_BASE);
    try body.appendOpcode(.i32_add);
}

/// Stop the block at the current instruction and let the interpreter execute it.
/// The instruction must not have changed any of its own inputs yet.
pub fn emitLeave(body: *Body) !void {
    try body.i32Const(@bitCast(body.eip));
    try body.localSet(LOCAL_EIP);
    try body.appendOpcode(.br);
    try body.appendUleb128(body.depth - 1); // the block around all instructions
}

/// Leave the block unless `op_size` bytes at the guest VA on the Wasm stack are
/// in bounds and, for a write, plainly writable. The interpreter then applies
/// the exact rules of `GuestMemory`. The address stays on the stack.
pub fn emitCheckAddress(body: *Body, op_size: OpSize, access: Access) !void {
    const memory = body.memory orelse return;
    const base = memory.base_addr;
    // A write checks `[writableTailStart(), last]` in one compare (covering
    // trailing `.data`/`.bss`, stack, and heap), plus only any disjoint
    // writable PE sections below that tail.
    const above_image = access == .write and memory.pe_image_end != 0;
    const start = if (above_image) @max(base, memory.writableTailStart()) else base;
    const last = base +% @as(u32, @intCast(memory.base.len)) -% op_size.bits() / 8;
    try body.localTee(LOCAL_ADDR);
    try body.opConst(.i32_sub, @bitCast(start));
    try body.opConst(.i32_gt_u, @bitCast(last -% start));
    // More sections than a linker emits writable are left to the interpreter.
    if (above_image) for (memory.writable_sections[0..@min(memory.writable_section_count, 4)]) |section| {
        if (section[0] >= start) continue;
        try body.localGet(LOCAL_ADDR);
        try body.opConst(.i32_sub, @bitCast(section[0]));
        try body.opConst(.i32_ge_u, @bitCast(section[1] - section[0]));
        try body.appendOpcode(.i32_and);
    };
    try body.open(.if_);
    try emitLeave(body);
    try body.appendOpcode(.end);
    try body.localGet(LOCAL_ADDR);
}

/// Load `op_size` bytes from the linear address on the Wasm stack, zero-extended.
fn emitLoad(body: *Body, op_size: OpSize) !void {
    switch (op_size) {
        .byte => try body.memOp(.i32_load8_u, 0, 0),
        .word => try body.memOp(.i32_load16_u, 1, 0),
        .dword => try body.memOp(.i32_load, 2, 0),
    }
}

/// Store the low `op_size` bytes of the value on the Wasm stack to the linear
/// address below it.
pub fn emitStore(body: *Body, op_size: OpSize) !void {
    switch (op_size) {
        .byte => try body.memOp(.i32_store8, 0, 0),
        .word => try body.memOp(.i32_store16, 1, 0),
        .dword => try body.memOp(.i32_store, 2, 0),
    }
}

/// Push the WASM linear memory address of the guest VA held in `reg_local`.
pub fn emitAddressAtReg(body: *Body, reg_local: u32, op_size: OpSize, access: Access) !void {
    try body.localGet(reg_local);
    try emitTranslateAddress(body, op_size, access);
}

/// Load `op_size` bytes from the guest VA held in `reg_local`.
pub fn emitLoadAtReg(body: *Body, reg_local: u32, op_size: OpSize) !void {
    try emitAddressAtReg(body, reg_local, op_size, .read);
    try emitLoad(body, op_size);
}

/// Masks the value on top of the Wasm stack down to the operand size, so a
/// byte or word operand never sees the 32 bits above it (`or al, al` looks at
/// AL alone). A dword operand already holds the full 32 bits.
pub fn emitTruncateToSize(body: *Body, op_size: OpSize) !void {
    switch (op_size) {
        .byte => try body.opConst(.i32_and, 0xFF),
        .word => try body.opConst(.i32_and, 0xFFFF),
        .dword => {},
    }
}

/// Load an operand onto the Wasm stack, zero-extended from `insn.op_size`, which
/// for MOVZX/MOVSX is the source width. Byte/word register operands read only the
/// low 8/16 bits (e.g. `cmp al, [mem]` must not see the full EAX).
pub fn emitLoadOperand(body: *Body, insn: *const decoder.Instruction, idx: u1) !void {
    const size = insn.op_size;
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    switch (kind) {
        .reg => {
            if (size == .byte and reg >= 4) {
                // AH/CH/DH/BH: byte at offset 8 of the base register local
                try body.localGet(reg - 4);
                try body.opConst(.i32_shr_u, 8);
            } else {
                try body.localGet(reg);
            }
            try emitTruncateToSize(body, size);
        },
        .mem => {
            try emitHostAddress(body, insn, idx, .read);
            try emitLoad(body, size);
        },
        .imm => try body.i32Const(@bitCast(insn.imm & size.mask())),
        // The bytes ended before the operand, or the form has none.
        .rel, .none => return error.UnsupportedOpcode,
    }
}

/// Merge the value on the Wasm stack into the bits of `reg_local` selected by
/// `mask`, keeping the other bits. The value must have no bits outside `mask`.
fn emitMergeInto(body: *Body, reg_local: u32, mask: u32) !void {
    try body.localGet(reg_local);
    try body.opConst(.i32_and, @bitCast(~mask));
    try body.appendOpcode(.i32_or);
    try body.localSet(reg_local);
}

/// Store the Wasm stack value to the low `op_size` bytes of `reg_local`. x86
/// byte/word register writes preserve the untouched upper bits (`mov al, x`
/// leaves AH and upper EAX intact).
pub fn emitStoreRegLow(body: *Body, reg_local: u32, op_size: OpSize) !void {
    try emitTruncateToSize(body, op_size);
    switch (op_size) {
        .byte => try emitMergeInto(body, reg_local, 0xFF),
        .word => try emitMergeInto(body, reg_local, 0xFFFF),
        .dword => try body.localSet(reg_local),
    }
}

/// Store the stack value to a full-register destination (the ModR/M `reg`
/// field, held in `reg_local`) at the destination width: a 66-prefixed form
/// merges only the low 16 bits and preserves the upper half.
pub fn emitStoreRegDest(body: *Body, insn: *const decoder.Instruction, reg_local: u32) !void {
    try emitStoreRegLow(body, reg_local, if (insn.operand_size_override) .word else .dword);
}

/// Store value from Wasm stack to operand destination.
pub fn emitStoreOperand(body: *Body, insn: *const decoder.Instruction, idx: u1) !void {
    const kind = if (idx == 0) insn.op0_kind else insn.op1_kind;
    const reg = if (idx == 0) insn.op0_reg else insn.op1_reg;
    switch (kind) {
        .reg => {
            if (insn.op_size == .byte and reg >= 4) {
                // AH/CH/DH/BH: replace byte at offset 8 of base reg
                try emitTruncateToSize(body, .byte);
                try body.opConst(.i32_shl, 8);
                try emitMergeInto(body, reg - 4, 0xFF00);
            } else {
                try emitStoreRegLow(body, reg, insn.op_size);
            }
        },
        .mem => {
            // Value is on stack. We need address below it.
            // Save value to scratch, push addr + mem_base, push value back, store.
            try body.localSet(LOCAL_SCRATCH);
            try emitHostAddress(body, insn, idx, .write);
            try body.localGet(LOCAL_SCRATCH);
            try emitStore(body, insn.op_size);
        },
        else => return error.UnsupportedOpcode,
    }
}

/// Emit ZF, SF and PF computation from the value currently on the Wasm stack.
/// Consumes the value (drops it after computing flags).
/// The value is truncated to `op_size` here (byte/word masked with
/// `and 0xFF` / `and 0xFFFF`) so ZF/SF reflect the truncated result: `cmp bl,
/// imm` sets SF from bit 7, not from the zero-extended 32-bit value (`0xAD` is
/// +173 as u32 but bit 7 set => SF=1).
pub fn emitUpdateZfSf(body: *Body, op_size: OpSize) !void {
    // tee to scratch for reuse
    try body.localTee(LOCAL_SCRATCH);
    // Truncate to the operand size (dword is already full 32-bit).
    try emitTruncateToSize(body, op_size);
    // Store the truncated result back so SF reads the masked value.
    try body.localSet(LOCAL_SCRATCH);
    // ZF = (result == 0)
    try body.localGet(LOCAL_SCRATCH);
    try body.appendOpcode(.i32_eqz);
    try body.localSet(LOCAL_ZF);
    // SF = sign bit of the truncated result
    try body.localGet(LOCAL_SCRATCH);
    switch (op_size) {
        .byte => try body.opConst(.i32_gt_u, 0x7F),
        .word => try body.opConst(.i32_gt_u, 0x7FFF),
        .dword => try body.opConst(.i32_lt_s, 0),
    }
    try body.localSet(LOCAL_SF);
    // PF = even number of set bits in the low byte
    try body.localGet(LOCAL_SCRATCH);
    try body.opConst(.i32_and, 0xFF);
    try body.appendOpcode(.i32_popcnt);
    try body.opConst(.i32_and, 1);
    try body.appendOpcode(.i32_eqz);
    try body.localSet(LOCAL_PF);
}

/// Emit CF=0, OF=0 (for logic ops like AND, OR, XOR, TEST).
pub fn emitClearCfOf(body: *Body) !void {
    try body.i32Const(0);
    try body.localSet(LOCAL_CF);
    try body.i32Const(0);
    try body.localSet(LOCAL_OF);
}

/// Emit the sign bit (0 or 1) of a local, masked to the operand size.
fn emitSignOfLocal(body: *Body, op_size: OpSize, local: u32) !void {
    try body.localGet(local);
    try emitTruncateToSize(body, op_size);
    try body.opConst(.i32_shr_u, switch (op_size) {
        .byte => 7,
        .word => 15,
        .dword => 31,
    });
    try body.opConst(.i32_and, 1);
}

/// Emit AF and OF = `signs_cmp`(signA, signB) && (signR != signA), for operand
/// A in LOCAL_SCRATCH2, operand B in LOCAL_SCRATCH3 and the result in
/// LOCAL_SCRATCH. An add overflows on equal operand signs (`.i32_eq`), a
/// subtract on different ones (`.i32_ne`).
pub fn emitOverflow(body: *Body, op_size: OpSize, signs_cmp: wasm.Opcode) !void {
    try emitSignOfLocal(body, op_size, LOCAL_SCRATCH2);
    try emitSignOfLocal(body, op_size, LOCAL_SCRATCH3);
    try body.appendOpcode(signs_cmp);
    try emitSignOfLocal(body, op_size, LOCAL_SCRATCH);
    try emitSignOfLocal(body, op_size, LOCAL_SCRATCH2);
    try body.appendOpcode(.i32_ne);
    try body.appendOpcode(.i32_and);
    try body.localSet(LOCAL_OF);
    // A carry into bit 4 shows as a bit that differs from A ^ B there.
    try body.localGet(LOCAL_SCRATCH2);
    try body.localGet(LOCAL_SCRATCH3);
    try body.appendOpcode(.i32_xor);
    try body.localGet(LOCAL_SCRATCH);
    try body.appendOpcode(.i32_xor);
    try body.localSet(LOCAL_AF);
}

/// Emit CF = `lhs` < `rhs` (unsigned), or with `carry_in` also when they are
/// equal and the incoming CF is set. The locals hold zero-extended operands.
fn emitCarry(body: *Body, lhs: u32, rhs: u32, carry_in: bool) !void {
    try body.localGet(lhs);
    try body.localGet(rhs);
    try body.appendOpcode(.i32_lt_u);
    if (carry_in) {
        try body.localGet(lhs);
        try body.localGet(rhs);
        try body.appendOpcode(.i32_eq);
        try body.localGet(LOCAL_CF);
        try body.appendOpcode(.i32_and);
        try body.appendOpcode(.i32_or);
    }
    try body.localSet(LOCAL_CF);
}

/// Emit CF, OF and AF for ADD, or for ADC with `carry_in`.
/// Operand A in LOCAL_SCRATCH2, operand B in LOCAL_SCRATCH3; result in LOCAL_SCRATCH.
pub fn emitAddFlags(body: *Body, op_size: OpSize, carry_in: bool) !void {
    // The sum wrapped if it ended up below an operand.
    try emitCarry(body, LOCAL_SCRATCH, LOCAL_SCRATCH2, carry_in);
    try emitOverflow(body, op_size, .i32_eq);
}

/// Emit CF, OF and AF for SUB, CMP and NEG, or for SBB with `carry_in`.
/// Operand A in LOCAL_SCRATCH2, operand B in LOCAL_SCRATCH3; result in LOCAL_SCRATCH.
pub fn emitSubFlags(body: *Body, op_size: OpSize, carry_in: bool) !void {
    try emitCarry(body, LOCAL_SCRATCH2, LOCAL_SCRATCH3, carry_in);
    try emitOverflow(body, op_size, .i32_ne);
}

/// Emit a Jcc condition check. Pushes 0 or 1 onto the Wasm stack.
pub fn emitConditionCode(body: *Body, cc: u4) !void {
    switch (cc) {
        // One flag, inverted when the low bit is set.
        0x0...0x5, 0x8...0xB => {
            try body.localGet(switch (cc) {
                0x0, 0x1 => LOCAL_OF, // JO, JNO
                0x2, 0x3 => LOCAL_CF, // JB, JNB
                0x4, 0x5 => LOCAL_ZF, // JZ, JNZ
                0x8, 0x9 => LOCAL_SF, // JS, JNS
                else => LOCAL_PF, // JP, JNP
            });
            if (cc & 1 != 0) try body.appendOpcode(.i32_eqz);
        },
        0x6 => { // JBE: CF=1 OR ZF=1
            try body.localGet(LOCAL_CF);
            try body.localGet(LOCAL_ZF);
            try body.appendOpcode(.i32_or);
        },
        0x7 => { // JA: CF=0 AND ZF=0
            try body.localGet(LOCAL_CF);
            try body.appendOpcode(.i32_eqz);
            try body.localGet(LOCAL_ZF);
            try body.appendOpcode(.i32_eqz);
            try body.appendOpcode(.i32_and);
        },
        0xC => { // JL: SF!=OF
            try body.localGet(LOCAL_SF);
            try body.localGet(LOCAL_OF);
            try body.appendOpcode(.i32_ne);
        },
        0xD => { // JGE: SF==OF
            try body.localGet(LOCAL_SF);
            try body.localGet(LOCAL_OF);
            try body.appendOpcode(.i32_eq);
        },
        0xE => { // JLE: ZF=1 OR SF!=OF
            try body.localGet(LOCAL_ZF);
            try body.localGet(LOCAL_SF);
            try body.localGet(LOCAL_OF);
            try body.appendOpcode(.i32_ne);
            try body.appendOpcode(.i32_or);
        },
        0xF => { // JG: ZF=0 AND SF==OF
            try body.localGet(LOCAL_ZF);
            try body.appendOpcode(.i32_eqz);
            try body.localGet(LOCAL_SF);
            try body.localGet(LOCAL_OF);
            try body.appendOpcode(.i32_eq);
            try body.appendOpcode(.i32_and);
        },
    }
}

/// Get the Wasm ALU opcode for an x86 ALU group.
pub fn aluGroupToWasmOp(group: u3) wasm.Opcode {
    return switch (group) {
        0 => .i32_add, // ADD
        1 => .i32_or, // OR
        2 => .i32_add, // ADC (add, carry handled separately)
        3 => .i32_sub, // SBB (sub, carry handled separately)
        4 => .i32_and, // AND
        5 => .i32_sub, // SUB
        6 => .i32_xor, // XOR
        7 => .i32_sub, // CMP (sub, don't store)
    };
}

/// Check the stack slot at ESP + `offset` before an instruction moves ESP.
pub fn emitCheckStack(body: *Body, offset: i32, op_size: OpSize, access: Access) !void {
    if (body.memory == null) return;
    try body.localGet(REG_ESP);
    try body.opConst(.i32_add, offset);
    try emitCheckAddress(body, op_size, access);
    try body.appendOpcode(.drop);
}

/// Emit PUSH: move ESP down by the operand size (.word or .dword) and store the
/// value on the Wasm stack at the new top. The JIT never corrects the stack
/// half-pointer the way real 66-prefixed pushes do in 32-bit mode.
pub fn emitPush(body: *Body, op_size: OpSize) !void {
    try body.localSet(LOCAL_SCRATCH);
    try emitCheckStack(body, -@as(i32, op_size.bits() / 8), op_size, .write);
    try body.localGet(REG_ESP);
    try body.opConst(.i32_sub, op_size.bits() / 8);
    try body.localTee(REG_ESP);
    try body.localGet(LOCAL_MEM_BASE);
    try body.appendOpcode(.i32_add);
    try body.localGet(LOCAL_SCRATCH);
    try emitStore(body, op_size);
}

/// Emit POP: load the operand size (.word or .dword) from the stack top, then
/// move ESP past it. Result on Wasm stack.
pub fn emitPop(body: *Body, op_size: OpSize) !void {
    try emitLoadAtReg(body, REG_ESP, op_size);
    try body.localGet(REG_ESP);
    try body.opConst(.i32_add, op_size.bits() / 8);
    try body.localSet(REG_ESP);
}

// --- tests ---
//
// These assert the exact instruction stream each helper emits. A substring
// search over a function body also matches immediates and local indices, so it
// cannot tell `i32_sub` the operation from the same byte (0x6B) in a
// displacement.

const Token = struct {
    op: u8,
    /// Local index following a `local.get`/`local.set`/`local.tee` opcode.
    arg: ?u8 = null,
};

fn token(op: wasm.Opcode) Token {
    return .{ .op = @backingInt(op) };
}

fn localToken(op: wasm.Opcode, index: u32) Token {
    return .{ .op = @backingInt(op), .arg = @intCast(index) };
}

/// Split an emitted body into one token per opcode, dropping the immediates of
/// `i32.const` and the local index of the local.* opcodes so a constant or a
/// local number cannot be mistaken for an operation.
fn decodeTokens(bytes: []const u8, out: *std.ArrayList(Token)) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        const op = bytes[i];
        i += 1;
        if (op == @backingInt(wasm.Opcode.i32_const)) {
            // Skip the ILEB128 immediate: a byte whose bit 6 is set is the
            // last one, because bit 6 is the sign bit.
            while (true) {
                if (i >= bytes.len) return error.TestUnexpectedResult;
                const byte = bytes[i];
                i += 1;
                if (byte & 0x80 == 0 or byte & 0x40 != 0) break;
            }
            try out.append(std.testing.allocator, .{ .op = op });
        } else if (op == @backingInt(wasm.Opcode.i32_load) or
            op == @backingInt(wasm.Opcode.i32_store) or
            op == @backingInt(wasm.Opcode.i32_load8_u) or
            op == @backingInt(wasm.Opcode.i32_load16_u))
        {
            // Skip the two ULEB128 alignment and offset immediates.
            if (i + 1 >= bytes.len) return error.TestUnexpectedResult;
            if (bytes[i] > 0x7F or bytes[i + 1] > 0x7F) return error.TestUnexpectedResult;
            i += 2;
            try out.append(std.testing.allocator, .{ .op = op });
        } else if (op == @backingInt(wasm.Opcode.local_get) or
            op == @backingInt(wasm.Opcode.local_set) or
            op == @backingInt(wasm.Opcode.local_tee))
        {
            if (i >= bytes.len or bytes[i] > 0x7F) return error.TestUnexpectedResult;
            try out.append(std.testing.allocator, .{ .op = op, .arg = bytes[i] });
            i += 1;
        } else {
            try out.append(std.testing.allocator, .{ .op = op });
        }
    }
}

fn expectTokens(expected: []const Token, bytes: []const u8) !void {
    var actual: std.ArrayList(Token) = .empty;
    defer actual.deinit(std.testing.allocator);
    try decodeTokens(bytes, &actual);
    try std.testing.expectEqualSlices(Token, expected, actual.items);
}

test "every ALU group maps to the x86 operation it stands for" {
    const table = [_]struct { group: u3, op: wasm.Opcode }{
        .{ .group = 0, .op = .i32_add }, // ADD
        .{ .group = 1, .op = .i32_or }, // OR
        .{ .group = 2, .op = .i32_add }, // ADC (carry in added separately)
        .{ .group = 3, .op = .i32_sub }, // SBB (borrow in subtracted separately)
        .{ .group = 4, .op = .i32_and }, // AND
        .{ .group = 5, .op = .i32_sub }, // SUB
        .{ .group = 6, .op = .i32_xor }, // XOR
        .{ .group = 7, .op = .i32_sub }, // CMP (result discarded)
    };
    for (table) |entry| {
        try std.testing.expectEqual(entry.op, aluGroupToWasmOp(entry.group));
    }
    // A u3 has eight values, so the table covers every group.
    try std.testing.expectEqual(8, table.len);
}

test "effective address emits base, scaled index, and displacement" {
    const insn: decoder.Instruction = .{
        .op0_kind = .mem,
        .mem_base = REG_EAX + 1, // EBX
        .mem_index = REG_EAX, // EAX
        .mem_scale = 2, // *4
        .mem_disp = 0x10,
    };
    var body: Body = .init(std.testing.allocator);
    defer body.deinit();
    try emitEffectiveAddress(&body, &insn, 0);
    try expectTokens(&.{
        localToken(.local_get, REG_EAX + 1),
        localToken(.local_get, REG_EAX),
        token(.i32_const),
        token(.i32_mul),
        token(.i32_add),
        token(.i32_const),
        token(.i32_add),
    }, body.bytes.items);
    // The scale constant and the displacement, not just their opcodes.
    try expectConstAt(body.bytes.items, 0, &.{4});
    try expectConstAt(body.bytes.items, 1, &.{0x10});
}
test "effective address with no base, index, or displacement is address 0" {
    const insn: decoder.Instruction = .{ .op0_kind = .mem };
    var body: Body = .init(std.testing.allocator);
    defer body.deinit();
    try emitEffectiveAddress(&body, &insn, 0);
    try expectTokens(&.{token(.i32_const)}, body.bytes.items);
    try expectOnlyConst(body.bytes.items, 0);

    // Displacement alone is a constant offset, not base+disp. The negative
    // sign must survive the ILEB128 encoding, so the body carries 0x78 (-8)
    // and not 0x08.
    const disp_only: decoder.Instruction = .{ .op0_kind = .mem, .mem_disp = -8 };
    var disp_body: Body = .init(std.testing.allocator);
    defer disp_body.deinit();
    try emitEffectiveAddress(&disp_body, &disp_only, 0);
    try expectTokens(&.{token(.i32_const)}, disp_body.bytes.items);
    try expectOnlyConst(disp_body.bytes.items, 0x78);
}

test "effective address of a non-memory operand ignores the memory fields" {
    const insn: decoder.Instruction = .{
        .op0_kind = .reg,
        .op0_reg = REG_ESP,
        // Deliberate garbage: operand 0 is a register, so no addressing mode
        // fields apply and none of these may reach the output.
        .mem_base = REG_EBP,
        .mem_index = REG_ESI,
        .mem_scale = 3,
        .mem_disp = 0x40,
    };
    var body: Body = .init(std.testing.allocator);
    defer body.deinit();
    try emitEffectiveAddress(&body, &insn, 0);
    try expectTokens(&.{token(.i32_const)}, body.bytes.items);
}

/// Assert the `n`-th `i32.const` in an emitted body carries `expected` as its
/// immediate, comparing the encoded bytes rather than a decoded value.
fn expectConstAt(bytes: []const u8, n: usize, expected: []const u8) !void {
    var seen: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] != @backingInt(wasm.Opcode.i32_const)) continue;
        if (seen == n) {
            try std.testing.expectEqualSlices(u8, expected, bytes[i + 1 .. i + 1 + expected.len]);
            return;
        }
        seen += 1;
    }
    return error.TestUnexpectedResult;
}

/// The whole body is a single `i32.const <v>`.
fn expectOnlyConst(bytes: []const u8, v: u8) !void {
    try std.testing.expectEqualSlices(u8, &.{ @backingInt(wasm.Opcode.i32_const), v }, bytes);
}

test "each Jcc condition reads exactly the flags its x86 encoding defines" {
    const G = struct {
        fn op(comptime o: wasm.Opcode) Token {
            return .{ .op = @backingInt(o) };
        }
        fn local(index: u32) Token {
            return .{ .op = @backingInt(wasm.Opcode.local_get), .arg = @intCast(index) };
        }
    };
    const table = [_]struct { cc: u4, expected: []const Token }{
        // cc encodes the condition directly: 0x8x tests a single flag, 0x4x
        // and 0xCx pair it with another.
        .{ .cc = 0x0, .expected = &.{G.local(LOCAL_OF)} }, // JO   OF
        .{ .cc = 0x1, .expected = &.{ G.local(LOCAL_OF), G.op(.i32_eqz) } }, // JNO
        .{ .cc = 0x2, .expected = &.{G.local(LOCAL_CF)} }, // JB   CF
        .{ .cc = 0x3, .expected = &.{ G.local(LOCAL_CF), G.op(.i32_eqz) } }, // JNB
        .{ .cc = 0x4, .expected = &.{G.local(LOCAL_ZF)} }, // JZ   ZF
        .{ .cc = 0x5, .expected = &.{ G.local(LOCAL_ZF), G.op(.i32_eqz) } }, // JNZ
        .{ .cc = 0x6, .expected = &.{ G.local(LOCAL_CF), G.local(LOCAL_ZF), G.op(.i32_or) } }, // JBE
        .{ .cc = 0x7, .expected = &.{ G.local(LOCAL_CF), G.op(.i32_eqz), G.local(LOCAL_ZF), G.op(.i32_eqz), G.op(.i32_and) } }, // JA
        .{ .cc = 0x8, .expected = &.{G.local(LOCAL_SF)} }, // JS   SF
        .{ .cc = 0x9, .expected = &.{ G.local(LOCAL_SF), G.op(.i32_eqz) } }, // JNS
        .{ .cc = 0xA, .expected = &.{G.local(LOCAL_PF)} }, // JP   PF
        .{ .cc = 0xB, .expected = &.{ G.local(LOCAL_PF), G.op(.i32_eqz) } }, // JNP
        .{ .cc = 0xC, .expected = &.{ G.local(LOCAL_SF), G.local(LOCAL_OF), G.op(.i32_ne) } }, // JL  SF!=OF
        .{ .cc = 0xD, .expected = &.{ G.local(LOCAL_SF), G.local(LOCAL_OF), G.op(.i32_eq) } }, // JGE SF==OF
        .{ .cc = 0xE, .expected = &.{ G.local(LOCAL_ZF), G.local(LOCAL_SF), G.local(LOCAL_OF), G.op(.i32_ne), G.op(.i32_or) } }, // JLE
        .{ .cc = 0xF, .expected = &.{ G.local(LOCAL_ZF), G.op(.i32_eqz), G.local(LOCAL_SF), G.local(LOCAL_OF), G.op(.i32_eq), G.op(.i32_and) } }, // JG
    };
    for (table) |entry| {
        var body: Body = .init(std.testing.allocator);
        defer body.deinit();
        try emitConditionCode(&body, entry.cc);
        try expectTokens(entry.expected, body.bytes.items);
    }
}

test "PUSH stores at the decremented ESP and POP loads from the old one" {
    var push_body: Body = .init(std.testing.allocator);
    defer push_body.deinit();
    try emitPush(&push_body, .dword);
    // value -> scratch; ESP = ESP-4; address = ESP+mem_base; store
    try expectTokens(&.{
        localToken(.local_set, LOCAL_SCRATCH),
        localToken(.local_get, REG_ESP),
        token(.i32_const),
        token(.i32_sub),
        localToken(.local_tee, REG_ESP),
        localToken(.local_get, LOCAL_MEM_BASE),
        token(.i32_add),
        localToken(.local_get, LOCAL_SCRATCH),
        token(.i32_store),
    }, push_body.bytes.items);
    // The decrement is 4 bytes and the store is 4-byte aligned at offset 0.
    try expectConstAt(push_body.bytes.items, 0, &.{4});
    try std.testing.expectEqualSlices(
        u8,
        &.{ @backingInt(wasm.Opcode.i32_store), 2, 0 },
        push_body.bytes.items[push_body.bytes.items.len - 3 ..],
    );

    var pop_body: Body = .init(std.testing.allocator);
    defer pop_body.deinit();
    try emitPop(&pop_body, .dword);
    // load [ESP+mem_base] first, then bump ESP, so the result is the old top.
    try expectTokens(&.{
        localToken(.local_get, REG_ESP),
        localToken(.local_get, LOCAL_MEM_BASE),
        token(.i32_add),
        token(.i32_load),
        localToken(.local_get, REG_ESP),
        token(.i32_const),
        token(.i32_add),
        localToken(.local_set, REG_ESP),
    }, pop_body.bytes.items);
    try expectConstAt(pop_body.bytes.items, 0, &.{4});
}

test "logic ops clear CF and OF to zero" {
    var body: Body = .init(std.testing.allocator);
    defer body.deinit();
    try emitClearCfOf(&body);
    try expectTokens(&.{
        token(.i32_const),
        localToken(.local_set, LOCAL_CF),
        token(.i32_const),
        localToken(.local_set, LOCAL_OF),
    }, body.bytes.items);
    // Both stored values must be literal 0, not "whatever the stack held".
    try expectConstAt(body.bytes.items, 0, &.{0});
    try expectConstAt(body.bytes.items, 1, &.{0});
}

test "emitCheckAddress folds contiguous trailing writable PE section into one range check" {
    var backing: [256]u8 = @splat(0);
    var mem_tail: cpu_mod.GuestMemory = .{
        .base = &backing,
        .base_addr = 0x500000,
        .pe_image_end = 0x500060,
    };
    try std.testing.expect(mem_tail.addWritableSection(0x500040, 0x500060));

    var mem_disjoint: cpu_mod.GuestMemory = .{
        .base = &backing,
        .base_addr = 0x500000,
        .pe_image_end = 0x500060,
    };
    try std.testing.expect(mem_disjoint.addWritableSection(0x500020, 0x500030));

    var b_tail: Body = .init(std.testing.allocator);
    defer b_tail.deinit();
    b_tail.depth = 1;
    b_tail.memory = &mem_tail;
    try emitCheckAddress(&b_tail, .dword, .write);

    var b_disjoint: Body = .init(std.testing.allocator);
    defer b_disjoint.deinit();
    b_disjoint.depth = 1;
    b_disjoint.memory = &mem_disjoint;
    try emitCheckAddress(&b_disjoint, .dword, .write);

    // Trailing writable section is folded into `[writableTailStart(), last]`,
    // emitting strictly fewer WASM bytes than a disjoint writable section.
    try std.testing.expect(b_tail.bytes.items.len < b_disjoint.bytes.items.len);
}
