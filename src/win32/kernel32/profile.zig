const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const w32cc = @import("../../calling_convention.zig");
const text_utils = @import("../../text_utils.zig");
const ansi = @import("../../ansi.zig");
const host_io = @import("../host_io.zig");

/// Serializes the INI file surface: reads share `ini_content` below, so a
/// concurrent one must not overwrite it between the read and the value copy,
/// and a write must see the file its rewrite replaces. No other lock is taken
/// while it is held.
var ini_buf_mutex = runtime.Mutex{};
const tmp_path_max: usize = 1024;
var ini_first_buf: [16384]u8 = undefined;
/// Holds the file last read. A larger one replaces it with a larger buffer.
var ini_content: []u8 = &ini_first_buf;

// --- INI file support ---

/// Strip a leading UTF-8 BOM. Editors save INI files with one; without
/// stripping, the first line starts with 0xEF, never `[`, so the first
/// section (and every key under it) reads as absent.
fn stripUtf8Bom(content: []const u8) []const u8 {
    if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) return content[3..];
    return content;
}

/// INI lookup over raw bytes: `[section]` then `key=value`, both matched
/// case-insensitively, first match wins. The returned slice points into
/// `content`. `lookupIniSection` below shares the line walk.
pub fn lookupIniValue(content_in: []const u8, section_name: []const u8, key_name: []const u8) ?[]const u8 {
    const content = stripUtf8Bom(content_in);
    var in_section = false;
    var iter = std.mem.splitScalar(u8, content, '\n');
    while (iter.next()) |raw_line| {
        var line = std.mem.trimEnd(u8, raw_line, "\r \t");
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (std.mem.findScalar(u8, line, ']')) |end| {
                const sec = line[1..end];
                in_section = text_utils.eqlIgnoreCaseName(sec, section_name);
            }
            continue;
        }

        if (in_section) {
            if (std.mem.findScalar(u8, line, '=')) |eq| {
                const k = std.mem.trimEnd(u8, line[0..eq], " \t");
                if (text_utils.eqlIgnoreCaseName(k, key_name)) {
                    return std.mem.trimStart(u8, line[eq + 1 ..], " \t");
                }
            }
        }
    }
    return null;
}

/// INI lookup over raw bytes: the section's `key=value` lines, each
/// NUL-terminated into `out`, then one final NUL (the Win32 double-null
/// layout). Returns bytes used including the final NUL, or `null` when
/// `out` cannot hold the double NUL. A line that does not fit ends the
/// walk, matching `GetPrivateProfileSectionA`.
pub fn lookupIniSection(content_in: []const u8, section_name: []const u8, out: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    if (out.len < 2) return null;
    const max_pos = out.len - 2;
    var out_pos: usize = 0;
    var in_section = false;
    var iter = std.mem.splitScalar(u8, content, '\n');
    while (iter.next()) |raw_line| {
        var line = std.mem.trimEnd(u8, raw_line, "\r \t");
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (in_section) break;
            if (std.mem.findScalar(u8, line, ']')) |end| {
                const sec = line[1..end];
                in_section = text_utils.eqlIgnoreCaseName(sec, section_name);
            }
            continue;
        }

        if (in_section) {
            if (line.len + 1 > max_pos - out_pos) break;
            @memcpy(out[out_pos..][0..line.len], line);
            out_pos += line.len;
            out[out_pos] = 0;
            out_pos += 1;
        }
    }
    out[out_pos] = 0;
    out[out_pos + 1] = 0;
    return out_pos + 1;
}

/// Reads the whole INI file at `path`, or null when it cannot be opened. The
/// caller holds `ini_buf_mutex`, which the bytes stay valid under.
/// `host_io.open` converts the path and resolves its case.
fn readIniFileLocked(path: []const u8) !?[]const u8 {
    const fd = host_io.open(path, host_io.O_RDONLY, 0);
    if (fd < 0) return null;
    const file = host_io.fileFromFd(@intCast(fd));
    defer file.close(runtime.io());
    while (true) {
        const len = try file.readPositionalAll(runtime.io(), ini_content, 0);
        if (len < ini_content.len) return ini_content[0..len];
        const larger = try std.heap.page_allocator.alloc(u8, len * 2);
        if (ini_content.ptr != &ini_first_buf) std.heap.page_allocator.free(ini_content);
        ini_content = larger;
    }
}

/// `readIniFileLocked` for the lookups. A read fault is not an absent key:
/// the guest runs on default settings then, so say why.
fn readIniForLookupLocked(file: ?[]const u8) ?[]const u8 {
    const path = file orelse return null;
    return readIniFileLocked(path) catch |err| {
        log.err("KERNEL32: GetPrivateProfile: cannot read '{s}': {}", .{ path, err });
        return null;
    };
}

/// Looks up section/key in the INI file and copies the value into `out`
/// (truncated to `out.len`), less the quotes around it. Returns the length
/// copied, or null when the key is absent.
fn readIniValueInto(comptime Unit: type, file: ?[]const u8, section: []const u8, key: []const u8, out: []Unit) ?usize {
    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();
    var value = lookupIniValue(readIniForLookupLocked(file) orelse return null, section, key) orelse return null;
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
    const n = @min(value.len, out.len);
    copyUnits(Unit, out[0..n], value[0..n]);
    return n;
}

/// Lists the names of the sections, or of the keys of `section`, each ended by
/// a NUL and the list by another. Returns its length without the last NUL. A
/// list that does not fit is cut to end in two NULs, and the length is then
/// `out.len - 2`. Null when the file has no such section.
fn listIniNames(comptime Unit: type, content: []const u8, section: ?[]const u8, out: []Unit) ?usize {
    if (out.len < 2) {
        out[0] = 0;
        return 0;
    }
    var len: usize = 0;
    var found = section == null;
    var iter = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    while (iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r \t");
        if (line.len == 0 or line[0] == ';') continue;
        const name = if (line[0] == '[') blk: {
            if (section) |wanted| {
                if (found) break;
                found = isIniSectionHeader(line, wanted);
                continue;
            }
            break :blk line[1 .. std.mem.findScalar(u8, line, ']') orelse continue];
        } else if (section != null and found)
            std.mem.trimEnd(u8, line[0 .. std.mem.findScalar(u8, line, '=') orelse continue], " \t")
        else
            continue;
        const n = @min(name.len, out.len - 1 - len);
        copyUnits(Unit, out[len..][0..n], name[0..n]);
        len += n + 1;
        if (len >= out.len) {
            out[out.len - 2] = 0;
            out[out.len - 1] = 0;
            return out.len - 2;
        }
        out[len - 1] = 0;
    }
    if (!found) return null;
    out[len] = 0;
    if (len == 0) out[1] = 0;
    return len;
}

test "a missing section or key name lists what the file has" {
    const content = "[One]\r\nb = 1\n;c=2\na=3\n\n[Two Words]\nz=\n";
    var out: [32]u8 = undefined;
    for ([_]struct { ?[]const u8, []const u8 }{
        .{ null, "One\x00Two Words\x00\x00" },
        .{ "one", "b\x00a\x00\x00" },
        .{ "Two Words", "z\x00\x00" },
    }) |case| {
        try std.testing.expectEqual(case[1].len - 1, listIniNames(u8, content, case[0], &out));
        try std.testing.expectEqualStrings(case[1], out[0..case[1].len]);
        // It fits exactly, and one unit less cuts the last name.
        try std.testing.expectEqual(case[1].len - 1, listIniNames(u8, content, case[0], out[0..case[1].len]));
        try std.testing.expectEqual(case[1].len - 3, listIniNames(u8, content, case[0], out[0 .. case[1].len - 1]));
        try std.testing.expectEqualStrings("\x00\x00", out[case[1].len - 3 .. case[1].len - 1]);
    }
    try std.testing.expectEqual(null, listIniNames(u8, content, "Three", &out));
}

/// Copies CP1252 bytes into narrow or wide units, one per byte.
fn copyUnits(comptime Unit: type, out: []Unit, bytes: []const u8) void {
    for (out, bytes) |*unit, b| unit.* = if (Unit == u8) b else @intCast(ansi.byteToCodepoint(b));
}

/// Retrieves a string from the specified section in an initialization file. A
/// null key lists the section's keys, a null section the sections.
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileStringA(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    return profileString(u8, narrowArg(lpAppName), narrowArg(lpKeyName), trace.c_span(lpDefault), lpReturnedString, nSize, narrowArg(lpFileName));
}

fn profileString(comptime Unit: type, section: ?[]const u8, key: ?[]const u8, default: []const Unit, lpReturnedString: usize, nSize: u32, file: ?[]const u8) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetPrivateProfileString{s}('{s}', '{s}', file='{s}')\n", .{ if (Unit == u8) "A" else "W", section orelse "(null)", key orelse "(null)", file orelse "(null)" });
    if (lpReturnedString == 0 or nSize == 0) return 0;
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpReturnedString)))[0..nSize];
    if (section == null or key == null) {
        ini_buf_mutex.lock();
        defer ini_buf_mutex.unlock();
        const content = readIniForLookupLocked(file) orelse return copyDefault(Unit, default, out);
        return @intCast(listIniNames(Unit, content, section, out) orelse return copyDefault(Unit, default, out));
    }
    const len = readIniValueInto(Unit, file, section.?, key.?, out[0 .. nSize - 1]) orelse return copyDefault(Unit, default, out);
    out[len] = 0;
    if (trace.enable_tracing) trace.print("  -> {d} characters\n", .{len});
    return @intCast(len);
}

/// Copies the guest's default string into the non-empty `out`, truncated and
/// NUL-terminated. Returns the length copied.
fn copyDefault(comptime Unit: type, default: []const Unit, out: []Unit) u32 {
    const len = @min(default.len, out.len - 1);
    @memcpy(out[0..len], default[0..len]);
    out[len] = 0;
    return @intCast(len);
}

/// Parses an INI integer the way Win32 does: skip blanks, take an optional
/// sign, then the leading digit run (trailing junk is ignored, so
/// `name=  -42x` is -42). No digits at all yields `nDefault`. The value
/// saturates at the i32 edges, matching `atoi` in `../msvcrt/string.zig`.
fn parseIniInt(value: []const u8, nDefault: i32) i32 {
    var i: usize = 0;
    while (i < value.len and (value[i] == ' ' or value[i] == '\t')) i += 1;
    var negative = false;
    if (i < value.len and (value[i] == '-' or value[i] == '+')) {
        negative = value[i] == '-';
        i += 1;
    }
    const first_digit = i;
    var magnitude: i64 = 0;
    while (i < value.len and std.ascii.isDigit(value[i])) : (i += 1) magnitude = magnitude *| 10 +| (value[i] - '0');
    if (i == first_digit) return nDefault;
    return @intCast(std.math.clamp(if (negative) -magnitude else magnitude, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Retrieves an integer associated with a key in the specified section of an initialization file.
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileIntA(lpAppName: usize, lpKeyName: usize, nDefault: i32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    return profileInt("GetPrivateProfileIntA", narrowArg(lpAppName), narrowArg(lpKeyName), nDefault, narrowArg(lpFileName));
}

fn profileInt(label: []const u8, section: ?[]const u8, key: ?[]const u8, nDefault: i32, file: ?[]const u8) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: {s}('{s}', '{s}', default={d})\n", .{ label, section orelse "(null)", key orelse "(null)", nDefault });
    var value_buf: [2048]u8 = undefined;
    const len = readIniValueInto(u8, file, section orelse return @bitCast(nDefault), key orelse return @bitCast(nDefault), &value_buf) orelse return @bitCast(nDefault);
    const result = parseIniInt(value_buf[0..len], nDefault);
    if (trace.enable_tracing) trace.print("  -> {d}\n", .{result});
    return @bitCast(result);
}

/// Unicode twin of `GetPrivateProfileIntA`: the section, key and file name
/// arrive as wide strings, so they are narrowed first. Registering the A
/// form directly read each wide string as narrow bytes (`"Setup"` becomes
/// `"S"` at the first NUL) and always returned the default.
pub fn GetPrivateProfileIntW(lpAppName: usize, lpKeyName: usize, nDefault: i32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    return profileInt("GetPrivateProfileIntW", narrowWideArg(lpAppName, &app_buf), narrowWideArg(lpKeyName, &key_buf), nDefault, narrowWideArg(lpFileName, &fname_buf));
}

test "parseIniInt: leading integer wins, junk and overflow follow Win32" {
    try std.testing.expectEqual(@as(i32, -42), parseIniInt("  -42x", 7));
    try std.testing.expectEqual(@as(i32, 12), parseIniInt("12!", 7));
    try std.testing.expectEqual(@as(i32, 7), parseIniInt("junk", 7));
    try std.testing.expectEqual(@as(i32, 7), parseIniInt("", 7));
    try std.testing.expectEqual(@as(i32, 7), parseIniInt("-", 7));
    try std.testing.expectEqual(@as(i32, 42), parseIniInt("+42", 7));
    try std.testing.expectEqual(std.math.maxInt(i32), parseIniInt("2147483648", 7));
    try std.testing.expectEqual(std.math.minInt(i32), parseIniInt("-2147483648", 7));
    try std.testing.expectEqual(std.math.minInt(i32), parseIniInt("-2147483649", 7));
    try std.testing.expectEqual(std.math.maxInt(i32), parseIniInt("99999999999999999999", 7));
}

/// Retrieves all keys and values for the specified section of an INI file.
/// Returns key=value pairs as null-terminated strings, followed by an extra null.
pub fn GetPrivateProfileSectionA(lpAppName: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    return profileSection(u8, narrowArg(lpAppName), lpReturnedString, nSize, narrowArg(lpFileName));
}

/// Wide twin of `GetPrivateProfileSectionA`. `nSize` and the return value
/// count wide units.
pub fn GetPrivateProfileSectionW(lpAppName: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var fname_buf: [1024]u8 = undefined;
    return profileSection(u16, narrowWideArg(lpAppName, &app_buf), lpReturnedString, nSize, narrowWideArg(lpFileName, &fname_buf));
}

fn profileSection(comptime Unit: type, section_name: ?[]const u8, lpReturnedString: usize, nSize: u32, file: ?[]const u8) u32 {
    if (lpReturnedString == 0 or nSize < 2) return 0;
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpReturnedString)))[0..nSize];
    @memset(out[0..2], 0); // Double-null terminator for an empty result

    const section = section_name orelse return 0;
    const path = file orelse return 0;
    if (trace.enable_tracing) trace.print("KERNEL32: GetPrivateProfileSection{s}('{s}', buf=0x{X}, size={d}, file='{s}')\n", .{ if (Unit == u8) "A" else "W", section, lpReturnedString, nSize, path });

    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();
    const content = readIniForLookupLocked(path) orelse return 0;
    // A section never outgrows its file, but for the NULs after a last line
    // without a newline. The lookup keeps room for one NUL more than Win32
    // needs, and the return value leaves the final one out.
    const lines = std.heap.page_allocator.alloc(u8, @min(@as(usize, nSize) + 1, content.len + 3)) catch return 0;
    defer std.heap.page_allocator.free(lines);
    const used = lookupIniSection(content, section, lines) orelse return 0;
    copyUnits(Unit, out[0..used], lines[0..used]);
    if (trace.enable_tracing) trace.print("  -> {d} characters\n", .{used - 1});
    return @intCast(used - 1);
}

/// The line starting at `pos`, its terminator included, or null at the end
/// of `content`.
fn rawIniLine(content: []const u8, pos: usize) ?[]const u8 {
    if (pos >= content.len) return null;
    const last = std.mem.findScalarPos(u8, content, pos, '\n') orelse content.len - 1;
    return content[pos .. last + 1];
}

/// Whether a trimmed `[...]` line is the header of `section_name`.
fn isIniSectionHeader(line: []const u8, section_name: []const u8) bool {
    const end = std.mem.findScalar(u8, line, ']') orelse return false;
    return text_utils.eqlIgnoreCaseName(line[1..end], section_name);
}

/// Rewrites `content` with the whole `[section]` (header and its key
/// lines) removed, in memory. The WritePrivateProfileString null-key
/// deletion: same case-insensitive first-match section scan as
/// `lookupIniValue`, dropping lines from the section header up to (not
/// including) the next section header. Absent section is a no-op.
/// Returns bytes used or null when `out_buf` cannot hold the result.
pub fn deleteIniSection(content_in: []const u8, section_name: []const u8, out_buf: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    var in_section = false;
    var w: usize = 0;
    var pos: usize = 0;
    while (rawIniLine(content, pos)) |raw| : (pos += raw.len) {
        var line = std.mem.trimEnd(u8, raw, "\r\n");
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len > 0 and line[0] == '[') {
            in_section = isIniSectionHeader(line, section_name);
        }
        if (!in_section) {
            if (raw.len > out_buf.len - w) return null;
            @memcpy(out_buf[w..][0..raw.len], raw);
            w += raw.len;
        }
    }
    return w;
}

/// Rewrites `content` with `key=value` stored under `[section]`, in memory.
/// Naturally idempotent: (section, key) is the natural key, so a second
/// call with the same value rewrites the one existing line in place and
/// the result equals one call — a guest retry, double-init, or rerun of a
/// setup step cannot stack a duplicate line. A null `value` deletes the
/// key line (Win32 deletion), and deleting an absent key or section is a
/// no-op. Existing key casing, line endings, comments, and unrelated
/// lines are preserved; only the matched line's value is replaced. A new
/// key goes at the end of its section (before the next `[` header or at
/// EOF); a new section goes at EOF. Lines are matched case-insensitively,
/// first match wins, exactly as `lookupIniValue` reads them. Caller owns
/// `out` slice (written into `out_buf`); returns bytes used or null when
/// `out_buf` cannot hold the result.
pub fn upsertIniValue(content_in: []const u8, section_name: []const u8, key_name: []const u8, value: ?[]const u8, out_buf: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    // A "line" here includes its terminator: [start, next) over \n, with
    // a trailing \r part of the terminator kept on replacement.
    var in_section = false;
    var pos: usize = 0;
    while (rawIniLine(content, pos)) |raw| : (pos += raw.len) {
        var line = std.mem.trimEnd(u8, raw, "\r\n");
        line = std.mem.trimStart(u8, line, " \t");

        if (line.len > 0 and line[0] == '[') {
            if (in_section) {
                // Key absent from the section: it goes just before this
                // header, i.e. at `pos` in the original content.
                return appendIniKey(content, pos, key_name, value, out_buf);
            }
            in_section = isIniSectionHeader(line, section_name);
        } else if (in_section and line.len > 0) {
            if (std.mem.findScalar(u8, line, '=')) |eq| {
                const k = std.mem.trimEnd(u8, line[0..eq], " \t");
                if (text_utils.eqlIgnoreCaseName(k, key_name)) {
                    return replaceIniLine(content, pos, raw, value, out_buf);
                }
            }
        }
    }
    if (in_section) return appendIniKey(content, content.len, key_name, value, out_buf);
    // Absent section: a delete is a no-op, a write appends the section.
    const new_value = value orelse return printIni(out_buf, "{s}", .{content});
    return printIni(out_buf, "{s}{s}[{s}]\n{s}={s}\n", .{ content, missingNewline(content), section_name, key_name, new_value });
}

/// The newline that ends an unterminated last line before text is appended.
fn missingNewline(text: []const u8) []const u8 {
    return if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "";
}

/// Formats into `out_buf`. Returns bytes used or null when it is too small.
fn printIni(out_buf: []u8, comptime fmt: []const u8, args: anytype) ?usize {
    return (std.mem.print(out_buf, fmt, args) catch return null).len;
}

/// Replaces the matched key line `raw` at `start` of `content`: same key
/// spelling and terminator, new value — or nothing when deleting.
fn replaceIniLine(content: []const u8, start: usize, raw: []const u8, value: ?[]const u8, out_buf: []u8) ?usize {
    const before = content[0..start];
    const after = content[start + raw.len ..];
    const new_value = value orelse return printIni(out_buf, "{s}{s}", .{ before, after });
    // Keep the original line's key spelling and its terminator bytes.
    const eq = std.mem.findScalar(u8, raw, '=') orelse return null;
    const terminator = if (std.mem.endsWith(u8, raw, "\r\n")) "\r\n" else if (std.mem.endsWith(u8, raw, "\n")) "\n" else "";
    return printIni(out_buf, "{s}{s}{s}{s}{s}", .{ before, raw[0 .. eq + 1], new_value, terminator, after });
}

/// Inserts `key=value\n` at `insert_at` (section end), or copies content
/// unchanged when deleting an absent key.
fn appendIniKey(content: []const u8, insert_at: usize, key_name: []const u8, value: ?[]const u8, out_buf: []u8) ?usize {
    const new_value = value orelse return printIni(out_buf, "{s}", .{content});
    const before = content[0..insert_at];
    return printIni(out_buf, "{s}{s}{s}={s}\n{s}", .{ before, missingNewline(before), key_name, new_value, content[insert_at..] });
}

/// Rewrites `content` with the lines of `[section]` replaced by the
/// NUL-separated ones of `lines`, or the section added at EOF. Returns bytes
/// used or null when `out_buf` cannot hold the result.
fn replaceIniSection(content_in: []const u8, section_name: []const u8, lines: []const u8, out_buf: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    var body: ?usize = null;
    var pos: usize = 0;
    while (rawIniLine(content, pos)) |raw| : (pos += raw.len) {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, "[")) continue;
        if (body != null) break;
        if (isIniSectionHeader(line, section_name)) body = pos + raw.len;
    }
    const before = content[0 .. body orelse content.len];
    var len = (if (body != null)
        printIni(out_buf, "{s}{s}", .{ before, missingNewline(before) })
    else
        printIni(out_buf, "{s}{s}[{s}]\n", .{ before, missingNewline(before), section_name })) orelse return null;
    var iter = std.mem.tokenizeScalar(u8, lines, 0);
    while (iter.next()) |line| len += printIni(out_buf[len..], "{s}\n", .{line}) orelse return null;
    return len + (printIni(out_buf[len..], "{s}", .{content[pos..]}) orelse return null);
}

/// Rewrites the INI file at `file_path_raw` with `bytes` (creating it when
/// absent); the caller holds `ini_buf_mutex`. Atomically: writes to a
/// sibling temp file, closes it checked, then renames over the destination.
/// O_TRUNC on the destination would destroy the old contents before any
/// byte lands, so a failed write/close left a torn or empty file behind
/// while reporting failure. The temp lives beside the destination (same
/// directory, same filesystem) so the rename is atomic; a failed write
/// removes only the temp and leaves the destination byte-identical.
fn rewriteIniFileLocked(label: []const u8, file_path_raw: []const u8, bytes: []const u8) bool {
    const suffix = ".zine-tmp";
    if (file_path_raw.len + suffix.len > tmp_path_max) return false;
    var tmp_path: [tmp_path_max]u8 = undefined;
    @memcpy(tmp_path[0..file_path_raw.len], file_path_raw);
    @memcpy(tmp_path[file_path_raw.len..][0..suffix.len], suffix);
    const tmp_name = tmp_path[0 .. file_path_raw.len + suffix.len];
    // A leftover temp from a crashed earlier write must not block this
    // one; ini_buf_mutex serializes writers in this process.
    _ = host_io.deleteFile(tmp_name);
    const fd = host_io.open(tmp_name, host_io.O_WRONLY | host_io.O_CREAT | host_io.O_EXCL, 0o666);
    if (fd < 0) {
        log.err("KERNEL32: {s}: cannot open '{s}' for rewrite", .{ label, file_path_raw });
        return false;
    }
    const file = host_io.fileFromFd(fd);
    host_io.writeAllToFile(file, bytes) catch |err| {
        log.err("KERNEL32: {s}: cannot write '{s}': {}", .{ label, file_path_raw, err });
        host_io.closeFile(file);
        _ = host_io.deleteFile(tmp_name);
        return false;
    };
    if (!host_io.closeFileChecked(file)) {
        log.err("KERNEL32: {s}: closing '{s}' failed, written INI data may be incomplete", .{ label, file_path_raw });
        _ = host_io.deleteFile(tmp_name);
        return false;
    }
    const posix_fs = @import("../posix_fs.zig");
    if (posix_fs.moveFileWin32(tmp_name, file_path_raw, true) != .ok) {
        log.err("KERNEL32: {s}: cannot publish '{s}' from temp file", .{ label, file_path_raw });
        _ = host_io.deleteFile(tmp_name);
        return false;
    }
    return true;
}

const IniEdit = union(enum) {
    /// A null value deletes the key.
    value: struct { key: []const u8, value: ?[]const u8 },
    /// The NUL-separated lines of a section; null deletes it.
    section: ?[]const u8,
};

/// Applies `edit` to `[section]` of the INI file `path`, creating it when
/// absent. Returns Win32 success (1) or 0. A retry converges on the same bytes,
/// and one that changes nothing leaves the file untouched.
fn editIniFile(label: []const u8, section: []const u8, edit: IniEdit, path: []const u8) i32 {
    if (path.len == 0 or section.len == 0) return 0;
    // The read, the edit and the rewrite are one step: of two guest threads
    // writing different keys, the second would drop the first one's.
    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();

    const stored = readIniFileLocked(path) catch |err| {
        log.err("KERNEL32: {s}: cannot read '{s}': {}", .{ label, path, err });
        return 0;
    };
    const content = stored orelse "";
    const growth = switch (edit) {
        .value => |v| v.key.len + if (v.value) |value| value.len else 0,
        // A line's NUL becomes a newline.
        .section => |lines| if (lines) |text| text.len + 1 else 0,
    };
    // Besides those, an edit adds a header, separators and a newline.
    const out = std.heap.page_allocator.alloc(u8, content.len + section.len + growth + 16) catch {
        @import("error.zig").SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
        return 0;
    };
    defer std.heap.page_allocator.free(out);
    // The edits strip a leading BOM from their view; carry its bytes across
    // the rewrite so a write never silently de-encodes the file.
    const bom_len = content.len - stripUtf8Bom(content).len;
    @memcpy(out[0..bom_len], content[0..bom_len]);
    const body = out[bom_len..];
    const body_len = switch (edit) {
        .value => |v| upsertIniValue(content, section, v.key, v.value, body),
        .section => |lines| if (lines) |text| replaceIniSection(content, section, text, body) else deleteIniSection(content, section, body),
    } orelse return 0;
    const text = out[0 .. bom_len + body_len];
    if (stored != null and std.mem.eql(u8, text, content)) return 1;
    return @intFromBool(rewriteIniFileLocked(label, path, text));
}

/// Copies a string into the specified section of an initialization file. A null
/// string deletes the key, a null key the section.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileStringA(lpAppName: usize, lpKeyName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    return writeProfileString(trace.c_span(lpAppName), narrowArg(lpKeyName), narrowArg(lpString), trace.c_span(lpFileName));
}

/// Unicode twin of `WritePrivateProfileStringA`.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileStringW(lpAppName: usize, lpKeyName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    var sec_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    const value: ?[]u8 = if (lpString == 0) null else narrowCopy(trace.c_span_w(lpString)) orelse return 0;
    defer if (value) |text| std.heap.page_allocator.free(text);
    return writeProfileString(wideToNarrow(lpAppName, &sec_buf), narrowWideArg(lpKeyName, &key_buf), value, wideToNarrow(lpFileName, &fname_buf));
}

fn writeProfileString(section: []const u8, key: ?[]const u8, value: ?[]const u8, path: []const u8) i32 {
    const edit: IniEdit = if (key) |k| .{ .value = .{ .key = k, .value = value } } else .{ .section = null };
    const rc = editIniFile("WritePrivateProfileString", section, edit, path);
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileString('{s}', '{s}', file='{s}') -> {d}\n", .{ section, key orelse "<section>", path, rc });
    return rc;
}

/// Length of a list of NUL-terminated strings, up to the empty one that ends it.
fn stringListLen(comptime Unit: type, list: [*]align(1) const Unit) usize {
    var len: usize = 0;
    while (list[len] != 0) : (len += 1) while (list[len] != 0) : (len += 1) {};
    return len;
}

/// Replaces the lines of section `lpAppName` of the INI file `lpFileName` with
/// the `key=value` strings of `lpString` (double-NUL layout); a null
/// `lpString` deletes the section.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileSectionA(lpAppName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    var lines: ?[]const u8 = null;
    if (lpString != 0) {
        const list: [*]const u8 = @ptrFromInt(trace.addr(lpString));
        lines = list[0..stringListLen(u8, list)];
    }
    return writeProfileSection(trace.c_span(lpAppName), lines, trace.c_span(lpFileName));
}

/// Wide twin of `WritePrivateProfileSectionA`.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileSectionW(lpAppName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    var sec_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    var lines: ?[]u8 = null;
    if (lpString != 0) {
        const list: [*]const u16 = @ptrFromInt(trace.addr(lpString));
        lines = narrowCopy(list[0..stringListLen(u16, list)]) orelse return 0;
    }
    defer if (lines) |text| std.heap.page_allocator.free(text);
    return writeProfileSection(wideToNarrow(lpAppName, &sec_buf), lines, wideToNarrow(lpFileName, &fname_buf));
}

fn writeProfileSection(section: []const u8, lines: ?[]const u8, path: []const u8) i32 {
    const rc = editIniFile("WritePrivateProfileSection", section, .{ .section = lines }, path);
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileSection('{s}', file='{s}') -> {d}\n", .{ section, path, rc });
    return rc;
}

/// Narrow copy of wide text of any length, for the caller to free.
fn narrowCopy(wide: []const u16) ?[]u8 {
    const buf = std.heap.page_allocator.alloc(u8, wide.len) catch return null;
    const narrow = ansi.wideToAnsi(wide, buf);
    // A surrogate pair takes one byte.
    return std.heap.page_allocator.realloc(buf, narrow.len) catch {
        std.heap.page_allocator.free(buf);
        return null;
    };
}

fn wideToNarrow(wide_ptr: usize, buf: []u8) []const u8 {
    if (wide_ptr == 0) return "";
    return ansi.narrowWide(trace.c_span_w(wide_ptr), buf);
}

/// A guest's narrow string argument, null when absent.
fn narrowArg(ptr: usize) ?[]const u8 {
    return if (ptr == 0) null else trace.c_span(ptr);
}

fn narrowWideArg(wide_ptr: usize, buf: []u8) ?[]const u8 {
    return if (wide_ptr == 0) null else wideToNarrow(wide_ptr, buf);
}

/// Retrieves a string from the specified section in an initialization file (Unicode version).
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileStringW(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    const default: []const u16 = if (lpDefault == 0) &.{} else trace.c_span_w(lpDefault);
    return profileString(u16, narrowWideArg(lpAppName, &app_buf), narrowWideArg(lpKeyName, &key_buf), default, lpReturnedString, nSize, narrowWideArg(lpFileName, &fname_buf));
}

test "upsertIniValue: writing the same key twice converges on one line" {
    var buf: [256]u8 = undefined;
    var buf2: [256]u8 = undefined;
    const once_len = upsertIniValue("[Setup]\nOld=1\n[Other]\nx=y\n", "Setup", "Old", "2", &buf).?;
    const once = buf[0..once_len];
    try std.testing.expectEqualStrings("[Setup]\nOld=2\n[Other]\nx=y\n", once);
    // Second execution of the same write: identical bytes, no second line.
    const twice_len = upsertIniValue(once, "Setup", "Old", "2", &buf2).?;
    try std.testing.expectEqualStrings(once, buf2[0..twice_len]);
    // A new key lands at its section end, and re-running that also converges.
    const add_len = upsertIniValue(once, "Setup", "New", "3", &buf2).?;
    try std.testing.expectEqualStrings("[Setup]\nOld=2\nNew=3\n[Other]\nx=y\n", buf2[0..add_len]);
    const added = buf2[0..add_len];
    const add2_len = upsertIniValue(added, "Setup", "New", "3", &buf).?;
    try std.testing.expectEqualStrings(added, buf[0..add2_len]);
    // A new section appends once; a null value deletes the key line only.
    const sec_len = upsertIniValue("[Setup]\nOld=2\n[Other]\nx=y\n", "Fresh", "k", "v", &buf2).?;
    try std.testing.expectEqualStrings("[Setup]\nOld=2\n[Other]\nx=y\n[Fresh]\nk=v\n", buf2[0..sec_len]);
    const del_len = upsertIniValue("[Setup]\nOld=2\n[Other]\nx=y\n", "Setup", "Old", null, &buf).?;
    try std.testing.expectEqualStrings("[Setup]\n[Other]\nx=y\n", buf[0..del_len]);
    const del2_len = upsertIniValue(buf[0..del_len], "Setup", "Old", null, &buf2).?;
    try std.testing.expectEqualStrings(buf[0..del_len], buf2[0..del2_len]);
}

test "INI lookup skips a UTF-8 BOM before the first section" {
    // Not stripped, the BOM's 0xEF heads the first line, so `[Setup]`
    // never matches and the key reads as absent.
    const with_bom = "\xEF\xBB\xBF[Setup]\nOld=1\n";
    try std.testing.expectEqualStrings("1", lookupIniValue(with_bom, "Setup", "Old").?);
    var out: [32]u8 = undefined;
    const used = lookupIniSection(with_bom, "Setup", &out).?;
    try std.testing.expectEqualStrings("Old=1", std.mem.span(@as([*:0]u8, @ptrCast(&out))));
    _ = used;
    // Upsert finds the section instead of appending a duplicate one.
    var buf: [256]u8 = undefined;
    const n = upsertIniValue(with_bom, "Setup", "Old", "2", &buf).?;
    try std.testing.expectEqualStrings("[Setup]\nOld=2\n", buf[0..n]);
}

test "WritePrivateProfileStringA: rerun stores same value once" {
    const path_utils = @import("../../path_utils.zig");
    var saved_dir: [1024]u8 = undefined;
    @memcpy(saved_dir[0..path_utils.current_directory_len], path_utils.current_directory[0..path_utils.current_directory_len]);
    const saved_len = path_utils.current_directory_len;
    defer {
        @memcpy(path_utils.current_directory[0..saved_len], saved_dir[0..saved_len]);
        path_utils.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = runtime.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "zine.ini", .data = "[Setup]\nOld=1\n" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    const fname = "zine.ini\x00";
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileStringA(@intFromPtr("Setup".ptr), @intFromPtr("Old".ptr), @intFromPtr("2".ptr), @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileStringA(@intFromPtr("Setup".ptr), @intFromPtr("Old".ptr), @intFromPtr("2".ptr), @intFromPtr(fname.ptr)));
    const got = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("[Setup]\nOld=2\n", got);
}

test "WritePrivateProfileSectionA: rerun stores each key once" {
    const path_utils = @import("../../path_utils.zig");
    var saved_dir: [1024]u8 = undefined;
    @memcpy(saved_dir[0..path_utils.current_directory_len], path_utils.current_directory[0..path_utils.current_directory_len]);
    const saved_len = path_utils.current_directory_len;
    defer {
        @memcpy(path_utils.current_directory[0..saved_len], saved_dir[0..saved_len]);
        path_utils.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = runtime.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "zine.ini", .data = "[Other]\nx=y\n" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    const fname = "zine.ini\x00";
    const section = "a=1\x00b=2\x00\x00";
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), @intFromPtr(section.ptr), @intFromPtr(fname.ptr)));
    // Second execution of the same section buffer: identical bytes, no
    // duplicate section header or key lines.
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), @intFromPtr(section.ptr), @intFromPtr(fname.ptr)));
    const got = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("[Other]\nx=y\n[Setup]\na=1\nb=2\n", got);

    // Re-running with a changed value replaces in place, still once.
    const updated = "a=9\x00b=2\x00\x00";
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), @intFromPtr(updated.ptr), @intFromPtr(fname.ptr)));
    const got2 = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(got2);
    try std.testing.expectEqualStrings("[Other]\nx=y\n[Setup]\na=9\nb=2\n", got2);

    // An empty section buffer creates the header once; a null buffer
    // deletes the section, and deleting again changes nothing.
    const empty = "\x00";
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Fresh".ptr), @intFromPtr(empty.ptr), @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Fresh".ptr), @intFromPtr(empty.ptr), @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), 0, @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), 0, @intFromPtr(fname.ptr)));
    const got3 = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(got3);
    try std.testing.expectEqualStrings("[Other]\nx=y\n[Fresh]\n", got3);
}

test "deleteIniSection: repeat delete is a no-op" {
    var buf: [256]u8 = undefined;
    var buf2: [256]u8 = undefined;
    const once_len = deleteIniSection("[Setup]\nOld=2\n[Other]\nx=y\n", "Setup", &buf).?;
    try std.testing.expectEqualStrings("[Other]\nx=y\n", buf[0..once_len]);
    const twice_len = deleteIniSection(buf[0..once_len], "Setup", &buf2).?;
    try std.testing.expectEqualStrings(buf[0..once_len], buf2[0..twice_len]);
}

/// Retrieves a string from the specified section in the Win.ini file.
/// Implementation status: Stub (returns the default value)
pub fn stub_GetProfileStringA(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    if (lpReturnedString == 0 or nSize == 0) return 0;
    const buf = @as([*]u8, @ptrFromInt(trace.addr(lpReturnedString)));
    const copied = copyDefault(u8, trace.c_span(lpDefault), buf[0..nSize]);
    if (trace.enable_tracing and lpDefault != 0) {
        const app = if (lpAppName != 0) trace.c_span(lpAppName) else "(null)";
        const key = if (lpKeyName != 0) trace.c_span(lpKeyName) else "(null)";
        trace.print("KERNEL32: GetProfileStringA('{s}', '{s}') -> default\n", .{ app, key });
    }
    return copied;
}

test "GetPrivateProfileSectionW returns the wide twin of the ANSI section" {
    const path_utils = @import("../../path_utils.zig");
    var saved_dir: [1024]u8 = undefined;
    @memcpy(saved_dir[0..path_utils.current_directory_len], path_utils.current_directory[0..path_utils.current_directory_len]);
    const saved_len = path_utils.current_directory_len;
    defer {
        @memcpy(path_utils.current_directory[0..saved_len], saved_dir[0..saved_len]);
        path_utils.current_directory_len = saved_len;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = runtime.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "zine.ini", .data = "[Setup]\nName=hello\nCount=3\n[Other]\nx=y\n" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    path_utils.setCurrentDirectory(dir_buf[0..dir_len]);

    var path_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const fname = try std.mem.printSentinel(&path_buf, "{s}/zine.ini", .{dir_buf[0..dir_len]}, 0);
    var fname_w: [std.Io.Dir.max_path_bytes]u16 = undefined;
    for (fname, 0..) |b, idx| fname_w[idx] = b;
    fname_w[fname.len] = 0;
    const section_w = [_]u16{ 'S', 'e', 't', 'u', 'p', 0 };
    var out_buf: [64]u16 = undefined;
    const got = GetPrivateProfileSectionW(@intFromPtr(&section_w), @intFromPtr(&out_buf), out_buf.len, @intFromPtr(&fname_w));
    try std.testing.expectEqual(@as(u32, 19), got);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'N', 'a', 'm', 'e', '=', 'h', 'e', 'l', 'l', 'o', 0, 'C', 'o', 'u', 'n', 't', '=', '3', 0, 0 }, out_buf[0..20]);

    var short_buf: [13]u16 = undefined;
    const short_got = GetPrivateProfileSectionW(@intFromPtr(&section_w), @intFromPtr(&short_buf), short_buf.len, @intFromPtr(&fname_w));
    try std.testing.expectEqual(@as(u32, 11), short_got);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'N', 'a', 'm', 'e', '=', 'h', 'e', 'l', 'l', 'o', 0, 0 }, short_buf[0..12]);

    const missing_w = [_]u16{ 'N', 'o', 'p', 'e', 0 };
    var empty_buf: [8]u16 = undefined;
    const empty_got = GetPrivateProfileSectionW(@intFromPtr(&missing_w), @intFromPtr(&empty_buf), empty_buf.len, @intFromPtr(&fname_w));
    try std.testing.expectEqual(@as(u32, 0), empty_got);
    try std.testing.expectEqual(@as(u16, 0), empty_buf[0]);
    try std.testing.expectEqual(@as(u16, 0), empty_buf[1]);
}

test "the wide profile reads fall back to the default for a null section or key" {
    const name = std.unicode.utf8ToUtf16LeStringLiteral("Setup");
    try std.testing.expectEqual(@as(u32, 7), GetPrivateProfileIntW(@intFromPtr(name), 0, 7, @intFromPtr(name)));
    try std.testing.expectEqual(@as(u32, 7), GetPrivateProfileIntW(0, @intFromPtr(name), 7, @intFromPtr(name)));
    var out: [8]u16 = undefined;
    try std.testing.expectEqual(@as(u32, 5), GetPrivateProfileStringW(@intFromPtr(name), 0, @intFromPtr(name), @intFromPtr(&out), out.len, @intFromPtr(name)));
    try std.testing.expectEqualSlices(u16, name[0..6], out[0..6]);
}

test "long and empty values reach the wide profile reads whole" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    const path = ".zig-cache/tmp/zine-ini-long.ini";
    const long: [6000]u8 = @splat('v');
    {
        const fd = host_io.open(path, host_io.O_WRONLY | host_io.O_CREAT | host_io.O_TRUNC, 0o666);
        try std.testing.expect(fd >= 0);
        const file = host_io.fileFromFd(fd);
        defer host_io.closeFile(file);
        try host_io.writeAllToFile(file, "[Main]\nEmpty=\nLong=" ++ &long ++ "\nEuro=\x80");
    }
    defer _ = host_io.deleteFile(path);
    const lit = std.unicode.utf8ToUtf16LeStringLiteral;
    const main = @intFromPtr(lit("Main"));
    const file_w = @intFromPtr(lit(path));
    var out: [6100]u16 = undefined;
    try std.testing.expectEqual(6000, GetPrivateProfileStringW(main, @intFromPtr(lit("Long")), 0, @intFromPtr(&out), out.len, file_w));
    try std.testing.expectEqual('v', out[5999]);
    try std.testing.expectEqual(0, out[6000]);
    // Present but empty is not absent: no default, as in the A form.
    try std.testing.expectEqual(0, GetPrivateProfileStringW(main, @intFromPtr(lit("Empty")), @intFromPtr(lit("default")), @intFromPtr(&out), out.len, file_w));
    try std.testing.expectEqual(1, GetPrivateProfileStringW(main, @intFromPtr(lit("Euro")), 0, @intFromPtr(&out), out.len, file_w));
    try std.testing.expectEqual(0x20AC, out[0]);
    // "Empty=" and "Long=..." and "Euro=.", each with its NUL.
    const section_len = 7 + 6006 + 7;
    try std.testing.expectEqual(section_len, GetPrivateProfileSectionW(main, @intFromPtr(&out), out.len, file_w));
    // A buffer the section fits exactly takes all of it.
    var exact: [section_len + 1]u8 = undefined;
    try std.testing.expectEqual(section_len, GetPrivateProfileSectionA(@intFromPtr("Main"), @intFromPtr(&exact), exact.len, @intFromPtr(path)));
}

test "INI files past 16 KiB are read and rewritten whole" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    const path = ".zig-cache/tmp/zine-ini-large.ini";
    var text: [30000]u8 = undefined;
    @memset(&text, 'x');
    @memcpy(text[0..8], "[Big]\nk=");
    const last = "\n[Last]\nkey=\"quoted \"\n";
    @memcpy(text[text.len - last.len ..], last);
    {
        const fd = host_io.open(path, host_io.O_WRONLY | host_io.O_CREAT | host_io.O_TRUNC, 0o666);
        try std.testing.expect(fd >= 0);
        const file = host_io.fileFromFd(fd);
        defer host_io.closeFile(file);
        try host_io.writeAllToFile(file, &text);
    }
    defer _ = host_io.deleteFile(path);
    var out: [32]u8 = undefined;
    const last_name = @intFromPtr("Last");
    const file = @intFromPtr(path);
    try std.testing.expectEqual(7, GetPrivateProfileStringA(last_name, @intFromPtr("key"), 0, @intFromPtr(&out), out.len, file));
    try std.testing.expectEqualStrings("quoted ", out[0..7]);
    try std.testing.expectEqual(9, GetPrivateProfileStringA(0, 0, 0, @intFromPtr(&out), out.len, file));
    try std.testing.expectEqualStrings("Big\x00Last\x00\x00", out[0..10]);
    // The new lines take the place of the old ones.
    try std.testing.expectEqual(1, stub_WritePrivateProfileSectionA(last_name, @intFromPtr("a=1\x00b=2\x00"), file));
    try std.testing.expectEqual(4, GetPrivateProfileStringA(last_name, 0, 0, @intFromPtr(&out), out.len, file));
    try std.testing.expectEqualStrings("a\x00b\x00\x00", out[0..5]);
}
