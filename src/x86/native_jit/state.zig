//! State, W^X code slab, SMC chunk table, and thread-safe pool for Tier 2 native JIT.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../../runtime.zig");
const cpu_mod = @import("../cpu.zig");

const Cpu = cpu_mod.Cpu;

pub const supported = builtin.cpu.arch == .x86_64 and (builtin.os.tag == .linux or builtin.os.tag == .macos);

pub const CODE_SLAB_SIZE: usize = 4 * 1024 * 1024;
pub const TABLE_BITS = 13;
pub const TABLE_SIZE: usize = 1 << TABLE_BITS;
pub const TABLE_MASK: usize = TABLE_SIZE - 1;
pub const MAX_BLOCKS = 8192;
pub const MAX_BLOCK_INSNS = 64;
pub const EMPTY_EIP: u32 = 0xFFFF_FFFF;
pub const RO_BLOCK_IDX: u16 = 0xFFFF;

pub const TableEntry = extern struct {
    eip: u32 = EMPTY_EIP,
    block_idx: u16 = RO_BLOCK_IDX,
    _pad: u16 = 0,
    code: usize = 0,
};

comptime {
    if (supported) {
        std.debug.assert(@sizeOf(TableEntry) == 16);
        std.debug.assert(@offsetOf(TableEntry, "eip") == 0);
        std.debug.assert(@offsetOf(TableEntry, "code") == 8);
    }
}

pub const ExitReason = enum(u32) {
    dispatch = 0,
    patch_jmp = 1,
    patch_jcc = 2,
    fallback = 3,
    smc_write = 4,
    halt = 5,
    int_fe = 6,
    rep_stosb = 7,
    rep_stosd = 8,
    rep_movsb = 9,
    rep_movsd = 10,
    repnz_scasb = 11,
    sse_fill_loop = 12,
    sse_copy_loop = 13,
};

pub const FxSaveArea = extern struct {
    fcw: u16 = 0x037F,
    fsw: u16 = 0,
    ftw: u8 = 0,
    _rsv0: u8 = 0,
    fop: u16 = 0,
    fip: u64 = 0,
    fdp: u64 = 0,
    mxcsr: u32 = 0x1F80,
    mxcsr_mask: u32 = 0xFFFF,
    st_space: [8][16]u8 = @splat(@splat(0)),
    xmm: [8]u128 = @splat(0),
    xmm_hi: [8]u128 = @splat(0),
    _pad: [96]u8 = @splat(0),
};

comptime {
    if (supported) {
        std.debug.assert(@sizeOf(FxSaveArea) == 512);
        std.debug.assert(@offsetOf(FxSaveArea, "mxcsr") == 0x18);
        std.debug.assert(@offsetOf(FxSaveArea, "st_space") == 0x20);
        std.debug.assert(@offsetOf(FxSaveArea, "xmm") == 0xA0);
    }
}

pub const JitState = extern struct {
    gprs: [8]u32 = @splat(0),
    eflags: u32 = 0x202,
    exit_reason: u32 = 0,
    next_eip: u32 = 0,
    smc_addr: u32 = 0,
    smc_size: u32 = 0,
    aux0: u32 = 0, // packed loop params for bulk SSE exits
    patch_site: usize = 0,
    fs_base: u32 = 0,
    aux1: u32 = 0,
    aux2: u32 = 0,
    aux3: u32 = 0,
    host_mxcsr: u32 = 0x1F80,
    fpu_unmasked: u32 = 0,
    fxsave: FxSaveArea align(16) = .{},
    table: [TABLE_SIZE]TableEntry = @splat(.{}),
    /// Exact 4 KiB page presence table covering all 4 GiB (zero SMC aliasing,
    /// zero `.text`/`.bss` collisions; demand-paged by the OS).
    wcode_bytes: [1048576]u8 = @splat(0),
};

comptime {
    if (supported) std.debug.assert(@offsetOf(JitState, "fxsave") % 16 == 0);
}

pub const OFF_GPRS: i32 = @offsetOf(JitState, "gprs");
pub const OFF_EFLAGS: i32 = @offsetOf(JitState, "eflags");
pub const OFF_EXIT_REASON: i32 = @offsetOf(JitState, "exit_reason");
pub const OFF_NEXT_EIP: i32 = @offsetOf(JitState, "next_eip");
pub const OFF_SMC_ADDR: i32 = @offsetOf(JitState, "smc_addr");
pub const OFF_SMC_SIZE: i32 = @offsetOf(JitState, "smc_size");
pub const OFF_AUX0: i32 = @offsetOf(JitState, "aux0");
pub const OFF_PATCH_SITE: i32 = @offsetOf(JitState, "patch_site");
pub const OFF_FS_BASE: i32 = @offsetOf(JitState, "fs_base");
pub const OFF_AUX1: i32 = @offsetOf(JitState, "aux1");
pub const OFF_AUX2: i32 = @offsetOf(JitState, "aux2");
pub const OFF_AUX3: i32 = @offsetOf(JitState, "aux3");
pub const OFF_HOST_MXCSR: i32 = @offsetOf(JitState, "host_mxcsr");
pub const OFF_FPU_UNMASKED: i32 = @offsetOf(JitState, "fpu_unmasked");
pub const OFF_FXSAVE: i32 = @offsetOf(JitState, "fxsave");
pub const OFF_WCODE_BYTES: i32 = @offsetOf(JitState, "wcode_bytes");
pub const OFF_TABLE: i32 = @offsetOf(JitState, "table");

pub inline fn syncCpuToFxSave(fx: *FxSaveArea, cpu: *const Cpu) void {
    fx.fcw = cpu.fpu.control_word | 0x3F;
    fx.fsw = (cpu.fpu.status_word & ~@as(u16, 0x3800)) | (@as(u16, cpu.fpu.top) << 11);
    fx.ftw = cpu.fpu.used;
    fx.mxcsr = 0x1F80;
    if (cpu.fpu.used != 0) {
        const top = cpu.fpu.top;
        for (0..8) |k| {
            const phys: u3 = top +% @as(u3, @intCast(k));
            std.mem.writeInt(u80, fx.st_space[k][0..10], cpu.fpu.stack[phys], .little);
        }
    }
    fx.xmm = cpu.xmm;
}

pub inline fn syncFxSaveToCpu(fx: *const FxSaveArea, cpu: *Cpu, orig_cw: u16, prev_used: u8) void {
    cpu.fpu.control_word = if ((orig_cw & 0x3F) == 0x3F) fx.fcw else orig_cw;
    const new_top: u3 = @truncate((fx.fsw >> 11) & 7);
    cpu.fpu.top = new_top;
    cpu.fpu.status_word = fx.fsw & ~@as(u16, 0x3800);
    cpu.fpu.used = fx.ftw;
    if (fx.ftw != 0 or prev_used != 0) {
        for (0..8) |k| {
            const phys: u3 = new_top +% @as(u3, @intCast(k));
            cpu.fpu.stack[phys] = std.mem.readInt(u80, fx.st_space[k][0..10], .little);
        }
    }
    cpu.xmm = fx.xmm;
}

pub const CompiledBlock = struct {
    start_eip: u32 = 0,
    end_eip: u32 = 0,
    code_hash: u64 = 0,
    validated_epoch: u32 = 0,
    slot: u16 = 0,
};

pub const EnterFn = *const fn (*JitState, usize) callconv(.c) void;

pub const NativeJit = struct {
    state: JitState,
    slab: []align(4096) u8,
    pos: usize,
    writable: bool,
    trampoline: EnterFn,
    epilogue_addr: usize,
    blocks: [MAX_BLOCKS]CompiledBlock,
    block_count: u16,
    used_slots: [TABLE_SIZE]u16,
    used_slot_count: u16,
    stub_epoch: u32,
    generation: u32,
    mprotect_count: u32,
    last_mem_ptr: usize,
    last_mem_len: usize,
    last_base_addr: u32,

    pub fn create() ?*NativeJit {
        if (comptime !supported) return null;
        const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
        const slab = std.posix.mmap(null, CODE_SLAB_SIZE, prot, flags, -1, 0) catch return null;
        // Allocate NativeJit via raw anonymous mmap so the 1 MiB `wcode_bytes`
        // table starts guaranteed OS-zeroed (avoiding ReleaseSafe 0xAA poison
        // and keeping untouched pages zero-mapped with 0 RSS).
        const jit_bytes = std.posix.mmap(null, std.mem.alignForward(usize, @sizeOf(NativeJit), 4096), prot, flags, -1, 0) catch {
            std.posix.munmap(slab);
            return null;
        };
        const jit: *NativeJit = @ptrCast(jit_bytes.ptr);
        jit.state.eflags = 0x202;
        jit.state.host_mxcsr = 0x1F80;
        jit.state.fxsave.fcw = 0x037F;
        jit.state.fxsave.mxcsr = 0x1F80;
        jit.state.fxsave.mxcsr_mask = 0xFFFF;
        jit.state.table = @splat(.{});
        jit.slab = slab;
        jit.pos = 0;
        jit.writable = true;
        jit.block_count = 0;
        jit.used_slot_count = 0;
        jit.stub_epoch = 0;
        jit.generation = 1;
        jit.mprotect_count = 0;
        jit.last_mem_ptr = 0;
        jit.last_mem_len = 0;
        jit.last_base_addr = 0;
        jit.emitTrampolineAndEpilogue();
        return jit;
    }

    pub fn destroy(self: *NativeJit) void {
        if (comptime !supported) return;
        std.posix.munmap(self.slab);
        const raw: [*]align(4096) u8 = @ptrCast(@alignCast(self));
        std.posix.munmap(raw[0..std.mem.alignForward(usize, @sizeOf(NativeJit), 4096)]);
    }

    pub fn setWritable(self: *NativeJit, want_write: bool) bool {
        if (comptime !supported) return false;
        if (self.writable == want_write) return true;
        const prot: std.posix.PROT = if (want_write)
            .{ .READ = true, .WRITE = true }
        else
            .{ .READ = true, .EXEC = true };
        if (comptime builtin.os.tag == .linux) {
            const rc = std.os.linux.mprotect(self.slab.ptr, self.slab.len, prot);
            if (@as(isize, @bitCast(rc)) < 0) return false;
        } else {
            if (std.c.mprotect(@ptrCast(self.slab.ptr), self.slab.len, prot) != 0) return false;
        }
        self.writable = want_write;
        self.mprotect_count +%= 1;
        return true;
    }

    pub fn reset(self: *NativeJit) void {
        for (self.used_slots[0..self.used_slot_count]) |slot| {
            self.state.table[slot] = .{};
        }
        self.used_slot_count = 0;
        for (self.blocks[0..self.block_count]) |blk| {
            const first_page = (blk.start_eip -| 15) >> 12;
            const last_page = (blk.end_eip -| 1) >> 12;
            var p = first_page;
            while (p <= last_page) : (p += 1) {
                self.state.wcode_bytes[p] = 0;
                if (p == 0xF_FFFF) break;
            }
        }
        self.block_count = 0;
        self.generation +%= 1;
        if (self.setWritable(true)) {
            self.pos = 0;
            self.emitTrampolineAndEpilogue();
        }
    }

    pub inline fn hashSlot(eip: u32) u16 {
        return @intCast(((eip *% 0x9E37_79B1) >> (32 - TABLE_BITS)) & TABLE_MASK);
    }

    pub fn recordBlock(self: *NativeJit, start_eip: u32, end_eip: u32, code_hash: u64, slot: u16) u16 {
        const idx = self.block_count;
        self.blocks[idx] = .{
            .start_eip = start_eip,
            .end_eip = end_eip,
            .code_hash = code_hash,
            .validated_epoch = self.stub_epoch,
            .slot = slot,
        };
        self.block_count = idx + 1;
        // Mark [start_eip - 15, end_eip - 1] at exact 4 KiB page granularity so
        // one lookup on the store start covers stores up to 16 B with zero
        // aliasing across the entire 4 GiB guest space.
        const first_page = (start_eip -| 15) >> 12;
        const last_page = (end_eip -| 1) >> 12;
        var p = first_page;
        while (p <= last_page) : (p += 1) {
            self.state.wcode_bytes[p] = 1;
            if (p == 0xF_FFFF) break;
        }
        return idx;
    }

    pub fn pageRangeHasCode(self: *const NativeJit, addr: u32, len: u32) bool {
        if (self.block_count == 0 or len == 0) return false;
        const first_page = addr >> 12;
        const last_page = (addr +% (len - 1)) >> 12;
        if (last_page < first_page) return true;
        var p = first_page;
        while (p <= last_page) : (p += 1) {
            if (self.state.wcode_bytes[p] != 0) return true;
            if (p == 0xF_FFFF) break;
        }
        return false;
    }

    pub fn checkSmcOverlap(self: *NativeJit, addr: u32, size: u32) bool {
        if (self.block_count == 0) return false;
        const w_end: u64 = @as(u64, addr) + size;
        for (self.blocks[0..self.block_count]) |blk| {
            if (@as(u64, blk.start_eip) < w_end and @as(u64, blk.end_eip) > addr) {
                self.reset();
                return true;
            }
        }
        return false;
    }

    pub fn emitTrampolineAndEpilogue(self: *NativeJit) void {
        @import("emitter.zig").emitTrampolineAndEpilogue(self);
    }
};

// Thread-safe 4-slot pool for recursive `run()` (WndProc, qsort, DllMain, SEH).
const POOL_SIZE = 4;
var pool_mutex: runtime.Mutex = .{};
var pool_slabs: [POOL_SIZE]?*NativeJit = @splat(null);
var pool_busy: [POOL_SIZE]bool = @splat(false);

pub const PoolLease = struct {
    jit: *NativeJit,
    slot: ?usize,
};

pub fn acquireJit() ?PoolLease {
    pool_mutex.lock();
    defer pool_mutex.unlock();
    for (0..POOL_SIZE) |i| {
        if (!pool_busy[i]) {
            const jit = pool_slabs[i] orelse blk: {
                const created = NativeJit.create() orelse return null;
                pool_slabs[i] = created;
                break :blk created;
            };
            pool_busy[i] = true;
            return .{ .jit = jit, .slot = i };
        }
    }
    const temp = NativeJit.create() orelse return null;
    return .{ .jit = temp, .slot = null };
}

pub fn releaseJit(lease: PoolLease) void {
    if (lease.slot) |i| {
        pool_mutex.lock();
        defer pool_mutex.unlock();
        pool_busy[i] = false;
    } else {
        lease.jit.destroy();
    }
}

pub fn hashCode(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |byte| {
        h ^= byte;
        h *%= 0x100000001b3;
    }
    return h;
}
