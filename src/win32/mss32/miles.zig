const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");

/// Implementation status: No-op fallback
pub fn stub_startup() callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("MSS32: AIL_startup\n", .{});
    return 1; // Success
}

/// Implementation status: No-op fallback
pub fn stub_last_error() callconv(w32cc.WINAPI) [*:0]const u8 {
    return @ptrCast(&no_error_str);
}

var no_error_str: [1]u8 = .{0};

/// Implementation status: No-op fallback
pub fn stub_get_timer_highest_delay() callconv(w32cc.WINAPI) u32 {
    return 1000;
}

/// S32 AIL_waveOutOpen(HDIGDRIVER *drvr, LPHWAVEOUT *lphWaveOut, S32 wDeviceID, LPWAVEFORMAT lpFormat)
/// Fails, as nothing plays samples.
/// Implementation status: Stub
pub fn waveOutOpen(driver: usize, _: usize, _: u32, _: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("MSS32: AIL_waveOutOpen\n", .{});
    if (driver != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(driver))).* = 0;
    return 6; // MMSYSERR_NODRIVER
}

/// Implementation status: Stub
pub fn stub_allocate_sample(_: usize) callconv(w32cc.WINAPI) usize {
    return 0xBEEF0031; // Fake sample handle
}

/// Implementation status: No-op fallback
pub fn stub_sample_status(_: usize) callconv(w32cc.WINAPI) u32 {
    return 2; // SMP_DONE / SMP_STOPPED
}

/// Implementation status: Stub
pub fn stub_open_stream(_: usize, filename: usize, _: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing and filename != 0) {
        const name = trace.c_span(filename);
        trace.print("MSS32: AIL_open_stream('{s}')\n", .{name});
    }
    return 0xBEEF0032; // Fake stream handle
}

/// void AIL_sample_ms_position(HSAMPLE S, S32 *total_milliseconds, S32 *current_milliseconds)
/// Implementation status: Stub
pub fn ms_position(_: usize, total: usize, current: usize) callconv(w32cc.WINAPI) usize {
    for ([_]usize{ total, current }) |out| {
        if (out != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(out))).* = 0;
    }
    return 0;
}
