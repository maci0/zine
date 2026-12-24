# `msvcp60.dll` API Coverage

- **Registration module:** `src/win32/msvcp60.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/msvcp60_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 39 (Full: 0, Partial: 15, Stub / No-op: 22, Data: 2)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@ABV?$allocator@D@1@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(1)`) |
| `??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@ABV01@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(1)`) |
| `??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@PBDABV?$allocator@D@1@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(2)`) |
| `??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@PBDIABV?$allocator@D@1@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(3)`) |
| `??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@IDABV?$allocator@D@1@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(3)`) |
| `??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@ABV01@IIABV?$allocator@D@1@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(4)`) |
| `??1?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@XZ` | cdecl | No-op fallback | `src/win32/msvcp60.zig:106` (`stub_noop_thiscall`) |
| `??4?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAAV01@ABV01@@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(1)`) |
| `??4?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAAV01@PBD@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(1)`) |
| `??Y?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAAV01@PBD@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(1)`) |
| `??Y?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAAV01@D@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(1)`) |
| `??A?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAADI@Z` | cdecl | Partially implemented | `src/win32/msvcp60.zig:109` (`stub_npos`) |
| `??8std@@YA_NABV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@0@PBD@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(2)`) |
| `??9std@@YA_NABV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@0@PBD@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(2)`) |
| `??9std@@YA_NABV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@0@0@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(2)`) |
| `??Mstd@@YA_NABV?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@0@0@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(2)`) |
| `?find@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QBEIPBDI@Z` | cdecl | Partially implemented | `src/win32/msvcp60.zig:109` (`stub_npos`) |
| `?erase@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAAV12@II@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(2)`) |
| `?insert@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAEAAV12@IPBDI@Z` | cdecl | Stub | `src/win32/shared.zig` (`stub_common.stub_args(3)`) |
| `?npos@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@2IB` | cdecl | Partially implemented | `src/win32/msvcp60.zig:70` (`@intFromPtr(&npos_value)`) |
| `?_C@?1??_Nullstr@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@CAPBDXZ@4DB` | cdecl | Partially implemented | `src/win32/msvcp60.zig:73` (`@intFromPtr(&nullstr)`) |
| `??0_Lockit@std@@QAE@XZ` | cdecl | No-op fallback | `src/win32/msvcp60.zig:106` (`stub_noop_thiscall`) |
| `??1_Lockit@std@@QAE@XZ` | cdecl | No-op fallback | `src/win32/msvcp60.zig:106` (`stub_noop_thiscall`) |
| `??0ostrstream@std@@QAE@PADHH@Z` | thiscall | Partially implemented | `src/win32/msvcp60/strstream.zig:204` (`ss.construct`) |
| `??1ostrstream@std@@UAE@XZ` | thiscall | No-op fallback | `src/win32/msvcp60/strstream.zig:244` (`ss.destroy`) |
| `??1?$basic_ios@DU?$char_traits@D@std@@@std@@UAE@XZ` | thiscall | No-op fallback | `src/win32/msvcp60/strstream.zig:244` (`ss.destroy`) |
| `??1ios_base@std@@UAE@XZ` | thiscall | No-op fallback | `src/win32/msvcp60/strstream.zig:244` (`ss.destroy`) |
| `??6" ++ os ++ "QAEAAV01@K@Z` | thiscall | Partially implemented | `src/win32/msvcp60/strstream.zig:248` (`ss.putUnsignedLong`) |
| `??6" ++ os ++ "QAEAAV01@I@Z` | thiscall | Partially implemented | `src/win32/msvcp60/strstream.zig:252` (`ss.putUnsignedInt`) |
| `??6" ++ os ++ "QAEAAV01@H@Z` | thiscall | Partially implemented | `src/win32/msvcp60/strstream.zig:256` (`ss.putInt`) |
| `??6" ++ os ++ "QAEAAV01@G@Z` | thiscall | Partially implemented | `src/win32/msvcp60/strstream.zig:260` (`ss.putUnsignedShort`) |
| `??6" ++ os ++ "QAEAAV01@F@Z` | thiscall | Partially implemented | `src/win32/msvcp60/strstream.zig:265` (`ss.putShort`) |
| `??6std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@0@AAV10@D@Z` | cdecl | Partially implemented | `src/win32/msvcp60/strstream.zig:273` (`ss.putChar`) |
| `??6std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@0@AAV10@PBD@Z` | cdecl | Partially implemented | `src/win32/msvcp60/strstream.zig:279` (`ss.putString`) |
| `?ends@std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@1@AAV21@@Z` | cdecl | Partially implemented | `src/win32/msvcp60/strstream.zig:284` (`ss.ends`) |
| `?setw@std@@YA?AU?$_Smanip@H@1@H@Z` | cdecl | Partially implemented | `src/win32/msvcp60/strstream.zig:302` (`ss.setw`) |
| `ss.setw_fn_name` | cdecl | Partially implemented | `src/win32/msvcp60/strstream.zig:291` (`ss.setWidth`) |
| `??_7?$basic_ios@DU?$char_traits@D@std@@@std@@6B@` | data | Data export | `src/win32/msvcp60.zig:96` (`ss.vftableAddr()`) |
| `?_Fpz@std@@3_JB` | data | Data export | `src/win32/msvcp60.zig:97` (`@intFromPtr(&ss.fpz)`) |
