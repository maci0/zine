//! Fuzz harness for the Win32/POSIX path translation in `path_utils.zig`.
//!
//! One input is one guest- or client-supplied path string. Two trust
//! boundaries feed it: a guest program's file paths, which `toHostPath`
//! must confine to the `drive_c/` sandbox (except the intentional `Z:`
//! host-root mapping) while resolving `.`/`..`, and a WebSocket client's
//! virtual path, which `virtualPathToDriveC` must refuse whenever it could
//! leave `drive_c/`. `win32ToPosix`/`posixToWin32` are the conversions the
//! loaders and cwd stubs round-trip through. A broken confinement, or a
//! drive mapping that leaks a backslash or a `..` component, turns a path
//! string into a read outside the sandbox.
//!
//! The harness pins the virtual CWD to `C:\game` for every run (and
//! restores it), fills output buffers with a canary byte, and runs each
//! translation at several capacities so the too-small-buffer paths run
//! alongside the successful ones. Each run folds its results into a hash
//! so the harness can require the second run to reproduce the first.

const std = @import("std");
const path_utils = @import("../path_utils.zig");

/// 140 single-letter components: deeper than the 128-component stack
/// `normalizePath` holds, so the capacity refusal runs.
const deep_path = blk: {
    var bytes: [140 * 2 + 8]u8 = undefined;
    for (0..140) |i| {
        bytes[2 * i] = 'a';
        bytes[2 * i + 1] = '/';
    }
    @memcpy(bytes[280..], "file.txt");
    break :blk bytes;
};

/// Seed corpus: the drive, UNC, root-relative, POSIX, and relative shapes
/// real callers produce, then the traversal and boundary degenerates:
/// surplus `..`, dot components, an embedded NUL, bare drive letters, a
/// path deeper than the component stack, and empty input.
pub const seeds = [_][]const u8{
    "Desktop\\games\\doom.exe",
    "C:\\Program Files\\app.exe",
    "Z:\\home\\user\\foo.txt",
    "c:\\a\\b",
    "z:\\MiXeD\\CaSe.EXE",
    "\\\\?\\C:\\Windows\\System32\\kernel32.dll",
    "\\\\server\\share\\file.txt",
    "\\project\\game\\save.dat",
    "/usr/lib/foo.so",
    "//etc/passwd",
    "drive_c/Desktop/file.txt",
    "game.ini",
    "a/b/c",
    "C:\\game\\..\\..\\etc\\passwd",
    "Z:\\..\\..\\..\\etc\\passwd",
    "..\\..\\etc\\passwd",
    "Desktop/../Windows",
    "./file.txt",
    ".\\file.txt",
    "C:file.txt",
    "1:file",
    "C:",
    "Z:",
    "\\",
    "/",
    ".",
    "..",
    "trailing\\",
    "a\x00b",
    "C:\\\x00evil",
    "%USERPROFILE%\\file.txt",
    &deep_path,
    "",
};

/// Errors that mean a translation broke its contract rather than
/// rejecting or truncating the input.
pub const Failure = error{
    /// A returned length that runs to (or past) the end of the output
    /// buffer, leaving no room for the terminator the length announces.
    LengthPastBuffer,
    /// The byte at the returned length is not the NUL terminator.
    TerminatorMissing,
    /// Bytes past the terminator were written: the canary changed.
    WritePastTerminator,
    /// A result that must stay inside `drive_c/` does not start there.
    SandboxEscape,
    /// A normalized result still carries a `.` or `..` component.
    TraversalComponent,
    /// A branch produced the wrong mapping or altered a passthrough path.
    MappingWrong,
    /// The same input translated twice (fixed CWD) gave two answers.
    NotRepeatable,
};

/// Virtual CWD every run is pinned to, so relative-path resolution goes
/// through the `drive_c/` branch instead of the no-CWD fallback.
const pinned_cwd = "C:\\game";

/// Output capacities exercised per translation: tight enough to force the
/// buffer-too-small returns, roomy enough for the long seeds.
const capacities = [_]usize{ 64, 512, 2048 };

/// Convert one input through all four translations and check each branch
/// the input selects, then convert it all again under the same pinned CWD
/// and require identical results.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator;

    var saved: [path_utils.current_directory.len]u8 = undefined;
    const saved_len = path_utils.copyCurrentDirectory(&saved);
    defer path_utils.setCurrentDirectory(saved[0..saved_len]);
    path_utils.setCurrentDirectory(pinned_cwd);

    const first = try runAll(data);
    const second = try runAll(data);
    if (first != second) return error.NotRepeatable;
}

fn runAll(data: []const u8) Failure!u64 {
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    hash = fold(hash, try checkVirtual(data));
    hash = fold(hash, try checkToHost(data));
    hash = fold(hash, try checkWin32ToPosix(data));
    hash = fold(hash, try checkPosixToWin32(data));
    return hash;
}

fn fold(hash: u64, value: u64) u64 {
    return (hash ^ value) *% 0x0000_0100_0000_01b3;
}

fn foldBytes(hash: u64, bytes: []const u8) u64 {
    var h = hash;
    for (bytes) |b| h = (h ^ b) *% 0x0000_0100_0000_01b3;
    return h;
}

fn checkVirtual(data: []const u8) Failure!u64 {
    var hash: u64 = 11;
    for (capacities) |cap| {
        var out: [2048]u8 = undefined;
        @memset(out[0..cap], 0xAA);
        const buf = out[0..cap];
        const len = path_utils.virtualPathToDriveC(data, buf);
        hash = fold(hash, @intCast(len));
        if (len == 0) continue;
        try checkTerminated(buf, len, cap, false);
        const result = buf[0..len];
        hash = foldBytes(hash, result);
        if (!std.mem.startsWith(u8, result, "drive_c/")) return error.SandboxEscape;
        if (std.mem.findScalar(u8, result, '\\') != null) return error.MappingWrong;
        if (hasTraversalComponent(result)) return error.TraversalComponent;
    }
    return hash;
}

fn checkToHost(data: []const u8) Failure!u64 {
    const shape = toHostShape(data);
    var hash: u64 = 22;
    for (capacities) |cap| {
        var out: [2048]u8 = undefined;
        @memset(out[0..cap], 0xAA);
        const buf = out[0..cap];
        const len = path_utils.toHostPath(data, buf);
        hash = fold(hash, @intCast(len));
        if (len == 0) continue;
        try checkTerminated(buf, len, cap, false);
        const result = buf[0..len];
        hash = foldBytes(hash, result);
        if (std.mem.findScalar(u8, result, '\\') != null) return error.MappingWrong;
        switch (shape) {
            .passthrough => {
                // Absolute POSIX input is normalized at the host root:
                // `.`/`..`/`//` never survive, and the result stays
                // absolute. (It used to pass through verbatim, which let
                // `/drive_c/x/../../etc/passwd` escape unresolved.)
                if (!std.mem.startsWith(u8, result, "/")) return error.MappingWrong;
                if (hasTraversalComponent(result)) return error.TraversalComponent;
                // No empty components beyond the leading separator.
                if (std.mem.find(u8, result, "//") != null) return error.MappingWrong;
            },
            .z_drive => {
                if (!std.mem.startsWith(u8, result, "/")) return error.MappingWrong;
                if (hasTraversalComponent(result)) return error.TraversalComponent;
            },
            .sandboxed => {
                if (!std.mem.startsWith(u8, result, "drive_c/")) return error.SandboxEscape;
                if (hasTraversalComponent(result)) return error.TraversalComponent;
            },
        }
    }
    return hash;
}

const HostShape = enum { passthrough, z_drive, sandboxed };

/// The `toHostPath` branch `data` selects, mirroring its steps over the
/// backslash-normalized, `./`-stripped spelling.
fn toHostShape(data: []const u8) HostShape {
    const src = normalizedSrc(data);
    if (src.len >= 2 and src[1] == ':' and std.ascii.isAlphabetic(src[0])) {
        return if (std.ascii.toUpper(src[0]) == 'Z') .z_drive else .sandboxed;
    }
    if (src.len > 0 and src[0] == '/') {
        if (std.mem.startsWith(u8, src, "drive_c/")) return .sandboxed;
        return .passthrough;
    }
    return .sandboxed;
}

/// `data` with `\` folded to `/` and one leading `./` removed. Length is
/// capped at the backing size, which exceeds every seed and mutation
/// input the driver hands over (`mutation.max_input_len`).
fn normalizedSrc(data: []const u8) []const u8 {
    const backing = struct {
        var buf: [4096]u8 = undefined;
    };
    const n = @min(data.len, backing.buf.len);
    for (data[0..n], 0..) |b, i| backing.buf[i] = if (b == '\\') '/' else b;
    var src = backing.buf[0..n];
    if (src.len >= 2 and src[0] == '.' and src[1] == '/') src = src[2..];
    return src;
}

fn checkWin32ToPosix(data: []const u8) Failure!u64 {
    var src = data;
    if (src.len >= 4 and src[0] == '\\' and src[1] == '\\' and (src[2] == '?' or src[2] == '.') and src[3] == '\\') {
        src = src[4..];
    }
    const drive = src.len >= 2 and src[1] == ':' and std.ascii.isAlphabetic(src[0]);
    const is_z = drive and std.ascii.toUpper(src[0]) == 'Z';
    var hash: u64 = 33;
    for (capacities) |cap| {
        var out: [2048]u8 = undefined;
        @memset(out[0..cap], 0xAA);
        const buf = out[0..cap];
        const len = path_utils.win32ToPosix(data, buf) catch |err| {
            if (err != error.BufferTooSmall) return error.MappingWrong;
            hash = fold(hash, 0xFFFF);
            continue;
        };
        hash = fold(hash, @intCast(len));
        try checkTerminated(buf, len, cap, true);
        const result = buf[0..len];
        hash = foldBytes(hash, result);
        if (drive) {
            if (is_z) {
                if (!std.mem.startsWith(u8, result, "/")) return error.MappingWrong;
            } else if (!std.mem.startsWith(u8, result, "drive_c/")) {
                return error.SandboxEscape;
            }
            if (std.mem.findScalar(u8, result, '\\') != null) return error.MappingWrong;
        } else if (src.len > 0 and src[0] == '/') {
            if (!std.mem.eql(u8, result, src)) return error.MappingWrong;
        } else if (src.len > 0 and src[0] == '\\') {
            if (!std.mem.startsWith(u8, result, "drive_c/")) return error.SandboxEscape;
            if (std.mem.findScalar(u8, result, '\\') != null) return error.MappingWrong;
        } else {
            if (!eqlConverted(result, src)) return error.MappingWrong;
        }
    }
    return hash;
}

fn checkPosixToWin32(data: []const u8) Failure!u64 {
    const drive = data.len >= 2 and data[1] == ':' and std.ascii.isAlphabetic(data[0]);
    var hash: u64 = 44;
    for (capacities) |cap| {
        var out: [2048]u8 = undefined;
        @memset(out[0..cap], 0xAA);
        const buf = out[0..cap];
        const len = path_utils.posixToWin32(data, buf) catch |err| {
            if (err != error.BufferTooSmall) return error.MappingWrong;
            hash = fold(hash, 0xFFFF);
            continue;
        };
        hash = fold(hash, @intCast(len));
        try checkTerminated(buf, len, cap, true);
        const result = buf[0..len];
        hash = foldBytes(hash, result);
        if (std.mem.findScalar(u8, result, '/') != null) return error.MappingWrong;
        if (drive) {
            // Drive input is re-slashed and otherwise verbatim.
            if (result.len != data.len) return error.MappingWrong;
            for (result, data) |got, want| {
                if (got != if (want == '/') '\\' else want) return error.MappingWrong;
            }
        } else if (data.len > 0 and data[0] == '/') {
            if (!std.mem.startsWith(u8, result, "Z:\\")) return error.MappingWrong;
        } else {
            if (!std.mem.startsWith(u8, result, "C:\\")) return error.MappingWrong;
        }
    }
    return hash;
}

/// `result` is `src` with `\` read as `/` (the `toHostPath` scratch fold).
fn eqlConverted(result: []const u8, src: []const u8) bool {
    if (result.len != src.len) return false;
    for (result, src) |got, want| {
        if (got != if (want == '\\') '/' else want) return false;
    }
    return true;
}

fn checkTerminated(buf: []const u8, len: usize, cap: usize, comptime tail_is_canary: bool) Failure!void {
    // `toHostPath` and `virtualPathToDriveC` stage the whole input in
    // `out` and normalize in place, so when normalization shrinks the
    // path the bytes past the new terminator are the staging copy, not
    // an overrun. Only the sequential converters write nothing past the
    // terminator. Writes outside `out[0..cap]` itself are caught by the
    // slice bounds in debug builds.
    if (len >= cap) return error.LengthPastBuffer;
    if (buf[len] != 0) return error.TerminatorMissing;
    if (tail_is_canary) {
        for (buf[len + 1 ..]) |b| {
            if (b != 0xAA) return error.WritePastTerminator;
        }
    }
}

/// Any `.` or `..` component, ignoring the empty components a leading or
/// doubled separator produces.
fn hasTraversalComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return true;
    }
    return false;
}
