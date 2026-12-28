//! POSIX filesystem primitives for Win32 stubs.
//!
//! This module provides a minimal POSIX-like filesystem layer that performs
//! Win32-to-POSIX path translation and handles case-insensitive file access
//! on platforms that don't support it natively (like Linux).
//!
//! Lives beside `host_io.zig`, not under `msvcrt/`, because kernel32, rcdll and
//! host_io all use it.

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

/// Monotonic counter bumped on host file mutations (writes, truncates, creates,
/// closes, deletes, renames) so read caches like the INI cache invalidate even
/// when rapid guest writes preserve host mtime, size, and inode. 32-bit so
/// pentium `x86` supports it atomically.
var fs_write_gen: std.atomic.Value(u32) = .init(0);

pub fn fsWriteGen() u32 {
    return fs_write_gen.load(.acquire);
}

pub fn bumpFsWriteGen() void {
    _ = fs_write_gen.fetchAdd(1, .release);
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
pub fn nullTermBuf(path: []const u8, buf: *[std.posix.PATH_MAX]u8) ?[*:0]const u8 {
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

/// Result of opening a single host spelling without falling back to other cases.
const SingleOpen = union(enum) {
    fd: i32,
    not_found,
    access_denied,
    file_exists,
};

/// Result of a Win32-semantics open/create including the error classification so
/// callers (`CreateFile`) avoid a second case-insensitive scan in `openErrorCode`.
pub const OpenResult = union(enum) {
    fd: i32,
    file_not_found,
    path_not_found,
    access_denied,
    file_exists,
};

/// Result of a Win32-semantics stat including missing-file vs missing-path.
pub const StatResult = union(enum) {
    ok: std.Io.File.Stat,
    file_not_found,
    path_not_found,
};

fn linuxOpenError(rc: usize) SingleOpen {
    return switch (std.os.linux.errno(rc)) {
        .NOENT, .NOTDIR => .not_found,
        .EXIST => .file_exists,
        else => .access_denied,
    };
}

fn fsCreateFileLinuxDetailed(path: []const u8, flags: std.Io.Dir.CreateFileOptions) SingleOpen {
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_nt = nullTermBuf(path, &buf) orelse return .not_found;
    var oflags: linux.O = .{ .CREAT = true, .CLOEXEC = true };
    oflags.ACCMODE = if (flags.read) .RDWR else .WRONLY;
    if (flags.truncate) oflags.TRUNC = true;
    if (flags.exclusive) oflags.EXCL = true;
    const rc = linux.open(path_nt, oflags, 0o666);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return linuxOpenError(rc);
    return .{ .fd = @intCast(fd) };
}

fn fsOpenFileLinuxDetailed(path: []const u8, mode: std.Io.Dir.OpenFileOptions) SingleOpen {
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_nt = nullTermBuf(path, &buf) orelse return .not_found;
    var oflags: linux.O = .{ .CLOEXEC = true };
    oflags.ACCMODE = switch (mode.mode) {
        .read_only => .RDONLY,
        .write_only => .WRONLY,
        .read_write => .RDWR,
    };
    const rc = linux.open(path_nt, oflags, 0);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return linuxOpenError(rc);
    return .{ .fd = @intCast(fd) };
}

/// The directory and name to hand `std.Io.Dir` for a host path. WASI has no
/// absolute paths, so there it is the preopen that contains the path.
fn hostDir(path: []const u8) ?path_utils.ResolvedPath {
    if (comptime builtin.target.os.tag == .wasi) {
        if (std.fs.path.isAbsolute(path)) return path_utils.resolveWasiPath(path);
    }
    return .{ .dir = std.Io.Dir.cwd(), .rel_path = path };
}

pub fn fsStat(path: []const u8) ?std.Io.File.Stat {
    if (comptime builtin.target.os.tag == .linux) return fsStatLinux(path);
    const at = hostDir(path) orelse return null;
    return at.dir.statFile(runtime.io(), at.rel_path, .{}) catch null;
}

fn fsAccess(path: []const u8) bool {
    const trace = @import("../trace.zig");
    if (trace.enable_tracing) trace.print("POSIX_FS ACCESS: '{s}'\n", .{path});
    if (comptime builtin.target.os.tag == .linux) return fsAccessLinux(path);
    const at = hostDir(path) orelse return false;
    // Use openFile+close instead of access: faccessat panics on WASI.
    const file = at.dir.openFile(runtime.io(), at.rel_path, .{}) catch return false;
    file.close(runtime.io());
    return true;
}

fn fsCreateFile(path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    return fsFile(true, path, flags);
}

fn fsOpenFile(path: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    return fsFile(false, path, flags);
}

fn fsFileDetailed(
    comptime create: bool,
    path: []const u8,
    flags: if (create) std.Io.Dir.CreateFileOptions else std.Io.Dir.OpenFileOptions,
) SingleOpen {
    if (comptime builtin.target.os.tag == .linux) {
        if (create) return fsCreateFileLinuxDetailed(path, flags);
        return fsOpenFileLinuxDetailed(path, flags);
    }
    const io = runtime.io();
    if (comptime builtin.target.os.tag == .wasi) if (!std.fs.path.isAbsolute(path)) {
        const Opener = struct {
            path: []const u8,
            io: std.Io,
            create_flags: if (create) std.Io.Dir.CreateFileOptions else std.Io.Dir.OpenFileOptions,
            pub fn tryDir(self: @This(), dir: std.Io.Dir) ?std.Io.File {
                const result = if (create) dir.createFile(self.io, self.path, self.create_flags) else dir.openFile(self.io, self.path, self.create_flags);
                return result catch null;
            }
        };
        const file = path_utils.tryWasiPreopens(std.Io.File, Opener{ .path = path, .io = io, .create_flags = flags }) orelse return .not_found;
        return .{ .fd = @intCast(file.handle) };
    };
    const at = hostDir(path) orelse return .not_found;
    const file = if (create)
        at.dir.createFile(io, at.rel_path, flags) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => .not_found,
            error.PathAlreadyExists => .file_exists,
            else => .access_denied,
        }
    else
        at.dir.openFile(io, at.rel_path, flags) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => .not_found,
            else => .access_denied,
        };
    return .{ .fd = @intCast(file.handle) };
}

/// `create` selects the create or the open half of the std.Io.Dir API; path
/// resolution is identical for both.
fn fsFile(
    comptime create: bool,
    path: []const u8,
    flags: if (create) std.Io.Dir.CreateFileOptions else std.Io.Dir.OpenFileOptions,
) !std.Io.File {
    return switch (fsFileDetailed(create, path, flags)) {
        .fd => |fd| fileFromFd(fd),
        else => error.FileNotFound,
    };
}

fn tryLower(path: []const u8, buf: []u8) ?[]const u8 {
    if (path.len > buf.len) return null;
    @memcpy(buf[0..path.len], path);
    const len = path_utils.foldFilenameInPlace(buf, path.len);
    return buf[0..len];
}

/// Translates a Win32 path into `buf`; null when it has no host spelling.
fn toHost(win_path: []const u8, buf: *[1024]u8) ?[]const u8 {
    const len = path_utils.toHostPath(win_path, buf);
    return if (len == 0) null else buf[0..len];
}

/// The host spellings a Win32 name may have on a case-sensitive filesystem,
/// cheapest first: as given, with the filename lowercased when that differs,
/// then whatever a case-insensitive directory scan finds.
const Spellings = struct {
    path: []const u8,
    buf: [1024]u8 = undefined,
    tried: enum { none, exact, lower, all } = .none,

    fn next(self: *Spellings) ?[]const u8 {
        if (self.tried == .none) {
            self.tried = .exact;
            return self.path;
        }
        if (self.tried == .exact) {
            self.tried = .lower;
            if (tryLower(self.path, &self.buf)) |lower| {
                if (!std.mem.eql(u8, lower, self.path)) return lower;
            }
        }
        if (self.tried == .all) return null;
        self.tried = .all;
        return switch (path_utils.tryCaseInsensitiveResolveDetailed(self.path, &self.buf, true)) {
            .found => |p| p,
            .missing_file, .missing_path => null,
        };
    }
};

/// The entry that host path `path` names: itself when it is there, else under
/// another case, in `buf`.
fn existingEntry(path: []const u8, buf: []u8) ?[]const u8 {
    if (fsStat(path) != null) return path;
    return switch (path_utils.tryCaseInsensitiveResolveDetailed(path, buf, true)) {
        .found => |p| p,
        .missing_file, .missing_path => null,
    };
}

/// Where the path `name` is on the host: the entry it names, under any case,
/// else (or when not `existing`) the name as given in the directory it is in,
/// found the same way. Null when it has no host spelling.
pub fn hostPath(name: []const u8, existing: bool, out: *[1024]u8) ?[:0]const u8 {
    var given_buf: [1024]u8 = undefined;
    var found_buf: [1024]u8 = undefined;
    const given = toHost(name, &given_buf) orelse return null;
    const found = if (existing) existingEntry(given, &found_buf) else null;
    const slash = std.mem.findScalarLast(u8, given, '/') orelse 0;
    const dir = if (found != null or slash == 0) "" else existingEntry(given[0..slash], &found_buf) orelse given[0..slash];
    return std.mem.printSentinel(out, "{s}{s}", .{ dir, found orelse given[slash..] }, 0) catch null;
}

/// Get status information on a file.
/// Implementation status: Partially implemented
pub fn stat(path: [*:0]const u8) ?std.Io.File.Stat {
    var host_buf: [1024]u8 = undefined;
    return switch (statDetailed(toHost(std.mem.span(path), &host_buf) orelse return null)) {
        .ok => |s| s,
        .file_not_found, .path_not_found => null,
    };
}

/// Stat an already-translated host path with case-insensitive fallback,
/// distinguishing missing file from missing parent in one pass.
pub fn statDetailed(host: []const u8) StatResult {
    if (host.len == 0) return .path_not_found;
    if (fsStat(host)) |s| return .{ .ok = s };
    var buf: [1024]u8 = undefined;
    if (tryLower(host, &buf)) |lower| {
        if (!std.mem.eql(u8, lower, host)) {
            if (fsStat(lower)) |s| return .{ .ok = s };
        }
    }
    return switch (path_utils.tryCaseInsensitiveResolveDetailed(host, &buf, true)) {
        .found => |p| if (fsStat(p)) |s| .{ .ok = s } else .file_not_found,
        .missing_file => .file_not_found,
        .missing_path => .path_not_found,
    };
}

/// Determine file-access permissions.
/// Implementation status: Partially implemented
pub fn access(path: [*:0]const u8, mode: i32) i32 {
    _ = mode;
    var host_buf: [1024]u8 = undefined;
    var spellings = Spellings{ .path = toHost(std.mem.span(path), &host_buf) orelse return -1 };
    while (spellings.next()) |p| if (fsAccess(p)) return 0;
    return -1;
}

/// Raw close on Linux (see fsStatLinux for why std.Io is avoided). Does not
/// bump `fsWriteGen`, suitable for internal read-only closes.
pub fn fsClose(file: std.Io.File) void {
    if (comptime builtin.target.os.tag == .linux) {
        _ = std.os.linux.close(file.handle);
    } else {
        file.close(runtime.io());
    }
}

/// Opens one host spelling with error classification. Linux opens already pass
/// `O_CLOEXEC`, so no follow-up `fcntl(F_SETFD)` is needed.
fn openOnePathDetailed(p: []const u8, flags: u32) SingleOpen {
    const is_write = flags & (O_WRONLY | O_RDWR) != 0;
    const is_create = is_write and flags & O_CREAT != 0;
    const is_trunc = flags & O_TRUNC != 0;
    const opened = if (is_create) fsFileDetailed(true, p, .{
        .read = (flags & O_RDWR) != 0,
        .truncate = is_trunc,
        .exclusive = (flags & O_EXCL) != 0,
    }) else fsFileDetailed(false, p, .{
        .mode = if (!is_write) .read_only else if ((flags & O_RDWR) != 0) .read_write else .write_only,
    });
    const fd = switch (opened) {
        .fd => |v| v,
        else => return opened,
    };
    const f = fileFromFd(fd);
    if (is_write and !is_create and is_trunc) {
        // O_TRUNC must actually truncate. If it fails (read-only
        // mount, quota, permissions) the caller would otherwise
        // get a valid fd on a file whose old contents survive, so
        // a shorter write would leave stale trailing bytes in a
        // file the guest believes is empty. Fail the open instead.
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.ftruncate(f.handle, 0);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                log.err("_open('{s}'): O_TRUNC ftruncate failed, errno {t}", .{ p, std.os.linux.errno(rc) });
                fsClose(f);
                return .access_denied;
            }
        } else {
            f.setLength(runtime.io(), 0) catch |err| {
                log.err("_open('{s}'): O_TRUNC failed: {t}", .{ p, err });
                fsClose(f);
                return .access_denied;
            };
        }
        if (@import("../platform.zig").lseek(f.handle, 0, 0) < 0) {
            log.err("_open('{s}'): rewind after O_TRUNC failed", .{p});
            fsClose(f);
            return .access_denied;
        }
    }
    if (is_write and flags & O_APPEND != 0) _ = @import("../platform.zig").lseek(f.handle, 0, 2);
    if (is_create or is_trunc) bumpFsWriteGen();
    return .{ .fd = fd };
}

/// Opens an already-translated host path without `O_CREAT`, returning the Win32
/// failure classification in a single pass.
pub fn openDetailed(host: []const u8, flags: u32) OpenResult {
    switch (openOnePathDetailed(host, flags)) {
        .fd => |fd| return .{ .fd = fd },
        .access_denied => return .access_denied,
        .file_exists => return .file_exists,
        .not_found => {},
    }
    var buf: [1024]u8 = undefined;
    if (tryLower(host, &buf)) |lower| {
        if (!std.mem.eql(u8, lower, host)) {
            switch (openOnePathDetailed(lower, flags)) {
                .fd => |fd| return .{ .fd = fd },
                .access_denied => return .access_denied,
                .file_exists => return .file_exists,
                .not_found => {},
            }
        }
    }
    return switch (path_utils.tryCaseInsensitiveResolveDetailed(host, &buf, true)) {
        .found => |resolved| switch (openOnePathDetailed(resolved, flags)) {
            .fd => |fd| .{ .fd = fd },
            .access_denied => .access_denied,
            .file_exists => .file_exists,
            .not_found => .file_not_found,
        },
        .missing_file => .file_not_found,
        .missing_path => .path_not_found,
    };
}

/// Opens the file at host path `host` with `O_CREAT` among `flags`, recording
/// whether it already existed and returning the classified result in one pass.
pub fn openCreatingDetailed(host: []const u8, flags: u32, existed: *bool) OpenResult {
    if (fsStat(host) != null) {
        existed.* = true;
        if (flags & O_EXCL != 0) return .file_exists;
        return switch (openOnePathDetailed(host, flags)) {
            .fd => |fd| .{ .fd = fd },
            .file_exists => .file_exists,
            .access_denied, .not_found => .access_denied,
        };
    }
    var buf: [1024]u8 = undefined;
    switch (path_utils.tryCaseInsensitiveResolveDetailed(host, &buf, true)) {
        .found => |found| {
            existed.* = true;
            if (flags & O_EXCL != 0) return .file_exists;
            return switch (openOnePathDetailed(found, flags)) {
                .fd => |fd| .{ .fd = fd },
                .file_exists => .file_exists,
                .access_denied, .not_found => .access_denied,
            };
        },
        .missing_file => |resolved_target| {
            existed.* = false;
            var fallback_buf: [1024]u8 = undefined;
            const target = resolved_target orelse hostPath(host, false, &fallback_buf) orelse return .path_not_found;
            return switch (openOnePathDetailed(target, flags)) {
                .fd => |fd| .{ .fd = fd },
                .file_exists => .file_exists,
                .access_denied, .not_found => .access_denied,
            };
        },
        .missing_path => {
            existed.* = false;
            return .path_not_found;
        },
    }
}

/// Opens the file at host path `host` with O_CREAT among `flags`, and stores
/// whether it was there. The Win32 namespace is case-insensitive, so this must
/// find an existing file under any spelling, and fail for O_EXCL, instead of
/// creating a second file the guest cannot tell apart from the first. A new
/// file goes into the directory its path names, whatever the case.
pub fn openCreating(host: []const u8, flags: u32, existed: *bool) i32 {
    return switch (openCreatingDetailed(host, flags, existed)) {
        .fd => |fd| fd,
        else => -1,
    };
}

/// Opens a file.
/// Implementation status: Partially implemented
pub fn open(path: [*:0]const u8, flags: u32, mode: u32) i32 {
    _ = mode;
    var host_buf: [1024]u8 = undefined;
    const host = toHost(std.mem.span(path), &host_buf) orelse return -1;

    const trace = @import("../trace.zig");
    if (trace.enable_tracing) trace.print("POSIX_FS OPEN: {s} (flags {d})\n", .{ host, flags });

    if (flags & O_CREAT != 0) {
        var existed: bool = undefined;
        return openCreating(host, flags, &existed);
    }

    return switch (openDetailed(host, flags)) {
        .fd => |fd| fd,
        else => -1,
    };
}

/// Raw unlink (see fsStat for why std.Io is avoided on Linux).
pub fn fsDelete(path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const path_nt = nullTermBuf(path, &buf) orelse return false;
        const rc = std.os.linux.unlink(path_nt);
        if (@as(isize, @bitCast(rc)) == 0) {
            bumpFsWriteGen();
            return true;
        }
        return false;
    }
    std.Io.Dir.cwd().deleteFile(runtime.io(), path) catch return false;
    bumpFsWriteGen();
    return true;
}

/// Outcome of `moveFileWin32`, so kernel32 can name the refusal: a
/// destination that already exists (and replacement was not requested)
/// is ERROR_FILE_EXISTS, not a generic failure.
pub const MoveOutcome = enum {
    ok,
    exists,
    failed,
};

/// Raw rename (see fsStat for why std.Io is avoided on Linux). Returns null
/// for paths on different filesystems so Win32 MoveFile can fall back to copy+delete,
/// matching Windows where moving across volumes succeeds. `replace == false`
/// uses an atomic no-replace rename where the platform offers one
/// (Linux `renameat2(RENAME_NOREPLACE)`, `renamePreserve` elsewhere), so a
/// destination created between the caller's existence check and the rename
/// is reported `.exists` instead of being overwritten.
fn fsRename(old_path: []const u8, new_path: []const u8, replace: bool) ?MoveOutcome {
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
        // backing value (the raw form never matches).
        if (std.os.linux.errno(rc) == .XDEV) return null;
        if (!replace and std.os.linux.errno(rc) == .EXIST) return .exists;
        // Kernels without renameat2 report ENOSYS; fall back to the plain
        // rename. The caller already checked the destination under the
        // same single-threaded guest dispatch.
        if (!replace and std.os.linux.errno(rc) == .NOSYS) {
            const retry = std.os.linux.rename(old_nt, new_nt);
            if (@as(isize, @bitCast(retry)) == 0) return .ok;
            if (std.os.linux.errno(retry) == .XDEV) return null;
        }
        return .failed;
    }
    const cwd = std.Io.Dir.cwd();
    if (replace) {
        cwd.rename(old_path, cwd, new_path, runtime.io()) catch |err| switch (err) {
            error.CrossDevice => return null,
            else => return .failed,
        };
        return .ok;
    }
    cwd.renamePreserve(old_path, cwd, new_path, runtime.io()) catch |err| switch (err) {
        error.CrossDevice => return null,
        error.PathAlreadyExists => return .exists,
        error.OperationUnsupported => {
            // No atomic no-replace rename here; the caller already checked
            // the destination under the same single-threaded dispatch.
            cwd.rename(old_path, cwd, new_path, runtime.io()) catch |rename_err| switch (rename_err) {
                error.CrossDevice => return null,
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
/// failure.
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
    // while the source still exists.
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
    // still exists: deleting the source would lose the data, so fail the move
    // and leave both files in place.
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

/// remove / _unlink: delete a file named by a Win32 path. Returns 0 on
/// success, -1 on failure.
pub fn unlink(path: []const u8) i32 {
    var host_buf: [1024]u8 = undefined;
    var spellings = Spellings{ .path = toHost(path, &host_buf) orelse return -1 };
    while (spellings.next()) |p| if (fsDelete(p)) return 0;
    return -1;
}

/// Core of rename given Win32-format path slices. Shared with
/// kernel32.MoveFileA so the CRT `rename()` (which forwards to MoveFileA)
/// and direct MoveFile callers take the same path.
///
/// CRT `rename()` fails when the destination exists (MSVC sets EEXIST);
/// host `rename(2)` replaces it, so a rerun deletes the file the
/// first run produced. The existence check runs under the same
/// single-threaded guest dispatch as the rename itself.
pub fn renameWin32(old_win: []const u8, new_win: []const u8) i32 {
    return if (movePath(old_win, new_win, false, false) == .ok) 0 else -1;
}

/// Core of kernel32 MoveFile given Win32-format path slices. Win32
/// MoveFile works across volumes, unlike CRT rename(): when the host
/// refuses the rename because source and target sit on different
/// filesystems, fall back to copy + delete of the regular file.
///
/// Unlike the host `rename(2)`, a plain MoveFile must not replace an existing
/// destination: Windows fails with ERROR_FILE_EXISTS unless the caller opted
/// in with MOVEFILE_REPLACE_EXISTING (`replace == true`), so a guest rerun
/// (retry after a lost response, replayed setup step) cannot delete the file
/// the first run placed at the destination. The directory case refuses both
/// ways, matching Windows.
pub fn moveFileWin32(old_win: []const u8, new_win: []const u8, replace: bool) MoveOutcome {
    return movePath(old_win, new_win, true, replace);
}

/// `across_volumes` is what separates MoveFile from CRT rename(): it copies
/// between filesystems and leaves an existing file to the rename to refuse.
fn movePath(old_win: []const u8, new_win: []const u8, across_volumes: bool, replace: bool) MoveOutcome {
    var old_buf: [1024]u8 = undefined;
    var new_buf: [1024]u8 = undefined;
    const old_p = toHost(old_win, &old_buf) orelse return .failed;
    const new_p = toHost(new_win, &new_buf) orelse return .failed;

    // A directory destination is refused even when replacing: Windows
    // MoveFile onto an existing directory fails, and host rename would
    // move the source inside it or replace an empty one.
    if (fsStat(new_p)) |st| if (!across_volumes or st.kind == .directory) return .failed;

    var lower_buf: [1024]u8 = undefined;
    for ([_]?[]const u8{ old_p, tryLower(old_p, &lower_buf) }) |spelling| {
        const old = spelling orelse continue;
        const outcome = fsRename(old, new_p, replace) orelse
            if (across_volumes and copyDeleteMove(old, new_p, replace)) MoveOutcome.ok else .failed;
        if (outcome == .ok) bumpFsWriteGen();
        if (outcome != .failed) return outcome;
    }
    return .failed;
}

// Tests

const testing = @import("std").testing;

const move_content = "move me";

/// Absolute host path of `name` inside `tmp_dir`, creating it holding
/// `move_content` only when `create` is set. A destination passed with
/// `create = false` must not exist, so a move that leaves the target behind
/// fails on the read-back.
fn tmpFileRealPath(tmp_dir: *testing.TmpDir, name: []const u8, buf: []u8, create: bool) ![]const u8 {
    const io = runtime.io();
    if (create) try tmp_dir.dir.writeFile(io, .{ .sub_path = name, .data = move_content });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    return std.mem.print(buf, "{s}/{s}", .{ dir_buf[0..dir_len], name });
}

fn expectFileContent(path: []const u8, expected: []const u8) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(runtime.io(), path, testing.allocator, .limited(64 * 1024));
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
