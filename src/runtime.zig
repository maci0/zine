//! Process-global Io + allocator handles.
//!
//! Startup sets these singletons for guest x86 cdecl/stdcall stubs, which
//! cannot accept an `io` parameter, and for signal handlers, thunks, and
//! logging outside an Io call chain.

const std = @import("std");
const builtin = @import("builtin");

pub const currentThreadId = std.Thread.getCurrentId;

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
/// Lives here rather than in the kernel32 stub facade so low-level bridges
/// (`win32/host_io.zig`) can read it without importing API stub modules.
pub var main_exe_dir: []u8 = &.{};

var main_exe_dir_buf: [512]u8 = undefined;

/// Capacity of the main-exe directory buffer, for callers that bound a
/// copy into it by the room left for the trailing backslash.
pub const main_exe_dir_capacity: usize = main_exe_dir_buf.len;

/// Publishes `bytes` as the main-executable directory. `main_exe_dir` holds the
/// copy.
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
    // The test runner starts a new process after a crash, so no test can count
    // on an earlier one for `init`.
    return gpa_instance orelse if (@import("builtin").is_test) std.testing.allocator else @panic("runtime.gpa accessed before runtime.init");
}

/// Process-wide environment.
pub fn environ() std.process.Environ {
    return environ_instance;
}

/// Writes emulator-owned output (help, version) to stdout. A failed write is
/// reported on stderr and ends the process: help and version text are the
/// entire result of a successful run, so a partial write is a failure. Guest
/// output is not routed through here. Exit status 1 on failure, separate from
/// the usage-error status 2.
pub fn writeCliOut(bytes: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io(), bytes) catch {
        std.debug.print("Error: failed to write to stdout.\n", .{});
        std.process.exit(1);
    };
}

/// Parks the calling host thread while `ptr` still holds `expected`, until a
/// `futexWake`, a host signal, or `timeout_ns`. Returns early without saying
/// why, so callers re-check their condition in a loop.
///
/// Neither backend touches errno: the Linux call is a raw syscall and the
/// Darwin one runs with NO_ERRNO. WASI has no second thread to wake a parked
/// one, so there the caller's loop polls.
fn futexWait(ptr: *const std.atomic.Value(u32), expected: u32, timeout_ns: ?u64) void {
    switch (comptime builtin.os.tag) {
        .wasi => hostSleep(@min(timeout_ns orelse std.math.maxInt(u64), 10 * std.time.ns_per_ms)),
        // Linux, and the x86-windows stub DLLs, which run inside zine there.
        else => {
            const linux = std.os.linux;
            var ts: linux.timespec = undefined;
            if (timeout_ns) |ns| ts = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            _ = linux.futex_4arg(ptr, .{ .cmd = .WAIT, .private = true }, expected, if (timeout_ns != null) &ts else null);
        },
        // A zero timeout means "forever" to ulock, so round it up.
        .macos => _ = std.c.__ulock_wait2(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true }, ptr, expected, if (timeout_ns) |ns| @max(ns, 1) else 0, 0),
    }
}

/// Wakes one thread parked on `ptr`, or every one of them.
noinline fn futexWake(ptr: *const std.atomic.Value(u32), who: enum { one, all }) void {
    switch (comptime builtin.os.tag) {
        .wasi => {},
        else => _ = std.os.linux.futex_3arg(ptr, .{ .cmd = .WAKE, .private = true }, if (who == .one) 1 else std.math.maxInt(i32)),
        .macos => {
            const op: std.c.UL = .{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true, .WAKE_ALL = who == .all };
            // A host signal can cut the call short before it reaches a waiter.
            while (true) switch (std.c.__ulock_wake(op, ptr, 0)) {
                -@as(c_int, @backingInt(std.c.E.INTR)), -@as(c_int, @backingInt(std.c.E.CANCELED)) => {},
                else => return,
            };
        },
    }
}

/// Polls of a contended lock before parking. Long enough for a running holder
/// to leave a short critical section, short enough that a blocked guest thread
/// leaves its core within microseconds.
const spin_limit = 100;

/// Polls of a condition before parking. A handoff between two running threads
/// arrives within microseconds and then costs neither side a syscall; at 200
/// polls a producer/consumer guest ran three times slower.
const handoff_spin_limit = 1000;

/// Three-state futex lock: an uncontended lock/unlock pair makes no syscall.
/// Not `std.Io.Mutex`; see `futexWait`. Guest waits on a Win32
/// mutex or critical section block on this lock for as long as the guest
/// holds it, so waiters park after a bounded spin.
pub const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(unlocked),

    const unlocked = 0;
    const locked = 1;
    /// Locked, and a thread may be parked: unlock must wake one.
    const contended = 2;

    pub fn lock(self: *Mutex) void {
        if (!self.tryLock()) _ = self.lockContended(null);
    }
    /// Blocks for at most `timeout_ns` of host time. Returns whether the lock
    /// was taken.
    pub fn lockTimeout(self: *Mutex, timeout_ns: u64) bool {
        return self.tryLock() or self.lockContended(hostMonoNanoTimestamp() + timeout_ns);
    }
    pub fn unlock(self: *Mutex) void {
        if (self.release()) self.wake();
    }
    /// Unlocks without waking. True when the caller owes a `wake`, which it can
    /// make after dropping another lock the woken thread takes next.
    pub fn release(self: *Mutex) bool {
        return self.state.swap(unlocked, .release) == contended;
    }
    pub fn wake(self: *const Mutex) void {
        futexWake(&self.state, .one);
    }
    pub fn tryLock(self: *Mutex) bool {
        return self.state.cmpxchgStrong(unlocked, locked, .acquire, .monotonic) == null;
    }

    noinline fn lockContended(self: *Mutex, deadline_ns: ?i128) bool {
        @branchHint(.cold);
        for (0..spin_limit) |_| {
            std.atomic.spinLoopHint();
            if (self.state.load(.monotonic) == unlocked and self.tryLock()) return true;
        }
        // Taking the lock as `contended` costs at most one needless wake; it
        // keeps other parked threads from being forgotten.
        while (self.state.swap(contended, .acquire) != unlocked) {
            const left: ?u64 = if (deadline_ns) |at| left: {
                const now = hostMonoNanoTimestamp();
                if (now >= at) return false;
                break :left @intCast(at - now);
            } else null;
            futexWait(&self.state, contended, left);
        }
        return true;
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
    // a cursor past it would trap the i64 cast in milliTimestamp on the first
    // read.
    const cap: i128 = @as(i128, std.math.maxInt(i64)) * std.time.ns_per_ms;
    if (clock.now_ns > cap) clock.now_ns = cap;
    @atomicStore(?*VirtualClock, &virtual_clock, clock, .release);
}

/// Returns to the host clocks. The counterpart of `installVirtualClock`, so a
/// caller that simulates a run can hand the process back its real time.
pub fn useHostClock() void {
    virtual_clock_mutex.lock();
    defer virtual_clock_mutex.unlock();
    @atomicStore(?*VirtualClock, &virtual_clock, null, .release);
}

/// Whether a virtual clock is installed, so a caller can tell whether a
/// reading is simulated without consuming a clock tick to find out. Lock-free:
/// every host clock read asks first.
pub fn useVirtualClock() bool {
    return @atomicLoad(?*VirtualClock, &virtual_clock, .acquire) != null;
}

/// Charges a guest wait to the virtual clock and reports whether it did. A
/// real clock is never advanced, so the caller must sleep for the same
/// duration when this returns false.
pub fn advanceVirtualClock(ns: u64) bool {
    if (!useVirtualClock()) return false;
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
    if (!advanceVirtualClock(ns)) hostSleep(ns);
}

/// On WASI, which has no threads: waits for the time given and meanwhile runs the
/// multimedia timers and the sound, whose callbacks a thread makes elsewhere. Null
/// while there are none.
pub var run_due: ?*const fn (u64) void = null;

/// Suspends the calling thread for `ns`. Covers the full interval: zine
/// installs its own signal handlers, so a guest Sleep() is routinely cut short
/// by SIGSEGV/SIGALRM delivery and must resume from the unslept remainder
/// instead of returning early.
///
/// Lives here rather than in the platform backends, which alias it: they
/// import this module, so the reverse closes a cycle.
pub fn hostSleep(ns: u64) void {
    switch (comptime builtin.os.tag) {
        .wasi => {
            if (run_due) |run| return run(ns);
            // The browser host cuts a sleep at one second, and either host can
            // return early.
            const deadline = hostMonoNanoTimestamp() + ns;
            while (true) {
                const left = deadline - hostMonoNanoTimestamp();
                if (left <= 0) return;
                wasiSleep(@intCast(@min(left, std.time.ns_per_s)));
            }
        },
        // Linux, and the x86-windows stub DLLs, which run inside zine there.
        else => {
            var req = std.os.linux.timespec{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            var rem: std.os.linux.timespec = undefined;
            // The raw syscall returns -EINTR, which `errno` decodes.
            while (std.os.linux.errno(std.os.linux.nanosleep(&req, &rem)) == .INTR) req = rem;
        },
        .macos => {
            var req = std.c.timespec{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            var rem: std.c.timespec = undefined;
            while (std.c.nanosleep(&req, &rem) != 0) {
                if (std.posix.errno(-1) != .INTR) break;
                req = rem;
            }
        },
    }
}

const browser_host = @import("build_options").enable_browser_ui;
extern "zine_ui" fn zine_ui_sleep_ms(ms: u32) void;

fn wasiSleep(ns: u64) void {
    if (comptime browser_host) return zine_ui_sleep_ms(@intCast(std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable));
    const wasi = std.os.wasi;
    const timer: wasi.subscription_t = .{ .userdata = 0, .u = .{ .tag = .CLOCK, .u = .{ .clock = .{
        .id = .MONOTONIC,
        .timeout = ns,
        .precision = 0,
        .flags = 0,
    } } } };
    var event: wasi.event_t = undefined;
    var count: usize = 0;
    _ = wasi.poll_oneoff(&timer, &event, 1, &count);
}

/// Seeded guest randomness: one stream behind every guest-visible random
/// draw, so a run started with `ZINE_SEED` replays its random values
/// byte-for-byte. Null keeps the host's secure randomness. `DefaultPrng`
/// (xoshiro256) is seeded from the one `u64`; the mutex serialises threads,
/// so each value comes from exactly one step of the stream and the values
/// a run sees depend only on the order of draws.
var seeded_rng: ?std.Random.DefaultPrng = null;
/// Lock-free gate for the common unseeded path so `guestRandomBytes` and
/// `seededMode` avoid acquiring `guest_rng_mutex` when no seed is installed.
var has_guest_seed: std.atomic.Value(bool) = .init(false);
var guest_rng_mutex: Mutex = .{};

/// Starts the seeded guest stream at `seed`. Every later guest draw comes
/// from that one stream until `clearGuestSeed` runs.
pub fn installGuestSeed(seed: u64) void {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    seeded_rng = std.Random.DefaultPrng.init(seed);
    has_guest_seed.store(true, .release);
}

/// Returns guest draws to the host's secure randomness.
pub fn clearGuestSeed() void {
    guest_rng_mutex.lock();
    defer guest_rng_mutex.unlock();
    seeded_rng = null;
    has_guest_seed.store(false, .release);
}

/// Whether guest draws come from the seeded stream.
pub fn seededMode() bool {
    return has_guest_seed.load(.acquire);
}

/// Seed for a child emulator process spawned under a seeded run, or null
/// when the run is unseeded. Each spawn advances the parent stream by one
/// draw, so the nth child seeds deterministically from the parent seed yet no
/// two siblings share it. Given the parent seed verbatim, siblings would replay
/// identical UUIDs/nonces.
pub fn nextChildGuestSeed() ?u64 {
    if (!has_guest_seed.load(.acquire)) return null;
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
/// Callers must not report success on false: the buffer may be partly filled or
/// untouched.
pub fn guestRandomBytes(buf: []u8) bool {
    if (has_guest_seed.load(.acquire)) {
        guest_rng_mutex.lock();
        defer guest_rng_mutex.unlock();
        if (seeded_rng) |*prng| {
            prng.random().bytes(buf);
            return true;
        }
    }
    // No portable secure-RNG value in this Zig (std.crypto.random is gone):
    // a raw getrandom syscall on Linux. The loop resumes after EINTR/short
    // reads; a failing syscall reports false.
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
    // Other hosts (macOS): the stdlib Io random source is the portable secure
    // draw.
    io().random(buf);
    return true;
}

/// Reads and advances the virtual clock; null when the host clocks are in use.
fn virtualNow() ?i128 {
    if (!useVirtualClock()) return null;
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
    // Floor, matching milliTimestamp: truncation toward zero disagrees with it
    // for a pre-epoch virtual cursor.
    if (virtualNow()) |ns| return @intCast(@divFloor(ns, std.time.ns_per_ms));
    return hostMonoMilliTimestamp();
}

/// Milliseconds on the host monotonic clock. The timer bookkeeping and the
/// message pump's `monoMilliTimestamp` readings share it: the two diff
/// `last_fire`, and a split source makes that delta the host's boot offset
/// instead of the elapsed time.
fn hostMonoMilliTimestamp() i64 {
    if (comptime @import("builtin").target.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }
    const ts = std.Io.Timestamp.now(io(), .awake);
    return ts.toMilliseconds();
}

/// Nanoseconds on the host monotonic clock.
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

/// Condition variable over `futexWait`; see there for why it is not
/// `std.Io.Condition`. Signalling costs no syscall while nobody waits.
///
/// A waiter that checks its predicate without a lock shared with the
/// signaller parks on the epoch it read before the check:
///
///     while (true) {
///         const seen = cond.current();
///         if (predicate()) break;
///         cond.park(seen, timeout_ns);
///     }
///
/// No wakeup is lost: a signaller publishes its state, bumps the epoch, then
/// reads `waiters`; a waiter reads the epoch, checks the state, counts itself
/// in `waiters`, then has the host compare the epoch. All of it is
/// sequentially consistent, so either that comparison sees the new epoch or
/// the signaller sees the waiter.
pub const Condition = struct {
    epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    waiters: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn current(self: *const Condition) u32 {
        return self.epoch.load(.seq_cst);
    }
    /// Blocks until a signal later than `seen` or for `timeout_ns` of host
    /// time (null: no limit). Can return early.
    pub fn park(self: *Condition, seen: u32, timeout_ns: ?u64) void {
        for (0..handoff_spin_limit) |_| {
            if (self.current() != seen) return;
            std.atomic.spinLoopHint();
        }
        // Counted only now, so a signal that lands during the spin makes no
        // syscall.
        self.block(seen, timeout_ns);
    }
    /// `park` for an idle loop, whose wakeups lie milliseconds apart: blocks
    /// without spinning first and returns the nanoseconds waited. A virtual
    /// clock is charged `poll_ns` instead, so simulated time depends on the
    /// number of idle passes and never on the host. WASI, which has no thread
    /// to signal, sleeps `poll_ns`, and the caller polls.
    pub fn idle(self: *Condition, seen: u32, max_ns: ?u64, poll_ns: u64) u64 {
        if (builtin.os.tag == .wasi or useVirtualClock()) {
            pauseOrAdvance(poll_ns);
            return poll_ns;
        }
        const start = hostMonoNanoTimestamp();
        self.block(seen, max_ns);
        return @intCast(hostMonoNanoTimestamp() - start);
    }
    fn block(self: *Condition, seen: u32, timeout_ns: ?u64) void {
        // A signal that misses this count has already moved the epoch, which
        // the host re-checks before it blocks the thread.
        _ = self.waiters.fetchAdd(1, .seq_cst);
        futexWait(&self.epoch, seen, timeout_ns);
        _ = self.waiters.fetchSub(1, .monotonic);
    }

    /// Releases `m`, waits for a signal, and takes `m` again. Can return
    /// early: callers loop on their predicate.
    pub fn wait(self: *Condition, m: *Mutex, timeout_ns: ?u64) void {
        const seen = self.current();
        m.unlock();
        self.park(seen, timeout_ns);
        m.lock();
    }

    /// Wakes one waiter: for a state change only one waiter can consume.
    pub fn signal(self: *Condition) void {
        self.notify(.one);
    }
    pub fn broadcast(self: *Condition) void {
        self.notify(.all);
    }
    fn notify(self: *Condition, who: @EnumLiteral()) void {
        _ = self.epoch.fetchAdd(1, .seq_cst);
        if (self.waiters.load(.seq_cst) != 0) futexWake(&self.epoch, who);
    }
};

/// Signalled after any waitable guest object changes to signalled, for waits
/// that watch several objects at once.
pub var object_signaled: Condition = .{};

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
    // Exactly one virtual second plus the scripted step. A real clock could not
    // land on that value, so the wait was not charged to the host.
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

test "futex mutex excludes and never strands a parked waiter" {
    // Holders sleep past the bounded spin, so waiters park; a missed wake
    // hangs the join.
    const Ctx = struct {
        mutex: Mutex = .{},
        count: usize = 0,
        fn run(ctx: *@This(), worker: usize) void {
            for (0..400) |i| {
                if (worker % 2 == 0) ctx.mutex.lock() else while (!ctx.mutex.lockTimeout(50 * std.time.ns_per_us)) {}
                defer ctx.mutex.unlock();
                const before = ctx.count;
                if (i % 16 == worker) pauseOrAdvance(20 * std.time.ns_per_us);
                ctx.count = before + 1;
            }
        }
    };
    var ctx: Ctx = .{};
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Ctx.run, .{ &ctx, i });
    for (threads) |t| t.join();
    try testing.expectEqual(@as(usize, 8 * 400), ctx.count);
    try testing.expect(ctx.mutex.tryLock());
    // Held: a bounded lock gives up no earlier than asked.
    const start = hostMonoNanoTimestamp();
    try testing.expect(!ctx.mutex.lockTimeout(5 * std.time.ns_per_ms));
    try testing.expect(hostMonoNanoTimestamp() - start >= 5 * std.time.ns_per_ms);
    ctx.mutex.unlock();
    try testing.expect(ctx.mutex.tryLock());
}

test "condition loses no wakeup between the predicate check and the park" {
    // One token handed back and forth: a single lost signal hangs the test.
    // Even turns wait under the mutex, odd ones through enter/current/park.
    const Ctx = struct {
        mutex: Mutex = .{},
        cond: Condition = .{},
        turn: std.atomic.Value(u32) = .init(0),
        const rounds = 20_000;
        fn locked(ctx: *@This()) void {
            var i: u32 = 0;
            while (i < rounds) : (i += 2) {
                ctx.mutex.lock();
                while (ctx.turn.load(.monotonic) != i) ctx.cond.wait(&ctx.mutex, null);
                ctx.turn.store(i + 1, .monotonic);
                ctx.mutex.unlock();
                ctx.cond.signal();
            }
        }
        fn lockless(ctx: *@This()) void {
            var i: u32 = 1;
            while (i < rounds) : (i += 2) {
                while (true) {
                    const seen = ctx.cond.current();
                    if (ctx.turn.load(.monotonic) == i) break;
                    ctx.cond.park(seen, null);
                }
                ctx.mutex.lock();
                ctx.turn.store(i + 1, .monotonic);
                ctx.mutex.unlock();
                ctx.cond.signal();
            }
        }
    };
    var ctx: Ctx = .{};
    const a = try std.Thread.spawn(.{}, Ctx.locked, .{&ctx});
    const b = try std.Thread.spawn(.{}, Ctx.lockless, .{&ctx});
    a.join();
    b.join();
    try testing.expectEqual(@as(u32, Ctx.rounds), ctx.turn.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), ctx.cond.waiters.load(.monotonic));
}

test "blocked waiters park instead of spinning" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const Ctx = struct {
        mutex: Mutex = .{},
        cond: Condition = .{},
        ready: bool = false,
        cpu_ns: [2]i128 = undefined,
        fn cpuNow() i128 {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.THREAD_CPUTIME_ID, &ts);
            return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
        }
        fn onCondition(ctx: *@This()) void {
            const start = cpuNow();
            ctx.mutex.lock();
            while (!ctx.ready) ctx.cond.wait(&ctx.mutex, null);
            ctx.mutex.unlock();
            ctx.cpu_ns[0] = cpuNow() - start;
        }
        fn onMutex(ctx: *@This(), held: *Mutex) void {
            const start = cpuNow();
            held.lock();
            held.unlock();
            ctx.cpu_ns[1] = cpuNow() - start;
        }
    };
    var ctx: Ctx = .{};
    var held: Mutex = .{};
    held.lock();
    const a = try std.Thread.spawn(.{}, Ctx.onCondition, .{&ctx});
    const b = try std.Thread.spawn(.{}, Ctx.onMutex, .{ &ctx, &held });
    pauseOrAdvance(200 * std.time.ns_per_ms);
    held.unlock();
    ctx.mutex.lock();
    ctx.ready = true;
    ctx.mutex.unlock();
    ctx.cond.signal();
    a.join();
    b.join();
    // Spinning would burn the whole 200ms block (less under host load).
    for (ctx.cpu_ns) |cpu_ns| try testing.expect(cpu_ns < 20 * std.time.ns_per_ms);
}

test "guestRandomBytes lock-free unseeded fast path transitions cleanly with seeded mode" {
    clearGuestSeed();
    defer clearGuestSeed();
    try testing.expect(!seededMode());
    try testing.expect(nextChildGuestSeed() == null);
    var unseeded: [16]u8 = @splat(0);
    try testing.expect(guestRandomBytes(&unseeded));

    installGuestSeed(0x1234_5678_9ABC_DEF0);
    try testing.expect(seededMode());
    var draw_a: [16]u8 = undefined;
    try testing.expect(guestRandomBytes(&draw_a));
    const child_a = nextChildGuestSeed().?;

    installGuestSeed(0x1234_5678_9ABC_DEF0);
    var draw_b: [16]u8 = undefined;
    try testing.expect(guestRandomBytes(&draw_b));
    const child_b = nextChildGuestSeed().?;
    try testing.expectEqualSlices(u8, &draw_a, &draw_b);
    try testing.expectEqual(child_a, child_b);

    clearGuestSeed();
    try testing.expect(!seededMode());
    try testing.expect(nextChildGuestSeed() == null);
}
