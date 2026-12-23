//! Winsock 2.2 (WS2_32.dll) implementation.
const env = @import("../loader/env.zig");
const ordinals = @import("ordinals.zig");
const shared = @import("shared.zig");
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

    // Overlapped I/O, events and name lookup by protocol fail: 0 is success.
    try environment.addBuiltinExports(m, .{
        .{ "WSARecv", unsupported(7) },
        .{ "WSASend", unsupported(7) },
        .{ "WSASocketA", unsupported(6) }, // INVALID_SOCKET
        .{ "WSAIoctl", unsupported(9) },
        .{ "WSAEventSelect", unsupported(3) },
        .{ "WSACreateEvent", shared.answering(0, 0, .{ .last_error = stubs.WSAEOPNOTSUPP }) }, // WSA_INVALID_EVENT
        .{ "WSAWaitForMultipleEvents", unsupported(5) }, // WSA_WAIT_FAILED
        .{ "WSAEnumNetworkEvents", unsupported(3) },
        .{ "WSACloseEvent", shared.stub_args(1) },
        .{ "getaddrinfo", shared.failing(4, stubs.WSAEOPNOTSUPP) },
        .{ "freeaddrinfo", shared.stub_args(1) },
        .{ "getnameinfo", shared.failing(7, stubs.WSAEOPNOTSUPP) },
        .{ "WSAStringToAddressA", unsupported(5) },
        .{ ordinals.WS2_32.getprotobyname, shared.stub_args(1) },
    });
}

/// A function that returns SOCKET_ERROR because of WSAEOPNOTSUPP.
fn unsupported(comptime argc: usize) @TypeOf(shared.stub_args(argc)) {
    return shared.answering(argc, 0xFFFFFFFF, .{ .last_error = stubs.WSAEOPNOTSUPP });
}
