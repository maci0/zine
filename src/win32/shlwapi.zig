//! SHLWAPI.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const unicase = @import("../unicase.zig");
const locale = @import("kernel32/locale.zig");
const GetFileAttributesW = @import("kernel32/file.zig").GetFileAttributesW;
const stub_args = @import("shared.zig").stub_args;
const failing = @import("shared.zig").failing;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "PathAppendW", &PathAppendW },
    .{ "PathCanonicalizeW", &PathCanonicalizeW },
    .{ "PathCommonPrefixW", stub_args(3) },
    .{ "PathCompactPathExW", stub_args(4) },
    .{ "PathFileExistsW", &PathFileExistsW },
    .{ "PathFindExtensionA", &Str(u8).FindExtension },
    .{ "PathFindExtensionW", &stub_PathFindExtensionW },
    .{ "PathFindFileNameA", &Str(u8).FindFileName },
    .{ "PathFindFileNameW", &stub_PathFindFileNameW },
    .{ "PathGetDriveNumberW", &stub_PathGetDriveNumberW },
    .{ "PathIsDirectoryW", &PathIsDirectoryW },
    .{ "PathIsPrefixW", stub_args(2) },
    .{ "PathIsRelativeW", &stub_PathIsRelativeW },
    .{ "PathIsRootW", &PathIsRootW },
    .{ "PathIsUNCA", &Str(u8).IsUnc },
    .{ "PathIsUNCW", &PathIsUNCW },
    .{ "PathMatchSpecW", stub_args(2) },
    .{ "PathQuoteSpacesW", &PathQuoteSpacesW },
    .{ "PathRelativePathToW", stub_args(5) },
    .{ "PathRemoveExtensionA", &Str(u8).RemoveExtension },
    .{ "PathRemoveExtensionW", &Str(u16).RemoveExtension },
    .{ "PathRemoveFileSpecW", &stub_PathRemoveFileSpecW },
    .{ "PathRenameExtensionW", &PathRenameExtensionW },
    .{ "PathStripToRootA", &Str(u8).StripToRoot },
    .{ "PathStripToRootW", &PathStripToRootW },
    .{ "PathUnExpandEnvStringsW", stub_args(3) },
    .{ "PathUnquoteSpacesW", &PathUnquoteSpacesW },
    .{ "SHAutoComplete", stub_args(2) },
    .{ "StrCatBuffA", &Str(u8).CatBuff },
    .{ "StrCatBuffW", &Str(u16).CatBuff },
    .{ "StrCatW", &locale.lstrcatW },
    .{ "StrChrA", &Str(u8).Chr },
    .{ "StrChrIA", &Str(u8).ChrI },
    .{ "StrChrIW", &Str(u16).ChrI },
    .{ "StrChrW", &Str(u16).Chr },
    .{ "StrCmpIW", &locale.lstrcmpiW },
    .{ "StrCmpNA", &Str(u8).CmpN },
    .{ "StrCmpNIA", &Str(u8).CmpNI },
    .{ "StrCmpNIW", &Str(u16).CmpNI },
    .{ "StrCmpW", &locale.lstrcmpW },
    .{ "StrCpyNW", &locale.lstrcpynW },
    .{ "StrCpyW", &locale.lstrcpyW },
    .{ "StrDupA", &StrDupA },
    .{ "StrDupW", &StrDupW },
    .{ "StrFormatByteSizeW", &StrFormatByteSizeW },
    .{ "StrNCatW", &StrNCatW },
    .{ "StrRChrW", &StrRChrW },
    .{ "StrRetToBufW", failing(4, 0x80004001) }, // E_NOTIMPL
    .{ "StrStrA", &Str(u8).StrStr },
    .{ "StrStrIA", &Str(u8).StrStrI },
    .{ "StrStrIW", &Str(u16).StrStrI },
    .{ "StrStrW", &Str(u16).StrStr },
    .{ "StrTrimA", &Str(u8).Trim },
    .{ "StrTrimW", &Str(u16).Trim },
    .{ "UrlEscapeW", failing(4, 0x80004001) }, // E_NOTIMPL
    .{ "UrlUnescapeW", failing(4, 0x80004001) }, // E_NOTIMPL
};

/// Registers SHLWAPI.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("SHLWAPI.dll", exports);
}

/// A LocalAlloc copy of the string, which the caller passes to LocalFree.
fn duplicate(comptime C: type, source: []const C) ?*anyopaque {
    // The standalone DLL shares a heap with whichever kernel32 is loaded.
    const LocalAlloc = if (@import("builtin").target.os.tag == .windows)
        @extern(*const fn (u32, usize) callconv(w32cc.WINAPI) ?*anyopaque, .{ .name = "LocalAlloc", .library_name = "kernel32" })
    else
        @import("kernel32/mem.zig").LocalAlloc;
    const memory = LocalAlloc(0, (source.len + 1) * @sizeOf(C)) orelse return null;
    const copy: [*]C = @ptrCast(@alignCast(memory));
    @memcpy(copy, source);
    copy[source.len] = 0;
    return memory;
}

/// Implementation status: Fully implemented
pub fn StrDupA(pszSrch: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    return if (pszSrch == 0) null else duplicate(u8, span(u8, pszSrch));
}

/// Implementation status: Fully implemented
pub fn StrDupW(pszSrch: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    return if (pszSrch == 0) null else duplicate(u16, span(u16, pszSrch));
}

/// The guest string at `ptr`; null reads as empty.
fn span(comptime C: type, ptr: usize) []C {
    return @constCast(if (C == u8) trace.c_span(ptr) else trace.c_span_w(ptr));
}

/// The string functions that exist for ANSI and for wide text. A pointer in
/// the result is a guest address; 0 means that nothing was found.
fn Str(comptime C: type) type {
    return struct {
        fn eql(a: C, b: C, ignore_case: bool) bool {
            const fold = if (C == u8) unicase.toUpperAnsiByte else unicase.toUpper;
            return a == b or ignore_case and fold(a) == fold(b);
        }

        fn find(start: usize, wanted: []const C, ignore_case: bool) usize {
            const text = span(C, start);
            if (wanted.len == 0 or wanted.len > text.len) return 0;
            for (0..text.len - wanted.len + 1) |at| {
                for (text[at..][0..wanted.len], wanted) |a, b| {
                    if (!eql(a, b, ignore_case)) break;
                } else return start + at * @sizeOf(C);
            }
            return 0;
        }

        fn compare(a: usize, b: usize, max: i32, flags: u32) i32 {
            const limit: usize = @intCast(@max(max, 0));
            const a_len: i32 = @intCast(@min(span(C, a).len, limit));
            const b_len: i32 = @intCast(@min(span(C, b).len, limit));
            const Compare = if (C == u8) locale.CompareStringA else locale.CompareStringW;
            return Compare(0, flags, a, a_len, b, b_len) - 2; // CSTR_EQUAL
        }

        fn Chr(start: usize, match: u16) callconv(w32cc.WINAPI) usize {
            return find(start, &.{@truncate(match)}, false);
        }

        fn ChrI(start: usize, match: u16) callconv(w32cc.WINAPI) usize {
            return find(start, &.{@truncate(match)}, true);
        }

        fn StrStr(first: usize, wanted: usize) callconv(w32cc.WINAPI) usize {
            return find(first, span(C, wanted), false);
        }

        fn StrStrI(first: usize, wanted: usize) callconv(w32cc.WINAPI) usize {
            return find(first, span(C, wanted), true);
        }

        fn CmpN(a: usize, b: usize, max: i32) callconv(w32cc.WINAPI) i32 {
            return compare(a, b, max, 0);
        }

        fn CmpNI(a: usize, b: usize, max: i32) callconv(w32cc.WINAPI) i32 {
            return compare(a, b, max, 1); // NORM_IGNORECASE
        }

        /// Appends as much of `source` as the buffer of `size` units takes.
        fn CatBuff(dest: usize, source: usize, size: i32) callconv(w32cc.WINAPI) usize {
            const len = span(C, dest).len;
            const copy = if (C == u8) locale.lstrcpynA else locale.lstrcpynW;
            _ = copy(dest + len * @sizeOf(C), source, size -| @as(i32, @intCast(len)));
            return dest;
        }

        /// Removes the units in `set` from both ends; TRUE when there were any.
        fn Trim(ptr: usize, set: usize) callconv(w32cc.WINAPI) i32 {
            const text = span(C, ptr);
            const kept = std.mem.trim(C, text, span(C, set));
            if (kept.len == text.len) return 0;
            @memmove(text[0..kept.len], kept);
            text[kept.len] = 0;
            return 1;
        }

        const separators = [_]C{ '\\', '/' };

        /// Index just past the last separator, where the file name starts.
        fn fileNameStart(path: []const C) usize {
            return if (std.mem.findLastAny(C, path, &separators)) |sep| sep + 1 else 0;
        }

        fn FindFileName(pszPath: usize) callconv(w32cc.WINAPI) usize {
            return pszPath + fileNameStart(span(C, pszPath)) * @sizeOf(C);
        }

        /// Pointer to the extension start, including the '.', or to the terminator.
        fn FindExtension(pszPath: usize) callconv(w32cc.WINAPI) usize {
            const path = span(C, pszPath);
            const name_start = fileNameStart(path);
            const dot = std.mem.findScalarLast(C, path[name_start..], '.') orelse return pszPath + path.len * @sizeOf(C);
            return pszPath + (name_start + dot) * @sizeOf(C);
        }

        fn RemoveExtension(pszPath: usize) callconv(w32cc.WINAPI) void {
            const path = span(C, pszPath);
            const start = fileNameStart(path);
            const dot = std.mem.findScalarLast(C, path[start..], '.') orelse return;
            path[start + dot] = 0;
        }

        fn IsUnc(pszPath: usize) callconv(w32cc.WINAPI) i32 {
            return @intFromBool(std.mem.startsWith(C, span(C, pszPath), &.{ '\\', '\\' }));
        }

        /// Units of the root a path starts with: "\\server\share", "C:\", "C:" or "\".
        fn rootLen(path: []const C) usize {
            if (std.mem.startsWith(C, path, &.{ '\\', '\\' })) {
                const server = std.mem.findScalarPos(C, path, 2, '\\') orelse return path.len;
                return std.mem.findScalarPos(C, path, server + 1, '\\') orelse path.len;
            }
            if (path.len >= 2 and path[1] == ':') return if (path.len > 2 and path[2] == '\\') 3 else 2;
            return @intFromBool(path.len > 0 and path[0] == '\\');
        }

        fn StripToRoot(pszPath: usize) callconv(w32cc.WINAPI) i32 {
            const path = span(C, pszPath);
            const root = rootLen(path);
            if (root < path.len) path[root] = 0;
            return @intFromBool(root > 0);
        }
    };
}

pub const stub_PathFindFileNameW = Str(u16).FindFileName;
pub const stub_PathFindExtensionW = Str(u16).FindExtension;
pub const PathIsUNCW = Str(u16).IsUnc;
pub const PathStripToRootW = Str(u16).StripToRoot;

/// Appends up to `max` units of `source`, the terminator included.
pub fn StrNCatW(dest: usize, source: usize, max: i32) callconv(w32cc.WINAPI) usize {
    _ = locale.lstrcpynW(dest + span(u16, dest).len * 2, source, max);
    return dest;
}

/// The last `match` before `end`, or in the whole string when `end` is null.
pub fn StrRChrW(start: usize, end: usize, match: u16) callconv(w32cc.WINAPI) usize {
    const text = span(u16, start);
    const len = if (end == 0) text.len else @min(text.len, (end -| start) / 2);
    return start + 2 * (std.mem.findScalarLast(u16, text[0..len], match) orelse return 0);
}

pub fn PathFileExistsW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(GetFileAttributesW(pszPath) != 0xFFFFFFFF); // INVALID_FILE_ATTRIBUTES
}

/// FILE_ATTRIBUTE_DIRECTORY for a directory, which is TRUE to the caller.
pub fn PathIsDirectoryW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const attributes = GetFileAttributesW(pszPath);
    return if (attributes == 0xFFFFFFFF) 0 else @intCast(attributes & 0x10);
}

/// Removes the trailing filename: "C:\foo\bar.exe" becomes "C:\foo".
/// Returns TRUE when something was removed.
pub fn stub_PathRemoveFileSpecW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const path = span(u16, pszPath);
    const sep = std.mem.findLastAny(u16, path, &Str(u16).separators) orelse return 0;
    // Keep the trailing backslash of a root (e.g., "C:\")
    const end = if (sep == 2 and path[1] == ':') sep + 1 else sep;
    if (end < path.len) path[end] = 0;
    if (trace.enable_tracing) {
        var buf: [512]u8 = undefined;
        const show_len = @min(end, 511);
        for (path[0..show_len], buf[0..show_len]) |unit, *b| b.* = @intCast(unit & 0xFF);
        trace.print("SHLWAPI: PathRemoveFileSpecW -> '{s}'\n", .{buf[0..show_len]});
    }
    return 1; // TRUE
}

/// Drive number (0=A, 1=B, 2=C, ...) or -1.
pub fn stub_PathGetDriveNumberW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    if (pszPath == 0) return -1;
    const path = @as([*]const u16, @ptrFromInt(trace.addr(pszPath)));
    if (path[1] == ':') {
        const c = path[0];
        if (c >= 'A' and c <= 'Z') return @intCast(c - 'A');
        if (c >= 'a' and c <= 'z') return @intCast(c - 'a');
    }
    return -1;
}

/// A path is relative unless it starts with a separator or a drive.
pub fn stub_PathIsRelativeW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const path = span(u16, pszPath);
    return @intFromBool(path.len == 0 or path[0] != '\\' and (path.len == 1 or path[1] != ':'));
}

/// Units a path buffer of these functions has, with the terminator.
const max_path = 260;

/// Writes a path into the guest's buffer of max_path units.
fn putPath(buffer: usize, path: []const u16) void {
    const out: [*]align(1) u16 = @ptrFromInt(trace.addr(buffer));
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
}

pub fn PathIsRootW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const path = span(u16, pszPath);
    return @intFromBool(path.len > 0 and path[path.len - 1] != ':' and Str(u16).rootLen(path) == path.len);
}

/// The path without "." and ".." names, or null when it is too long.
fn canonicalize(buffer: *[max_path]u16, path: []const u16) ?[]const u16 {
    if (path.len >= max_path) return null;
    const root = Str(u16).rootLen(path);
    @memcpy(buffer[0..root], path[0..root]);
    var len = root;
    var names = std.mem.splitScalar(u16, path[root..], '\\');
    while (names.next()) |name| {
        if (std.mem.eql(u16, name, &.{'.'})) continue;
        if (std.mem.eql(u16, name, &.{ '.', '.' })) {
            len = @max(root, std.mem.findScalarLast(u16, buffer[0..len], '\\') orelse 0);
            continue;
        }
        if (len > 0 and buffer[len - 1] != '\\' and buffer[len - 1] != ':') {
            buffer[len] = '\\';
            len += 1;
        }
        @memcpy(buffer[len..][0..name.len], name);
        len += name.len;
    }
    if (len == 0) {
        buffer[0] = '\\';
        len = 1;
    }
    return buffer[0..len];
}

pub fn PathCanonicalizeW(pszBuf: usize, pszPath: usize) callconv(w32cc.WINAPI) i32 {
    var buffer: [max_path]u16 = undefined;
    putPath(pszBuf, canonicalize(&buffer, span(u16, pszPath)) orelse return 0);
    return 1;
}

pub fn PathAppendW(pszPath: usize, pszMore: usize) callconv(w32cc.WINAPI) i32 {
    const more = span(u16, pszMore);
    var joined: [max_path * 2]u16 = undefined;
    var buffer: [max_path]u16 = undefined;
    var len: usize = 0;
    if (PathIsUNCW(pszMore) == 0) {
        const path = span(u16, pszPath);
        if (path.len >= max_path) return 0;
        @memcpy(joined[0..path.len], path);
        joined[path.len] = '\\';
        len = path.len + @intFromBool(path.len > 0);
    }
    const name = if (len > 0) std.mem.trimStart(u16, more, &.{'\\'}) else more;
    if (name.len >= max_path) return 0;
    @memcpy(joined[len..][0..name.len], name);
    putPath(pszPath, canonicalize(&buffer, joined[0 .. len + name.len]) orelse return 0);
    return 1;
}

/// Quotes a path that has a space in it, if the quotes fit.
pub fn PathQuoteSpacesW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const path = span(u16, pszPath);
    if (path.len + 3 > max_path or std.mem.findScalar(u16, path, ' ') == null) return 0;
    var buffer: [max_path]u16 = undefined;
    buffer[0] = '"';
    @memcpy(buffer[1..][0..path.len], path);
    buffer[path.len + 1] = '"';
    putPath(pszPath, buffer[0 .. path.len + 2]);
    return 1;
}

pub fn PathUnquoteSpacesW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const path = span(u16, pszPath);
    if (path.len < 2 or path[0] != '"' or path[path.len - 1] != '"') return 0;
    @memmove(path[0 .. path.len - 2], path[1 .. path.len - 1]);
    path[path.len - 2] = 0;
    return 1;
}

pub fn PathRenameExtensionW(pszPath: usize, pszExt: usize) callconv(w32cc.WINAPI) i32 {
    const extension = span(u16, pszExt);
    const kept = (stub_PathFindExtensionW(pszPath) - pszPath) / 2;
    if (kept + extension.len >= max_path) return 0;
    putPath(pszPath + kept * 2, extension);
    return 1;
}

/// A size as the shell shows it: "532 bytes", "1.30 KB", "23.4 MB", "976 GB".
pub fn StrFormatByteSizeW(qdw: i64, pszBuf: usize, cchBuf: u32) callconv(w32cc.WINAPI) usize {
    const size: u64 = @bitCast(qdw);
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeByteSize(&writer, size) catch return 0;
    const text = writer.buffered();
    if (cchBuf == 0) return pszBuf;
    const len = @min(text.len, cchBuf - 1);
    const out: [*]align(1) u16 = @ptrFromInt(trace.addr(pszBuf));
    for (out[0..len], text[0..len]) |*unit, char| unit.* = char;
    out[len] = 0;
    return pszBuf;
}

fn writeByteSize(writer: *std.Io.Writer, size: u64) std.Io.Writer.Error!void {
    if (size < 1024) return writer.print("{d} bytes", .{size});
    const step = (std.math.log2_int(u64, size) / 10);
    const hundredths: u64 = @intCast(@as(u128, size) * 100 >> (step * 10));
    const whole = hundredths / 100;
    const unit = "KMGTPE"[step - 1];
    if (whole >= 100) return writer.print("{d} {c}B", .{ whole, unit });
    if (whole >= 10) return writer.print("{d}.{d} {c}B", .{ whole, hundredths / 10 % 10, unit });
    return writer.print("{d}.{d:0>2} {c}B", .{ whole, hundredths % 100, unit });
}

test "paths are joined, resolved, quoted and cut to their root" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var path: [max_path]u16 = undefined;
    const at = @intFromPtr(&path);
    const expect = struct {
        fn expect(want: []const u16, address: usize) !void {
            try std.testing.expectEqualSlices(u16, want, span(u16, address));
        }
    }.expect;
    inline for (.{
        .{ "C:\\dir", "a.txt", "C:\\dir\\a.txt" },
        .{ "C:\\dir\\", "\\a.txt", "C:\\dir\\a.txt" },
        .{ "C:\\dir\\sub", "..\\.\\a", "C:\\dir\\a" },
        .{ "C:\\", "..\\..\\a", "C:\\a" },
        .{ "C:\\dir", "\\\\srv\\share\\x\\..\\y", "\\\\srv\\share\\y" },
        .{ "", "a", "a" },
    }) |case| {
        putPath(at, wide(case[0]));
        try std.testing.expectEqual(1, PathAppendW(at, @intFromPtr(wide(case[1]))));
        try expect(wide(case[2]), at);
    }
    const long: [max_path - 1:0]u16 = @splat('n');
    try std.testing.expectEqual(0, PathAppendW(at, @intFromPtr(&long)));
    try std.testing.expectEqual(1, PathCanonicalizeW(at, @intFromPtr(wide(".."))));
    try expect(wide("\\"), at);

    inline for (.{ .{ "C:\\", 1, 1 }, .{ "C:", 0, 1 }, .{ "\\", 1, 1 }, .{ "\\\\srv\\share", 1, 1 }, .{ "C:\\a", 0, 1 }, .{ "a", 0, 0 }, .{ "", 0, 0 } }) |case| {
        putPath(at, wide(case[0]));
        try std.testing.expectEqual(case[1], PathIsRootW(at));
        try std.testing.expectEqual(case[2], PathStripToRootW(at));
    }
    putPath(at, wide("C:\\a b"));
    try std.testing.expectEqual(1, PathQuoteSpacesW(at));
    try expect(wide("\"C:\\a b\""), at);
    try std.testing.expectEqual(1, PathUnquoteSpacesW(at));
    try std.testing.expectEqual(0, PathUnquoteSpacesW(at));
    try std.testing.expectEqual(1, PathRenameExtensionW(at, @intFromPtr(wide(".ini"))));
    try expect(wide("C:\\a b.ini"), at);
}

test "StrFormatByteSizeW keeps three digits" {
    var text: [32]u16 = undefined;
    inline for (.{ .{ 0, "0 bytes" }, .{ 1023, "1023 bytes" }, .{ 1024, "1.00 KB" }, .{ 1340, "1.30 KB" }, .{ 98304, "96.0 KB" }, .{ 1_000_000, "976 KB" }, .{ 1 << 62, "4.00 EB" } }) |case| {
        _ = StrFormatByteSizeW(case[0], @intFromPtr(&text), text.len);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(case[1]), span(u16, @intFromPtr(&text)));
    }
    _ = StrFormatByteSizeW(0, @intFromPtr(&text), 3);
    try std.testing.expectEqualSlices(u16, &.{ '0', ' ' }, span(u16, @intFromPtr(&text)));
}

test "StrDup returns a copy the caller frees" {
    var original = "copy".*;
    const copy = StrDupA(@intFromPtr(&original)).?;
    defer _ = @import("kernel32/mem.zig").LocalFree(copy);
    original[0] = 'X';
    try std.testing.expectEqualStrings("copy", std.mem.span(@as([*:0]const u8, @ptrCast(copy))));
    try std.testing.expect(StrDupW(0) == null);
}

fn expectAt(comptime C: type, text: []const C, at: ?usize, found: usize) !void {
    try std.testing.expectEqual(if (at) |index| @intFromPtr(text.ptr) + index * @sizeOf(C) else 0, found);
}

test "shlwapi finds text in both widths" {
    inline for (.{ u8, u16 }) |C| {
        const text = [_:0]C{ 'a', 'B', 'c', 'b', 'C', 0xE9 };
        const wanted = [_:0]C{ 'b', 'C' };
        const start = @intFromPtr(&text);
        try expectAt(C, &text, 3, Str(C).Chr(start, 'b'));
        try expectAt(C, &text, 1, Str(C).ChrI(start, 'b'));
        try expectAt(C, &text, 5, Str(C).ChrI(start, 0xC9));
        try expectAt(C, &text, null, Str(C).ChrI(start, 'x'));
        try expectAt(C, &text, 3, Str(C).StrStr(start, @intFromPtr(&wanted)));
        try expectAt(C, &text, 1, Str(C).StrStrI(start, @intFromPtr(&wanted)));
        try expectAt(C, &text, null, Str(C).StrStr(start, start + @sizeOf(C) * text.len));
        try std.testing.expectEqual(0, Str(C).CmpNI(start + @sizeOf(C), @intFromPtr(&wanted), 2));
        try std.testing.expectEqual(-1, Str(C).CmpN(start + @sizeOf(C), @intFromPtr(&wanted), 2));
        try std.testing.expectEqual(1, Str(C).CmpNI(start + @sizeOf(C), @intFromPtr(&wanted), 3));
    }
    const text = std.unicode.utf8ToUtf16LeStringLiteral("a\\b\\c");
    try expectAt(u16, text, 3, StrRChrW(@intFromPtr(text), 0, '\\'));
    try expectAt(u16, text, 1, StrRChrW(@intFromPtr(text), @intFromPtr(text) + 6, '\\'));
}

test "shlwapi appends within its limits and trims" {
    inline for (.{ u8, u16 }) |C| {
        var text: [16]C = @splat(0);
        text[0..4].* = .{ ' ', 'a', 'b', ' ' };
        const blank = [_:0]C{' '};
        try std.testing.expectEqual(1, Str(C).Trim(@intFromPtr(&text), @intFromPtr(&blank)));
        try std.testing.expectEqual(0, Str(C).Trim(@intFromPtr(&text), @intFromPtr(&blank)));
        const more = [_:0]C{ 'c', 'd', 'e' };
        try std.testing.expectEqual(@intFromPtr(&text), Str(C).CatBuff(@intFromPtr(&text), @intFromPtr(&more), 5));
        try std.testing.expectEqualSlices(C, &.{ 'a', 'b', 'c', 'd', 0 }, text[0..5]);
    }
    var text = [_]u16{ 'a', 0, 'x', 'x', 'x' };
    _ = StrNCatW(@intFromPtr(&text), @intFromPtr(&[_:0]u16{ 'b', 'c', 'd' }), 3);
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c', 0, 'x' }, &text);
}

test "shlwapi takes narrow paths apart" {
    var path = "C:\\a.b\\name.txt".*;
    const at = @intFromPtr(&path);
    try std.testing.expectEqual(at + 7, Str(u8).FindFileName(at));
    try std.testing.expectEqual(at + 11, Str(u8).FindExtension(at));
    Str(u8).RemoveExtension(at);
    try std.testing.expectEqualStrings("C:\\a.b\\name", trace.c_span(at));
    // The dot of a folder is not one of the file's.
    Str(u8).RemoveExtension(at);
    try std.testing.expectEqualStrings("C:\\a.b\\name", trace.c_span(at));
    try std.testing.expectEqual(1, Str(u8).StripToRoot(at));
    try std.testing.expectEqualStrings("C:\\", trace.c_span(at));
    try std.testing.expectEqual(0, Str(u8).IsUnc(at));
    try std.testing.expectEqual(1, Str(u8).IsUnc(@intFromPtr("\\\\server\\share")));
}

test "PathIsRelativeW, PathIsUNCW, PathFileExistsW and PathIsDirectoryW" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    inline for (.{ .{ "", 1, 0 }, .{ "a", 1, 0 }, .{ "a\\b", 1, 0 }, .{ "\\a", 0, 0 }, .{ "C:a", 0, 0 }, .{ "C:\\a", 0, 0 }, .{ "\\\\s\\a", 0, 1 } }) |case| {
        try std.testing.expectEqual(case[1], stub_PathIsRelativeW(@intFromPtr(wide(case[0]))));
        try std.testing.expectEqual(case[2], PathIsUNCW(@intFromPtr(wide(case[0]))));
    }
    try std.testing.expectEqual(0, stub_PathIsRelativeW(@intFromPtr(wide("\\a"))));
    try std.testing.expectEqual(1, PathFileExistsW(@intFromPtr(wide("build.zig"))));
    try std.testing.expectEqual(0, PathIsDirectoryW(@intFromPtr(wide("build.zig"))));
    try std.testing.expectEqual(0x10, PathIsDirectoryW(@intFromPtr(wide("src"))));
    try std.testing.expectEqual(0, PathFileExistsW(@intFromPtr(wide("no such file"))));
}
