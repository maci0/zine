//! Windows Multimedia (WINMM.dll) implementation.
const std = @import("std");
const env = @import("../loader/env.zig");
const shared = @import("shared.zig");
const trace = @import("../trace.zig");
const renderer = @import("../gui/renderer.zig");
const dsound_stubs = @import("dsound.zig");
const stubs = @import("winmm/multimedia.zig");

const MMSYSERR_BADDEVICEID = 2;
const MMSYSERR_INVALHANDLE = 5;
const MMSYSERR_NODRIVER = 6;
const MMSYSERR_NOTSUPPORTED = 8;
const JOYERR_UNPLUGGED = 167;

/// Functions of devices there are none of, with their argument count and result.
const absent = .{
    .{ "auxGetDevCapsA", 3, MMSYSERR_BADDEVICEID },
    .{ "auxGetDevCapsW", 3, MMSYSERR_BADDEVICEID },
    .{ "auxGetVolume", 2, MMSYSERR_BADDEVICEID },
    .{ "auxSetVolume", 2, MMSYSERR_BADDEVICEID },
    .{ "midiOutGetDevCapsW", 3, MMSYSERR_BADDEVICEID },
    .{ "mixerGetDevCapsW", 3, MMSYSERR_BADDEVICEID },
    .{ "mixerOpen", 5, MMSYSERR_BADDEVICEID },
    .{ "waveInOpen", 6, MMSYSERR_BADDEVICEID },
    .{ "mixerClose", 1, MMSYSERR_INVALHANDLE },
    .{ "waveInAddBuffer", 3, MMSYSERR_INVALHANDLE },
    .{ "waveInClose", 1, MMSYSERR_INVALHANDLE },
    .{ "waveInPrepareHeader", 3, MMSYSERR_INVALHANDLE },
    .{ "waveInReset", 1, MMSYSERR_INVALHANDLE },
    .{ "waveInStart", 1, MMSYSERR_INVALHANDLE },
    .{ "waveInUnprepareHeader", 3, MMSYSERR_INVALHANDLE },
    .{ "joyGetDevCapsA", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetControlDetailsA", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetControlDetailsW", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetID", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetLineControlsA", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetLineControlsW", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetLineInfoA", 3, MMSYSERR_NODRIVER },
    .{ "mixerGetLineInfoW", 3, MMSYSERR_NODRIVER },
    .{ "mixerMessage", 4, MMSYSERR_NODRIVER },
    .{ "mixerSetControlDetails", 3, MMSYSERR_NODRIVER },
    .{ "waveInMessage", 4, MMSYSERR_NOTSUPPORTED },
    .{ "waveOutMessage", 4, MMSYSERR_NOTSUPPORTED },
    .{ "joyGetPosEx", 2, JOYERR_UNPLUGGED },
};

/// Wires UI volume-slider callback without materializing WINMM exports.
pub fn initHooks() void {
    renderer.on_volume_change = &handleVolumeFromUI;
}

/// Registers WINMM.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    initHooks();
    const m = "WINMM.dll";
    try environment.addBuiltinExportComptime(m, "timeGetTime", stubs.timeGetTime);
    try environment.addBuiltinExportComptime(m, "waveOutSetVolume", stubs.waveOutSetVolume);
    try environment.addBuiltinExportComptime(m, "waveOutGetVolume", stubs.waveOutGetVolume);
    try environment.addBuiltinExportComptime(m, "PlaySoundA", stubs.PlaySoundA);
    try environment.addBuiltinExportComptime(m, "timeGetDevCaps", stubs.stub_timeGetDevCaps);
    try environment.addBuiltinExportComptime(m, "timeBeginPeriod", stubs.stub_timeBeginPeriod);
    try environment.addBuiltinExportComptime(m, "timeEndPeriod", stubs.stub_timeEndPeriod);
    try environment.addBuiltinExportComptime(m, "timeSetEvent", stubs.timeSetEvent);
    try environment.addBuiltinExportComptime(m, "timeKillEvent", stubs.timeKillEvent);

    const kernel32 = @import("kernel32.zig");
    try environment.addBuiltinExportComptime(m, "PlaySoundW", stubs.PlaySoundW);
    try environment.addBuiltinExportComptime(m, "sndPlaySoundA", stubs.sndPlaySoundA);
    try environment.addBuiltinExportComptime(m, "sndPlaySoundW", stubs.sndPlaySoundW);
    try environment.addBuiltinExportComptime(m, "waveOutGetNumDevs", stubs.stub_waveOutGetNumDevs);
    try environment.addBuiltinExportComptime(m, "waveInGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "mixerGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "waveOutGetDevCapsW", stubs.waveOutGetDevCapsW);
    try environment.addBuiltinExportComptime(m, "midiOutGetNumDevs", kernel32.stub_args0);
    try environment.addBuiltinExportComptime(m, "auxGetNumDevs", kernel32.stub_args0);

    // --- MSS32.DLL required WINMM imports ---
    // waveOut functions
    try environment.addBuiltinExportComptime(m, "waveOutOpen", stubs.waveOutOpen);
    try environment.addBuiltinExportComptime(m, "waveOutClose", stubs.waveOutClose);
    try environment.addBuiltinExportComptime(m, "waveOutReset", stubs.waveOutReset);
    try environment.addBuiltinExportComptime(m, "waveOutPause", stubs.waveOutPause);
    try environment.addBuiltinExportComptime(m, "waveOutRestart", stubs.waveOutRestart);
    try environment.addBuiltinExportComptime(m, "waveOutBreakLoop", stubs.waveOutBreakLoop);
    try environment.addBuiltinExportComptime(m, "waveOutGetPosition", stubs.waveOutGetPosition);
    try environment.addBuiltinExportComptime(m, "waveOutWrite", stubs.waveOutWrite);
    try environment.addBuiltinExportComptime(m, "waveOutPrepareHeader", stubs.waveOutPrepareHeader);
    try environment.addBuiltinExportComptime(m, "waveOutUnprepareHeader", stubs.waveOutUnprepareHeader);
    try environment.addBuiltinExportComptime(m, "waveOutGetDevCapsA", stubs.waveOutGetDevCapsA);
    try environment.addBuiltinExportComptime(m, "waveOutGetID", stubs.waveOutGetID);

    // midiOut functions
    try environment.addBuiltinExportComptime(m, "midiOutOpen", stubs.midiOutOpen);
    try environment.addBuiltinExportComptime(m, "midiOutClose", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "midiOutReset", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "midiOutShortMsg", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "midiOutLongMsg", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutPrepareHeader", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutUnprepareHeader", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "midiOutSetVolume", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "mciSendCommandA", stubs.mciSendCommandA);
    try environment.addBuiltinExportComptime(m, "mciGetErrorStringA", kernel32.stub_args3);

    // There is no mixer, auxiliary, recording, MCI or joystick device.
    inline for (absent) |e| try environment.addBuiltinExportComptime(m, e[0], shared.answering(e[1], e[2], .{ .message = "WINMM: " ++ e[0] }));
}

/// Sanitise a linear gain before it reaches the dB conversion and the
/// waveOut scaling: NaN compares false against every bound, so
/// `clamp(NaN, 0, 1)` returns the upper bound (full volume) and
/// `@log10(NaN)` would trap `@intFromFloat`. Silence is the safe value, for
/// +inf too.
fn sanitiseLinear(linear: f32) f32 {
    if (!std.math.isFinite(linear)) return 0.0;
    return std.math.clamp(linear, 0.0, 1.0);
}

fn handleVolumeFromUI(linear_in: f32) void {
    const linear = sanitiseLinear(linear_in);
    // UI slider changed: sync waveOut and DirectSound volume state.
    // Round to nearest: `@intFromFloat` truncates, so a 50% slider would report
    // 0x7FFF (32767) where half of full scale is 0x8000 (32768), and 99% 64879
    // rather than 64880. The web UI's own percent conversion in
    // `renderer.setVolume` rounds for the same reason.
    const vol16: u32 = @intFromFloat(@round(@as(f64, linear) * 65535.0));
    stubs.setWaveoutVolume(vol16 | (vol16 << 16));

    dsound_stubs.setDsoundVolumeLinear(linear);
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

test "functions of absent devices do not succeed" {
    const testing = std.testing;
    var environment = env.Environment.init(testing.allocator);
    defer environment.deinit();
    try register(&environment);
    inline for (absent) |e| try testing.expect(e[2] != 0);
    // A guest polls the joystick until JOYERR_NOERROR, 0.
    try testing.expectEqual(@as(usize, 167), shared.answering(2, JOYERR_UNPLUGGED, .{ .message = "" })(0, 0));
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
