# `winmm.dll` API Coverage

- **Registration module:** `src/win32/winmm.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/winmm_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 66 (Full: 11, Partial: 12, Stub / No-op: 43, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `timeGetTime` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:30` (`stubs.timeGetTime`) |
| `waveOutSetVolume` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:40` (`stubs.waveOutSetVolume`) |
| `waveOutGetVolume` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:62` (`stubs.waveOutGetVolume`) |
| `PlaySoundA` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:788` (`stubs.PlaySoundA`) |
| `timeGetDevCaps` | stdcall | Stub | `src/win32/winmm/multimedia.zig:73` (`stubs.stub_timeGetDevCaps`) |
| `timeBeginPeriod` | stdcall | Stub | `src/win32/winmm/multimedia.zig:83` (`stubs.stub_timeBeginPeriod`) |
| `timeEndPeriod` | stdcall | Stub | `src/win32/winmm/multimedia.zig:88` (`stubs.stub_timeEndPeriod`) |
| `timeSetEvent` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:240` (`stubs.timeSetEvent`) |
| `timeKillEvent` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:345` (`stubs.timeKillEvent`) |
| `PlaySoundW` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:793` (`stubs.PlaySoundW`) |
| `auxGetDevCapsW` | stdcall | Stub | `src/win32/winmm.zig:20` (`absent`) |
| `mixerGetDevCapsW` | stdcall | Stub | `src/win32/winmm.zig:24` (`absent`) |
| `waveOutGetNumDevs` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:365` (`stubs.stub_waveOutGetNumDevs`) |
| `waveInGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerGetControlDetailsW` | stdcall | Stub | `src/win32/winmm.zig:36` (`absent`) |
| `mixerGetLineControlsW` | stdcall | Stub | `src/win32/winmm.zig:39` (`absent`) |
| `mixerSetControlDetails` | stdcall | Stub | `src/win32/winmm.zig:43` (`absent`) |
| `waveOutGetDevCapsW` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:752` (`stubs.waveOutGetDevCapsW`) |
| `midiOutGetDevCapsW` | stdcall | Stub | `src/win32/winmm.zig:23` (`absent`) |
| `midiOutGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerOpen` | stdcall | Stub | `src/win32/winmm.zig:25` (`absent`) |
| `mixerGetID` | stdcall | Stub | `src/win32/winmm.zig:37` (`absent`) |
| `auxGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `waveOutMessage` | stdcall | Stub | `src/win32/winmm.zig:45` (`absent`) |
| `waveInMessage` | stdcall | Stub | `src/win32/winmm.zig:44` (`absent`) |
| `mixerClose` | stdcall | Stub | `src/win32/winmm.zig:27` (`absent`) |
| `mixerGetLineInfoW` | stdcall | Stub | `src/win32/winmm.zig:41` (`absent`) |
| `mixerMessage` | stdcall | Stub | `src/win32/winmm.zig:42` (`absent`) |
| `waveOutOpen` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:550` (`stubs.waveOutOpen`) |
| `waveOutClose` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:583` (`stubs.waveOutClose`) |
| `waveOutReset` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:606` (`stubs.waveOutReset`) |
| `waveOutWrite` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:672` (`stubs.waveOutWrite`) |
| `waveOutPrepareHeader` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:693` (`stubs.waveOutPrepareHeader`) |
| `waveOutUnprepareHeader` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:698` (`stubs.waveOutUnprepareHeader`) |
| `waveOutGetDevCapsA` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:747` (`stubs.waveOutGetDevCapsA`) |
| `waveOutGetID` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:716` (`stubs.waveOutGetID`) |
| `midiOutOpen` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:921` (`stubs.midiOutOpen`) |
| `midiOutClose` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `midiOutReset` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `midiOutShortMsg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `midiOutLongMsg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `midiOutPrepareHeader` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `midiOutUnprepareHeader` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `auxGetDevCapsA` | stdcall | Stub | `src/win32/winmm.zig:19` (`absent`) |
| `auxGetVolume` | stdcall | Stub | `src/win32/winmm.zig:21` (`absent`) |
| `auxSetVolume` | stdcall | Stub | `src/win32/winmm.zig:22` (`absent`) |
| `mixerGetControlDetailsA` | stdcall | Stub | `src/win32/winmm.zig:35` (`absent`) |
| `mixerGetLineInfoA` | stdcall | Stub | `src/win32/winmm.zig:40` (`absent`) |
| `mixerGetLineControlsA` | stdcall | Stub | `src/win32/winmm.zig:38` (`absent`) |
| `mciSendCommandA` | stdcall | Stub | `src/win32/winmm.zig:46` (`absent`) |
| `waveInOpen` | stdcall | Stub | `src/win32/winmm.zig:26` (`absent`) |
| `waveInClose` | stdcall | Stub | `src/win32/winmm.zig:29` (`absent`) |
| `waveInReset` | stdcall | Stub | `src/win32/winmm.zig:31` (`absent`) |
| `waveInStart` | stdcall | Stub | `src/win32/winmm.zig:32` (`absent`) |
| `waveInAddBuffer` | stdcall | Stub | `src/win32/winmm.zig:28` (`absent`) |
| `waveInPrepareHeader` | stdcall | Stub | `src/win32/winmm.zig:30` (`absent`) |
| `waveInUnprepareHeader` | stdcall | Stub | `src/win32/winmm.zig:33` (`absent`) |
| `joyGetPosEx` | stdcall | Stub | `src/win32/winmm.zig:47` (`absent`) |
| `joyGetDevCapsA` | stdcall | Stub | `src/win32/winmm.zig:34` (`absent`) |
| `sndPlaySoundA` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:799` (`stubs.sndPlaySoundA`) |
| `sndPlaySoundW` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:804` (`stubs.sndPlaySoundW`) |
| `waveOutPause` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:621` (`stubs.waveOutPause`) |
| `waveOutRestart` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:631` (`stubs.waveOutRestart`) |
| `waveOutBreakLoop` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:641` (`stubs.waveOutBreakLoop`) |
| `waveOutGetPosition` | stdcall | Fully implemented | `src/win32/winmm/multimedia.zig:650` (`stubs.waveOutGetPosition`) |
