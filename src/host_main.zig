//! zine-host: native wrapper for running zine.wasm with JIT support.
//!
//! Replaces `wasmtime run` / `wasmer run` by providing WASI + custom JIT
//! imports. Uses the wasmer C API (wasm-c-api standard) to:
//!   1. Load zine.wasm as the main module
//!   2. Provide WASI imports (file I/O, clock, args, env)
//!   3. Add three custom imports in the "jit" namespace:
//!      - jit_compile(wasm_ptr: i32, wasm_len: i32) -> i32
//!      - jit_call(block_id: i32)
//!      - jit_reset_blocks()
//!
//! Build:  zig build -Dhost
//! Usage:  zine-host [options] <zine.wasm> [args...]
//!         every argument after the module path is passed to the module

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const version = @import("version.zig");
const log = @import("log.zig");
const c = @import("wasmer");

// JIT block cache

const MaxBlocks = 4096;

/// A compiled block, instantiated and ready to call.
const Block = struct {
    module: *c.wasm_module_t,
    instance: *c.wasm_instance_t,
    /// `run` points into this vec, so both live as long as the block.
    exports: c.wasm_extern_vec_t,
    /// The compiler emits exactly one zero-argument export named "run", so it
    /// is exports.data[0] by position. Null if the export is not a function.
    run: ?*c.wasm_func_t,

    fn deinit(self: *Block) void {
        c.wasm_extern_vec_delete(&self.exports);
        c.wasm_instance_delete(self.instance);
        c.wasm_module_delete(self.module);
    }
};
var jit_blocks: [MaxBlocks]Block = undefined;
var jit_block_count: u32 = 0;

// Shared memory from the main module — JIT blocks import this.
var shared_memory: ?*c.wasm_memory_t = null;
var shared_store: ?*c.wasm_store_t = null;
// Exports vec of the main instance. wasm_extern_as_memory returns a pointer
// INTO the extern struct, so freeing the vec would dangle shared_memory.
// Keep the vec alive for the whole process and delete it at exit.
var shared_exports: c.wasm_extern_vec_t = undefined;

// JIT host functions (called from WASM guest)

/// jit_compile(wasm_ptr: i32, wasm_len: i32) -> i32
/// Reads WASM bytes from guest memory, compiles into a module, instantiates
/// it with shared memory, and returns a block ID (-1 on failure).
fn jitCompile(args: [*c]const c.wasm_val_vec_t, results: [*c]c.wasm_val_vec_t) callconv(.c) ?*c.wasm_trap_t {
    const wasm_ptr: u32 = @bitCast(args.*.data[0].of.i32);
    const wasm_len: u32 = @bitCast(args.*.data[1].of.i32);
    const block_id = compileBlock(wasm_ptr, wasm_len) orelse -1;
    results.*.data[0] = .{ .kind = c.WASM_I32, .of = .{ .i32 = block_id } };
    return null;
}

fn compileBlock(wasm_ptr: u32, wasm_len: u32) ?i32 {
    const mem = shared_memory orelse return null;
    const store = shared_store orelse return null;
    if (jit_block_count >= MaxBlocks) return null;

    const mem_data = c.wasm_memory_data(mem);
    const mem_size = c.wasm_memory_data_size(mem);
    // Widened before the compare: both operands are u32, so the sum wraps
    // for a ptr near 0xFFFFFFFF and the check passes with a range that starts
    // past the end of linear memory.
    if (@as(u64, wasm_ptr) + @as(u64, wasm_len) > mem_size) return null;

    var wasm_bytes: c.wasm_byte_vec_t = undefined;
    c.wasm_byte_vec_new(&wasm_bytes, wasm_len, mem_data + wasm_ptr);
    defer c.wasm_byte_vec_delete(&wasm_bytes);

    const module = c.wasm_module_new(store, &wasm_bytes) orelse return null;

    var imports_arr = [_]?*c.wasm_extern_t{c.wasm_memory_as_extern(mem)};
    var imports = c.wasm_extern_vec_t{ .size = 1, .data = &imports_arr };

    var trap: ?*c.wasm_trap_t = null;
    const instance = c.wasm_instance_new(store, module, &imports, &trap) orelse {
        c.wasm_module_delete(module);
        if (trap) |t| c.wasm_trap_delete(t);
        return null;
    };

    const block = &jit_blocks[jit_block_count];
    block.* = .{ .module = module, .instance = instance, .exports = undefined, .run = null };
    c.wasm_instance_exports(instance, &block.exports);
    if (block.exports.size > 0) block.run = c.wasm_extern_as_func(block.exports.data[0]);

    defer jit_block_count += 1;
    return @intCast(jit_block_count);
}

/// jit_call(block_id: i32)
/// Runs a previously compiled JIT block.
fn jitCall(args: [*c]const c.wasm_val_vec_t, results: [*c]c.wasm_val_vec_t) callconv(.c) ?*c.wasm_trap_t {
    _ = results;
    const block_id: i32 = args.*.data[0].of.i32;
    if (block_id < 0 or block_id >= jit_block_count) return null;
    const run_fn = jit_blocks[@intCast(block_id)].run orelse return null;

    var call_args = c.wasm_val_vec_t{ .size = 0, .data = null };
    var call_results = c.wasm_val_vec_t{ .size = 0, .data = null };
    const trap = c.wasm_func_call(run_fn, &call_args, &call_results);
    if (trap) |t| {
        // The block aborted part-way: its stores landed but the CPU state it
        // would have written back never did, so the interpreter resumes from
        // whatever the block left behind. `jit_call` has no result channel, so
        // the trap text is the only record that this happened at all.
        var msg: c.wasm_message_t = undefined;
        c.wasm_trap_message(t, &msg);
        defer c.wasm_byte_vec_delete(&msg);
        printErr("Warning: JIT block {d} trapped and did not run to completion: {s}\n", .{
            block_id,
            if (msg.size > 0) messageText(msg) else "(no message)",
        });
        c.wasm_trap_delete(t);
    }
    return null;
}

/// jit_reset_blocks()
/// Releases every compiled block and resets the id counter, so a long
/// session does not exhaust the fixed block table after a cache flush.
fn jitResetBlocks(_: [*c]const c.wasm_val_vec_t, _: [*c]c.wasm_val_vec_t) callconv(.c) ?*c.wasm_trap_t {
    for (jit_blocks[0..jit_block_count]) |*block| block.deinit();
    jit_block_count = 0;
    return null;
}

// Main

// Arguments are host-generated text or a slice of the operator's
// argv/env/wasm diagnostics. printSanitized escapes them, so control bytes in
// a path, env entry, or wasmer message cannot drive the terminal.
const printErr = log.printSanitized;

fn byteSlice(vec: anytype) []const u8 {
    return vec.*.data[0..vec.*.size];
}

/// The text of a trap message, which wasmer hands over NUL-terminated.
fn messageText(msg: c.wasm_message_t) []const u8 {
    return std.mem.sliceTo(byteSlice(&msg), 0);
}

fn printWasmerError() void {
    const len = c.wasmer_last_error_length();
    if (len > 0) {
        var buf: [4096]u8 = undefined;
        const actual: usize = @intCast(c.wasmer_last_error_message(&buf, buf.len));
        if (actual > 0) printErr("wasmer error: {s}\n", .{buf[0 .. actual - 1]});
    }
}

/// Reports a wasmer setup failure and its last error, then exits with status 1.
fn failWasmer(comptime message: []const u8) noreturn {
    printErr("Error: " ++ message ++ "\n", .{});
    printWasmerError();
    std.process.exit(1);
}

/// Wraps `callback` as an import taking `params` and returning `results` i32 values.
fn newI32Func(store: *c.wasm_store_t, params: usize, results: usize, callback: c.wasm_func_callback_t) ?*c.wasm_func_t {
    var vecs: [2]c.wasm_valtype_vec_t = undefined;
    for (&vecs, [_]usize{ params, results }) |*vec, count| {
        c.wasm_valtype_vec_new_uninitialized(vec, count);
        for (0..count) |i| vec.data[i] = c.wasm_valtype_new(c.WASM_I32);
    }
    const functype = c.wasm_functype_new(&vecs[0], &vecs[1]);
    defer c.wasm_functype_delete(functype);
    return c.wasm_func_new(store, functype, callback);
}

/// Preopens each directory in "/" except `cwd`, which already is: Wasmer
/// refuses to start on a repeated directory as well as on a missing one.
fn preopenTopLevel(wasi_config: *c.wasi_config_t, cwd: []const u8) !void {
    const io = runtime.io();
    var root = try std.Io.Dir.openDirAbsolute(io, "/", .{ .iterate = true });
    defer root.close(io);
    var entries = root.iterate();
    while (try entries.next(io)) |entry| {
        // Follows a link such as /bin; a dangling one is skipped.
        const stat = root.statFile(io, entry.name, .{}) catch continue;
        if (stat.kind != .directory) continue;
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "/{s}", .{entry.name}, 0);
        if (std.mem.eql(u8, path, cwd)) continue;
        _ = c.wasi_config_preopen_dir(wasi_config, path);
    }
}

pub fn main(init: std.process.Init) !void {
    runtime.init(init.io, init.gpa, init.minimal.environ);
    const allocator = init.arena.allocator();

    var sys_args = try init.minimal.args.iterateAllocator(allocator);
    defer sys_args.deinit();
    _ = sys_args.next(); // skip argv[0]

    var wasm_path: ?[]const u8 = null;
    var guest_args: std.ArrayList([]const u8) = .empty;
    defer guest_args.deinit(allocator);
    var past_separator = false;

    while (sys_args.next()) |arg| {
        if (!past_separator and wasm_path == null and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            runtime.writeCliOut(
                \\Usage: zine-host [options] <zine.wasm> [args...]
                \\
                \\Run zine.wasm with a native WASM runtime and JIT support.
                \\
                \\Options:
                \\  -h, --help          Show this help message
                \\  -v, --version       Show version information
                \\  --                  Stop processing options; remaining args are passed to the guest
                \\
                \\Arguments:
                \\  zine.wasm           Module to run; every later argument is passed to it
                \\
                \\Environment:
                \\  The host environment is handed to the module unchanged, so the
                \\  ZINE_* settings are read, validated, and listed by the
                \\  module's own --help. This wrapper reads none of them.
                \\
                \\Examples:
                \\  zine-host zine.wasm -- myapp.exe
                \\  zine-host zine.wasm -- --trace myapp.exe
                \\  zine-host zine.wasm --help
                \\
                \\Exit status:
                \\  0  the module ran and reported success
                \\  1  the module could not be loaded or trapped, or the module
                \\     exited with this status
                \\  2  usage error: an unknown option or a missing <zine.wasm>
                \\
            );
            std.process.exit(0);
        }
        if (!past_separator and wasm_path == null and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v"))) {
            runtime.writeCliOut(std.fmt.allocPrint(allocator, "zine-host {s} (optimize={s})\n", .{ version.string, @tagName(builtin.mode) }) catch "zine-host " ++ version.string ++ "\n");
            std.process.exit(0);
        }
        if (!past_separator and wasm_path == null and std.mem.eql(u8, arg, "--")) {
            past_separator = true;
            continue;
        }
        if (wasm_path == null and !past_separator and arg.len > 1 and arg[0] == '-') {
            printErr("Error: unknown option '{s}'.\nTry 'zine-host --help' for more information.\n", .{arg});
            std.process.exit(2);
        }
        if (wasm_path == null) {
            wasm_path = arg;
        } else {
            try guest_args.append(allocator, arg);
        }
    }

    if (wasm_path == null) {
        std.debug.print("{s}", .{"Error: missing required argument <zine.wasm>.\nTry 'zine-host --help' for more information.\n"});
        std.process.exit(2);
    }

    const wasm_file = std.Io.Dir.cwd().openFile(runtime.io(), wasm_path.?, .{}) catch |err| {
        printErr("Error: cannot open '{s}': {s}.\n", .{ wasm_path.?, @errorName(err) });
        std.process.exit(1);
    };
    defer wasm_file.close(runtime.io());
    var file_reader_buf: [4096]u8 = undefined;
    var file_reader = wasm_file.reader(runtime.io(), &file_reader_buf);
    const wasm_data = file_reader.interface.allocRemaining(allocator, .limited(256 * 1024 * 1024)) catch |err| {
        printErr("Error: cannot read '{s}': {s}.\n", .{ wasm_path.?, @errorName(err) });
        std.process.exit(1);
    };
    defer allocator.free(wasm_data);

    const engine = c.wasm_engine_new() orelse {
        printErr("Error: failed to create wasmer engine.\n", .{});
        std.process.exit(1);
    };
    defer c.wasm_engine_delete(engine);

    const store = c.wasm_store_new(engine) orelse {
        printErr("Error: failed to create wasmer store.\n", .{});
        std.process.exit(1);
    };
    defer c.wasm_store_delete(store);
    shared_store = store;

    var wasm_bytes: c.wasm_byte_vec_t = undefined;
    c.wasm_byte_vec_new(&wasm_bytes, wasm_data.len, wasm_data.ptr);
    defer c.wasm_byte_vec_delete(&wasm_bytes);

    const module = c.wasm_module_new(store, &wasm_bytes) orelse failWasmer("failed to compile WASM module.");
    defer c.wasm_module_delete(module);

    const wasi_config = c.wasi_config_new("zine") orelse {
        printErr("Error: failed to create WASI config.\n", .{});
        std.process.exit(1);
    };

    for (guest_args.items) |arg| {
        c.wasi_config_arg(wasi_config, arg.ptr);
    }

    // Inherit stdio and preopen CWD
    c.wasi_config_inherit_stdin(wasi_config);
    c.wasi_config_inherit_stdout(wasi_config);
    c.wasi_config_inherit_stderr(wasi_config);
    // Preopen the current directory for relative paths and every top-level
    // directory for absolute ones. Wasmer preopens "/" itself, as a virtual root
    // that holds only the mounts below it. Adding the host's "/" would repeat the
    // name, and Zig's WASI start-up panics on two preopens of one name.
    {
        var cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
        const cwd: [:0]const u8 = if (std.process.currentPath(runtime.io(), cwd_buf[0 .. cwd_buf.len - 1])) |len| blk: {
            cwd_buf[len] = 0;
            break :blk cwd_buf[0..len :0];
        } else |err| blk: {
            printErr("Warning: cannot read the current directory, preopening '.' instead: {s}.\n", .{@errorName(err)});
            break :blk ".";
        };
        if (std.mem.eql(u8, cwd, "/"))
            _ = c.wasi_config_mapdir(wasi_config, ".", "/")
        else
            _ = c.wasi_config_preopen_dir(wasi_config, cwd);
        preopenTopLevel(wasi_config, cwd) catch |err|
            printErr("Warning: cannot list '/', absolute guest paths may not resolve: {s}.\n", .{@errorName(err)});
    }

    // Inherit environment (wasi_config_env needs null-terminated C strings).
    // A variable that cannot be copied would otherwise vanish from the guest's
    // environment with no trace, which reads as the program misbehaving on a
    // setting the host plainly had.
    const env_iter = init.environ_map;
    var env_it = env_iter.iterator();
    while (env_it.next()) |entry| {
        const kz = std.heap.page_allocator.dupeSentinel(u8, entry.key_ptr.*, 0) catch |err| {
            printErr("Warning: dropping environment variable, cannot copy its name: {s} ({s}).\n", .{ entry.key_ptr.*, @errorName(err) });
            continue;
        };
        const vz = std.heap.page_allocator.dupeSentinel(u8, entry.value_ptr.*, 0) catch |err| {
            printErr("Warning: dropping environment variable, cannot copy its value: {s} ({s}).\n", .{ entry.key_ptr.*, @errorName(err) });
            continue;
        };
        c.wasi_config_env(wasi_config, kz.ptr, vz.ptr);
    }

    const wasi_env = c.wasi_env_new(store, wasi_config) orelse failWasmer("failed to create WASI environment.");
    defer c.wasi_env_delete(wasi_env);

    var import_types: c.wasm_importtype_vec_t = undefined;
    c.wasm_module_imports(module, &import_types);
    defer c.wasm_importtype_vec_delete(&import_types);

    const jit_imports = [_]struct { name: []const u8, func: ?*c.wasm_func_t }{
        .{ .name = "jit_compile", .func = newI32Func(store, 2, 1, &jitCompile) },
        .{ .name = "jit_call", .func = newI32Func(store, 1, 0, &jitCall) },
        .{ .name = "jit_reset_blocks", .func = newI32Func(store, 0, 0, &jitResetBlocks) },
    };

    // Build imports array matching the module's import list.
    // wasi_get_imports FAILS on modules with non-WASI imports (it tries to
    // resolve every import, including our custom "jit" ones), so use
    // wasi_get_unordered_imports instead — it only fills the WASI imports as
    // named externs. We then place them in module-import order and patch in
    // the custom JIT functions.
    var named_imports: c.wasmer_named_extern_vec_t = undefined;
    if (!c.wasi_get_unordered_imports(wasi_env, module, &named_imports)) {
        failWasmer("failed to get WASI imports.");
    }
    // NOTE: named_imports and wasi_imports are deliberately NOT freed here.
    // wasm_instance_new consumes the import externs (the instance owns them
    // and frees them when deleted), and wasi_imports borrows the same extern
    // objects from named_imports — freeing either vector would double-free the
    // shared externs. Both are small arrays; leaking them for the process
    // lifetime is harmless in this one-shot CLI.

    var wasi_imports: c.wasm_extern_vec_t = undefined;
    c.wasm_extern_vec_new_uninitialized(&wasi_imports, import_types.size);

    for (0..import_types.size) |i| {
        const imp = import_types.data[i];
        const module_name = byteSlice(c.wasm_importtype_module(imp));
        const field_name = byteSlice(c.wasm_importtype_name(imp));

        if (std.mem.eql(u8, module_name, "jit")) {
            for (jit_imports) |jit_import| {
                if (std.mem.eql(u8, field_name, jit_import.name)) {
                    wasi_imports.data[i] = c.wasm_func_as_extern(jit_import.func);
                }
            }
            continue;
        }
        for (0..named_imports.size) |j| {
            const named = named_imports.data[j];
            if (std.mem.eql(u8, module_name, byteSlice(c.wasmer_named_extern_module(named))) and
                std.mem.eql(u8, field_name, byteSlice(c.wasmer_named_extern_name(named))))
            {
                wasi_imports.data[i] = @constCast(c.wasmer_named_extern_unwrap(named));
            }
        }
    }

    var trap: ?*c.wasm_trap_t = null;
    const instance = c.wasm_instance_new(store, module, &wasi_imports, &trap) orelse {
        printErr("Error: failed to instantiate WASM module.\n", .{});
        if (trap) |t| {
            var msg: c.wasm_message_t = undefined;
            c.wasm_trap_message(t, &msg);
            if (msg.size > 0) printErr("{s}\n", .{messageText(msg)});
            c.wasm_byte_vec_delete(&msg);
            c.wasm_trap_delete(t);
        }
        printWasmerError();
        std.process.exit(1);
    };
    defer c.wasm_instance_delete(instance);

    // Capture shared memory for JIT blocks. The exports vec is kept alive
    // globally: wasm_extern_as_memory borrows into the extern struct, so the
    // vec must outlive the JIT execution (see shared_exports above).
    c.wasm_instance_exports(instance, &shared_exports);

    for (0..shared_exports.size) |i| {
        if (c.wasm_extern_as_memory(shared_exports.data[i])) |mem| {
            shared_memory = mem;
            break;
        }
    }

    // Initialize WASI (set memory on the env)
    if (!c.wasi_env_initialize_instance(wasi_env, store, instance)) {
        failWasmer("failed to initialize WASI instance.");
    }

    const start_func = c.wasi_get_start_function(instance) orelse failWasmer("no _start function found in WASM module.");

    var start_args = c.wasm_val_vec_t{ .size = 0, .data = null };
    var start_results = c.wasm_val_vec_t{ .size = 0, .data = null };
    const start_trap = c.wasm_func_call(start_func, &start_args, &start_results);

    if (start_trap) |t| {
        var msg: c.wasm_message_t = undefined;
        c.wasm_trap_message(t, &msg);
        var exit_code: ?u8 = null;
        if (msg.size > 0) {
            const s = messageText(msg);
            // wasmer encodes proc_exit as "WASI exited with code: ExitCode::N"
            if (std.mem.find(u8, s, "WASI exited with code") != null) {
                if (std.mem.findScalarLast(u8, s, ':')) |colon| {
                    const num = std.mem.trim(u8, s[colon + 1 ..], " \r\n");
                    exit_code = std.fmt.parseInt(u8, num, 10) catch null;
                }
            }
            if (exit_code == null) printErr("Error: WASM trap: {s}\n", .{s});
        } else {
            printErr("Error: WASM trap.\n", .{});
        }
        c.wasm_byte_vec_delete(&msg);
        c.wasm_trap_delete(t);
        std.process.exit(exit_code orelse 1);
    }

    _ = jitResetBlocks(null, null);
    if (shared_exports.size > 0) {
        c.wasm_extern_vec_delete(&shared_exports);
    }
}
