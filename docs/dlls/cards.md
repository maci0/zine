# `cards.dll` API Coverage

- **Registration module:** `src/win32/cards.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/cards_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 5 (Full: 0, Partial: 0, Stub / No-op: 5, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `cdtInit` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `cdtTerm` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `cdtDraw` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
| `cdtDrawExt` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `cdtAnimate` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
