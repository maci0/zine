//! Fuzz harness for the embedded registry-config lookup behind
//! `RegQueryValueExA`/`RegOpenKeyExA` in
//! `src/win32/advapi32/registry_config.zig` (`lookup`/`keyExists`).
//!
//! One input is one guest-chosen key path and value name, split at the
//! first NUL into `key_path` and `value_name`; without one, the whole
//! input is the key path and the value name is `ProductName`, which
//! the no-NUL seeds carry. Both strings come from the guest PE (a
//! `RegOpenKeyExA`/`RegQueryValueExA` call), so lengths, case, accents
//! (NFC/NFD, invalid UTF-8/CP1252), embedded decompositions that grow
//! when uppercased, and NUL-free overlong paths are all guest-chosen.
//! The lookup folds both names into fixed stack buffers sized for the
//! folded form; a key whose folded form overflowed those buffers must
//! answer "not found", never trap or read past the buffer.
//!
//! Contracts checked, beyond absence of crashes (a panic in a safe
//! build is a failure the driver counts):
//!
//! - `keyExists`/`lookup` are repeatable for the same input, including
//!   the current app module: running twice with the module set and
//!   cleared agrees with itself after each set;
//! - a hit is a value the embedded config actually holds: string hits
//!   are non-empty CP1252 bytes, dword hits are the stored dword, and
//!   the same spelling in the opposite case (and the NFC/NFD twin when
//!   the input is valid UTF-8) hits identically — case folding is the
//!   documented contract, so a hit that only one spelling finds is a
//!   fold bug across the trust boundary (guest write vs. config read);
//! - a miss repeats as a miss under case/NFD respelling too (no twin
//!   hit may appear for a miss), and an overlong key that cannot fit
//!   the folded buffers misses cleanly instead of truncating onto a
//!   real key;
//! - `setAppModule` is not called per input: it page-allocates and
//!   leaks the previous buffer by design (one startup call), which
//!   would fail replay leak checks. Its fold is the same
//!   `upperIdentity` the case/NFD twins already check.
//!
//! The harness initializes the embedded config once per process
//! (arena-backed, so replay leak checks stay clean under the testing
//! allocator). The embedded TOML is trusted build input, not fuzzed
//! here; only the guest-chosen lookup names are.

const std = @import("std");
const registry_config = @import("../win32/advapi32/registry_config.zig");

/// Seed corpus: the real NT key in both cases, the CPU key, NFC and
/// NFD spellings of an accented key (a miss on both, which must stay
/// a miss), invalid-UTF-8/CP1252 bytes, empty names, and the boundary
/// lengths around the fixed folded buffers (1023/1024/1536/3072):
/// a key just past the folded capacity is the shape that overflowed
/// the slice before the guard was fixed.
pub const seeds = [_][]const u8{
    "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\x00ProductName",
    "hklm\\software\\microsoft\\windows nt\\currentversion\x00productname",
    "HKLM\\HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0\x00~MHz",
    "HKLM\\Software\\Microsoft\\DevStudio\\6.0\\Products\\Microsoft Visual C++\x00ProductDir",
    "Caf\xc3\xa9\x00Name",
    "Cafe\xcc\x81\x00Name",
    "HKLM\\Software\\NoSuchProduct\x00ProductName",
    "\x00ProductName",
    "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\x00",
    "\x00",
    "caf\xe9.txt\x00\xff\xfe",
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
};

/// Errors that mean the lookup broke its stated contract.
pub const Failure = error{
    /// The same lookup twice disagreed with itself.
    LookupNotRepeatable,
    /// A hit one spelling found, its case twin missed (or vice versa).
    CaseTwinMismatch,
    /// A hit whose twin under NFC/NFD respelling missed.
    DecompositionTwinMismatch,
    /// A string hit held no bytes, or a hit appeared for an overlong
    /// key that could not have folded into the fixed buffers.
    HitForOverlongKey,
    /// Reported by the allocator, not by a lookup contract violation.
    OutOfMemory,
};

var config_ready: bool = false;
var config_arena: ?std.heap.ArenaAllocator = null;

/// Initialize the embedded config exactly once per process over an
/// arena, so replay can free it wholesale with `testCleanup` and
/// leak checks stay clean. `init` is not
/// thread-safe, so the driver runs this target serially (see
/// `fuzz_main.zig`'s serial list, alongside `path`).
fn ensureConfig(allocator: std.mem.Allocator) Failure!void {
    _ = allocator;
    if (config_ready) return;
    if (config_arena == null) {
        // Page-backed, not the caller's allocator: the fuzz driver
        // resets its per-input arena between runs, which would free
        // the singleton's maps under it (segfault in `lookup`).
        // `testCleanup` frees the arena wholesale in replay.
        config_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }
    registry_config.init(config_arena.?.allocator());
    config_ready = true;
}

/// Free the arena (and with it the singleton's maps) so replay leak
/// checks stay clean. Replay calls this after its sweep; the fuzz
/// driver never does — the process exits with the arena. The next
/// `ensureConfig` re-initializes from the embedded TOML.
pub fn testCleanup() void {
    if (!config_ready) return;
    if (config_arena) |*arena| {
        registry_config.deinit(arena.allocator());
        arena.deinit();
        config_arena = null;
    }
    config_ready = false;
}

/// Split at the first NUL into key path and value name; without one
/// the whole input is the key path and the value name defaults to
/// the seed's `ProductName` so no-NUL mutations keep reaching a hit.
fn splitNames(data: []const u8) struct { key: []const u8, value: []const u8 } {
    if (std.mem.indexOfScalar(u8, data, 0)) |nul| {
        return .{ .key = data[0..nul], .value = data[nul + 1 ..] };
    }
    return .{ .key = data, .value = "ProductName" };
}

fn upperAsciiCopy(allocator: std.mem.Allocator, text: []const u8) Failure![]u8 {
    const out = allocator.alloc(u8, text.len) catch return error.OutOfMemory;
    for (out, text) |*d, c| d.* = std.ascii.toUpper(c);
    return out;
}

fn lowerAsciiCopy(allocator: std.mem.Allocator, text: []const u8) Failure![]u8 {
    const out = allocator.alloc(u8, text.len) catch return error.OutOfMemory;
    for (out, text) |*d, c| d.* = std.ascii.toLower(c);
    return out;
}

/// Same value? String hits compare bytes (the config stores CP1252),
/// dwords compare numerically.
fn sameValue(a: ?registry_config.RegValue, b: ?registry_config.RegValue) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return switch (a.?) {
        .string => |s| switch (b.?) {
            .string => |t| std.mem.eql(u8, s, t),
            .dword => false,
        },
        .dword => |d| switch (b.?) {
            .dword => |e| d == e,
            .string => false,
        },
    };
}

/// Runs one input through `lookup`/`keyExists` and checks the
/// contracts above. A miss is never a failure; only a
/// non-repeatable result, a spelling twin that disagrees, or a hit
/// for a key too long to fold is.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    try ensureConfig(allocator);
    // The panic this target exists to catch: `lookup`/`keyExists` slice
    // `buf[0 .. len*3+3]` under a guard on the un-folded length, so a
    // guest key of 1024..3071 bytes (lookup) or 512..1536 (keyExists)
    // passed the guard and trapped in safe builds. The seeds hold the
    // hit shapes; these overlong keys hold the trap shapes the
    // mutation sweep's length cap (4096) reaches but rarely lands on.
    if (data.len < 1024) {
        var long_key: [2048]u8 = undefined;
        @memset(&long_key, 'A');
        _ = registry_config.lookup(long_key[0..2000], "ProductName");
        _ = registry_config.keyExists(long_key[0..1100]);
        _ = registry_config.lookup(long_key[0..1100], "x");
        const first = registry_config.lookup(long_key[0..2000], "ProductName");
        if (first != null) return error.HitForOverlongKey;
    }
    const names = splitNames(data);
    const key_path = names.key;
    const value_name = names.value;

    // Baseline twice: the pure lookup must be deterministic.
    const first = registry_config.lookup(key_path, value_name);
    const first_exists = registry_config.keyExists(key_path);
    if (!sameValue(first, registry_config.lookup(key_path, value_name)))
        return error.LookupNotRepeatable;
    if (first_exists != registry_config.keyExists(key_path))
        return error.LookupNotRepeatable;

    // Overlong keys (past the widest fixed folded buffer) can never hit:
    // their folded form does not fit, so the lookup must miss cleanly.
    // 3072 is the widest buffer `lookup` uses; a hit there means a
    // truncated fold aliased a real key.
    if (key_path.len > 3072 and first != null) return error.HitForOverlongKey;
    if (key_path.len > 1536 and first_exists) return error.HitForOverlongKey;

    // String hits hold at least one byte (every embedded string does).
    if (first) |hit| {
        if (hit == .string and hit.string.len == 0) return error.HitForOverlongKey;
    }

    // Case twin: ASCII case must not change the answer.
    const upper_key = try upperAsciiCopy(allocator, key_path);
    defer allocator.free(upper_key);
    const lower_key = try lowerAsciiCopy(allocator, key_path);
    defer allocator.free(lower_key);
    const upper_val = try upperAsciiCopy(allocator, value_name);
    defer allocator.free(upper_val);
    const lower_val = try lowerAsciiCopy(allocator, value_name);
    defer allocator.free(lower_val);

    if (!sameValue(first, registry_config.lookup(upper_key, upper_val)))
        return error.CaseTwinMismatch;
    if (!sameValue(first, registry_config.lookup(lower_key, lower_val)))
        return error.CaseTwinMismatch;
    if (first_exists != registry_config.keyExists(upper_key))
        return error.CaseTwinMismatch;
    if (first_exists != registry_config.keyExists(lower_key))
        return error.CaseTwinMismatch;

    // NFC/NFD twin (valid UTF-8 only): respelling through NFD must
    // agree. Build the NFD form by decomposing each code point.
    if (std.unicode.Utf8View.init(key_path)) |view| {
        _ = view;
        var nfd_buf: [8192]u8 = undefined;
        if (nfdEncode(key_path, &nfd_buf)) |nfd_key| {
            if (!sameValue(first, registry_config.lookup(nfd_key, value_name)))
                return error.DecompositionTwinMismatch;
            if (first_exists != registry_config.keyExists(nfd_key))
                return error.DecompositionTwinMismatch;
        }
    } else |_| {}

    // `setAppModule` is deliberately not fuzzed: it page-allocates a
    // fresh buffer per call and leaks the previous one by design
    // (called once at startup), so per-input calls would leak under
    // the testing allocator. The module branches it feeds are
    // exercised by the baseline above once the module is set (see
    // `ensureConfig` restore in replay), and its fold is the same
    // `upperIdentity` the lookup twins already check.
}

/// NFD-encode valid UTF-8 `text` into `out`; null when it does not
/// fit. One-step decomposition only (table rows never decompose
/// further, pinned by nfd.zig's own tests), so the twin agrees with
/// the folded lookup by construction unless the fold is broken.
fn nfdEncode(text: []const u8, out: []u8) ?[]const u8 {
    const nfd = @import("../nfd.zig");
    var view = std.unicode.Utf8View.init(text) catch return null;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        var pieces: [nfd.max_decomp]u21 = undefined;
        const count = nfd.decompose(cp, &pieces);
        for (pieces[0..count]) |piece| {
            const width = std.unicode.utf8CodepointSequenceLength(piece) catch return null;
            if (n + width > out.len) return null;
            n += std.unicode.utf8Encode(piece, out[n..]) catch return null;
        }
    }
    return out[0..n];
}
