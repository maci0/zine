//! POSIX filesystem primitives for Win32 stubs.
//!
//! This module provides a minimal POSIX-like filesystem layer that performs
//! Win32-to-POSIX path translation and handles case-insensitive file access
//! on platforms that don't support it natively (like Linux).
//!
//! Lives beside `host_io.zig`, not under `msvcrt/`: kernel32, rcdll and
//! host_io all reach it, so housing it in one DLL's stub directory made
//! every other consumer import across another stub's internals.

const std = @import("std");
const log = @import("../log.zig");
const runtime = @import("../runtime.zig");
const path_utils = @import("../path_utils.zig");
const builtin = @import("builtin");

/// Read-only access.
pub const O_RDONLY: u32 = 0;
/// Write-only access.
pub const O_WRONLY: u32 = 1;
/// Read-write access.
pub const O_RDWR: u32 = 2;
/// Create file if it does not exist.
pub const O_CREAT: u32 = 0x40;
/// Truncate file to zero length.
pub const O_TRUNC: u32 = 0x200;
/// Append data to the end of the file.
pub const O_APPEND: u32 = 0x400;
/// Fail the open when O_CREAT names a file that already exists.
pub const O_EXCL: u32 = 0x80;

/// Marks a just-opened fd close-on-exec where the open path did not set it
/// (non-Linux `std.Io` opens). Without it a guest fd is inherited across
/// `CreateProcess`/`_spawnvp` execve and keeps its file/port alive long
/// past its owner. Linux raw opens already pass CLOEXEC; setting it again
/// is idempotent. Best-effort: only Linux exposes the flag here.
fn markCloexec(fd: std.posix.fd_t) void {
    if (comptime builtin.target.os.tag == .linux) {
        _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFD, 1);
    }
}

fn fileFromFd(fd: std.posix.fd_t) std.Io.File {
    return std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
}

// statx mask matching std's Io/Threaded.zig constants, so the conversion
// produces a std.Io.File.Stat with identical semantics.
const linux_statx_request: std.os.linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .ATIME = true,
    .MTIME = true,
    .CTIME = true,
    .INO = true,
    .SIZE = true,
    .NLINK = true,
    .BLOCKS = true,
};
const linux_statx_check: std.os.linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .ATIME = false,
    .MTIME = true,
    .CTIME = true,
    .INO = true,
    .SIZE = true,
    .NLINK = true,
    .BLOCKS = false,
};

fn statFromLinuxStatx(stx: *const std.os.linux.Statx) ?std.Io.File.Stat {
    const actual_mask_int: u32 = @bitCast(stx.mask);
    const wanted_mask_int: u32 = @bitCast(linux_statx_check);
    if ((actual_mask_int | wanted_mask_int) != actual_mask_int) return null;
    return .{
        .inode = stx.ino,
        .nlink = stx.nlink,
        .size = stx.size,
        .permissions = .fromMode(stx.mode),
        .kind = switch (stx.mode & std.os.linux.S.IFMT) {
            std.os.linux.S.IFDIR => .directory,
            std.os.linux.S.IFCHR => .character_device,
            std.os.linux.S.IFBLK => .block_device,
            std.os.linux.S.IFREG => .file,
            std.os.linux.S.IFIFO => .named_pipe,
            std.os.linux.S.IFLNK => .sym_link,
            std.os.linux.S.IFSOCK => .unix_domain_socket,
            else => .unknown,
        },
        .atime = if (!stx.mask.ATIME) null else .{
            .nanoseconds = @intCast(@as(i128, stx.atime.sec) * std.time.ns_per_s + stx.atime.nsec),
        },
        .mtime = .{ .nanoseconds = @intCast(@as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec) },
        .ctime = .{ .nanoseconds = @intCast(@as(i128, stx.ctime.sec) * std.time.ns_per_s + stx.ctime.nsec) },
        .block_size = if (stx.mask.BLOCKS) stx.blksize else 1,
    };
}

/// Null-terminate a slice in a stack buffer (statx/open/faccessat need
/// [*:0]const u8 paths). Returns null if the path is too long.
fn nullTermBuf(path: []const u8, buf: *[std.posix.PATH_MAX]u8) ?[*:0]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

/// Raw fstat on Linux (see fsStatLinux for why std.Io is avoided). Public so
/// host_io.statFile can share the same TLS-safe implementation.
pub fn fstatFdLinux(fd: i32) ?std.Io.File.Stat {
    const linux = std.os.linux;
    var stx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux_statx_request, &stx);
    if (@as(isize, @bitCast(rc)) < 0) return null;
    return statFromLinuxStatx(&stx);
}

/// fsStat on native Linux: raw syscalls only. std.Io.Dir goes through
/// Io.Threaded (futex/TLS), which faults when invoked from a stub running
/// inside the compat-mode SIGSEGV dispatch handler (FS points at the guest
/// TEB, so per-thread TLS reads land in guest memory).
fn fsStatLinux(path: []const u8) ?std.Io.File.Stat {
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_nt = nullTermBuf(path, &buf) orelse return null;
    var stx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, path_nt, linux.AT.NO_AUTOMOUNT, linux_statx_request, &stx);
    if (@as(isize, @bitCast(rc)) < 0) return null;
    return statFromLinuxStatx(&stx);
}

/// fsAccess on native Linux: faccessat directly (see fsStatLinux for why).
fn fsAccessLinux(path: []const u8) bool {
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_nt = nullTermBuf(path, &buf) orelse return false;
    const rc = linux.faccessat(linux.AT.FDCWD, path_nt, 4, 0); // R_OK
    return @as(isize, @bitCast(rc)) == 0;
}

fn fsCreateFileLinux(path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_nt = nullTermBuf(path, &buf) orelse return error.FileNotFound;
    var oflags: linux.O = .{ .CREAT = true, .CLOEXEC = true };
    oflags.ACCMODE = if (flags.read) .RDWR else .WRONLY;
    if (flags.truncate) oflags.TRUNC = true;
    if (flags.exclusive) oflags.EXCL = true;
    const rc = linux.open(path_nt, oflags, 0o666);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return error.FileNotFound;
    return fileFromFd(@intCast(fd));
}

fn fsOpenFileLinux(path: []const u8, mode: std.Io.Dir.OpenFileOptions) !std.Io.File {
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_nt = nullTermBuf(path, &buf) orelse return error.FileNotFound;
    var oflags: linux.O = .{ .CLOEXEC = true };
    oflags.ACCMODE = switch (mode.mode) {
        .read_only => .RDONLY,
        .write_only => .WRONLY,
        .read_write => .RDWR,
    };
    const rc = linux.open(path_nt, oflags, 0);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return error.FileNotFound;
    return fileFromFd(@intCast(fd));
}

fn fsStat(path: []const u8) ?std.Io.File.Stat {
    if (comptime builtin.target.os.tag == .linux) return fsStatLinux(path);
    if (std.fs.path.isAbsolute(path)) {
        if (comptime @import("builtin").target.os.tag != .wasi) {
            return std.Io.Dir.cwd().statFile(runtime.io(), path, .{}) catch null;
        }
        if (path_utils.resolveWasiPath(path)) |resolved| {
            return resolved.dir.statFile(runtime.io(), resolved.rel_path, .{}) catch null;
        }
        return null;
    } else {
        return std.Io.Dir.cwd().statFile(runtime.io(), path, .{}) catch null;
    }
}

fn fsAccess(path: []const u8) bool {
    const trace = @import("../trace.zig");
    if (trace.enable_tracing) trace.print("POSIX_FS ACCESS: '{s}'\n", .{path});
    if (comptime builtin.target.os.tag == .linux) return fsAccessLinux(path);
    if (std.fs.path.isAbsolute(path)) {
        if (comptime @import("builtin").target.os.tag != .wasi) {
            if (std.Io.Dir.openFileAbsolute(runtime.io(), path, .{})) |file| {
                file.close(runtime.io());
                return true;
            } else |_| {}
            return false;
        }
        if (path_utils.resolveWasiPath(path)) |resolved| {
            if (resolved.dir.openFile(runtime.io(), resolved.rel_path, .{})) |file| {
                file.close(runtime.io());
                return true;
            } else |_| {}
        }
        return false;
    }

    // Use openFile+close instead of access/accessAbsolute — faccessat panics on WASI.
    if (std.Io.Dir.cwd().openFile(runtime.io(), path, .{})) |file| {
        file.close(runtime.io());
        return true;
    } else |_| {}
    return false;
}

fn fsCreateFile(path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    return fsFile(true, path, flags);
}

fn fsOpenFile(path: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    return fsFile(false, path, flags);
}

/// `create` selects the create or the open half of the std.Io.Dir API; path
/// resolution is identical for both.
fn fsFile(
    comptime create: bool,
    path: []const u8,
    flags: if (create) std.Io.Dir.CreateFileOptions else std.Io.Dir.OpenFileOptions,
) !std.Io.File {
    const io = runtime.io();
    if (comptime builtin.target.os.tag == .linux) {
        if (create) return fsCreateFileLinux(path, flags);
        return fsOpenFileLinux(path, flags);
    }
    if (std.fs.path.isAbsolute(path)) {
        if (comptime builtin.target.os.tag != .wasi) {
            if (create) return std.Io.Dir.createFileAbsolute(io, path, flags);
            return std.Io.Dir.openFileAbsolute(io, path, flags);
        }
        if (path_utils.resolveWasiPath(path)) |resolved| {
            if (create) return resolved.dir.createFile(io, resolved.rel_path, flags);
            return resolved.dir.openFile(io, resolved.rel_path, flags);
        }
        return error.FileNotFound;
    }

    // Relative path: the WASI cwd (fd 3) may be "/" rather than the real cwd
    // (zine-host preopens "/" first), so try every preopened dir.
    if (comptime builtin.target.os.tag == .wasi) {
        const Opener = struct {
            path: []const u8,
            io: std.Io,
            create_flags: if (create) std.Io.Dir.CreateFileOptions else std.Io.Dir.OpenFileOptions,
            pub fn tryDir(self: @This(), dir: std.Io.Dir) ?std.Io.File {
                const result = if (create) dir.createFile(self.io, self.path, self.create_flags) else dir.openFile(self.io, self.path, self.create_flags);
                return result catch null;
            }
        };
        return path_utils.tryWasiPreopens(std.Io.File, Opener{ .path = path, .io = io, .create_flags = flags }) orelse error.FileNotFound;
    }

    const result = if (create) std.Io.Dir.cwd().createFile(io, path, flags) else std.Io.Dir.cwd().openFile(io, path, flags);
    return result catch return error.FileNotFound;
}

fn tryLower(path: []const u8, buf: []u8) ?[]const u8 {
    if (path.len > buf.len) return null;
    @memcpy(buf[0..path.len], path);
    const len = path_utils.foldFilenameInPlace(buf, path.len);
    return buf[0..len];
}

/// Get status information on a file.
/// Implementation status: Partially implemented
pub fn stat(path: [*:0]const u8) ?std.Io.File.Stat {
    const span = std.mem.span(path);
    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(span, &host_buf);
    if (host_len == 0) return null;
    const p = host_buf[0..host_len];

    // Try exact path
    if (fsStat(p)) |s| return s;

    // Try lowercased filename (skip syscall if already identical)
    var lower_buf: [1024]u8 = undefined;
    if (tryLower(p, &lower_buf)) |lower_p| {
        if (!std.mem.eql(u8, lower_p, p)) {
            if (fsStat(lower_p)) |s| return s;
        }
    }

    // Try case-insensitive dir scan
    var ci_buf: [1024]u8 = undefined;
    if (path_utils.tryCaseInsensitiveResolve(p, &ci_buf)) |ci_path| {
        if (fsStat(ci_path)) |s| return s;
    }

    return null;
}

/// Determine file-access permissions.
/// Implementation status: Partially implemented
pub fn access(path: [*:0]const u8, mode: i32) i32 {
    _ = mode;
    const span = std.mem.span(path);
    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(span, &host_buf);
    if (host_len == 0) return -1;
    const p = host_buf[0..host_len];

    // Try exact path
    if (fsAccess(p)) return 0;

    // Try lowercased filename (skip syscall if already identical)
    var lower_buf: [1024]u8 = undefined;
    if (tryLower(p, &lower_buf)) |lower_p| {
        if (!std.mem.eql(u8, lower_p, p)) {
            if (fsAccess(lower_p)) return 0;
        }
    }

    // Try case-insensitive dir scan
    var ci_buf: [1024]u8 = undefined;
    if (path_utils.tryCaseInsensitiveResolve(p, &ci_buf)) |ci_path| {
        if (fsAccess(ci_path)) return 0;
    }

    return -1;
}

fn openOnePath(p: []const u8, flags: u32, is_write: bool, is_create: bool, is_trunc: bool, is_append: bool) ?i32 {
    if (is_write) {
        if (is_create) {
            if (fsCreateFile(p, .{
                .read = (flags & O_RDWR) != 0,
                .truncate = is_trunc,
                .exclusive = (flags & O_EXCL) != 0,
            })) |f| {
                if (is_append) _ = @import("../platform.zig").lseek(f.handle, 0, 2);
                markCloexec(f.handle);
                return @intCast(f.handle);
            } else |_| {}
        } else {
            if (fsOpenFile(p, .{
                .mode = if ((flags & O_RDWR) != 0) .read_write else .write_only,
            })) |f| {
                if (is_trunc) {
                    // O_TRUNC must actually truncate. If it fails (read-only
                    // mount, quota, permissions) the caller would otherwise
                    // get a valid fd on a file whose old contents survive, so
                    // a shorter write would leave stale trailing bytes in a
                    // file the guest believes is empty. Fail the open instead.
                    if (comptime builtin.target.os.tag == .linux) {
                        const rc = std.os.linux.ftruncate(f.handle, 0);
                        if (std.os.linux.errno(rc) != .SUCCESS) {
                            log.err("_open('{s}'): O_TRUNC ftruncate failed, errno {t}", .{ p, std.os.linux.errno(rc) });
                            _ = std.os.linux.close(f.handle);
                            return -1;
                        }
                    } else {
                        f.setLength(runtime.io(), 0) catch |err| {
                            log.err("_open('{s}'): O_TRUNC failed: {t}", .{ p, err });
                            f.close(runtime.io());
                            return -1;
                        };
                    }
                    if (@import("../platform.zig").lseek(f.handle, 0, 0) < 0) {
                        log.err("_open('{s}'): rewind after O_TRUNC failed", .{p});
                        if (comptime builtin.target.os.tag == .linux) {
                            _ = std.os.linux.close(f.handle);
                        } else {
                            f.close(runtime.io());
                        }
                        return -1;
                    }
                }
                if (is_append) _ = @import("../platform.zig").lseek(f.handle, 0, 2);
                markCloexec(f.handle);
                return @intCast(f.handle);
            } else |_| {}
        }
    } else {
        if (fsOpenFile(p, .{ .mode = .read_only })) |f| {
            markCloexec(f.handle);
            return @intCast(f.handle);
        } else |_| {}
    }
    return null;
}

/// Opens a file.
/// Implementation status: Partially implemented
pub fn open(path: [*:0]const u8, flags: u32, mode: u32) i32 {
    _ = mode;
    const span = std.mem.span(path);
    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(span, &host_buf);
    if (host_len == 0) return -1;

    const trace = @import("../trace.zig");
    if (trace.enable_tracing) trace.print("POSIX_FS OPEN: {s} (flags {d})\n", .{ host_buf[0..host_len], flags });

    const is_write = (flags & O_WRONLY) != 0 or (flags & O_RDWR) != 0;
    const is_create = (flags & O_CREAT) != 0;
    const is_trunc = (flags & O_TRUNC) != 0;
    const is_append = (flags & O_APPEND) != 0;

    const p0 = host_buf[0..host_len];
    var lower_buf: [1024]u8 = undefined;
    var ci_buf: [1024]u8 = undefined;

    // O_CREAT|O_EXCL is the guest's create-only-if-absent guard. The Win32
    // namespace is case-insensitive, so a variant spelling of an existing
    // file must fail here, not create a second file the guest cannot tell
    // apart from the first. Host O_EXCL only sees the exact spelling.
    if (is_create and (flags & O_EXCL) != 0) {
        if (fsStat(p0) != null) return -1;
        const p1 = tryLower(p0, &lower_buf);
        if (p1) |lp| {
            if (!std.mem.eql(u8, lp, p0) and fsStat(lp) != null) return -1;
        }
        if (path_utils.tryCaseInsensitiveResolve(p0, &ci_buf)) |cp| {
            if (fsStat(cp) != null) return -1;
        }
        if (openOnePath(p0, flags, is_write, is_create, is_trunc, is_append)) |fd| return fd;
        if (p1) |lp| {
            if (!std.mem.eql(u8, lp, p0)) {
                if (openOnePath(lp, flags, is_write, is_create, is_trunc, is_append)) |fd| return fd;
            }
        }
        return -1;
    }

    // Fast path: try the exact path first. Only fold/scan the directory when
    // the exact open fails (avoids an opendir/readdir scan on every open).
    if (openOnePath(p0, flags, is_write, is_create, is_trunc, is_append)) |fd| return fd;

    if (tryLower(p0, &lower_buf)) |p1| {
        if (!std.mem.eql(u8, p1, p0)) {
            if (openOnePath(p1, flags, is_write, is_create, is_trunc, is_append)) |fd| return fd;
        }
    }

    if (path_utils.tryCaseInsensitiveResolve(p0, &ci_buf)) |p2| {
        if (openOnePath(p2, flags, is_write, is_create, is_trunc, is_append)) |fd| return fd;
    }

    return -1;
}

/// Raw unlink (see fsStat for why std.Io is avoided on Linux).
fn fsDelete(path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const path_nt = nullTermBuf(path, &buf) orelse return false;
        const rc = std.os.linux.unlink(path_nt);
        return @as(isize, @bitCast(rc)) == 0;
    }
    std.Io.Dir.cwd().deleteFile(runtime.io(), path) catch return false;
    return true;
}

/// Outcome of a raw rename attempt.
pub const RenameOutcome = enum {
    /// The rename completed.
    ok,
    /// Failed because old and new paths live on different filesystems
    /// (Linux EXDEV / Zig error.CrossDevice).
    cross_device,
    /// Failed because the destination already exists and the caller asked
    /// for a no-replace rename (CRT `rename`, `MoveFile` without
    /// MOVEFILE_REPLACE_EXISTING). A rerun must not replace the file the
    /// first run produced.
    exists,
    /// Failed for any other reason.
    failed,
};

/// Raw rename (see fsStat for why std.Io is avoided on Linux). Distinguishes
/// the cross-filesystem case so Win32 MoveFile can fall back to copy+delete,
/// matching Windows where moving across volumes succeeds. `replace == false`
/// uses an atomic no-replace rename where the platform offers one
/// (Linux `renameat2(RENAME_NOREPLACE)`, `renamePreserve` elsewhere), so a
/// destination created between the caller's existence check and the rename
/// is reported `.exists` instead of being silently overwritten.
fn fsRename(old_path: []const u8, new_path: []const u8, replace: bool) RenameOutcome {
    if (comptime builtin.target.os.tag == .linux) {
        var old_buf: [std.posix.PATH_MAX]u8 = undefined;
        var new_buf: [std.posix.PATH_MAX]u8 = undefined;
        const old_nt = nullTermBuf(old_path, &old_buf) orelse return .failed;
        const new_nt = nullTermBuf(new_path, &new_buf) orelse return .failed;
        const rc = if (replace)
            std.os.linux.rename(old_nt, new_nt)
        else
            std.os.linux.renameat2(std.os.linux.AT.FDCWD, old_nt, std.os.linux.AT.FDCWD, new_nt, .{ .NOREPLACE = true });
        if (@as(isize, @bitCast(rc)) == 0) return .ok;
        // Syscalls return -errno; compare through linux.errno, not the raw
        // backing value (the raw form never matches and silently loses the
        // cross-device and exists distinctions).
        if (std.os.linux.errno(rc) == .XDEV) return .cross_device;
        if (!replace and std.os.linux.errno(rc) == .EXIST) return .exists;
        // Kernels without renameat2 report ENOSYS; fall back to the plain
        // rename. The caller already checked the destination under the
        // same single-threaded guest dispatch.
        if (!replace and std.os.linux.errno(rc) == .NOSYS) {
            const retry = std.os.linux.rename(old_nt, new_nt);
            if (@as(isize, @bitCast(retry)) == 0) return .ok;
            if (std.os.linux.errno(retry) == .XDEV) return .cross_device;
        }
        return .failed;
    }
    const cwd = std.Io.Dir.cwd();
    if (replace) {
        cwd.rename(old_path, cwd, new_path, runtime.io()) catch |err| switch (err) {
            error.CrossDevice => return .cross_device,
            else => return .failed,
        };
        return .ok;
    }
    cwd.renamePreserve(old_path, cwd, new_path, runtime.io()) catch |err| switch (err) {
        error.CrossDevice => return .cross_device,
        error.PathAlreadyExists => return .exists,
        error.OperationUnsupported => {
            // No atomic no-replace rename here; the caller already checked
            // the destination under the same single-threaded dispatch.
            cwd.rename(old_path, cwd, new_path, runtime.io()) catch |rename_err| switch (rename_err) {
                error.CrossDevice => return .cross_device,
                else => return .failed,
            };
        },
        else => return .failed,
    };
    return .ok;
}

/// Cross-filesystem move fallback: copy contents, then delete the source.
/// Regular files only (directory trees are not recursed). On Linux this uses
/// raw syscalls only, so it stays safe inside the compat-mode SIGSEGV
/// dispatch context (see fsStat for why std.Io is avoided there).
/// `replace == false` creates the destination exclusively, so a destination
/// that appeared since the caller's check is left intact and reported as a
/// failure here instead of being truncated.
fn copyDeleteMove(old_p: []const u8, new_p: []const u8, replace: bool) bool {
    if (comptime builtin.target.os.tag == .linux) return copyDeleteMoveLinux(old_p, new_p, replace);

    // Only regular files are copied.
    const st = fsStat(old_p) orelse return false;
    if (st.kind != .file) return false;

    const src = fsOpenFile(old_p, .{ .mode = .read_only }) catch return false;
    defer src.close(runtime.io());
    const dst = fsCreateFile(new_p, .{ .read = false, .truncate = replace, .exclusive = !replace }) catch return false;
    // Closed exactly once: error paths close before deleting the partial
    // destination, so the flag stops the defer from double-closing a
    // recycled descriptor.
    var dst_closed = false;
    defer if (!dst_closed) dst.close(runtime.io());

    var buf: [8192]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = src.readPositionalAll(runtime.io(), &buf, off) catch |err| {
            dst.close(runtime.io());
            dst_closed = true;
            if (!fsDelete(new_p)) {
                log.err("copyDeleteMove '{s}' -> '{s}': partial destination left behind after read failure ({d} bytes had been copied): {t}", .{ old_p, new_p, off, err });
            }
            return false;
        };
        if (n == 0) break;
        dst.writePositionalAll(runtime.io(), buf[0..n], off) catch |err| {
            dst.close(runtime.io());
            dst_closed = true;
            if (!fsDelete(new_p)) {
                log.err("copyDeleteMove '{s}' -> '{s}': partial destination left behind after write failure ({d} bytes had been copied): {t}", .{ old_p, new_p, off, err });
            }
            return false;
        };
        off += n;
    }
    // Sync before reporting success so a delayed writeback failure (full
    // disk, quota) fails the move with the partial destination removed,
    // instead of surfacing only when the source is already gone.
    dst.sync(runtime.io()) catch |err| {
        log.err("copyDeleteMove: syncing copied '{s}' from '{s}' failed: {t}", .{ new_p, old_p, err });
        dst.close(runtime.io());
        dst_closed = true;
        _ = fsDelete(new_p);
        return false;
    };
    dst.close(runtime.io());
    dst_closed = true;
    if (!fsDelete(old_p)) {
        log.err("copyDeleteMove: copied '{s}' to '{s}' but could not delete the source", .{ old_p, new_p });
        return false;
    }
    return true;
}

fn copyDeleteMoveLinux(old_p: []const u8, new_p: []const u8, replace: bool) bool {
    const linux = std.os.linux;
    var old_buf: [std.posix.PATH_MAX]u8 = undefined;
    var new_buf: [std.posix.PATH_MAX]u8 = undefined;
    const old_nt = nullTermBuf(old_p, &old_buf) orelse return false;
    const new_nt = nullTermBuf(new_p, &new_buf) orelse return false;

    const src_rc = linux.open(old_nt, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const src_fd: isize = @bitCast(src_rc);
    if (src_fd < 0) return false;
    const src: linux.fd_t = @intCast(src_fd);
    defer _ = linux.close(src);

    // Refuse anything but regular files.
    var stx = std.mem.zeroes(linux.Statx);
    const stx_rc = linux.statx(src, "", linux.AT.EMPTY_PATH, linux_statx_request, &stx);
    if (@as(isize, @bitCast(stx_rc)) < 0) return false;
    if ((stx.mode & linux.S.IFMT) != linux.S.IFREG) return false;

    const dst_rc = linux.open(new_nt, if (replace)
        linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }
    else
        linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o666);
    const dst_fd: isize = @bitCast(dst_rc);
    if (dst_fd < 0) return false;

    var buf: [8192]u8 align(16) = undefined;
    var failed = false;
    while (true) {
        const r_rc = linux.read(src, &buf, buf.len);
        if (linux.errno(r_rc) == .INTR) continue;
        const r: isize = @bitCast(r_rc);
        if (r <= 0) {
            failed = r < 0;
            break;
        }
        var written: usize = 0;
        const r_len: usize = @intCast(r);
        while (written < r_len) {
            const w_rc = linux.write(@intCast(dst_fd), buf[written..r_len].ptr, r_len - written);
            if (linux.errno(w_rc) == .INTR) continue;
            const w: isize = @bitCast(w_rc);
            if (w <= 0) {
                failed = true;
                break;
            }
            written += @intCast(w);
        }
        if (failed) break;
    }
    const dst_close_rc = linux.close(@intCast(dst_fd));
    if (failed) {
        // Remove the partial destination instead of leaving debris behind.
        // A no-replace move created it exclusively above, so it is ours to
        // remove; a replacing move already destroyed any old destination.
        _ = linux.unlink(new_nt);
        return false;
    }
    // A failed close drops buffered destination data while the source
    // still exists: deleting the source would turn that into total loss
    // reported as success, so fail the move and leave both files in place.
    if (@as(isize, @bitCast(dst_close_rc)) < 0) {
        log.err("copyDeleteMove: closing copied '{s}' failed, not deleting source '{s}'", .{ new_p, old_p });
        return false;
    }
    if (@as(isize, @bitCast(linux.unlink(old_nt))) != 0) {
        log.err("copyDeleteMove: copied '{s}' to '{s}' but could not delete the source", .{ old_p, new_p });
        return false;
    }
    return true;
}

/// Apply fsRename once, optionally falling back to copy+delete when the two
/// paths turn out to live on different filesystems. Reports whether a
/// destination that already existed was refused (`exists`), which a plain
/// failure cannot distinguish.
fn renameOnce(old_p: []const u8, new_p: []const u8, allow_copy_move: bool, replace: bool) RenameOutcome {
    return switch (fsRename(old_p, new_p, replace)) {
        .ok => .ok,
        .exists => .exists,
        .cross_device => if (allow_copy_move and copyDeleteMove(old_p, new_p, replace)) .ok else .failed,
        .failed => .failed,
    };
}

/// remove / _unlink — delete a file named by a Win32 path. Returns 0 on
/// success, -1 on failure.
pub fn unlink(path: []const u8) i32 {
    var host_buf: [1024]u8 = undefined;
    const host_len = path_utils.toHostPath(path, &host_buf);
    if (host_len == 0) return -1;
    const p = host_buf[0..host_len];

    // Exact path
    if (fsDelete(p)) return 0;

    // Lowercased filename
    var lower_buf: [1024]u8 = undefined;
    if (tryLower(p, &lower_buf)) |lower_p| {
        if (fsDelete(lower_p)) return 0;
    }

    // Case-insensitive dir scan
    var ci_buf: [1024]u8 = undefined;
    if (path_utils.tryCaseInsensitiveResolve(p, &ci_buf)) |ci_path| {
        if (fsDelete(ci_path)) return 0;
    }

    return -1;
}

/// True when `host_path` names an existing directory. Used only to tell a
/// rename onto a directory (always refused) from a plain missing target.
fn isDirectoryPath(host_path: []const u8) bool {
    const st = fsStat(host_path) orelse return false;
    return st.kind == .directory;
}

/// Core of rename given Win32-format path slices. Shared with
/// kernel32.MoveFileA so the CRT `rename()` (which forwards to MoveFileA)
/// and direct MoveFile callers take the same path.
///
/// CRT `rename()` fails when the destination exists (MSVC sets EEXIST);
/// host `rename(2)` silently replaces it, so a rerun deletes the file the
/// first run produced. The existence check runs under the same
/// single-threaded guest dispatch as the rename itself.
pub fn renameWin32(old_win: []const u8, new_win: []const u8) i32 {
    var old_buf: [1024]u8 = undefined;
    var new_buf: [1024]u8 = undefined;
    const old_len = path_utils.toHostPath(old_win, &old_buf);
    if (old_len == 0) return -1;
    const new_len = path_utils.toHostPath(new_win, &new_buf);
    if (new_len == 0) return -1;
    const old_p = old_buf[0..old_len];
    const new_p = new_buf[0..new_len];

    if (fsStat(new_p) != null or isDirectoryPath(new_p)) return -1;

    if (renameOnce(old_p, new_p, false, false) == .ok) return 0;

    // Lowercased filename fallback
    var old_lower: [1024]u8 = undefined;
    if (tryLower(old_p, &old_lower)) |old_l| {
        if (renameOnce(old_l, new_p, false, false) == .ok) return 0;
    }

    return -1;
}

/// Outcome of `moveFileWin32`, so kernel32 can name the refusal: a
/// destination that already exists (and replacement was not requested)
/// is ERROR_FILE_EXISTS, not a generic failure.
pub const MoveOutcome = enum {
    ok,
    exists,
    failed,
};

/// Core of kernel32 MoveFile given Win32-format path slices. Win32
/// MoveFile works across volumes, unlike CRT rename(): when the host
/// refuses the rename because source and target sit on different
/// filesystems, fall back to copy + delete of the regular file.
///
/// Unlike the host `rename(2)`, a plain MoveFile must not replace an existing
/// destination: Windows fails with ERROR_FILE_EXISTS unless the caller opted
/// in with MOVEFILE_REPLACE_EXISTING (`replace == true`), so a guest rerun
/// (retry after a lost response, replayed setup step) cannot silently
/// delete the file the first run placed at the destination. The directory
/// case refuses both ways, matching Windows.
pub fn moveFileWin32(old_win: []const u8, new_win: []const u8, replace: bool) MoveOutcome {
    var old_buf: [1024]u8 = undefined;
    var new_buf: [1024]u8 = undefined;
    const old_len = path_utils.toHostPath(old_win, &old_buf);
    if (old_len == 0) return .failed;
    const new_len = path_utils.toHostPath(new_win, &new_buf);
    if (new_len == 0) return .failed;
    const old_p = old_buf[0..old_len];
    const new_p = new_buf[0..new_len];

    // A directory destination is refused even when replacing: Windows
    // MoveFile onto an existing directory fails, and host rename would
    // move the source inside it or replace an empty one.
    if (isDirectoryPath(new_p)) return .failed;

    switch (renameOnce(old_p, new_p, true, replace)) {
        .ok => return .ok,
        .exists => return .exists,
        .failed, .cross_device => {},
    }

    // Lowercased filename fallback
    var old_lower: [1024]u8 = undefined;
    if (tryLower(old_p, &old_lower)) |old_l| {
        switch (renameOnce(old_l, new_p, true, replace)) {
            .ok => return .ok,
            .exists => return .exists,
            .failed, .cross_device => {},
        }
    }

    return .failed;
}

// Tests

const testing = @import("std").testing;

const move_content = "move me";

/// Absolute host path of `name` inside `tmp_dir`, creating it holding
/// `move_content` only when `create` is set. A destination passed with
/// `create = false` must not exist, so a move that silently leaves the target
/// behind fails on the read-back.
fn tmpFileRealPath(tmp_dir: *testing.TmpDir, name: []const u8, buf: []u8, create: bool) ![]const u8 {
    const io = runtime.io();
    if (create) try tmp_dir.dir.writeFile(io, .{ .sub_path = name, .data = move_content });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    return std.mem.print(buf, "{s}/{s}", .{ dir_buf[0..dir_len], name });
}

fn expectFileContent(path: []const u8, expected: []const u8) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(runtime.io(), path, testing.allocator, .unlimited);
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(expected, data);
}

test "moveFileWin32: same-filesystem move renames and drops the source" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var src_buf: [512]u8 = undefined;
    var dst_buf: [512]u8 = undefined;
    const src = try tmpFileRealPath(&tmp_dir, "mv_src.txt", &src_buf, true);
    const dst = try tmpFileRealPath(&tmp_dir, "mv_dst.txt", &dst_buf, false);
    try testing.expect(fsStat(dst) == null);

    try testing.expectEqual(MoveOutcome.ok, moveFileWin32(src, dst, false));
    try testing.expect(fsStat(dst) != null);
    try expectFileContent(dst, move_content);
    try testing.expect(fsStat(src) == null);
}

test "moveFileWin32: MOVEFILE_REPLACE_EXISTING controls overwriting the destination" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = runtime.io();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "mf_src.txt", .data = "new" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "mf_dst.txt", .data = "old" });
    var src_buf: [512]u8 = undefined;
    var dst_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/mf_src.txt", .{dir});
    const dst = try std.mem.print(&dst_buf, "{s}/mf_dst.txt", .{dir});
    // Plain MoveFile: a rerun must fail and leave both files alone, not
    // replace the destination the first run produced.
    try testing.expectEqual(MoveOutcome.exists, moveFileWin32(src, dst, false));
    try expectFileContent(dst, "old");
    try expectFileContent(src, "new");
    // MOVEFILE_REPLACE_EXISTING is the explicit opt-in to overwrite.
    try testing.expectEqual(MoveOutcome.ok, moveFileWin32(src, dst, true));
    try expectFileContent(dst, "new");
    try testing.expect(fsStat(src) == null);
}

test "moveFileWin32: Z: drive paths resolve through translation" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var src_buf: [512]u8 = undefined;
    var dst_buf: [512]u8 = undefined;
    const src_posix = try tmpFileRealPath(&tmp_dir, "z_src.txt", &src_buf, true);
    const dst_posix = try tmpFileRealPath(&tmp_dir, "z_dst.txt", &dst_buf, false);
    try testing.expect(fsStat(dst_posix) == null);

    var src_win: [516]u8 = undefined;
    var dst_win: [516]u8 = undefined;
    const src = try std.mem.print(&src_win, "Z:{s}", .{src_posix});
    const dst = try std.mem.print(&dst_win, "Z:{s}", .{dst_posix});

    try testing.expectEqual(MoveOutcome.ok, moveFileWin32(src, dst, false));
    try testing.expect(fsStat(dst_posix) != null);
    try expectFileContent(dst_posix, move_content);
    try testing.expect(fsStat(src_posix) == null);
}

test "moveFileWin32: missing source fails without creating the target" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const io = runtime.io();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];

    var src_buf: [512]u8 = undefined;
    var dst_buf: [512]u8 = undefined;
    const missing = try std.mem.print(&src_buf, "{s}/no_such_file.bin", .{dir});
    const dst = try std.mem.print(&dst_buf, "{s}/should_not_exist.bin", .{dir});

    try testing.expectEqual(MoveOutcome.failed, moveFileWin32(missing, dst, false));
    try testing.expect(fsStat(dst) == null);
}

test "renameWin32 refuses to overwrite an existing destination" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = runtime.io();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "rn_src.txt", .data = "new" });
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "rn_dst.txt", .data = "old" });
    var src_buf: [512]u8 = undefined;
    var dst_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/rn_src.txt", .{dir});
    const dst = try std.mem.print(&dst_buf, "{s}/rn_dst.txt", .{dir});
    // CRT rename() must fail rather than replace the destination: a rerun
    // after a lost response deletes the file the first run produced.
    try testing.expectEqual(@as(i32, -1), renameWin32(src, dst));
    try expectFileContent(dst, "old");
    try expectFileContent(src, "new");
}

test "open O_CREAT|O_EXCL does not create a second spelling of an existing file" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = runtime.io();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "Data.TXT", .data = "ORIGINAL" });
    var query_buf: [512]u8 = undefined;
    const query = try std.mem.print(&query_buf, "{s}/data.txt", .{dir});
    var nt_buf: [512]u8 = undefined;
    @memcpy(nt_buf[0..query.len], query);
    nt_buf[query.len] = 0;
    const fd = open(@ptrCast(&nt_buf), O_CREAT | O_EXCL | O_WRONLY, 0o666);
    if (fd >= 0) _ = std.os.linux.close(@intCast(fd));
    try testing.expectEqual(@as(i32, -1), fd);
    try testing.expectError(error.FileNotFound, tmp_dir.dir.statFile(io, "data.txt", .{}));
    try expectFileContent(try std.mem.print(&query_buf, "{s}/Data.TXT", .{dir}), "ORIGINAL");
}

test "copyDeleteMove: copies content and removes the source" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var src_buf: [512]u8 = undefined;
    var dst_buf: [512]u8 = undefined;
    const src = try tmpFileRealPath(&tmp_dir, "cp_src.txt", &src_buf, true);
    const dst = try tmpFileRealPath(&tmp_dir, "cp_dst.txt", &dst_buf, false);

    try testing.expect(copyDeleteMove(src, dst, true));
    try testing.expect(fsStat(src) == null);
    const st = fsStat(dst) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, move_content.len), st.size);
    try expectFileContent(dst, move_content);
}
