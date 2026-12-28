//! Lazy EFLAGS implementation for the x86 interpreter.
//!
//! x86 sets FLAGS on almost every ALU instruction but they're rarely read.
//! Computing all 6 status flags on every instruction is ~30% overhead.
//! Instead, we store the operation context and compute flags on demand.

const std = @import("std");

/// What operation produced the current flag state.
pub const FlagOp = enum {
    add,
    sub,
    adc,
    sbb,
    logic, // AND, OR, XOR, TEST: CF=0, OF=0
    inc,
    dec,
    shl,
    shr,
    sar,
    neg,
    none, // flags explicitly set (e.g. POPFD, SAHF)
};

/// Operand size, which determines which bits are significant.
pub const OpSize = enum {
    byte,
    word,
    dword,

    pub inline fn bits(self: OpSize) u6 {
        return switch (self) {
            .byte => 8,
            .word => 16,
            .dword => 32,
        };
    }

    pub inline fn mask(self: OpSize) u32 {
        return switch (self) {
            .byte => 0x0000_00FF,
            .word => 0x0000_FFFF,
            .dword => 0xFFFF_FFFF,
        };
    }

    pub inline fn signBit(self: OpSize) u32 {
        return switch (self) {
            .byte => 0x0000_0080,
            .word => 0x0000_8000,
            .dword => 0x8000_0000,
        };
    }
};

/// Lazy flags: stores the operation context and computes individual flags
/// only when they are actually read.
pub const LazyFlags = struct {
    op: FlagOp = .none,
    result: u32 = 0,
    operand1: u32 = 0,
    operand2: u32 = 0,
    carry_in: u32 = 0,
    size: OpSize = .dword,

    /// CF and OF supplied directly by instructions whose operands do not
    /// give them (rotates, double shifts, multiplies). An unset flag derives
    /// from `op`. One byte, so clearing it costs an update a single store.
    forced: packed struct(u8) {
        cf_set: bool = false,
        cf: bool = false,
        of_set: bool = false,
        of: bool = false,
        _: u4 = 0,
    } = .{},

    // Holds the raw EFLAGS bits when op == .none.
    raw_flags: u32 = EFLAGS_DEFAULT, // IF set, reserved bit 1 set

    /// Direction Flag, stored separately: DF is orthogonal to ALU flag
    /// computations and is only changed by CLD/STD. Storing it separately
    /// avoids materializing all flags just to read DF in string operations.
    df: bool = false,

    pub inline fn getZF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_ZF) != 0;
        if (self.size == .dword) return self.result == 0;
        return (self.result & self.size.mask()) == 0;
    }

    pub inline fn getSF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_SF) != 0;
        if (self.size == .dword) return @as(i32, @bitCast(self.result)) < 0;
        return (self.result & self.size.signBit()) != 0;
    }

    pub fn getCF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_CF) != 0;
        if (self.forced.cf_set) return self.forced.cf;
        if (self.size == .dword) {
            return switch (self.op) {
                .add => self.result < self.operand1,
                .sub => self.operand1 < self.operand2,
                .adc => (@as(u64, self.operand1) + @as(u64, self.operand2) + self.carry_in) > 0xFFFF_FFFF,
                .sbb => @as(u64, self.operand1) < (@as(u64, self.operand2) + self.carry_in),
                .neg => self.result != 0,
                .shl => blk: {
                    const shift: u6 = @as(u6, @truncate(self.operand2)) & 31;
                    if (shift == 0) break :blk false;
                    break :blk ((self.operand1 >> @as(u5, @truncate(32 - shift))) & 1) != 0;
                },
                .shr => blk: {
                    const shift: u6 = @as(u6, @truncate(self.operand2)) & 31;
                    if (shift == 0) break :blk false;
                    break :blk ((self.operand1 >> @as(u5, @truncate(shift - 1))) & 1) != 0;
                },
                .sar => (self.operand1 >> @truncate(self.operand2 -% 1)) & 1 != 0,
                .logic, .inc, .dec => false,
                .none => unreachable,
            };
        }
        const m = self.size.mask();
        return switch (self.op) {
            .add => (self.result & m) < (self.operand1 & m),
            .sub => (self.operand1 & m) < (self.operand2 & m),
            .adc => (@as(u64, self.operand1 & m) + @as(u64, self.operand2 & m) + self.carry_in) > m,
            .sbb => (@as(u64, self.operand1 & m)) < (@as(u64, self.operand2 & m) + self.carry_in),
            .neg => (self.result & m) != 0,
            .shl => blk: {
                // Carry is the last bit shifted out. A count wider than the
                // operand repeats the shift that many times, so the bit that
                // leaves last comes from the count taken modulo the width.
                const width = self.size.bits();
                const shift: u6 = @as(u6, @truncate(self.operand2)) & (width - 1);
                if (shift == 0) break :blk false;
                const bit_pos: u5 = @truncate(width - shift);
                break :blk ((self.operand1 >> bit_pos) & 1) != 0;
            },
            .shr => blk: {
                const width = self.size.bits();
                const shift: u6 = @as(u6, @truncate(self.operand2)) & (width - 1);
                if (shift == 0) break :blk false;
                break :blk ((self.operand1 >> @as(u5, @truncate(shift - 1))) & 1) != 0;
            },
            // The operand is sign-extended, so a count past its width shifts
            // out copies of the sign.
            .sar => (self.operand1 >> @truncate(self.operand2 -% 1)) & 1 != 0,
            .logic => false,
            .inc, .dec => false, // `updateIncDec` forces the CF they keep
            .none => unreachable,
        };
    }

    pub fn getOF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_OF) != 0;
        if (self.forced.of_set) return self.forced.of;
        if (self.size == .dword) {
            return switch (self.op) {
                .add, .adc => @as(i32, @bitCast((~(self.operand1 ^ self.operand2)) & (self.operand1 ^ self.result))) < 0,
                .sub, .sbb => @as(i32, @bitCast((self.operand1 ^ self.operand2) & (self.operand1 ^ self.result))) < 0,
                .neg => (self.result & self.operand1 & 0x8000_0000) != 0,
                .inc => self.result == 0x8000_0000,
                .dec => self.result == 0x7FFF_FFFF,
                .logic, .sar => false,
                .shl => blk: {
                    if (@as(u6, @truncate(self.operand2)) != 1) break :blk false;
                    break :blk (@as(i32, @bitCast(self.result)) < 0) != self.getCF();
                },
                .shr => blk: {
                    if (@as(u6, @truncate(self.operand2)) != 1) break :blk false;
                    break :blk @as(i32, @bitCast(self.operand1)) < 0;
                },
                .none => unreachable,
            };
        }
        const sb = self.size.signBit();
        return switch (self.op) {
            .add, .adc => ((~(self.operand1 ^ self.operand2)) & (self.operand1 ^ self.result) & sb) != 0,
            .sub, .sbb => (((self.operand1 ^ self.operand2)) & (self.operand1 ^ self.result) & sb) != 0,
            .neg => (self.result & self.operand1 & sb) != 0,
            .inc => self.result == sb,
            .dec => (self.result & self.size.mask()) == (sb -% 1),
            .logic => false,
            // OF is only architecturally defined for a shift count of 1; the
            // SDM leaves it undefined otherwise and we define it as 0, which
            // is also what count 0 (no-op) produces on real hardware.
            .shl => blk: {
                // count 1: OF = MSB(result) XOR CF
                if (@as(u6, @truncate(self.operand2)) != 1) break :blk false;
                break :blk ((self.result & sb) != 0) != self.getCF();
            },
            .shr => blk: {
                // count 1: OF = the original MSB, the bit that was shifted in
                if (@as(u6, @truncate(self.operand2)) != 1) break :blk false;
                break :blk (self.operand1 & sb) != 0;
            },
            .sar => false,
            .none => unreachable,
        };
    }

    /// PF: set when the low byte of the result has an even number of set bits.
    pub fn getPF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_PF) != 0;
        const low_byte: u8 = @truncate(self.result);
        return (@popCount(low_byte) & 1) == 0;
    }

    pub inline fn getDF(self: *const LazyFlags) bool {
        return self.df;
    }

    /// AF: BCD half-carry from bit 3 to bit 4.
    pub fn getAF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_AF) != 0;
        return switch (self.op) {
            .add, .sub, .adc, .sbb, .inc, .dec, .neg => ((self.operand1 ^ self.operand2 ^ self.result) & 0x10) != 0,
            .logic => false,
            .shl, .shr, .sar => false,
            .none => unreachable,
        };
    }

    /// SF != OF: the signed "less" of a comparison.
    inline fn isLess(self: *const LazyFlags) bool {
        // CMP's operands answer directly, unless a multiply since forced OF.
        if (self.op == .sub and self.size == .dword and !self.forced.of_set)
            return @as(i32, @bitCast(self.operand1)) < @as(i32, @bitCast(self.operand2));
        return self.getSF() != self.getOF();
    }

    /// Evaluate a condition code (Jcc, SETcc, CMOVcc). `cc` is the low 4 bits of the opcode.
    pub fn evaluateCC(self: *const LazyFlags, cc: u4) bool {
        // Each odd code is the negation of the even one below it.
        const holds = switch (@as(u3, @intCast(cc >> 1))) {
            0x0 => self.getOF(), // O / NO
            0x1 => self.getCF(), // B / AE
            0x2 => self.getZF(), // E / NE
            0x3 => self.getCF() or self.getZF(), // BE / A
            0x4 => self.getSF(), // S / NS
            0x5 => self.getPF(), // P / NP
            0x6 => self.isLess(), // L / GE
            0x7 => self.getZF() or self.isLess(), // LE / G
        };
        return holds != (cc & 1 != 0);
    }

    /// Full EFLAGS value (PUSHFD, LAHF).
    pub fn toEflags(self: *const LazyFlags) u32 {
        if (self.op == .none) {
            // DF is stored separately: merge it into the raw flags.
            // setFlag(FLAG_DF) only updates self.df without touching raw_flags,
            // so we must reconcile here to avoid returning stale DF state.
            var flags = self.raw_flags;
            if (self.df) {
                flags |= FLAG_DF;
            } else {
                flags &= ~FLAG_DF;
            }
            return flags;
        }

        var flags: u32 = EFLAGS_DEFAULT; // Reserved bit 1 + IF always set
        if (self.getCF()) flags |= FLAG_CF;
        if (self.getPF()) flags |= FLAG_PF;
        if (self.getAF()) flags |= FLAG_AF;
        if (self.getZF()) flags |= FLAG_ZF;
        if (self.getSF()) flags |= FLAG_SF;
        if (self.getOF()) flags |= FLAG_OF;
        if (self.df) flags |= FLAG_DF;
        return flags;
    }

    /// Restore flags from a raw EFLAGS value (POPFD, SAHF).
    pub fn fromEflags(self: *LazyFlags, eflags: u32) void {
        self.op = .none;
        self.raw_flags = eflags | FLAG_RESERVED; // Ensure reserved bit 1 is always set
        self.df = (eflags & FLAG_DF) != 0;
    }

    /// Replaces the six status flags.
    pub fn setStatus(self: *LazyFlags, status: u32) void {
        const kept = if (self.op == .none) self.raw_flags & ~FLAG_STATUS else EFLAGS_DEFAULT;
        self.op = .none;
        self.raw_flags = kept | status;
    }

    /// Set flags after an ALU operation. `op` must name a non-carry ALU op
    /// (`adc`/`sbb` use `updateCarry`); `.none` is reserved for `fromEflags`.
    pub inline fn update(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32, op2: u32) void {
        std.debug.assert(op != .none and op != .adc and op != .sbb);
        self.op = op;
        self.size = size;
        self.result = result;
        self.operand1 = op1;
        self.operand2 = op2;
        self.forced = .{};
    }

    /// Set flags after an ALU operation with carry/borrow input. `op` must
    /// name an operation (see `update`).
    pub inline fn updateCarry(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32, op2: u32, carry_in: u32) void {
        std.debug.assert(op != .none);
        self.op = op;
        self.size = size;
        self.result = result;
        self.operand1 = op1;
        self.operand2 = op2;
        self.carry_in = carry_in;
        self.forced = .{};
    }

    /// Set flags after an operation whose CF does not follow from its
    /// operands: the caller supplies the last bit shifted out, and every
    /// other flag comes from `op` as usual.
    pub fn updateWithCF(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32, op2: u32, cf: bool) void {
        self.update(op, size, result, op1, op2);
        self.forced = .{ .cf_set = true, .cf = cf };
    }

    /// Set flags after INC or DEC, which leave CF as it was.
    pub inline fn updateIncDec(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32) void {
        // Inline when the last CF was forced too, as between INCs and DECs.
        const cf = if (self.forced.cf_set and self.op != .none) self.forced.cf else self.getCF();
        self.update(op, size, result, op1, 1);
        self.forced = .{ .cf_set = true, .cf = cf };
    }

    /// Replaces CF and OF, leaving the other flags as they read now.
    pub inline fn forceCarryOverflow(self: *LazyFlags, cf: bool, of: bool) void {
        if (self.op == .none) {
            self.raw_flags &= ~(FLAG_CF | FLAG_OF);
            if (cf) self.raw_flags |= FLAG_CF;
            if (of) self.raw_flags |= FLAG_OF;
        } else self.forced = .{ .cf_set = true, .cf = cf, .of_set = true, .of = of };
    }

    /// Sets (`on`) or clears every flag in `mask`, leaving the others as they
    /// read now.
    pub fn assignFlags(self: *LazyFlags, mask: u32, on: bool) void {
        const ef = self.toEflags();
        self.fromEflags(if (on) ef | mask else ef & ~mask);
    }

    pub inline fn clearFlag(self: *LazyFlags, comptime flag: u32) void {
        // DF is stored separately: avoid full materialization for CLD.
        if (comptime flag == FLAG_DF) self.df = false else self.assignFlags(flag, false);
    }

    pub inline fn setFlag(self: *LazyFlags, comptime flag: u32) void {
        // DF is stored separately: avoid full materialization for STD.
        if (comptime flag == FLAG_DF) self.df = true else self.assignFlags(flag, true);
    }

    pub inline fn toggleFlag(self: *LazyFlags, comptime flag: u32) void {
        // DF is stored separately: avoid full materialization.
        if (comptime flag == FLAG_DF) {
            self.df = !self.df;
            return;
        }
        self.fromEflags(self.toEflags() ^ flag);
    }
};

/// Reserved bit 1, always set in EFLAGS.
pub const FLAG_RESERVED: u32 = 1 << 1;
/// Default EFLAGS value: reserved bit 1 + IF (interrupt enable).
pub const EFLAGS_DEFAULT: u32 = FLAG_RESERVED | (1 << 9);

pub const FLAG_CF: u32 = 1 << 0;
pub const FLAG_PF: u32 = 1 << 2;
pub const FLAG_AF: u32 = 1 << 4;
pub const FLAG_ZF: u32 = 1 << 6;
pub const FLAG_SF: u32 = 1 << 7;
pub const FLAG_IF: u32 = 1 << 9;
pub const FLAG_DF: u32 = 1 << 10;
pub const FLAG_OF: u32 = 1 << 11;
pub const FLAG_STATUS: u32 = FLAG_CF | FLAG_PF | FLAG_AF | FLAG_ZF | FLAG_SF | FLAG_OF;

// Tests

const testing = std.testing;

test "lazy flags: add with carry" {
    var f = LazyFlags{};
    f.update(.add, .dword, 0x00000000, 0xFFFFFFFF, 0x00000001);
    try testing.expect(f.getCF()); // 0xFFFFFFFF + 1 wraps
    try testing.expect(f.getZF()); // result is 0
    try testing.expect(!f.getSF()); // result is 0
}

test "lazy flags: sub no borrow" {
    var f = LazyFlags{};
    f.update(.sub, .dword, 5, 10, 5);
    try testing.expect(!f.getCF());
    try testing.expect(!f.getZF());
    try testing.expect(!f.getSF());
}

test "lazy flags: sub with borrow" {
    var f = LazyFlags{};
    f.update(.sub, .dword, 0xFFFFFFFB, 5, 10);
    try testing.expect(f.getCF()); // 5 < 10
    try testing.expect(!f.getZF());
    try testing.expect(f.getSF()); // result is negative
}

test "lazy flags: logic zeroes CF and OF" {
    var f = LazyFlags{};
    f.update(.logic, .dword, 0xFF, 0xFF, 0xFF);
    try testing.expect(!f.getCF());
    try testing.expect(!f.getOF());
    try testing.expect(!f.getZF());
}

test "lazy flags: a forced CF and OF override the operands and spare the rest" {
    var f = LazyFlags{};
    // CMP 1, 2: signed less, CF set. A multiply that overflows then forces
    // OF, which turns SF != OF around.
    f.update(.sub, .dword, 0xFFFFFFFF, 1, 2);
    try testing.expect(f.evaluateCC(0xC)); // JL
    f.forceCarryOverflow(false, true);
    try testing.expect(!f.evaluateCC(0xC));
    try testing.expect(!f.getCF());
    try testing.expect(f.getOF());
    try testing.expect(f.getSF());
    try testing.expectEqual(EFLAGS_DEFAULT | FLAG_OF | FLAG_SF | FLAG_PF | FLAG_AF, f.toEflags());

    // Explicitly set flags change in place, and the next update drops both.
    f.fromEflags(FLAG_CF | FLAG_ZF);
    f.forceCarryOverflow(false, true);
    try testing.expectEqual(FLAG_RESERVED | FLAG_ZF | FLAG_OF, f.toEflags());
    f.update(.logic, .dword, 1, 1, 1);
    try testing.expect(!f.getOF());
}

test "lazy flags: evaluate condition codes" {
    var f = LazyFlags{};
    // ZF=1
    f.update(.sub, .dword, 0, 42, 42);
    try testing.expect(f.evaluateCC(0x4)); // JE: ZF=1
    try testing.expect(!f.evaluateCC(0x5)); // JNE: ZF=0
    try testing.expect(!f.getCF()); // 42 >= 42
    try testing.expect(f.evaluateCC(0x6)); // JBE: CF=1 or ZF=1 (ZF=1)
}

test "lazy flags: signed condition codes L/NL/LE/NLE" {
    var f = LazyFlags{};
    // cmp 5, 10 -> result -5: SF=1 OF=0 ZF=0, so signed 5 < 10.
    f.update(.sub, .dword, 0xFFFFFFFB, 5, 10);
    try testing.expect(f.evaluateCC(0xC)); // JL
    try testing.expect(!f.evaluateCC(0xD)); // JNL
    try testing.expect(f.evaluateCC(0xE)); // JLE
    try testing.expect(!f.evaluateCC(0xF)); // JNLE/JG

    // cmp 10, 5 -> result +5: SF=0 OF=0 ZF=0, so signed 10 > 5.
    f.update(.sub, .dword, 5, 10, 5);
    try testing.expect(!f.evaluateCC(0xC));
    try testing.expect(f.evaluateCC(0xD));
    try testing.expect(!f.evaluateCC(0xE));
    try testing.expect(f.evaluateCC(0xF));

    // Equal operands: only LE and NL may fire (ZF=1).
    f.update(.sub, .dword, 0, 42, 42);
    try testing.expect(!f.evaluateCC(0xC));
    try testing.expect(f.evaluateCC(0xD));
    try testing.expect(f.evaluateCC(0xE));
    try testing.expect(!f.evaluateCC(0xF));

    // Signed overflow must drive JL even when SF=0:
    // cmp 0x80000000, 1 wraps to 0x7FFFFFFF with OF=1, and INT_MIN < 1.
    f.update(.sub, .dword, 0x7FFFFFFF, 0x80000000, 1);
    try testing.expect(f.getOF());
    try testing.expect(!f.getSF());
    try testing.expect(f.evaluateCC(0xC)); // JL: SF != OF
    try testing.expect(!f.evaluateCC(0xD));
}

test "lazy flags: parity" {
    var f = LazyFlags{};
    f.update(.logic, .byte, 0x03, 0x03, 0x03); // 0x03 = 0b11, 2 bits set = even parity
    try testing.expect(f.getPF());
    f.update(.logic, .byte, 0x07, 0x07, 0x07); // 0x07 = 0b111, 3 bits = odd parity
    try testing.expect(!f.getPF());
}

test "lazy flags: toEflags roundtrip" {
    var f = LazyFlags{};
    f.update(.add, .dword, 0, 0xFFFFFFFF, 1);
    const eflags = f.toEflags();
    var f2 = LazyFlags{};
    f2.fromEflags(eflags);
    try testing.expectEqual(f.getZF(), f2.getZF());
    try testing.expectEqual(f.getCF(), f2.getCF());
    try testing.expectEqual(f.getSF(), f2.getSF());
}

test "lazy flags: toEflags places each flag at its architectural bit" {
    // A round trip alone survives a toEflags and fromEflags that agree on a
    // wrong layout, so pin the EFLAGS bit positions themselves: CF=0, PF=2,
    // AF=4, ZF=6, SF=7, DF=10, OF=11, with reserved bit 1 and IF always set.
    const cases = [_]struct {
        name: []const u8,
        op: FlagOp,
        size: OpSize,
        result: u32,
        op1: u32,
        op2: u32,
        expected: u32,
    }{
        // A logic result of zero: ZF set, SF clear, zero has even parity, and
        // logic ops always clear CF, AF and OF.
        .{ .name = "and to zero", .op = .logic, .size = .byte, .result = 0x00, .op1 = 0xF0, .op2 = 0x0F, .expected = EFLAGS_DEFAULT | FLAG_ZF | FLAG_PF },
        // 0xFF: bit 7 sets SF, 8 set bits means even parity.
        .{ .name = "and to 0xFF", .op = .logic, .size = .byte, .result = 0xFF, .op1 = 0xFF, .op2 = 0xFF, .expected = EFLAGS_DEFAULT | FLAG_SF | FLAG_PF },
        // 0x01: one set bit means odd parity, so PF stays clear.
        .{ .name = "and to 0x01", .op = .logic, .size = .byte, .result = 0x01, .op1 = 0x01, .op2 = 0x01, .expected = EFLAGS_DEFAULT },
        // SF comes from the operand size's sign bit, so the same bit 7 that
        // sets SF for a byte result leaves SF clear for a word result.
        .{ .name = "and to word 0x0080", .op = .logic, .size = .word, .result = 0x0080, .op1 = 0x0080, .op2 = 0x0080, .expected = EFLAGS_DEFAULT },
        .{ .name = "and to word 0x8000", .op = .logic, .size = .word, .result = 0x8000, .op1 = 0x8000, .op2 = 0x8000, .expected = EFLAGS_DEFAULT | FLAG_SF | FLAG_PF },
    };
    for (cases) |case| {
        var f = LazyFlags{};
        f.update(case.op, case.size, case.result, case.op1, case.op2);
        try testing.expectEqual(case.expected, f.toEflags());
    }

    // Carry and overflow only come out of an arithmetic op: 0xFF + 0x01 wraps
    // to 0x00, carrying out of bit 7 and out of the low nibble.
    var carry = LazyFlags{};
    carry.update(.add, .byte, 0x00, 0xFF, 0x01);
    try testing.expectEqual(EFLAGS_DEFAULT | FLAG_CF | FLAG_ZF | FLAG_PF | FLAG_AF, carry.toEflags());

    // 0x7F + 0x01 stays below 0x100 (no carry) but overflows the signed byte.
    var overflow = LazyFlags{};
    overflow.update(.add, .byte, 0x80, 0x7F, 0x01);
    try testing.expectEqual(EFLAGS_DEFAULT | FLAG_SF | FLAG_OF | FLAG_AF, overflow.toEflags());
}

test "lazy flags: byte-size SF" {
    var f = LazyFlags{};
    f.update(.sub, .byte, 0x80, 0x00, 0x80); // result = 0x80, sign bit set for byte
    try testing.expect(f.getSF());
}

test "lazy flags: overflow on signed add" {
    var f = LazyFlags{};
    // 0x7FFFFFFF + 1 = 0x80000000: positive + positive = negative → OF=1
    f.update(.add, .dword, 0x80000000, 0x7FFFFFFF, 0x00000001);
    try testing.expect(f.getOF());
    try testing.expect(f.getSF()); // result is negative
    try testing.expect(!f.getZF());
}

test "lazy flags: no overflow on unsigned add" {
    var f = LazyFlags{};
    // 1 + 2 = 3: no sign change → OF=0
    f.update(.add, .dword, 3, 1, 2);
    try testing.expect(!f.getOF());
    try testing.expect(!f.getCF());
}

test "lazy flags: overflow on signed sub" {
    var f = LazyFlags{};
    // 0x80000000 - 1 = 0x7FFFFFFF: negative - positive = positive → OF=1
    f.update(.sub, .dword, 0x7FFFFFFF, 0x80000000, 0x00000001);
    try testing.expect(f.getOF());
    try testing.expect(!f.getSF()); // result is positive
}

test "lazy flags: word-size operations" {
    var f = LazyFlags{};
    // 0xFFFF + 1 = 0x10000, but word-size mask → result = 0x0000
    f.update(.add, .word, 0x00000000, 0x0000FFFF, 0x00000001);
    try testing.expect(f.getCF()); // carry out of 16 bits
    try testing.expect(f.getZF()); // masked result is 0
    try testing.expect(!f.getSF()); // bit 15 of result is 0
}

test "lazy flags: inc overflow" {
    var f = LazyFlags{};
    // INC 0x7FFFFFFF → 0x80000000: OF should be set
    f.update(.inc, .dword, 0x80000000, 0x7FFFFFFF, 1);
    try testing.expect(f.getOF());
    try testing.expect(f.getSF());
    try testing.expect(!f.getCF()); // INC doesn't affect CF
}

test "lazy flags: dec overflow" {
    var f = LazyFlags{};
    // DEC 0x80000000 → 0x7FFFFFFF: OF should be set
    f.update(.dec, .dword, 0x7FFFFFFF, 0x80000000, 1);
    try testing.expect(f.getOF());
    try testing.expect(!f.getSF());
    try testing.expect(!f.getCF()); // DEC doesn't affect CF
}

test "lazy flags: neg sets CF when result non-zero" {
    var f = LazyFlags{};
    // NEG 5 → 0xFFFFFFFB: CF=1 (result != 0), SF=1, ZF=0
    f.update(.neg, .dword, 0xFFFFFFFB, 5, 5);
    try testing.expect(f.getCF());
    try testing.expect(f.getSF());
    try testing.expect(!f.getZF());
}

test "lazy flags: neg zero clears CF" {
    var f = LazyFlags{};
    // NEG 0 → 0: CF=0
    f.update(.neg, .dword, 0, 0, 0);
    try testing.expect(!f.getCF());
    try testing.expect(f.getZF());
}

test "lazy flags: AF on add with half-carry" {
    var f = LazyFlags{};
    // 0x0F + 0x01 = 0x10: carry from bit 3 to bit 4 → AF=1
    f.update(.add, .byte, 0x10, 0x0F, 0x01);
    try testing.expect(f.getAF());
}

test "lazy flags: AF clear when no half-carry" {
    var f = LazyFlags{};
    // 0x01 + 0x02 = 0x03: no carry from bit 3 → AF=0
    f.update(.add, .byte, 0x03, 0x01, 0x02);
    try testing.expect(!f.getAF());
}

test "lazy flags: DF set and clear" {
    var f = LazyFlags{};
    try testing.expect(!f.getDF());
    f.setFlag(FLAG_DF);
    try testing.expect(f.getDF());
    f.clearFlag(FLAG_DF);
    try testing.expect(!f.getDF());
}

test "lazy flags: shl carry flag" {
    var f = LazyFlags{};
    // SHL 0x80000000, 1 → 0x00000000: last bit shifted out is 1 → CF=1
    f.update(.shl, .dword, 0x00000000, 0x80000000, 1);
    try testing.expect(f.getCF());
    try testing.expect(f.getZF());
}

test "lazy flags: shr carry flag" {
    var f = LazyFlags{};
    // SHR 0x01, 1 → 0x00: last bit shifted out is 1 → CF=1
    f.update(.shr, .dword, 0x00000000, 0x01, 1);
    try testing.expect(f.getCF());
    try testing.expect(f.getZF());
}

test "lazy flags: shl overflow flag equals MSB xor CF" {
    var f = LazyFlags{};
    // SHL 0x40000000, 1 → 0x80000000: MSB set, CF 0 → OF=1
    f.update(.shl, .dword, 0x80000000, 0x40000000, 1);
    try testing.expect(f.getOF());

    // SHL 0x80000000, 1 → 0x00000000: MSB clear, CF 1 → OF=1
    var g = LazyFlags{};
    g.update(.shl, .dword, 0x00000000, 0x80000000, 1);
    try testing.expect(g.getOF());

    // SHL 0xC0000000, 1 → 0x80000000: MSB set, CF 1 → OF=0
    var h = LazyFlags{};
    h.update(.shl, .dword, 0x80000000, 0xC0000000, 1);
    try testing.expect(!h.getOF());
}

test "lazy flags: shr overflow flag is the original sign bit" {
    var f = LazyFlags{};
    // SHR 0x80000000, 1 → 0x40000000: original MSB set → OF=1
    f.update(.shr, .dword, 0x40000000, 0x80000000, 1);
    try testing.expect(f.getOF());

    // SHR 0x40000000, 1 → 0x20000000: original MSB clear → OF=0
    var g = LazyFlags{};
    g.update(.shr, .dword, 0x20000000, 0x40000000, 1);
    try testing.expect(!g.getOF());
}

test "lazy flags: sar overflow flag is always clear" {
    var f = LazyFlags{};
    // SAR 0x80000000, 1 → 0xC0000000: sign preserved → OF=0
    f.update(.sar, .dword, 0xC0000000, 0x80000000, 1);
    try testing.expect(!f.getOF());
}

test "lazy flags: shift overflow is defined as 0 for counts above one" {
    // The SDM leaves OF undefined for a count other than 1; we pin it to 0.
    var f = LazyFlags{};
    // SHR 0x80000000, 4 → 0x08000000: original MSB set, count 4 → OF=0
    f.update(.shr, .dword, 0x08000000, 0x80000000, 4);
    try testing.expect(!f.getOF());

    var g = LazyFlags{};
    // SHL 0x20000000, 2 → 0x80000000: count 2 → OF=0
    g.update(.shl, .dword, 0x80000000, 0x20000000, 2);
    try testing.expect(!g.getOF());
}

test "lazy flags: byte shift overflow uses the byte sign bit" {
    var f = LazyFlags{};
    // SHL 0x40 (byte), 1 → 0x80: MSB set, CF 0 → OF=1
    f.update(.shl, .byte, 0x80, 0x40, 1);
    try testing.expect(f.getOF());
}

test "lazy flags: toEflags includes DF" {
    var f = LazyFlags{};
    f.df = true;
    const eflags = f.toEflags();
    try testing.expect((eflags & FLAG_DF) != 0);

    f.df = false;
    const eflags2 = f.toEflags();
    try testing.expect((eflags2 & FLAG_DF) == 0);
}

test "lazy flags: fromEflags restores DF" {
    var f = LazyFlags{};
    f.fromEflags(FLAG_DF | EFLAGS_DEFAULT);
    try testing.expect(f.df);
    try testing.expect(f.getDF());

    f.fromEflags(EFLAGS_DEFAULT);
    try testing.expect(!f.df);
}

test "lazy flags: toggleFlag" {
    var f = LazyFlags{};
    f.fromEflags(EFLAGS_DEFAULT);
    try testing.expect(!f.getCF());
    f.toggleFlag(FLAG_CF);
    try testing.expect(f.getCF());
    f.toggleFlag(FLAG_CF);
    try testing.expect(!f.getCF());
}

test "lazy flags: toggleFlag DF" {
    var f = LazyFlags{};
    try testing.expect(!f.getDF());
    f.toggleFlag(FLAG_DF);
    try testing.expect(f.getDF());
    f.toggleFlag(FLAG_DF);
    try testing.expect(!f.getDF());
}

test "lazy flags: dword fast paths and non-carry update preserve carry_in independence" {
    var f = LazyFlags{};
    // Populate carry_in via ADC, then call non-carry update() and confirm
    // dword ZF/SF/CF/OF agree with architectural results across ops.
    f.updateCarry(.adc, .dword, 0, 0xFFFF_FFFF, 0, 1);
    try testing.expect(f.getCF());
    try testing.expect(f.getZF());

    f.update(.add, .dword, 0x8000_0000, 0x7FFF_FFFF, 1);
    try testing.expect(!f.getCF());
    try testing.expect(f.getOF());
    try testing.expect(f.getSF());
    try testing.expect(!f.getZF());

    f.update(.sub, .dword, 0xFFFF_FFFF, 0, 1);
    try testing.expect(f.getCF());
    try testing.expect(!f.getOF());
    try testing.expect(f.getSF());

    f.update(.neg, .dword, 0x8000_0000, 0x8000_0000, 0);
    try testing.expect(f.getCF());
    try testing.expect(f.getOF());

    f.updateIncDec(.inc, .dword, 0x8000_0000, 0x7FFF_FFFF);
    try testing.expect(f.getCF()); // preserved from neg
    try testing.expect(f.getOF());

    f.updateIncDec(.dec, .dword, 0x7FFF_FFFF, 0x8000_0000);
    try testing.expect(f.getCF());
    try testing.expect(f.getOF());

    // Subsequent updateCarry with carry_in = 0 must reset carry_in cleanly.
    f.updateCarry(.sbb, .dword, 0, 5, 5, 0);
    try testing.expect(!f.getCF());
    try testing.expect(f.getZF());
}
