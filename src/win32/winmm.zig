//! Windows Multimedia (WINMM.dll) implementation.
const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const renderer = @import("../gui/renderer.zig");
const dsound_stubs = @import("dsound.zig");
const stubs = @import("winmm/multimedia.zig");

/// Registers WINMM.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "WINMM.dll";
    try environment.addBuiltinExportComptime(m, "timeGetTime", stubs.timeGetTime);
    try environment.addBuiltinExportComptime(m, "waveOutSetVolume", stubs.waveOutSetVolume);
    try environment.addBuiltinExportComptime(m, "waveOutGetVolume", stubs.waveOutGetVolume);
    try environment.addBuiltinExportComptime(m, "PlaySoundA", stubs.stub_PlaySoundA);
    try environment.addBuiltinExportComptime(m, "timeGetDevCaps", stubs.stub_timeGetDevCaps);
    try environment.addBuiltinExportComptime(m, "timeBeginPeriod", stubs.stub_timeBeginPeriod);
    try environment.addBuiltinExportComptime(m, "timeEndPeriod", stubs.stub_timeEndPeriod);
    try environment.addBuiltinExportComptime(m, "timeSetEvent", stubs.timeSetEvent);
    try environment.addBuiltinExportComptime(m, "timeKillEvent", stubs.timeKillEvent);

    // --- Remaining WINMM stubs for 100% win2k coverage ---
    const kernel32 = @import("kernel32.zig");
    try environment.addBuiltinExportComptime(m, "PlaySoundW", stubs.stub_PlaySoundA);
    try environment.addBuiltinExportComptime(m, "auxGetDevCapsW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "mixerGetDevCapsW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "waveOutGetNumDevs", stubs.stub_waveOutGetNumDevs);
    try environment.addBuiltinExportComptime(m, "waveInGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "mixerGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "mixerGetControlDetailsW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "mixerGetLineControlsW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "mixerSetControlDetails", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "waveOutGetDevCapsW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutGetDevCapsW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "mixerOpen", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "mixerGetID", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "auxGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "waveOutMessage", kernel32.stub_args4);
    try environment.addBuiltinExportComptime(m, "waveInMessage", kernel32.stub_args4);
    try environment.addBuiltinExportComptime(m, "mixerClose", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "mixerGetLineInfoW", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "mixerMessage", kernel32.stub_args4);

    // --- MSS32.DLL required WINMM imports ---
    // waveOut functions
    try environment.addBuiltinExportComptime(m, "waveOutOpen", stubs.waveOutOpen);
    try environment.addBuiltinExportComptime(m, "waveOutClose", stubs.stub_waveOutClose_);
    try environment.addBuiltinExportComptime(m, "waveOutReset", stubs.stub_waveOutReset);
    try environment.addBuiltinExportComptime(m, "waveOutWrite", stubs.waveOutWrite);
    try environment.addBuiltinExportComptime(m, "waveOutPrepareHeader", stubs.waveOutPrepareHeader);
    try environment.addBuiltinExportComptime(m, "waveOutUnprepareHeader", stubs.stub_waveOutUnprepareHeader);
    try environment.addBuiltinExportComptime(m, "waveOutGetDevCapsA", stubs.waveOutGetDevCapsA);
    try environment.addBuiltinExportComptime(m, "waveOutGetID", stubs.stub_waveOutGetID);

    // midiOut functions
    try environment.addBuiltinExportComptime(m, "midiOutOpen", stubs.midiOutOpen);
    try environment.addBuiltinExportComptime(m, "midiOutClose", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "midiOutReset", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "midiOutShortMsg", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "midiOutLongMsg", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutPrepareHeader", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutUnprepareHeader", kernel32.stub_args3);

    // aux functions (A variants)
    try environment.addBuiltinExportComptime(m, "auxGetDevCapsA", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "auxGetVolume", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "auxSetVolume", kernel32.stub_args2);

    // mixer functions (A variants)
    try environment.addBuiltinExportComptime(m, "mixerGetControlDetailsA", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "mixerGetLineInfoA", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "mixerGetLineControlsA", kernel32.stub_args3);

    // mci
    try environment.addBuiltinExportComptime(m, "mciSendCommandA", kernel32.stub_args4);

    // waveIn functions
    try environment.addBuiltinExportComptime(m, "waveInOpen", kernel32.stub_args6);
    try environment.addBuiltinExportComptime(m, "waveInClose", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "waveInReset", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "waveInStart", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "waveInAddBuffer", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "waveInPrepareHeader", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "waveInUnprepareHeader", kernel32.stub_args3);

    // --- hgb.exe WINMM stubs (joystick) ---
    try environment.addBuiltinExportComptime(m, "joyGetPosEx", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "joyGetDevCapsA", kernel32.stub_args3);

    renderer.on_volume_change = &handleVolumeFromUI;
}

/// Sanitise a linear gain before it reaches the dB conversion and the
/// waveOut scaling: NaN compares false against every bound, so
/// `clamp(NaN, 0, 1)` returns the upper bound (full volume) and
/// `@log10(NaN)` would trap `@intFromFloat`. Silence is the safe value;
/// +inf likewise clamps to the 0..1 range below only via this guard.
fn sanitiseLinear(linear: f32) f32 {
    if (!std.math.isFinite(linear)) return 0.0;
    return std.math.clamp(linear, 0.0, 1.0);
}

fn handleVolumeFromUI(linear_in: f32) void {
    const linear = sanitiseLinear(linear_in);
    // UI slider changed — sync waveOut and DirectSound volume state.
    // Round to nearest: `@intFromFloat` truncates, so a 50% slider reported
    // 0x7FFF (32767) where half of full scale is 0x8000 (32768), and 99%
    // reported 64879 rather than 64880. The web UI's own percent conversion
    // in `renderer.setVolume` already rounds for the same reason.
    const vol16: u32 = @intFromFloat(@round(@as(f64, linear) * 65535.0));
    stubs.setWaveoutVolume(vol16 | (vol16 << 16));

    if (linear <= 0.0001) {
        dsound_stubs.setDsoundVolume(-10000);
    } else {
        const db100: i32 = @intFromFloat(@round(@log10(@as(f64, linear)) * 2000.0));
        dsound_stubs.setDsoundVolume(std.math.clamp(db100, -10000, 0));
    }
    if (trace.enable_tracing) trace.print("WINMM: UI volume -> linear={d:.3}, waveOut=0x{x:0>8}, dsound={d}\n", .{ linear, stubs.waveoutVolume(), dsound_stubs.dsoundVolume() });
}

test "volume: non-finite linear gain is silence, not full volume" {
    const testing = std.testing;
    try testing.expectEqual(@as(f32, 0.0), sanitiseLinear(std.math.nan(f32)));
    try testing.expectEqual(@as(f32, 0.0), sanitiseLinear(std.math.inf(f32)));
    try testing.expectEqual(@as(f32, 0.0), sanitiseLinear(-std.math.inf(f32)));
    try testing.expectEqual(@as(f32, 0.5), sanitiseLinear(0.5));
    try testing.expectEqual(@as(f32, 1.0), sanitiseLinear(2.0));
    try testing.expectEqual(@as(f32, 0.0), sanitiseLinear(-1.0));
    handleVolumeFromUI(std.math.nan(f32));
    try testing.expectEqual(@as(u32, 0), stubs.waveoutVolume());
    try testing.expectEqual(@as(i32, -10000), dsound_stubs.dsoundVolume());
    handleVolumeFromUI(1.0);
    try testing.expectEqual(@as(u32, 0xFFFF_FFFF), stubs.waveoutVolume());
    try testing.expectEqual(@as(i32, 0), dsound_stubs.dsoundVolume());
}

test "volume: waveOut level rounds to nearest instead of truncating" {
    const testing = std.testing;
    handleVolumeFromUI(0.5);
    try testing.expectEqual(@as(u32, 0x8000_8000), stubs.waveoutVolume());
    handleVolumeFromUI(0.99);
    try testing.expectEqual(@as(u32, 64880), stubs.waveoutVolume() & 0xFFFF);
    handleVolumeFromUI(0.0);
    try testing.expectEqual(@as(u32, 0), stubs.waveoutVolume());
}
