//! MSVCRT process-global state shared by the stub submodules.
//!
//! Imports only `runtime` (mutex), `log`, `text_utils` and the guest memory
//! window, so `msvcrt/*.zig` stubs can read the globals and env override table
//! without importing the `msvcrt.zig` facade, which imports them for
//! registration (as `kernel32/state.zig` and `gdi32/state.zig` do). The facade
//! re-exports every name here for entry points and other DLLs that already name
//! it through the facade.

const std = @import("std");
const log = @import("../../log.zig");
const runtime = @import("../../runtime.zig");
const text_utils = @import("../../text_utils.zig");
const x86_memory = @import("../../x86/memory.zig");

/// Argument count for the guest process (argc).
pub var global_argc: i32 = 0;
/// Argument vector for the guest process (argv).
pub var global_argv: [*]?[*:0]u8 = undefined;
/// Environment variables for the guest process (envp). A one-entry null
/// table until the loader publishes the real environment, so early readers see
/// an empty environment.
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

const thread_limits = @import("../thread_limits.zig");
const MAX_ERRNO_THREADS = thread_limits.MAX_GUEST_THREADS + 1;
/// The thread owning each slot of `Globals.errnos`, 0 when free. errno is
/// per-thread in MSVCRT, like kernel32's last error: with one process-wide slot
/// thread A's failure could overwrite thread B's before B read it.
var errno_owners: [MAX_ERRNO_THREADS]u64 = @splat(0);
/// Set while slot 0 holds a value written on the single-thread fast path.
var errno_single_used: bool = false;
/// Guards slot assignment; a value is its owner's alone.
var errno_mutex = runtime.Mutex{};

/// The calling thread's errno, where the guest reads and clears it. Threads
/// past the table share the slot behind it, never another thread's.
pub fn errnoSlot() *align(1) i32 {
    if (thread_limits.isSingleThreaded() and errno_owners[0] == 0) {
        errno_single_used = true;
        return &liveGlobals().errnos[0];
    }
    const owner = runtime.currentThreadId();
    errno_mutex.lock();
    defer errno_mutex.unlock();
    if (errno_single_used) {
        if (errno_owners[0] == 0) errno_owners[0] = thread_limits.main_thread_id.load(.acquire);
        errno_single_used = false;
    }
    const slot = std.mem.findScalar(u64, &errno_owners, owner) orelse std.mem.findScalar(u64, &errno_owners, 0) orelse errno_owners.len;
    if (slot < errno_owners.len) errno_owners[slot] = owner;
    return &liveGlobals().errnos[slot];
}
pub fn getErrno() i32 {
    return errnoSlot().*;
}
pub fn setErrno(v: i32) void {
    errnoSlot().* = v;
}
/// Clears the calling thread's entry so a recycled host thread id starts
/// at zero. Called from the guest thread exit path (process.zig).
pub fn releaseErrnoForCurrentThread() void {
    if (thread_limits.isSingleThreaded() and errno_owners[0] == 0) {
        liveGlobals().errnos[0] = 0;
        errno_single_used = false;
        return;
    }
    setErrno(0);
    errno_mutex.lock();
    defer errno_mutex.unlock();
    if (std.mem.findScalar(u64, &errno_owners, runtime.currentThreadId())) |slot| errno_owners[slot] = 0;
}
/// The command line behind `_acmdln`, always a host address; 0 until startup
/// has built it.
pub var msvcrt_acmdln: usize = 0;

/// The variables MSVCRT exports, in the 32-bit guest's layout, with the static
/// data the guest reaches through pointers. A field carries its export's name
/// without the leading underscores (`_acmdln`, `__argc`).
pub const Globals = extern struct {
    argc: i32 = 0,
    argv: u32 = 0,
    wargv: u32 = 0,
    environ: u32 = 0,
    wenviron: u32 = 0,
    /// The environment main received, stored by the guest's startup code.
    initenv: u32 = 0,
    winitenv: u32 = 0,
    pgmptr: u32 = 0,
    wpgmptr: u32 = 0,
    acmdln: u32 = 0,
    wcmdln: u32 = 0,
    fmode: u32 = 0,
    commode: u32 = 0,
    osver: u32 = 0,
    winver: u32 = 0,
    winmajor: u32 = 0,
    winminor: u32 = 0,
    /// The guest clock is UTC with zero bias and no DST (see kernel32/time.zig
    /// GetLocalTime), so the zone may not claim an offset or a name.
    timezone: i32 = 0,
    daylight: i32 = 0,
    tzname: [2]u32 = .{ 0, 0 },
    adjust_fdiv: i32 = 0,
    mb_cur_max: i32 = 1,
    /// `file_handles` in io.zig holds fewer entries: a guest that sizes its fd
    /// array from this works, but can never reach EMFILE here.
    nhandle: i32 = 256,
    /// Address of `ctype[1]`: -1 (EOF) has a class as well.
    pctype: u32 = 0,
    ctype: [257]u16 = ctype,
    /// `_SBUP` and `_SBLOW` of the ANSI code page, from EOF as well.
    mbctype: [257]u8 = mbctype,
    /// See `errnoSlot`.
    errnos: [MAX_ERRNO_THREADS + 1]i32 = @splat(0),
    lconv: Lconv = .{},
    /// stdin, stdout and stderr. No stream has a buffer of the guest's, so the
    /// inline getc and putc macros call _filbuf and _flsbuf for each character.
    iob: [3]File = .{ .{ .flag = 0x0001, .file = 0 }, .{ .flag = 0x0002, .file = 1 }, .{ .flag = 0x0006, .file = 2 } },
    /// Tables of 32 `IoInfo`; the guest checks a descriptor's flags there.
    pioinfo: [64]u32 = @splat(0),
    ioinfo: [32]IoInfo = [_]IoInfo{ .open(0), .open(1), .open(2) } ++ @as([29]IoInfo, @splat(.{})),
    /// The results localtime, gmtime and their 64-bit forms, asctime and ctime
    /// overwrite per call.
    local_tm: Tm = .{},
    utc_tm: Tm = .{},
    time_text: [48]u8 = @splat(0),
    /// The name tmpnam(NULL) returns.
    tmpnam: [32]u8 = @splat(0),
    /// The message strerror and _strerror return.
    error_text: [160]u8 = @splat(0),
    /// Guest functions `exit` calls, the last registered first.
    exit_count: u32 = 0,
    exit_handlers: [256]u32 = @splat(0),
    utc: [4]u8 = "UTC\x00".*,
    /// The name of the "C" locale.
    c_locale: [2]u8 = "C\x00".*,
    decimal_point: [2]u8 = ".\x00".*,
    empty: [2]u8 = .{ 0, 0 },
};

pub const Tm = extern struct {
    tm_sec: i32 = 0,
    tm_min: i32 = 0,
    tm_hour: i32 = 0,
    tm_mday: i32 = 0,
    tm_mon: i32 = 0,
    tm_year: i32 = 0,
    tm_wday: i32 = 0,
    tm_yday: i32 = 0,
    tm_isdst: i32 = 0,
};

/// The guest's `FILE`. ferror and feof are its `flag` bits.
pub const File = extern struct {
    ptr: u32 = 0,
    cnt: i32 = 0,
    base: u32 = 0,
    flag: i32 = 0,
    file: i32 = 0,
    charbuf: i32 = 0,
    bufsiz: i32 = 0,
    tmpfname: u32 = 0,
};

const IoInfo = extern struct {
    handle: i32 = 0,
    flags: u8 = 0,
    pipe_char: u8 = 0,
    pad: u16 = 0,

    fn open(fd: i32) IoInfo {
        return .{ .handle = fd, .flags = 0xC1 }; // FOPEN | FDEV | FTEXT
    }
};

/// The guest's `struct lconv`: ten string pointers and eight chars. CHAR_MAX in
/// a char marks a value the "C" locale does not define.
pub const Lconv = extern struct {
    decimal_point: u32 = 0,
    undefined_strings: [9]u32 = @splat(0),
    undefined_chars: [8]u8 = @splat(127),
};

/// The variables of a native guest, whose exports are these addresses: they
/// fit 32 bits (image base 0x70000000). Read through `liveGlobals`.
pub var globals: Globals = .{};

/// Guest address of the copy a guest behind guest memory uses instead: the one
/// `Environment.relocateDataExports` made or, before that, one allocated here.
pub var guest_globals: u32 = 0;

/// The copy whose pointers are set.
pub var linked_globals: ?*align(1) Globals = null;

/// The variables the guest sees, wherever they are.
pub fn liveGlobals() *align(1) Globals {
    const live = guestGlobals() orelse &globals;
    if (@atomicLoad(?*align(1) Globals, &linked_globals, .acquire) == live) return live;
    const base: u32 = @truncate(x86_memory.hostToGuest(@intFromPtr(live)));
    live.pctype = base + @offsetOf(Globals, "ctype") + @sizeOf(u16);
    live.pioinfo[0] = base + @offsetOf(Globals, "ioinfo");
    live.tzname = @splat(base + @offsetOf(Globals, "utc"));
    const empty = base + @offsetOf(Globals, "empty");
    live.lconv.decimal_point = base + @offsetOf(Globals, "decimal_point");
    live.lconv.undefined_strings = @splat(empty);
    // Until `publishCommandLine` has one.
    live.acmdln = empty;
    live.wcmdln = empty;
    @atomicStore(?*align(1) Globals, &linked_globals, live, .release);
    return live;
}

fn guestGlobals() ?*align(1) Globals {
    const gmem = x86_memory.guest_memory orelse return null;
    if (guest_globals -% gmem.base_addr >= gmem.base.len) {
        const addr = gmem.guestAlloc(@sizeOf(Globals));
        // A native interpreter run shares the host's address space.
        if (addr == 0) return null;
        guest_globals = addr;
        @memcpy(gmem.base[addr - gmem.base_addr ..][0..@sizeOf(Globals)], std.mem.asBytes(&globals));
        linked_globals = null;
    }
    return @ptrCast(gmem.base[guest_globals - gmem.base_addr ..]);
}

/// Names the relocated copy of `globals`, whose pointers are still unset.
pub fn relocateGlobals(addr: u32) void {
    guest_globals = addr;
    linked_globals = null;
}

/// Guest address of one variable.
pub fn globalAddress(comptime field: []const u8) usize {
    return x86_memory.hostToGuest(@intFromPtr(liveGlobals())) + @offsetOf(Globals, field);
}

/// The "C" locale's `_pctype` classes from EOF on; it has none above 0x7F.
pub const ctype: [257]u16 = table: {
    var classes: [257]u16 = @splat(0);
    for (classes[1..129], 0..) |*class, c| class.* = switch (c) {
        '\t'...'\r' => 0x28, // _CONTROL | _SPACE
        0...'\t' - 1, '\r' + 1...0x1F, 0x7F => 0x20, // _CONTROL
        ' ' => 0x48, // _BLANK | _SPACE
        '0'...'9' => 0x84, // _HEX | _DIGIT
        'A'...'F' => 0x81, // _HEX | _UPPER
        'G'...'Z' => 0x01,
        'a'...'f' => 0x82, // _HEX | _LOWER
        'g'...'z' => 0x02,
        else => 0x10, // _PUNCT
    };
    break :table classes;
};

const mbctype: [257]u8 = table: {
    @setEvalBranchQuota(4000);
    var classes: [257]u8 = @splat(0);
    for (classes[1..], 0..) |*class, c| class.* = switch (c) {
        'A'...'Z', 0x8A, 0x8C, 0x8E, 0x9F, 0xC0...0xD6, 0xD8...0xDE => 0x10,
        'a'...'z', 0x83, 0x9A, 0x9C, 0x9E, 0xAA, 0xB5, 0xBA, 0xDF...0xF6, 0xF8...0xFF => 0x20,
        else => 0,
    };
    break :table classes;
};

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
/// a reader could iterate freed storage and two writers append over one slot.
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
    // Reclaim that entry, so set/delete cycling costs one slot.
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

test "errno preserves main thread value across single-to-multi transition" {
    const saved_owners = errno_owners;
    const saved_used = errno_single_used;
    const saved_errnos = liveGlobals().errnos;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        errno_owners = saved_owners;
        errno_single_used = saved_used;
        liveGlobals().errnos = saved_errnos;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }

    errno_owners = @splat(0);
    errno_single_used = false;
    liveGlobals().errnos = @splat(0);
    thread_limits.threads_ever_spawned.store(false, .release);
    thread_limits.main_thread_id.store(0, .release);

    setErrno(13);
    try std.testing.expectEqual(@as(i32, 13), getErrno());
    try std.testing.expectEqual(@as(u64, 0), errno_owners[0]);

    thread_limits.markMultithreaded();
    if (comptime @import("../../platform.zig").is_native) {
        const Worker = struct {
            before: i32 = -1,
            after: i32 = 0,
            fn run(self: *@This()) void {
                self.before = getErrno();
                setErrno(22);
                self.after = getErrno();
                releaseErrnoForCurrentThread();
            }
        };
        var w: Worker = .{};
        (try std.Thread.spawn(.{}, Worker.run, .{&w})).join();
        try std.testing.expectEqual(@as(i32, 0), w.before);
        try std.testing.expectEqual(@as(i32, 22), w.after);
    }
    try std.testing.expectEqual(@as(i32, 13), getErrno());
}
