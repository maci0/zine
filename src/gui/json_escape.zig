//! JSON string escaping for GUI messages.
//!
//! Lives below `renderer.zig` so leaf modules (the desktop icon listing)
//! can escape names without importing the backend dispatcher, which
//! imports them: that edge would close a cycle
//! (renderer -> desktop_icons -> renderer). Renderer re-exports both
//! functions for its many existing callers.

const std = @import("std");

/// Escapes a string for safe embedding in a JSON string value.
/// Handles quotes, backslashes, newlines, tabs, and control characters.
/// Bytes that are not valid UTF-8 become U+FFFD: guest text reaches this
/// escaper from CP1252 stores and host filenames, and a raw 0xE9 byte is a
/// frame no JSON parser accepts. Returns the number of bytes written to
/// `out`.
pub fn jsonEscape(text: []const u8, out: []u8) usize {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        i += 1;
        if (pos + 6 > out.len) break; // worst case: \u00XX = 6 chars
        switch (c) {
            '"' => {
                out[pos] = '\\';
                out[pos + 1] = '"';
                pos += 2;
            },
            '\\' => {
                out[pos] = '\\';
                out[pos + 1] = '\\';
                pos += 2;
            },
            '\n' => {
                out[pos] = '\\';
                out[pos + 1] = 'n';
                pos += 2;
            },
            '\r' => {}, // skip CR (Windows CRLF → LF)
            '\t' => {
                out[pos] = '\\';
                out[pos + 1] = 't';
                pos += 2;
            },
            0x08 => { // backspace
                out[pos] = '\\';
                out[pos + 1] = 'b';
                pos += 2;
            },
            0x0C => { // form feed
                out[pos] = '\\';
                out[pos + 1] = 'f';
                pos += 2;
            },
            else => |byte| {
                if (byte < 0x20) {
                    // Other control characters: emit \u00XX
                    const hex = "0123456789abcdef";
                    out[pos] = '\\';
                    out[pos + 1] = 'u';
                    out[pos + 2] = '0';
                    out[pos + 3] = '0';
                    out[pos + 4] = hex[byte >> 4];
                    out[pos + 5] = hex[byte & 0x0F];
                    pos += 6;
                } else if (byte < 0x80) {
                    out[pos] = byte;
                    pos += 1;
                } else {
                    // One UTF-8 code point, or U+FFFD for an invalid byte, one
                    // byte at a time (the utf8ToWide policy above). Written
                    // whole or not at all, so a short buffer never ends inside
                    // a sequence.
                    const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch 0;
                    var cp: u21 = 0xFFFD;
                    var width: usize = 1;
                    if (seq_len > 1 and i - 1 + seq_len <= text.len) {
                        if (std.unicode.utf8Decode(text[i - 1 .. i - 1 + seq_len])) |decoded| {
                            cp = decoded;
                            width = seq_len;
                        } else |_| {}
                    }
                    const enc_len = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
                    if (pos + enc_len > out.len) break;
                    pos += std.unicode.utf8Encode(cp, out[pos..]) catch break;
                    i += width - 1;
                }
            },
        }
    }
    return pos;
}

/// Append a string to the JSON builder, escaping special JSON characters.
pub fn jsonEscapeAppend(allocator: std.mem.Allocator, json: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    // Same rules as jsonEscape: a listing built here and a frame built there
    // must escape one string the same way, or a name the client can parse in
    // one message breaks the other. CR is dropped so a Windows CRLF arrives
    // as LF. Reserve once up front: directory listings append many names,
    // and per-byte appends would otherwise realloc (doubling, copying) all
    // the way.
    // Worst case is 6 bytes per input byte (\u00XX); reserving only `s.len`
    // would let a name full of control characters realloc per escape.
    try json.ensureUnusedCapacity(allocator, s.len * 6);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        switch (c) {
            '"' => try json.appendSlice(allocator, "\\\""),
            '\\' => try json.appendSlice(allocator, "\\\\"),
            '\n' => try json.appendSlice(allocator, "\\n"),
            '\r' => {},
            '\t' => try json.appendSlice(allocator, "\\t"),
            0x08 => try json.appendSlice(allocator, "\\b"),
            0x0C => try json.appendSlice(allocator, "\\f"),
            0x00...0x07, 0x0B, 0x0E...0x1f => {
                const hex = "0123456789abcdef";
                try json.appendSlice(allocator, "\\u00");
                try json.append(allocator, hex[c >> 4]);
                try json.append(allocator, hex[c & 0xf]);
            },
            0x80...0xFF => {
                // Same UTF-8 rule as jsonEscape: one code point whole, or one
                // U+FFFD per invalid byte.
                const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
                var cp: u21 = 0xFFFD;
                var width: usize = 1;
                if (seq_len > 1 and i - 1 + seq_len <= s.len) {
                    if (std.unicode.utf8Decode(s[i - 1 .. i - 1 + seq_len])) |decoded| {
                        cp = decoded;
                        width = seq_len;
                    } else |_| {}
                }
                var enc: [4]u8 = undefined;
                const enc_len = std.unicode.utf8Encode(cp, &enc) catch 1;
                try json.appendSlice(allocator, enc[0..enc_len]);
                i += width - 1;
            },
            else => try json.append(allocator, c),
        }
    }
}
