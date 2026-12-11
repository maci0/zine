//! Shared PE loading and execution pipeline.
//!
//! Contains the common logic used by both native (main.zig) and WASM
//! (wasm_main.zig) entry points: DLL stub registration, search path setup,
//! import resolution, and JIT.

const std = @import("std");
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

// -----------------------------------------------------------------------
// DLL Stub Registration
// -----------------------------------------------------------------------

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
    @import("win32/advapi32/registry.zig").initConfig(environment.allocator);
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

// -----------------------------------------------------------------------
// Target Load Failure Reporting
// -----------------------------------------------------------------------

/// Reports a target image that failed to load and exits with status 1: the
/// invocation was well-formed, the file it names was not usable. A mistyped path or a
/// file that is not a PE is a user error, so the message names the argument the
/// user typed instead of letting the Zig error trace escape. Every other cause
/// keeps the error name, so an unreadable file, an exhausted address space, or
/// an out-of-memory mapping is distinguishable from a malformed PE without
/// reading the source.
pub fn failTargetLoad(target: []const u8, err: anyerror) noreturn {
    switch (err) {
        error.ModuleNotFound => std.debug.print(
            "Error: cannot find '{s}'.\nPass a path to the executable, or add its directory to PATH.\n",
            .{target},
        ),
        else => std.debug.print(
            "Error: cannot load '{s}' as a Win32 PE executable: {s}\n" ++
                "Pass an uncompressed 32-bit Windows .exe or .dll; the file may be truncated or a different format.\n",
            .{ target, @errorName(err) },
        ),
    }
    clispec.failureExit();
}

// -----------------------------------------------------------------------
// Search Path Setup
// -----------------------------------------------------------------------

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
    var i: usize = 0;
    var start: usize = 0;
    while (i <= host_path.len) {
        const is_end = (i == host_path.len);
        var is_delim = false;
        if (!is_end) {
            const c = host_path[i];
            if (c == ';') {
                is_delim = true;
            } else if (c == ':') {
                // Check if it's a drive letter like C:
                if (i > 0 and i == start + 1 and std.ascii.isAlphabetic(host_path[i - 1])) {
                    is_delim = false;
                } else {
                    is_delim = true;
                }
            }
        }
        if (is_delim or is_end) {
            if (i > start) {
                var p = host_path[start..i];
                if (p.len >= 2 and p[0] == '"' and p[p.len - 1] == '"') {
                    p = p[1 .. p.len - 1];
                }
                var posix_buf: [1024]u8 = undefined;
                if (path_utils.win32ToPosix(p, &posix_buf)) |posix_len| {
                    try dirs.append(allocator, try allocator.dupe(u8, posix_buf[0..posix_len]));
                } else |err| {
                    // An untranslatable entry (over-long or empty) must not
                    // silently vanish from the search path: the module miss
                    // it causes would blame a missing file.
                    log.warn("PATH entry '{s}' cannot be translated ({t}); searching it as written", .{ p, err });
                    try dirs.append(allocator, try allocator.dupe(u8, p));
                }
            }
            start = i + 1;
        }
        i += 1;
    }
    return dirs;
}

/// Free a list from getHostPathDirs, including each path it owns.
pub fn freeHostPathDirs(allocator: std.mem.Allocator, dirs: *std.ArrayList([]const u8)) void {
    for (dirs.items) |d| allocator.free(d);
    dirs.deinit(allocator);
}

// -----------------------------------------------------------------------
// Import Resolution
// -----------------------------------------------------------------------

/// Iteratively resolve all PE imports until no new modules are loaded.
/// Modules are visited in load order, so the sequence of loads a run performs
/// is the one the guest's import tables ask for.
pub fn resolveAllImports(environment: *Environment, allocator: std.mem.Allocator) !void {
    var resolved_count: usize = 0;
    while (true) {
        const to_resolve = try environment.registry.modulesInLoadOrder(allocator);
        defer allocator.free(to_resolve);
        if (to_resolve.len == resolved_count) break;

        // A copy: resolving a module's imports appends to the load order, and
        // the slice must not change under this pass.
        var pending: std.ArrayList(*Module) = .empty;
        defer pending.deinit(allocator);
        try pending.appendSlice(allocator, to_resolve);

        for (pending.items) |mod| {
            try loader.resolveImports(environment, mod);
        }
        resolved_count = pending.items.len;
    }
}

// -----------------------------------------------------------------------
// JIT / Interpreter Helpers
// -----------------------------------------------------------------------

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
const jit_emitter = @import("jit/emitter.zig");

/// JIT validation loop: compiles x86 blocks to WASM while executing via
/// the software interpreter. Compiled blocks are validated but not executed
/// — the interpreter handles all actual instruction execution.
pub fn runWithJit(cpu: *x86_cpu.Cpu, allocator: std.mem.Allocator) void {
    var jit = jit_compiler.JitCompiler.init(allocator, 0);
    defer jit.deinit();

    var blocks_compiled: u32 = 0;
    var expected_next_eip: u32 = 0;

    while (!cpu.halted) {
        const eip = cpu.eip;

        if (eip != expected_next_eip and !jit.isCached(eip)) {
            if (cpu.memory.readSlice(eip, 256)) |code| {
                const block_len = scanBlock(code);
                if (block_len > 0) {
                    jit.module.deinit();
                    jit.module = jit_emitter.WasmModule.init(allocator);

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
                        log.warn("JIT: failed to compile block at EIP=0x{X} ({d} bytes): {}", .{
                            eip, block_len, jit_err,
                        });
                    }
                }
            }
        }

        x86_execute.step(cpu);
        expected_next_eip = cpu.eip;
    }

    log.info("JIT: compiled {d} unique basic blocks", .{blocks_compiled});
}

// -----------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------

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
