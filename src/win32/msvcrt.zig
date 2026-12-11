//! MSVCRT.dll (Microsoft C Runtime) implementation.
//!
//! This module provides a subset of the standard C runtime library functions
//! required by Win32 applications, including memory management, string
//! manipulation, file I/O, and process control.

const std = @import("std");
const env = @import("../loader/env.zig");
const io = @import("msvcrt/io.zig");
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const text_utils = @import("../text_utils.zig");

// --- Global State ---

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
const MAX_ERRNO_THREADS = @import("thread_limits.zig").MAX_GUEST_THREADS + 1;
var errno_mutex = @import("../runtime.zig").Mutex{};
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
var acmdln_default: [1]u8 = .{0};
/// MSVCRT _acmdln (ANSI command line) global pointer.
pub var msvcrt_acmdln: usize = 0;
/// Guest virtual address of _acmdln on WASM.
pub var msvcrt_acmdln_guest: usize = 0; // Guest VA on WASM
var wcmdln_default: [2]u8 = .{ 0, 0 };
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
pub var env_vars_mutex = @import("../runtime.zig").Mutex{};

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

const string = @import("msvcrt/string.zig");
const process = @import("msvcrt/process.zig");
const mem = @import("msvcrt/mem.zig");
const math = @import("msvcrt/math.zig");
const misc = @import("msvcrt/misc.zig");
const posix_fs = @import("posix_fs.zig");
const path = @import("msvcrt/path.zig");
const except = @import("msvcrt/except.zig");
const time_mod = @import("msvcrt/time.zig");
const file = @import("msvcrt/file.zig");
const fmt = @import("msvcrt/fmt.zig");

/// Registers MSVCRT built-in exports in the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    string.init_pctype();
    io.initPioinfo();
    // Initialize data export pointers to defaults (can't do at comptime)
    if (msvcrt_acmdln == 0) msvcrt_acmdln = @intFromPtr(&acmdln_default);
    if (msvcrt_wcmdln == 0) msvcrt_wcmdln = @intFromPtr(&wcmdln_default);
    const m = "MSVCRT.dll";

    // Get or allocate guest globals block (returns 0 on native x86 32-bit)
    const g_base = process.ensureGuestGlobals();
    const exportAddr = struct {
        fn f(base: u32, offset: u32, host_ptr: anytype) usize {
            if (base != 0) return base + offset;
            return @intFromPtr(host_ptr);
        }
    }.f;

    // Data Exports
    try environment.addBuiltinDataExport(m, "_timezone", exportAddr(g_base, process.g_timezone, &msvcrt_timezone), @sizeOf(@TypeOf(msvcrt_timezone)));
    try environment.addBuiltinDataExport(m, "_daylight", exportAddr(g_base, process.g_daylight, &msvcrt_daylight), @sizeOf(@TypeOf(msvcrt_daylight)));
    try environment.addBuiltinDataExport(m, "_tzname", exportAddr(g_base, process.g_tzname, &msvcrt_tzname), @sizeOf(@TypeOf(msvcrt_tzname)));
    try environment.addBuiltinExportComptime(m, "__p__timezone", process.p_timezone);
    try environment.addBuiltinExportComptime(m, "__p__daylight", process.p_daylight);
    try environment.addBuiltinExportComptime(m, "__p__tzname", process.p_tzname);
    try environment.addBuiltinDataExport(m, "_adjust_fdiv", exportAddr(g_base, process.g_adjust_fdiv, &msvcrt_adjust_fdiv), @sizeOf(@TypeOf(msvcrt_adjust_fdiv)));
    try environment.addBuiltinDataExport(m, "__mb_cur_max", exportAddr(g_base, process.g_mb_cur_max, &msvcrt_mb_cur_max), @sizeOf(@TypeOf(msvcrt_mb_cur_max)));
    try environment.addBuiltinDataExport(m, "_iob", io.get_iob_guest_addr(), @sizeOf(@TypeOf(io.msvcrt_iob)));
    try environment.addBuiltinDataExport(m, "__pioinfo", io.get_pioinfo_guest_addr(), @sizeOf(@TypeOf(io.pioinfo)));
    try environment.addBuiltinDataExport(m, "_nhandle", exportAddr(g_base, process.g_nhandle, &io.nhandle), @sizeOf(@TypeOf(io.nhandle)));
    try environment.addBuiltinDataExport(m, "_acmdln", exportAddr(g_base, process.g_acmdln, &msvcrt_acmdln), @sizeOf(@TypeOf(msvcrt_acmdln)));
    try environment.addBuiltinDataExport(m, "_wcmdln", exportAddr(g_base, process.g_wcmdln, &msvcrt_wcmdln), @sizeOf(@TypeOf(msvcrt_wcmdln)));

    // Process & Startup
    try environment.addBuiltinExportComptime(m, "__wgetmainargs", process.wgetmainargs);
    try environment.addBuiltinExportComptime(m, "__getmainargs", process.getmainargs);
    try environment.addBuiltinExportComptime(m, "exit", process.exit);
    try environment.addBuiltinExportComptime(m, "_exit", process.exit);
    try environment.addBuiltinExportComptime(m, "_XcptFilter", process.stub_XcptFilter);
    try environment.addBuiltinExportComptime(m, "_initterm", process.initterm);
    try environment.addBuiltinExportComptime(m, "_initterm_e", process.initterm_e);
    try environment.addBuiltinExportComptime(m, "_controlfp", math.controlfp);
    try environment.addBuiltinExportComptime(m, "__set_app_type", process.stub_set_app_type);
    try environment.addBuiltinExportComptime(m, "_set_app_type", process.stub_set_app_type);
    try environment.addBuiltinExportComptime(m, "__setusermatherr", math.stub_setusermatherr);
    try environment.addBuiltinExportComptime(m, "__p__fmode", process.p_fmode);
    try environment.addBuiltinExportComptime(m, "__p__commode", process.p_commode);
    try environment.addBuiltinExportComptime(m, "__p___initenv", process.p_initenv);
    try environment.addBuiltinExportComptime(m, "__p__pgmptr", process.p_pgmptr);
    try environment.addBuiltinExportComptime(m, "__p___argc", process.p_argc);
    try environment.addBuiltinExportComptime(m, "__p___argv", process.p_argv);
    try environment.addBuiltinExportComptime(m, "__p__environ", process.p_environ);
    try environment.addBuiltinExportComptime(m, "__p__wenviron", process.p_environ);
    try environment.addBuiltinExportComptime(m, "_spawnvp", process.spawnvp);
    try environment.addBuiltinExportComptime(m, "_spawnv", process.spawnvp);
    try environment.addBuiltinExportComptime(m, "signal", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "__dllonexit", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "_onexit", onexit);
    try environment.addBuiltinExportComptime(m, "_purecall", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_seh_longjmp_unwind", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "__CxxFrameHandler", @import("msvcrt/cxxeh.zig").CxxFrameHandler);

    // Memory
    try environment.addBuiltinExportComptime(m, "malloc", mem.malloc);
    try environment.addBuiltinExportComptime(m, "calloc", mem.calloc);
    try environment.addBuiltinExportComptime(m, "realloc", mem.realloc);
    try environment.addBuiltinExportComptime(m, "free", mem.stub_free);
    try environment.addBuiltinExportComptime(m, "??2@YAPAXI@Z", mem.malloc);
    try environment.addBuiltinExportComptime(m, "??3@YAXPAX@Z", mem.stub_free);

    // ANSI String & Memory
    try environment.addBuiltinExportComptime(m, "strlen", string.strlen);
    try environment.addBuiltinExportComptime(m, "strcpy", string.strcpy);
    try environment.addBuiltinExportComptime(m, "strncpy", string.strncpy);
    try environment.addBuiltinExportComptime(m, "strcat", string.strcat);
    try environment.addBuiltinExportComptime(m, "strncat", string.strncat);
    try environment.addBuiltinExportComptime(m, "strcmp", string.strcmp);
    try environment.addBuiltinExportComptime(m, "strncmp", string.strncmp);
    try environment.addBuiltinExportComptime(m, "_stricmp", string.stricmp);
    try environment.addBuiltinExportComptime(m, "_strcmpi", string.stricmp);
    try environment.addBuiltinExportComptime(m, "_strnicmp", string.strnicmp);
    try environment.addBuiltinExportComptime(m, "strchr", string.strchr);
    try environment.addBuiltinExportComptime(m, "strrchr", string.strrchr);
    try environment.addBuiltinExportComptime(m, "strstr", string.strstr);
    try environment.addBuiltinExportComptime(m, "strpbrk", string.strpbrk);
    try environment.addBuiltinExportComptime(m, "strcspn", string.strcspn);
    try environment.addBuiltinExportComptime(m, "strtok", string.strtok);
    try environment.addBuiltinExportComptime(m, "_strdup", string.strdup);
    try environment.addBuiltinExportComptime(m, "_wcsdup", string.wcsdup);
    try environment.addBuiltinExportComptime(m, "memset", mem.memset);
    try environment.addBuiltinExportComptime(m, "memcpy", mem.memcpy);
    try environment.addBuiltinExportComptime(m, "memmove", mem.memmove);
    try environment.addBuiltinExportComptime(m, "memcmp", mem.memcmp);
    try environment.addBuiltinExportComptime(m, "_memicmp", mem.memicmp);
    try environment.addBuiltinExportComptime(m, "atoi", string.atoi);
    try environment.addBuiltinExportComptime(m, "atol", string.atoi);
    try environment.addBuiltinExportComptime(m, "_itoa", string.itoa);
    try environment.addBuiltinExportComptime(m, "_ltoa", string.itoa);
    try environment.addBuiltinExportComptime(m, "_ultoa", string.itoa);
    try environment.addBuiltinExportComptime(m, "strtoul", string.strtoul);
    try environment.addBuiltinExportComptime(m, "strtol", string.strtol);
    try environment.addBuiltinExportComptime(m, "strerror", misc.stub_ignore_ptr);

    // UCRT compatibility (for MinGW-compiled binaries that link against api-ms-win-crt-*)
    try environment.addBuiltinExportComptime(m, "atof", string.atof);
    try environment.addBuiltinExportComptime(m, "abort", process.abort);
    try environment.addBuiltinExportComptime(m, "_crt_atexit", process.stub_crt_atexit);
    try environment.addBuiltinExportComptime(m, "__acrt_iob_func", file.acrt_iob_func);
    try environment.addBuiltinExportComptime(m, "__stdio_common_vfprintf", fmt.stdio_common_vfprintf);
    try environment.addBuiltinExportComptime(m, "__stdio_common_vsprintf", fmt.stdio_common_vsprintf);
    try environment.addBuiltinExportComptime(m, "__stdio_common_vfscanf", fmt.stdio_common_vfscanf);
    try environment.addBuiltinExportComptime(m, "_configure_narrow_argv", process.stub_set_app_type);
    try environment.addBuiltinExportComptime(m, "_initialize_narrow_environment", process.stub_set_app_type);
    try environment.addBuiltinExportComptime(m, "_set_new_mode", process.stub_set_app_type);
    try environment.addBuiltinExportComptime(m, "_set_invalid_parameter_handler", process.stub_set_app_type);
    try environment.addBuiltinExportComptime(m, "asctime", time_mod.asctime);
    try environment.addBuiltinExportComptime(m, "_time64", time_mod.time64);
    try environment.addBuiltinExportComptime(m, "_localtime64", time_mod.localtime64);
    try environment.addBuiltinExportComptime(m, "_gmtime64", time_mod.gmtime64);
    try environment.addBuiltinExportComptime(m, "_mktime64", time_mod.mktime64);
    try environment.addBuiltinExportComptime(m, "_ftime64", time_mod.ftime64);
    try environment.addBuiltinExportComptime(m, "pow", math.pow);
    try environment.addBuiltinExportComptime(m, "_strerror", misc.stub_ignore_ptr);

    // Wide String
    try environment.addBuiltinExportComptime(m, "wcslen", string.wcslen);
    try environment.addBuiltinExportComptime(m, "wcscpy", string.wcscpy);
    try environment.addBuiltinExportComptime(m, "wcsncpy", string.wcsncpy);
    try environment.addBuiltinExportComptime(m, "wcscat", string.wcscat);
    try environment.addBuiltinExportComptime(m, "wcscmp", string.wcscmp);
    try environment.addBuiltinExportComptime(m, "wcsncmp", string.wcsncmp);
    try environment.addBuiltinExportComptime(m, "_wcsicmp", string.wcsicmp);
    try environment.addBuiltinExportComptime(m, "_wcsnicmp", string.wcsnicmp);
    try environment.addBuiltinExportComptime(m, "wcschr", string.wcschr);
    try environment.addBuiltinExportComptime(m, "_wcsupr", string.wcsupr);
    try environment.addBuiltinExportComptime(m, "wcstol", string.wcstol);
    try environment.addBuiltinExportComptime(m, "_wtoi", string.wtoi);
    try environment.addBuiltinExportComptime(m, "_wtol", string.wtoi);

    // File I/O (fd-based)
    try environment.addBuiltinExportComptime(m, "_access", file.access);
    try environment.addBuiltinExportComptime(m, "_getcwd", path.getcwd);
    try environment.addBuiltinExportComptime(m, "_sopen", file.sopen);
    try environment.addBuiltinExportComptime(m, "_read", file.read);
    try environment.addBuiltinExportComptime(m, "_write", file.write);
    try environment.addBuiltinExportComptime(m, "_lseek", file.lseek);
    try environment.addBuiltinExportComptime(m, "_close", file.close);
    try environment.addBuiltinExportComptime(m, "_tell", file.tell);
    try environment.addBuiltinExportComptime(m, "_chsize", file.chsize);
    try environment.addBuiltinExportComptime(m, "_filelength", file.filelength);
    try environment.addBuiltinExportComptime(m, "_fstat", file.fstat);
    try environment.addBuiltinExportComptime(m, "_getch", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_stat", file.stat);
    try environment.addBuiltinExportComptime(m, "_get_osfhandle", file.get_osfhandle);
    try environment.addBuiltinExportComptime(m, "_open_osfhandle", file.open_osfhandle);
    try environment.addBuiltinExportComptime(m, "_isatty", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_unlink", file.unlink);
    try environment.addBuiltinExportComptime(m, "_dup", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_dup2", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_chdir", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_chdrive", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "remove", file.unlink);
    try environment.addBuiltinExportComptime(m, "rename", file.rename);
    try environment.addBuiltinExportComptime(m, "_searchenv", path.searchenv);
    try environment.addBuiltinExportComptime(m, "_setmode", io.stub_setmode);

    // Stdio forward to io.zig
    try environment.addBuiltinExportComptime(m, "fopen", io.fopen);
    try environment.addBuiltinExportComptime(m, "fclose", io.fclose);
    try environment.addBuiltinExportComptime(m, "fread", io.fread);
    try environment.addBuiltinExportComptime(m, "fwrite", io.fwrite);
    try environment.addBuiltinExportComptime(m, "fseek", io.fseek);
    try environment.addBuiltinExportComptime(m, "ftell", io.ftell);
    try environment.addBuiltinExportComptime(m, "fgetc", io.fgetc);
    try environment.addBuiltinExportComptime(m, "getc", io.fgetc);
    try environment.addBuiltinExportComptime(m, "getchar", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "putchar", io.putchar);
    try environment.addBuiltinExportComptime(m, "fputc", io.fputc);
    try environment.addBuiltinExportComptime(m, "putc", io.fputc);
    try environment.addBuiltinExportComptime(m, "puts", fmt.puts);
    try environment.addBuiltinExportComptime(m, "fputs", fmt.fputs);
    try environment.addBuiltinExportComptime(m, "ungetc", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "fflush", io.fflush);
    try environment.addBuiltinExportComptime(m, "_flushall", io._flushall);
    try environment.addBuiltinExportComptime(m, "setvbuf", io.setvbuf);
    try environment.addBuiltinExportComptime(m, "rewind", io.rewind);
    try environment.addBuiltinExportComptime(m, "ferror", io.ferror);
    try environment.addBuiltinExportComptime(m, "feof", io.feof);
    try environment.addBuiltinExportComptime(m, "freopen", io.freopen);
    try environment.addBuiltinExportComptime(m, "fgets", io.fgets);
    try environment.addBuiltinExportComptime(m, "_fsopen", io.fsopen);
    try environment.addBuiltinExportComptime(m, "_fcloseall", io._fcloseall);
    try environment.addBuiltinExportComptime(m, "__p__iob", io.p_iob);

    // Formatted I/O — variadic functions use addBuiltinExportComptimeVA
    // which passes a translated guest stack va_list as the last argument.
    try environment.addBuiltinExportComptimeVA(m, "printf", fmt.printf, 1);
    try environment.addBuiltinExportComptime(m, "vprintf", fmt.vprintf);
    try environment.addBuiltinExportComptimeVA(m, "fprintf", io.fprintf, 2);
    try environment.addBuiltinExportComptime(m, "fwprintf", io.fwprintf);
    try environment.addBuiltinExportComptime(m, "vfprintf", fmt.vfprintf);
    try environment.addBuiltinExportComptime(m, "_vsnprintf", fmt.vsnprintf);
    try environment.addBuiltinExportComptimeVA(m, "_snprintf", fmt.snprintf, 3);
    try environment.addBuiltinExportComptimeVA(m, "sprintf", fmt.sprintf, 2);
    try environment.addBuiltinExportComptimeVA(m, "swprintf", fmt.swprintf, 2);
    try environment.addBuiltinExportComptimeVA(m, "sscanf", fmt.sscanf, 2);
    try environment.addBuiltinExportComptime(m, "tmpfile", misc.stub_ignore_ptr);

    // Char Types & Locale
    try environment.addBuiltinDataExport(m, "_pctype", exportAddr(g_base, process.g_pctype_ptr, &msvcrt_pctype_ptr), @sizeOf(@TypeOf(msvcrt_pctype_ptr)));
    try environment.addBuiltinExportComptime(m, "__p__pctype", string.p_pctype);
    try environment.addBuiltinExportComptime(m, "isalnum", string.isalnum);
    try environment.addBuiltinExportComptime(m, "isalpha", string.isalpha);
    try environment.addBuiltinExportComptime(m, "isdigit", string.isdigit);
    try environment.addBuiltinExportComptime(m, "isxdigit", string.isxdigit);
    try environment.addBuiltinExportComptime(m, "isspace", string.isspace);
    try environment.addBuiltinExportComptime(m, "isprint", string.isprint);
    try environment.addBuiltinExportComptime(m, "ispunct", string.ispunct);
    try environment.addBuiltinExportComptime(m, "isupper", string.isupper);
    try environment.addBuiltinExportComptime(m, "islower", string.islower);
    try environment.addBuiltinExportComptime(m, "_open", file.sopen); // _open is _sopen with 0 shflags
    try environment.addBuiltinExportComptime(m, "tolower", string.tolower);
    try environment.addBuiltinExportComptime(m, "toupper", string.toupper);
    try environment.addBuiltinExportComptime(m, "iswctype", string.iswctype);
    try environment.addBuiltinExportComptime(m, "towlower", string.towlower);
    try environment.addBuiltinExportComptime(m, "towupper", string.towupper);
    try environment.addBuiltinExportComptime(m, "mbtowc", misc.mbtowc);
    try environment.addBuiltinExportComptime(m, "setlocale", misc.setlocale);
    try environment.addBuiltinExportComptime(m, "_isctype", string.isctype);

    // Multi-byte String
    try environment.addBuiltinExportComptime(m, "_ismbcspace", string.ismbcspace);
    try environment.addBuiltinExportComptime(m, "_ismbcalnum", string.isalnum);
    try environment.addBuiltinExportComptime(m, "_ismbcdigit", string.isdigit);
    try environment.addBuiltinExportComptime(m, "_ismbcalpha", string.isalpha);
    try environment.addBuiltinExportComptime(m, "_ismbblead", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_mbscspn", string.strcspn);
    try environment.addBuiltinExportComptime(m, "_mbsspn", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_mbsstr", string.strstr);
    try environment.addBuiltinExportComptime(m, "_mbsinc", string.mbsinc);
    try environment.addBuiltinExportComptime(m, "_mbschr", string.strchr);
    try environment.addBuiltinExportComptime(m, "_mbsrchr", string.strrchr);
    try environment.addBuiltinExportComptime(m, "_mbsncmp", string.strncmp);
    try environment.addBuiltinExportComptime(m, "_mbscmp", string.strcmp);
    try environment.addBuiltinExportComptime(m, "_mbsicmp", string.mbsicmp);
    try environment.addBuiltinExportComptime(m, "_mbsnbcpy", string.strncpy);
    try environment.addBuiltinExportComptime(m, "_mbsnbcmp", string.strncmp);
    try environment.addBuiltinExportComptime(m, "_mbsnbicmp", string.strnicmp);
    try environment.addBuiltinExportComptime(m, "_mbspbrk", string.strpbrk);
    try environment.addBuiltinExportComptime(m, "_mbstok", string.strtok);
    try environment.addBuiltinExportComptime(m, "_mbccpy", string.mbccpy);
    try environment.addBuiltinExportComptime(m, "_mbclen", string.mbclen);
    try environment.addBuiltinExportComptime(m, "_mbsdec", string.mbsdec);
    try environment.addBuiltinExportComptime(m, "_mbstrlen", string.strlen);
    try environment.addBuiltinExportComptime(m, "_mbctolower", string.tolower);
    try environment.addBuiltinExportComptime(m, "_mbctoupper", string.toupper);
    try environment.addBuiltinDataExport(m, "_mbctype", exportAddr(g_base, process.g_mbctype_array, &msvcrt_mbctype), @sizeOf(@TypeOf(msvcrt_mbctype)));
    try environment.addBuiltinExportComptime(m, "_mbslwr", string.strlwr);
    try environment.addBuiltinExportComptime(m, "_mbsupr", string.strupr);
    try environment.addBuiltinExportComptime(m, "_strupr", string.strupr);
    try environment.addBuiltinExportComptime(m, "_setmbcp", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_getmbcp", misc.stub_ignore_i32);

    // Jmp. Publish the two stub addresses the interpreter special-cases in
    // its native-call dispatcher (_EH_prolog, _ftol below) through the
    // platform handoff leaf, so x86/execute.zig never imports this layer.
    const handoff = @import("../platform/interpreter_handoff.zig");
    handoff.eh_prolog_addr = @intFromPtr(except.stub_EH_prolog);
    handoff.ftol_addr = @intFromPtr(math.ftol);
    try environment.addBuiltinExport(m, "_EH_prolog", @intFromPtr(except.stub_EH_prolog));
    try environment.addBuiltinExport(m, "_setjmp3", @intFromPtr(except.setjmp3));
    try environment.addBuiltinExport(m, "longjmp", @intFromPtr(except.longjmp));

    // Misc
    try environment.addBuiltinExportComptime(m, "qsort", misc.qsort);
    try environment.addBuiltinExportComptime(m, "bsearch", misc.bsearch);
    try environment.addBuiltinExportComptime(m, "tmpnam", path.tmpnam);
    try environment.addBuiltinExportComptime(m, "_tempnam", path.tempnam);
    try environment.addBuiltinExportComptime(m, "_mktemp", path.mktemp);
    try environment.addBuiltinExportComptime(m, "_splitpath", path.splitpath);
    try environment.addBuiltinExportComptime(m, "_makepath", path.makepath);
    try environment.addBuiltinExportComptime(m, "_fullpath", path.fullpath);
    try environment.addBuiltinExportComptime(m, "getenv", process.getenv);
    try environment.addBuiltinExportComptime(m, "_putenv", process.putenv);
    try environment.addBuiltinExportComptime(m, "_errno", misc.errno);
    try environment.addBuiltinExportComptime(m, "__doserrno", misc.errno);
    try environment.addBuiltinExportComptime(m, "_except_handler3", except.except_handler3);
    try environment.addBuiltinExportComptime(m, "_ftime", time_mod.ftime);
    try environment.addBuiltinExportComptime(m, "time", time_mod.time);
    try environment.addBuiltinExportComptime(m, "localtime", time_mod.localtime);
    try environment.addBuiltinExportComptime(m, "gmtime", time_mod.gmtime);
    try environment.addBuiltinExportComptime(m, "difftime", time_mod.difftime);
    try environment.addBuiltinExportComptime(m, "_difftime64", time_mod.difftime64);
    try environment.addBuiltinExportComptime(m, "strftime", time_mod.strftime);
    try environment.addBuiltinExportComptime(m, "_strtime", time_mod.strtime);
    try environment.addBuiltinExportComptime(m, "_strdate", time_mod.strdate);
    try environment.addBuiltinExportComptime(m, "_tzset", time_mod.tzset);
    try environment.addBuiltinExportComptime(m, "ctime", time_mod.ctime);
    try environment.addBuiltinExportComptime(m, "rand", misc.rand);
    try environment.addBuiltinExportComptime(m, "srand", misc.srand);
    try environment.addBuiltinExportComptime(m, "ceil", math.ceil);
    try environment.addBuiltinExportComptime(m, "floor", math.floor);
    try environment.addBuiltinExport(m, "_ftol", @intFromPtr(math.ftol));
    try environment.addBuiltinExportComptime(m, "_flsbuf", io.fputc);
    try environment.addBuiltinExportComptime(m, "_filbuf", io.fgetc);
    try environment.addBuiltinExportComptime(m, "_utime", time_mod.stub_utime);
    try environment.addBuiltinExportComptime(m, "_futime", time_mod.stub_futime);
    try environment.addBuiltinExportComptime(m, "_osver", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "__unDName", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "_atoldbl", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_adj_fdiv_r", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_findfirst", file.stub_findfirst);
    try environment.addBuiltinExportComptime(m, "_findnext", file.stub_findnext);
    try environment.addBuiltinExportComptime(m, "_findclose", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "__p___wargv", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "__p__wpgmptr", misc.stub_ignore_ptr);

    // --- Remaining MSVCRT stubs for 100% win2k coverage ---
    try environment.addBuiltinExportComptime(m, "??1type_info@@UAE@XZ", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_CxxThrowException", CxxThrowException);
    try environment.addBuiltinExportComptime(m, "?terminate@@YAXXZ", terminate);
    try environment.addBuiltinExportComptime(m, "_wcsrev", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "wcsspn", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptimeVA(m, "_snwprintf", fmt.snwprintf, 3);
    try environment.addBuiltinExportComptime(m, "_pclose", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "_popen", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "iswspace", string.iswspace);
    try environment.addBuiltinExportComptime(m, "iswdigit", string.iswdigitW);
    try environment.addBuiltinExportComptime(m, "wcsrchr", string.wcsrchr);
    try environment.addBuiltinExportComptime(m, "iswalpha", string.iswalpha);
    try environment.addBuiltinExportComptime(m, "wcstoul", string.wcstol);
    try environment.addBuiltinExportComptime(m, "iswxdigit", string.iswxdigitW);
    try environment.addBuiltinExportComptime(m, "_pipe", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptimeVA(m, "swscanf", fmt.swscanf, 2);
    try environment.addBuiltinExportComptime(m, "wcsstr", string.wcsstr);
    try environment.addBuiltinExportComptime(m, "_vsnwprintf", fmt.vsnwprintf);
    try environment.addBuiltinExportComptime(m, "_wcslwr", string.wcslwr);
    try environment.addBuiltinExportComptime(m, "_getdcwd", path.getcwd);
    try environment.addBuiltinExportComptime(m, "_itow", string.itoa);
    try environment.addBuiltinExportComptime(m, "wcstok", misc.stub_ignore_ptr);
    try environment.addBuiltinExportComptime(m, "_ltow", string.itoa);
    try environment.addBuiltinExportComptime(m, "_wsplitpath", path.splitpath);
    try environment.addBuiltinExportComptime(m, "wcstod", misc.stub_ignore_i32);
    try environment.addBuiltinExportComptime(m, "wcscoll", string.wcscmp);

    // --- Additional MSVCRT stubs ---
    try environment.addBuiltinExportComptime(m, "abs", misc.abs);
    try environment.addBuiltinExportComptime(m, "labs", misc.labs);
    try environment.addBuiltinExportComptime(m, "llabs", misc.llabs);
    try environment.addBuiltinExportComptime(m, "clock", time_mod.clock);
    try environment.addBuiltinExportComptime(m, "_lock", misc.stub_noop1);
    try environment.addBuiltinExportComptime(m, "_unlock", misc.stub_noop1);
    try environment.addBuiltinExportComptime(m, "iscntrl", string.iscntrl);
    try environment.addBuiltinExportComptime(m, "_cexit", misc.stub_noop0);
    try environment.addBuiltinExportComptime(m, "_amsg_exit", misc.stub_noop1);
    try environment.addBuiltinExportComptime(m, "_swab", misc.stub_noop3);
    try environment.addBuiltinExportComptime(m, "mktime", time_mod.mktime);
    try environment.addBuiltinExportComptime(m, "wcsftime", time_mod.wcsftime);

    // 7-Zip imports
    try environment.addBuiltinExportComptime(m, "_fileno", file.fileno);
    try environment.addBuiltinExportComptime(m, "_beginthreadex", process.beginthreadex);
}

// Faithful implementations — Tier 6: C++ Exception Handling

/// _onexit: register an exit handler. Returns the function pointer on success.
fn onexit(func: usize) callconv(.c) usize {
    // We don't actually track exit handlers, but return non-NULL (success)
    // so the CRT doesn't treat this as a fatal initialization failure.
    return func;
}

/// _CxxThrowException: C++ throw implementation
/// Raises a Win32 SEH exception with code 0xE06D7363 ("msc") so the
/// MSVC C++ exception handler (__CxxFrameHandler) can process it.
/// The SEH handler in the app's code does the actual catch/unwind.
fn CxxThrowException(pExceptionObject: usize, pThrowInfo: usize) callconv(.c) void {
    if (trace.enable_tracing) trace.print("MSVCRT: _CxxThrowException(object={x}, info={x})\n", .{ pExceptionObject, pThrowInfo });
    // MSVC C++ exception: code = 0xE06D7363, 3 parameters:
    // [0] = magic (0x19930520), [1] = pExceptionObject, [2] = pThrowInfo
    const kernel32_error = @import("kernel32/error.zig");
    var args = [3]u32{ 0x19930520, @truncate(pExceptionObject), @truncate(pThrowInfo) };
    kernel32_error.RaiseException(0xE06D7363, 1, 3, @intFromPtr(&args));
    // If RaiseException returns, the SEH handler handled it via RtlUnwind+longjmp.
    // The handler already transferred control to the catch block.
    // This return path is a no-op — the caller's code is no longer on the real
    // execution path (the catch block took over).
}

/// ?terminate@@YAXXZ: C++ std::terminate()
/// Called when exception handling fails or unexpected exception
fn terminate() callconv(.c) void {
    if (trace.enable_tracing) trace.print("MSVCRT: terminate() — aborting\n", .{});
    process.exit(3);
}

test "operator env entry filter is case-insensitive on the ZINE_ prefix" {
    try std.testing.expect(isOperatorEnvEntry("ZINE_TRACE=1"));
    try std.testing.expect(isOperatorEnvEntry("zine_web_host=127.0.0.1"));
    try std.testing.expect(!isOperatorEnvEntry("ZINE=1"));
    try std.testing.expect(!isOperatorEnvEntry("PATH=/usr/bin"));
    try std.testing.expect(!isOperatorEnvEntry(""));
}
