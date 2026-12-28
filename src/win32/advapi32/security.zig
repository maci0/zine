const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const shared = @import("../shared.zig");
const kernel32_error = @import("../kernel32/error.zig");

/// Implementation status: Partially implemented
pub fn OpenProcessToken(ProcessHandle: usize, DesiredAccess: u32, TokenHandle: ?*u32) callconv(w32cc.WINAPI) i32 {
    _ = ProcessHandle;
    _ = DesiredAccess;
    if (TokenHandle) |p| p.* = 0xFE000001;
    if (trace.enable_tracing) trace.print("ADVAPI32: OpenProcessToken\n", .{});
    return 1;
}

const everyone_sid = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 };
const system_sid = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 };
const administrators_sid = [_]u8{ 1, 2, 0, 0, 0, 0, 0, 5, 32, 0, 0, 0, 0x20, 2, 0, 0 };
const users_sid = [_]u8{ 1, 2, 0, 0, 0, 0, 0, 5, 32, 0, 0, 0, 0x21, 2, 0, 0 };
/// The one user, S-1-5-21-1-1-1-1000.
const user_sid = [_]u8{ 1, 5, 0, 0, 0, 0, 0, 5, 21, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0xE8, 3, 0, 0 };
/// The groups of the user, who administers the computer.
const groups = [_][]const u8{ &users_sid, &everyone_sid, &administrators_sid };

/// Tells who runs the program. Implementation status: Partially implemented (the user, its
/// groups, the owner, the kind of the token and its session; no privileges)
pub fn GetTokenInformation(TokenHandle: usize, TokenInformationClass: u32, TokenInformation: usize, TokenInformationLength: u32, ReturnLength: usize) callconv(w32cc.WINAPI) i32 {
    _ = TokenHandle;
    const SE_GROUP_ENABLED = 7; // with SE_GROUP_MANDATORY and ENABLED_BY_DEFAULT
    var out: [256]u8 align(4) = @splat(0);
    const words: *[64]u32 = @ptrCast(&out);
    // Pointers to SIDs come first and the SIDs after them.
    var fixed: usize = 4;
    var sids: []const []const u8 = &.{};
    switch (TokenInformationClass) {
        1 => { // TOKEN_USER
            fixed = 8;
            sids = &.{&user_sid};
        },
        2 => { // TOKEN_GROUPS
            fixed = 4 + 8 * groups.len;
            sids = &groups;
            words[0] = groups.len;
            for (0..groups.len) |i| words[2 + 2 * i] = SE_GROUP_ENABLED;
        },
        4 => sids = &.{&user_sid}, // TOKEN_OWNER
        5 => sids = &.{&users_sid}, // TOKEN_PRIMARY_GROUP
        3, 12 => {}, // TOKEN_PRIVILEGES: none; TokenSessionId: 0
        8, 20 => words[0] = 1, // TokenPrimary; TOKEN_ELEVATION
        else => {
            if (ReturnLength != 0) trace.writeGuestPtr(ReturnLength, 0);
            kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
            return 0;
        },
    }
    var size = fixed;
    for (sids, 0..) |sid, i| {
        words[if (TokenInformationClass == 2) 1 + 2 * i else 0] = @truncate(TokenInformation +% size);
        @memcpy(out[size..][0..sid.len], sid);
        size += sid.len;
    }
    if (ReturnLength != 0) trace.writeGuestPtr(ReturnLength, @intCast(size));
    if (trace.enable_tracing) trace.print("ADVAPI32: GetTokenInformation({d}) {d} of {d} bytes\n", .{ TokenInformationClass, TokenInformationLength, size });
    if (TokenInformation == 0 or TokenInformationLength < size) {
        kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
        return 0;
    }
    @memcpy(@as([*]u8, @ptrFromInt(trace.addr(TokenInformation)))[0..size], out[0..size]);
    return 1;
}

/// Whether the user is, or is in, what a SID names. Implementation status: Fully implemented
pub fn CheckTokenMembership(TokenHandle: usize, SidToCheck: usize, IsMember: usize) callconv(w32cc.WINAPI) i32 {
    _ = TokenHandle;
    if (SidToCheck == 0 or IsMember == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const sid: [*]const u8 = @ptrFromInt(trace.addr(SidToCheck));
    const asked = sid[0 .. 8 + @as(usize, sid[1]) * 4];
    const member = for (groups ++ .{@as([]const u8, &user_sid)}) |own| {
        if (std.mem.eql(u8, own, asked)) break true;
    } else false;
    trace.writeGuestPtr(IsMember, @intFromBool(member));
    return 1;
}

test "the token names its user and three groups, one of them the administrators" {
    const S = struct {
        var buf: [40]u32 = undefined;
        var size: u32 = 0;
        var member: u32 = 0;
        var other: [12]u8 = system_sid;
    };
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const buf, const size = .{ @intFromPtr(&S.buf), @intFromPtr(&S.size) };
    try std.testing.expectEqual(0, GetTokenInformation(0, 1, 0, 0, size));
    try std.testing.expectEqual(36, S.size);
    try std.testing.expectEqual(1, GetTokenInformation(0, 1, buf, 36, size));
    try std.testing.expectEqualSlices(u8, &user_sid, @as([*]const u8, @ptrFromInt(trace.addr(S.buf[0])))[0..28]);
    try std.testing.expectEqual(1, GetTokenInformation(0, 2, buf, @sizeOf(@TypeOf(S.buf)), size));
    try std.testing.expectEqual(3, S.buf[0]);
    try std.testing.expectEqual(1, CheckTokenMembership(0, S.buf[5], @intFromPtr(&S.member)));
    try std.testing.expectEqual(1, S.member);
    try std.testing.expectEqual(1, CheckTokenMembership(0, @intFromPtr(&S.other), @intFromPtr(&S.member)));
    try std.testing.expectEqual(0, S.member);
    try std.testing.expectEqual(0, GetTokenInformation(0, 99, buf, 36, size));
}

/// Implementation status: No-op fallback
pub fn stub_OpenThreadToken(ThreadHandle: usize, DesiredAccess: u32, OpenAsSelf: i32, TokenHandle: usize) callconv(w32cc.WINAPI) i32 {
    _ = ThreadHandle;
    _ = DesiredAccess;
    _ = OpenAsSelf;
    if (TokenHandle != 0) trace.writeGuestPtr(TokenHandle, 0xFE000002);
    if (trace.enable_tracing) trace.print("ADVAPI32: OpenThreadToken\n", .{});
    return 1;
}

/// Implementation status: Partially implemented
pub fn GetFileSecurityW(lpFileName: usize, RequestedInformation: u32, pSecurityDescriptor: usize, nLength: u32, lpnLengthNeeded: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpFileName;
    _ = RequestedInformation;
    _ = pSecurityDescriptor;
    _ = nLength;
    if (lpnLengthNeeded != 0) {
        trace.writeGuestPtr(lpnLengthNeeded, 0);
    }
    if (trace.enable_tracing) trace.print("ADVAPI32: GetFileSecurityW -> 0\n", .{});
    return 0;
}

/// Implementation status: Stub
pub fn stub_IsTextUnicode(lpv: usize, iSize: i32, lpiResult: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpv;
    _ = iSize;
    if (lpiResult != 0) trace.writeGuestPtr(lpiResult, 0);
    return 0; // Not Unicode
}

/// --- EqualSid: compares two SIDs byte-by-byte ---
/// Implementation status: Partially implemented
pub fn EqualSid(s1: [*]const u8, s2: [*]const u8) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: EqualSid\n", .{});

    // SID: Revision(1) + SubAuthorityCount(1) + IdentifierAuthority(6) + SubAuthority[count](4*count)
    const count1 = s1[1];
    const count2 = s2[1];
    if (count1 != count2) return 0;

    const size: usize = 8 + @as(usize, count1) * 4;
    return if (std.mem.eql(u8, s1[0..size], s2[0..size])) 1 else 0;
}

/// --- GetLengthSid: returns byte length of a SID ---
/// Implementation status: Partially implemented
pub fn GetLengthSid(s: [*]const u8) callconv(w32cc.WINAPI) u32 {
    const count = s[1];
    const result = 8 + @as(u32, count) * 4;
    if (trace.enable_tracing) trace.print("ADVAPI32: GetLengthSid -> {d}\n", .{result});
    return result;
}

/// --- GetSecurityDescriptorOwner ---
/// BOOL GetSecurityDescriptorOwner(PSECURITY_DESCRIPTOR pSD, PSID *pOwner, LPBOOL lpbOwnerDefaulted)
/// Implementation status: Partially implemented
pub fn GetSecurityDescriptorOwner(pSD: usize, pOwner: usize, lpbOwnerDefaulted: usize) callconv(w32cc.WINAPI) i32 {
    _ = pSD;
    // Set owner to NULL (no owner set)
    if (pOwner != 0) trace.writeGuestPtr(pOwner, 0);
    if (lpbOwnerDefaulted != 0) trace.writeGuestPtr(lpbOwnerDefaulted, 0);
    if (trace.enable_tracing) trace.print("ADVAPI32: GetSecurityDescriptorOwner -> TRUE (no owner)\n", .{});
    return 1; // TRUE
}

/// --- GetSecurityDescriptorLength ---
/// Implementation status: Partially implemented
pub fn GetSecurityDescriptorLength(pSD: usize) callconv(w32cc.WINAPI) u32 {
    _ = pSD;
    // Minimum SECURITY_DESCRIPTOR_RELATIVE size = 20 bytes
    return 20;
}

/// --- FreeSid ---
/// Implementation status: Partially implemented
pub fn FreeSid(sid: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("ADVAPI32: FreeSid({x})\n", .{sid});
    if (sid != 0) shared.raw_free(@ptrFromInt(trace.addr(sid)));
    return 0; // Returns NULL on success
}

// Tests

test "EqualSid compares SIDs correctly" {
    var sid1 = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 }; // S-1-5-18 (LocalSystem)
    var sid2 = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 };

    try std.testing.expectEqual(@as(i32, 1), EqualSid(@ptrCast(&sid1), @ptrCast(&sid2)));

    sid2[8] = 19; // Change SubAuthority
    try std.testing.expectEqual(@as(i32, 0), EqualSid(@ptrCast(&sid1), @ptrCast(&sid2)));
}

test "EqualSid rejects different identifier authority and subauthority count" {
    // Boundary: differing only in the authority word, or only in the count
    // byte (with the first subauthority identical), must still be unequal.
    var sid1 = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 };
    var sid2 = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 6, 18, 0, 0, 0 };
    try std.testing.expectEqual(@as(i32, 0), EqualSid(@ptrCast(&sid1), @ptrCast(&sid2)));

    sid2[7] = 5;
    sid2[8] = 18;
    sid2[1] = 2; // count differs; byte at [8] unchanged
    try std.testing.expectEqual(@as(i32, 0), EqualSid(@ptrCast(&sid1), @ptrCast(&sid2)));
}

test "GetLengthSid returns correct size" {
    var sid = [_]u8{ 1, 2, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0 }; // 2 SubAuthorities
    try std.testing.expectEqual(@as(u32, 16), GetLengthSid(@ptrCast(&sid))); // 8 + 2*4 = 16

    // Boundary counts: 0 subauthorities is the 8-byte header alone.
    var empty = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 5 };
    try std.testing.expectEqual(@as(u32, 8), GetLengthSid(@ptrCast(&empty)));
    var one = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 };
    try std.testing.expectEqual(@as(u32, 12), GetLengthSid(@ptrCast(&one)));
}

test "GetSecurityDescriptorOwner sets NULL owner" {
    var owner: usize = 0xDEAD;
    var defaulted: i32 = 99;
    const result = GetSecurityDescriptorOwner(0x1234, @intFromPtr(&owner), @intFromPtr(&defaulted));
    try std.testing.expectEqual(@as(i32, 1), result);
    try std.testing.expectEqual(@as(usize, 0), owner);
    try std.testing.expectEqual(@as(i32, 0), defaulted);
}

/// A new SID on the guest heap for `FreeSid`/`RtlFreeSid`, or null when the
/// authority or count is invalid or the heap is full.
pub fn allocateSid(identifier_authority: usize, count: u8, sub_authorities: *const [8]u32) ?*anyopaque {
    if (identifier_authority == 0 or count > sub_authorities.len) return null;
    const memory = shared.raw_alloc(8 + @as(usize, count) * 4) orelse return null;
    const sid: [*]u8 = @ptrCast(memory);
    sid[0..2].* = .{ 1, count }; // Revision
    sid[2..8].* = @as(*const [6]u8, @ptrFromInt(trace.addr(identifier_authority))).*;
    @memcpy(sid[8..], std.mem.sliceAsBytes(sub_authorities[0..count]));
    return memory;
}

/// SID structure: revision(1) + subAuthorityCount(1) + identifierAuthority(6) + subAuthority[8](32)
/// Implementation status: Fully implemented
pub fn stub_AllocateAndInitializeSid(
    pIdentifierAuthority: usize,
    nSubAuthorityCount: u8,
    sa0: u32,
    sa1: u32,
    sa2: u32,
    sa3: u32,
    sa4: u32,
    sa5: u32,
    sa6: u32,
    sa7: u32,
    pSid: usize,
) callconv(w32cc.WINAPI) i32 {
    const sid = allocateSid(pIdentifierAuthority, nSubAuthorityCount, &.{ sa0, sa1, sa2, sa3, sa4, sa5, sa6, sa7 }) orelse {
        kernel32_error.SetLastError(if (pIdentifierAuthority == 0 or nSubAuthorityCount > 8) 87 else 8); // ERROR_INVALID_PARAMETER, ERROR_NOT_ENOUGH_MEMORY
        return 0;
    };
    if (pSid != 0) trace.writeGuestPtr(pSid, shared.hostToGuest(@intFromPtr(sid)));
    return 1; // TRUE
}

/// Implementation status: Fully implemented
pub fn GetSidIdentifierAuthority(sid: usize) callconv(w32cc.WINAPI) usize {
    return if (sid == 0) 0 else sid + 2;
}

/// Implementation status: Fully implemented
pub fn GetSidSubAuthorityCount(sid: usize) callconv(w32cc.WINAPI) usize {
    return if (sid == 0) 0 else sid + 1;
}

/// Implementation status: Fully implemented
pub fn GetSidSubAuthority(sid: usize, index: u32) callconv(w32cc.WINAPI) usize {
    return if (sid == 0) 0 else sid + 8 + @as(usize, index & 0xFF) * 4;
}

/// ConvertSidToStringSid: "S-1-5-…" in memory for LocalFree. Implementation status:
/// Fully implemented
pub fn ConvertSidToStringSid(comptime Unit: type) type {
    return struct {
        pub fn convert(sid: usize, text: usize) callconv(w32cc.WINAPI) i32 {
            if (sid == 0 or text == 0) {
                kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
                return 0;
            }
            const bytes: [*]const u8 = @ptrFromInt(trace.addr(sid));
            const authorities = bytes[1];
            if (bytes[0] != 1 or authorities > 15) {
                kernel32_error.SetLastError(1337); // ERROR_INVALID_SID
                return 0;
            }
            var buf: [32 + 15 * 11]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            out.print("S-1-{d}", .{std.mem.readInt(u48, bytes[2..8], .big)}) catch return 0;
            for (0..authorities) |i| out.print("-{d}", .{std.mem.readInt(u32, bytes[8 + i * 4 ..][0..4], .little)}) catch return 0;
            const made = out.buffered();
            const copy = @import("../kernel32/mem.zig").LocalAlloc(0, (made.len + 1) * @sizeOf(Unit)) orelse return 0;
            const to: [*]align(1) Unit = @ptrCast(copy);
            for (made, to) |c, *unit| unit.* = c;
            to[made.len] = 0;
            trace.writeGuestPtr(text, shared.hostToGuest(@intFromPtr(copy)));
            return 1;
        }
    };
}

test "ConvertSidToStringSid writes the authority and each part" {
    const S = struct {
        var sid: [16]u8 = .{ 1, 2, 0, 0, 0, 0, 0, 5, 32, 0, 0, 0, 0x20, 2, 0, 0 };
        var text: u32 = 0;
    };
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const sid = @intFromPtr(&S.sid);
    try std.testing.expectEqual(1, ConvertSidToStringSid(u8).convert(sid, @intFromPtr(&S.text)));
    const text: [*:0]const u8 = @ptrFromInt(trace.addr(S.text));
    try std.testing.expectEqualStrings("S-1-5-32-544", std.mem.span(text));
    _ = @import("../kernel32/mem.zig").LocalFree(@ptrFromInt(trace.addr(S.text)));
    try std.testing.expectEqual(sid + 12, GetSidSubAuthority(sid, 1));
    try std.testing.expectEqual(0, ConvertSidToStringSid(u8).convert(0, @intFromPtr(&S.text)));
}

/// LookupAccountName: the SID of a group that every Windows has. Implementation status:
/// Partially implemented (any other name is that of the user)
pub fn LookupAccountName(comptime Unit: type) type {
    return struct {
        pub fn lookup(system: usize, account: usize, sid: usize, sid_size: usize, domain: usize, domain_size: usize, use: usize) callconv(w32cc.WINAPI) i32 {
            _ = system;
            const kernel32_path = @import("../kernel32/path.zig");
            const Known = struct { name: []const u8, domain: []const u8, sid: []const u8, use: u32 };
            const known = [_]Known{
                .{ .name = "Everyone", .domain = "", .sid = &everyone_sid, .use = 5 }, // SidTypeWellKnownGroup
                .{ .name = "SYSTEM", .domain = "NT AUTHORITY", .sid = &system_sid, .use = 5 },
                .{ .name = "Administrators", .domain = "BUILTIN", .sid = &administrators_sid, .use = 4 }, // SidTypeAlias
                .{ .name = "Users", .domain = "BUILTIN", .sid = &users_sid, .use = 4 },
                .{ .name = "", .domain = "ZINE", .sid = &user_sid, .use = 1 }, // SidTypeUser
            };
            if (account == 0 or sid_size == 0 or domain_size == 0) {
                kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
                return 0;
            }
            var buf: [64]u8 = undefined;
            const name = @import("../user32/state.zig").guestText(account, Unit == u16, &buf);
            const found = for (&known) |*entry| {
                if (entry.name.len == 0 or std.ascii.eqlIgnoreCase(entry.name, name)) break entry;
            } else unreachable;
            const room: *align(1) u32 = @ptrFromInt(trace.addr(sid_size));
            const domain_room: *align(1) u32 = @ptrFromInt(trace.addr(domain_size));
            const fits = sid != 0 and room.* >= found.sid.len and domain != 0 and domain_room.* > found.domain.len;
            room.* = @intCast(found.sid.len);
            if (!fits) {
                domain_room.* = @intCast(found.domain.len + 1);
                kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
                return 0;
            }
            @memcpy(@as([*]u8, @ptrFromInt(trace.addr(sid)))[0..found.sid.len], found.sid);
            domain_room.* = kernel32_path.copyAnsiString(Unit, found.domain, domain, domain_room.*);
            if (use != 0) trace.writeGuestPtr(use, found.use);
            return 1;
        }
    };
}

test "LookupAccountName asks for room, then gives the SID and the domain" {
    const S = struct {
        var name: [9:0]u8 = "everyone\x00".*;
        var sid: [28]u8 = undefined;
        var domain: [16]u8 = undefined;
        var sizes: [2]u32 = .{ 0, 0 };
        var use: u32 = 0;
    };
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const lookup = LookupAccountName(u8).lookup;
    const sizes = .{ @intFromPtr(&S.sizes[0]), @intFromPtr(&S.sizes[1]) };
    try std.testing.expectEqual(0, lookup(0, @intFromPtr(&S.name), 0, sizes[0], 0, sizes[1], 0));
    try std.testing.expectEqual([2]u32{ 12, 1 }, S.sizes);
    try std.testing.expectEqual(1, lookup(0, @intFromPtr(&S.name), @intFromPtr(&S.sid), sizes[0], @intFromPtr(&S.domain), sizes[1], @intFromPtr(&S.use)));
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 }, S.sid[0..12]);
    try std.testing.expectEqual([2]u32{ 0, 5 }, [2]u32{ S.domain[0], S.use });
}

/// Makes an ACL of the entries that name a SID, for LocalFree. Implementation status:
/// Partially implemented (the entries of `old_acl` and of names are left out)
pub fn SetEntriesInAcl(count: u32, entries: usize, old_acl: usize, new_acl: usize) callconv(w32cc.WINAPI) u32 {
    const ExplicitAccess = extern struct { mask: u32, mode: u32, inheritance: u32, multiple: u32, operation: u32, form: u32, kind: u32, name: u32 };
    const Ace = extern struct { kind: u8, flags: u8, size: u16, mask: u32 };
    const ERROR_NOT_ENOUGH_MEMORY = 8;
    const ERROR_INVALID_PARAMETER = 87;
    _ = old_acl;
    if (new_acl == 0 or (count > 0 and entries == 0) or count > 256) return ERROR_INVALID_PARAMETER;
    var bytes: [0x8000]u8 = undefined;
    var used: usize = 8;
    var aces: u16 = 0;
    if (count > 0) for (@as([*]align(1) const ExplicitAccess, @ptrFromInt(trace.addr(entries)))[0..count]) |entry| {
        if (entry.form != 0 or entry.name == 0 or entry.mode == 0 or entry.mode > 3) continue; // TRUSTEE_IS_SID; GRANT_ACCESS, SET_ACCESS, DENY_ACCESS
        const sid: [*]const u8 = @ptrFromInt(trace.addr(entry.name));
        const sid_size = 8 + @as(usize, sid[1]) * 4;
        const size = @sizeOf(Ace) + sid_size;
        if (used + size > bytes.len) return ERROR_NOT_ENOUGH_MEMORY;
        @as(*align(1) Ace, @ptrCast(&bytes[used])).* = .{ .kind = @intFromBool(entry.mode == 3), .flags = @truncate(entry.inheritance), .size = @intCast(size), .mask = entry.mask };
        @memcpy(bytes[used + @sizeOf(Ace) ..][0..sid_size], sid[0..sid_size]);
        used += size;
        aces += 1;
    };
    @as(*align(1) [4]u16, @ptrCast(&bytes)).* = .{ 2, @intCast(used), aces, 0 }; // ACL_REVISION
    const acl: [*]u8 = @ptrCast(@import("../kernel32/mem.zig").LocalAlloc(0, used) orelse return ERROR_NOT_ENOUGH_MEMORY);
    @memcpy(acl[0..used], bytes[0..used]);
    trace.writeGuestPtr(new_acl, shared.hostToGuest(@intFromPtr(acl)));
    return 0;
}

test "SetEntriesInAcl lists each SID with its rights" {
    const S = struct {
        var sid: [12]u8 = .{ 1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 }; // Everyone
        var entries: [1][8]u32 = undefined;
        var acl: u32 = 0;
    };
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    S.entries[0] = .{ 0x1F0001, 2, 0, 0, 0, 0, 0, @intCast(@intFromPtr(&S.sid)) };
    try std.testing.expectEqual(0, SetEntriesInAcl(1, @intFromPtr(&S.entries), 0, @intFromPtr(&S.acl)));
    const acl: [*]const u8 = @ptrFromInt(trace.addr(S.acl));
    defer _ = @import("../kernel32/mem.zig").LocalFree(@ptrFromInt(trace.addr(S.acl)));
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 28, 0, 1, 0, 0, 0, 0, 0, 20, 0, 1, 0, 0x1F, 0 }, acl[0..16]);
    try std.testing.expectEqualSlices(u8, &S.sid, acl[16..28]);
    try std.testing.expectEqual(87, SetEntriesInAcl(1, 0, 0, @intFromPtr(&S.acl)));
}

test "FreeSid returns NULL" {
    const authority: [6]u8 = @splat(0);
    const sid = allocateSid(@intFromPtr(&authority), 1, &@splat(0)).?;
    try std.testing.expectEqual(@as(usize, 0), FreeSid(@intFromPtr(sid)));
    try std.testing.expectEqual(@as(usize, 0), FreeSid(0));
}

/// Determines whether a security descriptor grants a specified set of access rights.
/// Implementation status: Partially implemented (grants every access asked for)
pub fn AccessCheck(pSecurityDescriptor: usize, ClientToken: usize, DesiredAccess: u32, GenericMapping: usize, PrivilegeSet: usize, PrivilegeSetLength: usize, GrantedAccess: ?*u32, AccessStatus: ?*i32) callconv(w32cc.WINAPI) i32 {
    _ = .{ pSecurityDescriptor, ClientToken, DesiredAccess, GenericMapping, PrivilegeSet, PrivilegeSetLength };
    if (trace.enable_tracing) trace.print("ADVAPI32: AccessCheck -> TRUE (access granted)\n", .{});
    if (GrantedAccess) |p| p.* = DesiredAccess;
    if (AccessStatus) |p| p.* = 1; // TRUE = access granted
    return 1; // TRUE
}

test "each allocated SID keeps its own bytes until it is freed" {
    const nt_authority = [_]u8{ 0, 0, 0, 0, 0, 5 };
    var admins: [2]u32 = .{ 0, 0xAAAAAAAA };
    var system: [2]u32 = .{ 0, 0xAAAAAAAA };
    try std.testing.expectEqual(@as(i32, 1), stub_AllocateAndInitializeSid(@intFromPtr(&nt_authority), 2, 32, 544, 0, 0, 0, 0, 0, 0, @intFromPtr(&admins)));
    try std.testing.expectEqual(@as(i32, 1), stub_AllocateAndInitializeSid(@intFromPtr(&nt_authority), 1, 18, 0, 0, 0, 0, 0, 0, 0, @intFromPtr(&system)));
    try std.testing.expect(admins[0] != system[0]);
    try std.testing.expectEqual(@as(u32, 0xAAAAAAAA), admins[1]);
}
