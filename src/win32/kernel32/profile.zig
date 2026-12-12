const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const w32cc = @import("../../calling_convention.zig");
const text_utils = @import("../../text_utils.zig");

/// Serializes the shared INI read buffer below: guest threads calling
/// GetPrivateProfile* concurrently must not overwrite each other's file
/// contents between the read and the value copy. Held only for the
/// read+lookup+copy, which is bounded by the buffer size. The same mutex
/// also serializes the whole read-modify-write in
/// `writePrivateProfileValue` (see there) — one mutex for the INI file
/// surface keeps lock order trivial (it is never held while taking any
/// other lock except on the read path's own buffer).
var ini_buf_mutex = runtime.Mutex{};
/// Cap on INI/profile files read whole into scratch. Checked against the
/// file length before the read so a larger file is refused whole instead of
/// silently truncated: a truncated view would miss keys past the cap, and
/// `WritePrivateProfileString` rewriting from it would delete the tail.
pub const max_ini_file_bytes: usize = 16384;
const tmp_path_max: usize = 1024;
var ini_content_buf: [max_ini_file_bytes]u8 = undefined;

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

/// Reads the INI file, looks up section/key, and copies the value into
/// `out` (truncated to `out.len`). Returns the copied prefix of `out`, or
/// null when the key is absent. The value is copied out before returning
/// because two guest threads reading profiles concurrently must not share
/// the file buffer: the previous shared static let one thread's read
/// overwrite the slice another thread was still copying from.
fn readIniValueInto(lpFileName: usize, lpAppName: usize, lpKeyName: usize, out: []u8) ?[]const u8 {
    if (lpFileName == 0 or lpAppName == 0 or lpKeyName == 0) return null;

    const file_path_raw = trace.c_span(lpFileName);
    const section_name = trace.c_span(lpAppName);
    const key_name = trace.c_span(lpKeyName);

    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();

    // Use host_io for path conversion + case-insensitive resolution
    const host_io = @import("../host_io.zig");
    const fd = host_io.open(file_path_raw, 0, 0); // O_RDONLY
    if (fd < 0) return null;
    const file = @import("../host_io.zig").fileFromFd(@intCast(fd));
    defer file.close(runtime.io());

    // A read fault is not an absent key: the caller substitutes lpDefault on
    // null, so reporting null here would run the guest on default settings
    // with nothing saying the file could not be read.
    const bytes_read = file.readPositionalAll(runtime.io(), &ini_content_buf, 0) catch |err| {
        log.err("KERNEL32: GetPrivateProfileString: cannot read '{s}': {}", .{ file_path_raw, err });
        return null;
    };
    const content = ini_content_buf[0..bytes_read];
    const value = lookupIniValue(content, section_name, key_name) orelse return null;
    const n = @min(value.len, out.len);
    @memcpy(out[0..n], value[0..n]);
    return out[0..n];
}

/// Retrieves a string from the specified section in an initialization file.
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileStringA(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) {
        const app = if (lpAppName != 0) trace.c_span(lpAppName) else "(null)";
        const key = if (lpKeyName != 0) trace.c_span(lpKeyName) else "(null)";
        const fname = if (lpFileName != 0) trace.c_span(lpFileName) else "(null)";
        trace.print("KERNEL32: GetPrivateProfileStringA('{s}', '{s}', file='{s}')\n", .{ app, key, fname });
    }
    if (lpReturnedString == 0 or nSize == 0) return 0;
    const buf = @as([*]u8, @ptrFromInt(lpReturnedString));

    if (readIniValueInto(lpFileName, lpAppName, lpKeyName, buf[0 .. @as(usize, nSize) - 1])) |value| {
        buf[value.len] = 0;
        if (trace.enable_tracing) trace.print("  -> {d} bytes\n", .{value.len});
        return @intCast(value.len);
    }

    if (lpDefault != 0) {
        const def = trace.c_span(lpDefault);
        const copy_len = @min(def.len, @as(usize, nSize) - 1);
        @memcpy(buf[0..copy_len], def[0..copy_len]);
        buf[copy_len] = 0;
        return @intCast(copy_len);
    }
    buf[0] = 0;
    return 0;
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
    var magnitude: u64 = 0;
    var digits = false;
    var saturated = false;
    while (i < value.len and value[i] >= '0' and value[i] <= '9') {
        digits = true;
        if (!saturated) {
            const scaled = std.math.mul(u64, magnitude, 10) catch {
                saturated = true;
                magnitude = std.math.maxInt(u64);
                i += 1;
                continue;
            };
            const next = std.math.add(u64, scaled, value[i] - '0') catch {
                saturated = true;
                magnitude = std.math.maxInt(u64);
                i += 1;
                continue;
            };
            magnitude = next;
        }
        i += 1;
    }
    if (!digits) return nDefault;
    const limit: u64 = if (negative) 2147483648 else std.math.maxInt(i32);
    if (saturated or magnitude > limit) {
        return if (negative) std.math.minInt(i32) else std.math.maxInt(i32);
    }
    if (negative) {
        if (magnitude == 2147483648) return std.math.minInt(i32);
        return -@as(i32, @intCast(magnitude));
    }
    return @intCast(magnitude);
}

/// Retrieves an integer associated with a key in the specified section of an initialization file.
/// Implementation status: Partially implemented (supports basic key-value parsing from INI files)
pub fn GetPrivateProfileIntA(lpAppName: usize, lpKeyName: usize, nDefault: i32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) {
        const app = if (lpAppName != 0) trace.c_span(lpAppName) else "(null)";
        const key = if (lpKeyName != 0) trace.c_span(lpKeyName) else "(null)";
        trace.print("KERNEL32: GetPrivateProfileIntA('{s}', '{s}', default={d})\n", .{ app, key, nDefault });
    }
    var value_buf: [2048]u8 = undefined;
    if (readIniValueInto(lpFileName, lpAppName, lpKeyName, &value_buf)) |value| {
        const result = parseIniInt(value, nDefault);
        if (trace.enable_tracing) trace.print("  -> {d}\n", .{result});
        return @bitCast(result);
    }
    return @bitCast(nDefault);
}

/// Unicode twin of `GetPrivateProfileIntA`: the section, key and file name
/// arrive as wide strings, so they are narrowed first. Registering the A
/// form directly read each wide string as narrow bytes (`"Setup"` becomes
/// `"S"` at the first NUL) and always returned the default.
pub fn GetPrivateProfileIntW(lpAppName: usize, lpKeyName: usize, nDefault: i32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    _ = wideToNarrow(lpAppName, &app_buf);
    _ = wideToNarrow(lpKeyName, &key_buf);
    _ = wideToNarrow(lpFileName, &fname_buf);
    if (trace.enable_tracing) {
        const app = if (lpAppName != 0) app_buf[0 .. std.mem.indexOfScalar(u8, &app_buf, 0) orelse app_buf.len] else "(null)";
        const key = if (lpKeyName != 0) key_buf[0 .. std.mem.indexOfScalar(u8, &key_buf, 0) orelse key_buf.len] else "(null)";
        trace.print("KERNEL32: GetPrivateProfileIntW('{s}', '{s}', default={d})\n", .{ app, key, nDefault });
    }
    var value_buf: [2048]u8 = undefined;
    if (readIniValueInto(@intFromPtr(&fname_buf), @intFromPtr(&app_buf), @intFromPtr(&key_buf), &value_buf)) |value| {
        const result = parseIniInt(value, nDefault);
        if (trace.enable_tracing) trace.print("  -> {d}\n", .{result});
        return @bitCast(result);
    }
    return @bitCast(nDefault);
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
    if (lpReturnedString == 0 or nSize < 2) return 0;

    const buf = @as([*]u8, @ptrFromInt(lpReturnedString));
    buf[0] = 0;
    buf[1] = 0; // Double-null terminator for empty result

    if (lpAppName == 0 or lpFileName == 0) return 0;

    const section_name = trace.c_span(lpAppName);
    const file_path_raw = trace.c_span(lpFileName);

    if (trace.enable_tracing) trace.print("KERNEL32: GetPrivateProfileSectionA('{s}', buf=0x{X}, size={d}, file='{s}')\n", .{ section_name, lpReturnedString, nSize, file_path_raw });

    const host_io = @import("../host_io.zig");
    const fd = host_io.open(file_path_raw, 0, 0);
    if (fd < 0) return 0;
    const file = host_io.fileFromFd(@intCast(fd));
    defer file.close(runtime.io());

    var content_buf: [max_ini_file_bytes]u8 = undefined;
    const bytes_read = file.readPositionalAll(runtime.io(), &content_buf, 0) catch |err| {
        log.err("GetPrivateProfileSectionA: reading '{s}' failed, the section is reported as empty: {t}", .{ file_path_raw, err });
        return 0;
    };
    const content = content_buf[0..bytes_read];

    // lookupIniSection returns used bytes including the final NUL; the
    // Win32 return here excludes it (the double NUL is content, not count).
    const out = @as([*]u8, buf)[0..nSize];
    const used = lookupIniSection(content, section_name, out) orelse return 0;

    if (trace.enable_tracing) trace.print("  -> {d} bytes\n", .{used - 1});
    return @intCast(used - 1);
}

/// Wide twin of `GetPrivateProfileSectionA`: the section and file names
/// narrow first, then the ANSI double-NUL section copy is widened into
/// the caller's wide buffer entry by entry — the same decode
/// `GetPrivateProfileStringW` applies to a single value, so a non-ASCII
/// key widens by code point, not by byte. `nSize` counts wide units here
/// and in the return value, as Win32 documents for the W form.
pub fn GetPrivateProfileSectionW(lpAppName: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (lpReturnedString == 0 or nSize < 2) return 0;
    const out = @as([*]u16, @ptrFromInt(lpReturnedString));
    out[0] = 0;
    out[1] = 0; // Double-null terminator for an empty result

    if (lpAppName == 0 or lpFileName == 0) return 0;

    var app_buf: [256]u8 = undefined;
    var fname_buf: [1024]u8 = undefined;
    const section_name = wideToNarrow(lpAppName, &app_buf);
    const fname_narrow = wideToNarrow(lpFileName, &fname_buf);

    if (trace.enable_tracing) trace.print("KERNEL32: GetPrivateProfileSectionW('{s}', size={d})\n", .{ section_name, nSize });

    // Read the INI file and stage the narrow section here, exactly as
    // `GetPrivateProfileSectionA` does, but over the narrowed slices:
    // re-entering the ANSI entry point with stack pointers would run its
    // `c_span` guest-pointer guard over host addresses. The loop below
    // then enforces the caller's wide room entry by entry.
    const host_io = @import("../host_io.zig");
    const fd = host_io.open(fname_narrow, 0, 0);
    if (fd < 0) return 0;
    const file = host_io.fileFromFd(@intCast(fd));
    defer file.close(runtime.io());
    var content_buf: [max_ini_file_bytes]u8 = undefined;
    const bytes_read = file.readPositionalAll(runtime.io(), &content_buf, 0) catch |err| {
        log.err("GetPrivateProfileSectionW: reading failed, the section is reported as empty: {t}", .{err});
        return 0;
    };
    const content = content_buf[0..bytes_read];
    var narrow_buf: [4096]u8 = undefined;
    const used = lookupIniSection(content, section_name, &narrow_buf) orelse return 0;
    const n = used - 1; // ANSI return excludes the final NUL (see the A form)
    if (n == 0) return 0;

    // The ANSI return excludes the final NUL but includes each entry's
    // terminator, so entries are narrow_buf[0..n] split on NUL and closed
    // by the empty string at n. Each entry widens into a scratch first:
    // `lookupIniSection` ends the walk at the first line that does not
    // fit (reserving the closing double NUL), and the same drop, not a
    // truncated entry, is the wide answer for a short buffer.
    var wide_scratch: [4096]u16 = undefined;
    var written: usize = 0;
    var pos: usize = 0;
    const total = @as(usize, n);
    while (pos < total) {
        const end = std.mem.indexOfScalar(u8, narrow_buf[pos..total], 0) orelse total - pos;
        const entry = narrow_buf[pos .. pos + end];
        pos += end + 1;
        if (entry.len == 0) break; // closing empty string
        const len = narrowToWide(entry, &wide_scratch);
        const room = @as(usize, nSize) - written;
        if (len + 2 > room) break; // no room for entry, its NUL, and the closing NUL
        @memcpy(out[written..][0..len], wide_scratch[0..len]);
        written += len;
        out[written] = 0;
        written += 1;
    }
    out[written] = 0;
    return @intCast(written);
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
    while (pos < content.len) {
        const line_end = std.mem.indexOfScalar(u8, content[pos..], '\n') orelse content.len - pos;
        const nl_end = pos + line_end + @as(usize, if (pos + line_end < content.len) 1 else 0);
        const raw = content[pos..nl_end];
        var line = std.mem.trimEnd(u8, raw, "\r\n");
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len > 0 and line[0] == '[') {
            in_section = false;
            if (std.mem.findScalar(u8, line, ']')) |end| {
                in_section = text_utils.eqlIgnoreCaseName(line[1..end], section_name);
            }
        }
        if (!in_section) {
            w = writeIniSlice(raw, out_buf, w) orelse return null;
        }
        pos = nl_end;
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
    var section_seen = false;
    var pos: usize = 0;
    while (pos < content.len) {
        const line_end = std.mem.indexOfScalar(u8, content[pos..], '\n') orelse content.len - pos;
        const nl_end = pos + line_end + @as(usize, if (pos + line_end < content.len) 1 else 0);
        const raw = content[pos..nl_end];
        var line = std.mem.trimEnd(u8, raw, "\r\n");
        line = std.mem.trimStart(u8, line, " \t");

        if (line.len > 0 and line[0] == '[') {
            if (in_section) {
                // Key absent from the section: it goes just before this
                // header, i.e. at `pos` in the original content.
                return appendIniKey(content, pos, key_name, value, out_buf);
            }
            if (std.mem.findScalar(u8, line, ']')) |end| {
                const sec = line[1..end];
                in_section = text_utils.eqlIgnoreCaseName(sec, section_name);
                if (in_section) section_seen = true;
            }
        } else if (in_section and line.len > 0) {
            if (std.mem.findScalar(u8, line, '=')) |eq| {
                const k = std.mem.trimEnd(u8, line[0..eq], " \t");
                if (text_utils.eqlIgnoreCaseName(k, key_name)) {
                    return replaceIniLine(content, pos, nl_end, raw, key_name, value, out_buf);
                }
            }
        }
        pos = nl_end;
    }
    if (in_section) return appendIniKey(content, content.len, key_name, value, out_buf);
    if (value == null) return writeIniBytes(content, out_buf); // absent section: delete is a no-op
    if (!section_seen) {
        // New section at EOF: "[section]\nkey=value\n".
        var w: usize = 0;
        w = writeIniSlice(content, out_buf, w) orelse return null;
        if (w > 0 and out_buf[w - 1] != '\n') w = writeIniSlice("\n", out_buf, w) orelse return null;
        w = writeIniSlice("[", out_buf, w) orelse return null;
        w = writeIniSlice(section_name, out_buf, w) orelse return null;
        w = writeIniSlice("]\n", out_buf, w) orelse return null;
        w = writeIniSlice(key_name, out_buf, w) orelse return null;
        w = writeIniSlice("=", out_buf, w) orelse return null;
        w = writeIniSlice(value.?, out_buf, w) orelse return null;
        w = writeIniSlice("\n", out_buf, w) orelse return null;
        return w;
    }
    return writeIniBytes(content, out_buf);
}

fn writeIniBytes(bytes: []const u8, out_buf: []u8) ?usize {
    if (bytes.len > out_buf.len) return null;
    @memcpy(out_buf[0..bytes.len], bytes);
    return bytes.len;
}

fn writeIniSlice(bytes: []const u8, out_buf: []u8, w: usize) ?usize {
    if (bytes.len > out_buf.len - w) return null;
    @memcpy(out_buf[w..][0..bytes.len], bytes);
    return w + bytes.len;
}

/// Replaces the matched key line at [start, nl_end) of `content`: same key
/// spelling and terminator, new value — or nothing when deleting.
fn replaceIniLine(content: []const u8, start: usize, nl_end: usize, raw: []const u8, key_name: []const u8, value: ?[]const u8, out_buf: []u8) ?usize {
    _ = key_name;
    var w: usize = 0;
    w = writeIniSlice(content[0..start], out_buf, w) orelse return null;
    if (value) |v| {
        // Keep the original line's key spelling and its terminator bytes.
        const eq = std.mem.findScalar(u8, raw, '=') orelse return null;
        w = writeIniSlice(raw[0 .. eq + 1], out_buf, w) orelse return null;
        w = writeIniSlice(v, out_buf, w) orelse return null;
        if (std.mem.endsWith(u8, raw, "\r\n")) {
            w = writeIniSlice("\r\n", out_buf, w) orelse return null;
        } else if (std.mem.endsWith(u8, raw, "\n")) {
            w = writeIniSlice("\n", out_buf, w) orelse return null;
        }
    }
    w = writeIniSlice(content[nl_end..], out_buf, w) orelse return null;
    return w;
}

/// Inserts `key=value\n` at `insert_at` (section end), or copies content
/// unchanged when deleting an absent key.
fn appendIniKey(content: []const u8, insert_at: usize, key_name: []const u8, value: ?[]const u8, out_buf: []u8) ?usize {
    if (value == null) return writeIniBytes(content, out_buf);
    var w: usize = 0;
    w = writeIniSlice(content[0..insert_at], out_buf, w) orelse return null;
    if (w > 0 and out_buf[w - 1] != '\n') w = writeIniSlice("\n", out_buf, w) orelse return null;
    w = writeIniSlice(key_name, out_buf, w) orelse return null;
    w = writeIniSlice("=", out_buf, w) orelse return null;
    w = writeIniSlice(value.?, out_buf, w) orelse return null;
    w = writeIniSlice("\n", out_buf, w) orelse return null;
    w = writeIniSlice(content[insert_at..], out_buf, w) orelse return null;
    return w;
}

/// Reads the whole INI file at `file_path_raw` into `content_buf`; the
/// caller holds `ini_buf_mutex`. Returns the byte count and whether the
/// file existed, or null when it could not be read whole (past the cap
/// included) -- rewriting from a partial view would delete the tail.
fn readIniContentLocked(label: []const u8, file_path_raw: []const u8, content_buf: []u8) ?struct { len: usize, exists: bool } {
    const host_io = @import("../host_io.zig");
    var content_len: usize = 0;
    var exists = false;
    const read_fd = host_io.open(file_path_raw, host_io.O_RDONLY, 0);
    if (read_fd >= 0) {
        exists = true;
        const file = host_io.fileFromFd(read_fd);
        defer file.close(runtime.io());
        content_len = file.readPositionalAll(runtime.io(), content_buf, 0) catch |err| {
            log.err("KERNEL32: {s}: cannot read '{s}': {}", .{ label, file_path_raw, err });
            return null;
        };
        if (content_len == content_buf.len) {
            // Buffer-full read may hide a longer file; checked before any
            // O_TRUNC rewrite open.
            const flen = file.length(runtime.io()) catch content_len;
            if (flen > max_ini_file_bytes) {
                log.err("KERNEL32: {s}: '{s}' is {d} bytes, past the {d}-byte cap; refusing rewrite", .{ label, file_path_raw, flen, max_ini_file_bytes });
                return null;
            }
        }
    }
    return .{ .len = content_len, .exists = exists };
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
    const host_io = @import("../host_io.zig");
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

/// Writes `section`/`key`/`value` (null value deletes the key) into the
/// INI file `lpFileName`, creating it when absent. Returns Win32 success
/// (1) or 0 with last error set. Re-running the same write converges on
/// the same bytes (`upsertIniValue`), and a write that finds the value
/// already stored leaves the file untouched.
fn writePrivateProfileValue(section: []const u8, key: ?[]const u8, value: ?[]const u8, lpFileName: usize) i32 {
    const file_path_raw = trace.c_span(lpFileName);
    if (file_path_raw.len == 0 or section.len == 0) return 0;
    // Serialize the whole read-modify-write: two guest threads writing
    // different keys to the same file previously each read the pre-write
    // bytes, upserted their own key, and O_TRUNC-rewrote — the second
    // rewrite silently dropped the first thread's key (lost update).
    // Holding `ini_buf_mutex` across the RMW makes the pair atomic;
    // cost is bounded by the 16 KiB cap. No lock is taken inside.
    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();

    var content_buf: [max_ini_file_bytes]u8 = undefined;
    const read = readIniContentLocked("WritePrivateProfileString", file_path_raw, &content_buf) orelse return 0;
    const content = content_buf[0..read.len];
    // upsertIniValue strips a leading BOM from its view; carry the BOM bytes
    // across the rewrite so a write never silently de-encodes the file.
    const bom_len = content.len - stripUtf8Bom(content).len;

    var out_buf: [max_ini_file_bytes]u8 = undefined;
    const body_len = blk: {
        if (key) |k| break :blk upsertIniValue(content, section, k, value, out_buf[bom_len..]) orelse return 0;
        break :blk deleteIniSection(content, section, out_buf[bom_len..]) orelse return 0;
    };
    const out_len = bom_len + body_len;
    if (bom_len > 0) @memcpy(out_buf[0..bom_len], content[0..bom_len]);
    if (read.exists and out_len == read.len and std.mem.eql(u8, out_buf[0..out_len], content)) {
        return 1; // Already stored: a retry changes nothing, file included.
    }
    return if (rewriteIniFileLocked("WritePrivateProfileString", file_path_raw, out_buf[0..out_len])) @as(i32, 1) else 0;
}

/// Copies a string into the specified section of an initialization file.
/// Implementation status: Partially implemented (upsert over the host file; a null key deletes the whole section)
pub fn stub_WritePrivateProfileStringA(lpAppName: usize, lpKeyName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    const section = trace.c_span(lpAppName);
    const value: ?[]const u8 = if (lpString == 0) null else trace.c_span(lpString);
    // Null key deletes the whole section (Win32); lpString is ignored then.
    const key: ?[]const u8 = if (lpKeyName == 0) null else trace.c_span(lpKeyName);
    const rc = writePrivateProfileValue(section, key, value, lpFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileStringA('{s}', '{s}', file='{s}') -> {d}\n", .{ section, key orelse "<section>", trace.c_span(lpFileName), rc });
    return rc;
}

/// Copies a string into the specified section of an initialization file (Unicode version).
/// Implementation status: Partially implemented (wraps the ANSI version)
pub fn stub_WritePrivateProfileStringW(lpAppName: usize, lpKeyName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    var sec_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var str_buf: [1024]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    const section = wideToNarrow(lpAppName, &sec_buf);
    const key: ?[]const u8 = if (lpKeyName == 0) null else wideToNarrow(lpKeyName, &key_buf);
    const value: ?[]const u8 = if (lpString == 0) null else wideToNarrow(lpString, &str_buf);
    _ = wideToNarrow(lpFileName, &fname_buf);
    const rc = writePrivateProfileValue(section, key, value, @intFromPtr(&fname_buf));
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileStringW('{s}', '{s}') -> {d}\n", .{ section, key orelse "<section>", rc });
    return rc;
}

/// One parsed `key=value` entry from a profile-section buffer.
const IniSectionEntry = struct { key: []const u8, value: []const u8 };

/// Upserts every `(key, value)` pair parsed from `section_data` (the
/// double-NUL `GetPrivateProfileSection` layout: NUL-terminated
/// `key=value` strings closed by an empty string) under `[section]`
/// in the INI file at `lpFileName`, key by key through
/// `upsertIniValue`. Naturally idempotent: (section, key) is the natural
/// key, so the same section buffer run twice converges on the same file
/// bytes — a guest retry of a setup/config write after an ambiguous
/// failure cannot stack duplicate lines or duplicate sections. The whole
/// read-modify-write runs under `ini_buf_mutex` and rewrites the file at
/// most once, only when the bytes change: an interrupted section write
/// retries from the last whole file, never a torn one. A null
/// `section_data` clears the section (Win32 deletion). Entries without
/// `=` are skipped, as the lookup walk skips them. Returns 1 on success.
fn writePrivateProfileSection(section: []const u8, section_data: ?[]const u8, lpFileName: usize) i32 {
    const file_path_raw = trace.c_span(lpFileName);
    if (file_path_raw.len == 0 or section.len == 0) return 0;
    // The guest buffer outlives nothing: copy each entry's key/value out
    // before the RMW, since `upsertIniValue` views are consulted per pair
    // while the file rewrites below cannot touch guest memory.
    var entries: [128]IniSectionEntry = undefined;
    var entry_count: usize = 0;
    if (section_data) |data| {
        var pos: usize = 0;
        while (pos < data.len and entry_count < entries.len) {
            const end = std.mem.indexOfScalar(u8, data[pos..], 0) orelse data.len - pos;
            const line = data[pos .. pos + end];
            pos += end + 1;
            if (line.len == 0) break; // closing empty string
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) continue;
            entries[entry_count] = .{ .key = key, .value = std.mem.trimStart(u8, line[eq + 1 ..], " \t") };
            entry_count += 1;
        }
    }

    ini_buf_mutex.lock();
    defer ini_buf_mutex.unlock();

    var content_buf: [max_ini_file_bytes]u8 = undefined;
    const read = readIniContentLocked("WritePrivateProfileSection", file_path_raw, &content_buf) orelse return 0;
    const content = content_buf[0..read.len];
    // upsertIniValue strips a leading BOM from its view and
    // deleteIniSection below does the same; carry the BOM bytes across
    // the rewrite so a write never silently de-encodes the file.
    const bom_len = content.len - stripUtf8Bom(content).len;

    var cur_buf: [max_ini_file_bytes]u8 = undefined;
    var next_buf: [max_ini_file_bytes]u8 = undefined;
    @memcpy(cur_buf[0..content.len], content);
    var cur_len: usize = content.len;

    if (section_data == null) {
        const body_len = deleteIniSection(cur_buf[0..cur_len], section, next_buf[bom_len..]) orelse return 0;
        const out_len = bom_len + body_len;
        if (bom_len > 0) @memcpy(next_buf[0..bom_len], cur_buf[0..bom_len]);
        if (read.exists and out_len == cur_len and std.mem.eql(u8, next_buf[0..out_len], cur_buf[0..cur_len])) {
            return 1; // Already absent: a retry changes nothing.
        }
        return if (rewriteIniFileLocked("WritePrivateProfileSection", file_path_raw, next_buf[0..out_len])) @as(i32, 1) else 0;
    }

    for (entries[0..entry_count]) |entry| {
        const step_bom = cur_buf[0..cur_len].len - stripUtf8Bom(cur_buf[0..cur_len]).len;
        const body_len = upsertIniValue(cur_buf[0..cur_len], section, entry.key, entry.value, next_buf[step_bom..]) orelse return 0;
        const out_len = step_bom + body_len;
        if (step_bom > 0) @memcpy(next_buf[0..step_bom], cur_buf[0..step_bom]);
        @memcpy(cur_buf[0..out_len], next_buf[0..out_len]);
        cur_len = out_len;
    }
    if (entry_count == 0) {
        // An empty (but non-null) section buffer still creates the
        // section header, once: Win32 writes an empty section, and a
        // retry finds the header already there and changes nothing.
        const step_bom = cur_buf[0..cur_len].len - stripUtf8Bom(cur_buf[0..cur_len]).len;
        const body_len = upsertIniSectionHeader(cur_buf[0..cur_len], section, next_buf[step_bom..]) orelse return 0;
        const out_len = step_bom + body_len;
        if (step_bom > 0) @memcpy(next_buf[0..step_bom], cur_buf[0..step_bom]);
        @memcpy(cur_buf[0..out_len], next_buf[0..out_len]);
        cur_len = out_len;
    }
    if (read.exists and cur_len == read.len and std.mem.eql(u8, cur_buf[0..cur_len], content)) {
        return 1; // Already stored: a retry changes nothing, file included.
    }
    return if (rewriteIniFileLocked("WritePrivateProfileSection", file_path_raw, cur_buf[0..cur_len])) @as(i32, 1) else 0;
}

/// Ensures a `[section]` header exists in `content`, appending it at EOF
/// when absent (an empty section write still lands the header, once).
fn upsertIniSectionHeader(content_in: []const u8, section_name: []const u8, out_buf: []u8) ?usize {
    const content = stripUtf8Bom(content_in);
    var pos: usize = 0;
    while (pos < content.len) {
        const line_end = std.mem.indexOfScalar(u8, content[pos..], '\n') orelse content.len - pos;
        const nl_end = pos + line_end + @as(usize, if (pos + line_end < content.len) 1 else 0);
        var line = std.mem.trimEnd(u8, content[pos..nl_end], "\r\n");
        line = std.mem.trimStart(u8, line, " \t");
        if (line.len > 0 and line[0] == '[') {
            if (std.mem.findScalar(u8, line, ']')) |end| {
                if (text_utils.eqlIgnoreCaseName(line[1..end], section_name)) {
                    return writeIniBytes(content, out_buf);
                }
            }
        }
        pos = nl_end;
    }
    var w: usize = 0;
    w = writeIniSlice(content, out_buf, w) orelse return null;
    if (w > 0 and out_buf[w - 1] != '\n') w = writeIniSlice("\n", out_buf, w) orelse return null;
    w = writeIniSlice("[", out_buf, w) orelse return null;
    w = writeIniSlice(section_name, out_buf, w) orelse return null;
    w = writeIniSlice("]\n", out_buf, w) orelse return null;
    return w;
}

/// Writes every key/value pair of `lpString` (double-NUL layout) into
/// section `lpAppName` of the INI file `lpFileName`; a null `lpString`
/// deletes the section. Implementation status: Partially implemented
/// (per-key upsert over the host file; bounded by the 16 KiB INI cap and
/// the 128-entry section cap)
pub fn stub_WritePrivateProfileSectionA(lpAppName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    const section = trace.c_span(lpAppName);
    const data: ?[]const u8 = if (lpString == 0) null else @as([*]const u8, @ptrFromInt(trace.addr(lpString)))[0..max_ini_file_bytes];
    const rc = writePrivateProfileSection(section, data, lpFileName);
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileSectionA('{s}', file='{s}') -> {d}\n", .{ section, trace.c_span(lpFileName), rc });
    return rc;
}

/// Wide twin of `WritePrivateProfileSectionA`: the section name and file
/// name narrow first, and each `key=value` string converts from UTF-16
/// units to narrow bytes before the shared upsert.
pub fn stub_WritePrivateProfileSectionW(lpAppName: usize, lpString: usize, lpFileName: usize) callconv(w32cc.WINAPI) i32 {
    if (lpAppName == 0 or lpFileName == 0) return 0;
    var sec_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    const section = wideToNarrow(lpAppName, &sec_buf);
    _ = wideToNarrow(lpFileName, &fname_buf);
    var data_buf: [max_ini_file_bytes]u8 = undefined;
    var data_len: usize = 0;
    if (lpString != 0) {
        // Walk the double-NUL wide layout: `c_span_w` stops at the first
        // NUL, so scan the wide buffer directly (bounded like `c_span_w`).
        const wide_ptr = @as([*]const u16, @ptrFromInt(trace.addr(lpString)));
        const wide_buf = wide_ptr[0..32768];
        var pos: usize = 0;
        while (pos < wide_buf.len and data_len < data_buf.len) {
            var end = pos;
            while (end < wide_buf.len and wide_buf[end] != 0) : (end += 1) {}
            const units = wide_buf[pos..end];
            const room = data_buf.len - data_len;
            if (room < 2) break;
            const narrowed = @import("../../ansi.zig").narrowWide(units, data_buf[data_len .. data_len + room]);
            data_len += narrowed.len;
            if (data_len < data_buf.len) {
                data_buf[data_len] = 0;
                data_len += 1;
                if (units.len == 0) break; // closing empty string
            }
            pos = end + 1;
        }
    }
    const data: ?[]const u8 = if (lpString == 0) null else data_buf[0..data_len];
    const rc = writePrivateProfileSection(section, data, @intFromPtr(&fname_buf));
    if (trace.enable_tracing) trace.print("KERNEL32: WritePrivateProfileSectionW('{s}') -> {d}\n", .{ section, rc });
    return rc;
}

fn wideToNarrow(wide_ptr: usize, buf: []u8) []const u8 {
    if (wide_ptr == 0) return "";
    const ansi = @import("../../ansi.zig");
    return ansi.narrowWide(trace.c_span_w(wide_ptr), buf);
}

/// Widen CP1252 narrow bytes into wide units (the reverse of `wideToNarrow`).
/// One byte per code unit turned a multi-byte CP1252 character (e.g. U+20AC
/// in three UTF-8 bytes) into three unrelated wide characters.
fn narrowToWide(narrow: []const u8, out: [*]u16) usize {
    const ansi = @import("../../ansi.zig");
    var utf8_buf: [4096]u8 = undefined;
    const n = @min(narrow.len, utf8_buf.len);
    const utf8 = ansi.toUtf8(narrow[0..n], &utf8_buf);
    // out capacity is the caller's nSize; encode into a bounded view via
    // a scratch wide buffer sized to the narrow input.
    var wide_buf: [4096]u16 = undefined;
    const written = text_utils.utf8ToWide(utf8, &wide_buf);
    for (0..written) |i| out[i] = wide_buf[i];
    return written;
}

/// Retrieves a string from the specified section in an initialization file (Unicode version).
/// Implementation status: Partially implemented (wraps the ANSI version)
pub fn GetPrivateProfileStringW(lpAppName: usize, lpKeyName: usize, lpDefault: usize, lpReturnedString: usize, nSize: u32, lpFileName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) {
        var app_buf: [256]u8 = undefined;
        var key_buf: [256]u8 = undefined;
        const app = wideToNarrow(lpAppName, &app_buf);
        const key = wideToNarrow(lpKeyName, &key_buf);
        trace.print("KERNEL32: GetPrivateProfileStringW('{s}', '{s}')\n", .{ app, key });
    }
    if (lpReturnedString == 0 or nSize == 0) return 0;

    const out = @as([*]u16, @ptrFromInt(lpReturnedString));

    var app_buf: [256]u8 = undefined;
    var key_buf: [256]u8 = undefined;
    var fname_buf: [512]u8 = undefined;
    _ = wideToNarrow(lpAppName, &app_buf);
    _ = wideToNarrow(lpKeyName, &key_buf);
    _ = wideToNarrow(lpFileName, &fname_buf);

    var narrow_result: [1024]u8 = undefined;
    const a_result = GetPrivateProfileStringA(
        @intFromPtr(&app_buf),
        @intFromPtr(&key_buf),
        0, // no default for A version, handle W default below
        @intFromPtr(&narrow_result),
        @min(nSize, 1024),
        @intFromPtr(&fname_buf),
    );

    if (a_result > 0) {
        const narrow_len = @min(@as(usize, a_result), narrow_result.len);
        // narrowToWide writes every converted unit without a capacity; cap
        // the input at the caller's wide slots so it cannot write past
        // `out`. ASCII/CP1252 is one wide unit per narrow byte, so the
        // cap still holds for multi-byte UTF-8 (fewer units out than in).
        const capped_narrow = @min(narrow_len, @as(usize, nSize) - 1);
        const len = narrowToWide(narrow_result[0..capped_narrow], out);
        const capped = @min(len, @as(usize, nSize) - 1);
        out[capped] = 0;
        return @intCast(capped);
    }

    if (lpDefault != 0) {
        const def = @as([*]const u16, @ptrFromInt(lpDefault));
        var i: usize = 0;
        while (i < nSize - 1 and def[i] != 0) : (i += 1) {
            out[i] = def[i];
        }
        out[i] = 0;
        return @intCast(i);
    }

    out[0] = 0;
    return 0;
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
    const buf = @as([*]u8, @ptrFromInt(lpReturnedString));
    if (lpDefault != 0) {
        const def = trace.c_span(lpDefault);
        const copy_len = @min(def.len, @as(usize, nSize) - 1);
        @memcpy(buf[0..copy_len], def[0..copy_len]);
        buf[copy_len] = 0;
        if (trace.enable_tracing) {
            const app = if (lpAppName != 0) trace.c_span(lpAppName) else "(null)";
            const key = if (lpKeyName != 0) trace.c_span(lpKeyName) else "(null)";
            trace.print("KERNEL32: GetProfileStringA('{s}', '{s}') -> default\n", .{ app, key });
        }
        return @intCast(copy_len);
    }
    buf[0] = 0;
    return 0;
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
