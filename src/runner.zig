//! Shared PE loading and execution pipeline.
//!
//! Used by both native (main.zig) and WASM (wasm_main.zig) entry points:
//! DLL stub registration, search path setup, import resolution, and JIT.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const loader = @import("loader/loader.zig");
const x86_cpu = @import("x86/cpu.zig");
const x86_execute = @import("x86/execute.zig");
const x86_decoder = @import("x86/decoder.zig");
const x86_memory = @import("x86/memory.zig");
const x86_thunks = @import("x86/thunks.zig");
const clispec = @import("clispec.zig");
const pe = @import("pe.zig");
const platform = @import("platform.zig");
const log = @import("log.zig");
const trace = @import("trace.zig");
const Environment = @import("loader/env.zig").Environment;
const Module = @import("loader/module.zig").Module;
const build_options = @import("build_options");

/// Whether Win32 stubs are compiled into the binary (true) or loaded
/// from external DLLs at runtime (false).  Controlled by -Dexternal-stubs.
pub const embed_stubs = build_options.embed_stubs;

// DLL stub modules, only pulled in when stubs are embedded.
const stubs_msvcrt = if (embed_stubs) @import("win32/msvcrt.zig") else void;
const stubs_kernel32 = if (embed_stubs) @import("win32/kernel32.zig") else void;
const stubs_advapi32 = if (embed_stubs) @import("win32/advapi32.zig") else void;
const stubs_imagehlp = if (embed_stubs) @import("win32/imagehlp.zig") else void;
const stubs_user32 = if (embed_stubs) @import("win32/user32.zig") else void;
const stubs_rpcrt4 = if (embed_stubs) @import("win32/rpcrt4.zig") else void;
const stubs_comdlg32 = if (embed_stubs) @import("win32/comdlg32.zig") else void;
const stubs_ntdll = if (embed_stubs) @import("win32/ntdll.zig") else void;
const stubs_mfc42 = if (embed_stubs) @import("win32/mfc42.zig") else void;
const stubs_winmm = if (embed_stubs) @import("win32/winmm.zig") else void;
const stubs_ddraw = if (embed_stubs) @import("win32/ddraw.zig") else void;
const stubs_gdi32 = if (embed_stubs) @import("win32/gdi32.zig") else void;
const stubs_dinput = if (embed_stubs) @import("win32/dinput.zig") else void;
const stubs_dinput8 = if (embed_stubs) @import("win32/dinput8.zig") else void;
const stubs_dsound = if (embed_stubs) @import("win32/dsound.zig") else void;
const stubs_d3d8 = if (embed_stubs) @import("win32/d3d8.zig") else void;
const stubs_mss32 = if (embed_stubs) @import("win32/mss32.zig") else void;
const stubs_shell32 = if (embed_stubs) @import("win32/shell32.zig") else void;
const stubs_comctl32 = if (embed_stubs) @import("win32/comctl32.zig") else void;
const stubs_ole32 = if (embed_stubs) @import("win32/ole32.zig") else void;
const stubs_oleaut32 = if (embed_stubs) @import("win32/oleaut32.zig") else void;
const stubs_imm32 = if (embed_stubs) @import("win32/imm32.zig") else void;
const stubs_version = if (embed_stubs) @import("win32/version.zig") else void;
const stubs_wsock32 = if (embed_stubs) @import("win32/wsock32.zig") else void;
const stubs_ws2_32 = if (embed_stubs) @import("win32/ws2_32.zig") else void;
const stubs_winspool = if (embed_stubs) @import("win32/winspool.zig") else void;
const stubs_nddeapi = if (embed_stubs) @import("win32/nddeapi.zig") else void;
const stubs_cards = if (embed_stubs) @import("win32/cards.zig") else void;
const stubs_icmp = if (embed_stubs) @import("win32/icmp.zig") else void;
const stubs_iphlpapi = if (embed_stubs) @import("win32/iphlpapi.zig") else void;
const stubs_wininet = if (embed_stubs) @import("win32/wininet.zig") else void;
const stubs_vdmdbg = if (embed_stubs) @import("win32/vdmdbg.zig") else void;
const stubs_mag_hook = if (embed_stubs) @import("win32/mag_hook.zig") else void;
const stubs_shlwapi = if (embed_stubs) @import("win32/shlwapi.zig") else void;
const stubs_msvcp60 = if (embed_stubs) @import("win32/msvcp60.zig") else void;
const stubs_setupapi = if (embed_stubs) @import("win32/setupapi.zig") else void;
const stubs_mpr = if (embed_stubs) @import("win32/mpr.zig") else void;
const stubs_mspdb60 = if (embed_stubs) @import("win32/mspdb60.zig") else void;
const stubs_rcdll = if (embed_stubs) @import("win32/rcdll.zig") else void;

fn lazyRegisterFn(comptime mod: type) *const fn (*Environment) Environment.RegisterError!void {
    return struct {
        fn call(environment: *Environment) Environment.RegisterError!void {
            try mod.register(environment);
        }
    }.call;
}

/// Comptime-sorted table of deferred builtin DLL registrars. Materializing a
/// DLL only on first import/`LoadLibrary`/`GetModuleHandle` avoids ~40 fake PE
/// header mappings and ~1,000+ hash-map inserts on every CLI/compiler launch.
const lazy_builtin_registrars: []const Environment.LazyRegistrar = if (!embed_stubs) &.{} else blk: {
    const base = [_]Environment.LazyRegistrar{
        .{ .dll_name = "advapi32.dll", .register_fn = lazyRegisterFn(stubs_advapi32) },
        .{ .dll_name = "cards.dll", .register_fn = lazyRegisterFn(stubs_cards) },
        .{ .dll_name = "comctl32.dll", .register_fn = lazyRegisterFn(stubs_comctl32) },
        .{ .dll_name = "comdlg32.dll", .register_fn = lazyRegisterFn(stubs_comdlg32) },
        .{ .dll_name = "d3d8.dll", .register_fn = lazyRegisterFn(stubs_d3d8) },
        .{ .dll_name = "ddraw.dll", .register_fn = lazyRegisterFn(stubs_ddraw) },
        .{ .dll_name = "dinput.dll", .register_fn = lazyRegisterFn(stubs_dinput) },
        .{ .dll_name = "dinput8.dll", .register_fn = lazyRegisterFn(stubs_dinput8) },
        .{ .dll_name = "dsound.dll", .register_fn = lazyRegisterFn(stubs_dsound) },
        .{ .dll_name = "gdi32.dll", .register_fn = lazyRegisterFn(stubs_gdi32) },
        .{ .dll_name = "icmp.dll", .register_fn = lazyRegisterFn(stubs_icmp) },
        .{ .dll_name = "imagehlp.dll", .register_fn = lazyRegisterFn(stubs_imagehlp) },
        .{ .dll_name = "imm32.dll", .register_fn = lazyRegisterFn(stubs_imm32) },
        .{ .dll_name = "iphlpapi.dll", .register_fn = lazyRegisterFn(stubs_iphlpapi) },
        .{ .dll_name = "kernel32.dll", .register_fn = lazyRegisterFn(stubs_kernel32) },
        .{ .dll_name = "mag_hook.dll", .register_fn = lazyRegisterFn(stubs_mag_hook) },
        .{ .dll_name = "mfc42.dll", .register_fn = lazyRegisterFn(stubs_mfc42) },
        .{ .dll_name = "mpr.dll", .register_fn = lazyRegisterFn(stubs_mpr) },
    } ++ (if (platform.is_wasm) [_]Environment.LazyRegistrar{
        // MSPDB60's stub is only needed on WASM where the real DLL cannot run.
        .{ .dll_name = "mspdb60.dll", .register_fn = lazyRegisterFn(stubs_mspdb60) },
    } else [_]Environment.LazyRegistrar{}) ++ [_]Environment.LazyRegistrar{
        .{ .dll_name = "mss32.dll", .register_fn = lazyRegisterFn(stubs_mss32) },
        .{ .dll_name = "msvcp60.dll", .register_fn = lazyRegisterFn(stubs_msvcp60) },
        .{ .dll_name = "msvcrt.dll", .register_fn = lazyRegisterFn(stubs_msvcrt) },
        .{ .dll_name = "nddeapi.dll", .register_fn = lazyRegisterFn(stubs_nddeapi) },
        .{ .dll_name = "ntdll.dll", .register_fn = lazyRegisterFn(stubs_ntdll) },
        .{ .dll_name = "ole32.dll", .register_fn = lazyRegisterFn(stubs_ole32) },
        .{ .dll_name = "oleaut32.dll", .register_fn = lazyRegisterFn(stubs_oleaut32) },
        // Real RCDLL.DLL fails to compile DIALOG templates under emulation.
        .{ .dll_name = "rcdll.dll", .register_fn = lazyRegisterFn(stubs_rcdll) },
        .{ .dll_name = "rpcrt4.dll", .register_fn = lazyRegisterFn(stubs_rpcrt4) },
        .{ .dll_name = "setupapi.dll", .register_fn = lazyRegisterFn(stubs_setupapi) },
        .{ .dll_name = "shell32.dll", .register_fn = lazyRegisterFn(stubs_shell32) },
        .{ .dll_name = "shlwapi.dll", .register_fn = lazyRegisterFn(stubs_shlwapi) },
        .{ .dll_name = "user32.dll", .register_fn = lazyRegisterFn(stubs_user32) },
        .{ .dll_name = "vdmdbg.dll", .register_fn = lazyRegisterFn(stubs_vdmdbg) },
        .{ .dll_name = "version.dll", .register_fn = lazyRegisterFn(stubs_version) },
        .{ .dll_name = "wininet.dll", .register_fn = lazyRegisterFn(stubs_wininet) },
        .{ .dll_name = "winmm.dll", .register_fn = lazyRegisterFn(stubs_winmm) },
        .{ .dll_name = "winspool.drv", .register_fn = lazyRegisterFn(stubs_winspool) },
        .{ .dll_name = "ws2_32.dll", .register_fn = lazyRegisterFn(stubs_ws2_32) },
        .{ .dll_name = "wsock32.dll", .register_fn = lazyRegisterFn(stubs_wsock32) },
    };
    for (1..base.len) |i| {
        if (std.mem.order(u8, base[i - 1].dll_name, base[i].dll_name) != .lt) {
            @compileError("lazy_builtin_registrars must be strictly sorted by lowercase dll_name");
        }
    }
    break :blk &base;
};

// DLL Stub Registration

/// Register Win32 DLL stubs with the given environment.
/// In embedded mode (default): wires lightweight process/renderer hooks eagerly
/// and installs lazy per-DLL registrars materialized on first use. On guest-
/// memory targets (WASM), MSVCRT and MSVCP60 register eagerly so
/// `relocateDataExports` places their data exports before import resolution.
/// In external mode (-Dexternal-stubs): skips registration so the loader
/// picks up the DLLs from disk via the registry search paths.
pub fn registerAllStubs(environment: *Environment, not_implemented_addr: usize) !void {
    try environment.addBuiltinExport("builtin", "not_implemented", not_implemented_addr);

    if (comptime !embed_stubs) {
        // External mode: stubs will be loaded as PE DLLs from the search path.
        // Add the default DLL directory next to the zine binary.
        if (std.process.executableDirPath(runtime.io(), &dll_path_buf)) |self_dir_len| {
            const self_dir = dll_path_buf[0..self_dir_len];
            // Host path API, not a literal '/': the join must stay valid if
            // a non-POSIX host is ever targeted, and join rejects a
            // trailing separator instead of doubling it.
            const dll_dir = std.fs.path.join(environment.allocator, &.{ self_dir, "dll" }) catch |err| {
                log.warn("Cannot form the external-stub DLL directory from '{s}' ({t}); external stubs are then found only through paths the caller registers", .{ self_dir, err });
                return;
            };
            defer environment.allocator.free(dll_dir);
            try environment.registry.addSearchPath(dll_dir);
        } else |err| {
            log.warn("Cannot locate the executable directory for external stubs ({t}); external stubs are then found only through paths the caller registers", .{err});
        }
        return;
    }

    stubs_kernel32.initHooks(environment);
    @import("win32/advapi32/registry_config.zig").init(environment.allocator);
    stubs_user32.initHooks();
    stubs_winmm.initHooks();
    try environment.setLazyRegistrars(lazy_builtin_registrars);

    // Guest-memory targets (WASM) relocate builtin data exports into guest RAM
    // before import resolution; materialize the two data-exporting DLLs first.
    if (comptime platform.uses_guest_memory) {
        try stubs_msvcrt.register(environment);
        try stubs_msvcp60.register(environment);
    }
}

var dll_path_buf: [std.fs.max_path_bytes]u8 = undefined;

// Target Load Failure Reporting

/// Reports a target image that failed to load and exits with status 1: the
/// invocation was well-formed, the file it names was not usable. A mistyped path or a
/// file that is not a PE is a user error, so the message names the argument the
/// user typed. Every other cause keeps the error name, so an unreadable file,
/// an exhausted address space, or an out-of-memory mapping is distinguishable
/// from a malformed PE.
pub fn failTargetLoad(target: []const u8, err: anyerror) noreturn {
    // `target` is operator/argv text: a script wrapper or a pasted path can
    // carry escape bytes that must not reach the terminal raw (see
    // `log.printSanitized`). The error name is host-generated, kept verbatim.
    switch (err) {
        error.ModuleNotFound => log.printSanitized(
            "Error: cannot find '{s}'.\nPass a path to the executable, or add its directory to PATH.\n",
            .{target},
        ),
        else => log.printSanitized(
            "Error: cannot load '{s}' as a Win32 PE executable: {s}\n" ++
                "Pass an uncompressed 32-bit Windows .exe or .dll; the file may be truncated or a different format.\n",
            .{ target, @errorName(err) },
        ),
    }
    clispec.failureExit();
}

// Search Path Setup

/// Configure module search paths: the host CWD, the directory holding
/// `target_exe`, and any extras the caller supplies.
pub fn setupSearchPaths(
    environment: *Environment,
    allocator: std.mem.Allocator,
    target_exe: []const u8,
    extra_paths: []const []const u8,
) !void {
    try environment.registry.addSearchPath(".");

    const fixed_target = try allocator.dupe(u8, target_exe);
    defer allocator.free(fixed_target);
    std.mem.replaceScalar(u8, fixed_target, '\\', '/');
    if (std.fs.path.dirname(fixed_target)) |dir| {
        try environment.registry.addSearchPath(dir);
    }

    for (extra_paths) |p| {
        if (p.len > 0) try environment.registry.addSearchPath(p);
    }
}

/// Split a PATH value into entries. `;` always separates. `:` separates,
/// except as a drive-letter colon when `drive_aware` (a Win32 guest PATH):
/// `<letter>:` at the entry start with `\`, `/`, `;`, or end of value next
/// belongs to its entry (`C:\...`, `C:/...`, bare `C:`). The two shapes
/// need different rules: a POSIX host entry may be one relative character
/// (`a:b` is two dirs), while a Win32 entry's drive colon must never split
/// (`C:\x;D:\y` is two dirs, not four). Empty entries are skipped, matching
/// `tokenize` on both hosts.
pub fn splitPathValue(value: []const u8, drive_aware: bool) PathEntryIterator {
    return .{ .value = value, .drive_aware = drive_aware };
}

pub const PathEntryIterator = struct {
    value: []const u8,
    drive_aware: bool,
    pos: usize = 0,

    pub fn next(self: *PathEntryIterator) ?[]const u8 {
        while (self.pos < self.value.len) {
            const start = self.pos;
            // A quoted entry (`"C:\..."`) starts at the quote; its drive
            // colon sits one further in. `unquotePathEntry` strips the
            // quotes after the split.
            const drive_at = start + @as(usize, if (self.value[start] == '"') 1 else 0);
            var i = start;
            while (i < self.value.len) : (i += 1) {
                const c = self.value[i];
                if (c == ';') break;
                if (c == ':') {
                    const drive_colon = self.drive_aware and i == drive_at + 1 and std.ascii.isAlphabetic(self.value[drive_at]) and
                        (i + 1 == self.value.len or self.value[i + 1] == '\\' or self.value[i + 1] == '/' or self.value[i + 1] == ';' or self.value[i + 1] == '"');
                    if (!drive_colon) break;
                }
            }
            // Consume the delimiter (if any) so an empty entry advances.
            self.pos = if (i < self.value.len) i + 1 else i;
            if (i > start) return self.value[start..i];
        }
        return null;
    }
};

/// Strip the quotes a PATH entry may carry (`"C:\Program Files"`).
fn unquotePathEntry(p: []const u8) []const u8 {
    if (p.len >= 2 and p[0] == '"' and p[p.len - 1] == '"') return p[1 .. p.len - 1];
    return p;
}

/// Build a list of search paths from the host PATH environment variable.
pub fn getHostPathDirs(allocator: std.mem.Allocator) !std.ArrayList([]const u8) {
    // Log a PATH that cannot be read: an empty search path would make every
    // later module miss look like a missing file. An unset PATH is normal and
    // logs nothing.
    const host_path = runtime.environ().getAlloc(allocator, "PATH") catch |err| {
        log.warn("Cannot read PATH, module search falls back to the target's directory: {}", .{err});
        return .empty;
    };
    defer allocator.free(host_path);
    // The host PATH is POSIX-shaped on every claimed host (Linux, macOS, WASI),
    // so a single-letter relative dir (`a:b`) is two entries, not a drive.
    return translatePathDirs(allocator, host_path, comptime builtin.target.os.tag == .windows);
}

/// Build host-path search dirs from a Win32 guest PATH (a batch file's
/// PATH): entries are `;`-separated and drive-letter colons belong to their
/// entry.
pub fn getWin32PathDirs(allocator: std.mem.Allocator, win_path: []const u8) !std.ArrayList([]const u8) {
    return translatePathDirs(allocator, win_path, true);
}

/// Splits `value` as `splitPathValue` does and translates each entry to a host
/// path. An entry that does not translate (over-long) is kept as written and
/// logged: the module miss that dropping it causes would blame a missing file.
fn translatePathDirs(allocator: std.mem.Allocator, value: []const u8, drive_aware: bool) !std.ArrayList([]const u8) {
    var dirs: std.ArrayList([]const u8) = .empty;
    var it = splitPathValue(value, drive_aware);
    while (it.next()) |raw| {
        const entry = unquotePathEntry(raw);
        var posix_buf: [1024]u8 = undefined;
        const dir = if (@import("path_utils.zig").win32ToPosix(entry, &posix_buf)) |len| posix_buf[0..len] else |err| blk: {
            log.warn("PATH entry '{s}' cannot be translated ({t}); searching it as written", .{ entry, err });
            break :blk entry;
        };
        if (dir.len > 0) try dirs.append(allocator, try allocator.dupe(u8, dir));
    }
    return dirs;
}

/// Free a list from getHostPathDirs, including each path it owns.
pub fn freeHostPathDirs(allocator: std.mem.Allocator, dirs: *std.ArrayList([]const u8)) void {
    for (dirs.items) |d| allocator.free(d);
    dirs.deinit(allocator);
}

/// The guest address space on targets whose host pointers 32-bit x86 guest code
/// cannot hold (WASM and macOS): one buffer with the PE image at its preferred
/// base, then the stack, the thunks and the heap.
pub const GuestImage = struct {
    combined_buf: []u8,
    preferred_base: u32,
    image_size: u32,
    /// The top of the stack, which grows down towards the image.
    thunk_base_addr: u32,
    gmem: *x86_memory.GuestMemory,

    /// Allocates the buffer, makes it the current guest memory and moves the
    /// data exports into it. Resolve the imports next, then `finalizeImage`.
    pub fn prepare(
        allocator: std.mem.Allocator,
        main_module: *Module,
        environment: *Environment,
    ) !GuestImage {
        const optional_header = &main_module.parser.getNtHeaders().OptionalHeader;
        const preferred_base = optional_header.ImageBase;

        // Checked in u64: SizeOfImage comes from the guest's file and mapping a
        // multi-gigabyte image succeeds, so a u32 sum could wrap to a small
        // buffer that the offsets below then miss.
        const image_size: u64 = main_module.mapped_memory.len;
        const thunk_start = image_size + pe.guestStackReserve(optional_header.SizeOfStackReserve);
        const heap_start = thunk_start + x86_thunks.THUNK_RESERVE_BYTES;
        const total = heap_start + pe.guestHeapReserve(optional_header.SizeOfHeapReserve);
        if (total > std.math.maxInt(u32)) return error.ImageTooLarge;

        // Not Allocator.alloc, which fills the 128-512 MiB with 0xAA in a safe
        // build and so commits every page. Anonymous mappings and grown WASM
        // memory start zeroed, but a buffer freed by an earlier child does not:
        // clear the stack here; guestAlloc clears heap blocks.
        const combined_buf = if (comptime platform.is_wasm)
            (std.heap.page_allocator.rawAlloc(@intCast(total), .@"1", @returnAddress()) orelse return error.OutOfMemory)[0..@intCast(total)]
        else
            try platform.mmap(null, @intCast(total), false, -1, 0, false, false);
        if (comptime platform.is_wasm) @memset(combined_buf[@intCast(image_size)..@intCast(thunk_start)], 0);
        // An unused thunk slot traps as INT3.
        @memset(combined_buf[@intCast(thunk_start)..@intCast(heap_start)], 0xCC);

        const self: GuestImage = .{
            .combined_buf = combined_buf,
            .preferred_base = preferred_base,
            .image_size = @intCast(image_size),
            .thunk_base_addr = preferred_base +% @as(u32, @intCast(thunk_start)),
            .gmem = try allocator.create(x86_memory.GuestMemory),
        };
        const gmem = self.gmem;
        gmem.* = .{
            .base = combined_buf,
            .base_addr = preferred_base,
            .heap_start = @intCast(heap_start),
            .heap_cursor = @intCast(heap_start),
        };
        loader.setThunkMemory(gmem, self.thunk_base_addr);
        x86_memory.guest_memory = gmem;

        try environment.relocateDataExports(gmem, combined_buf, preferred_base);
        @import("win32/msvcrt/process.zig").locateCommandLineExports(environment);
        return self;
    }

    /// Copies the image in once its import table is patched, undoing the
    /// relocation Module.load applied for the address it was mapped at.
    pub fn finalizeImage(self: *const GuestImage, main_module: *Module) void {
        @memcpy(self.combined_buf[0..self.image_size], main_module.mapped_memory[0..self.image_size]);
        loader.applyReverseRelocations(
            self.combined_buf,
            &main_module.parser,
            self.image_size,
            @truncate(main_module.image_base),
            self.preferred_base,
        );
    }

    /// The CPU at the entry point. Its memory is a copy that carries the heap
    /// cursor on: point `x86_memory.guest_memory` at it before running.
    pub fn initCpu(
        self: *const GuestImage,
        main_module: *Module,
        thread_env: *@import("teb_layout.zig").TEB,
    ) x86_cpu.Cpu {
        const optional_header = &main_module.parser.getNtHeaders().OptionalHeader;

        // _chkstk and C1.DLL compare ESP against these.
        thread_env.NtTib.StackBase = self.thunk_base_addr;
        thread_env.NtTib.StackLimit = self.preferred_base +% self.image_size;

        var cpu = x86_cpu.Cpu{};
        cpu.memory = self.gmem.*;
        cpu.eip = self.preferred_base +% optional_header.AddressOfEntryPoint;
        cpu.esp = self.thunk_base_addr -% 16;
        cpu.ebp = cpu.esp;
        cpu.fs_base = @truncate(x86_memory.hostToGuest(@intFromPtr(thread_env)));

        const res_dir = optional_header.DataDirectory[pe.DIRECTORY_ENTRY_RESOURCE];
        loader.protectImageSections(main_module.parser.sections, res_dir.VirtualAddress, res_dir.Size, &cpu.memory, self.preferred_base, self.image_size);
        return cpu;
    }
};

/// Iteratively resolve all PE imports until no new modules are loaded.
/// Modules are visited in load order, so the sequence of loads a run performs
/// is the one the guest's import tables ask for.
pub fn resolveAllImports(environment: *Environment, allocator: std.mem.Allocator) !void {
    // Resolving a module appends to the registry's load order, so each pass
    // walks a snapshot and the next one starts where it ended.
    var resolved_count: usize = 0;
    while (true) {
        const modules = try environment.registry.modulesInLoadOrder(allocator);
        defer allocator.free(modules);
        if (modules.len == resolved_count) return;
        for (modules[resolved_count..]) |module| try loader.resolveImports(environment, module);
        resolved_count = modules.len;
    }
}

// JIT / Interpreter Helpers

/// Scan x86 code to find the end of a basic block (up to a terminating
/// instruction like RET, JMP, HLT, or INT3).
pub fn scanBlock(code: []const u8) usize {
    var offset: usize = 0;
    while (offset < code.len) {
        const insn = x86_decoder.decode(code[offset..]);
        if (insn.length == 0) break;
        offset += insn.length;

        switch (insn.opcode) {
            0xC3,
            0xC2, // RET, RET imm16
            0xCB,
            0xCA, // RETF
            0xE9,
            0xEB, // JMP rel32, JMP rel8
            0xF4, // HLT
            0xCC, // INT3
            => break,
            else => {},
        }
    }
    return offset;
}

const jit_compiler = @import("jit/compiler.zig");

/// Takes one interpreter step and returns the address right after the
/// instruction at EIP, which is where EIP lands unless control was transferred
/// or the step ran on into a conditional jump.
pub fn stepLinear(cpu: *x86_cpu.Cpu, decode_cache: *x86_execute.DecodeCache) u32 {
    const eip = cpu.eip;
    var length: u8 = 1;
    if (cpu.memory.readSlice(eip, 16)) |bytes| {
        const code = bytes[0..16];
        if (decode_cache.lookupInsn(eip, code)) |insn| {
            length = insn.length;
        } else {
            const decoded = x86_decoder.decode(code);
            if (decoded.length > 0) {
                length = decoded.length;
                _ = decode_cache.storeInsn(eip, code, decoded);
            }
        }
    }
    x86_execute.step(cpu, decode_cache);
    return eip +% length;
}

/// JIT validation loop: compiles x86 blocks to WASM while executing via
/// the software interpreter. Compiled blocks are validated but not executed:
/// the interpreter executes every instruction.
pub fn runWithJit(cpu: *x86_cpu.Cpu, allocator: std.mem.Allocator) void {
    const blocks_compiled = validateBlocks(cpu, allocator);
    log.info("JIT: compiled {d} basic blocks", .{blocks_compiled});
}

/// Runs the guest and compiles the block at every address control was
/// transferred to. Returns how many compiled.
fn validateBlocks(cpu: *x86_cpu.Cpu, allocator: std.mem.Allocator) u32 {
    var jit = jit_compiler.JitCompiler.init(allocator, 0);
    defer jit.deinit();

    var blocks_compiled: u32 = 0;
    var blocks_refused: u32 = 0;
    var expected_next_eip: u32 = 0;
    var decode_cache: x86_execute.DecodeCache = undefined;
    decode_cache.reset();

    while (!cpu.halted) {
        const eip = cpu.eip;

        if (eip != expected_next_eip and !jit.isCached(eip)) {
            if (cpu.memory.readSlice(eip, 256)) |code| {
                const block_len = scanBlock(code);
                if (block_len > 0) {
                    if (jit.compile(eip, code[0..block_len])) |wasm_bin| {
                        blocks_compiled += 1;
                        if (blocks_compiled <= 10) {
                            log.info("JIT: compiled block at EIP=0x{X} ({d} x86 bytes -> {d} WASM bytes)", .{
                                eip, block_len, wasm_bin.len,
                            });
                        } else if (blocks_compiled == 11) {
                            log.info("JIT: (suppressing further compilation logs)", .{});
                        }
                        allocator.free(wasm_bin);
                    } else |jit_err| {
                        // One verdict is enough: without the mark, a loop over
                        // an untranslated opcode would retry and warn each pass.
                        jit.markCached(eip);
                        blocks_refused += 1;
                        if (blocks_refused <= 10) {
                            log.warn("JIT: failed to compile block at EIP=0x{X} ({d} bytes): {}", .{
                                eip, block_len, jit_err,
                            });
                        } else if (blocks_refused == 11) {
                            log.warn("JIT: (suppressing further refusal logs)", .{});
                        }
                    }
                }
            }
        }

        expected_next_eip = stepLinear(cpu, &decode_cache);
    }
    return blocks_compiled;
}

// Tests

const testing = std.testing;

test "scanBlock: block ends at the terminating instruction, inclusive" {
    // NOP; NOP; RET: the RET must be part of the returned block.
    try testing.expectEqual(@as(usize, 3), scanBlock(&.{ 0x90, 0x90, 0xC3 }));
    // NOP; JMP rel8 (2 bytes): block includes the JMP and its operand.
    try testing.expectEqual(@as(usize, 3), scanBlock(&.{ 0x90, 0xEB, 0x05 }));
    // HLT alone terminates immediately.
    try testing.expectEqual(@as(usize, 1), scanBlock(&.{0xF4}));
}

test "scanBlock: unterminated code runs to the end of the buffer" {
    try testing.expectEqual(@as(usize, 0), scanBlock(&.{}));
    try testing.expectEqual(@as(usize, 3), scanBlock(&.{ 0x90, 0x90, 0x55 }));
}

test "scanBlock: non-terminator opcodes do not end the block" {
    // CALL rel32 (E8) continues the block; the following RET ends it.
    const code = [_]u8{ 0xE8, 0x00, 0x00, 0x00, 0x00, 0xC3 };
    try testing.expectEqual(@as(usize, 6), scanBlock(&code));
    // RET imm16 (C2) and INT3 (CC) terminate, including their operands;
    // a RET byte inside a MOV immediate is data, not a terminator.
    try testing.expectEqual(@as(usize, 3), scanBlock(&.{ 0xC2, 0x04, 0x00, 0x90 }));
    try testing.expectEqual(@as(usize, 2), scanBlock(&.{ 0x90, 0xCC, 0x90 }));
    try testing.expectEqual(@as(usize, 6), scanBlock(&.{ 0xB8, 0xC3, 0x00, 0x00, 0x00, 0xC3 }));
    // JMP rel8 ends after its operand byte; bytes past it are excluded.
    try testing.expectEqual(@as(usize, 2), scanBlock(&.{ 0xEB, 0x05, 0x90 }));
}

fn expectPathEntries(got: [][]const u8, want: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn collectPathEntries(allocator: std.mem.Allocator, value: []const u8, drive_aware: bool) ![][]const u8 {
    var entries: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (entries.items) |e| allocator.free(e);
        entries.deinit(allocator);
    }
    var it = splitPathValue(value, drive_aware);
    while (it.next()) |entry| try entries.append(allocator, try allocator.dupe(u8, entry));
    return entries.toOwnedSlice(allocator);
}

fn freePathEntries(allocator: std.mem.Allocator, entries: [][]const u8) void {
    for (entries) |e| allocator.free(e);
    allocator.free(entries);
}

test "splitPathValue: POSIX PATH splits on every colon, incl. one-char dirs" {
    // `a:b` is two entries, not a drive letter.
    const ab = try collectPathEntries(testing.allocator, "a:b", false);
    defer freePathEntries(testing.allocator, ab);
    try expectPathEntries(ab, &.{ "a", "b" });
    {
        const got = try collectPathEntries(testing.allocator, "/usr/bin:/bin", false);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "/usr/bin", "/bin" });
    }
    {
        const got = try collectPathEntries(testing.allocator, "/usr/bin:rel", false);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "/usr/bin", "rel" });
    }
}

test "splitPathValue: Win32 PATH keeps drive colons, splits on ; and bare :" {
    {
        const got = try collectPathEntries(testing.allocator, "C:\\x", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{"C:\\x"});
    }
    {
        const got = try collectPathEntries(testing.allocator, "C:\\x;D:\\y", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "C:\\x", "D:\\y" });
    }
    {
        const got = try collectPathEntries(testing.allocator, "C:/x;D:/y", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "C:/x", "D:/y" });
    }
    // A bare drive entry (`C:` last, or before `;`) keeps its colon.
    {
        const got = try collectPathEntries(testing.allocator, "C:", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{"C:"});
    }
    {
        const got = try collectPathEntries(testing.allocator, "C:;D:\\y", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "C:", "D:\\y" });
    }
    // A colon not after a single drive letter still separates.
    {
        const got = try collectPathEntries(testing.allocator, "/usr/bin:/bin", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "/usr/bin", "/bin" });
    }
    {
        const got = try collectPathEntries(testing.allocator, "ab:cd", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "ab", "cd" });
    }
}

test "splitPathValue: empty entries are skipped" {
    {
        const got = try collectPathEntries(testing.allocator, "a;;b", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{ "a", "b" });
    }
    {
        const got = try collectPathEntries(testing.allocator, ";a;", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{"a"});
    }
    {
        const got = try collectPathEntries(testing.allocator, "", true);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{});
    }
    {
        const got = try collectPathEntries(testing.allocator, "::", false);
        defer freePathEntries(testing.allocator, got);
        try expectPathEntries(got, &.{});
    }
}

test "getWin32PathDirs: guest PATH entries translate to host paths" {
    var dirs = try getWin32PathDirs(testing.allocator, "C:\\tools;D:\\games");
    defer freeHostPathDirs(testing.allocator, &dirs);
    try expectPathEntries(dirs.items, &.{ "drive_c/tools", "drive_c/games" });
    var quoted = try getWin32PathDirs(testing.allocator, "\"C:\\Program Files\\app\";C:\\x");
    defer freeHostPathDirs(testing.allocator, &quoted);
    try expectPathEntries(quoted.items, &.{ "drive_c/Program Files/app", "drive_c/x" });
}

test "jit validation compiles every block entered, not just the first" {
    var code: [512]u8 = @splat(0xF4); // HLT
    const program = [_]u8{
        0xB9, 0x02, 0x00, 0x00, 0x00, // 1000: MOV ECX, 2
        0x49, // 1005: DEC ECX
        0x75, 0xFD, // 1006: JNZ 1005
        0xEB, 0x02, // 1008: JMP 100C
        0x90, 0x90,
        0x40, 0xF4, // 100C: INC EAX; HLT
    };
    @memcpy(code[0..program.len], &program);
    var cpu = x86_cpu.Cpu{};
    cpu.memory = .{ .base = &code, .base_addr = 0x1000 };
    cpu.eip = 0x1000;
    // The entry, the loop head, the loop's exit and the jump target. The exit
    // counts because one step executes DEC and JNZ together.
    try testing.expectEqual(@as(u32, 4), validateBlocks(&cpu, testing.allocator));
    try testing.expectEqual(@as(u32, 1), cpu.eax);
}
