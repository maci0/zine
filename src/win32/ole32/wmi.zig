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
fn comStub4(_: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}
fn comStub5(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}
fn comStub7(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}

/// A vtable of `len` slots: IUnknown, the listed `{ slot, method }` pairs, and
/// `unused` in every other slot. Guest code reads the slots, so the tables are
/// plain data the loader relocates.
fn comVtable(comptime len: usize, comptime unused: *const anyopaque, comptime methods: anytype) [len]*const anyopaque {
    var table: [len]*const anyopaque = @splat(unused);
    table[0] = &comQueryInterface;
    table[1] = &comAddRef;
    table[2] = &comRelease;
    for (methods) |entry| table[entry[0]] = entry[1];
    return table;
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

var wbem_locator_vtable = comVtable(4, &comStub4, .{.{ 3, &wbemLocatorConnectServer }});
/// IWbemLocator instance.
pub var wbem_locator_obj = [1]*const anyopaque{&wbem_locator_vtable};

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
            const wptr = @as([*]const u16, @ptrFromInt(strQuery));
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

var wbem_services_vtable = comVtable(26, &comStub7, .{ .{ 18, &wbemServicesCreateInstanceEnum }, .{ 20, &wbemServicesExecQuery } });
var wbem_services_obj = [1]*const anyopaque{&wbem_services_vtable};

// --- IEnumWbemClassObject ---
// vtable[4] = Next

/// Atomic: guest threads query/enumerate WMI concurrently; the plain bool
/// raced the reset in ExecQuery against the check-and-set in Next.
var enum_returned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn wbemEnumNext(
    this: usize,
    lTimeout: i32,
    uCount: u32,
    apObjects: usize,
    puReturned: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = .{ this, lTimeout };
    if (trace.enable_tracing) trace.print("WMI: IEnumWbemClassObject::Next(count={d})\n", .{uCount});
    if (!enum_returned.load(.acquire) and uCount >= 1 and apObjects != 0) {
        enum_returned.store(true, .release);
        trace.writeGuestPtr(apObjects, @intFromPtr(&wbem_class_obj));
        if (puReturned != 0) @as(*u32, @ptrFromInt(puReturned)).* = 1;
        return 0; // WBEM_S_NO_ERROR
    }
    if (puReturned != 0) @as(*u32, @ptrFromInt(puReturned)).* = 0;
    return 1; // WBEM_S_FALSE (no more items)
}

var wbem_enum_vtable = comVtable(8, &comStub4, .{.{ 4, &wbemEnumNext }});
var wbem_enum_obj = [1]*const anyopaque{&wbem_enum_vtable};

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
    if (plFlavor != 0) @as(*u32, @ptrFromInt(plFlavor)).* = 0;
    if (pType != 0) @as(*u32, @ptrFromInt(pType)).* = 0;
    if (wszName == 0 or pVal == 0) return 0;

    // Read property name
    const wname = @as([*]const u16, @ptrFromInt(wszName));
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
        @as(*u16, @ptrFromInt(pVal)).* = 1; // VT_NULL
    }
    return 0; // S_OK
}

fn setVariantBstr(pVal: usize, comptime str: []const u8) void {
    // VT_BSTR = 8
    @as(*u16, @ptrFromInt(pVal)).* = 8;
    // Allocate BSTR
    const bstr = allocBstrFromAscii(str);
    @as(*align(1) u32, @ptrFromInt(pVal + 8)).* = @intCast(bstr);
}

fn setVariantI4(pVal: usize, val: i32) void {
    // VT_I4 = 3
    @as(*u16, @ptrFromInt(pVal)).* = 3;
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

    @as(*u16, @ptrFromInt(pVal)).* = 0x2011; // VT_ARRAY|VT_UI1
    @as(*align(1) u32, @ptrFromInt(pVal + 8)).* = @intCast(sa);
}

fn allocBstrFromAscii(comptime str: []const u8) usize {
    const bstr = com.allocateBstr(null, str.len) orelse return 0;
    for (bstr[0..str.len], str) |*unit, char| unit.* = char;
    return @intFromPtr(bstr);
}

var wbem_class_vtable = comVtable(27, &comStub5, .{.{ 4, &wbemClassGet }});
var wbem_class_obj = [1]*const anyopaque{&wbem_class_vtable};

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

var unsecured_vtable = comVtable(4, &comStub4, .{.{ 3, &unsecuredCreateObjectStub }});
var unsecured_obj = [1]*const anyopaque{&unsecured_vtable};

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
    if (rclsid == 0) return false;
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
    // WbemContext — used for query parameters. Return a dummy COM object.
    if (std.mem.eql(u8, clsid, &CLSID_WbemContext1) or std.mem.eql(u8, clsid, &CLSID_WbemContext2)) {
        if (ppv != 0) trace.writeGuestPtr(ppv, @intFromPtr(&dummy_com_object));
        if (trace.enable_tracing) trace.print("WMI: Created IWbemContext (dummy)\n", .{});
        return true;
    }
    return false;
}

// --- Dummy COM object for interfaces with no real backing store ---

// 64-slot vtable: QueryInterface, AddRef, Release, then methods that zero any
// output pointer handed to them and report S_OK. Callers get a non-NULL
// interface so they can check the HRESULT instead of dereferencing NULL.
var dummy_vtable = blk: {
    var table = comVtable(64, &dummyComMethod1, .{});
    for (table[3..], 3..) |*slot, i| slot.* = switch (i % 3) {
        0 => &dummyComMethod1,
        1 => &dummyComMethod2,
        else => &dummyComMethod3,
    };
    break :blk table;
};
var dummy_com_object = [1]*const anyopaque{&dummy_vtable};

fn zeroIfPointer(p: usize) void {
    if (p > 0x10000 and p < 0xF0000000) @as(*align(1) u32, @ptrFromInt(p)).* = 0;
}

fn dummyComMethod1(this: usize, a: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    zeroIfPointer(a);
    return 0; // S_OK
}
fn dummyComMethod2(this: usize, a: usize, b: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    zeroIfPointer(a);
    zeroIfPointer(b);
    return 0; // S_OK
}
fn dummyComMethod3(this: usize, a: usize, b: usize, c: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    zeroIfPointer(a);
    zeroIfPointer(b);
    zeroIfPointer(c);
    return 0; // S_OK
}
