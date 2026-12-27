//! Process-level OS sandboxing: Linux Landlock LSM and macOS Seatbelt.
//!
//! - Linux (`x86`, `x86_64`, `aarch64`): Landlock syscalls + `PR_SET_NO_NEW_PRIVS`,
//!   degrading handled rights to the kernel's ABI (v1–v3 FS, v4+ TCP, v6+ scopes).
//! - macOS (`aarch64`, `x86_64`): SBPL v1 profile via `sandbox_init` (`libSystem.B.dylib`).
//!
//! MUST run before spawning background threads so Landlock covers all threads.
//! Both mechanisms inherit across `fork`/`execve`, confining child `zine` processes
//! without re-applying.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const runtime = @import("runtime.zig");

pub const Access = enum {
    read_only,
    read_write,
    execute_only,
};

pub const PathRule = struct {
    path: []const u8,
    access: Access,
    /// When false, a missing path (`ENOENT`) is skipped instead of failing
    /// sandbox activation (used for optional defaults such as `drive_c/`).
    /// Operator-supplied rules set `required = true` and fail closed.
    required: bool = true,
};

pub const Policy = struct {
    rules: []const PathRule = &.{},
    allow_network: bool = false,
    /// When non-zero and `!allow_network`, permits TCP bind/inbound on this
    /// local port (for the embedded Web UI server).
    allow_tcp_bind_port: u16 = 0,
    /// When true, omits `LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET` on Linux ABI v6+
    /// so an X11 display socket remains reachable under `--fltk`.
    allow_abstract_unix: bool = false,
    /// Path to the running `zine` binary, allowed read+execute so
    /// `CreateProcessA` / `spawnvp` can re-exec `zine` inside the sandbox.
    self_exe: ?[]const u8 = null,
};

pub const Error = error{
    UnsupportedPlatform,
    KernelUnsupported,
    NoNewPrivsFailed,
    RulesetCreateFailed,
    PathNotFound,
    PathAccessFailed,
    RuleAddFailed,
    RestrictFailed,
    InvalidPath,
    OutOfMemory,
};

pub const Applied = struct {
    backend: Backend,
    /// Landlock ABI version (1..N) on Linux; 0 on macOS.
    abi_version: u32 = 0,
    /// True when the kernel enforces TCP network restrictions (Landlock ABI
    /// v4+ on Linux, or Seatbelt on macOS).
    network_restricted: bool = false,

    pub const Backend = enum {
        landlock,
        seatbelt,
    };

    /// Short label for the startup status line (e.g. `landlock-v6`, `seatbelt`).
    pub fn formatLabel(self: Applied, buf: *[32]u8) []const u8 {
        return switch (self.backend) {
            .landlock => std.mem.print(buf, "landlock-v{d}", .{self.abi_version}) catch "landlock",
            .seatbelt => "seatbelt",
        };
    }
};

/// Human-readable error message for sandbox activation failures.
pub fn errorMessage(err: Error) []const u8 {
    return switch (err) {
        error.UnsupportedPlatform => "OS sandboxing is only supported on Linux (Landlock) and macOS (Seatbelt)",
        error.KernelUnsupported => "Linux Landlock is not supported or is disabled by this kernel (requires Linux 5.13+ with CONFIG_SECURITY_LANDLOCK)",
        error.NoNewPrivsFailed => "failed to set PR_SET_NO_NEW_PRIVS",
        error.RulesetCreateFailed => "failed to create Landlock ruleset",
        error.PathNotFound => "sandbox path does not exist",
        error.PathAccessFailed => "cannot open or resolve sandbox path",
        error.RuleAddFailed => "failed to add sandbox rule",
        error.RestrictFailed => "failed to enforce sandbox policy",
        error.InvalidPath => "invalid sandbox path (empty, overlong, or contains NUL)",
        error.OutOfMemory => "out of memory while building sandbox policy",
    };
}

/// Applies `policy` to the current process. Fails closed on any error.
pub fn apply(allocator: std.mem.Allocator, policy: Policy) Error!Applied {
    if (comptime builtin.target.os.tag == .linux) {
        return applyLandlock(policy);
    } else if (comptime builtin.target.os.tag == .macos) {
        return applySeatbelt(allocator, policy);
    } else {
        return error.UnsupportedPlatform;
    }
}

// ============================================================================
// Linux Landlock LSM
// ============================================================================

const LANDLOCK_CREATE_RULESET_VERSION: u32 = 1 << 0;

const LANDLOCK_RULE_PATH_BENEATH: u32 = 1;
const LANDLOCK_RULE_NET_PORT: u32 = 2;

// Filesystem access rights (include/uapi/linux/landlock.h)
const FS_EXECUTE: u64 = 1 << 0;
const FS_WRITE_FILE: u64 = 1 << 1;
const FS_READ_FILE: u64 = 1 << 2;
const FS_READ_DIR: u64 = 1 << 3;
const FS_REMOVE_DIR: u64 = 1 << 4;
const FS_REMOVE_FILE: u64 = 1 << 5;
const FS_MAKE_CHAR: u64 = 1 << 6;
const FS_MAKE_DIR: u64 = 1 << 7;
const FS_MAKE_REG: u64 = 1 << 8;
const FS_MAKE_SOCK: u64 = 1 << 9;
const FS_MAKE_FIFO: u64 = 1 << 10;
const FS_MAKE_BLOCK: u64 = 1 << 11;
const FS_MAKE_SYM: u64 = 1 << 12;
const FS_REFER: u64 = 1 << 13; // ABI v2 (Linux 5.19)
const FS_TRUNCATE: u64 = 1 << 14; // ABI v3 (Linux 6.2)
const FS_IOCTL_DEV: u64 = 1 << 15; // ABI v5 (Linux 6.10)

const FS_ABI_V1_ALL: u64 = FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_READ_DIR |
    FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_CHAR | FS_MAKE_DIR | FS_MAKE_REG |
    FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_BLOCK | FS_MAKE_SYM;

// Rights valid on a non-directory fd; directory-only bits return EINVAL on files.
const FS_FILE_ONLY_MASK: u64 = FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE | FS_IOCTL_DEV;

// Network access rights (ABI v4, Linux 6.7)
const NET_BIND_TCP: u64 = 1 << 0;
const NET_CONNECT_TCP: u64 = 1 << 1;

// Scope flags (ABI v6, Linux 6.12)
const SCOPE_ABSTRACT_UNIX_SOCKET: u64 = 1 << 0;
const SCOPE_SIGNAL: u64 = 1 << 1;

const RulesetAttr = extern struct {
    handled_access_fs: u64 = 0,
    handled_access_net: u64 = 0,
    scoped: u64 = 0,
};

const PathBeneathAttr = extern struct {
    allowed_access: u64 align(1),
    parent_fd: i32 align(1),
};

const NetPortAttr = extern struct {
    allowed_access: u64,
    port: u64,
};

comptime {
    if (@sizeOf(RulesetAttr) != 24) @compileError("landlock_ruleset_attr size mismatch");
    if (@sizeOf(PathBeneathAttr) != 12) @compileError("landlock_path_beneath_attr size mismatch");
    if (@offsetOf(PathBeneathAttr, "parent_fd") != 8) @compileError("landlock_path_beneath_attr layout mismatch");
    if (@sizeOf(NetPortAttr) != 16) @compileError("landlock_net_port_attr size mismatch");
}

const LandlockPlan = struct {
    attr: RulesetAttr,
    attr_size: usize,
    ro_dir: u64,
    ro_file: u64,
    rw_dir: u64,
    rw_file: u64,
    exec_file: u64,
    device_rw: u64,
};

/// Computes the handled and allowed Landlock bitmasks for `abi_version` and
/// `policy`. Pure function so every ABI tier (v1..v6+) is unit-testable.
fn planLandlock(abi_version: u32, policy: Policy) LandlockPlan {
    var handled_fs: u64 = FS_ABI_V1_ALL;
    if (abi_version >= 2) handled_fs |= FS_REFER;
    if (abi_version >= 3) handled_fs |= FS_TRUNCATE;
    if (abi_version >= 5) handled_fs |= FS_IOCTL_DEV;

    const handled_net: u64 = if (abi_version >= 4 and !policy.allow_network)
        NET_BIND_TCP | NET_CONNECT_TCP
    else
        0;

    var scoped: u64 = 0;
    if (abi_version >= 6) {
        scoped |= SCOPE_SIGNAL;
        if (!policy.allow_abstract_unix) scoped |= SCOPE_ABSTRACT_UNIX_SOCKET;
    }

    const attr_size: usize = if (abi_version >= 6)
        24
    else if (abi_version >= 4)
        16
    else
        8;

    // Writable guest directories intentionally omit EXECUTE, MAKE_CHAR,
    // MAKE_BLOCK, MAKE_SOCK, and IOCTL_DEV so a guest cannot drop and execve
    // a native host binary or create device nodes.
    const rw_dir_full: u64 = FS_READ_FILE | FS_READ_DIR | FS_WRITE_FILE | FS_TRUNCATE |
        FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_DIR | FS_MAKE_REG | FS_MAKE_FIFO |
        FS_MAKE_SYM | FS_REFER;
    const rw_file_full: u64 = FS_READ_FILE | FS_WRITE_FILE | FS_TRUNCATE;

    return .{
        .attr = .{
            .handled_access_fs = handled_fs,
            .handled_access_net = handled_net,
            .scoped = scoped,
        },
        .attr_size = attr_size,
        .ro_dir = (FS_READ_FILE | FS_READ_DIR) & handled_fs,
        .ro_file = FS_READ_FILE & handled_fs,
        .rw_dir = rw_dir_full & handled_fs,
        .rw_file = rw_file_full & handled_fs,
        .exec_file = (FS_READ_FILE | FS_EXECUTE) & handled_fs,
        .device_rw = (FS_READ_FILE | FS_WRITE_FILE) & handled_fs,
    };
}

fn applyLandlock(policy: Policy) Error!Applied {
    const linux = std.os.linux;

    const abi_rc = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (@as(isize, @bitCast(abi_rc)) < 0) return error.KernelUnsupported;
    const abi_version: u32 = @intCast(abi_rc);

    const plan = planLandlock(abi_version, policy);

    const ruleset_rc = linux.syscall3(
        .landlock_create_ruleset,
        @intFromPtr(&plan.attr),
        plan.attr_size,
        0,
    );
    if (@as(isize, @bitCast(ruleset_rc)) < 0) return error.RulesetCreateFailed;
    const ruleset_fd: i32 = @intCast(ruleset_rc);
    defer _ = linux.close(ruleset_fd);

    // Minimal device nodes needed by stdio and randomness.
    try addLandlockPath(ruleset_fd, "/dev/null", plan.device_rw, plan.device_rw, false);
    try addLandlockPath(ruleset_fd, "/dev/zero", plan.ro_file, plan.ro_file, false);
    try addLandlockPath(ruleset_fd, "/dev/urandom", plan.ro_file, plan.ro_file, false);
    try addLandlockPath(ruleset_fd, "/dev/random", plan.ro_file, plan.ro_file, false);

    if (policy.self_exe) |exe| {
        try addLandlockPath(ruleset_fd, exe, plan.exec_file, plan.exec_file, false);
    }

    for (policy.rules) |rule| {
        const dir_rights: u64 = switch (rule.access) {
            .read_only => plan.ro_dir,
            .read_write => plan.rw_dir,
            .execute_only => plan.exec_file,
        };
        const file_rights: u64 = switch (rule.access) {
            .read_only => plan.ro_file,
            .read_write => plan.rw_file,
            .execute_only => plan.exec_file,
        };
        try addLandlockPath(ruleset_fd, rule.path, dir_rights, file_rights, rule.required);
    }

    if (plan.attr.handled_access_net != 0 and policy.allow_tcp_bind_port != 0) {
        var net_attr = NetPortAttr{
            .allowed_access = NET_BIND_TCP,
            .port = policy.allow_tcp_bind_port,
        };
        const net_rc = linux.syscall4(
            .landlock_add_rule,
            @as(usize, @intCast(ruleset_fd)),
            LANDLOCK_RULE_NET_PORT,
            @intFromPtr(&net_attr),
            0,
        );
        if (@as(isize, @bitCast(net_rc)) < 0) return error.RuleAddFailed;
    }

    const PR_SET_NO_NEW_PRIVS = 38;
    const nnp_rc = linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (@as(isize, @bitCast(nnp_rc)) < 0) return error.NoNewPrivsFailed;

    const restrict_rc = linux.syscall2(
        .landlock_restrict_self,
        @as(usize, @intCast(ruleset_fd)),
        0,
    );
    if (@as(isize, @bitCast(restrict_rc)) < 0) return error.RestrictFailed;

    const net_restricted = plan.attr.handled_access_net != 0;
    if (!policy.allow_network and !net_restricted) {
        log.warn("sandbox: Landlock ABI v{d} does not enforce TCP network restrictions (requires Linux 6.7+ / ABI v4)", .{abi_version});
    }

    return .{
        .backend = .landlock,
        .abi_version = abi_version,
        .network_restricted = net_restricted,
    };
}

fn addLandlockPath(
    ruleset_fd: i32,
    path: []const u8,
    dir_rights: u64,
    file_rights: u64,
    required: bool,
) Error!void {
    const linux = std.os.linux;

    if (path.len == 0 or path.len >= std.posix.PATH_MAX or std.mem.indexOfScalar(u8, path, 0) != null) {
        return error.InvalidPath;
    }

    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;

    const open_rc = linux.openat(
        linux.AT.FDCWD,
        @ptrCast(&path_buf),
        .{ .PATH = true, .CLOEXEC = true },
        0,
    );
    if (@as(isize, @bitCast(open_rc)) < 0) {
        const err = linux.errno(open_rc);
        if (!required and (err == .NOENT or err == .NOTDIR)) return;
        log.err("sandbox: cannot open '{s}' ({t})", .{ path, err });
        return if (err == .NOENT or err == .NOTDIR) error.PathNotFound else error.PathAccessFailed;
    }
    const parent_fd: i32 = @intCast(open_rc);
    defer _ = linux.close(parent_fd);

    const is_dir = isFdDirectory(parent_fd);
    const allowed = if (is_dir) dir_rights else (file_rights & FS_FILE_ONLY_MASK);
    if (allowed == 0) return;

    var path_attr = PathBeneathAttr{
        .allowed_access = allowed,
        .parent_fd = parent_fd,
    };
    const add_rc = linux.syscall4(
        .landlock_add_rule,
        @as(usize, @intCast(ruleset_fd)),
        LANDLOCK_RULE_PATH_BENEATH,
        @intFromPtr(&path_attr),
        0,
    );
    if (@as(isize, @bitCast(add_rc)) < 0) {
        log.err("sandbox: landlock_add_rule failed for '{s}' ({t})", .{ path, linux.errno(add_rc) });
        return error.RuleAddFailed;
    }
}

fn isFdDirectory(fd: i32) bool {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    if (@as(isize, @bitCast(rc)) < 0) return false;
    return (st.mode & linux.S.IFMT) == linux.S.IFDIR;
}

// ============================================================================
// macOS Seatbelt (sandbox_init / SBPL v1)
// ============================================================================

const ResolvedSeatbeltRule = struct {
    path: []const u8,
    access: Access,
    is_dir: bool,
};

/// Writes `s` as an SBPL double-quoted string literal, escaping `\` and `"`.
/// Rejects NUL and control characters so a path cannot break out of a string
/// or inject SBPL clauses.
fn writeSbplString(writer: *std.Io.Writer, s: []const u8) Error!void {
    if (s.len == 0) return error.InvalidPath;
    writer.writeByte('"') catch return error.OutOfMemory;
    for (s) |c| {
        if (c == 0 or c == '\n' or c == '\r') return error.InvalidPath;
        if (c == '\\' or c == '"') {
            writer.writeByte('\\') catch return error.OutOfMemory;
        }
        writer.writeByte(c) catch return error.OutOfMemory;
    }
    writer.writeByte('"') catch return error.OutOfMemory;
}

/// Renders an SBPL v1 profile for macOS `sandbox_init`. Pure function over
/// already-canonicalized rules so it is unit-tested on Linux as well as macOS.
fn renderSeatbeltProfile(
    allocator: std.mem.Allocator,
    policy: Policy,
    resolved_rules: []const ResolvedSeatbeltRule,
    resolved_self_exe: ?[]const u8,
) Error![:0]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    w.writeAll(
        \\(version 1)
        \\(deny default)
        \\(allow process-fork)
        \\(allow process-info* (target self))
        \\(allow signal (target self))
        \\(allow signal (target children))
        \\(allow sysctl-read)
        \\(allow file-read-metadata)
        \\(allow file-read*
        \\  (literal "/dev/null")
        \\  (literal "/dev/zero")
        \\  (literal "/dev/urandom")
        \\  (literal "/dev/random")
        \\  (subpath "/usr/lib")
        \\  (subpath "/System/Library")
        \\  (subpath "/private/var/db/dyld"))
        \\(allow file-write* (literal "/dev/null"))
        \\
    ) catch return error.OutOfMemory;

    if (resolved_self_exe) |exe| {
        w.writeAll("(allow process-exec (literal ") catch return error.OutOfMemory;
        try writeSbplString(w, exe);
        w.writeAll("))\n(allow file-read* (literal ") catch return error.OutOfMemory;
        try writeSbplString(w, exe);
        w.writeAll("))\n") catch return error.OutOfMemory;
    }

    for (resolved_rules) |rule| {
        const ops = switch (rule.access) {
            .read_only => "file-read*",
            .read_write => "file-read* file-write*",
            .execute_only => "file-read* process-exec",
        };
        const filter = if (rule.is_dir) "subpath" else "literal";
        w.print("(allow {s} ({s} ", .{ ops, filter }) catch return error.OutOfMemory;
        try writeSbplString(w, rule.path);
        w.writeAll("))\n") catch return error.OutOfMemory;
    }

    if (policy.allow_network) {
        w.writeAll("(allow network*)\n") catch return error.OutOfMemory;
    } else if (policy.allow_tcp_bind_port != 0) {
        w.print(
            "(allow network-bind (local tcp \"*:{d}\"))\n(allow network-inbound (local tcp \"*:{d}\"))\n",
            .{ policy.allow_tcp_bind_port, policy.allow_tcp_bind_port },
        ) catch return error.OutOfMemory;
    }

    return out.toOwnedSliceSentinel(0) catch return error.OutOfMemory;
}

const seatbelt_c = if (builtin.target.os.tag == .macos) struct {
    extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, errorbuf: *?[*:0]u8) c_int;
    extern "c" fn sandbox_free_error(errorbuf: ?[*:0]u8) void;
} else struct {};

fn applySeatbelt(allocator: std.mem.Allocator, policy: Policy) Error!Applied {
    const io = runtime.io();
    var resolved: std.ArrayList(ResolvedSeatbeltRule) = .empty;
    defer {
        for (resolved.items) |r| allocator.free(r.path);
        resolved.deinit(allocator);
    }

    for (policy.rules) |rule| {
        if (rule.path.len == 0 or std.mem.indexOfScalar(u8, rule.path, 0) != null) {
            return error.InvalidPath;
        }
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(io, rule.path, allocator) catch |err| {
            if (!rule.required and (err == error.FileNotFound or err == error.NotDir)) continue;
            log.err("sandbox: cannot resolve '{s}' ({t})", .{ rule.path, err });
            return if (err == error.FileNotFound or err == error.NotDir) error.PathNotFound else error.PathAccessFailed;
        };
        errdefer allocator.free(canonical);

        const stat = std.Io.Dir.cwd().statFile(io, canonical, .{}) catch |err| {
            log.err("sandbox: cannot stat '{s}' ({t})", .{ canonical, err });
            return error.PathAccessFailed;
        };
        resolved.append(allocator, .{
            .path = canonical,
            .access = rule.access,
            .is_dir = stat.kind == .directory,
        }) catch return error.OutOfMemory;
    }

    var resolved_self: ?[]u8 = null;
    defer if (resolved_self) |s| allocator.free(s);
    if (policy.self_exe) |exe| {
        resolved_self = std.Io.Dir.cwd().realPathFileAlloc(io, exe, allocator) catch null;
    }

    const profile = try renderSeatbeltProfile(allocator, policy, resolved.items, resolved_self);
    defer allocator.free(profile);

    var errbuf: ?[*:0]u8 = null;
    const rc = seatbelt_c.sandbox_init(profile.ptr, 0, &errbuf);
    if (rc != 0) {
        if (errbuf) |msg| {
            log.err("sandbox: Seatbelt init failed: {s}", .{std.mem.span(msg)});
            seatbelt_c.sandbox_free_error(msg);
        } else {
            log.err("sandbox: Seatbelt init failed (rc={d})", .{rc});
        }
        return error.RestrictFailed;
    }

    return .{
        .backend = .seatbelt,
        .abi_version = 0,
        .network_restricted = !policy.allow_network,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "planLandlock scales handled rights across ABI versions v1 through v6" {
    const p_no_net = Policy{ .allow_network = false, .allow_tcp_bind_port = 1995 };

    // ABI v1: FS v1 only, no REFER/TRUNCATE/IOCTL_DEV, no net, no scopes
    const v1 = planLandlock(1, p_no_net);
    try std.testing.expectEqual(@as(usize, 8), v1.attr_size);
    try std.testing.expectEqual(FS_ABI_V1_ALL, v1.attr.handled_access_fs);
    try std.testing.expectEqual(@as(u64, 0), v1.attr.handled_access_net);
    try std.testing.expectEqual(@as(u64, 0), v1.attr.scoped);
    try std.testing.expectEqual(@as(u64, 0), v1.rw_dir & FS_EXECUTE);
    try std.testing.expectEqual(@as(u64, 0), v1.rw_dir & FS_TRUNCATE);

    // ABI v2: adds REFER
    const v2 = planLandlock(2, p_no_net);
    try std.testing.expect((v2.attr.handled_access_fs & FS_REFER) != 0);
    try std.testing.expect((v2.rw_dir & FS_REFER) != 0);
    try std.testing.expect((v2.attr.handled_access_fs & FS_TRUNCATE) == 0);

    // ABI v3: adds TRUNCATE
    const v3 = planLandlock(3, p_no_net);
    try std.testing.expect((v3.attr.handled_access_fs & FS_TRUNCATE) != 0);
    try std.testing.expect((v3.rw_file & FS_TRUNCATE) != 0);
    try std.testing.expectEqual(@as(usize, 8), v3.attr_size);

    // ABI v4: adds TCP network restriction when allow_network == false
    const v4 = planLandlock(4, p_no_net);
    try std.testing.expectEqual(@as(usize, 16), v4.attr_size);
    try std.testing.expectEqual(NET_BIND_TCP | NET_CONNECT_TCP, v4.attr.handled_access_net);

    const v4_net = planLandlock(4, .{ .allow_network = true });
    try std.testing.expectEqual(@as(u64, 0), v4_net.attr.handled_access_net);

    // ABI v5: adds IOCTL_DEV (handled = denied on guest paths)
    const v5 = planLandlock(5, p_no_net);
    try std.testing.expect((v5.attr.handled_access_fs & FS_IOCTL_DEV) != 0);
    try std.testing.expectEqual(@as(u64, 0), v5.rw_dir & FS_IOCTL_DEV);

    // ABI v6: adds signal + abstract unix scopes; allow_abstract_unix clears the latter
    const v6 = planLandlock(6, p_no_net);
    try std.testing.expectEqual(@as(usize, 24), v6.attr_size);
    try std.testing.expectEqual(SCOPE_SIGNAL | SCOPE_ABSTRACT_UNIX_SOCKET, v6.attr.scoped);

    const v6_fltk = planLandlock(6, .{ .allow_abstract_unix = true });
    try std.testing.expectEqual(SCOPE_SIGNAL, v6_fltk.attr.scoped);
}

test "renderSeatbeltProfile generates valid SBPL and escapes special characters" {
    const alloc = std.testing.allocator;
    const rules = [_]ResolvedSeatbeltRule{
        .{ .path = "/tmp/drive_c", .access = .read_write, .is_dir = true },
        .{ .path = "/tmp/my \"app\"\\dir", .access = .read_only, .is_dir = true },
        .{ .path = "/tmp/data.bin", .access = .read_only, .is_dir = false },
    };
    const profile = try renderSeatbeltProfile(
        alloc,
        .{ .allow_network = false, .allow_tcp_bind_port = 1995 },
        &rules,
        "/usr/local/bin/zine",
    );
    defer alloc.free(profile);

    try std.testing.expect(std.mem.startsWith(u8, profile, "(version 1)\n(deny default)\n"));
    try std.testing.expect(std.mem.find(u8, profile, "(allow process-exec (literal \"/usr/local/bin/zine\"))") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow file-read* file-write* (subpath \"/tmp/drive_c\"))") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow file-read* (subpath \"/tmp/my \\\"app\\\"\\\\dir\"))") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow file-read* (literal \"/tmp/data.bin\"))") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow network-bind (local tcp \"*:1995\"))") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow network*)") == null);

    // With allow_network = true, emits (allow network*) instead of port rule.
    const profile_net = try renderSeatbeltProfile(alloc, .{ .allow_network = true }, &.{}, null);
    defer alloc.free(profile_net);
    try std.testing.expect(std.mem.find(u8, profile_net, "(allow network*)") != null);
}

test "renderSeatbeltProfile rejects injection characters (NUL, newline)" {
    const alloc = std.testing.allocator;
    const bad_nl = [_]ResolvedSeatbeltRule{
        .{ .path = "/tmp/a\n(allow default)", .access = .read_only, .is_dir = true },
    };
    try std.testing.expectError(error.InvalidPath, renderSeatbeltProfile(alloc, .{}, &bad_nl, null));

    const bad_nul = [_]ResolvedSeatbeltRule{
        .{ .path = "/tmp/a\x00b", .access = .read_only, .is_dir = true },
    };
    try std.testing.expectError(error.InvalidPath, renderSeatbeltProfile(alloc, .{}, &bad_nul, null));
}

test "Applied.formatLabel formats backend names" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("landlock-v6", (Applied{ .backend = .landlock, .abi_version = 6 }).formatLabel(&buf));
    try std.testing.expectEqualStrings("seatbelt", (Applied{ .backend = .seatbelt }).formatLabel(&buf));
}

test "Linux Landlock enforces filesystem read/write confinement in a forked child" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;

    // Skip cleanly if this kernel lacks Landlock support.
    const abi_rc = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (@as(isize, @bitCast(abi_rc)) < 0) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create two subdirectories: one allowed RW, one denied.
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "allowed");
    try tmp.dir.createDirPath(io, "denied");
    try tmp.dir.writeFile(io, .{ .sub_path = "allowed/in.txt", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "secret" });

    var allowed_buf: [std.posix.PATH_MAX]u8 = undefined;
    var denied_buf: [std.posix.PATH_MAX]u8 = undefined;
    const allowed_len = try tmp.dir.realPathFile(io, "allowed", &allowed_buf);
    const denied_len = try tmp.dir.realPathFile(io, "denied", &denied_buf);
    const allowed_path = allowed_buf[0..allowed_len];
    const denied_path = denied_buf[0..denied_len];

    // Fork so Landlock does not confine the test runner process itself.
    const pid: linux.pid_t = @intCast(linux.fork());
    if (pid == 0) {
        const rules = [_]PathRule{
            .{ .path = allowed_path, .access = .read_write, .required = true },
        };
        _ = applyLandlock(.{ .rules = &rules, .allow_network = false }) catch linux.exit_group(10);

        // 1. Reading inside allowed/ must succeed.
        var ok_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const ok_slice = std.mem.print(ok_path_buf[0 .. ok_path_buf.len - 1], "{s}/in.txt", .{allowed_path}) catch linux.exit_group(11);
        ok_path_buf[ok_slice.len] = 0;
        const ok_fd = linux.openat(linux.AT.FDCWD, @ptrCast(&ok_path_buf), .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(ok_fd)) < 0) linux.exit_group(12);
        _ = linux.close(@intCast(ok_fd));

        // 2. Writing a new file inside allowed/ must succeed.
        var out_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const out_slice = std.mem.print(out_path_buf[0 .. out_path_buf.len - 1], "{s}/out.txt", .{allowed_path}) catch linux.exit_group(13);
        out_path_buf[out_slice.len] = 0;
        const out_fd = linux.openat(linux.AT.FDCWD, @ptrCast(&out_path_buf), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (@as(isize, @bitCast(out_fd)) < 0) linux.exit_group(14);
        _ = linux.close(@intCast(out_fd));

        // 3. Reading denied/secret.txt must fail with EACCES.
        var deny_path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const deny_slice = std.mem.print(deny_path_buf[0 .. deny_path_buf.len - 1], "{s}/secret.txt", .{denied_path}) catch linux.exit_group(15);
        deny_path_buf[deny_slice.len] = 0;
        const deny_fd = linux.openat(linux.AT.FDCWD, @ptrCast(&deny_path_buf), .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(deny_fd)) >= 0) {
            _ = linux.close(@intCast(deny_fd));
            linux.exit_group(16);
        }
        if (linux.errno(deny_fd) != .ACCES) linux.exit_group(17);

        // 4. Reading /etc/passwd must fail with EACCES.
        const etc_fd = linux.openat(linux.AT.FDCWD, "/etc/passwd", .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(etc_fd)) >= 0) {
            _ = linux.close(@intCast(etc_fd));
            linux.exit_group(18);
        }
        if (linux.errno(etc_fd) != .ACCES) linux.exit_group(19);

        linux.exit_group(0);
    }

    var status: i32 = 0;
    _ = linux.wait4(pid, &status, 0, null);
    try std.testing.expect(linux.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(@bitCast(status)));
}

test "Linux Landlock enforces read-only directory, single-file rule, and TCP bind restriction" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;

    const abi_rc = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (@as(isize, @bitCast(abi_rc)) < 0) return error.SkipZigTest;
    const abi: u32 = @intCast(abi_rc);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "ro_dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "ro_dir/data.txt", .data = "ro" });
    try tmp.dir.writeFile(io, .{ .sub_path = "single.txt", .data = "one" });

    var ro_buf: [std.posix.PATH_MAX]u8 = undefined;
    var single_buf: [std.posix.PATH_MAX]u8 = undefined;
    const ro_path = ro_buf[0..try tmp.dir.realPathFile(io, "ro_dir", &ro_buf)];
    const single_path = single_buf[0..try tmp.dir.realPathFile(io, "single.txt", &single_buf)];

    // Required missing path must fail closed before restricting.
    const missing_rules = [_]PathRule{
        .{ .path = "/nonexistent-zine-sandbox-test-path", .access = .read_only, .required = true },
    };
    try std.testing.expectError(error.PathNotFound, applyLandlock(.{ .rules = &missing_rules }));

    const pid: linux.pid_t = @intCast(linux.fork());
    if (pid == 0) {
        const rules = [_]PathRule{
            .{ .path = ro_path, .access = .read_only, .required = true },
            .{ .path = single_path, .access = .read_only, .required = true },
            .{ .path = "/nonexistent-zine-optional-path", .access = .read_write, .required = false },
        };
        const applied = applyLandlock(.{ .rules = &rules, .allow_network = false }) catch linux.exit_group(20);

        // Reading ro_dir/data.txt and single.txt must succeed.
        var p_buf: [std.posix.PATH_MAX]u8 = undefined;
        const ro_file = std.mem.print(p_buf[0 .. p_buf.len - 1], "{s}/data.txt", .{ro_path}) catch linux.exit_group(21);
        p_buf[ro_file.len] = 0;
        const fd1 = linux.openat(linux.AT.FDCWD, @ptrCast(&p_buf), .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(fd1)) < 0) linux.exit_group(22);
        _ = linux.close(@intCast(fd1));

        // Writing inside ro_dir must fail with EACCES.
        const ro_new = std.mem.print(p_buf[0 .. p_buf.len - 1], "{s}/new.txt", .{ro_path}) catch linux.exit_group(23);
        p_buf[ro_new.len] = 0;
        const fd2 = linux.openat(linux.AT.FDCWD, @ptrCast(&p_buf), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
        if (@as(isize, @bitCast(fd2)) >= 0 or linux.errno(fd2) != .ACCES) linux.exit_group(24);

        // Reading single.txt must succeed.
        @memcpy(p_buf[0..single_path.len], single_path);
        p_buf[single_path.len] = 0;
        const fd3 = linux.openat(linux.AT.FDCWD, @ptrCast(&p_buf), .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(fd3)) < 0) linux.exit_group(25);
        _ = linux.close(@intCast(fd3));

        // On ABI v4+, binding a TCP socket must fail with EACCES.
        if (abi >= 4) {
            if (!applied.network_restricted) linux.exit_group(26);
            const sock_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (@as(isize, @bitCast(sock_rc)) >= 0) {
                const sock: i32 = @intCast(sock_rc);
                defer _ = linux.close(sock);
                var addr = linux.sockaddr.in{
                    .family = linux.AF.INET,
                    .port = std.mem.nativeToBig(u16, 0),
                    .addr = std.mem.nativeToBig(u32, 0x7f000001),
                };
                const bind_rc = linux.bind(sock, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
                if (@as(isize, @bitCast(bind_rc)) >= 0 or linux.errno(bind_rc) != .ACCES) linux.exit_group(27);
            }
        }

        linux.exit_group(0);
    }

    var status: i32 = 0;
    _ = linux.wait4(pid, &status, 0, null);
    try std.testing.expect(linux.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(@bitCast(status)));
}
