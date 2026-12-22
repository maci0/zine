//! Shared Win32 API stubs and memory management utilities.
//!
//! This module provides common functionality used across multiple Win32 DLL
//! implementations, including a shared guest heap allocator and generic
//! no-op stubs for unimplemented APIs.

const std = @import("std");
const builtin = @import("builtin");
const trace = @import("../trace.zig");

/// Generic stub functions for unimplemented Win32 APIs.
/// These are variadic no-op stubs that accept N arguments and return 0.
/// Used as placeholders in DLL export tables when a function hasn't been
/// implemented yet but needs a valid entry point.
const w32cc = @import("../calling_convention.zig");
const x86_memory = @import("../x86/memory.zig");
const text_utils = @import("../text_utils.zig");

/// Spawn handler for WASM mode. Set by wasm_main.zig.
/// Called by _spawnvp to load and execute a child PE in-process.
/// Args: (exe_path, argv_ptr) → exit code, or null if not supported.
pub var spawn_handler: ?*const fn ([]const u8, usize) i32 = null;

/// KERNEL32 CreateThread, published by `win32/kernel32.zig` at registration.
/// MSVCRT's `_beginthreadex` wraps CreateThread; reaching it through this
/// slot keeps `msvcrt/process.zig` from importing `kernel32/process.zig`
/// (the last stub-to-stub edge between the two process modules). Args mirror
/// CreateThread's, minus the thread-attributes argument the CRT passes as 0:
/// (stack_size, start_address, parameter, creation_flags, thread_id) ->
/// thread handle, 0 on failure. Null until registered; `_beginthreadex`
/// then fails the way CreateThread failure is reported (0).
pub var create_thread_handler: ?*const fn (stack_size: usize, start_address: usize, parameter: usize, creation_flags: u32, thread_id: usize) usize = null;

/// When non-null, ExitProcess stores the code here instead of calling
/// std.process.exit. Used by the WASM spawn handler so a child PE's
/// ExitProcess doesn't kill the entire WASM process.
pub var child_exit_code: ?*i32 = null;

/// When non-null, points to the CPU that should be halted when
/// ExitProcess/exit is called in child-process mode.
pub var child_cpu: ?*@import("../x86/cpu.zig").Cpu = null;

/// Shared guest memory reference lives in x86/memory.zig (`guest_memory`),
/// set by wasm_main.zig at startup. When non-null, stubs use guest-heap
/// allocation so addresses stay within the GuestMemory range.
/// Shared SMC JIT Cache Invalidation Callback.
/// Triggered during execution rights modification (e.g. VirtualProtect or FlushInstructionCache).
pub var smc_invalidate_cache: ?*const fn () callconv(.c) void = null;

const runtime = @import("../runtime.zig");

const heap_chunk_size: usize = 16 * 1024 * 1024; // 16 MB per chunk
const heap_free_cap: usize = 4096;
/// Per-class free stacks: classes 0..11 pop/push in O(1) at their own
/// cursor; class 12 (overflow) holds exact-size entries scanned linearly.
var heap_free_ptrs: [heap_free_cap]?[*]u8 = @as([heap_free_cap]?[*]u8, @splat(null));
var heap_free_sizes: [heap_free_cap]usize = @as([heap_free_cap]usize, @splat(0));
/// Stack cursors for classes 0..11, and the overflow scan bound for
/// class 12 (`heap_free_overflow_count` pop/pushes there).
var heap_free_class_counts: [12]usize = @splat(0);
var heap_free_overflow_count: usize = 0;
var heap_free_pos: usize = 0;
/// Overflow entries start here; classes 0..11 occupy `cap/13` slots each
/// (315 * 13 = 4095, one spare) so the per-class bound is structural:
/// a push to a full class evicts its own oldest slot, never another
/// class's. Overflow gets the same share.
const heap_free_per_class: usize = heap_free_cap / 13;
fn heapFreeClassBase(cls: usize) usize {
    return cls * heap_free_per_class;
}

/// Size classes over the pooled blocks above: class `c < 12` covers
/// `(8 << c, 8 << (c+1)]` bytes (class 12 is overflow, exact-size
/// only). Blocks are pooled at their *class* size — freed blocks round
/// up, allocations round up, and the bump carve is the class size.
/// One stack per class (`heap_free_stacks`), so a lookup pops its own
/// class in O(1): the flat table it replaced scanned all 4096 slots on
/// every alloc, hit or miss (Delphi FastMM churn). The overflow class
/// keeps an exact-size scan, but only over its own entries. Indexing
/// is by `total >> 3` class bits of the 8-byte-aligned size; see
/// `heapFreeClass`.
const heap_free_class_count: usize = 13;

inline fn heapFreeClass(aligned: usize) usize {
    if (aligned <= 8) return 0;
    const bit = @bitSizeOf(usize) - 1 - @clz(aligned -% 1);
    const cls = bit -% 2;
    return if (cls >= heap_free_class_count) heap_free_class_count - 1 else @intCast(cls);
}

inline fn heapClassSize(cls: usize) usize {
    return @as(usize, 8) << @intCast(cls);
}
var heap_base: ?[*]u8 = null;
var heap_pos: usize = 0;
var heap_cap: usize = 0;

/// Guards the bump-allocator cursor above. Every guest thread reaches
/// `heapAlloc` through malloc/strdup, and `pos += aligned` is a
/// read-modify-write: two threads allocating at once both read the same `pos`
/// and are handed the same address, so the two blocks alias and the guest
/// overwrites live data. The critical section covers only the cursor and the
/// new-chunk mapping, and no allocation path takes another lock inside it.
var heap_mutex: runtime.Mutex = .{};

// Guest VirtualAlloc allocations use a separate address range from the
// zine internal heap to prevent Delphi's FastMM from confusing them.
var next_alloc_hint: usize = 0x02000000;

/// Guards `next_alloc_hint` and `internal_heap_hint`, whose increments are
/// the same read-modify-write as the bump cursor: unsynchronized, two threads
/// get one 64KB range and the second mapping lands on the first.
var hint_mutex: runtime.Mutex = .{};

/// Returns a 64KB aligned memory address hint for allocations.
///
/// Used by both MSVCRT (malloc, strdup, getenv) and kernel32 (HeapAlloc,
/// GlobalAlloc, VirtualAlloc) stubs. On WASM, all allocations go through
/// the guest heap bump allocator; on native x86-64, we pre-allocate large
/// chunks at low addresses so guest 32-bit code can address them.
///
/// Keeps a rolling hint for 64KB aligned allocations to satisfy Windows memory assumptions.
/// Implementation status: Partially implemented
pub fn get_aligned_hint(size: usize) usize {
    hint_mutex.lock();
    defer hint_mutex.unlock();
    const hint = next_alloc_hint;
    const aligned_size = (size + 0xFFFF) & ~@as(usize, 0xFFFF);
    next_alloc_hint += aligned_size;
    return hint;
}

// Internal heap uses a separate address range from guest VirtualAlloc regions.
// NOTE: Guest args (ensureGuestArgs) maps 256KB at 0x50000000, so we must
// start AFTER that range to avoid heapAlloc overwriting argv/envp arrays.
// BUT MSVC (c1.dll) statically subtracts memory bounds, so we MUST place
// this close to VirtualAlloc (0x02000000) or it will mistakenly trigger C1076.
var internal_heap_hint: usize = 0x03000000;

/// Reserves a zeroed chunk for the internal bump heap. Chunks are never
/// released, matching the lifetime of the process-wide bump allocator.
///
/// Native Linux hosts and WASM map the chunk at a fixed low address so 32-bit
/// guest code can reach it. A Windows-target stub DLL (-Ddll=...) is loaded by
/// a real Windows process, where the platform backend has no POSIX mmap and
/// the pointer only has to stay valid, so it takes the page allocator.
fn allocHeapChunk(size: usize) ?[]align(4096) u8 {
    if (comptime builtin.target.os.tag == .windows) {
        return @alignCast(std.heap.page_allocator.alloc(u8, size) catch null);
    }
    const plt = @import("../platform.zig");
    const hint = blk: {
        hint_mutex.lock();
        defer hint_mutex.unlock();
        const h = internal_heap_hint;
        internal_heap_hint += (size + 0xFFFF) & ~@as(usize, 0xFFFF);
        break :blk h;
    };
    return plt.mmap(@ptrFromInt(hint), size, false, -1, 0, false, false) catch null;
}

fn heapAlloc(size: usize) ?[*]u8 {
    heap_mutex.lock();
    defer heap_mutex.unlock();
    const aligned = (size + 7) & ~@as(usize, 7); // 8-byte align
    const cls = heapFreeClass(aligned);
    const want = if (cls < heap_free_class_count - 1) heapClassSize(cls) else aligned;
    if (cls < heap_free_class_count - 1) {
        const base = heapFreeClassBase(cls);
        if (heap_free_class_counts[cls] > 0) {
            heap_free_class_counts[cls] -= 1;
            const idx = base + heap_free_class_counts[cls];
            const p = heap_free_ptrs[idx].?;
            heap_free_ptrs[idx] = null;
            @memset(p[0..want], 0);
            return p;
        }
    } else {
        const base = heapFreeClassBase(heap_free_class_count - 1);
        var i: usize = 0;
        while (i < heap_free_overflow_count) : (i += 1) {
            if (heap_free_sizes[base + i] == want) {
                const p = heap_free_ptrs[base + i].?;
                const last = heap_free_overflow_count - 1;
                heap_free_ptrs[base + i] = heap_free_ptrs[base + last];
                heap_free_sizes[base + i] = heap_free_sizes[base + last];
                heap_free_overflow_count -= 1;
                @memset(p[0..want], 0);
                return p;
            }
        }
    }
    if (heap_base == null or heap_pos + want > heap_cap) {
        const chunk_size = @max(want + 4096, heap_chunk_size);
        const mem = allocHeapChunk(chunk_size) orelse return null;
        // Native anonymous mmap returns OS demand-zeroed pages; only WASM
        // (which recycles linear memory) needs an explicit memset here.
        if (comptime @import("../platform.zig").is_wasm) @memset(mem, 0);
        heap_base = mem.ptr;
        heap_pos = 0;
        heap_cap = chunk_size;
    }
    const ptr = heap_base.? + heap_pos;
    heap_pos += want;
    return ptr;
}

fn heapFreeToList(base_ptr: [*]u8, size: usize) void {
    const aligned = (size + 7) & ~@as(usize, 7);
    if (aligned == 0) return;
    const cls = heapFreeClass(aligned);
    const stored = if (cls < heap_free_class_count - 1) heapClassSize(cls) else aligned;
    heap_mutex.lock();
    defer heap_mutex.unlock();
    const cls_base = heapFreeClassBase(cls);
    if (cls < heap_free_class_count - 1) {
        if (heap_free_class_counts[cls] < heap_free_per_class) {
            const idx = cls_base + heap_free_class_counts[cls];
            heap_free_ptrs[idx] = base_ptr;
            heap_free_sizes[idx] = stored;
            heap_free_class_counts[cls] += 1;
        } else {
            // Class full: evict its oldest slot (ring), losing only that
            // block's reuse claim, never another class's entries.
            const evict = cls_base + (heap_free_pos % heap_free_per_class);
            heap_free_ptrs[evict] = base_ptr;
            heap_free_sizes[evict] = stored;
            heap_free_pos += 1;
        }
    } else {
        if (heap_free_overflow_count < heap_free_per_class) {
            const idx = cls_base + heap_free_overflow_count;
            heap_free_ptrs[idx] = base_ptr;
            heap_free_sizes[idx] = stored;
            heap_free_overflow_count += 1;
        } else {
            const evict = cls_base + (heap_free_pos % heap_free_per_class);
            heap_free_ptrs[evict] = base_ptr;
            heap_free_sizes[evict] = stored;
            heap_free_pos += 1;
        }
    }
}

/// Return a `raw_alloc` block for exact-size reuse. On WASM the block
/// lives in guest memory; its header (size at -8) and address translate
/// back to guest VA. Unknown/misaligned pointers are ignored.
pub fn raw_free(ptr: *anyopaque) void {
    if (x86_memory.guest_memory) |gmem| {
        const host = @intFromPtr(ptr);
        if (host < 8) return;
        const header_ptr = host - 8;
        const base = @intFromPtr(gmem.base.ptr);
        if (header_ptr < base or header_ptr >= base + gmem.base.len) return;
        const size = @as(*const usize, @ptrCast(@alignCast(@as([*]const u8, @ptrFromInt(header_ptr))))).*;
        const guest_va = gmem.base_addr +% @as(u32, @intCast(header_ptr - base));
        // guestAlloc was called with size+16 (the 8-byte header reservation
        // plus raw_alloc's own +16 in its clamp); free that whole block.
        gmem.guestFreeSized(guest_va, @intCast(@min(size + 16, 0xFFFFFFFF)));
        return;
    }
    const p = @as([*]u8, @ptrCast(ptr));
    if (@intFromPtr(p) < 8) return;
    const hdr = @as(*const usize, @ptrCast(@alignCast(p - 8)));
    heapFreeToList(p - 8, hdr.* + 8);
}

/// Allocates memory from the shared guest heap.
///
/// On WASM, it uses the guest heap allocator to keep addresses in range and
/// returns a guest virtual address. On native, it bump-allocates from a
/// low-address heap.
///
/// Implementation status: Partially implemented
pub fn raw_alloc(size: usize) ?*anyopaque {
    const actual_size = if (size == 0) @as(usize, 64) else size;
    if (actual_size > 0xFFFFFFFF - 16) return null;

    // On WASM: use guest heap allocator to keep addresses in range.
    // Return a guest virtual address (not a host pointer) so the x86
    // interpreter's address translation works correctly.
    if (x86_memory.guest_memory) |gmem| {
        // Clamp in 64-bit math: a guest size near usize max must fail the
        // allocation, not overflow the +16 header reservation.
        const alloc_size: u32 = @intCast(@min(@as(u64, actual_size) + 16, 0xFFFFFFFF));
        const addr = gmem.guestAlloc(alloc_size);
        if (addr == 0) return null;
        gmem.write32(addr, @intCast(actual_size));
        gmem.write32(addr +% 4, 0);
        // Translate the guest virtual address into a Host pointer so native @memcpy works.
        // It will automatically be translated back to a Guest address when returning via env.zig toU32.
        const host_addr = @intFromPtr(gmem.base.ptr) + (addr - gmem.base_addr) + 8;
        return @ptrFromInt(host_addr);
    }

    // Native: bump-allocate from low-address heap
    const total = actual_size + 8;
    const ptr = heapAlloc(total) orelse {
        trace.print("[CRITICAL] raw_alloc({d}) -> heapAlloc failed!\n", .{actual_size});
        return null;
    };
    const header = @as(*usize, @ptrCast(@alignCast(ptr)));
    header.* = actual_size;
    return @ptrCast(ptr + 8);
}

/// Host dynamic-loader variables a spawned child must never inherit: a
/// guest `putenv("LD_PRELOAD=...")` forwarded through CreateProcessA or
/// _spawnvp would load a guest library into the fresh child's host process
/// before it starts, escaping the guest/host boundary. Case-insensitive,
/// like every Windows env lookup, so a differently-cased spelling in either
/// the host block or the guest override table is dropped too.
///
/// Loader control is not only the dynamic linker's own prefixes. A
/// spawned child's C library and runtimes honour their own variables
/// before `main`: glibc `GLIBC_TUNABLES` (e.g. `glibc.rtld.optional_static_tls`,
/// `glibc.malloc.mxfast`) and `MALLOC_*`/`MALLOC_CHECK_` tune allocator
/// and loader behaviour; `LOCPATH`/`LANGUAGE`/`NLSPATH` and the iconv
/// `GCONV_PATH` (not an `LD_` name; `LD_DEBUG_OUTPUT` covers the write
/// side) name files the C library loads; `LOCALDOMAIN`,
/// `RESOLV_HOST_CONF`, and `HOSTALIASES` redirect name resolution to
/// guest-chosen files; `OPENSSL_CONF`/`SSL_CERT_FILE`/`SSL_CERT_DIR`
/// (and the generic `*_CONF`/`*_CERT_FILE` TLS knobs) point a TLS stack
/// at guest files; and language runtimes load code from `PYTHON*`,
/// `NODE_OPTIONS`/`NODE_PATH`, `PERL5*`/`PERL5OPT`, `RUBYLIB`/`RUBYOPT`,
/// `JAVA_TOOL_OPTIONS`/`_JAVA_OPTIONS`/`JDK_JAVA_OPTIONS`, plus the
/// `GIT_*` exec overrides (`GIT_EXEC_PATH`, `GIT_SSH`, `GIT_CONFIG`,
/// `GIT_DIR`, …) a spawned git would obey. Every one of those is a
/// pre-`main` code/file load in the child, so a guest `putenv` naming
/// one must not ride along either — the child is a fresh zine, and no
/// such name is its guest's to set; the same reasoning already filters
/// the child env by the `ZINE_` prefix.
///
/// The filter is therefore prefix-first (`LD_`/`DYLD_`/`MALLOC_`/
/// `GLIBC_`/`PYTHON`/`PERL5`/`RUBY`/`_JAVA`/`JDK_JAVA`/`GIT_`/`SSL_`/
/// `OPENSSL_`), not a name list. An exact list silently misses the
/// loader knobs it did not name — `LD_PROFILE` and `LD_USE_LD_SO` load
/// a library, `LD_ORIGIN_PATH` feeds `$ORIGIN` expansion — and a future
/// loader variable would inherit the wide grant until someone
/// remembered to add it. Names with no prefix family (`GCONV_PATH`,
/// `LOCPATH`, `NLSPATH`, `LANGUAGE`, `LOCALDOMAIN`, `RESOLV_HOST_CONF`,
/// `HOSTALIASES`, `NODE_OPTIONS`, `NODE_PATH`, `JAVA_TOOL_OPTIONS`,
/// `TMPDIR`) are listed exactly; `TMPDIR` is included because allocator
/// and runtime temp-file creation honours it, letting a guest redirect
/// a child's scratch files into a guest directory.
pub fn isHostLoaderVar(key: []const u8) bool {
    const prefixes = [_][]const u8{
        "LD_",         "DYLD_",    "MALLOC_", "GLIBC_",
        "PYTHON",      "PERL5",    "PERL_",   "RUBY",
        "_JAVA",       "JDK_JAVA", "GIT_",    "SSL_",
        "OPENSSL_",    "CURL_",    "WGET_",   "RESOLV_",
        "HOSTALIASES",
    };
    for (prefixes) |p| {
        if (std.ascii.startsWithIgnoreCase(key, p)) return true;
    }
    const exact = [_][]const u8{
        "GCONV_PATH",       "LOCPATH",     "NLSPATH",
        "LANGUAGE",         "LOCALDOMAIN", "RESOLV_HOST_CONF",
        "NODE_OPTIONS",     "NODE_PATH",   "JAVA_TOOL_OPTIONS",
        "JDK_JAVA_OPTIONS", "TMPDIR",
    };
    for (exact) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return true;
    }
    return false;
}

test "isHostLoaderVar drops loader names case-insensitively" {
    try std.testing.expect(isHostLoaderVar("LD_PRELOAD"));
    try std.testing.expect(isHostLoaderVar("ld_preload"));
    try std.testing.expect(isHostLoaderVar("DyLd_InSeRt_LiBrArIeS"));
    try std.testing.expect(isHostLoaderVar("LD_LIBRARY_PATH"));
    // Unlisted loader knobs drop too: an exact-name list is how
    // LD_PROFILE/LD_USE_LD_SO/DYLD_ROOT_PATH reach a child by default.
    try std.testing.expect(isHostLoaderVar("LD_PROFILE"));
    try std.testing.expect(isHostLoaderVar("LD_USE_LD_SO"));
    try std.testing.expect(isHostLoaderVar("DYLD_ROOT_PATH"));
    try std.testing.expect(isHostLoaderVar("DYLD_FALLBACK_FRAMEWORK_PATH"));
    try std.testing.expect(isHostLoaderVar("GCONV_PATH"));
    try std.testing.expect(!isHostLoaderVar("LD"));
    try std.testing.expect(!isHostLoaderVar("PATH"));
    try std.testing.expect(!isHostLoaderVar("ZINE_SEED"));
    try std.testing.expect(!isHostLoaderVar("GCONV_PATHX"));
    // Non-LD_ loader/runtime knobs a spawned child obeys before main:
    // glibc tunables, locale/iconv paths, resolver redirects, TLS config,
    // and language-runtime code-load / exec-override variables.
    try std.testing.expect(isHostLoaderVar("GLIBC_TUNABLES"));
    try std.testing.expect(isHostLoaderVar("MALLOC_CHECK_"));
    try std.testing.expect(isHostLoaderVar("malloc_arena_max"));
    try std.testing.expect(isHostLoaderVar("LOCPATH"));
    try std.testing.expect(isHostLoaderVar("LANGUAGE"));
    try std.testing.expect(isHostLoaderVar("LOCALDOMAIN"));
    try std.testing.expect(isHostLoaderVar("RESOLV_HOST_CONF"));
    try std.testing.expect(isHostLoaderVar("HOSTALIASES"));
    try std.testing.expect(isHostLoaderVar("OPENSSL_CONF"));
    try std.testing.expect(isHostLoaderVar("SSL_CERT_FILE"));
    try std.testing.expect(isHostLoaderVar("PYTHONPATH"));
    try std.testing.expect(isHostLoaderVar("PYTHONSTARTUP"));
    try std.testing.expect(isHostLoaderVar("NODE_OPTIONS"));
    try std.testing.expect(isHostLoaderVar("NODE_PATH"));
    try std.testing.expect(isHostLoaderVar("_JAVA_OPTIONS"));
    try std.testing.expect(isHostLoaderVar("JAVA_TOOL_OPTIONS"));
    try std.testing.expect(isHostLoaderVar("PERL5OPT"));
    try std.testing.expect(isHostLoaderVar("RUBYLIB"));
    try std.testing.expect(isHostLoaderVar("GIT_SSH_COMMAND"));
    try std.testing.expect(isHostLoaderVar("GIT_CONFIG_GLOBAL"));
    try std.testing.expect(isHostLoaderVar("TMPDIR"));
    // Ordinary guest variables keep passing: names that merely resemble
    // a family must not be dropped (prefix match folds case, but the
    // family itself must be present).
    try std.testing.expect(!isHostLoaderVar("TMP"));
    try std.testing.expect(!isHostLoaderVar("TEMP"));
    try std.testing.expect(!isHostLoaderVar("PERL"));
    try std.testing.expect(!isHostLoaderVar("GIT"));
    try std.testing.expect(!isHostLoaderVar("JAVA_HOME"));
    try std.testing.expect(!isHostLoaderVar("SSL"));
    try std.testing.expect(!isHostLoaderVar("MY_PYTHON_APP"));
}

/// --- getenv result cache (shared by MSVCRT and KERNEL32) ---
/// Lives here, below both stub modules, because KERNEL32's
/// SetEnvironmentVariableA must invalidate this cache on every write and
/// MSVCRT's getenv fills it. When the table lived in `msvcrt/process.zig`,
/// kernel32/process.zig importing `invalidateEnvCache` from there closed a
/// cycle with msvcrt/process.zig's `_beginthreadex` -> CreateThread edge.
/// Both stub modules reach the cache through this module instead.
/// One cached getenv result. raw_alloc never frees, so a guest that looks a
/// name up per file (the compiler's include search does) would otherwise grow
/// the heap by the value's length on every call. The pointer is stable until
/// putenv changes the name, which is the CRT contract: the guest may keep it
/// until the next putenv of that name.
const EnvCacheEntry = struct {
    name: []const u8,
    value: [*:0]u8,
};

/// Names a guest looks up repeatedly (PATH, INCLUDE, LIB, TMP, TEMP) plus
/// room for a few more. Past the cap the oldest entry is replaced, so the
/// table itself cannot grow.
const env_cache_cap = 16;
var env_cache: [env_cache_cap]EnvCacheEntry = undefined;
var env_cache_len: usize = 0;
var env_cache_next: usize = 0;
/// Guards the cache table above: getenv/putenv/SetEnvironmentVariableA run
/// on any guest thread, and an unsynchronized insert is check-then-act on
/// `env_cache_len` — two threads both claim the same slot and one entry
/// overwrites the other. Held only for table ops; the raw_alloc copy is made
/// before taking it (thread-safe via heap_mutex) so no alloc happens under it
/// except the eviction raw_free, whose lock order (cache -> heap) already
/// holds elsewhere and never inverts.
var env_cache_mutex: runtime.Mutex = .{};

/// Drops the cached copy of `name`, if any. putenv and SetEnvironmentVariableA
/// must call this: the cached pointer would otherwise keep answering with the
/// value it replaced. Names are CP1252 bytes (the A APIs), so the match goes
/// through `eqlIgnoreCaseName`, whose CP1252 fallback folds 0xC9/0xE9 alike;
/// ASCII-only folding left a cached accented name answering under the wrong
/// spelling after the other spelling was set.
pub fn invalidateEnvCache(name: []const u8) void {
    env_cache_mutex.lock();
    defer env_cache_mutex.unlock();
    var i: usize = 0;
    while (i < env_cache_len) : (i += 1) {
        if (!text_utils.eqlIgnoreCaseName(env_cache[i].name, name)) continue;
        // Free the cached copy before dropping the entry: raw_alloc blocks
        // otherwise leak on every putenv of a cached name, growing the
        // guest heap by the value's length per change.
        raw_free(@ptrCast(env_cache[i].value));
        env_cache_len -= 1;
        if (i != env_cache_len) env_cache[i] = env_cache[env_cache_len];
        return;
    }
}

pub fn cachedEnv(name: []const u8) ?[*:0]u8 {
    env_cache_mutex.lock();
    defer env_cache_mutex.unlock();
    for (env_cache[0..env_cache_len]) |entry| {
        if (text_utils.eqlIgnoreCaseName(entry.name, name)) return entry.value;
    }
    return null;
}

/// Copies `value` once and remembers it under `name`. A later lookup of the
/// same name returns the same pointer. Re-caching a name already held with
/// the same value returns the existing pointer without a second copy or a
/// second slot, so a retry of the same lookup (two guest threads missing
/// the cache together, or a repeat after an ambiguous failure) is
/// indistinguishable from running it once.
pub fn cacheEnv(name: []const u8, value: []const u8) ?[*:0]u8 {
    env_cache_mutex.lock();
    for (env_cache[0..env_cache_len]) |entry| {
        if (text_utils.eqlIgnoreCaseName(entry.name, name) and
            std.mem.eql(u8, std.mem.sliceTo(entry.value, 0), value))
        {
            env_cache_mutex.unlock();
            return entry.value;
        }
    }
    env_cache_mutex.unlock();

    const ptr = @as([*]u8, @ptrCast(raw_alloc(value.len + 1) orelse return null));
    @memcpy(ptr[0..value.len], value);
    ptr[value.len] = 0;

    env_cache_mutex.lock();
    defer env_cache_mutex.unlock();
    // A racing thread may have cached this name+value while raw_alloc ran.
    const slot = blk: {
        for (env_cache[0..env_cache_len]) |entry| {
            if (text_utils.eqlIgnoreCaseName(entry.name, name) and
                std.mem.eql(u8, std.mem.sliceTo(entry.value, 0), value))
            {
                raw_free(ptr);
                return entry.value;
            }
        }
        break :blk if (env_cache_len < env_cache_cap) blk2: {
            const i = env_cache_len;
            env_cache_len += 1;
            break :blk2 i;
        } else blk3: {
            const i = env_cache_next;
            env_cache_next = (env_cache_next + 1) % env_cache_cap;
            // Evicted copy goes back to the recycling pool instead of leaking:
            // a guest cycling more than env_cache_cap distinct names (include
            // search does) otherwise grows the heap one value per lookup forever.
            raw_free(@ptrCast(env_cache[i].value));
            break :blk3 i;
        };
    };
    env_cache[slot] = .{ .name = name, .value = @ptrCast(ptr) };
    return @ptrCast(ptr);
}

/// Test-only save/restore for the cache table above, so the putenv/getenv
/// test in `msvcrt/process.zig` can snapshot and restore it without reaching
/// into this module's private state.
pub fn saveEnvCacheForTest() EnvCacheState {
    return .{ .entries = env_cache, .len = env_cache_len, .next = env_cache_next };
}

pub fn restoreEnvCacheForTest(state: EnvCacheState) void {
    env_cache = state.entries;
    env_cache_len = state.len;
    env_cache_next = state.next;
}

pub const EnvCacheState = struct {
    entries: [env_cache_cap]EnvCacheEntry,
    len: usize,
    next: usize,
};

/// Convert a HOST pointer (as returned by raw_alloc on WASM) into the guest
/// virtual address that x86 guest code should receive. This is the inverse of
/// trace.addr(). On native, guest addresses ARE host addresses, so this is
/// the identity function.
///
/// Use it for stubs whose return type is `usize`: the thunk layer only
/// reverse-translates TYPED pointer returns, so a `usize`-returning stub must
/// hand back a guest VA itself or the guest dereferences a host address.
pub const hostToGuest = x86_memory.hostToGuest;

/// Reallocates memory from the shared guest heap.
///
/// If `old_ptr` is null, this is equivalent to `raw_alloc`.
///
/// Implementation status: Partially implemented
pub fn raw_realloc(old_ptr: ?*anyopaque, new_size: usize) ?*anyopaque {
    if (new_size == 0) return null;
    if (old_ptr == null) return raw_alloc(new_size);

    // On WASM with guest heap: alloc + copy via guest memory (we don't free).
    // Pointers are guest virtual addresses, not host pointers.
    if (x86_memory.guest_memory) |gmem| {
        const old_host = @intFromPtr(old_ptr.?);
        const old_guest_va = @as(u32, @truncate(old_host - @intFromPtr(gmem.base.ptr))) + gmem.base_addr;
        const old_size = gmem.read32(old_guest_va -% 8);

        const new_mem = raw_alloc(new_size) orelse return null;
        const new_host = @intFromPtr(new_mem);
        const new_guest_va = @as(u32, @truncate(new_host - @intFromPtr(gmem.base.ptr))) + gmem.base_addr;
        const copy_len = @min(old_size, @as(u32, @intCast(@min(new_size, 0xFFFFFFFF))));

        // Copy data through guest memory translation
        const old_offset = old_guest_va -% gmem.base_addr;
        const new_offset = new_guest_va -% gmem.base_addr;
        if (old_offset + copy_len <= gmem.base.len and new_offset + copy_len <= gmem.base.len) {
            const src = gmem.base[old_offset..][0..copy_len];
            const dst = gmem.base[new_offset..][0..copy_len];
            @memcpy(dst, src);
        }
        // Realloc moves the block: free the old one (size + 16, as raw_free
        // does) or a guest realloc loop advances the bump cursor forever.
        gmem.guestFreeSized(old_guest_va -% 8, @intCast(@min(@as(u64, old_size) + 16, 0xFFFFFFFF)));
        return new_mem;
    }

    const old_u8_ptr = @as([*]u8, @ptrCast(old_ptr.?)) - 8;
    const old_header = @as(*usize, @ptrCast(@alignCast(old_u8_ptr)));
    const old_size = old_header.*;

    const new_mem = heapAlloc(new_size + 8) orelse return null;
    const new_header = @as(*usize, @ptrCast(@alignCast(new_mem)));
    new_header.* = new_size;

    const copy_len = @min(old_size, new_size);
    const old_data = @as([*]u8, @ptrCast(old_ptr.?));
    const new_data = new_mem + 8;
    @memcpy(new_data[0..copy_len], old_data[0..copy_len]);

    // Realloc moves the block: return the old one to the free list (8-byte
    // header + payload, as raw_free does) or every realloc leaks its block.
    heapFreeToList(old_u8_ptr, old_size + 8);
    return @ptrCast(new_data);
}

/// Shared tracing logic for all stubs. Must be `inline` so that
/// `@returnAddress()` resolves to the caller of the stub, not this helper.
inline fn traceStub(comptime n: comptime_int) void {
    if (trace.enable_tracing) {
        const x86_thunks = @import("../x86/thunks.zig");
        const ret_addr = @returnAddress();
        const label = "generic " ++ std.fmt.comptimePrint("stub{d}", .{n});
        if (x86_thunks.lookupUnresolvedName(ret_addr)) |name| {
            trace.print(label ++ " [{s}] called from {x}\n", .{ name, ret_addr });
        } else {
            // Try to read the call instruction before the return address
            // to find the IAT target (FF 15 xx xx xx xx = call [iat_addr])
            const ret_ptr: [*]const u8 = @ptrFromInt(ret_addr);
            const call_site = ret_ptr - 6; // FF 15 + 4 bytes
            if (call_site[0] == 0xFF and call_site[1] == 0x15) {
                const iat_addr = @as(*align(1) const u32, @ptrCast(call_site + 2)).*;
                // Read the function pointer from the IAT
                const func_ptr = @as(*align(1) const u32, @ptrFromInt(iat_addr)).*;
                // Try to find unresolved name from the IAT address
                if (x86_thunks.lookupUnresolvedName(iat_addr)) |name| {
                    trace.print(label ++ " [{s}] called from {x} (IAT=0x{x} -> 0x{x})\n", .{ name, ret_addr, iat_addr, func_ptr });
                } else {
                    trace.print(label ++ " called from {x} (IAT=0x{x} -> 0x{x})\n", .{ ret_addr, iat_addr, func_ptr });
                }
            } else {
                trace.print(label ++ " called from {x}\n", .{ret_addr});
            }
        }
    }
}

fn StubType(comptime argc: usize) type {
    return switch (argc) {
        0 => *const fn () callconv(w32cc.WINAPI) usize,
        1 => *const fn (usize) callconv(w32cc.WINAPI) usize,
        2 => *const fn (usize, usize) callconv(w32cc.WINAPI) usize,
        3 => *const fn (usize, usize, usize) callconv(w32cc.WINAPI) usize,
        4 => *const fn (usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        5 => *const fn (usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        6 => *const fn (usize, usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        7 => *const fn (usize, usize, usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        8 => *const fn (usize, usize, usize, usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        9 => *const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        10 => *const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(w32cc.WINAPI) usize,
        else => @compileError("max stub unsupported"),
    };
}

/// Generates a no-op Win32 API stub taking `argc` arguments returning 0.
pub fn stub_args(comptime argc: usize) StubType(argc) {
    return switch (argc) {
        0 => struct {
            pub fn f() callconv(w32cc.WINAPI) usize {
                traceStub(0);
                return 0;
            }
        }.f,
        1 => struct {
            pub fn f(a: usize) callconv(w32cc.WINAPI) usize {
                _ = a;
                traceStub(1);
                return 0;
            }
        }.f,
        2 => struct {
            pub fn f(a: usize, b: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b };
                traceStub(2);
                return 0;
            }
        }.f,
        3 => struct {
            pub fn f(a: usize, b: usize, c: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c };
                traceStub(3);
                return 0;
            }
        }.f,
        4 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d };
                traceStub(4);
                return 0;
            }
        }.f,
        5 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize, e: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d, e };
                traceStub(5);
                return 0;
            }
        }.f,
        6 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize, e: usize, f_arg: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d, e, f_arg };
                traceStub(6);
                return 0;
            }
        }.f,
        7 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize, e: usize, f_arg: usize, g: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d, e, f_arg, g };
                traceStub(7);
                return 0;
            }
        }.f,
        8 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize, e: usize, f_arg: usize, g: usize, h: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d, e, f_arg, g, h };
                traceStub(8);
                return 0;
            }
        }.f,
        9 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize, e: usize, f_arg: usize, g: usize, h: usize, i: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d, e, f_arg, g, h, i };
                traceStub(9);
                return 0;
            }
        }.f,
        10 => struct {
            pub fn f(a: usize, b: usize, c: usize, d: usize, e: usize, f_arg: usize, g: usize, h: usize, i: usize, j: usize) callconv(w32cc.WINAPI) usize {
                _ = .{ a, b, c, d, e, f_arg, g, h, i, j };
                traceStub(10);
                return 0;
            }
        }.f,
        else => @compileError("max stub unsupported"),
    };
}

/// Total pooled blocks across every class stack (test snapshot only;
/// production paths pop/push per class in O(1) and never scan this).
fn heapFreeTotal() usize {
    var total: usize = heap_free_overflow_count;
    for (heap_free_class_counts) |n| total += n;
    return total;
}

test "raw_realloc frees the old block for reuse" {
    if (x86_memory.guest_memory != null) return error.SkipZigTest;
    // Start from empty free lists: blocks pooled by earlier tests would let
    // the 64-byte realloc pop a recycled block (net count unchanged) or fill
    // the 32-byte class so the free evicts instead of pushing.
    heap_mutex.lock();
    const saved_ptrs = heap_free_ptrs;
    const saved_sizes = heap_free_sizes;
    const saved_counts = heap_free_class_counts;
    const saved_overflow = heap_free_overflow_count;
    const saved_pos = heap_free_pos;
    heap_free_ptrs = @splat(null);
    heap_free_sizes = @splat(0);
    heap_free_class_counts = @splat(0);
    heap_free_overflow_count = 0;
    heap_mutex.unlock();
    defer {
        heap_mutex.lock();
        heap_free_ptrs = saved_ptrs;
        heap_free_sizes = saved_sizes;
        heap_free_class_counts = saved_counts;
        heap_free_overflow_count = saved_overflow;
        heap_free_pos = saved_pos;
        heap_mutex.unlock();
    }

    heap_mutex.lock();
    const before = heapFreeTotal();
    heap_mutex.unlock();

    const a = raw_alloc(24) orelse return error.OutOfMemory;
    const a_ptr: [*]u8 = @ptrCast(a);
    @memset(a_ptr[0..24], 0xAB);

    // Growing realloc moves the block; the old 32-byte (header+payload)
    // block must land on the free list, not leak in the bump arena.
    const b = raw_realloc(a, 64) orelse return error.OutOfMemory;
    const b_ptr: [*]u8 = @ptrCast(b);
    try std.testing.expectEqual(@as(u8, 0xAB), b_ptr[0]);

    heap_mutex.lock();
    const after = heapFreeTotal();
    heap_mutex.unlock();
    try std.testing.expect(after > before);

    // The recycled block is handed out again for a same-size raw_alloc.
    const c = raw_alloc(24) orelse return error.OutOfMemory;
    try std.testing.expectEqual(@intFromPtr(c), @intFromPtr(a));
    raw_free(c);
    raw_free(b);
}
