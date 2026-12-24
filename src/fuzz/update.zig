//! Fuzz harness for what `zine update` reads from the network
//! (`parseRelease`, `expectedDigest` and `readMember` in `update.zig`).
//!
//! Contract: a release that parses has a `v` tag and a page on GitHub, a digest
//! comes from a line that spells it, and a member read from a tar archive is
//! not empty and lies inside the input.

const std = @import("std");
const update = @import("../update.zig");

const member = "zine/bin/zine";

/// A tar header for `name`, with its checksum.
fn header(comptime name: []const u8, comptime size: []const u8, comptime kind: u8) [512]u8 {
    @setEvalBranchQuota(4000);
    var block: [512]u8 = @splat(0);
    @memcpy(block[0..name.len], name);
    @memcpy(block[124..][0..size.len], size);
    @memset(block[148..156], ' ');
    block[156] = kind;
    @memcpy(block[257..][0..8], "ustar\x0000");
    var sum: u32 = 0;
    for (block) |byte| sum += byte;
    for (0..6) |i| block[148 + i] = '0' + @as(u8, @intCast((sum >> @intCast(3 * (5 - i))) & 7));
    block[154] = 0;
    return block;
}

const file = header(member, "00000000004", '0') ++ "\x7fELF".* ++ @as([508]u8, @splat(0));

pub const seeds = [_][]const u8{
    &(header("zine/", "00000000000", '5') ++ file),
    // A size past the end, and a link of the wanted name.
    &header(member, "77777777777", '0'),
    &(header(member, "00000000000", '2') ++ file),
    "{\"tag_name\":\"v1.2.3\",\"html_url\":\"https://github.com/maci0/zine\",\"assets\":[{\"name\":\"a\",\"browser_download_url\":\"b\"}]}",
    @as([64]u8, @splat('7')) ++ "  ./" ++ member ++ "\n",
};

pub fn harness(allocator: std.mem.Allocator, data: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (update.parseRelease(arena, data)) |release| {
        if (release.tag[0] != 'v' or !update.trustedUrl(release.page)) return error.UntrustedRelease;
    } else |_| {}

    if (update.expectedDigest(data, member)) |digest| {
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (std.ascii.findIgnoreCase(data, &hex) == null) return error.DigestNotInTheInput;
    }

    var tar: std.Io.Reader = .fixed(data);
    if (update.readMember(allocator, &tar, member, data.len)) |bytes| {
        defer allocator.free(bytes);
        if (bytes.len == 0 or std.mem.find(u8, data, bytes) == null) return error.MemberNotInTheInput;
    } else |_| {}
}

test "fuzz: update seed archive yields its member" {
    var tar: std.Io.Reader = .fixed(seeds[0]);
    const bytes = try update.readMember(std.testing.allocator, &tar, member, 4);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("\x7fELF", bytes);
    tar = .fixed(seeds[0]);
    try std.testing.expectError(error.MissingBinary, update.readMember(std.testing.allocator, &tar, member, 3));
    tar = .fixed(seeds[0]);
    try std.testing.expectError(error.MissingBinary, update.readMember(std.testing.allocator, &tar, "zine", 4));
}
