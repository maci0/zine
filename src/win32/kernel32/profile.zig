const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const w32cc = @import("../../calling_convention.zig");
const text_utils = @import("../../text_utils.zig");
const ansi = @import("../../ansi.zig");
const path_utils = @import("../../path_utils.zig");
const host_io = @import("../host_io.zig");
const posix_fs = @import("../posix_fs.zig");
const fail = @import("error.zig").fail;
const ansiArg = @import("path.zig").ansiArg;
const wideArg = @import("path.zig").wideArg;

const ERROR_NOT_ENOUGH_MEMORY = 8;
const ERROR_WRITE_FAULT = 29;
const ERROR_READ_FAULT = 30;
const ERROR_INVALID_PARAMETER = 87;

/// Serializes the INI file surface: reads share `ini_content` below, so a
/// concurrent one must not overwrite it between the read and the value copy,
/// and a write must see the file its rewrite replaces. No other lock is taken
/// while it is held.
var ini_buf_mutex = runtime.Mutex{};
const tmp_path_max: usize = 1024;
const ini_max_bytes: usize = 64 * 1024 * 1024;
var ini_first_buf: [16384]u8 = undefined;
/// Holds the file last read. A larger one replaces it with a larger buffer.
var ini_content: []u8 = &ini_first_buf;

/// Cached metadata for `ini_content`, validated by raw host `stat` (bypassing
/// `guestStat` virtual-clock masking) and `posix_fs.fsWriteGen()`.
const IniCacheMeta = struct {
    valid: bool = false,
    host_path_buf: [tmp_path_max]u8 = undefined,
    host_path_len: usize = 0,
    inode: std.Io.File.INode = 0,
    mtime_ns: i96 = 0,
    size: u64 = 0,
    write_gen: u32 = 0,
    content_len: usize = 0,
};
var ini_cache: IniCacheMeta = .{};

/// Section offset index over `stripUtf8Bom(ini_content[0..content_len])`,
/// built once per cache miss so repeated lookups jump straight to matching
/// section bodies without rescanning preceding sections.
const IniSection = struct {
    name_start: usize,
    name_len: usize,
    body_start: usize,
    body_end: usize,
    /// ASCII-folded FNV-1a hash, or null if non-ASCII (NFC/NFD fallback).
    ascii_hash: ?u32,
};
var ini_sections_inline: [64]IniSection = undefined;
var ini_sections_overflow: std.ArrayList(IniSection) = .empty;
var ini_section_count: usize = 0;
var ini_sections_complete: bool = false;

fn asciiFoldHash(s: []const u8) ?u32 {
    var h: u32 = 2166136261;
    for (s) |b| {
        if (b >= 0x80) return null;
        h = (h ^ std.ascii.toLower(b)) *% 16777619;
    }
    return h;
}

fn sectionEntryPtr(idx: usize) *IniSection {
    if (idx < ini_sections_inline.len) return &ini_sections_inline[idx];
    return &ini_sections_overflow.items[idx - ini_sections_inline.len];
}

fn appendSectionLocked(entry: IniSection) ?usize {
    const idx = ini_section_count;
    if (idx < ini_sections_inline.len) {
        ini_sections_inline[idx] = entry;
        ini_section_count += 1;
        return idx;
    }
    ini_sections_overflow.append(std.heap.page_allocator, entry) catch return null;
    ini_section_count += 1;
    return idx;
}

fn invalidateIniCacheLocked() void {
    ini_cache.valid = false;
    ini_section_count = 0;
    ini_sections_complete = false;
    ini_sections_overflow.clearRetainingCapacity();
}

fn buildIniSectionIndexLocked(raw_content: []const u8) void {
    const text = stripUtf8Bom(raw_content);
    ini_section_count = 0;
    ini_sections_overflow.clearRetainingCapacity();
    var pos: usize = 0;
    var open_idx: ?usize = null;
    while (nextIniLine(text, &pos)) |line| {
        const sec_name = line.section() orelse continue;
        if (open_idx) |prev| sectionEntryPtr(prev).body_end = line.start;
        const name_start = @intFromPtr(sec_name.ptr) - @intFromPtr(text.ptr);
        open_idx = appendSectionLocked(.{
            .name_start = name_start,
            .name_len = sec_name.len,
            .body_start = pos,
            .body_end = text.len,
            .ascii_hash = asciiFoldHash(sec_name),
        }) orelse {
            ini_sections_complete = false;
            return;
        };
    }
    ini_sections_complete = true;
}

/// The file of the *Profile* functions, and of the *PrivateProfile* ones
/// that name none.
const win_ini = "C:\\WINDOWS\\WIN.INI";

// --- INI file support ---

/// Strip a leading UTF-8 BOM. Editors save INI files with one; without
/// stripping, the first line starts with 0xEF, never `[`, so the first
/// section (and every key under it) reads as absent.
fn stripUtf8Bom(content: []const u8) []const u8 {
    if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) return content[3..];
    return content;
}

/// One line of an INI file.
const IniLine = struct {
    /// Where it starts in the file.
    start: usize,
    /// With its terminator.
    raw: []const u8,
    /// Without the terminator and the blanks around it.
    text: []const u8,

    /// The name in a `[section]` header, null for another line.
    fn section(line: IniLine) ?[]const u8 {
        if (!std.mem.startsWith(u8, line.text, "[")) return null;
        return line.text[1 .. std.mem.findScalar(u8, line.text, ']') orelse return null];
    }

    fn isHeaderOf(line: IniLine, section_name: []const u8) bool {
        return text_utils.eqlIgnoreCaseName(line.section() orelse return false, section_name);
    }

    /// The value of a `key=value` line of `key_name`, null for another line.
    fn valueOf(line: IniLine, key_name: []const u8) ?[]const u8 {
        const eq = std.mem.findScalar(u8, line.text, '=') orelse return null;
        if (!text_utils.eqlIgnoreCaseName(std.mem.trimEnd(u8, line.text[0..eq], " \t"), key_name)) return null;
        return std.mem.trimStart(u8, line.text[eq + 1 ..], " \t");
    }
};

/// The line at `pos` of `content`, which moves past it; null at the end.
fn nextIniLine(content: []const u8, pos: *usize) ?IniLine {
    const start = pos.*;
    if (start >= content.len) return null;
    pos.* = if (std.mem.findScalarPos(u8, content, start, '\n')) |at| at + 1 else content.len;
    const raw = content[start..pos.*];
    return .{ .start = start, .raw = raw, .text = std.mem.trimStart(u8, std.mem.trimEnd(u8, raw, "\r\n \t"), " \t") };
}

/// INI lookup over raw bytes: `[section]` then `key=value`, both matched
/// case-insensitively, first match wins. The returned slice points into
/// `content`.
pub fn lookupIniValue(content_in: []const u8, section_name: []const u8, key_name: []const u8) ?[]const u8 {
    const content = stripUtf8Bom(content_in);
    var in_section = false;
    var pos: usize = 0;
    while (nextIniLine(content, &pos)) |line| {
        if (line.section() != null) {
            in_section = line.isHeaderOf(section_name);
        } else if (in_section) {
            if (line.valueOf(key_name)) |value| return value;
        }
    }
    return null;
}

/// Indexed lookup over `ini_content` under `ini_buf_mutex`. Preserves exact
/// `lookupIniValue` semantics (BOM stripping, duplicate section headers,
/// Unicode NFC/NFD folding) while scanning only matching section bodies.
fn lookupIniValueIndexedLocked(content_in: []const u8, section_name: []const u8, key_name: []const u8) ?[]const u8 {
    if (!ini_sections_complete) return lookupIniValue(content_in, section_name, key_name);
    const text = stripUtf8Bom(content_in);
    const query_hash = asciiFoldHash(section_name);
    for (0..ini_section_count) |idx| {
        const sec = sectionEntryPtr(idx);
        if (query_hash != null and sec.ascii_hash != null and query_hash.? != sec.ascii_hash.?) continue;
        if (!text_utils.eqlIgnoreCaseName(text[sec.name_start..][0..sec.name_len], section_name)) continue;
        const body = text[sec.body_start..sec.body_end];
        var pos: usize = 0;
        while (nextIniLine(body, &pos)) |line| {
            if (line.valueOf(key_name)) |value| return value;
        }
    }
    return null;
}

/// Reads the whole INI file at `path`, or null when it cannot be opened. The
/// caller holds `ini_buf_mutex`, which the bytes stay valid under.
/// Reuses the cached buffer and section index when raw host stat and
/// `fsWriteGen` match, and pre-sizes `ini_content` from `fstat.size` on miss.
fn readIniFileLocked(path: []const u8) !?[]const u8 {
    var host_buf: [tmp_path_max]u8 = undefined;
    const host_len = path_utils.toHostPath(path, &host_buf);
    if (host_len == 0) return null;
    const host_path = host_buf[0..host_len];

    const gen_before = posix_fs.fsWriteGen();
    if (ini_cache.valid and ini_cache.host_path_len == host_path.len and
        std.mem.eql(u8, ini_cache.host_path_buf[0..ini_cache.host_path_len], host_path) and
        ini_cache.write_gen == gen_before)
    {
        switch (posix_fs.statDetailed(host_path)) {
            .ok => |st| {
                if (st.inode == ini_cache.inode and st.mtime.nanoseconds == ini_cache.mtime_ns and st.size == ini_cache.size) {
                    return ini_content[0..ini_cache.content_len];
                }
            },
            .file_not_found, .path_not_found => {
                invalidateIniCacheLocked();
                return null;
            },
        }
    }

    invalidateIniCacheLocked();
    const fd = switch (posix_fs.openDetailed(host_path, posix_fs.O_RDONLY)) {
        .fd => |v| v,
        else => return null,
    };
    const file = host_io.fileFromFd(fd);
    defer posix_fs.fsClose(file);

    const raw_stat = host_io.statFileRaw(file);
    if (raw_stat) |st| {
        const capped: usize = @intCast(@min(st.size, ini_max_bytes));
        // Reserve one extra byte so `len < ini_content.len` terminates on the first read.
        if (capped >= ini_content.len) {
            const target = @max(ini_content.len * 2, capped + 1);
            const larger = try std.heap.page_allocator.alloc(u8, target);
            if (ini_content.ptr != &ini_first_buf) std.heap.page_allocator.free(ini_content);
            ini_content = larger;
        }
    }

    var len: usize = 0;
    while (true) {
        len = try host_io.readPositional(file, ini_content, 0);
        if (len < ini_content.len or ini_content.len >= ini_max_bytes) break;
        const next_size = @min(ini_content.len * 2, ini_max_bytes);
        const larger = try std.heap.page_allocator.alloc(u8, next_size);
        if (ini_content.ptr != &ini_first_buf) std.heap.page_allocator.free(ini_content);
        ini_content = larger;
    }

    const slice = ini_content[0..len];
    buildIniSectionIndexLocked(slice);
    if (raw_stat) |st| {
        @memcpy(ini_cache.host_path_buf[0..host_path.len], host_path);
        ini_cache.host_path_len = host_path.len;
        ini_cache.inode = st.inode;
        ini_cache.mtime_ns = st.mtime.nanoseconds;
        ini_cache.size = st.size;
        ini_cache.write_gen = gen_before;
        ini_cache.content_len = len;
        ini_cache.valid = true;
    }
    return slice;
}

/// `readIniFileLocked` for the lookups. A read fault is not an absent key:
/// the guest runs on default settings then, so say why.
fn readIniForLookupLocked(file: ?[]const u8) ?[]const u8 {
    const path = file orelse win_ini;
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
    var value = lookupIniValueIndexedLocked(readIniForLookupLocked(file) orelse return null, section, key) orelse return null;
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
    const n = @min(value.len, out.len);
    copyUnits(Unit, out[0..n], value[0..n]);
    return n;
}

/// Lists the names of the sections, or the lines of `section` or their keys,
/// each ended by a NUL and the list by another. Comments are left out. Returns
/// its length without the last NUL. A list that does not fit is cut to end in
/// two NULs, and the length is then `out.len - 2`. Null when the file has no
/// such section.
pub const IniListKind = enum { names, lines };

pub fn listIni(comptime Unit: type, content: []const u8, section: ?[]const u8, what: IniListKind, out: []Unit) ?usize {
    if (out.len < 2) {
        out[0] = 0;
        return 0;
    }
    var len: usize = 0;
    var found = section == null;
    const text = stripUtf8Bom(content);
    var pos: usize = 0;
    while (nextIniLine(text, &pos)) |line| {
        if (line.text.len == 0 or line.text[0] == ';') continue;
        const name = if (line.section()) |name| blk: {
            const wanted = section orelse break :blk name;
            if (found) break;
            found = text_utils.eqlIgnoreCaseName(name, wanted);
            continue;
        } else if (section == null or !found)
            continue
        else if (what == .lines)
            line.text
        else
            std.mem.trimEnd(u8, line.text[0 .. std.mem.findScalar(u8, line.text, '=') orelse continue], " \t");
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
        try std.testing.expectEqual(case[1].len - 1, listIni(u8, content, case[0], .names, &out));
        try std.testing.expectEqualStrings(case[1], out[0..case[1].len]);
        // It fits exactly, and one unit less cuts the last name.
        try std.testing.expectEqual(case[1].len - 1, listIni(u8, content, case[0], .names, out[0..case[1].len]));
        try std.testing.expectEqual(case[1].len - 3, listIni(u8, content, case[0], .names, out[0 .. case[1].len - 1]));
        try std.testing.expectEqualStrings("\x00\x00", out[case[1].len - 3 .. case[1].len - 1]);
    }
    try std.testing.expectEqual(null, listIni(u8, content, "Three", .names, &out));
    // The lines of a section come without its comments.
    try std.testing.expectEqual(10, listIni(u8, content, "One", .lines, &out));
    try std.testing.expectEqualStrings("b = 1\x00a=3\x00\x00", out[0..11]);
}

/// Copies CP1252 bytes into narrow or wide units, one per byte.
fn copyUnits(comptime Unit: type, out: []Unit, bytes: []const u8) void {
    for (out, bytes) |*unit, b| unit.* = if (Unit == u8) b else @intCast(ansi.byteToCodepoint(b));
}

/// Retrieves a string from the specified section in an initialization file. A
/// null key lists the section's keys, a null section the sections.
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileStringA(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    return profileString(u8, ansiArg(lpAppName), ansiArg(lpKeyName), trace.c_span(lpDefault), lpReturnedString, nSize, ansiArg(lpFileName));
}

/// Indexed counterpart of `listIni` operating under `ini_buf_mutex`: enumerates
/// section names directly from `ini_sections` or jumps straight to the first
/// matching section body.
fn listIniIndexedLocked(comptime Unit: type, content: []const u8, section: ?[]const u8, what: IniListKind, out: []Unit) ?usize {
    if (!ini_sections_complete) return listIni(Unit, content, section, what, out);
    if (out.len < 2) {
        out[0] = 0;
        return 0;
    }
    const text = stripUtf8Bom(content);
    var len: usize = 0;
    if (section == null) {
        for (0..ini_section_count) |idx| {
            const sec = sectionEntryPtr(idx);
            const name = text[sec.name_start..][0..sec.name_len];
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
        out[len] = 0;
        if (len == 0) out[1] = 0;
        return len;
    }

    const wanted = section.?;
    const query_hash = asciiFoldHash(wanted);
    const matched = for (0..ini_section_count) |idx| {
        const sec = sectionEntryPtr(idx);
        if (query_hash != null and sec.ascii_hash != null and query_hash.? != sec.ascii_hash.?) continue;
        if (text_utils.eqlIgnoreCaseName(text[sec.name_start..][0..sec.name_len], wanted)) break sec;
    } else return null;

    const body = text[matched.body_start..matched.body_end];
    var pos: usize = 0;
    while (nextIniLine(body, &pos)) |line| {
        if (line.text.len == 0 or line.text[0] == ';') continue;
        const item = if (what == .lines)
            line.text
        else
            std.mem.trimEnd(u8, line.text[0 .. std.mem.findScalar(u8, line.text, '=') orelse continue], " \t");
        const n = @min(item.len, out.len - 1 - len);
        copyUnits(Unit, out[len..][0..n], item[0..n]);
        len += n + 1;
        if (len >= out.len) {
            out[out.len - 2] = 0;
            out[out.len - 1] = 0;
            return out.len - 2;
        }
        out[len - 1] = 0;
    }
    out[len] = 0;
    if (len == 0) out[1] = 0;
    return len;
}

fn profileString(comptime Unit: type, section: ?[]const u8, key: ?[]const u8, default: []const Unit, lpReturnedString: usize, nSize: u32, file: ?[]const u8) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetPrivateProfileString{s}('{s}', '{s}', file='{s}')\n", .{ if (Unit == u8) "A" else "W", section orelse "(null)", key orelse "(null)", file orelse "(null)" });
    if (lpReturnedString == 0 or nSize == 0) return 0;
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpReturnedString)))[0..nSize];
    if (section == null or key == null) {
        ini_buf_mutex.lock();
        defer ini_buf_mutex.unlock();
        const content = readIniForLookupLocked(file) orelse return copyDefault(Unit, default, out);
        return @intCast(listIniIndexedLocked(Unit, content, section, .names, out) orelse return copyDefault(Unit, default, out));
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
    return profileInt("GetPrivateProfileIntA", ansiArg(lpAppName), ansiArg(lpKeyName), nDefault, ansiArg(lpFileName));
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
/// arrive as wide strings, so they are narrowed first. The A form would read
/// each wide string as narrow bytes (`"Setup"` becomes `"S"` at the first NUL)
/// and always return the default.
pub fn GetPrivateProfileIntW(lpAppName: usize, lpKeyName: usize, nDefault: i32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    return profileInt("GetPrivateProfileIntW", wideArg(lpAppName, &app_buf), wideArg(lpKeyName, &key_buf), nDefault, wideArg(lpFileName, &fname_buf));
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
    return profileSection(u8, ansiArg(lpAppName), lpReturnedString, nSize, ansiArg(lpFileName));
}

/// Wide twin of `GetPrivateProfileSectionA`. `nSize` and the return value
/// count wide units.
pub fn GetPrivateProfileSectionW(lpAppName: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var fname_buf: [1024]u8 = undefined;
    return profileSection(u16, wideArg(lpAppName, &app_buf), lpReturnedString, nSize, wideArg(lpFileName, &fname_buf));
}

fn profileSection(comptime Unit: type, section_name: ?[]const u8, lpReturnedString: usize, nSize: u32, file: ?[]const u8) u32 {
    if (lpReturnedString == 0 or nSize < 2) return 0;
    const out = @as([*]Unit, @ptrFromInt(trace.addr(lpReturnedString)))[0..nSize];
    @memset(out[0..2], 0); // Double-null terminator for an empty result

    const section = section_name orelse return 0;
    if (trace.enable_tracing) trace.print("KERNEL32: GetPrivateProfileSection{s}('{s}', buf=0x{X}, size={d}, file='{s}')\n", .{ if (Unit == u8) "A" else "W", section, lpReturnedString, nSize, file orelse win_ini });

    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();
    return @intCast(listIniIndexedLocked(Unit, readIniForLookupLocked(file) orelse return 0, section, .lines, out) orelse return 0);
}

/// Rewrites `content` with the whole `[section]` (header and its key
/// lines) removed, in memory. The WritePrivateProfileString null-key
/// deletion: same case-insensitive section scan as `lookupIniValue`,
/// dropping lines from the section header up to (not including) the next
/// section header. Absent section is a no-op.
/// Returns bytes used or null when `out_buf` cannot hold the result.
pub fn deleteIniSection(content_in: []const u8, section_name: []const u8, out_buf: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    var in_section = false;
    var w: usize = 0;
    var pos: usize = 0;
    while (nextIniLine(content, &pos)) |line| {
        if (line.section() != null) in_section = line.isHeaderOf(section_name);
        if (in_section) continue;
        if (line.raw.len > out_buf.len - w) return null;
        @memcpy(out_buf[w..][0..line.raw.len], line.raw);
        w += line.raw.len;
    }
    return w;
}

/// Rewrites `content` with `key=value` stored under `[section]`, in memory.
/// Idempotent: a second call with the same section, key and value rewrites the
/// one existing line in place. A null `value` deletes the key line (Win32
/// deletion), and deleting an absent key or section is a no-op. Existing key
/// casing, line endings, comments, and unrelated lines are preserved; only the
/// matched line's value is replaced. A new key goes at the end of its section
/// (before the next `[` header or at EOF); a new section goes at EOF. Lines are
/// matched case-insensitively, first match wins, as `lookupIniValue` reads
/// them. Caller owns `out` slice (written into `out_buf`); returns bytes
/// used or null when `out_buf` cannot hold the result.
pub fn upsertIniValue(content_in: []const u8, section_name: []const u8, key_name: []const u8, value: ?[]const u8, out_buf: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    var in_section = false;
    var pos: usize = 0;
    while (nextIniLine(content, &pos)) |line| {
        if (line.section() != null) {
            // Key absent from the section: it goes just before this header.
            if (in_section) return appendIniKey(content, line.start, key_name, value, out_buf);
            in_section = line.isHeaderOf(section_name);
        } else if (in_section and line.valueOf(key_name) != null) {
            const before = content[0..line.start];
            const new_value = value orelse return printIni(out_buf, "{s}{s}", .{ before, content[pos..] });
            // Keep the original line's key spelling and its terminator bytes.
            const key = line.raw[0 .. std.mem.findScalar(u8, line.raw, '=').? + 1];
            const terminator = line.raw[std.mem.trimEnd(u8, line.raw, "\r\n").len..];
            return printIni(out_buf, "{s}{s}{s}{s}{s}", .{ before, key, new_value, terminator, content[pos..] });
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
    var rest = content.len;
    var pos: usize = 0;
    while (nextIniLine(content, &pos)) |line| {
        if (line.section() == null) continue;
        if (body != null) {
            rest = line.start;
            break;
        }
        if (line.isHeaderOf(section_name)) body = pos;
    }
    const before = content[0 .. body orelse content.len];
    var len = (if (body != null)
        printIni(out_buf, "{s}{s}", .{ before, missingNewline(before) })
    else
        printIni(out_buf, "{s}{s}[{s}]\n", .{ before, missingNewline(before), section_name })) orelse return null;
    var iter = std.mem.tokenizeScalar(u8, lines, 0);
    while (iter.next()) |line| len += printIni(out_buf[len..], "{s}\n", .{line}) orelse return null;
    return len + (printIni(out_buf[len..], "{s}", .{content[rest..]}) orelse return null);
}

/// Rewrites the INI file at `file_path_raw` with `bytes` (creating it when
/// absent); the caller holds `ini_buf_mutex`. Atomically: writes to a
/// sibling temp file, closes it checked, then renames over the destination.
/// O_TRUNC on the destination would destroy the old contents before any byte
/// lands, so a failed write/close would leave a torn or empty file. The temp
/// lives beside the destination (same directory, same filesystem) so the rename
/// is atomic; a failed write removes only the temp and leaves the destination
/// byte-identical.
fn rewriteIniFileLocked(label: []const u8, file_path_raw: []const u8, bytes: []const u8) bool {
    invalidateIniCacheLocked();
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
fn editIniFile(label: []const u8, section_name: ?[]const u8, edit: IniEdit, path: []const u8) i32 {
    const section = section_name orelse "";
    if (path.len == 0 or section.len == 0) return fail(ERROR_INVALID_PARAMETER);
    // The read, the edit and the rewrite are one step: of two guest threads
    // writing different keys, the second would drop the first one's.
    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();

    const stored = readIniFileLocked(path) catch |err| {
        log.err("KERNEL32: {s}: cannot read '{s}': {}", .{ label, path, err });
        return fail(ERROR_READ_FAULT);
    };
    const content = stored orelse "";
    const growth = switch (edit) {
        .value => |v| v.key.len + if (v.value) |value| value.len else 0,
        // A line's NUL becomes a newline.
        .section => |lines| if (lines) |text| text.len + 1 else 0,
    };
    // Besides those, an edit adds a header, separators and a newline.
    const out = std.heap.page_allocator.alloc(u8, content.len + section.len + growth + 16) catch return fail(ERROR_NOT_ENOUGH_MEMORY);
    defer std.heap.page_allocator.free(out);
    // The edits strip a leading BOM from their view; carry its bytes across the
    // rewrite so a write never drops it.
    const bom_len = content.len - stripUtf8Bom(content).len;
    @memcpy(out[0..bom_len], content[0..bom_len]);
    const body = out[bom_len..];
    const body_len = switch (edit) {
        .value => |v| upsertIniValue(content, section, v.key, v.value, body),
        .section => |lines| if (lines) |text| replaceIniSection(content, section, text, body) else deleteIniSection(content, section, body),
    } orelse return 0;
    const text = out[0 .. bom_len + body_len];
    if (stored != null and std.mem.eql(u8, text, content)) return 1;
    return if (rewriteIniFileLocked(label, path, text)) 1 else fail(ERROR_WRITE_FAULT);
}

/// Copies a string into the specified section of an initialization file. A null
/// string deletes the key, a null key the section.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileStringA(lpAppName: usize, lpKeyName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    return writeProfileString(ansiArg(lpAppName), ansiArg(lpKeyName), ansiArg(lpString), ansiArg(lpFileName));
}

/// Unicode twin of `WritePrivateProfileStringA`.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileStringW(lpAppName: usize, lpKeyName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    const value: ?[]u8 = if (lpString == 0) null else narrowCopy(trace.c_span_w(lpString)) orelse return fail(ERROR_NOT_ENOUGH_MEMORY);
    defer if (value) |text| std.heap.page_allocator.free(text);
    return writeProfileString(wideArg(lpAppName, &app_buf), wideArg(lpKeyName, &key_buf), value, wideArg(lpFileName, &fname_buf));
}

fn writeProfileString(section: ?[]const u8, key: ?[]const u8, value: ?[]const u8, file: ?[]const u8) i32 {
    const path = file orelse win_ini;
    const edit: IniEdit = if (key) |k| .{ .value = .{ .key = k, .value = value } } else .{ .section = null };
    const rc = editIniFile("WritePrivateProfileString", section, edit, path);
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileString('{s}', '{s}', file='{s}') -> {d}\n", .{ section orelse "(null)", key orelse "<section>", path, rc });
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
    var lines: ?[]const u8 = null;
    if (lpString != 0) {
        const list: [*]const u8 = @ptrFromInt(trace.addr(lpString));
        lines = list[0..stringListLen(u8, list)];
    }
    return writeProfileSection(ansiArg(lpAppName), lines, ansiArg(lpFileName));
}

/// Wide twin of `WritePrivateProfileSectionA`.
/// Implementation status: Partially implemented (edits the host file)
pub fn stub_WritePrivateProfileSectionW(lpAppName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    var app_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    var lines: ?[]u8 = null;
    if (lpString != 0) {
        const list: [*]const u16 = @ptrFromInt(trace.addr(lpString));
        lines = narrowCopy(list[0..stringListLen(u16, list)]) orelse return fail(ERROR_NOT_ENOUGH_MEMORY);
    }
    defer if (lines) |text| std.heap.page_allocator.free(text);
    return writeProfileSection(wideArg(lpAppName, &app_buf), lines, wideArg(lpFileName, &fname_buf));
}

fn writeProfileSection(section: ?[]const u8, lines: ?[]const u8, file: ?[]const u8) i32 {
    const path = file orelse win_ini;
    const rc = editIniFile("WritePrivateProfileSection", section, .{ .section = lines }, path);
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileSection('{s}', file='{s}') -> {d}\n", .{ section orelse "(null)", path, rc });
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

/// Retrieves a string from the specified section in an initialization file (Unicode version).
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileStringW(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    return profileString(u16, wideArg(lpAppName, &app_buf), wideArg(lpKeyName, &key_buf), trace.c_span_w(lpDefault), lpReturnedString, nSize, wideArg(lpFileName, &fname_buf));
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
    try std.testing.expectEqual(6, listIni(u8, with_bom, "Setup", .lines, &out));
    try std.testing.expectEqualStrings("Old=1", std.mem.span(@as([*:0]u8, @ptrCast(&out))));
    // Upsert finds the section instead of appending a duplicate one.
    var buf: [256]u8 = undefined;
    const n = upsertIniValue(with_bom, "Setup", "Old", "2", &buf).?;
    try std.testing.expectEqualStrings("[Setup]\nOld=2\n", buf[0..n]);
}

test "WritePrivateProfileStringA: rerun stores same value once" {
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
    const got = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("[Setup]\nOld=2\n", got);
}

test "WritePrivateProfileSectionA: rerun stores each key once" {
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
    const got = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("[Other]\nx=y\n[Setup]\na=1\nb=2\n", got);

    // Re-running with a changed value replaces in place, still once.
    const updated = "a=9\x00b=2\x00\x00";
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), @intFromPtr(updated.ptr), @intFromPtr(fname.ptr)));
    const got2 = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(got2);
    try std.testing.expectEqualStrings("[Other]\nx=y\n[Setup]\na=9\nb=2\n", got2);

    // An empty section buffer creates the header once; a null buffer
    // deletes the section, and deleting again changes nothing.
    const empty = "\x00";
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Fresh".ptr), @intFromPtr(empty.ptr), @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Fresh".ptr), @intFromPtr(empty.ptr), @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), 0, @intFromPtr(fname.ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_WritePrivateProfileSectionA(@intFromPtr("Setup".ptr), 0, @intFromPtr(fname.ptr)));
    const got3 = try tmp.dir.readFileAlloc(io, "zine.ini", std.testing.allocator, .limited(64 * 1024));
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

// The functions without a file name use WIN.INI.

/// Retrieves a string from the specified section in the Win.ini file.
/// Implementation status: Partially implemented (reads the host file)
pub fn GetProfileStringA(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    return GetPrivateProfileStringA(lpAppName, lpKeyName, lpDefault, lpReturnedString, nSize, 0);
}

/// Unicode twin of `GetProfileStringA`.
/// Implementation status: Partially implemented (reads the host file)
pub fn GetProfileStringW(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    return GetPrivateProfileStringW(lpAppName, lpKeyName, lpDefault, lpReturnedString, nSize, 0);
}

/// Retrieves an integer from a key in the specified section of the Win.ini file.
/// Implementation status: Partially implemented (reads the host file)
pub fn GetProfileIntA(lpAppName: usize, lpKeyName: usize, nDefault: i32) callconv(w32cc.WINAPI) u32 {
    return GetPrivateProfileIntA(lpAppName, lpKeyName, nDefault, 0);
}

/// Unicode twin of `GetProfileIntA`.
/// Implementation status: Partially implemented (reads the host file)
pub fn GetProfileIntW(lpAppName: usize, lpKeyName: usize, nDefault: i32) callconv(w32cc.WINAPI) u32 {
    return GetPrivateProfileIntW(lpAppName, lpKeyName, nDefault, 0);
}

/// Copies a string into the specified section of the Win.ini file.
/// Implementation status: Partially implemented (edits the host file)
pub fn WriteProfileStringW(lpAppName: usize, lpKeyName: usize, lpString: usize) callconv(w32cc.WINAPI) i32 {
    return stub_WritePrivateProfileStringW(lpAppName, lpKeyName, lpString, 0);
}

test "GetPrivateProfileSectionW returns the wide twin of the ANSI section" {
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

test "the profile functions without a file name use WIN.INI" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    const lit = std.unicode.utf8ToUtf16LeStringLiteral;
    const app = @intFromPtr(lit("windows"));
    const key = @intFromPtr(lit("device"));
    // Without the file the answer is the caller's default.
    try std.testing.expectEqual(7, GetProfileIntW(app, key, 7));
    try std.testing.expectEqual(7, GetProfileIntA(@intFromPtr("windows"), @intFromPtr("device"), 7));
    var out: [8]u16 = undefined;
    try std.testing.expectEqual(1, GetProfileStringW(app, key, @intFromPtr(lit("d")), @intFromPtr(&out), out.len));
    // And without its directory a write fails.
    @import("error.zig").SetLastError(0);
    try std.testing.expectEqual(0, WriteProfileStringW(app, key, @intFromPtr(lit("42"))));
    try std.testing.expectEqual(ERROR_WRITE_FAULT, @import("error.zig").GetLastError());
}

test "INI cache invalidates on guest writes, external writes, and under virtual clock" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = runtime.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "cache.ini", .data = "[S1]\nk=v1\n[S2]\nk=v2\n" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    var path_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/cache.ini", .{dir_buf[0..dir_len]}, 0);

    // Enable virtual clock to verify cache keys on raw host stat, not masked guestStat.
    var vclock: runtime.VirtualClock = .{ .now_ns = 1_000_000_000, .step_ns = 1_000 };
    runtime.installVirtualClock(&vclock);
    defer runtime.useHostClock();

    var out: [32]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 2), GetPrivateProfileStringA(@intFromPtr("S1"), @intFromPtr("k"), 0, @intFromPtr(&out), out.len, @intFromPtr(path.ptr)));
    try std.testing.expectEqualStrings("v1", out[0..2]);
    // Second read hits cache and returns the second section via section index.
    try std.testing.expectEqual(@as(u32, 2), GetPrivateProfileStringA(@intFromPtr("S2"), @intFromPtr("k"), 0, @intFromPtr(&out), out.len, @intFromPtr(path.ptr)));
    try std.testing.expectEqualStrings("v2", out[0..2]);

    // Guest write via host_io bumps fsWriteGen and invalidates even with same file size.
    {
        const fd = host_io.open(path, host_io.O_WRONLY | host_io.O_TRUNC, 0);
        try std.testing.expect(fd >= 0);
        const f = host_io.fileFromFd(fd);
        defer host_io.closeFile(f);
        try host_io.writeAllToFile(f, "[S1]\nk=v9\n[S2]\nk=v8\n");
    }
    try std.testing.expectEqual(@as(u32, 2), GetPrivateProfileStringA(@intFromPtr("S1"), @intFromPtr("k"), 0, @intFromPtr(&out), out.len, @intFromPtr(path.ptr)));
    try std.testing.expectEqualStrings("v9", out[0..2]);

    // External host rewrite (different size) invalidates via raw host stat.
    try tmp.dir.writeFile(io, .{ .sub_path = "cache.ini", .data = "[S1]\nk=updated\n" });
    try std.testing.expectEqual(@as(u32, 7), GetPrivateProfileStringA(@intFromPtr("S1"), @intFromPtr("k"), 0, @intFromPtr(&out), out.len, @intFromPtr(path.ptr)));
    try std.testing.expectEqualStrings("updated", out[0..7]);
}

test "indexed INI lookup and listing match linear scan across >64 sections, duplicates, and Unicode" {
    var ini: std.ArrayList(u8) = .empty;
    defer ini.deinit(std.testing.allocator);
    try ini.appendSlice(std.testing.allocator, "\xEF\xBB\xBF[Dup]\na=1\n");
    for (0..70) |i| {
        var line_buf: [64]u8 = undefined;
        const line = try std.mem.print(&line_buf, "[Sec{d}]\nk=val{d}\n", .{ i, i });
        try ini.appendSlice(std.testing.allocator, line);
    }
    try ini.appendSlice(std.testing.allocator, "[Dup]\nb=2\n[Caf\xC3\xA9]\nbrew=espresso\n");

    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();
    defer invalidateIniCacheLocked();
    buildIniSectionIndexLocked(ini.items);
    try std.testing.expect(ini_sections_complete);
    try std.testing.expectEqual(@as(usize, 73), ini_section_count);

    // Duplicate section lookup finds keys in both first and second occurrence.
    try std.testing.expectEqualStrings(lookupIniValue(ini.items, "dup", "a").?, lookupIniValueIndexedLocked(ini.items, "dup", "a").?);
    try std.testing.expectEqualStrings(lookupIniValue(ini.items, "dup", "b").?, lookupIniValueIndexedLocked(ini.items, "dup", "b").?);
    // Overflow section (> 64) matches linear scan.
    try std.testing.expectEqualStrings(lookupIniValue(ini.items, "sec69", "k").?, lookupIniValueIndexedLocked(ini.items, "sec69", "k").?);
    // Non-ASCII NFD query matches NFC section header.
    try std.testing.expectEqualStrings("espresso", lookupIniValueIndexedLocked(ini.items, "cafe\u{0301}", "brew").?);

    // Section listing matches linear scan identically for both null section and named section.
    var lin_buf: [1024]u8 = undefined;
    var idx_buf: [1024]u8 = undefined;
    const lin_all = listIni(u8, ini.items, null, .names, &lin_buf).?;
    const idx_all = listIniIndexedLocked(u8, ini.items, null, .names, &idx_buf).?;
    try std.testing.expectEqual(lin_all, idx_all);
    try std.testing.expectEqualSlices(u8, lin_buf[0 .. lin_all + 1], idx_buf[0 .. idx_all + 1]);

    const lin_dup = listIni(u8, ini.items, "Dup", .lines, &lin_buf).?;
    const idx_dup = listIniIndexedLocked(u8, ini.items, "Dup", .lines, &idx_buf).?;
    try std.testing.expectEqual(lin_dup, idx_dup);
    try std.testing.expectEqualSlices(u8, lin_buf[0 .. lin_dup + 1], idx_buf[0 .. idx_dup + 1]);
}
