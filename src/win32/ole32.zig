//! OLE32.dll registration.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const shared = @import("shared.zig");
const stubs = @import("ole32/com.zig");

/// A function without an implementation. It returns E_NOTIMPL: 0 is S_OK, after
/// which the caller uses the output that was never set.
fn missing(comptime argc: usize) @TypeOf(shared.stub_args(argc)) {
    return shared.failing(argc, 0x80004001);
}

/// Every export by name, shared with the standalone DLL.
pub const exports = .{
    .{ "CoInitialize", &stubs.stub_CoInitialize },
    .{ "CoInitializeEx", &stubs.stub_CoInitializeEx },
    .{ "CoUninitialize", &stubs.stub_CoUninitialize },
    .{ "CoCreateInstance", &stubs.stub_CoCreateInstance },
    .{ "CoCreateGuid", &stubs.stub_CoCreateGuid },
    .{ "CoTaskMemAlloc", &stubs.CoTaskMemAlloc },
    .{ "CoTaskMemFree", &stubs.stub_CoTaskMemFree },
    .{ "DoDragDrop", &stubs.stub_DoDragDrop },
    .{ "OleUninitialize", &stubs.stub_CoUninitialize },
    .{ "ReleaseStgMedium", shared.stub_args(1) },
    .{ "OleInitialize", &stubs.stub_CoInitialize },
    .{ "RegisterDragDrop", shared.stub_args(2) },
    .{ "RevokeDragDrop", shared.stub_args(1) },
    .{ "CoInitializeSecurity", shared.stub_args(9) },
    .{ "CoSetProxyBlanket", shared.stub_args(8) },
    .{ "IsEqualGUID", &IsEqualGUID },
    .{ "StringFromCLSID", missing(2) },
    .{ "WriteFmtUserTypeStg", missing(3) },
    .{ "WriteClassStg", missing(2) },
    .{ "StgOpenStorage", missing(6) },
    .{ "OleRegGetUserType", missing(3) },
    .{ "ReadClassStg", missing(2) },
    .{ "StgCreateDocfileOnILockBytes", missing(4) },
    .{ "CreateILockBytesOnHGlobal", missing(3) },
    .{ "CreateStreamOnHGlobal", missing(3) },
    .{ "CreateItemMoniker", missing(3) },
    .{ "StgCreateDocfile", missing(4) },
    .{ "CLSIDFromString", missing(2) },
    .{ "CoGetInterfaceAndReleaseStream", missing(3) },
    .{ "CoMarshalInterThreadInterfaceInStream", missing(3) },
    .{ "CoGetMalloc", missing(2) },
};

/// Registers OLE32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    @import("ole32/wmi.zig").registerVtables();
    try environment.addBuiltinExports("ole32.dll", exports);
}

/// Implementation status: Fully implemented
fn IsEqualGUID(a: usize, b: usize) callconv(w32cc.WINAPI) i32 {
    const Guid = *align(1) const u128;
    return @intFromBool(@as(Guid, @ptrFromInt(trace.addr(a))).* == @as(Guid, @ptrFromInt(trace.addr(b))).*);
}
