const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const text_utils = @import("../../text_utils.zig");
const linux = std.os.linux;
const runtime = @import("../../runtime.zig");

/// WS2_32.dll — Winsock 2 (primary implementation on Win2K)
/// These stubs provide REAL networking on native targets via direct Linux syscalls,
/// falling back to no-op stubs on WASM/freestanding.
const INVALID_SOCKET: usize = @as(usize, @bitCast(@as(isize, -1)));
const SOCKET_ERROR: i32 = -1;

// Winsock error codes. A guest can only tell a refused connect from a
// timed-out one through WSAGetLastError, and returning SOCKET_ERROR with a
// fixed 0 behind it makes every socket failure look the same.
const WSAEACCES: i32 = 10013;
const WSAEFAULT: i32 = 10014;
const WSAEINTR: i32 = 10004;
const WSAEBADF: i32 = 10009;
const WSAEINVAL: i32 = 10022;
const WSAEMFILE: i32 = 10024;
const WSAENOTSOCK: i32 = 10038;
const WSAEOPNOTSUPP: i32 = 10045;
const WSAEAFNOSUPPORT: i32 = 10047;
const WSAEADDRINUSE: i32 = 10048;
const WSAEADDRNOTAVAIL: i32 = 10049;
const WSAENETDOWN: i32 = 10050;
const WSAENETUNREACH: i32 = 10051;
const WSAENETRESET: i32 = 10052;
const WSAECONNABORTED: i32 = 10053;
const WSAECONNRESET: i32 = 10054;
const WSAENOBUFS: i32 = 10055;
const WSAEISCONN: i32 = 10056;
const WSAENOTCONN: i32 = 10057;
const WSAETIMEDOUT: i32 = 10060;
const WSAECONNREFUSED: i32 = 10061;
const WSAEHOSTDOWN: i32 = 10064;
const WSAEHOSTUNREACH: i32 = 10065;

/// The error the next WSAGetLastError reports. Winsock scopes it to the
/// calling thread, so it rides kernel32's per-thread table (error.zig) —
/// a process-wide slot let one guest thread's failure overwrite another's.
fn setWsaError(code: i32) void {
    @import("../kernel32/error.zig").SetLastError(@bitCast(code));
}
fn getWsaError() i32 {
    return @bitCast(@import("../kernel32/error.zig").GetLastError());
}

/// Records `code` and returns SOCKET_ERROR, so every failing call site both
/// signals failure and says why through one path.
fn wsaFail(code: i32) i32 {
    setWsaError(code);
    return SOCKET_ERROR;
}

/// As wsaFail, for the call sites whose return type is a SOCKET handle.
fn wsaFailSocket(code: i32) usize {
    setWsaError(code);
    return INVALID_SOCKET;
}

/// Translates a host errno into the Winsock code a guest expects. Unmapped
/// errnos report WSAEOPNOTSUPP rather than a misleading success, so an
/// unsupported call is visible to the guest instead of looking like a
/// different, already-handled failure.
fn wsaCodeFromErrno(errno: linux.E) i32 {
    return switch (errno) {
        .INTR => WSAEINTR,
        .ACCES => WSAEACCES,
        .BADF => WSAEBADF,
        .FAULT => WSAEFAULT,
        .INVAL => WSAEINVAL,
        .MFILE, .NFILE => WSAEMFILE,
        .NOBUFS => WSAENOBUFS,
        .NOTSOCK => WSAENOTSOCK,
        .ADDRINUSE => WSAEADDRINUSE,
        .ADDRNOTAVAIL => WSAEADDRNOTAVAIL,
        .AFNOSUPPORT => WSAEAFNOSUPPORT,
        .NETDOWN => WSAENETDOWN,
        .NETUNREACH => WSAENETUNREACH,
        .NETRESET => WSAENETRESET,
        .CONNABORTED => WSAECONNABORTED,
        .CONNRESET => WSAECONNRESET,
        .ISCONN => WSAEISCONN,
        .NOTCONN => WSAENOTCONN,
        .TIMEDOUT => WSAETIMEDOUT,
        .CONNREFUSED => WSAECONNREFUSED,
        .HOSTDOWN => WSAEHOSTDOWN,
        .HOSTUNREACH => WSAEHOSTUNREACH,
        .OPNOTSUPP, .NOPROTOOPT, .PROTONOSUPPORT => WSAEOPNOTSUPP,
        else => WSAEOPNOTSUPP,
    };
}

/// Win32 FD_SETSIZE: the capacity of the fd_array inside an fd_set. Also the
/// per-set ceiling `select` applies to a caller-supplied fd_count.
const fd_setsize: u32 = 64;

/// The value a raw socket syscall returned (0.16 removed the std.posix
/// wrappers), or null once its errno is recorded as the code WSAGetLastError
/// reports. A failure is traced under `name` when there is one.
fn hostResult(comptime name: ?[]const u8, ret: usize) ?usize {
    if (@as(isize, @bitCast(ret)) >= 0) return ret;
    if (name) |call| if (trace.enable_tracing) trace.print("WS2_32: " ++ call ++ " failed: error.SocketOpFailed\n", .{});
    setWsaError(wsaCodeFromErrno(linux.errno(ret)));
    return null;
}

/// Minimal AF_INET address used by winsock compat; replaces SockAddrInet.
const SockAddrInet = extern struct {
    any: linux.sockaddr = .{ .family = linux.AF.UNSPEC, .data = @as([14]u8, @splat(0)) },
    port: u16 = 0,
    addr: u32 = 0,

    pub fn initIp4(octets: [4]u8, p: u16) SockAddrInet {
        var self: SockAddrInet = .{};
        self.port = p;
        // Network order bytes: assemble explicitly so a big-endian host
        // stores the same value as the little-endian hosts this targets.
        self.addr = std.mem.readInt(u32, &octets, .big);
        const sa_in: *linux.sockaddr.in = @ptrCast(@alignCast(&self.any));
        sa_in.* = .{ .family = linux.AF.INET, .port = @byteSwap(p), .addr = self.addr, .zero = @as([8]u8, @splat(0)) };
        return self;
    }

    pub fn getPort(self: SockAddrInet) u16 {
        const sa_in: *const linux.sockaddr.in = @ptrCast(@alignCast(&self.any));
        return @byteSwap(sa_in.port);
    }
};

// Win32 Winsock address family constants (same as POSIX for AF_INET)
const AF_INET: i32 = 2;

// Win32 sockaddr_in layout (same as POSIX, 16 bytes)
const WinSockAddrIn = extern struct {
    sin_family: u16,
    sin_port: u16, // network byte order
    sin_addr: u32, // network byte order
    sin_zero: [8]u8,
};

// Helpers: convert between native fd and guest SOCKET handle

/// On native, SOCKET values are the raw posix fd cast to usize.
inline fn socketToFd(s: usize) if (platform.is_native) i32 else void {
    if (comptime !platform.is_native) return {};
    return @intCast(@as(isize, @bitCast(s)));
}

inline fn fdToSocket(fd: if (platform.is_native) i32 else void) usize {
    if (comptime !platform.is_native) return 0;
    return @as(usize, @bitCast(@as(isize, fd)));
}

/// Convert a guest sockaddr pointer + length into a SockAddrInet.
fn sockaddrToAddress(name: usize, namelen: i32) ?SockAddrInet {
    if (name == 0 or namelen < @sizeOf(WinSockAddrIn)) return null;
    const sa = @as(*const WinSockAddrIn, @ptrFromInt(name));
    if (sa.sin_family != AF_INET) return null; // only IPv4 for Win2K era
    return SockAddrInet.initIp4(
        @bitCast(sa.sin_addr),
        @byteSwap(sa.sin_port),
    );
}

/// Write a SockAddrInet back into a guest sockaddr buffer.
fn addressToSockaddr(addr: SockAddrInet, name: usize, addrlen: usize) void {
    if (name == 0) return;
    const sa = @as(*WinSockAddrIn, @ptrFromInt(name));
    if (addr.any.family == linux.AF.INET) {
        sa.sin_family = AF_INET;
        sa.sin_port = @byteSwap(addr.getPort());
        sa.sin_addr = addr.addr;
        sa.sin_zero = @as([8]u8, @splat(0));
    }
    if (addrlen != 0) {
        const lenp = @as(*i32, @ptrFromInt(addrlen));
        lenp.* = @sizeOf(WinSockAddrIn);
    }
}

/// Winsock stub implementations (all pub, shared with wsock32)
/// Implementation status: Partially implemented
pub fn WSAStartup(wVersionRequired: u16, lpWSAData: usize) callconv(w32cc.WINAPI) i32 {
    _ = wVersionRequired;
    if (trace.enable_tracing) trace.print("WS2_32: WSAStartup\n", .{});
    if (lpWSAData != 0) {
        const wsa = @as(*w32.WSADATA, @ptrFromInt(lpWSAData));
        wsa.* = .{};
        wsa.wVersion = 0x0202;
        wsa.wHighVersion = 0x0202;
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn WSACleanup() callconv(w32cc.WINAPI) i32 {
    return 0;
}

/// Reports the code recorded by the last failing socket call.
/// Implementation status: Fully implemented
pub fn stub_WSAGetLastError() callconv(w32cc.WINAPI) i32 {
    return getWsaError();
}

/// Implementation status: Fully implemented
pub fn stub_WSASetLastError(iError: i32) callconv(w32cc.WINAPI) void {
    setWsaError(iError);
}

/// Implementation status: Partially implemented
pub fn socket(af: i32, sock_type: i32, protocol: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("WS2_32: socket(af={d}, type={d}, proto={d})\n", .{ af, sock_type, protocol });
    if (comptime platform.is_native) {
        // SOCK_CLOEXEC: a guest socket must not survive into a child zine
        // spawned by CreateProcess/_spawnvp, or the child keeps the port
        // bound after the guest closes its copy.
        const fd: i32 = @intCast(hostResult("socket", linux.socket(
            @bitCast(af),
            @as(u32, @bitCast(sock_type)) | linux.SOCK.CLOEXEC,
            @bitCast(protocol),
        )) orelse return INVALID_SOCKET);
        if (trace.enable_tracing) trace.print("WS2_32: socket => fd {d}\n", .{fd});
        return fdToSocket(fd);
    }
    return wsaFailSocket(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn bind(s: usize, name: usize, namelen: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WS2_32: bind(s={d})\n", .{s});
    if (comptime platform.is_native) {
        const addr = sockaddrToAddress(name, namelen) orelse return wsaFail(WSAEFAULT);
        _ = hostResult("bind", linux.bind(socketToFd(s), &addr.any, @bitCast(namelen))) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn listen(s: usize, backlog: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WS2_32: listen(s={d}, backlog={d})\n", .{ s, backlog });
    if (comptime platform.is_native) {
        _ = hostResult("listen", linux.listen(socketToFd(s), @bitCast(backlog))) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn accept(s: usize, addr: usize, addrlen: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("WS2_32: accept(s={d})\n", .{s});
    if (comptime platform.is_native) {
        var address: SockAddrInet = SockAddrInet.initIp4(.{ 0, 0, 0, 0 }, 0);
        var addr_len: linux.socklen_t = 16; // sizeof(sockaddr_in)
        const new_fd: i32 = @intCast(hostResult("accept", linux.accept4(socketToFd(s), &address.any, &addr_len, linux.SOCK.CLOEXEC)) orelse return INVALID_SOCKET);
        addressToSockaddr(address, addr, addrlen);
        if (trace.enable_tracing) trace.print("WS2_32: accept => fd {d}\n", .{new_fd});
        return fdToSocket(new_fd);
    }
    return wsaFailSocket(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn connect(s: usize, name: usize, namelen: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WS2_32: connect(s={d})\n", .{s});
    if (comptime platform.is_native) {
        const addr = sockaddrToAddress(name, namelen) orelse return wsaFail(WSAEFAULT);
        _ = hostResult("connect", linux.connect(socketToFd(s), &addr.any, @bitCast(namelen))) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn send(s: usize, buf: usize, len: i32, flags: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (buf == 0 or len <= 0) return wsaFail(WSAEINVAL);
        const data: [*]const u8 = @ptrFromInt(buf);
        const sent = hostResult("send", linux.sendto(socketToFd(s), data, @intCast(len), @bitCast(flags), null, 0)) orelse return SOCKET_ERROR;
        return @intCast(sent);
    }
    // Reporting `len` bytes sent would tell the guest its data reached the
    // network when nothing was transmitted, so the caller loses it silently.
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn sendto(s: usize, buf: usize, len: i32, flags: i32, to: usize, tolen: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (buf == 0 or len <= 0) return wsaFail(WSAEINVAL);
        const data: [*]const u8 = @ptrFromInt(buf);
        const dest_len: linux.socklen_t = if (to != 0) @bitCast(tolen) else 0;
        const sent = hostResult("sendto", linux.sendto(socketToFd(s), data, @intCast(len), @bitCast(flags), @ptrFromInt(to), dest_len)) orelse return SOCKET_ERROR;
        return @intCast(sent);
    }
    return len;
}

/// Implementation status: Partially implemented
pub fn recv(s: usize, buf: usize, len: i32, flags: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (buf == 0 or len <= 0) return wsaFail(WSAEINVAL);
        const buffer: [*]u8 = @ptrFromInt(buf);
        const received = hostResult("recv", linux.recvfrom(socketToFd(s), buffer, @intCast(len), @bitCast(flags), null, null)) orelse return SOCKET_ERROR;
        return @intCast(received);
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn recvfrom(s: usize, buf: usize, len: i32, flags: i32, from: usize, fromlen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (buf == 0 or len <= 0) return wsaFail(WSAEINVAL);
        const buffer: [*]u8 = @ptrFromInt(buf);
        var src_addr: SockAddrInet = SockAddrInet.initIp4(.{ 0, 0, 0, 0 }, 0);
        var addr_len: linux.socklen_t = 16; // sizeof(sockaddr_in)
        const received = hostResult("recvfrom", linux.recvfrom(socketToFd(s), buffer, @intCast(len), @bitCast(flags), &src_addr.any, &addr_len)) orelse return SOCKET_ERROR;
        addressToSockaddr(src_addr, from, fromlen);
        return @intCast(received);
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn closesocket(s: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WS2_32: closesocket(s={d})\n", .{s});
    if (comptime platform.is_native) _ = linux.close(socketToFd(s));
    return 0;
}

/// Implementation status: Stub
pub fn stub_shutdown(s: usize, how: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        // Win32 SD_RECEIVE=0, SD_SEND=1, SD_BOTH=2 — same as POSIX SHUT_*
        _ = hostResult("shutdown", linux.shutdown(socketToFd(s), how)) orelse return SOCKET_ERROR;
    }
    return 0;
}

/// Guest timeval: whole seconds plus a microsecond remainder.
const TimeVal = extern struct { tv_sec: i32, tv_usec: i32 };

const ms_per_second: i64 = 1000;

/// Convert a guest timeval to whole milliseconds for poll(2).
/// poll() takes milliseconds, so a sub-millisecond wait rounds up: truncating
/// would turn a 999us timeout into a non-blocking poll. Winsock defines a
/// negative value in either member as INFINITE, which poll(2) spells as -1, so
/// that case returns null and the caller passes -1 through. Reading it as zero
/// instead would return from a blocking select the instant it was called.
fn timevalToPollMs(tv_sec: i32, tv_usec: i32) ?i32 {
    if (tv_sec < 0 or tv_usec < 0) return null;
    const usec = @as(i64, tv_usec);
    const ms = @as(i64, tv_sec) * ms_per_second + @divTrunc(usec + std.time.us_per_ms - 1, std.time.us_per_ms);
    if (ms > std.math.maxInt(i32)) return std.math.maxInt(i32);
    return @intCast(ms);
}

/// Convert a guest timeval to nanoseconds for sleep(). Microseconds are kept
/// exact here (poll's millisecond ceiling does not apply to a sleep): a
/// 999us wait sleeps 999us, not a full millisecond, and a sub-microsecond
/// field cannot vanish because tv_usec is integral. A negative member is
/// INFINITE, which has no finite duration to sleep.
fn timevalToNs(tv_sec: i32, tv_usec: i32) u64 {
    if (tv_sec < 0 or tv_usec < 0) return 0;
    // i128: tv_sec * 1e6 fits i64 (max ~2.1e15 us), but a tv_sec near
    // INT32_MAX plus a large tv_usec must not wrap negative in i64 before
    // the cap below can see it.
    const total_us: i128 = @as(i128, tv_sec) * std.time.us_per_s + tv_usec;
    if (total_us <= 0) return 0;
    const capped: i128 = @min(total_us, @divFloor(std.math.maxInt(u64), std.time.ns_per_us));
    return @as(u64, @intCast(capped)) * std.time.ns_per_us;
}

/// Read a guest fd_set's fd_count, capped at FD_SETSIZE. The count comes from
/// guest memory, so a set claiming more entries than the fd_array can hold
/// would otherwise be walked past the end of the caller's buffer.
fn clampFdCount(set: usize) u32 {
    const count = @as(*const u32, @ptrFromInt(set)).*;
    return @min(count, fd_setsize);
}

/// Implementation status: Partially implemented
pub fn select(nfds: i32, readfds: usize, writefds: usize, exceptfds: usize, timeout: usize) callconv(w32cc.WINAPI) i32 {
    _ = nfds;
    if (comptime platform.is_native) {
        // Win32 fd_set layout: { u32 fd_count; SOCKET fd_array[fd_setsize]; }
        // We translate to poll() since Win32 and POSIX fd_set layouts differ.
        const POLL = std.posix.POLL;
        const sets = [_]struct { addr: usize, events: i16, ready: i16 }{
            .{ .addr = readfds, .events = POLL.IN, .ready = POLL.IN | POLL.HUP | POLL.ERR },
            .{ .addr = writefds, .events = POLL.OUT, .ready = POLL.OUT },
            .{ .addr = exceptfds, .events = POLL.ERR | POLL.HUP, .ready = POLL.ERR | POLL.HUP },
        };
        const tv: ?*const TimeVal = if (timeout != 0) @ptrFromInt(timeout) else null;
        const timeout_ns = if (tv) |t| timevalToNs(t.tv_sec, t.tv_usec) else 0;

        var pollfds: [3 * fd_setsize]std.posix.pollfd = undefined;
        var n_poll: usize = 0;
        for (sets) |set| {
            if (set.addr == 0) continue;
            for (0..clampFdCount(set.addr)) |i| {
                const sockets: [*]const u32 = @ptrFromInt(set.addr + 4);
                pollfds[n_poll] = .{ .fd = socketToFd(sockets[i]), .events = set.events, .revents = 0 };
                n_poll += 1;
            }
        }

        if (n_poll == 0) {
            // No fds — just sleep for timeout duration if given. An INFINITE
            // timeval has no duration to sleep for, and with no descriptor
            // nothing can ever become ready, so the call returns instead of
            // blocking the emulator forever.
            if (timeout_ns > 0) runtime.pauseOrAdvance(timeout_ns);
            return 0;
        }

        // Timeout in ms (-1 = infinite)
        const timeout_ms = if (tv) |t| timevalToPollMs(t.tv_sec, t.tv_usec) orelse -1 else -1;
        const n_ready = std.posix.poll(pollfds[0..n_poll], if (runtime.useVirtualClock()) 0 else timeout_ms) catch |err| {
            if (trace.enable_tracing) trace.print("WS2_32: select/poll failed: {}\n", .{err});
            return wsaFail(WSAENOTSOCK);
        };
        // A simulated run charges its waits to the virtual clock instead of
        // spending real time in poll: poll only to snapshot readiness, then
        // advance by the requested timeout when nothing was ready.
        // On the host clock poll itself already waited the timeout out.
        if (n_ready == 0) _ = runtime.advanceVirtualClock(timeout_ns);

        // Write results back into Win32 fd_sets — keep only ready fds
        var poll_idx: usize = 0;
        var result_count: i32 = 0;
        for (sets) |set| {
            if (set.addr == 0) continue;
            const count: *u32 = @ptrFromInt(set.addr);
            const sockets: [*]u32 = @ptrFromInt(set.addr + 4);
            var out_count: u32 = 0;
            for (0..clampFdCount(set.addr)) |i| {
                if (pollfds[poll_idx].revents & set.ready != 0) {
                    sockets[out_count] = sockets[i];
                    out_count += 1;
                }
                poll_idx += 1;
            }
            count.* = out_count;
            result_count += @intCast(out_count);
        }

        return result_count;
    }
    return 0; // no sockets ready
}

/// Implementation status: Partially implemented
pub fn setsockopt(s: usize, level: i32, optname: i32, optval: usize, optlen: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        const val_ptr: ?[*]const u8 = if (optval != 0 and optlen > 0)
            @ptrFromInt(optval)
        else
            null;
        const val_len: usize = if (optlen > 0) @intCast(@as(u32, @bitCast(optlen))) else 0;
        const native_level = translateSockLevel(level);
        const native_optname = translateSockOpt(native_level, optname);
        std.posix.setsockopt(
            socketToFd(s),
            native_level,
            native_optname,
            if (val_ptr) |p| p[0..val_len] else &[_]u8{},
        ) catch |err| {
            if (trace.enable_tracing) trace.print("WS2_32: setsockopt failed: {}\n", .{err});
            return wsaFail(WSAENOTSOCK);
        };
        return 0;
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn getsockopt(s: usize, level: i32, optname: i32, optval: usize, optlen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (optval == 0 or optlen == 0) return wsaFail(WSAEINVAL);
        const lenp = @as(*linux.socklen_t, @ptrFromInt(optlen));
        const native_level = translateSockLevel(level);
        const native_optname = translateSockOpt(native_level, optname);
        // The host's length write-back stays out of the guest's `optlen`.
        var host_len = lenp.*;
        _ = hostResult("getsockopt", linux.getsockopt(socketToFd(s), native_level, native_optname, @ptrFromInt(optval), &host_len)) orelse return wsaFail(WSAENOTSOCK);
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn ioctlsocket(s: usize, cmd: i32, argp: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        // FIONBIO = 0x8004667E on Windows → set non-blocking via fcntl F_SETFL
        const FIONBIO_WIN32: i32 = @bitCast(@as(u32, 0x8004667E));
        if (cmd == FIONBIO_WIN32) {
            if (argp != 0) {
                const flag = @as(*const u32, @ptrFromInt(argp)).*;
                const cur = hostResult(null, linux.fcntl(socketToFd(s), linux.F.GETFL, 0)) orelse return SOCKET_ERROR;
                const nonblock = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
                const new_flags = if (flag != 0) cur | nonblock else cur & ~nonblock;
                _ = hostResult(null, linux.fcntl(socketToFd(s), linux.F.SETFL, new_flags)) orelse return SOCKET_ERROR;
            }
        }
        return 0;
    }
    // WASM fallback: no-op
    return 0;
}

/// Implementation status: Partially implemented
pub fn getpeername(s: usize, name: usize, namelen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        var addr: SockAddrInet = SockAddrInet.initIp4(.{ 0, 0, 0, 0 }, 0);
        var addr_len: linux.socklen_t = 16; // sizeof(sockaddr_in)
        _ = hostResult(null, linux.getpeername(socketToFd(s), &addr.any, &addr_len)) orelse return SOCKET_ERROR;
        addressToSockaddr(addr, name, namelen);
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn getsockname(s: usize, name: usize, namelen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        var addr: SockAddrInet = SockAddrInet.initIp4(.{ 0, 0, 0, 0 }, 0);
        var addr_len: linux.socklen_t = 16; // sizeof(sockaddr_in)
        _ = hostResult(null, linux.getsockname(socketToFd(s), &addr.any, &addr_len)) orelse return SOCKET_ERROR;
        addressToSockaddr(addr, name, namelen);
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Byte-order conversion (pure Zig, works everywhere)
/// Implementation status: Partially implemented
pub fn htonl(hostlong: u32) callconv(w32cc.WINAPI) u32 {
    return @byteSwap(hostlong);
}

/// Implementation status: Partially implemented
pub fn htons(hostshort: u16) callconv(w32cc.WINAPI) u16 {
    return @byteSwap(hostshort);
}

/// Implementation status: Partially implemented
pub fn ntohl(netlong: u32) callconv(w32cc.WINAPI) u32 {
    return @byteSwap(netlong);
}

/// Implementation status: Partially implemented
pub fn ntohs(netshort: u16) callconv(w32cc.WINAPI) u16 {
    return @byteSwap(netshort);
}

// Address conversion (manual parsing to avoid std.net on WASI)

/// Parse a dotted-decimal IPv4 address string into 4 octets.
/// Returns null if the string is not a valid IPv4 address.
fn parseIp4Manual(ip_str: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var octet_idx: usize = 0;
    var cur: u16 = 0;
    var digit_count: usize = 0;
    for (ip_str) |ch| {
        if (ch == '.') {
            if (digit_count == 0 or octet_idx >= 3 or cur > 255) return null;
            octets[octet_idx] = @intCast(cur);
            octet_idx += 1;
            cur = 0;
            digit_count = 0;
        } else if (ch >= '0' and ch <= '9') {
            cur = cur * 10 + (ch - '0');
            digit_count += 1;
            if (cur > 255) return null;
        } else return null;
    }
    if (digit_count == 0 or octet_idx != 3 or cur > 255) return null;
    octets[3] = @intCast(cur);
    return octets;
}

/// Implementation status: Partially implemented
pub fn inet_addr(cp: usize) callconv(w32cc.WINAPI) u32 {
    if (cp == 0) return 0xFFFFFFFF;
    const str = @as([*]const u8, @ptrFromInt(cp));
    const len = std.mem.findScalar(u8, str[0..256], 0) orelse return 0xFFFFFFFF;
    const ip_str = str[0..len];
    const octets = parseIp4Manual(ip_str) orelse return 0xFFFFFFFF;
    return @bitCast(octets);
}

var inet_ntoa_buf: [16]u8 = undefined;
/// Guest-side storage for inet_ntoa results. Win32 returns a pointer to a
/// single static buffer that is overwritten on every call; allocating fresh
/// raw_alloc memory per call made a guest that formats addresses in a loop
/// grow the (free-less) guest heap until allocation started failing.
var inet_ntoa_guest_buf: ?[*]u8 = null;
/// Serializes the static result buffers below (`inet_ntoa_buf`,
/// `inet_ntoa_guest_buf`, and the hostent statics): Win32 contracts them
/// as single-threaded caller-owned storage, but guest threads call
/// `inet_ntoa`/`gethostbyname` concurrently, and an unlocked format can
/// hand thread A a string thread B half-overwrote (or two lazy guest
/// allocations race and leak one). Held only across the format/copy, never
/// across the guest's later read of the returned pointer — that aliasing
/// is the documented Win32 contract, not a race this lock can fix.
var winsock_static_mutex = runtime.Mutex{};
/// Implementation status: Partially implemented
pub fn inet_ntoa(in_addr: u32) callconv(w32cc.WINAPI) [*:0]const u8 {
    const bytes: [4]u8 = @bitCast(in_addr);
    winsock_static_mutex.lock();
    defer winsock_static_mutex.unlock();
    const result = std.mem.print(&inet_ntoa_buf, "{d}.{d}.{d}.{d}", .{
        bytes[0], bytes[1], bytes[2], bytes[3],
    }) catch {
        @memcpy(inet_ntoa_buf[0..7], "0.0.0.0");
        inet_ntoa_buf[7] = 0;
        return @ptrCast(&inet_ntoa_buf);
    };
    inet_ntoa_buf[result.len] = 0;
    // On WASM, serve from one persistent guest-memory buffer so x86 code can
    // read it and repeated calls don't grow the heap.
    const shared = @import("../shared.zig");
    if (x86_memory.guest_memory != null) {
        if (inet_ntoa_guest_buf == null) {
            if (shared.raw_alloc(16)) |raw| inet_ntoa_guest_buf = @as([*]u8, @ptrCast(raw));
        }
        if (inet_ntoa_guest_buf) |p| {
            @memcpy(p[0..result.len], result);
            p[result.len] = 0;
            return @ptrCast(p);
        }
    }
    return @ptrCast(&inet_ntoa_buf);
}

// DNS / hostname resolution

// Static hostent buffer for gethostbyname/gethostbyaddr.
// Win32 hostent layout (32-bit pointers):
const WinHostent = extern struct {
    h_name: u32,
    h_aliases: u32,
    h_addrtype: i16,
    h_length: i16,
    h_addr_list: u32,
};

var hostent_buf: WinHostent = undefined;
var hostent_name_buf: [256]u8 = undefined;
var hostent_addr: u32 = 0;
var hostent_addr_ptr: u32 = 0;
var hostent_addr_list: [2]u32 = undefined;
var hostent_alias_list: [1]u32 = .{0};

/// Guest-side storage for the WASM hostent. Win32's gethostbyname returns a
/// pointer to a static buffer rebuilt per call; allocating fresh raw_alloc
/// memory per lookup grew the (free-less) guest heap by 288 bytes per call.
var hostent_guest_buf: ?[*]u8 = null;

fn fillHostent(name_str: []const u8, addr_bytes: [4]u8) usize {
    winsock_static_mutex.lock();
    defer winsock_static_mutex.unlock();
    // On WASM, build the entire hostent + data in one reused guest block
    const shared = @import("../shared.zig");
    if (x86_memory.guest_memory != null) {
        if (hostent_guest_buf == null) {
            if (shared.raw_alloc(288)) |raw| hostent_guest_buf = @as([*]u8, @ptrCast(raw));
        }
        const base = hostent_guest_buf orelse return 0;
        const base_addr: u32 = @truncate(@intFromPtr(base));

        // Copy name string at offset 16
        const stored = text_utils.truncateUtf8(name_str, 255);
        @memcpy(base[16..][0..stored.len], stored);
        base[16 + stored.len] = 0;

        // addr at offset 272
        @as(*align(1) u32, @ptrCast(base[272..276])).* = @bitCast(addr_bytes);

        // addr_list at offset 276: [ptr_to_addr, 0]
        @as(*align(1) u32, @ptrCast(base[276..280])).* = base_addr + 272;
        @as(*align(1) u32, @ptrCast(base[280..284])).* = 0;

        // alias_list at offset 284: [0]
        @as(*align(1) u32, @ptrCast(base[284..288])).* = 0;

        // hostent struct at offset 0
        const he = @as(*align(1) WinHostent, @ptrCast(base[0..16]));
        he.h_name = base_addr + 16;
        he.h_aliases = base_addr + 284;
        he.h_addrtype = AF_INET;
        he.h_length = 4;
        he.h_addr_list = base_addr + 276;

        return @intFromPtr(base);
    }

    // Native path: use static buffers
    const copy_len = @min(name_str.len, hostent_name_buf.len - 1);
    @memcpy(hostent_name_buf[0..copy_len], name_str[0..copy_len]);
    hostent_name_buf[copy_len] = 0;

    hostent_addr = @bitCast(addr_bytes);
    hostent_addr_ptr = @intCast(@intFromPtr(&hostent_addr));
    hostent_addr_list[0] = @intCast(@intFromPtr(&hostent_addr));
    hostent_addr_list[1] = 0;

    hostent_buf.h_name = @intCast(@intFromPtr(&hostent_name_buf));
    hostent_buf.h_aliases = @intCast(@intFromPtr(&hostent_alias_list));
    hostent_buf.h_addrtype = AF_INET;
    hostent_buf.h_length = 4;
    hostent_buf.h_addr_list = @intCast(@intFromPtr(&hostent_addr_list));

    return @intFromPtr(&hostent_buf);
}

/// Implementation status: Partially implemented
pub fn gethostbyname(name: usize) callconv(w32cc.WINAPI) usize {
    if (name == 0) return 0;
    const name_str = trace.c_span(name);
    if (trace.enable_tracing) trace.print("WS2_32: gethostbyname(\"{s}\")\n", .{name_str});

    // Try parsing as a dotted IP address first (works on all platforms)
    if (parseIp4Manual(name_str)) |octets| return fillHostent(name_str, octets);

    // Handle "localhost" without DNS
    if (std.mem.eql(u8, name_str, "localhost")) {
        return fillHostent("localhost", .{ 127, 0, 0, 1 });
    }

    // Real DNS resolution (native only): validate with HostName.init, then drain a bounded
    // LookupResult queue (the shape HostName.connectMany uses in std) and
    // take the first IPv4 address. WASM has no netLookup vtable entry, so
    // this stays native-only; failure returns null like the dotted-IP miss.
    if (comptime platform.is_native) {
        const io = runtime.io();
        const host_name = std.Io.net.HostName.init(name_str) catch |err| {
            @import("../../log.zig").err("WS2_32: gethostbyname('{s}'): invalid host name: {t}", .{ name_str, err });
            setWsaError(11001); // WSANO_DATA
            return 0;
        };
        var lookup_buffer: [32]std.Io.net.HostName.LookupResult = undefined;
        var lookup_queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&lookup_buffer);
        var lookup_future = io.async(std.Io.net.HostName.lookup, .{ host_name, io, &lookup_queue, .{
            .port = 0,
            .family = .ip4,
        } });
        // Cancel on every exit so an early return abandons no lookup thread.
        // A failure to cancel or join leaves that thread running past this
        // call; it owns only the stack queue above, so report it rather than
        // discarding the one signal that the abandonment did not take.
        defer lookup_future.cancel(io) catch |err| {
            @import("../../log.zig").err("gethostbyname('{s}'): DNS lookup cancel failed: {t}", .{ name_str, err });
        };
        while (lookup_queue.getOne(io)) |dns_result| {
            switch (dns_result) {
                .address => |address| if (address == .ip4) {
                    return fillHostent(name_str, address.ip4.bytes);
                },
                .canonical_name => continue,
            }
        } else |err| switch (err) {
            error.Canceled => {},
            error.Closed => lookup_future.await(io) catch |await_err| {
                @import("../../log.zig").err("WS2_32: gethostbyname('{s}'): DNS lookup failed: {t}", .{ name_str, await_err });
            },
        }
        setWsaError(11001); // WSANO_DATA
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn gethostbyaddr(addr: usize, len: i32, atype: i32) callconv(w32cc.WINAPI) usize {
    _ = atype;
    if (trace.enable_tracing) trace.print("WS2_32: gethostbyaddr\n", .{});
    if (addr == 0 or len < 4) return 0;
    const ip_bytes = @as(*const [4]u8, @ptrFromInt(addr));
    return fillHostent("unknown", ip_bytes.*);
}

/// Implementation status: Partially implemented
pub fn gethostname(name: usize, namelen: i32) callconv(w32cc.WINAPI) i32 {
    if (name != 0 and namelen > 0) {
        const hostname = "localhost";
        const buf = @as([*]u8, @ptrFromInt(name));
        const copy_len = @min(hostname.len, @as(usize, @intCast(namelen)) - 1);
        @memcpy(buf[0..copy_len], hostname[0..copy_len]);
        buf[copy_len] = 0;
    }
    return 0;
}

// Helpers

/// Translate Win32 SOL_SOCKET (0xFFFF) to POSIX SOL.SOCKET.
fn translateSockLevel(level: i32) i32 {
    return if (level == 0xFFFF) linux.SOL.SOCKET else level;
}

/// Translate Win32 socket option names to Linux equivalents.
/// Win32 SOL_SOCKET-level option values differ from Linux x86.
fn translateSockOpt(level: i32, optname: i32) u32 {
    if (level == linux.SOL.SOCKET) {
        return switch (@as(u32, @bitCast(optname))) {
            0x0004 => std.posix.SO.REUSEADDR,
            0x0008 => std.posix.SO.KEEPALIVE,
            0x0020 => std.posix.SO.BROADCAST,
            0x0080 => std.posix.SO.LINGER,
            0x1001 => std.posix.SO.SNDBUF,
            0x1002 => std.posix.SO.RCVBUF,
            0x1007 => std.posix.SO.ERROR,
            0x1008 => std.posix.SO.TYPE,
            else => @bitCast(optname),
        };
    }
    // IPPROTO_TCP level: TCP_NODELAY = 1 on both platforms
    return @bitCast(optname);
}

// Tests

const testing = std.testing;

test "a guest fd_set cannot claim more entries than the fd_array holds" {
    // A caller-supplied fd_count is the loop bound over fd_array; an
    // unbounded one walks off the end of the caller's buffer.
    const set = try testing.allocator.alignedAlloc(u8, .@"4", 4 + 4 * fd_setsize);
    defer testing.allocator.free(set);
    @memset(set, 0);
    const count_ptr: *align(4) u32 = @ptrCast(set.ptr);
    const arr: [*]u32 = @ptrCast(set[4..]);

    for ([_]u32{ 0, 1, fd_setsize }) |count| {
        count_ptr.* = count;
        try testing.expectEqual(count, clampFdCount(@intFromPtr(set.ptr)));
    }
    for ([_]u32{ fd_setsize + 1, 4096, std.math.maxInt(u32) }) |count| {
        count_ptr.* = count;
        try testing.expectEqual(fd_setsize, clampFdCount(@intFromPtr(set.ptr)));
    }
    // The clamp has to cover the whole read, not just the first element.
    for (0..fd_setsize) |i| arr[i] = 3;
    try testing.expectEqual(@as(u32, 3), arr[fd_setsize - 1]);
}

test "select under a virtual clock charges its timeout without blocking" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    // One pipe read end with nothing written: select must time out on the
    // simulated clock (advancing exactly the requested 25ms) instead of
    // spending real time in poll. A socketpair is never readable until its
    // peer sends, unlike an unbound/listen socket (POLLERR/readable at once).
    const linux2 = std.os.linux;
    var fds: [2]i32 = undefined;
    if (linux2.socketpair(linux2.AF.UNIX, linux2.SOCK.STREAM, 0, &fds) != 0) return error.SkipZigTest;
    const fd: i32 = fds[0];
    defer _ = linux2.close(fds[0]);
    defer _ = linux2.close(fds[1]);

    var read_set: [4 + fd_setsize]u32 = @splat(0);
    read_set[0] = 1;
    read_set[1] = @bitCast(@as(u32, @intCast(fd)));
    const tv = TimeVal{ .tv_sec = 0, .tv_usec = 25_000 };
    try std.testing.expectEqual(@as(i32, 0), select(0, @intFromPtr(&read_set), 0, 0, @intFromPtr(&tv)));
    try std.testing.expectEqual(@as(i128, 25 * std.time.ns_per_ms), clock.now_ns - 1_700_000_000_000_000_000);
}

test "select on the host clock waits its timeout once" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const fd: linux.fd_t = @intCast(linux.eventfd(0, 0));
    defer _ = linux.close(fd);
    var set = extern struct { count: u32, sockets: [fd_setsize]u32 }{ .count = 1, .sockets = @splat(0) };
    set.sockets[0] = @intCast(fdToSocket(fd));
    const tv = TimeVal{ .tv_sec = 0, .tv_usec = 300_000 };

    const before = runtime.hostMonoNanoTimestamp();
    try std.testing.expectEqual(@as(i32, 0), select(0, @intFromPtr(&set), 0, 0, @intFromPtr(&tv)));
    const waited = runtime.hostMonoNanoTimestamp() - before;
    try std.testing.expectEqual(@as(u32, 0), set.count);
    try std.testing.expect(waited >= 300 * std.time.ns_per_ms);
    try std.testing.expect(waited < 600 * std.time.ns_per_ms);
}

test "select timeout rounds microseconds up to whole milliseconds" {
    // poll(2) takes milliseconds: truncating here would turn a sub-millisecond
    // wait into a non-blocking poll and a 1.5s wait into 1s.
    try testing.expectEqual(@as(?i32, 1), timevalToPollMs(0, 1));
    try testing.expectEqual(@as(?i32, 1), timevalToPollMs(0, 999));
    try testing.expectEqual(@as(?i32, 1), timevalToPollMs(0, 1000));
    try testing.expectEqual(@as(?i32, 2), timevalToPollMs(0, 1001));
    try testing.expectEqual(@as(?i32, 1500), timevalToPollMs(1, 500_000));
    try testing.expectEqual(@as(?i32, 60_000), timevalToPollMs(60, 0));
    // A zeroed timeval is a poll, not an infinite wait.
    try testing.expectEqual(@as(?i32, 0), timevalToPollMs(0, 0));
    // Winsock's INFINITE sentinel and any other negative member wait forever,
    // which poll(2) spells as -1. Reading it as a zero timeout would make a
    // blocking select return immediately.
    try testing.expectEqual(@as(?i32, null), timevalToPollMs(0, -1));
    try testing.expectEqual(@as(?i32, null), timevalToPollMs(-1, 0));
    try testing.expectEqual(@as(?i32, null), timevalToPollMs(0, -5));
    // An out-of-range microsecond field carries into the milliseconds.
    try testing.expectEqual(@as(?i32, 1500), timevalToPollMs(0, 1_500_000));
}

test "select timeout never exceeds what poll(2) can express" {
    try testing.expectEqual(@as(?i32, std.math.maxInt(i32)), timevalToPollMs(std.math.maxInt(i32), 0));
}

test "timeval to nanoseconds conversion keeps microseconds exact" {
    try testing.expectEqual(@as(u64, 0), timevalToNs(0, 0));
    try testing.expectEqual(@as(u64, std.time.ns_per_ms), timevalToNs(0, 1000));
    try testing.expectEqual(@as(u64, 1500 * std.time.ns_per_ms), timevalToNs(1, 500_000));
    // Sub-millisecond waits keep their exact microsecond value instead of
    // rounding up to a whole millisecond.
    try testing.expectEqual(@as(u64, std.time.ns_per_us), timevalToNs(0, 1));
    try testing.expectEqual(@as(u64, 999 * std.time.ns_per_us), timevalToNs(0, 999));
    try testing.expectEqual(@as(u64, 1500 * std.time.ns_per_ms), timevalToNs(0, 1_500_000));
    // An INFINITE timeval has no finite duration to sleep for.
    try testing.expectEqual(@as(u64, 0), timevalToNs(-1, 0));
    try testing.expectEqual(@as(u64, 0), timevalToNs(0, -1));
}

test "initIp4 stores the address in network byte order on any host" {
    const expected: u32 = 0xC0A8_0001;
    try testing.expectEqual(expected, SockAddrInet.initIp4(.{ 192, 168, 0, 1 }, 80).addr);
}

test "a failing socket call records a code WSAGetLastError reports" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved = getWsaError();
    defer setWsaError(saved);

    // A descriptor that is not a socket, given a well-formed address so the
    // host syscall is what fails: the guest must be able to read why rather
    // than seeing a bare SOCKET_ERROR.
    var sa: WinSockAddrIn = .{
        .sin_family = @intCast(AF_INET),
        .sin_port = std.mem.nativeToBig(u16, 80),
        .sin_addr = @bitCast([_]u8{ 127, 0, 0, 1 }),
        .sin_zero = @as([8]u8, @splat(0)),
    };
    try testing.expectEqual(SOCKET_ERROR, connect(0xFFFF, @intFromPtr(&sa), @sizeOf(WinSockAddrIn)));
    // Pin the exact code: fd 65535 is not open sockets, so connect(2) fails
    // EBADF and the guest must read WSAEBADF (10009). Comparing against
    // wsaCodeFromErrno instead would pass for any errno, including a wrong
    // mapping, because it recomputes the expected value with the production
    // code under test.
    try testing.expectEqual(WSAEBADF, stub_WSAGetLastError());
}

test "a bad argument reports WSAEINVAL rather than a host code" {
    const saved = getWsaError();
    defer setWsaError(saved);

    try testing.expectEqual(SOCKET_ERROR, getsockopt(0, 0, 0, 0, 0));
    try testing.expectEqual(WSAEINVAL, stub_WSAGetLastError());
}

test "an unmapped host errno still reports a failure code" {
    // An errno with no Winsock equivalent must not read back as 0, which a
    // guest would take as "no error".
    // The documented fallback is WSAEOPNOTSUPP (10045): an unmapped errno
    // such as ERANGE must read back as exactly that, not merely nonzero --
    // a wrong-but-nonzero code still misleads the guest about the failure.
    try testing.expectEqual(@as(i32, 10045), wsaCodeFromErrno(.RANGE));
    try testing.expectEqual(WSAEOPNOTSUPP, wsaCodeFromErrno(.RANGE));
    // A mapped errno keeps its own Winsock code, so the fallback does not
    // swallow cases the table does cover.
    try testing.expectEqual(WSAEINVAL, wsaCodeFromErrno(.INVAL));
    try testing.expectEqual(WSAECONNREFUSED, wsaCodeFromErrno(.CONNREFUSED));
}

test "WSASetLastError round-trips through WSAGetLastError" {
    const saved = getWsaError();
    defer setWsaError(saved);

    stub_WSASetLastError(WSAETIMEDOUT);
    try testing.expectEqual(WSAETIMEDOUT, stub_WSAGetLastError());
}
