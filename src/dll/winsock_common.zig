//! Exports common to WS2_32.dll and WSOCK32.dll: standalone stubs that fail
//! every socket call.

const winsock = @import("win32").winsock;
const shared = @import("win32").shared;

comptime {
    _ = @import("dll_common.zig");

    @export(&winsock.WSAStartup, .{ .name = "WSAStartup" });
    @export(&winsock.htonl, .{ .name = "htonl" });
    @export(&winsock.htons, .{ .name = "htons" });
    @export(&winsock.ntohl, .{ .name = "ntohl" });
    @export(&winsock.ntohs, .{ .name = "ntohs" });
    @export(&winsock.inet_addr, .{ .name = "inet_addr" });
    @export(&winsock.__WSAFDIsSet, .{ .name = "__WSAFDIsSet" });

    // 0 is success for WSACleanup, no error, and the null pointer of the lookups.
    for (.{ .{ "WSACleanup", 0 }, .{ "WSAGetLastError", 0 }, .{ "WSASetLastError", 1 }, .{ "inet_ntoa", 1 }, .{ "gethostbyname", 1 }, .{ "gethostbyaddr", 3 } }) |f| {
        @export(shared.stub_args(f[1]), .{ .name = f[0] });
    }

    // SOCKET_ERROR and INVALID_SOCKET.
    for (.{
        .{ "socket", 3 },
        .{ "bind", 3 },
        .{ "listen", 2 },
        .{ "accept", 3 },
        .{ "connect", 3 },
        .{ "send", 4 },
        .{ "sendto", 6 },
        .{ "recv", 4 },
        .{ "recvfrom", 6 },
        .{ "closesocket", 1 },
        .{ "shutdown", 2 },
        .{ "select", 5 },
        .{ "setsockopt", 5 },
        .{ "getsockopt", 5 },
        .{ "ioctlsocket", 3 },
        .{ "getpeername", 3 },
        .{ "getsockname", 3 },
        .{ "gethostname", 2 },
    }) |f| @export(shared.failing(f[1], 0xFFFFFFFF), .{ .name = f[0] });
}
