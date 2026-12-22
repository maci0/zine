# Zine documentation

| Document | What it covers |
|---|---|
| [USER_GUIDE.md](USER_GUIDE.md) | Build requirements, runtime diagnostics, and testing |
| [CHANGELOG.md](../CHANGELOG.md) | Release history and upgrade guidance |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Subsystem layout, abstraction layers (SVG diagrams), execution contexts, build options |
| [API_COVERAGE.md](API_COVERAGE.md) | Win32 DLL export summary, platform parity, and links to per-DLL function docs under `docs/dlls/` |
| [tests/README.md](../tests/README.md) | Test suites, CI gate, benchmarks, and fixtures under `tests/` |
| [STATUS.md](STATUS.md) | Current implementation state and dated suite results |
| [TODO.md](TODO.md) | Open work, prioritized |
| [CLI_STATUS.md](CLI_STATUS.md) | Per-binary MSVC CLI toolchain tracker |
| [cross-boundary-data-design.md](cross-boundary-data-design.md) | Guest/host pointer and data marshalling design, in progress |
| [JIT.md](JIT.md) | JIT compiler architecture and roadmap |
| [WASM_PLAN.md](WASM_PLAN.md) | WASM port plan and in-process child PE execution |
| [MEMORY_LAYOUT.md](MEMORY_LAYOUT.md) | Guest address space layout and region sizes |
| [X86_64_NATIVE_EXECUTION.md](X86_64_NATIVE_EXECUTION.md) | 32-bit guests on x86_64 hosts via compat mode |
| [FLTK_PLAN.md](FLTK_PLAN.md) | FLTK native GUI backend |
| [WEB_UI_PROTOCOL.md](WEB_UI_PROTOCOL.md) | Web UI HTTP routes and WebSocket message types |
| [WEBGPU_TRANSLATION.md](WEBGPU_TRANSLATION.md) | DirectDraw/D3D to WebGPU translation guide (proposal) |
| [DX_VTABLES.md](DX_VTABLES.md) | DirectX COM vtable layouts |
| [THREAT_MODEL.md](THREAT_MODEL.md) | Attack surface, trust boundaries, risks |
| [phase0-audit-results.md](phase0-audit-results.md) | Historical phase 0 codebase audit (dated, not current) |
| [zig-0.17-migration.md](zig-0.17-migration.md) | Zig 0.17.0/0.17.1 migration audit and verification results (dated) |

The dated statuses and checkboxes in `FLTK_PLAN.md`, `WASM_PLAN.md`,
`cross-boundary-data-design.md`, and `JIT.md` mix shipped and planned work.
[`STATUS.md`](STATUS.md) is the canonical implementation record.
