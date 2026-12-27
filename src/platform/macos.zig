//! Platform backend: macOS (aarch64 and x86_64).
//!
//! Uses POSIX/Darwin syscalls via libSystem (std.c / std.posix) and std.Thread.
//!
//! - On Apple Silicon (`aarch64-macos`), guest 32-bit x86 code runs through
//!   the software interpreter with `GuestMemory` and W^X-safe RW mappings.
//! - On Intel (`x86_64-macos`), guest 32-bit x86 code runs natively in CPU
//!   32-bit compatibility mode, matching `x86_64-linux`:
//!   - `build.zig` links with `pagezero_size = 0x70000000` (placing `__TEXT`
//!     and `__DATA` at `0x70000000`), then `patch_macos_lowmem.zig` clears
//!     `MH_PIE`, shrinks `__PAGEZERO` to `0x1000`, and appends `__ZINE_LOW`
//!     (`0x1000..0x70000000`) so dyld leaves the low address space free; the
//!     first `mmap` releases `__ZINE_LOW` via `mach_vm_deallocate`.
//!   - `i386_set_ldt` creates 32-bit CS/DS descriptors and per-thread TEB FS
//!     descriptors (Darwin uses GS for host TLS, so FS never collides).
//!   - `INT 0xFE` triggers `SIGSEGV`, handled by `fault_handler.handleFault`
//!     and `compat_thunks.dispatchFromSignal`.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../runtime.zig");
const log = @import("../log.zig");
const fault_handler = @import("fault_handler.zig");
const signal_context = @import("signal_context.zig");

pub const is_wasm = false;
pub const is_native = true;
pub const is_x86 = false;
pub const is_x86_64 = builtin.target.cpu.arch == .x86_64;

// Darwin / Mach externs (all provided by /usr/lib/libSystem.B.dylib).
const vm_map_t = u32;
const kern_return_t = c_int;
const vm_prot_t = c_int;
const VM_FLAGS_FIXED: c_int = 0x0000;
const VM_PROT_READ: vm_prot_t = 0x01;
const VM_PROT_WRITE: vm_prot_t = 0x02;
const VM_PROT_EXECUTE: vm_prot_t = 0x04;
const LDT_AUTO_ALLOC: c_int = -1;

extern "c" var mach_task_self_: vm_map_t;
extern "c" fn mach_vm_allocate(target: vm_map_t, address: *u64, size: u64, flags: c_int) kern_return_t;
extern "c" fn mach_vm_deallocate(target: vm_map_t, address: u64, size: u64) kern_return_t;
extern "c" fn mach_vm_protect(target: vm_map_t, address: u64, size: u64, set_maximum: c_int, new_protection: vm_prot_t) kern_return_t;
extern "c" fn i386_set_ldt(start_sel: c_int, descs: *const LdtDesc, num_sels: c_int) c_int;
extern "c" fn pthread_threadid_np(thread: ?*anyopaque, thread_id: *u64) c_int;

const LdtDesc = extern struct {
    limit_low: u16,
    base_low: u16,
    base_mid: u8,
    access: u8,
    gran: u8,
    base_high: u8,
};

fn makeLdtDesc(base: u32, limit_pages: u32, access: u8, gran_flags: u8) LdtDesc {
    return .{
        .limit_low = @truncate(limit_pages),
        .base_low = @truncate(base),
        .base_mid = @truncate(base >> 16),
        .access = access,
        .gran = @as(u8, @truncate((limit_pages >> 16) & 0x0F)) | (gran_flags & 0xF0),
        .base_high = @truncate(base >> 24),
    };
}

// Low-4GB address space management (x86_64-macos)

const low_reserve_addr: u64 = 0x1000;
const low_reserve_size: u64 = 0x6FFF_F000; // 0x1000 .. 0x70000000
const low_scan_min: u64 = 0x1000_0000;
const low_scan_max: u64 = 0x6F00_0000;
const low_scan_step: u64 = 0x10000; // 64 KiB granularity

var low_mem_released: std.atomic.Value(bool) = .init(false);
var low_alloc_cursor: std.atomic.Value(u64) = .init(0x2000_0000);

fn ensureLowMemReleased() void {
    if (comptime !is_x86_64) return;
    if (!low_mem_released.swap(true, .acq_rel)) {
        _ = mach_vm_deallocate(mach_task_self_, low_reserve_addr, low_reserve_size);
    }
}

fn tryMachReserve(addr_in: u64, aligned_size: u64) bool {
    var addr = addr_in;
    return mach_vm_allocate(mach_task_self_, &addr, aligned_size, VM_FLAGS_FIXED) == 0;
}

fn reserveLow4GB(hint: ?*anyopaque, aligned_size: u64) ?u64 {
    if (hint) |h| {
        const ha: u64 = @intFromPtr(h) & ~@as(u64, 4095);
        if (ha >= low_reserve_addr and ha + aligned_size <= low_reserve_addr + low_reserve_size) {
            if (tryMachReserve(ha, aligned_size)) return ha;
        }
    }
    const step = std.mem.alignForward(u64, aligned_size, low_scan_step);
    const start = low_alloc_cursor.fetchAdd(step, .monotonic);
    const start_clamped = if (start >= low_scan_min and start + aligned_size <= low_scan_max)
        start
    else
        low_scan_min;

    // Pass 1: [start_clamped, low_scan_max)
    var addr = start_clamped;
    while (addr + aligned_size <= low_scan_max) : (addr += low_scan_step) {
        if (tryMachReserve(addr, aligned_size)) {
            low_alloc_cursor.store(addr + step, .monotonic);
            return addr;
        }
    }
    // Pass 2: wrap [low_scan_min, start_clamped)
    addr = low_scan_min;
    while (addr + aligned_size <= start_clamped) : (addr += low_scan_step) {
        if (tryMachReserve(addr, aligned_size)) {
            low_alloc_cursor.store(addr + step, .monotonic);
            return addr;
        }
    }
    // Pass 3: last-resort lower range [0x00800000, low_scan_min)
    addr = 0x0080_0000;
    while (addr + aligned_size <= low_scan_min) : (addr += low_scan_step) {
        if (tryMachReserve(addr, aligned_size)) return addr;
    }
    return null;
}

fn finishLowMapping(addr: u64, aligned_size: usize, executable: bool, file_fd: i32, file_offset: u64, shared: bool) ![]align(4096) u8 {
    if (file_fd == -1) {
        var vm_prot: vm_prot_t = VM_PROT_READ | VM_PROT_WRITE;
        if (executable) vm_prot |= VM_PROT_EXECUTE;
        if (mach_vm_protect(mach_task_self_, addr, aligned_size, 0, vm_prot) != 0) {
            _ = mach_vm_deallocate(mach_task_self_, addr, aligned_size);
            return error.AccessDenied;
        }
        const ptr: [*]align(4096) u8 = @ptrFromInt(@as(usize, @intCast(addr)));
        return ptr[0..aligned_size];
    }
    var prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    if (executable) prot.EXEC = true;
    var flags: std.posix.MAP = if (shared) .{ .TYPE = .SHARED } else .{ .TYPE = .PRIVATE };
    flags.FIXED = true;
    const ptr_hint: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(@as(usize, @intCast(addr)));
    const slice = std.posix.mmap(ptr_hint, aligned_size, prot, flags, file_fd, file_offset) catch |err| {
        _ = mach_vm_deallocate(mach_task_self_, addr, aligned_size);
        return err;
    };
    return @alignCast(slice);
}

// 32-bit Compat Segments (x86_64-macos LDT)

const max_tebs = 2 * @import("../win32/thread_limits.zig").MAX_GUEST_THREADS + 1;
var compat_init_mutex: runtime.Mutex = .{};
var compat_cs_sel: std.atomic.Value(u16) = .init(0);
var compat_ds_sel: std.atomic.Value(u16) = .init(0);

/// LDT entries allocated for per-thread TEBs (0 = free). Each entry owns a
/// fixed LDT selector returned by `i386_set_ldt` and reused across threads.
var ldt_tebs: [max_tebs]std.atomic.Value(u32) = @splat(.init(0));
var ldt_sels: [max_tebs]std.atomic.Value(u16) = @splat(.init(0));
threadlocal var guest_fs_sel: u16 = 0;

fn ensureCompatSegments() void {
    if (comptime !is_x86_64) return;
    if (compat_cs_sel.load(.acquire) != 0) return;
    compat_init_mutex.lock();
    defer compat_init_mutex.unlock();
    if (compat_cs_sel.load(.acquire) != 0) return;

    const code32 = makeLdtDesc(0, 0xFFFFF, 0xFA, 0xC0);
    const data32 = makeLdtDesc(0, 0xFFFFF, 0xF2, 0xC0);
    const cs_idx = i386_set_ldt(LDT_AUTO_ALLOC, &code32, 1);
    const ds_idx = i386_set_ldt(LDT_AUTO_ALLOC, &data32, 1);
    if (cs_idx < 0 or ds_idx < 0) {
        log.fatal("i386_set_ldt failed to allocate 32-bit CS/DS descriptors (cs={d}, ds={d})", .{ cs_idx, ds_idx });
        exitProcess(1);
    }
    const cs: u16 = @intCast((@as(u32, @intCast(cs_idx)) << 3) | 7);
    const ds: u16 = @intCast((@as(u32, @intCast(ds_idx)) << 3) | 7);
    compat_ds_sel.store(ds, .release);
    compat_cs_sel.store(cs, .release);
    log.info("macOS x86_64 compat LDT segments: CS=0x{X}, DS=0x{X}", .{ cs, ds });
}

pub fn compatCs() u16 {
    ensureCompatSegments();
    return compat_cs_sel.load(.acquire);
}

pub fn compatDs() u16 {
    ensureCompatSegments();
    return compat_ds_sel.load(.acquire);
}

pub fn hostCs() u16 {
    return 0x2B;
}

pub fn guestFs() u16 {
    return guest_fs_sel;
}

pub fn threadId() u64 {
    var tid: u64 = 0;
    _ = pthread_threadid_np(null, &tid);
    return tid;
}

fn ldtSlotFor(teb_addr: u32) ?usize {
    for (&ldt_tebs, 0..) |*entry, i| {
        const owner = entry.cmpxchgStrong(0, teb_addr, .acq_rel, .acquire) orelse return i;
        if (owner == teb_addr) return i;
    }
    return null;
}

// Threading

pub fn yield() void {
    std.Thread.yield() catch |err| switch (err) {
        error.SystemCannotYield => {},
    };
}

pub const sleep = runtime.hostSleep;
pub const Mutex = runtime.Mutex;

pub fn releaseFs() void {
    if (comptime !is_x86_64) return;
    const sel = guest_fs_sel;
    if (sel != 0) {
        for (&ldt_sels, 0..) |*s, i| {
            if (s.load(.acquire) == sel) {
                ldt_tebs[i].store(0, .release);
                break;
            }
        }
    }
    guest_fs_sel = 0;
}

pub fn spawnThread(func: anytype, args: anytype) bool {
    const thread = std.Thread.spawn(.{}, func, args) catch return false;
    thread.detach();
    return true;
}

pub fn readExceptionList() u32 {
    return 0xFFFFFFFF;
}

// Memory Mapping

pub fn mmap(
    hint: ?*anyopaque,
    size: usize,
    executable: bool,
    file_fd: i32,
    file_offset: u64,
    shared: bool,
    fixed: bool,
) ![]align(4096) u8 {
    if (comptime is_x86_64) {
        ensureLowMemReleased();
        const aligned_size = std.mem.alignForward(usize, @max(size, 4096), 4096);
        if (fixed) {
            if (hint) |h| {
                const req: u64 = @intFromPtr(h) & ~@as(u64, 4095);
                if (req >= low_reserve_addr and tryMachReserve(req, aligned_size)) {
                    return finishLowMapping(req, aligned_size, executable, file_fd, file_offset, shared);
                }
                log.warn("macOS fixed mapping failed at 0x{X}, falling back to low-4GB address", .{req});
            }
        }
        const addr = reserveLow4GB(if (fixed) null else hint, aligned_size) orelse return error.OutOfMemory;
        return finishLowMapping(addr, aligned_size, executable, file_fd, file_offset, shared);
    }

    // Guest code runs in the software interpreter on aarch64; avoid W^X and
    // never pass MAP_FIXED (it silently unmaps existing mappings).
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    var flags: std.posix.MAP = if (shared) .{ .TYPE = .SHARED } else .{ .TYPE = .PRIVATE };
    if (file_fd == -1) {
        flags.ANONYMOUS = true;
    }
    const ptr_hint: ?[*]align(std.heap.page_size_min) u8 = if (hint) |h|
        if (@intFromPtr(h) % std.heap.page_size_min == 0) @ptrCast(@alignCast(h)) else null
    else
        null;

    const slice = std.posix.mmap(ptr_hint, size, prot, flags, file_fd, file_offset) catch
        try std.posix.mmap(null, size, prot, flags, file_fd, file_offset);
    return @alignCast(slice);
}

pub fn munmap(slice: []align(4096) u8) void {
    const page_size = std.heap.page_size_min;
    const addr = @intFromPtr(slice.ptr);
    const aligned_addr = addr & ~(page_size - 1);
    const aligned_len = ((addr + slice.len + page_size - 1) & ~(page_size - 1)) - aligned_addr;
    const ptr: [*]align(page_size) u8 = @ptrFromInt(aligned_addr);
    std.posix.munmap(ptr[0..aligned_len]);
}

pub fn mprotect(addr: usize, len: usize, readable: bool, writable: bool, executable: bool) !void {
    var prot: std.posix.PROT = .{};
    if (readable) prot.READ = true;
    if (writable) prot.WRITE = true;
    if (comptime is_x86_64) {
        if (executable) prot.EXEC = true;
    }
    const page_size = std.heap.page_size_min;
    const aligned_addr = addr & ~(page_size - 1);
    const aligned_len = ((addr + len + page_size - 1) & ~(page_size - 1)) - aligned_addr;
    const ptr: *align(page_size) anyopaque = @ptrFromInt(aligned_addr);
    if (std.c.mprotect(ptr, aligned_len, prot) != 0) {
        return error.MprotectFailed;
    }
}

pub fn mprotectExec(addr: *anyopaque, len: usize) !void {
    if (comptime !is_x86_64) return;
    try mprotect(@intFromPtr(addr), len, true, true, true);
}

// Process

pub const guest_process_id: u32 = 4;

pub fn exitProcess(code: u8) noreturn {
    if (comptime is_x86_64) {
        std.c._exit(code);
    }
    std.process.exit(code);
}

pub fn timestamp() i64 {
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return ts.sec;
}

// Stack bounds

pub const StackBounds = struct {
    stack_base: u32,
    stack_limit: u32,
};

pub fn getStackBounds(frame_addr: usize) StackBounds {
    _ = frame_addr;
    return .{
        .stack_base = 0,
        .stack_limit = 0,
    };
}

pub fn setupFS(teb_ptr: *anyopaque) !void {
    if (comptime !is_x86_64) return;
    ensureCompatSegments();
    const teb_addr_32: u32 = @truncate(@intFromPtr(teb_ptr));
    const slot = ldtSlotFor(teb_addr_32) orelse {
        log.err("no LDT entry left for the TEB at 0x{X}", .{@intFromPtr(teb_ptr)});
        return error.SetThreadAreaFailed;
    };
    const fs_desc = makeLdtDesc(teb_addr_32, 0xFFFFF, 0xF2, 0xC0);
    const existing = ldt_sels[slot].load(.acquire);
    const idx = if (existing != 0)
        i386_set_ldt(@intCast(existing >> 3), &fs_desc, 1)
    else
        i386_set_ldt(LDT_AUTO_ALLOC, &fs_desc, 1);
    if (idx < 0) {
        ldt_tebs[slot].store(0, .release);
        log.err("i386_set_ldt failed for TEB at 0x{X}: {d}", .{ teb_addr_32, idx });
        return error.SetThreadAreaFailed;
    }
    const sel: u16 = @intCast((@as(u32, @intCast(idx)) << 3) | 7);
    ldt_sels[slot].store(sel, .release);
    guest_fs_sel = sel;
    log.info("FS LDT entry set for macOS compat mode: selector=0x{X}, TEB at 0x{X}", .{ sel, teb_addr_32 });
}

fn autoCommitPage(page_addr: usize) bool {
    if (comptime !is_x86_64) return false;
    var addr: u64 = page_addr;
    if (mach_vm_allocate(mach_task_self_, &addr, 4096, VM_FLAGS_FIXED) != 0) return false;
    return mach_vm_protect(mach_task_self_, addr, 4096, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE) == 0;
}

fn writeStderrRaw(msg: []const u8) void {
    _ = std.c.write(2, msg.ptr, msg.len);
}

fn sigsegvHandler(sig: std.posix.SIG, info: *const std.posix.siginfo_t, ctx_ptr: ?*anyopaque) callconv(.c) void {
    const uctx = @as(*signal_context.ucontext_t, @ptrCast(@alignCast(ctx_ptr.?)));
    const cs32 = compatCs();
    fault_handler.handleFault(sig, info, uctx, .{
        .compat_cs = cs32,
        .host_cs = hostCs(),
        .read_exception_list = &readExceptionList,
        .auto_commit_page = &autoCommitPage,
        .write_stderr = &writeStderrRaw,
        .exit_process = &exitProcess,
    });
    // Ensure sigreturn keeps the thread's TEB selector in FS when resuming
    // 32-bit compat code (Darwin uses GS for host TLS, so FS is guest-only).
    if (signal_context.getCs(uctx) == cs32) {
        const fs = guest_fs_sel;
        if (fs != 0) signal_context.setFs(uctx, fs);
    }
}

pub fn installSegfaultHandler() void {
    if (comptime !is_x86_64) return;
    ensureCompatSegments();
    var act = std.posix.Sigaction{
        .handler = .{ .sigaction = &sigsegvHandler },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.SIGINFO | std.posix.SA.NODEFER,
    };
    std.posix.sigaction(std.posix.SIG.SEGV, &act, null);
    std.posix.sigaction(std.posix.SIG.BUS, &act, null);
    std.posix.sigaction(std.posix.SIG.FPE, &act, null);
    std.posix.sigaction(std.posix.SIG.ILL, &act, null);
}

pub fn mapNullPage() void {
    if (comptime !is_x86_64) return;
    // __PAGEZERO occupies 0x0..0x1000 on macOS (non-mappable by kernel design).
    // Release __ZINE_LOW now so low-4GB guest mappings are ready immediately.
    ensureLowMemReleased();
}

pub fn raiseStackLimit() void {}

// Pipe / Dup / Seek

pub fn lseek(fd: i32, offset: i64, whence: u32) i64 {
    const rc = std.c.lseek(fd, offset, @intCast(whence));
    if (rc < 0) return -1;
    return rc;
}

pub fn pipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    // Set FD_CLOEXEC on both ends.
    for (fds) |fd| {
        _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }
    return fds;
}

pub fn dup(fd: std.posix.fd_t) !std.posix.fd_t {
    const rc = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
    if (rc < 0) return error.DupFailed;
    return rc;
}

const FileId = @import("../platform.zig").FileId;
const FsyncError = @import("../platform.zig").FsyncError;

pub fn fileId(path: []const u8) ?FileId {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, @ptrCast(&buf), &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return .{ .dev_major = @bitCast(st.dev), .dev_minor = 0, .ino = st.ino };
}

pub fn fsync(fd: i32) FsyncError!void {
    while (std.c.fsync(fd) != 0) {
        const err = std.posix.errno(-1);
        if (err == .INTR) continue;
        return switch (err) {
            .BADF => error.BadFile,
            .INVAL => error.InvalidArg,
            .NOSPC, .DQUOT => error.DiskFull,
            else => error.IoError,
        };
    }
}

test "macos lseek normalizes errors and preserves file positions" {
    if (comptime @import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(runtime.io(), "seek.bin", .{});
    defer file.close(runtime.io());

    try std.testing.expectEqual(@as(i64, 7), lseek(file.handle, 7, 0));
    try std.testing.expectEqual(@as(i64, -1), lseek(file.handle, -1, 0));
    try std.testing.expectEqual(@as(i64, 7), lseek(file.handle, 0, 1));
    try std.testing.expectEqual(@as(i64, -1), lseek(-1, 0, 0));
    try std.testing.expectEqual(@as(i64, -1), lseek(file.handle, 0, 3));

    const large_offset: i64 = 0x1_0000_0001;
    try std.testing.expectEqual(large_offset, lseek(file.handle, large_offset, 0));
    try std.testing.expectEqual(large_offset - 1, lseek(file.handle, -1, 1));
}

test "macos x86_64 compat keeps per-thread TEB in FS and reaches host TLS" {
    if (comptime builtin.target.os.tag != .macos or !is_x86_64) return error.SkipZigTest;
    const compat_handoff = @import("compat_handoff.zig");
    const compat_thunks = @import("../x86/compat_thunks.zig");
    const thunks = @import("../x86/thunks.zig");
    const Guest = struct {
        threadlocal var marker: u32 = 0;

        fn stub(teb_self: u32) callconv(@import("../calling_convention.zig").WINAPI) u32 {
            std.testing.allocator.free(std.testing.allocator.alloc(u8, 64) catch return 0);
            return teb_self ^ marker;
        }
        fn run(teb_addr: u32, code: u32, tag: u32, wrong: *std.atomic.Value(u32)) void {
            marker = tag;
            setupFS(@ptrFromInt(teb_addr)) catch {
                _ = wrong.fetchAdd(1, .monotonic);
                return;
            };
            defer releaseFs();
            for (0..10) |_| {
                const got = compat_thunks.callCompat32(code, 0, 0, 0);
                if (got != (teb_addr ^ tag) or marker != tag) {
                    _ = wrong.fetchAdd(1, .monotonic);
                    return;
                }
                sleep(100 * std.time.ns_per_us);
            }
        }
    };

    const saved_handoff = .{ compat_handoff.pool_range, compat_handoff.dispatch_from_signal };
    defer {
        compat_handoff.pool_range = saved_handoff[0];
        compat_handoff.dispatch_from_signal = saved_handoff[1];
    }
    try compat_thunks.init();
    const signals = [_]std.posix.SIG{ .SEGV, .BUS, .FPE, .ILL };
    var saved: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &saved) |sig, *act| std.posix.sigaction(sig, null, act);
    installSegfaultHandler();
    defer for (signals, &saved) |sig, *act| std.posix.sigaction(sig, act, null);

    const stub = compat_thunks.allocThunk(thunks.registerNativeThunk("macos_tls", @intFromPtr(&Guest.stub), 4, .stdcall)).?;
    // mov eax, fs:[0x18]; push eax; mov ecx, stub; call ecx; ret
    var code = [_]u8{ 0x64, 0xA1, 0x18, 0, 0, 0, 0x50, 0xB9, 0, 0, 0, 0, 0xFF, 0xD1, 0xC3 };
    std.mem.writeInt(u32, code[8..12], stub, .little);
    const guest = compat_thunks.allocData(&code, code.len).?;

    const tebs = try mmap(null, 4 * 4096, false, -1, 0, false, false);
    defer munmap(tebs);
    var wrong: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        const own: u32 = @intCast(@intFromPtr(tebs.ptr) + i * 4096);
        @as(*u32, @ptrFromInt(own + 0x18)).* = own;
        thread.* = try std.Thread.spawn(.{}, Guest.run, .{ own, guest, @as(u32, @intCast(0x100 + i)), &wrong });
    }
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(u32, 0), wrong.load(.monotonic));
}
