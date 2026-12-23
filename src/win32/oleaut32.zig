//! OLEAUT32.dll registration.

const env = @import("../loader/env.zig");
const ordinals = @import("ordinals.zig");
const stubs = @import("ole32/com.zig");
const failing = @import("shared.zig").failing;

// Variants are not copied or converted, which S_OK would deny.
const DISP_E_TYPEMISMATCH = 0x80020005;
const DISP_E_BADVARTYPE = 0x80020008;

/// Every export by name, shared with the standalone DLL.
pub const exports = .{
    .{ "SysFreeString", &stubs.SysFreeString },
    .{ "SysAllocStringLen", &stubs.SysAllocStringLen },
    .{ "SysReAllocStringLen", &stubs.SysReAllocStringLen },
    .{ "SysAllocString", &stubs.SysAllocString },
    .{ "SysStringLen", &stubs.SysStringLen },
    .{ "SysStringByteLen", &stubs.SysStringByteLen },
    .{ "VariantClear", &stubs.VariantClear },
    .{ "VariantInit", &stubs.VariantInit },
    .{ "VariantChangeTypeEx", failing(5, DISP_E_TYPEMISMATCH) },
    .{ "VariantCopyInd", failing(2, DISP_E_BADVARTYPE) },
};

/// Registers OLEAUT32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "oleaut32.dll";
    // Ordinal exports
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SysAllocString, stubs.SysAllocString);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SysFreeString, stubs.SysFreeString);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SysAllocStringByteLen, stubs.SysAllocStringByteLen);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SysAllocStringLen, stubs.SysAllocStringLen);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SysStringLen, stubs.SysStringLen);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SysStringByteLen, stubs.SysStringByteLen);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.VariantInit, stubs.VariantInit);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.VariantClear, stubs.VariantClear);
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.VariantChangeType, failing(4, DISP_E_TYPEMISMATCH));
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.VariantCopy, failing(2, DISP_E_BADVARTYPE));
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.VariantCopyInd, failing(2, DISP_E_BADVARTYPE));
    try environment.addBuiltinExportComptime(m, ordinals.OLEAUT32.SafeArrayGetElement, failing(3, 0x80070057)); // E_INVALIDARG
    try environment.addBuiltinExports(m, exports);
}
