# Zig 0.17 migration audit

Covers the [Zig 0.17 release notes](https://ziglang.org/download/0.17.0/release-notes.html) (originally 0.17.0, then 0.17.1; see `.minimum_zig_version` in `build.zig.zon`). Preserves the 32-bit guest ABI, native image base, and x86 CPU feature exclusions.

| Release-note area | Migration |
| --- | --- |
| Array multiplication removed | Use `@splat` for repeated initializers; flatten repeated byte strings in path-boundary tests. |
| Reflection / type constructors | Migrate function/pointer attributes, vtable iteration, and generated function/int types (native, variadic, WASM thunks). |
| `@bitCast` semantics | Guest register/FP casts use logical ints on little-endian targets; no extern aggregate type-punning introduced. |
| `@cImport` removed | Generate FLTK/Wasmer bindings via `Build.Step.TranslateC` (deprecated for 0.18; external `translate-c` package deferred). |
| Enum/int builtins, `std.lang`, target aliases | Migrate enum conversions, `std.lang`, and `builtin.target` fields. |
| Optimization names | Use `debug`, `safe` (default), `fast`, `small`; strip non-debug builds. |
| Allocators / formatting | Replace removed sentinel dup/format APIs with allocator printing. |
| File / Linux process APIs | Update file options, signed `llseek`/`waitpid` storage, and unsigned wait-status decoding. |
| Build graph / cache | Use graph release mode, root Path API, passthrough args, LazyPath formatting; match host glibc for FLTK; bundle `compiler-rt` for Wasmer; embed SBOM and declare source-scan/header-dir deps. |
| Package management | Pin `zig-toml` Zig 0.17 branch at `4a13e49ce7d19ac2df8b87962d9f23c0f5dd5bdd` with verified hash and SBOM entry. |
| Other breaking / additive / backend changes | No other breaking APIs affected; additive APIs and non-target backends unused; retain all builds, hardening, reproducibility, CLI tests, and fuzzing. |

## Verification results (historical, at Zig 0.17.0 port)

- `bash tests/check.sh` passed (x86, x86_64, wasm32, wasm64, DLLs, stubs, C/C++, hardening, reproducibility, unit/CLI tests, 9 fuzz targets at the time; 31 today in `src/fuzz_main.zig`).
- `-Darch=wasm32 -Djit_host=true` compiled (execution unverified); WASM32 CLI and BSTR fixture passed under Wasmtime; Wasmer host built, but guest execution under Wasmer trapped at WASI startup (same as 0.16 baseline). WASM64 compile-checked only (Wasmtime lacks memory64 WASI imports).
- Local x86 smoke runs: SMYGB (Pokémon ROM + audio + frames), HxD, Notepad2, hgb, Notepad, PuTTY, PuTTYgen, installed Europa ran; UPX/WinSCP exited 0; Pageant exited 1 without guest exception; tennisbot is unsupported 64-bit PE.
- Native MSVC integration: 155/2 (child LINK missing `LIBC.lib`; current results in [`STATUS.md`](STATUS.md)). FLTK smoke was 0/20 at 0.17.0 port due to pre-existing x86_64 compat faults (fixed in later slices; see `STATUS.md`).

## 0.17.1

From diffing Zig 0.17.0 vs 0.17.1 `lib/` (no separate release notes):

- Public stdlib changes (`HashMap.removeByPtr`, `Ip6Address.fromAny`, removed `process.execvPath`, `Io.Event.waitTimeout`, `testing.checkAllAllocationFailures`): only the last is called (`src/loader/menu_parser.zig`), passing unchanged. Remaining changes are compiler-rt/build-runner/`std.Io`/non-target fixes.
- Replaced deprecated 0.17.1 stdlib declarations:

| Deprecated | Replacement |
| --- | --- |
| `std.ArrayListUnmanaged` | `std.ArrayList` |
| `std.fmt.bufPrint` | `std.mem.print` |
| `std.mem.indexOf*`, `lastIndexOf*` | `std.mem.find*`, `findLast*` |
| `std.mem.copyForwards`, `copyBackwards` | `@memmove` (except `REP MOVS` in `src/x86/execute.zig`, which keeps an ascending byte loop for overlapping replication; unit-tested). Also fixed fuzz mutator tail shift. |
| `Run.addArtifactArg`, `addOutputFileArg` | `addArtifactArg2`, `addOutputFileArg2` |
| `LazyPath{ .cwd_relative = ... }` | `b.graph.cwdRelativePath(...)` |
