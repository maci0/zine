//! Structured diagnostic logging with colored level prefixes and timestamps.
//!
//! Provides five log levels — fatal, err, warn, info, trace — each
//! emitting a colored `[FATAL]`, `[ERROR]`, `[WARN]`, `[INFO]`, `[TRACE]`
//! prefix to stderr.  Colors are auto-detected via TTY check and disabled
//! on WASM or when stderr is piped to a file.
//!
//! Features:
//!   - Timestamps: each line is prefixed with elapsed time since startup
//!   - Level filtering: only messages at or above `min_level` are emitted
//!   - Thread-safe: per-call stack buffer avoids global state races
//!
//! Usage:
//!   const log = @import("log.zig");
//!   log.info("Loaded {s} at 0x{X}", .{ name, addr });
//!   log.err("Failed to open '{s}': {}", .{ path, err });
//!
//! The `trace` level is emitted through `src/trace.zig` (`trace.print`),
//! which owns the `--trace` / `--trace-api` gating flag and calls back into
//! `log.emit` at this level.
const std = @import("std");
const nfd = @import("nfd.zig");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");

/// Whether to emit ANSI color escape codes.  Lazily detected on first use.
/// Three states in one atomic: unprobed, on, off. `emit` runs on every guest
/// thread, and an unsynchronized `?bool` check-then-set let two threads race
/// the lazy write (one observing a torn/partial optional, or both probing).
var use_color: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

fn getUseColor() bool {
    const cur = use_color.load(.acquire);
    if (cur != 0) return cur == 2;
    const result = detectColorImpl();
    _ = use_color.cmpxchgStrong(0, if (result) @as(u8, 2) else 1, .acq_rel, .monotonic);
    return result;
}

fn detectColorImpl() bool {
    if (builtin.target.cpu.arch.isWasm()) return false;
    // TODO(windows): stdlib bug — `Environ.GlobalBlock` has no `view()` on Windows,
    // which makes `Environ.getPosix` fail to compile. Re-enable color + NO_COLOR
    // honoring once stdlib lands the fix, and wire up SetConsoleMode for VT.
    if (builtin.target.os.tag == .windows) return false;
    if (runtime.environ().getPosix("NO_COLOR") != null) return false;
    // `tcgetattr` succeeds iff `handle` is a terminal — stand-in for the
    // `std.posix.isatty` that was dropped in Zig 0.16.
    const handle = std.Io.File.stderr().handle;
    _ = std.posix.tcgetattr(handle) catch return false;
    return true;
}

// ── ANSI escape sequences ───────────────────────────────────────────

const ESC_RESET = "\x1b[0m";
const ESC_RED = "\x1b[1;31m"; // bold red
const ESC_YELLOW = "\x1b[1;33m"; // bold yellow
const ESC_CYAN = "\x1b[1;36m"; // bold cyan
const ESC_DIM = "\x1b[2m"; // dim / faint

// ── Startup timestamp ───────────────────────────────────────────────

/// Nanosecond timestamp captured at first log call (lazy init). Only
/// touched under `emit_mutex` (see emit): i128 has no atomic load on the
/// 32-bit host target, and the lock already serializes every emit, so the
/// lazy set-once needs no separate synchronization.
var start_ns: ?i128 = null;

fn getElapsedMs() u64 {
    if (comptime builtin.target.cpu.arch.isWasm()) return 0;
    // Elapsed-since-start is a duration: monotonic clock, immune to
    // wall-clock steps that would skew or negate log timestamps.
    // Caller must hold emit_mutex.
    const now: i128 = runtime.hostMonoNanoTimestamp();
    if (start_ns == null) {
        start_ns = now;
        return 0;
    }
    const delta = now - start_ns.?;
    if (delta < 0) return 0;
    return @intCast(@as(u128, @intCast(delta)) / 1_000_000);
}

// ── Level definitions ───────────────────────────────────────────────

pub const Level = enum(u3) {
    fatal = 0,
    err = 1,
    warn = 2,
    info = 3,
    trace = 4,
};

/// Minimum log level.  Messages below this level are suppressed.
/// Default: .trace (show everything).  Set via ZINE_LOG_LEVEL env var
/// or programmatically.
///
/// A test binary starts at .fatal instead. The loader, stub and parser tests
/// drive the deliberate failure paths, which each log a WARN or an ERROR, and
/// the suite emitted around 1400 lines of expected output that buried the one
/// real failure among them. Nothing under test reads the default, and
/// ZINE_LOG_LEVEL raises it like any other build.
pub var min_level: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(defaultLevel()));

/// Snapshot of the active minimum level. Atomic: `emit` reads it on every
/// guest/backend thread while startup and tests write it; a plain enum
/// load/store races and can observe a torn (invalid) enumerant.
pub fn getMinLevel() Level {
    return @fromBackingInt(@intCast(min_level.load(.acquire)));
}
pub fn setMinLevel(level: Level) void {
    min_level.store(@backingInt(level), .release);
}

/// The level an unset ZINE_LOG_LEVEL leaves in place. A test binary starts
/// quiet; everything else shows everything.
fn defaultLevel() Level {
    return if (builtin.is_test) .fatal else .trace;
}

fn levelPrefix(level: Level) struct { plain: []const u8, color: []const u8 } {
    return switch (level) {
        .fatal => .{ .plain = "[FATAL] ", .color = ESC_RED ++ "[FATAL]" ++ ESC_RESET ++ " " },
        .err => .{ .plain = "[ERROR] ", .color = ESC_RED ++ "[ERROR]" ++ ESC_RESET ++ " " },
        .warn => .{ .plain = "[WARN]  ", .color = ESC_YELLOW ++ "[WARN]" ++ ESC_RESET ++ "  " },
        .info => .{ .plain = "[INFO]  ", .color = ESC_CYAN ++ "[INFO]" ++ ESC_RESET ++ "  " },
        .trace => .{ .plain = "[TRACE] ", .color = ESC_DIM ++ "[TRACE]" ++ ESC_RESET ++ " " },
    };
}

// ── Home path redaction ─────────────────────────────────────────────

/// Diagnostics carry host paths: module paths, the command line, every file
/// the guest opens. A home path names the local account, so it is replaced
/// with `~` in every record before the record reaches stderr. Nothing else
/// about the path changes, and a run with no `HOME` in the environment
/// redacts nothing.
const redacted_home = "~";
// POSIX form, separators flipped, plus the home name held only in its
// NFD bytes: a path rebuilt by a tool that decomposes (`~/café` logged
// after decomposition, or the reverse) must still redact. See
// `initHomeRedaction` for why the extra form is NFD bytes only, never
// a second encoding invention.
const max_home_forms = 3;
const max_home_len = 512;

/// `home` in its POSIX form and with separators flipped, each without the
/// leading separator so both `/home/u/f` and `Z:\home\u\f` match. Empty
/// until `initFromEnv` runs.
var home_forms: [max_home_forms][max_home_len]u8 = undefined;
var home_forms_len: [max_home_forms]usize = @as([max_home_forms]usize, @splat(0));

fn initHomeRedaction(env: *const std.process.Environ.Map) void {
    home_forms_len = @as([max_home_forms]usize, @splat(0));
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return;
    // A bare separator or an implausibly long value would match everywhere.
    if (home.len < 2 or home.len >= max_home_len) return;

    var rel = home;
    if (rel[0] == '/' or rel[0] == '\\') rel = rel[1..];
    while (rel.len > 0 and (rel[rel.len - 1] == '/' or rel[rel.len - 1] == '\\')) rel = rel[0 .. rel.len - 1];
    if (rel.len == 0) return;

    @memcpy(home_forms[0][0..rel.len], rel);
    for (rel, 0..) |c, i| home_forms[1][i] = if (c == '/') '\\' else c;
    home_forms_len = .{ rel.len, rel.len, 0 };

    // Form 2: the same home name as NFD bytes, for records whose path
    // text was decomposed (and, when `rel` is already NFD, its NFC
    // counterpart is forms 0/1 themselves only when the decomposition
    // is in-pattern; see below). NFD bytes are produced only by
    // expanding single precomposed letters (é -> e + U+0301) with the
    // table in nfd.zig: a home whose accented letters decompose to
    // a starter plus one mark stays in-pattern; one needing anything
    // else (Hangul, a three-way split, reordering) skips this form
    // rather than holding a wrong pattern. Redaction is best-effort:
    // a skipped form never leaks where forms 0/1 already matched the
    // literal bytes, it only misses the cross-form spelling.
    if (nfdPatternBytes(rel, &home_forms[2])) |nfd_len| {
        if (nfd_len != rel.len) home_forms_len[2] = nfd_len;
    }
}

/// If every non-ASCII code point in `utf8` decomposes (one step, table
/// only) to a starter plus exactly one combining mark, write the NFD
/// byte form to `dst` and return its length; otherwise null. ASCII
/// bytes pass through. Invalid UTF-8 is null: the literal forms still
/// match its bytes.
fn nfdPatternBytes(utf8: []const u8, dst: *[max_home_len]u8) ?usize {
    var view = std.unicode.Utf8View.init(utf8) catch return null;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x80) {
            if (n >= dst.len) return null;
            dst[n] = @intCast(cp);
            n += 1;
            continue;
        }
        const d = nfd.decomposition(cp) orelse return null;
        if (d.len != 2 or nfd.combiningClass(d[1]) == 0) return null;
        for (d) |piece| {
            var enc_buf: [4]u8 = undefined;
            const enc_len = std.unicode.utf8Encode(piece, &enc_buf) catch return null;
            if (n + enc_len > dst.len) return null;
            @memcpy(dst[n..][0..enc_len], enc_buf[0..enc_len]);
            n += enc_len;
        }
    }
    return n;
}

/// Replaces home path occurrences in `body` in place. Every replacement is one
/// byte and every match is at least one byte, so the write cursor never
/// overtakes the read cursor.
fn redactHome(body: []u8) []const u8 {
    if (home_forms_len[0] == 0) return body;
    // No first byte of any form in the record means no match can start: skip
    // the copy loop (and its per-byte work) entirely.
    for (&home_forms, home_forms_len) |*form, len| {
        if (len != 0 and std.mem.findScalar(u8, body, form[0]) != null) break;
    } else return body;
    var read: usize = 0;
    var write: usize = 0;
    while (read < body.len) {
        var matched = false;
        for (0..max_home_forms) |i| {
            const len = home_forms_len[i];
            if (len == 0) continue;
            if (read + len <= body.len and std.mem.eql(u8, body[read..][0..len], home_forms[i][0..len])) {
                body[write] = redacted_home[0];
                write += 1;
                read += len;
                matched = true;
                break;
            }
        }
        if (matched) continue;
        body[write] = body[read];
        write += 1;
        read += 1;
    }
    return body[0..write];
}

// ── Control character neutralization ────────────────────────────────

/// Every record quotes guest-controlled text: file names, window titles,
/// registry values, module paths. A guest that puts an escape sequence in any
/// of them drives the terminal that renders the log (OSC 52 rewrites the
/// clipboard, OSC 0/2 rewrites the window title, CSI erases earlier output),
/// and a carriage return replays a line over an earlier one. Both hide records
/// from whoever reads the log. Tab survives; newline does not, so guest text
/// cannot forge a log record that reads as a host record. Callers end their
/// format string with a newline, which this escapes to `\x0a`; `emit` then
/// appends the record's own terminator.
/// The C0 range alone is not enough: DEL and the C1 controls (U+0080..U+009F,
/// CSI among them — raw or UTF-8-encoded) drive terminals the same way, and
/// the Unicode bidi controls (U+061C, U+200E..U+200F, U+202A..U+202E,
/// U+2066..U+2069) reorder the rendered record so a guest name can make the
/// displayed path or value read as another one. Those code points are
/// escaped too; a raw C1 byte that is not part of a valid UTF-8 sequence is
/// escaped as well, while the continuation bytes of a printable character
/// pass through.
/// Each byte becomes at most `\xNN`, so a body of `n` bytes needs 4n of
/// room and never truncates.
fn neutralizeControlChars(src: []const u8, dst: []u8) []const u8 {
    std.debug.assert(src.len * 4 <= dst.len);
    // Most records contain no control byte at all; one vector scan proves
    // it and the copy loop (a byte at a time) is skipped. The scan flags
    // every byte that can start an escaped sequence: C0/C1/DEL bytes and
    // the lead bytes of the UTF-8 forms of the bidi controls (0xD8 for
    // U+061C, 0xE2 for the rest), so a record holding only a bidi control
    // still takes the copy loop and the loop decides per code point.
    var has_control = false;
    for (src) |c| {
        if ((c < 0x20 and c != '\t') or c == 0x7f or (c >= 0x80 and c <= 0x9f) or c == 0xd8 or c == 0xe2) {
            has_control = true;
            break;
        }
    }
    if (!has_control) {
        return src;
    }
    var read: usize = 0;
    var write: usize = 0;
    while (read < src.len) {
        const c = src[read];
        if (c >= 0x80) {
            // Decode one UTF-8 sequence when there is a valid one; an
            // invalid or truncated sequence is handled byte by byte below,
            // escaping a stray C1 byte and copying any other byte verbatim.
            const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (seq_len > 1 and read + seq_len <= src.len) {
                if (std.unicode.utf8Decode(src[read..][0..seq_len])) |cp| {
                    if ((cp >= 0x80 and cp <= 0x9f) or cp == 0x061c or
                        (cp >= 0x200e and cp <= 0x200f) or
                        (cp >= 0x202a and cp <= 0x202e) or
                        (cp >= 0x2066 and cp <= 0x2069))
                    {
                        for (src[read..][0..seq_len]) |b| write += escapeByte(dst[write..], b);
                        read += seq_len;
                        continue;
                    }
                    @memcpy(dst[write..][0..seq_len], src[read..][0..seq_len]);
                    write += seq_len;
                    read += seq_len;
                    continue;
                } else |_| {}
            }
        }
        if ((c < 0x20 and c != '\t') or c == 0x7f or (c >= 0x80 and c <= 0x9f)) {
            write += escapeByte(dst[write..], c);
        } else {
            dst[write] = c;
            write += 1;
        }
        read += 1;
    }
    return dst[0..write];
}

/// Writes `b` as `\xNN` and returns the four bytes' length.
fn escapeByte(dst: []u8, b: u8) usize {
    const digits = "0123456789abcdef";
    dst[0..4].* = .{ '\\', 'x', digits[b >> 4], digits[b & 0xf] };
    return 4;
}

// ── Identity value redaction ────────────────────────────────────────

/// Environment variables whose value is the operator's identity. Home
/// redaction hides the account name inside a path; these carry it bare, so
/// a trace that records a guest reading `USER` would otherwise paste the
/// local account name into a bug report.
const identity_env_names = [_][]const u8{ "USER", "USERNAME", "LOGNAME", "EMAIL" };

/// What a redacted value is replaced with. Fixed text, so the record keeps
/// its shape and the reader can see that a value was withheld.
pub const redacted_value = "<redacted>";

/// Returns the value to record for an environment lookup. Names are matched
/// case-insensitively, as the Win32 environment is.
pub fn redactEnvValue(name: []const u8, value: []const u8) []const u8 {
    for (identity_env_names) |identity| {
        if (std.ascii.eqlIgnoreCase(name, identity)) return redacted_value;
    }
    return value;
}

// ── Core emit function ──────────────────────────────────────────────

/// Buffers for `emit`, static rather than on the stack. `emit` is generic, so
/// it is inlined into every caller; on x86_64 the compat SIGSEGV dispatcher
/// runs host code on the guest's stack, which cannot hold 80 KiB more per
/// frame. `emit_mutex` is a spinlock because TLS is unusable in that handler.
/// Records larger than `log_buf` are truncated, not kept whole: the marker
/// says so in the record itself. A truncated guest string (a file name, a
/// window title) otherwise reads as the value itself, and the next record
/// starts mid-string with nothing to say the line was cut.
const truncated_marker = "…[truncated]";

var emit_mutex: runtime.Mutex = .{};
var log_buf: [16384]u8 = undefined;
/// Holds neutralized output plus optional `truncated_marker` suffix.
var clean_buf: [log_buf.len * 4 + truncated_marker.len]u8 = undefined;

const Record = struct {
    /// The formatted text in `log_buf`: a prefix of it when `truncated`.
    body: []u8,
    truncated: bool,

    /// Redacts and neutralizes the text, marking the cut when there is one:
    /// losing the record instead would name neither the message nor the call
    /// that produced it.
    fn sanitize(self: Record) []const u8 {
        const redacted = neutralizeControlChars(redactHome(self.body), &clean_buf);
        return if (self.truncated) appendTruncatedMarker(redacted) else redacted;
    }
};

/// The one part of a record compiled per call site. The caller holds
/// `emit_mutex`.
fn formatRecord(comptime fmt: []const u8, args: anytype) Record {
    var w: std.Io.Writer = .fixed(&log_buf);
    const truncated = if (w.print(fmt, args)) false else |_| true;
    return .{ .body = w.buffered(), .truncated = truncated };
}

fn appendTruncatedMarker(redacted: []const u8) []const u8 {
    if (redacted.ptr != &clean_buf) {
        @memcpy(clean_buf[0..redacted.len], redacted);
    }
    @memcpy(clean_buf[redacted.len..][0..truncated_marker.len], truncated_marker);
    return clean_buf[0 .. redacted.len + truncated_marker.len];
}

/// Formats `fmt`/`args`, neutralizes control bytes (including interior
/// newlines, which would forge a second line), redacts the home path, and
/// writes the result to stderr verbatim. For terminal-facing error paths
/// (`failTargetLoad`, unknown-option errors) that interpolate an untrusted
/// string — argv, a target path — where `emit`'s level/prefix shape does
/// not fit but the same neutralization must hold: `std.debug.print` alone
/// lets that string drive the terminal (OSC 52/0/2, CSI) or forge a
/// following record. Output longer than the scratch buffer is truncated
/// with the same marker `emit` uses, never spilled raw.
pub fn printSanitized(comptime fmt: []const u8, args: anytype) void {
    emit_mutex.lock();
    defer emit_mutex.unlock();

    // Only the format's own newlines may reach the terminal, so each of its
    // lines is sanitized apart from them.
    comptime var rest: []const u8 = fmt;
    comptime var arg: usize = 0;
    inline while (rest.len != 0) {
        const len = comptime std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..len];
        const count = comptime std.mem.count(u8, line, "{") - 2 * std.mem.count(u8, line, "{{");
        const line_args = switch (count) {
            0 => .{},
            1 => .{args[arg]},
            2 => .{ args[arg], args[arg + 1] },
            3 => .{ args[arg], args[arg + 1], args[arg + 2] },
            else => @compileError("printSanitized: too many arguments on one line"),
        };
        std.debug.print("{s}" ++ if (len < rest.len) "\n" else "", .{formatRecord(line, line_args).sanitize()});
        rest = rest[@min(len + 1, rest.len)..];
        arg += count;
    }
    comptime if (arg != args.len) @compileError("printSanitized: unused arguments");
}

test "printSanitized neutralization primitives escape controls and interior newlines" {
    var buf: [128]u8 = undefined;
    const src = "x\x1b]52;c;e\x07\n";
    @memcpy(buf[0..src.len], src);
    const clean = neutralizeControlChars(buf[0..src.len], &clean_buf);
    try std.testing.expect(std.mem.indexOfScalar(u8, clean, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, clean, '\n') == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "\\x1b") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "\\x0a") != null);
}

/// The `[seconds.millis t<thread>] ` prefix every record carries. Factored
/// out so the shape (elapsed time plus emitting thread) is pinned by a test
/// instead of drifting between emit sites.
pub fn formatPrefix(buf: []u8, elapsed_ms: u64, thread_id: anytype) []const u8 {
    return std.mem.print(buf, "[{d:>7}.{d:0>3} t{x}] ", .{
        elapsed_ms / 1000,
        elapsed_ms % 1000,
        thread_id,
    }) catch "";
}

test "formatPrefix carries elapsed time and thread id" {
    var buf: [48]u8 = undefined;
    const prefix = formatPrefix(&buf, 1234, @as(usize, 0xabc));
    try std.testing.expectEqualStrings("[      1.234 tabc] ", prefix);
}

test "formatPrefix zero" {
    var buf: [48]u8 = undefined;
    const prefix = formatPrefix(&buf, 0, @as(usize, 0));
    try std.testing.expectEqualStrings("[      0.000 t0] ", prefix);
}

/// Formats and emits a log message at the specified level.
pub fn emit(level: Level, comptime fmt: []const u8, args: anytype) void {
    // Level filtering: skip messages below min_level (lower enum value = higher severity)
    if (@backingInt(level) > @backingInt(getMinLevel())) return;

    // Compose the whole record into one buffer, then emit once.
    // `std.debug.print` acquires the stderr lock per call, so batching matters
    // especially on traced runs where `trace.print` lands here per instruction.
    // The timestamp is taken under the lock so its lazy origin is set once.
    emit_mutex.lock();
    defer emit_mutex.unlock();
    writeRecord(level, formatRecord(fmt, args));
}

/// Writes one formatted record with its prefix and newline. The caller holds
/// `emit_mutex`. Kept out of line: `emit` is instantiated per call site.
noinline fn writeRecord(level: Level, record: Record) void {
    const prefix = levelPrefix(level);
    const tag = if (getUseColor()) prefix.color else prefix.plain;
    // The emitting thread rides in the prefix: a run has the main/guest
    // thread, the web server and its per-client handler threads, and the
    // FLTK thread, and without it their records interleave under one
    // timestamp shape with no way to say which client or thread spoke.
    // The id is stable per thread for the run, so an operator can follow
    // one client's records by that id alone.
    var ts_buf: [48]u8 = undefined;
    const ts = formatPrefix(&ts_buf, getElapsedMs(), runtime.currentThreadId());
    // Never ends in a newline of its own: `sanitize` escapes them.
    const redacted = record.sanitize();
    if (builtin.target.os.tag == .linux) {
        // Direct write to fd 2 avoids the locked-stderr vtable in std.debug.print.
        const iovec = [_]std.posix.iovec_const{
            .{ .base = ts.ptr, .len = ts.len },
            .{ .base = tag.ptr, .len = tag.len },
            .{ .base = redacted.ptr, .len = redacted.len },
            .{ .base = "\n", .len = 1 },
        };
        _ = std.os.linux.writev(2, &iovec, iovec.len);
    } else {
        std.debug.print("{s}{s}{s}\n", .{ ts, tag, redacted });
    }
}

// ── Public API ──────────────────────────────────────────────────────

pub fn fatal(comptime fmt: []const u8, args: anytype) void {
    emit(.fatal, fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    emit(.err, fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    emit(.warn, fmt, args);
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    emit(.info, fmt, args);
}

/// Diagnostic for a rejected `ZINE_LOG_LEVEL`. Shared by the native and WASI
/// entry points, so the value is reported the same way from either build.
pub fn levelErrorMessage() []const u8 {
    return "Error: ZINE_LOG_LEVEL must be one of: fatal, error, err, warn, info, trace.\n" ++
        "Try 'zine --help' for more information.\n";
}

/// Initialize the log level from `ZINE_LOG_LEVEL` and home path redaction
/// from `HOME`. Call during startup, after env vars are available.
pub fn initFromEnv(env: *const std.process.Environ.Map) error{InvalidLogLevel}!void {
    initHomeRedaction(env);
    const val = env.get("ZINE_LOG_LEVEL") orelse {
        setMinLevel(defaultLevel());
        return;
    };
    setMinLevel(if (std.mem.eql(u8, val, "error"))
        .err
    else
        std.meta.stringToEnum(Level, val) orelse return error.InvalidLogLevel);
}

test "log level environment validates values before changing the active level" {
    const saved_level = getMinLevel();
    defer setMinLevel(saved_level);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    setMinLevel(.fatal);
    try initFromEnv(&env);
    try std.testing.expectEqual(defaultLevel(), getMinLevel());

    const cases = .{
        .{ "fatal", Level.fatal },
        .{ "error", Level.err },
        .{ "err", Level.err },
        .{ "warn", Level.warn },
        .{ "info", Level.info },
        .{ "trace", Level.trace },
    };
    inline for (cases) |case| {
        try env.put("ZINE_LOG_LEVEL", case[0]);
        try initFromEnv(&env);
        try std.testing.expectEqual(case[1], getMinLevel());
    }

    setMinLevel(.warn);
    for ([_][]const u8{ "", "debug", "INFO", " warn", "trace ", "0" }) |val| {
        try env.put("ZINE_LOG_LEVEL", val);
        try std.testing.expectError(error.InvalidLogLevel, initFromEnv(&env));
        try std.testing.expectEqual(Level.warn, getMinLevel());
    }
}

test "diagnostics redact the host home path in both path forms" {
    const saved_level = getMinLevel();
    const saved_forms = home_forms;
    const saved_lens = home_forms_len;
    defer {
        setMinLevel(saved_level);
        home_forms = saved_forms;
        home_forms_len = saved_lens;
    }

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/jane/");
    try initFromEnv(&env);

    const cases = .{
        .{ "KERNEL32: CreateFileA('/home/jane/notes.txt')", "KERNEL32: CreateFileA('/~/notes.txt')" },
        .{ "USER32: SetWindowTextA('Z:\\home\\jane\\tax.doc')", "USER32: SetWindowTextA('Z:\\~\\tax.doc')" },
        .{ "KERNEL32: CreateFileA('C:\\Program Files\\app.exe')", "KERNEL32: CreateFileA('C:\\Program Files\\app.exe')" },
        .{ "no path here", "no path here" },
    };
    inline for (cases) |case| {
        var buf: [128]u8 = undefined;
        @memcpy(buf[0..case[0].len], case[0]);
        try std.testing.expectEqualStrings(case[1], redactHome(buf[0..case[0].len]));
    }
}

test "diagnostics redact a home path whose name was decomposed" {
    const saved_forms = home_forms;
    const saved_lens = home_forms_len;
    defer {
        home_forms = saved_forms;
        home_forms_len = saved_lens;
    }
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/jos\u{e9}");
    initHomeRedaction(&env);

    var buf: [64]u8 = undefined;
    inline for (.{ "open '/home/jos\u{e9}/a'", "open '/home/jose\u{301}/a'" }) |record| {
        @memcpy(buf[0..record.len], record);
        try std.testing.expectEqualStrings("open '/~/a'", redactHome(buf[0..record.len]));
    }
}

test "control characters from guest text cannot drive the terminal" {
    const cases = .{
        .{ "CreateFileA(\"a\x1b[2J\rb.txt\")", "CreateFileA(\"a\\x1b[2J\\x0db.txt\")" },
        .{ "title\x07", "title\\x07" },
        .{ "line one\nline two\ttabbed", "line one\\x0aline two\ttabbed" },
        // Newline-only / tab-only inputs: the fast scan must not skip the
        // copy loop when the sole control byte is '\n' (tab alone is kept).
        .{ "a\nb", "a\\x0ab" },
        .{ "\n", "\\x0a" },
        .{ "a\tb", "a\tb" },
        .{ "plain", "plain" },
        .{ "", "" },
        // DEL and C1 controls, raw and UTF-8-encoded (U+009B CSI), drive
        // terminals the same way ESC does.
        .{ "a\x7fb", "a\\x7fb" },
        .{ "a\x9bb", "a\\x9bb" },
        .{ "a\u{009b}b", "a\\xc2\\x9bb" },
        // Bidi controls reorder the rendered record; escape each byte of
        // the UTF-8 form. A printable character sharing the lead byte
        // (an em dash) passes through untouched.
        .{ "a\u{202e}b", "a\\xe2\\x80\\xaeb" },
        .{ "a\u{2066}b", "a\\xe2\\x81\\xa6b" },
        .{ "a\u{061c}b", "a\\xd8\\x9cb" },
        .{ "a\u{2014}b", "a\u{2014}b" },
        .{ "a\u{00e9}b", "a\u{00e9}b" },
    };
    inline for (cases) |case| {
        var dst: [case[0].len * 4]u8 = undefined;
        const got = neutralizeControlChars(case[0], &dst);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "home redaction stays off without a usable HOME" {
    const saved_level = getMinLevel();
    const saved_lens = home_forms_len;
    defer {
        setMinLevel(saved_level);
        home_forms_len = saved_lens;
    }

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try initFromEnv(&env);
    try std.testing.expectEqual(@as(usize, 0), home_forms_len[0]);

    for ([_][]const u8{ "/", "//" }) |home| {
        try env.put("HOME", home);
        try initFromEnv(&env);
        try std.testing.expectEqual(@as(usize, 0), home_forms_len[0]);
    }

    var buf: [32]u8 = undefined;
    const body = "/home/jane/file";
    @memcpy(buf[0..body.len], body);
    try std.testing.expectEqualStrings(body, redactHome(buf[0..body.len]));
}

test "identity environment values are withheld from diagnostics" {
    const cases = .{
        .{ "USER", "jane", redacted_value },
        .{ "user", "jane", redacted_value },
        .{ "USERNAME", "jane", redacted_value },
        .{ "LOGNAME", "jane", redacted_value },
        .{ "EMAIL", "jane@example.com", redacted_value },
        .{ "HOME", "/home/jane", "/home/jane" },
        .{ "PATH", "/usr/bin:/bin", "/usr/bin:/bin" },
        .{ "INCLUDE", "C:\\MSVC600\\INCLUDE", "C:\\MSVC600\\INCLUDE" },
        .{ "USERNAME_EXTRA", "jane", "jane" },
        .{ "", "jane", "jane" },
    };
    inline for (cases) |case| {
        try std.testing.expectEqualStrings(case[2], redactEnvValue(case[0], case[1]));
    }
}
