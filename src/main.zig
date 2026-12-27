//! Main entry point for the Zine PE emulator (Native CLI).
//!
//! This module provides the standard `main()` function for the native Linux
//! build. It parses command-line arguments, loads a Win32 PE executable,
//! initializes the guest environment (memory, stack, TEB), and starts
//! execution.
//!
//! It supports direct native execution (using the host CPU), software
//! interpretation, and JIT compilation.
//!
//! Usage:
//!   zine [options] [--] <target.exe> [args...]

const std = @import("std");
const builtin = @import("builtin");
const teb = @import("win32/teb.zig");
const teb_layout = @import("./teb_layout.zig");
const Module = @import("loader/module.zig").Module;
const pe_resources = @import("pe_resources.zig");
const Environment = @import("loader/env.zig").Environment;
const runner = @import("runner.zig");
const stubs_msvcrt = @import("win32/msvcrt/state.zig");
const state = @import("win32/kernel32/state.zig");
const bat_module = @import("bat.zig");
const BatEnv = bat_module.BatEnv;
const renderer = @import("gui/renderer.zig");
const platform = @import("platform.zig");
const x86_cpu = @import("x86/cpu.zig");
const x86_execute = @import("x86/execute.zig");
const x86_thunks = @import("x86/thunks.zig");
const x86_memory = @import("x86/memory.zig");
const compat_thunks = if (platform.is_x86_64) @import("x86/compat_thunks.zig") else struct {};

const path_utils = @import("path_utils.zig");
const text_utils = @import("text_utils.zig");
const trace = @import("trace.zig");
const config = @import("config.zig");
const sandbox = @import("sandbox.zig");
const log = @import("log.zig");
const profiler = @import("profiler.zig");
const version = @import("version.zig");
const clispec = @import("clispec.zig");
const build_options = @import("build_options");
const pe = @import("pe.zig");
const runtime = @import("runtime.zig");

const compat_stack_size = 16 * 1024 * 1024;

fn runInterpreter(cpu: *x86_cpu.Cpu, allocator: std.mem.Allocator, use_jit: bool) void {
    if (use_jit) {
        const host = if (platform.uses_guest_memory) "guest-memory host" else "native x86";
        log.warn("JIT on " ++ host ++ ": blocks will be compiled to WASM for validation but NOT executed", .{});
        runner.runWithJit(cpu, allocator);
    } else {
        x86_execute.run(cpu);
    }
}

fn exitWithEax(cpu: *const x86_cpu.Cpu) noreturn {
    profiler.dump();
    trace.print("*** Interpreter halted, EAX=0x{X} ***\n", .{cpu.eax});
    std.process.exit(@truncate(cpu.eax));
}

/// Maps the guest stack and returns its top address. The TEB bounds are set to
/// match: C1.DLL checks the StackBase - StackLimit span, and one above ~1MB
/// makes it panic with C1063 during deep recursion.
fn mapGuestStack(thread_env: *teb_layout.TEB, size: usize) !usize {
    const stack = try platform.mmap(@ptrFromInt(0x05000000), size, true, -1, 0, false, true);
    const base = @intFromPtr(stack.ptr);
    thread_env.NtTib.StackBase = @intCast(base + size);
    thread_env.NtTib.StackLimit = @intCast(base);
    return base + size;
}

/// Sets the directory the guest resolves relative paths against, cut on a
/// character boundary to the buffer.
fn setGuestCwd(win_path: []const u8) void {
    const dir = text_utils.truncateUtf8(win_path, path_utils.current_directory.len - 1);
    @memcpy(path_utils.current_directory[0..dir.len], dir);
    path_utils.current_directory[dir.len] = 0;
    path_utils.current_directory_len = dir.len;
}

/// A copy of `path` as a Win32 path (drive_c/... -> C:\..., /abs -> Z:\...).
fn win32Argument(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    var buf: [1024]u8 = undefined;
    return allocator.dupeSentinel(u8, buf[0..try path_utils.posixToWin32(path, &buf)], 0);
}

/// The entry point for the native Zine executable.
/// It handles CLI argument parsing, environment setup, and starts the emulation.
pub fn main(init: std.process.Init) !void {
    runtime.init(init.io, init.gpa, init.minimal.environ);
    // schema, update and -o must work with no config and no guest. This exits on
    // the two commands.
    clispec.prepare(init);

    // Warm up the vDSO time path before we rewrite FS segment (TEB).
    // Without this the first clock_gettime after setupFS() faults.
    _ = platform.timestamp();
    log.initFromEnv(init.environ_map) catch {
        std.debug.print("{s}", .{log.levelErrorMessage()});
        clispec.usageExit();
    };
    config.initFromEnv(init.environ_map) catch |err| {
        std.debug.print("{s}", .{config.initErrorMessage(err)});
        clispec.usageExit();
    };
    // CreateProcess of a parent guest asks for this with CREATE_SUSPENDED.
    if (init.environ_map.contains("ZINE_SUSPENDED")) try std.posix.raise(.STOP);
    if (config.clock.start_ns) |start_ns| {
        runtime.installConfiguredClock(start_ns, config.clock.step_ns);
        // WARN, not INFO: the seed a replay restarts from must reach stderr at
        // a quiet log level too.
        log.warn("virtual clock: first read {d} ns, {d} ns per read", .{ start_ns, config.clock.step_ns });
    }
    if (config.guest_seed) |seed| {
        runtime.installGuestSeed(seed);
        log.warn("guest seed: {d} (0x{x})", .{ seed, seed });
    }
    if (!config.web_server.isLoopback()) {
        log.warn("Web UI is bound to {s}, reachable from other hosts", .{config.web_server.host()});
    }

    // Windows processes rarely free all memory before ExitProcess or exit(), so the GPA would
    // report thousands of leaks at termination.
    const allocator = init.arena.allocator();
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();

    _ = args.next();

    var target_exe_opt: ?[]const u8 = null;
    var argv0_opt: ?[]const u8 = null;
    var app_args: std.ArrayList(?[*:0]u8) = .empty;
    var use_interpreter = platform.uses_guest_memory;
    var use_jit = false;
    var no_gui = false;
    var use_sandbox = config.sandbox_enabled;
    var sandbox_net = false;
    var sandbox_extra_rules: std.ArrayList(sandbox.PathRule) = .empty;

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

    var end_of_options = false;
    while (args.next()) |arg| {
        if (!end_of_options and arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--")) {
                end_of_options = true;
            } else if (clispec.isOption(arg, "-o", "--output")) {
                clispec.setMode(args.next());
            } else if (std.mem.cutPrefix(u8, arg, "--output=")) |value| {
                clispec.setMode(value);
            } else if (clispec.isOption(arg, "-t", "--trace") or std.mem.eql(u8, arg, "--trace-insn")) {
                trace.enable_tracing = true;
                trace.enable_instructions = true;
            } else if (std.mem.eql(u8, arg, "--trace-api")) {
                trace.enable_tracing = true;
            } else if (clispec.isOption(arg, "-i", "--interpret")) {
                use_interpreter = true;
            } else if (std.mem.eql(u8, arg, "--jit")) {
                use_jit = true;
            } else if (std.mem.eql(u8, arg, "--profile")) {
                profiler.enabled.store(true, .release);
            } else if (clispec.isOption(arg, "-q", "--quiet")) {
                // A flag wins over ZINE_LOG_LEVEL, so this overrides whatever the
                // environment selected at startup.
                log.setMinLevel(.warn);
            } else if (std.mem.eql(u8, arg, "--fltk")) {
                if (!build_options.use_fltk) clispec.usageError("--fltk is not available in this build.\nRebuild with: zig build -Dfltk");
                renderer.active_backend = .fltk;
            } else if (std.mem.eql(u8, arg, "--no-gui")) {
                no_gui = true;
            } else if (std.mem.eql(u8, arg, "--sandbox")) {
                use_sandbox = true;
            } else if (std.mem.eql(u8, arg, "--sandbox-net")) {
                sandbox_net = true;
            } else if (std.mem.eql(u8, arg, "--sandbox-ro") or std.mem.startsWith(u8, arg, "--sandbox-ro=")) {
                const value = std.mem.cutPrefix(u8, arg, "--sandbox-ro=") orelse args.next() orelse
                    clispec.usageError("--sandbox-ro requires a path.");
                if (value.len == 0) clispec.usageError("--sandbox-ro requires a non-empty path.");
                try sandbox_extra_rules.append(allocator, .{ .path = value, .access = .read_only, .required = true });
            } else if (std.mem.eql(u8, arg, "--sandbox-rw") or std.mem.startsWith(u8, arg, "--sandbox-rw=")) {
                const value = std.mem.cutPrefix(u8, arg, "--sandbox-rw=") orelse args.next() orelse
                    clispec.usageError("--sandbox-rw requires a path.");
                if (value.len == 0) clispec.usageError("--sandbox-rw requires a non-empty path.");
                try sandbox_extra_rules.append(allocator, .{ .path = value, .access = .read_write, .required = true });
            } else if (clispec.isOption(arg, "-h", "--help")) {
                runtime.writeCliOut(
                    \\Usage: zine [options] [--] <target.exe> [args...]
                    \\
                    \\Run a Win32 PE executable on Linux or macOS.
                    \\
                    \\Options:
                    \\  -i, --interpret     Use x86 software interpreter (default on aarch64)
                    \\      --jit           Use JIT compiler (x86-to-WASM translation)
                    \\      --argv0 <name>  Override argv[0] passed to the target; also
                    \\                      accepted as --argv0=<name>
                    \\  -t, --trace         Enable all tracing (API + instructions)
                    \\      --trace-api     Enable API tracing only
                    \\      --trace-insn    Same as --trace: instruction lines need API tracing on
                    \\      --profile       Enable profiling (hot code, opcodes, stubs)
                    \\  -q, --quiet         Only report warnings and errors on stderr
                    \\
                    \\      --fltk          Use native FLTK GUI instead of web UI
                    \\      --no-gui        Disable GUI (no web server), even for GUI apps
                    \\
                    \\      --sandbox       Confine process with Linux Landlock or macOS Seatbelt
                    \\                      (drive_c/ rw, target dir ro, network blocked)
                    \\      --sandbox-ro <path>
                    \\                      Allow read-only access to <path> in sandbox (repeatable)
                    \\      --sandbox-rw <path>
                    \\                      Allow read-write access to <path> in sandbox (repeatable)
                    \\      --sandbox-net   Allow guest networking inside the sandbox
                    \\
                    \\  -h, --help          Show this help message
                    \\  -v, --version       Show version information
                    \\  -o, --output FMT    auto, text, or json. auto stays text on a pipe
                    \\  --                  Stop processing options; zine -- schema runs a file named schema
                    \\
                    \\Commands:
                    \\  schema              Print the CLI Spec document and exit
                    \\  update, upgrade     Install the latest release over this executable;
                    \\                      --check only reports it (see zine update --help)
                    \\
                    \\Environment:
                    \\  ZINE_TRACE          Set to any value to enable API tracing
                    \\  ZINE_TRACE_INSN     Set to any value to enable API and instruction tracing
                    \\  ZINE_PROFILE        Set to any value to enable profiling
                    \\  ZINE_LOG_LEVEL      fatal, error, err, warn, info, trace (default: trace)
                    \\  ZINE_WEB_HOST       Web UI bind address, IP literal (default: 127.0.0.1)
                    \\  ZINE_WEB_PORT       Web UI port, 1-65535 (default: 1995)
                    \\  ZINE_SANDBOX        Set to any value to enable --sandbox
                    \\  ZINE_CWD            Absolute POSIX path used as the guest working
                    \\                      directory (default: the current directory)
                    \\  ZINE_VIRTUAL_CLOCK_NS
                    \\                      Guest clock start in ns since the Unix
                    \\                      epoch; unset uses the host clock
                    \\  ZINE_CLOCK_STEP_NS  Guest clock advance per read, ns
                    \\                      (default: 1000000; needs ZINE_VIRTUAL_CLOCK_NS)
                    \\  ZINE_SEED           Seed every guest-visible random draw (UuidCreate,
                    \\                      CryptGenRandom, rand) from one stream; unset
                    \\                      keeps host secure randomness
                    \\  NO_COLOR            Disable ANSI colors in stderr diagnostics
                    \\                      (see https://no-color.org)
                    \\
                    \\Examples:
                    \\  zine myapp.exe
                    \\  zine --trace myapp.exe input.txt
                    \\  zine --argv0 editor notepad.exe file.txt
                    \\  zine -- -weird-name.exe
                    \\  zine schema
                    \\  zine -- schema
                    \\  zine update --check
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
            } else if (clispec.isOption(arg, "-v", "--version")) {
                if (clispec.mode == .json) {
                    runtime.writeCliOut("{\"version\":\"" ++ version.string ++ "\"}\n");
                } else {
                    runtime.writeCliOut("zine " ++ version.string ++ " (optimize=" ++ @tagName(builtin.mode) ++ ")\n");
                }
                std.process.exit(0);
            } else if (std.mem.eql(u8, arg, "--argv0") or std.mem.startsWith(u8, arg, "--argv0=")) {
                const value = std.mem.cutPrefix(u8, arg, "--argv0=") orelse args.next() orelse
                    clispec.usageError("--argv0 requires a value.");
                if (value.len == 0) clispec.usageError("--argv0 requires a non-empty value.");
                argv0_opt = value;
            } else {
                // `arg` is argv text; sanitize before it reaches the terminal.
                log.printSanitized("Error: unknown option '{s}'.\nTry 'zine --help' for more information.\n", .{arg});
                clispec.usageExit();
            }
            continue;
        }

        if (target_exe_opt == null) {
            target_exe_opt = arg;
            end_of_options = true; // Stop parsing emulator flags once target is found

            // Push argv0 if provided, otherwise the target_exe
            var first_arg = argv0_opt orelse arg;

            // Strip ALL surrounding quotes from first_arg
            while (first_arg.len >= 2 and first_arg[0] == '"' and first_arg[first_arg.len - 1] == '"') {
                first_arg = first_arg[1 .. first_arg.len - 1];
            }

            first_arg = std.mem.trim(u8, first_arg, " \t\r\n\"");

            try app_args.append(allocator, try win32Argument(allocator, first_arg));
        } else {
            // Convert args that reference our virtual filesystem to Win32 format.
            // Only convert if the arg starts with "drive_c/" → C:\...
            // Other args (flags like /nologo, relative names, numbers) are passed as-is.
            try app_args.append(allocator, if (path_utils.isInsideDriveC(arg)) try win32Argument(allocator, arg) else try allocator.dupeSentinel(u8, arg, 0));
        }
    }

    if (no_gui and renderer.active_backend == .fltk) clispec.usageError("--fltk and --no-gui are mutually exclusive.");
    if (!use_sandbox and (sandbox_net or sandbox_extra_rules.items.len > 0)) {
        clispec.usageError("--sandbox-ro, --sandbox-rw, and --sandbox-net require --sandbox or ZINE_SANDBOX.");
    }
    if (use_interpreter and use_jit) {
        log.warn("--interpret is ignored when --jit is specified", .{});
    }

    var target_exe = target_exe_opt orelse clispec.usageError("missing required argument <target.exe>.");
    platform.installSegfaultHandler();
    platform.mapNullPage();
    platform.raiseStackLimit();

    var final_envp: ?[*]?[*:0]u8 = null;
    var bat_env_opt: ?BatEnv = null;

    if (bat_module.isBatchFile(target_exe)) {
        bat_env_opt = try BatEnv.init(allocator);
        var bat_env = &bat_env_opt.?;

        var bat_args: std.ArrayList([]const u8) = .empty;
        for (app_args.items) |arg| {
            if (arg) |a| try bat_args.append(allocator, std.mem.span(a));
        }

        const bat_command = bat_env.parseFile(target_exe, bat_args.items) catch |err| {
            var err_buf: [512]u8 = undefined;
            const msg = std.mem.print(&err_buf, "Error: cannot open batch file '{s}' ({s}).\n", .{ target_exe, @errorName(err) }) catch "Error: cannot open batch file.\n";
            std.debug.print("{s}", .{msg});
            clispec.failureExit();
        };
        if (bat_command) |parsed_args| {
            target_exe = parsed_args[0];
            app_args.clearRetainingCapacity();
            for (parsed_args) |arg| {
                const win_arg = try allocator.dupeSentinel(u8, arg, 0);
                try app_args.append(allocator, win_arg);
            }
            final_envp = try bat_env.buildEnvp();
        } else {
            log.printSanitized("Error: '{s}' defines no command to run.\n", .{target_exe});
            clispec.failureExit();
        }
    }

    var environment = Environment.init(allocator);
    defer environment.deinit();

    // On x86_64, initialize the compat thunk pool for 32-bit PE execution
    if (comptime platform.is_x86_64) {
        try compat_thunks.init();
    }

    try runner.registerAllStubs(&environment, @intFromPtr(&x86_thunks.not_implemented_stub));

    // Search paths: CWD + the target's directory + BAT PATH or host PATH
    var extra_paths: std.ArrayList([]const u8) = .empty;
    defer runner.freeHostPathDirs(allocator, &extra_paths);
    if (bat_env_opt) |*be| {
        if (be.env.get("PATH") orelse be.env.get("Path")) |bat_path| {
            trace.print("ZINE BAT PATH: {s}\n", .{bat_path});
            // A guest PATH is `;`-separated Win32 paths: tokenizing on
            // `;:` shreds every drive letter (`C:\x` searched as `C` and
            // `\x`), so split through the shared splitter and translate
            // each entry to a host path like every other guest path.
            // BAT PATH is guest-controlled file content, so also run each
            // translated entry through `toHostPath`: its `drive_c/`
            // anchoring normalizes `.`/`..` inside the drive instead of
            // searching host directories verbatim for a DLL to load. An
            // entry `toHostPath` cannot fit is kept as translated, as in
            // `getHostPathDirs`.
            var bat_dirs = try runner.getWin32PathDirs(allocator, bat_path);
            defer runner.freeHostPathDirs(allocator, &bat_dirs);
            try extra_paths.ensureUnusedCapacity(allocator, bat_dirs.items.len);
            for (bat_dirs.items) |d| {
                var host_buf: [1024]u8 = undefined;
                const host_len = path_utils.toHostPath(d, &host_buf);
                extra_paths.appendAssumeCapacity(try allocator.dupe(u8, if (host_len > 0) host_buf[0..host_len] else d));
            }
        }
    } else {
        extra_paths = try runner.getHostPathDirs(allocator);
    }
    try runner.setupSearchPaths(&environment, allocator, target_exe, extra_paths.items);

    const exe_name = std.fs.path.basename(target_exe);
    const main_module = environment.registry.loadModule(exe_name) catch |err| {
        runner.failTargetLoad(target_exe, err);
    };
    // Per-application registry overrides (app:<MODULE>: sections).
    @import("win32/advapi32/registry_config.zig").setAppModule(exe_name);
    state.main_module_handle = @intFromPtr(main_module.mapped_memory.ptr);
    state.main_module = main_module;

    // Set app code bounds from the PE's .text section for SIGSEGV recovery
    for (main_module.parser.sections) |sec| {
        if (sec.Characteristics & pe.IMAGE_SCN_CNT_CODE != 0) {
            runtime.app_code_start = @intFromPtr(main_module.mapped_memory.ptr) + sec.VirtualAddress;
            runtime.app_code_end = runtime.app_code_start + sec.Misc.VirtualSize;
            break;
        }
    }

    // Store the exe's directory as a Windows-style path for GetModuleFileNameA
    {
        const fixed_exe = try allocator.dupe(u8, target_exe);
        defer allocator.free(fixed_exe);
        std.mem.replaceScalar(u8, fixed_exe, '\\', '/');
        if (std.fs.path.dirname(fixed_exe)) |dir| {
            // Convert the exe directory to Win32 path
            var win_dir_buf: [1024]u8 = undefined;
            const win_dir_len = try path_utils.posixToWin32(dir, &win_dir_buf);
            var dir_len = text_utils.truncateUtf8(win_dir_buf[0..win_dir_len], runtime.main_exe_dir_capacity - 2).len;
            // Ensure trailing backslash
            if (dir_len > 0 and win_dir_buf[dir_len - 1] != '\\') {
                win_dir_buf[dir_len] = '\\';
                dir_len += 1;
            }
            runtime.setMainExeDir(win_dir_buf[0..dir_len]);
        }
    }

    // Set virtual CWD to ZINE_CWD, which a guest's CreateProcess names the
    // child's directory with, or the actual host process CWD (not exe dir).
    // This ensures relative file opens (e.g. "hello.c") resolve against where
    // the user invoked zine
    if (std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator)) |real_cwd| {
        var cwd_win_buf: [1024]u8 = undefined;
        const cwd = if (config.guest.cwd()) |guest_cwd| path_utils.preferDriveC(guest_cwd, real_cwd) else real_cwd;
        const cwd_win_len = try path_utils.posixToWin32(cwd, &cwd_win_buf);
        setGuestCwd(cwd_win_buf[0..cwd_win_len]);
    } else |err| {
        // Fallback: use exe dir if we can't get the real cwd. The guest
        // resolves relative paths against this, so log which one it got.
        log.warn("Cannot resolve the current directory ({}), relative paths resolve against the target's directory", .{err});
        setGuestCwd(runtime.main_exe_dir);
    }

    const subsystem = main_module.parser.getNtHeaders().OptionalHeader.Subsystem;
    const is_gui = (subsystem == pe.IMAGE_SUBSYSTEM_WINDOWS_GUI);
    if (is_gui) {
        if (trace.enable_tracing) trace.print("Detected GUI application (subsystem={d})\n", .{subsystem});
        // GUI subsystem defaults to the web backend; --fltk already selected
        // above wins, --no-gui below overrides.
        if (renderer.active_backend == .none) renderer.active_backend = .web_ui;
    } else {
        if (trace.enable_tracing) trace.print("Detected console application (subsystem={d})\n", .{subsystem});
        renderer.active_backend = .none;
    }

    // --no-gui overrides the subsystem check
    if (no_gui) {
        renderer.active_backend = .none;
    }

    // Apply OS sandbox (Linux Landlock / macOS Seatbelt) before renderer.init
    // spawns any background threads so the kernel confines every thread and
    // child process created from this point on.
    var sandbox_label_buf: [32]u8 = undefined;
    var sandbox_label: []const u8 = "off";
    if (use_sandbox) {
        var rules: std.ArrayList(sandbox.PathRule) = .empty;
        // Virtual C: drive is read-write when present.
        try rules.append(allocator, .{ .path = "drive_c", .access = .read_write, .required = false });
        // Target executable's directory is read-only so sibling DLLs and data load.
        const target_dir = std.fs.path.dirname(target_exe) orelse ".";
        try rules.append(allocator, .{ .path = target_dir, .access = .read_only, .required = true });
        try rules.appendSlice(allocator, sandbox_extra_rules.items);

        var self_exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_exe: ?[]const u8 = if (std.process.executablePath(io, &self_exe_buf)) |n| self_exe_buf[0..n] else |_| null;

        const applied = sandbox.apply(allocator, .{
            .rules = rules.items,
            .allow_network = sandbox_net,
            .allow_tcp_bind_port = if (renderer.active_backend == .web_ui) config.web_server.port else 0,
            .allow_abstract_unix = renderer.active_backend == .fltk,
            .self_exe = self_exe,
        }) catch |err| {
            log.fatal("sandbox failed: {s}", .{sandbox.errorMessage(err)});
            clispec.failureExit();
        };
        sandbox_label = applied.formatLabel(&sandbox_label_buf);
    }

    // Initialize Web GUI early so allocator is ready before we extract resources like menus.
    if (renderer.active_backend != .none) {
        try renderer.init(allocator);
    }

    // Extract dynamic menu (GUI apps only)
    if (is_gui) {
        if (main_module.getFirstResource(pe_resources.RT_MENU)) |menu_data| {
            const menu_parser = @import("loader/menu_parser.zig");
            if (menu_parser.parseMenuResource(allocator, menu_data)) |json_str| {
                renderer.setMenu(json_str);
            } else |err| {
                log.warn("Failed to parse RT_MENU resource: {}", .{err});
            }
        }
    }

    const guest_image = if (comptime platform.uses_guest_memory)
        try runner.GuestImage.prepare(allocator, main_module, &environment)
    else
        .{};

    try runner.resolveAllImports(&environment, allocator);

    if (comptime platform.uses_guest_memory) {
        guest_image.finalizeImage(main_module);
    }

    try app_args.append(allocator, null);

    stubs_msvcrt.global_argc = @intCast(app_args.items.len - 1);
    stubs_msvcrt.global_argv = app_args.items.ptr;

    // Build _acmdln string from argv for MSVCRT data export
    const cmdline_buf = try allocator.alloc(u8, 4096);
    errdefer allocator.free(cmdline_buf);
    _ = @import("win32/kernel32/process.zig").writeCommandLine(cmdline_buf, app_args.items);
    stubs_msvcrt.msvcrt_acmdln = @intFromPtr(cmdline_buf.ptr);
    @import("win32/msvcrt/process.zig").publishCommandLine();

    // Dump arguments
    if (trace.enable_tracing) {
        trace.print("ZINE ARGS:\n", .{});
        for (app_args.items) |arg_opt| {
            if (arg_opt) |arg| {
                const span = std.mem.span(arg);
                trace.print("  {s}\n", .{span});

                if (span.len > 1 and span[0] == '@') {
                    // Spawned children receive guest argv verbatim, so this
                    // name is guest-chosen here too: anchor it in drive_c/
                    // via toHostPath instead of opening it against the host
                    // working directory.
                    var rsp_host_buf: [1024]u8 = undefined;
                    const rsp_host_len = path_utils.toHostPath(span[1..], &rsp_host_buf);
                    if (std.Io.Dir.cwd().openFile(io, rsp_host_buf[0..rsp_host_len], .{})) |f| {
                        defer f.close(io);
                        var buf: [4096]u8 = undefined;
                        const rb = f.readPositionalAll(io, &buf, 0) catch |read_err| blk: {
                            log.warn("Cannot read response file '{s}': {}", .{ span[1..], read_err });
                            break :blk @as(usize, 0);
                        };
                        trace.responseFile(span[1..], rb);
                    } else |open_err| {
                        log.warn("Cannot open response file '{s}': {}", .{ span[1..], open_err });
                    }
                }
            }
        }
    }

    var web_url_buf: [config.max_url_len]u8 = undefined;
    const web_url = config.web_server.url(&web_url_buf);
    // The settings the run resolved, on one line: an operator reads the active
    // configuration here. The guest working directory is reported for every
    // build, which only the WASI build reads.
    log.info("zine {s} | exe={s} | mode={s} | optimize={s} | gui={s} | web={s} | trace={s} | profile={s} | log={s} | cwd={s} | sandbox={s}", .{
        version.string,
        exe_name,
        // Native --jit only validates compilation (runWithJit steps the
        // interpreter); name it so, or a timing reads as JIT execution.
        if (use_jit) "jit-validate" else if (use_interpreter) "interpret" else if (platform.is_x86_64) "compat64" else "native",
        @tagName(builtin.mode),
        @tagName(renderer.active_backend),
        if (renderer.active_backend == .none) "off" else web_url,
        if (trace.enable_tracing and trace.enable_instructions) "all" else if (trace.enable_tracing) "api" else if (trace.enable_instructions) "insn" else "off",
        if (profiler.enabled.load(.acquire)) "on" else "off",
        @tagName(log.getMinLevel()),
        config.guest.cwd() orelse ".",
        sandbox_label,
    });

    if (final_envp) |bat_envp| {
        stubs_msvcrt.global_envp = @ptrCast(bat_envp);
    } else {
        const env_map = init.environ_map;
        const c_envp = try allocator.alloc(?[*:0]u8, env_map.count() + 1);
        errdefer allocator.free(c_envp);
        var it = env_map.iterator();
        var i: usize = 0;
        while (it.next()) |entry| {
            c_envp[i] = (try allocator.printSentinel("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0)).ptr;
            i += 1;
        }
        c_envp[i] = null;
        stubs_msvcrt.global_envp = @ptrCast(c_envp.ptr);
    }

    // Sort environment block (Windows expects sorted env vars)
    var envp_len: usize = 0;
    while (stubs_msvcrt.global_envp[envp_len]) |_| : (envp_len += 1) {}
    const lessThanEnv = struct {
        fn lessThan(context: void, lhs: ?[*:0]const u8, rhs: ?[*:0]const u8) bool {
            _ = context;
            const l = std.mem.span(lhs.?);
            const r = std.mem.span(rhs.?);
            return std.ascii.orderIgnoreCase(l, r) == .lt;
        }
    }.lessThan;
    const envp = @as([*]?[*:0]const u8, @ptrCast(@constCast(stubs_msvcrt.global_envp)))[0..envp_len];
    std.mem.sort(?[*:0]const u8, envp, {}, lessThanEnv);

    stubs_msvcrt.global_env_initialized = true;

    // Initialize TEB/PEB
    const thread_env = try teb.initTEB();
    teb_layout.setTebBaseAddr(x86_memory.hostToGuest(@intFromPtr(thread_env)));

    // On x86_64, set very wide stack bounds to cover all MAP_32BIT allocations.
    // Multiple stacks are used (callCompat32 shared stack, enterCompatMode guest
    // stack, etc.) and the CRT's _chkstk compares ESP against StackLimit.
    // Setting wide bounds prevents C1063 false positives.
    if (comptime platform.is_x86_64) {
        thread_env.NtTib.StackBase = 0x7FFF0000; // near top of 32-bit range
        thread_env.NtTib.StackLimit = 0x00100000; // 1MB above null page
    }

    // Build PEB Environment block (Must be UTF-16 on NT). Operator ZINE_*
    // entries configure the emulator, not the guest, so they stay out of the
    // block guest code reads through the PEB. Host entries are UTF-8: the wide
    // block sizes in UTF-16 code units, not bytes, or a non-ASCII value would
    // overflow and read back as mojibake (U+00C3 U+00A9 for one accented
    // letter).
    var env_total_chars: usize = 1; // Final null
    for (envp) |entry| {
        const span = trace.host_c_span(@intFromPtr(entry));
        if (stubs_msvcrt.guestEnvEntryHidden(span)) continue;
        env_total_chars += text_utils.utf16Len(span) + 1;
    }
    // Allocate wide env block.
    // In interpreter mode, must be in low 32-bit memory since the PEB's
    // Environment field is a 32-bit pointer read by guest x86 code.
    const env_byte_size = env_total_chars * 2;
    const env_block_ptr: [*]u16 = if (use_interpreter) blk: {
        const kernel32_mem = @import("win32/kernel32/mem.zig");
        const ptr = kernel32_mem.raw_alloc(env_byte_size) orelse {
            log.fatal("Failed to allocate environment block", .{});
            clispec.failureExit();
        };
        break :blk @ptrCast(@alignCast(ptr));
    } else blk: {
        const mem = try allocator.alloc(u16, env_total_chars);
        break :blk mem.ptr;
    };
    const env_block = env_block_ptr[0..env_total_chars];
    var env_pos: usize = 0;
    for (envp) |entry| {
        const span = trace.host_c_span(@intFromPtr(entry));
        if (stubs_msvcrt.guestEnvEntryHidden(span)) continue;
        env_pos += text_utils.utf8ToWide(span, env_block[env_pos .. env_pos + text_utils.utf16Len(span)]);
        env_block[env_pos] = 0;
        env_pos += 1;
    }
    env_block[env_pos] = 0;

    const peb = @as(*teb_layout.PEB, @ptrFromInt(x86_memory.guestToHost(thread_env.ProcessEnvironmentBlock)));
    const params = @as(*teb_layout.RTL_USER_PROCESS_PARAMETERS, @ptrFromInt(x86_memory.guestToHost(peb.ProcessParameters)));
    params.Environment = @truncate(x86_memory.hostToGuest(@intFromPtr(env_block.ptr)));

    try teb.setupFS(thread_env);

    if (profiler.enabled.load(.acquire)) profiler.start();

    if (use_interpreter or use_jit) {
        @import("platform/interpreter_handoff.zig").interpret_mode = true;
        // x86 software interpreter path: jump straight to the entry point.
        if (comptime platform.uses_guest_memory) {
            var cpu = guest_image.initCpu(main_module, thread_env);
            x86_memory.guest_memory = &cpu.memory;
            try @import("win32/kernel32/process.zig").attachStaticImports(&environment.registry, main_module);

            trace.print("Interpreter (guest memory): EIP=0x{X} ESP=0x{X} fs_base=0x{X} (image base=0x{X})\n", .{ cpu.eip, cpu.esp, cpu.fs_base, guest_image.preferred_base });

            if (comptime platform.is_macos) {
                if (renderer.active_backend == .fltk) {
                    const GuestRunCtx = struct {
                        cpu: *x86_cpu.Cpu,
                        allocator: std.mem.Allocator,
                        use_jit: bool,
                        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

                        fn run(ctx: *@This()) void {
                            defer ctx.done.store(true, .release);
                            runInterpreter(ctx.cpu, ctx.allocator, ctx.use_jit);
                        }
                    };
                    var ctx = GuestRunCtx{
                        .cpu = &cpu,
                        .allocator = allocator,
                        .use_jit = use_jit,
                    };
                    const guest_thread = try std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, GuestRunCtx.run, .{&ctx});
                    @import("gui/fltk_ui.zig").runMainThreadLoop(&ctx.done);
                    guest_thread.join();
                    exitWithEax(&cpu);
                }
            }

            runInterpreter(&cpu, allocator, use_jit);
            exitWithEax(&cpu);
        }

        const ep = main_module.entry_point orelse {
            log.fatal("No entry point found in '{s}'.", .{exe_name});
            clispec.failureExit();
        };
        const base: u32 = @truncate(main_module.image_base);
        // Honour the header like the WASM path (guestStackReserve, floored
        // 64KB/capped 16MB): a fixed 1MB would overflow for any PE reserving
        // more.
        const stack_size: usize = pe.guestStackReserve(main_module.parser.getNtHeaders().OptionalHeader.SizeOfStackReserve);
        const stack_top = try mapGuestStack(thread_env, stack_size);

        var cpu = x86_cpu.Cpu{};
        cpu.memory = x86_memory.GuestMemory{
            .base = main_module.mapped_memory,
            .base_addr = base,
            .native_linear = true, // allow any virtual address to pass through to host memory
        };
        cpu.eip = @truncate(ep);
        cpu.esp = @intCast(stack_top - 16);
        cpu.ebp = cpu.esp;
        cpu.fs_base = @truncate(teb_layout.tebBaseAddr());

        trace.print("Interpreter: EIP=0x{X} ESP=0x{X} fs_base=0x{X} (image base=0x{X}, stack base=0x{X})\n", .{ cpu.eip, cpu.esp, cpu.fs_base, base, stack_top - stack_size });

        runInterpreter(&cpu, allocator, use_jit);
        exitWithEax(&cpu);
    }

    const compiler_pass: ?usize = switch (main_module.lookupExport(.{ .name = "_InvokeCompilerPass@12" })) {
        .addr => |addr| addr,
        else => null,
    };
    if (trace.enable_tracing) {
        for (envp) |entry| {
            const env_str = trace.host_c_span(@intFromPtr(entry));
            if (std.ascii.startsWithIgnoreCase(env_str, "LIB=")) trace.print("ENV LIB: {s}\n", .{env_str});
        }
        if (compiler_pass) |addr| {
            trace.print("Found _InvokeCompilerPass@12 at 0x{X}\n", .{addr});
        } else {
            trace.print("_InvokeCompilerPass@12 not found in {s}\n", .{exe_name});
        }
    }
    if (compiler_pass) |invoke_addr| {
        trace.print("Executing MSVC Compiler Pass...\n", .{});
        if (comptime platform.is_x86_64) {
            // On x86_64, _InvokeCompilerPass is in a 32-bit PE: must use compat mode
            const guest_esp_top: u32 = @intCast(try mapGuestStack(thread_env, compat_stack_size) - 64);

            // Push arguments for _InvokeCompilerPass@12 (stdcall: 3 params)
            // Stack layout: [exit_stub] [arg1: argc] [arg2: argv] [arg3: envp]
            const stack = @as([*]u32, @ptrFromInt(@as(usize, guest_esp_top)));
            const exit_stub = compat_thunks.makeExitStub();
            // Use guest-accessible argv/envp (from ensureGuestArgs, in low 4GB)
            const msvcrt_proc = @import("win32/msvcrt/process.zig");
            msvcrt_proc.ensureGuestArgs();
            stack[0] = exit_stub; // return address
            stack[1] = @intCast(stubs_msvcrt.global_argc);
            stack[2] = msvcrt_proc.guest_argv_addr;
            stack[3] = msvcrt_proc.guest_envp_addr;
            trace.print("compat: entering _InvokeCompilerPass at 0x{X} ESP=0x{X}\n", .{ invoke_addr, guest_esp_top });
            compat_thunks.enterCompatMode(@truncate(invoke_addr), guest_esp_top);
        } else if (comptime platform.is_x86) {
            const invoke = @as(*const fn (i32, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.winapi) i32, @ptrFromInt(invoke_addr));
            const rc = invoke(stubs_msvcrt.global_argc, stubs_msvcrt.global_argv, @as([*]?[*:0]u8, @ptrCast(@constCast(stubs_msvcrt.global_envp))));
            // Outcome record, as in ExitProcess.
            log.info("guest exited: compiler pass returned ({d})", .{rc});
            profiler.dump();
            std.process.exit(@intCast(rc & 0xFF));
        } else {
            unreachable;
        }
    } else if (main_module.entry_point) |ep| {
        if (comptime platform.is_x86_64) {
            // On x86_64, PE entry point is 32-bit code: use compat mode
            const guest_esp: u32 = @intCast(try mapGuestStack(thread_env, compat_stack_size) - 64);

            // Push exit stub as return address
            const exit_stub = compat_thunks.makeExitStub();
            @as(*u32, @ptrFromInt(@as(usize, guest_esp))).* = exit_stub;
            trace.print("compat: entering PE at 0x{X} ESP=0x{X} exit_stub=0x{X}\n", .{ ep, guest_esp, exit_stub });
            compat_thunks.enterCompatMode(@truncate(ep), guest_esp);
        } else {
            const EntryPointFn = *const fn () callconv(.c) void;
            const entry_point = @as(EntryPointFn, @ptrFromInt(ep));
            entry_point();
            profiler.dump();
            // Outcome record, as in ExitProcess: a plain captured log
            // (no --trace) must still say how the run ended.
            log.info("guest exited: entry point returned", .{});
            trace.print("*** Entry point returned, exiting ***\n", .{});
            std.process.exit(0);
        }
    } else {
        log.fatal("No entry point found in '{s}'.", .{exe_name});
        clispec.failureExit();
    }
}

// JIT-integrated execution loop
