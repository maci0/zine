//! Fuzz harness for the JSON string escapers guest text crosses on its
//! way to the web UI.
//!
//! One input is one guest-chosen string (window title, menu/dialog text,
//! filename, CP1252 byte reaching a UTF-8 store), exactly as a `*A`/`W`
//! API or a resource parser hands it to an escaper.
//!
//! Three escapers claim the same contract and must not drift:
//! `json_escape.jsonEscape` (src/json_escape.zig) (fixed buffer), `jsonEscapeAppend`
//! (builder), and `loader/json_utils.writeJsonString` (resource parsers).
//! Their documented differences are only the framing ones: CR dropped by
//! the gui pair (CRLF -> LF), `writeJsonString` spells controls `< 0x20`
//! as `\uXXXX` (including `\n`,`\t`,...) and emits `\uFFFD` escapes for
//! invalid bytes where the gui pair emits raw U+FFFD bytes. Decoded
//! values must therefore agree across all three, modulo CR removal and
//! the `\b`/`\f`/`\n`/`\r`/`\t` short escapes (which decode identically).
//!
//! Contracts checked, beyond absence of crashes:
//! - escaped output, wrapped in quotes, parses as JSON and is valid UTF-8;
//! - no raw control byte (`< 0x20`) and no unescaped `"`/`\` survives in
//!   the escaped body (a raw one means the client frame is unparseable);
//! - all three escapers decode to the same string (gui pair: CR removed;
//!   loader: CR preserved via `\u000d`);
//! - fixed-buffer `jsonEscape` at every truncated capacity is a prefix of
//!   the full escape (never half an escape, never past the buffer:
//!   canary-checked) and still parses when wrapped;
//! - valid UTF-8 input without CR round-trips byte-for-byte through the
//!   gui pair.

const std = @import("std");
const json_escape = @import("../json_escape.zig");
const json_utils = @import("../loader/json_utils.zig");

pub const seeds = [_][]const u8{
    "plain title",
    "a \"type\":\"launch\" b",
    "back\\slash \"quote\" \x07\x01\x1f",
    "line\none\ttabbed\rcrlf\r\nhere",
    "\x08\x0b\x0c\x00end",
    "caf\xc3\xa9 \xe2\x9c\x93 \xf0\x9f\x98\x80",
    "caf\xe9 \xff\xc3( ok \xc3\xa9",
    "\x80\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80",
    "ab\xc3",
    "\xe2\x82",
    "",
    "\"",
    "\\",
    "\x00\x01\x02\x1f\x7f",
    "trailing backslash\\",
    "\\\"{\\\"type\\\":\\\"command\\\"}",
};

pub const Failure = error{
    OutputNotValidUtf8,
    OutputNotJson,
    RawControlOrDelimiter,
    EscapersDisagree,
    TruncatedNotPrefix,
    CanaryClobbered,
    ValidUtf8RoundTripMismatch,
    OutOfMemory,
};

const canary: u8 = 0xAA;

fn parseWrapped(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    const frame = try allocator.alloc(u8, body.len + 2);
    defer allocator.free(frame);
    frame[0] = '"';
    @memcpy(frame[1 .. 1 + body.len], body);
    frame[frame.len - 1] = '"';
    var parsed = try std.json.parseFromSlice([]const u8, allocator, frame, .{});
    defer parsed.deinit();
    return allocator.dupe(u8, parsed.value);
}

fn deCR(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (text) |b| if (b != '\r') try out.append(allocator, b);
    return out.toOwnedSlice(allocator);
}

pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    // Fixed-buffer escaper, full size (6x worst case + slack).
    const full_cap = data.len * 6 + 8;
    var full_buf = try allocator.alloc(u8, full_cap);
    defer allocator.free(full_buf);
    @memset(full_buf, canary);
    const full_len = json_escape.jsonEscape(data, full_buf);
    if (full_len > full_cap) return error.CanaryClobbered;
    const full = full_buf[0..full_len];
    for (full_buf[full_len..]) |b| if (b != canary) return error.CanaryClobbered;
    if (std.unicode.Utf8View.init(full) catch null == null)
        return error.OutputNotValidUtf8;
    checkBody(full) catch |e| return e;

    const gui_decoded = parseWrapped(allocator, full) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.OutputNotJson,
    };
    defer allocator.free(gui_decoded);

    // Builder escaper must produce byte-identical output (its doc says so).
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    json_escape.jsonEscapeAppend(allocator, &list, data) catch return error.OutOfMemory;
    if (!std.mem.eql(u8, list.items, full)) return error.EscapersDisagree;

    // Loader escaper: may spell controls/FFFD differently, must decode
    // to the same string modulo CR (loader keeps CR, gui drops it).
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    json_utils.writeJsonString(&aw.writer, data) catch return error.OutOfMemory;
    var loader_list = aw.toArrayList();
    defer loader_list.deinit(allocator);
    const loader_body = loader_list.items;
    if (std.unicode.Utf8View.init(loader_body) catch null == null)
        return error.OutputNotValidUtf8;
    checkBody(loader_body) catch |e| return e;
    const loader_decoded = parseWrapped(allocator, loader_body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.OutputNotJson,
    };
    defer allocator.free(loader_decoded);
    const want = deCR(allocator, loader_decoded) catch return error.OutOfMemory;
    defer allocator.free(want);
    if (!std.mem.eql(u8, want, gui_decoded)) return error.EscapersDisagree;

    // Truncated fixed-buffer outputs: prefix of full, canary intact,
    // and still a parseable JSON string body.
    const caps = [_]usize{ 0, 1, 2, 3, 5, 6, 7, 13, 32 };
    for (caps) |cap| {
        if (cap > full_cap) continue;
        var buf = try allocator.alloc(u8, @max(cap, 1));
        defer allocator.free(buf);
        @memset(buf, canary);
        const n = json_escape.jsonEscape(data, buf[0..cap]);
        if (n > cap) return error.CanaryClobbered;
        if (n > 0 and !std.mem.startsWith(u8, full, buf[0..n])) return error.TruncatedNotPrefix;
        if (std.unicode.Utf8View.init(buf[0..n]) catch null == null)
            return error.OutputNotValidUtf8;
        const dec = parseWrapped(allocator, buf[0..n]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OutputNotJson,
        };
        allocator.free(dec);
        // Canary inside the cap window past `n` must be untouched.
        for (buf[n..cap]) |b| if (b != canary) return error.CanaryClobbered;
    }

    // Valid UTF-8 without CR must round-trip exactly through gui pair.
    if (std.unicode.Utf8View.init(data) catch null != null and
        std.mem.indexOfScalar(u8, data, '\r') == null)
    {
        if (!std.mem.eql(u8, gui_decoded, data)) return error.ValidUtf8RoundTripMismatch;
    }
}

/// Body must contain no raw control byte and no unescaped quote/backslash:
/// scanning escapes, every `"` closes nothing (caller wraps in quotes)
/// and every `\` starts a valid 2- or 6-char escape ending the body
/// cleanly (no dangling backslash at end).
fn checkBody(body: []const u8) Failure!void {
    var i: usize = 0;
    while (i < body.len) {
        const b = body[i];
        if (b < 0x20) return error.RawControlOrDelimiter;
        if (b == '"') return error.RawControlOrDelimiter;
        if (b == '\\') {
            if (i + 1 >= body.len) return error.RawControlOrDelimiter;
            if (body[i + 1] == 'u') {
                if (i + 6 > body.len) return error.RawControlOrDelimiter;
                i += 6;
            } else {
                i += 2;
            }
            continue;
        }
        i += 1;
    }
}
