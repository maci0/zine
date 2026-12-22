//! Windows batch file (.bat / .cmd) parser and environment manager.
//!
//! Provides variable expansion (%VAR%, %0–9, %~dp0) and a simplified
//! interpreter for SET, CALL, and IF statements used in MSVC toolchain
//! batch scripts (e.g. VCVARS32.BAT).

const std = @import("std");
const runtime = @import("runtime.zig");
const log = @import("log.zig");
const path_utils = @import("path_utils.zig");
const text_utils = @import("text_utils.zig");

/// Longest `%~dp0` string `scriptDir` builds, including the drive prefix.
const max_script_dir_len = 1024;

/// Whether `path` names a batch script, by suffix case-insensitively:
/// ".Bat"/".cMd" are batch files too, and testing only the all-lower and
/// all-upper spellings let a mixed-case name fall through to the PE loader.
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

    /// Initializes a new batch environment.
    pub fn init(allocator: std.mem.Allocator) !BatEnv {
        var self = BatEnv{
            .allocator = allocator,
            .env = EnvMap.init(allocator),
        };
        errdefer self.deinit();
        // Load initial env
        var it = runtime.environ().createMap(allocator) catch |e| {
            log.err("bat: failed to load environment: {}", .{e});
            return e;
        };
        defer it.deinit();

        var env_it = it.iterator();
        while (env_it.next()) |entry| {
            try self.setVariable(entry.key_ptr.*, entry.value_ptr.*);
        }

        // Default MSVC environment expectations
        try self.setVariable("OS", "Windows_NT");
        return self;
    }

    /// Frees all resources associated with the batch environment.
    pub fn deinit(self: *BatEnv) void {
        var it = self.env.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.env.deinit();
    }

    fn setVariable(self: *BatEnv, name: []const u8, value: []const u8) !void {
        if (value.len == 0) {
            self.removeVariable(name);
            return;
        }
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        // One entry per variable however it was cased when set: reuse the
        // existing key (matched case-insensitively by EnvMap) instead of
        // leaving a second, differently-cased entry for buildEnvp to emit twice.
        if (self.env.getEntry(name)) |entry| {
            self.allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = value_copy;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key_copy);
        try self.env.put(key_copy, value_copy);
    }

    /// Removes a variable, freeing its owned key and value. Matching is
    /// folded like expansion, so `set Path=` removes a `PATH` entry.
    fn removeVariable(self: *BatEnv, name: []const u8) void {
        if (self.env.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
        }
    }

    fn expand(self: *BatEnv, input: []const u8, args: [][]const u8, current_bat_dir: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        try out.ensureTotalCapacity(self.allocator, input.len);

        var i: usize = 0;
        while (i < input.len) {
            const pct = std.mem.findScalarPos(u8, input, i, '%') orelse {
                try out.appendSlice(self.allocator, input[i..]);
                break;
            };
            if (pct > i) {
                try out.appendSlice(self.allocator, input[i..pct]);
                i = pct;
            }
            if (i + 1 < input.len and input[i + 1] == '*') {
                var first = true;
                if (args.len > 1) {
                    for (args[1..]) |arg| {
                        if (!first) try out.append(self.allocator, ' ');
                        try out.appendSlice(self.allocator, arg);
                        first = false;
                    }
                }
                i += 2;
                continue;
            }

            if (i + 1 < input.len and input[i + 1] >= '0' and input[i + 1] <= '9') {
                const arg_idx = input[i + 1] - '0';
                if (arg_idx < args.len) {
                    try out.appendSlice(self.allocator, args[arg_idx]);
                }
                i += 2;
                continue;
            }

            if (i + 5 <= input.len and std.mem.eql(u8, input[i .. i + 5], "%~dp0")) {
                try out.appendSlice(self.allocator, current_bat_dir);
                try out.append(self.allocator, '\\');
                i += 5;
                continue;
            }

            if (std.mem.findScalarPos(u8, input, i + 1, '%')) |end_idx| {
                const var_name = input[i + 1 .. end_idx];
                if (self.env.get(var_name)) |val| {
                    try out.appendSlice(self.allocator, val);
                }
                // Windows batch expands undefined variables to empty string
                i = end_idx + 1;
                continue;
            }
            try out.append(self.allocator, input[i]);
            i += 1;
        }

        return try out.toOwnedSlice(self.allocator);
    }

    /// Parses a Windows batch file and returns the final command to execute,
    /// or null when the file defines no runnable command. This is a simplified
    /// interpreter that handles SET and CALL. Reporting a bad path is the
    /// caller's job, so an unreadable file is returned as an error.
    /// The error set is spelled out because `parseFile` and `runScript`
    /// call each other through CALL, which an inferred set cannot resolve.
    pub fn parseFile(self: *BatEnv, bat_path: []const u8, args: [][]const u8) anyerror!?[][]const u8 {
        var open_path = bat_path;
        if (open_path.len >= 2 and open_path[1] == ':' and std.ascii.isAlphabetic(open_path[0])) {
            open_path = open_path[2..];
        }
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
        const total = lead.len + parent_dir.len;
        if (total > buf.len) return error.NameTooLong;
        const out = std.mem.print(buf[0..total], "{s}{s}", .{ lead, parent_dir }) catch return error.NameTooLong;
        std.mem.replaceScalar(u8, out, '/', '\\');
        return self.allocator.dupe(u8, out);
    }

    /// Interprets a batch script already in memory, which is what
    /// `parseFile` hands over after reading the file and resolving `%~dp0`.
    /// Kept separate so the interpreter is reachable without touching the
    /// filesystem: the fuzz harness under `src/fuzz` drives this entry point.
    /// `script_dir` is the Windows-style, drive-prefixed directory `%~dp0`
    /// expands to. The returned argument list is owned by the caller.
    pub fn runScript(self: *BatEnv, script: []const u8, script_dir: []const u8, args: [][]const u8) anyerror!?[][]const u8 {
        var line_it = std.mem.splitScalar(u8, script, '\n');

        while (line_it.next()) |raw_line| {
            // The command line leaves this function as C strings, so a line
            // ends at its first NUL, the way the string handed to the
            // launcher would. Carrying the rest of the line on would put a
            // NUL inside an argument and silently truncate it.
            const unterminated = std.mem.trim(u8, raw_line, " \r\t");
            const line = unterminated[0 .. std.mem.findScalar(u8, unterminated, 0) orelse unterminated.len];
            if (line.len == 0) continue;

            // A batch keyword counts only as a whole command word: `remark.exe`
            // is a program, not REM, and a bare `echo`/`rem` is the keyword
            // with no arguments. `@` suppresses echoing the line, so `@rem`
            // and `@echo` are the same keywords with the prefix.
            const body = if (line[0] == '@') line[1..] else line;
            if (isBareWord(body, "echo") or std.ascii.startsWithIgnoreCase(body, "echo ") or
                std.ascii.startsWithIgnoreCase(body, "echo\t") or std.ascii.startsWithIgnoreCase(body, "echo."))
                continue;
            if (isBareWord(body, "rem") or std.ascii.startsWithIgnoreCase(body, "rem ") or
                std.ascii.startsWithIgnoreCase(body, "rem\t"))
                continue;

            const expanded = try self.expand(line, args, script_dir);
            defer self.allocator.free(expanded);

            var cmd_line = expanded;

            // Handle "if" conditions
            if (std.ascii.startsWithIgnoreCase(cmd_line, "if ")) {
                cmd_line = std.mem.trimStart(u8, cmd_line[3..], " \t");
                var is_not = false;
                if (std.ascii.startsWithIgnoreCase(cmd_line, "not ")) {
                    is_not = true;
                    cmd_line = std.mem.trimStart(u8, cmd_line[4..], " \t");
                }

                if (cmd_line.len > 0 and cmd_line[0] == '"') {
                    if (std.mem.findScalarPos(u8, cmd_line, 1, '"')) |quote_end| {
                        const lhs = cmd_line[1..quote_end];
                        const rest1 = std.mem.trimStart(u8, cmd_line[quote_end + 1 ..], " \t");
                        if (std.ascii.startsWithIgnoreCase(rest1, "==")) {
                            const rest2 = std.mem.trimStart(u8, rest1[2..], " \t");
                            if (rest2.len > 0 and rest2[0] == '"') {
                                if (std.mem.findScalarPos(u8, rest2, 1, '"')) |quote2_end| {
                                    const rhs = rest2[1..quote2_end];
                                    const cond_met = text_utils.eqlIgnoreCaseName(lhs, rhs);
                                    if (cond_met != is_not) {
                                        cmd_line = std.mem.trimStart(u8, rest2[quote2_end + 1 ..], " \t");
                                    } else {
                                        continue; // skip this line
                                    }
                                }
                            }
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
                if (call_target[0] == '"') {
                    if (std.mem.findScalarPos(u8, call_target, 1, '"')) |q| {
                        call_target = call_target[1..q];
                    }
                }

                // The CALL target is script (guest) text, so it anchors in
                // drive_c/ like every other guest path instead of resolving
                // verbatim against the host working directory: a target of
                // `..\..\secret.bat` (or an absolute host path) must not
                // read a host file outside the sandbox. parseFile keeps its
                // host-path contract for the operator's own .bat argument.
                var host_buf: [1024]u8 = undefined;
                const host_len = path_utils.toHostPath(call_target, &host_buf);
                if (host_len == 0) continue;
                const unix_target = try self.allocator.dupe(u8, host_buf[0..host_len]);
                defer self.allocator.free(unix_target);

                // cmd.exe runs the called script but launches the calling
                // script's own final command, so the result is not what this
                // run executes. It is still owned here, and a CALL inside a
                // loop would otherwise leak the called script's argv on every
                // pass.
                if (try self.parseFile(unix_target, &[_][]const u8{})) |argv| {
                    for (argv) |arg| self.allocator.free(arg);
                    self.allocator.free(argv);
                }
                continue;
            }

            // Unrecognized command — treat as the final executable invocation.
            // Split by whitespace with basic quote stripping.
            var final_args: std.ArrayList([]const u8) = .empty;
            defer final_args.deinit(self.allocator);
            var it = std.mem.tokenizeAny(u8, cmd_line, " \t");
            while (it.next()) |token| {
                if (token.len > 0 and token[0] == '"' and token[token.len - 1] == '"' and token.len >= 2) {
                    try final_args.append(self.allocator, try self.allocator.dupe(u8, token[1 .. token.len - 1]));
                } else {
                    try final_args.append(self.allocator, try self.allocator.dupe(u8, token));
                }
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

    /// Builds an environment vector (envp) from the current batch environment.
    pub fn buildEnvp(self: *BatEnv) !?[*]?[*:0]u8 {
        var envp_list: std.ArrayList(?[*:0]u8) = .empty;
        var it = self.env.iterator();
        while (it.next()) |entry| {
            const str = try self.allocator.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
            defer self.allocator.free(str);
            const strZ = try self.allocator.dupeSentinel(u8, str, 0);
            try envp_list.append(self.allocator, strZ.ptr);
        }

        // Sort the array (excluding the null terminator we will add)
        const lessThan = struct {
            fn lessThan(context: void, lhs: ?[*:0]u8, rhs: ?[*:0]u8) bool {
                _ = context;
                const l = std.mem.span(lhs.?);
                const r = std.mem.span(rhs.?);
                return std.ascii.orderIgnoreCase(l, r) == .lt;
            }
        }.lessThan;
        std.mem.sort(?[*:0]u8, envp_list.items, {}, lessThan);

        try envp_list.append(self.allocator, null);
        return (try envp_list.toOwnedSlice(self.allocator)).ptr;
    }
};

// Tests

const testing = std.testing;

/// Whether `line` is exactly `word` (case-insensitive), nothing after it.
fn isBareWord(line: []const u8, word: []const u8) bool {
    return std.ascii.eqlIgnoreCase(line, word);
}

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
    try bat.env.put(try testing.allocator.dupe(u8, "FOO"), try testing.allocator.dupe(u8, "bar"));

    const result = try bat.expand("value=%FOO%", &.{}, "C:\\bat");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("value=bar", result);
}

test "expand: env var case insensitive" {
    var bat = testBatEnv();
    defer bat.deinit();
    try bat.env.put(try testing.allocator.dupe(u8, "MyVar"), try testing.allocator.dupe(u8, "hello"));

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
    // commands that previously indexed past the end of the line.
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
