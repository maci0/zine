//! Module registry and search path management.
//!
//! This module implements the `Registry` struct, which tracks loaded modules
//! and handles case-insensitive DLL lookups across configurable search paths.

const std = @import("std");
const runtime = @import("../runtime.zig");
const pe = @import("../pe.zig");
const Module = @import("module.zig").Module;
const ExportRef = @import("module.zig").ExportRef;
const builtin = @import("builtin");
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const path_utils = @import("../path_utils.zig");
const text_utils = @import("../text_utils.zig");
const nullTermBuf = @import("../win32/posix_fs.zig").nullTermBuf;
const is_wasi = builtin.target.os.tag == .wasi;

/// Size of the fold-key scratch for a name: `name.len * 3 + 1`, refusing a
/// length whose triple would wrap `usize` (a 32-bit host wraps near 1.4 GiB;
/// a guest-supplied DLL name that long would otherwise allocate a tiny buffer
/// whose bounded fold truncates onto another module's key).
fn foldKeyBufLen(name: []const u8) ?usize {
    const scaled = std.math.mul(usize, name.len, 3) catch return null;
    return std.math.add(usize, scaled, 1) catch return null;
}

/// Folded key for `name` in the caller's scratch when it fits, else a heap
/// buffer the caller frees. Import resolution folds a DLL name per import
/// descriptor, so the common short name must not allocate for the scratch.
fn foldKeyScratch(allocator: std.mem.Allocator, name: []const u8, stack_buf: []u8) (error{ NameTooLong, OutOfMemory })!struct { key: []const u8, heap: ?[]u8 } {
    const need = foldKeyBufLen(name) orelse return error.NameTooLong;
    if (need <= stack_buf.len) {
        return .{ .key = text_utils.foldKeyUtf8(name, stack_buf[0..need]), .heap = null };
    }
    const heap = try allocator.alloc(u8, need);
    return .{ .key = text_utils.foldKeyUtf8(name, heap), .heap = heap };
}

/// Check if a file exists by trying to open it. Works on WASI (unlike Dir.access).
fn fileExists(path: []const u8) bool {
    if (comptime builtin.target.os.tag == .linux) {
        // Raw faccessat: std.Io.Dir.openFile touches TLS, which faults when
        // called from a stub inside the compat-mode SIGSEGV dispatch handler.
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const path_nt = nullTermBuf(path, &buf) orelse return false;
        const rc = std.os.linux.faccessat(std.os.linux.AT.FDCWD, path_nt, 0, 0); // F_OK
        return @as(isize, @bitCast(rc)) == 0;
    }
    // On WASI, absolute paths must be resolved through preopened dirs
    if (comptime is_wasi) {
        if (std.fs.path.isAbsolute(path)) {
            if (path_utils.resolveWasiPath(path)) |resolved| {
                // Don't close resolved.dir: it's a borrowed preopened fd
                const file = resolved.dir.openFile(runtime.io(), resolved.rel_path, .{}) catch return false;
                file.close(runtime.io());
                return true;
            }
            return false;
        }
        // Relative paths normally go through the WASI cwd (fd 3), but hosts
        // may not place the cwd first (zine-host puts "/" at fd 3). Try the
        // path against every preopened dir so it works regardless of order.
        const Opener = struct {
            path: []const u8,
            pub fn tryDir(self: @This(), dir: std.Io.Dir) ?std.Io.File {
                return dir.openFile(runtime.io(), self.path, .{}) catch null;
            }
        };
        if (path_utils.tryWasiPreopens(std.Io.File, Opener{ .path = path })) |f| {
            f.close(runtime.io());
            return true;
        }
    }
    const file = std.Io.Dir.cwd().openFile(runtime.io(), path, .{}) catch return false;
    file.close(runtime.io());
    return true;
}

/// Whether `a` and `b` name the same file. Guest paths reach the registry in
/// several spellings of one file (`\` for `/`, a relative or absolute root, a
/// different case), so device and inode are compared where the host reports
/// them, and normalized path text otherwise.
fn sameFile(a: []const u8, b: []const u8) bool {
    if (@import("../platform.zig").fileId(a)) |ida| {
        if (@import("../platform.zig").fileId(b)) |idb| return std.meta.eql(ida, idb);
    }
    return pathsEqualCi(a, b);
}

/// Path text comparison after separator normalization, case-insensitive to
/// match the guest's case-insensitive view of the file system. Case folding
/// is per code point, so a path differing only in the case of a non-ASCII
/// letter names the same file.
fn pathsEqualCi(a: []const u8, b: []const u8) bool {
    if (a.len > std.fs.max_path_bytes or b.len > std.fs.max_path_bytes) return false;
    var norm_a: [std.fs.max_path_bytes]u8 = undefined;
    var norm_b: [std.fs.max_path_bytes]u8 = undefined;
    for (a, 0..) |c, i| norm_a[i] = if (c == '\\') '/' else c;
    for (b, 0..) |c, i| norm_b[i] = if (c == '\\') '/' else c;
    // No byte-length gate: eqlIgnoreCaseName decomposes, so an NFC path and
    // its NFD twin (different byte lengths) still name the same file.
    return text_utils.eqlIgnoreCaseName(norm_a[0..a.len], norm_b[0..b.len]);
}

/// Case-insensitive filename match against `base`, `base.exe`, or `base.dll`
/// (Windows module-search semantics).
fn nameMatchesModuleCi(name: []const u8, base: []const u8) bool {
    // The suffixes are ASCII, so each splits at a byte offset; the stems may
    // differ in length (an NFD spelling is longer than its NFC twin).
    for ([_][]const u8{ "", ".exe", ".dll" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(name, suffix) and
            text_utils.eqlIgnoreCaseName(name[0 .. name.len - suffix.len], base)) return true;
    }
    return false;
}

fn openDirLinux(dir_path: []const u8) error{ Absent, Unreadable }!i32 {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path = nullTermBuf(dir_path, &buf) orelse return error.Unreadable;
    const rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    return switch (std.os.linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NOENT, .NOTDIR => error.Absent,
        else => error.Unreadable,
    };
}

/// Whether two names can be the same under the folded comparison, from their
/// first bytes alone. An ASCII byte folds to its lowercase and never reorders,
/// so two that differ decide it; a non-ASCII byte decides nothing.
fn sameFirstLetter(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0 or a[0] >= 0x80 or b[0] >= 0x80) return true;
    return std.ascii.toLower(a[0]) == std.ascii.toLower(b[0]);
}

/// Raw getdents64 scan of `dir_path` for an entry matching `base` via
/// `matches`. Returns a "dir/EntryName" path in `out`, or null.
fn scanDirEntriesCi(dir_path: []const u8, base: []const u8, out: []u8, comptime matchesFn: fn ([]const u8, []const u8) bool) ?[]const u8 {
    if (base.len == 0 or base.len > 255) return null;
    const fd = openDirLinux(dir_path) catch return null;
    defer _ = std.os.linux.close(fd);

    const Matcher = struct {
        dir_path: []const u8,
        base: []const u8,
        out: []u8,
        fn matches(self: @This(), name: []const u8) error{Stop}!?[]const u8 {
            if (!sameFirstLetter(name, self.base) or !matchesFn(name, self.base)) return null;
            const total = self.dir_path.len + 1 + name.len;
            if (total >= self.out.len) return error.Stop;
            @memcpy(self.out[0..self.dir_path.len], self.dir_path);
            self.out[self.dir_path.len] = '/';
            @memcpy(self.out[self.dir_path.len + 1 .. total], name);
            return self.out[0..total];
        }
    };
    const matcher = Matcher{ .dir_path = dir_path, .base = base, .out = out };
    return path_utils.scanDirFdCi(fd, matcher, Matcher.matches);
}

/// Raw getdents64 scan for a case-insensitive filename match (Linux only).
/// Returns a "dir/Name" path in `out`, or null. std.Io.Dir iteration goes
/// through Io.Threaded (TLS), which faults in the compat signal context.
fn findDirEntryCiLinux(dir_path: []const u8, base: []const u8, out: []u8) ?[]const u8 {
    return scanDirEntriesCi(dir_path, base, out, text_utils.eqlIgnoreCaseName);
}

/// Raw getdents64 scan of `dir_path` for a module entry matching `base`
/// (see findDirEntryCiLinux for why std.Io is avoided). Returns a
/// "dir/EntryName" path in `out`, or null.
fn findModuleEntryCiLinux(dir_path: []const u8, base: []const u8, out: []u8) ?[]const u8 {
    return scanDirEntriesCi(dir_path, base, out, nameMatchesModuleCi);
}

/// Opens a directory on the hosts that scan through `std.Io.Dir`; absolute WASI
/// paths resolve through the preopened dirs.
fn openDirPortable(path: []const u8, args: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (comptime is_wasi) {
        if (std.fs.path.isAbsolute(path)) {
            if (path_utils.resolveWasiPath(path)) |resolved| {
                // Don't close resolved.dir: it's a borrowed preopened fd
                return resolved.dir.openDir(runtime.io(), resolved.rel_path, args);
            }
            return error.FileNotFound;
        }
        // Relative path: try every preopened dir (cwd fd 3 may be "/" under
        // zine-host, so a cwd-relative open would fail).
        const Opener = struct {
            path: []const u8,
            args: std.Io.Dir.OpenOptions,
            pub fn tryDir(self: @This(), dir: std.Io.Dir) ?std.Io.Dir {
                return dir.openDir(runtime.io(), self.path, self.args) catch null;
            }
        };
        return path_utils.tryWasiPreopens(std.Io.Dir, Opener{ .path = path, .args = args }) orelse error.FileNotFound;
    }
    return std.Io.Dir.cwd().openDir(runtime.io(), path, args);
}

/// `std.Io.Dir` counterpart of `scanDirEntriesCi` for the other hosts: scans the
/// open `dir`, named `dir_path`, for an entry of `kind` (any when null).
fn findInDir(dir: std.Io.Dir, dir_path: []const u8, base: []const u8, kind: ?std.Io.File.Kind, out: []u8, comptime matchesFn: fn ([]const u8, []const u8) bool) ?[]const u8 {
    var it = dir.iterate();
    while (it.next(runtime.io()) catch |iter_err| {
        // An iteration error is not EOF: treating it as end-of-directory
        // reports ModuleNotFound for a module that may exist past the
        // failed read.
        log.warn("Module search in '{s}': directory iteration failed: {}", .{ dir_path, iter_err });
        return null;
    }) |entry| {
        if (kind) |wanted| if (entry.kind != wanted) continue;
        if (matchesFn(entry.name, base)) return std.mem.print(out, "{s}/{s}", .{ dir_path, entry.name }) catch null;
    }
    return null;
}

/// The search paths' entries that could satisfy an import of a `*.dll`, read
/// once for a whole import table: most imports name a built-in DLL no
/// directory holds, and proving that costs a scan of every search path. Valid
/// only for the walk that built it, before the guest code it loads can run.
///
/// Keyed by NFD-folded lowercase `.dll` name in a hash set (prompt §5.1) so
/// `mayHold` resolves in O(1) instead of scanning all directory entries per
/// imported DLL.
pub const DllIndex = struct {
    allocator: std.mem.Allocator,
    /// Owned NFD-folded lowercase `.dll` names (including stems stripped of a
    /// trailing `.exe`/`.dll` suffix when the stem still ends in `.dll`).
    stems: std.StringHashMapUnmanaged(void) = .empty,
    state: enum { unbuilt, ready, unusable } = .unbuilt,

    pub fn deinit(self: *DllIndex) void {
        var it = self.stems.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.stems.deinit(self.allocator);
    }

    fn recordStem(self: *DllIndex, raw_name: []const u8) error{ OutOfMemory, NameTooLong }!void {
        var stack_buf: [256]u8 = undefined;
        const folded = try foldKeyScratch(self.allocator, raw_name, &stack_buf);
        defer if (folded.heap) |b| self.allocator.free(b);
        if (self.stems.contains(folded.key)) return;
        const owned = try self.allocator.dupe(u8, folded.key);
        errdefer self.allocator.free(owned);
        try self.stems.put(self.allocator, owned, {});
    }

    /// False only when no search path holds `name`. Tracing logs every
    /// directory searched, so it keeps the full search.
    fn mayHold(self: *DllIndex, registry: *Registry, name: []const u8) bool {
        if (builtin.target.os.tag != .linux or trace.enable_tracing) return true;
        if (!std.ascii.endsWithIgnoreCase(name, ".dll") or std.mem.findAny(u8, name, "/\\") != null) return true;
        if (self.state == .unbuilt) {
            self.state = if (self.build(registry)) .ready else |_| .unusable;
        }
        if (self.state == .unusable) return true;
        var stack_buf: [256]u8 = undefined;
        const folded = foldKeyScratch(self.allocator, name, &stack_buf) catch return true;
        defer if (folded.heap) |b| self.allocator.free(b);
        return self.stems.contains(folded.key);
    }

    /// Reads the directories `loadModule` would search, or fails when one of
    /// them could hold a file its listing does not show.
    fn build(self: *DllIndex, registry: *Registry) !void {
        registry.mutex.lock();
        defer registry.mutex.unlock();
        for (registry.search_paths.items) |path| {
            if (path.len == 0) return error.Unreadable;
            // Only scan the parent directory for case-variant spellings (e.g.
            // BIN vs Bin) when `path` itself is absent: avoids an extra
            // open+getdents64 on `/usr`, `/`, etc. for every existing PATH dir.
            if (try self.addDir(path)) continue;
            const parent = std.fs.path.dirname(path) orelse continue;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const real_dir = findDirEntryCiLinux(parent, std.fs.path.basename(path), &buf) orelse continue;
            if (!std.mem.eql(u8, path, real_dir)) _ = try self.addDir(real_dir);
        }
    }

    /// Scans `path` and inserts matching `.dll` stems. Returns true when the
    /// directory existed and was scanned, false when it was absent.
    fn addDir(self: *DllIndex, path: []const u8) !bool {
        const fd = openDirLinux(path) catch |err| return if (err == error.Absent) false else err;
        defer _ = std.os.linux.close(fd);
        const Collector = struct {
            index: *DllIndex,
            failed: *bool,
            fn add(collector: @This(), name: []const u8) error{Stop}!?[]const u8 {
                if (std.ascii.endsWithIgnoreCase(name, ".dll")) {
                    collector.index.recordStem(name) catch {
                        collector.failed.* = true;
                        return error.Stop;
                    };
                    if (name.len > 4 and std.ascii.endsWithIgnoreCase(name[0 .. name.len - 4], ".dll")) {
                        collector.index.recordStem(name[0 .. name.len - 4]) catch {
                            collector.failed.* = true;
                            return error.Stop;
                        };
                    }
                } else if (name.len > 8 and std.ascii.endsWithIgnoreCase(name, ".dll.exe")) {
                    collector.index.recordStem(name[0 .. name.len - 4]) catch {
                        collector.failed.* = true;
                        return error.Stop;
                    };
                }
                return null;
            }
        };
        var failed = false;
        _ = path_utils.scanDirFdCi(fd, Collector{ .index = self, .failed = &failed }, Collector.add);
        if (failed) return error.OutOfMemory;
        return true;
    }
};

/// The module registry manages loaded PE modules and search paths.
pub const Registry = struct {
    /// The allocator used for registry metadata.
    allocator: std.mem.Allocator,
    /// Mapping from lowercase DLL name to loaded Module instance.
    modules: std.StringHashMap(*Module),
    /// Modules in guest load order for ordered walks, including import
    /// resolution and shared-name lookup. Hash-map order follows key hashes.
    load_order: std.ArrayList(*Module),
    /// List of directories to search for DLLs.
    search_paths: std.ArrayList([]const u8),
    /// Folded, slash-normalized keys for `search_paths` (prompt §5.1 hash set):
    /// keeps `addSearchPath` O(1) per entry instead of O(N^2) `pathsEqualCi`
    /// scans with 8 KiB stack copies per compare on large PATH lists.
    search_path_set: std.StringHashMapUnmanaged(void) = .empty,
    /// Serializes `modules`, `load_order`, and `search_paths`: guest threads
    /// call `LoadLibrary` concurrently while other guest threads call
    /// `GetModuleHandle`/`GetProcAddress`, and an unlocked map insert
    /// racing a map read corrupts the hash table, while two racing loads of
    /// one DLL map the image twice. The lock is never held across
    /// `Module.load`, file search, or a module entry call: `loadModule`
    /// re-checks under it before publishing, so a losing race frees its
    /// duplicate mapping and returns the winner. Readers copy out (*Module
    /// values, and a snapshot for `modulesInLoadOrder`) under it.
    mutex: runtime.Mutex = .{},

    /// Initializes a new module registry.
    pub fn init(allocator: std.mem.Allocator) Registry {
        return Registry{
            .allocator = allocator,
            .modules = std.StringHashMap(*Module).init(allocator),
            .load_order = .empty,
            .search_paths = .empty,
        };
    }

    /// Frees all loaded modules and search path strings.
    pub fn deinit(self: *Registry) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.free(entry.key_ptr.*);
        }
        self.modules.deinit();
        self.load_order.deinit(self.allocator);

        for (self.search_paths.items) |path| {
            self.allocator.free(path);
        }
        self.search_paths.deinit(self.allocator);

        var sp_it = self.search_path_set.keyIterator();
        while (sp_it.next()) |k| self.allocator.free(k.*);
        self.search_path_set.deinit(self.allocator);
    }

    /// Adds a directory to the search path list. Re-adding a path already
    /// held (compared by `pathsEqualCi`, so a backslash or case spelling of
    /// the same directory counts) is a no-op: a nested spawn reruns setup, and
    /// a duplicate entry would slow every later module probe and let the list
    /// grow without bound.
    pub fn addSearchPath(self: *Registry, path: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (path.len <= std.fs.max_path_bytes) {
            var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
            for (path, 0..) |c, i| norm_buf[i] = if (c == '\\') '/' else c;
            var fold_stack: [512]u8 = undefined;
            const folded = try foldKeyScratch(self.allocator, norm_buf[0..path.len], &fold_stack);
            defer if (folded.heap) |b| self.allocator.free(b);
            if (self.search_path_set.contains(folded.key)) return;
            const owned_key = try self.allocator.dupe(u8, folded.key);
            errdefer self.allocator.free(owned_key);
            const owned_path = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(owned_path);
            try self.search_path_set.put(self.allocator, owned_key, {});
            errdefer _ = self.search_path_set.remove(owned_key);
            try self.search_paths.append(self.allocator, owned_path);
            return;
        }
        // Over-long paths never matched `pathsEqualCi` (which returns false
        // above `max_path_bytes`); preserve that behavior without allocating a
        // giant folded key.
        try self.search_paths.append(self.allocator, try self.allocator.dupe(u8, path));
    }

    /// Loads a PE module by name (or path), searching through registered search paths.
    /// Returns the loaded Module or an error if not found.
    pub fn loadModule(self: *Registry, name: []const u8) !*Module {
        return self.loadModuleIndexed(name, null);
    }

    /// `loadModule`, skipping the search when `index` rules every path out.
    pub fn loadModuleIndexed(self: *Registry, name: []const u8, index: ?*DllIndex) !*Module {
        // Stack scratch for ordinary names (DLL basenames, search names):
        // every LoadLibrary takes this path. Only an over-long name
        // heap-allocates.
        var key_stack: [256]u8 = undefined;
        const folded = try foldKeyScratch(self.allocator, name, &key_stack);
        defer if (folded.heap) |b| self.allocator.free(b);
        const key = folded.key;

        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.modules.get(key)) |mod| return mod;
        }
        if (index) |dlls| if (!dlls.mayHold(self, name)) return error.ModuleNotFound;

        var file_path: ?[]const u8 = null;

        if (std.mem.findScalar(u8, name, '/') != null or std.mem.findScalar(u8, name, '\\') != null) {
            // The folded key's scratch doubles as the mutable path buffer:
            // take the underlying storage, not the const folded key.
            // `foldKeyScratch` succeeded above, so its size cannot be null.
            const fixed_path: []u8 = if (folded.heap) |h| h else key_stack[0..foldKeyBufLen(name).?];
            @memcpy(fixed_path[0..name.len], name);
            std.mem.replaceScalar(u8, fixed_path[0..name.len], '\\', '/');
            const fixed_path_ref = fixed_path[0..name.len];

            if (fileExists(fixed_path_ref)) {
                file_path = try self.allocator.dupe(u8, fixed_path_ref);
            } else {
                if (std.fs.path.dirname(fixed_path_ref)) |dir| {
                    const base = std.fs.path.basename(fixed_path_ref);
                    var ci_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const found = if (comptime builtin.target.os.tag == .linux) findDirEntryCiLinux(dir, base, &ci_buf) else found: {
                        const d = openDirPortable(dir, .{ .iterate = true }) catch return error.ModuleNotFound;
                        defer d.close(runtime.io());
                        break :found findInDir(d, dir, base, null, &ci_buf, text_utils.eqlIgnoreCaseName);
                    };
                    if (found) |ci_path| file_path = try self.allocator.dupe(u8, ci_path);
                }
            }
        }

        if (file_path == null) {
            // Search under the lock: the walk reads every path string, and
            // `addSearchPath` appending concurrently could reallocate the
            // array mid-walk. `fileExists`/dir scans are the cost; search
            // paths are normally fixed before guests run.
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.search_paths.items) |path| {
                trace.print("Searching for {s} in {s}", .{ name, path });
                // Check exact match first using a stack buffer to avoid per-miss
                // heap allocation across large PATH lists.
                var exact_stack: [std.fs.max_path_bytes]u8 = undefined;
                var exact_heap: ?[]u8 = null;
                defer if (exact_heap) |h| self.allocator.free(h);
                const full_path_exact: []const u8 = if (path.len + 1 + name.len <= exact_stack.len) blk: {
                    @memcpy(exact_stack[0..path.len], path);
                    exact_stack[path.len] = '/';
                    @memcpy(exact_stack[path.len + 1 ..][0..name.len], name);
                    break :blk exact_stack[0 .. path.len + 1 + name.len];
                } else blk: {
                    const h = try self.allocator.print("{s}/{s}", .{ path, name });
                    exact_heap = h;
                    break :blk h;
                };

                if (fileExists(full_path_exact)) {
                    file_path = try self.allocator.dupe(u8, full_path_exact);
                    break;
                }

                // Open the directory and search case-insensitively
                var scan_buf: [std.fs.max_path_bytes]u8 = undefined;
                var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (comptime builtin.target.os.tag == .linux) {
                    // Raw getdents64 scans: std.Io.Dir iteration goes through
                    // Io.Threaded (TLS), which faults inside the compat-mode
                    // SIGSEGV dispatch handler (FS points at the guest TEB).
                    if (findModuleEntryCiLinux(path, name, &scan_buf)) |found| {
                        file_path = try self.allocator.dupe(u8, found);
                        break;
                    }
                    // Casing fallback: the search dir itself may use different
                    // case (e.g. BIN vs Bin); resolve it via the parent scan.
                    if (std.fs.path.dirname(path)) |parent| {
                        const base = std.fs.path.basename(path);
                        if (findDirEntryCiLinux(parent, base, &parent_buf)) |real_dir| {
                            // A parent match can name the directory we just
                            // scanned. Retry only for a different spelling.
                            if (std.mem.eql(u8, path, real_dir)) continue;
                            if (findModuleEntryCiLinux(real_dir, name, &scan_buf)) |found| {
                                file_path = try self.allocator.dupe(u8, found);
                                break;
                            }
                        }
                    }
                } else {
                    const dir = openDirPortable(path, .{ .iterate = true }) catch {
                        // If the path itself fails to open, it might be due to casing (e.g. BIN vs Bin)
                        // Check parent directory
                        const parent = std.fs.path.dirname(path) orelse continue;
                        const parent_dir = openDirPortable(parent, .{ .iterate = true }) catch continue;
                        defer parent_dir.close(runtime.io());
                        const real_path = findInDir(parent_dir, parent, std.fs.path.basename(path), .directory, &parent_buf, text_utils.eqlIgnoreCaseName) orelse continue;
                        const real_dir = openDirPortable(real_path, .{ .iterate = true }) catch continue;
                        defer real_dir.close(runtime.io());
                        const found = findInDir(real_dir, real_path, name, null, &scan_buf, nameMatchesModuleCi) orelse continue;
                        file_path = try self.allocator.dupe(u8, found);
                        break;
                    };
                    defer dir.close(runtime.io());
                    const found = findInDir(dir, path, name, null, &scan_buf, nameMatchesModuleCi) orelse continue;
                    file_path = try self.allocator.dupe(u8, found);
                    if (std.ascii.endsWithIgnoreCase(found, ".dll") and !text_utils.eqlIgnoreCaseName(std.fs.path.basename(found), name)) {
                        log.info("Found match for {s} -> {s}", .{ name, found });
                    }
                    break;
                }
            }
        }

        if (file_path) |path| {
            defer self.allocator.free(path);

            // Entries are keyed by the module's own basename, so a request
            // spelled as a path misses the lookup above. Re-check by basename
            // before loading a second copy of an already-mapped image: two
            // mappings of one DLL give the guest two module bases for the same
            // file, each with its own writable data, and leak the first. The
            // basename only narrows the search; the file itself must match, or
            // a same-named file from another directory would be served in
            // place of the one requested.
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.cachedFileLocked(path)) |mod| return mod;
            }

            const mod = try Module.load(self.allocator, path);
            errdefer mod.deinit();

            var mod_key_stack: [256]u8 = undefined;
            const folded_mod = try foldKeyScratch(self.allocator, mod.name, &mod_key_stack);
            defer if (folded_mod.heap) |b| self.allocator.free(b);
            const mod_key = folded_mod.key;

            // A different file already owns this basename. Windows keeps one
            // module per name, so refusing keeps the guest from seeing two
            // images under one name; overwriting the entry would strand the
            // first mapping with nothing left to free it.
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.modules.get(mod_key)) |existing| {
                    if (!sameFile(existing.path, mod.path)) {
                        log.err("Module {s} is already loaded from {s}, refusing {s}", .{ mod.name, existing.path, mod.path });
                        // No explicit deinit: the `errdefer` above frees the
                        // duplicate mapping as this error propagates.
                        return error.ModuleAlreadyLoaded;
                    }
                    mod.deinit();
                    return existing;
                }
                const owned_key = try self.allocator.dupe(u8, mod_key);
                errdefer self.allocator.free(owned_key);
                try self.modules.put(owned_key, mod);
                errdefer _ = self.modules.remove(owned_key);
                try self.load_order.append(self.allocator, mod);
                return mod;
            }
        }

        return error.ModuleNotFound;
    }

    /// Returns the already-loaded module mapped from the same file as `path`
    /// without the lock, for callers already holding `mutex` (a spinlock is
    /// not reentrant). Used to avoid mapping one image twice when a later
    /// request names it by a different spelling. A same-named file in another
    /// directory is a different image and is not returned.
    fn cachedFileLocked(self: *Registry, path: []const u8) ?*Module {
        const base = std.fs.path.basename(path);
        if (base.len == 0) return null;
        var key_stack: [256]u8 = undefined;
        const folded = foldKeyScratch(self.allocator, base, &key_stack) catch return null;
        defer if (folded.heap) |b| self.allocator.free(b);
        const mod = self.modules.get(folded.key) orelse return null;
        if (!sameFile(mod.path, path)) return null;
        return mod;
    }

    /// Every loaded module, oldest first. The order a guest caused, so a walk
    /// over it resolves imports and picks between same-named modules the same
    /// way on every run.
    pub fn modulesInLoadOrder(self: *Registry, allocator: std.mem.Allocator) ![]const *Module {
        self.mutex.lock();
        defer self.mutex.unlock();
        return try allocator.dupe(*Module, self.load_order.items);
    }

    /// Looks a loaded module up by the name the guest passed, matching its
    /// basename case-insensitively. Two modules can share a basename (the
    /// registry keys by basename), so the first one loaded wins: the answer
    /// depends on the guest's own load sequence, not on map order.
    pub fn findModuleByName(self: *Registry, name: []const u8) ?*Module {
        const basename = name[if (std.mem.findLastAny(u8, name, "\\/")) |i| i + 1 else 0..];
        self.mutex.lock();
        defer self.mutex.unlock();
        var key_stack: [256]u8 = undefined;
        if (foldKeyScratch(self.allocator, basename, &key_stack)) |folded| {
            defer if (folded.heap) |b| self.allocator.free(b);
            if (self.modules.get(folded.key)) |m| return m;
        } else |_| {}
        for (self.load_order.items) |m| {
            if (text_utils.eqlIgnoreCaseName(m.name, basename)) return m;
        }
        return null;
    }

    /// Finds the loaded module whose image base is `handle`, in load order.
    /// `GetProcAddress`, called per-query by guests probing a PE module,
    /// needs only the base identity and does not pay `modulesInLoadOrder`'s
    /// heap snapshot (one dupe of every module pointer, per call).
    pub fn moduleForImageBase(self: *Registry, handle: usize) ?*Module {
        return self.findModuleBy(handle, struct {
            fn key(m: *const Module) usize {
                return m.image_base;
            }
        }.key);
    }

    /// Finds the loaded module whose guest image range contains `addr`.
    pub fn moduleContaining(self: *Registry, addr: usize) ?*Module {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.load_order.items) |m| {
            const base = if (m.image_base != 0) m.image_base else @intFromPtr(m.mapped_memory.ptr);
            if (addr >= base and addr < base + m.mapped_memory.len) return m;
        }
        var it = self.modules.valueIterator();
        while (it.next()) |m| {
            const base = if (m.*.image_base != 0) m.*.image_base else @intFromPtr(m.*.mapped_memory.ptr);
            if (addr >= base and addr < base + m.*.mapped_memory.len) return m.*;
        }
        return null;
    }

    /// Finds the loaded module whose mapping starts at `handle`, the guest
    /// HINSTANCE form. A handle that names no mapping is not readable: every
    /// offset inside such an image would be unchecked.
    pub fn moduleForHandle(self: *Registry, handle: usize) ?*Module {
        return self.findModuleBy(handle, struct {
            fn key(m: *const Module) usize {
                return @intFromPtr(m.mapped_memory.ptr);
            }
        }.key);
    }

    /// The map values are the same set load_order holds, so either walk
    /// answers identically; prefer load_order when it has been filled
    /// (production loads append to both) and fall back to the map so a
    /// module registered directly in the map still resolves.
    fn findModuleBy(self: *Registry, handle: usize, comptime key: fn (*const Module) usize) ?*Module {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.load_order.items) |m| {
            if (key(m) == handle) return m;
        }
        var it = self.modules.valueIterator();
        while (it.next()) |m| {
            if (key(m.*) == handle) return m.*;
        }
        return null;
    }

    /// Resolves an export from a loaded PE module, following forwarded
    /// exports ("OTHERDLL.Func", or "OTHERDLL.#123" by ordinal) to their
    /// target module. A forwarder chain that cycles back to a module and
    /// name already visited yields null instead of looping.
    pub fn getExport(self: *Registry, dll_name: []const u8, func_name: []const u8) ?usize {
        return self.resolveExport(dll_name, .{ .name = func_name });
    }

    /// Ordinal form of `getExport`.
    pub fn getExportByOrdinal(self: *Registry, dll_name: []const u8, ordinal: u32) ?usize {
        return self.resolveExport(dll_name, .{ .ordinal = ordinal });
    }

    fn resolveExport(self: *Registry, first_dll: []const u8, first: ExportRef) ?usize {
        var dll = first_dll;
        var wanted = first;
        for (0..32) |_| {
            // Import resolution walks this for every PE import, so a DLL
            // name of ordinary length folds on the stack.
            var key_stack: [256]u8 = undefined;
            const folded = foldKeyScratch(self.allocator, dll, &key_stack) catch return null;
            defer if (folded.heap) |b| self.allocator.free(b);
            const mod = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.modules.get(folded.key)) |m| break :blk m;
                // Imports like "WAVEMIX" omit ".dll" while the loaded module key includes it.
                if (std.mem.indexOfScalar(u8, folded.key, '.') == null and folded.key.len + 4 <= 256) {
                    var with_dll: [260]u8 = undefined;
                    @memcpy(with_dll[0..folded.key.len], folded.key);
                    @memcpy(with_dll[folded.key.len .. folded.key.len + 4], ".dll");
                    if (self.modules.get(with_dll[0 .. folded.key.len + 4])) |m| break :blk m;
                }
                break :blk null;
            } orelse return null;
            // A forwarder string points into `mod`'s image, which outlives
            // this call.
            const fwd = switch (mod.lookupExport(wanted)) {
                .addr => |addr| return addr,
                .absent => return null,
                .forward => |f| f,
            };
            const dot = std.mem.indexOfScalar(u8, fwd, '.') orelse return null;
            const target = fwd[dot + 1 ..];
            if (target.len == 0) return null;
            dll = fwd[0..dot];
            wanted = if (target[0] == '#')
                .{ .ordinal = std.fmt.parseInt(u32, target[1..], 10) catch return null }
            else
                .{ .name = target };
        }
        return null;
    }
};

const testing = std.testing;

test "registry: name lookup follows load order, not map order" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();

    // Two mappings sharing a basename cannot both be keyed, so the first one
    // loaded must answer every later request. Stand-ins: deinit would try to
    // unmap them, so drop them from the table first.
    var first: Module = undefined;
    first.name = "game.dll";
    var second: Module = undefined;
    second.name = "other.dll";
    try reg.modules.put("game.dll", &first);
    try reg.load_order.append(testing.allocator, &first);
    try reg.modules.put("other.dll", &second);
    try reg.load_order.append(testing.allocator, &second);
    defer {
        _ = reg.modules.fetchRemove("game.dll");
        _ = reg.modules.fetchRemove("other.dll");
    }

    {
        const ordered = try reg.modulesInLoadOrder(testing.allocator);
        defer testing.allocator.free(ordered);
        try testing.expectEqualSlices(*Module, &.{ &first, &second }, ordered);
    }
    // Any spelling of the name, and any case, finds the same module.
    try testing.expect(reg.findModuleByName("GAME.DLL") == &first);
    try testing.expect(reg.findModuleByName("bin\\game.dll") == &first);
    try testing.expect(reg.findModuleByName("other.dll") == &second);
    try testing.expect(reg.findModuleByName("missing.dll") == null);
}

test "registry: cachedFileLocked reuses a mapping only for the same file" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();

    // Stand-in for a mapped module: cachedFileLocked only reads its path, but
    // deinit would try to unmap it, so drop it from the table first.
    var stand_in: Module = undefined;
    stand_in.path = "bin/game.dll";
    try reg.modules.put("game.dll", &stand_in);
    defer _ = reg.modules.fetchRemove("game.dll");

    // Same file, other spellings: no file exists here, so the comparison falls
    // back to the normalized path text.
    try testing.expect(reg.cachedFileLocked("bin/GAME.DLL") == &stand_in);
    try testing.expect(reg.cachedFileLocked("./bin/game.dll") != &stand_in);
    // Same basename, different directory: a different image.
    try testing.expect(reg.cachedFileLocked("other/game.dll") == null);
    try testing.expect(reg.cachedFileLocked("bin/other.dll") == null);
    try testing.expect(reg.cachedFileLocked("") == null);
}

test "registry: addSearchPath ignores a path already present" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();

    try reg.addSearchPath(".");
    try reg.addSearchPath(".");
    try reg.addSearchPath("bin");
    try reg.addSearchPath("BIN");
    try reg.addSearchPath("C:\\Games\\Caf\u{00E9}");
    try reg.addSearchPath("c:/games/CAFE\u{0301}");
    // "." and "bin" and "C:\Games\Café" are distinct; case/slash/NFD twins dedup.
    try testing.expectEqual(@as(usize, 3), reg.search_paths.items.len);
    try testing.expectEqualStrings(".", reg.search_paths.items[0]);
    try testing.expectEqualStrings("bin", reg.search_paths.items[1]);
    try testing.expectEqualStrings("C:\\Games\\Caf\u{00E9}", reg.search_paths.items[2]);
}

test "registry: fold-key scratch size is triple-plus-one for ordinary names" {
    try testing.expectEqual(@as(?usize, 1), foldKeyBufLen(""));
    try testing.expectEqual(@as(?usize, 4), foldKeyBufLen("a"));
    try testing.expectEqual(@as(?usize, 3 * "café.dll".len + 1), foldKeyBufLen("café.dll"));
}

test "registry: a module name differing only in non-ASCII case is one module" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();

    // Stand-in for a mapped module, dropped from the table before deinit.
    var stand_in: Module = undefined;
    stand_in.name = "café.dll";
    stand_in.path = "bin/café.dll";
    const key_buf = try testing.allocator.alloc(u8, "café.dll".len * 3 + 1);
    defer testing.allocator.free(key_buf);
    const folded = text_utils.foldKeyUtf8("café.dll", key_buf);
    try testing.expectEqualStrings("cafe\u{0301}.dll", folded);
    try reg.modules.put(folded, &stand_in);
    defer _ = reg.modules.remove(folded);
    try reg.load_order.append(testing.allocator, &stand_in);

    // Both spellings name the same image: the registry key and the lookup
    // fold the accent, so the guest does not see two modules for one file.
    try testing.expect(reg.findModuleByName("CAFÉ.DLL") == &stand_in);
    // NFD spelling of the same name is the same module.
    try testing.expect(reg.findModuleByName("CAFE\u{0301}.DLL") == &stand_in);
    try testing.expect(reg.findModuleByName("bin\\Café.dll") == &stand_in);
    try testing.expect(reg.cachedFileLocked("bin/CAFÉ.DLL") == &stand_in);
    try testing.expect(reg.findModuleByName("cafe.dll") == null);
}

test "registry: module search matches a non-ASCII name in any case" {
    try testing.expect(nameMatchesModuleCi("CAFÉ.DLL", "café"));
    try testing.expect(nameMatchesModuleCi("café.exe", "CAFÉ"));
    try testing.expect(!nameMatchesModuleCi("café.txt", "café"));
    try testing.expect(text_utils.eqlIgnoreCaseName("Café.Dll", "café.dll"));
    try testing.expect(!text_utils.eqlIgnoreCaseName("cafe.dll", "café.dll"));
}

test "registry: long module names do not alias on a truncated fold" {
    // Two 800-byte names share a 768-byte folded prefix and differ only
    // in the suffix position: comparing truncated keys would match them. The
    // long path folds by streaming compare and keeps them distinct; a true long
    // match in another case still resolves.
    var base_buf: [800]u8 = undefined;
    @memset(&base_buf, 'a');
    var name_dll: [804]u8 = undefined;
    @memcpy(name_dll[0..800], &base_buf);
    @memcpy(name_dll[800..804], ".dll");
    var other_buf: [800]u8 = undefined;
    @memcpy(&other_buf, &base_buf);
    other_buf[799] = 'b';
    try testing.expect(nameMatchesModuleCi(&name_dll, &base_buf));
    try testing.expect(!nameMatchesModuleCi(&name_dll, &other_buf));
}

test "registry: a loaded module with a long name is found again" {
    // Its folded key outgrows the 256-byte stack scratch.
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = &(@as([100]u8, @splat('m')) ++ ".dll".*);
    var image: [1024]u8 = @splat(0);
    image[0..2].* = "MZ".*;
    std.mem.writeInt(u32, image[60..64], 64, .little);
    const nt: *align(1) pe.IMAGE_NT_HEADERS32 = @ptrCast(image[64..]);
    nt.Signature = pe.IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14C;
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(pe.IMAGE_OPTIONAL_HEADER32);
    nt.OptionalHeader.Magic = 0x10B;
    nt.OptionalHeader.ImageBase = 0x1000_0000;
    nt.OptionalHeader.SizeOfImage = 4096;
    nt.OptionalHeader.SizeOfHeaders = 512;
    // Relocatable, so the mapping may land anywhere.
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC].Size = 8;
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = &image });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPathFile(io, ".", &dir_buf)];

    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    try reg.addSearchPath(dir);
    const mod = try reg.loadModule(name);
    try testing.expectEqual(mod, reg.findModuleByName(name).?);
    try testing.expectEqual(mod, try reg.loadModule(name));
}

test "registry: path equality folds non-ASCII case and separators" {
    try testing.expect(pathsEqualCi("C:\\Games\\Café.dll", "c:/games/café.DLL"));
    try testing.expect(!pathsEqualCi("C:\\Games\\Café.dll", "C:/Games/Cafe.dll"));
    try testing.expect(!pathsEqualCi("C:/Games/Cafe.dll", "C:/Games/Cafe.txt"));
}

test "registry: sameFile separates two real files sharing a basename" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a");
    try tmp.dir.createDirPath(testing.io, "b");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/game.dll", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b/game.dll", .data = "second" });

    // sameFile takes a path, not a Dir, so resolve each file the way the
    // loader would see it. With the temp root spelled out by hand, a layout
    // change would make the test fall back to path text, the branch it must not
    // take.
    const a = try tmp.dir.realPathFileAlloc(testing.io, "a/game.dll", testing.allocator);
    defer testing.allocator.free(a);
    const b = try tmp.dir.realPathFileAlloc(testing.io, "b/game.dll", testing.allocator);
    defer testing.allocator.free(b);

    // The inode path must be the one under test; a null id means the test
    // would pass on the fallback alone.
    if (comptime @import("../platform.zig").is_native and builtin.target.os.tag != .windows) {
        const ida = @import("../platform.zig").fileId(a) orelse return error.TestUnexpectedResult;
        const idb = @import("../platform.zig").fileId(b) orelse return error.TestUnexpectedResult;
        try testing.expect(ida.ino != idb.ino);
    }

    try testing.expect(!sameFile(a, b));
    try testing.expect(sameFile(a, a));
    // A `./` segment in the text must not change the identity.
    const dir_a = try tmp.dir.realPathFileAlloc(testing.io, "a", testing.allocator);
    defer testing.allocator.free(dir_a);
    var alias_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_alias = try std.mem.print(&alias_buf, "{s}/./game.dll", .{dir_a});
    try testing.expect(sameFile(a, a_alias));
}

test "registry: DllIndex rules out only names no search path holds" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const io = runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Bin");
    try tmp.dir.createDirPath(io, "other");
    for ([_][]const u8{ "Bin/Found.DLL", "Bin/twice.dll.exe", "other/Caf\u{00E9}.dll", "other/plain" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    // A differently cased directory and a missing one, as a guest PATH names them.
    for ([_][]const u8{ "BIN", "other", "absent" }) |dir| {
        const path = try testing.allocator.print("{s}/{s}", .{ root, dir });
        defer testing.allocator.free(path);
        try reg.addSearchPath(path);
    }
    var index = DllIndex{ .allocator = testing.allocator };
    defer index.deinit();
    for ([_][]const u8{ "FOUND.dll", "twice.dll", "CAFE\u{0301}.DLL" }) |name| try testing.expect(index.mayHold(&reg, name));
    // Names the index does not cover always get the full search.
    for ([_][]const u8{ "plain", "winspool.drv", "sub\\kernel32.dll" }) |name| try testing.expect(index.mayHold(&reg, name));
    try testing.expect(!index.mayHold(&reg, "KERNEL32.dll"));
    try testing.expect(!index.mayHold(&reg, "ound.dll"));
    try testing.expectError(error.ModuleNotFound, reg.loadModuleIndexed("KERNEL32.dll", &index));

    // An empty search path is read as `/name` by the exact probe but lists nothing.
    try reg.addSearchPath("");
    var blind = DllIndex{ .allocator = testing.allocator };
    defer blind.deinit();
    try testing.expect(blind.mayHold(&reg, "KERNEL32.dll"));
}
