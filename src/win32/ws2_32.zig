//! Winsock 2.2 (WS2_32.dll) implementation.
const env = @import("../loader/env.zig");
const ordinals = @import("ordinals.zig");
const stubs = @import("ws2_32/winsock.zig");

/// Registers the Winsock 1.1 surface WSOCK32.dll and WS2_32.dll share,
/// by name and by ordinal; `Overrides` names the ordinals that differ.
pub fn registerSockets(environment: *env.Environment, comptime dll: []const u8, comptime Overrides: type) !void {
    inline for (.{
        .{ "WSAGetLastError", stubs.stub_WSAGetLastError },
        .{ "WSASetLastError", stubs.stub_WSASetLastError },
        .{ "__WSAFDIsSet", stubs.__WSAFDIsSet },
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
        try environment.addBuiltinExportComptime(dll, @field(if (@hasDecl(Overrides, name)) Overrides else ordinals.WS2_32, name), stub);
    }
}

/// Registers WS2_32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "WS2_32.dll";
    try registerSockets(environment, m, struct {});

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
    try environment.addBuiltinExportComptime(m, ordinals.WS2_32.getprotobyname, kernel32.stub_args1);
}
