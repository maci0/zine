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
    const tid = std.Thread.getCurrentId();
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
    const tid = std.Thread.getCurrentId();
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
/// value. Returns false on allocation failure.
pub fn setEnvVar(name: []const u8, value: ?[]const u8) bool {
    env_vars_mutex.lock();
    defer env_vars_mutex.unlock();
    if (value) |v| {
        for (msvcrt_env_vars.items) |*entry| {
            if (!text_utils.eqlIgnoreCaseName(entry.key, name)) continue;
            const val_dupe = std.heap.page_allocator.dupe(u8, v) catch |err| {
                log.err("MSVCRT: setEnvVar('{s}') value copy failed, previous value kept: {t}", .{ name, err });
                return false;
            };
            if (entry.deleted) {
                entry.deleted = false;
            } else {
                std.heap.page_allocator.free(entry.val);
            }
            entry.val = val_dupe;
            return true;
        }
        const key_dupe = std.heap.page_allocator.dupe(u8, name) catch |err| {
            log.err("MSVCRT: setEnvVar('{s}') name copy failed, variable not set: {t}", .{ name, err });
            return false;
        };
        errdefer std.heap.page_allocator.free(key_dupe);
        const val_dupe = std.heap.page_allocator.dupe(u8, v) catch |err| {
            log.err("MSVCRT: setEnvVar('{s}') value copy failed, variable not set: {t}", .{ name, err });
            return false;
        };
        errdefer std.heap.page_allocator.free(val_dupe);
        // A delete empties the entry it used, so the name no longer matches
        // it and this set would append a second one. Reclaim that entry
        // instead: set/delete cycling costs one slot rather than one per cycle.
        if (takeEnvTombstone(msvcrt_env_vars.items)) |slot| {
            slot.* = .{ .key = key_dupe, .val = val_dupe };
            return true;
        }
        if (msvcrt_env_vars.items.len >= max_env_vars) return false;
        // The errdefers above never fire in this bool-returning fn, so a
        // failed append must free both dupes itself.
        msvcrt_env_vars.append(std.heap.page_allocator, .{ .key = key_dupe, .val = val_dupe }) catch |err| {
            log.err("MSVCRT: setEnvVar('{s}') append failed, variable not set: {t}", .{ name, err });
            std.heap.page_allocator.free(key_dupe);
            std.heap.page_allocator.free(val_dupe);
            return false;
        };
        return true;
    }
    for (msvcrt_env_vars.items) |*entry| {
        if (!entry.deleted and text_utils.eqlIgnoreCaseName(entry.key, name)) {
            std.heap.page_allocator.free(entry.val);
            std.heap.page_allocator.free(entry.key);
            entry.key = "";
            entry.val = "";
            entry.deleted = true;
            return true;
        }
        // Already deleted: a retried delete of the same name is a no-op, not
        // a second tombstone. Without this a setup step deleting an absent
        // variable grows the override list by one entry per attempt.
        if (entry.deleted and text_utils.eqlIgnoreCaseName(entry.key, name)) return true;
    }
    const key_dupe = std.heap.page_allocator.dupe(u8, name) catch |err| {
        log.err("MSVCRT: setEnvVar('{s}') delete-tombstone copy failed, delete not recorded: {t}", .{ name, err });
        return false;
    };
    errdefer std.heap.page_allocator.free(key_dupe);
    if (takeEnvTombstone(msvcrt_env_vars.items)) |slot| {
        slot.* = .{ .key = key_dupe, .val = "", .deleted = true };
        return true;
    }
    if (msvcrt_env_vars.items.len >= max_env_vars) return false;
    msvcrt_env_vars.append(std.heap.page_allocator, .{ .key = key_dupe, .val = "", .deleted = true }) catch |err| {
        log.err("MSVCRT: setEnvVar('{s}') delete-tombstone append failed, delete not recorded: {t}", .{ name, err });
        std.heap.page_allocator.free(key_dupe);
        return false;
    };
    return true;
}

test "operator env entry filter is case-insensitive on the ZINE_ prefix" {
    try std.testing.expect(isOperatorEnvEntry("ZINE_TRACE=1"));
    try std.testing.expect(isOperatorEnvEntry("zine_web_host=127.0.0.1"));
    try std.testing.expect(!isOperatorEnvEntry("ZINE=1"));
    try std.testing.expect(!isOperatorEnvEntry("PATH=/usr/bin"));
    try std.testing.expect(!isOperatorEnvEntry(""));
}
