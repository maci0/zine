//! CLI Spec 0.3 for the native zine entry point.
//! `schema` and `-o` are resolved before log or config init, so the document
//! needs no environment and loads no guest.

const std = @import("std");
const runtime = @import("runtime.zig");
const version = @import("version.zig");

pub const Mode = enum { auto, text, json };
pub var mode: Mode = .auto;

pub fn wantsJson() bool {
    return mode == .json;
}

pub fn usageExit() noreturn {
    if (mode == .json) {
        std.debug.print("{s}", .{"{\"error\":{\"kind\":\"usage\",\"message\":\"invalid arguments\"}}\n"});
    }
    std.process.exit(@as(u8, 2));
}

/// Exit status 1 for a target that could not be started, with the schema's
/// `failure` error object appended in explicit JSON mode, mirroring
/// `usageExit`. A guest exit status is not this error and never comes here.
pub fn failureExit() noreturn {
    if (mode == .json) {
        std.debug.print("{s}", .{"{\"error\":{\"kind\":\"failure\",\"message\":\"target could not be started\"}}\n"});
    }
    std.process.exit(@as(u8, 1));
}

pub fn setMode(value: []const u8) void {
    if (std.mem.eql(u8, value, "auto")) {
        mode = .auto;
    } else if (std.mem.eql(u8, value, "text")) {
        mode = .text;
    } else if (std.mem.eql(u8, value, "json")) {
        mode = .json;
    } else {
        // Keep any previously selected mode: a usage exit in explicit JSON
        // mode ends with the error object, including for a bad --output value.
        std.debug.print("{s}", .{"Error: --output requires auto, text, or json.\nTry 'zine --help' for more information.\n"});
        usageExit();
    }
}

const Cmd = struct {
    name: []const u8,
    description: []const u8,
    effects: []const u8,
    body: []const u8,
};

const cmds = [_]Cmd{
    .{
        .name = "schema",
        .effects = "read_only",
        .description = "Print this CLI Spec document. schema <command> returns the same document filtered to that command.",
        .body = "\"output_kind\":\"opaque\",\"media_type\":\"application/json\"",
    },
    .{
        .name = "version",
        .effects = "read_only",
        .description = "Print the zine version. Invoked with -v or --version. The bare word version is a target name.",
        .body = "\"cardinality\":\"single\",\"output_fields\":[{\"name\":\"version\",\"type\":\"string\",\"description\":\"Release version\"}]",
    },
    .{
        .name = "run",
        .effects = "non_idempotent",
        .description = "Run the target executable. The word run is not typed. zine -- schema runs a file named schema. Guest stdout is unchanged in every output mode. A guest exit status is the process status. A retry is not safe.",
        .body = "\"output_kind\":\"opaque\",\"media_type\":\"application/octet-stream\"",
    },
};

fn selected(name: []const u8, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, name, filter)) return true;
    return name.len > filter.len and std.mem.startsWith(u8, name, filter) and name[filter.len] == ' ';
}

fn render(alloc: std.mem.Allocator, filter: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    try list.appendSlice(alloc, "{\"clispec\":\"0.3\",\"name\":\"zine\",\"version\":\"");
    try list.appendSlice(alloc, version.string);
    try list.appendSlice(alloc, "\",\"description\":\"Run a Win32 PE executable on Linux.\",\"output\":{\"tty\":\"text\",\"piped\":\"text\"},\"global_args\":[{\"name\":\"--output\",\"short\":\"-o\",\"type\":\"string\",\"required\":false,\"description\":\"Before the target. auto stays text when piped. Guest stdout is unchanged.\",\"default\":\"auto\",\"enum\":[\"auto\",\"text\",\"json\"]}],\"commands\":[");
    var count: usize = 0;
    for (cmds) |cmd| {
        if (!selected(cmd.name, filter)) continue;
        if (count != 0) try list.appendSlice(alloc, ",");
        try list.appendSlice(alloc, "{\"name\":\"");
        try list.appendSlice(alloc, cmd.name);
        try list.appendSlice(alloc, "\",\"description\":\"");
        try list.appendSlice(alloc, cmd.description);
        try list.appendSlice(alloc, "\",\"effects\":\"");
        try list.appendSlice(alloc, cmd.effects);
        try list.appendSlice(alloc, "\",");
        try list.appendSlice(alloc, cmd.body);
        try list.appendSlice(alloc, "}");
        count += 1;
    }
    if (count == 0) return error.UnknownPath;
    try list.appendSlice(alloc, "],\"errors\":[{\"kind\":\"usage\",\"exit_code\":2,\"retryable\":false,\"description\":\"The arguments are not valid, or a ZINE_* setting was rejected.\"},{\"kind\":\"failure\",\"exit_code\":1,\"retryable\":false,\"description\":\"The target could not be started. A guest exit status is not this error.\"}]}\n");
    return list.toOwnedSlice(alloc);
}

/// Scan argv for `-o` and `schema` before config init. Schema exits the process.
pub fn prepare(init: std.process.Init) void {
    const alloc = init.arena.allocator();
    var args = init.minimal.args.iterateAllocator(alloc) catch {
        std.debug.print("{s}", .{"Error: failed to read arguments.\nTry 'zine --help' for more information.\n"});
        usageExit();
    };
    defer args.deinit();
    _ = args.next();

    var end_of_options = false;
    var saw_positional = false;
    var saw_schema = false;
    var filt: std.ArrayList(u8) = .empty;
    defer filt.deinit(alloc);

    while (args.next()) |arg| {
        // `-o` is documented before the target, and the main parser stops
        // option handling at the target: guest arguments after it (`-o` as a
        // guest flag) must not be consumed here. `--help`/`--version` exit
        // the main parser at once, so nothing after them is an option either.
        if (saw_positional and !saw_schema) break;
        if (!end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output"))) {
            const value = args.next() orelse {
                std.debug.print("{s}", .{"Error: --output requires auto, text, or json.\nTry 'zine --help' for more information.\n"});
                usageExit();
            };
            setMode(value);
            continue;
        }
        if (!end_of_options and std.mem.startsWith(u8, arg, "--output=")) {
            setMode(arg["--output=".len..]);
            continue;
        }
        if (!end_of_options and std.mem.eql(u8, arg, "--argv0")) {
            _ = args.next();
            continue;
        }
        if (!end_of_options and std.mem.startsWith(u8, arg, "--argv0=")) continue;
        if (!end_of_options and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            if (saw_schema) {
                runtime.writeCliOut("usage: zine schema [command]\n");
                std.process.exit(0);
            }
            break;
        }
        if (!end_of_options and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v"))) {
            if (saw_schema) {
                std.debug.print("{s}", .{"Error: unknown option.\nTry 'zine --help' for more information.\n"});
                usageExit();
            }
            break;
        }
        if (!end_of_options and arg.len > 1 and arg[0] == '-') {
            if (saw_schema) {
                std.debug.print("{s}", .{"Error: unknown option.\nTry 'zine --help' for more information.\n"});
                usageExit();
            }
            continue;
        }
        if (!end_of_options and !saw_positional and std.mem.eql(u8, arg, "schema")) {
            saw_schema = true;
            saw_positional = true;
            continue;
        }
        if (saw_schema) {
            if (filt.items.len != 0) filt.append(alloc, ' ') catch usageExit();
            filt.appendSlice(alloc, arg) catch usageExit();
            continue;
        }
        saw_positional = true;
    }

    if (!saw_schema) return;
    const doc = render(alloc, filt.items) catch {
        std.debug.print("{s}", .{"unknown command path\n"});
        usageExit();
    };
    runtime.writeCliOut(doc);
    std.process.exit(0);
}

test "schema selection keeps an exact command name" {
    try std.testing.expect(selected("run", ""));
    try std.testing.expect(selected("run", "run"));
    try std.testing.expect(!selected("run", "schema"));
    try std.testing.expect(!selected("schema", "sche"));
    // A filter longer than the name, a prefix without the space separator,
    // and a name that merely starts with the filter all miss; only an exact
    // name or a space-separated subpath selects.
    try std.testing.expect(!selected("run", "runx"));
    try std.testing.expect(!selected("run", "ru"));
    try std.testing.expect(selected("run extra", "run"));
    try std.testing.expect(!selected("runx", "run"));
    try std.testing.expect(selected("schema", "schema"));
}

test "render rejects an unknown command path instead of emitting an empty document" {
    // prepare() maps UnknownPath to a usage exit; a render that emitted
    // `"commands":[]` would exit 0 with a useless document, so the error
    // is the contract, not just the filter.
    try std.testing.expectError(error.UnknownPath, render(std.testing.allocator, "bogus"));
    try std.testing.expectError(error.UnknownPath, render(std.testing.allocator, "sche"));
}

test "render emits schema-filtered commands and the shared envelope" {
    const alloc = std.testing.allocator;
    const only_schema = try render(alloc, "schema");
    defer alloc.free(only_schema);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, only_schema, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("0.3", root.get("clispec").?.string);
    try std.testing.expectEqualStrings("zine", root.get("name").?.string);
    const commands = root.get("commands").?.array;
    try std.testing.expectEqual(@as(usize, 1), commands.items.len);
    try std.testing.expectEqualStrings("schema", commands.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("read_only", commands.items[0].object.get("effects").?.string);
    const errors = root.get("errors").?.array;
    try std.testing.expectEqual(@as(usize, 2), errors.items.len);
    try std.testing.expectEqualStrings("usage", errors.items[0].object.get("kind").?.string);
    try std.testing.expectEqualStrings("failure", errors.items[1].object.get("kind").?.string);

    const all = try render(alloc, "");
    defer alloc.free(all);
    var parsed_all = try std.json.parseFromSlice(std.json.Value, alloc, all, .{});
    defer parsed_all.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed_all.value.object.get("commands").?.array.items.len);
}
