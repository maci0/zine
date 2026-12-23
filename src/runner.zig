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
const clispec = @import("clispec.zig");
const log = @import("log.zig");
const trace = @import("trace.zig");
const Environment = @import("loader/env.zig").Environment;
const Module = @import("loader/module.zig").Module;
const build_options = @import("build_options");

/// Whether Win32 stubs are compiled into the binary (true) or loaded
/// from external DLLs at runtime (false).  Controlled by -Dexternal-stubs.
pub const embed_stubs = build_options.embed_stubs;

// DLL stub modules — only pulled in when stubs are embedded.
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
const stubs_vdmdbg = if (embed_stubs) @import("win32/vdmdbg.zig") else void;
const stubs_mag_hook = if (embed_stubs) @import("win32/mag_hook.zig") else void;
const stubs_shlwapi = if (embed_stubs) @import("win32/shlwapi.zig") else void;
const stubs_msvcp60 = if (embed_stubs) @import("win32/msvcp60.zig") else void;
const stubs_setupapi = if (embed_stubs) @import("win32/setupapi.zig") else void;
const stubs_mpr = if (embed_stubs) @import("win32/mpr.zig") else void;
const stubs_mspdb60 = if (embed_stubs) @import("win32/mspdb60.zig") else void;
const stubs_rcdll = if (embed_stubs) @import("win32/rcdll.zig") else void;

// DLL Stub Registration

/// Register all Win32 DLL stubs with the given environment.
/// In embedded mode (default): registers all stub functions directly.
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

    try stubs_msvcrt.register(environment);
    try stubs_kernel32.register(environment);
    try stubs_advapi32.register(environment);
    @import("win32/advapi32/registry_config.zig").init(environment.allocator);
    try stubs_imagehlp.register(environment);
    try stubs_user32.register(environment);
    try stubs_rpcrt4.register(environment);
    try stubs_comdlg32.register(environment);
    try stubs_ntdll.register(environment);
    try stubs_mfc42.register(environment);
    try stubs_winmm.register(environment);
    try stubs_ddraw.register(environment);
    try stubs_gdi32.register(environment);
    try stubs_dinput.register(environment);
    try stubs_dinput8.register(environment);
    try stubs_dsound.register(environment);
    try stubs_d3d8.register(environment);
    try stubs_mss32.register(environment);
    try stubs_shell32.register(environment);
    try stubs_comctl32.register(environment);
    try stubs_ole32.register(environment);
    try stubs_oleaut32.register(environment);
    try stubs_imm32.register(environment);
    try stubs_version.register(environment);
    try stubs_wsock32.register(environment);
    try stubs_ws2_32.register(environment);
    try stubs_winspool.register(environment);
    try stubs_nddeapi.register(environment);
    try stubs_cards.register(environment);
    try stubs_icmp.register(environment);
    try stubs_vdmdbg.register(environment);
    try stubs_mag_hook.register(environment);
    try stubs_shlwapi.register(environment);
    try stubs_msvcp60.register(environment);
    try stubs_setupapi.register(environment);
    try stubs_mpr.register(environment);

    // MSPDB60 and RCDLL stubs. The real RCDLL.DLL fails to compile DIALOG
    // templates under the emulator on native, so register the embedded stub
    // (which now handles STRINGTABLE + DIALOG) on every platform. MSPDB60's
    // stub is only needed on WASM where the real DLL cannot run.
    const platform = @import("platform.zig");
    if (comptime platform.is_wasm) {
        try stubs_mspdb60.register(environment);
    }
    try stubs_rcdll.register(environment);
}

var dll_path_buf: [std.fs.max_path_bytes]u8 = undefined;

// Target Load Failure Reporting

/// Reports a target image that failed to load and exits with status 1: the
/// invocation was well-formed, the file it names was not usable. A mistyped path or a
/// file that is not a PE is a user error, so the message names the argument the
/// user typed instead of letting the Zig error trace escape. Every other cause
/// keeps the error name, so an unreadable file, an exhausted address space, or
/// an out-of-memory mapping is distinguishable from a malformed PE without
/// reading the source.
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
    const path_utils = @import("path_utils.zig");
    var dirs: std.ArrayList([]const u8) = .empty;
    // A PATH that cannot be read is not the same as a PATH that is not set: a
    // read failure here would otherwise yield an empty search path and make
    // every later module miss look like a missing file. A genuinely unset PATH
    // is normal and stays silent.
    const host_path = runtime.environ().getAlloc(allocator, "PATH") catch |err| {
        log.warn("Cannot read PATH, module search falls back to the target's directory: {}", .{err});
        return dirs;
    };
    defer allocator.free(host_path);
    // The host PATH is POSIX-shaped on every claimed host (Linux, WASI):
    // `:` separates and each entry is a host path, so a single-letter
    // relative dir (`a:b`) is two entries. The old drive-letter guess
    // merged those into one bogus dir; Win32-shaped values arrive via
    // `getWin32PathDirs`, whose `;` splitting is unaffected.
    const drive_aware = comptime builtin.target.os.tag == .windows;
    var it = splitPathValue(host_path, drive_aware);
    while (it.next()) |raw| {
        const p = unquotePathEntry(raw);
        var posix_buf: [1024]u8 = undefined;
        if (path_utils.win32ToPosix(p, &posix_buf)) |posix_len| {
            if (posix_len > 0) try dirs.append(allocator, try allocator.dupe(u8, posix_buf[0..posix_len]));
        } else |err| {
            // An untranslatable entry (over-long or empty) must not
            // silently vanish from the search path: the module miss
            // it causes would blame a missing file.
            log.warn("PATH entry '{s}' cannot be translated ({t}); searching it as written", .{ p, err });
            try dirs.append(allocator, try allocator.dupe(u8, p));
        }
    }
    return dirs;
}

/// Build host-path search dirs from a Win32 guest PATH (a batch file's
/// PATH): entries are `;`-separated, drive-letter colons belong to their
/// entry, and each entry is translated to a host path. An untranslatable
/// entry is kept as written (and logged) rather than dropped, as in
/// `getHostPathDirs`.
pub fn getWin32PathDirs(allocator: std.mem.Allocator, win_path: []const u8) !std.ArrayList([]const u8) {
    const path_utils = @import("path_utils.zig");
    var dirs: std.ArrayList([]const u8) = .empty;
    var it = splitPathValue(win_path, true);
    while (it.next()) |raw| {
        const p = unquotePathEntry(raw);
        var posix_buf: [1024]u8 = undefined;
        if (path_utils.win32ToPosix(p, &posix_buf)) |posix_len| {
            const translated = posix_buf[0..posix_len];
            // win32ToPosix maps a bare drive (`C:`) to the drive root; a
            // relative entry stays relative. Keep the translated form.
            try dirs.append(allocator, try allocator.dupe(u8, translated));
        } else |err| {
            log.warn("PATH entry '{s}' cannot be translated ({t}); searching it as written", .{ p, err });
            try dirs.append(allocator, try allocator.dupe(u8, p));
        }
    }
    return dirs;
}

/// Free a list from getHostPathDirs, including each path it owns.
pub fn freeHostPathDirs(allocator: std.mem.Allocator, dirs: *std.ArrayList([]const u8)) void {
    for (dirs.items) |d| allocator.free(d);
    dirs.deinit(allocator);
}

/// Combined guest address-space layout for targets whose host pointers cannot
/// be handed directly to 32-bit x86 guest code (WASM and macOS). Owns the
/// `[PE image | stack | thunks | heap]` buffer, data-export relocation, and
/// reverse-relocation after import resolution.
pub const GuestImage = struct {
    pub const THUNK_RESERVE_BYTES: u32 = 24 * 1024;

    combined_buf: []u8,
    preferred_base: u32,
    image_size: u32,
    stack_size: u32,
    thunk_base_addr: u32,
    gmem: *@import("x86/memory.zig").GuestMemory,

    pub fn prepare(
        allocator: std.mem.Allocator,
        main_module: *Module,
        environment: *Environment,
    ) !GuestImage {
        const pe_mod = @import("pe.zig");
        const x86_memory = @import("x86/memory.zig");
        const msvcrt_state = @import("win32/msvcrt/state.zig");
        const io_mod = @import("win32/msvcrt/io.zig");

        const nt = main_module.parser.getNtHeaders();
        const preferred_base: u32 = nt.OptionalHeader.ImageBase;
        const image_size: u32 = nt.OptionalHeader.SizeOfImage;
        const stack_size: u32 = @intCast(pe_mod.guestStackReserve(nt.OptionalHeader.SizeOfStackReserve));
        const heap_size: u32 = @intCast(pe_mod.guestHeapReserve(nt.OptionalHeader.SizeOfHeapReserve));
        const total_size: usize = @as(usize, image_size) + stack_size + THUNK_RESERVE_BYTES + heap_size;

        // Use platform.mmap directly rather than page_allocator.alloc: in
        // ReleaseSafe, Allocator.alloc fills the entire 128-512 MiB region
        // with 0xAA, eagerly faulting thousands of physical pages on startup.
        // Anonymous mmap returns OS demand-zeroed pages with zero upfront RSS.
        const platform = @import("platform.zig");
        const combined_buf = try platform.mmap(null, total_size, false, -1, 0, false, false);
        if (comptime platform.is_wasm) @memset(combined_buf, 0);

        const thunk_base_addr: u32 = preferred_base +% image_size +% stack_size;
        const gmem = try allocator.create(x86_memory.GuestMemory);
        gmem.* = .{
            .base = combined_buf,
            .base_addr = preferred_base,
            .heap_start = image_size + stack_size + THUNK_RESERVE_BYTES,
            .heap_cursor = image_size + stack_size + THUNK_RESERVE_BYTES,
        };
        loader.setThunkMemory(gmem, thunk_base_addr);

        try environment.relocateDataExports(gmem, combined_buf, preferred_base);
        if (environment.resolveExport("MSVCRT.dll", "_iob")) |iob_exp| {
            io_mod.initGuestIob(gmem, combined_buf, preferred_base, @intCast(iob_exp.addr));
        }
        if (environment.resolveExport("MSVCRT.dll", "__pioinfo")) |pioinfo_exp| {
            if (environment.resolveExport("MSVCRT.dll", "_nhandle")) |_| {
                const ioinfo_size: u32 = @intCast(io_mod.ioinfo_table0.len);
                const ioinfo_guest_va = gmem.guestAlloc(ioinfo_size);
                if (ioinfo_guest_va != 0) {
                    const ioinfo_offset = ioinfo_guest_va - preferred_base;
                    @memcpy(combined_buf[ioinfo_offset..][0..ioinfo_size], &io_mod.ioinfo_table0);
                    const pioinfo_offset = @as(u32, @intCast(pioinfo_exp.addr)) - preferred_base;
                    const pioinfo_ptr = @as(*align(1) u32, @ptrCast(combined_buf[pioinfo_offset..].ptr));
                    pioinfo_ptr.* = ioinfo_guest_va;
                    io_mod.pioinfo[0] = ioinfo_guest_va;
                }
            }
        }
        if (environment.resolveExport("MSVCRT.dll", "_acmdln")) |acmdln_exp| {
            msvcrt_state.msvcrt_acmdln_guest = acmdln_exp.addr;
        }
        x86_memory.guest_memory = gmem;

        return .{
            .combined_buf = combined_buf,
            .preferred_base = preferred_base,
            .image_size = image_size,
            .stack_size = stack_size,
            .thunk_base_addr = thunk_base_addr,
            .gmem = gmem,
        };
    }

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

    pub fn initCpu(
        self: *const GuestImage,
        main_module: *Module,
        thread_env: *@import("teb_layout.zig").TEB,
    ) x86_cpu.Cpu {
        const pe_mod = @import("pe.zig");
        const x86_memory = @import("x86/memory.zig");
        const nt = main_module.parser.getNtHeaders();
        const ep_rva = nt.OptionalHeader.AddressOfEntryPoint;

        thread_env.NtTib.StackBase = self.thunk_base_addr;
        thread_env.NtTib.StackLimit = self.preferred_base +% self.image_size;

        var cpu = x86_cpu.Cpu{};
        cpu.memory = self.gmem.*;
        cpu.eip = self.preferred_base +% ep_rva;
        cpu.esp = self.thunk_base_addr -% 16;
        cpu.ebp = cpu.esp;
        cpu.fs_base = @truncate(x86_memory.hostToGuest(@intFromPtr(thread_env)));

        const res_dir = nt.OptionalHeader.DataDirectory[pe_mod.DIRECTORY_ENTRY_RESOURCE];
        loader.protectImageSections(main_module.parser.sections, res_dir.VirtualAddress, res_dir.Size, &cpu.memory, self.preferred_base, self.image_size);
        return cpu;
    }
};

/// Iteratively resolve all PE imports until no new modules are loaded.
/// Modules are visited in load order, so the sequence of loads a run performs
/// is the one the guest's import tables ask for.
pub fn resolveAllImports(environment: *Environment, allocator: std.mem.Allocator) !void {
    // One snapshot copy for the whole walk: resolving a module appends to
    // the registry load order, and this pending list must not change under
    // the pass. Slicing by `resolved_count` instead of re-snapshotting
    // (and re-resolving every module) per outer loop: each module's imports
    // resolve exactly once, in load order, and a module loaded mid-pass is
    // picked up by the next slice rather than re-walking its predecessors.
    var pending: std.ArrayList(*Module) = .empty;
    defer pending.deinit(allocator);
    var resolved_count: usize = 0;
    while (true) {
        const to_resolve = try environment.registry.modulesInLoadOrder(allocator);
        defer allocator.free(to_resolve);
        if (to_resolve.len == resolved_count) break;
        if (resolved_count > 0) {
            try pending.appendSlice(allocator, to_resolve[resolved_count..]);
        } else {
            try pending.appendSlice(allocator, to_resolve);
        }
        while (resolved_count < pending.items.len) {
            try loader.resolveImports(environment, pending.items[resolved_count]);
            resolved_count += 1;
        }
    }
}

/// Joins `args` into the NUL-terminated command line the CRT and
/// GetCommandLineA hand the guest, and returns its length. A line that does
/// not fit in `out` is cut at a character boundary.
pub fn writeCommandLine(out: []u8, args: []const ?[*:0]u8) usize {
    const limit = out.len - 1;
    var pos: usize = 0;
    for (args) |arg_opt| {
        const arg = std.mem.span(arg_opt orelse continue);
        // Quote an argument that contains a blank or a quote (or is
        // empty) so the CRT's split of _acmdln/GetCommandLineA returns
        // the same argv the guest was launched with; an argument that
        // arrives already quoted keeps its quotes without doubling.
        const already_quoted = arg.len >= 2 and arg[0] == '"' and arg[arg.len - 1] == '"';
        const quote = if (arg.len == 0 or std.mem.findAny(u8, arg, " \t\"") != null) "\"" else "";
        const text = if (already_quoted) arg[1 .. arg.len - 1] else arg;
        pos = appendClipped(out[0..limit], pos, if (pos > 0) " " else "");
        pos = appendClipped(out[0..limit], pos, quote);
        var at: usize = 0;
        while (at < text.len) {
            const c = text[at];
            // Escape an embedded quote.
            if (c == '"') pos = appendClipped(out[0..limit], pos, "\\");
            // One UTF-8 scalar at a time, so the cut never splits a character.
            const scalar_len: usize = if (c >= 0xF0) 4 else if (c >= 0xE0) 3 else if (c >= 0xC0) 2 else 1;
            const scalar = text[at..@min(at + scalar_len, text.len)];
            if (pos + scalar.len > limit) break;
            pos = appendClipped(out[0..limit], pos, scalar);
            at += scalar.len;
        }
        pos = appendClipped(out[0..limit], pos, quote);
    }
    out[pos] = 0;
    return pos;
}

/// Copies as much of `text` to `out[pos..]` as fits. Returns the new end.
fn appendClipped(out: []u8, pos: usize, text: []const u8) usize {
    const len = @min(text.len, out.len - pos);
    @memcpy(out[pos..][0..len], text[0..len]);
    return pos + len;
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
/// the software interpreter. Compiled blocks are validated but not executed
/// — the interpreter handles all actual instruction execution.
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
    // NOP; NOP; RET — the RET must be part of the returned block.
    try testing.expectEqual(@as(usize, 3), scanBlock(&.{ 0x90, 0x90, 0xC3 }));
    // NOP; JMP rel8 (2 bytes) — block includes the JMP and its operand.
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
    // The old drive-letter guess merged `a:b` into one bogus entry.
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

test "command line quotes what the CRT would split and cuts at a character" {
    var out: [64]u8 = undefined;
    const args = [_]?[*:0]u8{
        @constCast("Z:\\a.exe"), @constCast("b c"), @constCast(""), @constCast("\"q r\""), @constCast("s\"t"), null,
    };
    var len = writeCommandLine(&out, &args);
    try testing.expectEqualStrings("Z:\\a.exe \"b c\" \"\" \"q r\" \"s\\\"t\"", out[0..len]);
    try testing.expectEqual(@as(u8, 0), out[len]);

    len = writeCommandLine(out[0..10], &.{@constCast("1234567é9")});
    try testing.expectEqualStrings("1234567é", out[0..len]);
    len = writeCommandLine(out[0..9], &.{@constCast("1234567é9")});
    try testing.expectEqualStrings("1234567", out[0..len]);
}
