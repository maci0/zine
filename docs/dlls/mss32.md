# `mss32.dll` API Coverage

- **Registration module:** `src/win32/mss32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/mss32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 51 (Full: 0, Partial: 0, Stub / No-op: 51, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `_AIL_startup@0` | stdcall | No-op fallback | `src/win32/mss32/miles.zig:5` (`stubs.stub_startup`) |
| `_AIL_shutdown@0` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(0)`) |
| `_AIL_last_error@0` | stdcall | No-op fallback | `src/win32/mss32/miles.zig:11` (`stubs.stub_last_error`) |
| `_AIL_get_timer_highest_delay@0` | stdcall | No-op fallback | `src/win32/mss32/miles.zig:18` (`stubs.stub_get_timer_highest_delay`) |
| `_AIL_set_preference@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_get_preference@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_waveOutOpen@16` | stdcall | Stub | `src/win32/mss32/miles.zig:25` (`stubs.waveOutOpen`) |
| `_AIL_waveOutClose@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_set_digital_master_volume@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_allocate_sample_handle@4` | stdcall | Stub | `src/win32/mss32/miles.zig:32` (`stubs.stub_allocate_sample`) |
| `_AIL_release_sample_handle@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_init_sample@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_set_named_sample_file@20` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(5)`) |
| `_AIL_set_sample_file@12` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(3)`) |
| `_AIL_set_sample_type@12` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(3)`) |
| `_AIL_set_sample_loop_count@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_start_sample@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_stop_sample@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_resume_sample@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_end_sample@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_set_sample_playback_rate@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_sample_playback_rate@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_set_sample_volume@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_sample_volume@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_set_sample_pan@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_sample_pan@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_active_sample_count@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_sample_loop_count@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_sample_ms_position@12` | stdcall | Stub | `src/win32/mss32/miles.zig:52` (`stubs.ms_position`) |
| `_AIL_sample_position@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_set_sample_ms_position@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_register_EOS_callback@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_sample_status@4` | stdcall | No-op fallback | `src/win32/mss32/miles.zig:37` (`stubs.stub_sample_status`) |
| `_AIL_digital_handle_release@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_digital_handle_reacquire@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_open_stream@12` | stdcall | Stub | `src/win32/mss32/miles.zig:42` (`stubs.stub_open_stream`) |
| `_AIL_close_stream@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_start_stream@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_pause_stream@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_set_stream_playback_rate@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_set_stream_volume@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_set_stream_pan@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_set_stream_loop_count@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_set_stream_ms_position@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
| `_AIL_stream_status@4` | stdcall | No-op fallback | `src/win32/mss32/miles.zig:37` (`stubs.stub_sample_status`) |
| `_AIL_stream_playback_rate@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_stream_volume@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_stream_pan@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_stream_loop_count@4` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(1)`) |
| `_AIL_stream_ms_position@12` | stdcall | Stub | `src/win32/mss32/miles.zig:52` (`stubs.ms_position`) |
| `_AIL_register_stream_callback@8` | stdcall | Stub | `src/win32/shared.zig` (`stub_args(2)`) |
