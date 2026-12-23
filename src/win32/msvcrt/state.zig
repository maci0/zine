//! MSVCRT process-global state shared by the stub submodules.
//!
//! Dependency-light on purpose: only `runtime` (mutex), `log` and
//! `text_utils`, so `msvcrt/*.zig` stubs can read the globals and env
//! override table without importing the `msvcrt.zig` facade — which
//! imports them for registration. That edge is the same wrong-direction
//! pattern `kernel32/state.zig` and `gdi32/state.zig` were extracted to
//! break. The facade re-exports every name here for entry points and
//! other DLLs that already name it through the facade.

const std = @import("std");
const log = @import("../../log.zig");
const runtime = @import("../../runtime.zig");
const text_utils = @import("../../text_utils.zig");

/// Argument count for the guest process (argc).
pub var global_argc: i32 = 0;
/// Argument vector for the guest process (argv).
pub var global_argv: [*]?[*:0]u8 = undefined;
/// Environment variables for the guest process (envp). A one-entry null
/// table until the loader publishes the real environment, so early
/// readers see an empty environment instead of dereferencing undefined.
pub var global_envp: [*]const ?[*:0]const u8 = &empty_envp;
var empty_envp: [1]?[*:0]const u8 = .{null};
/// Whether the guest environment has been fully initialized.
pub var global_env_initialized: bool = false;

/// True for an inherited `KEY=value` entry the guest must never receive
/// verbatim. Name matching is case-insensitive like every Windows env
/// lookup, so a host `zine_trace=` is stripped too. Only the inherited
/// block is filtered: a guest-set ZINE_* override is the guest's own
/// variable and stays visible (see `getenv`).
pub fn isOperatorEnvEntry(entry: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(entry, "ZINE_");
}

/// True when the guest enumeration blocks (PEB, guest envp) must skip an
/// inherited entry: its name is an operator ZINE_* name AND the guest has
/// not overridden it. A guest-set ZINE_* value is the guest's own variable
/// and stays visible, matching `getenv`.
pub fn guestEnvEntryHidden(entry: []const u8) bool {
    if (!isOperatorEnvEntry(entry)) return false;
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return true;
    const name = entry[0..eq];
    env_vars_mutex.lock();
    defer env_vars_mutex.unlock();
    for (msvcrt_env_vars.items) |e| {
        if (e.deleted) continue;
        if (text_utils.eqlIgnoreCaseName(e.key, name)) return false;
    }
    return true;
}

/// MSVCRT _fmode (file translation mode) global.
pub var msvcrt_fmode: u32 = 0;
/// MSVCRT _commode (commit mode) global.
pub var msvcrt_commode: u16 = 0;
/// MSVCRT _pgmptr (program name) global.
pub var msvcrt_pgmptr: ?*anyopaque = null;
/// MSVCRT _adjust_fdiv (Pentium FDIV bug workaround) global.
pub var msvcrt_adjust_fdiv: i32 = 0;
/// MSVCRT _errno global. Per guest thread, like kernel32 last-error
/// (error.zig): errno is defined per-thread in MSVCRT, so one process-wide
/// slot let thread A's failure overwrite thread B's before B read it via
/// errno()/_doserrno — silently wrong error propagation under load.
/// `msvcrt_errno_val` stays as the overflow slot (writes from threads past
/// the table drop there, never into another thread's slot); all host-side
/// access goes through getErrno/setErrno/errnoSlot below the mutex — the
/// mutex only guards slot assignment, values are plain i32 per slot.
pub var msvcrt_errno_val: i32 = 0;
const MAX_ERRNO_THREADS = @import("../thread_limits.zig").MAX_GUEST_THREADS + 1;
var errno_mutex = runtime.Mutex{};
const ErrnoEntry = struct { thread_id: u64, value: i32 };
var errno_threads: [MAX_ERRNO_THREADS]ErrnoEntry = @splat(.{ .thread_id = 0, .value = 0 });

fn errnoSlotLocked() *i32 {
    const tid = runtime.currentThreadId();
    for (&errno_threads) |*e| {
        if (e.thread_id == tid) return &e.value;
    }
    for (&errno_threads) |*e| {
        if (e.thread_id == 0) {
            e.thread_id = tid;
            return &e.value;
        }
    }
    return &msvcrt_errno_val;
}

/// Caller must hold errno_mutex OR be the slot's owning thread afterwards;
/// slot assignment needs the lock, plain value access by the owner does not.
pub fn errnoSlot() *i32 {
    errno_mutex.lock();
    defer errno_mutex.unlock();
    return errnoSlotLocked();
}
pub fn getErrno() i32 {
    errno_mutex.lock();
    defer errno_mutex.unlock();
    return errnoSlotLocked().*;
}
pub fn setErrno(v: i32) void {
    errno_mutex.lock();
    defer errno_mutex.unlock();
    errnoSlotLocked().* = v;
}
/// Clears the calling thread's entry so a recycled host thread id starts
/// at zero. Called from the guest thread exit path (process.zig).
pub fn releaseErrnoForCurrentThread() void {
    const tid = runtime.currentThreadId();
    errno_mutex.lock();
    defer errno_mutex.unlock();
    for (&errno_threads) |*e| {
        if (e.thread_id == tid) {
            e.* = .{ .thread_id = 0, .value = 0 };
            return;
        }
    }
}
/// MSVCRT __mb_cur_max (max bytes in multi-byte character) global.
pub var msvcrt_mb_cur_max: i32 = 1;

/// MSVCRT _acmdln / _wcmdln data exports: these are char*/wchar_t* pointers
/// Initialized to point to empty strings; main.zig sets _acmdln to the real command line
pub var acmdln_default: [1]u8 = .{0};
/// MSVCRT _acmdln (ANSI command line) global pointer.
pub var msvcrt_acmdln: usize = 0;
/// Guest virtual address of _acmdln on WASM.
pub var msvcrt_acmdln_guest: usize = 0; // Guest VA on WASM
pub var wcmdln_default: [2]u8 = .{ 0, 0 };
/// MSVCRT __initenv: the environment main received, which the guest's startup
/// code stores here.
pub var msvcrt_initenv: usize = 0;
/// MSVCRT _wcmdln (Unicode command line) global pointer.
pub var msvcrt_wcmdln: usize = 0;

/// MSVCRT _timezone global.
pub var msvcrt_timezone: i32 = 0;
/// MSVCRT _daylight global.
pub var msvcrt_daylight: i32 = 0;
/// MSVCRT _tzname (timezone name) global. UTC labels: the guest clock is UTC
/// with zero bias and no DST (see kernel32/time.zig GetLocalTime), so the
/// names must not claim a Pacific zone the offsets contradict.
pub var msvcrt_tzname: [2]?*anyopaque = [_]?*anyopaque{ @ptrCast(@constCast("UTC\x00")), @ptrCast(@constCast("UTC\x00")) };

/// MSVCRT _pctype table.
pub var msvcrt_pctype: [257]u16 = @as([257]u16, @splat(0));
/// Pointer to the _pctype table.
pub var msvcrt_pctype_ptr: *u16 = &msvcrt_pctype[1];
/// MSVCRT _mbctype table.
pub var msvcrt_mbctype: [257]u8 = @as([257]u8, @splat(0));
/// Represents an environment variable key-value pair.
/// `deleted` marks a tombstone: the guest removed this name, so it must
/// shadow any inherited entry of the same (or different-case) name instead
/// of re-resolving to the inherited value. Windows env lookups are
/// case-insensitive, so overrides match names ignoring case.
pub const EnvVar = struct { key: []const u8, val: []const u8, deleted: bool = false };
/// List of environment variables. Held process-lifetime, so its length is
/// capped: a guest cycling distinct names through putenv/SetEnvironmentVariable
/// would otherwise append one page-allocated key+value pair per name forever,
/// and every env lookup is a linear scan, so the table slows as it grows. The
/// cap is far above any real environment (the host block a guest inherits is
/// smaller); past it, new names are refused instead of stored, while updates
/// and deletes of already-stored names still work (they need no new slot).
pub const max_env_vars = 4096;
pub var msvcrt_env_vars: std.ArrayList(EnvVar) = .empty;
/// Guards `msvcrt_env_vars`: getenv reads it by value while putenv/
/// SetEnvironmentVariableA update entries in place and may `append`
/// (reallocating the backing store) from another guest thread. Unsynchronized,
/// a reader iterates freed storage and two writers both append over one slot.
pub var env_vars_mutex = runtime.Mutex{};

/// The first entry a delete emptied: it keeps its slot but has no name, so a
/// later set or delete of any name cannot match it and would append a second
/// entry. Handing it back lets the caller overwrite in place, which keeps a
/// guest cycling one variable's value to a single slot.
pub fn takeEnvTombstone(vars: []EnvVar) ?*EnvVar {
    for (vars) |*v| {
        if (v.deleted and v.key.len == 0) return v;
    }
    return null;
}

/// Set `name` to `value`, or delete it when `value` is null, in the override
/// table. Lookups are case-insensitive, so a differently-cased name updates
/// the entry in place instead of leaving a stale duplicate behind; a delete
/// tombstones the matching entry (or appends one) so it shadows any inherited
/// value. Returns false on allocation failure or a full table.
pub fn setEnvVar(name: []const u8, value: ?[]const u8) bool {
    env_vars_mutex.lock();
    defer env_vars_mutex.unlock();
    return storeEnvVar(std.heap.page_allocator, name, value) catch |err| {
        log.err("MSVCRT: setEnvVar('{s}') failed, environment unchanged: {t}", .{ name, err });
        return false;
    };
}

fn storeEnvVar(gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) error{OutOfMemory}!bool {
    for (msvcrt_env_vars.items) |*entry| {
        if (!text_utils.eqlIgnoreCaseName(entry.key, name)) continue;
        // Already deleted: a retried delete of the same name is a no-op.
        if (value == null and entry.deleted) return true;
        const val: []const u8 = if (value) |v| try gpa.dupe(u8, v) else "";
        if (!entry.deleted) gpa.free(entry.val);
        entry.val = val;
        entry.deleted = value == null;
        // The tombstone keeps its name only while an inherited variable
        // needs shadowing; otherwise any later name may reuse the entry.
        if (entry.deleted and !inheritedEnvHas(name)) {
            gpa.free(entry.key);
            entry.key = "";
        }
        return true;
    }
    const key = try gpa.dupe(u8, name);
    errdefer gpa.free(key);
    const val: []const u8 = if (value) |v| try gpa.dupe(u8, v) else "";
    errdefer gpa.free(val);
    if (try addEnvEntry(gpa, .{ .key = key, .val = val, .deleted = value == null })) return true;
    gpa.free(key);
    gpa.free(val);
    return false;
}

/// Whether the environment block zine started with holds `name`.
fn inheritedEnvHas(name: []const u8) bool {
    if (!global_env_initialized) return false;
    var i: usize = 0;
    while (global_envp[i]) |entry| : (i += 1) {
        const text = std.mem.span(entry);
        const eq = std.mem.findScalar(u8, text, '=') orelse continue;
        if (text_utils.eqlIgnoreCaseName(text[0..eq], name)) return true;
    }
    return false;
}

/// Stores a name the table does not hold yet; false when the table is full.
/// Caller holds `env_vars_mutex`.
fn addEnvEntry(gpa: std.mem.Allocator, entry: EnvVar) error{OutOfMemory}!bool {
    // A delete empties the entry it used, so its name no longer matches it.
    // Reclaim that entry instead of appending: set/delete cycling costs one
    // slot rather than one per cycle.
    if (takeEnvTombstone(msvcrt_env_vars.items)) |slot| {
        slot.* = entry;
        return true;
    }
    if (msvcrt_env_vars.items.len >= max_env_vars) return false;
    try msvcrt_env_vars.append(gpa, entry);
    return true;
}

test "operator env entry filter is case-insensitive on the ZINE_ prefix" {
    try std.testing.expect(isOperatorEnvEntry("ZINE_TRACE=1"));
    try std.testing.expect(isOperatorEnvEntry("zine_web_host=127.0.0.1"));
    try std.testing.expect(!isOperatorEnvEntry("ZINE=1"));
    try std.testing.expect(!isOperatorEnvEntry("PATH=/usr/bin"));
    try std.testing.expect(!isOperatorEnvEntry(""));
}

test "a refused environment variable frees its copies" {
    const saved_vars = msvcrt_env_vars;
    defer msvcrt_env_vars = saved_vars;
    // testing.allocator fails the test on a leak.
    var full: [max_env_vars]EnvVar = @splat(.{ .key = "TAKEN", .val = "" });
    msvcrt_env_vars = .initBuffer(&full);
    msvcrt_env_vars.items.len = full.len;
    try std.testing.expect(!try storeEnvVar(std.testing.allocator, "NEW", "value"));
    try std.testing.expect(!try storeEnvVar(std.testing.allocator, "GONE", null));
    // A failed second copy releases the first.
    msvcrt_env_vars = .empty;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, storeEnvVar(failing.allocator(), "NEW", "value"));
}

test "deleting an overridden variable does not bring the inherited one back" {
    const saved_vars = msvcrt_env_vars;
    const saved_envp = global_envp;
    const saved_initialized = global_env_initialized;
    msvcrt_env_vars = .empty;
    const block = [_]?[*:0]const u8{ "Inherited=host", null };
    global_envp = &block;
    global_env_initialized = true;
    defer {
        for (msvcrt_env_vars.items) |v| {
            std.heap.page_allocator.free(v.key);
            std.heap.page_allocator.free(v.val);
        }
        msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt_env_vars = saved_vars;
        global_envp = saved_envp;
        global_env_initialized = saved_initialized;
    }
    const getenv = @import("process.zig").getenv;
    try std.testing.expect(setEnvVar("INHERITED", "guest"));
    try std.testing.expect(setEnvVar("inherited", null));
    try std.testing.expect(getenv(@intFromPtr("INHERITED")) == null);
    try std.testing.expectEqual(@as(usize, 1), msvcrt_env_vars.items.len);
}
