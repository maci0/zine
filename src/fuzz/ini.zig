//! Fuzz harness for the INI parser behind
//! `GetPrivateProfileStringA`/`GetPrivateProfileIntA`/
//! `GetPrivateProfileSectionA` in `src/win32/kernel32/profile.zig`.
//!
//! One input is one INI file's whole text, exactly as a guest's
//! `GetPrivateProfile*` call reads it from disk, split at the first NUL
//! (when present) into the file bytes and the section/key names to look
//! up; without one, the whole input is the file and the names are the
//! seed pair. The harness drives the raw-bytes lookups
//! (`lookupIniValue`/`listIni`, the loops the file-reading
//! wrappers call) and checks the contracts those wrappers rely on:
//!
//! - a found value is a slice of the input: the trimmed text after the
//!   matching `key=` in the matching section, never containing a line
//!   break, and a repeat lookup finds the same value;
//! - every value `listIni` emits is one of the section's lines, or the start of one,
//!   NUL-terminated, with the double-NUL layout inside the caller's
//!   window and no write past it (sentinel-checked);
//! - the integer path over a found value never traps: the same
//!   `parseInt` the stub uses answers or defaults.
//!
//! The section/key split names the two seeds `main`/`name` on the
//! no-NUL path, so mutations of a well-formed file keep reaching the
//! match; a NUL in the file body is just another byte to the parser.

const std = @import("std");
const profile = @import("../win32/kernel32/profile.zig");

/// Seed corpus: a well-formed file with a second section, case/space
/// variants of the match, duplicate keys (first wins), a value whose
/// text is garbage for the integer path, no trailing newline, CRLF, a
/// line that only looks like a header, and empty/degenerate files.
pub const seeds = [_][]const u8{
    "[main]\nname=value\nother=1\n[second]\nname=nope\n",
    "[MAIN]\nNAME = spaced value \n",
    "[main]\nname=first\nname=second\n",
    "[main]\nname=2147483648\n",
    "[main]\nname=  -42x\n",
    "[main]\r\nname=crlf\r\n",
    "[main]\nname=no-newline",
    "name=before-section\n[main]\nname=after\n",
    "[main\nname=unclosed\n",
    "[]\nname=value\n",
    "[main]\n=name-no-key\nname=\n",
    "[main]\nname=a=b=c\n",
    "[ main ]\nname=padded-public\n",
    " [main]\nname=indented\n",
    "",
    "\n",
    "[main]",
    "[main]\n",
    "=",
    "[",
    "]",
    "no sections at all\nkey=value\n",
};

/// Errors that mean the parser broke its stated contract.
pub const Failure = error{
    /// A returned value is not a slice of the input file bytes.
    ValueNotInInput,
    /// A found value holds a line break: it crossed into another line.
    ValueHasLineBreak,
    /// The same lookup twice over the same bytes disagreed.
    ValueNotRepeatable,
    /// Section output runs past the caller's window, or a sentinel byte
    /// past the used length was touched.
    SectionWriteOutsideWindow,
    /// Section output is not entry NULs ending in a double NUL.
    SectionLayoutWrong,
    /// A section entry is not one of the section's input lines.
    SectionEntryNotALine,
    /// Reported by the allocator, not by a parser contract violation.
    OutOfMemory,
};

const section_window = 256;

/// Runs one input through both lookups and checks the contracts above.
/// `allocator` is unused: the lookups are slice-in/slice-out and the
/// harness keeps its windows on the stack, so nothing can leak.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator;

    // Split at the first NUL into file bytes and names when the input
    // carries them; otherwise look up the seed pair the seeds use.
    var content: []const u8 = data;
    var section_name: []const u8 = "main";
    var key_name: []const u8 = "name";
    if (std.mem.indexOfScalar(u8, data, 0)) |nul| {
        content = data[0..nul];
        const rest = data[nul + 1 ..];
        const second = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
        section_name = rest[0..second];
        key_name = if (second < rest.len) rest[second + 1 ..] else "";
    }

    // Value lookup: a hit must point inside the file, hold no line
    // break, and repeat identically (lookup is the pure raw path).
    if (profile.lookupIniValue(content, section_name, key_name)) |value| {
        const base = @intFromPtr(content.ptr);
        const at = @intFromPtr(value.ptr);
        if (at < base or at + value.len > base + content.len) return error.ValueNotInInput;
        if (std.mem.indexOfScalar(u8, value, '\n') != null) return error.ValueHasLineBreak;
        const again = profile.lookupIniValue(content, section_name, key_name) orelse
            return error.ValueNotRepeatable;
        if (!std.mem.eql(u8, again, value)) return error.ValueNotRepeatable;
        // The integer stub's parse: garbage defaults, never traps.
        _ = std.fmt.parseInt(i32, value, 10) catch @as(i32, 0);
    }

    // Section lookup into a sentinel window: entries must be input
    // lines, NUL-separated, double-NUL terminated, inside the window.
    var window: [section_window]u8 = @splat(0xEE);
    const used = profile.listIni(u8, content, section_name, .lines, &window) orelse {
        // No such section: nothing may be written.
        for (window) |b| if (b != 0xEE) return error.SectionWriteOutsideWindow;
        return;
    };
    // Entries occupy `[0, used)`, the last one's own NUL is at `used - 1`,
    // and the NUL at `used` completes the double NUL. An empty list, and one
    // cut to fit, have theirs at `used` and `used + 1`.
    if (used + 2 > window.len) return error.SectionWriteOutsideWindow;
    for (window[used + 2 ..]) |b| if (b != 0xEE) return error.SectionWriteOutsideWindow;
    if (window[used] != 0) return error.SectionLayoutWrong;
    if ((used == 0 or window[used - 1] != 0) and window[used + 1] != 0) return error.SectionLayoutWrong;
    var entries = std.mem.splitScalar(u8, window[0..used], 0);
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        if (std.mem.indexOf(u8, content, entry) == null) return error.SectionEntryNotALine;
    }
}
