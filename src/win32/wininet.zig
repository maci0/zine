//! WININET.dll registration.

const env = @import("../loader/env.zig");
const shared = @import("shared.zig");

const ERROR_INTERNET_CANNOT_CONNECT: u32 = 12029;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "InternetOpenA", shared.answering(5, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetOpenW", shared.answering(5, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetOpenUrlA", shared.answering(6, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetOpenUrlW", shared.answering(6, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetReadFile", shared.answering(4, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "HttpQueryInfoA", shared.answering(5, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "HttpQueryInfoW", shared.answering(5, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetSetOptionA", shared.answering(4, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetSetOptionW", shared.answering(4, 0, .{ .last_error = ERROR_INTERNET_CANNOT_CONNECT }) },
    .{ "InternetCloseHandle", shared.answering(1, 1, .{}) },
};

/// Registers WININET.dll functions with the environment.
/// Implementation status: Stub (reports offline / cannot connect)
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("WININET.dll", exports);
}
