//! WASM platform abstraction.
//!
//! This module provides the WASM implementation of the platform interface,
//! including memory management, threading (stubbed), and system information.

const std = @import("std");
const runtime = @import("../runtime.zig");

pub const is_wasm = true;
pub const is_native = false;
pub const is_x86 = false;
pub const is_x86_64 = false;

/// Bounds of the stack region.
pub const StackBounds = struct {
    stack_base: usize,
    stack_limit: usize,
};

pub fn yield() void {
    // There is no other thread, but a timer or a sound can be due.
    if (runtime.run_due) |run| run(0);
}

pub const sleep = runtime.hostSleep;

pub const Mutex = struct {
    /// Locks the mutex.
    pub fn lock(_: *@This()) void {}
    /// Unlocks the mutex.
    pub fn unlock(_: *@This()) void {}
    /// Attempts to lock the mutex without blocking.
    pub fn tryLock(_: *@This()) bool {
        return true;
    }
};

/// Spawns a new thread. Returns true on success.
pub fn spawnThread(func: anytype, args: anytype) bool {
    _ = func;
    _ = args;
    // WASM is currently single-threaded in Zine
    return false;
}

/// Returns the current thread's exception list head (from FS:[0]).
pub fn readExceptionList() u32 {
    return 0xFFFFFFFF;
}

pub fn mmap(
    hint: ?[*]align(4096) u8,
    size: usize,
    executable: bool,
    file_fd: i32,
    file_offset: u64,
    shared: bool,
    fixed: bool,
) ![]align(4096) u8 {
    _ = hint;
    _ = executable;
    _ = shared;
    _ = fixed;

    const slice = try std.heap.page_allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(4096), size);
    errdefer std.heap.page_allocator.free(slice);

    // When a file descriptor is provided, read file content into the mapping
    // (e.g. CreateFileMappingA + MapViewOfFileEx used by LINK.EXE).
    if (file_fd >= 0) {
        const file = std.Io.File{ .handle = file_fd, .flags = .{ .nonblocking = false } };
        // A short read means the file ends inside the mapping, which Windows
        // zero-fills. A read error is different: it is propagated, or the
        // mapping would look valid but hold no file data.
        const bytes_read = try file.readPositionalAll(runtime.io(), slice, file_offset);
        if (bytes_read < slice.len) @memset(slice[bytes_read..], 0);
    }
    return slice;
}

pub fn munmap(slice: []align(4096) u8) void {
    std.heap.page_allocator.free(slice);
}

/// See `platform.guest_process_id`.
pub const guest_process_id: u32 = 4;

/// Terminates the current process with the given exit code.
/// Note: wasmtime clamps exit codes ≥126 to 1; wasmer passes them through.
pub fn exitProcess(code: u8) noreturn {
    std.process.exit(code);
}

pub fn timestamp() i64 {
    return 0;
}

pub fn getStackBounds(frame_addr: usize) StackBounds {
    _ = frame_addr;
    // On WASM we don't have easy access to stack bounds
    return .{
        .stack_base = 0,
        .stack_limit = 0,
    };
}

pub fn setupFS(teb_ptr: *anyopaque) !void {
    _ = teb_ptr;
    // No-op on WASM (interpreter uses cpu.fs_base directly)
}

pub fn releaseFs() void {}

pub fn installSegfaultHandler() void {}

pub fn mapNullPage() void {
    // No-op on WASM
}

pub fn raiseStackLimit() void {
    // No-op on WASM
}

pub fn mprotect(addr: usize, len: usize, readable: bool, writable: bool, executable: bool) !void {
    _ = addr;
    _ = len;
    _ = readable;
    _ = writable;
    _ = executable;
}

pub fn mprotectExec(addr: *anyopaque, len: usize) !void {
    _ = addr;
    _ = len;
}

pub fn pipe() ![2]i32 {
    return error.SystemResources;
}

/// Duplicates not closed yet, by descriptor.
var duplicates: [256]u8 = @splat(0);

/// WASI preview 1 has no dup. A duplicate shares the file position of its
/// original, so the same number serves for both until each has been closed.
pub fn dup(fd: i32) !i32 {
    var stat: std.os.wasi.fdstat_t = undefined;
    if (fd < 0 or fd >= duplicates.len or std.os.wasi.fd_fdstat_get(fd, &stat) != .SUCCESS) return error.SystemResources;
    const count = &duplicates[@intCast(fd)];
    if (count.* == std.math.maxInt(u8)) return error.SystemResources;
    count.* += 1;
    return fd;
}

/// Whether a close of `fd` only ends a duplicate, which leaves the file open.
pub fn closeDuplicate(fd: i32) bool {
    if (fd < 0 or fd >= duplicates.len or duplicates[@intCast(fd)] == 0) return false;
    duplicates[@intCast(fd)] -= 1;
    return true;
}

/// Seek on WASM: the fd is a WASI fd, so delegate to fd_seek.
/// Returns the new file position, or -1 on error.
pub fn lseek(fd: i32, offset: i64, whence: u32) i64 {
    const w = std.enums.fromInt(std.os.wasi.whence_t, whence) orelse return -1;
    var new_offset: u64 = undefined;
    const rc = std.os.wasi.fd_seek(fd, offset, w, &new_offset);
    if (rc != .SUCCESS) return -1;
    return @intCast(new_offset);
}

const FileId = @import("../platform.zig").FileId;
const FsyncError = @import("../platform.zig").FsyncError;

pub fn fileId(path: []const u8) ?FileId {
    _ = path;
    return null;
}

pub fn fsync(fd: i32) FsyncError!void {
    _ = fd;
}
