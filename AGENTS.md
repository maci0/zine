# Zine

Run Win98/Win2K-era 32-bit Windows executables on Linux and in the browser without Windows or Wine.

## Constraints

- Zig: exactly `.minimum_zig_version` in `build.zig.zon` (enforced by `build.zig` and `tests/check.sh`). Supported hosts only: x86/x86_64 Linux, aarch64/x86_64 macOS, wasm32/wasm64 WASI, x86-windows stub DLLs (`src/platform.zig` compile-errors otherwise). Guest address space stays 32-bit regardless of host pointer width (`wide_host` in `src/platform.zig`).
- CLI startup contract (`src/clispec.zig`, `src/main.zig`): `zine schema`, `zine update`/`upgrade` (`src/update.zig`), and `-o`/`--output` resolve before log/config init. `auto` stays text on TTY and pipe. Guest stdout is unchanged in every mode; guest exit status is process status (never the JSON error envelope). `zine -- schema`/`update`/`upgrade` runs a file of that name.
- Native exes: image base `0x70000000` (`build.zig`), leaving low addresses free for guest PEs. x86 disables SSE/SSE2/AVX/AVX2 (`cpu_features_sub`, pentium model) for 4-byte stack alignment; never re-enable.
- Win32 stubs: `callconv(w32cc.WINAPI)` (stdcall x86, Win64 x86_64, `.c` elsewhere). Keep `.c` where required: MSVCRT, USER32 `wsprintfA`/`wsprintfW`, MSVCP free functions, setjmp/EH helpers (`isCdeclExport` in `src/calling_convention.zig`). MSVCP60 splits by registration, never name shape: most members use `addBuiltinExportComptime` generic stubs (`stub_args(n)`, no `this`); ostream members declared `this`-first under WINAPI in `src/win32/msvcp60/strstream.zig` register in `src/win32/msvcp60.zig`: member inserters via `addBuiltinExportComptimeCC(..., .thiscall)`, free inserters (`putChar`/`putString`/`ends`/`setw`/`setWidth`) via `addBuiltinExportComptime` (cdecl: first param = stack arg 0, not ECX). Dispatch reads `BuiltinExport.conv` (`src/loader/env.zig`; `isThiscallName` asserted in `addBuiltinExportComptimeCC`). Check registration before changing signatures.
- Pointer boundary: new/migrated stubs take typed host-accessible pointers; translation, width conversion, and mapping stay in the thunk/platform layer (`docs/cross-boundary-data-design.md` = partial migration design, not current state). Legacy stubs take guest `usize` + `trace.addr()`; inspect registration/thunk first and never double-translate. `src/loader/env.zig` handles typed pointers, legacy integers, and variadics (`addBuiltinExportComptimeVA`) differently.
- Errors: return documented failure value and call `kernel32_error.SetLastError` (`src/win32/kernel32/error.zig`) where required. Never propagate Zig errors across ABI; no blanket `catch return 0` for APIs with other sentinels.

## Verification

`bash tests/check.sh` (repo root, before PR) is the single CI gate. Preflight rejects missing tools (`zig shellcheck bun git cmp diff grep sed awk readelf mktemp find sort cp basename timeout head dpkg-query`), missing git work tree, or version mismatch for Zig (`.minimum_zig_version`), Bun (`.bun-version`), and shellcheck/binutils (parsed from `.github/workflows/ci.yml`; `dpkg-query` version when present, else stripped upstream version from tool output). Steps run in gate order (`bash tests/check.sh --list`), stopping at first failure; pass step names to run a subset. `check_cxx` needs FLTK 1.4 headers (`/usr/local/include/FL`, `/usr/include/FL`, Homebrew/MacPorts).

Single steps (bisect):
- `zig build test`: host unit tests (`-Darch` ignored).
- `zig build test-cli` then `zig build test-cli -Darch=x86_64` (`-Darch=wasm32` needs `wasmtime`).
- `zig fmt --check src build.zig build.zig.zon` (`fmt_check` runs under install, `test`, `test-cli`, `check-cxx`, `fuzz`, covering `-Ddll=...` and `-Dexternal-stubs`).
- Sequential builds (memory): `zig build`, `zig build -Darch=x86_64`, `zig build -Darch=wasm32`, `zig build -Darch=wasm64`. Default `-Doptimize=safe`; filtered `zig build test -Dtest-filter=...` defaults `debug` (unfiltered keeps `safe`).
- `bash tests/check.sh hardening`: rebuilds x86+x86_64, verifies static link + non-exec stack (`readelf` on `zig-out/bin/zine.x86{,_64}`). Deliberately absent on native exes: PIE (fixed `0x70000000`), RELRO/BIND_NOW (static), Zig stack protector (needs libc; FLTK bridge opts out because `fs:0x28` = guest TEB after `setupFS`). `zine-host` cc link uses `-pie`, full RELRO/BIND_NOW, non-exec stack; Zig object sets `stack_protector=true` + `_FORTIFY_SOURCE=2` (compile-only cc flags inert at link step).
- `zig build -Ddll=all` (x86-windows `src/dll/` + `src/win32_dll_api.zig`); `zig build -Dexternal-stubs`.

New gate: add to `tests/check.sh` and `.github/workflows/ci.yml` together (`check_ci` enforces parity); never weaken/drop checks. Commands/file lists live only in `tests/check.sh`. Fuzz budget: `ZINE_FUZZ_SECONDS` (gate default 10, CI 60) or `zig build fuzz -Dfuzz-seconds=<n>`. Optional FLTK/Wasmer/integration details: `README.md`, `CONTRIBUTING.md`.

## Working conventions

- Docs/comments: before task completion, evaluate every added or modified doc or comment (affected content and relevant dependencies only, not repo-wide) for information density. Minimize wording without changing meaning, intent, scope, precedence, or technical precision. Cut redundancy, filler, and unnecessary qualifiers; consolidate overlaps. Preserve constraints, invariants, requirements, prohibitions, exceptions, verification steps, commands, paths, references, statuses, decisions, normative terms (`MUST`/`SHOULD`/`MAY`), ordering, and dependencies. Leave functional code, machine-readable directives, annotations, and tooling-sensitive comments unchanged. Add no assumptions; drop no actionable details.
- Scripting/tooling (gate validators, WS helpers, benchmarks, SBOM/config checks): TypeScript on pinned Bun (`.bun-version`), preferring Bun built-ins (`Bun.YAML`, `Bun.TOML`, `Bun.Transpiler`, `Bun.CryptoHasher`, `Bun.Glob`, `Bun.file`/`Bun.write`, `Bun.spawnSync`, `WebSocket`); no Python or external npm deps.
- Experiments in gitignored `.scratch/`; no ad-hoc files in `src/` or root.
- Tests must be reachable from `src/test_root.zig`: add direct `_ = @import("...")` for every new test-bearing file (`check_tests` fails on unreachable files, warns on transitive-only).
- Preserve Win32 API names; match surrounding Zig naming/errors.
- Trace stubs: `trace.print(fmt, args)` (honors `trace.enable_tracing`); generated stubs in `src/win32/shared.zig` use `traceStub(n)`.
- Doc comments: note status (`Fully implemented`/`Partially implemented`/`Stub`/`No-op fallback`) where non-obvious; explain ABI/magic numbers, don't restate code. Stub-count change ⇒ update README `What works`.
- `--jit` native validates compilation while interpreter executes; executing WASM blocks needs `-Djit_host=true` + `jit_compile`/`jit_call`/`jit_reset_blocks`.
- Fuzz: `src/fuzz/` (`zig build fuzz`; crashes `zig-out/fuzz/`, minimize into seeds, `zig build test` replays via `src/fuzz/replay.zig`). 31 targets in `src/fuzz_main.zig`. Each harness asserts its module doc contract (`Contract:`/`Contracts checked`/`contract checked here`; bad output = failure). New parser ⇒ harness + `replay.zig` wiring.
- Parsers: raw-bytes entry + thin file/`Module` wrapper (`parse*Data`, `parse*Resource`, `runScript`; `parseFile` in `src/bat.zig` = FS lookup). Exceptions taking raw bytes directly: `parseMenuResource` (`src/loader/menu_parser.zig`), `buildResImage` (`src/win32/rcdll.zig`).
- Stub walking module image from guest handle: resolve via `Registry.moduleForHandle` first (`src/loader/registry.zig`); unmapped address has no bounds.
- Release notes: guest/operator-visible change ⇒ `CHANGELOG.md` under `### Unreleased` (groups: breaking, security, added, fixed); never edit published notes. Release: bump `build.zig.zon` `.version` + `src/version.zig` `pub const string` together (build fails if they disagree), rename `### Unreleased` → `### <version> (<date>)` with fresh empty `### Unreleased` above, tag `v<version>`. Procedure: `CONTRIBUTING.md`.

Layout: `docs/ARCHITECTURE.md`; options/deps: `build.zig`, `build.zig.zon`.
