# `winmm.dll` API Coverage

- **Registration module:** `src/win32/winmm.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/winmm_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 60 (Full: 0, Partial: 10, Stub / No-op: 50, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `timeGetTime` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:28` (`stubs.timeGetTime`) |
| `waveOutSetVolume` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:38` (`stubs.waveOutSetVolume`) |
| `waveOutGetVolume` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:60` (`stubs.waveOutGetVolume`) |
| `PlaySoundA` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:70` (`stubs.stub_PlaySoundA`) |
| `timeGetDevCaps` | stdcall | Stub | `src/win32/winmm/multimedia.zig:77` (`stubs.stub_timeGetDevCaps`) |
| `timeBeginPeriod` | stdcall | Stub | `src/win32/winmm/multimedia.zig:87` (`stubs.stub_timeBeginPeriod`) |
| `timeEndPeriod` | stdcall | Stub | `src/win32/winmm/multimedia.zig:92` (`stubs.stub_timeEndPeriod`) |
| `timeSetEvent` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:225` (`stubs.timeSetEvent`) |
| `timeKillEvent` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:285` (`stubs.timeKillEvent`) |
| `PlaySoundW` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:70` (`stubs.stub_PlaySoundA`) |
| `auxGetDevCapsW` | stdcall | Stub | `src/win32/winmm.zig:20` (`absent`) |
| `mixerGetDevCapsW` | stdcall | Stub | `src/win32/winmm.zig:24` (`absent`) |
| `waveOutGetNumDevs` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:306` (`stubs.stub_waveOutGetNumDevs`) |
| `waveInGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerGetControlDetailsW` | stdcall | Stub | `src/win32/winmm.zig:36` (`absent`) |
| `mixerGetLineControlsW` | stdcall | Stub | `src/win32/winmm.zig:39` (`absent`) |
| `mixerSetControlDetails` | stdcall | Stub | `src/win32/winmm.zig:43` (`absent`) |
| `waveOutGetDevCapsW` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:417` (`stubs.waveOutGetDevCapsW`) |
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
| `waveOutOpen` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:318` (`stubs.waveOutOpen`) |
| `waveOutClose` | stdcall | Stub | `src/win32/winmm/multimedia.zig:341` (`stubs.stub_waveOutClose_`) |
| `waveOutReset` | stdcall | Stub | `src/win32/winmm/multimedia.zig:347` (`stubs.stub_waveOutReset`) |
| `waveOutWrite` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:353` (`stubs.waveOutWrite`) |
| `waveOutPrepareHeader` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:371` (`stubs.waveOutPrepareHeader`) |
| `waveOutUnprepareHeader` | stdcall | Stub | `src/win32/winmm/multimedia.zig:381` (`stubs.stub_waveOutUnprepareHeader`) |
| `waveOutGetDevCapsA` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:412` (`stubs.waveOutGetDevCapsA`) |
| `waveOutGetID` | stdcall | Stub | `src/win32/winmm/multimedia.zig:422` (`stubs.stub_waveOutGetID`) |
| `midiOutOpen` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:431` (`stubs.midiOutOpen`) |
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
