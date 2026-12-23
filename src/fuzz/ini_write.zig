//! Fuzz harness for the INI write side behind
//! `WritePrivateProfileStringA`/`W` in `src/win32/kernel32/profile.zig`
//! (`upsertIniValue`): one input is one INI file's text plus the
//! section/key/value a guest asked to store, split at the first three
//! NULs; without them the fuzzed bytes are the file over a fixed
//! store, so no-NUL mutations keep reaching the write.
//!
//! The read-side harness (`ini.zig`) proves lookups never trap. This
//! one proves the pair across the persistence boundary the write
//! crosses: bytes stored by `upsertIniValue` and read back by
//! `lookupIniValue` (the same loop `GetPrivateProfileStringA` runs)
//! must agree. Contracts checked, beyond absence of crashes:
//!
//! - round trip: storing a value with no line break, no leading
//!   blank, and no trailing blank/CR (the trims the read side
//!   applies) under names that survive being written into a header
//!   or a `key=` line reads back byte-identical — fresh key,
//!   overwrite, and new section alike (both sides take the first
//!   match, so a duplicate key overwrites the line the read returns);
//! - convergence: storing the same value twice yields the same bytes
//!   as storing it once (a guest retry cannot stack a line);
//! - delete: storing null removes the matched line, and the read
//!   side then misses that value; deleting an absent key is a byte
//!   no-op;
//! - capacity: a result that does not fit the caller's window
//!   returns null and writes nothing (sentinel checked), never a
//!   truncated file the read side would misparse.
//!
//! Values carrying a line break are stored raw (a guest C string can
//! hold `\n`); the round-trip check excludes them by construction
//! above, but the write itself must still never trap or overflow.

const std = @import("std");
const profile = @import("../win32/kernel32/profile.zig");

/// Seed corpus: a well-formed file, CRLF, duplicate keys, an unclosed
/// header, a padded section, and values at the trim boundaries.
pub const seeds = [_][]const u8{
    "[main]\nname=old\nother=1\n[second]\nname=nope\n\x00main\x00name\x00new value",
    "[main]\r\nname=old\r\n\x00main\x00name\x00crlf value",
    "[main]\nname=first\nname=second\n\x00main\x00name\x00replacement",
    "[main]\nname=old\n\x00newsec\x00fresh\x00brand new",
    "[main]\nname=old\n\x00main\x00missing\x00added key",
    "no sections\n\x00main\x00name\x00first write",
    "[main\nname=unclosed\n\x00main\x00name\x00unclosed header",
    "[ main ]\nname=padded\n\x00main\x00name\x00padded section",
    "[main]\nname=old\n",
    "[main]\nname=old\n\x00main\x00name\x00",
    "[main]\nname=old\n\x00main\x00name\x00  leading blanks",
    "[main]\nname=old\n\x00main\x00name\x00trailing blanks  ",
    "[main]\nname=old\n\x00main\x00name\x00line\nbreak",
    "[main]\nname=old\n\x00main\x00name",
    "",
    "\x00\x00\x00",
    "[main]\n\x00main\x00\x00empty key",
    // A CR ends a line, so one that starts a key belongs to it.
    "[main]\r\nname=old\r\n\x00main\x00\rame\x00crlf value",
};

/// Errors that mean the write side broke its stated contract.
pub const Failure = error{
    /// Stored bytes read back as a different value (fresh key).
    RoundTripMismatch,
    /// Stored bytes read back as a different value (existing key).
    OverwriteMismatch,
    /// Storing the same value twice changed the bytes again.
    NotConvergent,
    /// After delete, the read side still finds the deleted value.
    DeleteDidNotRemove,
    /// Deleting an absent key changed the bytes.
    AbsentDeleteChangedBytes,
    /// A write past the caller's window, or a sentinel touched.
    WriteOutsideWindow,
    /// Reported by the allocator, not by a write contract violation.
    OutOfMemory,
};

/// Split at the first three NULs into content / section / key /
/// value; fewer parts fall back to the seed names so mutations of a
/// well-formed file keep reaching the write. Three parts means a
/// delete (no value segment); four means a store.
fn splitInput(data: []const u8) struct {
    content: []const u8,
    section: []const u8,
    key_name: []const u8,
    value: ?[]const u8,
} {
    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var start: usize = 0;
    for (data, 0..) |b, i| {
        if (b == 0 and count < 3) {
            parts[count] = data[start..i];
            count += 1;
            start = i + 1;
        }
    }
    parts[count] = data[start..];
    count += 1;
    return switch (count) {
        1 => .{ .content = parts[0], .section = "main", .key_name = "name", .value = "fuzzed value" },
        2 => .{ .content = parts[0], .section = parts[1], .key_name = "name", .value = "fuzzed value" },
        3 => .{ .content = parts[0], .section = parts[1], .key_name = parts[2], .value = null },
        else => .{ .content = parts[0], .section = parts[1], .key_name = parts[2], .value = parts[3] },
    };
}

/// True when `name` survives being written into a header or a
/// `key=` line: no brackets, no line break, no `=`, no NUL.
fn nameSafe(name: []const u8) bool {
    for (name) |c| {
        if (c == '[' or c == ']' or c == '\n' or c == '=' or c == 0) return false;
    }
    return true;
}

/// True when the read side would return `value` unchanged: no line
/// break (would split the line), no leading blank and no trailing
/// blank/CR (the lookup trims both).
fn roundTrippable(value: []const u8) bool {
    if (value.len == 0) return true;
    if (value[0] == ' ' or value[0] == '\t') return false;
    const last = value[value.len - 1];
    if (last == ' ' or last == '\t' or last == '\r') return false;
    return std.mem.indexOfScalar(u8, value, '\n') == null;
}

/// Runs one input through `upsertIniValue` + `lookupIniValue` pairs.
/// The output window is sentinel-filled; a null result must leave
/// every sentinel intact, and a fitted result must touch nothing
/// past its used length.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator;
    const split = splitInput(data);
    const content = split.content;
    const section = split.section;
    const key_name = split.key_name;
    const value = split.value;

    var out: [8192]u8 = @splat(0xEE);
    const used = profile.upsertIniValue(content, section, key_name, value, &out) orelse {
        for (out) |b| if (b != 0xEE) return error.WriteOutsideWindow;
        return;
    };
    if (used > out.len) return error.WriteOutsideWindow;
    for (out[used..]) |b| if (b != 0xEE) return error.WriteOutsideWindow;
    const stored = out[0..used];

    if (value) |v| {
        if (!roundTrippable(v)) return;
        // Names that would break the written header/line shape
        // cannot round-trip by construction; the write itself must
        // still not trap, which the sentinel checks above cover.
        if (!nameSafe(section) or !nameSafe(key_name)) return;
        // The read side trims the line start and the key's trailing
        // blanks, so a key carrying either cannot read back as asked.
        if (key_name.len > 0 and (key_name[0] == ' ' or key_name[0] == '\t' or
            key_name[key_name.len - 1] == ' ' or key_name[key_name.len - 1] == '\t')) return;
        const before = profile.lookupIniValue(content, section, key_name);
        const after = profile.lookupIniValue(stored, section, key_name) orelse
            return error.RoundTripMismatch;
        if (!std.mem.eql(u8, after, v)) {
            if (before == null) return error.RoundTripMismatch;
            return error.OverwriteMismatch;
        }
        // Convergence: storing again changes nothing.
        var out2: [8192]u8 = @splat(0xEE);
        const used2 = profile.upsertIniValue(stored, section, key_name, v, &out2) orelse
            return error.NotConvergent;
        if (!std.mem.eql(u8, out2[0..used2], stored)) return error.NotConvergent;
    } else {
        // Delete: the matched line goes, so the pre-write value must
        // not read back (a surviving duplicate with the same value
        // would read back too — only fail when the value the read
        // side would have returned before is still there and no
        // duplicate carries it; the byte check below mirrors the
        // absent case). Absent deletes are byte-identical no-ops.
        const before = profile.lookupIniValue(content, section, key_name);
        if (before) |bv| {
            const after = profile.lookupIniValue(stored, section, key_name);
            if (after) |av| {
                if (std.mem.eql(u8, av, bv) and countOccurrences(content, section, key_name) < 2)
                    return error.DeleteDidNotRemove;
            }
        } else {
            if (!std.mem.eql(u8, stored, content)) return error.AbsentDeleteChangedBytes;
        }
    }
}

/// Count lines the read side would match for section/key (first-match
/// semantics make duplicates the only way a deleted value survives).
fn countOccurrences(content: []const u8, section: []const u8, key_name: []const u8) usize {
    var n: usize = 0;
    var in_section = false;
    var iter = std.mem.splitScalar(u8, content, '\n');
    while (iter.next()) |raw_line| {
        var line = std.mem.trimEnd(u8, raw_line, "\r \t");
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (std.mem.findScalar(u8, line, ']')) |end| {
                in_section = @import("../text_utils.zig").eqlIgnoreCaseName(line[1..end], section);
            }
            continue;
        }
        if (in_section) {
            if (std.mem.findScalar(u8, line, '=')) |eq| {
                const k = std.mem.trimEnd(u8, line[0..eq], " \t");
                if (@import("../text_utils.zig").eqlIgnoreCaseName(k, key_name)) n += 1;
            }
        }
    }
    return n;
}
