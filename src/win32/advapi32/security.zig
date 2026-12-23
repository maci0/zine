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

/// Implementation status: Partially implemented
pub fn AdjustTokenPrivileges(TokenHandle: usize, DisableAllPrivileges: i32, NewState: usize, BufferLength: u32, PreviousState: usize, ReturnLength: usize) callconv(w32cc.WINAPI) i32 {
    _ = TokenHandle;
    _ = DisableAllPrivileges;
    _ = NewState;
    _ = BufferLength;
    _ = PreviousState;
    _ = ReturnLength;
    if (trace.enable_tracing) trace.print("ADVAPI32: AdjustTokenPrivileges\n", .{});
    return 1;
}

/// Implementation status: Stub
pub fn stub_LookupPrivilegeValueW(lpSystemName: usize, lpName: usize, lpLuid: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpSystemName;
    _ = lpName;
    _ = lpLuid;
    if (trace.enable_tracing) trace.print("ADVAPI32: LookupPrivilegeValueW -> 0\n", .{});
    return 0;
}

/// Implementation status: Stub
pub fn stub_GetTokenInformation(TokenHandle: usize, TokenInformationClass: u32, TokenInformation: usize, TokenInformationLength: u32, ReturnLength: usize) callconv(w32cc.WINAPI) i32 {
    _ = TokenHandle;
    _ = TokenInformationClass;
    _ = TokenInformation;
    _ = TokenInformationLength;
    if (ReturnLength != 0) trace.writeGuestPtr(ReturnLength, 0);
    if (trace.enable_tracing) trace.print("ADVAPI32: GetTokenInformation -> 0\n", .{});
    return 0;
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
pub fn stub_SetFileSecurityW(lpFileName: usize, SecurityInformation: u32, pSecurityDescriptor: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpFileName;
    _ = SecurityInformation;
    _ = pSecurityDescriptor;
    if (trace.enable_tracing) trace.print("ADVAPI32: SetFileSecurityW -> 0\n", .{});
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
    // byte (with the first subauthority identical), must still be unequal —
    // a comparison over fixed 8 bytes, or over count bytes only, passes
    // both of these while answering wrong.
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

test "FreeSid returns NULL" {
    const authority: [6]u8 = @splat(0);
    const sid = allocateSid(@intFromPtr(&authority), 1, &@splat(0)).?;
    try std.testing.expectEqual(@as(usize, 0), FreeSid(@intFromPtr(sid)));
    try std.testing.expectEqual(@as(usize, 0), FreeSid(0));
}

// Security / account lookup

/// LookupAccountNameW — stub returns FALSE (not found).
pub fn stub_LookupAccountNameW(lpSystemName: usize, lpAccountName: usize, Sid: usize, cbSid: usize, ReferencedDomainName: usize, cchReferencedDomainName: usize, peUse: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ lpSystemName, lpAccountName, Sid, cbSid, ReferencedDomainName, cchReferencedDomainName, peUse };
    if (trace.enable_tracing) trace.print("ADVAPI32: LookupAccountNameW -> 0\n", .{});
    return 0;
}

/// LookupAccountSidA — stub returns FALSE (not found).
pub fn stub_LookupAccountSidA(lpSystemName: usize, Sid: usize, Name: usize, cchName: usize, ReferencedDomainName: usize, cchReferencedDomainName: usize, peUse: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ lpSystemName, Sid, Name, cchName, ReferencedDomainName, cchReferencedDomainName, peUse };
    if (trace.enable_tracing) trace.print("ADVAPI32: LookupAccountSidA -> 0\n", .{});
    return 0;
}

/// DeleteAce — stub returns TRUE.
pub fn stub_DeleteAce(pAcl: usize, dwAceIndex: u32) callconv(w32cc.WINAPI) i32 {
    _ = .{ pAcl, dwAceIndex };
    if (trace.enable_tracing) trace.print("ADVAPI32: DeleteAce -> 1\n", .{});
    return 1;
}

/// Determines whether a security descriptor grants a specified set of access rights.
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
