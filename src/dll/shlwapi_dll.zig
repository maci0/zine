//! SHLWAPI.dll export definitions
//! Stubs written directly since the original file mixes registration code with implementations.

const w32cc = @import("win32").calling_convention;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(&stub_PathRemoveFileSpecW, .{ .name = "PathRemoveFileSpecW" });
    @export(&stub_PathFindFileNameW, .{ .name = "PathFindFileNameW" });
    @export(&stub_PathFindExtensionW, .{ .name = "PathFindExtensionW" });
    @export(&stub_PathGetDriveNumberW, .{ .name = "PathGetDriveNumberW" });
    @export(&stub_PathIsRelativeW, .{ .name = "PathIsRelativeW" });
    @export(&stub_identity, .{ .name = "StrDupA" });
    @export(&stub_identity, .{ .name = "StrDupW" });
    @export(stub_args(1), .{ .name = "PathFileExistsW" });
    @export(stub_args(1), .{ .name = "PathIsRootW" });
    @export(stub_args(1), .{ .name = "PathIsUNCW" });
    @export(stub_args(1), .{ .name = "PathIsDirectoryW" });
    @export(stub_args(1), .{ .name = "PathQuoteSpacesW" });
    @export(stub_args(1), .{ .name = "PathStripToRootW" });
    @export(stub_args(1), .{ .name = "PathUnquoteSpacesW" });
    @export(stub_args(2), .{ .name = "PathAppendW" });
    @export(stub_args(2), .{ .name = "PathCanonicalizeW" });
    @export(stub_args(2), .{ .name = "PathMatchSpecW" });
    @export(stub_args(2), .{ .name = "PathRenameExtensionW" });
    @export(stub_args(2), .{ .name = "SHAutoComplete" });
    @export(stub_args(2), .{ .name = "StrCatW" });
    @export(stub_args(2), .{ .name = "StrChrA" });
    @export(stub_args(2), .{ .name = "StrChrIA" });
    @export(stub_args(2), .{ .name = "StrChrIW" });
    @export(stub_args(2), .{ .name = "StrChrW" });
    @export(stub_args(2), .{ .name = "StrCmpIW" });
    @export(stub_args(2), .{ .name = "StrCmpW" });
    @export(stub_args(2), .{ .name = "StrCpyW" });
    @export(stub_args(2), .{ .name = "StrIsPrefixW" });
    @export(stub_args(2), .{ .name = "StrRChrW" });
    @export(stub_args(2), .{ .name = "StrStrA" });
    @export(stub_args(2), .{ .name = "StrStrIA" });
    @export(stub_args(2), .{ .name = "StrStrIW" });
    @export(stub_args(2), .{ .name = "StrStrW" });
    @export(stub_args(2), .{ .name = "StrTrimA" });
    @export(stub_args(2), .{ .name = "StrTrimW" });
    @export(stub_args(3), .{ .name = "PathCommonPrefixW" });
    @export(stub_args(3), .{ .name = "PathCompactPathExW" });
    @export(stub_args(3), .{ .name = "StrCatBuffA" });
    @export(stub_args(3), .{ .name = "StrCatBuffW" });
    @export(stub_args(3), .{ .name = "StrCmpNA" });
    @export(stub_args(3), .{ .name = "StrCmpNIA" });
    @export(stub_args(3), .{ .name = "StrCmpNIW" });
    @export(stub_args(3), .{ .name = "StrCpyNW" });
    @export(stub_args(3), .{ .name = "StrFormatByteSizeW" });
    @export(stub_args(3), .{ .name = "StrNCatW" });
    @export(stub_args(3), .{ .name = "PathUnExpandEnvStringsW" });
    @export(stub_args(4), .{ .name = "StrRetToBufW" });
    @export(stub_args(4), .{ .name = "UrlEscapeW" });
    @export(stub_args(4), .{ .name = "UrlUnescapeW" });
    @export(stub_args(5), .{ .name = "PathRelativePathToW" });
}

fn stub_identity(ptr: usize) callconv(.c) usize {
    return ptr;
}

fn wcslen_helper(ptr: usize) usize {
    if (ptr == 0) return 0;
    const s = @as([*]const u16, @ptrFromInt(ptr));
    var i: usize = 0;
    while (i < 32768 and s[i] != 0) i += 1;
    return i;
}

fn stub_PathRemoveFileSpecW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    if (pszPath == 0) return 0;
    const path = @as([*]u16, @ptrFromInt(pszPath));
    const len = wcslen_helper(pszPath);
    if (len == 0) return 0;
    var last_sep: ?usize = null;
    for (0..len) |i| {
        if (path[i] == '\\' or path[i] == '/') last_sep = i;
    }
    if (last_sep) |sep| {
        if (sep == 2 and len > 2 and path[1] == ':') {
            path[sep + 1] = 0;
        } else {
            path[sep] = 0;
        }
        return 1;
    }
    return 0;
}

fn stub_PathFindFileNameW(pszPath: usize) callconv(w32cc.WINAPI) usize {
    if (pszPath == 0) return pszPath;
    const path = @as([*]const u16, @ptrFromInt(pszPath));
    const len = wcslen_helper(pszPath);
    if (len == 0) return pszPath;
    var last_sep: usize = 0;
    for (0..len) |i| {
        if (path[i] == '\\' or path[i] == '/') last_sep = i + 1;
    }
    return pszPath + last_sep * 2;
}

fn stub_PathFindExtensionW(pszPath: usize) callconv(w32cc.WINAPI) usize {
    if (pszPath == 0) return pszPath;
    const path = @as([*]const u16, @ptrFromInt(pszPath));
    const len = wcslen_helper(pszPath);
    if (len == 0) return pszPath;
    var last_dot: ?usize = null;
    var last_sep: usize = 0;
    for (0..len) |i| {
        if (path[i] == '\\' or path[i] == '/') {
            last_sep = i + 1;
            last_dot = null;
        }
        if (path[i] == '.') last_dot = i;
    }
    if (last_dot) |dot| {
        if (dot >= last_sep) return pszPath + dot * 2;
    }
    return pszPath + len * 2;
}

fn stub_PathGetDriveNumberW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    if (pszPath == 0) return -1;
    const path = @as([*]const u16, @ptrFromInt(pszPath));
    if (path[1] == ':') {
        const c = path[0];
        if (c >= 'A' and c <= 'Z') return @intCast(c - 'A');
        if (c >= 'a' and c <= 'z') return @intCast(c - 'a');
    }
    return -1;
}

fn stub_PathIsRelativeW(pszPath: usize) callconv(w32cc.WINAPI) i32 {
    if (pszPath == 0) return 1;
    const path = @as([*]const u16, @ptrFromInt(pszPath));
    if (path[0] != 0 and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return 0;
    if (path[0] == '\\' and path[1] == '\\') return 0;
    return 1;
}
