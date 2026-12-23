//! MSPDB60.dll stub registration.
//!
//! Provides no-op stubs for the Minimal Rebuild Engine (MRE) and PDB functions
//! imported by CL.EXE and LINK.EXE. Returning 0/failure causes CL to fall back
//! to non-incremental compilation and LINK to skip PDB generation.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const stub_args = @import("shared.zig").stub_args;

/// A cdecl function that returns `result`. The caller pops the arguments, so
/// none are declared.
fn cdeclStub(comptime result: u32) fn () callconv(.c) u32 {
    return struct {
        fn stub() callconv(.c) u32 {
            if (trace.enable_tracing) trace.print("MSPDB60: PDB stub -> {d}\n", .{result});
            return result;
        }
    }.stub;
}

/// Every export with its convention, shared with the standalone DLL. A
/// decorated `_Name@N` or `SG` is stdcall; `SA` and the plain names are cdecl.
pub const exports = .{
    // The Minimal Rebuild Engine, for CL.EXE: 0 is FALSE, and CL falls back to a
    // full compilation.
    .{ "_MREDrvOneTimeInit@4", stub_args(1), .stdcall },
    .{ "_MREQueryMreDrv@8", stub_args(2), .stdcall },
    .{ "_MREFOpenByName@24", stub_args(6), .stdcall },
    .{ "_MREDrvFUpdateTargetFile@12", stub_args(3), .stdcall },
    .{ "_MREDrvFFilesOutOfDate@8", stub_args(2), .stdcall },
    .{ "_MREDrvFRelease@4", stub_args(1), .stdcall },
    .{ "_MREFClose@8", stub_args(2), .stdcall },
    .{ "_MREDrvFSuccessfulCompile@16", stub_args(4), .stdcall },
    // PDB, for LINK.EXE and C1.DLL: 0 is failure, and LINK writes no PDB.
    .{ "?OpenValidate3@PDB@@SAHPBD0PAJQAD2PAK3PAPAU1@@Z", &cdeclStub(0), .cdecl },
    .{ "TruncStFromSz", &cdeclStub(0), .cdecl },
    .{ "SigForPbCb", &cdeclStub(0), .cdecl },
    .{ "?OpenEx@PDB@@SAHPAD0KJPAJQADPAPAU1@@Z", &cdeclStub(0), .cdecl },
    .{ "?open@NameMap@@SAHPAUPDB@@HPAPAU1@@Z", &cdeclStub(0), .cdecl },
    .{ "?open@ILStore@@SAHPAUPDB@@HPAPAU1@@Z", &cdeclStub(0), .cdecl },
    .{ "PDBQueryLastError", &cdeclStub(0), .cdecl },
    .{ "PDBExportValidateInterface", &cdeclStub(1), .cdecl }, // the interface version matches
    .{ "TypesQueryTiForCVRecordEx", &cdeclStub(0), .cdecl },
    .{ "?FOpen@MREngine@@SGHPAPAU1@PAUMreToPdb@@HH@Z", stub_args(4), .stdcall },
};

/// Registers MSPDB60.dll functions with the environment.
pub fn register(environment: *env.Environment) !void {
    inline for (exports) |e| try environment.addBuiltinExportComptimeCC("MSPDB60.dll", e[0], e[1], e[2]);
}
