//! NDDEAPI.dll registration.

const env = @import("../loader/env.zig");
const ordStr = @import("ordinals.zig").ordStr;
const shared = @import("shared.zig");

/// NDDEAPI.dll exports by ordinal only: the ANSI entry point at
/// 500 + `offset` and its Unicode twin at 600 + `offset`.
pub const functions = [_]struct { name: []const u8, offset: u16, argc: usize }{
    .{ .name = "NDdeShareAdd", .offset = 0, .argc = 5 },
    .{ .name = "NDdeShareDel", .offset = 1, .argc = 3 },
    .{ .name = "NDdeShareEnum", .offset = 2, .argc = 6 },
    .{ .name = "NDdeShareGetInfo", .offset = 3, .argc = 7 },
    .{ .name = "NDdeShareSetInfo", .offset = 4, .argc = 6 },
    .{ .name = "NDdeGetErrorString", .offset = 5, .argc = 3 },
    .{ .name = "NDdeIsValidShareName", .offset = 6, .argc = 1 },
    .{ .name = "NDdeIsValidAppTopicList", .offset = 7, .argc = 1 },
    .{ .name = "NDdeGetShareSecurity", .offset = 9, .argc = 6 },
    .{ .name = "NDdeSetShareSecurity", .offset = 10, .argc = 4 },
    .{ .name = "NDdeGetTrustedShare", .offset = 11, .argc = 5 },
    .{ .name = "NDdeSetTrustedShare", .offset = 12, .argc = 3 },
    .{ .name = "NDdeTrustedShareEnum", .offset = 13, .argc = 6 },
};

/// NDDE_NOT_IMPLEMENTED, since 0 is NDDE_NO_ERROR. The two functions of one
/// argument return a BOOL, in which 0 means "not valid".
pub fn stub(comptime argc: usize) @TypeOf(shared.stub_args(argc)) {
    return shared.failing(argc, if (argc == 1) 0 else 14);
}

/// Registers NDDEAPI.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "NDDEAPI.dll";
    inline for (functions) |function| {
        inline for (.{ 500, 600 }) |base| {
            try environment.addBuiltinExportComptime(m, ordStr(base + function.offset), stub(function.argc));
        }
    }
}
