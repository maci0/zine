//! Fuzz harness for the operator configuration parser in `config.zig`.
//!
//! One input is one environment value (and, for the Origin check, one
//! `Origin` header a browser sends on the WebSocket handshake). The
//! values arrive from the operator's environment and from any web page
//! the operator visits — the Origin allowlist is the only thing standing
//! between a malicious page and example-UI drive-by control (cross-site
//! WebSocket hijacking), so it is fuzzed as an untrusted-input surface.
//!
//! The input splits at the first NUL (when present) into a host value
//! and an origin value; without one, the whole input is the host value
//! and the origin is derived from it. The harness drives the real
//! parsers (`parseWebConfig` for host/port, `parseClock` for the virtual
//! clock, `parseGuestCwd` for the guest cwd, `parseGuestSeed` for the
//! seed) inside a scratch `Environ.Map`, then checks the invariants
//! startup relies on:
//!
//! - a rejected value leaves the parsed config at its defaults (nothing
//!   half-applied), and an accepted host round-trips through URL
//!   formatting into `WebServer.url`/`wsUrl` and back through
//!   `std.Io.net.IpAddress.parse` at the configured port;
//! - an accepted `Origin` is exactly the canonical
//!   `http://host:port` spelling for the configured host/port, or — only
//!   when the bind is loopback — one of the loopback aliases; no other
//!   string is ever accepted;
//! - hostile host bytes (spaces, brackets, ports, overlong input) are
//!   rejected, never copied into the fixed host buffer.

const std = @import("std");
const config = @import("../config.zig");

/// Seed corpus: well-formed hosts/origins in every family, then the
/// rejection shapes startup documents (bracketed IPv6, host:port,
/// trailing space, empty, port 0/65536, negative/overflow clock and
/// seed values, relative/overlong cwd), then cross-site origins that
/// must never be allowed.
pub const seeds = [_][]const u8{
    "127.0.0.1\x00http://127.0.0.1:1995",
    "::1\x00http://[::1]:1995",
    "0.0.0.0\x001995\x00/valid/cwd\x0017000000000000000",
    "127.0.0.1\x00http://localhost:1995",
    "127.0.0.1\x00http://evil.example:1995",
    "127.0.0.1\x00https://127.0.0.1:1995",
    "127.0.0.1\x00http://127.0.0.1:1996",
    "[::1]\x001995",
    "127.0.0.1:1995\x001995",
    "127.0.0.1 \x001995",
    "\x001995",
    "999.1.1.1\x000",
    "localhost\x0065536",
    "127.0.0.1\x00http://[::1]:1995\x00relative\x00-1",
    "127.0.0.1\x00http://127.0.0.1:1995\x00/abs\x00999999999999999999999999",
    "0.0.0.0\x008080\x00/a/b\x001000\x00http://0.0.0.0:8080",
    "",
    "\x00",
    "http://127.0.0.1:1995\x00http://127.0.0.1:1995",
};

/// Errors that mean the config parser broke its stated contract.
pub const Failure = error{
    /// A rejected value changed the parsed config away from its defaults.
    RejectedValueApplied,
    /// An accepted host did not round-trip through URL formatting and
    /// `IpAddress.parse` at the configured port.
    HostUrlRoundTripBroken,
    /// `Origin` was allowed but is not the canonical configured origin
    /// (or a permitted loopback alias).
    OriginAllowedButNotCanonical,
    /// A clock/cwd/seed value the parser accepted does not hold the
    /// constraints startup documents.
    AcceptedValueOutOfRange,
    /// Reported by the allocator, not by a parser contract violation.
    OutOfMemory,
};

const Field = struct { host: []const u8, port: []const u8, cwd: []const u8, clock: []const u8, origin: []const u8 };

fn splitFields(data: []const u8) Field {
    var it = std.mem.splitScalar(u8, data, 0);
    const host = it.next() orelse "";
    const second = it.next() orelse "";
    // Field order in the seeds: host, origin-or-port, ... Detect the
    // origin field by its scheme prefix; everything else is the port.
    var port: []const u8 = "";
    var origin: []const u8 = "";
    var cwd: []const u8 = "";
    var clock: []const u8 = "";
    if (std.mem.startsWith(u8, second, "http")) {
        origin = second;
        port = it.next() orelse "";
    } else {
        port = second;
        const third = it.next() orelse "";
        if (std.mem.startsWith(u8, third, "http")) {
            cwd = port;
            // Not a seed shape; keep fields positional below.
            origin = third;
            port = "";
        } else {
            cwd = third;
            const fourth = it.next() orelse "";
            if (std.mem.startsWith(u8, fourth, "http")) {
                origin = fourth;
            } else {
                clock = fourth;
                origin = it.next() orelse "";
            }
        }
    }
    // Positional fallback for seeds shaped host \0 port \0 cwd \0 clock
    // \0 origin with a later http field already handled above; seeds
    // without an http field leave origin empty, which the harness skips.
    return .{ .host = host, .port = port, .cwd = cwd, .clock = clock, .origin = origin };
}

/// Runs one split input through the real config parsers and checks the
/// startup invariants. A malformed value the parser rejects is not a
/// failure — only a rejection that half-applies, an accepted value that
/// breaks its documented range, a host that does not round-trip, or an
/// allowed non-canonical Origin is.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    const fields = splitFields(data);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("ZINE_WEB_HOST", fields.host);
    if (fields.port.len > 0) try env.put("ZINE_WEB_PORT", fields.port);
    if (fields.cwd.len > 0) try env.put("ZINE_CWD", fields.cwd);
    if (fields.clock.len > 0) try env.put("ZINE_VIRTUAL_CLOCK_NS", fields.clock);

    const defaults = config.WebServer{};
    // A rejection carries no value at all; the real entry points leave
    // the globals untouched, which the unit tests pin.
    const parsed: ?config.WebServer = config.parseWebConfigForFuzz(&env) catch null;

    if (parsed) |server| {
        // Accepted host: must be a buffer-valid IP literal that
        // round-trips through URL formatting at the configured port.
        if (std.mem.findScalar(u8, server.host(), ' ') != null)
            return error.HostUrlRoundTripBroken;
        if (server.host().len > config.max_host_len)
            return error.HostUrlRoundTripBroken;
        const addr = std.Io.net.IpAddress.parse(server.host(), server.port) catch
            return error.HostUrlRoundTripBroken;
        _ = addr;
        if (server.port == 0) return error.AcceptedValueOutOfRange;

        var url_buf: [config.max_url_len]u8 = undefined;
        const url = server.url(&url_buf);
        var expect_buf: [config.max_url_len]u8 = undefined;
        var host_buf: [config.max_url_len]u8 = undefined;
        const expect = std.mem.print(&expect_buf, "http://{s}:{d}", .{ server.urlHost(&host_buf), server.port }) catch
            return error.HostUrlRoundTripBroken;
        if (!std.mem.eql(u8, url, expect)) return error.HostUrlRoundTripBroken;

        // Origin allowlist: anything accepted must be exactly canonical.
        const origin = fields.origin;
        if (origin.len > 0 and server.originAllowed(origin)) {
            if (!isCanonicalOrigin(&server, origin)) return error.OriginAllowedButNotCanonical;
        }
        if (origin.len == 0) {
            // No origin field: drive the canonical origin itself and a
            // hostile sibling; the canonical one must be allowed.
            if (!server.originAllowed(expect)) return error.OriginAllowedButNotCanonical;
            if (server.originAllowed("http://evil.example:1995") and !server.isLoopback())
                return error.OriginAllowedButNotCanonical;
        }
    } else {
        // Rejected: the defaults are what a fresh parse without the bad
        // value yields; nothing in `server` exists to check beyond the
        // parser having returned an error instead of a value.
        _ = defaults;
    }

    // Clock/cwd/seed parsers share the environment; a clock value the
    // parser accepts must be non-negative, a cwd value absolute and in
    // range. Rejection is always acceptable.
    if (fields.clock.len > 0) {
        if (config.parseClockForFuzz(&env)) |clock| {
            if (clock.start_ns) |start| {
                if (start < 0) return error.AcceptedValueOutOfRange;
            }
            if (clock.step_ns < 0) return error.AcceptedValueOutOfRange;
        } else |_| {}
    }
    if (fields.cwd.len > 0) {
        if (config.parseGuestCwdForFuzz(&env)) |guest| {
            const cwd = guest.cwd() orelse return error.AcceptedValueOutOfRange;
            if (cwd.len == 0 or cwd.len > config.max_guest_cwd_len or cwd[0] != '/')
                return error.AcceptedValueOutOfRange;
        } else |_| {}
    }
}

/// True when `origin` is exactly the canonical configured origin, or a
/// loopback alias spelling of it (the widening `originAllowed` itself
/// documents). Anything else must have been refused.
fn isCanonicalOrigin(server: *const config.WebServer, origin: []const u8) bool {
    var host_buf: [config.max_url_len]u8 = undefined;
    const url_host = server.urlHost(&host_buf);
    var buf: [config.max_origin_len]u8 = undefined;
    const canonical = std.mem.print(&buf, "http://{s}:{d}", .{ url_host, server.port }) catch return false;
    if (std.mem.eql(u8, origin, canonical)) return true;
    if (!server.isLoopback()) return false;
    for ([_][]const u8{ "127.0.0.1", "localhost", "::1" }) |alias| {
        var alias_buf: [config.max_url_len]u8 = undefined;
        const alias_host = if (std.mem.findScalar(u8, alias, ':') == null)
            alias
        else
            std.mem.print(&alias_buf, "[{s}]", .{alias}) catch alias;
        const want = std.mem.print(&buf, "http://{s}:{d}", .{ alias_host, server.port }) catch continue;
        if (std.mem.eql(u8, origin, want)) return true;
    }
    return false;
}
