//! Registry configuration loader.
//! Parses an embedded TOML config at startup and provides lookup
//! for RegQueryValueExA/W and RegOpenKeyExA/W.
//! The TOML file is embedded at compile time via @embedFile.

const std = @import("std");
const log = @import("../../log.zig");
const runtime = @import("../../runtime.zig");
const text_utils = @import("../../text_utils.zig");
const unicase = @import("../../unicase.zig");
const ansi = @import("../../ansi.zig");
const nfd = @import("../../nfd.zig");

/// Fold a registry identity (key path, value name, module name) to the
/// uppercase bytes the maps key on, matching registry.zig: an ASCII-only
/// fold left accented bytes distinct by case. Two source encodings meet
/// here: embedded TOML and a host exe basename are UTF-8, guest A-API
/// names are CP1252 bytes. Valid UTF-8 folds per code point after
/// canonical decomposition, so an NFC spelling ("Café") and its NFD twin
/// ("Cafe" + combining acute) share one key — the same equivalence
/// text_utils.eqlIgnoreCase proves for filenames. The key alphabet is
/// uppercase UTF-8, not CP1252: in CP1252 a decomposed combining mark has
/// no byte and would take '?', aliasing "café" with "cafè" on one key,
/// and a code point outside CP1252 would likewise collapse onto '?'.
/// ASCII identities fold to the same bytes as before. Invalid UTF-8
/// folds per CP1252 byte, as before. The result never exceeds `dst` and
/// may be shorter than `src`; `dst` must hold the decomposed form
/// (callers size it by the input length, and decomposition of a
/// precomposed code point never needs more bytes than the code point
/// itself took, combining marks included).
fn upperIdentity(dst: []u8, src: []const u8) []const u8 {
    if (text_utils.isPureAscii(src)) {
        const n = @min(dst.len, src.len);
        for (dst[0..n], src[0..n]) |*d, c| d.* = std.ascii.toUpper(c);
        return dst[0..n];
    }
    if (std.unicode.Utf8View.init(src)) |view| {
        var it = view.iterator();
        var n: usize = 0;
        while (it.nextCodepoint()) |cp| {
            var pieces: [nfd.max_decomp]u21 = undefined;
            const piece_count = nfd.decompose(cp, &pieces);
            for (pieces[0..piece_count]) |piece| {
                const up: u21 = if (piece < 0x10000) unicase.toUpper(@intCast(piece)) else piece;
                const width = std.unicode.utf8CodepointSequenceLength(up) catch continue;
                if (n + width > dst.len) return dst[0..n];
                n += std.unicode.utf8Encode(up, dst[n..]) catch continue;
            }
        }
        return dst[0..n];
    } else |_| {}
    const n = @min(dst.len, src.len);
    for (dst[0..n], src[0..n]) |*d, c| d.* = unicase.toUpperAnsiByte(c);
    return dst[0..n];
}

/// `upperIdentity` into owned storage, trimmed to the folded length so
/// map keys and their frees see exact slices.
fn upperIdentityAlloc(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    // Decomposition can grow the byte count past `src.len` in one case
    // only: a two-byte precomposed code point splitting into three
    // pieces whose uppercase forms are multi-byte (e.g. a Greek letter
    // with dialytika and tonos). Size for that ceiling plus the
    // decomposed form, so the fold is never cut mid-identity here.
    const buf = try allocator.alloc(u8, src.len * 3 + 3);
    errdefer allocator.free(buf);
    const folded = upperIdentity(buf, src);
    if (folded.len == buf.len) return buf;
    const trimmed = try allocator.dupe(u8, folded);
    allocator.free(buf);
    return trimmed;
}

/// TOML string values are UTF-8; the A APIs serve CP1252 bytes, so the
/// stored form is the code-page encoding (unmappable code points take
/// '?', never raw UTF-8 bytes). The W twin expands these bytes back to
/// code points, so both APIs read the same value.
fn ansiString(allocator: std.mem.Allocator, utf8: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, utf8.len);
    errdefer allocator.free(buf);
    const enc = ansi.fromUtf8(utf8, buf);
    if (enc.len == buf.len) return buf;
    const trimmed = try allocator.dupe(u8, enc);
    allocator.free(buf);
    return trimmed;
}

fn oomFatal(what: []const u8) noreturn {
    log.fatal("registry.toml: out of memory {s}", .{what});
    std.process.exit(1);
}

/// A registry value: either a string or a DWORD.
pub const RegValue = union(enum) {
    string: []const u8,
    dword: u32,
};

/// Parsed registry configuration. Keys are normalized to uppercase.
const RegConfig = struct {
    /// Maps "UPPER_KEY_PATH\x00ValueName" → RegValue
    entries: std.StringHashMap(RegValue),
    /// Set of known key paths (uppercase) for RegOpenKeyEx
    keys: std.StringHashMap(void),
    /// Per-application overrides: "MODULE\x00UPPER_KEY_PATH\x00ValueName" → RegValue
    app_entries: std.StringHashMap(RegValue),
};

var global_config: ?RegConfig = null;
var config_allocator: ?std.mem.Allocator = null;
var config_loader: ?*const fn (std.mem.Allocator) void = null;
var config_loaded: bool = false;
var config_mutex: runtime.Mutex = .{};

/// Current application module basename (uppercase), set at startup. When a
/// per-app override exists for this module it takes precedence over the
/// global value. Stored in a small static buffer for common names to avoid
/// an mmap/page_allocator syscall on every process startup.
var current_app_module_buf: [512]u8 = undefined;
var current_app_module: []const u8 = "";

/// Embedded TOML config (baked into the binary at compile time).
const embedded_toml = @embedFile("registry.toml");

/// Set the current application module (basename, e.g. "CL.EXE"). Called at
/// startup with the main executable's name so `app:<MODULE>:` overrides apply.
pub fn setAppModule(module_basename: []const u8) void {
    if (module_basename.len == 0) return;
    const needed = module_basename.len * 3 + 3;
    if (needed <= current_app_module_buf.len) {
        current_app_module = upperIdentity(&current_app_module_buf, module_basename);
        return;
    }
    const upper = std.heap.page_allocator.alloc(u8, needed) catch return;
    current_app_module = upperIdentity(upper, module_basename);
}

/// Register the allocator used to lazily parse the embedded TOML config on
/// the first registry query (`lookup`/`keyExists`). Programs that never query
/// the registry pay zero TOML parse time and zero heap allocations at startup.
/// Wiring `parseEmbeddedTomlLocked` through `config_loader` keeps the `toml`
/// module unreferenced in standalone DLL builds (`-Ddll=all`) that never call
/// `init`. Subsequent calls are no-ops.
pub fn init(allocator: std.mem.Allocator) void {
    config_mutex.lock();
    defer config_mutex.unlock();
    if (config_allocator != null or global_config != null) return;
    config_allocator = allocator;
    config_loader = parseEmbeddedTomlLocked;
}

fn ensureLoaded() ?*const RegConfig {
    if (@atomicLoad(bool, &config_loaded, .acquire)) {
        return if (global_config) |*cfg| cfg else null;
    }
    config_mutex.lock();
    defer config_mutex.unlock();
    if (global_config) |*cfg| return cfg;
    const allocator = config_allocator orelse return null;
    const loader = config_loader orelse return null;
    loader(allocator);
    @atomicStore(bool, &config_loaded, true, .release);
    return if (global_config) |*cfg| cfg else null;
}

/// An allocation failure stops the process like malformed TOML: silently
/// dropping entries would leave guest lookups reporting "not found" for a
/// host fault, and the file is embedded so the fault is never a guest input.
fn parseEmbeddedTomlLocked(allocator: std.mem.Allocator) void {
    const toml = @import("toml");
    var config = RegConfig{
        .entries = std.StringHashMap(RegValue).init(allocator),
        .keys = std.StringHashMap(void).init(allocator),
        .app_entries = std.StringHashMap(RegValue).init(allocator),
    };

    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();
    // A malformed registry.toml would leave every guest registry lookup
    // reporting "not found", which reads as a guest bug rather than a config
    // error. The file is embedded at build time, so this stops the process.
    const result = parser.parseString(embedded_toml) catch |err| {
        log.fatal("registry.toml is not valid TOML: {}", .{err});
        std.process.exit(1);
    };
    const root_table = result.value;
    // Every value below is duped into the config's own maps, so the parser's
    // arena can go once the walk is done.
    defer result.deinit();

    // Each TOML table header is a registry path, values are name→data pairs.
    // Headers of the form "app:<MODULE>:<KEY>" are per-application overrides.
    var table_it = root_table.iterator();
    while (table_it.next()) |table_entry| {
        const key_path = table_entry.key_ptr.*;
        const table_val = table_entry.value_ptr.*;

        // Only process sub-tables (each TOML table = one registry key)
        if (table_val != .table) continue;
        const sub_table = table_val.table;

        const base_key = if (std.ascii.startsWithIgnoreCase(key_path, "app:")) blk: {
            // Split "app:<MODULE>:<KEY>" into module + key.
            const rest = key_path[4..];
            const colon = std.mem.findScalar(u8, rest, ':') orelse continue;
            const module_name = rest[0..colon];
            const upper_module = upperIdentityAlloc(allocator, module_name) catch oomFatal("allocating a module name");
            const key_part = rest[colon + 1 ..];
            const upper_key = upperIdentityAlloc(allocator, key_part) catch oomFatal("allocating a key path");
            break :blk .{ .module = upper_module, .key = upper_key };
        } else null;

        if (base_key) |bk| {
            defer {
                allocator.free(bk.module);
                allocator.free(bk.key);
            }
            // Per-app entries: "MODULE\x00KEY\x00VALUE"
            var val_it = sub_table.iterator();
            while (val_it.next()) |val_entry| {
                const value_name = val_entry.key_ptr.*;
                const value = val_entry.value_ptr.*;
                const upper_val = upperIdentityAlloc(allocator, value_name) catch oomFatal("allocating a value name");
                defer allocator.free(upper_val);
                const lookup_key = allocator.print("{s}\x00{s}\x00{s}", .{ bk.module, bk.key, upper_val }) catch oomFatal("allocating a lookup key");
                switch (value) {
                    .string => |s| {
                        const copy = ansiString(allocator, s) catch oomFatal("allocating a value");
                        config.app_entries.put(lookup_key, .{ .string = copy }) catch oomFatal("inserting a value");
                    },
                    .integer => |i| {
                        config.app_entries.put(lookup_key, .{ .dword = @truncate(@as(u64, @bitCast(i))) }) catch oomFatal("inserting a value");
                    },
                    else => allocator.free(lookup_key),
                }
            }
            continue;
        }

        // Register the key path as known (for RegOpenKeyEx)
        const upper_key = upperIdentityAlloc(allocator, key_path) catch oomFatal("allocating a key path");
        config.keys.put(upper_key, {}) catch oomFatal("inserting a key path");

        var val_it = sub_table.iterator();
        while (val_it.next()) |val_entry| {
            const value_name = val_entry.key_ptr.*;
            const value = val_entry.value_ptr.*;

            const upper_val = upperIdentityAlloc(allocator, value_name) catch oomFatal("allocating a value name");
            defer allocator.free(upper_val);
            const lookup_key = allocator.print("{s}\x00{s}", .{ upper_key, upper_val }) catch oomFatal("allocating a lookup key");

            switch (value) {
                .string => |s| {
                    const copy = ansiString(allocator, s) catch oomFatal("allocating a value");
                    config.entries.put(lookup_key, .{ .string = copy }) catch oomFatal("inserting a value");
                },
                .integer => |i| {
                    config.entries.put(lookup_key, .{ .dword = @truncate(@as(u64, @bitCast(i))) }) catch oomFatal("inserting a value");
                },
                else => allocator.free(lookup_key),
            }
        }
    }

    global_config = config;
}

/// Release the parsed config and clear the singleton. A guest process parses
/// once and exits, so only tests call this; the maps own the keys and the
/// dupe'd value strings, so both are freed here.
pub fn deinit(allocator: std.mem.Allocator) void {
    config_mutex.lock();
    defer config_mutex.unlock();
    @atomicStore(bool, &config_loaded, false, .release);
    config_allocator = null;
    config_loader = null;
    var config = global_config orelse return;

    freeEntries(allocator, &config.entries);
    freeEntries(allocator, &config.app_entries);
    // The key set owns an uppercased copy of every path, not the entries' keys.
    var key_it = config.keys.keyIterator();
    while (key_it.next()) |path| allocator.free(path.*);
    config.keys.deinit();

    global_config = null;
}

fn freeEntries(allocator: std.mem.Allocator, map: *std.StringHashMap(RegValue)) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        const value = entry.value_ptr.*;
        if (value == .string) allocator.free(value.string);
        allocator.free(entry.key_ptr.*);
    }
    map.deinit();
}

/// Look up a registry value by key path and value name, both
/// case-insensitively (Win32 registry names are). Value names fold
/// exactly like key paths: every spelling of "ProductName" meets the
/// TOML row, not only the TOML's own casing.
/// Per-application overrides (keyed by the current module) take precedence.
pub fn lookup(key_path: []const u8, value_name: []const u8) ?RegValue {
    const config = ensureLoaded() orelse return null;

    var buf: [3072]u8 = undefined;
    // The slices below are sized `len*3+3` for the folded form, so the
    // guard must bound the folded size, not the raw total: a guest key
    // of 1024..3071 bytes passed the raw guard and trapped on the
    // slice in safe builds (see fuzz/registry_lookup.zig). Folded
    // forms that don't fit miss cleanly, never truncate.
    if (key_path.len > (buf.len -| 3) / 3) return null;
    if (value_name.len > (buf.len -| 3) / 3) return null;
    const key_fold_cap = key_path.len * 3 + 3;
    const val_fold_cap = value_name.len * 3 + 3;
    if (key_fold_cap + 1 + val_fold_cap > buf.len) return null;

    const upper_key = upperIdentity(buf[0..key_fold_cap], key_path);
    buf[upper_key.len] = 0;
    const upper_val = upperIdentity(buf[upper_key.len + 1 ..][0..val_fold_cap], value_name);
    const total = upper_key.len + 1 + upper_val.len;

    // Per-app override first.
    if (current_app_module.len > 0) {
        var abuf: [2048]u8 = undefined;
        const akey_len = current_app_module.len + 1 + total;
        if (akey_len <= abuf.len) {
            @memcpy(abuf[0..current_app_module.len], current_app_module);
            abuf[current_app_module.len] = 0;
            @memcpy(abuf[current_app_module.len + 1 ..][0..total], buf[0..total]);
            if (config.app_entries.get(abuf[0..akey_len])) |v| return v;
        }
    }

    return config.entries.get(buf[0..total]);
}

/// Check if a registry key path exists in the configuration.
pub fn keyExists(key_path: []const u8) bool {
    const config = ensureLoaded() orelse return false;
    var buf: [1536]u8 = undefined;
    // Same folded-size guard as `lookup`: the slice needs `len*3+3`.
    if (key_path.len > (buf.len -| 3) / 3) return false;
    const folded = upperIdentity(buf[0 .. key_path.len * 3 + 3], key_path);
    return config.keys.contains(folded);
}

const cpu_key = "HKLM\\HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0";
const nt_key = "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion";

// One test: init() and setAppModule() write process-wide singletons that
// deinit() only clears on the config, so splitting the module case into its
// own test would make the first one's expectations depend on test order.
test "the embedded config serves keys, strings, dwords, and app overrides" {
    const allocator = std.testing.allocator;
    init(allocator);
    defer deinit(allocator);

    // Key paths match case-insensitively, as RegOpenKeyEx does.
    try std.testing.expect(keyExists("hklm\\hardware\\description\\system\\centralprocessor\\0"));
    try std.testing.expect(!keyExists("HKLM\\Software\\NoSuchProduct"));

    const product = lookup("HKLM\\Software\\Microsoft\\DevStudio\\6.0\\Products\\Microsoft Visual C++", "ProductDir").?;
    try std.testing.expectEqualStrings("C:\\MSVC600\\VC98", product.string);

    const mhz = lookup(cpu_key, "~MHz").?;
    try std.testing.expectEqual(@as(u32, 1000), mhz.dword);

    try std.testing.expect(lookup(cpu_key, "NoSuchValue") == null);

    // Without a module set, the global value wins.
    const name = lookup(nt_key, "ProductName").?;
    try std.testing.expectEqualStrings("Microsoft Windows 2000", name.string);

    setAppModule("regapp.exe");
    const overridden = lookup(nt_key, "ProductName").?;
    try std.testing.expectEqualStrings("Microsoft Windows 2000 (regapp)", overridden.string);

    // NFC and NFD spellings of one accented identity share a key, and
    // distinct accents stay distinct (the combining mark is kept, not
    // folded to a substitute byte).
    var nfc_buf: [64]u8 = undefined;
    var nfd_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(upperIdentity(&nfc_buf, "Caf\u{00E9}"), upperIdentity(&nfd_buf, "Cafe\u{0301}"));
    try std.testing.expect(!std.mem.eql(u8, upperIdentity(&nfc_buf, "Caf\u{00E9}"), upperIdentity(&nfd_buf, "Cafe\u{0300}")));
    try std.testing.expectEqualStrings("PRODUCTNAME", upperIdentity(&nfc_buf, "productname"));

    // A value the override table does not carry still resolves globally.
    const build = lookup(nt_key, "CurrentBuildNumber").?;
    try std.testing.expectEqualStrings("2195", build.string);
}
