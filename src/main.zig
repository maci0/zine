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
const loader = @import("loader/loader.zig");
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
const log = @import("log.zig");
const profiler = @import("profiler.zig");
const version = @import("version.zig");
const clispec = @import("clispec.zig");
const build_options = @import("build_options");
const pe = @import("pe.zig");
const runtime = @import("runtime.zig");

fn buildCmdLineString(allocator: std.mem.Allocator, app_args_items: []const ?[*:0]u8) !usize {
    var cmdline_buf = try allocator.alloc(u8, 4096);
    @memset(cmdline_buf, 0);
    var pos: usize = 0;
    var first = true;
    for (app_args_items) |arg_opt| {
        if (arg_opt) |arg| {
            const span = std.mem.span(arg);
            // Quote an argument that contains a blank or a quote (or is
            // empty) so the CRT's split of _acmdln/GetCommandLineA returns
            // the same argv the guest was launched with; an argument that
            // arrives already quoted keeps its quotes without doubling.
            const already_quoted = span.len >= 2 and span[0] == '"' and span[span.len - 1] == '"';
            var needs_quotes = span.len == 0;
            for (span) |c| {
                if (c == ' ' or c == '\t' or c == '"') needs_quotes = true;
            }
            const write_arg = if (already_quoted) span[1 .. span.len - 1] else span;
            if (!first and pos < 4095) {
                cmdline_buf[pos] = ' ';
                pos += 1;
            }
            first = false;
            if (needs_quotes and pos < 4095) {
                cmdline_buf[pos] = '"';
                pos += 1;
            }
            var ai: usize = 0;
            while (ai < write_arg.len) {
                const c = write_arg[ai];
                // Escape an embedded quote, matching the GetCommandLineA
                // builder in kernel32/process.zig.
                if (c == '"' and pos < 4095) {
                    cmdline_buf[pos] = '\\';
                    pos += 1;
                }
                // Copy one UTF-8 scalar at a time so truncation never
                // splits a multibyte character.
                var clen: usize = 1;
                if (c >= 0xC0) clen = if (c >= 0xF0) 4 else if (c >= 0xE0) 3 else 2;
                if (clen > write_arg.len - ai) clen = write_arg.len - ai;
                const avail = 4095 - pos;
                const take = text_utils.truncateUtf8(write_arg[ai .. ai + clen], @min(avail, clen)).len;
                if (take == 0) break;
                @memcpy(cmdline_buf[pos .. pos + take], write_arg[ai .. ai + take]);
                pos += take;
                ai += clen;
            }
            if (needs_quotes and pos < 4095) {
                cmdline_buf[pos] = '"';
                pos += 1;
            }
        }
    }
    return @intFromPtr(cmdline_buf.ptr);
}

/// The entry point for the native Zine executable.
/// It handles CLI argument parsing, environment setup, and starts the emulation.
pub fn main(init: std.process.Init) !void {
    runtime.init(init.io, init.gpa, init.minimal.environ);
    // schema and -o must work with no config and no guest. This exits on schema.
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
    if (config.clock.start_ns) |start_ns| {
        runtime.installConfiguredClock(start_ns, config.clock.step_ns);
        // WARN, not INFO: the seed a replay restarts from must survive a
        // quiet log level on the failing run's own stderr, or the operator
        // has to guess it back from the environment that is already gone.
        log.warn("virtual clock: first read {d} ns, {d} ns per read", .{ start_ns, config.clock.step_ns });
    }
    if (config.guest_seed) |seed| {
        runtime.installGuestSeed(seed);
        log.warn("guest seed: {d} (0x{x})", .{ seed, seed });
    }
    if (!config.web_server.isLoopback()) {
        log.warn("Web UI is bound to {s}, reachable from other hosts", .{config.web_server.host()});
    }

    // Windows processes essentially never cleanly free all memory before ExitProcess or exit()
    // Using GPA will always report thousands of leaks because the process terminates.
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
        if (!end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output") or std.mem.startsWith(u8, arg, "--output="))) {
            const attached = if (std.mem.startsWith(u8, arg, "--output=")) arg["--output=".len..] else null;
            const value = attached orelse args.next() orelse {
                std.debug.print("{s}", .{"Error: --output requires auto, text, or json.\nTry 'zine --help' for more information.\n"});
                clispec.usageExit();
            };
            clispec.setMode(value);
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--trace") or std.mem.eql(u8, arg, "-t"))) {
            trace.enable_tracing = true;
            trace.enable_instructions = true;
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--trace-api")) {
            trace.enable_tracing = true;
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--trace-insn")) {
            trace.enable_tracing = true;
            trace.enable_instructions = true;
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--interpret") or std.mem.eql(u8, arg, "-i"))) {
            use_interpreter = true;
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--jit")) {
            use_jit = true;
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
        if (!end_of_options and std.mem.eql(u8, arg, "--fltk")) {
            if (!build_options.use_fltk) {
                std.debug.print("{s}", .{"Error: --fltk is not available in this build.\nRebuild with: zig build -Dfltk\nTry 'zine --help' for more information.\n"});
                clispec.usageExit();
            }
            renderer.active_backend = .fltk;
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--no-gui")) {
            no_gui = true;
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            runtime.writeCliOut(
                \\Usage: zine [options] [--] <target.exe> [args...]
                \\
                \\Run a Win32 PE executable on Linux or macOS.
                \\
                \\Options:
                \\  -i, --interpret     Use x86 software interpreter (default on macOS)
                \\      --jit           Use JIT compiler (x86-to-WASM translation)
                \\      --argv0 <name>  Override argv[0] passed to the target; also
                \\                      accepted as --argv0=<name>
                \\  -t, --trace         Enable all tracing (API + instructions)
                \\      --trace-api     Enable API tracing only
                \\      --trace-insn    Enable x86 instruction tracing only
                \\      --profile       Enable profiling (hot code, opcodes, stubs)
                \\  -q, --quiet         Only report warnings and errors on stderr
                \\
                \\      --fltk          Use native FLTK GUI instead of web UI
                \\      --no-gui        Disable GUI (no web server), even for GUI apps
                \\
                \\  -h, --help          Show this help message
                \\  -v, --version       Show version information
                \\  -o, --output FMT    auto, text, or json. auto stays text on a pipe
                \\      schema          Print the CLI Spec document and exit
                \\  --                  Stop processing options; zine -- schema runs a file named schema
                \\
                \\Environment:
                \\  ZINE_TRACE          Set to any value to enable API tracing
                \\  ZINE_TRACE_INSN     Set to any value to enable instruction tracing
                \\  ZINE_PROFILE        Set to any value to enable profiling
                \\  ZINE_LOG_LEVEL      fatal, error, err, warn, info, trace (default: trace)
                \\  ZINE_WEB_HOST       Web UI bind address, IP literal (default: 127.0.0.1)
                \\  ZINE_WEB_PORT       Web UI port, 1-65535 (default: 1995)
                \\  ZINE_CWD            Absolute POSIX path validated at startup;
                \\                      the native build resolves relative guest
                \\                      paths against its own working directory,
                \\                      so only the WASI build consults it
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
            if (clispec.mode == .json) {
                runtime.writeCliOut("{\"version\":\"" ++ version.string ++ "\"}\n");
            } else {
                runtime.writeCliOut("zine " ++ version.string ++ " (optimize=" ++ @tagName(builtin.mode) ++ ")\n");
            }
            std.process.exit(0);
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--argv0") or std.mem.startsWith(u8, arg, "--argv0="))) {
            // Two spellings: a separate argument, or "=".
            const attached = if (std.mem.startsWith(u8, arg, "--argv0=")) arg["--argv0=".len..] else null;
            const val = attached orelse args.next() orelse {
                std.debug.print("{s}", .{"Error: --argv0 requires a value.\nTry 'zine --help' for more information.\n"});
                clispec.usageExit();
            };
            if (val.len == 0) {
                std.debug.print("{s}", .{"Error: --argv0 requires a non-empty value.\nTry 'zine --help' for more information.\n"});
                clispec.usageExit();
            }
            argv0_opt = val;
            continue;
        }
        if (!end_of_options and target_exe_opt == null and arg.len > 1 and arg[0] == '-') {
            // `arg` is argv text; sanitize before it reaches the terminal.
            log.printSanitized("Error: unknown option '{s}'.\nTry 'zine --help' for more information.\n", .{arg});
            clispec.usageExit();
        }

        if (target_exe_opt == null) {
            target_exe_opt = arg;
            end_of_options = true; // Stop parsing emulator flags once target is found

            // Push argv0 if provided, otherwise the target_exe
            var first_arg = if (argv0_opt) |a0| a0 else arg;

            // Strip ALL surrounding quotes from first_arg
            while (first_arg.len >= 2 and first_arg[0] == '"' and first_arg[first_arg.len - 1] == '"') {
                first_arg = first_arg[1 .. first_arg.len - 1];
            }

            first_arg = std.mem.trim(u8, first_arg, " \t\r\n\"");

            // Convert to proper Win32 path (drive_c/... -> C:\..., /abs -> Z:\...)
            var win_path_buf: [1024]u8 = undefined;
            const win_len = try path_utils.posixToWin32(first_arg, &win_path_buf);
            const win_arg = try allocator.dupeSentinel(u8, win_path_buf[0..win_len], 0);

            try app_args.append(allocator, win_arg);
        } else {
            // Convert args that reference our virtual filesystem to Win32 format.
            // Only convert if the arg starts with "drive_c/" → C:\...
            // Other args (flags like /nologo, relative names, numbers) are passed as-is.
            if (path_utils.isInsideDriveC(arg)) {
                var win_path_buf: [1024]u8 = undefined;
                const win_len = try path_utils.posixToWin32(arg, &win_path_buf);
                try app_args.append(allocator, try allocator.dupeSentinel(u8, win_path_buf[0..win_len], 0));
            } else {
                try app_args.append(allocator, try allocator.dupeSentinel(u8, arg, 0));
            }
        }
    }

    if (no_gui and renderer.active_backend == .fltk) {
        std.debug.print("{s}", .{"Error: --fltk and --no-gui are mutually exclusive.\nTry 'zine --help' for more information.\n"});
        clispec.usageExit();
    }
    if (use_interpreter and use_jit) {
        log.warn("--interpret is ignored when --jit is specified", .{});
    }

    if (target_exe_opt == null) {
        std.debug.print("{s}", .{"Error: missing required argument <target.exe>.\nTry 'zine --help' for more information.\n"});
        clispec.usageExit();
    }
    platform.installSegfaultHandler();
    platform.mapNullPage();
    platform.raiseStackLimit();

    var target_exe = target_exe_opt.?;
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

    const runner = @import("runner.zig");

    var environment = Environment.init(allocator);
    defer environment.deinit();

    try runner.registerAllStubs(&environment, @intFromPtr(&x86_thunks.not_implemented_stub));

    // On x86_64, initialize the compat thunk pool for 32-bit PE execution
    if (comptime platform.is_x86_64) {
        try compat_thunks.init();
    }

    // Search paths: CWD + the target's directory + BAT PATH or host PATH
    var extra_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (extra_paths.items) |p| allocator.free(p);
        extra_paths.deinit(allocator);
    }
    if (bat_env_opt) |*be| {
        var bat_path_opt = be.env.get("PATH");
        if (bat_path_opt == null) bat_path_opt = be.env.get("Path");
        if (bat_path_opt) |bat_path| {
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
                if (host_len > 0) {
                    extra_paths.appendAssumeCapacity(try allocator.dupe(u8, host_buf[0..host_len]));
                } else {
                    extra_paths.appendAssumeCapacity(try allocator.dupe(u8, d));
                }
            }
        }
    } else {
        var host_dirs = try runner.getHostPathDirs(allocator);
        defer runner.freeHostPathDirs(allocator, &host_dirs);
        try extra_paths.ensureUnusedCapacity(allocator, host_dirs.items.len);
        for (host_dirs.items) |d| extra_paths.appendAssumeCapacity(try allocator.dupe(u8, d));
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
    {
        const pe_base = @intFromPtr(main_module.mapped_memory.ptr);
        {
            const sections = main_module.parser.sections;
            for (sections) |sec| {
                if (sec.Characteristics & pe.IMAGE_SCN_CNT_CODE != 0) {
                    runtime.app_code_start = pe_base + sec.VirtualAddress;
                    runtime.app_code_end = pe_base + sec.VirtualAddress + sec.Misc.VirtualSize;
                    break;
                }
            }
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
            const copy_len = text_utils.truncateUtf8(win_dir_buf[0..win_dir_len], runtime.main_exe_dir_capacity - 2).len;
            runtime.setMainExeDir(win_dir_buf[0..copy_len]);
            // Ensure trailing backslash
            if (runtime.main_exe_dir.len > 0 and runtime.main_exe_dir[runtime.main_exe_dir.len - 1] != '\\') {
                var with_slash: [512]u8 = undefined;
                @memcpy(with_slash[0..runtime.main_exe_dir.len], runtime.main_exe_dir);
                with_slash[runtime.main_exe_dir.len] = '\\';
                runtime.setMainExeDir(with_slash[0 .. runtime.main_exe_dir.len + 1]);
            }

            // Set virtual CWD to the actual host process CWD (not exe dir)
            // This ensures relative file opens (e.g. "hello.c") resolve against where the user invoked zine
            if (std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator)) |real_cwd| {
                var cwd_win_buf: [1024]u8 = undefined;
                const cwd_win_len = try path_utils.posixToWin32(real_cwd, &cwd_win_buf);
                const cwd_copy_len = text_utils.truncateUtf8(cwd_win_buf[0..cwd_win_len], path_utils.current_directory.len - 1).len;
                @memcpy(path_utils.current_directory[0..cwd_copy_len], cwd_win_buf[0..cwd_copy_len]);
                path_utils.current_directory_len = cwd_copy_len;
            } else |err| {
                // Fallback: use exe dir if we can't get the real cwd. The
                // guest resolves relative paths against this, so say which one
                // it got rather than letting relative opens land somewhere the
                // user never named.
                log.warn("Cannot resolve the current directory ({}), relative paths resolve against the target's directory", .{err});
                const fb_len = text_utils.truncateUtf8(win_dir_buf[0..win_dir_len], path_utils.current_directory.len - 1).len;
                @memcpy(path_utils.current_directory[0..fb_len], win_dir_buf[0..fb_len]);
                path_utils.current_directory[fb_len] = 0;
                path_utils.current_directory_len = fb_len;
            }
        }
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
    stubs_msvcrt.msvcrt_acmdln = try buildCmdLineString(allocator, app_args.items);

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
    // configuration here rather than reconstructing it from the environment it
    // exported. The guest working directory is reported for every build, which
    // only the WASI build reads.
    log.info("zine {s} | exe={s} | mode={s} | optimize={s} | gui={s} | web={s} | trace={s} | profile={s} | log={s} | cwd={s}", .{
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
    });

    if (final_envp) |envp| {
        stubs_msvcrt.global_envp = @ptrCast(envp);
    } else {
        const env_map = init.environ_map;
        const c_envp = try allocator.alloc(?[*:0]u8, env_map.count() + 1);
        var it = env_map.iterator();
        var i: usize = 0;
        while (it.next()) |entry| {
            const env_str = try allocator.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
            c_envp[i] = (try allocator.dupeSentinel(u8, env_str, 0)).ptr;
            allocator.free(env_str);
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
    std.mem.sort(?[*:0]const u8, @as([*]?[*:0]const u8, @ptrCast(@constCast(stubs_msvcrt.global_envp)))[0..envp_len], {}, lessThanEnv);

    stubs_msvcrt.global_env_initialized = true;

    // Initialize TEB/PEB
    const thread_env = try teb.initTEB();
    teb_layout.setTebBaseAddr(@intFromPtr(thread_env));

    // On x86_64, set very wide stack bounds to cover all MAP_32BIT allocations.
    // Multiple stacks are used (callCompat32 shared stack, enterCompatMode guest
    // stack, etc.) and the CRT's _chkstk compares ESP against StackLimit.
    // Setting wide bounds prevents C1063 false positives.
    if (comptime platform.is_x86_64) {
        thread_env.NtTib.StackBase = 0x7FFF0000; // near top of 32-bit range
        thread_env.NtTib.StackLimit = 0x00100000; // 1MB above null page
    }

    // Build PEB Environment block (Must be UTF-16 on NT). Operator ZINE_*
    // entries configure the emulator, not the guest, so they never enter
    // the block guest code reads through the PEB either.
    // Host entries are UTF-8: the wide block sizes in UTF-16 code
    // units, not bytes, or a non-ASCII value overflows/truncates and
    // reads back as mojibake (U+00C3 U+00A9 for one accented letter).
    var env_total_chars: usize = 1; // Final null
    if (stubs_msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (stubs_msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const span = trace.host_c_span(@intFromPtr(env_ptr));
            if (stubs_msvcrt.guestEnvEntryHidden(span)) continue;
            env_total_chars += text_utils.utf16Len(span) + 1;
        }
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
    if (stubs_msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (stubs_msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const span = trace.host_c_span(@intFromPtr(env_ptr));
            if (stubs_msvcrt.guestEnvEntryHidden(span)) continue;
            env_pos += text_utils.utf8ToWide(span, env_block[env_pos .. env_pos + text_utils.utf16Len(span)]);
            env_block[env_pos] = 0;
            env_pos += 1;
        }
    }
    env_block[env_pos] = 0;

    const peb = @as(*teb_layout.PEB, @ptrFromInt(x86_memory.guestToHost(thread_env.ProcessEnvironmentBlock)));
    const params = @as(*teb_layout.RTL_USER_PROCESS_PARAMETERS, @ptrFromInt(x86_memory.guestToHost(peb.ProcessParameters)));
    params.Environment = @truncate(x86_memory.hostToGuest(@intFromPtr(env_block.ptr)));

    // Capture the host TLS base before FS is switched to the guest TEB, so
    // stubs that must call libc (e.g. pthread_create for the WM_TIMER thread)
    // can temporarily restore host TLS via platform.useHostFs().
    platform.saveHostFsBase();

    try teb.setupFS(thread_env);

    if (profiler.enabled.load(.acquire)) profiler.start();

    if (use_interpreter or use_jit) {
        // x86 software interpreter path — jump straight to the entry point.
        // The PE entry point calls CRT init and DllMain itself, so we skip
        // the native DllMain dispatch and CRT env logging.
        if (comptime platform.uses_guest_memory) {
            var cpu = guest_image.initCpu(main_module, thread_env);
            x86_memory.guest_memory = &cpu.memory;

            trace.print("Interpreter (guest memory): EIP=0x{X} ESP=0x{X} fs_base=0x{X} (image base=0x{X})\n", .{ cpu.eip, cpu.esp, cpu.fs_base, guest_image.preferred_base });

            if (comptime platform.is_macos) {
                if (renderer.active_backend == .fltk) {
                    const GuestRunCtx = struct {
                        cpu: *x86_cpu.Cpu,
                        allocator: std.mem.Allocator,
                        use_jit: bool,
                        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
                    };
                    var ctx = GuestRunCtx{
                        .cpu = &cpu,
                        .allocator = allocator,
                        .use_jit = use_jit,
                    };
                    const guest_thread = try std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, struct {
                        fn run(c_ptr: *GuestRunCtx) void {
                            defer c_ptr.done.store(true, .release);
                            if (c_ptr.use_jit) {
                                log.warn("JIT on guest-memory host: blocks will be compiled to WASM for validation but NOT executed", .{});
                                runner.runWithJit(c_ptr.cpu, c_ptr.allocator);
                            } else {
                                x86_execute.run(c_ptr.cpu);
                            }
                        }
                    }.run, .{&ctx});
                    @import("gui/fltk_ui.zig").runMainThreadLoop(&ctx.done);
                    guest_thread.join();
                    profiler.dump();
                    trace.print("*** Interpreter halted, EAX=0x{X} ***\n", .{cpu.eax});
                    std.process.exit(@truncate(cpu.eax));
                }
            }

            if (use_jit) {
                log.warn("JIT on guest-memory host: blocks will be compiled to WASM for validation but NOT executed", .{});
                runner.runWithJit(&cpu, allocator);
            } else {
                x86_execute.run(&cpu);
            }
            profiler.dump();
            trace.print("*** Interpreter halted, EAX=0x{X} ***\n", .{cpu.eax});
            std.process.exit(@truncate(cpu.eax));
        }

        const ep = main_module.entry_point orelse {
            log.fatal("No entry point found in '{s}'.", .{exe_name});
            clispec.failureExit();
        };
        const base: u32 = @truncate(main_module.image_base);
        // Honour the header like the WASM path (guestStackReserve, floored
        // 64KB/capped 16MB): a fixed 1MB overflowed silently for any PE
        // reserving more, exactly the bug the WASM layout already fixed.
        const stack_size: usize = pe.guestStackReserve(main_module.parser.getNtHeaders().OptionalHeader.SizeOfStackReserve);
        const stack_mem = try platform.mmap(@ptrFromInt(0x05000000), stack_size, true, -1, 0, false, true);

        // Set proper TEB stack bounds for MSVC compiler pass stack checks
        // C1.DLL mathematically verifies the StackBase - StackLimit native span.
        thread_env.NtTib.StackBase = @intCast(@intFromPtr(stack_mem.ptr) + stack_size);
        thread_env.NtTib.StackLimit = @intCast(@intFromPtr(stack_mem.ptr));

        var cpu = x86_cpu.Cpu{};
        cpu.memory = x86_memory.GuestMemory{
            .base = main_module.mapped_memory,
            .base_addr = base,
            .native_linear = true, // allow any virtual address to pass through to host memory
        };
        cpu.eip = @truncate(ep);
        cpu.esp = @intCast(@intFromPtr(stack_mem.ptr) + stack_size - 16);
        cpu.ebp = cpu.esp;
        cpu.fs_base = @truncate(teb_layout.tebBaseAddr());

        trace.print("Interpreter: EIP=0x{X} ESP=0x{X} fs_base=0x{X} (image base=0x{X}, stack base=0x{X})\n", .{ cpu.eip, cpu.esp, cpu.fs_base, base, @intFromPtr(stack_mem.ptr) });

        if (use_jit) {
            log.warn("JIT on native x86: blocks will be compiled to WASM for validation but NOT executed", .{});
            runner.runWithJit(&cpu, allocator);
        } else {
            x86_execute.run(&cpu);
        }
        profiler.dump();
        trace.print("*** Interpreter halted, EAX=0x{X} ***\n", .{cpu.eax});
        std.process.exit(@truncate(cpu.eax));
    }

    if (stubs_msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (stubs_msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const env_str = trace.host_c_span(@intFromPtr(env_ptr));
            if (std.ascii.startsWithIgnoreCase(env_str, "LIB=")) {
                if (trace.enable_tracing) trace.print("ENV LIB: {s}\n", .{env_str});
            }
        }
    }

    if (trace.enable_tracing) {
        if (main_module.getExport("_InvokeCompilerPass@12")) |addr| {
            trace.print("Found _InvokeCompilerPass@12 at 0x{X}\n", .{addr});
        } else {
            trace.print("_InvokeCompilerPass@12 not found in {s}\n", .{exe_name});
        }
    }
    if (main_module.getExport("_InvokeCompilerPass@12")) |invoke_addr| {
        trace.print("Executing MSVC Compiler Pass...\n", .{});
        if (comptime platform.is_x86_64) {
            // On x86_64, _InvokeCompilerPass is in a 32-bit PE — must use compat mode
            const guest_stack_size = 16 * 1024 * 1024; // 16MB
            const guest_stack_mem = try platform.mmap(@ptrFromInt(0x05000000), guest_stack_size, true, -1, 0, false, true);
            const guest_esp_top: u32 = @intCast(@intFromPtr(guest_stack_mem.ptr) + guest_stack_size - 64);

            // Set proper TEB stack bounds for MSVC compiler pass stack checks
            // C1.DLL mathematically verifies the StackBase - StackLimit native span.
            // If the span exceeds ~1MB, C1.DLL natively panics resulting in C1063 during deep recursion.
            thread_env.NtTib.StackBase = @intCast(@intFromPtr(guest_stack_mem.ptr) + guest_stack_size);
            thread_env.NtTib.StackLimit = @intCast(@intFromPtr(guest_stack_mem.ptr));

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
            // On x86_64, PE entry point is 32-bit code — use compat mode
            const guest_stack_size = 16 * 1024 * 1024; // 16MB
            const guest_stack_mem = try platform.mmap(@ptrFromInt(0x05000000), guest_stack_size, true, -1, 0, false, true);
            const guest_esp: u32 = @intCast(@intFromPtr(guest_stack_mem.ptr) + guest_stack_size - 64);
            // Update TEB stack bounds to match the guest stack
            thread_env.NtTib.StackBase = @intCast(@intFromPtr(guest_stack_mem.ptr) + guest_stack_size);
            thread_env.NtTib.StackLimit = @intCast(@intFromPtr(guest_stack_mem.ptr));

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
