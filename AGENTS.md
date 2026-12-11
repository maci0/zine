# Zine

Run Win98/Win2K-era 32-bit Windows executables on Linux and in the browser without Windows or Wine.

## Constraints

- Zig: exactly `.minimum_zig_version` in `build.zig.zon` (enforced in `build.zig` and `tests/check.sh`). Supported hosts only: x86/x86_64 Linux, wasm32/wasm64 WASI, x86-windows stub DLLs (`src/platform.zig` compile-errors otherwise). Guest address space stays 32-bit whatever host pointer width (`wide_host` in `src/platform.zig`).
- CLI startup contract (`src/clispec.zig`, `src/main.zig`): native `zine schema` and `-o`/`--output` resolve before log/config init. `auto` is text on TTY and pipe alike. Guest stdout unchanged in every mode; guest exit status is process status, never the JSON error envelope. `zine -- schema` runs a file named schema.
- Native exes: image base `0x70000000` (`build.zig`), low addresses free for guest PEs. x86 target disables SSE/SSE2/AVX/AVX2 (`cpu_features_sub`, pentium model) for legacy 4-byte stack alignment; never re-enable as host optimization.
- Win32 stubs: `callconv(w32cc.WINAPI)` (stdcall x86, Win64 x86_64, `.c` elsewhere). Keep cdecl (`.c`) where required: MSVCRT, USER32 `wsprintfA`/`wsprintfW`, MSVCP free functions, setjmp/EH helpers — see `isCdeclExport` in `src/calling_convention.zig`. MSVCP60 split by registration, never by name shape: most members use `addBuiltinExportComptime` generic stubs (`stub_args(n)`, no `this`); ostream members declared `this`-first under WINAPI in `src/win32/msvcp60/strstream.zig` register in `src/win32/msvcp60.zig` — member inserters via `addBuiltinExportComptimeCC(..., .thiscall)`, free inserters (`putChar`/`putString`/`ends`/`setw`/`setWidth`) via `addBuiltinExportComptime` (MSVCP cdecl dispatch: first declared param = stack arg 0, not ECX). Dispatch reads recorded `BuiltinExport.conv` (`src/loader/env.zig`; `isThiscallName` asserted in `addBuiltinExportComptimeCC`). Check actual registration before changing any signature.
- Pointer boundary: new/migrated stubs take typed host-accessible pointers; translation, pointer-width conversion, mapping stay in thunk/platform layer (`docs/cross-boundary-data-design.md` = migration design, partially implemented — not current state). Legacy stubs still take guest `usize` + `trace.addr()`: inspect registration/thunk first, never translate an already-translated pointer. `src/loader/env.zig` treats typed pointers, legacy integers, variadics (`addBuiltinExportComptimeVA`) differently.
- Errors: return documented failure value, `kernel32_error.SetLastError` (`src/win32/kernel32/error.zig`) where required. Never propagate Zig errors across ABI; no blanket `catch return 0` for APIs with other sentinels.

## Verification

`bash tests/check.sh` (repo root, before PR) is the single gate CI calls. Preflight refuses: missing required tools (`zig shellcheck node python3 git cmp diff grep sed awk readelf mktemp find sort cp basename timeout head dpkg-query`), no git work tree, wrong Zig (`.minimum_zig_version`), wrong Node (`.nvmrc`), wrong Python (`.python-version`), wrong shellcheck/binutils (versions parsed from `.github/workflows/ci.yml`; `dpkg-query` package version when present, upstream-only stripped version via tool output when `dpkg-query` answers no package version). Then gate steps in order (`bash tests/check.sh --list`), stop first failure. Other prereqs: `check_cxx` needs FLTK 1.3 headers (`libfltk1.3-dev`); `check_scripts` needs pinned Python deps importable — `python3 -m pip install --require-hashes -r tests/requirements.txt` (websocket-client + PyYAML). Run one/more steps: `bash tests/check.sh <name>...` (gate order kept). Step contents: read `tests/check.sh`.

Single steps (bisect):
- `zig build test` — host unit tests; `-Darch` no effect. Format-checked via `fmt_check` (see below).
- `zig build test-cli` then `zig build test-cli -Darch=x86_64`; `-Darch=wasm32` also needs `wasmtime`.
- `zig fmt --check src build.zig build.zig.zon`
- Builds sequential (memory): `zig build`, `zig build -Darch=x86_64`, `zig build -Darch=wasm32`, `zig build -Darch=wasm64`. Default `-Doptimize=safe`; `-Doptimize=debug` only for debug loop (changes build time; filtered `zig build test -Dtest-filter=...` defaults debug, unfiltered keeps safe — see `build.zig`).
- Format wiring (`build.zig` `fmt_check`): install (default), `test`, `test-cli`, `check-cxx`, `fuzz` depend on it — so `-Ddll=...` and `-Dexternal-stubs` (both via install step) are format-checked too.
- `bash tests/check.sh hardening` — rebuilds x86+x86_64, requires static link + non-exec stack (`readelf` on `zig-out/bin/zine.x86{,_64}`); stands alone. Deliberately absent on native exes: PIE (fixed `0x70000000`), RELRO/BIND_NOW (static, no dynamic relocs), Zig stack protector (needs libc; FLTK bridge opts out — canary `fs:0x28` = guest TEB after `setupFS`). Do not add without removing exclusion. Opposite: `zine-host` cc link: `-pie`, full RELRO/BIND_NOW, non-exec stack; Zig object: `stack_protector=true` + `_FORTIFY_SOURCE=2` (compile-only cc flags inert at link-only step; see `build.zig`).
- `zig build -Ddll=all` (compiles `src/dll/` + `src/win32_dll_api.zig` for x86-windows); `zig build -Dexternal-stubs` (other half of embed/external switch).

New gate: add to `tests/check.sh` + `.github/workflows/ci.yml` together (`check_ci` fails on mismatch); fix code, never weaken/drop checks. Commands/file lists live in `tests/check.sh` only. Fuzz budget: `ZINE_FUZZ_SECONDS` (gate default 10, CI 60); direct `zig build fuzz -Dfuzz-seconds=<n>`. Optional FLTK/Wasmer/integration details: `README.md`, `CONTRIBUTING.md` (integration needs guest binaries/deps).

## Working conventions

- Experiments in gitignored `.scratch/`; no ad-hoc files in `src/` or root.
- Tests reachable from `src/test_root.zig` or they never run: new test-bearing file needs direct `_ = @import("...")` there. `check_tests` fails on tracked test-bearing file unreachable from root; warns (no fail) if reached only transitively — name it directly anyway.
- Preserve Win32 API names; match surrounding Zig naming/errors.
- Trace stubs: `trace.print(fmt, args)` (honors `trace.enable_tracing`); generated stubs in `src/win32/shared.zig` use `traceStub(n)`.
- Doc comments: implementation status (`Fully implemented`/`Partially implemented`/`Stub`/`No-op fallback`) where completeness non-obvious; explain ABI/magic numbers, don't restate code. Stub-count change ⇒ update README `What works` counts.
- `--jit` native: validates compilation, interpreter executes. Executing WASM blocks needs `-Djit_host=true` + runtime `jit_compile`/`jit_call`/`jit_reset_blocks`; never count native validation as execution coverage.
- Fuzz: harnesses `src/fuzz/` (`zig build fuzz`; crashes `zig-out/fuzz/`, minimize into seeds, `zig build test` replays via `src/fuzz/replay.zig`). Targets: `targets` in `src/fuzz_main.zig` (25). Each harness asserts contract stated in module doc (`Contract:`/`Contracts checked`/`contract checked here`; bad output = failure, not crash). New parser ⇒ harness on same terms + `replay.zig` wiring.
- Parsers: raw-bytes entry + thin file/`Module` wrapper — `parse*Data` (e.g. `parseDialogData`, `parseIconData`), `parse*Resource` (`Module` lookup), `runScript` (script text; `parseFile` in `src/bat.zig` = FS lookup). Exceptions taking raw bytes directly: `parseMenuResource` (`src/loader/menu_parser.zig`), `buildResImage` (`src/win32/rcdll.zig`).
- Stub walking module image from guest handle: resolve via `Registry.moduleForHandle` first (`src/loader/registry.zig`); unmapped address has no length — nothing inside readable in bounds.
- Release notes: guest/operator-visible change ⇒ README `### Unreleased`, groups in `CONTRIBUTING.md` order (breaking, security, added, fixed; match live `####` headings there — current Unreleased repeats `Performance`/`Fixed` and adds `Changed`, see README), never edit published notes. Release: bump `build.zig.zon` `.version` + `src/version.zig` `pub const string` together (build fails if disagree), rename `### Unreleased` → `### <version> (<date>)` with fresh empty `### Unreleased` above, tag `v<version>`. Procedure: `CONTRIBUTING.md`.

Layout: `docs/ARCHITECTURE.md`; options/deps: `build.zig`, `build.zig.zon`.
