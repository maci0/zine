//! Windows batch file (.bat / .cmd) parser and environment manager.
//!
//! Provides variable expansion (%VAR%, %0-%9, %~dp0) and a simplified
//! interpreter for SET, CALL, and IF statements used in MSVC toolchain
//! batch scripts (e.g. VCVARS32.BAT).

const std = @import("std");
const runtime = @import("runtime.zig");
const log = @import("log.zig");
const path_utils = @import("path_utils.zig");
const text_utils = @import("text_utils.zig");

/// Longest `%~dp0` string `scriptDir` builds, including the drive prefix.
const max_script_dir_len = 1024;

/// CALLs that may nest. A script that calls itself would otherwise end in a
/// host stack overflow; cmd.exe stops such a script as well.
const max_call_depth = 16;

/// Whether `path` names a batch script, by suffix case-insensitively:
/// ".Bat"/".cMd" are batch files too.
pub fn isBatchFile(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".bat") or
        std.ascii.endsWithIgnoreCase(path, ".cmd");
}

const CaseInsensitiveNameContext = struct {
    pub fn hash(_: @This(), s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        if (text_utils.isPureAscii(s)) {
            h.update(&.{1}); // valid UTF-8 domain
            var buf: [64]u8 = undefined;
            var i: usize = 0;
            while (i < s.len) {
                const n = @min(buf.len, s.len - i);
                for (0..n) |j| buf[j] = std.ascii.toLower(s[i + j]);
                h.update(buf[0..n]);
                i += n;
            }
            return h.final();
        }
        const is_utf8 = (std.unicode.Utf8View.init(s) catch null) != null;
        h.update(&.{if (is_utf8) @as(u8, 1) else @as(u8, 0)});
        var fold_buf: [512]u8 = undefined;
        const folded = text_utils.foldKeyUtf8(s, &fold_buf);
        h.update(folded);
        return h.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        if (text_utils.isPureAscii(a) and text_utils.isPureAscii(b)) {
            return std.ascii.eqlIgnoreCase(a, b);
        }
        const a_utf8 = (std.unicode.Utf8View.init(a) catch null) != null;
        const b_utf8 = (std.unicode.Utf8View.init(b) catch null) != null;
        if (a_utf8 != b_utf8) return false;
        return text_utils.eqlIgnoreCaseName(a, b);
    }
};

pub const EnvMap = std.HashMap([]const u8, []const u8, CaseInsensitiveNameContext, std.hash_map.default_max_load_percentage);

pub const BatEnv = struct {
    allocator: std.mem.Allocator,
    env: EnvMap,
    /// Arena owning variable keys and values inserted via `setVariable`;
    /// lazily initialized so struct-literal callers (fuzz harness, tests) work.
    arena: ?std.heap.ArenaAllocator = null,
    /// Reusable scratch buffer for line expansions in `runScript`.
    expand_buf: std.ArrayList(u8) = .empty,
    /// How many CALLs led to the script that runs now.
    call_depth: u8 = 0,

    /// Initializes a new batch environment.
    pub fn init(allocator: std.mem.Allocator) !BatEnv {
        var self = BatEnv{
            .allocator = allocator,
            .env = EnvMap.init(allocator),
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.deinit();

        const env_block = runtime.environ().block;
        if (comptime @TypeOf(env_block) == std.process.Environ.PosixBlock) {
            // Walk the host POSIX envp directly without an intermediate Environ.Map.
            try self.env.ensureTotalCapacity(@intCast(@min(env_block.slice.len +| 1, std.math.maxInt(u32))));
            for (env_block.slice) |entry_opt| {
                const entry = std.mem.span(entry_opt orelse continue);
                const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
                try self.setVariable(entry[0..eq], entry[eq + 1 ..]);
            }
        } else {
            var it = runtime.environ().createMap(allocator) catch |e| {
                log.err("bat: failed to load environment: {}", .{e});
                return e;
            };
            defer it.deinit();

            var env_it = it.iterator();
            while (env_it.next()) |entry| {
                try self.setVariable(entry.key_ptr.*, entry.value_ptr.*);
            }
        }

        // Default MSVC environment expectations
        try self.setVariable("OS", "Windows_NT");
        return self;
    }

    /// Frees all resources associated with the batch environment.
    pub fn deinit(self: *BatEnv) void {
        self.expand_buf.deinit(self.allocator);
        self.env.deinit();
        if (self.arena) |*arena| arena.deinit();
    }

    fn setVariable(self: *BatEnv, name: []const u8, value: []const u8) !void {
        if (value.len == 0) {
            self.removeVariable(name);
            return;
        }
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(self.allocator);
        const arena_alloc = self.arena.?.allocator();
        const value_copy = try arena_alloc.dupe(u8, value);
        // One entry per variable however it was cased when set: reuse the
        // existing key (matched case-insensitively by EnvMap) instead of
        // leaving a second, differently-cased entry for buildEnvp to emit twice.
        if (self.env.getEntry(name)) |entry| {
            entry.value_ptr.* = value_copy;
            return;
        }
        const key_copy = try arena_alloc.dupe(u8, name);
        try self.env.put(key_copy, value_copy);
    }

    /// Removes a variable. Matching is folded like expansion, so `set Path=`
    /// removes a `PATH` entry. Backing bytes are released with `self.arena`.
    fn removeVariable(self: *BatEnv, name: []const u8) void {
        _ = self.env.remove(name);
    }

    /// Expands `%...%` references in `input`. Returns `input` unchanged (zero
    /// allocations/copies) when it contains no `%`; otherwise writes into
    /// `self.expand_buf` and returns its slice (valid until the next expansion).
    fn expandIntoBuf(self: *BatEnv, input: []const u8, args: [][]const u8, current_bat_dir: []const u8) error{OutOfMemory}![]const u8 {
        if (std.mem.findScalar(u8, input, '%') == null) return input;
        self.expand_buf.clearRetainingCapacity();
        try self.expand_buf.ensureTotalCapacity(self.allocator, input.len);

        var i: usize = 0;
        while (i < input.len) {
            const pct = std.mem.findScalarPos(u8, input, i, '%') orelse {
                try self.expand_buf.appendSlice(self.allocator, input[i..]);
                break;
            };
            if (pct > i) {
                try self.expand_buf.appendSlice(self.allocator, input[i..pct]);
                i = pct;
            }
            if (i + 1 < input.len and input[i + 1] == '*') {
                for (args, 0..) |arg, arg_idx| {
                    if (arg_idx == 0) continue;
                    if (arg_idx > 1) try self.expand_buf.append(self.allocator, ' ');
                    try self.expand_buf.appendSlice(self.allocator, arg);
                }
                i += 2;
                continue;
            }

            if (i + 1 < input.len and input[i + 1] >= '0' and input[i + 1] <= '9') {
                const arg_idx = input[i + 1] - '0';
                if (arg_idx < args.len) {
                    try self.expand_buf.appendSlice(self.allocator, args[arg_idx]);
                }
                i += 2;
                continue;
            }

            if (i + 5 <= input.len and std.mem.eql(u8, input[i .. i + 5], "%~dp0")) {
                try self.expand_buf.appendSlice(self.allocator, current_bat_dir);
                try self.expand_buf.append(self.allocator, '\\');
                i += 5;
                continue;
            }

            if (std.mem.findScalarPos(u8, input, i + 1, '%')) |end_idx| {
                const var_name = input[i + 1 .. end_idx];
                if (self.env.get(var_name)) |val| {
                    try self.expand_buf.appendSlice(self.allocator, val);
                }
                // Windows batch expands undefined variables to empty string
                i = end_idx + 1;
                continue;
            }
            try self.expand_buf.append(self.allocator, input[i]);
            i += 1;
        }

        return self.expand_buf.items;
    }

    fn expand(self: *BatEnv, input: []const u8, args: [][]const u8, current_bat_dir: []const u8) ![]const u8 {
        const expanded = try self.expandIntoBuf(input, args, current_bat_dir);
        return try self.allocator.dupe(u8, expanded);
    }

    /// Concrete error set for mutually recursive `parseFile` / `runScript`.
    pub const Error = error{
        OutOfMemory,
        NameTooLong,
        BatchRecursion,
        StreamTooLong,
        ReadFailed,
    } || std.Io.File.OpenError || std.Io.Dir.RealPathError;

    /// Parses a Windows batch file and returns the final command to execute,
    /// or null when the file defines no runnable command. This is a simplified
    /// interpreter that handles SET and CALL. Reporting a bad path is the
    /// caller's job, so an unreadable file is returned as an error.
    pub fn parseFile(self: *BatEnv, bat_path: []const u8, args: [][]const u8) Error!?[][]const u8 {
        const open_path = if (path_utils.hasDriveLetter(bat_path)) bat_path[2..] else bat_path;
        const io = runtime.io();
        var file = try path_utils.openHostFile(open_path);
        defer file.close(io);

        // Read the entire file into a string
        var reader_buf: [4096]u8 = undefined;
        var file_reader = file.reader(io, &reader_buf);
        const file_content = try file_reader.interface.allocRemaining(self.allocator, .limited(10 * 1024 * 1024));
        defer self.allocator.free(file_content);

        // Resolve absolute dir of the bat file for %~dp0
        const abs_path = try path_utils.absoluteHostPath(open_path, self.allocator);
        defer self.allocator.free(abs_path);

        const parent_dir = std.fs.path.dirname(abs_path) orelse ".";
        const win_parent_dir_c = try self.scriptDir(parent_dir);
        defer self.allocator.free(win_parent_dir_c);

        return self.runScript(file_content, win_parent_dir_c, args);
    }

    /// The Windows-form directory `%~dp0` expands to, from the POSIX directory
    /// the batch file was read from. A host without realpath (WASI) reports the
    /// path as spelled, so a relative one arrives without a leading separator;
    /// "C:sub" would name the drive-relative path rather than a directory on
    /// the drive, and the separator is what tells them apart.
    fn scriptDir(self: *BatEnv, parent_dir: []const u8) ![]u8 {
        var buf: [max_script_dir_len]u8 = undefined;
        const lead: []const u8 = if (parent_dir.len > 0 and parent_dir[0] == '/') "C:" else "C:\\";
        const out = std.mem.print(&buf, "{s}{s}", .{ lead, parent_dir }) catch return error.NameTooLong;
        std.mem.replaceScalar(u8, out, '/', '\\');
        return self.allocator.dupe(u8, out);
    }

    /// Interprets a batch script already in memory, which is what
    /// `parseFile` hands over after reading the file and resolving `%~dp0`.
    /// The fuzz harness under `src/fuzz` drives this entry point, which needs
    /// no filesystem. `script_dir` is the Windows-style, drive-prefixed
    /// directory `%~dp0` expands to. The returned argument list is owned by the
    /// caller.
    pub fn runScript(self: *BatEnv, script: []const u8, script_dir: []const u8, args: [][]const u8) Error!?[][]const u8 {
        var line_it = std.mem.splitScalar(u8, script, '\n');

        while (line_it.next()) |raw_line| {
            // The command line leaves this function as C strings, so a line
            // ends at its first NUL, the way the string handed to the
            // launcher would. Keeping the rest of the line would put a NUL
            // inside an argument and truncate it.
            const unterminated = std.mem.trim(u8, raw_line, " \r\t");
            const line = unterminated[0 .. std.mem.findScalar(u8, unterminated, 0) orelse unterminated.len];
            if (line.len == 0) continue;

            // A batch keyword counts only as a whole command word: `remark.exe`
            // is a program, not REM, and a bare `echo`/`rem` is the keyword
            // with no arguments. `@` suppresses echoing the line, so `@rem`
            // and `@echo` are the same keywords with the prefix.
            const body = if (line[0] == '@') line[1..] else line;
            if (startsWithWord(body, "echo", " \t.") or startsWithWord(body, "rem", " \t")) continue;
            // A label, or the "::" old scripts write comments with.
            if (line[0] == ':') continue;

            var cmd_line = try self.expandIntoBuf(line, args, script_dir);

            // Handle "if" conditions
            if (std.ascii.startsWithIgnoreCase(cmd_line, "if ")) {
                cmd_line = std.mem.trimStart(u8, cmd_line[3..], " \t");
                var is_not = false;
                if (std.ascii.startsWithIgnoreCase(cmd_line, "not ")) {
                    is_not = true;
                    cmd_line = std.mem.trimStart(u8, cmd_line[4..], " \t");
                }

                if (splitQuoted(cmd_line)) |lhs| {
                    const operator = std.mem.trimStart(u8, lhs.rest, " \t");
                    if (std.mem.startsWith(u8, operator, "==")) {
                        if (splitQuoted(std.mem.trimStart(u8, operator[2..], " \t"))) |rhs| {
                            if (text_utils.eqlIgnoreCaseName(lhs.text, rhs.text) == is_not) continue;
                            cmd_line = std.mem.trimStart(u8, rhs.rest, " \t");
                        }
                    }
                }
            }

            if (std.ascii.startsWithIgnoreCase(cmd_line, "set ")) {
                const assign = std.mem.trimStart(u8, cmd_line[4..], " \t");
                if (std.mem.findScalar(u8, assign, '=')) |eq_idx| {
                    const key = std.mem.trim(u8, assign[0..eq_idx], " \t");
                    const val = std.mem.trim(u8, assign[eq_idx + 1 ..], " \t");

                    // Windows SET can just unset variable if value is empty
                    try self.setVariable(key, val);
                }
                continue;
            }

            if (std.ascii.startsWithIgnoreCase(cmd_line, "call ")) {
                var call_target = std.mem.trimStart(u8, cmd_line[5..], " \t");
                if (call_target.len == 0) continue;
                if (self.call_depth == max_call_depth) return error.BatchRecursion;
                self.call_depth += 1;
                defer self.call_depth -= 1;
                if (splitQuoted(call_target)) |quoted| call_target = quoted.text;

                // The CALL target is script (guest) text, so it anchors in
                // drive_c/ like every other guest path instead of resolving
                // verbatim against the host working directory: a target of
                // `..\..\secret.bat` (or an absolute host path) must not
                // read a host file outside the sandbox. parseFile keeps its
                // host-path contract for the operator's own .bat argument.
                var host_buf: [1024]u8 = undefined;
                const host_len = path_utils.toHostPath(call_target, &host_buf);
                if (host_len == 0) continue;

                // cmd.exe runs the called script but launches the calling
                // script's own final command, so the result is not what this
                // run executes. It is still owned here, and a CALL inside a
                // loop would otherwise leak the called script's argv on every
                // pass.
                if (try self.parseFile(host_buf[0..host_len], &[_][]const u8{})) |argv| {
                    for (argv) |arg| self.allocator.free(arg);
                    self.allocator.free(argv);
                }
                continue;
            }

            // Unrecognized command: treat as the final executable invocation.
            // Split by whitespace with basic quote stripping.
            var final_args: std.ArrayList([]const u8) = .empty;
            defer final_args.deinit(self.allocator);
            var it = std.mem.tokenizeAny(u8, cmd_line, " \t");
            while (it.next()) |token| {
                const quoted = token.len >= 2 and token[0] == '"' and token[token.len - 1] == '"';
                const arg = if (quoted) token[1 .. token.len - 1] else token;
                try final_args.append(self.allocator, try self.allocator.dupe(u8, arg));
            }
            // A quoted empty first token names no program, so the line runs
            // nothing and the next candidate line is still the one to run.
            if (final_args.items.len > 0 and final_args.items[0].len == 0) {
                for (final_args.items) |arg| self.allocator.free(arg);
                final_args.clearRetainingCapacity();
                continue;
            }
            if (final_args.items.len > 0) {
                return try final_args.toOwnedSlice(self.allocator);
            }
        }

        return null;
    }

    /// Builds an environment vector (envp) from the current batch environment. The caller sorts it with the rest of the
    /// environment block setup.
    pub fn buildEnvp(self: *BatEnv) !?[*]?[*:0]u8 {
        var envp_list: std.ArrayList(?[*:0]u8) = .empty;
        errdefer {
            for (envp_list.items) |item| {
                if (item) |ptr| self.allocator.free(std.mem.span(ptr));
            }
            envp_list.deinit(self.allocator);
        }
        try envp_list.ensureTotalCapacity(self.allocator, self.env.count() + 1);
        var it = self.env.iterator();
        while (it.next()) |entry| {
            const strZ = try self.allocator.printSentinel("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
            try envp_list.append(self.allocator, strZ.ptr);
        }

        try envp_list.append(self.allocator, null);
        return (try envp_list.toOwnedSlice(self.allocator)).ptr;
    }
};

/// Whether `line` is `word` in any case, alone or followed by one of `ends`.
fn startsWithWord(line: []const u8, word: []const u8, ends: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(line, word) and
        (line.len == word.len or std.mem.findScalar(u8, ends, line[word.len]) != null);
}

/// The quoted string `text` starts with and what follows it, or null.
fn splitQuoted(text: []const u8) ?struct { text: []const u8, rest: []const u8 } {
    if (text.len == 0 or text[0] != '"') return null;
    const end = std.mem.findScalarPos(u8, text, 1, '"') orelse return null;
    return .{ .text = text[1..end], .rest = text[end + 1 ..] };
}

// Tests

const testing = std.testing;

fn testBatEnv() BatEnv {
    return .{
        .allocator = testing.allocator,
        .env = EnvMap.init(testing.allocator),
    };
}

test "isBatchFile folds every case of the suffix" {
    try testing.expect(isBatchFile("vcvars32.bat"));
    try testing.expect(isBatchFile("VCVARS32.BAT"));
    try testing.expect(isBatchFile("setup.Bat"));
    try testing.expect(isBatchFile("setup.cMd"));
    try testing.expect(!isBatchFile("game.exe"));
    try testing.expect(!isBatchFile("notes.bat.txt"));
    try testing.expect(!isBatchFile("bat"));
}

test "expand: literal text passes through" {
    var bat = testBatEnv();
    defer bat.deinit();

    const result = try bat.expand("hello world", &.{}, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello world", result);
}

test "expand: ordinal args %0-%9" {
    var bat = testBatEnv();
    defer bat.deinit();

    var args = [_][]const u8{ "script.bat", "arg1", "arg2" };
    const result = try bat.expand("%0 %1 %2", &args, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("script.bat arg1 arg2", result);
}

test "expand: %* expands all args after %0" {
    var bat = testBatEnv();
    defer bat.deinit();

    var args = [_][]const u8{ "cmd.bat", "first", "second", "third" };
    const result = try bat.expand("echo %*", &args, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("echo first second third", result);
}

test "expand: %* with no extra args" {
    var bat = testBatEnv();
    defer bat.deinit();

    var args = [_][]const u8{"cmd.bat"};
    const result = try bat.expand("echo %*", &args, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("echo ", result);
}

test "expand: environment variable" {
    var bat = testBatEnv();
    defer bat.deinit();
    try bat.setVariable("FOO", "bar");

    const result = try bat.expand("value=%FOO%", &.{}, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("value=bar", result);
}

test "expand: env var case insensitive" {
    var bat = testBatEnv();
    defer bat.deinit();
    try bat.setVariable("MyVar", "hello");

    const result = try bat.expand("%myvar%", &.{}, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello", result);
}

test "expand: undefined env var expands to empty" {
    var bat = testBatEnv();
    defer bat.deinit();

    const result = try bat.expand("x%UNDEFINED%y", &.{}, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("xy", result);
}

test "expand: %~dp0 expands to bat dir with backslash" {
    var bat = testBatEnv();
    defer bat.deinit();

    const result = try bat.expand("%~dp0file.exe", &.{}, "C:\\tools");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("C:\\tools\\file.exe", result);
}

test "expand: out of range ordinal arg" {
    var bat = testBatEnv();
    defer bat.deinit();

    var args = [_][]const u8{"only_one"};
    const result = try bat.expand("%1", &args, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("", result);
}

test "parseFile: state machine and env tracking" {
    var bat = testBatEnv();
    defer bat.deinit();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const bat_name = "test_script.bat";
    const bat_content =
        \\@echo off
        \\set TEST_VAR=old
        \\set TEST_VAR=123
        \\set REMOVED_VAR=value
        \\set REMOVED_VAR=
        \\if "%TEST_VAR%"=="123" set COND_VAR=success
        \\if not "%TEST_VAR%"=="456" set NOT_VAR=yes
        \\final_target.exe "arg1"
    ;
    const test_io = runtime.io();
    try tmp_dir.dir.writeFile(test_io, .{ .sub_path = bat_name, .data = bat_content });

    const abs_path = try tmp_dir.dir.realPathFileAlloc(test_io, bat_name, testing.allocator);
    defer testing.allocator.free(abs_path);

    const final_args = try bat.parseFile(abs_path, &[_][]const u8{});
    defer if (final_args) |args| {
        for (args) |arg| testing.allocator.free(arg);
        testing.allocator.free(args);
    };

    try testing.expect(final_args != null);
    try testing.expectEqual(@as(usize, 2), final_args.?.len);
    try testing.expectEqualStrings("final_target.exe", final_args.?[0]);
    try testing.expectEqualStrings("arg1", final_args.?[1]);

    const test_var = bat.env.get("TEST_VAR");
    try testing.expect(test_var != null);
    try testing.expectEqualStrings("123", test_var.?);

    try testing.expect(bat.env.get("REMOVED_VAR") == null);

    const cond_var = bat.env.get("COND_VAR");
    try testing.expect(cond_var != null);
    try testing.expectEqualStrings("success", cond_var.?);

    const not_var = bat.env.get("NOT_VAR");
    try testing.expect(not_var != null);
    try testing.expectEqualStrings("yes", not_var.?);
}

// The %~dp0 of a batch file reached by a path relative to the working
// directory. A host without realpath (WASI) has no absolute path to report,
// and the drive-relative spelling is what such a path expands to there.
test "scriptDir: a relative POSIX directory becomes C:\\, not C:" {
    var bat = testBatEnv();
    defer bat.deinit();

    const absolute = try bat.scriptDir("/usr/local/bin");
    defer testing.allocator.free(absolute);
    try testing.expectEqualStrings("C:\\usr\\local\\bin", absolute);

    const relative = try bat.scriptDir("sub");
    defer testing.allocator.free(relative);
    try testing.expectEqualStrings("C:\\sub", relative);

    const bare = try bat.scriptDir(".");
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings("C:\\.", bare);
}

test "parseFile: empty expansion of if/call lines does not crash" {
    var bat = testBatEnv();
    defer bat.deinit();

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // %UNDEF% expands to an empty string, leaving bare "if " / "call "
    // commands, which must not index past the end of the line.
    const bat_content =
        \\if %UNDEF%
        \\call %UNDEF%
        \\final_target.exe
    ;
    const test_io = runtime.io();
    try tmp_dir.dir.writeFile(test_io, .{ .sub_path = "empty_expand.bat", .data = bat_content });

    const abs_path = try tmp_dir.dir.realPathFileAlloc(test_io, "empty_expand.bat", testing.allocator);
    defer testing.allocator.free(abs_path);

    const final_args = try bat.parseFile(abs_path, &[_][]const u8{});
    defer if (final_args) |args| {
        for (args) |arg| testing.allocator.free(arg);
        testing.allocator.free(args);
    };

    try testing.expect(final_args != null);
    try testing.expectEqual(@as(usize, 1), final_args.?.len);
    try testing.expectEqualStrings("final_target.exe", final_args.?[0]);
}

test "runScript: a NUL ends the line, as the C string it becomes would" {
    var bat = testBatEnv();
    defer bat.deinit();

    // The NUL would otherwise reach the argv, where it truncates the
    // argument; ending the line instead drops the rest of it.
    const final_args = try bat.runScript("cl.exe /nolog\x00o", "C:\\bat", &.{});
    defer if (final_args) |args| {
        for (args) |arg| testing.allocator.free(arg);
        testing.allocator.free(args);
    };

    try testing.expectEqual(@as(usize, 2), final_args.?.len);
    try testing.expectEqualStrings("cl.exe", final_args.?[0]);
    try testing.expectEqualStrings("/nolog", final_args.?[1]);
}

test "runScript: a quoted empty program name runs nothing" {
    var bat = testBatEnv();
    defer bat.deinit();

    const final_args = try bat.runScript("\"\"" ++ "\r\nfinal_target.exe\r\n", "C:\\bat", &.{});
    defer if (final_args) |args| {
        for (args) |arg| testing.allocator.free(arg);
        testing.allocator.free(args);
    };

    try testing.expectEqual(@as(usize, 1), final_args.?.len);
    try testing.expectEqualStrings("final_target.exe", final_args.?[0]);
}

test "runScript: remark.exe is a program, bare echo/rem are keywords" {
    var bat = testBatEnv();
    defer bat.deinit();

    const remark = try bat.runScript("remark.exe arg\r\n", "C:\\bat", &.{});
    defer if (remark) |args| {
        for (args) |arg| testing.allocator.free(arg);
        testing.allocator.free(args);
    };
    try testing.expectEqualStrings("remark.exe", remark.?[0]);

    const bare = try bat.runScript("echo\r\n@rem note\r\nrem\r\nfinal_target.exe\r\n", "C:\\bat", &.{});
    defer if (bare) |args| {
        for (args) |arg| testing.allocator.free(arg);
        testing.allocator.free(args);
    };
    try testing.expectEqual(@as(usize, 1), bare.?.len);
    try testing.expectEqualStrings("final_target.exe", bare.?[0]);
}

test "runScript: labels and :: comments run nothing" {
    var env = testBatEnv();
    defer env.deinit();
    const argv = (try env.runScript(":: build\n:start\nREM\tnote\nECHO.\nprog.exe", "C:\\", &.{})).?;
    defer testing.allocator.free(argv);
    defer for (argv) |arg| testing.allocator.free(arg);
    try testing.expectEqualStrings("prog.exe", argv[0]);
}

test "runScript: a script that calls itself ends" {
    var env = testBatEnv();
    defer env.deinit();
    env.call_depth = max_call_depth;
    try testing.expectError(error.BatchRecursion, env.runScript("call self.bat", "C:\\", &.{}));
}

test "expandIntoBuf: literal lines without percent perform zero allocations" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var env = BatEnv{
        .allocator = failing.allocator(),
        .env = EnvMap.init(failing.allocator()),
    };
    defer env.deinit();
    const input = "cl.exe /nologo /O2 main.c";
    const expanded = try env.expandIntoBuf(input, &.{}, "C:\\bat");
    try testing.expectEqual(input.ptr, expanded.ptr);
    try testing.expectEqualStrings(input, expanded);
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
}
