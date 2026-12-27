//! x86 instruction decoder for the software interpreter.
//!
//! This module decodes variable-length x86 instructions from a byte stream
//! into a compact, flat Instruction struct (32 bytes). It correctly handles:
//! - Instruction prefixes (segment overrides, size overrides, repeats)
//! - ModR/M and SIB addressing byte fields
//! - Displacements and immediate operands
//! - Relative offsets for branch instructions
//!
//! The Instruction struct uses a flat layout (OpKind enum + register/memory
//! fields) instead of tagged unions, inspired by Blink's packed RDE format.
//! The flat layout keeps the struct at 32 bytes with no per-operand tag
//! overhead, which keeps decode-cache entries dense.
//!
//! The decoder is designed as a standalone component used by the x86
//! execution engine (`execute.zig`) and cached by `decode_cache.zig`.

const std = @import("std");
const OpSize = @import("flags.zig").OpSize;

pub const Segment = enum(u3) {
    es = 0,
    cs = 1,
    ss = 2,
    ds = 3,
    fs = 4,
    gs = 5,
    /// ModRM reg-field values 6 and 7 name no segment register on x86.
    /// They are valid 3-bit field values a guest can encode, so the
    /// type must name them: converting the raw field with
    /// `@fromBackingInt` would otherwise make an invalid enumerant (UB /
    /// safe-mode panic). Callers switch on this variant and
    /// ignore the encoding, as real hardware #UDs/no-ops it.
    invalid6 = 6,
    invalid7 = 7,
};

/// Operand kind tag, without tagged-union overhead.
pub const OpKind = enum(u3) {
    none = 0,
    reg = 1,
    mem = 2,
    imm = 3,
    rel = 4,
};

/// Compact decoded instruction (32 bytes).
pub const Instruction = struct {
    opcode: u16 = 0,
    length: u8 = 0,
    op_size: OpSize = .dword,

    // Operand layout (flat, eliminates tagged union overhead)
    op0_kind: OpKind = .none,
    op1_kind: OpKind = .none,
    op0_reg: u3 = 0,
    op1_reg: u3 = 0,

    // ModRM sub-opcode
    modrm_reg: u3 = 0,
    has_modrm: bool = false,

    // Prefix flags (inline, no separate struct)
    seg_override: ?Segment = null,
    operand_size_override: bool = false,
    /// 67 prefix: offsets, ECX counts and ESI/EDI wrap to 16 bits.
    address16: bool = false,
    rep: bool = false,
    repne: bool = false,
    lock: bool = false,

    // Immediate / relative value
    imm: u32 = 0,

    // Memory operand (at most one per x86 instruction)
    mem_seg: Segment = .ds,
    mem_base: u4 = 0xF, // 0-7 = register, 0xF = none
    mem_index: u4 = 0xF, // 0-7 = register, 0xF = none
    mem_scale: u2 = 0,
    mem_disp: i32 = 0,
};

/// Longest encoding one x86 instruction can have: four prefixes, an opcode
/// of up to three bytes, ModR/M, SIB, a 4-byte displacement, and a 4-byte
/// immediate. `Instruction.length` is a `u8`, and the JIT and the block scan
/// add it to an offset that runs the whole of a guest section, so a prefix
/// run longer than this must stop rather than wrap the length.
pub const max_insn_len: u8 = 15;

const SizeOverride = enum(u2) { none, byte, word };

const OpForm = enum(u3) {
    none,
    modrm_rm_reg,
    modrm_reg_rm,
    modrm_rm_only,
    modrm_0f7e,
    modrm_0fd6,
    low_reg,
    acc_reg,
};

const ImmForm = enum(u4) {
    none,
    imm_size_op1,
    imm_size,
    imm_size_grp3,
    imm8,
    simm8,
    simm8_op0,
    imm16,
    imm_one,
    enter,
    rel8,
    rel_size,
    moffs_load,
    moffs_store,
};

/// Packed 2-byte descriptor for a 1-byte or `0x0F`-prefixed 2-byte opcode.
/// Both 256-entry tables occupy 1 KiB total in L1d.
const OpcodeDesc = packed struct(u16) {
    size_override: SizeOverride = .none,
    op_form: OpForm = .none,
    imm_form: ImmForm = .none,
    _pad: u7 = 0,
};

const PrefixKind = enum(u4) {
    none = 0,
    lock,
    repne,
    rep,
    seg_es,
    seg_cs,
    seg_ss,
    seg_ds,
    seg_fs,
    seg_gs,
    op_size,
    addr16,
};

const prefix_table: [256]PrefixKind = blk: {
    var t: [256]PrefixKind = @splat(.none);
    t[0xF0] = .lock;
    t[0xF2] = .repne;
    t[0xF3] = .rep;
    t[0x26] = .seg_es;
    t[0x2E] = .seg_cs;
    t[0x36] = .seg_ss;
    t[0x3E] = .seg_ds;
    t[0x64] = .seg_fs;
    t[0x65] = .seg_gs;
    t[0x66] = .op_size;
    t[0x67] = .addr16;
    break :blk t;
};

fn buildOpcodeDesc(opcode: u16) OpcodeDesc {
    var d: OpcodeDesc = .{};
    d.size_override = switch (opcode) {
        0x00, 0x02, 0x04, 0x08, 0x0A, 0x0C, 0x10, 0x12, 0x14, 0x18, 0x1A, 0x1C => .byte,
        0x20, 0x22, 0x24, 0x28, 0x2A, 0x2C, 0x30, 0x32, 0x34, 0x38, 0x3A, 0x3C => .byte,
        0x80, 0x82, 0xC0, 0xD0, 0xD2, 0xF6, 0xFE => .byte,
        0x84, 0x86, 0x88, 0x8A, 0xA0, 0xA2, 0xA8, 0xB0...0xB7, 0xC6 => .byte,
        0xE4, 0xE6 => .byte,
        0x0F90...0x0F9F, 0x0FB0, 0x0FC0, 0x0FB6, 0x0FBE => .byte,
        0x8C, 0x8E, 0x0FB7, 0x0FBF => .word,
        else => .none,
    };
    d.op_form = switch (opcode) {
        0x00, 0x01, 0x08, 0x09, 0x10, 0x11, 0x18, 0x19, 0x20, 0x21, 0x28, 0x29, 0x30, 0x31, 0x38, 0x39 => .modrm_rm_reg,
        0x84...0x89, 0x8C => .modrm_rm_reg,
        0x0FA3, 0x0FAB, 0x0FB3, 0x0FBB => .modrm_rm_reg,
        0x0FA4, 0x0FA5, 0x0FAC, 0x0FAD => .modrm_rm_reg,
        0x0FB0, 0x0FB1, 0x0FC0, 0x0FC1 => .modrm_rm_reg,
        0x0F11, 0x0F13, 0x0F17, 0x0F29, 0x0F2B, 0x0F7F, 0x0FC3, 0x0FE7 => .modrm_rm_reg,
        0x0F7E => .modrm_0f7e,
        0x0FD6 => .modrm_0fd6,
        0x02, 0x03, 0x0A, 0x0B, 0x12, 0x13, 0x1A, 0x1B, 0x22, 0x23, 0x2A, 0x2B, 0x32, 0x33, 0x3A, 0x3B => .modrm_reg_rm,
        0x62, 0x69, 0x6B, 0x8A, 0x8B, 0x8D, 0x8E, 0xC4, 0xC5 => .modrm_reg_rm,
        0x0F02, 0x0F03, 0x0FB2, 0x0FB4, 0x0FB5, 0x0F40...0x0F4F, 0x0FAF => .modrm_reg_rm,
        0x0FB6, 0x0FB7, 0x0FBE, 0x0FBF, 0x0FBC, 0x0FBD => .modrm_reg_rm,
        0x0F10, 0x0F12, 0x0F14...0x0F16, 0x0F28, 0x0F2A, 0x0F2C...0x0F2F => .modrm_reg_rm,
        0x0F50...0x0F70, 0x0F74...0x0F76, 0x0FC2, 0x0FC4...0x0FC6, 0x0FD0...0x0FD5, 0x0FD7...0x0FE6, 0x0FE8...0x0FFE => .modrm_reg_rm,
        0x80...0x83, 0xC0, 0xC1, 0xD0...0xD3, 0xF6, 0xF7, 0xFE, 0xFF => .modrm_rm_only,
        0x8F, 0xC6, 0xC7, 0xD8...0xDF => .modrm_rm_only,
        0x0F18...0x0F1F, 0x0F71...0x0F73, 0x0F90...0x0F9F, 0x0FAE, 0x0FBA, 0x0FC7 => .modrm_rm_only,
        0x40...0x5F, 0x91...0x97, 0xB0...0xBF, 0x0FC8...0x0FCF => .low_reg,
        0x04, 0x05, 0x0C, 0x0D, 0x14, 0x15, 0x1C, 0x1D, 0x24, 0x25, 0x2C, 0x2D, 0x34, 0x35, 0x3C, 0x3D => .acc_reg,
        0xA0...0xA3, 0xA8, 0xA9 => .acc_reg,
        else => .none,
    };
    d.imm_form = switch (opcode) {
        0x04, 0x05, 0x0C, 0x0D, 0x14, 0x15, 0x1C, 0x1D, 0x24, 0x25, 0x2C, 0x2D, 0x34, 0x35, 0x3C, 0x3D => .imm_size_op1,
        0x68, 0xA8, 0xA9, 0xB0...0xBF => .imm_size_op1,
        0x69, 0x81, 0xC7 => .imm_size,
        0xF6, 0xF7 => .imm_size_grp3,
        0x80, 0x82, 0xC0, 0xC1, 0xC6, 0xCD, 0xD4, 0xD5, 0xE4...0xE7 => .imm8,
        0x0F70...0x0F73, 0x0FA4, 0x0FAC, 0x0FBA, 0x0FC2, 0x0FC4...0x0FC6 => .imm8,
        0x6B, 0x83 => .simm8,
        0x6A => .simm8_op0,
        0xC2 => .imm16,
        0xD0, 0xD1 => .imm_one,
        0xC8 => .enter,
        0x70...0x7F, 0xE0...0xE3, 0xEB => .rel8,
        0xE8, 0xE9, 0x0F80...0x0F8F => .rel_size,
        0xA0, 0xA1 => .moffs_load,
        0xA2, 0xA3 => .moffs_store,
        else => .none,
    };
    return d;
}

const opcode_table_1: [256]OpcodeDesc = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]OpcodeDesc = undefined;
    for (0..256) |op| t[op] = buildOpcodeDesc(@intCast(op));
    break :blk t;
};

const opcode_table_2: [256]OpcodeDesc = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]OpcodeDesc = undefined;
    for (0..256) |op| t[op] = buildOpcodeDesc(0x0F00 | @as(u16, @intCast(op)));
    break :blk t;
};

/// Decode one x86 instruction starting at `bytes`.
/// Returns the decoded instruction with its length.
pub fn decode(bytes: []const u8) Instruction {
    var insn = Instruction{};
    var pos: usize = 0;

    // A prefix that would push the instruction past `max_insn_len` is the
    // opcode instead: a guest can place an arbitrary run of 0x66 bytes in a
    // section, and consuming all of them overflows the `u8` length.
    while (pos < bytes.len and pos < max_insn_len) {
        const pk = prefix_table[bytes[pos]];
        if (pk == .none) break;
        switch (pk) {
            .none => unreachable,
            .lock => insn.lock = true,
            .repne => insn.repne = true,
            .rep => insn.rep = true,
            .seg_es => insn.seg_override = .es,
            .seg_cs => insn.seg_override = .cs,
            .seg_ss => insn.seg_override = .ss,
            .seg_ds => insn.seg_override = .ds,
            .seg_fs => insn.seg_override = .fs,
            .seg_gs => insn.seg_override = .gs,
            .op_size => insn.operand_size_override = true,
            .addr16 => insn.address16 = true,
        }
        pos += 1;
    }

    if (pos >= bytes.len) {
        insn.length = @intCast(pos);
        return insn;
    }

    // Effective operand size
    insn.op_size = if (insn.operand_size_override) .word else .dword;

    var opcode_byte = bytes[pos];
    pos += 1;

    const desc: OpcodeDesc = if (opcode_byte == 0x0F) blk: {
        // Two-byte opcode
        if (pos >= bytes.len) {
            insn.length = @intCast(pos);
            return insn;
        }
        opcode_byte = bytes[pos];
        pos += 1;
        insn.opcode = 0x0F00 | @as(u16, opcode_byte);
        break :blk opcode_table_2[opcode_byte];
    } else blk: {
        insn.opcode = opcode_byte;
        break :blk opcode_table_1[opcode_byte];
    };

    // Operand size, where the opcode fixes it. For MOVZX/MOVSX it is the
    // source's; the destination follows `operand_size_override`.
    switch (desc.size_override) {
        .none => {},
        .byte => insn.op_size = .byte,
        .word => insn.op_size = .word,
    }

    // Register and memory operands.
    switch (desc.op_form) {
        .none => {},
        .modrm_rm_reg => pos = decodeModRM(bytes, pos, &insn, .rm_reg),
        .modrm_reg_rm => pos = decodeModRM(bytes, pos, &insn, .reg_rm),
        .modrm_rm_only => pos = decodeModRM(bytes, pos, &insn, .rm_only),
        .modrm_0f7e => pos = decodeModRM(bytes, pos, &insn, if (insn.rep) .reg_rm else .rm_reg),
        .modrm_0fd6 => pos = decodeModRM(bytes, pos, &insn, if (insn.rep or insn.repne) .reg_rm else .rm_reg),
        .low_reg => {
            insn.op0_kind = .reg;
            insn.op0_reg = @truncate(insn.opcode);
        },
        .acc_reg => insn.op0_kind = .reg,
    }

    // Immediates, relative targets and memory offsets.
    switch (desc.imm_form) {
        .none => {},
        .imm_size_op1 => if (readImm(bytes, &pos, insn.op_size, &insn)) {
            insn.op1_kind = .imm;
        },
        .imm_size => _ = readImm(bytes, &pos, insn.op_size, &insn),
        .imm_size_grp3 => if (insn.has_modrm and insn.modrm_reg <= 1) {
            _ = readImm(bytes, &pos, insn.op_size, &insn);
        },
        .imm8 => _ = readImm(bytes, &pos, .byte, &insn),
        .simm8 => _ = readSignedImm(bytes, &pos, .byte, &insn),
        .simm8_op0 => if (readSignedImm(bytes, &pos, .byte, &insn)) {
            insn.op0_kind = .imm;
        },
        .imm16 => _ = readImm(bytes, &pos, .word, &insn),
        .imm_one => insn.imm = 1,
        .enter => if (pos + 2 < bytes.len) {
            _ = readImm(bytes, &pos, .word, &insn);
            insn.imm |= @as(u32, bytes[pos]) << 16;
            pos += 1;
        },
        .rel8 => if (readSignedImm(bytes, &pos, .byte, &insn)) {
            insn.op0_kind = .rel;
        },
        .rel_size => if (readSignedImm(bytes, &pos, insn.op_size, &insn)) {
            insn.op0_kind = .rel;
        },
        .moffs_load => if (readDisp(bytes, &pos, &insn)) {
            insn.mem_seg = insn.seg_override orelse .ds;
            insn.op0_kind = .mem;
        },
        .moffs_store => if (readDisp(bytes, &pos, &insn)) {
            insn.mem_seg = insn.seg_override orelse .ds;
            insn.op1_kind = .mem;
        },
    }

    // The prefix walk stops at `max_insn_len`, but the opcode byte and its
    // operands are consumed after that. A guest section of nothing but
    // prefixes would otherwise report 16, which is not an encoding and which
    // the `u8` length cannot keep once the run is longer still.
    if (pos > max_insn_len) pos = max_insn_len;
    insn.length = @intCast(pos);
    return insn;
}

// Internal helpers

/// Direction for ModRM decoding: which operand is reg, which is r/m.
const ModRMDir = enum {
    reg_rm, // op0=reg, op1=r/m
    rm_reg, // op0=r/m, op1=reg
    rm_only, // only op0=r/m, reg field is opcode extension
};

/// Decode ModR/M (and optionally SIB + displacement) from `bytes[pos..]`.
/// Populates insn flat fields.  Returns new position.
fn decodeModRM(bytes: []const u8, start_pos: usize, insn: *Instruction, dir: ModRMDir) usize {
    var pos = start_pos;
    if (pos >= bytes.len) return pos;

    const mod: u2 = @truncate(bytes[pos] >> 6);
    const reg: u3 = @truncate(bytes[pos] >> 3);
    const rm: u3 = @truncate(bytes[pos]);
    pos += 1;
    insn.has_modrm = true;
    insn.modrm_reg = reg;

    if (mod != 3) {
        // Memory operand: store into insn.mem_* fields
        if (insn.address16) {
            insn.mem_base, insn.mem_index = @as([2]u4, switch (rm) {
                0 => .{ 3, 6 }, // BX+SI
                1 => .{ 3, 7 }, // BX+DI
                2 => .{ 5, 6 }, // BP+SI
                3 => .{ 5, 7 }, // BP+DI
                4 => .{ 6, 0xF }, // SI
                5 => .{ 7, 0xF }, // DI
                6 => .{ if (mod == 0) 0xF else 5, 0xF }, // disp16 or BP
                7 => .{ 3, 0xF }, // BX
            });
        }
        var base = rm;
        if (rm == 4 and !insn.address16) {
            // SIB byte follows
            if (pos >= bytes.len) return pos;
            const index: u3 = @truncate(bytes[pos] >> 3);
            if (index != 4) {
                insn.mem_index = index;
                insn.mem_scale = @truncate(bytes[pos] >> 6);
            }
            base = @truncate(bytes[pos]);
            pos += 1;
        }

        if (insn.address16) {
            if (mod == 0 and rm == 6) _ = readDisp(bytes, &pos, insn);
        } else if (mod == 0 and base == 5) {
            // [disp32] or [disp32 + index*scale]
            _ = readDisp(bytes, &pos, insn);
        } else {
            insn.mem_base = base;
        }
        // Use SS for EBP/ESP-based addressing
        const stack_based = insn.mem_base == 4 or insn.mem_base == 5;
        insn.mem_seg = insn.seg_override orelse if (stack_based) .ss else .ds;

        if (mod == 1) {
            // disp8 (sign-extended)
            if (pos < bytes.len) {
                insn.mem_disp = @as(i8, @bitCast(bytes[pos]));
                pos += 1;
            }
        } else if (mod == 2) {
            _ = readDisp(bytes, &pos, insn);
        }
    }

    const rm_kind: OpKind = if (mod == 3) .reg else .mem;
    const rm_reg = if (mod == 3) rm else 0;
    if (dir == .reg_rm) {
        insn.op0_kind = .reg;
        insn.op0_reg = reg;
        insn.op1_kind = rm_kind;
        insn.op1_reg = rm_reg;
    } else {
        insn.op0_kind = rm_kind;
        insn.op0_reg = rm_reg;
        if (dir == .rm_reg) {
            insn.op1_kind = .reg;
            insn.op1_reg = reg;
        }
    }
    return pos;
}

/// Read a full displacement, 2 bytes under a 67 prefix and 4 otherwise, into
/// `insn.mem_disp` and advance `pos` past it; false, changing nothing, when
/// `bytes` ends first.
inline fn readDisp(bytes: []const u8, pos: *usize, insn: *Instruction) bool {
    const p = pos.*;
    if (insn.address16) {
        if (p + 2 > bytes.len) return false;
        insn.mem_disp = std.mem.readInt(i16, bytes[p..][0..2], .little);
        pos.* = p + 2;
        return true;
    }
    if (p + 4 > bytes.len) return false;
    insn.mem_disp = std.mem.readInt(i32, bytes[p..][0..4], .little);
    pos.* = p + 4;
    return true;
}

/// Read a zero-extended immediate of `size` into `insn.imm`, as `readDisp`.
inline fn readImm(bytes: []const u8, pos: *usize, size: OpSize, insn: *Instruction) bool {
    const p = pos.*;
    switch (size) {
        .byte => {
            if (p >= bytes.len) return false;
            insn.imm = bytes[p];
            pos.* = p + 1;
        },
        .word => {
            if (p + 2 > bytes.len) return false;
            insn.imm = std.mem.readInt(u16, bytes[p..][0..2], .little);
            pos.* = p + 2;
        },
        .dword => {
            if (p + 4 > bytes.len) return false;
            insn.imm = std.mem.readInt(u32, bytes[p..][0..4], .little);
            pos.* = p + 4;
        },
    }
    return true;
}

/// `readImm`, sign-extended from `size` to 32 bits.
inline fn readSignedImm(bytes: []const u8, pos: *usize, size: OpSize, insn: *Instruction) bool {
    const p = pos.*;
    switch (size) {
        .byte => {
            if (p >= bytes.len) return false;
            insn.imm = @bitCast(@as(i32, @as(i8, @bitCast(bytes[p]))));
            pos.* = p + 1;
        },
        .word => {
            if (p + 2 > bytes.len) return false;
            insn.imm = @bitCast(@as(i32, std.mem.readInt(i16, bytes[p..][0..2], .little)));
            pos.* = p + 2;
        },
        .dword => {
            if (p + 4 > bytes.len) return false;
            insn.imm = std.mem.readInt(u32, bytes[p..][0..4], .little);
            pos.* = p + 4;
        },
    }
    return true;
}

// Tests

const testing = std.testing;

test "decode: NOP (0x90)" {
    const insn = decode(&.{0x90});
    try testing.expectEqual(@as(u16, 0x90), insn.opcode);
    try testing.expectEqual(@as(u8, 1), insn.length);
}

test "decode: truncated instruction streams decode defensively" {
    // The decoder must never read past the slice or panic: it consumes what
    // is present, reports that as `length`, and leaves missing operands at
    // their defaults.
    const empty = decode(&.{});
    try testing.expectEqual(@as(u8, 0), empty.length);

    // Prefix byte with nothing after it.
    const prefix_only = decode(&.{0x66});
    try testing.expectEqual(@as(u8, 1), prefix_only.length);

    // 0x0F escape with no second opcode byte.
    const lone_escape = decode(&.{0x0F});
    try testing.expectEqual(@as(u8, 1), lone_escape.length);

    // MOV EAX, imm32 truncated mid-immediate: no immediate consumed.
    const trunc_imm = decode(&.{ 0xB8, 0x78, 0x56 });
    try testing.expectEqual(@as(u16, 0xB8), trunc_imm.opcode);
    try testing.expectEqual(@as(u32, 0), trunc_imm.imm);
    try testing.expectEqual(@as(u8, 1), trunc_imm.length);

    // Opcode that needs a ModR/M byte with none present.
    const no_modrm = decode(&.{0x83});
    try testing.expectEqual(@as(u16, 0x83), no_modrm.opcode);
    try testing.expectEqual(@as(u8, 1), no_modrm.length);

    // A prefix run longer than one instruction: the length stays inside the
    // 15-byte encoding limit. The JIT and the block scan add this length to a
    // section offset.
    var prefix_run: [300]u8 = undefined;
    for (&prefix_run) |*byte| byte.* = 0x66;
    const run = decode(&prefix_run);
    // Exactly max_insn_len, not merely <=: 15 prefixes are consumed, the
    // 16th byte is taken as the (unknown) opcode, then the clamp at the end
    // of decode() pulls pos back to the cap. Any other length would desync the
    // next EIP.
    try testing.expectEqual(max_insn_len, run.length);
    try testing.expectEqual(@as(u16, 0x66), run.opcode);
}

test "decode: MOV EAX, imm32 (B8 + dword)" {
    const insn = decode(&.{ 0xB8, 0x78, 0x56, 0x34, 0x12 });
    try testing.expectEqual(@as(u16, 0xB8), insn.opcode);
    try testing.expectEqual(@as(u32, 0x12345678), insn.imm);
    try testing.expectEqual(@as(u8, 5), insn.length);
}

test "decode: PUSH EBP (0x55)" {
    const insn = decode(&.{0x55});
    try testing.expectEqual(@as(u16, 0x55), insn.opcode);
    try testing.expectEqual(@as(u8, 1), insn.length);
    try testing.expectEqual(OpKind.reg, insn.op0_kind);
    try testing.expectEqual(@as(u3, 5), insn.op0_reg);
}

test "decode: MOV EBP, ESP (89 E5 = mov r/m32, reg32)" {
    const insn = decode(&.{ 0x89, 0xE5 });
    try testing.expectEqual(@as(u16, 0x89), insn.opcode);
    try testing.expectEqual(@as(u8, 2), insn.length);
    // mod=11, reg=esp(4), rm=ebp(5)
    try testing.expectEqual(OpKind.reg, insn.op0_kind);
    try testing.expectEqual(@as(u3, 5), insn.op0_reg); // destination = EBP
    try testing.expectEqual(OpKind.reg, insn.op1_kind);
    try testing.expectEqual(@as(u3, 4), insn.op1_reg); // source = ESP
}

test "decode: SUB ESP, 0x10 (83 EC 10)" {
    const insn = decode(&.{ 0x83, 0xEC, 0x10 });
    try testing.expectEqual(@as(u16, 0x83), insn.opcode);
    try testing.expectEqual(@as(u8, 3), insn.length);
    try testing.expectEqual(OpKind.reg, insn.op0_kind);
    try testing.expectEqual(@as(u3, 4), insn.op0_reg); // ESP
    try testing.expectEqual(@as(u32, 0x10), insn.imm);
}

test "decode: signed byte immediates preserve their 32-bit values" {
    for (0..256) |value| {
        const byte: u8 = @intCast(value);
        const expected: u32 = if (value < 128) byte else 0xFFFFFF00 | @as(u32, byte);
        const push = decode(&.{ 0x6A, byte });
        const sub = decode(&.{ 0x83, 0xEC, byte });
        const imul = decode(&.{ 0x6B, 0xC0, byte });
        try testing.expectEqual(expected, push.imm);
        try testing.expectEqual(expected, sub.imm);
        try testing.expectEqual(expected, imul.imm);
    }
}

test "decode: segment overrides preserve register encodings" {
    const prefixes = [_]u8{ 0x26, 0x2E, 0x36, 0x3E, 0x64, 0x65 };
    for (prefixes, 0..) |prefix, index| {
        const insn = decode(&.{ prefix, 0xA1, 0x00, 0x00, 0x00, 0x00 });
        const expected: u3 = @intCast(index);
        try testing.expectEqual(expected, @backingInt(insn.seg_override.?));
        try testing.expectEqual(expected, @backingInt(insn.mem_seg));
        try testing.expectEqual(@as(u8, 6), insn.length);
    }
}

test "decode: CALL rel32 (E8 xx xx xx xx)" {
    const insn = decode(&.{ 0xE8, 0x10, 0x00, 0x00, 0x00 });
    try testing.expectEqual(@as(u16, 0xE8), insn.opcode);
    try testing.expectEqual(@as(u8, 5), insn.length);
    try testing.expectEqual(OpKind.rel, insn.op0_kind);
    try testing.expectEqual(@as(u32, 0x10), insn.imm);
}

test "decode: JE rel8 (74 xx)" {
    const insn = decode(&.{ 0x74, 0xFE }); // JE -2
    try testing.expectEqual(@as(u16, 0x74), insn.opcode);
    try testing.expectEqual(@as(u8, 2), insn.length);
    try testing.expectEqual(OpKind.rel, insn.op0_kind);
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -2))), insn.imm);
}

test "decode: FS segment override (64 A1 xx)" {
    const insn = decode(&.{ 0x64, 0xA1, 0x00, 0x00, 0x00, 0x00 });
    try testing.expectEqual(@as(u16, 0xA1), insn.opcode);
    try testing.expectEqual(Segment.fs, insn.seg_override.?);
    try testing.expectEqual(@as(u8, 6), insn.length);
}

test "decode: MOV [EBP-4], EAX (89 45 FC)" {
    const insn = decode(&.{ 0x89, 0x45, 0xFC });
    try testing.expectEqual(@as(u16, 0x89), insn.opcode);
    try testing.expectEqual(@as(u8, 3), insn.length);
    // operands[0] = mem [EBP-4], operands[1] = reg EAX(0)
    // 0x89 is rm_reg: op0 = r/m (mem), op1 = reg
    // modrm = 0x45 = mod=01, reg=000(EAX), rm=101(EBP)
    try testing.expectEqual(OpKind.mem, insn.op0_kind);
    try testing.expectEqual(@as(u4, 5), insn.mem_base); // EBP
    try testing.expectEqual(@as(i32, -4), insn.mem_disp);
    try testing.expectEqual(OpKind.reg, insn.op1_kind);
    try testing.expectEqual(@as(u3, 0), insn.op1_reg); // EAX
}

test "decode: SIB addressing [EAX + ECX*4 + 0x10]" {
    // MOV EAX, [EAX + ECX*4 + 0x10]  =>  8B 44 88 10
    // 8B = MOV reg, r/m32 (reg_rm)
    // modrm = 0x44 = mod=01, reg=000(EAX), rm=100(SIB)
    // SIB = 0x88 = scale=10(4), index=001(ECX), base=000(EAX)
    // disp8 = 0x10
    const insn = decode(&.{ 0x8B, 0x44, 0x88, 0x10 });
    try testing.expectEqual(@as(u16, 0x8B), insn.opcode);
    try testing.expectEqual(@as(u8, 4), insn.length);
    try testing.expectEqual(OpKind.reg, insn.op0_kind);
    try testing.expectEqual(@as(u3, 0), insn.op0_reg); // dest = EAX
    try testing.expectEqual(OpKind.mem, insn.op1_kind);
    try testing.expectEqual(@as(u4, 0), insn.mem_base); // EAX
    try testing.expectEqual(@as(u4, 1), insn.mem_index); // ECX
    try testing.expectEqual(@as(u2, 2), insn.mem_scale); // *4
    try testing.expectEqual(@as(i32, 0x10), insn.mem_disp);
}

test "decode: MOVZX (0F B6)" {
    const insn = decode(&.{ 0x0F, 0xB6, 0xC1 }); // MOVZX EAX, CL
    try testing.expectEqual(@as(u16, 0x0FB6), insn.opcode);
    try testing.expectEqual(@as(u8, 3), insn.length);
    try testing.expectEqual(OpKind.reg, insn.op0_kind);
    try testing.expectEqual(@as(u3, 0), insn.op0_reg); // EAX
    try testing.expectEqual(OpKind.reg, insn.op1_kind);
    try testing.expectEqual(@as(u3, 1), insn.op1_reg); // CL (reg index)
}

test "decode: packed opcode tables stay L1-resident and handle all 512 opcodes and truncations" {
    try testing.expectEqual(@as(usize, 2), @sizeOf(OpcodeDesc));
    try testing.expectEqual(@as(usize, 512), @sizeOf(@TypeOf(opcode_table_1)));
    try testing.expectEqual(@as(usize, 512), @sizeOf(@TypeOf(opcode_table_2)));

    // Verify 16-bit signed displacement and 16-bit signed immediate decoding under 0x67 / 0x66.
    const disp16 = decode(&.{ 0x67, 0x8B, 0x06, 0xFE, 0xFF }); // mov eax, [0xFFFE]
    try testing.expectEqual(@as(u8, 5), disp16.length);
    try testing.expectEqual(@as(i32, -2), disp16.mem_disp);
    const rel16 = decode(&.{ 0x66, 0xE9, 0xFC, 0xFF }); // jmp rel16 (-4)
    try testing.expectEqual(@as(u8, 4), rel16.length);
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -4))), rel16.imm);
    try testing.expectEqual(OpKind.rel, rel16.op0_kind);

    // Exhaustive sanity sweep over every 1-byte and 0x0F 2-byte opcode at lengths 1..8.
    for (0..256) |op| {
        const b1 = [_]u8{ @intCast(op), 0xC0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 };
        const b2 = [_]u8{ 0x0F, @intCast(op), 0xC0, 0x11, 0x22, 0x33, 0x44, 0x55 };
        for (1..b1.len + 1) |len| {
            const d1 = decode(b1[0..len]);
            try testing.expect(d1.length <= len and d1.length <= max_insn_len);
            const d2 = decode(b2[0..len]);
            try testing.expect(d2.length <= len and d2.length <= max_insn_len);
        }
    }
}
