# `winmm.dll` API Coverage

- **Registration module:** `src/win32/winmm.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/winmm_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 60 (Full: 0, Partial: 10, Stub / No-op: 50, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `timeGetTime` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:30` (`stubs.timeGetTime`) |
| `waveOutSetVolume` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:40` (`stubs.waveOutSetVolume`) |
| `waveOutGetVolume` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:67` (`stubs.waveOutGetVolume`) |
| `PlaySoundA` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:77` (`stubs.stub_PlaySoundA`) |
| `timeGetDevCaps` | stdcall | Stub | `src/win32/winmm/multimedia.zig:84` (`stubs.stub_timeGetDevCaps`) |
| `timeBeginPeriod` | stdcall | Stub | `src/win32/winmm/multimedia.zig:94` (`stubs.stub_timeBeginPeriod`) |
| `timeEndPeriod` | stdcall | Stub | `src/win32/winmm/multimedia.zig:99` (`stubs.stub_timeEndPeriod`) |
| `timeSetEvent` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:297` (`stubs.timeSetEvent`) |
| `timeKillEvent` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:358` (`stubs.timeKillEvent`) |
| `PlaySoundW` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:77` (`stubs.stub_PlaySoundA`) |
| `auxGetDevCapsW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mixerGetDevCapsW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `waveOutGetNumDevs` | stdcall | No-op fallback | `src/win32/winmm/multimedia.zig:378` (`stubs.stub_waveOutGetNumDevs`) |
| `waveInGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerGetControlDetailsW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mixerGetLineControlsW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mixerSetControlDetails` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `waveOutGetDevCapsW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `midiOutGetDevCapsW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `midiOutGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `mixerOpen` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `mixerGetID` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `auxGetNumDevs` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `waveOutMessage` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `waveInMessage` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `mixerClose` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `mixerGetLineInfoW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mixerMessage` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `waveOutOpen` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:393` (`stubs.waveOutOpen`) |
| `waveOutClose` | stdcall | Stub | `src/win32/winmm/multimedia.zig:413` (`stubs.stub_waveOutClose_`) |
| `waveOutReset` | stdcall | Stub | `src/win32/winmm/multimedia.zig:419` (`stubs.stub_waveOutReset`) |
| `waveOutWrite` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:425` (`stubs.waveOutWrite`) |
| `waveOutPrepareHeader` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:451` (`stubs.waveOutPrepareHeader`) |
| `waveOutUnprepareHeader` | stdcall | Stub | `src/win32/winmm/multimedia.zig:461` (`stubs.stub_waveOutUnprepareHeader`) |
| `waveOutGetDevCapsA` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:471` (`stubs.waveOutGetDevCapsA`) |
| `waveOutGetID` | stdcall | Stub | `src/win32/winmm/multimedia.zig:493` (`stubs.stub_waveOutGetID`) |
| `midiOutOpen` | stdcall | Partially implemented | `src/win32/winmm/multimedia.zig:502` (`stubs.midiOutOpen`) |
| `midiOutClose` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `midiOutReset` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `midiOutShortMsg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `midiOutLongMsg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `midiOutPrepareHeader` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `midiOutUnprepareHeader` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `auxGetDevCapsA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `auxGetVolume` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `auxSetVolume` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `mixerGetControlDetailsA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mixerGetLineInfoA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mixerGetLineControlsA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `mciSendCommandA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `waveInOpen` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
| `waveInClose` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `waveInReset` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `waveInStart` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `waveInAddBuffer` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `waveInPrepareHeader` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `waveInUnprepareHeader` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `joyGetPosEx` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `joyGetDevCapsA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
