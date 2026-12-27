//! `zine update` (alias `zine upgrade`): compares this build with the latest
//! GitHub release and, unless `--check` is given, replaces the running
//! executable with the one in the release archive for this platform.
//!
//! An archive is opened only after its SHA-256 matches the release's
//! `SHA256SUMS`. A failure before the final rename leaves the executable as it
//! was, and the replaced one is kept beside it as `<name>.prev`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const clispec = @import("clispec.zig");
const log = @import("log.zig");
const runtime = @import("runtime.zig");
const version = @import("version.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

const latest_url = "https://api.github.com/repos/maci0/zine/releases/latest";
const sums_name = "SHA256SUMS";
const prev_suffix = ".prev";

const max_release_bytes = 1024 * 1024;
const max_sums_bytes = 64 * 1024;
const max_archive_bytes = 32 * 1024 * 1024;
const max_binary_bytes = 64 * 1024 * 1024;

/// Covers one whole download: std.http has no deadline of its own.
const download_timeout_s = 120;

const usage =
    \\Usage: zine update [-c | --check] [-o FMT]
    \\       zine upgrade is the same command
    \\
    \\Install the latest GitHub release over this executable. The archive must
    \\match the SHA256SUMS of the release. The replaced executable is kept beside
    \\the new one with the suffix .prev.
    \\
    \\Options:
    \\  -c, --check         Print the page of the latest release, install nothing
    \\  -o, --output FMT    auto, text, or json
    \\  -h, --help          Show this help message
    \\
    \\Environment:
    \\  GITHUB_TOKEN        Sent to api.github.com only, for a higher rate limit
    \\
    \\Exit status:
    \\  0  checked, installed, or nothing newer to install
    \\  1  the update failed
    \\  2  usage error
    \\
    \\zine -- update runs a file named update.
    \\
;

pub fn isCommand(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "update") or std.mem.eql(u8, arg, "upgrade");
}

/// Runs the subcommand on the arguments after its name and exits.
pub fn main(init: std.process.Init, args: *std.process.Args.Iterator) noreturn {
    var check_only = false;
    while (args.next()) |arg| {
        if (clispec.isOption(arg, "-c", "--check")) {
            check_only = true;
        } else if (clispec.isOption(arg, "-o", "--output")) {
            clispec.setMode(args.next());
        } else if (std.mem.cutPrefix(u8, arg, "--output=")) |value| {
            clispec.setMode(value);
        } else if (clispec.isOption(arg, "-h", "--help")) {
            runtime.writeCliOut(usage);
            std.process.exit(0);
        } else {
            log.printSanitized("Error: unknown argument '{s}'.\nTry 'zine update --help' for more information.\n", .{arg});
            clispec.usageExit();
        }
    }
    run(init, check_only) catch |err| {
        log.printSanitized("Error: update failed: {s}.\n", .{explain(err)});
        clispec.updateFailureExit();
    };
    std.process.exit(0);
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.RateLimited => "GitHub refused the request, probably its rate limit; set GITHUB_TOKEN or try later",
        error.NotPublished => "GitHub has no such file (HTTP 404)",
        error.HttpStatus => "GitHub answered with an unexpected HTTP status",
        error.TimedOut => "the download took too long",
        error.WriteFailed => "a download was larger than its limit",
        error.UntrustedUrl => "a download address is not on GitHub",
        error.MalformedRelease => "the release description could not be read",
        error.MissingArchive => "the latest release has no archive for this platform; a new release gets its archives once its build finishes",
        error.MissingChecksum => "the release has no checksum for the archive",
        error.ChecksumMismatch => "the archive does not match its checksum",
        error.MissingBinary => "the archive holds no zine executable",
        error.CustomBuild => "this build has the FLTK window, which release builds do not; update it from source",
        error.InvalidToken => "GITHUB_TOKEN holds a character that cannot be sent",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "no permission to replace the executable",
        error.UnknownHostName,
        error.NameServerFailure,
        error.NoAddressReturned,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.HostUnreachable,
        error.Timeout,
        => "GitHub cannot be reached; check the network connection",
        error.TlsInitializationFailed => "no secure connection to GitHub; check the system clock and CA certificates",
        else => @errorName(err),
    };
}

fn run(init: std.process.Init, check_only: bool) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    if (!check_only and build_options.use_fltk) return error.CustomBuild;

    var client: std.http.Client = .{ .allocator = init.gpa, .io = io };
    defer client.deinit();

    const token = std.mem.trim(u8, init.environ_map.get("GITHUB_TOKEN") orelse "", " \t\r\n");
    for (token) |c| if (!std.ascii.isPrint(c)) return error.InvalidToken;
    const auth: ?std.http.Header = if (token.len == 0) null else .{ .name = "Authorization", .value = try arena.print("Bearer {s}", .{token}) };

    const release = try parseRelease(arena, try download(&client, arena, latest_url, auth, max_release_bytes));
    const running = std.SemanticVersion.parse(version.string) catch unreachable; // checked by build.zig
    const order = running.order(release.version);
    var status: Status = .{
        .tag = release.tag,
        .page = release.page,
        .running = version.string,
        .relation = switch (order) {
            .lt => "older",
            .eq => "current",
            .gt => "newer",
        },
        .current = order == .eq,
    };
    switch (order) {
        .lt => log.printSanitized("New release: {s} (running {s})\n", .{ release.tag, version.string }),
        .eq => log.printSanitized("zine {s} is the latest release\n", .{version.string}),
        .gt => log.printSanitized("zine {s} is newer than the latest release ({s})\n", .{ version.string, release.tag }),
    }
    if (check_only or order != .lt) return report(arena, status, if (check_only) release.page else null);

    const stem = try arena.print("zine-{s}-{t}-{t}-static", .{ release.tag[1..], builtin.os.tag, builtin.cpu.arch });
    const archive_name = try arena.print("{s}.tar.gz", .{stem});
    const archive_url = release.url(archive_name) orelse return error.MissingArchive;
    const sums = try download(&client, arena, release.url(sums_name) orelse return error.MissingChecksum, null, max_sums_bytes);
    const archive = try download(&client, arena, archive_url, null, max_archive_bytes);
    try verify(archive, sums, archive_name);

    var compressed: std.Io.Reader = .fixed(archive);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decompress: std.compress.flate.Decompress = .init(&compressed, .gzip, window);
    const binary = try readMember(arena, &decompress.reader, try arena.print("{s}/bin/zine", .{stem}), max_binary_bytes);

    // Resolved, so a symlink to the executable stays one.
    const exe = try std.Io.Dir.realPathFileAbsoluteAlloc(io, try std.process.executablePathAlloc(io, arena), arena);
    try replace(io, arena, exe, binary);
    status.changed = true;
    status.path = exe;
    try report(arena, status, try arena.print("Installed {s} to {s} (previous kept at {s}{s})", .{ release.tag, exe, exe, prev_suffix }));
}

/// The document `-o json` prints. `relation` places the running build against
/// the release: older, current, or newer.
const Status = struct {
    tag: []const u8,
    page: []const u8,
    running: []const u8,
    relation: []const u8,
    current: bool,
    changed: bool = false,
    path: ?[]const u8 = null,
};

fn report(arena: std.mem.Allocator, status: Status, text: ?[]const u8) !void {
    const line = if (clispec.mode == .json) try std.json.Stringify.valueAlloc(arena, status, .{}) else text orelse return;
    runtime.writeCliOut(try arena.print("{s}\n", .{line}));
}

pub const Release = struct {
    /// `v` and a semantic version.
    tag: []const u8,
    version: std.SemanticVersion,
    page: []const u8,
    assets: []const Asset,

    pub const Asset = struct { name: []const u8, browser_download_url: []const u8 };

    pub fn url(self: Release, name: []const u8) ?[]const u8 {
        for (self.assets) |asset| if (std.mem.eql(u8, asset.name, name)) return asset.browser_download_url;
        return null;
    }
};

/// Reads a release description of the GitHub API. Strings live in `arena`.
pub fn parseRelease(arena: std.mem.Allocator, body: []const u8) !Release {
    const Body = struct { tag_name: []const u8, html_url: []const u8, assets: []const Release.Asset };
    const parsed = std.json.parseFromSliceLeaky(Body, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedRelease,
    };
    const number = std.mem.cutPrefix(u8, parsed.tag_name, "v") orelse return error.MalformedRelease;
    const parsed_version = std.SemanticVersion.parse(number) catch return error.MalformedRelease;
    if (!trustedUrl(parsed.html_url)) return error.UntrustedUrl;
    return .{ .tag = parsed.tag_name, .version = parsed_version, .page = parsed.html_url, .assets = parsed.assets };
}

/// Whether `text` is a plain https address on a host GitHub serves releases from.
pub fn trustedUrl(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isPrint(c) or c == ' ') return false;
    return trustedUri(std.Uri.parse(text) catch return false);
}

fn trustedUri(uri: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null) return false;
    if ((uri.port orelse 443) != 443) return false;
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |text| text,
    };
    return std.ascii.eqlIgnoreCase(host, "github.com") or std.ascii.eqlIgnoreCase(host, "api.github.com") or
        std.ascii.endsWithIgnoreCase(host, ".githubusercontent.com");
}

fn verify(archive: []const u8, sums: []const u8, name: []const u8) error{ MissingChecksum, ChecksumMismatch }!void {
    const want = expectedDigest(sums, name) orelse return error.MissingChecksum;
    var got: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(archive, &got, .{});
    if (!std.mem.eql(u8, &got, &want)) return error.ChecksumMismatch;
}

/// The digest `sha256sum ./*` output lists for `name`.
pub fn expectedDigest(sums: []const u8, name: []const u8) ?[Sha256.digest_length]u8 {
    const hex_len = Sha256.digest_length * 2;
    var lines = std.mem.tokenizeAny(u8, sums, "\r\n");
    while (lines.next()) |line| {
        if (line.len < hex_len + 2 or line[hex_len] != ' ') continue;
        const file = line[hex_len + 2 ..];
        if (!std.mem.eql(u8, std.mem.cutPrefix(u8, file, "./") orelse file, name)) continue;
        var digest: [Sha256.digest_length]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, line[0..hex_len]) catch return null;
        return digest;
    }
    return null;
}

/// The contents of the regular file `name` in a tar stream, owned by the caller.
pub fn readMember(allocator: std.mem.Allocator, tar: *std.Io.Reader, name: []const u8, limit: usize) ![]u8 {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var files: std.tar.Iterator = .init(tar, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    while (try files.next()) |file| {
        if (file.kind != .file or !std.mem.eql(u8, file.name, name)) continue;
        if (file.size == 0 or file.size > limit) return error.MissingBinary;
        const bytes = try allocator.alloc(u8, @intCast(file.size));
        errdefer allocator.free(bytes);
        try tar.readSliceAll(bytes);
        return bytes;
    }
    return error.MissingBinary;
}

/// Replaces the file at the absolute path `exe` by renaming a complete copy
/// over it, after copying the old one to `<exe>.prev`. The mode is kept.
fn replace(io: std.Io, arena: std.mem.Allocator, exe: []const u8, bytes: []const u8) !void {
    var dir = try std.Io.Dir.openDirAbsolute(io, std.fs.path.dirname(exe).?, .{});
    defer dir.close(io);
    const name = std.fs.path.basename(exe);
    const permissions = (try dir.statFile(io, name, .{})).permissions;

    var new = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer new.deinit(io);
    try new.file.writeStreamingAll(io, bytes);
    try new.file.setPermissions(io, permissions);
    try new.file.sync(io);
    try dir.copyFile(name, dir, try arena.print("{s}{s}", .{ name, prev_suffix }), io, .{});
    try new.replace(io);
}

/// GETs `url`, which has to be on GitHub, as does every address it redirects to.
/// `auth` is not sent on to another host. The body is at most `limit` bytes.
fn download(client: *std.http.Client, arena: std.mem.Allocator, url: []const u8, auth: ?std.http.Header, limit: usize) ![]const u8 {
    if (!trustedUrl(url)) return error.UntrustedUrl;
    const io = client.io;
    const buffer = try arena.alloc(u8, limit);
    const Event = union(enum) { done: @typeInfo(@TypeOf(get)).@"fn".return_type.?, expired: std.Io.Cancelable!void };
    var events: [2]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &events);
    // Joins the loser, which may still be writing to `buffer`.
    defer while (select.cancel()) |_| {};
    try select.concurrent(.done, get, .{ client, url, auth, buffer });
    const deadline: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(download_timeout_s), .clock = .awake } };
    try select.concurrent(.expired, std.Io.Timeout.sleep, .{ deadline, io });
    return switch (try select.await()) {
        .done => |len| buffer[0..try len],
        .expired => error.TimedOut,
    };
}

fn get(client: *std.http.Client, url: []const u8, auth: ?std.http.Header, buffer: []u8) !usize {
    var request = try client.request(.GET, try std.Uri.parse(url), .{
        .redirect_behavior = @fromBackingInt(3),
        .headers = .{ .user_agent = .{ .override = "zine/" ++ version.string }, .accept_encoding = .omit },
        .privileged_headers = if (auth) |*header| header[0..1] else &.{},
    });
    defer request.deinit();
    try request.sendBodiless();
    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try request.receiveHead(&redirect_buffer);
    if (!trustedUri(request.uri)) return error.UntrustedUrl;
    switch (response.head.status) {
        .ok => {},
        .forbidden, .too_many_requests => return error.RateLimited,
        .not_found => return error.NotPublished,
        else => return error.HttpStatus,
    }
    if (response.head.content_encoding != .identity) return error.HttpContentEncodingUnsupported;
    var transfer: [16 * 1024]u8 = undefined;
    var body: std.Io.Writer = .fixed(buffer);
    _ = response.reader(&transfer).streamRemaining(&body) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse err,
        else => return err,
    };
    return body.end;
}

const testing = std.testing;

test "update: a release is read with its version, page and downloads" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release = try parseRelease(arena,
        \\{"tag_name":"v0.20.1","html_url":"https://github.com/maci0/zine/releases/tag/v0.20.1","id":1,
        \\ "assets":[{"name":"SHA256SUMS","size":1,"browser_download_url":"https://github.com/a"}]}
    );
    try testing.expectEqualStrings("v0.20.1", release.tag);
    try testing.expectEqual(.gt, release.version.order(try .parse("0.20.0")));
    try testing.expectEqual(.gt, release.version.order(try .parse("0.9.9")));
    try testing.expectEqualStrings("https://github.com/a", release.url(sums_name).?);
    try testing.expectEqual(null, release.url("zine"));

    for ([_][]const u8{
        "",
        "[]",
        "{\"tag_name\":\"v1.0.0\"}",
        "{\"tag_name\":\"1.0.0\",\"html_url\":\"https://github.com/\",\"assets\":[]}",
        "{\"tag_name\":\"v1.0\",\"html_url\":\"https://github.com/\",\"assets\":[]}",
        "{\"tag_name\":\"v1.0.0/../x\",\"html_url\":\"https://github.com/\",\"assets\":[]}",
    }) |body| try testing.expectError(error.MalformedRelease, parseRelease(arena, body));
    try testing.expectError(error.UntrustedUrl, parseRelease(arena, "{\"tag_name\":\"v1.0.0\",\"html_url\":\"https://example.com/\",\"assets\":[]}"));
}

test "update: only https addresses on GitHub's hosts are trusted" {
    for ([_][]const u8{
        latest_url,
        "https://github.com/maci0/zine/releases/download/v0.17.1/SHA256SUMS",
        "https://release-assets.githubusercontent.com/x?y=z",
        "HTTPS://GitHub.com:443/",
    }) |url| try testing.expect(trustedUrl(url));
    for ([_][]const u8{
        "",
        "http://github.com/",
        "https://github.com:444/",
        "https://github.com.example.com/",
        "https://notgithub.com/",
        "https://evilgithubusercontent.com/",
        "https://user@github.com/",
        "https://github.com@example.com/",
        "https://example.com/https://github.com/",
        "https://github.com/\x1b[2J",
        "https:///x",
    }) |url| try testing.expect(!trustedUrl(url));
}

test "update: a checksum is the one listed for the exact name" {
    const sums = @as([64]u8, @splat('a')) ++ "  ./zine-1.tar.gz\n" ++ @as([64]u8, @splat('B')) ++ " *zine-2.tar.gz\r\n" ++
        @as([64]u8, @splat('z')) ++ "  zine-3.tar.gz\n";
    try testing.expectEqual(@as([32]u8, @splat(0xAA)), expectedDigest(sums, "zine-1.tar.gz").?);
    try testing.expectEqual(@as([32]u8, @splat(0xBB)), expectedDigest(sums, "zine-2.tar.gz").?);
    for ([_][]const u8{ "zine-3.tar.gz", "zine-1.tar", "1.tar.gz", "" }) |name| try testing.expectEqual(null, expectedDigest(sums, name));
}

test "update: an archive is accepted only with its own checksum" {
    const sums = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  ./a.tar.gz\n";
    try verify("abc", sums, "a.tar.gz");
    try testing.expectError(error.ChecksumMismatch, verify("abd", sums, "a.tar.gz"));
    try testing.expectError(error.MissingChecksum, verify("abc", sums, "b.tar.gz"));
}

test "update: replacing an executable keeps its mode and the old one" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mode: std.Io.File.Permissions = @fromBackingInt(0o750);
    try tmp.dir.writeFile(io, .{ .sub_path = "zine", .data = "one", .flags = .{ .permissions = mode } });
    const exe = try tmp.dir.realPathFileAlloc(io, "zine", arena);
    for ([_][2][]const u8{ .{ "two!", "one" }, .{ "3", "two!" } }) |case| {
        try replace(io, arena, exe, case[0]);
        try testing.expectEqualStrings(case[0], try tmp.dir.readFileAlloc(io, "zine", arena, .limited(16)));
        try testing.expectEqualStrings(case[1], try tmp.dir.readFileAlloc(io, "zine.prev", arena, .limited(16)));
        const now = (try tmp.dir.statFile(io, "zine", .{})).permissions;
        try testing.expectEqual(@backingInt(mode), @backingInt(now) & 0o777);
    }
    try testing.expectError(error.FileNotFound, replace(io, arena, try arena.print("{s}-absent", .{exe}), "x"));
}
