//! Process-global Io + allocator handles.
//!
//! Startup sets these singletons for guest x86 cdecl/stdcall stubs, which
//! cannot accept an `io` parameter, and for signal handlers, thunks, and
//! logging outside an Io call chain.

const std = @import("std");

/// Compat-mode stubs and signal handlers run with FS pointing at the guest
/// TEB. Zig's cached Linux thread ID reads host TLS through FS on x86_64.
pub fn currentThreadId() std.Thread.Id {
    const target = @import("builtin").target;
    if (comptime target.os.tag == .linux and target.cpu.arch == .x86_64)
        return @intCast(std.os.linux.gettid());
    return std.Thread.getCurrentId();
}

// Default to the debug Io so hot callers (log/trace/stubs) skip a null-check.
// `init` overwrites these at startup before guest code runs.
var io_instance: std.Io = std.Options.debug_io;
var gpa_instance: ?std.mem.Allocator = null;
var environ_instance: std.process.Environ = .empty;

/// Maximum number of registered guest->host thunks.
///
/// Lives here (not in `x86/thunks.zig`) so both the thunk registry and the
/// profiler's parallel stats tables can size from one constant without the
/// profiler importing x86-core internals.
pub const MAX_THUNKS = 4096;

/// Directory of the main executable as a Win32 path (backslash-separated),
/// terminated with a trailing `\`. Set at startup, before guest code runs.
/// The slice is the value: its length is the stored extent, so the buffer
/// and a separate length cannot drift apart. Lives here rather than in the
/// kernel32 stub facade so low-level bridges (`win32/host_io.zig`) can read
/// it without importing API stub modules.
pub var main_exe_dir: []u8 = &.{};

var main_exe_dir_buf: [512]u8 = undefined;

/// Capacity of the main-exe directory buffer, for callers that bound a
/// copy into it by the room left for the trailing backslash.
pub const main_exe_dir_capacity: usize = main_exe_dir_buf.len;

/// Publishes `bytes` as the main-executable directory. The copy is what
/// `main_exe_dir` holds, so a caller sees the new directory, not a
/// stale length over old bytes.
pub fn setMainExeDir(bytes: []const u8) void {
    const n = @min(bytes.len, main_exe_dir_buf.len);
    @memcpy(main_exe_dir_buf[0..n], bytes[0..n]);
    main_exe_dir = main_exe_dir_buf[0..n];
}

/// Bounds of the main PE's executable code (.text section).
/// Set during PE loading so the SIGSEGV handler can distinguish
/// code addresses from data addresses during stack recovery.
pub var app_code_start: usize = 0x401000;
pub var app_code_end: usize = 0x700000;

/// Install the process-wide Io + allocator. Call once from main.
pub fn init(io_value: std.Io, gpa_value: std.mem.Allocator, env: std.process.Environ) void {
    io_instance = io_value;
    gpa_instance = gpa_value;
    environ_instance = env;
}

/// Process-wide Io. Returns `std.Options.debug_io` before `init` is called.
pub fn io() std.Io {
    return io_instance;
}

/// Process-wide general-purpose allocator.
pub fn gpa() std.mem.Allocator {
    return gpa_instance orelse @panic("runtime.gpa accessed before runtime.init");
}

/// Process-wide environment.
pub fn environ() std.process.Environ {
    return environ_instance;
}

/// Writes emulator-owned output (help, version) to stdout. A failed write is
/// reported on stderr and ends the process: help and version text are the
/// entire result of a successful run, so a partial write is a failure the
/// caller cannot recover from. Guest output is not routed through here.
/// Exit status 1 on failure, separate from the usage-error status 2.
pub fn writeCliOut(bytes: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io(), bytes) catch {
        std.debug.print("Error: failed to write to stdout.\n", .{});
        std.process.exit(1);
    };
}

/// Plain spinlock. Deliberately NOT `std.Io.Mutex`:
/// std.Io.Mutex goes through the Io cancel-protection machinery when contended
/// (futexWait via the io instance), which reads per-thread TLS
/// (Io.Threaded.Thread.current). In x86_64 compat mode the guest runs with
/// FS = LDT selector 0x07 (its TEB), so TLS reads from host stubs (which
/// execute inside the SIGSEGV dispatch handler) dereference the guest TEB —
/// crashing (null+0x308) or deadlocking in the park logic while inside a
/// signal handler. A raw spinlock uses neither TLS nor io and its critical
/// sections here are always short (queue pushes, message posts).
pub const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *Mutex) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
    pub fn tryLock(self: *Mutex) bool {
        return self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }
};

/// Guest-visible clock under a virtual (simulated) time source.
///
/// One cursor serves both the wall and the monotonic readings, so a simulated
/// guest sees the two move together from a fixed origin, where the host clocks
/// differ by the boot time. Every read advances the cursor by `step_ns`, and
/// every guest wait advances it by the wait's duration (see
/// `advanceVirtualClock`), so the observable clock depends only on the order
/// of guest calls, not on how long the host took to serve them.
pub const VirtualClock = struct {
    now_ns: i128,
    step_ns: i128,
};

var virtual_clock: ?*VirtualClock = null;

/// Guards `VirtualClock.now_ns`: a guest may read the clock from any of its
/// threads, and the cursor is a plain field. The section is a few adds.
var virtual_clock_mutex: Mutex = .{};

/// Process-lifetime storage for the clock `installVirtualClock` points at.
/// Lives here rather than in an entry point so every build shares one.
var configured_clock: VirtualClock = undefined;

/// Installs the guest clock the startup settings selected. The pointer must
/// outlive every guest clock read, so the storage is a module-level variable
/// rather than a local the caller owns.
pub fn installConfiguredClock(start_ns: i64, step_ns: i64) void {
    configured_clock = .{ .now_ns = start_ns, .step_ns = step_ns };
    installVirtualClock(&configured_clock);
}

/// Makes `clock` the source for every guest-visible time reading until
/// `useHostClock` runs. The callee owns the clock; it must outlive every
/// reading that can reach it.
pub fn installVirtualClock(clock: *VirtualClock) void {
    virtual_clock_mutex.lock();
    defer virtual_clock_mutex.unlock();
    // Saturate an out-of-range start at the same cap the readers apply:
    // a cursor past it would trap the i64 cast in milliTimestamp on the
    // first read instead of reading pinned at the cap.
    const cap: i128 = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_ms;
    if (clock.now_ns > cap) clock.now_ns = cap;
    virtual_clock = clock;
}

/// Returns to the host clocks. The counterpart of `installVirtualClock`, so a
/// caller that simulates a run can hand the process back its real time.
pub fn useHostClock() void {
    virtual_clock_mutex.lock();
    defer virtual_clock_mutex.unlock();
    virtual_clock = null;
}

/// Whether a virtual clock is installed, so a caller can tell whether a
/// reading is simulated without consuming a clock tick to find out.
pub fn useVirtualClock() bool {
    virtual_clock_mutex.lock();
    defer virtual_clock_mutex.unlock();
    return virtual_clock != null;
}

/// Charges a guest wait to the virtual clock and reports whether it did. A
/// real clock is never advanced, so the caller must sleep for the same
/// duration when this returns false.
pub fn advanceVirtualClock(ns: u64) bool {
    virtual_clock_mutex.lock();
    defer virtual_clock_mutex.unlock();
    const clock = virtual_clock orelse return false;
    // Saturate at the largest millisecond reading an i64 can name: a guest
    // wait or clock step past it must freeze the cursor, not overflow i128
    // or trap the narrower @intCast in milliTimestamp.
    const cap: i128 = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_ms;
    clock.now_ns = @min(clock.now_ns + @as(i128, ns), cap);
    return true;
}

/// Blocks for `ns` on the host clock, or charges the duration to the virtual
/// clock when one is installed. Every guest-visible wait goes through here, so
/// a simulated run spends no real time and its clock moves by exactly the
/// duration the guest asked for.
pub fn pauseOrAdvance(ns: u64) void {
    if (advanceVirtualClock(ns)) return;
    // Raw nanosleep, the platform backend's sleep: std.Io reads per-thread
    // TLS and is unsafe inside the compat-mode dispatch handler, and a WASM
    // host has no thread to suspend, so this is a no-op there. Inlined rather
    // than imported from platform.zig: platform backends alias this module's
    // Mutex, so importing platform here would close a cycle
    // (platform -> runtime -> platform).
    if (comptime @import("builtin").target.cpu.arch.isWasm()) return;
    if (comptime @import("builtin").target.os.tag == .linux) {
        var req = std.os.linux.timespec{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
        var rem: std.os.linux.timespec = undefined;
        while (std.os.linux.nanosleep(&req, &rem) == @backingInt(std.os.linux.E.INTR)) {
            if (rem.sec == 0 and rem.nsec == 0) break;
            req = rem;
        }
    } else if (comptime @import("builtin").target.os.tag == .macos) {
        var req = std.c.timespec{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
        var rem: std.c.timespec = undefined;
        while (std.c.nanosleep(&req, &rem) != 0) {
            if (std.posix.errno(-1) != .INTR) break;
            if (rem.sec == 0 and rem.nsec == 0) break;
            req = rem;
        }
    }
}

/// Seeded guest randomness: one stream behind every guest-visible random
/// draw, so a run started with `ZINE_SEED` replays its random values
/// byte-for-byte. Null keeps the host's secure randomness. `DefaultPrng`
/// (xoshiro256) is seeded from the one `u64`; the mutex serialises threads,
/// so each value comes from exactly one step of the stream and the values
/// a run sees depend only on the order of draws.
var seeded_rng: ?std.Random.DefaultPrng = null;
var guest_rng_mutex: Mutex = .{};

/// Starts the seeded guest stream at `seed`. Every later guest draw comes
/// from that one stream until `clearGuestSeed` runs.
pub fn installGuestSeed(seed: u64) void {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    seeded_rng = std.Random.DefaultPrng.init(seed);
}

/// Returns guest draws to the host's secure randomness.
pub fn clearGuestSeed() void {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    seeded_rng = null;
}

/// Whether guest draws come from the seeded stream.
pub fn seededMode() bool {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    return seeded_rng != null;
}

/// Seed for a child emulator process spawned under a seeded run, or null
/// when the run is unseeded. Each spawn advances the parent stream by one
/// draw, so the nth child seeds deterministically from the parent seed yet
/// no two siblings share it — handing every child the parent seed verbatim
/// made siblings replay identical UUIDs/nonces, correlating values that
/// must be distinct.
pub fn nextChildGuestSeed() ?u64 {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    const prng = &(seeded_rng orelse return null);
    var buf: [8]u8 = undefined;
    prng.random().bytes(&buf);
    return std.mem.readInt(u64, &buf, .little);
}

/// Fills `buf` from the seeded stream when one is installed, else from the
/// host's secure randomness. The seeded branch is confined to runs that
/// asked for a seed; production draws stay cryptographically secure.
/// Seeded mode is for replay, never a substitute for real entropy where a
/// value must be unpredictable.
///
/// Returns false when the host entropy source fails before filling `buf`.
/// Callers must not report success on false: a partly-filled or untouched
/// buffer handed to a guest as a fresh UUID is silent data corruption.
pub fn guestRandomBytes(buf: []u8) bool {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    if (seeded_rng) |*prng| {
        prng.random().bytes(buf);
        return true;
    }
    // No portable secure-RNG value in this Zig (std.crypto.random is gone):
    // a raw getrandom syscall on Linux, where every target runs. The loop
    // resumes after EINTR/short reads; a failing syscall reports false
    // rather than padding the remainder with invented entropy.
    if (comptime @import("builtin").target.os.tag == .linux) {
        var off: usize = 0;
        while (off < buf.len) {
            const rc = std.os.linux.getrandom(buf.ptr + off, buf.len - off, 0);
            const signed: isize = @bitCast(rc);
            if (signed == -4) continue; // EINTR
            if (signed <= 0) return false;
            off += @intCast(signed);
        }
        return true;
    }
    // Non-Linux hosts have no getrandom here; WASI's random_get is the
    // equivalent secure source.
    if (@import("builtin").target.os.tag == .wasi) {
        return std.os.wasi.random_get(buf.ptr, buf.len) == .SUCCESS;
    }
    // Other hosts (no supported build targets one): the stdlib Io random
    // source is the portable secure draw. A fixed-seed PRNG here would hand
    // every such run the same bytes while claiming `production draws stay
    // cryptographically secure` above, so it must not be the fallback.
    io().random(buf);
    return true;
}

/// Reads and advances the virtual clock; null when the host clocks are in use.
fn virtualNow() ?i128 {
    virtual_clock_mutex.lock();
    defer virtual_clock_mutex.unlock();
    const clock = virtual_clock orelse return null;
    const now = clock.now_ns;
    // Same saturation as advanceVirtualClock: repeated steps at the cap
    // leave the cursor pinned instead of wrapping past the i64-ms range.
    const cap: i128 = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_ms;
    clock.now_ns = @min(clock.now_ns + clock.step_ns, cap);
    return now;
}

/// Returns milliseconds since UNIX epoch using the process-wide io, or the
/// virtual clock when one is installed.
pub fn milliTimestamp() i64 {
    // Floor division: a cursor at -1ns is -1ms's floor instant
    // (1969-12-31 23:59:59.999 with the floor split its callers apply), not
    // a truncated 0 that disagrees with its own millisecond field.
    if (virtualNow()) |ns| return @intCast(@divFloor(ns, std.time.ns_per_ms));
    const ts = std.Io.Timestamp.now(io(), .real);
    return ts.toMilliseconds();
}

/// Nanoseconds since the UNIX epoch. Under a virtual clock this returns the
/// simulated cursor, which advances by one step on every call, not a host
/// reading.
pub fn nanoTimestamp() i128 {
    if (virtualNow()) |ns| return ns;
    const ts = std.Io.Timestamp.now(io(), .real);
    return ts.nanoseconds;
}

/// Milliseconds on the monotonic clock (CLOCK_MONOTONIC). Unaffected by
/// wall-clock steps (NTP, manual setting). Use for measuring elapsed time;
/// the absolute value is meaningless across processes or boots.
pub fn monoMilliTimestamp() i64 {
    // Floor, matching milliTimestamp: truncation toward zero would let a
    // pre-epoch virtual cursor read 0 then step back to -1, breaking the
    // never-backwards guarantee of the monotonic readings.
    if (virtualNow()) |ns| return @intCast(@divFloor(ns, std.time.ns_per_ms));
    return hostMonoMilliTimestamp();
}

/// Milliseconds on the host monotonic clock, without touching `std.Io`.
/// `std.Io.Timestamp.now` reads per-thread TLS, which faults inside the
/// compat-mode dispatch handler (FS points at the guest TEB). A raw
/// `clock_gettime` does not, so the timer bookkeeping that runs there can
/// share this clock with the message pump's `monoMilliTimestamp` readings:
/// the two diff `last_fire`, and a split source makes that delta the host's
/// boot offset instead of the elapsed time.
fn hostMonoMilliTimestamp() i64 {
    if (comptime @import("builtin").target.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }
    const ts = std.Io.Timestamp.now(io(), .awake);
    return ts.toMilliseconds();
}

/// Nanoseconds on the host monotonic clock, without touching `std.Io`
/// (see `hostMonoMilliTimestamp` for why the raw syscall matters here:
/// guest RDTSC and timer deltas are read from inside the compat-mode
/// dispatch handler, where TLS-based `std.Io.Timestamp.now` faults).
/// Pairs with `hostMonoMilliTimestamp` (same clock, nanosecond grain).
fn hostMonoNanoTimestampRaw() i128 {
    if (comptime @import("builtin").target.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
        return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
    }
    return std.Io.Timestamp.now(io(), .awake).nanoseconds;
}

/// Nanoseconds on the monotonic clock. Pairs with `monoMilliTimestamp`
/// (same underlying clock); never comparable with `nanoTimestamp`.
pub fn monoNanoTimestamp() i128 {
    if (virtualNow()) |ns| return ns;
    return hostMonoNanoTimestampRaw();
}

/// Elapsed time measured by the emulator itself (log timestamps, profiler).
/// Always the host monotonic clock: instrumentation must not report the
/// simulated time a guest asked for.
pub fn hostMonoNanoTimestamp() i128 {
    return hostMonoNanoTimestampRaw();
}

/// Spin-based condition variable (see `Mutex` above for why we avoid
/// `std.Io.Condition` — it parks on the io instance, which breaks inside the
/// compat-mode signal dispatch context).
pub const Condition = struct {
    epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn wait(self: *Condition, m: *Mutex) void {
        const e = self.epoch.load(.acquire);
        m.unlock();
        while (self.epoch.load(.acquire) == e) {
            std.atomic.spinLoopHint();
        }
        m.lock();
    }
    pub fn signal(self: *Condition) void {
        // `signal` and `broadcast` are this one op: waiters re-check their
        // predicate under the mutex, so waking every epoch waiter is correct
        // for both. Kept as two names because callers speak Win32 events.
        _ = self.epoch.fetchAdd(1, .release);
    }
    pub fn broadcast(self: *Condition) void {
        self.signal();
    }
};

const testing = std.testing;

/// A scripted run: alternating clock reads and guest waits, the shape of
/// everything a Win32 guest does to the passage of time.
const run_reads = 6;

fn scriptedRun(seed_ns: i128) [run_reads]i128 {
    var clock = VirtualClock{ .now_ns = seed_ns, .step_ns = std.time.ns_per_ms };
    installVirtualClock(&clock);
    defer useHostClock();

    var out: [run_reads]i128 = undefined;
    for (0..run_reads) |i| {
        if (i % 2 == 0) {
            _ = advanceVirtualClock(std.time.ns_per_ms);
        } else {
            out[i] = monoNanoTimestamp();
        }
    }
    return out;
}

test "virtual clock: readings follow the configured start and step" {
    var clock = VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = std.time.ns_per_ms };
    installVirtualClock(&clock);
    defer useHostClock();

    try testing.expect(useVirtualClock());
    try testing.expectEqual(@as(i128, 1_700_000_000_000_000_000), nanoTimestamp());
    try testing.expectEqual(@as(i128, 1_700_000_000_000_000_000 + std.time.ns_per_ms), milliTimestamp() * std.time.ns_per_ms);
    // Wall and monotonic share the cursor, so a tick delta the guest computes
    // matches the wait it asked for.
    const before = monoMilliTimestamp();
    try testing.expect(advanceVirtualClock(50 * std.time.ns_per_ms));
    // The wait plus the step this reading itself advances the cursor by.
    try testing.expectEqual(@as(i64, 50) + @divExact(clock.step_ns, std.time.ns_per_ms), monoMilliTimestamp() - before);
}

test "virtual clock: the same start replays the same readings" {
    const first = scriptedRun(1_700_000_000_000_000_000);
    const second = scriptedRun(1_700_000_000_000_000_000);
    try testing.expectEqualSlices(i128, &first, &second);
    try testing.expect(first[1] != first[3]);
}

test "virtual clock: waits are charged to it and never to the host clock" {
    var clock = VirtualClock{ .now_ns = 0, .step_ns = 1 };
    installVirtualClock(&clock);
    defer useHostClock();

    _ = nanoTimestamp();
    try testing.expect(advanceVirtualClock(std.time.ns_per_s));
    // Exactly one virtual second plus the scripted step. A real clock could
    // not land on that value, so it is what proves the wait was not charged
    // to the host.
    try testing.expectEqual(@as(i128, std.time.ns_per_s + 1), nanoTimestamp());
}

test "virtual clock: waits saturate at the largest i64 millisecond" {
    const cap: i128 = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_ms;
    var clock = VirtualClock{ .now_ns = cap - 1000, .step_ns = 0 };
    installVirtualClock(&clock);
    defer useHostClock();
    try testing.expect(advanceVirtualClock(std.math.maxInt(u64)));
    try testing.expectEqual(cap, clock.now_ns);
    // A second max wait stays pinned instead of overflowing.
    try testing.expect(advanceVirtualClock(std.math.maxInt(u64)));
    try testing.expectEqual(cap, clock.now_ns);
    try testing.expectEqual(std.math.maxInt(i64), milliTimestamp());
}

test "virtual clock: an out-of-range start saturates at install instead of trapping a read" {
    // A cursor past the i64-millisecond cap would trap milliTimestamp's
    // cast on the first guest read; install pins it at the cap instead.
    // (Reachable only via the API: ZINE_VIRTUAL_CLOCK_NS itself is i64 ns,
    // more than a million times smaller.)
    const cap: i128 = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_ms;
    var clock = VirtualClock{ .now_ns = cap + std.time.ns_per_s, .step_ns = 0 };
    installVirtualClock(&clock);
    defer useHostClock();
    try testing.expectEqual(cap, clock.now_ns);
    try testing.expectEqual(std.math.maxInt(i64), milliTimestamp());
}

test "pauseOrAdvance: a simulated wait charges the virtual clock and no host time" {
    var clock = VirtualClock{ .now_ns = 0, .step_ns = 0 };
    installVirtualClock(&clock);
    defer useHostClock();

    for (0..8) |_| pauseOrAdvance(5 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i128, 40 * std.time.ns_per_ms), clock.now_ns);
}

test "guest seed: the same seed replays the same bytes" {
    defer clearGuestSeed();
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    installGuestSeed(42);
    try testing.expect(guestRandomBytes(&a));
    installGuestSeed(42);
    try testing.expect(guestRandomBytes(&b));
    try testing.expectEqualSlices(u8, &a, &b);
    // A second draw continues the stream, it does not repeat the first.
    var c: [32]u8 = undefined;
    try testing.expect(guestRandomBytes(&c));
    try testing.expect(!std.mem.eql(u8, &b, &c));
    installGuestSeed(43);
    var d: [32]u8 = undefined;
    try testing.expect(guestRandomBytes(&d));
    try testing.expect(!std.mem.eql(u8, &a, &d));
}

test "guest seed: clearing returns draws to the host stream" {
    defer clearGuestSeed();
    installGuestSeed(42);
    try testing.expect(seededMode());
    clearGuestSeed();
    try testing.expect(!seededMode());
}

test "host clock: without a virtual clock the host clocks answer" {
    useHostClock();
    try testing.expect(!useVirtualClock());
    try testing.expect(!advanceVirtualClock(std.time.ns_per_ms));

    // The monotonic reading is only ordered against itself; two reads of the
    // same clock never go backwards.
    const mono_first = hostMonoNanoTimestamp();
    const mono_second = hostMonoNanoTimestamp();
    try testing.expect(mono_second >= mono_first);

    // The wall-clock branch reports milliseconds since the epoch, so it must
    // sit well past 2001-01-01T00:00:00Z (978307200000 ms).
    const epoch_ms = milliTimestamp();
    try testing.expect(epoch_ms > 978_307_200_000);
}

test "host clock: milli and nano readings share one source" {
    // The raw-syscall pair must agree within scheduling noise: a milli
    // reading bracketed by nano readings stays between them (the nano
    // reading floors to the milli one at the same instant), and the nano
    // clock never steps backwards.
    const n0 = hostMonoNanoTimestamp();
    const m = hostMonoMilliTimestamp();
    const n1 = hostMonoNanoTimestamp();
    try testing.expect(n1 >= n0);
    try testing.expect(@divFloor(n0, std.time.ns_per_ms) <= m);
    try testing.expect(m <= @divFloor(n1, std.time.ns_per_ms));
    // monoNanoTimestamp without a virtual clock is the same host clock.
    const g0 = monoNanoTimestamp();
    const g1 = monoNanoTimestamp();
    try testing.expect(g1 >= g0);
}

test "guest seed: child seeds derive from the stream and differ per spawn" {
    defer clearGuestSeed();
    installGuestSeed(42);
    const first = nextChildGuestSeed() orelse return error.TestUnexpectedResult;
    const second = nextChildGuestSeed() orelse return error.TestUnexpectedResult;
    try std.testing.expect(first != second);
    installGuestSeed(42);
    try std.testing.expectEqual(first, nextChildGuestSeed().?);
    try std.testing.expectEqual(second, nextChildGuestSeed().?);
    clearGuestSeed();
    try std.testing.expectEqual(@as(?u64, null), nextChildGuestSeed());
}
