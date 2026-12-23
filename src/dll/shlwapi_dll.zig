//! SHLWAPI.dll export definitions

const shlwapi = @import("win32").shlwapi;
const stub_args = @import("win32").shared.stub_args;

comptime {
    _ = @import("dll_common.zig");

    @export(&shlwapi.stub_PathRemoveFileSpecW, .{ .name = "PathRemoveFileSpecW" });
    @export(&shlwapi.stub_PathFindFileNameW, .{ .name = "PathFindFileNameW" });
    @export(&shlwapi.stub_PathFindExtensionW, .{ .name = "PathFindExtensionW" });
    @export(&shlwapi.stub_PathGetDriveNumberW, .{ .name = "PathGetDriveNumberW" });
    @export(&shlwapi.stub_PathIsRelativeW, .{ .name = "PathIsRelativeW" });
    @export(&shlwapi.stub_identity, .{ .name = "StrDupA" });
    @export(&shlwapi.stub_identity, .{ .name = "StrDupW" });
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
