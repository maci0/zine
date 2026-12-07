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
    logic, // AND, OR, XOR, TEST — CF=0, OF=0
    inc,
    dec,
    shl,
    shr,
    sar,
    neg,
    none, // flags explicitly set (e.g. POPFD, SAHF)
};

/// Operand size — determines which bits are significant.
pub const OpSize = enum {
    byte,
    word,
    dword,

    /// Return the number of bits for this operand size.
    pub fn bits(self: OpSize) u6 {
        return switch (self) {
            .byte => 8,
            .word => 16,
            .dword => 32,
        };
    }

    /// Return a bitmask for this operand size.
    pub fn mask(self: OpSize) u32 {
        return switch (self) {
            .byte => 0xFF,
            .word => 0xFFFF,
            .dword => 0xFFFFFFFF,
        };
    }

    /// Return the sign bit for this operand size.
    pub fn signBit(self: OpSize) u32 {
        return switch (self) {
            .byte => 0x80,
            .word => 0x8000,
            .dword => 0x80000000,
        };
    }
};

/// Lazy flags — stores the operation context and computes individual flags
/// only when they are actually read.
pub const LazyFlags = struct {
    op: FlagOp = .none,
    result: u32 = 0,
    operand1: u32 = 0,
    operand2: u32 = 0,
    carry_in: u32 = 0,
    size: OpSize = .dword,

    /// CF value carried in directly for instructions the shift formula does
    /// not describe (double-precision shifts, rotates through carry). Null
    /// means "derive CF from op and the operands".
    cf_forced: ?bool = null,

    // When op == .none, these hold the raw EFLAGS bits
    raw_flags: u32 = EFLAGS_DEFAULT, // IF set, reserved bit 1 set

    /// Direction Flag stored separately — DF is orthogonal to ALU flag
    /// computations and is only changed by CLD/STD. Storing it separately
    /// avoids materializing all flags just to read DF in string operations.
    df: bool = false,

    /// Return the Zero Flag (ZF).
    pub fn getZF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_ZF) != 0;
        return (self.result & self.size.mask()) == 0;
    }

    /// Return the Sign Flag (SF).
    pub fn getSF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_SF) != 0;
        return (self.result & self.size.signBit()) != 0;
    }

    /// Return the Carry Flag (CF).
    pub fn getCF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_CF) != 0;
        if (self.cf_forced) |cf| return cf;
        const m = self.size.mask();
        return switch (self.op) {
            .add => (@as(u64, self.operand1 & m) + @as(u64, self.operand2 & m)) > m,
            .sub => (@as(u64, self.operand1 & m)) < (@as(u64, self.operand2 & m)),
            .adc => (@as(u64, self.operand1 & m) + @as(u64, self.operand2 & m) + self.carry_in) > m,
            .sbb => (@as(u64, self.operand1 & m)) < (@as(u64, self.operand2 & m) + self.carry_in),
            .neg => (self.result & m) != 0,
            .shl => blk: {
                // Carry is the last bit shifted out. A count wider than the
                // operand repeats the shift that many times, so the bit that
                // leaves last comes from the count taken modulo the width.
                const width = self.size.bits();
                const shift: u6 = @as(u6, @truncate(self.operand2)) % width;
                if (shift == 0) break :blk false;
                const bit_pos: u5 = @truncate(width - shift);
                break :blk ((self.operand1 >> bit_pos) & 1) != 0;
            },
            .shr, .sar => blk: {
                const width = self.size.bits();
                const shift: u6 = @as(u6, @truncate(self.operand2)) % width;
                if (shift == 0) break :blk false;
                break :blk ((self.operand1 >> @as(u5, @truncate(shift - 1))) & 1) != 0;
            },
            .logic => false,
            .inc, .dec => false, // INC/DEC don't affect CF
            .none => unreachable,
        };
    }

    /// Return the Overflow Flag (OF).
    pub fn getOF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_OF) != 0;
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

    /// Return the Parity Flag (PF) — set if low byte of result has even number of set bits.
    pub fn getPF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_PF) != 0;
        const low_byte: u8 = @truncate(self.result);
        return (@popCount(low_byte) & 1) == 0;
    }

    pub inline fn getDF(self: *const LazyFlags) bool {
        return self.df;
    }

    /// Return the Auxiliary Carry Flag (AF) (BCD half-carry from bit 3 to bit 4).
    pub fn getAF(self: *const LazyFlags) bool {
        if (self.op == .none) return (self.raw_flags & FLAG_AF) != 0;
        return switch (self.op) {
            .add, .sub, .adc, .sbb, .inc, .dec, .neg => ((self.operand1 ^ self.operand2 ^ self.result) & 0x10) != 0,
            .logic => false,
            .shl, .shr, .sar => false,
            .none => unreachable,
        };
    }

    /// Evaluate a condition code (used by Jcc, SETcc, CMOVcc).
    /// `cc` is the low 4 bits of the opcode (0x0-0xF).
    pub fn evaluateCC(self: *const LazyFlags, cc: u4) bool {
        return switch (cc) {
            0x0 => self.getOF(), // O
            0x1 => !self.getOF(), // NO
            0x2 => self.getCF(), // B/NAE/C
            0x3 => !self.getCF(), // NB/AE/NC
            0x4 => self.getZF(), // E/Z
            0x5 => !self.getZF(), // NE/NZ
            0x6 => self.getCF() or self.getZF(), // BE/NA
            0x7 => !self.getCF() and !self.getZF(), // NBE/A
            0x8 => self.getSF(), // S
            0x9 => !self.getSF(), // NS
            0xA => self.getPF(), // P/PE
            0xB => !self.getPF(), // NP/PO
            0xC => self.getSF() != self.getOF(), // L/NGE
            0xD => self.getSF() == self.getOF(), // NL/GE
            0xE => self.getZF() or (self.getSF() != self.getOF()), // LE/NG
            0xF => !self.getZF() and (self.getSF() == self.getOF()), // NLE/G
        };
    }

    /// Materialize full EFLAGS value (for PUSHFD, LAHF, etc.).
    pub fn toEflags(self: *const LazyFlags) u32 {
        if (self.op == .none) {
            // DF is stored separately — merge it into the raw flags.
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

    /// Restore flags from a raw EFLAGS value (for POPFD, SAHF, etc.).
    pub fn fromEflags(self: *LazyFlags, eflags: u32) void {
        self.op = .none;
        self.raw_flags = eflags | FLAG_RESERVED; // Ensure reserved bit 1 is always set
        self.df = (eflags & FLAG_DF) != 0;
    }

    /// Set flags after an ALU operation. `op` must name an ALU operation:
    /// `.none` means "flags were set explicitly" (see `fromEflags`), and
    /// storing it here would make the next flag read fall through to the
    /// `unreachable` arms in `getCF`/`getOF`/`getAF`.
    pub fn update(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32, op2: u32) void {
        std.debug.assert(op != .none);
        self.op = op;
        self.size = size;
        self.result = result;
        self.operand1 = op1;
        self.operand2 = op2;
        self.carry_in = 0;
        self.cf_forced = null;
    }

    /// Set flags after an ALU operation with carry/borrow input. `op` must
    /// name an operation (see `update`).
    pub fn updateCarry(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32, op2: u32, carry_in: u32) void {
        std.debug.assert(op != .none);
        self.op = op;
        self.size = size;
        self.result = result;
        self.operand1 = op1;
        self.operand2 = op2;
        self.carry_in = carry_in;
        self.cf_forced = null;
    }

    /// Set flags after an operation whose CF does not follow from its
    /// operands: the caller supplies the last bit shifted out, and every
    /// other flag comes from `op` as usual.
    pub fn updateWithCF(self: *LazyFlags, op: FlagOp, size: OpSize, result: u32, op1: u32, op2: u32, cf: bool) void {
        self.update(op, size, result, op1, op2);
        self.cf_forced = cf;
    }

    /// Clear a single flag bit.
    pub inline fn clearFlag(self: *LazyFlags, comptime flag: u32) void {
        // DF is stored separately — avoid full materialization for CLD.
        if (comptime flag == FLAG_DF) {
            self.df = false;
            return;
        }
        var ef = self.toEflags();
        ef &= ~flag;
        self.fromEflags(ef);
    }

    /// Set a single flag bit.
    pub inline fn setFlag(self: *LazyFlags, comptime flag: u32) void {
        // DF is stored separately — avoid full materialization for STD.
        if (comptime flag == FLAG_DF) {
            self.df = true;
            return;
        }
        var ef = self.toEflags();
        ef |= flag;
        self.fromEflags(ef);
    }

    /// Toggle a single flag bit.
    pub inline fn toggleFlag(self: *LazyFlags, comptime flag: u32) void {
        // DF is stored separately — avoid full materialization.
        if (comptime flag == FLAG_DF) {
            self.df = !self.df;
            return;
        }
        var ef = self.toEflags();
        ef ^= flag;
        self.fromEflags(ef);
    }
};

/// Reserved bit 1 (always set in EFLAGS).
pub const FLAG_RESERVED: u32 = 1 << 1;
/// Default EFLAGS value: reserved bit 1 + IF (interrupt enable).
pub const EFLAGS_DEFAULT: u32 = FLAG_RESERVED | (1 << 9);

/// Carry Flag (CF) bit position.
pub const FLAG_CF: u32 = 1 << 0;
/// Parity Flag (PF) bit position.
pub const FLAG_PF: u32 = 1 << 2;
/// Auxiliary Carry Flag (AF) bit position.
pub const FLAG_AF: u32 = 1 << 4;
/// Zero Flag (ZF) bit position.
pub const FLAG_ZF: u32 = 1 << 6;
/// Sign Flag (SF) bit position.
pub const FLAG_SF: u32 = 1 << 7;
/// Interrupt Enable Flag (IF) bit position.
pub const FLAG_IF: u32 = 1 << 9;
/// Direction Flag (DF) bit position.
pub const FLAG_DF: u32 = 1 << 10;
/// Overflow Flag (OF) bit position.
pub const FLAG_OF: u32 = 1 << 11;

// -----------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------

const testing = @import("std").testing;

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

test "lazy flags: evaluate condition codes" {
    var f = LazyFlags{};
    // ZF=1
    f.update(.sub, .dword, 0, 42, 42);
    try testing.expect(f.evaluateCC(0x4)); // JE — ZF=1
    try testing.expect(!f.evaluateCC(0x5)); // JNE — ZF=0
    try testing.expect(!f.getCF()); // 42 >= 42
    try testing.expect(f.evaluateCC(0x6)); // JBE — CF=1 or ZF=1 (ZF=1)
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
    try testing.expect(f.evaluateCC(0xC)); // JL — SF != OF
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
