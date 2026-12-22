//! Platform backend: macOS (aarch64 / x86_64).
//!
//! Uses POSIX/Darwin syscalls via libSystem (std.c / std.posix) and std.Thread.
//! Guest 32-bit x86 code always runs through the software interpreter on macOS,
//! so hardware segment setup (FS), direct-exec signal handlers, and W^X JIT
//! executable mappings are not needed.

const std = @import("std");
const runtime = @import("../runtime.zig");

pub const is_wasm = false;
pub const is_native = true;
pub const is_x86 = false;
pub const is_x86_64 = false;

// Threading

pub fn yield() void {
    std.Thread.yield() catch {};
}

pub fn sleep(ns: u64) void {
    var req = std.c.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var rem: std.c.timespec = undefined;
    while (std.c.nanosleep(&req, &rem) != 0) {
        if (std.posix.errno(-1) != .INTR) break;
        if (rem.sec == 0 and rem.nsec == 0) break;
        req = rem;
    }
}

pub const Mutex = runtime.Mutex;

pub fn saveHostFsBase() void {}

pub fn useHostFs() u16 {
    return 0;
}

pub fn restoreFs(sel: u16) void {
    _ = sel;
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
    _ = executable; // Guest code runs in the software interpreter; avoid W^X on macOS.
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    var flags: std.posix.MAP = if (shared) .{ .TYPE = .SHARED } else .{ .TYPE = .PRIVATE };
    if (file_fd == -1) {
        flags.ANONYMOUS = true;
    }
    // Never pass MAP_FIXED on macOS: it silently unmaps existing mappings.
    // Treat `fixed` as a hint only and fall back to any address.
    _ = fixed;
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
    _ = executable; // Guest code runs in the software interpreter; avoid W^X on macOS.
    var prot: std.posix.PROT = .{};
    if (readable) prot.READ = true;
    if (writable) prot.WRITE = true;
    const page_size = std.heap.page_size_min;
    const aligned_addr = addr & ~(page_size - 1);
    const aligned_len = ((addr + len + page_size - 1) & ~(page_size - 1)) - aligned_addr;
    const ptr: *align(page_size) anyopaque = @ptrFromInt(aligned_addr);
    if (std.c.mprotect(ptr, aligned_len, prot) != 0) {
        return error.MprotectFailed;
    }
}

pub fn mprotectExec(addr: *anyopaque, len: usize) !void {
    _ = addr;
    _ = len;
    // No-op on macOS: guest code runs in the software interpreter.
}

// Process

pub const guest_process_id: u32 = 4;

pub fn exitProcess(code: u8) noreturn {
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
    _ = teb_ptr;
}

pub fn installSegfaultHandler() void {}

pub fn mapNullPage() void {}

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
