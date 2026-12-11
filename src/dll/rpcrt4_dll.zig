//! RPCRT4.dll export definitions

const rpcrt4 = @import("win32").rpcrt4;

comptime {
    _ = @import("dll_common.zig");

    @export(&rpcrt4.stub_UuidCreate, .{ .name = "UuidCreate" });
    @export(&rpcrt4.stub_UuidToStringA, .{ .name = "UuidToStringA" });
    @export(&rpcrt4.stub_RpcStringFreeA, .{ .name = "RpcStringFreeA" });
}
