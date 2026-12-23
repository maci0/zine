//! SHLWAPI.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const stub_common = @import("shared.zig");

/// Registers SHLWAPI.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "SHLWAPI.dll";
    const s1 = comptime stub_common.stub_args(1);
    const s2 = comptime stub_common.stub_args(2);
    const s3 = comptime stub_common.stub_args(3);
    const s4 = comptime stub_common.stub_args(4);
    const s5 = comptime stub_common.stub_args(5);

    // Path functions
    try environment.addBuiltinExportComptime(m, "PathAppendW", s2);
    try environment.addBuiltinExportComptime(m, "PathCanonicalizeW", s2);
    try environment.addBuiltinExportComptime(m, "PathCommonPrefixW", s3);
    try environment.addBuiltinExportComptime(m, "PathCompactPathExW", s4);
    try environment.addBuiltinExportComptime(m, "PathFileExistsW", s1);
    try environment.addBuiltinExportComptime(m, "PathFindExtensionW", stub_PathFindExtensionW);
    try environment.addBuiltinExportComptime(m, "PathFindFileNameW", stub_PathFindFileNameW);
    try environment.addBuiltinExportComptime(m, "PathGetDriveNumberW", stub_PathGetDriveNumberW);
    try environment.addBuiltinExportComptime(m, "PathIsDirectoryW", s1);
    try environment.addBuiltinExportComptime(m, "PathIsPrefixW", s2);
    try environment.addBuiltinExportComptime(m, "PathIsRelativeW", stub_PathIsRelativeW);
    try environment.addBuiltinExportComptime(m, "PathIsRootW", s1);
    try environment.addBuiltinExportComptime(m, "PathIsUNCW", s1);
    try environment.addBuiltinExportComptime(m, "PathMatchSpecW", s2);
    try environment.addBuiltinExportComptime(m, "PathQuoteSpacesW", s1);
    try environment.addBuiltinExportComptime(m, "PathRelativePathToW", s5);
    try environment.addBuiltinExportComptime(m, "PathRemoveFileSpecW", stub_PathRemoveFileSpecW);
    try environment.addBuiltinExportComptime(m, "PathRenameExtensionW", s2);
    try environment.addBuiltinExportComptime(m, "PathStripToRootW", s1);
    try environment.addBuiltinExportComptime(m, "PathUnExpandEnvStringsW", s3);
    try environment.addBuiltinExportComptime(m, "PathUnquoteSpacesW", s1);

    // String functions
    try environment.addBuiltinExportComptime(m, "SHAutoComplete", s2);
    try environment.addBuiltinExportComptime(m, "StrCatBuffA", s3);
    try environment.addBuiltinExportComptime(m, "StrCatBuffW", s3);
    try environment.addBuiltinExportComptime(m, "StrCatW", s2);
    try environment.addBuiltinExportComptime(m, "StrChrA", s2);
    try environment.addBuiltinExportComptime(m, "StrChrIA", s2);
    try environment.addBuiltinExportComptime(m, "StrChrIW", s2);
    try environment.addBuiltinExportComptime(m, "StrChrW", s2);
    try environment.addBuiltinExportComptime(m, "StrCmpIW", s2);
    try environment.addBuiltinExportComptime(m, "StrCmpNA", s3);
    try environment.addBuiltinExportComptime(m, "StrCmpNIA", s3);
    try environment.addBuiltinExportComptime(m, "StrCmpNIW", s3);
    try environment.addBuiltinExportComptime(m, "StrCmpW", s2);
    try environment.addBuiltinExportComptime(m, "StrCpyNW", s3);
    try environment.addBuiltinExportComptime(m, "StrCpyW", s2);
    try environment.addBuiltinExportComptime(m, "StrDupA", StrDupA);
    try environment.addBuiltinExportComptime(m, "StrDupW", StrDupW);
    try environment.addBuiltinExportComptime(m, "StrFormatByteSizeW", s4); // LONGLONG by value takes two slots
    try environment.addBuiltinExportComptime(m, "StrNCatW", s3);
    try environment.addBuiltinExportComptime(m, "StrRChrW", s3);
    try environment.addBuiltinExportComptime(m, "StrRetToBufW", s4);
    try environment.addBuiltinExportComptime(m, "StrStrA", s2);
    try environment.addBuiltinExportComptime(m, "StrStrIA", s2);
    try environment.addBuiltinExportComptime(m, "StrStrIW", s2);
    try environment.addBuiltinExportComptime(m, "StrStrW", s2);
    try environment.addBuiltinExportComptime(m, "StrTrimA", s2);
    try environment.addBuiltinExportComptime(m, "StrTrimW", s2);
    try environment.addBuiltinExportComptime(m, "UrlEscapeW", s4);
    try environment.addBuiltinExportComptime(m, "UrlUnescapeW", s4);
}

const w32cc = @import("../calling_convention.zig");

const separators = [_]u16{ '\\', '/' };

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
    return if (pszSrch == 0) null else duplicate(u8, trace.c_span(pszSrch));
}

/// Implementation status: Fully implemented
pub fn StrDupW(pszSrch: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    return if (pszSrch == 0) null else duplicate(u16, trace.c_span_w(pszSrch));
}

/// The guest wide string at `ptr`; null reads as empty.
fn wideSpan(ptr: usize) []u16 {
    if (ptr == 0) return &.{};
    const s = @as([*]u16, @ptrFromInt(trace.addr(ptr)));
    var len: usize = 0;
    while (len < 32768 and s[len] != 0) len += 1;
    return s[0..len];
}

/// Index just past the last separator, where the file name starts.
fn fileNameStart(path: []const u16) usize {
    return if (std.mem.findLastAny(u16, path, &separators)) |sep| sep + 1 else 0;
}

/// Removes the trailing filename: "C:\foo\bar.exe" becomes "C:\foo".
/// Returns TRUE when something was removed.
pub fn stub_PathRemoveFileSpecW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    const path = wideSpan(pszPath);
    const sep = std.mem.findLastAny(u16, path, &separators) orelse return 0;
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

pub fn stub_PathFindFileNameW(pszPath: usize) callconv(w32cc.WINAPI) usize {
    return pszPath + fileNameStart(wideSpan(pszPath)) * 2; // * 2 for u16 offset
}

/// Pointer to the extension start, including the '.', or to the terminator.
pub fn stub_PathFindExtensionW(pszPath: usize) callconv(w32cc.WINAPI) usize {
    const path = wideSpan(pszPath);
    const name_start = fileNameStart(path);
    const dot = std.mem.findScalarLast(u16, path[name_start..], '.') orelse return pszPath + path.len * 2;
    return pszPath + (name_start + dot) * 2;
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

pub fn stub_PathIsRelativeW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    if (pszPath == 0) return 1; // null = relative
    const path = @as([*]const u16, @ptrFromInt(trace.addr(pszPath)));
    // Check for "X:\" pattern
    if (path[0] != 0 and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return 0;
    // Check for "\\" UNC
    if (path[0] == '\\' and path[1] == '\\') return 0;
    return 1;
}

test "StrDup returns a copy the caller frees" {
    var original = "copy".*;
    const copy = StrDupA(@intFromPtr(&original)).?;
    defer _ = @import("kernel32/mem.zig").LocalFree(copy);
    original[0] = 'X';
    try std.testing.expectEqualStrings("copy", std.mem.span(@as([*:0]const u8, @ptrCast(copy))));
    try std.testing.expect(StrDupW(0) == null);
}
