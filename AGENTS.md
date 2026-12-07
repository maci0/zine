# Zine

Run Win98/Win2K-era 32-bit Windows executables on Linux and in the browser without Windows or Wine.

## Constraints

- Use Zig 0.17.1. Preserve x86 and x86_64 Linux, wasm32 and wasm64 WASI builds; host pointer width does not change the guest's 32-bit address space.
- Native `zine schema` and `-o`/`--output` run before log and config init. `auto` stays text on a pipe. Guest stdout is unchanged in every output mode, and a guest exit status is not an error envelope. `zine -- schema` runs a file named schema.
- Keep native executables at image base `0x70000000` to leave low addresses free for guest PEs. The x86 target disables SIMD for legacy 4-byte stack alignment; do not enable it as a host optimization.
- Use `callconv(w32cc.WINAPI)` for Win32 API stubs: stdcall on x86, Win64 on x86_64, C elsewhere. Preserve cdecl (`.c`) for APIs that require it, including MSVCRT, USER32 `wsprintfA`/`wsprintfW`, MSVCP free functions, and the setjmp/EH helpers (see `isCdeclExport` in `src/win32/calling_convention.zig`); MSVCP60 members split by registration: most use `addBuiltinExportComptime` generic stubs (`stub_args(n)`, no `this` parameter), while the ostream members declared `this` first under WINAPI in `src/win32/msvcp60/strstream.zig` register in `src/win32/msvcp60.zig` — member inserters with `addBuiltinExportComptimeCC(..., .thiscall)`, free inserters (`putChar`/`putString`/`ends`/`setw`/`setWidth`) with `addBuiltinExportComptime` (MSVCP cdecl dispatch: first declared parameter is stack argument 0, not ECX); the loader dispatches registered thiscall exports via `importConvention` (same file; `isThiscallName` asserted at registration) — check a member's actual registration before changing its signature, never assume by name or mangled shape.
- New and migrated stubs use typed host-accessible pointer parameters and returns. Keep guest address translation, pointer-width conversion, and platform-specific mapping in the thunk/platform layer, not in stubs.
- Legacy stubs may still accept guest pointers as `usize` and call `trace.addr()`. Inspect their registration and thunk before changing signatures; never translate an already-translated pointer. `src/loader/env.zig` handles typed pointers and legacy integers differently, including a separate variadic path. `docs/cross-boundary-data-design.md` describes the migration design, not a completed implementation.
- Win32 stubs return the API's documented failure value and set last error where required; never propagate Zig errors across the ABI. Do not substitute a blanket `catch return 0` for APIs with other failure sentinels.

## Verification

Run `bash tests/check.sh` from the repository root before a pull request. It first requires the listed tools, a git work tree (a source archive has none), exactly the Zig version pinned in `build.zig.zon` (`.minimum_zig_version`), exactly the Node version pinned in `.nvmrc`, exactly the Python version pinned in `.python-version`, exactly the shellcheck/binutils versions pinned in `.github/workflows/ci.yml` (checked via `dpkg-query`), then runs the CI gate in order and stops at the first failure. The `check_cxx` step also needs the FLTK 1.3 headers (`libfltk1.3-dev` on Debian/Ubuntu); `check_scripts` needs exactly the PyYAML version pinned (with hashes) in `tests/requirements.txt` importable by that pinned Python, installed by `python3 -m pip install --require-hashes -r tests/requirements.txt` in CI and locally. `bash tests/check.sh --list` prints the step names, and that is the gate order; one step runs on its own with `bash tests/check.sh <name>`. For what each step does, read `tests/check.sh` — it is the single definition CI calls. Single steps, when bisecting:

- Unit tests: `zig build test` (also checks formatting, as do install, `test-cli`, `check-cxx` and `fuzz` via `fmt_check` in `build.zig`). Tests run on the host; `-Darch` does not change the test target.
- Native CLI tests: `zig build test-cli`, then `zig build test-cli -Darch=x86_64`; no guest binaries required (`-Darch=wasm32` additionally needs `wasmtime` on PATH).
- Formatting: `zig fmt --check src build.zig build.zig.zon`.
- Compile/typecheck each target, sequentially to limit peak memory: `zig build`, `zig build -Darch=x86_64`, `zig build -Darch=wasm32`, `zig build -Darch=wasm64`. These build safe, the default of the `-Doptimize` option; pass `-Doptimize=debug` for a debugging loop and expect that to change build time.
- Linked-artifact hardening: `bash tests/check.sh hardening` reads the program headers of `zig-out/bin/zine.x86` and `zine.x86_64` and requires a static link and a non-executable stack. It rebuilds both targets first, so it stands alone. PIE, RELRO, BIND_NOW and Zig's stack protector are deliberately absent (fixed image base, static link, no libc); do not add one without removing its exclusion.
- Stub DLLs: `zig build -Ddll=all` compiles `src/dll/` and `src/win32_dll_api.zig` for x86-windows. `zig build -Dexternal-stubs` covers the other half of the embed/external stub switch.

Formatting also gates install, test, `test-cli`, `check-cxx` and `fuzz` inside `build.zig` (`fmt_check`). A new gate belongs in `tests/check.sh` and `.github/workflows/ci.yml` together; the `check_ci` step compares the two step lists and fails when one has a step the other does not. Fix failing code rather than weakening checks or dropping targets. CI calls the script for the helper steps, so their commands and file lists are defined there alone. `ZINE_FUZZ_SECONDS` overrides the seconds each fuzz target runs (default 10; CI sets it to 60).

See `README.md` for optional FLTK/Wasmer builds, run commands, and integration suites, and `CONTRIBUTING.md` for the gate and commit conventions. Integration tests require guest binaries and runtime dependencies beyond the unit-test setup.

## Working conventions

- Use gitignored `.scratch/` for experiments; keep ad-hoc files out of `src/` and the root.
- A new file with `test` blocks must be reachable from `src/test_root.zig` (directly via `_ = @import("...")` or through another imported file), or its tests never run; the `check_tests` gate step fails on a tracked test-bearing file that walk does not reach.
- Preserve Win32 API names. Match surrounding Zig naming and error-handling conventions.
- Trace stub calls with `trace.print(fmt, args)`; it honors `trace.enable_tracing`. Generated stubs in `src/win32/shared.zig` use its `traceStub(n)` helper instead.
- Document implementation status (`Fully implemented`, `Partially implemented`, `Stub`) in function doc comments; explain ABI constraints and magic numbers rather than restating code.
- Native `--jit` validates compilation while the interpreter executes. Executing compiled WASM blocks requires `-Djit_host=true` and a runtime providing `jit_compile`/`jit_call`; do not treat native validation as JIT execution coverage.
- Fuzz harnesses live in `src/fuzz/` (`zig build fuzz`; failures land in `zig-out/fuzz/`, minimize into the seed corpus, and `zig build test` replays the seeds). The target list is `src/fuzz_main.zig` (`targets` array); each harness asserts its output contract in its `harness` doc comment (a bad output is a failure, not a crash) — a new parser gets a harness on the same terms, wired into `src/fuzz/replay.zig` so `zig build test` replays its seeds.
- Give every parser a raw-bytes entry point, leaving the file/`Module` lookup as a thin wrapper: `parse*Data` (e.g. `parseDialogData`, `parseIconData`) for raw resource bytes, `parse*Resource` for the `Module` lookup, `runScript`-style for filesystem-only input, except where the function takes raw bytes directly (`parseMenuResource`, `buildResImage` in `src/win32/rcdll.zig`).
- A stub that walks a module's image from a guest handle resolves that handle through `Registry.moduleForHandle` first: an address that names no mapping has no length, so nothing inside it can be read within bounds.
- Record a guest- or operator-visible change under the README's `### Unreleased` release notes (grouped breaking, security, added, fixed, in that order), and never edit the notes of a published version. A release bumps `build.zig.zon` (`.version`) and `src/version.zig` together (the build fails if they disagree), renames `### Unreleased` to `### <version> (<date>)` with a fresh empty `### Unreleased` above it, and tags `v<version>`; `CONTRIBUTING.md` has the procedure.

For subsystem layout, see `docs/ARCHITECTURE.md`; build options and dependencies live in `build.zig` and `build.zig.zon`.
