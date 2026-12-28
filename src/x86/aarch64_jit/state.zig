//! State, W^X code slab, exact 4 KiB SMC page table, and thread-safe pool
//! for the Tier 2 AArch64 dynamic binary translator (Linux & macOS Apple Silicon).

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../../runtime.zig");

pub const supported = builtin.cpu.arch == .aarch64 and (builtin.os.tag == .linux or builtin.os.tag == .macos);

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
    patch_b = 1,
    patch_bcond = 2,
    fallback = 3,
    smc_write = 4,
    halt = 5,
    int_fe = 6,
    rep_stosb = 7,
    rep_stosd = 8,
    rep_movsb = 9,
    rep_movsd = 10,
    repnz_scasb = 11,
};

pub const JitState = extern struct {
    gprs: [8]u32 = @splat(0),
    nzcv: u32 = 0, // ARM64 NZCV in x86 carry convention (C = x86 CF)
    exit_reason: u32 = 0,
    next_eip: u32 = 0,
    smc_addr: u32 = 0,
    smc_size: u32 = 0,
    fs_base: u32 = 0,
    mem_base: u32 = 0,
    mem_limit: u32 = 0,
    writable_tail: u32 = 0,
    w0_start: u32 = 0,
    mem_ptr: usize = 0,
    patch_site: usize = 0,
    w0_len: u32 = 0,
    _pad1: u32 = 0,
    xmm: [8]u128 align(16) = @splat(0),
    table: [TABLE_SIZE]TableEntry = @splat(.{}),
    /// Exact 4 KiB page presence table covering all 4 GiB (zero SMC aliasing).
    wcode_bytes: [1048576]u8 = @splat(0),
};

comptime {
    if (supported) {
        std.debug.assert(@offsetOf(JitState, "xmm") == 96);
        std.debug.assert(@offsetOf(JitState, "xmm") % 16 == 0);
    }
}

pub const OFF_GPRS: u32 = @offsetOf(JitState, "gprs");
pub const OFF_NZCV: u32 = @offsetOf(JitState, "nzcv");
pub const OFF_EXIT_REASON: u32 = @offsetOf(JitState, "exit_reason");
pub const OFF_NEXT_EIP: u32 = @offsetOf(JitState, "next_eip");
pub const OFF_SMC_ADDR: u32 = @offsetOf(JitState, "smc_addr");
pub const OFF_SMC_SIZE: u32 = @offsetOf(JitState, "smc_size");
pub const OFF_FS_BASE: u32 = @offsetOf(JitState, "fs_base");
pub const OFF_MEM_BASE: u32 = @offsetOf(JitState, "mem_base");
pub const OFF_MEM_LIMIT: u32 = @offsetOf(JitState, "mem_limit");
pub const OFF_WRITABLE_TAIL: u32 = @offsetOf(JitState, "writable_tail");
pub const OFF_W0_START: u32 = @offsetOf(JitState, "w0_start");
pub const OFF_W0_LEN: u32 = @offsetOf(JitState, "w0_len");
pub const OFF_MEM_PTR: u32 = @offsetOf(JitState, "mem_ptr");
pub const OFF_PATCH_SITE: u32 = @offsetOf(JitState, "patch_site");
pub const OFF_XMM: u32 = @offsetOf(JitState, "xmm");
pub const OFF_TABLE: u32 = @offsetOf(JitState, "table");
pub const OFF_WCODE_BYTES: u32 = @offsetOf(JitState, "wcode_bytes");

pub const CompiledBlock = struct {
    start_eip: u32 = 0,
    end_eip: u32 = 0,
    code_hash: u64 = 0,
    validated_epoch: u32 = 0,
    slot: u16 = 0,
};

pub const EnterFn = *const fn (*JitState, usize, usize, usize, usize) callconv(.c) void;

const macos_jit = if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) struct {
    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
    extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
} else struct {};

/// Cleans D-cache and invalidates I-cache for freshly emitted ARM64 instructions.
pub fn flushICache(ptr: [*]const u8, len: usize) void {
    if (len == 0) return;
    if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .macos) {
        macos_jit.sys_icache_invalidate(@ptrCast(@constCast(ptr)), len);
    } else if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux) {
        const start = @intFromPtr(ptr) & ~@as(usize, 63);
        const end = @intFromPtr(ptr) + len;
        var addr = start;
        while (addr < end) : (addr += 64) {
            asm volatile ("dc cvau, %[a]"
                :
                : [a] "r" (addr),
                : .{ .memory = true });
        }
        asm volatile ("dsb ish" ::: .{ .memory = true });
        addr = start;
        while (addr < end) : (addr += 64) {
            asm volatile ("ic ivau, %[a]"
                :
                : [a] "r" (addr),
                : .{ .memory = true });
        }
        asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
    }
}

const page_align = std.heap.page_size_min;

pub const AArch64Jit = struct {
    state: JitState,
    slab: []align(page_align) u8,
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
    last_mem_ptr: usize,
    last_mem_len: usize,
    last_base_addr: u32,
    last_pe_end: u32,

    pub fn hashSlot(eip: u32) u16 {
        return @intCast(((eip *% 0x9E37_79B1) >> (32 - TABLE_BITS)) & TABLE_MASK);
    }

    pub fn setWritable(self: *AArch64Jit, make_writable: bool) bool {
        if (self.writable == make_writable) return true;
        if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .macos) {
            macos_jit.pthread_jit_write_protect_np(if (make_writable) 0 else 1);
            self.writable = make_writable;
            return true;
        } else if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux) {
            const prot: std.posix.PROT = if (make_writable)
                .{ .READ = true, .WRITE = true }
            else
                .{ .READ = true, .EXEC = true };
            const rc = std.os.linux.mprotect(self.slab.ptr, self.slab.len, prot);
            if (@as(isize, @bitCast(rc)) < 0) return false;
            self.writable = make_writable;
            return true;
        }
        return false;
    }

    pub fn create(emitTrampolineFn: *const fn (*AArch64Jit) void) ?*AArch64Jit {
        if (comptime !supported) return null;

        const self_bytes = std.mem.alignForward(usize, @sizeOf(AArch64Jit), page_align);
        const rw_prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const anon_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
        const jit_mem = std.posix.mmap(null, self_bytes, rw_prot, anon_flags, -1, 0) catch return null;
        const self: *AArch64Jit = @ptrCast(jit_mem.ptr);

        const slab: []align(page_align) u8 = blk: {
            if (comptime builtin.os.tag == .linux) {
                break :blk std.posix.mmap(null, CODE_SLAB_SIZE, rw_prot, anon_flags, -1, 0) catch {
                    std.posix.munmap(jit_mem);
                    return null;
                };
            } else {
                var flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
                flags.JIT = true;
                const rwx_prot: std.posix.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
                break :blk std.posix.mmap(null, CODE_SLAB_SIZE, rwx_prot, flags, -1, 0) catch {
                    std.posix.munmap(jit_mem);
                    return null;
                };
            }
        };

        self.slab = slab;
        self.pos = 0;
        self.writable = true;
        if (comptime builtin.os.tag == .macos) {
            macos_jit.pthread_jit_write_protect_np(0);
        }
        self.block_count = 0;
        self.used_slot_count = 0;
        self.stub_epoch = 0;
        self.generation = 1;
        self.last_mem_ptr = 0;
        self.last_mem_len = 0;
        self.last_base_addr = 0;
        self.last_pe_end = 0;
        for (&self.state.table) |*t| t.* = .{};

        emitTrampolineFn(self);
        flushICache(self.slab.ptr, self.pos);
        return self;
    }

    pub fn destroy(self: *AArch64Jit) void {
        if (comptime !supported) return;
        std.posix.munmap(self.slab);
        const raw: [*]align(page_align) u8 = @ptrCast(@alignCast(self));
        std.posix.munmap(raw[0..std.mem.alignForward(usize, @sizeOf(AArch64Jit), page_align)]);
    }

    pub fn reset(self: *AArch64Jit) void {
        for (self.used_slots[0..self.used_slot_count]) |slot| {
            self.state.table[slot] = .{};
        }
        self.used_slot_count = 0;
        for (self.blocks[0..self.block_count]) |blk| {
            const first_p = blk.start_eip >> 12;
            const last_p = (blk.end_eip -| 1) >> 12;
            var p = first_p;
            while (p <= last_p) : (p += 1) {
                self.state.wcode_bytes[p] = 0;
                if (p == 0xF_FFFF) break;
            }
        }
        self.block_count = 0;
        self.pos = 512; // reserve 0..511 for trampoline + epilogue
        self.generation +%= 1;
    }

    pub fn recordBlock(self: *AArch64Jit, start_eip: u32, end_eip: u32, code_hash: u64, slot: u16) u16 {
        const idx = self.block_count;
        self.blocks[idx] = .{
            .start_eip = start_eip,
            .end_eip = end_eip,
            .code_hash = code_hash,
            .validated_epoch = self.stub_epoch,
            .slot = slot,
        };
        self.block_count = idx + 1;
        const first_p = start_eip >> 12;
        const last_p = (end_eip -| 1) >> 12;
        var p = first_p;
        while (p <= last_p) : (p += 1) {
            self.state.wcode_bytes[p] = 1;
            if (p == 0xF_FFFF) break;
        }
        return idx;
    }

    pub fn pageRangeHasCode(self: *const AArch64Jit, addr: u32, len: u32) bool {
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

    pub fn checkSmcOverlap(self: *AArch64Jit, addr: u32, size: u32) bool {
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
};

// Thread-safe pool of 4 AArch64Jit slabs (supports multi-threaded & recursive runs).
const POOL_SIZE = 4;
var pool_mutex: runtime.Mutex = .{};
var pool_slabs: [POOL_SIZE]?*AArch64Jit = @splat(null);
var pool_busy: [POOL_SIZE]bool = @splat(false);

pub const PoolLease = struct {
    jit: *AArch64Jit,
    slot: ?usize,
};

pub fn acquireJit(emitTrampolineFn: *const fn (*AArch64Jit) void) ?PoolLease {
    pool_mutex.lock();
    defer pool_mutex.unlock();
    for (0..POOL_SIZE) |i| {
        if (!pool_busy[i]) {
            const slab = pool_slabs[i] orelse blk: {
                const ptr = AArch64Jit.create(emitTrampolineFn) orelse return null;
                pool_slabs[i] = ptr;
                break :blk ptr;
            };
            pool_busy[i] = true;
            return .{ .jit = slab, .slot = i };
        }
    }
    const temp = AArch64Jit.create(emitTrampolineFn) orelse return null;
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
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}
