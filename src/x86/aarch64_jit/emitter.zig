//! ARM64 (AArch64) machine-code emitter and entry/exit trampoline for Tier 2 JIT.
//!
//! Register allocation inside compiled code:
//!   W0..W7   = guest EAX..EDI (zero-extended 32-bit)
//!   V0..V7   = guest XMM0..XMM7 (S/D/Q hardware FP & NEON)
//!   W9..W15  = scratch registers (X9..X15)
//!   W16, W17 = exit_reason, next_eip
//!   X19      = *JitState
//!   X20      = mem_ptr
//!   W21      = mem_limit
//!   W22      = mem_base
//!   W23      = writable_tail
//!   X24      = &state.wcode_bytes
//!   X25      = &state.table
//!   X26      = epilogue_addr
//!   W28      = fs_base

const std = @import("std");
const decoder = @import("../decoder.zig");
const state = @import("state.zig");

const Instruction = decoder.Instruction;
const AArch64Jit = state.AArch64Jit;
const ExitReason = state.ExitReason;

/// ARM64 condition codes (4-bit).
pub const Cond = enum(u4) {
    eq = 0x0,
    ne = 0x1,
    cs = 0x2, // HS / unsigned >= (ARM C=1)
    cc = 0x3, // LO / unsigned <  (ARM C=0)
    mi = 0x4, // N=1
    pl = 0x5, // N=0
    vs = 0x6, // V=1
    vc = 0x7, // V=0
    hi = 0x8, // unsigned >  (ARM C=1 && Z=0)
    ls = 0x9, // unsigned <= (ARM C=0 || Z=1)
    ge = 0xA, // signed >=
    lt = 0xB, // signed <
    gt = 0xC, // signed >
    le = 0xD, // signed <=
    al = 0xE,
};

pub const Emitter = struct {
    buf: []u8,
    pos: usize,
    overflow: bool = false,

    pub inline fn curAddr(self: *const Emitter) usize {
        return @intFromPtr(self.buf.ptr) + self.pos;
    }

    pub inline fn emit32(self: *Emitter, insn: u32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], insn, .little);
            self.pos += 4;
        } else {
            self.overflow = true;
        }
    }

    // --- Moves & Immediates ---

    pub fn movz32(self: *Emitter, rd: u5, imm16: u16, hw: u2) void {
        self.emit32(0x5280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movk32(self: *Emitter, rd: u5, imm16: u16, hw: u2) void {
        self.emit32(0x7280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movz64(self: *Emitter, rd: u5, imm16: u16, hw: u2) void {
        self.emit32(0xD280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movk64(self: *Emitter, rd: u5, imm16: u16, hw: u2) void {
        self.emit32(0xF280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub fn movImm32(self: *Emitter, rd: u5, val: u32) void {
        const lo: u16 = @truncate(val);
        const hi: u16 = @truncate(val >> 16);
        self.movz32(rd, lo, 0);
        if (hi != 0) self.movk32(rd, hi, 1);
    }

    pub fn movImm64(self: *Emitter, rd: u5, val: u64) void {
        const p0: u16 = @truncate(val);
        const p1: u16 = @truncate(val >> 16);
        const p2: u16 = @truncate(val >> 32);
        const p3: u16 = @truncate(val >> 48);
        self.movz64(rd, p0, 0);
        if (p1 != 0) self.movk64(rd, p1, 1);
        if (p2 != 0) self.movk64(rd, p2, 2);
        if (p3 != 0) self.movk64(rd, p3, 3);
    }

    pub fn movReg32(self: *Emitter, rd: u5, rm: u5) void {
        // ORR Wd, WZR, Wm
        self.emit32(0x2A00_03E0 | (@as(u32, rm) << 16) | rd);
    }

    pub fn movReg64(self: *Emitter, rd: u5, rm: u5) void {
        // ORR Xd, XZR, Xm
        self.emit32(0xAA00_03E0 | (@as(u32, rm) << 16) | rd);
    }

    // --- 32-bit & 64-bit Arithmetic / Logic ---

    pub fn addImm32(self: *Emitter, rd: u5, rn: u5, imm12: u12, set_flags: bool) void {
        const s: u32 = if (set_flags) (1 << 29) else 0;
        self.emit32(0x1100_0000 | s | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subImm32(self: *Emitter, rd: u5, rn: u5, imm12: u12, set_flags: bool) void {
        const s: u32 = if (set_flags) (1 << 29) else 0;
        self.emit32(0x5100_0000 | s | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn addReg32(self: *Emitter, rd: u5, rn: u5, rm: u5, shift_lsl: u5, set_flags: bool) void {
        const s: u32 = if (set_flags) (1 << 29) else 0;
        self.emit32(0x0B00_0000 | s | (@as(u32, rm) << 16) | (@as(u32, shift_lsl) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subReg32(self: *Emitter, rd: u5, rn: u5, rm: u5, shift_lsl: u5, set_flags: bool) void {
        const s: u32 = if (set_flags) (1 << 29) else 0;
        self.emit32(0x4B00_0000 | s | (@as(u32, rm) << 16) | (@as(u32, shift_lsl) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn addReg64(self: *Emitter, rd: u5, rn: u5, rm: u5, shift_lsl: u6) void {
        self.emit32(0x8B00_0000 | (@as(u32, rm) << 16) | (@as(u32, shift_lsl) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn cmpReg32(self: *Emitter, rn: u5, rm: u5) void {
        self.subReg32(31, rn, rm, 0, true);
    }

    pub fn cmpImm32(self: *Emitter, rn: u5, imm12: u12) void {
        self.subImm32(31, rn, imm12, true);
    }

    pub fn adcReg32(self: *Emitter, rd: u5, rn: u5, rm: u5, set_flags: bool) void {
        const s: u32 = if (set_flags) (1 << 29) else 0;
        self.emit32(0x1A00_0000 | s | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn sbcReg32(self: *Emitter, rd: u5, rn: u5, rm: u5, set_flags: bool) void {
        const s: u32 = if (set_flags) (1 << 29) else 0;
        self.emit32(0x5A00_0000 | s | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn andReg32(self: *Emitter, rd: u5, rn: u5, rm: u5, set_flags: bool) void {
        const opc: u32 = if (set_flags) 0x6A00_0000 else 0x0A00_0000;
        self.emit32(opc | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn orrReg32(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        self.emit32(0x2A00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn eorReg32(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        self.emit32(0x4A00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn mvnReg32(self: *Emitter, rd: u5, rm: u5) void {
        // ORN Wd, WZR, Wm
        self.emit32(0x2A20_03E0 | (@as(u32, rm) << 16) | rd);
    }

    pub fn tstReg32(self: *Emitter, rn: u5, rm: u5) void {
        self.andReg32(31, rn, rm, true);
    }

    pub fn mul32(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        // MADD Wd, Wn, Wm, WZR
        self.emit32(0x1B00_7C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn umull(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        self.emit32(0x9BA0_7C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn smull(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        self.emit32(0x9B20_7C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn udiv32(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        self.emit32(0x1AC0_0800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn sdiv32(self: *Emitter, rd: u5, rn: u5, rm: u5) void {
        self.emit32(0x1AC0_0C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn msub32(self: *Emitter, rd: u5, rn: u5, rm: u5, ra: u5) void {
        self.emit32(0x1B00_8000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) | (@as(u32, rn) << 5) | rd);
    }

    // --- Shifts, Bitfields, Rev, CSEL ---

    pub fn ubfm32(self: *Emitter, rd: u5, rn: u5, immr: u5, imms: u5) void {
        self.emit32(0x5300_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn sbfm32(self: *Emitter, rd: u5, rn: u5, immr: u5, imms: u5) void {
        self.emit32(0x1300_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn bfm32(self: *Emitter, rd: u5, rn: u5, immr: u5, imms: u5) void {
        self.emit32(0x3300_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn lslImm32(self: *Emitter, rd: u5, rn: u5, shift: u5) void {
        if (shift == 0) {
            if (rd != rn) self.movReg32(rd, rn);
            return;
        }
        self.ubfm32(rd, rn, 0 -% shift, 31 - shift);
    }

    pub fn lsrImm32(self: *Emitter, rd: u5, rn: u5, shift: u5) void {
        self.ubfm32(rd, rn, shift, 31);
    }

    pub fn asrImm32(self: *Emitter, rd: u5, rn: u5, shift: u5) void {
        self.sbfm32(rd, rn, shift, 31);
    }

    pub fn rorImm32(self: *Emitter, rd: u5, rn: u5, shift: u5) void {
        self.emit32(0x1380_0000 | (@as(u32, rn) << 16) | (@as(u32, shift) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn shiftReg32(self: *Emitter, op2: u2, rd: u5, rn: u5, rm: u5) void {
        // op2: 0=LSLV, 1=LSRV, 2=ASRV, 3=RORV
        self.emit32(0x1AC0_2000 | (@as(u32, rm) << 16) | (@as(u32, op2) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn lsrImm64(self: *Emitter, rd: u5, rn: u5, shift: u6) void {
        self.emit32(0xD340_FC00 | (@as(u32, shift) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn rev32(self: *Emitter, rd: u5, rn: u5) void {
        self.emit32(0x5AC0_0800 | (@as(u32, rn) << 5) | rd);
    }

    pub fn rbit32(self: *Emitter, rd: u5, rn: u5) void {
        self.emit32(0x5AC0_0000 | (@as(u32, rn) << 5) | rd);
    }

    pub fn clz32(self: *Emitter, rd: u5, rn: u5) void {
        self.emit32(0x5AC0_1000 | (@as(u32, rn) << 5) | rd);
    }

    pub fn csel32(self: *Emitter, rd: u5, rn: u5, rm: u5, cond: Cond) void {
        self.emit32(0x1A80_0000 | (@as(u32, rm) << 16) | (@as(u32, @backingInt(cond)) << 12) | (@as(u32, rn) << 5) | rd);
    }

    pub fn cset32(self: *Emitter, rd: u5, cond: Cond) void {
        const inv: u4 = @backingInt(cond) ^ 1;
        self.emit32(0x1A9F_07E0 | (@as(u32, inv) << 12) | rd);
    }

    // --- NZCV system register ---

    pub fn mrsNzcv(self: *Emitter, rt: u5) void {
        self.emit32(0xD53B_4200 | @as(u32, rt));
    }

    pub fn msrNzcv(self: *Emitter, rt: u5) void {
        self.emit32(0xD51B_4200 | @as(u32, rt));
    }

    /// Flips the ARM64 Carry flag (bit 29 of NZCV) using scratch `X15`.
    pub fn invertCarry(self: *Emitter) void {
        self.mrsNzcv(15);
        // EOR X15, X15, #(1 << 29): N=1, immr=35 (64-29), imms=0
        self.emit32(0xD240_0000 | (1 << 22) | (35 << 16) | (0 << 10) | (15 << 5) | 15);
        self.msrNzcv(15);
    }

    // --- Memory Loads & Stores ---

    pub fn ldr32Off(self: *Emitter, rt: u5, rn: u5, byte_off: u32) void {
        const imm12: u12 = @intCast(byte_off >> 2);
        self.emit32(0xB940_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn str32Off(self: *Emitter, rt: u5, rn: u5, byte_off: u32) void {
        const imm12: u12 = @intCast(byte_off >> 2);
        self.emit32(0xB900_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldr64Off(self: *Emitter, rt: u5, rn: u5, byte_off: u32) void {
        const imm12: u12 = @intCast(byte_off >> 3);
        self.emit32(0xF940_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn str64Off(self: *Emitter, rt: u5, rn: u5, byte_off: u32) void {
        const imm12: u12 = @intCast(byte_off >> 3);
        self.emit32(0xF900_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldrQOff(self: *Emitter, vt: u5, rn: u5, byte_off: u32) void {
        const imm12: u12 = @intCast(byte_off >> 4);
        self.emit32(0x3DC0_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | vt);
    }

    pub fn strQOff(self: *Emitter, vt: u5, rn: u5, byte_off: u32) void {
        const imm12: u12 = @intCast(byte_off >> 4);
        self.emit32(0x3D80_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | vt);
    }

    // Register-indexed `[Xn, Xm]` (LSL #0, option=0b011)
    pub fn ldrbReg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0x3860_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn strbReg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0x3820_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn ldrsbReg32(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0x38E0_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn ldrhReg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0x7860_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn strhReg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0x7820_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn ldrshReg32(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0x78E0_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn ldr32Reg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0xB860_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn str32Reg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0xB820_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn ldr64Reg(self: *Emitter, rt: u5, rn: u5, rm: u5) void {
        self.emit32(0xF860_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }
    pub fn ldrSReg(self: *Emitter, vt: u5, rn: u5, rm: u5) void {
        self.emit32(0xBC60_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | vt);
    }
    pub fn strSReg(self: *Emitter, vt: u5, rn: u5, rm: u5) void {
        self.emit32(0xBC20_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | vt);
    }
    pub fn ldrDReg(self: *Emitter, vt: u5, rn: u5, rm: u5) void {
        self.emit32(0xFC60_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | vt);
    }
    pub fn strDReg(self: *Emitter, vt: u5, rn: u5, rm: u5) void {
        self.emit32(0xFC20_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | vt);
    }
    pub fn ldrQReg(self: *Emitter, vt: u5, rn: u5, rm: u5) void {
        self.emit32(0x3CE0_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | vt);
    }
    pub fn strQReg(self: *Emitter, vt: u5, rn: u5, rm: u5) void {
        self.emit32(0x3CA0_6800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | vt);
    }

    // --- Scalar & Vector FP / NEON ---

    pub fn fpScalarBin(self: *Emitter, ftype: u1, op: u2, vd: u5, vn: u5, vm: u5) void {
        // op: 0=FMUL, 1=FDIV, 2=FADD, 3=FSUB
        self.emit32(0x1E20_0800 | (@as(u32, ftype) << 22) | (@as(u32, vm) << 16) | (@as(u32, op) << 12) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fpScalarSqrt(self: *Emitter, ftype: u1, vd: u5, vn: u5) void {
        self.emit32(0x1E21_C000 | (@as(u32, ftype) << 22) | (@as(u32, vn) << 5) | vd);
    }

    pub fn fpScalarCmp(self: *Emitter, ftype: u1, vn: u5, vm: u5) void {
        self.emit32(0x1E20_2000 | (@as(u32, ftype) << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5));
    }

    pub fn fpScalarMov(self: *Emitter, ftype: u1, vd: u5, vn: u5) void {
        self.emit32(0x1E20_4000 | (@as(u32, ftype) << 22) | (@as(u32, vn) << 5) | vd);
    }

    pub fn scvtf32(self: *Emitter, ftype: u1, vd: u5, rn: u5) void {
        self.emit32(0x1E22_0000 | (@as(u32, ftype) << 22) | (@as(u32, rn) << 5) | vd);
    }

    pub fn fcvtzs32(self: *Emitter, ftype: u1, rd: u5, vn: u5) void {
        self.emit32(0x1E38_0000 | (@as(u32, ftype) << 22) | (@as(u32, vn) << 5) | rd);
    }

    pub fn fcvtS2D(self: *Emitter, vd: u5, vn: u5) void {
        self.emit32(0x1E22_C000 | (@as(u32, vn) << 5) | vd);
    }

    pub fn fcvtD2S(self: *Emitter, vd: u5, vn: u5) void {
        self.emit32(0x1E62_4000 | (@as(u32, vn) << 5) | vd);
    }

    pub fn vecMov16B(self: *Emitter, vd: u5, vn: u5) void {
        self.emit32(0x4EA0_1C00 | (@as(u32, vn) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn vecBitwise16B(self: *Emitter, kind: u2, vd: u5, vn: u5, vm: u5) void {
        // 0=EOR, 1=AND, 2=ORR, 3=BIC (vn & ~vm)
        const base: u32 = switch (kind) {
            0 => 0x6E20_1C00,
            1 => 0x4E20_1C00,
            2 => 0x4EA0_1C00,
            3 => 0x4E60_1C00,
        };
        self.emit32(base | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn vecFpBin(self: *Emitter, is_f64: bool, op: u2, vd: u5, vn: u5, vm: u5) void {
        // op: 0=FADD, 1=FSUB, 2=FMUL, 3=FDIV
        const sz: u32 = if (is_f64) (1 << 22) else 0;
        const base: u32 = switch (op) {
            0 => 0x4E20_D400,
            1 => 0x4EA0_D400,
            2 => 0x6E20_DC00,
            3 => 0x6E20_FC00,
        };
        self.emit32(base | sz | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    pub fn vecFpSqrt(self: *Emitter, is_f64: bool, vd: u5, vn: u5) void {
        const sz: u32 = if (is_f64) (1 << 22) else 0;
        self.emit32(0x6EA1_F800 | sz | (@as(u32, vn) << 5) | vd);
    }

    /// Copies low 32 or 64 bits of `vn` into `vd` preserving upper lanes (`INS Vd.S[0], Vn.S[0]` / `D[0]`).
    pub fn vecInsLow(self: *Emitter, is_64: bool, vd: u5, vn: u5) void {
        // INS Vd.S[0], Vn.S[0]: 0x6E04_0400; INS Vd.D[0], Vn.D[0]: 0x6E08_0400
        const base: u32 = if (is_64) 0x6E08_0400 else 0x6E04_0400;
        self.emit32(base | (@as(u32, vn) << 5) | vd);
    }

    /// `FMOV Sd, Wn` (zero-extends low 32 bits into 128-bit `Vd`).
    pub fn fmovSFromW(self: *Emitter, vd: u5, rn: u5) void {
        self.emit32(0x1E27_0000 | (@as(u32, rn) << 5) | vd);
    }

    /// `FMOV Wd, Sn`.
    pub fn fmovWFromS(self: *Emitter, rd: u5, vn: u5) void {
        self.emit32(0x1E26_0000 | (@as(u32, vn) << 5) | rd);
    }

    /// `ZIP1 Vd.<T>, Vn.<T>, Vm.<T>` (`size`: 0=16B, 1=8H, 2=4S).
    pub fn vecZip1(self: *Emitter, size: u2, vd: u5, vn: u5, vm: u5) void {
        self.emit32(0x4E00_3800 | (@as(u32, size) << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    /// `ZIP2 Vd.<T>, Vn.<T>, Vm.<T>` (`size`: 0=16B, 1=8H, 2=4S).
    pub fn vecZip2(self: *Emitter, size: u2, vd: u5, vn: u5, vm: u5) void {
        self.emit32(0x4E00_7800 | (@as(u32, size) << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    /// `ADD`/`SUB Vd.<T>, Vn.<T>, Vm.<T>` (`size`: 0=16B, 1=8H, 2=4S).
    pub fn vecIntAddSub(self: *Emitter, is_sub: bool, size: u2, vd: u5, vn: u5, vm: u5) void {
        const base: u32 = if (is_sub) 0x6E20_8400 else 0x4E20_8400;
        self.emit32(base | (@as(u32, size) << 22) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
    }

    /// `SSHR`/`USHR`/`SHL Vd.4S, Vn.4S, #shift` (`shift` in 1..31).
    pub fn vecShift4S(self: *Emitter, kind: enum { sshr, ushr, shl }, vd: u5, vn: u5, shift: u5) void {
        const enc: u32 = switch (kind) {
            .sshr => 0x4F00_0400 | (@as(u32, 64 - @as(u32, shift)) << 16),
            .ushr => 0x6F00_0400 | (@as(u32, 64 - @as(u32, shift)) << 16),
            .shl => 0x4F00_5400 | (@as(u32, 32 + @as(u32, shift)) << 16),
        };
        self.emit32(enc | (@as(u32, vn) << 5) | vd);
    }

    /// `INS Vd.S[dst_lane], Vn.S[src_lane]` (4-lane 32-bit shuffle building block).
    pub fn vecInsLaneS(self: *Emitter, vd: u5, dst_lane: u2, vn: u5, src_lane: u2) void {
        // imm5 = (dst_lane << 3) | 0b00100; imm4 = src_lane << 2
        const imm5: u32 = (@as(u32, dst_lane) << 3) | 4;
        const imm4: u32 = @as(u32, src_lane) << 2;
        self.emit32(0x6E00_0400 | (imm5 << 16) | (imm4 << 11) | (@as(u32, vn) << 5) | vd);
    }

    // --- Branches & Patching ---

    pub fn bTo(self: *Emitter, target_addr: usize) void {
        const delta: i64 = @as(i64, @intCast(target_addr)) - @as(i64, @intCast(self.curAddr()));
        const imm26: u32 = @as(u32, @bitCast(@as(i32, @intCast(delta >> 2)))) & 0x03FF_FFFF;
        self.emit32(0x1400_0000 | imm26);
    }

    pub fn bCondTo(self: *Emitter, cond: Cond, target_addr: usize) void {
        const delta: i64 = @as(i64, @intCast(target_addr)) - @as(i64, @intCast(self.curAddr()));
        const imm19: u32 = @as(u32, @bitCast(@as(i32, @intCast(delta >> 2)))) & 0x7_FFFF;
        self.emit32(0x5400_0000 | (imm19 << 5) | @backingInt(cond));
    }

    pub fn bPlaceholder(self: *Emitter) usize {
        const site = self.pos;
        self.emit32(0x1400_0000);
        return site;
    }

    pub fn bCondPlaceholder(self: *Emitter, cond: Cond) usize {
        const site = self.pos;
        self.emit32(0x5400_0000 | @as(u32, @backingInt(cond)));
        return site;
    }

    pub fn cbzPlaceholder(self: *Emitter, rt: u5, is_nz: bool, is_64: bool) usize {
        const site = self.pos;
        const sf: u32 = if (is_64) (1 << 31) else 0;
        const op: u32 = if (is_nz) (1 << 24) else 0;
        self.emit32(sf | 0x3400_0000 | op | rt);
        return site;
    }

    pub fn patchBranchHere(self: *Emitter, site_off: usize) void {
        const target = self.curAddr();
        const site_addr = @intFromPtr(self.buf.ptr) + site_off;
        const delta: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(site_addr));
        const word_delta: i32 = @intCast(delta >> 2);
        const orig = std.mem.readInt(u32, self.buf[site_off..][0..4], .little);
        const patched: u32 = if ((orig & 0xFC00_0000) == 0x1400_0000)
            0x1400_0000 | (@as(u32, @bitCast(word_delta)) & 0x03FF_FFFF)
        else
            (orig & 0xFF00_001F) | ((@as(u32, @bitCast(word_delta)) & 0x7_FFFF) << 5);
        std.mem.writeInt(u32, self.buf[site_off..][0..4], patched, .little);
    }

    pub fn br(self: *Emitter, rn: u5) void {
        self.emit32(0xD61F_0000 | (@as(u32, rn) << 5));
    }

    pub fn ret(self: *Emitter) void {
        self.emit32(0xD65F_03C0);
    }

    // --- Stack Pair Save/Restore ---

    pub fn stpPre64(self: *Emitter, rt: u5, rt2: u5, rn: u5, imm_bytes: i10) void {
        const imm7: u32 = @as(u32, @bitCast(@as(i32, imm_bytes >> 3))) & 0x7F;
        self.emit32(0xA980_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn stpOff64(self: *Emitter, rt: u5, rt2: u5, rn: u5, imm_bytes: i10) void {
        const imm7: u32 = @as(u32, @bitCast(@as(i32, imm_bytes >> 3))) & 0x7F;
        self.emit32(0xA900_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldpOff64(self: *Emitter, rt: u5, rt2: u5, rn: u5, imm_bytes: i10) void {
        const imm7: u32 = @as(u32, @bitCast(@as(i32, imm_bytes >> 3))) & 0x7F;
        self.emit32(0xA940_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldpPost64(self: *Emitter, rt: u5, rt2: u5, rn: u5, imm_bytes: i10) void {
        const imm7: u32 = @as(u32, @bitCast(@as(i32, imm_bytes >> 3))) & 0x7F;
        self.emit32(0xA8C0_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt);
    }

    /// Computes guest 32-bit effective address into `rd` without modifying NZCV.
    pub fn computeGuestEa(self: *Emitter, rd: u5, insn: *const Instruction) bool {
        if (insn.address16) return false;
        if (insn.mem_seg == .fs) {
            if (insn.mem_base != 0xF or insn.mem_index != 0xF) return false;
            if (insn.mem_disp == 0) {
                self.movReg32(rd, 28);
            } else {
                self.movImm32(14, @bitCast(insn.mem_disp));
                self.addReg32(rd, 28, 14, 0, false);
            }
            return true;
        }
        if (insn.mem_seg != .ds and insn.mem_seg != .ss and insn.mem_seg != .es) return false;

        const has_base = insn.mem_base != 0xF;
        const has_index = insn.mem_index != 0xF;
        const disp: u32 = @bitCast(insn.mem_disp);

        if (!has_base and !has_index) {
            self.movImm32(rd, disp);
            return true;
        }
        if (has_base and !has_index) {
            const b: u5 = @intCast(insn.mem_base);
            if (disp == 0) {
                self.movReg32(rd, b);
            } else if (insn.mem_disp > 0 and insn.mem_disp <= 4095) {
                self.addImm32(rd, b, @intCast(disp), false);
            } else if (insn.mem_disp < 0 and insn.mem_disp >= -4095) {
                self.subImm32(rd, b, @intCast(0 -% disp), false);
            } else {
                self.movImm32(14, disp);
                self.addReg32(rd, b, 14, 0, false);
            }
            return true;
        }
        if (has_base and has_index) {
            const b: u5 = @intCast(insn.mem_base);
            const idx: u5 = @intCast(insn.mem_index);
            self.addReg32(rd, b, idx, insn.mem_scale, false);
            if (disp != 0) {
                if (insn.mem_disp > 0 and insn.mem_disp <= 4095) {
                    self.addImm32(rd, rd, @intCast(disp), false);
                } else if (insn.mem_disp < 0 and insn.mem_disp >= -4095) {
                    self.subImm32(rd, rd, @intCast(0 -% disp), false);
                } else {
                    self.movImm32(14, disp);
                    self.addReg32(rd, rd, 14, 0, false);
                }
            }
            return true;
        }
        // !has_base and has_index
        const idx: u5 = @intCast(insn.mem_index);
        if (insn.mem_scale == 0) {
            if (disp == 0) {
                self.movReg32(rd, idx);
            } else {
                self.movImm32(14, disp);
                self.addReg32(rd, idx, 14, 0, false);
            }
        } else {
            self.lslImm32(rd, idx, insn.mem_scale);
            if (disp != 0) {
                self.movImm32(14, disp);
                self.addReg32(rd, rd, 14, 0, false);
            }
        }
        return true;
    }

    /// Emits flag-preserving inline hash-table dispatch for guest EIP in `W17`.
    pub fn emitIndirectDispatch(self: *Emitter) void {
        comptime std.debug.assert(state.TABLE_BITS >= 1 and state.TABLE_BITS <= 16);
        self.mrsNzcv(15);
        // W9 = (W17 * 0x9E37_79B1) >> (32 - TABLE_BITS) (in 0..TABLE_MASK, zero-extended to X9)
        self.movImm32(10, 0x9E37_79B1);
        self.mul32(9, 17, 10);
        self.lsrImm32(9, 9, 32 - state.TABLE_BITS);
        // X11 = &table[slot] (16-byte TableEntry -> X9 << 4)
        self.addReg64(11, 25, 9, 4);
        self.ldr32Off(12, 11, 0); // entry.eip
        self.cmpReg32(12, 17);
        const miss0 = self.bCondPlaceholder(.ne);
        self.ldr64Off(12, 11, 8); // entry.code
        const miss1 = self.cbzPlaceholder(12, false, true);
        self.msrNzcv(15);
        self.br(12);
        self.patchBranchHere(miss0);
        self.patchBranchHere(miss1);
        self.msrNzcv(15);
        self.movImm32(16, @backingInt(ExitReason.dispatch));
        self.br(26);
    }
};

/// Emits the AArch64 C-ABI trampoline and epilogue at the start of `self.slab`.
/// Signature: `fn(state: *JitState, target: usize, wcode_ptr: usize, table_ptr: usize, epilogue: usize)`
pub fn emitTrampolineAndEpilogue(self: *AArch64Jit) void {
    var e = Emitter{ .buf = self.slab, .pos = 0 };
    const tramp_addr = e.curAddr();

    // Save callee-saved X19..X30 (12 regs = 96 bytes) on host stack.
    e.stpPre64(29, 30, 31, -96);
    e.stpOff64(19, 20, 31, 16);
    e.stpOff64(21, 22, 31, 32);
    e.stpOff64(23, 24, 31, 48);
    e.stpOff64(25, 26, 31, 64);
    e.stpOff64(27, 28, 31, 80);

    // Pin runtime pointers in callee-saved registers.
    e.movReg64(19, 0); // X19 = *JitState
    e.movReg64(15, 1); // X15 = entry_code target
    e.movReg64(24, 2); // X24 = &state.wcode_bytes
    e.movReg64(25, 3); // X25 = &state.table
    e.movReg64(26, 4); // X26 = epilogue_addr

    e.ldr64Off(20, 19, state.OFF_MEM_PTR);
    e.ldr32Off(21, 19, state.OFF_MEM_LIMIT);
    e.ldr32Off(22, 19, state.OFF_MEM_BASE);
    e.ldr32Off(23, 19, state.OFF_WRITABLE_TAIL);
    e.ldr32Off(27, 19, state.OFF_W0_START);
    e.ldr32Off(28, 19, state.OFF_FS_BASE);

    // Load guest XMM0..7 -> V0..V7
    for (0..8) |i| {
        e.ldrQOff(@intCast(i), 19, state.OFF_XMM + @as(u32, @intCast(i * 16)));
    }
    // Load guest NZCV
    e.ldr32Off(9, 19, state.OFF_NZCV);
    e.msrNzcv(9);
    // Load guest GPRs EAX..EDI -> W0..W7
    for (0..8) |i| {
        e.ldr32Off(@intCast(i), 19, state.OFF_GPRS + @as(u32, @intCast(i * 4)));
    }
    e.br(15);

    // Epilogue: W16 = exit_reason, W17 = next_eip
    const epi_addr = e.curAddr();
    for (0..8) |i| {
        e.str32Off(@intCast(i), 19, state.OFF_GPRS + @as(u32, @intCast(i * 4)));
    }
    e.mrsNzcv(9);
    e.str32Off(9, 19, state.OFF_NZCV);
    e.str32Off(16, 19, state.OFF_EXIT_REASON);
    e.str32Off(17, 19, state.OFF_NEXT_EIP);
    for (0..8) |i| {
        e.strQOff(@intCast(i), 19, state.OFF_XMM + @as(u32, @intCast(i * 16)));
    }

    // Restore callee-saved X19..X30 and return.
    e.ldpOff64(19, 20, 31, 16);
    e.ldpOff64(21, 22, 31, 32);
    e.ldpOff64(23, 24, 31, 48);
    e.ldpOff64(25, 26, 31, 64);
    e.ldpOff64(27, 28, 31, 80);
    e.ldpPost64(29, 30, 31, 96);
    e.ret();

    self.trampoline = @ptrFromInt(tramp_addr);
    self.epilogue_addr = epi_addr;
    self.pos = 512;
}
