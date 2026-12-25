# Zine documentation

The website at [maci0.github.io/zine](https://maci0.github.io/zine/) (source: [`docs/index.html`](index.html) and `docs/site/`) is a Win2K desktop that runs programs in the browser. Its windows cover all 37 Win32 DLLs, 2,084 exported symbols, the architecture diagrams, and platform parity.

## Getting started

| Document | What it covers |
|---|---|
| [USER_GUIDE.md](USER_GUIDE.md) | Build options, runtime diagnostics, virtual clock, seeding, and testing |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | Local dev setup, gate checks, commit rules, and release process |
| [tests/README.md](../tests/README.md) | Unit tests, CLI suite, CI gate, benchmarks, and fixtures |
| [CHANGELOG.md](../CHANGELOG.md) | Release history and upgrade notes |

## Architecture and API coverage

| Document | What it covers |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Subsystems, comptime platform abstraction, SVG diagrams, execution modes |
| [API_COVERAGE.md](API_COVERAGE.md) | Per-DLL Win32 export summary, platform parity, and links to all 37 `docs/dlls/` tables |
| [MEMORY_LAYOUT.md](MEMORY_LAYOUT.md) | Combined-buffer `GuestMemory` layout for WASI and macOS |
| [STATUS.md](STATUS.md) | Canonical implementation state and dated integration suite baseline |
| [TODO.md](TODO.md) | Prioritized open work |

## Subsystems and internals

| Document | What it covers |
|---|---|
| [X86_64_NATIVE_EXECUTION.md](X86_64_NATIVE_EXECUTION.md) | 32-bit guests on Linux x86_64 via compat mode (`CS=0x23`) |
| [WASM_PLAN.md](WASM_PLAN.md) | WASM port design and in-process child PE execution |
| [JIT.md](JIT.md) | x86-to-WASM basic-block JIT architecture and roadmap |
| [cross-boundary-data-design.md](cross-boundary-data-design.md) | Guest/host pointer and data marshalling design |
| [DX_VTABLES.md](DX_VTABLES.md) | COM vtable layouts for DirectDraw and Direct3D 3 (`ddraw`, `d3d7`), with the D3D capability structures |
| [FLTK_PLAN.md](FLTK_PLAN.md) | Native FLTK 1.4 GUI backend (Linux x86_64) |
| [WEB_UI_PROTOCOL.md](WEB_UI_PROTOCOL.md) | Web UI HTTP routes and WebSocket message schema |
| [WEBGPU_TRANSLATION.md](WEBGPU_TRANSLATION.md) | DirectDraw/D3D to WebGPU translation proposal |
| [CLI_STATUS.md](CLI_STATUS.md) | Per-binary MSVC 6.0 CLI toolchain tracker |

## Performance and security

| Document | What it covers |
|---|---|
| [THREAT_MODEL.md](THREAT_MODEL.md) | Attack surface, trust boundaries, web UI security, and mitigations |
| [SECURITY.md](../SECURITY.md) | Supported version and vulnerability reporting |
| [performance/ascii-folding.md](performance/ascii-folding.md) | ASCII filename folding benchmarks |
| [performance/loader-startup.md](performance/loader-startup.md) | DLL directory scan startup benchmarks |

## Historical records

| Document | What it covers |
|---|---|
| [phase0-audit-results.md](phase0-audit-results.md) | Dated phase 0 codebase audit (not current) |
| [zig-0.17-migration.md](zig-0.17-migration.md) | Dated Zig 0.17.0/0.17.1 migration audit |
