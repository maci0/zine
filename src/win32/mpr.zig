//! MPR.dll (Multiple Provider Router) — Windows Networking stubs.

const env = @import("../loader/env.zig");
const shared = @import("shared.zig");

/// The WNet functions and their argument counts.
const functions = .{
    .{ "WNetAddConnectionA", 3 },
    .{ "WNetAddConnection2A", 4 },
    .{ "WNetAddConnection2W", 4 },
    .{ "WNetAddConnection3A", 5 },
    .{ "WNetCancelConnectionA", 2 },
    .{ "WNetCancelConnection2A", 3 },
    .{ "WNetCancelConnection2W", 3 },
    .{ "WNetGetConnectionA", 3 },
    .{ "WNetGetConnectionW", 3 },
    .{ "WNetOpenEnumA", 5 },
    .{ "WNetOpenEnumW", 5 },
    .{ "WNetEnumResourceA", 4 },
    .{ "WNetEnumResourceW", 4 },
    .{ "WNetCloseEnum", 1 },
    .{ "WNetGetUniversalNameA", 4 },
    .{ "WNetUseConnectionA", 8 },
    .{ "WNetGetNetworkInformationA", 2 },
    .{ "WNetGetResourceInformationA", 4 },
    .{ "WNetGetLastErrorA", 5 },
    .{ "WNetGetLastErrorW", 5 },
    .{ "WNetGetUserA", 3 },
    .{ "WNetGetProviderNameA", 3 },
    .{ "WNetAddConnection3W", 5 },
    .{ "WNetConnectionDialog", 2 },
    .{ "WNetDisconnectDialog", 2 },
};

/// Every function returns ERROR_NO_NETWORK: 0 would be NO_ERROR, with which
/// WNetEnumResource announces entries for as long as the caller asks.
pub fn register(environment: *env.Environment) !void {
    inline for (functions) |f| try environment.addBuiltinExportComptime("MPR.dll", f[0], shared.failing(f[1], 1222));
}
