const std = @import("std");
const shared = @import("../shared.zig");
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
const WSAEINVAL: i32 = 10022;
const WSAEMFILE: i32 = 10024;
const WSAEWOULDBLOCK: i32 = 10035;
const WSAEALREADY: i32 = 10037;
const WSAENOTSOCK: i32 = 10038;
const WSAEMSGSIZE: i32 = 10040;
const WSAENOPROTOOPT: i32 = 10042;
const WSAEPROTONOSUPPORT: i32 = 10043;
pub const WSAEOPNOTSUPP: i32 = 10045;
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
const WSAESHUTDOWN: i32 = 10058;
const WSAETIMEDOUT: i32 = 10060;
const WSAECONNREFUSED: i32 = 10061;
const WSAEHOSTDOWN: i32 = 10064;
const WSAEHOSTUNREACH: i32 = 10065;
const WSAHOST_NOT_FOUND: i32 = 11001;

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
        .BADF => WSAENOTSOCK,
        .FAULT => WSAEFAULT,
        .INVAL => WSAEINVAL,
        .MFILE, .NFILE => WSAEMFILE,
        .NOBUFS => WSAENOBUFS,
        // Winsock reports a pending non-blocking connect like any other
        // operation that would block.
        .AGAIN, .INPROGRESS => WSAEWOULDBLOCK,
        .ALREADY => WSAEALREADY,
        .MSGSIZE => WSAEMSGSIZE,
        .NOPROTOOPT => WSAENOPROTOOPT,
        .PROTONOSUPPORT => WSAEPROTONOSUPPORT,
        .PIPE => WSAESHUTDOWN,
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

// Win32 Winsock address family constants (same as POSIX for AF_INET)
const AF_INET: i32 = 2;

/// Winsock's sockaddr_in is laid out like the host's: port and address in
/// network byte order.
const SockaddrIn = linux.sockaddr.in;

// Helpers: convert between native fd and guest SOCKET handle

/// On native, SOCKET values are the raw posix fd cast to usize.
inline fn socketToFd(s: usize) if (platform.is_native) i32 else void {
    if (comptime !platform.is_native) return {};
    // A SOCKET is a 32-bit guest value; INVALID_SOCKET arrives as 0xFFFFFFFF.
    return @bitCast(@as(u32, @truncate(s)));
}

inline fn fdToSocket(fd: if (platform.is_native) i32 else void) usize {
    if (comptime !platform.is_native) return 0;
    return @as(usize, @bitCast(@as(isize, fd)));
}

/// The IPv4 address a guest passes in, or null once the error is recorded.
fn guestSockaddr(name: usize, namelen: i32) ?*const linux.sockaddr {
    if (name == 0 or namelen < @sizeOf(SockaddrIn)) {
        setWsaError(WSAEFAULT);
        return null;
    }
    if (@as(*align(1) const u16, @ptrFromInt(name)).* != AF_INET) { // only IPv4 for Win2K era
        setWsaError(WSAEAFNOSUPPORT);
        return null;
    }
    return @ptrFromInt(name);
}

/// An address the host fills in for the guest.
const AddressOut = struct {
    host: SockaddrIn = .{ .family = linux.AF.UNSPEC, .port = 0, .addr = 0 },
    len: linux.socklen_t = @sizeOf(SockaddrIn),

    /// False, with the error recorded, when the guest's buffer cannot hold
    /// the address. A null `name` or `namelen` asks for none.
    fn fits(name: usize, namelen: usize) bool {
        if (name == 0 or namelen == 0 or @as(*align(1) const i32, @ptrFromInt(namelen)).* >= @sizeOf(SockaddrIn)) return true;
        setWsaError(WSAEFAULT);
        return false;
    }

    fn any(self: *AddressOut) *linux.sockaddr {
        return @ptrCast(&self.host);
    }

    fn store(self: *const AddressOut, name: usize, namelen: usize) void {
        if (name == 0 or namelen == 0 or self.host.family != linux.AF.INET) return;
        @as(*align(1) SockaddrIn, @ptrFromInt(name)).* = self.host;
        @as(*align(1) i32, @ptrFromInt(namelen)).* = @sizeOf(SockaddrIn);
    }
};

/// Winsock stub implementations (all pub, shared with wsock32)
/// Implementation status: Partially implemented
pub fn WSAStartup(wVersionRequired: u16, lpWSAData: usize) callconv(w32cc.WINAPI) i32 {
    _ = wVersionRequired;
    if (trace.enable_tracing) trace.print("WS2_32: WSAStartup\n", .{});
    if (lpWSAData != 0) {
        const wsa = @as(*align(1) w32.WSADATA, @ptrFromInt(trace.addr(lpWSAData)));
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
        const addr = guestSockaddr(name, namelen) orelse return SOCKET_ERROR;
        _ = hostResult("bind", linux.bind(socketToFd(s), addr, @sizeOf(SockaddrIn))) orelse return SOCKET_ERROR;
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
        if (!AddressOut.fits(addr, addrlen)) return INVALID_SOCKET;
        var peer: AddressOut = .{};
        const new_fd: i32 = @intCast(hostResult("accept", linux.accept4(socketToFd(s), peer.any(), &peer.len, linux.SOCK.CLOEXEC)) orelse return INVALID_SOCKET);
        peer.store(addr, addrlen);
        if (trace.enable_tracing) trace.print("WS2_32: accept => fd {d}\n", .{new_fd});
        return fdToSocket(new_fd);
    }
    return wsaFailSocket(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn connect(s: usize, name: usize, namelen: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WS2_32: connect(s={d})\n", .{s});
    if (comptime platform.is_native) {
        const addr = guestSockaddr(name, namelen) orelse return SOCKET_ERROR;
        _ = hostResult("connect", linux.connect(socketToFd(s), addr, @sizeOf(SockaddrIn))) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// The guest's send/recv buffer, or null once the error is recorded. A zero
/// length is valid: it sends or takes an empty datagram.
fn guestBuffer(buf: usize, len: i32) ?[]u8 {
    if (len == 0) return &.{};
    if (buf == 0 or len < 0) {
        setWsaError(if (len < 0) WSAEINVAL else WSAEFAULT);
        return null;
    }
    return @as([*]u8, @ptrFromInt(buf))[0..@intCast(len)];
}

/// Winsock reports a closed connection through the return value; the host's
/// SIGPIPE would end the process instead.
fn sendFlags(flags: i32) u32 {
    return @as(u32, @bitCast(flags)) | linux.MSG.NOSIGNAL;
}

/// Implementation status: Partially implemented
pub fn send(s: usize, buf: usize, len: i32, flags: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        const data = guestBuffer(buf, len) orelse return SOCKET_ERROR;
        const sent = hostResult("send", linux.sendto(socketToFd(s), data.ptr, data.len, sendFlags(flags), null, 0)) orelse return SOCKET_ERROR;
        return @intCast(sent);
    }
    // Reporting `len` bytes sent would tell the guest its data reached the
    // network when nothing was transmitted, so the caller loses it silently.
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn sendto(s: usize, buf: usize, len: i32, flags: i32, to: usize, tolen: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        const data = guestBuffer(buf, len) orelse return SOCKET_ERROR;
        const dest_len: linux.socklen_t = if (to != 0) @bitCast(tolen) else 0;
        const sent = hostResult("sendto", linux.sendto(socketToFd(s), data.ptr, data.len, sendFlags(flags), @ptrFromInt(to), dest_len)) orelse return SOCKET_ERROR;
        return @intCast(sent);
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn recv(s: usize, buf: usize, len: i32, flags: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        const buffer = guestBuffer(buf, len) orelse return SOCKET_ERROR;
        const received = hostResult("recv", linux.recvfrom(socketToFd(s), buffer.ptr, buffer.len, @bitCast(flags), null, null)) orelse return SOCKET_ERROR;
        return @intCast(received);
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn recvfrom(s: usize, buf: usize, len: i32, flags: i32, from: usize, fromlen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        const buffer = guestBuffer(buf, len) orelse return SOCKET_ERROR;
        if (!AddressOut.fits(from, fromlen)) return SOCKET_ERROR;
        var source: AddressOut = .{};
        const received = hostResult("recvfrom", linux.recvfrom(socketToFd(s), buffer.ptr, buffer.len, @bitCast(flags), source.any(), &source.len)) orelse return SOCKET_ERROR;
        source.store(from, fromlen);
        return @intCast(received);
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn closesocket(s: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WS2_32: closesocket(s={d})\n", .{s});
    if (comptime platform.is_native) {
        _ = hostResult("closesocket", linux.close(socketToFd(s))) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Stub
pub fn stub_shutdown(s: usize, how: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        // Win32 SD_RECEIVE=0, SD_SEND=1, SD_BOTH=2 — same as POSIX SHUT_*
        _ = hostResult("shutdown", linux.shutdown(socketToFd(s), how)) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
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
    const count = @as(*align(1) const u32, @ptrFromInt(set)).*;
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
        const tv: ?*align(1) const TimeVal = if (timeout != 0) @ptrFromInt(timeout) else null;
        const timeout_ns = if (tv) |t| timevalToNs(t.tv_sec, t.tv_usec) else 0;

        var pollfds: [3 * fd_setsize]std.posix.pollfd = undefined;
        var n_poll: usize = 0;
        for (sets) |set| {
            if (set.addr == 0) continue;
            for (0..clampFdCount(set.addr)) |i| {
                const sockets: [*]align(1) const u32 = @ptrFromInt(set.addr + 4);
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
            const count: *align(1) u32 = @ptrFromInt(set.addr);
            const sockets: [*]align(1) u32 = @ptrFromInt(set.addr + 4);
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
    return wsaFail(WSAENOTSOCK);
}

/// Winsock's LINGER holds two u_shorts where the host's `linger` has two ints.
const WinLinger = packed struct(u32) { onoff: u16, linger: u16 };

/// Implementation status: Partially implemented
pub fn setsockopt(s: usize, level: i32, optname: i32, optval: usize, optlen: i32) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        const value: []const u8 = guestBuffer(optval, optlen) orelse return SOCKET_ERROR;
        const native_level = translateSockLevel(level);
        const native_optname = translateSockOpt(native_level, optname);
        var host_value: HostOption = undefined;
        const host_bytes: []const u8 = switch (hostOptionKind(native_level, native_optname)) {
            .same => value,
            .linger => blk: {
                if (value.len < @sizeOf(WinLinger)) return wsaFail(WSAEFAULT);
                const guest = std.mem.bytesToValue(WinLinger, value[0..@sizeOf(WinLinger)]);
                host_value = .{ .linger = .{ .onoff = guest.onoff, .linger = guest.linger } };
                break :blk std.mem.asBytes(&host_value.linger);
            },
            .milliseconds => blk: {
                if (value.len < 4) return wsaFail(WSAEFAULT);
                const ms = std.mem.readInt(u32, value[0..4], .little);
                host_value = .{ .timeval = .{ .sec = @intCast(ms / 1000), .usec = @intCast(ms % 1000 * 1000) } };
                break :blk std.mem.asBytes(&host_value.timeval);
            },
            .errno => return wsaFail(WSAENOPROTOOPT),
        };
        _ = hostResult("setsockopt", linux.setsockopt(socketToFd(s), native_level, native_optname, host_bytes.ptr, @intCast(host_bytes.len))) orelse return SOCKET_ERROR;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn getsockopt(s: usize, level: i32, optname: i32, optval: usize, optlen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (optval == 0 or optlen == 0) return wsaFail(WSAEINVAL);
        const guest_len = @as(*align(1) u32, @ptrFromInt(optlen));
        const native_level = translateSockLevel(level);
        const native_optname = translateSockOpt(native_level, optname);
        const kind = hostOptionKind(native_level, native_optname);
        if (kind == .same) {
            var host_len: linux.socklen_t = guest_len.*;
            _ = hostResult("getsockopt", linux.getsockopt(socketToFd(s), native_level, native_optname, @ptrFromInt(optval), &host_len)) orelse return SOCKET_ERROR;
            guest_len.* = host_len;
            return 0;
        }
        if (guest_len.* < 4) return wsaFail(WSAEFAULT);
        var host_value: HostOption = undefined;
        var host_len: linux.socklen_t = @sizeOf(HostOption);
        _ = hostResult("getsockopt", linux.getsockopt(socketToFd(s), native_level, native_optname, @ptrCast(&host_value), &host_len)) orelse return SOCKET_ERROR;
        const value: u32 = switch (kind) {
            .same => unreachable,
            .linger => @bitCast(WinLinger{ .onoff = @intFromBool(host_value.linger.onoff != 0), .linger = @truncate(@as(u32, @bitCast(host_value.linger.linger))) }),
            .milliseconds => @truncate(@as(u64, @intCast(host_value.timeval.sec)) * 1000 + @as(u64, @intCast(host_value.timeval.usec)) / 1000),
            // SO_ERROR reads and clears the pending error; the guest compares
            // it with Winsock codes.
            .errno => if (host_value.errno == 0) 0 else @bitCast(wsaCodeFromErrno(@fromBackingInt(@intCast(host_value.errno)))),
        };
        @as(*align(1) u32, @ptrFromInt(optval)).* = value;
        guest_len.* = 4;
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn ioctlsocket(s: usize, cmd: i32, argp: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (argp == 0) return wsaFail(WSAEFAULT);
        const arg = @as(*align(1) u32, @ptrFromInt(argp));
        switch (@as(u32, @bitCast(cmd))) {
            0x8004667E => { // FIONBIO
                const cur = hostResult(null, linux.fcntl(socketToFd(s), linux.F.GETFL, 0)) orelse return SOCKET_ERROR;
                const nonblock = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
                const new_flags = if (arg.* != 0) cur | nonblock else cur & ~nonblock;
                _ = hostResult(null, linux.fcntl(socketToFd(s), linux.F.SETFL, new_flags)) orelse return SOCKET_ERROR;
            },
            0x4004667F => { // FIONREAD
                var available: c_int = 0;
                _ = hostResult(null, linux.ioctl(socketToFd(s), linux.T.FIONREAD, @intFromPtr(&available))) orelse return SOCKET_ERROR;
                arg.* = @bitCast(available);
            },
            else => return wsaFail(WSAEINVAL),
        }
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn getpeername(s: usize, name: usize, namelen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (name == 0 or namelen == 0) return wsaFail(WSAEFAULT);
        if (!AddressOut.fits(name, namelen)) return SOCKET_ERROR;
        var addr: AddressOut = .{};
        _ = hostResult(null, linux.getpeername(socketToFd(s), addr.any(), &addr.len)) orelse return SOCKET_ERROR;
        addr.store(name, namelen);
        return 0;
    }
    return wsaFail(WSAENOTSOCK);
}

/// Implementation status: Partially implemented
pub fn getsockname(s: usize, name: usize, namelen: usize) callconv(w32cc.WINAPI) i32 {
    if (comptime platform.is_native) {
        if (name == 0 or namelen == 0) return wsaFail(WSAEFAULT);
        if (!AddressOut.fits(name, namelen)) return SOCKET_ERROR;
        var addr: AddressOut = .{};
        _ = hostResult(null, linux.getsockname(socketToFd(s), addr.any(), &addr.len)) orelse return SOCKET_ERROR;
        addr.store(name, namelen);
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

/// The bytes, in network order, of an address in the Internet's dot notation:
/// one to four numbers, decimal, octal (0) or hexadecimal (0x), of which the
/// last one fills the bytes that remain. Null for anything else.
fn parseIp4(text: []const u8) ?[4]u8 {
    var value: u32 = 0;
    var index: u5 = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| : (index += 1) {
        if (index == 4 or part.len == 0 or !std.ascii.isDigit(part[0])) return null;
        if (std.mem.findScalar(u8, part, '_') != null) return null; // parseInt skips it
        const base: u8 = if (part[0] != '0' or part.len == 1) 10 else if (part[1] | 0x20 == 'x') 16 else 8;
        const number = std.fmt.parseInt(u32, if (base == 16) part[2..] else part, base) catch return null;
        const bits: u6 = if (parts.index == null) 32 - @as(u6, index) * 8 else 8;
        if (number >> @intCast(bits - 1) > 1) return null;
        value |= if (parts.index == null) number else number << (24 - index * 8);
    }
    return std.mem.toBytes(std.mem.nativeToBig(u32, value));
}

/// Implementation status: Partially implemented
pub fn inet_addr(cp: usize) callconv(w32cc.WINAPI) u32 {
    const octets = parseIp4(trace.c_span(cp)) orelse return 0xFFFFFFFF; // INADDR_NONE
    return @bitCast(octets);
}

/// The Winsock 1.1 fd_set: only the first `count` sockets are members.
const FdSet = extern struct { count: u32, sockets: [fd_setsize]u32 };

/// Backs the FD_ISSET macro.
/// Implementation status: Fully implemented
pub fn __WSAFDIsSet(s: usize, set: usize) callconv(w32cc.WINAPI) i32 {
    if (set == 0) return 0;
    const members = @as(*align(1) const FdSet, @ptrFromInt(trace.addr(set)));
    for (members.sockets[0..@min(members.count, fd_setsize)]) |member| {
        if (member == @as(u32, @truncate(s))) return 1;
    }
    return 0;
}

/// The results Winsock keeps in static storage and overwrites on every call: the
/// inet_ntoa string, and a hostent with what it points to.
const StaticResults = extern struct {
    // The Win32 hostent, with 32-bit pointers.
    h_name: u32,
    h_aliases: u32,
    h_addrtype: i16,
    h_length: i16,
    h_addr_list: u32,

    addresses: [2]u32,
    aliases: u32,
    address: [4]u8,
    name: [256]u8,
    dotted: [16]u8,
};
/// One block of the guest's heap, so that repeated calls do not grow it.
var static_results: ?*StaticResults = null;
/// Serializes the writes to `static_results`: guest threads call `inet_ntoa` and
/// `gethostbyname` concurrently. Held only across the format or copy, never
/// across the guest's later read of the returned pointer: that aliasing is the
/// documented Win32 contract, not a race this lock can fix.
var winsock_static_mutex = runtime.Mutex{};

/// The block, for callers holding the mutex.
fn staticResults() ?*StaticResults {
    if (static_results == null) {
        const memory = shared.raw_alloc(@sizeOf(StaticResults)) orelse {
            setWsaError(WSAENOBUFS);
            return null;
        };
        static_results = @ptrCast(@alignCast(memory));
    }
    return static_results;
}

/// Implementation status: Fully implemented
pub fn inet_ntoa(in_addr: u32) callconv(w32cc.WINAPI) usize {
    const bytes: [4]u8 = @bitCast(in_addr);
    winsock_static_mutex.lock();
    defer winsock_static_mutex.unlock();
    const results = staticResults() orelse return 0;
    _ = std.mem.print(&results.dotted, "{d}.{d}.{d}.{d}\x00", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch unreachable; // 16 bytes hold every address
    return shared.hostToGuest(@intFromPtr(&results.dotted));
}

// DNS / hostname resolution

fn fillHostent(name: []const u8, address: [4]u8) usize {
    winsock_static_mutex.lock();
    defer winsock_static_mutex.unlock();
    const results = staticResults() orelse return 0;
    const base: u32 = @intCast(shared.hostToGuest(@intFromPtr(results)));
    results.h_name = base + @offsetOf(StaticResults, "name");
    results.h_aliases = base + @offsetOf(StaticResults, "aliases");
    results.h_addrtype = AF_INET;
    results.h_length = 4;
    results.h_addr_list = base + @offsetOf(StaticResults, "addresses");
    results.addresses = .{ base + @offsetOf(StaticResults, "address"), 0 };
    results.aliases = 0;
    results.address = address;
    const stored = text_utils.truncateUtf8(name, results.name.len - 1);
    @memcpy(results.name[0..stored.len], stored);
    results.name[stored.len] = 0;
    return base;
}

/// Implementation status: Partially implemented
pub fn gethostbyname(name: usize) callconv(w32cc.WINAPI) usize {
    if (name == 0) return 0;
    const name_str = trace.c_span(name);
    if (trace.enable_tracing) trace.print("WS2_32: gethostbyname(\"{s}\")\n", .{name_str});

    // Try parsing as a dotted IP address first (works on all platforms)
    if (parseIp4(name_str)) |octets| return fillHostent(name_str, octets);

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
            setWsaError(WSAHOST_NOT_FOUND);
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
    }
    setWsaError(WSAHOST_NOT_FOUND);
    return 0;
}

/// Implementation status: Partially implemented
pub fn gethostbyaddr(addr: usize, len: i32, atype: i32) callconv(w32cc.WINAPI) usize {
    _ = atype;
    if (trace.enable_tracing) trace.print("WS2_32: gethostbyaddr\n", .{});
    if (addr == 0 or len < 4) return 0;
    const ip_bytes = @as(*const [4]u8, @ptrFromInt(trace.addr(addr)));
    return fillHostent("unknown", ip_bytes.*);
}

/// Implementation status: Partially implemented
pub fn gethostname(name: usize, namelen: i32) callconv(w32cc.WINAPI) i32 {
    const hostname = "localhost";
    if (name == 0 or namelen <= hostname.len) return wsaFail(WSAEFAULT);
    @as(*[hostname.len:0]u8, @ptrFromInt(trace.addr(name))).* = hostname.*;
    return 0;
}

// Helpers

/// Translate Win32 SOL_SOCKET (0xFFFF) to POSIX SOL.SOCKET.
fn translateSockLevel(level: i32) i32 {
    return if (level == 0xFFFF) linux.SOL.SOCKET else level;
}

/// The host refuses this option as it does every unknown one (ENOPROTOOPT).
const unknown_option = 0xFFFF;

/// Translate Win32 socket option names to Linux equivalents, which differ at
/// the SOL_SOCKET and IPPROTO_IP levels.
fn translateSockOpt(level: i32, optname: i32) u32 {
    if (level == linux.SOL.SOCKET) {
        return switch (@as(u32, @bitCast(optname))) {
            0x0004 => std.posix.SO.REUSEADDR,
            0x0008 => std.posix.SO.KEEPALIVE,
            0x0020 => std.posix.SO.BROADCAST,
            0x0080 => std.posix.SO.LINGER,
            0x0001 => std.posix.SO.DEBUG,
            0x0002 => std.posix.SO.ACCEPTCONN,
            0x0010 => std.posix.SO.DONTROUTE,
            0x0100 => std.posix.SO.OOBINLINE,
            0x1001 => std.posix.SO.SNDBUF,
            0x1002 => std.posix.SO.RCVBUF,
            0x1005 => std.posix.SO.SNDTIMEO,
            0x1006 => std.posix.SO.RCVTIMEO,
            0x1007 => std.posix.SO.ERROR,
            0x1008 => std.posix.SO.TYPE,
            else => unknown_option,
        };
    }
    if (level == linux.IPPROTO.IP) {
        return switch (optname) {
            1 => linux.IP.OPTIONS,
            2 => linux.IP.HDRINCL,
            3 => linux.IP.TOS,
            4 => linux.IP.TTL,
            // Winsock 1.1 joined and left a group with 5 and 6.
            5, 12 => linux.IP.ADD_MEMBERSHIP,
            6, 13 => linux.IP.DROP_MEMBERSHIP,
            9 => linux.IP.MULTICAST_IF,
            10 => linux.IP.MULTICAST_TTL,
            11 => linux.IP.MULTICAST_LOOP,
            else => unknown_option,
        };
    }
    // IPPROTO_TCP level: TCP_NODELAY = 1 on both platforms
    return @bitCast(optname);
}

/// A socket option whose host value differs from the guest's.
const HostOption = extern union { linger: linux.linger, timeval: linux.timeval, errno: i32 };

/// How a guest's option value relates to the host's.
fn hostOptionKind(native_level: i32, native_optname: u32) enum { same, linger, milliseconds, errno } {
    if (native_level != linux.SOL.SOCKET) return .same;
    return switch (native_optname) {
        std.posix.SO.LINGER => .linger,
        std.posix.SO.SNDTIMEO, std.posix.SO.RCVTIMEO => .milliseconds,
        std.posix.SO.ERROR => .errno,
        else => .same,
    };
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

/// A bound loopback socket and the address the guest reads back for it.
fn loopbackSocket(sock_type: i32) !struct { usize, SockaddrIn } {
    const s = socket(AF_INET, sock_type, 0);
    if (s == INVALID_SOCKET) return error.SkipZigTest;
    var any_port: SockaddrIn = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (bind(s, @intFromPtr(&any_port), @sizeOf(SockaddrIn)) != 0) return error.SkipZigTest;
    var bound: SockaddrIn = undefined;
    var len: i32 = @sizeOf(SockaddrIn);
    try testing.expectEqual(@as(i32, 0), getsockname(s, @intFromPtr(&bound), @intFromPtr(&len)));
    return .{ s, bound };
}

fn expectLoopback(addr: SockaddrIn, port: u16) !void {
    try testing.expectEqual(@as(u16, @intCast(AF_INET)), addr.family);
    // in_addr holds the octets in network byte order: first octet first.
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, std.mem.asBytes(&addr.addr));
    try testing.expectEqual(port, addr.port);
}

test "socket calls carry addresses in network byte order on any host" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const listener, const listen_addr = try loopbackSocket(linux.SOCK.STREAM);
    defer _ = closesocket(listener);
    try expectLoopback(listen_addr, listen_addr.port);
    try testing.expect(listen_addr.port != 0);
    try testing.expectEqual(@as(i32, 0), listen(listener, 1));

    const client = socket(AF_INET, linux.SOCK.STREAM, 0);
    defer _ = closesocket(client);
    try testing.expectEqual(@as(i32, 0), connect(client, @intFromPtr(&listen_addr), @sizeOf(SockaddrIn)));
    var client_addr: SockaddrIn = undefined;
    var len: i32 = @sizeOf(SockaddrIn);
    try testing.expectEqual(@as(i32, 0), getsockname(client, @intFromPtr(&client_addr), @intFromPtr(&len)));

    var short: i32 = @sizeOf(SockaddrIn) - 1;
    var peer: SockaddrIn = undefined;
    try testing.expectEqual(INVALID_SOCKET, accept(listener, @intFromPtr(&peer), @intFromPtr(&short)));
    try testing.expectEqual(WSAEFAULT, stub_WSAGetLastError());
    len = 64;
    const server = accept(listener, @intFromPtr(&peer), @intFromPtr(&len));
    defer _ = closesocket(server);
    try testing.expectEqual(@as(i32, @sizeOf(SockaddrIn)), len);
    try expectLoopback(peer, client_addr.port);

    var remote: SockaddrIn = undefined;
    try testing.expectEqual(@as(i32, 0), getpeername(client, @intFromPtr(&remote), @intFromPtr(&len)));
    try expectLoopback(remote, listen_addr.port);
}

test "recvfrom reports the sender and an empty datagram" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const receiver, const to = try loopbackSocket(linux.SOCK.DGRAM);
    defer _ = closesocket(receiver);
    const sender, const from = try loopbackSocket(linux.SOCK.DGRAM);
    defer _ = closesocket(sender);

    try testing.expectEqual(@as(i32, 2), sendto(sender, @intFromPtr("hi"), 2, 0, @intFromPtr(&to), @sizeOf(SockaddrIn)));
    try testing.expectEqual(@as(i32, 0), sendto(sender, 0, 0, 0, @intFromPtr(&to), @sizeOf(SockaddrIn)));
    var pending: u32 = 0;
    try testing.expectEqual(@as(i32, 0), ioctlsocket(receiver, 0x4004667F, @intFromPtr(&pending)));
    try testing.expectEqual(@as(u32, 2), pending);
    var buf: [8]u8 = undefined;
    var source: SockaddrIn = undefined;
    var len: i32 = @sizeOf(SockaddrIn);
    try testing.expectEqual(@as(i32, 2), recvfrom(receiver, @intFromPtr(&buf), buf.len, 0, @intFromPtr(&source), @intFromPtr(&len)));
    try testing.expectEqualStrings("hi", buf[0..2]);
    try expectLoopback(source, from.port);
    try testing.expectEqual(@as(i32, 0), recvfrom(receiver, @intFromPtr(&buf), buf.len, 0, 0, 0));

    // A drained non-blocking socket would block, which a guest polls for.
    var on: u32 = 1;
    try testing.expectEqual(@as(i32, 0), ioctlsocket(receiver, @bitCast(@as(u32, 0x8004667E)), @intFromPtr(&on)));
    try testing.expectEqual(SOCKET_ERROR, recv(receiver, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(WSAEWOULDBLOCK, stub_WSAGetLastError());
}

test "sending on a closed connection fails without a signal" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var fds: [2]i32 = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds) != 0) return error.SkipZigTest;
    _ = linux.close(fds[1]);
    defer _ = linux.close(fds[0]);
    try testing.expectEqual(SOCKET_ERROR, send(fdToSocket(fds[0]), @intFromPtr("x"), 1, 0));
    try testing.expectEqual(WSAESHUTDOWN, stub_WSAGetLastError());
}

test "socket options use Winsock value layouts and report their length" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const s = socket(AF_INET, linux.SOCK.STREAM, 0);
    if (s == INVALID_SOCKET) return error.SkipZigTest;
    defer _ = closesocket(s);
    const sol_socket = 0xFFFF;

    var value: [4]u32 = @splat(0xAAAAAAAA);
    var len: i32 = @sizeOf(@TypeOf(value));
    try testing.expectEqual(@as(i32, 0), getsockopt(s, sol_socket, 0x1008, @intFromPtr(&value), @intFromPtr(&len))); // SO_TYPE
    try testing.expectEqual(@as(i32, 4), len);
    try testing.expectEqual(@as(u32, linux.SOCK.STREAM), value[0]);

    const timeout_ms: u32 = 1500;
    try testing.expectEqual(@as(i32, 0), setsockopt(s, sol_socket, 0x1006, @intFromPtr(&timeout_ms), 4)); // SO_RCVTIMEO
    try testing.expectEqual(@as(i32, 0), getsockopt(s, sol_socket, 0x1006, @intFromPtr(&value), @intFromPtr(&len)));
    try testing.expectEqual(timeout_ms, value[0]);

    const linger: WinLinger = .{ .onoff = 1, .linger = 5 };
    try testing.expectEqual(@as(i32, 0), setsockopt(s, sol_socket, 0x0080, @intFromPtr(&linger), @sizeOf(WinLinger))); // SO_LINGER
    try testing.expectEqual(@as(i32, 0), getsockopt(s, sol_socket, 0x0080, @intFromPtr(&value), @intFromPtr(&len)));
    try testing.expectEqual(@as(u32, @bitCast(linger)), value[0]);

    // A refused connect leaves its reason in SO_ERROR as a Winsock code.
    const unused, const closed_addr = try loopbackSocket(linux.SOCK.STREAM);
    defer _ = closesocket(unused);
    var on: u32 = 1;
    try testing.expectEqual(@as(i32, 0), ioctlsocket(s, @bitCast(@as(u32, 0x8004667E)), @intFromPtr(&on)));
    try testing.expectEqual(SOCKET_ERROR, connect(s, @intFromPtr(&closed_addr), @sizeOf(SockaddrIn)));
    if (stub_WSAGetLastError() == WSAEWOULDBLOCK) {
        try testing.expectEqual(@as(i32, 0), getsockopt(s, sol_socket, 0x1007, @intFromPtr(&value), @intFromPtr(&len))); // SO_ERROR
        try testing.expectEqual(@as(u32, @bitCast(WSAECONNREFUSED)), value[0]);
    } else try testing.expectEqual(WSAECONNREFUSED, stub_WSAGetLastError());
}

test "INVALID_SOCKET fails instead of trapping on a wide host" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const guest_invalid: usize = 0xFFFF_FFFF;
    try testing.expectEqual(SOCKET_ERROR, listen(guest_invalid, 1));
    try testing.expectEqual(WSAENOTSOCK, stub_WSAGetLastError());
    try testing.expectEqual(SOCKET_ERROR, setsockopt(guest_invalid, 0xFFFF, 4, @intFromPtr(&guest_invalid), 4));
    try testing.expectEqual(WSAENOTSOCK, stub_WSAGetLastError());
}

test "__WSAFDIsSet reads only the set's members" {
    var set: FdSet = .{ .count = 2, .sockets = @splat(0) };
    set.sockets[0..3].* = .{ 5, 7, 9 };
    try testing.expectEqual(@as(i32, 1), __WSAFDIsSet(7, @intFromPtr(&set)));
    try testing.expectEqual(@as(i32, 0), __WSAFDIsSet(9, @intFromPtr(&set)));
    try testing.expectEqual(@as(i32, 0), __WSAFDIsSet(7, 0));
}

test "gethostname refuses a buffer the name does not fit" {
    var buf: [10]u8 = @splat(0xAA);
    try testing.expectEqual(SOCKET_ERROR, gethostname(@intFromPtr(&buf), 9));
    try testing.expectEqual(WSAEFAULT, stub_WSAGetLastError());
    try testing.expectEqual(@as(u8, 0xAA), buf[0]);
    try testing.expectEqual(@as(i32, 0), gethostname(@intFromPtr(&buf), buf.len));
    try testing.expectEqualStrings("localhost", std.mem.sliceTo(&buf, 0));
}

test "a failing socket call records a code WSAGetLastError reports" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const saved = getWsaError();
    defer setWsaError(saved);

    // A descriptor that is not a socket, given a well-formed address so the
    // host syscall is what fails: the guest must be able to read why rather
    // than seeing a bare SOCKET_ERROR.
    var sa: SockaddrIn = .{
        .port = std.mem.nativeToBig(u16, 80),
        .addr = @bitCast([_]u8{ 127, 0, 0, 1 }),
    };
    try testing.expectEqual(SOCKET_ERROR, connect(0xFFFF, @intFromPtr(&sa), @sizeOf(SockaddrIn)));
    // Pin the exact code: fd 65535 is not open sockets, so connect(2) fails
    // EBADF and the guest must read WSAENOTSOCK (10038). Comparing against
    // wsaCodeFromErrno instead would pass for any errno, including a wrong
    // mapping, because it recomputes the expected value with the production
    // code under test.
    try testing.expectEqual(WSAENOTSOCK, stub_WSAGetLastError());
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

test "inet_addr takes the parts and bases of the Internet dot notation" {
    for ([_]struct { [:0]const u8, u32 }{
        .{ "1.2.3.4", 0x01020304 },
        .{ "10.1.258", 0x0A010102 },
        .{ "10.66051", 0x0A010203 },
        .{ "2130706433", 0x7F000001 },
        .{ "0x7F.0.0.010", 0x7F000008 },
        .{ "0", 0 },
        .{ "255.255.255.255", 0xFFFFFFFF },
    }) |case| try testing.expectEqual(@byteSwap(case[1]), inet_addr(@intFromPtr(case[0].ptr)));
    for ([_][:0]const u8{ "", "1.2.3.256", "1.256.3", "1.2.65536", "4294967296", "1..2", "1.2.3.4.5", "1.2.3.4.", "a", "08", "+1", "1_0", "0x" }) |text|
        try testing.expectEqual(0xFFFFFFFF, inet_addr(@intFromPtr(text.ptr)));
}

test "a result in static storage is guest memory that later calls overwrite" {
    const first = inet_ntoa(@bitCast([4]u8{ 192, 168, 100, 200 }));
    try testing.expectEqualStrings("192.168.100.200", trace.c_span(first));
    try testing.expectEqual(first, inet_ntoa(0));
    try testing.expectEqualStrings("0.0.0.0", trace.c_span(first));
    const host = gethostbyname(@intFromPtr("10.1"));
    const results: *const StaticResults = @ptrFromInt(trace.addr(host));
    try testing.expectEqualStrings("10.1", trace.c_span(results.h_name));
    try testing.expectEqual([2]i16{ 2, 4 }, .{ results.h_addrtype, results.h_length });
    const addresses: *const [2]u32 = @ptrFromInt(trace.addr(results.h_addr_list));
    try testing.expectEqual(0, addresses[1]);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, @as(*const [4]u8, @ptrFromInt(trace.addr(addresses[0]))).*);
}

test "unknown sockets, requests and options fail" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    try testing.expectEqual(SOCKET_ERROR, closesocket(0xFFFFFFFF));
    try testing.expectEqual(WSAENOTSOCK, getWsaError());
    const s = socket(AF_INET, 2, 0);
    defer _ = closesocket(s);
    var arg: u32 = 1;
    try testing.expectEqual(SOCKET_ERROR, ioctlsocket(s, 0x1234, @intFromPtr(&arg)));
    try testing.expectEqual(WSAEINVAL, getWsaError());
    try testing.expectEqual(SOCKET_ERROR, setsockopt(s, 0xFFFF, 0x0003, @intFromPtr(&arg), 4));
    try testing.expectEqual(WSAENOPROTOOPT, getWsaError());
    // IP_TTL
    var ttl: u32 = 42;
    var len: u32 = 4;
    try testing.expectEqual(0, setsockopt(s, 0, 4, @intFromPtr(&ttl), 4));
    ttl = 0;
    try testing.expectEqual(0, getsockopt(s, 0, 4, @intFromPtr(&ttl), @intFromPtr(&len)));
    try testing.expectEqual(42, ttl);
}
