//! x86_64 machine-code emitter and entry/exit trampoline for Tier 2 native JIT.

const std = @import("std");
const decoder = @import("../decoder.zig");
const state = @import("state.zig");

const Instruction = decoder.Instruction;
const NativeJit = state.NativeJit;
const ExitReason = state.ExitReason;
const TABLE_MASK = state.TABLE_MASK;
const OFF_GPRS = state.OFF_GPRS;
const OFF_EFLAGS = state.OFF_EFLAGS;
const OFF_EXIT_REASON = state.OFF_EXIT_REASON;
const OFF_NEXT_EIP = state.OFF_NEXT_EIP;
const OFF_HOST_MXCSR = state.OFF_HOST_MXCSR;
const OFF_FXSAVE = state.OFF_FXSAVE;
const OFF_FS_BASE = state.OFF_FS_BASE;
const OFF_TABLE = state.OFF_TABLE;

/// Maps guest x86-32 register index (0..7) to host x86_64 register number.
/// EAX..EBX -> 0..3, ESP -> R8 (8), EBP -> R9 (9), ESI -> 6, EDI -> 7.
/// None of the mapped registers have low-3 bits equal to 4 (RSP/R12) or 5 (RBP/R13).
pub inline fn g2h(reg: u3) u4 {
    return switch (reg) {
        0 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 8,
        5 => 9,
        6 => 6,
        7 => 7,
    };
}

// --- x86_64 Machine Code Emitter ---

pub const Emitter = struct {
    buf: []u8,
    pos: usize,
    overflow: bool = false,

    pub inline fn curAddr(self: *const Emitter) usize {
        return @intFromPtr(self.buf.ptr) + self.pos;
    }

    pub inline fn b1(self: *Emitter, byte: u8) void {
        if (self.pos < self.buf.len) {
            self.buf[self.pos] = byte;
            self.pos += 1;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn b(self: *Emitter, bytes: []const u8) void {
        if (self.pos + bytes.len <= self.buf.len) {
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn u16le(self: *Emitter, v: u16) void {
        var tmp: [2]u8 = undefined;
        std.mem.writeInt(u16, &tmp, v, .little);
        self.b(&tmp);
    }

    pub inline fn u32le(self: *Emitter, v: u32) void {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, v, .little);
        self.b(&tmp);
    }

    pub inline fn i32le(self: *Emitter, v: i32) void {
        self.u32le(@bitCast(v));
    }

    pub inline fn u64le(self: *Emitter, v: u64) void {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, v, .little);
        self.b(&tmp);
    }

    pub inline fn rex(self: *Emitter, w: bool, r_hi: bool, x_hi: bool, b_hi: bool) void {
        if (w or r_hi or x_hi or b_hi) {
            const byte: u8 = 0x40 |
                (@as(u8, @intFromBool(w)) << 3) |
                (@as(u8, @intFromBool(r_hi)) << 2) |
                (@as(u8, @intFromBool(x_hi)) << 1) |
                @as(u8, @intFromBool(b_hi));
            self.b1(byte);
        }
    }

    pub inline fn modrm(self: *Emitter, mod: u2, reg: u3, rm: u3) void {
        self.b1((@as(u8, mod) << 6) | (@as(u8, reg) << 3) | rm);
    }

    pub inline fn sib(self: *Emitter, scale: u2, index: u3, base: u3) void {
        self.b1((@as(u8, scale) << 6) | (@as(u8, index) << 3) | base);
    }

    /// Emits ModRM + disp for `[r13 + off]`.
    pub fn r13Mem(self: *Emitter, reg_lo: u3, off: i32) void {
        if (off >= -128 and off <= 127) {
            self.modrm(1, reg_lo, 5);
            self.b1(@bitCast(@as(i8, @intCast(off))));
        } else {
            self.modrm(2, reg_lo, 5);
            self.i32le(off);
        }
    }

    pub fn movLoadState32(self: *Emitter, dst: u4, off: i32) void {
        self.rex(false, dst >= 8, false, true);
        self.b1(0x8B);
        self.r13Mem(@truncate(dst), off);
    }

    pub fn movStoreState32(self: *Emitter, off: i32, src: u4) void {
        self.rex(false, src >= 8, false, true);
        self.b1(0x89);
        self.r13Mem(@truncate(src), off);
    }

    pub fn movStoreState64(self: *Emitter, off: i32, src: u4) void {
        self.rex(true, src >= 8, false, true);
        self.b1(0x89);
        self.r13Mem(@truncate(src), off);
    }

    pub fn movStoreStateImm32(self: *Emitter, off: i32, val: u32) void {
        self.rex(false, false, false, true);
        self.b1(0xC7);
        self.r13Mem(0, off);
        self.u32le(val);
    }

    pub fn movdquLoadState(self: *Emitter, xmm: u3, off: i32) void {
        self.b(&.{ 0xF3, 0x41, 0x0F, 0x6F });
        self.r13Mem(xmm, off);
    }

    pub fn movdquStoreState(self: *Emitter, off: i32, xmm: u3) void {
        self.b(&.{ 0xF3, 0x41, 0x0F, 0x7F });
        self.r13Mem(xmm, off);
    }

    pub fn movImm32(self: *Emitter, dst: u4, imm: u32) void {
        self.rex(false, false, false, dst >= 8);
        self.b1(0xB8 + @as(u8, dst & 7));
        self.u32le(imm);
    }

    pub fn movImm64(self: *Emitter, dst: u4, imm: u64) void {
        self.rex(true, false, false, dst >= 8);
        self.b1(0xB8 + @as(u8, dst & 7));
        self.u64le(imm);
    }

    pub fn movRegReg32(self: *Emitter, dst: u4, src: u4) void {
        self.rex(false, src >= 8, false, dst >= 8);
        self.b1(0x89);
        self.modrm(3, @truncate(src), @truncate(dst));
    }

    /// Emits `lea dst32, [mem]` (exact 32-bit wrap + zero-extend to 64-bit `dst`).
    /// Never modifies RFLAGS.
    pub fn leaGuestMem(self: *Emitter, dst: u4, insn: *const Instruction) bool {
        if (insn.address16) return false;
        if (insn.mem_seg == .fs) {
            if (insn.mem_base != 0xF or insn.mem_index != 0xF) return false;
            self.movLoadState32(dst, OFF_FS_BASE);
            if (insn.mem_disp != 0) {
                self.rex(false, dst >= 8, false, dst >= 8);
                self.b1(0x8D);
                if (insn.mem_disp >= -128 and insn.mem_disp <= 127) {
                    self.modrm(1, @truncate(dst), @truncate(dst));
                    self.b1(@bitCast(@as(i8, @intCast(insn.mem_disp))));
                } else {
                    self.modrm(2, @truncate(dst), @truncate(dst));
                    self.i32le(insn.mem_disp);
                }
            }
            return true;
        }
        if (insn.mem_seg != .ds and insn.mem_seg != .ss and insn.mem_seg != .es) return false;

        const has_base = insn.mem_base != 0xF;
        const has_index = insn.mem_index != 0xF;

        if (!has_base and !has_index) {
            self.movImm32(dst, @bitCast(insn.mem_disp));
            return true;
        }
        if (has_base and !has_index) {
            const hb = g2h(@intCast(insn.mem_base));
            if (insn.mem_disp == 0) {
                self.movRegReg32(dst, hb);
                return true;
            }
            self.rex(false, dst >= 8, false, hb >= 8);
            self.b1(0x8D);
            if (insn.mem_disp >= -128 and insn.mem_disp <= 127) {
                self.modrm(1, @truncate(dst), @truncate(hb));
                self.b1(@bitCast(@as(i8, @intCast(insn.mem_disp))));
            } else {
                self.modrm(2, @truncate(dst), @truncate(hb));
                self.i32le(insn.mem_disp);
            }
            return true;
        }
        if (has_base and has_index) {
            const hb = g2h(@intCast(insn.mem_base));
            const hi = g2h(@intCast(insn.mem_index));
            self.rex(false, dst >= 8, hi >= 8, hb >= 8);
            self.b1(0x8D);
            if (insn.mem_disp == 0) {
                self.modrm(0, @truncate(dst), 4);
                self.sib(insn.mem_scale, @truncate(hi), @truncate(hb));
            } else if (insn.mem_disp >= -128 and insn.mem_disp <= 127) {
                self.modrm(1, @truncate(dst), 4);
                self.sib(insn.mem_scale, @truncate(hi), @truncate(hb));
                self.b1(@bitCast(@as(i8, @intCast(insn.mem_disp))));
            } else {
                self.modrm(2, @truncate(dst), 4);
                self.sib(insn.mem_scale, @truncate(hi), @truncate(hb));
                self.i32le(insn.mem_disp);
            }
            return true;
        }
        // !has_base and has_index: [index*scale + disp32]
        const hi = g2h(@intCast(insn.mem_index));
        self.rex(false, dst >= 8, hi >= 8, false);
        self.b1(0x8D);
        self.modrm(0, @truncate(dst), 4);
        self.sib(insn.mem_scale, @truncate(hi), 5);
        self.i32le(insn.mem_disp);
        return true;
    }

    pub fn jmpRel32To(self: *Emitter, target_addr: usize) void {
        self.b1(0xE9);
        const rel: i64 = @as(i64, @intCast(target_addr)) - @as(i64, @intCast(self.curAddr() + 4));
        self.i32le(@intCast(rel));
    }

    pub fn jccRel32To(self: *Emitter, cc: u4, target_addr: usize) void {
        self.b1(0x0F);
        self.b1(0x80 + @as(u8, cc));
        const rel: i64 = @as(i64, @intCast(target_addr)) - @as(i64, @intCast(self.curAddr() + 4));
        self.i32le(@intCast(rel));
    }

    /// Emits `jmp rel32` placeholder and returns the offset of its 4-byte rel32 field.
    pub fn jmpRel32Placeholder(self: *Emitter) usize {
        self.b1(0xE9);
        const site = self.pos;
        self.i32le(0);
        return site;
    }

    /// Emits `jcc rel32` placeholder and returns the offset of its 4-byte rel32 field.
    pub fn jccRel32Placeholder(self: *Emitter, cc: u4) usize {
        self.b1(0x0F);
        self.b1(0x80 + @as(u8, cc));
        const site = self.pos;
        self.i32le(0);
        return site;
    }

    pub fn patchRel32Here(self: *Emitter, site_off: usize) void {
        const target = self.curAddr();
        const site_addr = @intFromPtr(self.buf.ptr) + site_off;
        const rel: i32 = @intCast(@as(i64, @intCast(target)) - @as(i64, @intCast(site_addr + 4)));
        std.mem.writeInt(i32, self.buf[site_off..][0..4], rel, .little);
    }

    /// Saves `SF, ZF, AF, PF, CF, OF` into `r14d` (~2 cycles, zero stack traffic,
    /// zero `popfq` serialization stall). Preserves all guest GPRs, `r10`, `r15`,
    /// and hardware `DF`; clobbers only `r14d` and `r11d`.
    pub fn emitSaveFlagsR14(self: *Emitter) void {
        self.b(&.{
            0x41, 0x89, 0xC3, // mov r11d, eax
            0x9F, // lahf (ah = SF:ZF:0:AF:0:PF:1:CF)
            0x0F, 0x90, 0xC0, // seto al (al = OF)
            0x41, 0x89, 0xC6, // mov r14d, eax
            0x44, 0x89, 0xD8, // mov eax, r11d
        });
    }

    /// Restores `OF, SF, ZF, AF, PF, CF` from `r14d` (~3 cycles, non-serializing).
    /// `use_r10_scratch`: use `r10d` instead of `r11d` when `r11` holds a live value
    /// (e.g., the target code pointer in `emitIndirectDispatch`).
    pub fn emitRestoreFlagsR14(self: *Emitter, comptime use_r10_scratch: bool) void {
        self.b(&.{
            0x41, 0x80, 0xC6, 0x7F, // add r14b, 0x7F (OF=1 iff r14b==1; preserves r14[15:8])
            0x41, 0x89, if (use_r10_scratch) 0xC2 else 0xC3, // mov r10d/r11d, eax
            0x44, 0x89, 0xF0, // mov eax, r14d
            0x9E, // sahf (restores SF, ZF, AF, PF, CF; leaves OF untouched!)
            0x44, 0x89, if (use_r10_scratch) 0xD0 else 0xD8, // mov eax, r10d/r11d
        });
    }

    /// Emits inline flag-preserving hash-table dispatch for `r15d` (guest target EIP).
    pub fn emitIndirectDispatch(self: *Emitter, epilogue_addr: usize) void {
        self.emitSaveFlagsR14();
        self.b(&.{ 0x45, 0x89, 0xFA }); // mov r10d, r15d
        self.b(&.{ 0x45, 0x69, 0xD2 }); // imul r10d, r10d, 0x9E3779B1
        self.u32le(0x9E37_79B1);
        self.b(&.{ 0x41, 0xC1, 0xEA, 32 - state.TABLE_BITS - 4 }); // shr r10d, (32 - TABLE_BITS - 4)
        self.b(&.{ 0x41, 0x81, 0xE2 }); // and r10d, TABLE_MASK << 4
        self.u32le(@as(u32, TABLE_MASK) << 4);
        // cmp dword ptr [r13 + r10 + OFF_TABLE], r15d
        self.b(&.{ 0x47, 0x39, 0xBC, 0x15 });
        self.i32le(OFF_TABLE);
        const jne_miss = self.jccRel32Placeholder(0x5); // jne miss
        // mov r11, qword ptr [r13 + r10 + OFF_TABLE + 8]
        self.b(&.{ 0x4F, 0x8B, 0x9C, 0x15 });
        self.i32le(OFF_TABLE + 8);
        self.b(&.{ 0x4D, 0x85, 0xDB }); // test r11, r11
        const jz_miss = self.jccRel32Placeholder(0x4); // jz miss
        self.emitRestoreFlagsR14(true); // r11 holds target code; r10 is dead!
        self.b(&.{ 0x41, 0xFF, 0xE3 }); // jmp r11
        // miss: restore flags, mov r14d, ExitReason.dispatch; jmp epilogue
        self.patchRel32Here(jne_miss);
        self.patchRel32Here(jz_miss);
        self.emitRestoreFlagsR14(false);
        self.movImm32(14, @backingInt(ExitReason.dispatch));
        self.jmpRel32To(epilogue_addr);
    }

    /// Emits `[rsp]` scratch helper to store high 8-bit register `AH..BH` (reg 4..7) to `[r10]` without clobbering flags.
    pub fn storeHighReg8ToR10(self: *Emitter, reg8: u3) void {
        const p: u3 = @truncate(reg8 & 3);
        // mov [rsp], parent32  (89 /r mod=00 rm=4 sib=24)
        self.b(&.{ 0x89, (@as(u8, p) << 3) | 4, 0x24 });
        // mov r11b, [rsp + 1]  (44 8A 5C 24 01)
        self.b(&.{ 0x44, 0x8A, 0x5C, 0x24, 0x01 });
        // mov [r10], r11b      (45 88 1A)
        self.b(&.{ 0x45, 0x88, 0x1A });
    }

    /// Emits `[rsp]` scratch helper to load `[r10]` into high 8-bit register `AH..BH` (reg 4..7) without clobbering flags.
    pub fn loadHighReg8FromR10(self: *Emitter, reg8: u3) void {
        const p: u3 = @truncate(reg8 & 3);
        // mov [rsp], parent32
        self.b(&.{ 0x89, (@as(u8, p) << 3) | 4, 0x24 });
        // mov r11b, [r10]      (45 8A 1A)
        self.b(&.{ 0x45, 0x8A, 0x1A });
        // mov [rsp + 1], r11b  (44 88 5C 24 01)
        self.b(&.{ 0x44, 0x88, 0x5C, 0x24, 0x01 });
        // mov parent32, [rsp]
        self.b(&.{ 0x8B, (@as(u8, p) << 3) | 4, 0x24 });
    }
};

pub fn emitTrampolineAndEpilogue(self: *NativeJit) void {
    var e = Emitter{ .buf = self.slab, .pos = self.pos };
    const tramp_addr = e.curAddr();

    // Prologue: push rbx, rbp, r12, r13, r14, r15 (48B); sub rsp, 24 (align 16 + 8B scratch at [rsp])
    e.b(&.{ 0x53, 0x55, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57 });
    e.b(&.{ 0x48, 0x83, 0xEC, 0x18 }); // sub rsp, 24
    // mov r13, rdi (state); mov r15, rsi (target code)
    e.b(&.{ 0x49, 0x89, 0xFD });
    e.b(&.{ 0x49, 0x89, 0xF7 });

    // Save host MXCSR and load guest XMM0..7 + 80-bit x87 FPU state via FXRSTOR
    e.b(&.{ 0x41, 0x0F, 0xAE, 0x9D }); // stmxcsr [r13 + OFF_HOST_MXCSR]
    e.i32le(OFF_HOST_MXCSR);
    e.b(&.{ 0x41, 0x0F, 0xAE, 0x8D }); // fxrstor [r13 + OFF_FXSAVE]
    e.i32le(OFF_FXSAVE);

    // Load EFLAGS from [r13 + OFF_EFLAGS]
    e.movLoadState32(0, OFF_EFLAGS); // mov eax, [r13 + OFF_EFLAGS]
    e.b(&.{ 0x25, 0xD5, 0x0C, 0x00, 0x00 }); // and eax, 0x0CD5 (CF,PF,AF,ZF,SF,DF,OF)
    e.b(&.{ 0x0D, 0x02, 0x02, 0x00, 0x00 }); // or eax, 0x0202
    e.b(&.{ 0x50, 0x9D }); // push rax; popfq

    // Load guest GPRs into host registers (EAX..EBX, R8D, R9D, ESI, EDI)
    for (0..8) |k| {
        e.movLoadState32(g2h(@intCast(k)), OFF_GPRS + @as(i32, @intCast(k * 4)));
    }

    // jmp r15
    e.b(&.{ 0x41, 0xFF, 0xE7 });

    // Align epilogue to 16 bytes
    while ((e.pos & 15) != 0) e.b1(0x90);
    self.epilogue_addr = e.curAddr();

    // Shared epilogue: save RFLAGS first, clear DF for System V ABI!
    e.b(&.{ 0x9C, 0x41, 0x5A, 0xFC }); // pushfq; pop r10; cld
    e.movStoreState32(OFF_EFLAGS, 10); // mov [r13 + OFF_EFLAGS], r10d

    // Save guest GPRs
    for (0..8) |k| {
        e.movStoreState32(OFF_GPRS + @as(i32, @intCast(k * 4)), g2h(@intCast(k)));
    }
    // Save guest XMM0..7 + 80-bit x87 FPU state via FXSAVE, then restore host FPU/MXCSR
    e.b(&.{ 0x41, 0x0F, 0xAE, 0x85 }); // fxsave [r13 + OFF_FXSAVE]
    e.i32le(OFF_FXSAVE);
    e.b(&.{ 0xDB, 0xE3 }); // fninit (reset x87 stack/CW for System V ABI)
    e.b(&.{ 0x41, 0x0F, 0xAE, 0x95 }); // ldmxcsr [r13 + OFF_HOST_MXCSR]
    e.i32le(OFF_HOST_MXCSR);
    // Save exit_reason (r14d) and next_eip (r15d)
    e.movStoreState32(OFF_EXIT_REASON, 14);
    e.movStoreState32(OFF_NEXT_EIP, 15);

    // Restore stack & callee-saved registers, return
    e.b(&.{ 0x48, 0x83, 0xC4, 0x18 }); // add rsp, 24
    e.b(&.{ 0x41, 0x5F, 0x41, 0x5E, 0x41, 0x5D, 0x41, 0x5C, 0x5D, 0x5B, 0xC3 });

    while ((e.pos & 15) != 0) e.b1(0x90);
    self.pos = e.pos;
    self.trampoline = @ptrFromInt(tramp_addr);
}
