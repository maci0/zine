//! Platform backend: Native Linux (x86 / x86_64 / aarch64).
//!
//! Uses Linux syscalls (mmap, sigaction, /proc/self/maps) and std.Thread.
//! x86/x86_64 direct/compat execution (FS-segment setup, hardware signal
//! handlers) is gated on `is_x86`/`is_x86_64`; aarch64 runs guest code
//! through the software interpreter with GuestMemory.

const linux = std.os.linux;

const std = @import("std");
const runtime = @import("../runtime.zig");
const builtin = @import("builtin");
const log = @import("../log.zig");
const teb = @import("../teb_layout.zig");
const compat_handoff = @import("compat_handoff.zig");
const fault_handler = @import("fault_handler.zig");

// Architecture constants

pub const is_wasm = false;
pub const is_native = true;
pub const is_x86 = builtin.target.cpu.arch == .x86;
pub const is_x86_64 = builtin.target.cpu.arch == .x86_64;

// Threading

pub fn yield() void {
    // A host that refuses to yield is not an error the guest can act on.
    std.Thread.yield() catch |err| switch (err) {
        error.SystemCannotYield => {},
    };
}

pub const sleep = runtime.hostSleep;
pub const Mutex = runtime.Mutex;

// FS segment swap for libc calls from stub contexts

/// The main thread, the guest threads, and as many timer threads.
const max_tebs = 2 * @import("../win32/thread_limits.zig").MAX_GUEST_THREADS + 1;
const ARCH_SET_FS = 0x1002;
const ARCH_GET_FS = 0x1003;

/// TEB address owning each LDT entry (0 = free). Process-shared LDT requires
/// one entry per TEB until `releaseFs` (slots are reused across threads).
var ldt_tebs: [max_tebs]std.atomic.Value(u32) = @splat(.init(0));

/// Host TLS base per LDT entry (`loadGuestFs`/`loadHostFs` swap at boundaries).
var host_fs_bases: [max_tebs]usize = @splat(0);

/// Selector of the calling thread's TEB, 0 for a thread without one.
threadlocal var guest_fs: u16 = 0;

/// Whether user code may write the FS base itself (`HWCAP2_FSGSBASE`).
var has_wrfsbase = false;

/// Finds or claims the LDT entry for `teb`.
fn ldtEntryFor(teb_addr: u32) ?usize {
    for (&ldt_tebs, 0..) |*entry, i| {
        const owner = entry.cmpxchgStrong(0, teb_addr, .acq_rel, .acquire) orelse return i;
        if (owner == teb_addr) return i;
    }
    return null;
}

fn fsSelector() u16 {
    return asm volatile ("mov %%fs, %[out]"
        : [out] "=r" (-> u16),
    );
}

/// Frees the calling thread's LDT entry, before its TEB is freed.
pub fn releaseFs() void {
    if (comptime !is_x86_64) return;
    if (guest_fs != 0) ldt_tebs[guest_fs >> 3].store(0, .release);
    guest_fs = 0;
}

/// Never inlined: the caller switches FS first, and an inlined thread-local
/// access could be moved ahead of that.
pub noinline fn guestFs() u16 {
    return guest_fs;
}

pub fn compatCs() u16 {
    return 0x23;
}

pub fn compatDs() u16 {
    return 0x2B;
}

pub fn hostCs() u16 {
    return 0x33;
}

pub fn threadId() u64 {
    return @intCast(linux.gettid());
}

/// Puts FS back on the host's thread-locals when guest code left it at a TEB.
/// A thread already on them has selector 0.
inline fn loadHostFs() void {
    const sel = fsSelector();
    if (sel == 0) return;
    const base = host_fs_bases[sel >> 3];
    // The self-hosted backend cannot encode the instruction.
    if ((comptime builtin.zig_backend == .stage2_llvm) and has_wrfsbase) {
        asm volatile (
            \\ movw %%cx, %%fs
            \\ wrfsbase %[base]
            :
            : [base] "r" (base),
              [none] "{ecx}" (@as(u32, 0)),
        );
    } else _ = linux.syscall2(.arch_prctl, ARCH_SET_FS, base); // Clears the selector too.
}

inline fn loadGuestFs(sel: u16) void {
    if (sel != 0) asm volatile ("movw %[s], %%fs"
        :
        : [s] "r" (sel),
    );
}

/// Spawns a new thread. Returns true on success. The thread is detached:
/// no handle is returned to join with, so a joinable thread's stack would stay
/// allocated for the life of the process.
pub fn spawnThread(func: anytype, args: anytype) bool {
    const thread = std.Thread.spawn(.{}, func, args) catch return false;
    thread.detach();
    return true;
}

/// Read the SEH exception list head. On x86 this is FS:0.
/// On other native architectures, SEH is not supported.
pub fn readExceptionList() u32 {
    if (comptime is_x86) {
        return asm volatile ("movl %%fs:0, %[out]"
            : [out] "=r" (-> u32),
        );
    } else {
        return 0xFFFFFFFF; // No SEH on this architecture
    }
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
    // The stub DLLs run on Windows and map nothing.
    if (comptime builtin.target.os.tag == .windows) return error.OutOfMemory;
    var prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    if (executable and (comptime is_x86 or is_x86_64)) prot.EXEC = true;

    var flags: std.posix.MAP = if (shared) .{ .TYPE = .SHARED } else .{ .TYPE = .PRIVATE };
    if (comptime is_x86_64 and builtin.target.os.tag == .linux) {
        // MAP_32BIT constrains anonymous allocations to the low 4GB.
        // Don't set it for fixed-address mappings (the address is already
        // known): it can interfere with MAP_FIXED_NOREPLACE.
        if (!fixed) {
            flags.@"32BIT" = true;
        }
    }
    if (file_fd == -1) {
        flags.ANONYMOUS = true;
    }
    if (fixed) {
        // Use MAP_FIXED_NOREPLACE to avoid destroying existing mappings
        // (including the Zig host process itself). If the requested address is
        // already occupied, the kernel returns EEXIST and we fall back to a
        // non-fixed mapping.
        flags.FIXED_NOREPLACE = true;
    }

    const ptr_hint: ?[*]align(4096) u8 = @ptrCast(@alignCast(hint));
    const result = std.posix.mmap(ptr_hint, size, prot, flags, file_fd, file_offset);

    if (result) |slice| {
        return slice;
    } else |err| {
        if (fixed and (err == error.MappingAlreadyExists or err == error.OutOfMemory)) {
            // The fixed address is occupied. Fall back to a non-fixed mapping.
            log.warn("MAP_FIXED_NOREPLACE failed at 0x{X}, falling back to any address", .{@intFromPtr(hint)});
            var fallback_flags = flags;
            fallback_flags.FIXED_NOREPLACE = false;
            if (comptime is_x86_64 and builtin.target.os.tag == .linux) {
                fallback_flags.@"32BIT" = true; // ensure fallback stays in low 4GB
            }
            return std.posix.mmap(null, size, prot, fallback_flags, file_fd, file_offset);
        }
        return err;
    }
}

pub fn munmap(slice: []align(4096) u8) void {
    std.posix.munmap(slice);
}

// Process

/// See `platform.guest_process_id`. The host's pid changes on every run, so it
/// is not reported.
pub const guest_process_id: u32 = 4;

/// Terminates the current process with the given exit code.
/// On x86_64, a raw syscall: a fault in host code ends here too, and no
/// cleanup may run on that state.
pub fn exitProcess(code: u8) noreturn {
    if (comptime is_x86_64) {
        linux.exit_group(code);
    }
    std.process.exit(code);
}

fn readClock(clock_id: linux.clockid_t) linux.timespec {
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = linux.clock_gettime(clock_id, &ts);
    return ts;
}

/// Returns the current timestamp as a Unix epoch value (seconds). This is a
/// host reading, so a guest clock must come from `runtime`, which serves the
/// virtual clock a simulated run installs.
pub fn timestamp() i64 {
    return readClock(.REALTIME).sec;
}

// Stack bounds (from /proc/self/maps)

pub const StackBounds = struct {
    stack_base: u32,
    stack_limit: u32,
};

/// Guest stack size probed below the detected stack base. MSVC's _chkstk
/// guard pages abort (C1063) once the guest touches this boundary.
const guest_stack_bytes: usize = 8 * 1024 * 1024;

/// A `/proc/self/maps` line is "start-end perms offset dev inode path"; the
/// path may contain spaces, so it is the remainder after the inode field.
/// Only the mapping that contains `frame_addr` counts: on a
/// multi-threaded host `[stack]` is the main thread's stack, and returning it
/// for a spawned thread would give that thread's TEB the wrong
/// StackBase/StackLimit. Without `/proc`, `getStackBounds` falls back to its
/// frame-derived default.
fn parseStackMapping(line: []const u8, frame_addr: usize, result: *StackBounds) bool {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    const range = fields.next() orelse return false;
    var range_it = std.mem.splitScalar(u8, range, '-');
    const start_str = range_it.next() orelse return false;
    const end_str = range_it.next() orelse return false;

    const stack_limit = std.fmt.parseInt(usize, start_str, 16) catch return false;
    const stack_base = std.fmt.parseInt(usize, end_str, 16) catch return false;
    if (frame_addr < stack_limit or frame_addr >= stack_base) return false;
    // Path is the text after "perms offset dev inode"; require exactly
    // "[stack]" so a file merely named "[stack]" in its path cannot match.
    var rest = std.mem.trimStart(u8, line, " ");
    for (0..5) |_| {
        const sp = std.mem.findScalar(u8, rest, ' ') orelse return false;
        rest = std.mem.trimStart(u8, rest[sp..], " ");
    }
    if (!std.mem.eql(u8, rest, "[stack]")) return false;

    result.stack_base = @truncate(stack_base);
    result.stack_limit = if (stack_base > guest_stack_bytes)
        @truncate(stack_base - guest_stack_bytes)
    else
        @truncate(stack_limit);

    log.info("Detected stack: 0x{X} - 0x{X} (limit set to 0x{X})", .{ stack_limit, stack_base, result.stack_limit });
    return true;
}

/// Chunk size for streaming `/proc/self/maps`. The file grows past any single
/// read buffer on hosts with many mappings, and `[stack]` is one of the last
/// entries, so a short read would lose the whole stack mapping.
const maps_chunk_size: usize = 4096;
/// Longest line carried across a chunk boundary. Real mappings lines are
/// well under this; a longer line is dropped rather than buffered.
const maps_line_carry: usize = 512;

/// Scan a chunked `/proc/self/maps` stream for the `[stack]` mapping
/// containing `frame_addr`.
/// `reader.next(buf)` fills `buf` with the next chunk and returns its
/// length, or 0 at end of input. `buf` must be at least
/// `maps_line_carry + maps_chunk_size` bytes; a line split across a chunk
/// boundary is rejoined from the carried tail.
fn findStackMapping(reader: anytype, frame_addr: usize, buf: []u8) ?StackBounds {
    var carry: [maps_line_carry]u8 = undefined;
    var carry_len: usize = 0;
    const window: []u8 = buf[0 .. carry.len + maps_chunk_size];

    while (true) {
        const n = reader.next(window[carry_len..]);
        if (n == 0) break;
        const total = carry_len + n;

        var lines = std.mem.splitScalar(u8, window[0..total], '\n');
        while (lines.next()) |line| {
            var bounds: StackBounds = undefined;
            if (parseStackMapping(line, frame_addr, &bounds)) return bounds;
        }

        // Keep the trailing partial line for the next chunk.
        const last_nl = std.mem.findScalarLast(u8, window[0..total], '\n') orelse {
            carry_len = @min(total, carry.len);
            @memcpy(carry[0..carry_len], window[0..carry_len]);
            continue;
        };
        const rest = window[last_nl + 1 .. total];
        carry_len = @min(rest.len, carry.len);
        @memcpy(carry[0..carry_len], rest[0..carry_len]);
    }
    return null;
}

/// Feeds `findStackMapping` from a byte slice, one `maps_chunk_size` at a time.
const SliceReader = struct {
    content: []const u8,
    offset: usize = 0,

    fn next(self: *@This(), buf: []u8) usize {
        const n = @min(buf.len, self.content.len - self.offset);
        @memcpy(buf[0..n], self.content[self.offset..][0..n]);
        self.offset += n;
        return n;
    }
};

pub fn getStackBounds(frame_addr: usize) StackBounds {
    // Defaults based on frame address
    var result = StackBounds{
        .stack_base = @truncate((frame_addr +% 0x100000) & 0xFFFFF000),
        .stack_limit = @truncate((frame_addr -% 0x700000) & 0xFFFFF000),
    };

    if (std.Io.Dir.openFileAbsolute(runtime.io(), "/proc/self/maps", .{})) |file| {
        defer file.close(runtime.io());
        var offset: u64 = 0;
        const FileReader = struct {
            file: std.Io.File,
            offset: *u64,

            fn next(self: *@This(), buf: []u8) usize {
                const n = self.file.readPositionalAll(runtime.io(), buf, self.offset.*) catch 0;
                self.offset.* += n;
                return n;
            }
        };
        var reader = FileReader{ .file = file, .offset = &offset };
        var buf: [maps_line_carry + maps_chunk_size]u8 = undefined;
        if (findStackMapping(&reader, frame_addr, &buf)) |found| result = found;
    } else |_| {}

    return result;
}

test "parseStackMapping reads the [stack] range and clamps the guest limit" {
    var bounds = StackBounds{ .stack_base = 0, .stack_limit = 0 };
    const line = "7ffe0000-7ffff000 rw-p 00000000 00:00 0                          [stack]";
    try std.testing.expect(parseStackMapping(line, 0x7fff8000, &bounds));
    try std.testing.expectEqual(@as(u32, 0x7ffff000), bounds.stack_base);
    try std.testing.expectEqual(@as(u32, 0x7ffff000 - guest_stack_bytes), bounds.stack_limit);
}

test "parseStackMapping keeps the low 32 bits of a 64-bit stack" {
    var bounds: StackBounds = undefined;
    try std.testing.expect(parseStackMapping("7ffc7ffe0000-7ffc7ffff000 rw-p 00000000 00:00 0 [stack]", 0x7ffc7fff8000, &bounds));
    try std.testing.expectEqual(@as(u32, 0x7ffff000), bounds.stack_base);
    try std.testing.expectEqual(@as(u32, 0x7f7ff000), bounds.stack_limit);
    // Less than the guest stack size above a 4 GiB boundary: the limit wraps.
    try std.testing.expect(parseStackMapping("7ffc001e0000-7ffc00200000 rw-p 00000000 00:00 0 [stack]", 0x7ffc001f0000, &bounds));
    try std.testing.expectEqual(@as(u32, 0x00200000), bounds.stack_base);
    try std.testing.expectEqual(@as(u32, 0xffa00000), bounds.stack_limit);
}

test "parseStackMapping ignores unrelated and malformed lines" {
    var bounds = StackBounds{ .stack_base = 0, .stack_limit = 0 };
    try std.testing.expect(!parseStackMapping("55a1b2000-55a1b3000 rw-p 00000000 00:00 0    /usr/lib/libc.so.6", 0x7fff8000, &bounds));
    try std.testing.expect(!parseStackMapping("7ffc1b1fe000-7ffc1b3fe000 rw-p 00000000 00:00 0", 0x7fff8000, &bounds));
    try std.testing.expect(!parseStackMapping("not-a-range rw-p 00000000 00:00 0           [stack]", 0x7fff8000, &bounds));
    try std.testing.expectEqual(@as(u32, 0), bounds.stack_base);
}

test "parseStackMapping keeps the range when the base is below the probe size" {
    var bounds = StackBounds{ .stack_base = 0, .stack_limit = 0 };
    const line = "00100000-00300000 rw-p 00000000 00:00 0                          [stack]";
    try std.testing.expect(parseStackMapping(line, 0x200000, &bounds));
    try std.testing.expectEqual(@as(u32, 0x00300000), bounds.stack_base);
    try std.testing.expectEqual(@as(u32, 0x00100000), bounds.stack_limit);
}

test "parseStackMapping rejects a [stack] that does not contain the frame" {
    // A spawned thread's frame lies in its own stack mapping, not the main
    // thread's [stack]; handing it the main range gives the guest TEB a
    // StackBase that is not this thread's stack.
    var bounds = StackBounds{ .stack_base = 0, .stack_limit = 0 };
    const line = "7ffe0000-7ffff000 rw-p 00000000 00:00 0                          [stack]";
    try std.testing.expect(!parseStackMapping(line, 0x7f0000000000, &bounds));
    try std.testing.expect(!parseStackMapping(line, 0x7ffd0000, &bounds));
}

test "parseStackMapping rejects [stack] appearing only in a pathname" {
    var bounds = StackBounds{ .stack_base = 0, .stack_limit = 0 };
    const line = "7ffe0000-7ffff000 rw-p 00000000 00:00 0                          /tmp/[stack]";
    try std.testing.expect(!parseStackMapping(line, 0x7fff8000, &bounds));
}

test "getStackBounds finds the host [stack] mapping" {
    var probe: u8 = 0;
    const probe_addr = @intFromPtr(&probe);
    const bounds = getStackBounds(probe_addr);
    // A 64-bit host truncates its stack addresses, so the range may wrap
    // through zero, and which end reads lower depends on where the kernel put
    // the stack. Distances modulo 2^32 are defined on every host. (Callers on
    // such a host replace both values; see `main.zig`.)
    const probe32: u32 = @truncate(probe_addr);
    try std.testing.expectEqual(@as(u32, guest_stack_bytes), bounds.stack_base -% bounds.stack_limit);
    try std.testing.expect(bounds.stack_base -% probe32 -% 1 < guest_stack_bytes);
    try std.testing.expect(probe32 -% bounds.stack_limit < guest_stack_bytes);
    if (probe_addr <= std.math.maxInt(u32)) try std.testing.expect(bounds.stack_limit < bounds.stack_base);
    // The frame-derived fallback must agree with the documented formula
    // when findStackMapping finds nothing: feeding getStackBounds an
    // address outside every mapping still returns the fallback, which is
    // a deterministic function of the argument.
    const fallback = getStackBounds(0x7fff8000);
    try std.testing.expectEqual(@as(u32, @truncate((0x7fff8000 +% 0x100000) & 0xFFFFF000)), fallback.stack_base);
    try std.testing.expectEqual(@as(u32, @truncate((0x7fff8000 -% 0x700000) & 0xFFFFF000)), fallback.stack_limit);
}

test "findStackMapping finds a [stack] line past the first chunk" {
    // Real hosts list thousands of mappings before [stack]; a scan that reads
    // one buffer and stops misses the stack entirely.
    const filler = "7f0000000000-7f0000001000 rw-p 00000000 00:00 0 /usr/lib/libc.so.6\n";
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    while (content.items.len < maps_chunk_size * 2) {
        try content.appendSlice(std.testing.allocator, filler);
    }
    try content.appendSlice(std.testing.allocator, "7ffe0000-7ffff000 rw-p 00000000 00:00 0 [stack]\n");

    var buf: [maps_line_carry + maps_chunk_size]u8 = undefined;
    var reader = SliceReader{ .content = content.items };
    const bounds = findStackMapping(&reader, 0x7fff8000, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x7ffff000), bounds.stack_base);
}

test "findStackMapping rejoins a [stack] line split across chunks" {
    const filler = "7f0000000000-7f0000001000 rw-p 00000000 00:00 0 /usr/lib/libc.so.6\n";
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    while (content.items.len < maps_chunk_size - 10) {
        try content.appendSlice(std.testing.allocator, filler);
    }
    // Ends mid-line, so the [stack] entry can only be parsed after the carry
    // from the previous chunk is prepended.
    try content.appendSlice(std.testing.allocator, "7ffe0000-7ff");
    try content.appendSlice(std.testing.allocator, "ff000 rw-p 00000000 00:00 0 [stack]\n");

    var buf: [maps_line_carry + maps_chunk_size]u8 = undefined;
    var reader = SliceReader{ .content = content.items };
    const bounds = findStackMapping(&reader, 0x7fff8000, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0x7ffff000), bounds.stack_base);
}

test "findStackMapping returns null when no [stack] line exists" {
    var buf: [maps_line_carry + maps_chunk_size]u8 = undefined;
    var reader = SliceReader{ .content = "7f0000000000-7f0000001000 rw-p 00000000 00:00 0 [heap]\n" };
    try std.testing.expect(findStackMapping(&reader, 0x7fff8000, &buf) == null);
}

// FS Segment Setup (TEB)

/// Configures the FS segment for the current thread.
pub fn setupFS(teb_ptr: *anyopaque) !void {
    const arch = builtin.target.cpu.arch;

    if (arch == .x86) {
        // x86: set_thread_area is a Linux-specific syscall for
        // configuring x86 segment descriptors (needed for Win32 FS: TEB access).
        // A thread inherits its creator's descriptors, and there are only three
        // per thread: ask for a free one (-1) once, then replace that one.
        const known = teb.tebFsSelector();
        var desc: [4]u32 = [_]u32{
            if (known == 0) 0xFFFFFFFF else known >> 3, // entry_number
            @truncate(@intFromPtr(teb_ptr)), // base_addr
            0xfffff, // limit
            0 | (1 << 0) | (0 << 1) | (0 << 3) | (1 << 4) | (0 << 5) | (1 << 6),
        };

        const rc = linux.syscall1(.set_thread_area, @intFromPtr(&desc));
        if (rc > 0xfffff000) {
            log.err("set_thread_area failed: {d}", .{rc});
            return error.SetThreadAreaFailed;
        }

        const entry_number = desc[0];
        const selector: u16 = @intCast((entry_number << 3) | 3); // RPL 3

        asm volatile ("mov %[sel], %%fs"
            :
            : [sel] "r" (selector),
        );

        // Save selector globally for timer threads that need to set FS for game callbacks
        teb.setTebFsSelector(selector);

        log.info("FS segment initialized with selector 0x{X}, TEB at 0x{X}", .{ selector, @intFromPtr(teb_ptr) });
    } else if (arch == .x86_64) {
        const entry_number = ldtEntryFor(@truncate(@intFromPtr(teb_ptr))) orelse {
            log.err("no LDT entry left for the TEB at 0x{X}", .{@intFromPtr(teb_ptr)});
            return error.SetThreadAreaFailed;
        };
        _ = linux.syscall2(.arch_prctl, ARCH_GET_FS, @intFromPtr(&host_fs_bases[entry_number]));
        has_wrfsbase = linux.getauxval(std.elf.AT.HWCAP2) & 2 != 0;

        // 32-bit compat mode code (CS=0x23) reaches the TEB through the fs:
        // prefix (e.g. `mov eax, fs:[0]` for SEH chain).
        // set_thread_area is not available on x86_64, but modify_ldt is.
        const teb_addr_32: u32 = @truncate(@intFromPtr(teb_ptr));
        const ldt_entry = extern struct {
            entry_number: u32,
            base_addr: u32,
            limit: u32,
            flags: u32,
        }{
            .entry_number = @intCast(entry_number),
            .base_addr = teb_addr_32,
            .limit = 0xFFFFF, // 4GB (granularity=page)
            .flags = (1 << 0) | // seg_32bit
                (0 << 3) | // contents = data
                (0 << 1) | // read_exec_only = 0 (writable)
                (1 << 4) | // limit_in_pages = 1 (4K granularity)
                (0 << 5) | // seg_not_present = 0 (present)
                (1 << 6), // useable = 1
        };
        const rc2 = linux.syscall3(.modify_ldt, 1, @intFromPtr(&ldt_entry), @sizeOf(@TypeOf(ldt_entry))); // 1 = write
        if (rc2 > 0xfffffffffffff000) {
            log.warn("modify_ldt failed on x86_64: {d} (compat mode FS won't work)", .{rc2});
        } else {
            // LDT selector: (entry_number << 3) | 0x4 (LDT bit) | 0x3 (RPL 3)
            const selector: u16 = @intCast((entry_number << 3) | 0x4 | 0x3);
            guest_fs = selector;
            log.info("FS LDT entry set for compat mode: selector=0x{X}, TEB at 0x{X}", .{ selector, teb_addr_32 });
        }
    } else {
        return; // Unsupported architecture
    }
}

test "every thread keeps its own TEB in FS across context switches" {
    if (comptime !is_x86_64 or builtin.target.os.tag != .linux) return error.SkipZigTest;
    const size = 4096;
    const tebs = try mmap(null, 4 * size, false, -1, 0, false, false);
    defer munmap(tebs);

    const Ctx = struct {
        started: std.atomic.Value(u32) = .init(0),
        wrong: std.atomic.Value(u32) = .init(0),

        threadlocal var own_teb: usize = 0;

        fn run(ctx: *@This(), own: usize) void {
            const host_base = hostBase();
            setupFS(@ptrFromInt(own)) catch {
                _ = ctx.wrong.fetchAdd(1000, .monotonic);
                _ = ctx.started.fetchAdd(1, .monotonic);
                return;
            };
            own_teb = own;
            _ = ctx.started.fetchAdd(1, .monotonic);
            while (ctx.started.load(.monotonic) < 4) sleep(100 * std.time.ns_per_us);
            for (0..20) |_| {
                // No host code may run in between.
                loadGuestFs(guestFs());
                rawSleep();
                const self = asm volatile ("movl %%fs:0x18, %[out]"
                    : [out] "=r" (-> u32),
                );
                loadHostFs();
                // Already on host TLS: a second call must leave it alone.
                loadHostFs();
                if (self != own or ownTeb() != own or hostBase() != host_base) _ = ctx.wrong.fetchAdd(1, .monotonic);
            }
            releaseFs();
        }
        noinline fn ownTeb() usize {
            return own_teb;
        }
        fn rawSleep() void {
            const ts: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_us };
            _ = linux.syscall2(.nanosleep, @intFromPtr(&ts), 0);
        }
        fn hostBase() usize {
            var base: usize = 0;
            _ = linux.syscall2(.arch_prctl, ARCH_GET_FS, @intFromPtr(&base));
            return base;
        }
    };
    var ctx: Ctx = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        const own = @intFromPtr(tebs.ptr) + i * size;
        @as(*u32, @ptrFromInt(own + 0x18)).* = @intCast(own);
        thread.* = try std.Thread.spawn(.{}, Ctx.run, .{ &ctx, own });
    }
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(u32, 0), ctx.wrong.load(.monotonic));
}

test "a stub called from guest code reaches host thread-locals" {
    if (comptime !is_x86_64 or builtin.target.os.tag != .linux) return error.SkipZigTest;
    const compat_thunks = @import("../x86/compat_thunks.zig");
    const thunks = @import("../x86/thunks.zig");
    const Guest = struct {
        threadlocal var marker: u32 = 0;

        fn stub(seh_head: u32) callconv(@import("../calling_convention.zig").WINAPI) u32 {
            // The allocator indexes its state by a thread-local.
            std.testing.allocator.free(std.testing.allocator.alloc(u8, 64) catch return 0);
            return if (seh_head == 0xFFFFFFFF) marker else 1;
        }
        fn run(teb_mem: []u8, code: u32, result: *u32) void {
            marker = 42;
            setupFS(teb_mem.ptr) catch return;
            defer releaseFs();
            for (0..3) |_| {
                result.* = compat_thunks.callCompat32(code, 0, 0, 0);
                if (result.* != 42 or marker != 42) return;
            }
        }
    };
    const saved_handoff = .{ compat_handoff.pool_range, compat_handoff.dispatch_from_signal };
    defer {
        compat_handoff.pool_range = saved_handoff[0];
        compat_handoff.dispatch_from_signal = saved_handoff[1];
    }
    try compat_thunks.init();
    var saved_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.SEGV, &.{
        .handler = .{ .sigaction = &sigsegvHandler },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.SIGINFO | std.posix.SA.NODEFER,
    }, &saved_action);
    defer std.posix.sigaction(std.posix.SIG.SEGV, &saved_action, null);

    const stub = compat_thunks.allocThunk(thunks.registerNativeThunk("test_tls", @intFromPtr(&Guest.stub), 4, .stdcall)).?;
    // mov eax, fs:[0]; push eax; mov ecx, stub; call ecx; ret
    var code = [_]u8{ 0x64, 0xA1, 0, 0, 0, 0, 0x50, 0xB9, 0, 0, 0, 0, 0xFF, 0xD1, 0xC3 };
    std.mem.writeInt(u32, code[8..12], stub, .little);
    const guest = compat_thunks.allocData(&code, code.len).?;

    const teb_mem = try mmap(null, 4096, false, -1, 0, false, false);
    defer munmap(teb_mem);
    std.mem.writeInt(u32, teb_mem[0..4], 0xFFFFFFFF, .little); // The empty SEH chain.
    var result: u32 = 0;
    const thread = try std.Thread.spawn(.{}, Guest.run, .{ teb_mem, guest, &result });
    thread.join();
    try std.testing.expectEqual(@as(u32, 42), result);
}

// Memory Protection

/// Changes the protection of a memory region.
pub fn mprotect(addr: usize, len: usize, readable: bool, writable: bool, executable: bool) !void {
    var prot: std.posix.PROT = .{};
    if (readable) prot.READ = true;
    if (writable) prot.WRITE = true;
    if (executable and (comptime is_x86 or is_x86_64)) prot.EXEC = true;
    const rc = std.os.linux.mprotect(@ptrFromInt(addr), len, prot);
    if (@as(isize, @bitCast(rc)) < 0) {
        log.err("mprotect(0x{X}, {d}) failed: errno {}", .{ addr, len, std.os.linux.errno(rc) });
        return error.MprotectFailed;
    }
}

/// Mark a memory region as read-write-execute. Used when VirtualAlloc
/// re-commits a region with PAGE_EXECUTE_* protection.
pub fn mprotectExec(addr: *anyopaque, len: usize) !void {
    if (comptime !is_x86 and !is_x86_64) return;
    const aligned_addr = @intFromPtr(addr) & ~@as(usize, 4095);
    const aligned_len = ((@intFromPtr(addr) + len + 4095) & ~@as(usize, 4095)) - aligned_addr;
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
    const rc = std.os.linux.mprotect(@ptrFromInt(aligned_addr), aligned_len, prot);
    if (@as(isize, @bitCast(rc)) < 0) {
        log.err("mprotectExec(0x{X}, {d}) failed: errno {}", .{ aligned_addr, aligned_len, std.os.linux.errno(rc) });
        return error.MprotectFailed;
    }
}

// Pipe / Dup

/// 32/64-bit lseek wrapper. Returns the new file position, or -1 on error.
pub fn lseek(fd: i32, offset: i64, whence: u32) i64 {
    if (@sizeOf(usize) == 8) {
        const rc = std.os.linux.lseek(fd, offset, whence);
        const signed: isize = @bitCast(rc);
        if (signed < 0) return -1;
        return signed;
    } else {
        var result: i64 = 0;
        const rc = std.os.linux.llseek(fd, @bitCast(offset), &result, whence);
        const signed: isize = @bitCast(rc);
        if (signed < 0) return -1;
        return @bitCast(result);
    }
}

test "lseek normalizes native errors and preserves file positions" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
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

/// Creates a unidirectional data channel. Both ends are close-on-exec:
/// a guest pipe handed to CreateProcess must not leak into the child,
/// where it would keep the pipe (and any port behind it) alive past
/// its owner. Linux-only; other native targets keep plain pipe().
pub fn pipe() ![2]std.posix.fd_t {
    var fds: [2]i32 = undefined;
    if (comptime builtin.target.os.tag == .linux) {
        const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
        const signed: isize = @bitCast(rc);
        if (signed < 0) return error.PipeFailed;
    } else {
        const rc = std.os.linux.pipe(&fds);
        if (@as(isize, @bitCast(rc)) < 0) return error.PipeFailed;
    }
    return fds;
}

/// Duplicates a file descriptor, close-on-exec on Linux (see pipe()).
pub fn dup(fd: std.posix.fd_t) !std.posix.fd_t {
    if (comptime builtin.target.os.tag == .linux) {
        // F_DUPFD_CLOEXEC picks the lowest free descriptor >= 0 with
        // close-on-exec set (dup3 would need a chosen target fd).
        const fcntl_rc = std.os.linux.fcntl(fd, std.os.linux.F.DUPFD_CLOEXEC, 0);
        const signed: isize = @bitCast(fcntl_rc);
        if (signed < 0) return error.DupFailed;
        return @intCast(fcntl_rc);
    }
    const rc = std.os.linux.dup(fd);
    const signed: isize = @bitCast(rc);
    if (signed < 0) return error.DupFailed;
    return @intCast(rc);
}

const FileId = @import("../platform.zig").FileId;
const FsyncError = @import("../platform.zig").FsyncError;

/// Device and inode of `path` via raw statx (avoids std.Io TLS, which faults
/// inside the compat-mode SIGSEGV dispatch handler).
pub fn fileId(path: []const u8) ?FileId {
    if (comptime builtin.target.os.tag != .linux) return null;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const statx_mask: std.os.linux.STATX = .{ .TYPE = true, .INO = true };
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, @ptrCast(&buf), std.os.linux.AT.SYMLINK_NOFOLLOW, statx_mask, &st);
    if (@as(isize, @bitCast(rc)) < 0 or !st.mask.INO) return null;
    return .{ .dev_major = st.dev_major, .dev_minor = st.dev_minor, .ino = st.ino };
}

pub fn fsync(fd: i32) FsyncError!void {
    if (comptime builtin.target.os.tag != .linux) return;
    while (true) {
        const err = std.os.linux.errno(std.os.linux.fsync(fd));
        switch (err) {
            .SUCCESS => return,
            .INTR => continue,
            .BADF => return error.BadFile,
            .INVAL => return error.InvalidArg,
            .NOSPC, .DQUOT => return error.DiskFull,
            else => return error.IoError,
        }
    }
}

// Signal Handler Setup

const signal_context = @import("signal_context.zig");
const ucontext_t = signal_context.ucontext_t;

fn autoCommitPage(page_addr: usize) bool {
    const result = std.posix.mmap(
        @ptrFromInt(page_addr),
        4096,
        .{ .READ = true, .WRITE = true, .EXEC = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },
        -1,
        0,
    ) catch null;
    return result != null;
}

fn writeStderrRaw(msg: []const u8) void {
    _ = std.os.linux.write(2, msg.ptr, msg.len);
}

const fault_hooks: fault_handler.Hooks = .{
    .compat_cs = 0x23,
    .host_cs = 0x33,
    .read_exception_list = &readExceptionList,
    .auto_commit_page = &autoCommitPage,
    .write_stderr = &writeStderrRaw,
    .exit_process = &exitProcess,
};

/// Central signal handler for memory faults (SIGSEGV), illegal instructions (SIGILL),
/// and floating-point exceptions (SIGFPE) occurring during natively executed guest code.
/// `installSegfaultHandler` registers this handler for those three signals only; SIGBUS
/// is not installed.
fn sigsegvHandler(sig: std.posix.SIG, info: *const std.posix.siginfo_t, ctx_ptr: ?*anyopaque) callconv(.c) void {
    const uctx = @as(*ucontext_t, @ptrCast(@alignCast(ctx_ptr.?)));
    if (comptime !is_x86_64) return fault_handler.handleFault(sig, info, uctx, fault_hooks);
    loadHostFs();
    fault_handler.handleFault(sig, info, uctx, fault_hooks);
    // Sigreturn leaves FS alone, and `uctx` can resume either side.
    if (signal_context.getCs(uctx) == 0x23) loadGuestFs(guestFs());
}

/// Install the SIGSEGV/SIGFPE/SIGILL handler.
pub fn installSegfaultHandler() void {
    if (comptime !is_x86 and !is_x86_64) return;
    // SA_NODEFER allows the signal to be delivered while its handler is running.
    // This is required for x86_64 compat mode: callCompat32 enters compat mode
    // via iretq, and nested INT 0xFE signals must be delivered within the
    // handler context (e.g., DllMain -> _initterm -> callCompat32 -> init func).
    var act = std.posix.Sigaction{
        .handler = .{ .sigaction = &sigsegvHandler },
        .mask = std.posix.sigemptyset(),
        // No SA_RESTART: a faulting guest instruction is followed by a long
        // stretch of host code in stub context, and an interrupted blocking
        // syscall there must surface EINTR (retried where it matters) rather
        // than restart.
        .flags = std.posix.SA.SIGINFO | std.posix.SA.NODEFER,
    };
    std.posix.sigaction(std.posix.SIG.SEGV, &act, null);
    std.posix.sigaction(std.posix.SIG.FPE, &act, null);
    std.posix.sigaction(std.posix.SIG.ILL, &act, null);

    if (comptime is_x86_64 and builtin.target.os.tag == .linux) {
        _ = std.os.linux.prctl(38, 1, 0, 0, 0); // PR_SET_NO_NEW_PRIVS
        _ = std.os.linux.syscall2(std.os.linux.SYS.arch_prctl, 0x1012, 0); // ARCH_SET_CPUID
    }
}

/// Map the null page for compatibility (may fail due to mmap_min_addr).
pub fn mapNullPage() void {
    if (comptime !is_x86 and !is_x86_64) return;
    _ = std.posix.mmap(
        @ptrFromInt(0),
        4096,
        .{ .READ = true, .WRITE = true, .EXEC = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },
        -1,
        0,
    ) catch |e| {
        // Non-fatal: some programs work without NULL page mapping, but
        // Delphi apps that read NULL pointers will segfault without it.
        log.warn("failed to map null page (mmap_min_addr?): {}; Delphi NULL reads may crash", .{e});
    };
}

/// Increase the stack rlimit to avoid C1063.
pub fn raiseStackLimit() void {
    if (comptime !is_x86 and !is_x86_64) return;
    if (@hasDecl(std.posix, "getrlimit")) {
        if (std.posix.getrlimit(.STACK)) |rlim| {
            var new_rlim = rlim;
            new_rlim.cur = rlim.max;
            _ = std.posix.setrlimit(.STACK, new_rlim) catch |e| {
                log.warn("failed to raise stack limit: {}; deep recursion (MSVC _chkstk) may fail", .{e});
            };
        } else |_| {}
    }
}

test "a jump to an unmapped address ends the process" {
    if (comptime !is_x86_64 or builtin.target.os.tag != .linux) return error.SkipZigTest;
    const pid: linux.pid_t = @intCast(linux.fork());
    if (pid == 0) {
        // Not the crash message, which reads as a failure of this run.
        _ = linux.dup2(@intCast(linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0)), 2);
        installSegfaultHandler();
        @as(*const fn () callconv(.c) void, @ptrFromInt(0xBAD000))();
        exitProcess(2);
    }
    var status: i32 = 0;
    for (0..1000) |_| {
        if (linux.wait4(pid, &status, linux.W.NOHANG, null) == @as(usize, @intCast(pid))) break;
        sleep(10 * std.time.ns_per_ms);
    } else {
        _ = linux.kill(pid, .KILL);
        _ = linux.wait4(pid, &status, 0, null);
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(linux.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(1, linux.W.EXITSTATUS(@bitCast(status)));
}
