//! Win32 DLL ordinal mappings.
//! Standard ordinal numbers for DLLs that export by ordinal.
//! Usage: `ordinals.WS2_32.accept` returns `"ordinal_1"`.
//! Reference: Windows SDK import libraries / dumpbin /exports
const std = @import("std");

pub fn ordStr(comptime n: u16) []const u8 {
    return "ordinal_" ++ std.fmt.comptimePrint("{d}", .{n});
}

/// WS2_32.dll: Winsock 2.
pub const WS2_32 = struct {
    pub const accept = ordStr(1);
    pub const bind = ordStr(2);
    pub const closesocket = ordStr(3);
    pub const connect = ordStr(4);
    pub const getpeername = ordStr(5);
    pub const getsockname = ordStr(6);
    pub const getsockopt = ordStr(7);
    pub const htonl = ordStr(8);
    pub const htons = ordStr(9);
    pub const ioctlsocket = ordStr(10);
    pub const inet_addr = ordStr(11);
    pub const inet_ntoa = ordStr(12);
    pub const listen = ordStr(13);
    pub const ntohl = ordStr(14);
    pub const ntohs = ordStr(15);
    pub const recv = ordStr(16);
    pub const recvfrom = ordStr(17);
    pub const select = ordStr(18);
    pub const send = ordStr(19);
    pub const sendto = ordStr(20);
    pub const setsockopt = ordStr(21);
    pub const shutdown = ordStr(22);
    pub const socket = ordStr(23);
    pub const gethostbyaddr = ordStr(51);
    pub const gethostbyname = ordStr(52);
    pub const getprotobyname = ordStr(53);
    pub const gethostname = ordStr(57);
    pub const WSAGetLastError = ordStr(111);
    pub const WSASetLastError = ordStr(112);
    pub const WSAStartup = ordStr(115);
    pub const WSACleanup = ordStr(116);
    pub const __WSAFDIsSet = ordStr(151);
};

/// WSOCK32.dll: the Winsock 1.1 ordinals that differ from `WS2_32`.
pub const WSOCK32 = struct {
    pub const inet_addr = ordStr(10);
    pub const inet_ntoa = ordStr(11);
    pub const ioctlsocket = ordStr(12);
};

/// OLEAUT32.dll: OLE Automation
pub const OLEAUT32 = struct {
    pub const SysAllocString = ordStr(2);
    pub const SysFreeString = ordStr(6);
    pub const SysAllocStringLen = ordStr(4);
    pub const SysStringLen = ordStr(7);
    pub const VariantInit = ordStr(8);
    pub const VariantClear = ordStr(9);
    pub const VariantCopy = ordStr(10);
    pub const VariantCopyInd = ordStr(11);
    pub const VariantChangeType = ordStr(12);
    pub const SafeArrayGetElement = ordStr(25);
    pub const SysStringByteLen = ordStr(149);
    pub const SysAllocStringByteLen = ordStr(150);
};

/// COMCTL32.dll: Common Controls
pub const COMCTL32 = struct {
    pub const MenuHelp = ordStr(2);
    pub const GetEffectiveClientRect = ordStr(4);
    pub const CreateStatusWindowA = ordStr(6);
    pub const CreateMappedBitmap = ordStr(8);
    pub const MakeDragList = ordStr(13);
    pub const LBItemFromPt = ordStr(14);
    pub const DrawInsert = ordStr(15);
    pub const CreateUpDownControl = ordStr(16);
    pub const InitCommonControls = ordStr(17);
};

/// SHELL32.dll
pub const SHELL32 = struct {
    pub const RunFileDlg = ordStr(61);
    pub const SHRestricted = ordStr(100);
    pub const SHGetSpecialFolderPath = ordStr(175);
    pub const SHGetNewLinkInfoW = ordStr(180);
    pub const LinkWindow_RegisterClass = ordStr(258);
};

/// DSOUND.dll
pub const DSOUND = struct {
    pub const DirectSoundCreate = ordStr(1);
};

const testing = std.testing;
const env = @import("../loader/env.zig");
const Convention = @import("../calling_convention.zig").Convention;

/// An export and the stack bytes its documented prototype pops.
const Prototype = struct { []const u8, usize };

fn expectPrototypes(module: anytype, dll: []const u8, conv: Convention, prototypes: []const Prototype) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var environment = env.Environment.init(arena.allocator());
    defer environment.deinit();
    try module.register(&environment);
    const exports = environment.builtins.get(try std.ascii.allocLowerString(arena.allocator(), dll)).?.exports;
    for (prototypes) |prototype| {
        const name, const bytes = prototype;
        errdefer std.debug.print("{s}!{s}\n", .{ dll, name });
        const exp = exports.get(name).?;
        try testing.expectEqual(bytes, exp.param_bytes);
        try testing.expectEqual(conv, exp.conv.?);
    }
}

// A stdcall stub that pops the wrong byte count leaves the guest's ESP off
// by the difference after every call.
test "stubs pop the stack bytes their Win32 prototypes push" {
    try expectPrototypes(@import("advapi32.zig"), "ADVAPI32.dll", .stdcall, &.{
        .{ "CreateServiceA", 52 },
        .{ "GetSecurityInfoExW", 36 },
        .{ "GetSiteSidFromToken", 4 },
        .{ "RevertToSelf", 0 },
    });
    try expectPrototypes(@import("comctl32.zig"), "COMCTL32.dll", .stdcall, &.{
        .{ "CreateToolbarEx", 52 },
        .{ "ImageList_Draw", 24 },
        .{ "ImageList_DrawEx", 40 },
        .{ "ImageList_Replace", 16 },
        .{ COMCTL32.CreateMappedBitmap, 20 },
        .{ COMCTL32.MakeDragList, 4 },
        .{ COMCTL32.LBItemFromPt, 16 }, // POINT by value
        .{ COMCTL32.DrawInsert, 12 },
        .{ COMCTL32.CreateUpDownControl, 48 },
        .{ COMCTL32.InitCommonControls, 0 },
    });
    try expectPrototypes(@import("nddeapi.zig"), "NDDEAPI.dll", .stdcall, &.{
        .{ "ordinal_500", 20 }, .{ "ordinal_600", 20 }, // NDdeShareAdd
        .{ "ordinal_501", 12 }, .{ "ordinal_601", 12 }, // NDdeShareDel
        .{ "ordinal_503", 28 }, .{ "ordinal_603", 28 }, // NDdeShareGetInfo
        .{ "ordinal_506", 4 }, .{ "ordinal_606", 4 }, // NDdeIsValidShareName
        .{ "ordinal_512", 12 }, .{ "ordinal_612", 12 }, // NDdeSetTrustedShare
    });
    try expectPrototypes(@import("ntdll.zig"), "ntdll.dll", .stdcall, &.{
        .{ "RtlAllocateAndInitializeSid", 44 },
        .{ "RtlAnsiStringToUnicodeString", 12 },
    });
    try expectPrototypes(@import("ntdll.zig"), "ntdll.dll", .cdecl, &.{
        .{ "strrchr", 8 },
        .{ "_wcsicmp", 8 },
        .{ "memmove", 12 },
    });
    try expectPrototypes(@import("oleaut32.zig"), "OLEAUT32.dll", .stdcall, &.{
        .{ OLEAUT32.SysStringLen, 4 },
        .{ OLEAUT32.VariantCopy, 8 },
        .{ OLEAUT32.VariantCopyInd, 8 },
        .{ OLEAUT32.VariantChangeType, 16 },
        .{ OLEAUT32.SafeArrayGetElement, 12 },
        .{ OLEAUT32.SysStringByteLen, 4 },
        .{ OLEAUT32.SysAllocStringByteLen, 8 },
    });
    try expectPrototypes(@import("setupapi.zig"), "SETUPAPI.dll", .stdcall, &.{
        .{ "SetupDiGetDeviceRegistryPropertyA", 28 },
        .{ "SetupDiGetDeviceRegistryPropertyW", 28 },
    });
    try expectPrototypes(@import("imm32.zig"), "IMM32.dll", .stdcall, &.{.{ "ImmNotifyIME", 16 }});
    try expectPrototypes(@import("shell32.zig"), "SHELL32.dll", .stdcall, &.{
        .{ SHELL32.RunFileDlg, 24 },
        .{ SHELL32.SHRestricted, 4 },
        .{ SHELL32.SHGetSpecialFolderPath, 16 },
        .{ SHELL32.LinkWindow_RegisterClass, 0 },
    });
    try expectPrototypes(@import("shlwapi.zig"), "SHLWAPI.dll", .stdcall, &.{
        .{ "PathCompactPathExW", 16 },
        .{ "StrFormatByteSizeW", 16 }, // LONGLONG by value
        .{ "StrRChrW", 12 },
    });
    try expectPrototypes(@import("ws2_32.zig"), "WS2_32.dll", .stdcall, &.{
        .{ WS2_32.getprotobyname, 4 },
        .{ WS2_32.WSAGetLastError, 0 },
        .{ WS2_32.WSASetLastError, 4 },
        .{ WS2_32.__WSAFDIsSet, 8 },
        .{ WS2_32.ioctlsocket, 12 },
    });
    try expectPrototypes(@import("wsock32.zig"), "WSOCK32.dll", .stdcall, &.{
        .{ WSOCK32.inet_addr, 4 },
        .{ WSOCK32.ioctlsocket, 12 },
        .{ WS2_32.WSAGetLastError, 0 },
        .{ WS2_32.__WSAFDIsSet, 8 },
    });
}
