//! WINMM.dll export definitions

const mm = @import("win32").winmm.multimedia;

comptime {
    _ = @import("dll_common.zig");

    @export(&mm.timeGetTime, .{ .name = "timeGetTime" });
    @export(&mm.waveOutSetVolume, .{ .name = "waveOutSetVolume" });
    @export(&mm.waveOutGetVolume, .{ .name = "waveOutGetVolume" });
    @export(&mm.PlaySoundA, .{ .name = "PlaySoundA" });
    @export(&mm.PlaySoundW, .{ .name = "PlaySoundW" });
    @export(&mm.sndPlaySoundA, .{ .name = "sndPlaySoundA" });
    @export(&mm.sndPlaySoundW, .{ .name = "sndPlaySoundW" });
    @export(&mm.stub_timeGetDevCaps, .{ .name = "timeGetDevCaps" });
    @export(&mm.stub_timeBeginPeriod, .{ .name = "timeBeginPeriod" });
    @export(&mm.stub_timeEndPeriod, .{ .name = "timeEndPeriod" });
    @export(&mm.timeSetEvent, .{ .name = "timeSetEvent" });
    @export(&mm.timeKillEvent, .{ .name = "timeKillEvent" });
    @export(&mm.stub_waveOutGetNumDevs, .{ .name = "waveOutGetNumDevs" });
    @export(&mm.waveOutOpen, .{ .name = "waveOutOpen" });
    @export(&mm.waveOutClose, .{ .name = "waveOutClose" });
    @export(&mm.waveOutReset, .{ .name = "waveOutReset" });
    @export(&mm.waveOutPause, .{ .name = "waveOutPause" });
    @export(&mm.waveOutRestart, .{ .name = "waveOutRestart" });
    @export(&mm.waveOutBreakLoop, .{ .name = "waveOutBreakLoop" });
    @export(&mm.waveOutGetPosition, .{ .name = "waveOutGetPosition" });
    @export(&mm.waveOutWrite, .{ .name = "waveOutWrite" });
    @export(&mm.waveOutPrepareHeader, .{ .name = "waveOutPrepareHeader" });
    @export(&mm.waveOutUnprepareHeader, .{ .name = "waveOutUnprepareHeader" });
    @export(&mm.waveOutGetDevCapsA, .{ .name = "waveOutGetDevCapsA" });
    @export(&mm.waveOutGetDevCapsW, .{ .name = "waveOutGetDevCapsW" });
    @export(&mm.waveOutGetID, .{ .name = "waveOutGetID" });
    @export(&mm.midiOutOpen, .{ .name = "midiOutOpen" });
}
