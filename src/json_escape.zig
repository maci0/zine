//! JSON string escaping shared by every layer that builds frames for
//! the web UI: the renderer and desktop-icon listing in `gui/`, the
//! USER32/COMDLG32 stubs in `win32/`, and (via `writeJsonString` in
//! `loader/json_utils.zig`, which keeps its own `\uXXXX` spelling) the
//! PE resource parsers.
//!
//! Lives at `src/` level, below all of those, so leaf modules (the
//! desktop icon listing) can escape names without importing the
//! backend dispatcher `gui/renderer.zig`, which imports them: that
//! edge would close a cycle (renderer -> desktop_icons -> renderer).
//! Renderer re-exports both functions for its many existing callers.

const std = @import("std");

const EscapeError = error{ OutOfMemory, Truncated };

/// Fixed-buffer sink: stops (Truncated) when fewer than 6 bytes remain,
/// the worst-case escape width, so a short buffer never ends inside an
/// escape or a UTF-8 sequence.
const FixedSink = struct {
    out: []u8,
    pos: usize = 0,

    fn emit(self: *FixedSink, bytes: []const u8) EscapeError!void {
        if (self.out.len - self.pos < 6 or bytes.len > self.out.len - self.pos) return error.Truncated;
        @memcpy(self.out[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    /// Emit a contiguous span of unescaped ASCII bytes while matching the
    /// per-byte boundary rule (stop as soon as fewer than 6 bytes remain).
    fn emitSpan(self: *FixedSink, bytes: []const u8) EscapeError!void {
        const rem = self.out.len - self.pos;
        if (rem < 6) return error.Truncated;
        const max_writable = rem - 5;
        if (bytes.len <= max_writable) {
            @memcpy(self.out[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
            return;
        }
        @memcpy(self.out[self.pos .. self.pos + max_writable], bytes[0..max_writable]);
        self.pos += max_writable;
        return error.Truncated;
    }
};

/// Builder sink: never truncates; capacity is reserved by the caller.
const AppendSink = struct {
    allocator: std.mem.Allocator,
    list: *std.ArrayList(u8),

    fn emit(self: *AppendSink, bytes: []const u8) EscapeError!void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    fn emitSpan(self: *AppendSink, bytes: []const u8) EscapeError!void {
        try self.list.appendSlice(self.allocator, bytes);
    }
};

inline fn isPlainJsonAscii(c: u8) bool {
    return c >= 0x20 and c < 0x80 and c != '"' and c != '\\';
}

/// One escaping pass over `text` into `sink`. Rules shared by both public
/// forms: quotes/backslash and \n, \t, \b, \f take short escapes, CR is
/// dropped (Windows CRLF arrives as LF), other control bytes take \u00XX,
/// and bytes that form no valid UTF-8 sequence become one U+FFFD per byte.
fn escapeInto(sink: anytype, text: []const u8) EscapeError!void {
    var i: usize = 0;
    while (i < text.len) {
        const run_start = i;
        while (i < text.len and isPlainJsonAscii(text[i])) : (i += 1) {}
        if (i > run_start) {
            try sink.emitSpan(text[run_start..i]);
            if (i == text.len) break;
        }
        const c = text[i];
        i += 1;
        switch (c) {
            '"' => try sink.emit("\\\""),
            '\\' => try sink.emit("\\\\"),
            '\n' => try sink.emit("\\n"),
            '\r' => {},
            '\t' => try sink.emit("\\t"),
            0x08 => try sink.emit("\\b"),
            0x0C => try sink.emit("\\f"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                const hex = "0123456789abcdef";
                var esc: [6]u8 = .{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xF] };
                try sink.emit(&esc);
            },
            0x80...0xFF => {
                const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
                var cp: u21 = 0xFFFD;
                var width: usize = 1;
                if (seq_len > 1 and i - 1 + seq_len <= text.len) {
                    if (std.unicode.utf8Decode(text[i - 1 .. i - 1 + seq_len])) |decoded| {
                        cp = decoded;
                        width = seq_len;
                    } else |_| {}
                }
                var enc: [4]u8 = undefined;
                const enc_len = std.unicode.utf8Encode(cp, &enc) catch 1;
                try sink.emit(enc[0..enc_len]);
                i += width - 1;
            },
            else => unreachable,
        }
    }
}

/// Escapes a string for safe embedding in a JSON string value.
/// Handles quotes, backslashes, newlines, tabs, and control characters.
/// Bytes that are not valid UTF-8 become U+FFFD: guest text reaches this
/// escaper from CP1252 stores and host filenames, and a raw 0xE9 byte is a
/// frame no JSON parser accepts. Returns the number of bytes written to
/// `out`.
pub fn jsonEscape(text: []const u8, out: []u8) usize {
    var sink = FixedSink{ .out = out };
    escapeInto(&sink, text) catch {};
    return sink.pos;
}

/// Append a string to the JSON builder, escaping special JSON characters.
pub fn jsonEscapeAppend(allocator: std.mem.Allocator, json: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    // Reserve exact input length (common case: unescaped ASCII) instead of
    // 6x worst-case over-allocation; ArrayList grows automatically if escapes
    // expand the string.
    try json.ensureUnusedCapacity(allocator, s.len);
    var sink = AppendSink{ .allocator = allocator, .list = json };
    escapeInto(&sink, s) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Truncated => unreachable,
    };
}
