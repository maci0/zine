//! NtQuerySystemInformation: one processor, the memory GlobalMemoryStatus reports, and
//! two processes, the idle one and the guest's own with its real CPU time.
const std = @import("std");
const builtin = @import("builtin");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const runtime = @import("../../runtime.zig");
const process = @import("../kernel32/process.zig");
const text_utils = @import("../../text_utils.zig");
const testing = std.testing;

const STATUS_NOT_IMPLEMENTED = 0xC0000002;
const STATUS_INFO_LENGTH_MISMATCH = 0xC0000004;

const page_size = 4096;
const physical_pages = 1024 * 1024 * 1024 / page_size;
const available_pages = physical_pages / 2;
const cache_bytes = 128 * 1024 * 1024;

/// SYSTEM_PERFORMANCE_INFORMATION of Windows 2000, 312 bytes.
const Performance = extern struct {
    IdleProcessTime: u64 align(4),
    IoTransferCounts: [3]u64 align(4) = @splat(0),
    IoOperationCounts: [3]u32 = @splat(0),
    AvailablePages: u32 = available_pages,
    CommittedPages: u32 = physical_pages - available_pages,
    CommitLimit: u32 = physical_pages,
    PeakCommitment: u32 = physical_pages - available_pages,
    PageFaults: [13]u32 = @splat(0),
    PagedPoolPages: u32 = 24 * 1024 * 1024 / page_size,
    NonPagedPoolPages: u32 = 8 * 1024 * 1024 / page_size,
    Pools: [8]u32 = @splat(0),
    ResidentPages: [4]u32 = @splat(0),
    ResidentPagedPoolPage: u32 = 16 * 1024 * 1024 / page_size,
    Counters: [35]u32 = @splat(0),
};

/// SYSTEM_PROCESS_INFORMATION of Windows 2000 without its threads, 184 bytes.
const Process = extern struct {
    NextEntryOffset: u32 = 0,
    NumberOfThreads: u32,
    Spare: [3]u64 align(4) = @splat(0),
    CreateTime: u64 align(4) = 0,
    UserTime: u64 align(4) = 0,
    KernelTime: u64 align(4) = 0,
    ImageName: w32.UNICODE_STRING = .{},
    BasePriority: u32,
    UniqueProcessId: u32,
    InheritedFromUniqueProcessId: u32 = 0,
    HandleCount: u32 = 0,
    SessionId: u32 = 0,
    PageDirectoryBase: u32 = 0,
    PeakVirtualSize: u32 = 0,
    VirtualSize: u32 = 0,
    PageFaultCount: u32 = 0,
    PeakWorkingSetSize: u32 = 0,
    WorkingSetSize: u32 = 0,
    QuotaPools: [4]u32 = @splat(0),
    PagefileUsage: u32 = 0,
    PeakPagefileUsage: u32 = 0,
    PrivatePageCount: u32 = 0,
    IoCounters: [6]u64 align(4) = @splat(0),
};
/// SYSTEM_THREAD_INFORMATION.
const thread_size = 64;

comptime {
    std.debug.assert(@sizeOf(Performance) == 312);
    std.debug.assert(@sizeOf(Process) == 184);
}

/// In 100 ns, as all times here.
const Times = struct { up: u64, busy: u64, idle: u64 };

/// Idle time only grows, though threads can be busier than one processor.
var most_idle: u64 = 0;
var idle_mutex: runtime.Mutex = .{};

fn times() Times {
    const up: u64 = @intCast(@max(@divFloor(runtime.monoNanoTimestamp(), 100), 0));
    const busy: u64 = @intCast(@max(@divFloor(runtime.processCpuNanoseconds(), 100), 0));
    idle_mutex.lock();
    defer idle_mutex.unlock();
    most_idle = @max(most_idle, up -| busy);
    return .{ .up = up, .busy = busy, .idle = most_idle };
}

/// The most memory the process had in use.
fn workingSet() u32 {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return 0;
    var usage: std.posix.rusage = undefined;
    if (std.posix.errno(std.posix.system.getrusage(std.posix.rusage.SELF, &usage)) != .SUCCESS) return 0;
    const peak = std.math.lossyCast(u32, usage.maxrss);
    return if (comptime builtin.os.tag == .linux) peak *| 1024 else peak;
}

fn fill(info: []u8, value: anytype) void {
    const bytes = std.mem.asBytes(&value);
    @memcpy(info[0..bytes.len], bytes);
}

fn baseName(buf: *[1024]u8) []const u8 {
    const path = process.moduleFileName(0, buf) orelse return "program.exe";
    const start = if (std.mem.findScalarLast(u8, path, '\\')) |at| at + 1 else 0;
    return path[start..];
}

/// Writes the process list into `info` when it is large enough and says what it needs.
/// `address` is the guest's one of `info`.
fn processes(info: []u8, address: usize) u32 {
    var path: [1024]u8 = undefined;
    var name: [256]u16 = undefined;
    const units = text_utils.utf8ToWide(baseName(&path), name[0 .. name.len - 1]);
    name[units] = 0;
    const name_bytes = std.mem.sliceAsBytes(name[0 .. units + 1]);
    const threads = process.liveThreads();
    const own = @sizeOf(Process) + thread_size;
    const name_at = own + @sizeOf(Process) + threads * thread_size;
    const needed: u32 = @intCast(name_at + std.mem.alignForward(usize, name_bytes.len, 8));
    if (info.len < needed) return needed;
    @memset(info[0..needed], 0);

    const now = times();
    fill(info, Process{ .NextEntryOffset = own, .NumberOfThreads = 1, .KernelTime = now.idle, .BasePriority = 0, .UniqueProcessId = 0, .WorkingSetSize = 16 * 1024, .PeakWorkingSetSize = 16 * 1024 });
    const used = workingSet();
    fill(info[own..], Process{
        .NumberOfThreads = threads,
        .UserTime = now.busy,
        .ImageName = .{ .Length = @intCast(name_bytes.len - 2), .MaximumLength = @intCast(name_bytes.len), .Buffer = @truncate(address + name_at) },
        .BasePriority = 8, // normal
        .UniqueProcessId = platform.guest_process_id,
        .HandleCount = 32,
        .WorkingSetSize = used,
        .PeakWorkingSetSize = used,
        .PagefileUsage = used,
        .PeakPagefileUsage = used,
        .PrivatePageCount = used,
    });
    @memcpy(info[name_at..][0..name_bytes.len], name_bytes);
    return needed;
}

/// Implementation status: Partially implemented
pub fn NtQuerySystemInformation(systemInformationClass: u32, systemInformation: usize, systemInformationLength: u32, returnLength: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: NtQuerySystemInformation(class={d}, info={x}, len={d}, ret_len={x})\n", .{ systemInformationClass, systemInformation, systemInformationLength, returnLength });
    if (systemInformation == 0 and systemInformationLength != 0) return 0xC0000005; // STATUS_ACCESS_VIOLATION
    const info: []u8 = if (systemInformation == 0) &.{} else @as([*]u8, @ptrFromInt(trace.addr(systemInformation)))[0..systemInformationLength];
    const size: u32 = switch (systemInformationClass) {
        0 => 44, // SystemBasicInformation
        2 => @sizeOf(Performance),
        3 => 32, // SystemTimeOfDayInformation
        5 => processes(info, systemInformation),
        8 => 48, // SystemProcessorPerformanceInformation, of one processor
        11 => 4, // SystemModuleInformation: a zero module count
        18 => 32, // SystemPageFileInformation
        21 => 36, // SystemFileCacheInformation
        else => return STATUS_NOT_IMPLEMENTED,
    };
    if (returnLength != 0) trace.writeGuestPtr(returnLength, size);
    if (info.len < size) return STATUS_INFO_LENGTH_MISMATCH;
    if (systemInformationClass == 5) return 0;
    @memset(info[0..size], 0);
    switch (systemInformationClass) {
        0 => fill(info, w32.SYSTEM_BASIC_INFORMATION{
            .PageSize = page_size,
            .NumberOfPhysicalPages = physical_pages,
            .AllocationGranularity = 65536,
            .MinimumUserModeAddress = 0x10000,
            .MaximumUserModeAddress = 0x7FFEFFFF,
            .ActiveProcessorsAffinityMask = 1,
            .NumberOfProcessors = 1,
        }),
        2 => fill(info, Performance{ .IdleProcessTime = times().idle }),
        // SYSTEM_TIMEOFDAY_INFORMATION: boot time (left out), then the time GetSystemTime has.
        3 => {
            const ticks: i128 = @divFloor(runtime.nanoTimestamp(), 100) + 11644473600 * 10_000_000;
            fill(info[8..], @as(u64, @intCast(@max(ticks, 0))));
        },
        8 => {
            const now = times();
            // The kernel's time has the idle time in it.
            fill(info, [3]u64{ now.idle, @max(now.up -| now.busy, now.idle), now.busy });
        },
        // The last two count pages.
        21 => fill(info, [7]u32{ cache_bytes, cache_bytes, 0, 0, 0, cache_bytes / page_size, cache_bytes / page_size }),
        else => {},
    }
    return 0;
}

test "the process list is the idle process and the guest" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var info: [4096]u8 align(8) = undefined;
        var needed: u32 = 0;
    };
    try testing.expectEqual(STATUS_INFO_LENGTH_MISMATCH, NtQuerySystemInformation(5, @intFromPtr(&S.info), 8, @intFromPtr(&S.needed)));
    try testing.expectEqual(0, NtQuerySystemInformation(5, @intFromPtr(&S.info), S.needed, 0));
    const idle: *align(1) const Process = @ptrCast(&S.info);
    try testing.expectEqual(0, idle.UniqueProcessId);
    const guest: *align(1) const Process = @ptrCast(S.info[idle.NextEntryOffset..]);
    try testing.expectEqual(platform.guest_process_id, guest.UniqueProcessId);
    try testing.expectEqual(0, guest.NextEntryOffset);
    try testing.expect(guest.ImageName.Length > 0);
    try testing.expectEqual(@intFromPtr(&S.info) + S.needed, std.mem.alignForward(usize, guest.ImageName.Buffer + guest.ImageName.MaximumLength, 8));
}

test "a processor's times add up and only grow" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var first: [6]u64 = undefined;
        var second: [6]u64 = undefined;
    };
    try testing.expectEqual(0, NtQuerySystemInformation(8, @intFromPtr(&S.first), 48, 0));
    try testing.expectEqual(0, NtQuerySystemInformation(8, @intFromPtr(&S.second), 48, 0));
    try testing.expect(S.first[1] >= S.first[0]);
    for (S.first[0..3], S.second[0..3]) |before, after| try testing.expect(after >= before);
}
