const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const reg_config = @import("registry_config.zig");
const runtime = @import("../../runtime.zig");
const ansi = @import("../../ansi.zig");
const unicase = @import("../../unicase.zig");

/// Uppercase a CP1252 byte string for a registry key identity. ASCII-only
/// upperString left byte 0xE9 distinct from 0xC9, so a key created through
/// the A API and opened through W with the accented letter never met.
/// CP1252 folding goes through the ANSI code page, matching
/// `eqlIgnoreCaseName`.
fn upperAnsiString(dst: []u8, src: []const u8) []const u8 {
    for (dst[0..src.len], src) |*d, c| {
        d.* = unicase.toUpperAnsiByte(c);
    }
    return dst[0..src.len];
}

fn eqlNameIgnoreCaseAnsi(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (unicase.toLowerAnsiByte(ca) != unicase.toLowerAnsiByte(cb)) return false;
    }
    return true;
}

/// `full_path` uppercased as the created-key table stores it. A path too long
/// for the table comes back as is and matches nothing there.
fn upperPath(full_path: []const u8, buf: *[768]u8) []const u8 {
    return if (full_path.len < buf.len) upperAnsiString(buf, full_path) else full_path;
}

fn writeOut(ptr: usize, value: u32) void {
    if (ptr != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(ptr))).* = value;
}

/// Narrow a wide registry name to the CP1252 bytes the A APIs and the
/// embedded config compare against. Returns null (never a truncated
/// prefix) when the name does not fit or a code point has no CP1252
/// form: two distinct W names must not alias onto one A key by sharing
/// the printable prefix before an unmappable character.
fn narrowWideName(wide: []const u16, buf: []u8) ?[]const u8 {
    const report = ansi.wideToAnsiReport(wide, buf);
    if (report.used_default or report.bytes.len != wideCodepointLen(wide)) return null;
    return report.bytes;
}

fn wideCodepointLen(wide: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < wide.len) {
        n += 1;
        const unit = wide[i];
        i += 1;
        if (unit >= 0xD800 and unit < 0xDC00 and i < wide.len and wide[i] >= 0xDC00 and wide[i] < 0xE000) i += 1;
    }
    return n;
}

test "wide registry value names do not alias ASCII through their low byte" {
    const valid = std.unicode.utf8ToUtf16LeStringLiteral("ProcessorNameString");
    const alias = std.unicode.utf8ToUtf16LeStringLiteral("ŐrocessorNameString");
    var size: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegQueryValueExW(CPU_REG_HANDLE, @intFromPtr(valid), 0, 0, 0, @intFromPtr(&size)));
    try std.testing.expectEqual(@as(u32, 36), size);
    try std.testing.expectEqual(@as(u32, 2), RegQueryValueExW(CPU_REG_HANDLE, @intFromPtr(alias), 0, 0, 0, @intFromPtr(&size)));
}

test "wide registry key names preserve non-ASCII code units" {
    const valid = std.unicode.utf8ToUtf16LeStringLiteral("hardware\\description\\system\\centralprocessor\\0");
    const alias = std.unicode.utf8ToUtf16LeStringLiteral("ňardware\\description\\system\\centralprocessor\\0");
    var handle: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegOpenKeyExW(0x80000002, @intFromPtr(valid), 0, 0, @intFromPtr(&handle)));
    try std.testing.expectEqual(CPU_REG_HANDLE, handle);
    try std.testing.expectEqual(@as(u32, 2), RegOpenKeyExW(0x80000002, @intFromPtr(alias), 0, 0, @intFromPtr(&handle)));
    try std.testing.expectEqual(@as(u32, 0), handle);
}

test "RegQueryValueExW copies the value out and reports a short buffer" {
    // The tests above pass lpData = 0, so they only ever reach the size query.
    // A guest reads the string through a real buffer, so the copy, the
    // NUL-terminator, the REG_SZ type, and the ERROR_MORE_DATA branch all need
    // their own assertions.
    const name = std.unicode.utf8ToUtf16LeStringLiteral("ProcessorNameString");
    var size: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegQueryValueExW(CPU_REG_HANDLE, @intFromPtr(name), 0, 0, 0, @intFromPtr(&size)));
    // "Intel Pentium III" plus its NUL, two bytes each.
    try std.testing.expectEqual(@as(u32, 36), size);

    // A buffer one byte short must fail and still report the size needed.
    var short_buf: [16]u16 = undefined;
    @memset(&short_buf, 0xAAAA);
    size = short_buf.len * 2;
    var reg_type: u32 = 0;
    try std.testing.expectEqual(
        @as(u32, 234), // ERROR_MORE_DATA
        RegQueryValueExW(CPU_REG_HANDLE, @intFromPtr(name), 0, @intFromPtr(&reg_type), @intFromPtr(&short_buf), @intFromPtr(&size)),
    );
    try std.testing.expectEqual(@as(u32, 36), size);
    // The failed call must not have written the value.
    try std.testing.expectEqual(@as(u16, 0xAAAA), short_buf[0]);

    var buf: [64]u16 = undefined;
    @memset(&buf, 0xAAAA);
    size = buf.len * 2;
    reg_type = 0;
    try std.testing.expectEqual(
        @as(u32, 0),
        RegQueryValueExW(CPU_REG_HANDLE, @intFromPtr(name), 0, @intFromPtr(&reg_type), @intFromPtr(&buf), @intFromPtr(&size)),
    );
    try std.testing.expectEqual(@as(u32, 1), reg_type); // REG_SZ
    try std.testing.expectEqual(@as(u32, 36), size);
    try std.testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("Intel Pentium III"),
        buf[0..17],
    );
    try std.testing.expectEqual(@as(u16, 0), buf[17]); // NUL terminator
    // Nothing past the terminator was touched.
    try std.testing.expectEqual(@as(u16, 0xAAAA), buf[18]);
}

/// Key handles run from here up to `CPU_REG_HANDLE`, which names the
/// hardcoded CPU key, and start over below it.
const FIRST_REG_HANDLE: u32 = 0xDE000001;
const CPU_REG_HANDLE: u32 = 0xDE00C000;
var next_reg_handle: u32 = FIRST_REG_HANDLE;

/// Opens the specified registry key.
/// Implementation status: Partially implemented (guest-created keys, the config and the CPU key)
pub fn RegOpenKeyExA(hKey: usize, lpSubKey: usize, ulOptions: u32, samDesired: u32, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    _ = .{ ulOptions, samDesired };
    return openKey(hKey, trace.c_span(lpSubKey), phkResult);
}

/// `key` is null when a wide name has no CP1252 form: no key has that name.
fn openKey(hKey: usize, key: ?[]const u8, phkResult: usize) u32 {
    const name = key orelse "?";
    var path_buf: [1024]u8 = undefined;
    const opened = key != null and openStoredKey(buildFullPath(hKey, name, &path_buf), phkResult);
    const is_cpu = !opened and isCpuRegKey(hKey, name);
    if (!opened) writeOut(phkResult, if (is_cpu) CPU_REG_HANDLE else 0);
    const status: u32 = if (opened or is_cpu) 0 else 2; // ERROR_FILE_NOT_FOUND
    if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyEx(0x{X}, '{s}') -> {d}\n", .{ hKey, name, status });
    return status;
}

/// Opens a key this process created or the TOML config holds. A key the guest
/// created is openable on a rerun: RegCreateKeyEx* recorded it, so
/// RegOpenKeyEx* must find it instead of reporting not-found.
fn openStoredKey(full_path: []const u8, phkResult: usize) bool {
    if (!keyExists(full_path)) return false;
    if (phkResult != 0) newKeyHandle(full_path, phkResult);
    return true;
}

fn keyExists(full_path: []const u8) bool {
    var upper_buf: [768]u8 = undefined;
    return isCreatedRegKey(upperPath(full_path, &upper_buf)) or reg_config.keyExists(full_path);
}

/// Hands the guest a new handle, keeping its path for later value lookups.
fn newKeyHandle(full_path: []const u8, phkResult: usize) void {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const handle = allocRegHandle();
    storeHandlePath(handle, full_path);
    writeOut(phkResult, handle);
}

// Handle → key path mapping (for TOML config lookups)

const MAX_HANDLES = 256;
const HandleEntry = struct { handle: u32 = 0, path: [512]u8 = undefined, len: u16 = 0 };
var handle_paths: [MAX_HANDLES]HandleEntry = @as([MAX_HANDLES]HandleEntry, @splat(.{}));
var handle_count: usize = 0;

/// Guards `next_reg_handle` and the handle table below. Any guest thread can
/// open or create a key, and both the counter bump and the append here are
/// read-modify-write: two threads were handed the same handle, and two
/// concurrent appends raced on `handle_count` and overwrote one entry's
/// handle, so a later RegQueryValueEx resolved a path belonging to another
/// key. Each section is a counter bump or a 512-byte copy.
var registry_mutex: runtime.Mutex = .{};

/// The next key handle no open key uses, for callers holding `registry_mutex`.
fn allocRegHandle() u32 {
    while (true) {
        const handle = next_reg_handle;
        next_reg_handle = if (handle + 1 == CPU_REG_HANDLE) FIRST_REG_HANDLE else handle + 1;
        if (handleEntry(handle) == null) return handle;
    }
}

fn handleEntry(handle: u32) ?*HandleEntry {
    for (handle_paths[0..handle_count]) |*entry| {
        if (entry.handle == handle) return entry;
    }
    return null;
}

/// For callers holding `registry_mutex`.
fn storeHandlePath(handle: u32, path: []const u8) void {
    // Reuse a slot freed by RegCloseKey within [0..handle_count], else append.
    // Bounding scans by handle_count avoids walking 256 empty 512-byte slots
    // (133 KiB) when only a handful of keys have ever been opened.
    const entry = handleEntry(0) orelse new: {
        if (handle_count >= MAX_HANDLES) return;
        handle_count += 1;
        break :new &handle_paths[handle_count - 1];
    };
    entry.handle = handle;
    const copy_len = @min(path.len, entry.path.len);
    @memcpy(entry.path[0..copy_len], path[0..copy_len]);
    entry.len = @intCast(copy_len);
}

/// Copies a handle's path into `out` under the lock. The caller reads the
/// slice after this returns, so a slice into the table raced `storeHandlePath`
/// recycling the slot (closed key's slot reused for a new path overwrites
/// path/len mid-read). Bounded to [0..handle_count] since every live handle
/// sits below the high-water mark.
fn lookupHandlePathInto(handle: u32, out: *[512]u8) ?[]const u8 {
    if (handle == 0) return null;
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const entry = handleEntry(handle) orelse return null;
    @memcpy(out[0..entry.len], entry.path[0..entry.len]);
    return out[0..entry.len];
}

/// Frees a handle's slot so a later open can reuse it. CPU_REG_HANDLE is
/// never stored, so it misses.
fn releaseHandlePath(handle: u32) void {
    if (handle == 0) return;
    registry_mutex.lock();
    defer registry_mutex.unlock();
    if (handleEntry(handle)) |entry| {
        entry.handle = 0;
        entry.len = 0;
    }
}

/// Full uppercase paths this process has created via RegCreateKeyEx*,
/// so a repeat create reports REG_OPENED_EXISTING_KEY (2) instead of
/// claiming REG_CREATED_NEW_KEY (1) again. Bounded with the table: the
/// 256th distinct new key is reported as created but not remembered, so
/// its repeat also reports created rather than a wrong "opened".
const MAX_CREATED_REG_KEYS = 256;
var created_reg_keys: [MAX_CREATED_REG_KEYS][768]u8 = undefined;
var created_reg_key_lens: [MAX_CREATED_REG_KEYS]usize = @splat(0);
var created_reg_key_count: usize = 0;

/// Slot of a created key, for callers holding `registry_mutex`.
fn createdRegKeyIndex(full_path_upper: []const u8) ?usize {
    for (created_reg_keys[0..created_reg_key_count], created_reg_key_lens[0..created_reg_key_count], 0..) |*stored, len, i| {
        if (std.mem.eql(u8, stored[0..len], full_path_upper)) return i;
    }
    return null;
}

fn rememberCreatedRegKey(full_path_upper: []const u8) void {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    if (full_path_upper.len >= created_reg_keys[0].len) return;
    if (createdRegKeyIndex(full_path_upper) != null or created_reg_key_count >= MAX_CREATED_REG_KEYS) return;
    @memcpy(created_reg_keys[created_reg_key_count][0..full_path_upper.len], full_path_upper);
    created_reg_key_lens[created_reg_key_count] = full_path_upper.len;
    created_reg_key_count += 1;
}

fn isCreatedRegKey(full_path_upper: []const u8) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    return createdRegKeyIndex(full_path_upper) != null;
}

/// Disposition for a RegCreateKeyEx* of `full_path`: 2 when the key already
/// exists, else 1, and the creation is remembered for the next call.
fn regCreateDisposition(full_path: []const u8) u32 {
    if (keyExists(full_path)) return 2;
    var upper_buf: [768]u8 = undefined;
    rememberCreatedRegKey(upperPath(full_path, &upper_buf));
    return 1;
}

/// Guest-written registry values, on top of the embedded read-only config.
/// RegSetValueEx* used to report ERROR_SUCCESS and drop the data, so a
/// setup step rerun (or the same guest reading back its own write) saw
/// nothing: the write either lands here or the call must fail. Keyed by
/// the uppercased full key path, like the created-key table above; the
/// value name compares case-insensitively, as Win32 does. Bounded like
/// that table: once full, a new value is refused with ERROR_MORE_DATA
/// instead of silently dropped, and a rewrite of an existing value still
/// succeeds. Rerunning the same set stores the same bytes in the same
/// slot — never a second entry. Overrides never mutate the embedded
/// config, so a deleted guest value reveals the config value again.
const MAX_GUEST_REG_VALUES = 256;
const MAX_GUEST_REG_KEY_LEN = 767;
const MAX_GUEST_REG_NAME_LEN = 255;
const MAX_GUEST_REG_DATA_LEN = 1024;

const GuestRegValue = struct {
    key_upper_len: u16 = 0,
    name_len: u16 = 0,
    data_len: u16 = 0,
    reg_type: u32 = 0,
    /// Set through a W API: string data is UTF-16, not CP1252.
    wide: bool = false,
    key_upper: [MAX_GUEST_REG_KEY_LEN]u8 = undefined,
    name: [MAX_GUEST_REG_NAME_LEN]u8 = undefined,
    data: [MAX_GUEST_REG_DATA_LEN]u8 = undefined,
};
var guest_reg_values: [MAX_GUEST_REG_VALUES]GuestRegValue = @splat(.{});
var guest_reg_value_count: usize = 0;

fn regValueKeyMatches(entry: *const GuestRegValue, key_path_upper: []const u8) bool {
    return entry.key_upper_len == key_path_upper.len and
        std.mem.eql(u8, entry.key_upper[0..entry.key_upper_len], key_path_upper);
}

/// Slot of a guest value, for callers holding `registry_mutex`.
fn guestRegValueIndex(key_path_upper: []const u8, value_name: []const u8) ?usize {
    for (guest_reg_values[0..guest_reg_value_count], 0..) |*entry, i| {
        if (regValueKeyMatches(entry, key_path_upper) and
            eqlNameIgnoreCaseAnsi(entry.name[0..entry.name_len], value_name)) return i;
    }
    return null;
}

/// Drops slot `i` by moving the last value into it; caller holds `registry_mutex`.
fn removeGuestRegValue(i: usize) void {
    guest_reg_value_count -= 1;
    const last = &guest_reg_values[guest_reg_value_count];
    if (i != guest_reg_value_count) guest_reg_values[i] = last.*;
    last.* = .{};
}

fn upperGuestKey(key_path: []const u8, buf: *[MAX_GUEST_REG_KEY_LEN]u8) ?[]const u8 {
    if (key_path.len > buf.len) return null;
    return upperAnsiString(buf, key_path);
}

/// Copy of a guest-written value for a query: callers copy it to the guest
/// buffer after this returns, so handing out the table pointer let a
/// concurrent `RegSetValueEx`/`RegDeleteValue` overwrite or swap-remove the
/// entry mid-copy (torn length/data). A value copy under the lock is safe.
const GuestRegValueCopy = struct {
    reg_type: u32,
    wide: bool,
    data_len: u16,
    data: [MAX_GUEST_REG_DATA_LEN]u8,
};

fn findGuestRegValue(key_path_upper: []const u8, value_name: []const u8) ?GuestRegValueCopy {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const entry = &guest_reg_values[guestRegValueIndex(key_path_upper, value_name) orelse return null];
    var copy: GuestRegValueCopy = .{
        .reg_type = entry.reg_type,
        .wide = entry.wide,
        .data_len = entry.data_len,
        .data = undefined,
    };
    @memcpy(copy.data[0..entry.data_len], entry.data[0..entry.data_len]);
    return copy;
}

fn storeGuestRegValue(key_path: []const u8, value_name: []const u8, reg_type: u32, data: []const u8, wide: bool) u32 {
    var key_upper_buf: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    const key_upper = upperGuestKey(key_path, &key_upper_buf) orelse return 234; // ERROR_MORE_DATA
    if (value_name.len > MAX_GUEST_REG_NAME_LEN or data.len > MAX_GUEST_REG_DATA_LEN) return 234; // ERROR_MORE_DATA

    registry_mutex.lock();
    defer registry_mutex.unlock();
    // A rerun of the same set overwrites in place: same slot, same bytes,
    // same state as running once.
    const entry = if (guestRegValueIndex(key_upper, value_name)) |i| &guest_reg_values[i] else new: {
        if (guest_reg_value_count >= MAX_GUEST_REG_VALUES) return 234; // ERROR_MORE_DATA
        const added = &guest_reg_values[guest_reg_value_count];
        guest_reg_value_count += 1;
        added.key_upper_len = @intCast(key_upper.len);
        @memcpy(added.key_upper[0..key_upper.len], key_upper);
        added.name_len = @intCast(value_name.len);
        @memcpy(added.name[0..value_name.len], value_name);
        break :new added;
    };
    entry.data_len = @intCast(data.len);
    @memcpy(entry.data[0..data.len], data);
    entry.reg_type = reg_type;
    entry.wide = wide;
    return 0;
}

/// Whether there was such a value.
fn deleteGuestRegValue(key_path: []const u8, value_name: []const u8) bool {
    var key_upper_buf: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    const key_upper = upperGuestKey(key_path, &key_upper_buf) orelse return false;
    registry_mutex.lock();
    defer registry_mutex.unlock();
    removeGuestRegValue(guestRegValueIndex(key_upper, value_name) orelse return false);
    return true;
}

fn deleteGuestRegValuesForKey(key_path_upper: []const u8) void {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    var i: usize = 0;
    while (i < guest_reg_value_count) {
        if (regValueKeyMatches(&guest_reg_values[i], key_path_upper)) {
            removeGuestRegValue(i);
        } else {
            i += 1;
        }
    }
}

/// Whether the process had created the key.
fn forgetCreatedRegKey(full_path_upper: []const u8) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const i = createdRegKeyIndex(full_path_upper) orelse return false;
    const last = created_reg_key_count - 1;
    if (i != last) {
        @memcpy(&created_reg_keys[i], &created_reg_keys[last]);
        created_reg_key_lens[i] = created_reg_key_lens[last];
    }
    created_reg_key_lens[last] = 0;
    created_reg_key_count = last;
    return true;
}

/// Closes a registry key handle (RegCloseKey). Frees the handle-table slot
/// `RegOpenKeyExA` took, so open/close cycles recycle instead of filling
/// MAX_HANDLES once for the life of the process. Unknown handles still
/// report success: most key handles are synthetic counters with no slot.
/// Implementation status: Partially implemented
pub fn RegCloseKey(hKey: usize) callconv(w32cc.WINAPI) u32 {
    releaseHandlePath(@truncate(hKey));
    if (trace.enable_tracing) trace.print("ADVAPI32: RegCloseKey(0x{X})\n", .{hKey});
    return 0; // ERROR_SUCCESS
}

/// Build full registry path from a root key handle + subkey into caller's
/// stack buffer (avoids `threadlocal` which is unsafe under x86_64 compat
/// mode where `%fs` points at the guest TEB).
/// E.g., (0x80000002, "Software\\Microsoft") → "HKLM\\Software\\Microsoft"
fn buildFullPath(hKey: usize, subkey: []const u8, buf: *[1024]u8) []const u8 {
    // Check predefined root key handles first: they are never stored in
    // `handle_paths`, so checking them first skips a mutex lock + table scan.
    // Otherwise prepend the path of a previously opened handle.
    var parent_buf: [512]u8 = undefined;
    const parent = switch (hKey) {
        0x80000000 => "HKCR",
        0x80000001 => "HKCU",
        0x80000002 => "HKLM",
        0x80000003 => "HKU",
        0x80000005 => "HKCC",
        else => lookupHandlePathInto(@truncate(hKey), &parent_buf) orelse return subkey,
    };
    const separator = if (subkey.len == 0) "" else "\\";
    return std.mem.print(buf, "{s}{s}{s}", .{ parent, separator, subkey }) catch subkey;
}

fn isCpuRegKey(hKey: usize, key: []const u8) bool {
    // HKLM = 0x80000002
    if (hKey == 0x80000002) {
        if (std.ascii.eqlIgnoreCase(key, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0")) return true;
        if (std.ascii.eqlIgnoreCase(key, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor")) return true;
    }
    return false;
}

/// Retrieves the type and data for a specified value name associated with an open registry key.
/// Implementation status: Partially implemented (guest-written, config and CPU values)
pub fn RegQueryValueExA(hKey: usize, lpValueName: ?[*:0]const u8, lpReserved: usize, lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32) callconv(w32cc.WINAPI) u32 {
    _ = lpReserved;
    const name = if (lpValueName) |n| std.mem.span(n) else "";
    return queryValue(hKey, name, .{ .reg_type = lpType, .data = lpData, .size = lpcbData }, false);
}

/// `name` is null when a wide name has no CP1252 form: no value has that name.
fn queryValue(hKey: usize, name: ?[]const u8, out: RegOut, wide: bool) u32 {
    const status = if (name) |n| found: {
        var key_buf: [512]u8 = undefined;
        if (lookupHandlePathInto(@truncate(hKey), &key_buf)) |key_path| {
            if (queryStoredValue(key_path, n, out, wide)) |status| break :found status;
        }
        const value = if (hKey == CPU_REG_HANDLE) cpuValue(n) else null;
        break :found if (value) |v| out.writeConfig(v, wide) else 2;
    } else 2; // ERROR_FILE_NOT_FOUND
    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueEx(0x{X}, '{s}') -> {d}\n", .{ hKey, name orelse "?", status });
    return status;
}

fn cpuValue(name: []const u8) ?reg_config.RegValue {
    const values = [_]struct { []const u8, reg_config.RegValue }{
        .{ "ProcessorNameString", .{ .string = "Intel Pentium III" } },
        .{ "Identifier", .{ .string = "x86 Family 6 Model 8 Stepping 3" } },
        .{ "VendorIdentifier", .{ .string = "GenuineIntel" } },
        .{ "~MHz", .{ .dword = 1000 } },
        .{ "FeatureSet", .{ .dword = 0x2FFF } },
    };
    for (values) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    return null;
}

/// Value of a key. A guest-written value overrides the embedded config;
/// deleting it reveals the config value again. Null when neither holds the name.
fn queryStoredValue(key_path: []const u8, name: []const u8, out: RegOut, wide: bool) ?u32 {
    var upper_buf: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    if (upperGuestKey(key_path, &upper_buf)) |upper| {
        if (findGuestRegValue(upper, name)) |guest| return out.writeGuest(&guest, wide);
    }
    return out.writeConfig(reg_config.lookup(key_path, name) orelse return null, wide);
}

/// The caller's output parameters of a value query.
const RegOut = struct {
    reg_type: ?*align(1) u32 = null,
    data: ?[*]u8,
    size: ?*align(1) u32,

    fn fromGuest(reg_type: usize, data: usize, size: usize) RegOut {
        return .{
            .reg_type = @ptrFromInt(trace.addr(reg_type)),
            .data = @ptrFromInt(trace.addr(data)),
            .size = @ptrFromInt(trace.addr(size)),
        };
    }

    /// The RegQueryValueEx contract: the size (or ERROR_MORE_DATA) is
    /// reported even when the buffer is absent or short, and a short buffer
    /// is left untouched. `nul_len` zero bytes follow `value`.
    fn write(out: RegOut, reg_type: u32, value: []const u8, nul_len: usize) u32 {
        const needed: u32 = @intCast(value.len + nul_len);
        if (out.reg_type) |p| p.* = reg_type;
        const size = out.size orelse return if (out.data == null) 0 else 87; // ERROR_INVALID_PARAMETER
        const capacity = size.*;
        size.* = needed;
        const dst = out.data orelse return 0; // just querying size
        if (capacity < needed) return 234; // ERROR_MORE_DATA
        @memcpy(dst[0..value.len], value);
        @memset(dst[value.len..needed], 0);
        return 0;
    }

    fn writeConfig(out: RegOut, value: reg_config.RegValue, wide: bool) u32 {
        switch (value) {
            .string => |s| return if (wide) out.writeWide(s) else out.write(1, s, 1), // REG_SZ
            .dword => |d| return out.write(4, std.mem.asBytes(&d), 0), // REG_DWORD
        }
    }

    /// A string crosses between the A and W APIs through the code page; other
    /// types are bytes.
    fn writeGuest(out: RegOut, value: *const GuestRegValueCopy, wide: bool) u32 {
        const data = value.data[0..value.data_len];
        const is_string = switch (value.reg_type) {
            1, 2, 7 => true, // REG_SZ, REG_EXPAND_SZ, REG_MULTI_SZ
            else => false,
        };
        if (!is_string or value.wide == wide) return out.write(value.reg_type, data, 0);
        var units: [MAX_GUEST_REG_DATA_LEN]u16 = undefined;
        if (wide) {
            for (data, units[0..data.len]) |b, *unit| unit.* = @intCast(ansi.byteToCodepoint(b));
            return out.write(value.reg_type, std.mem.sliceAsBytes(units[0..data.len]), 0);
        }
        const len = data.len / 2;
        @memcpy(std.mem.sliceAsBytes(units[0..len]), data[0 .. len * 2]);
        var bytes: [MAX_GUEST_REG_DATA_LEN]u8 = undefined;
        return out.write(value.reg_type, ansi.wideToAnsi(units[0..len], &bytes), 0);
    }

    /// `value` is CP1252 bytes (hardcoded strings are ASCII, config
    /// strings were encoded at insert): expand each byte through the
    /// code page to its code point instead of copying the byte as a
    /// UTF-16 unit, or 0x80 (euro) would arrive as U+0080.
    fn writeWide(out: RegOut, value: []const u8) u32 {
        var units: [2047]u16 = undefined;
        if (value.len > units.len) {
            // Longer than the scratch: report the needed size only.
            if (out.reg_type) |p| p.* = 1; // REG_SZ
            if (out.size) |p| p.* = @intCast((value.len + 1) * 2);
            return if (out.data == null) 0 else 234;
        }
        // Every CP1252 code point is in the BMP (table max U+2122).
        for (value, units[0..value.len]) |b, *unit| unit.* = @intCast(ansi.byteToCodepoint(b));
        return out.write(1, std.mem.sliceAsBytes(units[0..value.len]), 2); // REG_SZ
    }
};

/// Creates the specified registry key.
/// Implementation status: Partially implemented
pub fn RegCreateKeyExA(
    hKey: usize,
    lpSubKey: usize,
    reserved: u32,
    lpClass: usize,
    dwOptions: u32,
    samDesired: u32,
    lpSecurityAttributes: usize,
    phkResult: usize,
    lpdwDisposition: usize,
) callconv(w32cc.WINAPI) u32 {
    _ = reserved;
    _ = lpClass;
    _ = dwOptions;
    _ = samDesired;
    _ = lpSecurityAttributes;
    const key = trace.c_span(lpSubKey);
    if (trace.enable_tracing) {
        trace.print("ADVAPI32: RegCreateKeyExA('{s}')\n", .{key});
    }
    return createKey(hKey, key, phkResult, lpdwDisposition);
}

fn createKey(hKey: usize, key: []const u8, phkResult: usize, lpdwDisposition: usize) u32 {
    // The full path decides created-vs-opened; a key with no subkey is its
    // parent.
    var path_buf: [1024]u8 = undefined;
    const full_path = buildFullPath(hKey, key, &path_buf);
    const disposition = regCreateDisposition(full_path);
    // Keep the handle→path mapping so the created key resolves to the
    // same config values RegOpenKeyEx-found keys do.
    if (phkResult != 0) newKeyHandle(full_path, phkResult);
    writeOut(lpdwDisposition, disposition);
    return 0; // ERROR_SUCCESS
}

/// Sets the data and type of a specified value under a registry key.
/// The value is stored in the guest-value table above and read back by
/// RegQueryValueExA/W. Unknown key handles fail with
/// ERROR_FILE_NOT_FOUND instead of reporting a write that never landed.
/// Implementation status: Partially implemented (guest values in memory;
/// the embedded config stays read-only and is never mutated)
pub fn RegSetValueExA(hKey: usize, lpValueName: usize, reserved: u32, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    _ = reserved;
    const name = trace.c_span(lpValueName);
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueExA('{s}')\n", .{name});
    return setValue(hKey, name, dwType, lpData, cbData, false);
}

/// `name` is null when a wide name has no CP1252 form.
fn setValue(hKey: usize, name: ?[]const u8, dwType: u32, lpData: usize, cbData: u32, wide: bool) u32 {
    if (hKey == CPU_REG_HANDLE or (cbData != 0 and lpData == 0)) return 87; // ERROR_INVALID_PARAMETER
    var key_buf: [512]u8 = undefined;
    const key_path = lookupHandlePathInto(@truncate(hKey), &key_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    const data = if (cbData == 0) "" else @as([*]const u8, @ptrFromInt(trace.addr(lpData)))[0..cbData];
    return storeGuestRegValue(key_path, name orelse return 234, dwType, data, wide); // ERROR_MORE_DATA
}

/// Deletes a subkey and its values from the specified platform-specific view of the registry.
/// Drops the guest-written values under the key and its created-key
/// record, so a later create reports REG_CREATED_NEW_KEY again. Keys of the
/// read-only config stay.
/// Implementation status: Partially implemented
pub fn RegDeleteKeyA(hKey: usize, lpSubKey: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteKeyA\n", .{});
    return deleteKey(hKey, trace.c_span(lpSubKey));
}

fn deleteKey(hKey: usize, key: []const u8) u32 {
    var upper_buf: [768]u8 = undefined;
    var path_buf: [1024]u8 = undefined;
    const upper = upperPath(buildFullPath(hKey, key, &path_buf), &upper_buf);
    if (!forgetCreatedRegKey(upper)) return if (reg_config.keyExists(upper)) 5 else 2; // ERROR_ACCESS_DENIED, ERROR_FILE_NOT_FOUND
    deleteGuestRegValuesForKey(upper);
    return 0;
}

/// Removes a named value from the specified registry key. Only the
/// guest-written override goes: a value of the read-only config is revealed
/// again on the next query.
/// Implementation status: Partially implemented
pub fn stub_RegDeleteValueA(hKey: usize, lpValueName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteValueA\n", .{});
    return deleteValue(hKey, trace.c_span(lpValueName));
}

/// `name` is null when a wide name has no CP1252 form: no value has that name.
fn deleteValue(hKey: usize, name: ?[]const u8) u32 {
    var key_buf: [512]u8 = undefined;
    const key_path = lookupHandlePathInto(@truncate(hKey), &key_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    if (deleteGuestRegValue(key_path, name orelse return 2)) return 0;
    return if (reg_config.lookup(key_path, name.?) != null) 5 else 2; // ERROR_ACCESS_DENIED
}

/// Enumerates the subkeys of the specified open registry key.
/// Implementation status: Partially implemented (only the CPU key has a subkey)
pub fn stub_RegEnumKeyExA(hKey: usize, dwIndex: u32, lpName: usize, lpcchName: usize, lpReserved: usize, lpClass: usize, lpcchClass: usize, lpftLastWriteTime: usize) callconv(w32cc.WINAPI) u32 {
    _ = lpReserved;
    _ = lpClass;
    _ = lpcchClass;
    _ = lpftLastWriteTime;
    // For CPU registry key, report one subkey "0" (processor 0)
    if (hKey == CPU_REG_HANDLE and dwIndex == 0) {
        // lpcchName is the caller's buffer size in characters. The name needs
        // two of them ('0' and the NUL), so anything smaller cannot be stored
        // and Win32 reports ERROR_MORE_DATA.
        if (lpName != 0 and lpcchName != 0) {
            const capacity = @as(*align(1) u32, @ptrFromInt(trace.addr(lpcchName)));
            if (capacity.* < 2) return 234; // ERROR_MORE_DATA
            const name = @as([*]u8, @ptrFromInt(trace.addr(lpName)));
            name[0] = '0';
            name[1] = 0;
            capacity.* = 1;
        }
        return 0; // ERROR_SUCCESS
    }
    if (trace.enable_tracing) trace.print("ADVAPI32: RegEnumKeyExA(idx={d}) -> ERROR_NO_MORE_ITEMS\n", .{dwIndex});
    return 259; // ERROR_NO_MORE_ITEMS
}

/// Implementation status: Partially implemented
pub fn RegQueryInfoKeyA(hKey: usize, lpClass: usize, lpcchClass: usize, lpReserved: usize, lpcSubKeys: usize, lpcbMaxSubKeyLen: usize, lpcbMaxClassLen: usize, lpcValues: usize, lpcbMaxValueNameLen: usize, lpcbMaxValueLen: usize, lpcbSecurityDescriptor: usize, lpftLastWriteTime: usize) callconv(w32cc.WINAPI) u32 {
    _ = hKey;
    _ = lpClass;
    _ = lpcchClass;
    _ = lpReserved;
    _ = lpftLastWriteTime;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryInfoKeyA\n", .{});
    // Fill counts with 0
    for ([_]usize{ lpcSubKeys, lpcbMaxSubKeyLen, lpcbMaxClassLen, lpcValues, lpcbMaxValueNameLen, lpcbMaxValueLen, lpcbSecurityDescriptor }) |count| {
        writeOut(count, 0);
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn stub_RegOpenKeyA(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    return RegOpenKeyExA(hKey, lpSubKey, 0, 0, phkResult);
}

/// Implementation status: Partially implemented
pub fn RegQueryValueExW(hKey: usize, lpValueName: usize, lpReserved: usize, lpType: usize, lpData: usize, lpcbData: usize) callconv(w32cc.WINAPI) u32 {
    _ = lpReserved;
    var narrow_buf: [MAX_GUEST_REG_NAME_LEN]u8 = undefined;
    return queryValue(hKey, narrowWideName(trace.c_span_w(lpValueName), &narrow_buf), .fromGuest(lpType, lpData, lpcbData), true);
}

/// Wide twin of RegSetValueExA: the value name narrows to CP1252 bytes
/// (a non-ASCII code unit fails instead of aliasing through its low
/// byte), the data is stored verbatim.
pub fn RegSetValueExW(hKey: usize, lpValueName: usize, reserved: u32, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    _ = reserved;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueExW\n", .{});
    var narrow_buf: [MAX_GUEST_REG_NAME_LEN]u8 = undefined;
    return setValue(hKey, narrowWideName(trace.c_span_w(lpValueName), &narrow_buf), dwType, lpData, cbData, true);
}

/// Implementation status: Partially implemented
pub fn stub_RegCreateKeyA(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    // Route through RegCreateKeyExA so the created-key record (and its
    // disposition bookkeeping) stays in one place.
    return RegCreateKeyExA(hKey, lpSubKey, 0, 0, 0, 0, 0, phkResult, 0);
}

/// Implementation status: Partially implemented
pub fn stub_RegCreateKeyW(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    return RegCreateKeyExW(hKey, lpSubKey, 0, 0, 0, 0, 0, phkResult, 0);
}

/// Implementation status: Partially implemented
pub fn RegOpenKeyExW(hKey: usize, lpSubKey: usize, ulOptions: u32, samDesired: u32, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    _ = .{ ulOptions, samDesired };
    var narrow_buf: [768]u8 = undefined;
    return openKey(hKey, narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf), phkResult);
}

/// Implementation status: Partially implemented
pub fn RegCreateKeyExW(hKey: usize, lpSubKey: usize, reserved: u32, lpClass: usize, dwOptions: u32, samDesired: u32, lpSecurityAttributes: usize, phkResult: usize, lpdwDisposition: usize) callconv(w32cc.WINAPI) u32 {
    _ = reserved;
    _ = lpClass;
    _ = dwOptions;
    _ = samDesired;
    _ = lpSecurityAttributes;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegCreateKeyExW\n", .{});
    // Narrow the wide subkey to the CP1252 bytes buildFullPath/keyExists
    // compare against, then take the same disposition path as the A twin.
    var narrow_buf: [512]u8 = undefined;
    const narrow = narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf) orelse return 234; // ERROR_MORE_DATA
    return createKey(hKey, narrow, phkResult, lpdwDisposition);
}

/// Implementation status: Partially implemented
pub fn stub_RegOpenKeyW(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    return RegOpenKeyExW(hKey, lpSubKey, 0, 0, phkResult);
}

/// Implementation status: Partially implemented
pub fn RegDeleteKeyW(hKey: usize, lpSubKey: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteKeyW\n", .{});
    var narrow_buf: [512]u8 = undefined;
    return deleteKey(hKey, narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf) orelse return 2); // ERROR_FILE_NOT_FOUND
}

/// Implementation status: Partially implemented
pub fn stub_RegDeleteValueW(hKey: usize, lpValueName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteValueW\n", .{});
    var narrow_buf: [MAX_GUEST_REG_NAME_LEN]u8 = undefined;
    return deleteValue(hKey, narrowWideName(trace.c_span_w(lpValueName), &narrow_buf));
}

/// RegSetValue(hKey, lpSubKey, dwType, lpData, cbData): sets the default value
/// of the (sub)key, which it creates when absent. The size of the string counts:
/// `cbData` is ignored. Reruns store the same slot again.
/// Implementation status: Partially implemented
pub fn stub_RegSetValueW(hKey: usize, lpSubKey: usize, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    _ = cbData;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueW\n", .{});
    var narrow_buf: [768]u8 = undefined;
    return setDefaultValue(u16, hKey, narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf), dwType, lpData);
}

/// Implementation status: Partially implemented
pub fn stub_RegSetValueA(hKey: usize, lpSubKey: usize, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    _ = cbData;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueA\n", .{});
    return setDefaultValue(u8, hKey, trace.c_span(lpSubKey), dwType, lpData);
}

/// `subkey` is null when a wide name has no CP1252 form. Created keys open by
/// name too, so RegSetValue on a created-then-reopened subkey lands under the
/// same full path.
fn setDefaultValue(comptime C: type, hKey: usize, subkey: ?[]const u8, dwType: u32, lpData: usize) u32 {
    if (hKey == CPU_REG_HANDLE or lpData == 0 or dwType != 1) return 87; // ERROR_INVALID_PARAMETER; REG_SZ
    var path_buf: [1024]u8 = undefined;
    const full_path = buildFullPath(hKey, subkey orelse return 234, &path_buf); // ERROR_MORE_DATA
    const len = if (C == u8) trace.c_span(lpData).len else trace.c_span_w(lpData).len;
    const data = @as([*]align(1) const C, @ptrFromInt(trace.addr(lpData)))[0 .. len + 1];
    const status = storeGuestRegValue(full_path, "", dwType, std.mem.sliceAsBytes(data), C == u16);
    if (status == 0) _ = regCreateDisposition(full_path);
    return status;
}

/// RegQueryValueA/W read the default value ("" name) of the key or
/// subkey. Rerunning a query changes nothing; a guest-written default
/// is found before the embedded config.
pub fn stub_RegQueryValueA(hKey: usize, lpSubKey: usize, lpData: usize, lpcbData: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueA\n", .{});
    return queryDefaultValue(hKey, trace.c_span(lpSubKey), .fromGuest(0, lpData, lpcbData), false);
}

/// An existing key without a default value has an empty one.
fn queryDefaultValue(hKey: usize, subkey: []const u8, out: RegOut, wide: bool) u32 {
    var path_buf: [1024]u8 = undefined;
    const full_path = buildFullPath(hKey, subkey, &path_buf);
    if (queryStoredValue(full_path, "", out, wide)) |status| return status;
    return if (keyExists(full_path)) out.writeConfig(.{ .string = "" }, wide) else 2; // ERROR_FILE_NOT_FOUND
}

/// Implementation status: Partially implemented
pub fn stub_RegQueryValueW(hKey: usize, lpSubKey: usize, lpData: usize, lpcbData: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueW\n", .{});
    var narrow_buf: [768]u8 = undefined;
    const subkey = narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    return queryDefaultValue(hKey, subkey, .fromGuest(0, lpData, lpcbData), true);
}

test "RegCreateKeyExA reports created once, opened on a repeat" {
    const saved_count = created_reg_key_count;
    const saved_handle = next_reg_handle;
    defer {
        created_reg_key_count = saved_count;
        next_reg_handle = saved_handle;
    }
    const subkey = "Software\\IdemTestKey";
    var handle: u32 = 0;
    var disposition: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegCreateKeyExA(0x80000001, @intFromPtr(subkey.ptr), 0, 0, 0, 0, 0, @intFromPtr(&handle), @intFromPtr(&disposition)));
    try std.testing.expect(handle != 0);
    try std.testing.expectEqual(@as(u32, 1), disposition); // REG_CREATED_NEW_KEY
    try std.testing.expectEqual(@as(u32, 0), RegCreateKeyExA(0x80000001, @intFromPtr(subkey.ptr), 0, 0, 0, 0, 0, @intFromPtr(&handle), @intFromPtr(&disposition)));
    try std.testing.expectEqual(@as(u32, 2), disposition); // REG_OPENED_EXISTING_KEY
    // (Config-known keys also open via regCreateDisposition's keyExists check;
    //  left unasserted here: the config singleton's init is another test's.)
}

test "RegSetValueExA rerun stores once and reads back; delete hides it" {
    registry_mutex.lock();
    const saved_count = guest_reg_value_count;
    const saved_created = created_reg_key_count;
    registry_mutex.unlock();
    defer {
        registry_mutex.lock();
        guest_reg_value_count = saved_count;
        created_reg_key_count = saved_created;
        registry_mutex.unlock();
    }
    const subkey = "Software\\IdemWriteKey";
    var handle: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegCreateKeyExA(0x80000001, @intFromPtr(subkey.ptr), 0, 0, 0, 0, 0, @intFromPtr(&handle), 0));
    var reopened: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegOpenKeyExA(0x80000001, @intFromPtr(subkey.ptr), 0, 0, @intFromPtr(&reopened)));

    try std.testing.expectEqual(@as(u32, 0), RegSetValueExA(handle, @intFromPtr("Mode"), 0, 1, @intFromPtr("fast"), 4));
    registry_mutex.lock();
    const after_one = guest_reg_value_count;
    registry_mutex.unlock();
    try std.testing.expectEqual(@as(u32, 0), RegSetValueExA(handle, @intFromPtr("Mode"), 0, 1, @intFromPtr("fast"), 4));
    registry_mutex.lock();
    try std.testing.expectEqual(after_one, guest_reg_value_count);
    registry_mutex.unlock();

    var out_buf: [16]u8 = undefined;
    var out_size: u32 = @intCast(out_buf.len);
    var reg_type: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RegQueryValueExA(handle, "mode", 0, &reg_type, &out_buf, &out_size));
    try std.testing.expectEqual(@as(u32, 1), reg_type);
    try std.testing.expectEqualStrings("fast", out_buf[0..4]);

    try std.testing.expectEqual(@as(u32, 0), stub_RegDeleteValueA(handle, @intFromPtr("MODE")));
    var again_size: u32 = @intCast(out_buf.len);
    try std.testing.expectEqual(@as(u32, 2), RegQueryValueExA(handle, "Mode", 0, null, &out_buf, &again_size));
    try std.testing.expectEqual(@as(u32, 2), stub_RegDeleteValueA(handle, @intFromPtr("Mode"))); // ERROR_FILE_NOT_FOUND
}

test "wide registry names encode CP1252 and never alias on a prefix" {
    var buf: [64]u8 = undefined;
    const euro = std.unicode.utf8ToUtf16LeStringLiteral("Price\u{20AC}Key");
    try std.testing.expectEqualStrings("Price\x80Key", narrowWideName(euro, &buf).?);
    const cjk = std.unicode.utf8ToUtf16LeStringLiteral("A\u{4F60}B");
    try std.testing.expect(narrowWideName(cjk, &buf) == null);
    var up: [16]u8 = undefined;
    try std.testing.expectEqualStrings("\xC9", upperAnsiString(&up, "\xE9"));
    try std.testing.expect(eqlNameIgnoreCaseAnsi("\xE9", "\xC9"));
}

test "RegCreateKeyExW with unmappable character creates no aliased key" {
    const saved_count = created_reg_key_count;
    defer created_reg_key_count = saved_count;
    const subkey = std.unicode.utf8ToUtf16LeStringLiteral("Software\\A\u{4F60}B");
    var handle: u32 = 0;
    try std.testing.expectEqual(@as(u32, 234), RegCreateKeyExW(0x80000001, @intFromPtr(subkey), 0, 0, 0, 0, 0, @intFromPtr(&handle), 0));
    try std.testing.expectEqual(saved_count, created_reg_key_count);
}

test "key handles never reach the CPU key's or an open key's" {
    const saved_next = next_reg_handle;
    defer next_reg_handle = saved_next;
    var open: u32 = 0;
    newKeyHandle("HKCU\\Software\\Open", @intFromPtr(&open));
    defer _ = RegCloseKey(open);
    next_reg_handle = CPU_REG_HANDLE - 1;
    try std.testing.expectEqual(CPU_REG_HANDLE - 1, allocRegHandle());
    next_reg_handle = open;
    const wrapped = allocRegHandle();
    try std.testing.expect(wrapped != open and wrapped != CPU_REG_HANDLE);
}

test "RegEnumKeyExA reads the caller's buffer size" {
    var name: [4]u8 = @splat(0xAA);
    var size: u32 = 1;
    try std.testing.expectEqual(@as(u32, 234), stub_RegEnumKeyExA(CPU_REG_HANDLE, 0, @intFromPtr(&name), @intFromPtr(&size), 0, 0, 0, 0));
    try std.testing.expectEqual(@as(u8, 0xAA), name[0]);
    size = 2;
    try std.testing.expectEqual(@as(u32, 0), stub_RegEnumKeyExA(CPU_REG_HANDLE, 0, @intFromPtr(&name), @intFromPtr(&size), 0, 0, 0, 0));
    try std.testing.expectEqualStrings("0", std.mem.sliceTo(&name, 0));
    try std.testing.expectEqual(@as(u32, 1), size);
}

test "a DWORD value never overruns the caller's buffer" {
    var data: [4]u8 = @splat(0xAA);
    var size: u32 = 2;
    try std.testing.expectEqual(@as(u32, 234), RegQueryValueExA(CPU_REG_HANDLE, "~MHz", 0, null, &data, &size));
    try std.testing.expectEqual(@as(u32, 4), size);
    try std.testing.expectEqualSlices(u8, &@as([4]u8, @splat(0xAA)), &data);
    try std.testing.expectEqual(@as(u32, 87), RegQueryValueExA(CPU_REG_HANDLE, "~MHz", 0, null, &data, null));
    try std.testing.expectEqual(@as(u32, 0), RegQueryValueExA(CPU_REG_HANDLE, "~MHz", 0, null, &data, &size));
    try std.testing.expectEqual(@as(u32, 1000), std.mem.readInt(u32, &data, .little));
}

test "a string value converts between the A and W APIs" {
    const saved_values = guest_reg_value_count;
    const saved_keys = created_reg_key_count;
    defer {
        guest_reg_value_count = saved_values;
        created_reg_key_count = saved_keys;
    }
    const subkey = "Software\\CrossWidthKey";
    var created: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), stub_RegCreateKeyA(0x80000001, @intFromPtr(subkey.ptr), @intFromPtr(&created)));
    defer _ = RegCloseKey(created);
    var key: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), stub_RegOpenKeyA(0x80000001, @intFromPtr(subkey.ptr), @intFromPtr(&key)));
    defer _ = RegCloseKey(key);
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;

    try std.testing.expectEqual(@as(u32, 0), RegSetValueExA(key, @intFromPtr("Price"), 0, 1, @intFromPtr("\x80" ++ "5\x00"), 3));
    var units: [8]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(units));
    try std.testing.expectEqual(@as(u32, 0), RegQueryValueExW(key, @intFromPtr(wide("Price")), 0, 0, @intFromPtr(&units), @intFromPtr(&size)));
    try std.testing.expectEqual(@as(u32, 6), size);
    try std.testing.expectEqualSlices(u16, &.{ 0x20AC, '5', 0 }, units[0..3]);

    try std.testing.expectEqual(@as(u32, 0), RegSetValueExW(key, @intFromPtr(wide("Name")), 0, 1, @intFromPtr(wide("zine")), 10));
    var bytes: [8]u8 = undefined;
    size = bytes.len;
    try std.testing.expectEqual(@as(u32, 0), RegQueryValueExA(key, "Name", 0, null, &bytes, &size));
    try std.testing.expectEqualStrings("zine\x00", bytes[0..size]);
}

test "RegSetValue sizes its string, creates the key, and RegDeleteKey removes it once" {
    const saved_values = guest_reg_value_count;
    const saved_keys = created_reg_key_count;
    defer {
        guest_reg_value_count = saved_values;
        created_reg_key_count = saved_keys;
    }
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    inline for (.{ "Software\\DefaultA", "Software\\DefaultW" }, .{ false, true }) |subkey, is_wide| {
        const name = @intFromPtr(if (is_wide) wide(subkey) else subkey);
        const text = @intFromPtr(if (is_wide) wide("zine") else "zine");
        const set = if (is_wide) stub_RegSetValueW else stub_RegSetValueA;
        const query = if (is_wide) stub_RegQueryValueW else stub_RegQueryValueA;
        const delete = if (is_wide) RegDeleteKeyW else RegDeleteKeyA;
        const unit: u32 = if (is_wide) 2 else 1;
        var data: [16]u8 = undefined;
        var size: u32 = data.len;
        try std.testing.expectEqual(2, query(0x80000001, name, @intFromPtr(&data), @intFromPtr(&size)));
        try std.testing.expectEqual(87, set(0x80000001, name, 4, text, 0)); // REG_DWORD
        try std.testing.expectEqual(0, set(0x80000001, name, 1, text, 0));
        try std.testing.expectEqual(0, query(0x80000001, name, @intFromPtr(&data), @intFromPtr(&size)));
        try std.testing.expectEqual(5 * unit, size);
        try std.testing.expectEqualSlices(u8, @as([*]const u8, @ptrFromInt(text))[0..size], data[0..size]);
        var key: u32 = 0;
        try std.testing.expectEqual(0, RegOpenKeyExA(0x80000001, @intFromPtr(subkey), 0, 0, @intFromPtr(&key)));
        try std.testing.expectEqual(0, RegCloseKey(key));
        try std.testing.expectEqual(0, delete(0x80000001, name));
        try std.testing.expectEqual(2, delete(0x80000001, name));
    }
}

test "an empty value is stored, and a key without a default value has an empty one" {
    const saved_values = guest_reg_value_count;
    const saved_keys = created_reg_key_count;
    defer {
        guest_reg_value_count = saved_values;
        created_reg_key_count = saved_keys;
    }
    var key: u32 = 0;
    try std.testing.expectEqual(0, stub_RegCreateKeyA(0x80000001, @intFromPtr("Software\\Empty"), @intFromPtr(&key)));
    defer _ = RegCloseKey(key);
    try std.testing.expectEqual(0, RegSetValueExA(key, @intFromPtr("Flag"), 0, 0, 0, 0)); // REG_NONE
    var data: [4]u8 = @splat(0xAA);
    var size: u32 = data.len;
    var kind: u32 = 9;
    try std.testing.expectEqual(0, RegQueryValueExA(key, "Flag", 0, &kind, &data, &size));
    try std.testing.expectEqual([2]u32{ 0, 0 }, .{ kind, size });
    size = data.len;
    try std.testing.expectEqual(0, stub_RegQueryValueA(key, 0, @intFromPtr(&data), @intFromPtr(&size)));
    try std.testing.expectEqual(1, size);
    try std.testing.expectEqual(0, data[0]);
}
