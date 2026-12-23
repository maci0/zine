//! Minimal WMI stub for cpuidsdk.dll
//! Implements: IWbemLocator → IWbemServices → IEnumWbemClassObject → IWbemClassObject
//!
//! cpuidsdk queries "SELECT * FROM Win32_Processor" and reads properties
//! like "Name", "MaxClockSpeed", "NumberOfCores", etc.

const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const shared = @import("../shared.zig");
const com = @import("com.zig");
const platform = @import("../../platform.zig");
const comPtr = @import("../../x86/thunks.zig").comPtr;
const noop = @import("../com_noop.zig").noop;
const failing = @import("../com_noop.zig").failing;

/// CLSID for WbemLocator: {4590F811-1D3A-11D0-891F-00AA004B2E24}
pub const CLSID_WbemLocator = [16]u8{
    0x11, 0xF8, 0x90, 0x45, 0x3A, 0x1D, 0xD0, 0x11,
    0x89, 0x1F, 0x00, 0xAA, 0x00, 0x4B, 0x2E, 0x24,
};

// --- Common COM stubs ---

fn comQueryInterface(this: usize, riid: usize, ppv: usize) callconv(w32cc.WINAPI) i32 {
    _ = riid;
    if (ppv != 0) trace.writeGuestPtr(ppv, this); // return self
    return 0; // S_OK
}
fn comAddRef(_: usize) callconv(w32cc.WINAPI) u32 {
    return 1;
}
fn comRelease(_: usize) callconv(w32cc.WINAPI) u32 {
    return 1;
}

const WBEM_E_NOT_FOUND: u32 = 0x80041002;
const WBEM_E_NOT_SUPPORTED: u32 = 0x8004100C;

/// A slot zine does not implement; `argc` counts `this`.
fn unsupported(comptime argc: usize) u32 {
    return failing(argc, WBEM_E_NOT_SUPPORTED);
}

/// The interface pointer guest code holds: one 32-bit slot naming the vtable.
fn Object(comptime method_count: usize) type {
    return extern struct {
        const Self = @This();

        vtable_ptr: u32 = 0,
        vtable: [3 + method_count]u32 = @splat(0),

        fn init(self: *Self, methods: [method_count]u32) void {
            self.vtable[0..3].* = .{
                comPtr(comQueryInterface, "IUnknown::QueryInterface"),
                comPtr(comAddRef, "IUnknown::AddRef"),
                comPtr(comRelease, "IUnknown::Release"),
            };
            self.vtable[3..].* = methods;
            self.vtable_ptr = @truncate(@intFromPtr(&self.vtable));
        }
    };
}

var wbem_locator_obj: Object(1) = .{};
var wbem_services_obj: Object(23) = .{};
var wbem_enum_obj: Object(5) = .{};
var wbem_class_obj: Object(24) = .{};
var wbem_context_obj: Object(9) = .{};
var unsecured_obj: Object(1) = .{};

/// Fills the vtables in wbemcli.h order. The callee pops the arguments, so
/// each slot's count is ABI.
pub fn registerVtables() void {
    wbem_locator_obj.init(.{comPtr(wbemLocatorConnectServer, "IWbemLocator::ConnectServer")});
    wbem_services_obj.init(.{
        unsupported(6), // OpenNamespace
        unsupported(2), // CancelAsyncCall
        unsupported(3), // QueryObjectSink
        unsupported(6), // GetObject
        unsupported(5), // GetObjectAsync
        unsupported(5), // PutClass
        unsupported(5), // PutClassAsync
        unsupported(5), // DeleteClass
        unsupported(5), // DeleteClassAsync
        unsupported(5), // CreateClassEnum
        unsupported(5), // CreateClassEnumAsync
        unsupported(5), // PutInstance
        unsupported(5), // PutInstanceAsync
        unsupported(5), // DeleteInstance
        unsupported(5), // DeleteInstanceAsync
        comPtr(wbemServicesCreateInstanceEnum, "IWbemServices::CreateInstanceEnum"),
        unsupported(5), // CreateInstanceEnumAsync
        comPtr(wbemServicesExecQuery, "IWbemServices::ExecQuery"),
        unsupported(6), // ExecQueryAsync
        unsupported(6), // ExecNotificationQuery
        unsupported(6), // ExecNotificationQueryAsync
        unsupported(8), // ExecMethod
        unsupported(7), // ExecMethodAsync
    });
    wbem_enum_obj.init(.{
        comPtr(wbemEnumReset, "IEnumWbemClassObject::Reset"),
        comPtr(wbemEnumNext, "IEnumWbemClassObject::Next"),
        unsupported(3), // NextAsync
        unsupported(2), // Clone
        unsupported(3), // Skip
    });
    wbem_class_obj.init(.{
        unsupported(2), // GetQualifierSet
        comPtr(wbemClassGet, "IWbemClassObject::Get"),
        unsupported(5), // Put
        unsupported(2), // Delete
        unsupported(5), // GetNames
        unsupported(2), // BeginEnumeration
        unsupported(6), // Next
        unsupported(1), // EndEnumeration
        unsupported(3), // GetPropertyQualifierSet
        unsupported(2), // Clone
        unsupported(3), // GetObjectText
        unsupported(3), // SpawnDerivedClass
        unsupported(3), // SpawnInstance
        unsupported(3), // CompareTo
        unsupported(3), // GetPropertyOrigin
        unsupported(2), // InheritsFrom
        unsupported(5), // GetMethod
        unsupported(5), // PutMethod
        unsupported(2), // DeleteMethod
        unsupported(2), // BeginMethodEnumeration
        unsupported(5), // NextMethod
        unsupported(1), // EndMethodEnumeration
        unsupported(3), // GetMethodQualifierSet
        unsupported(3), // GetMethodOrigin
    });
    // Accepts values without keeping them: no query reads its context.
    wbem_context_obj.init(.{
        unsupported(2), // Clone
        unsupported(3), // GetNames
        unsupported(2), // BeginEnumeration
        unsupported(4), // Next
        noop(1, null), // EndEnumeration
        noop(4, null), // SetValue
        failing(4, WBEM_E_NOT_FOUND), // GetValue
        noop(3, null), // DeleteValue
        noop(1, null), // DeleteAll
    });
    unsecured_obj.init(.{comPtr(unsecuredCreateObjectStub, "IUnsecuredApartment::CreateObjectStub")});
}

// --- IWbemLocator ---
// vtable[3] = ConnectServer

fn wbemLocatorConnectServer(
    this: usize,
    strNetworkResource: usize,
    strUser: usize,
    strPassword: usize,
    strLocale: usize,
    lSecurityFlags: i32,
    strAuthority: usize,
    pCtx: usize,
    ppNamespace: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = .{ this, strNetworkResource, strUser, strPassword, strLocale, lSecurityFlags, strAuthority, pCtx };
    if (trace.enable_tracing) trace.print("WMI: IWbemLocator::ConnectServer\n", .{});
    if (ppNamespace != 0) {
        trace.writeGuestPtr(ppNamespace, @intFromPtr(&wbem_services_obj));
    }
    return 0; // S_OK (WBEM_S_NO_ERROR)
}

// --- IWbemServices ---
// vtable[20] = ExecQuery

fn wbemServicesCreateInstanceEnum(
    this: usize,
    strFilter: usize,
    lFlags: i32,
    pCtx: usize,
    ppEnum: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = .{ this, strFilter, lFlags, pCtx };
    if (trace.enable_tracing) trace.print("WMI: IWbemServices::CreateInstanceEnum\n", .{});
    if (ppEnum != 0) {
        enum_returned.store(false, .release);
        trace.writeGuestPtr(ppEnum, @intFromPtr(&wbem_enum_obj));
    }
    return 0; // WBEM_S_NO_ERROR
}

fn wbemServicesExecQuery(
    this: usize,
    strQueryLanguage: usize,
    strQuery: usize,
    lFlags: i32,
    pCtx: usize,
    ppEnum: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = .{ this, strQueryLanguage, lFlags, pCtx };
    if (trace.enable_tracing) {
        if (strQuery != 0) {
            // Read BSTR (wide string at strQuery, length prefix at strQuery-4)
            const wptr = @as([*]align(1) const u16, @ptrFromInt(strQuery));
            var buf: [128]u8 = undefined;
            var len: usize = 0;
            while (len < 127 and wptr[len] != 0) : (len += 1) buf[len] = @truncate(wptr[len]);
            trace.print("WMI: IWbemServices::ExecQuery('{s}')\n", .{buf[0..len]});
        }
    }
    if (ppEnum != 0) {
        enum_returned.store(false, .release); // reset enumerator
        trace.writeGuestPtr(ppEnum, @intFromPtr(&wbem_enum_obj));
    }
    return 0; // WBEM_S_NO_ERROR
}

// --- IEnumWbemClassObject ---
// vtable[4] = Next

/// Atomic: guest threads query/enumerate WMI concurrently; the plain bool
/// raced the reset in ExecQuery against the check-and-set in Next.
var enum_returned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn wbemEnumReset(_: usize) callconv(w32cc.WINAPI) i32 {
    enum_returned.store(false, .release);
    return 0; // WBEM_S_NO_ERROR
}

fn wbemEnumNext(
    this: usize,
    lTimeout: i32,
    uCount: u32,
    apObjects: usize,
    puReturned: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = .{ this, lTimeout };
    if (trace.enable_tracing) trace.print("WMI: IEnumWbemClassObject::Next(count={d})\n", .{uCount});
    if (uCount >= 1 and apObjects != 0 and !enum_returned.swap(true, .acq_rel)) {
        trace.writeGuestPtr(apObjects, @intFromPtr(&wbem_class_obj));
        if (puReturned != 0) trace.writeGuestPtr(puReturned, 1);
        return 0; // WBEM_S_NO_ERROR
    }
    if (puReturned != 0) trace.writeGuestPtr(puReturned, 0);
    return 1; // WBEM_S_FALSE (no more items)
}

// --- IWbemClassObject ---
// vtable[4] = Get(name, flags, pVal, pType, pFlavor)

fn wbemClassGet(
    this: usize,
    wszName: usize,
    lFlags: i32,
    pVal: usize,
    pType: usize,
    plFlavor: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = .{ this, lFlags };
    if (plFlavor != 0) trace.writeGuestPtr(plFlavor, 0);
    if (pType != 0) trace.writeGuestPtr(pType, 0);
    if (wszName == 0 or pVal == 0) return 0;

    // Read property name
    const wname = @as([*]align(1) const u16, @ptrFromInt(wszName));
    var nbuf: [64]u8 = undefined;
    var nlen: usize = 0;
    while (nlen < 63 and wname[nlen] != 0) : (nlen += 1) nbuf[nlen] = @truncate(wname[nlen]);
    const name = nbuf[0..nlen];

    if (trace.enable_tracing) trace.print("WMI: IWbemClassObject::Get('{s}')\n", .{name});

    // VARIANT at pVal: [vt:u16][pad:6][data:8]
    @memset(@as([*]u8, @ptrFromInt(pVal))[0..16], 0);

    if (std.ascii.eqlIgnoreCase(name, "Name") or std.ascii.eqlIgnoreCase(name, "Caption")) {
        setVariantBstr(pVal, "Intel Compatible Processor");
    } else if (std.ascii.eqlIgnoreCase(name, "MaxClockSpeed") or std.ascii.eqlIgnoreCase(name, "CurrentClockSpeed")) {
        setVariantI4(pVal, 3000); // 3000 MHz
    } else if (std.ascii.eqlIgnoreCase(name, "NumberOfCores")) {
        setVariantI4(pVal, 1);
    } else if (std.ascii.eqlIgnoreCase(name, "NumberOfLogicalProcessors") or std.ascii.eqlIgnoreCase(name, "ThreadCount")) {
        setVariantI4(pVal, 1);
    } else if (std.ascii.eqlIgnoreCase(name, "L2CacheSize")) {
        setVariantI4(pVal, 256); // 256 KB
    } else if (std.ascii.eqlIgnoreCase(name, "L3CacheSize")) {
        setVariantI4(pVal, 8192); // 8 MB
    } else if (std.ascii.eqlIgnoreCase(name, "Manufacturer")) {
        setVariantBstr(pVal, "GenuineIntel");
    } else if (std.ascii.eqlIgnoreCase(name, "Description") or std.ascii.eqlIgnoreCase(name, "ProcessorId")) {
        setVariantBstr(pVal, "x86 Family 6 Model 8 Stepping 3");
    } else if (std.ascii.eqlIgnoreCase(name, "Architecture")) {
        setVariantI4(pVal, 0); // x86
    } else if (std.ascii.eqlIgnoreCase(name, "Family")) {
        setVariantI4(pVal, 6);
    } else if (std.ascii.eqlIgnoreCase(name, "Model")) {
        setVariantBstr(pVal, "Unknown");
    } else if (std.ascii.eqlIgnoreCase(name, "TotalPhysicalMemory")) {
        setVariantBstr(pVal, "2147483648"); // 2 GB
    } else if (std.ascii.eqlIgnoreCase(name, "SMBiosMajorVersion")) {
        setVariantI4(pVal, 2); // SMBIOS 2.x
    } else if (std.ascii.eqlIgnoreCase(name, "SMBiosMinorVersion")) {
        setVariantI4(pVal, 3); // SMBIOS 2.3
    } else if (std.ascii.eqlIgnoreCase(name, "Size")) {
        setVariantI4(pVal, 100); // table size
    } else if (std.ascii.eqlIgnoreCase(name, "SMBiosData")) {
        setVariantSmbios(pVal);
    } else {
        @as(*align(1) u16, @ptrFromInt(pVal)).* = 1; // VT_NULL
    }
    return 0; // S_OK
}

fn setVariantBstr(pVal: usize, comptime str: []const u8) void {
    // VT_BSTR = 8
    @as(*align(1) u16, @ptrFromInt(pVal)).* = 8;
    // Allocate BSTR
    const bstr = allocBstrFromAscii(str);
    @as(*align(1) u32, @ptrFromInt(pVal + 8)).* = @intCast(bstr);
}

fn setVariantI4(pVal: usize, val: i32) void {
    // VT_I4 = 3
    @as(*align(1) u16, @ptrFromInt(pVal)).* = 3;
    @as(*align(1) i32, @ptrFromInt(pVal + 8)).* = val;
}

/// A minimal SMBIOS table: one Type 4 (Processor) entry and the end marker.
const smbios_table = [_]u8{
    4, 0x2A, 1, 0, // type, length (42 bytes for the 2.3 spec), handle
    1, // Socket Designation (string index 1)
    3, // Processor Type: Central Processor
    0xFE, // Processor Family: see Family2
    2, // Processor Manufacturer (string index 2)
    // Processor ID (8 bytes) — CPUID(1) result
    0x33, 0x06, 0x00, 0x00, // EAX: Family 6, Model 8, Stepping 3
    0xFF, 0xFB, 0x8B, 0x07, // EDX feature flags
    3, // Processor Version (string index 3)
    0x80, // Voltage: 3.3V
    0x64, 0x00, // External Clock: 100 MHz
    0xB8, 0x0B, // Max Speed: 3000 MHz
    0xB8, 0x0B, // Current Speed: 3000 MHz
} ++ @as([22]u8, @splat(0)) ++ // the entry's remaining bytes
    // Strings section: string1\0string2\0string3\0\0
    "Socket0\x00GenuineIntel\x00Intel Compatible Processor\x00\x00".* ++
    // End-of-table marker (Type 127): type, length, handle, double-null
    [_]u8{ 127, 4, 0xFF, 0xFF, 0, 0 };

fn setVariantSmbios(pVal: usize) void {
    // SAFEARRAY: cDims(2), fFeatures(2), cbElements(4), cLocks(4),
    //            pvData(4), rgsabound[0]={cElements(4), lLbound(4)}
    const data_size: u32 = smbios_table.len;
    const sa_size = 24 + data_size; // SAFEARRAY header + data
    const sa_ptr = shared.raw_alloc(sa_size) orelse return;
    const sa = @intFromPtr(sa_ptr);
    @memset(@as([*]u8, @ptrFromInt(sa))[0..sa_size], 0);
    @as(*align(1) u16, @ptrFromInt(sa)).* = 1; // cDims = 1
    @as(*align(1) u16, @ptrFromInt(sa + 2)).* = 0x0010; // fFeatures = FADF_FIXEDSIZE
    @as(*align(1) u32, @ptrFromInt(sa + 4)).* = 1; // cbElements = 1 byte
    @as(*align(1) u32, @ptrFromInt(sa + 12)).* = @intCast(sa + 24); // pvData
    @as(*align(1) u32, @ptrFromInt(sa + 16)).* = data_size; // rgsabound[0].cElements
    @memcpy(@as([*]u8, @ptrFromInt(sa + 24))[0..data_size], &smbios_table);

    @as(*align(1) u16, @ptrFromInt(pVal)).* = 0x2011; // VT_ARRAY|VT_UI1
    @as(*align(1) u32, @ptrFromInt(pVal + 8)).* = @intCast(sa);
}

fn allocBstrFromAscii(comptime str: []const u8) usize {
    const bstr = com.allocateBstr(null, str.len) orelse return 0;
    for (bstr[0..str.len], str) |*unit, char| unit.* = char;
    return @intFromPtr(bstr);
}

// --- IUnsecuredApartment ---
// CLSID: {49bd2028-1523-11d1-ad79-00c04fd8fdff}
const CLSID_UnsecuredApartment = [16]u8{
    0x28, 0x20, 0xBD, 0x49, 0x23, 0x15, 0xD1, 0x11,
    0xAD, 0x79, 0x00, 0xC0, 0x4F, 0xD8, 0xFD, 0xFF,
};

// vtable[3] = CreateObjectStub(pObject, ppStub)
fn unsecuredCreateObjectStub(this: usize, pObject: usize, ppStub: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    // Return the original object as the stub (no cross-apartment marshaling needed).
    if (ppStub != 0) trace.writeGuestPtr(ppStub, pObject);
    if (trace.enable_tracing) trace.print("WMI: IUnsecuredApartment::CreateObjectStub\n", .{});
    return 0; // S_OK
}

// CLSID for WbemContext: {674B6698-EE92-11D0-AD71-00C04FD8FDFF}
// Also match alternate CLSID {C71566F2-561E-11D1-AD76-00C04FD8FDFF}
const CLSID_WbemContext1 = [16]u8{
    0x98, 0x66, 0x4B, 0x67, 0x92, 0xEE, 0xD0, 0x11,
    0xAD, 0x71, 0x00, 0xC0, 0x4F, 0xD8, 0xFD, 0xFF,
};
const CLSID_WbemContext2 = [16]u8{
    0xF2, 0x66, 0x15, 0xC7, 0x1E, 0x56, 0xD1, 0x11,
    0xAD, 0x87, 0x00, 0xC0, 0x4F, 0xD8, 0xFD, 0xFF,
};

/// Check if a CLSID matches WbemLocator, UnsecuredApartment, or WbemContext.
pub fn tryCreateWbemLocator(rclsid: usize, ppv: usize) bool {
    // The WASM interpreter has no thunk for a host method in a vtable.
    if (comptime platform.uses_guest_memory) return false;
    if (rclsid == 0) return false;
    // A standalone ole32.dll has no registration step.
    if (wbem_locator_obj.vtable_ptr == 0) registerVtables();
    const clsid = @as(*const [16]u8, @ptrFromInt(rclsid));
    if (std.mem.eql(u8, clsid, &CLSID_WbemLocator)) {
        if (ppv != 0) trace.writeGuestPtr(ppv, @intFromPtr(&wbem_locator_obj));
        if (trace.enable_tracing) trace.print("WMI: Created IWbemLocator\n", .{});
        return true;
    }
    if (std.mem.eql(u8, clsid, &CLSID_UnsecuredApartment)) {
        if (ppv != 0) trace.writeGuestPtr(ppv, @intFromPtr(&unsecured_obj));
        if (trace.enable_tracing) trace.print("WMI: Created IUnsecuredApartment\n", .{});
        return true;
    }
    if (std.mem.eql(u8, clsid, &CLSID_WbemContext1) or std.mem.eql(u8, clsid, &CLSID_WbemContext2)) {
        if (ppv != 0) trace.writeGuestPtr(ppv, @intFromPtr(&wbem_context_obj));
        if (trace.enable_tracing) trace.print("WMI: Created IWbemContext\n", .{});
        return true;
    }
    return false;
}

test "WMI vtables hold 32-bit slots whose methods pop their own arguments" {
    registerVtables();
    var ppv: u32 = 0;
    try std.testing.expect(tryCreateWbemLocator(@intFromPtr(&CLSID_WbemContext1), @intFromPtr(&ppv)));
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&wbem_context_obj))), ppv);
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&wbem_services_obj.vtable))), wbem_services_obj.vtable_ptr);

    // Argument bytes per slot, `this` included, from wbemcli.h.
    const services = [_]u32{ 12, 4, 4, 24, 8, 12, 24, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 24, 24, 24, 24, 32, 28 };
    const class = [_]u32{ 12, 4, 4, 8, 24, 20, 8, 20, 8, 24, 4, 12, 8, 12, 12, 12, 12, 12, 8, 20, 20, 8, 8, 20, 4, 12, 12 };
    const enumerator = [_]u32{ 12, 4, 4, 4, 20, 12, 8, 12 };
    const context = [_]u32{ 12, 4, 4, 8, 12, 8, 16, 4, 16, 16, 12, 4 };
    try expectArgumentBytes(&services, &wbem_services_obj.vtable);
    try expectArgumentBytes(&class, &wbem_class_obj.vtable);
    try expectArgumentBytes(&enumerator, &wbem_enum_obj.vtable);
    try expectArgumentBytes(&context, &wbem_context_obj.vtable);
}

fn expectArgumentBytes(expected: []const u32, vtable: []const u32) !void {
    const thunks = @import("../../x86/thunks.zig");
    try std.testing.expectEqual(expected.len, vtable.len);
    for (expected, vtable, 0..) |bytes, method, slot| {
        errdefer std.debug.print("vtable slot {d}\n", .{slot});
        try std.testing.expectEqual(bytes, thunks.getImportInfo(method).param_bytes);
    }
}

test "a WMI enumerator yields one object and starts over after Reset" {
    registerVtables();
    var object: u32 = 0;
    var returned: u32 = 7;
    _ = wbemEnumReset(0);
    try std.testing.expectEqual(@as(i32, 0), wbemEnumNext(0, 0, 1, @intFromPtr(&object), @intFromPtr(&returned)));
    try std.testing.expectEqual(@as(u32, 1), returned);
    try std.testing.expectEqual(@as(i32, 1), wbemEnumNext(0, 0, 1, @intFromPtr(&object), @intFromPtr(&returned)));
    try std.testing.expectEqual(@as(u32, 0), returned);
    _ = wbemEnumReset(0);
    try std.testing.expectEqual(@as(i32, 0), wbemEnumNext(0, 0, 1, @intFromPtr(&object), 0));
}
