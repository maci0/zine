//! In-process fuzzer driver for the untrusted-input parsers, the x86
//! instruction decoder, the batch interpreter, the PE string-table walk,
//! the desktop-listing PE icon extractor,
//! the MSVCRT printf/scanf and wide-string formatters and the guest
//! SYSTEMTIME date/time formatters,
//! the Win32/POSIX path translation,
//! the WebSocket JSON message dispatch,
//! the UTF conversion and case-folding boundary,
//! the operator config and Origin allowlist,
//! the INI profile parser,
//! the WAV files of PlaySound,
//! the release description, checksums and archive of `zine update`,
//! the JSON string escapers,
//! the MSVC name demangler,
//! the static-asset path gate,
//! the reverse base-relocation walk,
//! the x86-to-WASM JIT translator, block compiler and block scan,
//! the code-page conversion boundary, and the PE import-descriptor walk.
//!
//! Lives at the src/ root so the harness modules under fuzz/ can reach the
//! parsers with relative imports, the same reason test_root.zig sits here.
//!
//! Run with `zig build fuzz -Dfuzz-seconds=10`. Each target takes the raw
//! bytes a PE file supplies to the parser, so the driver mutates a seed
//! corpus rather than inventing a synthetic structure. Failing inputs are
//! written to `zig-out/fuzz/` for minimization and, once fixed, for a
//! regression test.
//!
//! Coverage-guided fuzzers (libFuzzer, AFL++, honggfuzz) can drive the same
//! harnesses by linking any module under `fuzz/` and calling `harness` per input.
//!
//! Targets run on a worker pool (one worker per online CPU, capped at the
//! target count) because each target already gets its own full time window:
//! serially, 31 targets at a 60-second budget hold the gate for 31
//! minutes on one core while the rest of the machine idles. The `path`,
//! `registry_lookup`, and `imports` targets are the exceptions. `path` pins and restores
//! the process-wide virtual CWD in `path_utils` (and stages through a
//! function-local static buffer); `registry_lookup` initializes the
//! process-wide embedded registry config singleton, whose `init` is not
//! thread-safe; `imports` registers into the process-global thunk and
//! native-import tables in `x86/thunks.zig` with no lock (a full table
//! aborts the process). Running any of them beside another target would let the global
//! state leak into a neighbour's run. Each runs alone on the main thread
//! after the pool drains, for the same window, so no target's verdict
//! depends on a neighbour's global state. Every other target gets only
//! its own arena, input buffer and PRNG stream per worker, so parallelism
//! changes how many inputs fit in a window, never which contract is judged.

const builtin = @import("builtin");
const std = @import("std");
const fuzz_options = @import("fuzz_options");
const mutation = @import("fuzz/mutation.zig");
const pool_mod = @import("fuzz/pool.zig");
const seed_source = @import("fuzz/seed.zig");
const bat_fuzz = @import("fuzz/bat.zig");
const dialog_fuzz = @import("fuzz/dialog.zig");
const icon_fuzz = @import("fuzz/icon.zig");
const loadstring_fuzz = @import("fuzz/loadstring.zig");
const menu_fuzz = @import("fuzz/menu.zig");
const pe_fuzz = @import("fuzz/pe.zig");
const export_fuzz = @import("fuzz/export.zig");
const resource_fuzz = @import("fuzz/resource.zig");
const rc_fuzz = @import("fuzz/rc.zig");
const decode_fuzz = @import("fuzz/decode.zig");
const pe_icon_fuzz = @import("fuzz/pe_icon.zig");
const printf_fmt_fuzz = @import("fuzz/printf_fmt.zig");
const wide_printf_fuzz = @import("fuzz/wide_printf.zig");
const datetime_fuzz = @import("fuzz/datetime.zig");
const path_fuzz = @import("fuzz/path.zig");
const reloc_fuzz = @import("fuzz/reloc.zig");
const web_ws_fuzz = @import("fuzz/web_ws.zig");
const text_conv_fuzz = @import("fuzz/text_conv.zig");
const config_origin_fuzz = @import("fuzz/config_origin.zig");
const ini_fuzz = @import("fuzz/ini.zig");
const json_escape_fuzz = @import("fuzz/json_escape.zig");
const demangle_fuzz = @import("fuzz/demangle.zig");
const web_path_fuzz = @import("fuzz/web_path.zig");
const ini_write_fuzz = @import("fuzz/ini_write.zig");
const registry_lookup_fuzz = @import("fuzz/registry_lookup.zig");
const jit_fuzz = @import("fuzz/jit.zig");
const imports_fuzz = @import("fuzz/imports.zig");
const codepage_fuzz = @import("fuzz/codepage.zig");
const jit_compile_fuzz = @import("fuzz/jit_compile.zig");
const wave_fuzz = @import("fuzz/wave.zig");
const update_fuzz = @import("fuzz/update.zig");

/// Where failing inputs are written, relative to the working directory.
const crash_dir = "zig-out/fuzz";

const Target = struct {
    name: []const u8,
    seeds: []const []const u8,
    run: *const fn (std.mem.Allocator, []u8) anyerror!void,
};

const targets = [_]Target{
    .{ .name = "menu", .seeds = &menu_fuzz.seeds, .run = menu_fuzz.harness },
    .{ .name = "dialog", .seeds = &dialog_fuzz.seeds, .run = dialog_fuzz.harness },
    .{ .name = "icon", .seeds = &icon_fuzz.seeds, .run = icon_fuzz.harness },
    .{ .name = "pe", .seeds = &pe_fuzz.seeds, .run = pe_fuzz.harness },
    .{ .name = "loadstring", .seeds = &loadstring_fuzz.seeds, .run = loadstring_fuzz.harness },
    .{ .name = "resource", .seeds = &resource_fuzz.seeds, .run = resource_fuzz.harness },
    .{ .name = "export", .seeds = &export_fuzz.seeds, .run = export_fuzz.harness },
    .{ .name = "bat", .seeds = &bat_fuzz.seeds, .run = bat_fuzz.harness },
    .{ .name = "rc", .seeds = &rc_fuzz.seeds, .run = rc_fuzz.harness },
    .{ .name = "decode", .seeds = &decode_fuzz.seeds, .run = decode_fuzz.harness },
    .{ .name = "pe_icon", .seeds = &pe_icon_fuzz.seeds, .run = pe_icon_fuzz.harness },
    .{ .name = "printf_fmt", .seeds = &printf_fmt_fuzz.seeds, .run = printf_fmt_fuzz.harness },
    .{ .name = "path", .seeds = &path_fuzz.seeds, .run = path_fuzz.harness },
    .{ .name = "reloc", .seeds = &reloc_fuzz.seeds, .run = reloc_fuzz.harness },
    .{ .name = "web_ws", .seeds = &web_ws_fuzz.seeds, .run = web_ws_fuzz.harness },
    .{ .name = "text_conv", .seeds = &text_conv_fuzz.seeds, .run = text_conv_fuzz.harness },
    .{ .name = "config_origin", .seeds = &config_origin_fuzz.seeds, .run = config_origin_fuzz.harness },
    .{ .name = "ini", .seeds = &ini_fuzz.seeds, .run = ini_fuzz.harness },
    .{ .name = "json_escape", .seeds = &json_escape_fuzz.seeds, .run = json_escape_fuzz.harness },
    .{ .name = "wide_printf", .seeds = &wide_printf_fuzz.seeds, .run = wide_printf_fuzz.harness },
    .{ .name = "datetime", .seeds = &datetime_fuzz.seeds, .run = datetime_fuzz.harness },
    .{ .name = "demangle", .seeds = &demangle_fuzz.seeds, .run = demangle_fuzz.harness },
    .{ .name = "web_path", .seeds = &web_path_fuzz.seeds, .run = web_path_fuzz.harness },
    .{ .name = "ini_write", .seeds = &ini_write_fuzz.seeds, .run = ini_write_fuzz.harness },
    .{ .name = "registry_lookup", .seeds = &registry_lookup_fuzz.seeds, .run = registry_lookup_fuzz.harness },
    .{ .name = "jit", .seeds = &jit_fuzz.seeds, .run = jit_fuzz.harness },
    .{ .name = "imports", .seeds = &imports_fuzz.seeds, .run = imports_fuzz.harness },
    .{ .name = "codepage", .seeds = &codepage_fuzz.seeds, .run = codepage_fuzz.harness },
    .{ .name = "jit_compile", .seeds = &jit_compile_fuzz.seeds, .run = jit_compile_fuzz.harness },
    .{ .name = "wave", .seeds = &wave_fuzz.seeds, .run = wave_fuzz.harness },
    .{ .name = "update", .seeds = &update_fuzz.seeds, .run = update_fuzz.harness },
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next(); // executable name

    // Extra inputs (for example a captured resource) are replayed as-is.
    var extra: std.ArrayList([]const u8) = .empty;
    defer extra.deinit(gpa);
    while (args.next()) |path| {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(mutation.max_input_len));
        try extra.append(gpa, data);
    }

    // A zero budget runs no inputs and reports success on a step that never
    // fuzzed anything, so refuse it here as well as in the gate script: a
    // direct `zig build fuzz -Dfuzz-seconds=0` must not pass either.
    if (fuzz_options.fuzz_seconds == 0) {
        std.debug.print("fuzz: fuzz_seconds is 0, so no inputs would run; pass a positive -Dfuzz-seconds\n", .{});
        return error.InvalidBudget;
    }

    std.Io.Dir.cwd().createDirPath(io, crash_dir) catch |err| {
        std.debug.print("fuzz: cannot create {s}: {t}\n", .{ crash_dir, err });
    };

    const seed = try seed_source.fromEnv(init.environ_map.get("ZINE_FUZZ_SEED"));
    std.debug.print("fuzz: seed 0x{x} optimize={s}\n", .{ seed, @tagName(builtin.mode) });

    // The serial target runs alone (see the file header); every other
    // target is picked up by the pool. Splitting by thread-safety here
    // rather than in each harness keeps the exception in one place: a new
    // harness that touches process-wide state must be named serial to run.
    const serial = struct {
        fn isSerial(name: []const u8) bool {
            return std.mem.eql(u8, name, "path") or std.mem.eql(u8, name, "registry_lookup") or std.mem.eql(u8, name, "imports");
        }
    };
    var pool_targets: [targets.len]Target = undefined;
    var pool_count: usize = 0;
    var serial_targets: [targets.len]Target = undefined;
    var serial_count: usize = 0;
    for (targets) |target| {
        if (serial.isSerial(target.name)) {
            serial_targets[serial_count] = target;
            serial_count += 1;
        } else {
            pool_targets[pool_count] = target;
            pool_count += 1;
        }
    }
    const pool = pool_targets[0..pool_count];

    const worker_count = blk: {
        const cpus = std.Thread.getCpuCount() catch 1;
        break :blk @max(1, @min(cpus, pool.len));
    };
    var shared = Shared{
        .targets = pool,
        .gpa = gpa,
        .io = io,
        .seed = seed,
        .extra = extra.items,
        .next = pool_mod.ClaimCounter.init(),
        .budget_ns = @as(i128, fuzz_options.fuzz_seconds) * std.time.ns_per_s,
        .results = try gpa.alloc(TargetResult, pool.len),
    };
    defer gpa.free(shared.results);
    for (shared.results) |*result| result.* = .{ .executed = 0, .failures = 0 };

    var threads: [targets.len]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..worker_count) |_| {
        threads[spawned] = std.Thread.spawn(.{}, runWorker, .{&shared}) catch break;
        spawned += 1;
    }
    if (spawned == 0) {
        // No worker could start: run the pool targets on this thread
        // instead of reporting a step that fuzzed nothing. Spawned
        // workers drain the shared counter to the end, so a partial
        // spawn still covers every target.
        runWorker(&shared);
    } else {
        for (threads[0..spawned]) |thread| thread.join();
    }

    var total_failures: u64 = 0;
    for (pool, shared.results) |target, result| {
        std.debug.print("fuzz: {s}: {d} inputs, {d} failures\n", .{ target.name, result.executed, result.failures });
        total_failures += result.failures;
        // A target that executed nothing ran no inputs; succeeding on it
        // would let a truncated budget pass as coverage.
        if (result.executed == 0) total_failures += 1;
    }

    for (serial_targets[0..serial_count]) |target| {
        // One arena reset per input bounds memory without freeing on the error
        // paths; leak detection belongs to the replay tests, which use
        // std.testing.allocator.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var buffer: [mutation.max_input_len]u8 = undefined;
        const result = try runTarget(&shared, target, 0, &arena_state, &buffer);
        std.debug.print("fuzz: {s}: {d} inputs, {d} failures\n", .{ target.name, result.executed, result.failures });
        total_failures += result.failures;
        if (result.executed == 0) total_failures += 1;
    }
    // The counts and the crash files are the report; the exit status is the
    // verdict. Without it a harness failure prints and the gate step still
    // reports success, so CI stays green on a crashing parser.
    if (total_failures != 0) {
        std.debug.print("fuzz: {d} failure(s) across all targets; crashing inputs are in {s}/\n", .{ total_failures, crash_dir });
        return error.FuzzFailures;
    }
}

/// One target's verdict, written by the single worker that ran it and read
/// only after every worker has joined, so no result needs a lock.
const TargetResult = struct {
    executed: u64,
    failures: u64,
    /// Set when allocating the case list failed; the target still counts
    /// as failed rather than letting an allocation error vanish on a
    /// worker thread that cannot return it to main.
    oom: bool = false,
};

/// State shared by the pool workers. `next` hands targets out one at a
/// time (see `fuzz/pool.zig`), so a worker that finishes a fast target
/// takes the next one instead of waiting behind the slowest; `results`
/// is indexed parallel to `targets`, each slot owned by exactly one
/// worker.
const Shared = struct {
    targets: []const Target,
    gpa: std.mem.Allocator,
    io: std.Io,
    seed: u64,
    extra: []const []const u8,
    next: pool_mod.ClaimCounter,
    budget_ns: i128,
    results: []TargetResult,
};

/// Mix an index into the shared seed, so targets mutate different streams
/// instead of replaying the same one. Index 0 stays on the serial stream
/// (`xor 0`); its target still gets a full window.
fn expandingSeed(index: u64) u64 {
    return index *% 0x9e37_79b9_7f4a_7c15;
}

/// Run targets until none remain. Each worker owns its arena and input
/// buffer and reuses them across the targets it picks up. An allocation
/// failure for one target's case list is recorded in that target's
/// result (executed 0, failures 1) and the worker moves on: a thread
/// cannot return an error to main, and silently dropping the target
/// would pass it.
fn runWorker(shared: *Shared) void {
    var arena_state = std.heap.ArenaAllocator.init(shared.gpa);
    defer arena_state.deinit();
    var buffer: [mutation.max_input_len]u8 = undefined;
    while (shared.next.claim(shared.targets.len)) |index| {
        shared.results[index] = runTarget(shared, shared.targets[index], index, &arena_state, &buffer) catch .{
            .executed = 0,
            .failures = 1,
            .oom = true,
        };
    }
}

/// Fuzz one target for one full budget window on the calling thread's
/// arena and buffer. The window is per target, not per run: a target
/// picked up late still gets its whole budget, so parallelism never
/// trades coverage on one parser for inputs on another.
fn runTarget(shared: *Shared, target: Target, target_index: usize, arena_state: *std.heap.ArenaAllocator, buffer: *[mutation.max_input_len]u8) !TargetResult {
    const io = shared.io;
    // Each target gets its own window so the first one cannot use up the
    // whole budget. Duration budget on the monotonic clock: a wall-clock
    // step (NTP correction, manual set) must not extend or truncate it.
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + shared.budget_ns;
    var cases = try shared.gpa.alloc([]const u8, target.seeds.len + shared.extra.len);
    defer shared.gpa.free(cases);
    for (target.seeds, 0..) |case_bytes, i| cases[i] = case_bytes;
    for (shared.extra, 0..) |item, i| cases[target.seeds.len + i] = item;

    // The stream is derived from the target index, not the worker: the
    // claim counter hands targets to whichever worker frees first, so a
    // per-worker seed made a target's mutation stream depend on host
    // scheduling, and the seed printed on failure could not name the
    // stream that produced the crashing input. Target index is fixed by
    // the targets table, so this seed replays the same stream on any
    // worker count.
    const stream_seed = shared.seed ^ expandingSeed(@intCast(target_index));
    var prng = std.Random.DefaultPrng.init(stream_seed);
    const rand = prng.random();

    var executed: u64 = 0;
    var failures: u64 = 0;
    while (std.Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
        for (cases) |case| {
            const input = mutation.loadSeed(buffer, case);
            _ = arena_state.reset(.retain_capacity);
            report_one(target, input, executed, stream_seed, &failures, io, arena_state.allocator());
            executed += 1;
        }
        for (cases) |case_bytes_mut| {
            const input = mutation.loadSeed(buffer, case_bytes_mut);
            const len = mutation.apply(rand, input);
            _ = arena_state.reset(.retain_capacity);
            report_one(target, input[0..len], executed, stream_seed, &failures, io, arena_state.allocator());
            executed += 1;
        }
    }
    return .{ .executed = executed, .failures = failures };
}

// Per-input verdict: run the harness once and count a failure, saving
// the crashing input beside the failure line that names its case.
fn report_one(
    target: Target,
    input: []u8,
    case_index: u64,
    seed: u64,
    failures: *u64,
    io: std.Io,
    allocator: std.mem.Allocator,
) void {
    target.run(allocator, input) catch |err| {
        failures.* += 1;
        // The failure itself is already counted and printed; a crash file is
        // best effort, so a write failure is reported here rather than
        // silently losing the only copy of a failing input.
        saveCrash(io, target.name, input, failures.*) catch |save_err| {
            std.debug.print("fuzz: cannot save crashing input for {s} case {d} ({d} bytes): {t}\n", .{ target.name, case_index, input.len, save_err });
        };
        // The case index and the seed locate the input in the stream: the seed
        // replays the mutations, the index says which one failed. The time
        // budget decides how far the stream runs, so the index, not the wall
        // clock, is what a replay matches on.
        std.debug.print("fuzz: {s} failed on case {d} with seed 0x{x} ({d} bytes): {t}\n", .{ target.name, case_index, seed, input.len, err });
    };
}

fn saveCrash(io: std.Io, name: []const u8, input: []const u8, index: u64) !void {
    const path = try std.heap.page_allocator.print("{s}/{s}-{d}.bin", .{ crash_dir, name, index });
    defer std.heap.page_allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = input });
}
