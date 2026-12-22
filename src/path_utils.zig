//! Win32 to POSIX path translation utilities.
//!
//! Drive mapping:
//!   C:\  →  drive_c/     (virtual Windows drive)
//!   Z:\  →  /            (full host filesystem, Wine-style)
//!
//! When an exe is launched from `drive_c/`, its module paths use `C:\`.
//! Otherwise, absolute POSIX paths map through `Z:\`.
const std = @import("std");
const runtime = @import("runtime.zig");
const log = @import("log.zig");
const text_utils = @import("text_utils.zig");

/// The host-side folder that represents the C: drive root.
pub const DRIVE_ROOT = "drive_c/";
const drive_root_len: usize = DRIVE_ROOT.len;

/// The guest process's virtual current directory in Win32 form ("C:\...").
/// Canonical storage lives here so `toHostPath` and the kernel32
/// Get/SetCurrentDirectory stubs share one source of truth without this
/// module depending on win32/. Set at startup by main; mutated through
/// SetCurrentDirectory.
pub var current_directory: [1024]u8 = undefined;
/// Length in bytes of the valid prefix of `current_directory` (0 = unset).
pub var current_directory_len: usize = 0;

/// Cached POSIX form of `current_directory` (without trailing slash) along
/// with the Win32 snapshot it was derived from, so `toHostPath` does not
/// re-run `win32ToPosix` on every relative path lookup and stays coherent when
/// a caller mutates `current_directory` / `current_directory_len` directly.
var current_directory_posix: [1024]u8 = undefined;
var current_directory_posix_len: usize = 0;
var current_directory_posix_src: [1024]u8 = undefined;
var current_directory_posix_src_len: usize = 0;

/// Guards the two fields above. Any guest thread can call SetCurrentDirectory
/// or open a relative path, and `toHostPath` reads the buffer across a
/// `win32ToPosix` conversion, so an unsynchronized writer hands the reader a
/// path spliced from two different directories. Every section is a memcpy of
/// at most 1 KiB and touches nothing else.
pub var current_directory_mutex: runtime.Mutex = .{};

/// Replaces the virtual current directory. The length and the bytes are
/// published together so a reader never sees a new length over old bytes.
/// An overlong path is cut on a UTF-8 code point boundary (through
/// truncateUtf8, like every other fixed-size text store), never mid-way
/// through a character, so the stored directory stays decodable.
pub fn setCurrentDirectory(path: []const u8) void {
    const copy_len = text_utils.truncateUtf8(path, current_directory.len - 1).len;
    var posix_tmp: [1024]u8 = undefined;
    var posix_len: usize = win32ToPosix(path[0..copy_len], &posix_tmp) catch 0;
    while (posix_len > 0 and posix_tmp[posix_len - 1] == '/') posix_len -= 1;

    current_directory_mutex.lock();
    defer current_directory_mutex.unlock();
    @memcpy(current_directory[0..copy_len], path[0..copy_len]);
    current_directory[copy_len] = 0;
    current_directory_len = copy_len;
    @memcpy(current_directory_posix[0..posix_len], posix_tmp[0..posix_len]);
    current_directory_posix_len = posix_len;
    @memcpy(current_directory_posix_src[0..copy_len], path[0..copy_len]);
    current_directory_posix_src_len = copy_len;
}

fn copyCurrentDirectoryPosix(out: *[1024]u8) usize {
    current_directory_mutex.lock();
    defer current_directory_mutex.unlock();
    if (current_directory_len == 0) return 0;
    const cur = current_directory[0..current_directory_len];
    if (current_directory_posix_src_len == cur.len and
        std.mem.eql(u8, current_directory_posix_src[0..current_directory_posix_src_len], cur))
    {
        @memcpy(out[0..current_directory_posix_len], current_directory_posix[0..current_directory_posix_len]);
        return current_directory_posix_len;
    }
    // Recompute and refresh cache if a caller mutated `current_directory` /
    // `current_directory_len` directly (e.g. startup init or test restore).
    var len = win32ToPosix(cur, out) catch return 0;
    while (len > 0 and out[len - 1] == '/') len -= 1;
    @memcpy(current_directory_posix[0..len], out[0..len]);
    current_directory_posix_len = len;
    @memcpy(current_directory_posix_src[0..cur.len], cur);
    current_directory_posix_src_len = cur.len;
    return len;
}

/// Lowercase the filename portion of `buf[0..len]` in place, returning the
/// new length. The fold is the decomposed (NFD) key form from
/// `foldKeyUtf8`, so a precomposed name becomes its decomposed spelling:
/// an exact open of that spelling can miss an NFC-stored file, but every
/// caller retries after an exact-spelling failure and the
/// case-insensitive resolver that follows matches NFC/NFD, so the
/// decomposed fallback reaches files ASCII folding missed. Decomposition
/// can grow the component, so the fold writes into the rest of `buf` (one
/// byte reserved for the callers' terminator) and stops whole at its
/// end. Invalid UTF-8 folds its ASCII bytes, matching foldKeyUtf8.
pub fn foldFilenameInPlace(buf: []u8, len: usize) usize {
    var last_slash: usize = 0;
    for (0..len) |i| {
        if (buf[i] == '/') last_slash = i + 1;
    }
    if (buf.len <= last_slash + 1) return len;
    const room = buf[last_slash .. buf.len - 1];
    const folded = text_utils.foldKeyUtf8(buf[last_slash..len], room);
    return last_slash + folded.len;
}

/// Copies the virtual current directory out. The caller gets its own storage,
/// so it can read and convert the bytes without the lock held.
pub fn copyCurrentDirectory(out: *[current_directory.len]u8) usize {
    current_directory_mutex.lock();
    defer current_directory_mutex.unlock();
    @memcpy(out[0..current_directory_len], current_directory[0..current_directory_len]);
    return current_directory_len;
}

const builtin = @import("builtin");
const is_wasi = builtin.target.os.tag == .wasi;

/// A preopen directory borrowed from WASI and the part of an absolute path
/// below it. `dir` is a borrowed preopen fd, so the caller must not close it.
pub const ResolvedPath = struct {
    dir: std.Io.Dir,
    rel_path: []const u8,
};

/// Longest preopen name accepted, so one fd_prestat_dir_name call has a
/// bounded buffer. Longer preopens are skipped rather than truncated.
const wasi_preopen_name_max = 4096;

/// Most preopened directories probed on WASI. fd_prestat_get fails past the
/// last preopen, so the walk terminates there; this asserts that bound
/// instead of relying on the host to fail promptly.
const wasi_preopen_max = 64;

/// Cached WASI preopen table (preopens are immutable for the process lifetime).
/// Avoids repeated `fd_prestat_get` / `fd_prestat_dir_name` host calls on every
/// file open/stat/access under WASI.
const WasiPreopenEntry = struct {
    fd: std.os.wasi.fd_t = 0,
    name_len: u16 = 0,
    name: [256]u8 = undefined,
};
var wasi_preopen_cache: [wasi_preopen_max]WasiPreopenEntry = undefined;
var wasi_preopen_count: usize = 0;
var wasi_preopen_has_long_name: bool = false;
var wasi_preopen_inited: bool = false;

fn ensureWasiPreopens() void {
    if (comptime !is_wasi) return;
    if (wasi_preopen_inited) return;
    wasi_preopen_inited = true;
    var fd: std.os.wasi.fd_t = 3;
    var count: usize = 0;
    while (count < wasi_preopen_max) : (fd += 1) {
        var prestat: std.os.wasi.prestat_t = undefined;
        switch (std.os.wasi.fd_prestat_get(fd, &prestat)) {
            .SUCCESS => {},
            else => break,
        }
        const name_len = prestat.u.dir.pr_name_len;
        if (name_len > wasi_preopen_cache[0].name.len) {
            wasi_preopen_has_long_name = true;
            continue;
        }
        switch (std.os.wasi.fd_prestat_dir_name(fd, &wasi_preopen_cache[count].name, name_len)) {
            .SUCCESS => {
                wasi_preopen_cache[count].fd = fd;
                wasi_preopen_cache[count].name_len = @intCast(name_len);
                count += 1;
            },
            else => continue,
        }
    }
    wasi_preopen_count = count;
}

/// Call `op.tryDir(dir)` for every preopened directory on WASI, in fd order,
/// returning the first non-null result. The relative-path callers (fd 3 may
/// be "/" under zine-host rather than the cwd) tried this walk copy-pasted
/// in four places; one helper now owns the bound and the prestat probe.
pub fn tryWasiPreopens(comptime T: type, op: anytype) ?T {
    if (comptime !is_wasi) return null;
    ensureWasiPreopens();
    if (!wasi_preopen_has_long_name) {
        for (wasi_preopen_cache[0..wasi_preopen_count]) |*entry| {
            const dir = std.Io.Dir{ .handle = entry.fd };
            if (op.tryDir(dir)) |value| return value;
        }
        return null;
    }
    var fd: std.os.wasi.fd_t = 3;
    var probed: usize = 0;
    while (probed < wasi_preopen_max) : (probed += 1) {
        var prestat: std.os.wasi.prestat_t = undefined;
        switch (std.os.wasi.fd_prestat_get(fd, &prestat)) {
            .SUCCESS => {},
            else => break,
        }
        const dir = std.Io.Dir{ .handle = fd };
        if (op.tryDir(dir)) |value| return value;
        fd += 1;
    }
    return null;
}

/// The part of `abs_path` below a preopen named `preopen_path`, or null when
/// that preopen does not own the path. A preopen owns a path only when the
/// remainder starts at a component boundary, so "/home/user" does not claim
/// "/home/username/file". The directory itself resolves to ".".
fn wasiPreopenSubPath(abs_path: []const u8, preopen_path: []const u8) ?[]const u8 {
    if (preopen_path.len == 0) return null;
    if (!std.mem.startsWith(u8, abs_path, preopen_path)) return null;
    if (preopen_path.len == abs_path.len) return ".";
    if (preopen_path[preopen_path.len - 1] == '/') {
        // A preopen ending in a separator ("/" and friends) has the boundary
        // in its own last byte.
        return abs_path[preopen_path.len..];
    }
    if (abs_path[preopen_path.len] != '/') return null;
    return abs_path[preopen_path.len + 1 ..];
}

/// Resolve an absolute path through the WASI preopened directories.
/// The longest matching preopen wins, so a nested preopen stays reachable
/// when a broader one has a lower fd. Null off WASI, or when no preopen owns
/// the path.
pub fn resolveWasiPath(abs_path: []const u8) ?ResolvedPath {
    if (comptime !is_wasi) return null;
    ensureWasiPreopens();
    // The longest matching preopen wins, so a nested preopen stays reachable
    // when a broader one has a lower fd.
    var best: ?ResolvedPath = null;
    var best_len: usize = 0;
    if (!wasi_preopen_has_long_name) {
        for (wasi_preopen_cache[0..wasi_preopen_count]) |*entry| {
            const preopen_path = entry.name[0..entry.name_len];
            const rel_path = wasiPreopenSubPath(abs_path, preopen_path) orelse continue;
            if (preopen_path.len <= best_len) continue;
            best = .{ .dir = .{ .handle = entry.fd }, .rel_path = rel_path };
            best_len = preopen_path.len;
        }
        return best;
    }
    var fd: std.os.wasi.fd_t = 3;
    while (true) : (fd += 1) {
        var prestat: std.os.wasi.prestat_t = undefined;
        switch (std.os.wasi.fd_prestat_get(fd, &prestat)) {
            .SUCCESS => {},
            else => break,
        }
        const name_len = prestat.u.dir.pr_name_len;
        var name_buf: [wasi_preopen_name_max]u8 = undefined;
        if (name_len > name_buf.len) continue;
        switch (std.os.wasi.fd_prestat_dir_name(fd, &name_buf, name_len)) {
            .SUCCESS => {},
            else => continue,
        }
        const preopen_path = name_buf[0..name_len];

        const rel_path = wasiPreopenSubPath(abs_path, preopen_path) orelse continue;
        if (preopen_path.len <= best_len) continue;
        best = .{ .dir = .{ .handle = fd }, .rel_path = rel_path };
        best_len = preopen_path.len;
    }
    return best;
}

/// Open `host_path` for reading. An absolute path resolves through the WASI
/// preopened directories there and through the host root everywhere else, so
/// a caller that only has a POSIX path does not have to know which.
pub fn openHostFile(host_path: []const u8) !std.Io.File {
    const io = runtime.io();
    if (std.fs.path.isAbsolute(host_path)) {
        if (comptime is_wasi) {
            const resolved = resolveWasiPath(host_path) orelse return error.FileNotFound;
            return resolved.dir.openFile(io, resolved.rel_path, .{});
        }
        return std.Io.Dir.openFileAbsolute(io, host_path, .{});
    }
    return std.Io.Dir.cwd().openFile(io, host_path, .{});
}

/// Absolute POSIX form of `host_path`, for a directory handed back to the
/// guest. `realpath` also resolves symlinks, and WASI has no `realpath` at all
/// (std returns `error.OperationUnsupported` for every path there), so a host
/// that cannot canonicalize falls back to the path as spelled and a relative
/// path stays relative. The returned bytes are owned by `allocator`.
pub fn absoluteHostPath(host_path: []const u8, allocator: std.mem.Allocator) ![:0]u8 {
    if (std.Io.Dir.cwd().realPathFileAlloc(runtime.io(), host_path, allocator)) |abs| return abs else |_| {}
    return allocator.dupeSentinel(u8, host_path, 0);
}

/// Check if a POSIX path is inside drive_c/ (`drive_c/` or `drive_c\`).
pub fn isInsideDriveC(path: []const u8) bool {
    if (path.len < drive_root_len) return false;
    return std.mem.eql(u8, path[0..7], "drive_c") and (path[7] == '/' or path[7] == '\\');
}

/// Convert a Win32 path to a POSIX path for local file operations.
///
/// `C:\Desktop\file.txt`  → `drive_c/Desktop/file.txt`
/// `Z:\home\user\foo`     → `/home/user/foo`
/// `\Desktop\file.txt`    → `drive_c/Desktop/file.txt` (root-relative → inside drive_c)
/// `Desktop\file.txt`     → `Desktop/file.txt` (relative is left for `toHostPath`)
///
/// Returns the number of bytes written to `out`.
pub fn win32ToPosix(win_path: []const u8, out: []u8) !usize {
    var src = win_path;

    // Strip UNC prefix `\\?\` or `\\.\`
    if (src.len >= 4 and src[0] == '\\' and src[1] == '\\' and (src[2] == '?' or src[2] == '.') and src[3] == '\\') {
        src = src[4..];
    }

    // Handle drive letter
    if (hasDriveLetter(src)) {
        const letter = std.ascii.toUpper(src[0]);
        src = std.mem.trimStart(u8, src[2..], "\\/");

        var pos: usize = 0;
        if (letter == 'Z') {
            // Z: drive = host filesystem root → /path
            pos = try appendBytes(out, pos, "/");
        } else {
            // C: (or any other) drive → drive_c/ prefix
            pos = try appendBytes(out, pos, DRIVE_ROOT);
        }
        pos = try appendConverted(out, pos, src, '\\', '/');
        return terminate(out, pos);
    }

    // No drive letter — check if root-relative or truly relative
    if (src.len > 0 and src[0] == '/') {
        // Forward-slash path: this is a POSIX host path (e.g. from LIB env var).
        // Pass it through unchanged — it's a real filesystem path.
        const pos = try appendBytes(out, 0, src);
        return terminate(out, pos);
    }

    if (src.len > 0 and src[0] == '\\') {
        // Backslash root-relative path: \project\game\... → drive_c/project/game/...
        // This is a Win32 convention for paths relative to the current drive root.
        src = std.mem.trimStart(u8, src, "\\");
        const pos = try appendBytes(out, 0, DRIVE_ROOT);
        const end = try appendConverted(out, pos, src, '\\', '/');
        return terminate(out, end);
    }

    // Truly relative path: game.ini, project/data/... → just convert slashes.
    // The caller (toHostPath) resolves these against the virtual CWD.
    const pos = try appendConverted(out, 0, src, '\\', '/');
    return terminate(out, pos);
}

/// Convert a POSIX path to a Win32 path.
///
/// `drive_c/Desktop/file.txt` → `C:\Desktop\file.txt`
/// `/home/user/foo`           → `Z:\home\user\foo`
/// `Desktop/file.txt`         → `C:\Desktop\file.txt`
///
/// Returns the number of bytes written to `out`.
pub fn posixToWin32(posix_path: []const u8, out: []u8) !usize {
    // Already has a drive letter? Just normalize slashes.
    if (hasDriveLetter(posix_path)) {
        const pos = try appendConverted(out, 0, posix_path, '/', '\\');
        return terminate(out, pos);
    }

    // Absolute POSIX path → Z:\...
    if (posix_path.len > 0 and posix_path[0] == '/') {
        var pos = try appendBytes(out, 0, "Z:\\");
        pos = try appendConverted(out, pos, posix_path[1..], '/', '\\');
        return terminate(out, pos);
    }

    // Relative path: strip drive_c/ prefix if present, prepend C:\
    var src = posix_path;
    if (isInsideDriveC(src)) {
        src = src[drive_root_len..];
    }
    var pos = try appendBytes(out, 0, "C:\\");
    pos = try appendConverted(out, pos, src, '/', '\\');
    return terminate(out, pos);
}

/// Append `bytes` to `out` starting at `pos`. Returns the new position,
/// or error.BufferTooSmall if `out` cannot hold all of `bytes`.
fn appendBytes(out: []u8, pos: usize, bytes: []const u8) !usize {
    if (pos + bytes.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos..][0..bytes.len], bytes);
    return pos + bytes.len;
}

/// Append `src` to `out` starting at `pos`, mapping each `from` separator
/// to `to`. Returns the new position, or error.BufferTooSmall.
fn appendConverted(out: []u8, pos: usize, src: []const u8, comptime from: u8, comptime to: u8) !usize {
    var end = pos;
    for (src) |c| {
        if (end >= out.len) return error.BufferTooSmall;
        out[end] = if (c == from) to else c;
        end += 1;
    }
    return end;
}

/// Write a NUL terminator at `out[pos]` and return `pos`.
/// Returns error.BufferTooSmall if the terminator does not fit.
fn terminate(out: []u8, pos: usize) !usize {
    if (pos < out.len) {
        out[pos] = 0;
        return pos;
    }
    return error.BufferTooSmall;
}

/// Check if a path has a drive letter prefix (e.g. `C:` or `z:`).
pub fn hasDriveLetter(path: []const u8) bool {
    return path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0]);
}

// Centralized Win32 → Host path resolution
//
// Every stub that handles a Win32 file path should call `toHostPath()`.
// It performs these steps in order:
//   1. Normalize \ → /
//   2. Strip ./ or .\ prefix ("same dir as me" on Windows)
//   3. Handle drive letters: Z:\path → /path, C:\path → drive_c/path
//   4. Pass absolute POSIX and drive_c/ paths through unchanged
//   5. Resolve relative paths against the virtual CWD
//
// Case-insensitive fallback is not done here. Callers that need it call
// `tryCaseInsensitiveResolve` on the result.
//
// The result is written to `out` and the length is returned.
// Returns 0 if the input is empty/null.

/// Component capacity of `normalizePath`'s in-place stack.
const MAX_PATH_COMPONENTS = 128;

/// Count the non-empty, '/'-separated components of a path.
fn countComponents(path: []const u8) usize {
    var count: usize = 0;
    var in_component = false;
    for (path) |c| {
        if (c == '/') {
            in_component = false;
        } else if (!in_component) {
            in_component = true;
            count += 1;
        }
    }
    return count;
}

/// Map a client-supplied virtual path (what the Web UI sends over the socket,
/// e.g. "Desktop/games") to a host path confined to drive_c/.
///
/// Unlike `toHostPath`, this rejects anything that could leave the sandbox:
/// absolute paths, drive letters, backslashes, NUL bytes, and `.`/`..`
/// components are refused outright rather than resolved. The result is written
/// to `out` (NUL-terminated) and its length returned, or 0 when the input is
/// unusable or does not fit.
pub fn virtualPathToDriveC(virtual_path: []const u8, out: []u8) usize {
    if (virtual_path.len == 0) return 0;
    if (std.mem.findScalar(u8, virtual_path, 0) != null) return 0;
    if (std.mem.findScalar(u8, virtual_path, '\\') != null) return 0;
    if (virtual_path[0] == '/') return 0;
    if (hasDriveLetter(virtual_path)) return 0;
    if (drive_root_len + virtual_path.len >= out.len) return 0;
    // normalizePath drops components past its stack capacity, which would
    // silently retarget the request at a different path. Refuse instead.
    if (countComponents(virtual_path) > MAX_PATH_COMPONENTS) return 0;

    var it = std.mem.splitScalar(u8, virtual_path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return 0;
    }

    @memcpy(out[0..drive_root_len], DRIVE_ROOT);
    @memcpy(out[drive_root_len..][0..virtual_path.len], virtual_path);
    const pos = drive_root_len + virtual_path.len;
    out[pos] = 0;
    return normalizePath(out, pos, drive_root_len);
}

/// Normalize a path in-place by resolving `.` and `..` components.
/// Prevents directory traversal attacks (e.g. `drive_c/game/../../etc/passwd`).
/// The `anchor` parameter specifies a prefix length that `..` cannot escape past
/// (e.g. length of "drive_c/" to keep paths inside the virtual drive).
fn normalizePath(buf: []u8, len: usize, anchor: usize) usize {
    // Split into components, resolve . and .., then rejoin.
    // We work in-place using a stack of component start offsets.
    var comp_starts: [MAX_PATH_COMPONENTS]usize = undefined;
    var comp_lens: [MAX_PATH_COMPONENTS]usize = undefined;
    var n_comps: usize = 0;

    var i: usize = anchor;
    while (i < len) {
        // Skip slashes
        while (i < len and buf[i] == '/') i += 1;
        if (i >= len) break;
        const start = i;
        while (i < len and buf[i] != '/') i += 1;
        const comp = buf[start..i];
        if (comp.len == 1 and comp[0] == '.') {
            // Skip "." component
            continue;
        } else if (comp.len == 2 and comp[0] == '.' and comp[1] == '.') {
            // Pop last component if we have one (but never go below anchor)
            if (n_comps > 0) n_comps -= 1;
        } else {
            // Past the component stack the tail would be silently
            // dropped, retargeting the caller at a different path.
            // Refuse, like virtualPathToDriveC does for the same cap.
            if (n_comps >= comp_starts.len) return 0;
            comp_starts[n_comps] = start;
            comp_lens[n_comps] = comp.len;
            n_comps += 1;
        }
    }

    // Rebuild the path: anchor prefix + normalized components
    var pos: usize = anchor;
    for (0..n_comps) |ci| {
        if (ci > 0 or (pos > 0 and buf[pos - 1] != '/')) {
            if (pos < buf.len) {
                buf[pos] = '/';
                pos += 1;
            }
        }
        const clen = comp_lens[ci];
        const src_start = comp_starts[ci];
        if (pos + clen <= buf.len) {
            // Copy component (may overlap, use manual copy)
            var j: usize = 0;
            while (j < clen) : (j += 1) {
                buf[pos + j] = buf[src_start + j];
            }
            pos += clen;
        }
    }
    if (pos < buf.len) buf[pos] = 0;
    return pos;
}

/// Convert any Win32 path to a host-usable POSIX path, resolving CWD and
/// case-insensitive filenames. This is the **single entry point** for path
/// resolution — all stubs should call this instead of assembling their own
/// mix of replaceScalar / win32ToPosix / stripDrive / resolvePath.
pub fn toHostPath(win_path: []const u8, out: []u8) usize {
    if (win_path.len == 0 or out.len < 2) return 0;

    // Step 1: Normalize into a scratch buffer (\ → /, strip ./ prefix)
    var scratch: [1024]u8 = undefined;
    if (win_path.len >= scratch.len) return 0;
    const initial_len = win_path.len;
    @memcpy(scratch[0..initial_len], win_path[0..initial_len]);
    std.mem.replaceScalar(u8, scratch[0..initial_len], '\\', '/');

    // Step 2: Strip "./" prefix (Win32 ".\foo" = "relative to my dir")
    var src = scratch[0..initial_len];
    if (src.len >= 2 and src[0] == '.' and src[1] == '/') {
        src = src[2..];
    }

    // Step 3: Handle drive letters
    if (src.len >= 2 and src[1] == ':' and std.ascii.isAlphabetic(src[0])) {
        const letter = std.ascii.toUpper(src[0]);
        var rest = src[2..];
        // Strip leading slashes after drive letter
        while (rest.len > 0 and rest[0] == '/') rest = rest[1..];

        if (letter == 'Z') {
            // Z: → host filesystem root
            if (1 + rest.len >= out.len) return 0;
            out[0] = '/';
            @memcpy(out[1 .. 1 + rest.len], rest);
            const total = 1 + rest.len;
            out[total] = 0;
            // Normalize but anchor at "/" so .. can't escape root
            return normalizePath(out, total, 1);
        } else {
            // C: (or other) → drive_c/
            if (drive_root_len + rest.len >= out.len) return 0;
            @memcpy(out[0..drive_root_len], DRIVE_ROOT);
            @memcpy(out[drive_root_len .. drive_root_len + rest.len], rest);
            const pos = drive_root_len + rest.len;
            out[pos] = 0;
            // Normalize with anchor at drive_c/ so .. can't escape sandbox
            return normalizePath(out, pos, drive_root_len);
        }
    }

    // Step 4: Absolute POSIX path — normalize, anchored at the host root
    // so `..` cannot escape above `/` (every other branch normalizes;
    // passing `.`/`..`/`//` through verbatim let a guest-supplied absolute
    // path escape the drive it names, e.g. `/drive_c/x/../../etc/passwd`
    // survived to host open() and resolved outside drive_c/).
    if (src.len > 0 and src[0] == '/') {
        if (src.len >= out.len) return 0;
        const abs_len = src.len;
        @memcpy(out[0..abs_len], src[0..abs_len]);
        out[abs_len] = 0;
        return normalizePath(out, abs_len, 1);
    }

    // Step 5: already inside drive_c/
    if (isInsideDriveC(src)) {
        if (src.len >= out.len) return 0;
        const dc_len = src.len;
        @memcpy(out[0..dc_len], src[0..dc_len]);
        out[dc_len] = 0;
        // Normalize with anchor at drive_c/ so .. can't escape sandbox
        return normalizePath(out, dc_len, drive_root_len);
    }

    // Step 6: Relative path — resolve against virtual CWD
    var cwd_posix: [1024]u8 = undefined;
    const cwd_end = copyCurrentDirectoryPosix(&cwd_posix);
    if (cwd_end > 0) {
        if (cwd_end + 1 + src.len < out.len) {
            @memcpy(out[0..cwd_end], cwd_posix[0..cwd_end]);
            out[cwd_end] = '/';
            @memcpy(out[cwd_end + 1 .. cwd_end + 1 + src.len], src[0..src.len]);
            const total = cwd_end + 1 + src.len;
            out[total] = 0;
            // Normalize: if CWD is inside drive_c, anchor there;
            // if absolute (starts with /), anchor at position 1 to preserve the root slash
            const anchor = if (isInsideDriveC(out[0..total]))
                drive_root_len
            else if (total > 0 and out[0] == '/')
                @as(usize, 1)
            else
                @as(usize, 0);
            return normalizePath(out, total, anchor);
        }
        return 0;
    }

    // Final fallback: just return the relative path with slashes fixed
    if (src.len >= out.len) return 0;
    const fb_len = src.len;
    @memcpy(out[0..fb_len], src[0..fb_len]);
    out[fb_len] = 0;
    return fb_len;
}

// Tests

const testing = @import("std").testing;

test "wasiPreopenSubPath: preopen must end on a component boundary" {
    try testing.expectEqualStrings(
        "file.txt",
        wasiPreopenSubPath("/tmp/file.txt", "/tmp").?,
    );
    // A preopen of "/home/user" does not own "/home/username/file.txt"; the
    // old prefix test read "name/file.txt" out of the wrong directory.
    try testing.expect(wasiPreopenSubPath("/home/username/file.txt", "/home/user") == null);
    try testing.expectEqualStrings(
        "file.txt",
        wasiPreopenSubPath("/home/user/file.txt", "/home/user").?,
    );
    try testing.expect(wasiPreopenSubPath("/tmp/file.txt", "/var") == null);
}

test "wasiPreopenSubPath: root preopen and the preopen itself" {
    try testing.expectEqualStrings("tmp/a.txt", wasiPreopenSubPath("/tmp/a.txt", "/").?);
    try testing.expectEqualStrings("a/b", wasiPreopenSubPath("/tmp/a/b", "/tmp/").?);
    try testing.expectEqualStrings(".", wasiPreopenSubPath("/tmp", "/tmp").?);
    try testing.expectEqualStrings(".", wasiPreopenSubPath("/", "/").?);
    try testing.expect(wasiPreopenSubPath("/tmp", "") == null);
}

test "posixToWin32: drive_c/ prefix → C:\\" {
    var buf: [256]u8 = undefined;
    const len = try posixToWin32("drive_c/Desktop/file.txt", &buf);
    try testing.expectEqualStrings("C:\\Desktop\\file.txt", buf[0..len]);
}

test "posixToWin32: absolute POSIX → Z:\\" {
    var buf: [256]u8 = undefined;
    const len = try posixToWin32("/home/user/foo", &buf);
    try testing.expectEqualStrings("Z:\\home\\user\\foo", buf[0..len]);
}

test "posixToWin32: relative path → C:\\" {
    var buf: [256]u8 = undefined;
    const len = try posixToWin32("Desktop/file.txt", &buf);
    try testing.expectEqualStrings("C:\\Desktop\\file.txt", buf[0..len]);
}

test "posixToWin32: already has drive letter" {
    var buf: [256]u8 = undefined;
    const len = try posixToWin32("D:/games/run.exe", &buf);
    try testing.expectEqualStrings("D:\\games\\run.exe", buf[0..len]);
}

test "posixToWin32: root path" {
    var buf: [256]u8 = undefined;
    const len = try posixToWin32("/", &buf);
    try testing.expectEqualStrings("Z:\\", buf[0..len]);
}

test "win32ToPosix: C:\\ → drive_c/" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("C:\\Desktop\\file.txt", &buf);
    try testing.expectEqualStrings("drive_c/Desktop/file.txt", buf[0..len]);
}

test "win32ToPosix: Z:\\ → /" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("Z:\\home\\user\\foo", &buf);
    try testing.expectEqualStrings("/home/user/foo", buf[0..len]);
}

test "win32ToPosix: lowercase drive letter" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("c:\\test.txt", &buf);
    try testing.expectEqualStrings("drive_c/test.txt", buf[0..len]);
}

test "win32ToPosix: UNC prefix stripped" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("\\\\?\\C:\\Windows\\System32", &buf);
    try testing.expectEqualStrings("drive_c/Windows/System32", buf[0..len]);
}

test "win32ToPosix: backslash-rooted path → drive_c/" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("\\project\\game", &buf);
    try testing.expectEqualStrings("drive_c/project/game", buf[0..len]);
}

test "win32ToPosix: POSIX path passed through" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("/usr/lib/foo.so", &buf);
    try testing.expectEqualStrings("/usr/lib/foo.so", buf[0..len]);
}

test "win32ToPosix: relative path" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("game.ini", &buf);
    try testing.expectEqualStrings("game.ini", buf[0..len]);
}

test "hasDriveLetter: positive cases" {
    try testing.expect(hasDriveLetter("C:\\"));
    try testing.expect(hasDriveLetter("D:file"));
    try testing.expect(hasDriveLetter("z:\\path"));
}

test "hasDriveLetter: negative cases" {
    try testing.expect(!hasDriveLetter(""));
    try testing.expect(!hasDriveLetter("C"));
    try testing.expect(!hasDriveLetter("/path"));
    try testing.expect(!hasDriveLetter("1:bad"));
}

test "isInsideDriveC: positive" {
    try testing.expect(isInsideDriveC("drive_c/file.txt"));
    try testing.expect(isInsideDriveC("drive_c\\file.txt"));
}

test "isInsideDriveC: negative" {
    try testing.expect(!isInsideDriveC("drive_d/file.txt"));
    try testing.expect(!isInsideDriveC("/home/user"));
    try testing.expect(!isInsideDriveC(""));
    try testing.expect(!isInsideDriveC("drive_c")); // no trailing separator
}

test "win32ToPosix and posixToWin32 roundtrip" {
    // C:\ path roundtrip
    var buf1: [256]u8 = undefined;
    var buf2: [256]u8 = undefined;
    const posix_len = try win32ToPosix("C:\\Program Files\\app.exe", &buf1);
    const win_len = try posixToWin32(buf1[0..posix_len], &buf2);
    try testing.expectEqualStrings("C:\\Program Files\\app.exe", buf2[0..win_len]);
}

test "win32ToPosix: Z:\\ root only" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("Z:\\", &buf);
    try testing.expectEqualStrings("/", buf[0..len]);
}

test "win32ToPosix: drive_c/ already present in relative" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("drive_c/test/file.txt", &buf);
    try testing.expectEqualStrings("drive_c/test/file.txt", buf[0..len]);
}

test "normalizePath: removes .. components" {
    var buf: [256]u8 = undefined;
    const input = "drive_c/game/../../etc/passwd";
    @memcpy(buf[0..input.len], input);
    const len = normalizePath(&buf, input.len, drive_root_len);
    try testing.expectEqualStrings("drive_c/etc/passwd", buf[0..len]);
}

test "normalizePath: .. cannot escape anchor" {
    var buf: [256]u8 = undefined;
    const input = "drive_c/../../../../etc/passwd";
    @memcpy(buf[0..input.len], input);
    const len = normalizePath(&buf, input.len, drive_root_len);
    try testing.expectEqualStrings("drive_c/etc/passwd", buf[0..len]);
}

test "normalizePath: removes . components" {
    var buf: [256]u8 = undefined;
    const input = "drive_c/./game/./file.txt";
    @memcpy(buf[0..input.len], input);
    const len = normalizePath(&buf, input.len, drive_root_len);
    try testing.expectEqualStrings("drive_c/game/file.txt", buf[0..len]);
}

test "toHostPath: C: drive traversal is blocked" {
    var buf: [256]u8 = undefined;
    const len = toHostPath("C:\\game\\..\\..\\..\\..\\etc\\passwd", &buf);
    // ".." cannot escape the sandbox: game/ is popped and the surplus
    // components are dropped once the drive root is reached.
    try testing.expectEqualStrings("drive_c/etc/passwd", buf[0..len]);
}

test "toHostPath: absolute POSIX traversal is anchored at the root" {
    // The absolute branch used to pass `.`/`..`/`//` through verbatim, so
    // `/drive_c/x/../../etc/passwd` reached host open() unresolved. It now
    // normalizes like every other branch, anchored at `/`.
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "/drive_c/x/../../etc/passwd", .expected = "/etc/passwd" },
        .{ .input = "/a/b/../../c", .expected = "/c" },
        .{ .input = "/../etc/passwd", .expected = "/etc/passwd" },
        .{ .input = "/./a/./b", .expected = "/a/b" },
        .{ .input = "//double//slash", .expected = "/double/slash" },
        .{ .input = "/plain/path.txt", .expected = "/plain/path.txt" },
    };
    var buf: [256]u8 = undefined;
    for (cases) |case| {
        const len = toHostPath(case.input, &buf);
        try testing.expectEqualStrings(case.expected, buf[0..len]);
        try testing.expectEqual(@as(u8, 0), buf[len]);
    }
}

test "win32ToPosix: empty string" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("", &buf);
    try testing.expectEqual(@as(usize, 0), len);
}

test "posixToWin32: empty string becomes C:\\" {
    var buf: [256]u8 = undefined;
    const len = try posixToWin32("", &buf);
    // Empty relative path gets C:\ prefix (relative path handling)
    try testing.expectEqualStrings("C:\\", buf[0..len]);
}

test "toHostPath: empty string returns 0" {
    var buf: [256]u8 = undefined;
    const len = toHostPath("", &buf);
    try testing.expectEqual(@as(usize, 0), len);
}

test "toHostPath: insufficient capacity never returns a partial path" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "C:\\file.txt", .expected = "drive_c/file.txt" },
        .{ .input = "C:\\", .expected = "drive_c/" },
        .{ .input = "Z:\\file.txt", .expected = "/file.txt" },
        .{ .input = "/file.txt", .expected = "/file.txt" },
        .{ .input = "drive_c/file.txt", .expected = "drive_c/file.txt" },
        .{ .input = "file.txt", .expected = "file.txt" },
    };
    var buf: [64]u8 = undefined;
    for (cases) |case| {
        for (0..case.expected.len + 1) |capacity| {
            try testing.expectEqual(@as(usize, 0), toHostPath(case.input, buf[0..capacity]));
        }
        const len = toHostPath(case.input, buf[0 .. case.expected.len + 1]);
        try testing.expectEqualStrings(case.expected, buf[0..len]);
        try testing.expectEqual(@as(u8, 0), buf[len]);
    }
}

test "toHostPath: oversized input is rejected before truncation" {
    const input = @as([1024]u8, @splat('a'));
    var buf: [2048]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), toHostPath(&input, &buf));
}

test "toHostPath: insufficient capacity does not discard virtual CWD" {
    const saved_directory = current_directory;
    const saved_len = current_directory_len;
    defer {
        current_directory = saved_directory;
        current_directory_len = saved_len;
    }
    const cwd = "C:\\game";
    @memcpy(current_directory[0..cwd.len], cwd);
    current_directory_len = cwd.len;
    var buf: [64]u8 = undefined;
    const expected = "drive_c/game/file.txt";
    for (0..expected.len + 1) |capacity| {
        try testing.expectEqual(@as(usize, 0), toHostPath("file.txt", buf[0..capacity]));
    }
    const len = toHostPath("file.txt", buf[0 .. expected.len + 1]);
    try testing.expectEqualStrings(expected, buf[0..len]);
    try testing.expectEqual(@as(u8, 0), buf[len]);
}

test "virtualPathToDriveC: maps inside the sandbox" {
    var buf: [256]u8 = undefined;
    const len = virtualPathToDriveC("Desktop/games", &buf);
    try testing.expectEqualStrings("drive_c/Desktop/games", buf[0..len]);
    try testing.expectEqual(@as(u8, 0), buf[len]);
}

test "virtualPathToDriveC: rejects dot components" {
    var buf: [256]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), virtualPathToDriveC("Desktop/../Windows", &buf));
    try testing.expectEqual(@as(usize, 0), virtualPathToDriveC(".", &buf));
}

test "virtualPathToDriveC: refuses inputs that escape the sandbox" {
    const rejected = [_][]const u8{
        "/etc",
        "//etc/passwd",
        "C:\\Windows",
        "c:/Windows",
        ".",
        "..",
        "./Desktop",
        "Desktop/./games",
        "Desktop/../Windows",
        "Desktop/../../etc",
        "Desktop\\..\\..\\etc",
        "Desktop/\x00/etc",
        "",
    };
    var buf: [256]u8 = undefined;
    for (rejected) |path| {
        try testing.expectEqual(@as(usize, 0), virtualPathToDriveC(path, &buf));
    }
}

test "virtualPathToDriveC: rejects input that does not fit" {
    const input = @as([512]u8, @splat('a'));
    var buf: [64]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), virtualPathToDriveC(&input, &buf));
}

test "virtualPathToDriveC: rejects deeper paths than normalizePath can hold" {
    var deep_buf: [4096]u8 = undefined;
    const deep = @as([400]u8, @bitCast(@as([200][2]u8, @splat(.{ 97, 47 })))) ++ "file.txt";
    var buf: [4096]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), virtualPathToDriveC(deep, &buf));
    // 128 components is still accepted and keeps its full depth.
    const ok_deep = @as([254]u8, @bitCast(@as([127][2]u8, @splat(.{ 97, 47 })))) ++ "file.txt";
    const len = virtualPathToDriveC(ok_deep, &deep_buf);
    try testing.expect(std.mem.endsWith(u8, deep_buf[0..len], "a/file.txt"));
}

test "toHostPath: dot-backslash prefix stripped" {
    var buf: [256]u8 = undefined;
    const len = toHostPath(".\\file.txt", &buf);
    const result = buf[0..len];
    try testing.expectEqualStrings("file.txt", result);
}

test "toHostPath: Z: drive resolves to root" {
    var buf: [256]u8 = undefined;
    const len = toHostPath("Z:\\usr\\lib", &buf);
    try testing.expectEqualStrings("/usr/lib", buf[0..len]);
}

test "toHostPath: Z: drive traversal cannot escape root" {
    var buf: [256]u8 = undefined;
    const len = toHostPath("Z:\\..\\..\\..\\etc\\passwd", &buf);
    try testing.expectEqualStrings("/etc/passwd", buf[0..len]);
}

test "normalizePath: only dots" {
    var buf: [256]u8 = undefined;
    const input = "drive_c/./././.";
    @memcpy(buf[0..input.len], input);
    const len = normalizePath(&buf, input.len, drive_root_len);
    try testing.expectEqualStrings("drive_c/", buf[0..len]);
}

test "win32ToPosix: multiple trailing backslashes after drive" {
    var buf: [256]u8 = undefined;
    const len = try win32ToPosix("C:\\\\\\file.txt", &buf);
    try testing.expectEqualStrings("drive_c/file.txt", buf[0..len]);
}

test "hasDriveLetter: exactly two chars" {
    try testing.expect(hasDriveLetter("C:"));
    try testing.expect(!hasDriveLetter("C"));
    try testing.expect(!hasDriveLetter(":C"));
}

test "tryCaseInsensitiveResolve matches on-disk filename casing" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = runtime.io();
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "ReadMe.TXT", .data = "x" });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const abs_dir = dir_buf[0..dir_len];

    var buf: [1024]u8 = undefined;

    // Wrong-case query resolves to the on-disk spelling.
    var query_buf: [1024]u8 = undefined;
    const wrong_case = try std.mem.print(&query_buf, "{s}/readme.txt", .{abs_dir});
    const resolved = tryCaseInsensitiveResolve(wrong_case, &buf) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, resolved, "/ReadMe.TXT"));

    // Exact-case queries still resolve.
    const exact = try std.mem.print(&query_buf, "{s}/ReadMe.TXT", .{abs_dir});
    try testing.expect(tryCaseInsensitiveResolve(exact, &buf) != null);

    // Missing files return null instead of fabricating a path.
    const missing = try std.mem.print(&query_buf, "{s}/no_such_file.bin", .{abs_dir});
    try testing.expect(tryCaseInsensitiveResolve(missing, &buf) == null);
}

/// Case-insensitive filename match, as Win32 names files. Folding is per
/// code point, so "CAFÉ.TXT" finds "café.txt"; a name that is not valid UTF-8
/// falls back to the byte comparison, since the filesystem accepts arbitrary
/// bytes and a mangled name still has to resolve.
const filenameEqlIgnoreCase = text_utils.eqlIgnoreCaseName;

/// Scan open directory `fd` with raw getdents64, calling `matches(context, name)`
/// per entry. std.Io.Dir iteration goes through Io.Threaded (TLS), which faults
/// inside the compat-mode SIGSEGV dispatch handler (FS points at the guest TEB),
/// so one-shot CI scans must not use it. A zero or overrunning reclen is malformed
/// data: stop rather than spin or read past the bytes getdents64 returned.
/// `matches` returns the filled slice on accept, null to keep scanning, or
/// `error.Stop` to abort with null (e.g. a match that does not fit the buffer).
pub fn scanDirFdCi(fd: i32, context: anytype, comptime matches: fn (@TypeOf(context), []const u8) error{Stop}!?[]const u8) ?[]const u8 {
    const linux = std.os.linux;
    var ent_buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n_rc = linux.getdents64(@intCast(fd), &ent_buf, ent_buf.len);
        const n: isize = @bitCast(n_rc);
        if (n <= 0) break;
        var pos: usize = 0;
        const byte_count: usize = @intCast(n);
        while (pos + @sizeOf(linux.dirent64) <= byte_count) {
            const d = @as(*align(1) linux.dirent64, @ptrCast(ent_buf[pos..].ptr));
            if (d.reclen == 0 or d.reclen < @offsetOf(linux.dirent64, "name") or pos + d.reclen > byte_count) break;
            const rec_end = pos + d.reclen;
            const name = std.mem.sliceTo(ent_buf[pos + @offsetOf(linux.dirent64, "name") .. rec_end], 0);
            pos = rec_end;
            const maybe = matches(context, name) catch return null;
            if (maybe) |result| return result;
        }
    }
    return null;
}

test "tryCaseInsensitiveResolve matches non-ASCII filename casing" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = runtime.io();
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "Café.TXT", .data = "x" });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const abs_dir = dir_buf[0..dir_len];

    var buf: [1024]u8 = undefined;
    var query_buf: [1024]u8 = undefined;
    const wrong_case = try std.mem.print(&query_buf, "{s}/café.txt", .{abs_dir});
    const resolved = tryCaseInsensitiveResolve(wrong_case, &buf) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, resolved, "/Café.TXT"));
}

/// Case-insensitive path resolution: find the file under a different case,
/// scanning each parent directory upward. Linux has a dedicated path
/// (tryCaseInsensitiveResolveLinux) that resolves each directory component
/// and rejects a filename longer than NAME_MAX; other targets take the
/// portable walk below.
pub fn tryCaseInsensitiveResolve(path: []const u8, buf: []u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .linux) return tryCaseInsensitiveResolveLinux(path, buf);
    if (path.len > buf.len) return null;

    var last_slash: usize = 0;
    var found_slash = false;
    for (0..path.len) |i| {
        if (path[i] == '/') {
            last_slash = i;
            found_slash = true;
        }
    }

    const filename = if (found_slash) path[last_slash + 1 ..] else path;
    if (filename.len == 0) return null;

    var resolved_dir: [1024]u8 = undefined;
    var resolved_dir_len: usize = 0;

    const dir: std.Io.Dir = open_dir: {
        if (found_slash) {
            const dir_path = path[0..last_slash];
            if (dir_path.len == 0 or (dir_path.len == 1 and dir_path[0] == '/')) {
                resolved_dir[0] = '/';
                resolved_dir_len = 1;
                if (comptime !is_wasi) {
                    break :open_dir std.Io.Dir.openDirAbsolute(runtime.io(), "/", .{ .iterate = true }) catch return null;
                } else {
                    if (resolveWasiPath("/")) |resolved| {
                        break :open_dir resolved.dir.openDir(runtime.io(), resolved.rel_path, .{ .iterate = true }) catch return null;
                    }
                    return null;
                }
            }
            if (std.fs.path.isAbsolute(dir_path)) {
                if (comptime !is_wasi) {
                    if (std.Io.Dir.openDirAbsolute(runtime.io(), dir_path, .{ .iterate = true })) |d| {
                        @memcpy(resolved_dir[0..dir_path.len], dir_path);
                        resolved_dir_len = dir_path.len;
                        break :open_dir d;
                    } else |_| {}
                } else {
                    if (resolveWasiPath(dir_path)) |resolved| {
                        if (resolved.dir.openDir(runtime.io(), resolved.rel_path, .{ .iterate = true })) |d| {
                            @memcpy(resolved_dir[0..dir_path.len], dir_path);
                            resolved_dir_len = dir_path.len;
                            break :open_dir d;
                        } else |_| {}
                    }
                }
            } else {
                if (std.Io.Dir.cwd().openDir(runtime.io(), dir_path, .{ .iterate = true })) |d| {
                    @memcpy(resolved_dir[0..dir_path.len], dir_path);
                    resolved_dir_len = dir_path.len;
                    break :open_dir d;
                } else |_| {}
            }
            // Recurse on parent directory
            var dir_buf: [1024]u8 = undefined;
            const resolved = tryCaseInsensitiveResolve(dir_path, &dir_buf) orelse return null;
            @memcpy(resolved_dir[0..resolved.len], resolved);
            resolved_dir_len = resolved.len;
            if (std.fs.path.isAbsolute(resolved)) {
                if (comptime !is_wasi) {
                    break :open_dir std.Io.Dir.openDirAbsolute(runtime.io(), resolved, .{ .iterate = true }) catch return null;
                } else {
                    if (resolveWasiPath(resolved)) |r| {
                        break :open_dir r.dir.openDir(runtime.io(), r.rel_path, .{ .iterate = true }) catch return null;
                    }
                    return null;
                }
            } else {
                break :open_dir std.Io.Dir.cwd().openDir(runtime.io(), resolved, .{ .iterate = true }) catch return null;
            }
        } else {
            break :open_dir std.Io.Dir.cwd().openDir(runtime.io(), ".", .{ .iterate = true }) catch return null;
        }
    };
    defer @constCast(&dir).close(runtime.io());

    var iter = dir.iterate();
    while (iter.next(runtime.io()) catch |iter_err| blk: {
        // Not EOF: a failed read must not read as "name not found".
        log.warn("Case-insensitive resolve of '{s}' in '{s}': directory iteration failed: {}", .{ filename, resolved_dir[0..resolved_dir_len], iter_err });
        break :blk @as(?std.Io.Dir.Entry, null);
    }) |entry| {
        // No byte-length pre-check: an NFC name and its NFD spelling differ
        // in byte length, and filenameEqlIgnoreCase already handles it.
        if (filenameEqlIgnoreCase(entry.name, filename)) {
            if (found_slash) {
                const total = resolved_dir_len + 1 + entry.name.len;
                if (total > buf.len) return null;
                @memcpy(buf[0..resolved_dir_len], resolved_dir[0..resolved_dir_len]);
                buf[resolved_dir_len] = '/';
                @memcpy(buf[resolved_dir_len + 1 .. total], entry.name);
                return buf[0..total];
            } else {
                @memcpy(buf[0..entry.name.len], entry.name);
                return buf[0..entry.name.len];
            }
        }
    }
    return null;
}

/// Linux native version of `tryCaseInsensitiveResolve` using only raw
/// syscalls (open + getdents64). std.Io.Dir iteration goes through
/// Io.Threaded (TLS), which faults when invoked from a stub running inside
/// the compat-mode SIGSEGV dispatch handler (FS points at the guest TEB).
fn tryCaseInsensitiveResolveLinux(path: []const u8, buf: []u8) ?[]const u8 {
    const linux = std.os.linux;
    var candidate: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len == 0 or path.len >= candidate.len or path.len > buf.len or path[path.len - 1] == '/') return null;
    @memcpy(candidate[0..path.len], path);
    candidate[path.len] = 0;
    if (linux.faccessat(linux.AT.FDCWD, @ptrCast(&candidate), 0, 0) == 0) {
        @memcpy(buf[0..path.len], path);
        return buf[0..path.len];
    }

    // Walk iteratively: long guest paths must not consume one stack frame per component.
    var len: usize = 0;
    if (path[0] == '/') {
        buf[0] = '/';
        len = 1;
    }
    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |component| {
        @memcpy(candidate[0..len], buf[0..len]);
        if (len > 0 and candidate[len - 1] != '/') {
            if (len >= candidate.len) return null;
            candidate[len] = '/';
            len += 1;
        }
        const end = len + component.len;
        if (end >= candidate.len or end > buf.len) return null;
        @memcpy(candidate[len..end], component);
        candidate[end] = 0;
        if (linux.faccessat(linux.AT.FDCWD, @ptrCast(&candidate), 0, 0) == 0) {
            @memcpy(buf[0..end], candidate[0..end]);
            len = end;
        } else {
            const resolved = resolveCaseInsensitiveComponentLinux(candidate[0..end], buf) orelse return null;
            len = resolved.len;
        }
    }
    return buf[0..len];
}

fn resolveCaseInsensitiveComponentLinux(path: []const u8, buf: []u8) ?[]const u8 {
    const linux = std.os.linux;

    var last_slash: usize = 0;
    var found_slash = false;
    for (0..path.len) |i| {
        if (path[i] == '/') {
            last_slash = i;
            found_slash = true;
        }
    }
    const filename = if (found_slash) path[last_slash + 1 ..] else path;
    if (filename.len == 0 or filename.len > 255) return null;

    // Build the directory path (NUL-terminated).
    var dir_buf: [std.posix.PATH_MAX]u8 = undefined;
    var dir_len: usize = 0;
    if (found_slash) {
        const dir_path = path[0..last_slash];
        if (dir_path.len == 0 or (dir_path.len == 1 and dir_path[0] == '/')) {
            dir_buf[0] = '/';
            dir_len = 1;
        } else {
            if (dir_path.len >= dir_buf.len) return null;
            @memcpy(dir_buf[0..dir_path.len], dir_path);
            dir_len = dir_path.len;
        }
    } else {
        dir_buf[0] = '.';
        dir_len = 1;
    }
    dir_buf[dir_len] = 0;

    const oflags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const open_rc = linux.open(@ptrCast(&dir_buf), oflags, 0);
    const fd: isize = @bitCast(open_rc);
    if (fd < 0) return null;

    defer _ = linux.close(@intCast(fd));

    // Copy straight into `buf`: the on-disk name keeps its own byte length
    // (an NFD query and the NFC name on disk differ in length), and an
    // intermediate fixed-size name buffer would overflow on a fold-equal
    // name longer than it.
    const Matcher = struct {
        found_slash: bool,
        dir_len: usize,
        dir_buf: []const u8,
        filename: []const u8,
        buf: []u8,
        fn matches(self: @This(), name: []const u8) error{Stop}!?[]const u8 {
            if (!filenameEqlIgnoreCase(name, self.filename)) return null;
            if (self.found_slash) {
                const total = self.dir_len + 1 + name.len;
                if (total > self.buf.len) return error.Stop;
                @memcpy(self.buf[0..self.dir_len], self.dir_buf[0..self.dir_len]);
                self.buf[self.dir_len] = '/';
                @memcpy(self.buf[self.dir_len + 1 .. total], name);
                return self.buf[0..total];
            }
            if (name.len > self.buf.len) return error.Stop;
            @memcpy(self.buf[0..name.len], name);
            return self.buf[0..name.len];
        }
    };
    const matcher = Matcher{ .found_slash = found_slash, .dir_len = dir_len, .dir_buf = dir_buf[0..dir_len], .filename = filename, .buf = buf };
    return scanDirFdCi(@intCast(fd), matcher, Matcher.matches);
}

test "case-insensitive resolution includes parent directories" {
    if (comptime @import("platform.zig").case_insensitive_fs) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = runtime.io();
    try tmp.dir.createDirPath(io, "Data/Nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "Data/Nested/A_Geb.dat", .data = "asset" });
    var absolute: [1024]u8 = undefined;
    const length = try tmp.dir.realPath(io, &absolute);
    var query: [1024]u8 = undefined;
    const path = try std.mem.print(&query, "{s}/data/nested/a_GEB.DAT", .{absolute[0..length]});
    var output: [1024]u8 = undefined;
    const resolved = tryCaseInsensitiveResolve(path, &output) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, resolved, "/Data/Nested/A_Geb.dat"));
    var short: [4]u8 = undefined;
    try testing.expect(tryCaseInsensitiveResolve(path, &short) == null);
}

test "foldFilenameInPlace folds the final component per code point" {
    var buf: [32]u8 = undefined;
    const path = "drive_c/CAF\u{00C9}.TXT";
    @memcpy(buf[0..path.len], path);
    const len = foldFilenameInPlace(&buf, path.len);
    try testing.expectEqualStrings("drive_c/cafe\u{0301}.txt", buf[0..len]);
    // Shrinking folds (capital sharp s) return the shorter length.
    const sharp = "X/\u{1E9E}.TXT";
    @memcpy(buf[0..sharp.len], sharp);
    const slen = foldFilenameInPlace(&buf, sharp.len);
    try testing.expectEqualStrings("X/\u{00DF}.txt", buf[0..slen]);
}

test "setCurrentDirectory truncates on a code point boundary" {
    // Restore the caller's directory, not a hardcoded one: an earlier test
    // may have left a tmpdir cwd that a later test resolves against.
    const saved_dir = current_directory;
    const saved_len = current_directory_len;
    defer {
        current_directory = saved_dir;
        current_directory_len = saved_len;
    }
    // Fill the store so the cut lands inside a two-byte character: the
    // stored prefix must stay valid UTF-8 and end before that character.
    var long: [current_directory.len + 8]u8 = undefined;
    @memset(long[0..], 'a');
    // A two-byte character straddling the len-1 cut: lead byte at len-2.
    long[current_directory.len - 2] = 0xC3;
    long[current_directory.len - 1] = 0xA9;
    long[current_directory.len] = 'b';
    setCurrentDirectory(&long);
    var out: [current_directory.len]u8 = undefined;
    const n = copyCurrentDirectory(&out);
    _ = try std.unicode.Utf8View.init(out[0..n]);
    try testing.expect(n < current_directory.len - 1);
    try testing.expectEqual(@as(u8, 'a'), out[n - 1]);
}

test "tryCaseInsensitiveResolve matches NFD query to NFC filename" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = runtime.io();
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "caf\u{00E9}.txt", .data = "x" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const abs_dir = dir_buf[0..dir_len];
    var buf: [1024]u8 = undefined;
    var query_buf: [1024]u8 = undefined;
    const query = try std.mem.print(&query_buf, "{s}/cafe\u{0301}.txt", .{abs_dir});
    const resolved = tryCaseInsensitiveResolve(query, &buf) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, resolved, "/caf\u{00E9}.txt"));
}

test "toHostPath: deeper than the component stack is refused, not truncated" {
    const saved_dir = current_directory;
    const saved_len = current_directory_len;
    defer {
        current_directory = saved_dir;
        current_directory_len = saved_len;
    }
    setCurrentDirectory("C:\\game");
    var buf: [4096]u8 = undefined;
    var deep: [512]u8 = undefined;
    var pos: usize = 0;
    for (0..140) |_| {
        deep[pos] = 'a';
        deep[pos + 1] = '/';
        pos += 2;
    }
    const tail = "file.txt";
    @memcpy(deep[pos..][0..tail.len], tail);
    pos += tail.len;
    const len = toHostPath(deep[0..pos], &buf);
    try std.testing.expectEqual(@as(usize, 0), len);
}

test "toHostPath: cached POSIX cwd stays coherent with direct current_directory mutations" {
    const saved_dir = current_directory;
    const saved_len = current_directory_len;
    defer {
        current_directory = saved_dir;
        current_directory_len = saved_len;
    }
    var buf: [1024]u8 = undefined;

    setCurrentDirectory("C:\\game");
    const n1 = toHostPath("foo.txt", &buf);
    try testing.expectEqualStrings("drive_c/game/foo.txt", buf[0..n1]);

    // Clearing current_directory_len directly must not serve stale cached cwd.
    current_directory_len = 0;
    const n2 = toHostPath("foo.txt", &buf);
    try testing.expectEqualStrings("foo.txt", buf[0..n2]);

    // Mutating current_directory directly must refresh the cached POSIX path.
    const other = "C:\\other";
    @memcpy(current_directory[0..other.len], other);
    current_directory[other.len] = 0;
    current_directory_len = other.len;
    const n3 = toHostPath("foo.txt", &buf);
    try testing.expectEqualStrings("drive_c/other/foo.txt", buf[0..n3]);
}
