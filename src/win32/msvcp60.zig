//! MSVCP60.dll registration.

const env = @import("../loader/env.zig");

/// Registers MSVCP60.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "msvcp60.dll";

    // --- std::basic_string<char> ---
    const string = @import("msvcp60/string.zig");
    const bs = "?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@";
    try environment.addBuiltinExportComptimeCC(m, "??0" ++ bs ++ "QAE@ABV?$allocator@D@1@@Z", string.construct, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??0" ++ bs ++ "QAE@ABV01@@Z", string.constructCopy, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??0" ++ bs ++ "QAE@PBDABV?$allocator@D@1@@Z", string.constructText, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??0" ++ bs ++ "QAE@PBDIABV?$allocator@D@1@@Z", string.constructChars, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??0" ++ bs ++ "QAE@IDABV?$allocator@D@1@@Z", string.constructFilled, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??0" ++ bs ++ "QAE@ABV01@IIABV?$allocator@D@1@@Z", string.constructPart, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??1" ++ bs ++ "QAE@XZ", string.destroy, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??4" ++ bs ++ "QAEAAV01@ABV01@@Z", string.assign, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??4" ++ bs ++ "QAEAAV01@PBD@Z", string.assignText, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??Y" ++ bs ++ "QAEAAV01@PBD@Z", string.appendText, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??Y" ++ bs ++ "QAEAAV01@D@Z", string.appendChar, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??A" ++ bs ++ "QAEAADI@Z", string.index, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "?find@" ++ bs ++ "QBEIPBDI@Z", string.find, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "?erase@" ++ bs ++ "QAEAAV12@II@Z", string.erase, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "?insert@" ++ bs ++ "QAEAAV12@IPBDI@Z", string.insert, .thiscall);
    const operand = "std@@YA_NABV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@0@";
    try environment.addBuiltinExportComptime(m, "??8" ++ operand ++ "PBD@Z", string.equalsText);
    try environment.addBuiltinExportComptime(m, "??9" ++ operand ++ "PBD@Z", string.differsFromText);
    try environment.addBuiltinExportComptime(m, "??9" ++ operand ++ "0@Z", string.differs);
    try environment.addBuiltinExportComptime(m, "??M" ++ operand ++ "0@Z", string.isLess);
    try environment.addBuiltinDataExport(m, "?npos@" ++ bs ++ "2IB", @intFromPtr(&string.npos), @sizeOf(u32));
    try environment.addBuiltinDataExport(m, string.empty_name, @intFromPtr(&string.empty), 1);

    // --- _Lockit ---
    try environment.addBuiltinExportComptime(m, "??0_Lockit@std@@QAE@XZ", stub_noop_thiscall);
    try environment.addBuiltinExportComptime(m, "??1_Lockit@std@@QAE@XZ", stub_noop_thiscall);

    // --- ostrstream and the basic_ostream<char> inserters ---
    const ss = @import("msvcp60/strstream.zig");
    const os = "?$basic_ostream@DU?$char_traits@D@std@@@std@@";
    try environment.addBuiltinExportComptimeCC(m, "??0ostrstream@std@@QAE@PADHH@Z", ss.construct, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??1ostrstream@std@@UAE@XZ", ss.destroy, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??1?$basic_ios@DU?$char_traits@D@std@@@std@@UAE@XZ", ss.destroy, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??1ios_base@std@@UAE@XZ", ss.destroy, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??6" ++ os ++ "QAEAAV01@K@Z", ss.putUnsignedLong, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??6" ++ os ++ "QAEAAV01@I@Z", ss.putUnsignedInt, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??6" ++ os ++ "QAEAAV01@H@Z", ss.putInt, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??6" ++ os ++ "QAEAAV01@G@Z", ss.putUnsignedShort, .thiscall);
    try environment.addBuiltinExportComptimeCC(m, "??6" ++ os ++ "QAEAAV01@F@Z", ss.putShort, .thiscall);
    try environment.addBuiltinExportComptime(m, "??6std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@0@AAV10@D@Z", ss.putChar);
    try environment.addBuiltinExportComptime(m, "??6std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@0@AAV10@PBD@Z", ss.putString);
    try environment.addBuiltinExportComptime(m, "?ends@std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@1@AAV21@@Z", ss.ends);
    try environment.addBuiltinExportComptime(m, "?setw@std@@YA?AU?$_Smanip@H@1@H@Z", ss.setw);
    try environment.addBuiltinExportComptime(m, ss.setw_fn_name, ss.setWidth);
    try environment.addBuiltinDataExport(m, "??_7?$basic_ios@DU?$char_traits@D@std@@@std@@6B@", ss.vftableAddr(), 16);
    try environment.addBuiltinDataExport(m, "?_Fpz@std@@3_JB", @intFromPtr(&ss.fpz), @sizeOf(@TypeOf(ss.fpz)));
}

const w32cc = @import("../calling_convention.zig");

// thiscall no-op: ignored this pointer, returns void
fn stub_noop_thiscall() callconv(w32cc.WINAPI) void {}
