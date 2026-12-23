//! WebAssembly entry point for Zine (WASI CLI mode).
//!
//! This module provides a standard `main()` entry point for the WASM
//! build, allowing Zine to run on WASI runtimes like wasmtime. It
//! initializes the guest environment and starts execution.
//!
//! It supports software interpretation (default) and JIT compilation
//! (--jit) of x86 code. Native x86 execution is not available on WASM.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const teb = @import("win32/teb.zig");
const teb_layout = @import("./teb_layout.zig");
const path_utils = @import("path_utils.zig");
const text_utils = @import("text_utils.zig");
const Environment = @import("loader/env.zig").Environment;
const loader = @import("loader/loader.zig");
const x86_cpu = @import("x86/cpu.zig");
const x86_execute = @import("x86/execute.zig");
const x86_memory = @import("x86/memory.zig");
const x86_thunks = @import("x86/thunks.zig");
const trace = @import("trace.zig");
const log = @import("log.zig");
const config = @import("config.zig");
const profiler = @import("profiler.zig");
const version = @import("version.zig");
const stub_common = @import("win32/shared.zig");

const runner = @import("runner.zig");
const stubs_msvcrt = @import("win32/msvcrt/state.zig");
const msvcrt_process = @import("win32/msvcrt/process.zig");
const msvcrt_io = @import("win32/msvcrt/io.zig");
const kernel32_process = @import("win32/kernel32/process.zig");
const state = @import("win32/kernel32/state.zig");
const x86_decoder = @import("x86/decoder.zig");

// Re-export platform to ensure WASM imports are declared
comptime {
    _ = platform;
}

/// Fallback for unimplemented Win32 APIs in WASM mode.
fn not_implemented() callconv(.c) void {
    const ra = @returnAddress();
    const name = x86_thunks.lookupUnresolvedName(ra);
    if (name) |func_name| {
        log.fatal("Unimplemented Win32 API: {s} (called from 0x{X})", .{ func_name, ra });
    } else {
        log.fatal("Unimplemented Win32 API called from 0x{X}", .{ra});
    }
    // On WASM we can't call std.process.exit, so halt via trap
    @trap();
}

const runtime = @import("runtime.zig");

/// Parses a `--jit-max-eip` value. A rejected value is a usage error, so the
/// diagnostic names the option and the offending text, and the process ends
/// with the usage status rather than continuing with the default bound.
fn parseJitMaxEip(val: []const u8) u32 {
    if (val.len == 0) {
        std.debug.print("{s}", .{"Error: --jit-max-eip requires a non-empty value.\nTry 'zine --help' for more information.\n"});
        std.process.exit(2);
    }
    return std.fmt.parseInt(u32, val, 0) catch {
        var err_buf: [512]u8 = undefined;
        const msg = std.mem.print(&err_buf, "Error: --jit-max-eip requires a u32 value (decimal or 0x-prefixed hex), got '{s}'.\nTry 'zine --help' for more information.\n", .{val}) catch "Error: --jit-max-eip requires a u32 value.\nTry 'zine --help' for more information.\n";
        std.debug.print("{s}", .{msg});
        std.process.exit(2);
    };
}

/// The entry point for the WASM build of Zine.
/// It sets up guest memory, loads the PE, and starts the x86 interpreter.
pub fn main(init: std.process.Init) !void {
    runtime.init(init.io, init.gpa, init.minimal.environ);
    const allocator = init.arena.allocator();

    var args = try init.minimal.args.iterateAllocator(allocator);
    _ = args.next();

    var target_exe_opt: ?[]const u8 = null;
    var argv0_opt: ?[]const u8 = null;
    var app_args: std.ArrayList(?[*:0]u8) = .empty;
    var use_jit = false;
    var jit_max_eip: u32 = 0xFFFFFFFF;
    var end_of_options = false;

    log.initFromEnv(init.environ_map) catch {
        std.debug.print("{s}", .{log.levelErrorMessage()});
        std.process.exit(2);
    };
    config.initClockFromEnv(init.environ_map) catch |err| {
        std.debug.print("{s}", .{config.initErrorMessage(err)});
        std.process.exit(2);
    };
    if (config.clock.start_ns) |start_ns| {
        runtime.installConfiguredClock(start_ns, config.clock.step_ns);
        // WARN, not INFO: see main.zig — the replay seed must survive a
        // quiet log level on the failing run's own stderr.
        log.warn("virtual clock: first read {d} ns, {d} ns per read", .{ start_ns, config.clock.step_ns });
    }
    if (config.guest_seed) |seed| {
        runtime.installGuestSeed(seed);
        log.warn("guest seed: {d} (0x{x})", .{ seed, seed });
    }

    if (config.diagnostics.trace) {
        trace.enable_tracing = true;
    }
    if (config.diagnostics.trace_insn) {
        trace.enable_tracing = true;
        trace.enable_instructions = true;
    }
    if (config.diagnostics.profile) {
        profiler.enabled.store(true, .release);
    }

    var arg_count: usize = 0;
    while (args.next()) |arg| {
        const is_first_arg = arg_count == 0;
        arg_count += 1;
        // wasmtime forwards its own `--` separator as the first guest
        // argument. Consuming it here keeps the options behind it parseable; a
        // second `--` still ends option parsing as usual.
        if (std.mem.eql(u8, arg, "--")) {
            if (!is_first_arg) end_of_options = true;
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--trace") or std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--trace-insn"))) {
            trace.enable_tracing = true;
            trace.enable_instructions = true;
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--trace-api")) {
            trace.enable_tracing = true;
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--interpret") or std.mem.eql(u8, arg, "-i"))) {
            // WASM always uses the interpreter; accept silently
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--jit")) {
            use_jit = true;
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--jit-max-eip")) {
            // Same two spellings as --argv0: a separate argument, or "=".
            const val = args.next() orelse {
                std.debug.print("{s}", .{"Error: --jit-max-eip requires a value.\nTry 'zine --help' for more information.\n"});
                std.process.exit(2);
            };
            jit_max_eip = parseJitMaxEip(val);
            continue;
        }
        if (!end_of_options and std.mem.startsWith(u8, arg, "--jit-max-eip=")) {
            jit_max_eip = parseJitMaxEip(arg["--jit-max-eip=".len..]);
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--profile")) {
            profiler.enabled.store(true, .release);
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q"))) {
            // A flag wins over ZINE_LOG_LEVEL, so this overrides whatever the
            // environment selected at startup.
            log.setMinLevel(.warn);
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            runtime.writeCliOut(
                \\Usage: zine [options] [--] <target.exe> [args...]
                \\
                \\Run a Win32 PE executable in a WebAssembly environment.
                \\
                \\Options:
                \\  -i, --interpret     Use x86 software interpreter (default on WASM)
                \\      --jit           Use JIT compiler (x86-to-WASM translation)
                \\      --jit-max-eip <u32>
                \\                      Only JIT blocks below this EIP (decimal or
                \\                      0x-prefixed hex; debugging). Also accepted
                \\                      as --jit-max-eip=<u32>
                \\      --argv0 <name>  Override argv[0] passed to the target; also
                \\                      accepted as --argv0=<name>
                \\  -t, --trace         Enable all tracing (API + instructions)
                \\      --trace-api     Enable API tracing only
                \\      --trace-insn    Enable x86 instruction tracing only
                \\      --profile       Enable profiling (hot code, opcodes, stubs)
                \\  -q, --quiet         Only report warnings and errors on stderr
                \\
                \\  -h, --help          Show this help message
                \\  -v, --version       Show version information
                \\  --                  Stop processing options, except in first
                \\                      position: a leading `--` is the separator
                \\                      wasmtime forwards, so options behind it
                \\                      still parse
                \\
                \\Environment:
                \\  ZINE_TRACE          Set to any value to enable API tracing
                \\  ZINE_TRACE_INSN     Set to any value to enable instruction tracing
                \\  ZINE_PROFILE        Set to any value to enable profiling
                \\  ZINE_LOG_LEVEL      fatal, error, err, warn, info, trace (default: trace)
                \\  ZINE_CWD            Absolute POSIX path used as the guest working
                \\                      directory (default: .)
                \\  ZINE_VIRTUAL_CLOCK_NS
                \\                      Guest clock start in ns since the Unix
                \\                      epoch; unset uses the host clock
                \\  ZINE_CLOCK_STEP_NS  Guest clock advance per read, ns
                \\                      (default: 1000000; needs ZINE_VIRTUAL_CLOCK_NS)
                \\  ZINE_SEED             Seed every guest-visible random draw (UuidCreate, CryptGenRandom, rand) from one stream; unset keeps host secure randomness
                \\
                \\Examples:
                \\  wasmtime --dir=. zine.wasm32.wasm -- myapp.exe
                \\  wasmtime --dir=. zine.wasm32.wasm -- --trace myapp.exe
                \\  wasmtime --dir=. zine.wasm32.wasm -- --argv0 editor notepad.exe
                \\
                \\Exit status:
                \\  0  the guest ran and reported success
                \\  1  the target could not be run, or the guest exited with this
                \\     status
                \\  2  usage error: an unknown option, a missing <target.exe>, or a
                \\     rejected ZINE_* setting
                \\
            );
            std.process.exit(0);
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v"))) {
            runtime.writeCliOut("zine " ++ version.string ++ " (optimize=" ++ @tagName(builtin.mode) ++ ")\n");
            std.process.exit(0);
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--argv0") or std.mem.startsWith(u8, arg, "--argv0="))) {
            // Two spellings, same as --jit-max-eip: a separate argument, or "=".
            const attached = if (std.mem.startsWith(u8, arg, "--argv0=")) arg["--argv0=".len..] else null;
            const val = attached orelse args.next() orelse {
                std.debug.print("{s}", .{"Error: --argv0 requires a value.\nTry 'zine --help' for more information.\n"});
                std.process.exit(2);
            };
            if (val.len == 0) {
                std.debug.print("{s}", .{"Error: --argv0 requires a non-empty value.\nTry 'zine --help' for more information.\n"});
                std.process.exit(2);
            }
            argv0_opt = val;
            continue;
        }
        if (!end_of_options and target_exe_opt == null and arg.len > 1 and arg[0] == '-') {
            log.printSanitized("Error: unknown option '{s}'.\nTry 'zine --help' for more information.\n", .{arg});
            std.process.exit(2);
        }

        if (target_exe_opt == null) {
            target_exe_opt = arg;
            end_of_options = true; // Stop parsing emulator flags once target is found
            // First positional arg is the target exe — convert to Win32 path for argv[0]
            const first_arg = if (argv0_opt) |a0| a0 else arg;
            var win_buf: [1024]u8 = undefined;
            const win_len = try path_utils.posixToWin32(first_arg, &win_buf);
            if (win_len > 0) {
                try app_args.append(allocator, try allocator.dupeSentinel(u8, win_buf[0..win_len], 0));
            } else {
                try app_args.append(allocator, try allocator.dupeSentinel(u8, first_arg, 0));
            }
        } else {
            // Convert absolute POSIX paths to Win32 for guest PE arguments.
            // Distinguish paths from MSVC-style options:
            //  - /Fo/tmp/x.obj, /I/usr/include → short-name option (first
            //    component "Fo"/"I" is <=2 chars), passed through as-is;
            //  - /tmp/hello.c → real path (first component "tmp" is >=3 chars);
            //  - /LIBPATH:/x/y, /OUT:e2e.exe → option carrying a ':'-separated
            //    value. Only the value is converted when it is a POSIX path,
            //    so LINK's /LIBPATH:Z:\...\Lib resolves instead of being
            //    mistaken for an input file named "Lib.obj".
            const is_posix_path = blk: {
                if (arg.len <= 2 or arg[0] != '/') break :blk false;
                const rest = arg[1..];
                const next_slash = std.mem.findScalar(u8, rest, '/') orelse break :blk false;
                // First path component must be >= 3 chars to distinguish from
                // MSVC options like /Fo, /Fe, /I, /O1, /Ob, /Od, /Zi, etc.
                break :blk next_slash >= 3;
            };
            // Index of the ':' in "/NAME:value" when the option name part
            // contains it before any path slash (i.e. "/LIBPATH:/x/y").
            const opt_value_colon = blk: {
                if (arg.len <= 2 or arg[0] != '/') break :blk null;
                const rest = arg[1..];
                const colon = std.mem.findScalar(u8, rest, ':') orelse break :blk null;
                const next_slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
                break :blk if (colon < next_slash) colon + 1 else null;
            };
            var converted: ?[]const u8 = null;
            var win_buf: [1024]u8 = undefined;
            if (opt_value_colon) |colon_idx| {
                // Convert the value after ':' if it is an absolute POSIX path;
                // otherwise pass the option through unchanged.
                const value = arg[colon_idx + 1 ..];
                if (value.len > 0 and value[0] == '/') {
                    const win_len = try path_utils.posixToWin32(value, &win_buf);
                    if (win_len > 0) {
                        converted = try allocator.print("{s}{s}", .{ arg[0 .. colon_idx + 1], win_buf[0..win_len] });
                    }
                }
            } else if (is_posix_path) {
                const win_len = try path_utils.posixToWin32(arg, &win_buf);
                if (win_len > 0) {
                    converted = win_buf[0..win_len];
                }
            }
            try app_args.append(allocator, try allocator.dupeSentinel(u8, converted orelse arg, 0));
        }
    }

    if (target_exe_opt == null) {
        std.debug.print("{s}", .{"Error: missing required argument <target.exe>.\nTry 'zine --help' for more information.\n"});
        std.process.exit(2);
    }
    const target_exe = target_exe_opt.?;

    // The settings the run resolved, on one line, matching the native startup
    // line: an operator reads the active configuration here rather than
    // reconstructing it from the environment the runtime passed in.
    log.info("zine {s} | exe={s} | mode={s} | optimize={s} | trace={s} | profile={s} | log={s} | cwd={s}", .{
        version.string,
        std.fs.path.basename(target_exe),
        // Only a -Djit_host build executes compiled blocks; a plain build
        // validates compilation while interpreting. Say which ran.
        if (use_jit and build_options.enable_jit_host) "jit-host" else if (use_jit) "jit-validate" else "interpret",
        @tagName(builtin.mode),
        if (trace.enable_tracing and trace.enable_instructions) "all" else if (trace.enable_tracing) "api" else if (trace.enable_instructions) "insn" else "off",
        if (profiler.enabled.load(.acquire)) "on" else "off",
        @tagName(log.getMinLevel()),
        config.guest.cwd() orelse ".",
    });

    log.info("wasm: loading PE from '{s}'", .{target_exe});

    var environment = Environment.init(allocator);

    try runner.registerAllStubs(&environment, @intFromPtr(&not_implemented));

    var host_dirs = try runner.getHostPathDirs(allocator);
    defer runner.freeHostPathDirs(allocator, &host_dirs);
    try runner.setupSearchPaths(&environment, allocator, target_exe, host_dirs.items);

    const exe_name = std.fs.path.basename(target_exe);
    const main_module = environment.registry.loadModule(exe_name) catch |err| {
        runner.failTargetLoad(target_exe, err);
    };
    // Per-application registry overrides (app:<MODULE>: sections).
    @import("win32/advapi32/registry_config.zig").setAppModule(exe_name);
    // On WASM, the module handle must be the GUEST base VA (not a host pointer)
    // so the x86 interpreter's address translation works correctly.
    state.main_module_handle = main_module.parser.getNtHeaders().OptionalHeader.ImageBase;
    state.main_module = main_module;

    // WASI builds have no browser/FLTK backend — GUI apps (WinMain / windows
    // subsystem) run headless like native `--no-gui`. The renderer stays
    // uninitialized (g_allocator undefined); renderer cache paths check
    // g_allocator_ready, and setResolution's backend switch skips the
    // .web_ui/.fltk branches when active_backend is .none.
    const renderer = @import("gui/renderer.zig");
    renderer.active_backend = .none;

    // Set main_exe_dir so GetModuleFileNameA can return the correct path.
    // Convert to Windows-style path with backslashes and drive letter.
    if (std.fs.path.dirname(target_exe)) |dir| {
        var win_dir: [512]u8 = undefined;
        var wlen: usize = 0;
        // Add synthetic drive letter for Windows path compatibility
        win_dir[0] = 'Z';
        win_dir[1] = ':';
        wlen = 2;
        for (dir) |c| {
            if (wlen >= win_dir.len - 2) break;
            win_dir[wlen] = if (c == '/') '\\' else c;
            wlen += 1;
        }
        if (wlen > 0 and win_dir[wlen - 1] != '\\') {
            win_dir[wlen] = '\\';
            wlen += 1;
        }
        runtime.setMainExeDir(win_dir[0..wlen]);
    }

    log.info("wasm: loaded PE '{s}' at 0x{X} (size={d})", .{
        exe_name,
        main_module.image_base,
        main_module.mapped_memory.len,
    });

    // Data exports such as _iob move into guest memory here, where the guest can
    // dereference them, and DLL dependencies are copied there by the import pass.
    const image = try runner.GuestImage.prepare(allocator, main_module, &environment);

    const browser_ui = @import("gui/browser_ui.zig");
    if (comptime browser_ui.enabled) {
        renderer.active_backend = .browser_wasm;
        try renderer.init(allocator);
    }

    // Imports first: they patch the IAT that finalizeImage copies.
    try runner.resolveAllImports(&environment, allocator);
    image.finalizeImage(main_module);

    try app_args.append(allocator, null);

    stubs_msvcrt.global_argc = @intCast(app_args.items.len - 1);
    stubs_msvcrt.global_argv = app_args.items.ptr;

    const cmdline_buf = try allocator.alloc(u8, 4096);
    _ = kernel32_process.writeCommandLine(cmdline_buf, app_args.items);
    stubs_msvcrt.msvcrt_acmdln = @intFromPtr(cmdline_buf.ptr);
    msvcrt_process.publishCommandLine();

    // Set virtual CWD so file opens resolve correctly.
    // On WASI, realpath is not available, so we default to \".\". If the host
    // provides ZINE_CWD (absolute POSIX path of the working directory), use it
    // as \"Z:\\...\" so toHostPath turns every relative path into an absolute
    // one. That is required on runtimes whose \".\" preopen lacks write rights
    // (e.g. wasmer), where cwd()-relative file creation fails with
    // PermissionDenied but absolute-path creation via the \"/\" preopen works.
    {
        var cwd_buf: [config.max_guest_cwd_len + 3]u8 = undefined;
        var cwd_str: []const u8 = ".";
        if (config.guest.cwd()) |cwd| {
            @memcpy(cwd_buf[0..3], "Z:\\");
            var j: usize = 3;
            for (cwd[1..]) |c| {
                cwd_buf[j] = if (c == '/') '\\' else c;
                j += 1;
            }
            cwd_str = cwd_buf[0..j];
        }
        const cwd_cut = text_utils.truncateUtf8(cwd_str, path_utils.current_directory.len - 1);
        @memcpy(path_utils.current_directory[0..cwd_cut.len], cwd_cut);
        path_utils.current_directory[cwd_cut.len] = 0;
        path_utils.current_directory_len = cwd_cut.len;
    }

    // Path-valued env vars (INCLUDE, LIB, PATH, TMP, TEMP) are converted
    // component-wise to Win32 style.
    {
        var env_list: std.ArrayList(?[*:0]u8) = .empty;
        var it = init.environ_map.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const val = entry.value_ptr.*;

            const is_path_var = std.ascii.eqlIgnoreCase(key, "INCLUDE") or
                std.ascii.eqlIgnoreCase(key, "LIB") or
                std.ascii.eqlIgnoreCase(key, "PATH") or
                std.ascii.eqlIgnoreCase(key, "TMP") or
                std.ascii.eqlIgnoreCase(key, "TEMP");

            var win_val_buf: [4096]u8 = undefined;
            var win_val = val;
            if (is_path_var and val.len > 0) {
                var win_pos: usize = 0;
                var path_iter = std.mem.splitScalar(u8, val, ':');
                var first = true;
                while (path_iter.next()) |component| {
                    if (component.len == 0) continue;
                    if (!first and win_pos < win_val_buf.len) {
                        win_val_buf[win_pos] = ';'; // Win32 path separator
                        win_pos += 1;
                    }
                    first = false;
                    var comp_buf: [1024]u8 = undefined;
                    const comp_len = try path_utils.posixToWin32(component, &comp_buf);
                    if (comp_len > 0 and win_pos + comp_len < win_val_buf.len) {
                        @memcpy(win_val_buf[win_pos..][0..comp_len], comp_buf[0..comp_len]);
                        win_pos += comp_len;
                    }
                }

                win_val = win_val_buf[0..win_pos];
            }
            const env_str = allocator.printSentinel("{s}={s}", .{ key, win_val }, 0) catch continue;
            try env_list.append(allocator, env_str.ptr);
        }
        // Sort like the native startup block (src/main.zig): env_map
        // iteration is hash order, so without this the guest-visible
        // environment block order depends on the host hash seed and a
        // seeded/virtual-clock replay cannot reproduce it byte-for-byte.
        std.mem.sort(?[*:0]u8, env_list.items, {}, struct {
            fn lessThan(_: void, lhs: ?[*:0]u8, rhs: ?[*:0]u8) bool {
                const l = std.mem.span(lhs.?);
                const r = std.mem.span(rhs.?);
                return std.ascii.orderIgnoreCase(l, r) == .lt;
            }
        }.lessThan);
        try env_list.append(allocator, null);
        stubs_msvcrt.global_envp = env_list.items.ptr;
        stubs_msvcrt.global_env_initialized = true;
    }

    const thread_env = try teb.initTEB();

    // On WASM, setupFS is a no-op (interpreter uses cpu.fs_base directly)
    try teb.setupFS(thread_env);

    if (main_module.parser.getNtHeaders().OptionalHeader.AddressOfEntryPoint == 0) {
        log.fatal("No entry point found in '{s}'.", .{exe_name});
        std.process.exit(1);
    }

    var cpu = image.initCpu(main_module, thread_env);
    x86_memory.guest_memory = &cpu.memory;

    // Register spawn handler so _spawnvp can load child PEs in-process
    stub_common.spawn_handler = &wasmSpawnHandler;

    // Record the TEB base so host stubs (e.g. RaiseException's SEH walk) can
    // read the guest's FS:[0] exception chain via guest memory.
    teb_layout.setTebBaseAddr(cpu.fs_base);

    log.info("wasm: starting x86 interpreter at EIP=0x{X}, ESP=0x{X}, FS_BASE=0x{X}", .{
        cpu.eip,
        cpu.esp,
        cpu.fs_base,
    });

    if (profiler.enabled.load(.acquire)) profiler.start();

    if (use_jit) {
        if (comptime build_options.enable_jit_host) {
            log.info("JIT mode: compiling and executing x86 blocks via host runtime", .{});
            runWithJitHost(&cpu, allocator, jit_max_eip);
        } else {
            log.info("JIT mode: compiling x86 blocks to WASM (compile-only, no host)", .{});
            runner.runWithJit(&cpu, allocator);
        }
    } else {
        x86_execute.run(&cpu);
    }

    profiler.dump();
    log.info("wasm: interpreter halted, EAX=0x{X}", .{cpu.eax});

    // Propagate the guest process exit code to the WASM host.
    // Note: wasmtime clamps exit codes ≥126 to 1; wasmer passes them through.
    std.process.exit(@truncate(cpu.eax));
}

// WASM in-process spawn handler

/// Implements _spawnvp for WASM by running a child PE to its end in the same
/// interpreter. DUMPBIN, LIB and EDITBIN are thin wrappers that exec LINK.EXE.
/// Returns the child's exit code, or -1 when it could not be started.
fn wasmSpawnHandler(cmdname: []const u8, argv_ptr: usize) i32 {
    // Holds everything the child allocates on the host besides its images.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    return spawnChild(arena.allocator(), cmdname, argv_ptr) catch |err| {
        log.err("wasm: spawn handler: cannot run '{s}': {}", .{ cmdname, err });
        return -1;
    };
}

/// The process-wide state that names the running guest. A child gets its own
/// and the parent's is put back once the child has ended.
const guest_state = .{
    &x86_memory.guest_memory,
    &state.main_module,
    &state.main_module_handle,
    &stubs_msvcrt.global_argc,
    &stubs_msvcrt.global_argv,
    &stubs_msvcrt.msvcrt_acmdln,
    &msvcrt_process.command_line_exports,
    &msvcrt_io.iob_guest_addr,
    &msvcrt_io.pioinfo[0],
    &stub_common.child_exit_code,
    &stub_common.child_cpu,
};

const SavedGuestState = blk: {
    var types: [guest_state.len]type = undefined;
    for (&types, guest_state) |*T, ptr| T.* = @TypeOf(ptr.*);
    break :blk @Tuple(&types);
};

/// Drops what the stubs cached about the guest: resolved exports, whose thunks
/// live in that guest's memory, and its command line and argv blocks.
fn resetGuestCaches() void {
    kernel32_process.resetProcCache();
    kernel32_process.resetCommandLine();
    msvcrt_process.resetGuestArgs();
}

fn spawnChild(allocator: std.mem.Allocator, cmdname: []const u8, argv_ptr: usize) !i32 {
    // argv is a null-terminated array of string pointers in the parent's memory.
    var argv: std.ArrayList(?[*:0]u8) = .empty;
    if (argv_ptr >= 0x10000) {
        const guest_argv: [*]const u32 = @ptrFromInt(trace.addr(argv_ptr));
        var i: usize = 0;
        while (guest_argv[i] != 0) : (i += 1) {
            var arg = trace.c_span(guest_argv[i]);
            // DUMPBIN and LIB wrap arguments in quotes for _spawnvp.
            if (arg.len >= 2 and arg[0] == '"' and arg[arg.len - 1] == '"') arg = arg[1 .. arg.len - 1];
            try argv.append(allocator, try allocator.dupeSentinel(u8, arg, 0));
        }
    }

    // CL.EXE passes an empty cmdname when it cannot construct the C1.DLL path,
    // but argv[0] still holds the bare name.
    var posix_buf: [1024]u8 = undefined;
    const posix_len = path_utils.win32ToPosix(cmdname, &posix_buf) catch 0;
    var exe_path: []const u8 = if (posix_len > 0) posix_buf[0..posix_len] else cmdname;
    for (argv.items) |arg| {
        if (exe_path.len == 0) exe_path = std.mem.span(arg.?);
    }
    // A bare name is looked up next to the main program (CL.EXE spawning "c1").
    if (exe_path.len > 0 and std.mem.findAny(u8, exe_path, "/\\") == null) {
        var dir_buf: [1024]u8 = undefined;
        const dir_len = path_utils.win32ToPosix(runtime.main_exe_dir, &dir_buf) catch 0;
        exe_path = try std.mem.concat(allocator, u8, &.{ dir_buf[0..dir_len], exe_path });
    }
    log.info("wasm: spawn handler loading child PE '{s}'", .{exe_path});

    var saved: SavedGuestState = undefined;
    inline for (guest_state, 0..) |ptr, i| saved[i] = ptr.*;
    const saved_thunk = loader.saveThunkState();
    const saved_teb = teb_layout.tebBaseAddr();
    var child_env = Environment.init(allocator);
    var image_buf: ?[]u8 = null;
    defer {
        inline for (guest_state, 0..) |ptr, i| ptr.* = saved[i];
        loader.restoreThunkState(saved_thunk);
        teb_layout.setTebBaseAddr(saved_teb);
        resetGuestCaches();
        if (image_buf) |buf| std.heap.page_allocator.rawFree(buf, .@"1", @returnAddress());
        child_env.deinit();
    }
    resetGuestCaches();
    // Registration reads this as the address of the table to copy, and the
    // parent's table is not in the child's memory.
    msvcrt_io.iob_guest_addr = 0;

    try runner.registerAllStubs(&child_env, @intFromPtr(&not_implemented));
    const host_dirs = try runner.getHostPathDirs(allocator);
    try runner.setupSearchPaths(&child_env, allocator, exe_path, host_dirs.items);
    const exe_name = std.fs.path.basename(exe_path);
    const child_module = try child_env.registry.loadModule(exe_name);
    const optional_header = &child_module.parser.getNtHeaders().OptionalHeader;
    if (optional_header.AddressOfEntryPoint == 0) return error.NoEntryPoint;
    state.main_module = child_module;
    state.main_module_handle = optional_header.ImageBase;

    const image = try runner.GuestImage.prepare(allocator, child_module, &child_env);
    image_buf = image.combined_buf;
    try runner.resolveAllImports(&child_env, allocator);
    image.finalizeImage(child_module);

    stubs_msvcrt.global_argc = @intCast(argv.items.len);
    try argv.append(allocator, null);
    stubs_msvcrt.global_argv = argv.items.ptr;
    var cmdline: [4096]u8 = undefined;
    _ = kernel32_process.writeCommandLine(&cmdline, argv.items);
    stubs_msvcrt.msvcrt_acmdln = @intFromPtr(&cmdline);

    var cpu = image.initCpu(child_module, try teb.initTEB());
    x86_memory.guest_memory = &cpu.memory;
    teb_layout.setTebBaseAddr(cpu.fs_base);
    msvcrt_process.publishCommandLine();
    log.info("wasm: child PE '{s}' at EIP=0x{X}, ESP=0x{X}", .{ exe_name, cpu.eip, cpu.esp });

    // ExitProcess and exit() store the code here and halt this CPU.
    var exit_code: i32 = 0;
    stub_common.child_exit_code = &exit_code;
    stub_common.child_cpu = &cpu;
    x86_execute.run(&cpu);

    log.info("wasm: child PE '{s}' exited with code {d}", .{ exe_name, exit_code });
    return exit_code;
}

// JIT-integrated execution loop

const jit_compiler = @import("jit/compiler.zig");
const jit_host_mod = @import("jit/host.zig");

const build_options = @import("build_options");

var global_block_index_ptr: ?*jit_compiler.BlockIndex = null;
var global_refused_index_ptr: ?*jit_compiler.BlockIndex = null;

fn flushJitCache() callconv(.c) void {
    // The host's fixed block table only frees ids on reset, so flushing the
    // guest index alone would leave it full and every later compile rejected.
    @import("jit/host_wasm.zig").resetAll();
    if (global_block_index_ptr) |index| {
        index.invalidateAll();
    }
    // A full host table refuses blocks that fit again after the reset.
    if (global_refused_index_ptr) |index| {
        index.invalidateAll();
    }
}

/// JIT-integrated execution loop with host execution support.
/// When enable_jit_host is true (build option), compiled WASM blocks are
/// sent to the host runtime (browser/zine-host) for actual execution.
/// CPU state is transferred via JitCpuState in shared linear memory.
fn runWithJitHost(cpu: *x86_cpu.Cpu, allocator: std.mem.Allocator, jit_max_eip: u32) void {
    const host_wasm = @import("jit/host_wasm.zig");

    // Allocate the JitCpuState in the arena — its WASM linear memory
    // address is used by the generated code for state transfer.
    var jit_state = jit_host_mod.JitCpuState{};
    const state_addr: u32 = @intFromPtr(&jit_state);

    // mem_base = wasm_linear_addr_of_buffer - guest_va_base
    // This allows JIT'd code to translate guest VAs to WASM linear memory offsets.
    jit_state.mem_base = @as(i32, @bitCast(@as(u32, @intFromPtr(cpu.memory.base.ptr)) -% cpu.memory.base_addr));

    var jit = jit_compiler.JitCompiler.init(allocator, state_addr);
    defer jit.deinit();
    jit.body.memory = &cpu.memory;

    // Cache: guest_eip → host block id, validated against the x86 bytes the
    // block was compiled from. Fixed 4096-entry direct-mapped table to bound
    // memory; a hit requires the guest bytes to be unchanged.
    var block_index = jit_compiler.BlockIndex.init(allocator) catch {
        log.err("JIT: block index allocation failed, running interpreted", .{});
        x86_execute.run(cpu);
        return;
    };
    defer block_index.deinit();
    // Code windows the compiler or host refused, so a hot loop holding an
    // unsupported opcode is not recompiled on every pass. Kept apart from
    // block_index so a refusal never evicts a compiled block.
    var refused_index = jit_compiler.BlockIndex.init(allocator) catch {
        log.err("JIT: refused-block index allocation failed, running interpreted", .{});
        x86_execute.run(cpu);
        return;
    };
    defer refused_index.deinit();
    // Per-block execution counters (hot-block detection): how many times each
    // cached block ran. Mirrors the ring buffer layout.
    var block_counts = @as([jit_compiler.BLOCK_CACHE_SLOTS]u32, @splat(0));

    // Register SMC invalidation hook globally
    global_block_index_ptr = &block_index;
    global_refused_index_ptr = &refused_index;
    stub_common.smc_invalidate_cache = flushJitCache;
    defer {
        global_block_index_ptr = null;
        global_refused_index_ptr = null;
        stub_common.smc_invalidate_cache = null;
    }

    var blocks_compiled: u32 = 0;
    var blocks_executed: u32 = 0;
    var decode_cache: x86_execute.DecodeCache = undefined;
    decode_cache.reset();
    // Linear continuation: the EIP the interpreter would land on after a
    // straight-line instruction (start + length). A branch/call/ret changes
    // EIP to something else, marking that target as a basic-block entry.
    var expected_next_eip: u32 = 0;

    while (!cpu.halted) {
        const eip = cpu.eip;

        // Only attempt JIT at basic block entries (discontinuous EIP changes)
        if (eip != expected_next_eip and eip < jit_max_eip) {
            const cache_idx = jit_compiler.blockCacheIndex(eip);
            var block_id: ?jit_host_mod.BlockId = null;
            if (cpu.memory.readSlice(eip, @intCast(jit_compiler.MAX_JIT_BLOCK_BYTES))) |code| {
                // A hit means these exact bytes are what produced the block.
                // Guest code patched in place, or a region remapped at the
                // same address, misses and recompiles below.
                if (block_index.lookup(eip, code)) |cached| {
                    block_id = cached;
                } else if (refused_index.lookup(eip, code) == null) {
                    if (jit.compile(eip, code)) |wasm_bin| {
                        defer allocator.free(wasm_bin);
                        const block_len = jit.block_len;
                        // The window may cut an instruction starting this close
                        // to its end short, so such a block is not run. Nor is an
                        // empty one, which control flow such as an API thunk starts.
                        if (block_len > 0 and block_len <= code.len - x86_decoder.max_insn_len) {
                            // Send to host for compilation
                            if (host_wasm.compile(wasm_bin)) |new_block_id| {
                                block_index.store(eip, code[0..block_len], new_block_id);
                                blocks_compiled += 1;
                                if (blocks_compiled <= 10) {
                                    log.info("JIT: compiled+loaded block at EIP=0x{X} ({d} x86 bytes -> {d} WASM bytes)", .{
                                        eip, block_len, wasm_bin.len,
                                    });
                                } else if (blocks_compiled == 11) {
                                    log.info("JIT: (suppressing further compilation logs)", .{});
                                }
                                block_id = new_block_id;
                            }
                        }
                    } else |_| {}
                    if (block_id == null) refused_index.store(eip, code, 0);
                }
            }

            if (block_id) |bid| {
                // Transfer CPU state to the shared struct
                const shared = .{ "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi", "eip", "fs_base" };
                inline for (shared) |field| @field(jit_state, field) = @field(cpu, field);
                jit_state.eflags = cpu.flags.toEflags();
                jit_state.status = jit_host_mod.JitCpuState.STATUS_CONTINUE;

                // Execute the compiled block via the host
                host_wasm.call(bid);

                // Read state back
                inline for (shared) |field| @field(cpu, field) = @field(jit_state, field);
                cpu.flags.fromEflags(jit_state.eflags);

                blocks_executed += 1;
                block_counts[cache_idx] +|= 1;
                // Live hot-block detection: log when a block crosses each
                // order-of-magnitude execution milestone. The end-of-run
                // report never fires for apps that call exit() (proc_exit
                // unwinds WASM before runWithJitHost returns), so emit hot
                // blocks as they warm up.
                const c = block_counts[cache_idx];
                if (c == 10 or c == 100 or c == 1000 or c == 10000) {
                    log.info("JIT: hot block EIP=0x{X} reached {d} executions", .{ eip, c });
                }
                // The interpreter handles the instruction the block ended at:
                // control flow, whose target is the next block entry, or one
                // the block left early.
                expected_next_eip = cpu.eip;
                continue;
            }
        }

        // Fall back to interpreter for one instruction. A branch then differs
        // from the linear continuation and marks its target as a block entry.
        expected_next_eip = runner.stepLinear(cpu, &decode_cache);
    }

    log.info("JIT: compiled {d} blocks, executed {d} block calls", .{ blocks_compiled, blocks_executed });

    // Hot-block report: find the most-executed cached blocks (top 8).
    // These are the blocks worth pinning/pre-warming for future runs.
    var hot_idx: [8]u32 = @splat(0);
    for (0..jit_compiler.BLOCK_CACHE_SLOTS) |i| {
        const cnt = block_counts[i];
        if (cnt == 0) continue;
        for (0..8) |j| {
            if (cnt > block_counts[hot_idx[j]]) {
                var k: usize = 7;
                while (k > j) : (k -= 1) hot_idx[k] = hot_idx[k - 1];
                hot_idx[j] = @intCast(i);
                break;
            }
        }
    }
    for (hot_idx, 0..) |idx, j| {
        if (block_counts[idx] == 0) break;
        log.info("JIT: hot block #{d}: EIP=0x{X} executed {d} times ({d}% of block calls)", .{
            j + 1,
            block_index.slots[idx].eip,
            block_counts[idx],
            @as(u32, @intCast((@as(u64, block_counts[idx]) * 100) / @max(blocks_executed, 1))),
        });
    }
}
