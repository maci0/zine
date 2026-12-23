//! WSOCK32.dll export definitions

const common = @import("winsock_common.zig");

comptime {
    @export(&common.stub1_ret_usize, .{ .name = "inet_addr" });
}
