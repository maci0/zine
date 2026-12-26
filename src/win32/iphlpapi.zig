//! IPHLPAPI.dll registration.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");

const NO_ERROR: u32 = 0;
const ERROR_INVALID_PARAMETER: u32 = 87;
const ERROR_INSUFFICIENT_BUFFER: u32 = 122;

fn emptyTable(table_ptr: usize, pdwSize: ?*align(1) u32) u32 {
    const size_ptr = pdwSize orelse return ERROR_INVALID_PARAMETER;
    if (table_ptr == 0 or size_ptr.* < 4) {
        size_ptr.* = 4;
        return ERROR_INSUFFICIENT_BUFFER;
    }
    @as(*align(1) u32, @ptrFromInt(trace.addr(table_ptr))).* = 0;
    size_ptr.* = 4;
    return NO_ERROR;
}

/// Retrieves the interface-to-IPv4 address mapping table.
/// Implementation status: Stub (reports zero interfaces)
pub fn GetIpAddrTable(pIpAddrTable: usize, pdwSize: ?*align(1) u32, _: i32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("IPHLPAPI: GetIpAddrTable(0x{x}) -> empty\n", .{pIpAddrTable});
    return emptyTable(pIpAddrTable, pdwSize);
}

/// Retrieves the IPv4 TCP connection table.
/// Implementation status: Stub (reports zero connections)
pub fn GetTcpTable(pTcpTable: usize, pdwSize: ?*align(1) u32, _: i32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("IPHLPAPI: GetTcpTable(0x{x}) -> empty\n", .{pTcpTable});
    return emptyTable(pTcpTable, pdwSize);
}

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "GetIpAddrTable", &GetIpAddrTable },
    .{ "GetTcpTable", &GetTcpTable },
};

/// Registers IPHLPAPI.dll functions with the environment.
/// Implementation status: Stub
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("IPHLPAPI.dll", exports);
}
