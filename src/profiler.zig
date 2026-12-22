//! Lightweight profiling infrastructure for the x86 interpreter and JIT.
//!
//! Three counters, all behind a runtime `enabled` flag (zero overhead when off):
//!
//!   1. EIP Heat Map   — per-4KB-page instruction execution counts
//!   2. Opcode Table   — per-opcode execution frequency
//!   3. Stub Counters  — per-thunk-ID call counts
//!
//! Enable via CLI (--profile) or env (ZINE_PROFILE).
//! Reports top-N entries to stderr on dump().

const std = @import("std");
const runtime = @import("runtime.zig");
const builtin = @import("builtin");
const log = @import("log.zig");

/// Set at startup before guest code runs; plain reads from guest threads
/// after publication (release store / acquire load keeps it honest).
pub var enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

// Monotonic elapsed time

var start_ns_plain: i128 = 0;

/// Guards every counter below plus `start_ns`: tick* runs per instruction
/// on all guest threads, and a plain += lost updates under load. Atomics
/// would be cheaper but std.atomic.Value cannot hold u64/i128 on the
/// 32-bit host target, so one spinlock covers all targets. Uncontended
/// spin when profiling is on; zero cost when off (enabled check first).
var counters_mutex: runtime.Mutex = .{};

/// Record the profiling start time. Called when profiling begins.
pub fn start() void {
    if (comptime builtin.target.cpu.arch.isWasm()) return;
    counters_mutex.lock();
    defer counters_mutex.unlock();
    start_ns_plain = runtime.hostMonoNanoTimestamp();
}

/// `getElapsedMs` for a caller already holding `counters_mutex` (dump).
fn getElapsedMsLocked() u64 {
    if (comptime builtin.target.cpu.arch.isWasm()) return 0;
    const s = start_ns_plain;
    if (s == 0) return 0;
    const now = runtime.hostMonoNanoTimestamp();
    const delta = now - s;
    if (delta < 0) return 0;
    return @intCast(@as(u128, @intCast(delta)) / 1_000_000);
}

fn getElapsedMs() u64 {
    if (comptime builtin.target.cpu.arch.isWasm()) return 0;
    counters_mutex.lock();
    defer counters_mutex.unlock();
    const s = start_ns_plain;
    if (s == 0) return 0;
    const now = runtime.hostMonoNanoTimestamp();
    const delta = now - s;
    if (delta < 0) return 0;
    return @intCast(@as(u128, @intCast(delta)) / 1_000_000);
}

// 1. EIP Heat Map — 4KB page granularity over the 32-bit address space
// Only the bottom 1 GB (pages 0 – 262143) is tracked to keep the array
// size reasonable (~2 MB).  Guest code typically lives at 0x00400000+.
const PAGE_SHIFT = 12; // 4 KB pages
const MAX_PAGES = 256 * 1024; // 1 GB coverage → 256K pages

/// Lazily allocated on first tick so normal runs (without `--profile`) pay
/// zero BSS/RSS/linear-memory cost for the 2 MiB page heat map.
var eip_pages_plain: ?[]u64 = null;
var total_insns_plain: u64 = 0;

fn ensureEipPagesLocked() ?[]u64 {
    if (eip_pages_plain) |pages| return pages;
    const pages = std.heap.page_allocator.alloc(u64, MAX_PAGES) catch return null;
    @memset(pages, 0);
    eip_pages_plain = pages;
    return pages;
}

fn tickEipLocked(eip: u32) void {
    total_insns_plain += 1;
    const page = eip >> PAGE_SHIFT;
    if (page < MAX_PAGES) {
        if (ensureEipPagesLocked()) |pages| {
            pages[page] += 1;
        }
    }
}

/// Tick the heat map for a given EIP.  Called once per interpreted instruction.
pub inline fn tickEip(eip: u32) void {
    if (!enabled.load(.monotonic)) return;
    counters_mutex.lock();
    defer counters_mutex.unlock();
    tickEipLocked(eip);
}

// 2. Opcode Frequency Table
// Callers pass 1-byte opcodes (0x00-0xFF) and 0F-prefixed 2-byte opcodes
// encoded as 0x0F00-0x0FFF. tickOpcode maps the second range onto table
// slots 0x100-0x1FF, so only the first 512 entries can ever be non-zero;
// the array stays at 4096 to leave room for wider encodings.
const MAX_OPCODES = 4096;

var opcode_counts_plain: [MAX_OPCODES]u64 = @splat(0);

fn opcodeIndex(opcode: u16) usize {
    return if (opcode >= 0x0F00)
        @as(usize, 0x100) + (opcode & 0xFF) // 0x100..0x1FF
    else
        opcode; // 0x00..0xFF
}

fn tickOpcodeLocked(opcode: u16) void {
    const idx = opcodeIndex(opcode);
    if (idx < MAX_OPCODES) opcode_counts_plain[idx] += 1;
}

/// Tick the opcode counter.  `opcode` uses the same encoding as decoder:
/// single-byte opcodes are 0x00-0xFF, two-byte are 0x0F00-0x0FFF.
pub inline fn tickOpcode(opcode: u16) void {
    if (!enabled.load(.monotonic)) return;
    const idx = opcodeIndex(opcode);
    if (idx < MAX_OPCODES) {
        counters_mutex.lock();
        defer counters_mutex.unlock();
        opcode_counts_plain[idx] += 1;
    }
}

/// Tick EIP heat map and opcode table under one lock acquisition. The
/// interpreter ticks both per instruction, so separate ticks paid two
/// spinlock round-trips (plus two enabled loads) per instruction.
pub inline fn tickInsn(eip: u32, opcode: u16) void {
    if (!enabled.load(.monotonic)) return;
    counters_mutex.lock();
    defer counters_mutex.unlock();
    tickEipLocked(eip);
    tickOpcodeLocked(opcode);
}

// 3. Stub / Thunk Call Counter
// Sized from the thunk registry: registerThunkName() receives every ID
// thunks.zig hands out, so both tables must cover the same range.
const MAX_THUNKS = runtime.MAX_THUNKS;

var thunk_counts_plain: [MAX_THUNKS]u64 = @splat(0);

/// Names registered alongside thunks — points into thunks.zig entries.
/// Guarded by `thunk_names_mutex`: registration runs at load while guest
/// threads may already tick, and dump reads names concurrently with ticks.
var thunk_names: [MAX_THUNKS]?[]const u8 = @splat(null);
var thunk_names_mutex: runtime.Mutex = .{};

pub inline fn tickThunk(thunk_id: u32) void {
    if (!enabled.load(.monotonic)) return;
    if (thunk_id < MAX_THUNKS) {
        counters_mutex.lock();
        defer counters_mutex.unlock();
        thunk_counts_plain[thunk_id] += 1;
    }
}

/// Registers a human-readable name for a thunk ID.
pub fn registerThunkName(thunk_id: u32, name: []const u8) void {
    if (thunk_id < MAX_THUNKS) {
        thunk_names_mutex.lock();
        defer thunk_names_mutex.unlock();
        thunk_names[thunk_id] = name;
    }
}

// Report

const TOP_N = 20;

/// Dump a profiling report to stderr via the log module.
///
/// The report is opt-in (`--profile`) and human-read, so it stays at info,
/// but every line carries the `profiler:` prefix instead of the bare `---`
/// headings it used to print: through `log.emit` those headings reached
/// stderr indistinguishable from any other info line, so a captured log
/// could not say which records were the report and which were the run. The
/// header line keeps the totals; the top-20 tables keep their counts.
pub fn dump() void {
    if (!enabled.load(.acquire)) return;
    // One-shot: ExitProcess, MSVCRT exit and the host run paths can all ask
    // for a report on the way out, and the guest thread races them. Only the
    // caller whose swap finds enabled still set proceeds; a racing second
    // caller swaps in false over false and returns here.
    if (!enabled.swap(false, .acq_rel)) return;

    // Counters are incremented by every guest thread executing with the
    // profiler on (`recordEip`/opcode/thunk paths take `counters_mutex`
    // only on some backends). Snapshot under the lock so the report never
    // reads a half-incremented u64 or a torn top-N table mid-update. The
    // dump itself runs once at exit, so holding the lock for the sort is
    // acceptable; `reset()` already takes both locks in this order
    // (counters -> thunk_names), and dump follows the same order below.
    counters_mutex.lock();
    defer counters_mutex.unlock();
    const elapsed_ms = getElapsedMsLocked();
    const elapsed_s = elapsed_ms / 1000;
    const elapsed_frac = elapsed_ms % 1000;
    const total = total_insns_plain;

    log.info("profiler: === Profiling Report (optimize={s}): {d} insns in {d}.{d:0>3}s ({d} insns/ms) ===", .{
        @tagName(builtin.mode),
        total,
        elapsed_s,
        elapsed_frac,
        if (elapsed_ms > 0) total / elapsed_ms else total,
    });
    // A debug-build profile measures the debug bytes, not the shipped
    // binary; the mode in the header is only visible to a reader who
    // already knows to look. Warn in the report itself.
    if (builtin.mode == .debug) {
        log.warn("profiler: this profile was taken in a debug build (optimize=debug); rebuild with -Doptimize=safe or fast before quoting these rates", .{});
    }

    // — Hot pages —
    log.info("profiler: --- Top {d} Hot Pages (4KB) ---", .{TOP_N});
    {
        // Single pass keeping the top TOP_N (index, count) pairs sorted
        // descending by count, ties by lower index first. The old form
        // materialised every hot page (up to MAX_PAGES u32, 1 MiB) on the
        // stack and rescanned it TOP_N times.
        var top_idx: [TOP_N]u32 = @splat(0);
        var top_cnt: [TOP_N]u64 = @splat(0);
        var top_n: usize = 0;
        if (eip_pages_plain) |pages| {
            for (0..MAX_PAGES) |i| {
                const cnt = pages[i];
                if (cnt == 0) continue;
                var pos: usize = 0;
                while (pos < top_n and top_cnt[pos] > cnt) : (pos += 1) {}
                if (pos == TOP_N) continue;
                const upto = @min(top_n, TOP_N - 1);
                var k = upto;
                while (k > pos) : (k -= 1) {
                    top_idx[k] = top_idx[k - 1];
                    top_cnt[k] = top_cnt[k - 1];
                }
                top_idx[pos] = @intCast(i);
                top_cnt[pos] = cnt;
                if (top_n < TOP_N) top_n += 1;
            }
        }
        for (top_idx[0..top_n], top_cnt[0..top_n]) |page, cnt| {
            const addr = page << PAGE_SHIFT;
            const pct = @as(f64, @floatFromInt(cnt)) / @as(f64, @floatFromInt(@max(total, 1))) * 100.0;
            log.info("profiler:   0x{X:0>8}: {d:>12} insns ({d:.1}%)", .{ addr, cnt, pct });
        }
    }

    // — Top opcodes —
    log.info("profiler: --- Top {d} Opcodes ---", .{TOP_N});
    {
        var indices: [MAX_OPCODES]u16 = undefined;
        var n: usize = 0;
        for (0..MAX_OPCODES) |i| {
            if (opcode_counts_plain[i] > 0) {
                indices[n] = @intCast(i);
                n += 1;
            }
        }
        const show = @min(n, TOP_N);
        for (0..show) |i| {
            var max_idx = i;
            for (i + 1..n) |j| {
                if (opcode_counts_plain[indices[j]] > opcode_counts_plain[indices[max_idx]]) {
                    max_idx = j;
                }
            }
            const tmp = indices[i];
            indices[i] = indices[max_idx];
            indices[max_idx] = tmp;
        }
        for (0..show) |i| {
            const idx = indices[i];
            const opcode: u16 = if (idx >= 0x100)
                0x0F00 | (idx - 0x100)
            else
                idx;
            log.info("profiler:   0x{X:0>4}: {d:>12}", .{ opcode, opcode_counts_plain[idx] });
        }
    }

    // — Top stubs —
    log.info("profiler: --- Top {d} Stub Calls ---", .{TOP_N});
    {
        var indices: [MAX_THUNKS]u16 = undefined;
        var n: usize = 0;
        for (0..MAX_THUNKS) |i| {
            if (thunk_counts_plain[i] > 0) {
                indices[n] = @intCast(i);
                n += 1;
            }
        }
        const show = @min(n, TOP_N);
        for (0..show) |i| {
            var max_idx = i;
            for (i + 1..n) |j| {
                if (thunk_counts_plain[indices[j]] > thunk_counts_plain[indices[max_idx]]) {
                    max_idx = j;
                }
            }
            const tmp = indices[i];
            indices[i] = indices[max_idx];
            indices[max_idx] = tmp;
        }
        for (0..show) |i| {
            const id = indices[i];
            thunk_names_mutex.lock();
            const name = thunk_names[id] orelse "<unknown>";
            thunk_names_mutex.unlock();
            log.info("profiler:   [{d:>3}] {s}: {d:>12}", .{ id, name, thunk_counts_plain[id] });
        }
    }
}

/// Reset all counters (for testing).
pub fn reset() void {
    counters_mutex.lock();
    defer counters_mutex.unlock();
    if (eip_pages_plain) |pages| @memset(pages, 0);
    @memset(opcode_counts_plain[0..], 0);
    @memset(thunk_counts_plain[0..], 0);
    thunk_names_mutex.lock();
    @memset(thunk_names[0..], null);
    thunk_names_mutex.unlock();
    total_insns_plain = 0;
    start_ns_plain = 0;
}

// Tests

test "profiler: tick and dump" {
    // Reset global state for a clean test — avoids contamination from
    // other tests (e.g. execute.zig) that may have ticked counters.
    reset();
    enabled.store(true, .release);
    defer {
        enabled.store(false, .release);
        reset();
    }

    start();

    const page_idx = 0x00401000 >> PAGE_SHIFT;

    tickEip(0x00401000);
    tickEip(0x00402000); // different page
    tickEip(0x00401000);
    try std.testing.expectEqual(@as(u64, 3), total_insns_plain);
    try std.testing.expectEqual(@as(u64, 2), eip_pages_plain.?[page_idx]);

    tickOpcode(0x89); // MOV
    tickOpcode(0x89);
    tickOpcode(0x0F84); // JE near
    try std.testing.expectEqual(@as(u64, 2), opcode_counts_plain[0x89]);
    try std.testing.expectEqual(@as(u64, 1), opcode_counts_plain[0x100 + 0x84]);

    // Batched tick drives both tables from one call, as the interpreter does.
    tickInsn(0x00401000, 0x89);
    try std.testing.expectEqual(@as(u64, 4), total_insns_plain);
    try std.testing.expectEqual(@as(u64, 3), eip_pages_plain.?[page_idx]);
    try std.testing.expectEqual(@as(u64, 3), opcode_counts_plain[0x89]);

    registerThunkName(0, "GetMessage");
    tickThunk(0);
    tickThunk(0);
    tickThunk(0);
    try std.testing.expectEqual(@as(u64, 3), thunk_counts_plain[0]);
}

test "profiler: dump is one-shot and consumes enabled" {
    // The first dump clears enabled and a second is a no-op. Whether the
    // report prints is checked through the CLI in tests/test_msvc_cli.sh.
    reset();
    enabled.store(true, .release);
    defer {
        enabled.store(false, .release);
        reset();
    }
    start();
    tickEip(0x00401000);
    dump();
    try std.testing.expect(!enabled.load(.acquire));
    dump(); // second call: no-op, must not re-enable or crash
    try std.testing.expect(!enabled.load(.acquire));
}

test "profiler: disabled does not tick" {
    reset();
    enabled.store(false, .release);

    tickEip(0x00401000);
    tickOpcode(0x89);
    tickInsn(0x00401000, 0x89);
    tickThunk(0);

    try std.testing.expectEqual(@as(u64, 0), total_insns_plain);
    try std.testing.expectEqual(@as(u64, 0), opcode_counts_plain[0x89]);
    try std.testing.expectEqual(@as(u64, 0), thunk_counts_plain[0]);
}

test "profiler: out of range indices are safe" {
    reset();
    enabled.store(true, .release);
    defer {
        enabled.store(false, .release);
        reset();
    }

    // The last page inside the tracked 1 GB, then the first one past it.
    // 0x3FFFFFFF >> 12 is MAX_PAGES - 1, 0x40000000 >> 12 is MAX_PAGES.
    tickEip(0x3FFFFFFF);
    try std.testing.expectEqual(@as(u64, 1), eip_pages_plain.?[MAX_PAGES - 1]);

    tickEip(0x40000000);
    try std.testing.expectEqual(@as(u64, 2), total_insns_plain); // counted
    // The tick past the range must leave every page entry untouched, so the
    // last tracked page still holds the single count from above.
    try std.testing.expectEqual(@as(u64, 1), eip_pages_plain.?[MAX_PAGES - 1]);

    // Highest valid thunk ID is counted; anything at or above MAX_THUNKS
    // must be dropped instead of writing past the table.
    tickThunk(MAX_THUNKS - 1);
    try std.testing.expectEqual(@as(u64, 1), thunk_counts_plain[MAX_THUNKS - 1]);

    tickThunk(MAX_THUNKS);
    tickThunk(MAX_THUNKS + 1);
    try std.testing.expectEqual(@as(u64, 1), thunk_counts_plain[MAX_THUNKS - 1]);
}

test "profiler: registerThunkName drops out of range IDs" {
    reset();
    defer reset();

    registerThunkName(MAX_THUNKS - 1, "LastStub");
    // Both calls must return without writing; the slot below the guard is
    // the only one that can be observed afterwards.
    registerThunkName(MAX_THUNKS, "OverflowStub");
    registerThunkName(std.math.maxInt(u32), "FarOverflowStub");

    try std.testing.expectEqualStrings("LastStub", thunk_names[MAX_THUNKS - 1].?);
}
