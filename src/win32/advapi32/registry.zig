const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const reg_config = @import("registry_config.zig");
const runtime = @import("../../runtime.zig");
const ansi = @import("../../ansi.zig");
const unicase = @import("../../unicase.zig");

fn wideEqualsAsciiIgnoreCase(wide: []const u16, ascii: []const u8) bool {
    if (wide.len != ascii.len) return false;
    for (wide, ascii) |wc, ac| {
        if (wc > 0x7f or std.ascii.toLower(@as(u8, @intCast(wc))) != std.ascii.toLower(ac)) return false;
    }
    return true;
}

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

var next_reg_handle: u32 = 0xDE000001;
const CPU_REG_HANDLE: u32 = 0xDE00C000;

/// Opens the specified registry key.
/// Implementation status: Stub (always returns ERROR_FILE_NOT_FOUND)
/// Fake registry handle for HKLM\HARDWARE\DESCRIPTION\System\CentralProcessor\0
pub fn RegOpenKeyExA(hKey: usize, lpSubKey: usize, ulOptions: u32, samDesired: u32, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    _ = ulOptions;
    _ = samDesired;
    const key = if (lpSubKey != 0) trace.c_span(lpSubKey) else "";

    // Build full registry path from root key handle + subkey
    const full_path = buildFullPath(hKey, key);

    // A key this process created is openable on a rerun: RegCreateKeyEx*
    // recorded it, so RegOpenKeyEx* must find it instead of reporting
    // not-found for a key the guest just created.
    // Snapshot first: buildFullPath returns a shared static buffer, and
    // upperString into another buffer is safe, but the snapshot also
    // survives the storeHandlePath copy below.
    var snap_buf: [768]u8 = undefined;
    var upper_buf: [768]u8 = undefined;
    const full_snap = if (full_path.len < snap_buf.len) blk: {
        @memcpy(snap_buf[0..full_path.len], full_path);
        break :blk snap_buf[0..full_path.len];
    } else full_path;
    const upper_full = if (full_snap.len < upper_buf.len) upperAnsiString(&upper_buf, full_snap) else full_snap;
    const guest_created = isCreatedRegKey(upper_full);
    // Check TOML config first
    if (guest_created or reg_config.keyExists(full_path)) {
        if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyExA(0x{X}, '{s}') -> OK (config)\n", .{ hKey, key });
        if (phkResult != 0) {
            // phkResult is a guest pointer (usize param — not auto-translated).
            const handle = allocRegHandle();
            @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = handle;
            // Store the path for later RegQueryValueEx lookups
            storeHandlePath(handle, full_path);
        }
        return 0; // ERROR_SUCCESS
    }

    // Legacy: hardcoded CPU registry key
    if (isCpuRegKey(hKey, key)) {
        if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyExA(0x{X}, '{s}') -> OK (CPU)\n", .{ hKey, key });
        if (phkResult != 0) @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = CPU_REG_HANDLE;
        return 0; // ERROR_SUCCESS
    }

    if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyExA(0x{X}, '{s}') -> ERROR_FILE_NOT_FOUND\n", .{ hKey, key });
    if (phkResult != 0) @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = 0;
    return 2; // ERROR_FILE_NOT_FOUND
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

/// Reserves the next key handle. Unique across threads, so a handle paired
/// with its path in a separate section cannot be claimed twice.
fn allocRegHandle() u32 {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    const handle = next_reg_handle;
    next_reg_handle +%= 1;
    return handle;
}

fn storeHandlePath(handle: u32, path: []const u8) void {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    // Reuse a slot freed by RegCloseKey, else append. Without reuse a guest
    // opening/closing keys in a loop fills MAX_HANDLES once for the process:
    // later opens still return a handle but store no path, so queries stop
    // resolving. Scan for a free slot first so closed keys recycle.
    for (&handle_paths) |*entry| {
        if (entry.handle == 0) {
            entry.handle = handle;
            const copy_len = @min(path.len, entry.path.len);
            @memcpy(entry.path[0..copy_len], path[0..copy_len]);
            entry.len = @intCast(copy_len);
            return;
        }
    }
    if (handle_count >= MAX_HANDLES) return;
    var entry = &handle_paths[handle_count];
    entry.handle = handle;
    const copy_len = @min(path.len, entry.path.len);
    @memcpy(entry.path[0..copy_len], path[0..copy_len]);
    entry.len = @intCast(copy_len);
    handle_count += 1;
}

/// Copies a handle's path into `out` under the lock. The caller reads the
/// slice after this returns, so a slice into the table raced `storeHandlePath`
/// recycling the slot (closed key's slot reused for a new path overwrites
/// path/len mid-read). Scan the whole table, not [0..handle_count]:
/// `storeHandlePath` recycles the first free (handle==0) slot, which is
/// slot 0 for the first handle ever stored, while handle_count only grows
/// on the append path once no free slot exists. A nonzero handle never
/// matches a free slot.
fn lookupHandlePathInto(handle: u32, out: *[512]u8) ?[]const u8 {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (&handle_paths) |*entry| {
        if (entry.handle != 0 and entry.handle == handle) {
            @memcpy(out[0..entry.len], entry.path[0..entry.len]);
            return out[0..entry.len];
        }
    }
    return null;
}

/// Frees a handle's slot so a later open can reuse it. Returns true when the
/// handle named a live entry. CPU_REG_HANDLE is never stored, so it misses.
fn releaseHandlePath(handle: u32) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (&handle_paths) |*entry| {
        if (entry.handle == handle) {
            entry.handle = 0;
            entry.len = 0;
            return true;
        }
    }
    return false;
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

fn rememberCreatedRegKey(full_path_upper: []const u8) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    if (full_path_upper.len >= created_reg_keys[0].len) return false;
    for (created_reg_keys[0..created_reg_key_count], created_reg_key_lens[0..created_reg_key_count]) |*stored, len| {
        if (std.mem.eql(u8, stored[0..len], full_path_upper)) return false;
    }
    if (created_reg_key_count >= MAX_CREATED_REG_KEYS) return false;
    const stored = &created_reg_keys[created_reg_key_count];
    @memcpy(stored[0..full_path_upper.len], full_path_upper);
    created_reg_key_lens[created_reg_key_count] = full_path_upper.len;
    created_reg_key_count += 1;
    return true;
}

fn isCreatedRegKey(full_path_upper: []const u8) bool {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (created_reg_keys[0..created_reg_key_count], created_reg_key_lens[0..created_reg_key_count]) |*stored, len| {
        if (std.mem.eql(u8, stored[0..len], full_path_upper)) return true;
    }
    return false;
}

/// Disposition for a RegCreateKeyEx* of `full_path_upper`: 2 when the key
/// already exists (a config-known key, or one this process created
/// earlier), else 1 — and the creation is remembered for the next call.
fn regCreateDisposition(full_path_upper: []const u8) u32 {
    if (reg_config.keyExists(full_path_upper)) return 2;
    if (isCreatedRegKey(full_path_upper)) return 2;
    _ = rememberCreatedRegKey(full_path_upper);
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
    data_len: u16,
    data: [MAX_GUEST_REG_DATA_LEN]u8,
};

fn findGuestRegValue(key_path_upper: []const u8, value_name: []const u8) ?GuestRegValueCopy {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (guest_reg_values[0..guest_reg_value_count]) |*entry| {
        if (regValueKeyMatches(entry, key_path_upper) and
            eqlNameIgnoreCaseAnsi(entry.name[0..entry.name_len], value_name))
        {
            var copy: GuestRegValueCopy = .{
                .reg_type = entry.reg_type,
                .data_len = entry.data_len,
                .data = undefined,
            };
            @memcpy(copy.data[0..entry.data_len], entry.data[0..entry.data_len]);
            return copy;
        }
    }
    return null;
}

fn storeGuestRegValue(key_path: []const u8, value_name: []const u8, reg_type: u32, data: []const u8) u32 {
    var key_upper_buf: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    const key_upper = upperGuestKey(key_path, &key_upper_buf) orelse return 234; // ERROR_MORE_DATA
    if (value_name.len > MAX_GUEST_REG_NAME_LEN or data.len > MAX_GUEST_REG_DATA_LEN or
        data.len == 0) return 234; // ERROR_MORE_DATA

    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (guest_reg_values[0..guest_reg_value_count]) |*entry| {
        if (regValueKeyMatches(entry, key_upper) and
            eqlNameIgnoreCaseAnsi(entry.name[0..entry.name_len], value_name))
        {
            // A rerun of the same set overwrites in place: same slot, same
            // bytes, same state as running once.
            entry.reg_type = reg_type;
            @memcpy(entry.data[0..data.len], data);
            entry.data_len = @intCast(data.len);
            return 0;
        }
    }
    if (guest_reg_value_count >= MAX_GUEST_REG_VALUES) return 234; // ERROR_MORE_DATA
    var entry = &guest_reg_values[guest_reg_value_count];
    entry.key_upper_len = @intCast(key_upper.len);
    @memcpy(entry.key_upper[0..key_upper.len], key_upper);
    entry.name_len = @intCast(value_name.len);
    @memcpy(entry.name[0..value_name.len], value_name);
    entry.data_len = @intCast(data.len);
    @memcpy(entry.data[0..data.len], data);
    entry.reg_type = reg_type;
    guest_reg_value_count += 1;
    return 0;
}

fn deleteGuestRegValue(key_path: []const u8, value_name: []const u8) bool {
    var key_upper_buf: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    const key_upper = upperGuestKey(key_path, &key_upper_buf) orelse return false;
    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (guest_reg_values[0..guest_reg_value_count], 0..guest_reg_value_count) |*entry, i| {
        if (regValueKeyMatches(entry, key_upper) and
            eqlNameIgnoreCaseAnsi(entry.name[0..entry.name_len], value_name))
        {
            const last = guest_reg_value_count - 1;
            if (i != last) guest_reg_values[i] = guest_reg_values[last];
            guest_reg_values[last] = .{};
            guest_reg_value_count = last;
            return true;
        }
    }
    return false;
}

fn deleteGuestRegValuesForKey(key_path_upper: []const u8) void {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    var i: usize = 0;
    while (i < guest_reg_value_count) {
        if (regValueKeyMatches(&guest_reg_values[i], key_path_upper)) {
            const last = guest_reg_value_count - 1;
            if (i != last) guest_reg_values[i] = guest_reg_values[last];
            guest_reg_values[last] = .{};
            guest_reg_value_count = last;
        } else {
            i += 1;
        }
    }
}

fn forgetCreatedRegKey(full_path_upper: []const u8) void {
    registry_mutex.lock();
    defer registry_mutex.unlock();
    for (created_reg_keys[0..created_reg_key_count], 0..created_reg_key_count) |*stored, i| {
        if (std.mem.eql(u8, stored[0..created_reg_key_lens[i]], full_path_upper)) {
            const last = created_reg_key_count - 1;
            if (i != last) {
                @memcpy(stored, &created_reg_keys[last]);
                created_reg_key_lens[i] = created_reg_key_lens[last];
            }
            created_reg_key_lens[last] = 0;
            created_reg_key_count = last;
            return;
        }
    }
}

/// Closes a registry key handle (RegCloseKey). Frees the handle-table slot
/// `RegOpenKeyExA` took, so open/close cycles recycle instead of filling
/// MAX_HANDLES once for the life of the process. Unknown handles still
/// report success: most key handles are synthetic counters with no slot.
/// Implementation status: Partially implemented
pub fn RegCloseKey(hKey: usize) callconv(w32cc.WINAPI) u32 {
    _ = releaseHandlePath(@truncate(hKey));
    if (trace.enable_tracing) trace.print("ADVAPI32: RegCloseKey(0x{X})\n", .{hKey});
    return 0; // ERROR_SUCCESS
}

/// Build full registry path from a root key handle + subkey.
/// E.g., (0x80000002, "Software\\Microsoft") → "HKLM\\Software\\Microsoft"
/// Per-thread scratch for `buildFullPath`: two guest threads opening keys
/// concurrently overwrote the one static buffer, so a thread could store or
/// query a path built for another thread's key. Thread-local keeps the
/// returned slice valid for the caller's own next use (callers snapshot
/// before a second `buildFullPath` call, exactly as with the shared buffer).
threadlocal var build_path_buf: [1024]u8 = undefined;

fn buildFullPath(hKey: usize, subkey: []const u8) []const u8 {
    // If hKey is a previously opened handle, prepend its path
    var parent_buf: [512]u8 = undefined;
    if (lookupHandlePathInto(@truncate(hKey), &parent_buf)) |parent_path| {
        if (subkey.len == 0) {
            const total = parent_path.len;
            @memcpy(build_path_buf[0..total], parent_path);
            return build_path_buf[0..total];
        }
        const total = parent_path.len + 1 + subkey.len;
        if (total > build_path_buf.len) return subkey;
        @memcpy(build_path_buf[0..parent_path.len], parent_path);
        build_path_buf[parent_path.len] = '\\';
        @memcpy(build_path_buf[parent_path.len + 1 ..][0..subkey.len], subkey);
        return build_path_buf[0..total];
    }

    // Root key handles
    const prefix: []const u8 = switch (hKey) {
        0x80000000 => "HKCR",
        0x80000001 => "HKCU",
        0x80000002 => "HKLM",
        0x80000003 => "HKU",
        0x80000005 => "HKCC",
        else => return subkey,
    };

    if (subkey.len == 0) return prefix;
    const total = prefix.len + 1 + subkey.len;
    if (total > build_path_buf.len) return subkey;
    @memcpy(build_path_buf[0..prefix.len], prefix);
    build_path_buf[prefix.len] = '\\';
    @memcpy(build_path_buf[prefix.len + 1 ..][0..subkey.len], subkey);
    return build_path_buf[0..total];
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
/// Implementation status: Stub (always returns ERROR_FILE_NOT_FOUND)
pub fn RegQueryValueExA(hKey: usize, lpValueName: ?[*:0]const u8, lpReserved: usize, lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32) callconv(w32cc.WINAPI) u32 {
    _ = lpReserved;
    const name = if (lpValueName) |n| std.mem.span(n) else "";
    const REG_SZ: u32 = 1;
    const REG_DWORD: u32 = 4;

    // Look up by handle → path mapping. A guest-written value overrides
    // the embedded config; deleting it reveals the config value again.
    var key_buf: [512]u8 = undefined;
    if (lookupHandlePathInto(@truncate(hKey), &key_buf)) |key_path| {
        var g_upper: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
        if (upperGuestKey(key_path, &g_upper)) |key_upper| {
            if (findGuestRegValue(key_upper, name)) |gv_copy| {
                if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueExA('{s}\\{s}') -> guest value\n", .{ key_path, name });
                return writeGuestRegValue(lpType, lpData, lpcbData, &gv_copy);
            }
        }
        if (reg_config.lookup(key_path, name)) |val| {
            if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueExA('{s}\\{s}') -> config\n", .{ key_path, name });
            return switch (val) {
                .string => |s| writeRegString(lpType, lpData, lpcbData, REG_SZ, s),
                .dword => |d| writeRegDword(lpType, if (lpData) |p| @ptrCast(@alignCast(p)) else null, lpcbData, REG_DWORD, d),
            };
        }
    }

    // Legacy: hardcoded CPU registry values
    if (hKey == CPU_REG_HANDLE) {
        if (std.ascii.eqlIgnoreCase(name, "ProcessorNameString")) {
            return writeRegString(lpType, lpData, lpcbData, REG_SZ, "Intel Pentium III");
        } else if (std.ascii.eqlIgnoreCase(name, "Identifier")) {
            return writeRegString(lpType, lpData, lpcbData, REG_SZ, "x86 Family 6 Model 8 Stepping 3");
        } else if (std.ascii.eqlIgnoreCase(name, "VendorIdentifier")) {
            return writeRegString(lpType, lpData, lpcbData, REG_SZ, "GenuineIntel");
        } else if (std.ascii.eqlIgnoreCase(name, "~MHz")) {
            return writeRegDword(lpType, if (lpData) |p| @ptrCast(@alignCast(p)) else null, lpcbData, REG_DWORD, 1000);
        } else if (std.ascii.eqlIgnoreCase(name, "FeatureSet")) {
            return writeRegDword(lpType, if (lpData) |p| @ptrCast(@alignCast(p)) else null, lpcbData, REG_DWORD, 0x2FFF);
        }
        if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueExA(CPU, '{s}') -> NOT_FOUND\n", .{name});
        return 2;
    }

    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueExA(0x{X}, '{s}') -> ERROR_FILE_NOT_FOUND\n", .{ hKey, name });
    return 2; // ERROR_FILE_NOT_FOUND
}

fn writeRegString(lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32, regType: u32, value: []const u8) u32 {
    const needed: u32 = @intCast(value.len + 1);
    if (lpType) |p| p.* = regType;
    if (lpcbData) |cb| {
        const buf_size = cb.*;
        cb.* = needed;
        if (lpData) |dst| {
            if (buf_size >= needed) {
                @memcpy(dst[0..value.len], value);
                dst[value.len] = 0;
                return 0;
            }
            return 234; // ERROR_MORE_DATA
        }
        return 0; // just querying size
    }
    return 0;
}

fn writeRegDword(lpType: ?*u32, lpData: ?*align(1) u32, lpcbData: ?*u32, regType: u32, value: u32) u32 {
    if (lpType) |p| p.* = regType;
    if (lpcbData) |p| p.* = 4;
    if (lpData) |p| p.* = value;
    return 0;
}

/// Creates the specified registry key.
/// Copy a guest-written value out with the RegQueryValueEx contract: the
/// size (or ERROR_MORE_DATA) is reported even when the buffer is absent
/// or short, and a short buffer is left untouched.
fn writeGuestRegValue(lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32, gv: *const GuestRegValueCopy) u32 {
    if (lpType) |pp| pp.* = gv.reg_type;
    if (lpcbData) |cb| {
        const buf_size = cb.*;
        cb.* = gv.data_len;
        if (lpData) |dst| {
            if (buf_size >= gv.data_len) {
                @memcpy(dst[0..gv.data_len], gv.data[0..gv.data_len]);
                return 0;
            }
            return 234; // ERROR_MORE_DATA
        }
        return 0; // just querying size
    }
    return 0;
}

fn writeGuestRegValueW(lpType: usize, lpData: usize, lpcbData: usize, gv: *const GuestRegValueCopy) u32 {
    if (lpType != 0) @as(*u32, @ptrFromInt(lpType)).* = gv.reg_type;
    if (lpcbData != 0) {
        const cb = @as(*u32, @ptrFromInt(lpcbData));
        const buf_size = cb.*;
        cb.* = gv.data_len;
        if (lpData != 0) {
            if (buf_size >= gv.data_len) {
                @memcpy(@as([*]u8, @ptrFromInt(lpData))[0..gv.data_len], gv.data[0..gv.data_len]);
                return 0;
            }
            return 234; // ERROR_MORE_DATA
        }
        return 0; // just querying size
    }
    return 0;
}

/// Creates the specified registry key.
/// Implementation status: Stub (always returns ERROR_SUCCESS, creates a synthetic handle)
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
    const key = if (lpSubKey != 0) trace.c_span(lpSubKey) else "";
    if (trace.enable_tracing) {
        trace.print("ADVAPI32: RegCreateKeyExA('{s}')\n", .{key});
    }
    // The full path decides created-vs-opened; a key with no subkey is its
    // parent. Uppercase it once, as keyExists compares case-insensitively.
    // Snapshot first: buildFullPath's static buffer would otherwise be
    // uppercased in place by a later call before storeHandlePath copies it.
    var upper_buf: [768]u8 = undefined;
    var snap_buf: [768]u8 = undefined;
    const full_path = buildFullPath(hKey, key);
    const full_snap = if (full_path.len < snap_buf.len) blk: {
        @memcpy(snap_buf[0..full_path.len], full_path);
        break :blk snap_buf[0..full_path.len];
    } else full_path;
    const upper_path = if (full_snap.len < upper_buf.len) upperAnsiString(&upper_buf, full_snap) else full_snap;
    const disposition = regCreateDisposition(upper_path);
    if (phkResult != 0) {
        const handle = allocRegHandle();
        @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = handle;
        // Keep the handle→path mapping so the created key resolves to the
        // same config values RegOpenKeyEx-found keys do.
        storeHandlePath(handle, full_snap);
    }
    if (lpdwDisposition != 0) {
        @as(*u32, @ptrFromInt(trace.addr(lpdwDisposition))).* = disposition;
    }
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
    const name = if (lpValueName != 0) trace.c_span(lpValueName) else "";
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueExA('{s}')\n", .{name});
    if (hKey == CPU_REG_HANDLE or cbData == 0 or lpData == 0) return 87; // ERROR_INVALID_PARAMETER
    var key_buf: [512]u8 = undefined;
    const key_path = lookupHandlePathInto(@truncate(hKey), &key_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    const data = @as([*]const u8, @ptrFromInt(trace.addr(lpData)))[0..cbData];
    return storeGuestRegValue(key_path, name, dwType, data);
}

/// Deletes a subkey and its values from the specified platform-specific view of the registry.
/// Drops the guest-written values under the key and its created-key
/// record, so a later create reports REG_CREATED_NEW_KEY again. A rerun
/// of the delete still succeeds: deleting an already-deleted guest key
/// is the same state.
pub fn RegDeleteKeyA(hKey: usize, lpSubKey: usize) callconv(w32cc.WINAPI) u32 {
    const key = if (lpSubKey != 0) trace.c_span(lpSubKey) else "";
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteKeyA\n", .{});
    var upper_buf: [768]u8 = undefined;
    const full_path = buildFullPath(hKey, key);
    if (full_path.len < upper_buf.len) {
        const upper = upperAnsiString(&upper_buf, full_path);
        deleteGuestRegValuesForKey(upper);
        forgetCreatedRegKey(upper);
    }
    return 0;
}

/// Removes a named value from the specified registry key. Only the
/// guest-written override goes: a config-backed value is revealed again
/// on the next query. Rerunning the delete is a no-op success.
pub fn stub_RegDeleteValueA(hKey: usize, lpValueName: usize) callconv(w32cc.WINAPI) u32 {
    const name = if (lpValueName != 0) trace.c_span(lpValueName) else "";
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteValueA\n", .{});
    var key_buf: [512]u8 = undefined;
    if (lookupHandlePathInto(@truncate(hKey), &key_buf)) |key_path| {
        _ = deleteGuestRegValue(key_path, name);
    }
    return 0;
}

/// Enumerates the subkeys of the specified open registry key.
/// Implementation status: Stub (always returns ERROR_NO_MORE_ITEMS)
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
            if (lpcchName < 2) return 234; // ERROR_MORE_DATA
            const name = @as([*]u8, @ptrFromInt(trace.addr(lpName)));
            name[0] = '0';
            name[1] = 0;
            @as(*u32, @ptrFromInt(trace.addr(lpcchName))).* = 1;
        }
        return 0; // ERROR_SUCCESS
    }
    if (trace.enable_tracing) trace.print("ADVAPI32: RegEnumKeyExA(idx={d}) -> ERROR_NO_MORE_ITEMS\n", .{dwIndex});
    return 259; // ERROR_NO_MORE_ITEMS
}

/// Enumerates the subkeys of the specified open registry key.
/// Implementation status: Stub (always returns ERROR_NO_MORE_ITEMS)
pub fn RegEnumKeyA(hKey: usize, dwIndex: u32, lpName: usize, cchName: u32) callconv(w32cc.WINAPI) u32 {
    _ = hKey;
    _ = dwIndex;
    _ = lpName;
    _ = cchName;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegEnumKeyA -> ERROR_NO_MORE_ITEMS\n", .{});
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
    if (lpcSubKeys != 0) @as(*u32, @ptrFromInt(lpcSubKeys)).* = 0;
    if (lpcbMaxSubKeyLen != 0) @as(*u32, @ptrFromInt(lpcbMaxSubKeyLen)).* = 0;
    if (lpcbMaxClassLen != 0) @as(*u32, @ptrFromInt(lpcbMaxClassLen)).* = 0;
    if (lpcValues != 0) @as(*u32, @ptrFromInt(lpcValues)).* = 0;
    if (lpcbMaxValueNameLen != 0) @as(*u32, @ptrFromInt(lpcbMaxValueNameLen)).* = 0;
    if (lpcbMaxValueLen != 0) @as(*u32, @ptrFromInt(lpcbMaxValueLen)).* = 0;
    if (lpcbSecurityDescriptor != 0) @as(*u32, @ptrFromInt(lpcbSecurityDescriptor)).* = 0;
    return 0;
}

/// Implementation status: Stub
pub fn stub_RegFlushKey(hKey: usize) callconv(w32cc.WINAPI) u32 {
    _ = hKey;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegFlushKey\n", .{});
    return 0;
}

/// Implementation status: No-op fallback
pub fn stub_RegOpenKeyA(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    _ = hKey;
    _ = phkResult;
    if (trace.enable_tracing) {
        const key = if (lpSubKey != 0) trace.c_span(lpSubKey) else "(null)";
        trace.print("ADVAPI32: RegOpenKeyA('{s}') -> ERROR_FILE_NOT_FOUND\n", .{key});
    }
    return 2; // ERROR_FILE_NOT_FOUND
}

/// Implementation status: Partially implemented
pub fn RegQueryValueExW(hKey: usize, lpValueName: usize, lpReserved: usize, lpType: usize, lpData: usize, lpcbData: usize) callconv(w32cc.WINAPI) u32 {
    _ = lpReserved;
    const name = trace.c_span_w(lpValueName);

    if (hKey == CPU_REG_HANDLE) {
        const REG_SZ: u32 = 1;
        const REG_DWORD: u32 = 4;
        if (wideEqualsAsciiIgnoreCase(name, "ProcessorNameString")) {
            return writeRegStringW(lpType, lpData, lpcbData, REG_SZ, "Intel Pentium III");
        } else if (wideEqualsAsciiIgnoreCase(name, "Identifier")) {
            return writeRegStringW(lpType, lpData, lpcbData, REG_SZ, "x86 Family 6 Model 8 Stepping 3");
        } else if (wideEqualsAsciiIgnoreCase(name, "VendorIdentifier")) {
            return writeRegStringW(lpType, lpData, lpcbData, REG_SZ, "GenuineIntel");
        } else if (wideEqualsAsciiIgnoreCase(name, "~MHz")) {
            return writeRegDword(
                if (lpType != 0) @as(?*u32, @ptrFromInt(lpType)) else null,
                if (lpData != 0) @as(?*align(1) u32, @ptrFromInt(lpData)) else null,
                if (lpcbData != 0) @as(?*u32, @ptrFromInt(lpcbData)) else null,
                REG_DWORD,
                1000,
            );
        } else if (wideEqualsAsciiIgnoreCase(name, "FeatureSet")) {
            return writeRegDword(
                if (lpType != 0) @as(?*u32, @ptrFromInt(lpType)) else null,
                if (lpData != 0) @as(?*align(1) u32, @ptrFromInt(lpData)) else null,
                if (lpcbData != 0) @as(?*u32, @ptrFromInt(lpcbData)) else null,
                REG_DWORD,
                0x2FFF,
            );
        }
        if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueExW(CPU, {any}) -> NOT_FOUND\n", .{name});
        return 2;
    }

    // Guest-written values, narrowed like the CPU names. A non-ASCII
    // value name cannot have been stored by the W set (it narrows the
    // same way), so the miss falls through to not-found. A guest value
    // overrides the embedded config, exactly as the A twin orders them.
    var narrow_buf: [MAX_GUEST_REG_NAME_LEN]u8 = undefined;
    if (narrowWideName(name, &narrow_buf)) |narrow| {
        var key_buf: [512]u8 = undefined;
        if (lookupHandlePathInto(@truncate(hKey), &key_buf)) |key_path| {
            var g_upper: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
            if (upperGuestKey(key_path, &g_upper)) |key_upper| {
                if (findGuestRegValue(key_upper, narrow)) |gv_copy| {
                    return writeGuestRegValueW(lpType, lpData, lpcbData, &gv_copy);
                }
            }
            // The embedded config serves the W twin too: same key path
            // and value name the A query used, narrowed to the CP1252
            // bytes the config keys on. Stored strings are CP1252, so
            // `writeRegStringW` expands each byte to its code point.
            if (reg_config.lookup(key_path, narrow)) |val| {
                return switch (val) {
                    .string => |s| writeRegStringW(lpType, lpData, lpcbData, 1, s),
                    .dword => |d| writeRegDword(
                        if (lpType != 0) @as(?*u32, @ptrFromInt(lpType)) else null,
                        if (lpData != 0) @as(?*align(1) u32, @ptrFromInt(lpData)) else null,
                        if (lpcbData != 0) @as(?*u32, @ptrFromInt(lpcbData)) else null,
                        4,
                        d,
                    ),
                };
            }
        }
    }

    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueExW({any}) -> ERROR_FILE_NOT_FOUND\n", .{name});
    return 2; // ERROR_FILE_NOT_FOUND
}

fn writeRegStringW(lpType: usize, lpData: usize, lpcbData: usize, regType: u32, value: []const u8) u32 {
    // `value` is CP1252 bytes (hardcoded strings are ASCII, config
    // strings were encoded at insert): expand each byte through the
    // code page to its code point instead of copying the byte as a
    // UTF-16 unit, or 0x80 (euro) would arrive as U+0080.
    var units: [2048]u16 = undefined;
    if (value.len + 1 > units.len) {
        // Longer than the scratch: report the needed size only.
        if (lpType != 0) @as(*u32, @ptrFromInt(lpType)).* = regType;
        if (lpcbData != 0) @as(*u32, @ptrFromInt(lpcbData)).* = @intCast((value.len + 1) * 2);
        return if (lpData == 0) 0 else 234;
    }
    // Every CP1252 code point is in the BMP (table max U+2122).
    for (value, 0..) |b, i| units[i] = @intCast(ansi.byteToCodepoint(b));
    units[value.len] = 0;
    const needed: u32 = @intCast((value.len + 1) * 2); // UTF-16 bytes
    if (lpType != 0) @as(*u32, @ptrFromInt(lpType)).* = regType;
    if (lpcbData != 0) {
        const buf_size = @as(*u32, @ptrFromInt(lpcbData)).*;
        @as(*u32, @ptrFromInt(lpcbData)).* = needed;
        if (lpData != 0 and buf_size >= needed) {
            const dst = @as([*]u16, @ptrFromInt(lpData));
            @memcpy(dst[0 .. value.len + 1], units[0 .. value.len + 1]);
            return 0;
        }
        if (lpData == 0) return 0;
        return 234; // ERROR_MORE_DATA
    }
    return 0;
}

/// Wide twin of RegSetValueExA: the value name narrows to CP1252 bytes
/// (a non-ASCII code unit fails instead of aliasing through its low
/// byte), the data is stored verbatim.
pub fn RegSetValueExW(hKey: usize, lpValueName: usize, reserved: u32, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    _ = reserved;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueExW\n", .{});
    if (hKey == CPU_REG_HANDLE or cbData == 0 or lpData == 0) return 87; // ERROR_INVALID_PARAMETER
    var key_buf: [512]u8 = undefined;
    const key_path = lookupHandlePathInto(@truncate(hKey), &key_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    var narrow_buf: [MAX_GUEST_REG_NAME_LEN]u8 = undefined;
    const narrow = narrowWideName(trace.c_span_w(lpValueName), &narrow_buf) orelse return 234; // ERROR_MORE_DATA
    const data = @as([*]const u8, @ptrFromInt(trace.addr(lpData)))[0..cbData];
    return storeGuestRegValue(key_path, narrow, dwType, data);
}

/// Implementation status: Stub
pub fn stub_RegCreateKeyA(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    // Route through RegCreateKeyExA so the created-key record (and its
    // disposition bookkeeping) stays in one place.
    return RegCreateKeyExA(hKey, lpSubKey, 0, 0, 0, 0, 0, phkResult, 0);
}

/// Implementation status: Stub
pub fn stub_RegCreateKeyW(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    return RegCreateKeyExW(hKey, lpSubKey, 0, 0, 0, 0, 0, phkResult, 0);
}

/// --- W variant stubs for win2k apps ---
/// Implementation status: Partially implemented
pub fn RegOpenKeyExW(hKey: usize, lpSubKey: usize, ulOptions: u32, samDesired: u32, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    _ = ulOptions;
    _ = samDesired;
    const key = trace.c_span_w(lpSubKey);
    const matches_cpu = isCpuRegKeyWide(hKey, key);

    if (matches_cpu) {
        if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyExW(0x{X}, {any}) -> OK (CPU)\n", .{ hKey, key });
        if (phkResult != 0) @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = CPU_REG_HANDLE;
        return 0;
    }

    // Wide twins of the A paths also see keys created through the
    // narrow create (and vice versa): the created-key record is keyed
    // by the narrowed full path.
    var narrow_buf: [768]u8 = undefined;
    if (narrowWideName(key, &narrow_buf)) |narrow| {
        const full_path = buildFullPath(hKey, narrow);
        var upper_buf: [768]u8 = undefined;
        if (full_path.len < upper_buf.len and
            (isCreatedRegKey(upperAnsiString(&upper_buf, full_path)) or reg_config.keyExists(full_path)))
        {
            const handle = allocRegHandle();
            if (phkResult != 0) @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = handle;
            storeHandlePath(handle, full_path);
            if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyExW('{s}') -> OK (guest-created)\n", .{full_path});
            return 0;
        }
    }

    if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyExW(0x{X}, {any}) -> ERROR_FILE_NOT_FOUND\n", .{ hKey, key });
    if (phkResult != 0) @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = 0;
    return 2; // ERROR_FILE_NOT_FOUND
}

fn isCpuRegKeyWide(hKey: usize, key: []const u16) bool {
    if (hKey != 0x80000002) return false;
    return wideEqualsAsciiIgnoreCase(key, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0") or
        wideEqualsAsciiIgnoreCase(key, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor");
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
    const full_path = buildFullPath(hKey, narrow);
    var upper_buf: [768]u8 = undefined;
    const upper_path = if (full_path.len < upper_buf.len) upperAnsiString(&upper_buf, full_path) else full_path;
    const disposition = regCreateDisposition(upper_path);
    if (phkResult != 0) {
        const handle = allocRegHandle();
        @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = handle;
        storeHandlePath(handle, full_path);
    }
    if (lpdwDisposition != 0) {
        @as(*u32, @ptrFromInt(trace.addr(lpdwDisposition))).* = disposition;
    }
    return 0;
}

/// Implementation status: No-op fallback
pub fn stub_RegOpenKeyW(hKey: usize, lpSubKey: usize, phkResult: usize) callconv(w32cc.WINAPI) u32 {
    _ = hKey;
    _ = lpSubKey;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegOpenKeyW -> ERROR_FILE_NOT_FOUND\n", .{});
    if (phkResult != 0) @as(*u32, @ptrFromInt(trace.addr(phkResult))).* = 0;
    return 2;
}

/// Implementation status: Partially implemented
pub fn RegDeleteKeyW(hKey: usize, lpSubKey: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteKeyW\n", .{});
    var narrow_buf: [512]u8 = undefined;
    const narrow = narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    var upper_buf: [768]u8 = undefined;
    const full_path = buildFullPath(hKey, narrow);
    if (full_path.len < upper_buf.len) {
        const upper = upperAnsiString(&upper_buf, full_path);
        deleteGuestRegValuesForKey(upper);
        forgetCreatedRegKey(upper);
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn stub_RegDeleteValueW(hKey: usize, lpValueName: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegDeleteValueW\n", .{});
    var narrow_buf: [MAX_GUEST_REG_NAME_LEN]u8 = undefined;
    if (narrowWideName(trace.c_span_w(lpValueName), &narrow_buf)) |narrow| {
        var key_buf: [512]u8 = undefined;
        if (lookupHandlePathInto(@truncate(hKey), &key_buf)) |key_path| {
            _ = deleteGuestRegValue(key_path, narrow);
        }
    }
    return 0;
}

/// RegSetValueW(hKey, lpSubKey, dwType, lpData, cbData): sets the
/// default value of the (sub)key. Reruns store the same slot again.
/// Implementation status: Partially implemented
pub fn stub_RegSetValueW(hKey: usize, lpSubKey: usize, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueW\n", .{});
    if (hKey == CPU_REG_HANDLE or cbData == 0 or lpData == 0) return 87; // ERROR_INVALID_PARAMETER
    var narrow_buf: [768]u8 = undefined;
    const narrow = narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf) orelse return 234; // ERROR_MORE_DATA
    const full_path = buildFullPath(hKey, narrow);
    const data = @as([*]const u8, @ptrFromInt(trace.addr(lpData)))[0..cbData];
    // Created keys open by name too, so RegSetValue on a created-then-
    // reopened subkey lands under the same full path.
    return storeGuestRegValue(full_path, "", dwType, data);
}

/// RegSetValueA(hKey, lpSubKey, dwType, lpData, cbData): narrow twin.
/// Implementation status: Partially implemented
pub fn stub_RegSetValueA(hKey: usize, lpSubKey: usize, dwType: u32, lpData: usize, cbData: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegSetValueA\n", .{});
    if (hKey == CPU_REG_HANDLE or cbData == 0 or lpData == 0) return 87; // ERROR_INVALID_PARAMETER
    const subkey = if (lpSubKey != 0) trace.c_span(lpSubKey) else "";
    const full_path = buildFullPath(hKey, subkey);
    const data = @as([*]const u8, @ptrFromInt(trace.addr(lpData)))[0..cbData];
    return storeGuestRegValue(full_path, "", dwType, data);
}

/// RegQueryValueA/W read the default value ("" name) of the key or
/// subkey. Rerunning a query changes nothing; a guest-written default
/// is found before the embedded config.
pub fn stub_RegQueryValueA(hKey: usize, lpSubKey: usize, lpData: usize, lpcbData: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueA\n", .{});
    const subkey = if (lpSubKey != 0) trace.c_span(lpSubKey) else "";
    const full_path = buildFullPath(hKey, subkey);
    var g_upper: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    if (upperGuestKey(full_path, &g_upper)) |key_upper| {
        if (findGuestRegValue(key_upper, "")) |gv_copy| {
            const lp_type: ?*u32 = null;
            const lp_data: ?[*]u8 = if (lpData != 0) @ptrFromInt(trace.addr(lpData)) else null;
            const lp_cb: ?*u32 = if (lpcbData != 0) @ptrFromInt(trace.addr(lpcbData)) else null;
            return writeGuestRegValue(lp_type, lp_data, lp_cb, &gv_copy);
        }
    }
    return 2; // ERROR_FILE_NOT_FOUND
}

/// Implementation status: Partially implemented
pub fn RegEnumKeyW(hKey: usize, dwIndex: u32, lpName: usize, cchName: u32) callconv(w32cc.WINAPI) u32 {
    _ = hKey;
    _ = dwIndex;
    _ = lpName;
    _ = cchName;
    if (trace.enable_tracing) trace.print("ADVAPI32: RegEnumKeyW -> ERROR_NO_MORE_ITEMS\n", .{});
    return 259;
}

/// Implementation status: Partially implemented
pub fn stub_RegQueryValueW(hKey: usize, lpSubKey: usize, lpData: usize, lpcbData: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("ADVAPI32: RegQueryValueW\n", .{});
    var narrow_buf: [768]u8 = undefined;
    const narrow = narrowWideName(trace.c_span_w(lpSubKey), &narrow_buf) orelse return 2; // ERROR_FILE_NOT_FOUND
    const full_path = buildFullPath(hKey, narrow);
    var g_upper: [MAX_GUEST_REG_KEY_LEN]u8 = undefined;
    if (upperGuestKey(full_path, &g_upper)) |key_upper| {
        if (findGuestRegValue(key_upper, "")) |gv_copy| {
            return writeGuestRegValueW(0, lpData, lpcbData, &gv_copy);
        }
    }
    return 2; // ERROR_FILE_NOT_FOUND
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
    try std.testing.expectEqual(@as(u32, 0), stub_RegDeleteValueA(handle, @intFromPtr("Mode")));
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
