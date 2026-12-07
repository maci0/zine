//! In-process fuzzer driver for the untrusted-input parsers, the x86
//! instruction decoder, the batch interpreter, the PE string-table walk,
//! the desktop-listing PE icon extractor,
//! the MSVCRT printf/scanf formatter,
//! the Win32/POSIX path translation,
//! the WebSocket JSON message dispatch,
//! and the reverse base-relocation walk.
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

const std = @import("std");
const fuzz_options = @import("fuzz_options");
const mutation = @import("fuzz/mutation.zig");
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
const path_fuzz = @import("fuzz/path.zig");
const reloc_fuzz = @import("fuzz/reloc.zig");
const web_ws_fuzz = @import("fuzz/web_ws.zig");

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

    // One arena reset per input bounds memory without freeing on the error
    // paths; leak detection belongs to the replay tests, which use
    // std.testing.allocator.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buffer: [mutation.max_input_len]u8 = undefined;
    const seed = try seed_source.fromEnv(init.environ_map.get("ZINE_FUZZ_SEED"));
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    std.debug.print("fuzz: seed 0x{x}\n", .{seed});

    var total_failures: u64 = 0;
    for (targets) |target| {
        // Each target gets its own window so the first one cannot use up the
        // whole budget. Duration budget on the monotonic clock: a wall-clock
        // step (NTP correction, manual set) must not extend or truncate it.
        const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds +
            @as(i128, fuzz_options.fuzz_seconds) * std.time.ns_per_s;
        var cases = try gpa.alloc([]const u8, target.seeds.len + extra.items.len);
        defer gpa.free(cases);
        for (target.seeds, 0..) |case_bytes, i| cases[i] = case_bytes;
        for (extra.items, 0..) |item, i| cases[target.seeds.len + i] = item;

        var executed: u64 = 0;
        var failures: u64 = 0;
        while (std.Io.Timestamp.now(io, .awake).nanoseconds < deadline) {
            for (cases) |case| {
                const input = mutation.loadSeed(&buffer, case);
                _ = arena_state.reset(.retain_capacity);
                report(target, input, executed, seed, &failures, io, arena_state.allocator());
                executed += 1;
            }
            for (cases) |case_bytes| {
                const input = mutation.loadSeed(&buffer, case_bytes);
                const len = mutation.apply(rand, input);
                _ = arena_state.reset(.retain_capacity);
                report(target, input[0..len], executed, seed, &failures, io, arena_state.allocator());
                executed += 1;
            }
        }
        std.debug.print("fuzz: {s}: {d} inputs, {d} failures\n", .{ target.name, executed, failures });
        total_failures += failures;
        // A target that executed nothing ran no inputs; succeeding on it
        // would let a truncated budget pass as coverage.
        if (executed == 0) total_failures += 1;
    }
    // The counts and the crash files are the report; the exit status is the
    // verdict. Without it a harness failure prints and the gate step still
    // reports success, so CI stays green on a crashing parser.
    if (total_failures != 0) {
        std.debug.print("fuzz: {d} failure(s) across all targets; crashing inputs are in {s}/\n", .{ total_failures, crash_dir });
        return error.FuzzFailures;
    }
}

fn report(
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
