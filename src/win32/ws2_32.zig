//! Winsock 2.2 (WS2_32.dll) implementation.
const env = @import("../loader/env.zig");
const ordinals = @import("ordinals.zig");
const stubs = @import("ws2_32/winsock.zig");

/// Registers the Winsock 1.1 surface WSOCK32.dll and WS2_32.dll share. Both
/// export the BSD socket API by name and by the same ordinals (Windows SDK).
pub fn registerSockets(environment: *env.Environment, comptime dll: []const u8) !void {
    try environment.addBuiltinExportComptime(dll, "WSAGetLastError", stubs.stub_WSAGetLastError);
    try environment.addBuiltinExportComptime(dll, "WSASetLastError", stubs.stub_WSASetLastError);
    inline for (.{
        .{ "WSAStartup", stubs.WSAStartup },
        .{ "WSACleanup", stubs.WSACleanup },
        .{ "accept", stubs.accept },
        .{ "bind", stubs.bind },
        .{ "closesocket", stubs.closesocket },
        .{ "connect", stubs.connect },
        .{ "getpeername", stubs.getpeername },
        .{ "getsockname", stubs.getsockname },
        .{ "getsockopt", stubs.getsockopt },
        .{ "htonl", stubs.htonl },
        .{ "htons", stubs.htons },
        .{ "ioctlsocket", stubs.ioctlsocket },
        .{ "inet_addr", stubs.inet_addr },
        .{ "inet_ntoa", stubs.inet_ntoa },
        .{ "listen", stubs.listen },
        .{ "ntohl", stubs.ntohl },
        .{ "ntohs", stubs.ntohs },
        .{ "recv", stubs.recv },
        .{ "recvfrom", stubs.recvfrom },
        .{ "select", stubs.select },
        .{ "send", stubs.send },
        .{ "sendto", stubs.sendto },
        .{ "setsockopt", stubs.setsockopt },
        .{ "shutdown", stubs.stub_shutdown },
        .{ "socket", stubs.socket },
        .{ "gethostbyname", stubs.gethostbyname },
        .{ "gethostbyaddr", stubs.gethostbyaddr },
        .{ "gethostname", stubs.gethostname },
    }) |export_entry| {
        const name, const stub = export_entry;
        try environment.addBuiltinExportComptime(dll, name, stub);
        try environment.addBuiltinExportComptime(dll, @field(ordinals.WS2_32, name), stub);
    }
}

/// Registers WS2_32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "WS2_32.dll";
    try registerSockets(environment, m);

    const kernel32 = @import("kernel32.zig");
    try environment.addBuiltinExportComptime(m, "WSARecv", kernel32.stub_args7);
    try environment.addBuiltinExportComptime(m, "WSASend", kernel32.stub_args7);
    try environment.addBuiltinExportComptime(m, "WSASocketA", kernel32.stub_args6);
    try environment.addBuiltinExportComptime(m, "WSAIoctl", kernel32.stub_args9);
    try environment.addBuiltinExportComptime(m, "WSAEventSelect", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "WSACreateEvent", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "WSAWaitForMultipleEvents", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "WSAEnumNetworkEvents", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "WSACloseEvent", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "getaddrinfo", kernel32.stub_args4);
    try environment.addBuiltinExportComptime(m, "freeaddrinfo", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "getnameinfo", kernel32.stub_args7);
    try environment.addBuiltinExportComptime(m, "WSAStringToAddressA", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "__WSAFDIsSet", kernel32.stub_args2);

    // --- Ordinal-based exports (WS2_32 exports by ordinal) ---
    // Games often import WS2_32 functions by ordinal number.
    // Standard ordinal map from Windows SDK:
    try environment.addBuiltinExportComptime(m, ordinals.WS2_32.WSAEnumNetworkEvents, kernel32.stub_args3); // WSAEnumNetworkEvents

    // --- Additional WinSock ordinal imports ---
    try environment.addBuiltinExportComptime(m, ordinals.WS2_32.__WSAFDIsSet, kernel32.stub_args3); // __WSAFDIsSet
    try environment.addBuiltinExportComptime(m, ordinals.WS2_32.WSAGetOverlappedResult, kernel32.stub_args4); // WSAGetOverlappedResult
    try environment.addBuiltinExportComptime(m, ordinals.WS2_32.WSASocketW, kernel32.stub_args6); // WSASocketW
}
