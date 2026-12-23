//! JSON emission shared by the PE resource parsers.
//!
//! Resource names, class names and control text come from the PE image and are
//! untrusted. Escaping them once here keeps a byte that JSON.parse rejects out
//! of every message the parsers build, instead of leaving each parser to
//! reimplement the rules and drift.

const std = @import("std");

/// Appends `cp` to `list` as UTF-8; a code point with no encoding adds nothing.
pub fn appendCodepoint(allocator: std.mem.Allocator, list: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try list.appendSlice(allocator, buf[0..n]);
}

/// Writes `text` as the body of a JSON string, escaping quotes, backslashes
/// and control characters. The caller writes the surrounding quotes.
/// Valid UTF-8 sequences pass through untouched; a byte that forms no valid
/// sequence (a truncated multi-byte character, a stray continuation byte)
/// is emitted as the replacement-character escape `�`, one per byte,
/// because raw invalid bytes would make the whole JSON value unparseable
/// and the resource text they came from is untrusted PE content.
pub fn writeJsonString(w: *std.Io.Writer, text: []const u8) !void {
    const hex = "0123456789abcdef";
    var i: usize = 0;
    while (i < text.len) {
        const run_start = i;
        while (i < text.len) {
            const c = text[i];
            if (c < 0x20 or c >= 0x80 or c == '"' or c == '\\') break;
            i += 1;
        }
        if (i > run_start) {
            try w.writeAll(text[run_start..i]);
            if (i == text.len) break;
        }
        const char = text[i];
        if (char == '"' or char == '\\') {
            try w.writeAll(&.{ '\\', char });
            i += 1;
        } else if (char < 0x20) {
            const esc = [6]u8{ '\\', 'u', '0', '0', hex[char >> 4], hex[char & 0xF] };
            try w.writeAll(&esc);
            i += 1;
        } else {
            // Validate one multi-byte sequence; only well-formed UTF-8
            // (no overlong forms, no surrogates, within range) passes.
            const len = std.unicode.utf8ByteSequenceLength(char) catch 0;
            const valid = len > 0 and i + len <= text.len and
                (std.unicode.utf8Decode(text[i .. i + len]) catch null) != null;
            if (valid) {
                try w.writeAll(text[i .. i + len]);
                i += len;
            } else {
                try w.writeAll("\\uFFFD");
                i += 1;
            }
        }
    }
}

const testing = std.testing;

fn escaped(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeJsonString(&aw.writer, text);
    var list = aw.toArrayList();
    return list.toOwnedSlice(allocator);
}

test "writeJsonString escapes quotes, backslashes and control bytes" {
    const out = try escaped(testing.allocator, "a\"b\\c\x01\x1b");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\\"b\\\\c\\u0001\\u001b", out);
}

test "writeJsonString leaves UTF-8 text alone" {
    const out = try escaped(testing.allocator, "héllo \u{4f60}");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("héllo \u{4f60}", out);
}

test "writeJsonString output parses back to the original string" {
    const out = try escaped(testing.allocator, "quote\" back\\slash \x07 \u{10400}");
    defer testing.allocator.free(out);
    const json = try testing.allocator.print("\"{s}\"", .{out});
    defer testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice([]const u8, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("quote\" back\\slash \x07 \u{10400}", parsed.value);
}

test "writeJsonString replaces invalid UTF-8 bytes instead of emitting them" {
    // Truncated sequence, stray continuation byte, overlong form and a
    // surrogate half in UTF-8 clothing: each byte becomes U+FFFD so the
    // surrounding JSON still parses.
    const out = try escaped(testing.allocator, "a\xC3\xA9b\xE4\xBD\x80\xC3");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\u{00E9}b\u{4F40}\\uFFFD", out);

    const bad = try escaped(testing.allocator, "\x80\xC0\xAF\xED\xA0\x80");
    defer testing.allocator.free(bad);
    const json = try testing.allocator.print("\"{s}\"", .{bad});
    defer testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice([]const u8, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}", parsed.value);
}
