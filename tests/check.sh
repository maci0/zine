#!/usr/bin/env bash
# Full pre-PR gate matching .github/workflows/ci.yml (static-analysis job),
# in order, stopping at first failure.
#
# Usage:
#   bash tests/check.sh                 # full gate
#   bash tests/check.sh --list          # step names
#   bash tests/check.sh <step> [step..] # named steps, gate order kept
#
# Env: ZINE_FUZZ_SECONDS (per-target fuzz seconds; default 10, CI raises it).
# Single source of truth for commands and file lists; CI invokes steps by name.
set -euo pipefail

# Pin locale/TZ/epoch for reproducible ordering, diagnostics, and artifacts.
# Caller-supplied SOURCE_DATE_EPOCH is kept (reproducible step varies it).
export LC_ALL=C TZ=UTC
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Pin BUILD_PATH_PREFIX_MAP after cd to repo root so bare `cc` compiles do not
# embed checkout paths (Zig ignores it for DWARF; see docs/USER_GUIDE.md).
# Caller-supplied value is preserved.
export BUILD_PATH_PREFIX_MAP="${BUILD_PATH_PREFIX_MAP:-$PWD=.}"

# Keep Zig caches inside gitignored .zig-cache/ so ambient ~/.cache/zig cannot
# affect gate builds (absolute paths since callers may cd; caller values kept).
mkdir -p "$PWD/.zig-cache/global" "$PWD/.zig-cache/local"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$PWD/.zig-cache/global}"
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$PWD/.zig-cache/local}"
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}";

required=(zig shellcheck bun git cmp diff grep sed awk readelf mktemp find sort cp basename timeout head dpkg-query)
missing=()
for cmd in "${required[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if ((${#missing[@]} > 0)); then
    printf 'missing required tool(s): %s\n' "${missing[*]}" >&2
    printf 'install them, then re-run: bash tests/check.sh\n' >&2
    exit 1
fi

# `git ls-files` (check_shell, check_c, etc.) requires a git work tree.
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf 'this directory is not a git work tree; the tracked-file checks need one\n' >&2
    printf 'clone with git (not a source archive), then re-run: bash tests/check.sh\n' >&2
    exit 1
fi

minimum_zig=$(sed -n 's/^ *\.minimum_zig_version = "\(.*\)",*$/\1/p' build.zig.zon)
if [[ -z "$minimum_zig" ]]; then
    printf 'cannot read .minimum_zig_version from build.zig.zon\n' >&2
    exit 1
fi
# Exact match (not prefix): patch releases can change codegen/diagnostics.
have_zig=$(zig version)
if [[ "$have_zig" != "$minimum_zig" ]]; then
    printf 'zig %s is installed, this project builds with exactly %s (see build.zig.zon)\n' "$have_zig" "$minimum_zig" >&2
    printf 'install it from https://ziglang.org/download/\n' >&2
    exit 1
fi

# Exact bun pin shared with CI via .bun-version (web parsing + wasm32 tests).
pinned_bun=$(cat .bun-version)
if [[ -z "$pinned_bun" ]]; then
    printf 'cannot read the pinned bun version from .bun-version\n' >&2
    exit 1
fi
have_bun=$(bun --version)
if [[ "$have_bun" != "$pinned_bun" ]]; then
    printf 'bun %s is installed, this project checks web scripts with exactly %s (see .bun-version)\n' "$have_bun" "$pinned_bun" >&2
    printf 'install it from https://bun.sh/\n' >&2
    exit 1
fi

# The findings of ShellCheck and the output format of readelf (binutils) depend
# on their version, so the gate pins them like the interpreters above. The pins
# are the shellcheck_version= and binutils_version= lines in
# .github/workflows/ci.yml, read here, so the gate and CI cannot differ.
# Versions are compared as Debian package versions via dpkg-query (`readelf
# --version` names only the binutils release, and the package patch revision is
# what apt installs), with a fallback below for hosts whose dpkg does not know
# these packages.
pinned_shellcheck=$(sed -n 's/^ *shellcheck_version=\([0-9][^ ]*\).*/\1/p' .github/workflows/ci.yml)
pinned_binutils=$(sed -n 's/^ *binutils_version=\([0-9][^ ]*\).*/\1/p' .github/workflows/ci.yml)
# Both reads must yield exactly one line, or a duplicate pin line would be
# reported as a wrong version.
if [[ -z "$pinned_shellcheck" || $(printf '%s\n' "$pinned_shellcheck" | grep -c .) -ne 1 ]]; then
    printf 'expected exactly one pinned shellcheck_version= line in .github/workflows/ci.yml, found: %s\n' "${pinned_shellcheck:-none}" >&2
    exit 1
fi
if [[ -z "$pinned_binutils" || $(printf '%s\n' "$pinned_binutils" | grep -c .) -ne 1 ]]; then
    printf 'expected exactly one pinned binutils_version= line in .github/workflows/ci.yml, found: %s\n' "${pinned_binutils:-none}" >&2
    exit 1
fi
have_shellcheck=""
have_binutils=""
# dpkg-query is a required tool above, but it may answer nothing for these
# packages (a host with no dpkg database, or a tool installed outside dpkg).
# Fall back to the tool's own version line only then; an answer that differs
# from the pin is refused.
if command -v dpkg-query >/dev/null 2>&1; then
    have_shellcheck=$(dpkg-query -W -f='${Version}' shellcheck 2>/dev/null || true)
    have_binutils=$(dpkg-query -W -f='${Version}' binutils 2>/dev/null || true)
fi
if [[ -n "$have_shellcheck" ]]; then
    if [[ "$have_shellcheck" != "$pinned_shellcheck" ]]; then
        printf 'shellcheck %s is installed, this project checks scripts with exactly %s (see .github/workflows/ci.yml)\n' "$have_shellcheck" "$pinned_shellcheck" >&2
        printf 'install it with: sudo apt-get install -y shellcheck=%s\n' "$pinned_shellcheck" >&2
        exit 1
    fi
else
    # No dpkg answer (non-Debian hosts: Arch, Fedora, Alpine, ...): fall
    # back to the tool's own version line. Strip the Debian patch revision
    # (0.9.0-1 -> 0.9.0) before comparing, since only the upstream release
    # is observable without dpkg.
    tool_shellcheck=$(shellcheck --version 2>/dev/null | sed -n 's/^version: //p' | head -n 1)
    pinned_shellcheck_upstream=${pinned_shellcheck%%-*}
    if [[ "$tool_shellcheck" != "$pinned_shellcheck_upstream" ]]; then
        printf 'shellcheck %s is installed, this project checks scripts with exactly %s (see .github/workflows/ci.yml)\n' "${tool_shellcheck:-none}" "$pinned_shellcheck_upstream" >&2
        printf 'install shellcheck %s from https://github.com/koalaman/shellcheck/releases\n' "$pinned_shellcheck_upstream" >&2
        exit 1
    fi
fi
if [[ -n "$have_binutils" ]]; then
    if [[ "$have_binutils" != "$pinned_binutils" ]]; then
        printf 'binutils (readelf) %s is installed, this project checks executables with exactly %s (see .github/workflows/ci.yml)\n' "$have_binutils" "$pinned_binutils" >&2
        printf 'install it with: sudo apt-get install -y binutils=%s\n' "$pinned_binutils" >&2
        exit 1
    fi
else
    # No dpkg answer (non-Debian hosts: Arch, Fedora, Alpine, ...): fall
    # back to the tool's own version line. Strip the Debian patch revision
    # (2.42-4ubuntu2.11 -> 2.42) before comparing, since only the upstream
    # release is observable without dpkg.
    tool_binutils=$(readelf --version 2>/dev/null | sed -n 's/.*(\(GNU Binutils.*\)) \([0-9][0-9.]*\).*/\2/p' | head -n 1)
    pinned_binutils_upstream=${pinned_binutils%%-*}
    if [[ "$tool_binutils" != "$pinned_binutils_upstream" ]]; then
        printf 'binutils (readelf) %s is installed, this project checks executables with exactly %s (see .github/workflows/ci.yml)\n' "${tool_binutils:-none}" "$pinned_binutils_upstream" >&2
        printf 'install binutils %s with your package manager\n' "$pinned_binutils_upstream" >&2
        exit 1
    fi
fi

# Build targets run sequentially rather than via -Dall: the CI gate does the
# same to keep peak memory at one wasm compile. Each name is the handle a
# caller passes to run that step alone; the order below is the gate's order.
step_names=(
    check_ci
    fmt
    check_shell
    check_c
    check_cxx
    check_web
    check_scripts
    build
    build-x86_64
    build-aarch64-linux
    hardening
    build-wasm32
    build-wasm64
    # The external-stub DLLs are a shipped target with its own root sources
    # (src/dll/, src/win32_dll_api.zig); nothing else compiles them.
    dll
    # Embedding stubs is the default; external-stubs is the other half of
    # that switch and compiles src/dll/ through a different path.
    external-stubs
    reproducible
    check_sbom
    test
    # After test: check_tests proves collection against the test binary the test
    # step just built.
    check_tests
    test-shipped
    test-cli
    test-cli-x86_64
    # The benchmark harness self-check: no zine build, only the host bench pair
    # at a short guest budget, with runs that benchmark.sh must refuse.
    check_bench
    fuzz
)
step_commands=(
    'check_ci'
    'zig fmt --check src build.zig build.zig.zon'
    'check_shell'
    'check_c'
    'check_cxx'
    'check_web'
    'check_scripts'
    'zig build --summary all'
    'zig build -Darch=x86_64 --summary all'
    'zig build -Darch=aarch64 -Dos=linux --summary all'
    'hardening'
    'zig build -Darch=wasm32 --summary all'
    'zig build -Darch=wasm64 --summary all'
    'zig build -Ddll=all --summary all'
    'zig build -Dexternal-stubs --summary all'
    'reproducible'
    'check_sbom'
    'zig build test --summary all'
    'check_tests'
    'zig build test-shipped --summary all'
    'zig build test-cli --summary all'
    'zig build test-cli -Darch=x86_64 --summary all'
    'check_bench'
    # Short budget locally; no other step fuzzes the untrusted-input parsers. CI
    # raises it through ZINE_FUZZ_SECONDS, which the function below reads, so
    # the command stays in this file.
    'fuzz'
)

# The gate and CI have to run the same steps. .github/workflows/ci.yml names
# them one per CI step, so a failure names the target that broke, and that is a
# second list to keep. This compares the two in both directions: a step missing
# from the workflow would never run in CI, a workflow line may only name a step
# the gate has, and a duplicated name in step_names would make the gate's own
# count wrong. AGENTS.md asks for a new gate to land in both files.
check_ci() {
    local workflow=.github/workflows/ci.yml name missing=() seen_names=()
    if [[ ! -f "$workflow" ]]; then
        printf 'check_ci: %s is missing, so the gate cannot be matched against CI\n' "$workflow" >&2
        return 1
    fi
    for name in "${step_names[@]}"; do
        local dup=0 other
        for other in "${seen_names[@]:-}"; do
            [[ -n "$other" && "$other" == "$name" ]] && dup=1
        done
        if ((dup)); then
            printf 'check_ci: %s is named twice in step_names below, so the gate would run it twice and count it once\n' "$name" >&2
            return 1
        fi
        seen_names+=("$name")
        # Anchored at the end of the line: a step named by prefix, or named in
        # a comment, does not run it.
        grep -qE "^ *run: bash tests/check\.sh $name\$" "$workflow" || missing+=("$name")
    done
    if ((${#missing[@]} > 0)); then
        printf 'check_ci: the gate runs these steps and CI never invokes them: %s\n' "${missing[*]}" >&2
        printf 'add one "run: bash tests/check.sh <step>" line per step to %s\n' "$workflow" >&2
        return 1
    fi
    # The other direction: every step the workflow invokes must be a step the
    # gate runs.
    local ci_names=() extra=()
    while IFS= read -r name; do
        [[ -n "$name" ]] && ci_names+=("$name")
    done < <(sed -n 's/^ *run: bash tests\/check\.sh \([A-Za-z0-9_-]*\)$/\1/p' "$workflow")
    for name in "${ci_names[@]:-}"; do
        [[ -n "$name" ]] || continue
        local known=0
        for other in "${step_names[@]}"; do
            [[ "$other" == "$name" ]] && known=1
        done
        ((known)) || extra+=("$name")
    done
    if ((${#extra[@]} > 0)); then
        printf 'check_ci: CI invokes these steps the gate does not run: %s\n' "${extra[*]}" >&2
        printf 'add them to step_names/step_commands below, or remove the lines from %s\n' "$workflow" >&2
        return 1
    fi
    printf 'check_ci: CI invokes all %d gate steps\n' "${#step_names[@]}"
}

# Every tracked script, wherever it lives, must stay shellcheck-clean. The
# NUL-delimited read keeps paths with spaces intact, and the array keeps
# the argument list off xargs, whose -r is a GNU extension BSD xargs rejects.
#
# The workflow's inline `run: |` blocks are shell too, and the apt install
# among them runs under sudo, so they are extracted and checked here as file
# scripts. Only block scalars are extracted; a one-line `run: bash
# tests/check.sh ...` carries no logic to check.
check_shell() {
    local scripts=() script
    while IFS= read -r -d '' script; do
        scripts+=("$script")
    done < <(git ls-files -z '*.sh')
    if ((${#scripts[@]} == 0)); then
        printf 'check_shell: no tracked shell scripts found, so nothing was checked\n' >&2
        return 1
    fi
    # The gate runs each step inside `if ! ...`, which suspends errexit for
    # the whole body, so the status is collected and returned, as in the
    # workflow block loop below.
    local status=0
    # --severity=style is also the .shellcheckrc severity; passing it here keeps the
    # gate strict even where an ambient rc (or `--norc` in a wrapper) would drop
    # style findings to warnings.
    shellcheck -x --severity=style "${scripts[@]}" || status=1
    # Mode guard: a command that times, benchmarks or profiles must name the
    # optimized mode, or its figures come from a safe or debug build. Lines
    # using the benchmark/profile vocabulary are required to carry
    # -Doptimize=fast (the mode tests/benchmark.sh selects for every
    # timed build); the gate's own debug/safe builds never use that vocabulary,
    # so there is no allowlist. A build line that merely mentions the word in a
    # comment or echo is not a timing command, so only lines invoking `zig
    # build` are checked.
    local timing_line
    for script in "${scripts[@]}"; do
        # tests/check.sh holds the pattern text itself; its own lines
        # name the mode they require rather than taking a timing, so
        # the guard lines are excluded by their check_shell prefix.
        while IFS= read -r timing_line; do
            case "$timing_line" in
                *"check_shell: %s times/profiles"*) continue ;;
                *) ;;
            esac
            printf 'check_shell: %s times/profiles without the optimized mode: %s\n' "$script" "$timing_line" >&2
            status=1
        done < <(grep -E 'zig build' "$script" 2>/dev/null | grep -Ei 'benchmark|profile|timing' | grep -v -- '-Doptimize=' || true)
    done
    # Blocks land under the gitignored .scratch/ and are removed on return,
    # so the check leaves nothing in the work tree.
    local workflow=.github/workflows/ci.yml objdir=".scratch/workflow-shell"
    mkdir -p "$objdir"
    rm -f "$objdir"/*.sh
    # awk strips the block indent (the run: line's indent plus two) and
    # numbers each file, so a finding names its step. POSIX awk: no gawk
    # extensions, so the gate runs on mawk and BSD awk too.
    awk '
        BEGIN { b = 0; indent = -1 }
        /^ *run: \|[ \t]*$/ {
            b++
            match($0, /^ */); indent = RLENGTH + 2; next
        }
        indent >= 0 {
            line = $0
            file = dir "/block-" b ".sh"
            if (line ~ /^[ \t]*$/) { print line > file; next }
            match(line, /^ */)
            if (RLENGTH >= indent) { print substr(line, indent + 1) > file; next }
            indent = -1
        }
        END { print b > (dir "/count") }
    ' dir="$objdir" "$workflow"
    local count block found=0
    count=$(cat "$objdir/count")
    if ((count == 0)); then
        printf 'check_shell: no inline run blocks found in %s, so the workflow shell was not checked\n' "$workflow" >&2
        rm -f "$objdir"/*.sh "$objdir/count"
        return 1
    fi
    for block in "$objdir"/block-*.sh; do
        [[ -f "$block" ]] || continue
        found=$((found + 1))
        # GITHUB_OUTPUT, GITHUB_STEP_SUMMARY and RUNNER_OS are provided by
        # the runner, not the script, so they are declared in the checked
        # preamble. Excluding SC2154 would let a misspelled runner variable
        # pass. GitHub `${{ ... }}` expressions are substituted
        # by the runner before bash sees the block, so the checked copy
        # replaces each one with a placeholder variable expansion: a
        # literal `${{ steps.x.outputs.y }}` is not shell, and shellcheck's
        # SC2296 on it would fail every block that reads a step output.
        # A variable (not a literal word) also keeps a constant comparison
        # from tripping SC2050 on the checked copy.
        # shellcheck disable=SC2016  # the ${...:-} text goes into the checked file verbatim, not expanded here
        printf '#!/usr/bin/env bash\nset -euo pipefail\ngithub_expr=${github_expr:-}\nGITHUB_OUTPUT=${GITHUB_OUTPUT:-}\nGITHUB_PATH=${GITHUB_PATH:-}\nGITHUB_STEP_SUMMARY=${GITHUB_STEP_SUMMARY:-}\nRUNNER_OS=${RUNNER_OS:-}\n' | cat - "$block" | sed 's/\${{[^}]*}}/${github_expr}/g' >"$block.checked"
        shellcheck -x --severity=style "$block.checked" || status=1
        rm -f "$block.checked"
    done
    if ((found != count)); then
        printf 'check_shell: extracted %d of %d workflow run blocks from %s\n' "$found" "$count" "$workflow" >&2
        status=1
    fi
    rm -f "$objdir"/*.sh "$objdir/count"
    rmdir "$objdir" 2>/dev/null || true
    ((status == 0)) || return 1
    printf 'check_shell: %d tracked script(s) and %d workflow run block(s) clean\n' "${#scripts[@]}" "$count"
}

# Nothing else in the gate analyzes the tracked C sources: the Zig build never
# sees them (the benchmark sources under tests/ are compiled by benchmark.sh,
# not by `zig build`). Every tracked C source is enumerated repo-wide, so a C
# file added outside tests/ is analyzed too. `zig cc` is the analyzer, because
# it is a required tool pinned to the version CI installs, and its warnings are
# errors here. Only compilation runs, so the objects land in the gitignored
# .scratch/ instead of the repo root.
#
# src/gui/fltk_bridge.cpp is absent: it is C++ and needs the FLTK 1.4 headers,
# so check_cxx below covers it.
check_c() {
    local objdir=".scratch/c-check"
    mkdir -p "$objdir"
    # -Weverything is the whole clang set, and every tracked source compiles
    # clean under it with these suppressions. -Wunsafe-buffer-usage flags the
    # pointer arithmetic both benchmark loops are written as; drop its
    # suppression only with those loops. Drop a suppression when its findings
    # are fixed, not before. -Wno-gcc-install-dir-libstdcxx is not about a
    # source: clang's driver prints a notice about which host GCC directory it
    # would prefer (both 13 and 14 are installed on some hosts), and -Werror
    # makes that notice fail before any source is read.
    local flags=(
        -std=c99
        -Werror -Weverything -Wno-gcc-install-dir-libstdcxx
        -Wno-unsafe-buffer-usage
    )
    # The gate runs each step inside `if ! ...`, which suspends errexit for the
    # whole body, so a compile that fails does not stop the loop. The status is
    # collected and returned here.
    local src status=0 count=0
    while IFS= read -r src; do
        count=$((count + 1))
        zig cc -c -o "$objdir/$(basename "$src").o" "${flags[@]}" "$src" || status=1
    done < <(git ls-files '*.c' ':!tests/cpubench_win32.c')
    if ((count == 0)); then
        printf 'check_c: no tracked C sources found, so nothing was checked\n' >&2
        return 1
    fi
    zig cc -c -o "$objdir/cpubench_win32.o" -target x86-windows-gnu \
        "${flags[@]}" \
        tests/cpubench_win32.c || status=1
    # fltk_bridge.h is the one tracked header. zig's translate-c consumes it as
    # C, without warning flags, and the bridge as C++ (check_cxx below), so
    # compile it here as a C translation unit under the same flag set. The
    # staged TU is regenerated each run under .scratch/. A missing header is a
    # failure by name: the file is tracked, and build.zig names it as the
    # translate-c root.
    if [[ -f src/gui/fltk_bridge.h ]]; then
        printf '#include "fltk_bridge.h"\n' >"$objdir/fltk_bridge_hdr.c"
        zig cc -c -o "$objdir/fltk_bridge_hdr.o" "${flags[@]}" -Isrc/gui "$objdir/fltk_bridge_hdr.c" || status=1
    else
        printf 'check_c: src/gui/fltk_bridge.h is missing, so its C face was not checked\n' >&2
        status=1
    fi
    return "$status"
}

# src/gui/fltk_bridge.cpp is the one tracked C++ source, and the Zig build
# only reaches it under `zig build -Darch=x86_64 -Dfltk`, so nothing else in the
# gate analyzes it. `zig build check-cxx` compiles the file alone with the flags
# build.zig gives the -Dfltk executable, so the include paths and the warning
# set stay defined once, in build.zig. It links nothing: the FLTK executable
# also needs X11, Xft and fontconfig, and the gate should not need a display
# stack for one file's warnings. The FLTK development headers are
# the only requirement, CI installs them, and build.zig names the packages when
# it finds them in neither the Arch nor the Debian layout.
check_cxx() {
    zig build check-cxx --summary all
}

# src/gui/app.js and src/gui/dialogs.js are embedded into the wasm artifact and
# served to a browser, so a syntax error in either ships as a page that does not
# run. Nothing else in the gate reads them: the Zig build only carries the
# bytes, and the CLI suites drive the emulator, not the Web UI.
# tests/scripts/check_web.ts parses every tracked *.js file, and the inline
# <script> blocks in tracked HTML (tests/gui_file_dialog.html carries its
# harness inline), with the built-in Transpiler of the bun version .bun-version
# pins. The vendored VanJS bundle is checked with the rest: it is a local
# repackaging, not an upstream artifact.
check_web() {
    bun tests/scripts/check_web.ts
}

# Secondary scripts and data files the main gate steps do not reach:
# tracked TypeScript helpers (*.ts), YAML workflows/dependabot, menu JSON,
# registry TOML, GUI/docs SVGs, tracked HTML tag balance, and shipped CSS
# brace balance. Everything runs via tests/scripts/check_scripts.ts on the
# pinned bun binary using Bun built-ins with zero external packages.
check_scripts() {
    bun tests/scripts/check_scripts.ts
}

# A test block only runs when src/test_root.zig reaches its file, directly or
# through another import, so a new test file nobody imports compiles clean and
# runs nowhere. This walks the static @import graph from the test root and fails
# on every tracked source holding a test declaration that walk does not reach,
# and on every test-bearing source not named directly in the root, since
# transitive reach can vanish with one import refactor. Every spelling counts:
# `test "name" {`, anonymous `test {`, and `test decl {`. An unreadable file
# fails by name rather than counting as test-free. The walk follows every
# literal import textually, including conditional ones (runner.zig's `if
# (embed_stubs) @import(...) else void`), so it can over-count
# reachability: a test-bearing file reached only transitively is named in the
# output so it gets its own direct import in src/test_root.zig, which is what
# guarantees the test binary pulls it in.
check_tests() {
    local root=src/test_root.zig decl='^[[:space:]]*test([[:space:]]+("[^"]*"|[A-Za-z_][A-Za-z0-9_.]*))?[[:space:]]*\{'
    if [[ ! -f "$root" ]]; then
        printf 'check_tests: %s is missing, so no test collection can be checked\n' "$root" >&2
        return 1
    fi
    # BFS over literal relative imports, normalizing "." and ".." segments
    # textually: the paths are repo-relative and never symlinked here.
    local -A seen=() direct=()
    local -a queue=("$root")
    seen["$root"]=1
    # The root's own imports are the direct ones: a test-bearing file named
    # there runs however the importing modules are refactored, while one
    # reached only transitively depends on every edge of that chain.
    # Collapse "." and ".." segments of a repo-relative import path:
    # a ".." pops the last kept segment (a leading ".." that would leave
    # the tree is kept); "." and empty segments drop.
    normalize_path() {
        local seg last
        local -a parts=() out=()
        local IFS='/'
        read -ra parts <<<"$1"
        for seg in "${parts[@]}"; do
            [[ -z "$seg" || "$seg" == "." ]] && continue
            if [[ "$seg" == ".." ]]; then
                if ((${#out[@]} > 0)) && [[ "${out[-1]}" != ".." ]]; then
                    last=$((${#out[@]} - 1))
                    unset "out[$last]"
                else
                    out+=("..")
                fi
            else
                out+=("$seg")
            fi
        done
        printf '%s' "${out[*]}"
    }
    while IFS= read -r imp; do
        local dtarget
        dtarget=$(normalize_path "src/$imp")
        direct["$dtarget"]=1
    done < <(grep -oE '@import\("[^"]+"\)' "$root" 2>/dev/null | sed 's/^@import("//; s/")$//' || true)
    local head=0 file dir imp target walk_status=0
    while ((head < ${#queue[@]})); do
        file="${queue[head]}"
        head=$((head + 1))
        # Fail by name when the walk cannot read a queued file: grep's failure
        # is swallowed below, and the files only it imports would drop out of
        # the reached set.
        if [[ ! -f "$file" ]]; then
            printf 'check_tests: %s is imported but missing or unreadable, so tests only it imports were not checked\n' "$file" >&2
            walk_status=1
            continue
        fi
        dir=$(dirname "$file")
        while IFS= read -r imp; do
            target=$(normalize_path "$dir/$imp")
            [[ "$target" == *".zig" ]] || continue
            if [[ -z "${seen[$target]:-}" ]]; then
                seen["$target"]=1
                queue+=("$target")
            fi
        done < <(grep -oE '@import\("[^"]+"\)' "$file" 2>/dev/null | sed 's/^@import("//; s/")$//' || true)
    done
    local status=$walk_status total=0 orphans=0 src
    while IFS= read -r -d '' src; do
        # grep exits 2 on an unreadable file, 1 on no match: only the first
        # is a file this check could not read at all, and it must not pass
        # as test-free.
        local grep_status=0
        grep -qE "$decl" "$src" 2>/dev/null || grep_status=$?
        if ((grep_status == 2)); then
            printf 'check_tests: %s cannot be read, so its tests were not checked\n' "$src" >&2
            orphans=$((orphans + 1))
            status=1
            continue
        fi
        ((grep_status == 0)) || continue
        total=$((total + 1))
        if [[ -z "${seen[$src]:-}" ]]; then
            printf 'check_tests: %s declares tests no import from %s reaches\n' "$src" "$root" >&2
            orphans=$((orphans + 1))
            status=1
        elif [[ -z "${direct[$src]:-}" ]]; then
            printf 'check_tests: %s is reached only transitively; name it directly in %s so its tests cannot vanish with an import refactor\n' "$src" "$root" >&2
            orphans=$((orphans + 1))
            status=1
        fi
    done < <({ git ls-files -z 'src/'; git ls-files -z --others --exclude-standard 'src/'; } | sort -zu)
    if ((total == 0)); then
        printf 'check_tests: no tracked source declares a test, so nothing was checked\n' >&2
        return 1
    fi
    # Use the binary selected by this build. Cache timestamps also include
    # filtered tests and can be newer than the cached full suite.
    local test_bin="$PWD/.scratch/check-tests-bin/test"
    if ! zig build test-binary --prefix "${test_bin%/*}" --summary all; then
        return 1
    fi
    if [[ ! -x "$test_bin" ]]; then
        printf 'check_tests: missing test binary %s\n' "$test_bin" >&2
        return 1
    fi
    {
        local declared_file=".scratch/check-tests-declared"
        mkdir -p .scratch
        rm -f "$declared_file"
        local tsrc tname absent=0
        while IFS= read -r -d '' tsrc; do
            # Named tests only: anonymous and decl-style tests have no
            # stable name string to look up (the compiler numbers them).
            # The binary holds the decoded name: a Zig `\\` in the source is
            # one backslash there, so decode it before the lookup.
            while IFS= read -r tname; do
                [[ -n "$tname" ]] || continue
                printf '%s\n' "$tname" >>"$declared_file"
            done < <(grep -oE '^[[:space:]]*test[[:space:]]+"[^"]+"' "$tsrc" 2>/dev/null | sed 's/^[[:space:]]*test[[:space:]]*"//; s/"$//; s/\\\\/\\/g' || true)
        done < <(git ls-files -z 'src/')
        if [[ -f "$declared_file" ]]; then
            local declared_count
            declared_count=$(wc -l <"$declared_file" | tr -d ' ')
            if ((declared_count == 0)); then
                printf 'check_tests: no named test declarations found, so collection cannot be checked\n' >&2
                status=1
            else
                local collected_file=".scratch/check-tests-collected"
                # -e S keeps UTF-8 bytes; plain strings splits a name at the first
                # non-ASCII byte (a `→` in a test name read as absent).
                strings -e S "$test_bin" >"$collected_file" || return 1
                while IFS= read -r tname; do
                    if ! grep -qF -- "$tname" "$collected_file"; then
                        printf 'check_tests: test %s is declared but absent from collected test binary %s\n' "$tname" "$test_bin" >&2
                        absent=$((absent + 1))
                        status=1
                    fi
                done <"$declared_file"
                if ((absent > 0)); then
                    printf 'check_tests: %d declared test(s) absent from %s\n' "$absent" "$test_bin" >&2
                fi
                rm -f "$collected_file"
            fi
        fi
        rm -f "$declared_file"
    }
    ((status == 0)) || return 1
    printf 'check_tests: all %d test-bearing source(s) are reached from %s\n' "$total" "$root"
}

# Validates the shipped SBOM. build.zig re-checks the pins it transcribes at
# configure, but a malformed document (invalid JSON, a dependency ref no
# component carries, a licenseFile the install never ships, a component with no
# license) would still install. This parses the generated document,
# resolves every dependsOn ref, and cross-checks each pinned component against
# the manifest it transcribes (build.zig.zon for zig-toml, the vendored bytes
# for VanJS). When the host carries
# the -Dhost/-Dfltk headers it also builds those inventories and requires
# the system component to carry the exact version the header declares, the
# same rule build.zig enforces at configure; a host without them skips only
# that branch, never the default inventory. Each skipped branch says so by name
# below.
check_sbom() {
    local status=0
    zig build sbom --summary all || status=1
    if ((status != 0)); then
        printf 'check_sbom: zig build sbom failed, so the inventory was not checked\n' >&2
        return 1
    fi
    local sbom=zig-out/share/zine/sbom/zine.cdx.json
    if [[ ! -f "$sbom" ]]; then
        printf 'check_sbom: %s was not written, so the inventory was not checked\n' "$sbom" >&2
        return 1
    fi
    bun tests/scripts/check_sbom.ts "$sbom" || status=1
    if [[ -f /usr/include/wasmer.h ]]; then
        zig build sbom -Dhost=true -p .scratch/sbom-host --summary all || status=1
        local host_sbom=.scratch/sbom-host/share/zine/sbom/zine.cdx.json
        bun tests/scripts/check_sbom.ts --wasmer "$host_sbom" || status=1
    else
        # Name the skipped branch in the durable step summary as well as the
        # log, so a run page shows the -Dhost entry was never checked.
        printf 'check_sbom: skipped: /usr/include/wasmer.h not present, so the -Dhost wasmer entry was not checked\n'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'check_sbom: skipped: /usr/include/wasmer.h not present, so the -Dhost wasmer entry was not checked\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    local fltk_header=""
    local fltk_candidates=()
    if [[ "$(uname -s)" == "Darwin" ]]; then
        fltk_candidates=(
            /opt/homebrew/opt/fltk/include/FL/Enumerations.H
            /usr/local/opt/fltk/include/FL/Enumerations.H
            /opt/homebrew/include/FL/Enumerations.H
            /usr/local/include/FL/Enumerations.H
            /opt/local/include/FL/Enumerations.H
        )
    else
        fltk_candidates=(
            /usr/local/include/FL/Enumerations.H
            /usr/include/FL/Enumerations.H
        )
    fi
    local candidate
    for candidate in "${fltk_candidates[@]}"; do
        if [[ -f "$candidate" ]]; then
            fltk_header="$candidate"
            break
        fi
    done
    if [[ -n "$fltk_header" ]]; then
        if [[ "$(uname -s)" == "Darwin" ]]; then
            zig build sbom -Dfltk=true -p .scratch/sbom-fltk --summary all || status=1
        else
            zig build sbom -Darch=x86_64 -Dfltk=true -p .scratch/sbom-fltk --summary all || status=1
        fi
        local fltk_sbom=.scratch/sbom-fltk/share/zine/sbom/zine.cdx.json
        bun tests/scripts/check_sbom.ts --fltk "$fltk_sbom" "$fltk_header" || status=1
    else
        printf 'check_sbom: skipped: no FLTK Enumerations.H under /usr/include, so the -Dfltk entry was not checked\n'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'check_sbom: skipped: no FLTK Enumerations.H under /usr/include, so the -Dfltk entry was not checked\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    ((status == 0)) || return 1
}

# The link properties the shipped native executables can carry, read out of the
# linked artifact. The rest of the usual hardening set is unavailable here: the
# images load at a fixed 0x70000000 so the low addresses stay free for guest
# PEs, which rules out PIE; a static binary has no dynamic relocations, so RELRO
# and BIND_NOW have nothing to protect; and Zig's stack protector requires libc,
# whose dynamic loader would give up the self-contained static artifact. What is
# left is a non-executable stack and a static link, so an INTERP segment here
# means the link changed.
#
# Both native targets are built first so the step stands alone; in the gate the
# two build steps above already produced them and this is a cache hit.
#
# The gate runs a step inside `if ! ...`, which suspends errexit for the whole
# body, so after a failed build it would check whatever binaries the previous
# step left in zig-out. The status is collected here instead, and the function
# returns before it reads a file.
hardening() {
    local status=0
    zig build --summary all || status=1
    zig build -Darch=x86_64 --summary all || status=1
    zig build -Darch=aarch64 -Dos=linux --summary all || status=1
    if ((status != 0)); then
        printf 'hardening: a build failed, so the linked artifacts were not checked\n' >&2
        return 1
    fi
    local binary headers stack_flags
    for binary in zig-out/bin/zine.x86 zig-out/bin/zine.x86_64 zig-out/bin/zine.aarch64-linux; do
        # A missing file is its own failure: on readelf's empty output the
        # checks would report unstated stack permissions.
        if [[ ! -f "$binary" ]]; then
            printf '%s was not installed, so the link was not checked\n' "$binary" >&2
            return 1
        fi
        headers=$(readelf -lW "$binary")
        if grep -q ' INTERP ' <<<"$headers"; then
            printf '%s requests a dynamic loader; the shipped image must stay static\n' "$binary" >&2
            return 1
        fi
        stack_flags=$(awk '$1 == "GNU_STACK" { print $7 }' <<<"$headers")
        if [[ -z "$stack_flags" ]]; then
            printf '%s has no GNU_STACK header, so its stack permissions are unstated\n' "$binary" >&2
            return 1
        fi
        if [[ "$stack_flags" == *E* ]]; then
            printf '%s has an executable stack (GNU_STACK %s)\n' "$binary" "$stack_flags" >&2
            return 1
        fi
    done
    # zine-host is the one shipped artifact Zig's linker does not produce
    # (cc links it), so the native-exe checks above say nothing about it.
    # It is built only when Wasmer is present; when the install produced
    # it, check the hardening its cc link names (PIE, full RELRO, BIND_NOW,
    # non-exec stack). The stack canaries Zig emits for the object come
    # from the module flag, which no readelf header states, so they are
    # not asserted here.
    if [[ -f zig-out/bin/zine-host ]]; then
        local host_headers host_type host_stack host_bind
        host_headers=$(readelf -lW zig-out/bin/zine-host)
        host_type=$(readelf -hW zig-out/bin/zine-host | awk '/^  Type:/ { print $2 }')
        if [[ "$host_type" != "DYN" ]]; then
            printf 'zig-out/bin/zine-host is not a PIE (ELF type %s), so ASLR does not apply\n' "$host_type" >&2
            return 1
        fi
        if ! grep -q ' GNU_RELRO ' <<<"$host_headers"; then
            printf 'zig-out/bin/zine-host has no GNU_RELRO segment\n' >&2
            return 1
        fi
        host_stack=$(awk '$1 == "GNU_STACK" { print $7 }' <<<"$host_headers")
        if [[ -z "$host_stack" || "$host_stack" == *E* ]]; then
            printf 'zig-out/bin/zine-host has an executable or unstated stack (GNU_STACK %s)\n' "$host_stack" >&2
            return 1
        fi
        host_bind=$(readelf -dW zig-out/bin/zine-host | grep -c 'BIND_NOW' || true)
        if [[ "$host_bind" -eq 0 ]]; then
            printf 'zig-out/bin/zine-host was linked without BIND_NOW (partial RELRO)\n' >&2
            return 1
        fi
        printf 'hardening: zine-host is a PIE with full RELRO and a non-executable stack\n'
    else
        # This step builds without -Dhost, so a plain gate run never produces
        # zine-host and does not check its cc-link hardening. Name the skip in
        # the log and the durable summary, as check_sbom does.
        printf 'hardening: skipped: zig-out/bin/zine-host not present (this step builds without -Dhost), so its PIE/RELRO/BIND_NOW/non-exec-stack properties were not checked\n'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'hardening: skipped: zig-out/bin/zine-host not present (this step builds without -Dhost), so its PIE/RELRO/BIND_NOW/non-exec-stack properties were not checked\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    printf 'hardening: all native Linux executables are static with a non-executable stack\n'
}

# tests/benchmark.sh decides what a mode's lines mean (rank tag, case order,
# wall floor, A/A spread); this step checks those verdicts. It runs only the
# host pair at a 200 ms guest budget: no zine build, no wasm, no wine. The
# verdicts of modes 3-8 rest on the same run().
#
# Sixteen verdicts, all but the first against a constructed wrong run:
#   1. unchanged host binary twice (A/A): accepted, and the A/A line
#      says the pair agreed. Mode 2's 32-bit binary cannot build
#      everywhere, so only mode 1 must appear; a missing 32-bit
#      compiler SKIPs that mode inside benchmark.sh and is not a
#      failure here.
#   2. the same binary prebuilt with a different rank (a stale or
#      foreign binary at a supplied path): refused; the script exits 1 and
#      prints no "Benchmark complete." success banner.
#   3. a binary printing the right tagged lines instantly, far under
#      the guest budget its rates claim (a doubled sample in the only
#      form exact on any machine): refused as INCONCLUSIVE: exit 1
#      and an INCONCLUSIVE line, no success banner.
#   4. a stateful binary whose second A/A run prints rates 1000x the
#      first (a planted spread past the noise floor): the pair must
#      be INCONCLUSIVE, not "agree within 2x". Case 1 alone cannot tell a
#      working comparison from one that never compares.
#   5. slow binaries whose tagged lines carry no number, or a zero
#      rate: refused by name. A printed 0 is a run that did no counted work, so
#      identical zero runs must not read as A/A agreement either.
#   6. a leading-zero budget (08): normalised to decimal, not an octal
#      arithmetic error.
#   7. a forged line carrying a positive integer beside a negative
#      printed rate ("999 -50 Kops/s"): refused, because the rate is
#      the token immediately before the unit and exactly one integer token may
#      appear on the line.
#   8. every mode skipped (no compiler, no zine, no guest PE):
#      refused with exit 1 and no success banner.
#   9. a binary whose tag has this run's rank as a prefix
#      ("benchgate-extra" for rank "benchgate"): refused, because the rank must
#      be the whole token.
#  10. a binary replaced during its own single run (ROUNDS=1, the
#      default the A/A path uses): refused INCONCLUSIVE, because the header's
#      fingerprint names other bytes than the ones that gave the rates.
#  11. an even-round median with no python3 on PATH: the exact (a+b)/2, not the
#      lower middle value.
#  12. a binary that replaces itself with different bytes (equal
#      printed rates) on its first A/A invocation: refused as
#      INCONCLUSIVE, because the two "identical" runs executed different builds.
#  13. a leading-zero all-zero budget (00): refused by name before any mode
#      runs.
#  14. pooled rounds whose per-round extraction does not find the
#      four rates run_once() accepted: refused by name.
#  15. an all-zero host budget ("000"): refused by name.
#  16. an inherited tracing variable (ZINE_TRACE, set but empty):
#      refused by name before any mode runs.
# The scratch binaries are built here and handed to benchmark.sh by
# path; benchmark.sh preserves supplied binaries, so its run() judges the
# prebuilt ranks.
check_bench() {
    local scratch=".scratch/bench-check"
    mkdir -p "$scratch"
    local status=0
    # The host binaries are built here, with known ranks, and handed to
    # benchmark.sh by path (which preserves supplied binaries). Fail by name if
    # neither zig cc nor cc can build them.
    if ! zig cc -O2 -std=c99 -static -DBENCH_RANK=\""benchgate\"" -o "$scratch/host64" tests/cpubench_int.c 2>/dev/null; then
        if ! cc -O2 -std=c99 -static -DBENCH_RANK=\""benchgate\"" -o "$scratch/host64" tests/cpubench_int.c 2>/dev/null; then
            printf 'check_bench: no C compiler can build the host benchmark\n' >&2
            return 1
        fi
    fi
    if ! zig cc -O2 -std=c99 -static -DBENCH_RANK=\""stale-rank\"" -o "$scratch/stale64" tests/cpubench_int.c 2>/dev/null; then
        if ! cc -O2 -std=c99 -static -DBENCH_RANK=\""stale-rank\"" -o "$scratch/stale64" tests/cpubench_int.c 2>/dev/null; then
            printf 'check_bench: no C compiler can build the stale-rank benchmark\n' >&2
            return 1
        fi
    fi
    # 1. Unchanged binary, twice: accepted with the A/A pair.
    printf 'check_bench: unchanged host binary twice (A/A)\n'
    if ! env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/host64" \
        ZINE_BENCH_DIR="$scratch/aa" bash tests/benchmark.sh >"$scratch/aa.log" 2>&1; then
        printf 'check_bench: unchanged host run was refused; log follows\n' >&2
        cat "$scratch/aa.log" >&2
        status=1
    elif ! grep -qF 'A/A: two identical runs agree' "$scratch/aa.log"; then
        printf 'check_bench: unchanged host run accepted but lines its A/A agreement nowhere; log follows\n' >&2
        cat "$scratch/aa.log" >&2
        status=1
    fi
    # 2. Prebuilt with a foreign rank: refused, exit 1, no success banner.
    printf 'check_bench: foreign-rank binary must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/stale64" \
        ZINE_BENCH_DIR="$scratch/stale" bash tests/benchmark.sh >"$scratch/stale.log" 2>&1; then
        printf 'check_bench: foreign-rank run was accepted; log follows\n' >&2
        cat "$scratch/stale.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/stale.log"; then
        printf 'check_bench: foreign-rank run refused but still printed a success banner\n' >&2
        status=1
    elif ! grep -qF 'carry no <benchgate> tag' "$scratch/stale.log"; then
        printf 'check_bench: foreign-rank run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/stale.log" >&2
        status=1
    fi
    # 3. A binary that prints the right tagged lines instantly, far
    # under the guest budget it claims: INCONCLUSIVE (wall floor).
    # A sleep-based fake would flake with the clock it tests.
    printf '#!/bin/sh\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\n' > "$scratch/fake64"
    chmod +x "$scratch/fake64"
    printf 'check_bench: instant tagged lines must be inconclusive\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/fake64" \
        ZINE_BENCH_DIR="$scratch/slow" bash tests/benchmark.sh >"$scratch/slow.log" 2>&1; then
        printf 'check_bench: doubled-budget run was accepted; log follows\n' >&2
        cat "$scratch/slow.log" >&2
        status=1
    elif ! grep -qF 'INCONCLUSIVE:' "$scratch/slow.log"; then
        printf 'check_bench: doubled-budget run refused but not named INCONCLUSIVE; log follows\n' >&2
        cat "$scratch/slow.log" >&2
        status=1
    fi
    # 4. Stateful binary: first A/A run prints 100, the identical
    # second run prints 100000. It sleeps past the 800 ms wall floor
    # (4 x 200 ms guest) so only the A/A comparison can refuse it.
    # The invocation counter lives in the scratch dir, which
    # benchmark.sh's cleanup never removes (it unlinks named files).
    # shellcheck disable=SC2016  # the $c/$n text goes into the fake binary verbatim, expanded only when it runs
    printf '#!/bin/sh\nc="%s/stateful-count"\nn=0\n[ -f "$c" ] && n=$(cat "$c")\nn=$((n + 1))\necho "$n" > "$c"\nsleep 1\nif [ "$n" = "1" ]; then r=100; else r=100000; fi\nprintf "1. Integer Arithmetic... %%s Kops/s benchgate\\n2. Memory Bandwidth...   %%s MB/s benchgate\\n3. String Operations...  %%s Kops/s benchgate\\n4. Sieve (primes)...     %%s iterations/sec benchgate\\n" "$r" "$r" "$r" "$r"\n' "$scratch" > "$scratch/stateful64"
    chmod +x "$scratch/stateful64"
    printf 'check_bench: A/A pair spread 1000x must be inconclusive\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/stateful64" \
        ZINE_BENCH_DIR="$scratch/spread" bash tests/benchmark.sh >"$scratch/spread.log" 2>&1; then
        printf 'check_bench: 1000x-spread A/A pair was accepted; log follows\n' >&2
        cat "$scratch/spread.log" >&2
        status=1
    elif ! grep -qF 'A/A identical runs spread beyond 2x' "$scratch/spread.log"; then
        printf 'check_bench: 1000x-spread A/A pair refused but not named as a spread; log follows\n' >&2
        cat "$scratch/spread.log" >&2
        status=1
    fi
    # 5. Slow tagged lines with no numeric rate (abc...) or a zero
    # rate: the unit words and tag are right and the wall floor is
    # met (sleep 1 covers the 800ms budget), so only the numeric
    # refusal can catch them. Both must exit 1, name the numeric
    # refusal, and print no success banner.
    for variant in nodigits zero; do
        if [[ $variant == nodigits ]]; then
            printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... abc Kops/s benchgate\\n2. Memory Bandwidth...   xyz MB/s benchgate\\n3. String Operations...  def Kops/s benchgate\\n4. Sieve (primes)...     ghi iterations/sec benchgate\\n"\n' > "$scratch/bad64"
        else
            printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... 0 Kops/s benchgate\\n2. Memory Bandwidth...   0 MB/s benchgate\\n3. String Operations...  0 Kops/s benchgate\\n4. Sieve (primes)...     0 iterations/sec benchgate\\n"\n' > "$scratch/bad64"
        fi
        chmod +x "$scratch/bad64"
        printf 'check_bench: slow %s tagged lines must be refused\n' "$variant"
        if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
            ZINE_BENCH_LINUX64="$scratch/bad64" \
            ZINE_BENCH_DIR="$scratch/bad-$variant" bash tests/benchmark.sh >"$scratch/bad-$variant.log" 2>&1; then
            printf 'check_bench: %s tagged run was accepted; log follows\n' "$variant" >&2
            cat "$scratch/bad-$variant.log" >&2
            status=1
        elif grep -qF 'Benchmark complete.' "$scratch/bad-$variant.log"; then
            printf 'check_bench: %s tagged run refused but still printed a success banner\n' "$variant" >&2
            status=1
        elif ! grep -qF 'four positive numeric rates' "$scratch/bad-$variant.log"; then
            printf 'check_bench: %s tagged run refused for an unnamed reason; log follows\n' "$variant" >&2
            cat "$scratch/bad-$variant.log" >&2
            status=1
        fi
    done
    # 6. Leading-zero budgets are decimal, not octal: 08 must not fail in
    # positive_int arithmetic or reach the guest C parse as 08.
    printf 'check_bench: leading-zero budget must be normalised\n'
    if ! env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_MS=08 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/host64" \
        ZINE_BENCH_DIR="$scratch/octal" bash tests/benchmark.sh >"$scratch/octal.log" 2>&1; then
        printf 'check_bench: leading-zero budget run was refused; log follows\n' >&2
        cat "$scratch/octal.log" >&2
        status=1
    elif grep -qF 'value too great for base' "$scratch/octal.log"; then
        printf 'check_bench: leading-zero budget died as octal; log follows\n' >&2
        cat "$scratch/octal.log" >&2
        status=1
    fi
    # 7. Forged rates: a positive integer beside the printed negative
    # rate, slow enough to clear the wall floor. Only the strict
    # one-token-before-the-unit parse can refuse it, and it must do so by name
    # with no success banner and no A/A agreement line.
    printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... 999 -50 Kops/s benchgate\\n2. Memory Bandwidth...   999 -50 MB/s benchgate\\n3. String Operations...  999 -50 Kops/s benchgate\\n4. Sieve (primes)...     999 -50 iterations/sec benchgate\\n"\n' > "$scratch/forge64"
    chmod +x "$scratch/forge64"
    printf 'check_bench: forged positive integer beside a negative rate must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/forge64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/forge" bash tests/benchmark.sh >"$scratch/forge.log" 2>&1; then
        printf 'check_bench: forged-rate run was accepted; log follows\n' >&2
        cat "$scratch/forge.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/forge.log"; then
        printf 'check_bench: forged-rate run refused but still printed a success banner\n' >&2
        status=1
    elif grep -qF 'A/A: two identical runs agree' "$scratch/forge.log"; then
        printf 'check_bench: forged-rate run still lines A/A agreement\n' >&2
        status=1
    elif ! grep -qF 'four positive numeric rates' "$scratch/forge.log"; then
        printf 'check_bench: forged-rate run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/forge.log" >&2
        status=1
    fi
    # 8. All eight modes skipped: supplied host paths that do not
    # exist and no build, so modes 1-2 skip on the missing binaries
    # and modes 3-8 on the skipped build. The run must refuse by name, exit 1,
    # and print no success banner.
    printf 'check_bench: all-modes-skipped run must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 \
        ZINE_BENCH_LINUX64="$scratch/nope64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/allskip" bash tests/benchmark.sh >"$scratch/allskip.log" 2>&1; then
        printf 'check_bench: all-skipped run was accepted; log follows\n' >&2
        cat "$scratch/allskip.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/allskip.log"; then
        printf 'check_bench: all-skipped run refused but still printed a success banner\n' >&2
        status=1
    elif ! grep -qF 'all 8 modes SKIPPED' "$scratch/allskip.log"; then
        printf 'check_bench: all-skipped run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/allskip.log" >&2
        status=1
    fi
    # 9. A tag that merely starts with this run's rank
    # ("benchgate-extra"): the rank is the whole token, so it must be refused,
    # with no A/A agreement over its rates. Slow enough to clear the wall
    # floor, so only the token-boundary check can refuse it.
    printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate-extra\\n2. Memory Bandwidth...   100 MB/s benchgate-extra\\n3. String Operations...  100 Kops/s benchgate-extra\\n4. Sieve (primes)...     100 iterations/sec benchgate-extra\\n"\n' > "$scratch/prefix64"
    chmod +x "$scratch/prefix64"
    printf 'check_bench: rank-prefix tag must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/prefix64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/prefix" bash tests/benchmark.sh >"$scratch/prefix.log" 2>&1; then
        printf 'check_bench: rank-prefix run was accepted; log follows\n' >&2
        cat "$scratch/prefix.log" >&2
        status=1
    elif grep -qF 'A/A: two identical runs agree' "$scratch/prefix.log"; then
        printf 'check_bench: rank-prefix run still lines A/A agreement\n' >&2
        status=1
    elif ! grep -qF 'carry no <benchgate> tag' "$scratch/prefix.log"; then
        printf 'check_bench: rank-prefix run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/prefix.log" >&2
        status=1
    fi
    # 10. A binary replaced by its own run (ROUNDS=1): the copy
    # lands mid-run, so the header fingerprint names the mutator, not the bytes
    # left at the end. Only a re-fingerprint after the single round can refuse
    # it, and the verdict is INCONCLUSIVE (the bytes, not the code, changed).
    # The target is read through RANK_TARGET, passed in the
    # environment rather than baked into the mutator text.
    printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\n' > "$scratch/mutate-target64"
    chmod +x "$scratch/mutate-target64"
    # shellcheck disable=SC2016  # $RANK_TARGET/$0 go into the mutator verbatim, expanded only when it runs
    printf '#!/bin/sh\nsleep 1\ncp "$RANK_TARGET" "$0"\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\n' > "$scratch/mutator64"
    chmod +x "$scratch/mutator64"
    cp "$scratch/mutator64" "$scratch/mutate-run64"
    chmod +x "$scratch/mutate-run64"
    printf 'check_bench: binary replaced mid-run must be inconclusive\n'
    if env RANK_TARGET="$scratch/mutate-target64" ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/mutate-run64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/mutate" bash tests/benchmark.sh >"$scratch/mutate.log" 2>&1; then
        printf 'check_bench: mid-run-replaced run was accepted; log follows\n' >&2
        cat "$scratch/mutate.log" >&2
        status=1
    elif grep -qF 'A/A: two identical runs agree' "$scratch/mutate.log"; then
        printf 'check_bench: mid-run-replaced run still lines A/A agreement\n' >&2
        status=1
    elif ! grep -qF 'binaries changed during the run' "$scratch/mutate.log"; then
        printf 'check_bench: mid-run-replaced run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/mutate.log" >&2
        status=1
    fi
    # 11. Even-round median with no python3: a PATH of symlinks to
    # just the tools benchmark.sh runs (python3 omitted) over a
    # two-round host run. The median line must carry the exact value with no
    # inexact flag.
    mkdir -p "$scratch/nopy"
    local nopy_tool
    for nopy_tool in env bash sh date timeout grep awk sed sort head tail paste wc tr cut cat sleep dirname basename cp rm mkdir rmdir tee ls chmod; do
        ln -sf "$(command -v "$nopy_tool")" "$scratch/nopy/$nopy_tool" 2>/dev/null || true
    done
    printf 'check_bench: python-less even median must be exact\n'
    # Cases 1 and 6 already handed $scratch/host64 to benchmark.sh
    # by path, and its cleanup unlinks supplied binaries too, so
    # rebuild it here rather than reusing a deleted path.
    if ! zig cc -O2 -std=c99 -static -DBENCH_RANK=\""benchgate\"" -o "$scratch/host64-nopy" tests/cpubench_int.c 2>/dev/null \
        && ! cc -O2 -std=c99 -static -DBENCH_RANK=\""benchgate\"" -o "$scratch/host64-nopy" tests/cpubench_int.c 2>/dev/null; then
        printf 'check_bench: no C compiler can rebuild the host benchmark for the python-less case\n' >&2
        status=1
    fi
    if ! env -i PATH="$PWD/$scratch/nopy" HOME="$PWD" ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_ROUNDS=2 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$PWD/$scratch/host64-nopy" \
        ZINE_BENCH_LINUX32="$PWD/$scratch/nope32" \
        ZINE_BENCH_DIR="$PWD/$scratch/nopyrun" PATH="$PWD/$scratch/nopy" bash tests/benchmark.sh >"$scratch/nopy.log" 2>&1; then
        printf 'check_bench: python-less rounds run was refused; log follows\n' >&2
        cat "$scratch/nopy.log" >&2
        status=1
    elif grep -qF 'inexact-no-python3' "$scratch/nopy.log"; then
        printf 'check_bench: python-less median still flagged inexact; log follows\n' >&2
        cat "$scratch/nopy.log" >&2
        status=1
    elif ! grep -qE '\[median of 2 rounds\] int=[0-9]+(\.5)? mem=' "$scratch/nopy.log"; then
        printf 'check_bench: python-less run printed no exact median; log follows\n' >&2
        cat "$scratch/nopy.log" >&2
        status=1
    fi
    # 12. A binary that swaps its own bytes on the first A/A run but
    # prints identical rates: the pair is not identical runs of one
    # build, so the agreement line must not print. The replacement prints the
    # same rates but has different bytes (an extra comment line), which only a
    # fingerprint can catch. The fake copies the replacement onto
    # $0 (its own path as invoked); the replacement does not swap
    # further, so only the cross-run fingerprint comparison (or
    # run()'s after-rounds re-fingerprint) can refuse it. The
    # counter file lives in the scratch dir like case 4's.
    printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\n' > "$scratch/swap64-v2"
    chmod +x "$scratch/swap64-v2"
    # shellcheck disable=SC2016  # $0 expands only when the fake binary runs
    printf '#!/bin/sh\nc="%s/swap-count"\nn=0\n[ -f "$c" ] && n=$(cat "$c")\nn=$((n + 1))\necho "$n" > "$c"\nsleep 1\nif [ "$n" = "1" ]; then cp "%s/swap64-v2" "$0"; chmod +x "$0"; fi\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\n' "$scratch" "$scratch" > "$scratch/swap64"
    chmod +x "$scratch/swap64"
    printf 'check_bench: self-swapping binary must be inconclusive\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/swap64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/swap" bash tests/benchmark.sh >"$scratch/swap.log" 2>&1; then
        printf 'check_bench: self-swapping run was accepted; log follows\n' >&2
        cat "$scratch/swap.log" >&2
        status=1
    elif grep -qF 'A/A: two identical runs agree' "$scratch/swap.log"; then
        printf 'check_bench: self-swapping run still lines A/A agreement over two builds\n' >&2
        cat "$scratch/swap.log" >&2
        status=1
    elif ! grep -qF 'changed between' "$scratch/swap.log"; then
        printf 'check_bench: self-swapping run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/swap.log" >&2
        status=1
    fi
    # 13. ZINE_BENCH_DURATION_MS=00: an all-zero leading-zero budget.
    # As 0 ms the host loops would run no work against a 0 ms wall floor. Refuse
    # by name before any mode runs: exit 2, the variable named, no
    # success banner.
    printf 'check_bench: all-zero leading-zero budget must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=00 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/host64" \
        ZINE_BENCH_DIR="$scratch/zero00" bash tests/benchmark.sh >"$scratch/zero00.log" 2>&1; then
        printf 'check_bench: 00-budget run was accepted; log follows\n' >&2
        cat "$scratch/zero00.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/zero00.log"; then
        printf 'check_bench: 00-budget run refused but still printed a success banner\n' >&2
        status=1
    elif ! grep -qF 'ZINE_BENCH_DURATION_MS must be a positive integer' "$scratch/zero00.log"; then
        printf 'check_bench: 00-budget run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/zero00.log" >&2
        status=1
    fi
    # 14. ROUNDS=2 over a binary whose second invocation prints an
    # extra tagged rate line: run_once() refuses that round (five
    # tagged lines are not the four cases), so the mode fails and no median is
    # printed over the one surviving round. The units-in-order check catches the
    # extra line. Slow enough (sleep 1) to clear the wall floor so only the
    # line-count refusal can fire.
    # shellcheck disable=SC2016  # $c/$n text goes into the fake binary verbatim, expanded only when it runs
    printf '#!/bin/sh\nc="%s/extra-count"\nn=0\n[ -f "$c" ] && n=$(cat "$c")\nn=$((n + 1))\necho "$n" > "$c"\nsleep 1\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\nif [ "$n" = "2" ]; then printf "5. Bonus...              100 Kops/s benchgate\\n"; fi\n' "$scratch" > "$scratch/extra64"
    chmod +x "$scratch/extra64"
    printf 'check_bench: rounds with an extra tagged line must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_ROUNDS=2 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/extra64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/extra" bash tests/benchmark.sh >"$scratch/extra.log" 2>&1; then
        printf 'check_bench: extra-line rounds run was accepted; log follows\n' >&2
        cat "$scratch/extra.log" >&2
        status=1
    elif grep -qF '[median of' "$scratch/extra.log"; then
        printf 'check_bench: extra-line rounds run still printed a pooled median\n' >&2
        cat "$scratch/extra.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/extra.log"; then
        printf 'check_bench: extra-line rounds run refused but still printed a success banner\n' >&2
        status=1
    fi
    # 15. All-zero host budget ("000"), as case 13 with another spelling. The
    # fake binary is slow enough to clear any nonzero floor, so only the budget
    # refusal itself can catch it, and it must name the variable with no success
    # banner.
    printf '#!/bin/sh\nsleep 1\nprintf "1. Integer Arithmetic... 100 Kops/s benchgate\\n2. Memory Bandwidth...   100 MB/s benchgate\\n3. String Operations...  100 Kops/s benchgate\\n4. Sieve (primes)...     100 iterations/sec benchgate\\n"\n' > "$scratch/zerohost64"
    chmod +x "$scratch/zerohost64"
    printf 'check_bench: all-zero host budget must be refused\n'
    if env ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=000 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/zerohost64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/zerohost" bash tests/benchmark.sh >"$scratch/zerohost.log" 2>&1; then
        printf 'check_bench: all-zero host budget was accepted; log follows\n' >&2
        cat "$scratch/zerohost.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/zerohost.log"; then
        printf 'check_bench: all-zero host budget refused but still printed a success banner\n' >&2
        status=1
    elif ! grep -qF 'ZINE_BENCH_DURATION_MS must be a positive integer' "$scratch/zerohost.log"; then
        printf 'check_bench: all-zero host budget refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/zerohost.log" >&2
        status=1
    fi
    # 16. An inherited tracing/profiling variable (ZINE_TRACE here, set to
    # empty; config.zig treats presence, even empty, as on): refused before any
    # mode runs, by name, with no success banner. Such variables reach every
    # guest mode but no host mode, so they would put instrumentation inside the
    # guests' timed loops only. The fake runs no zine build, so
    # only the pre-build refusal can catch it.
    printf 'check_bench: inherited ZINE_TRACE must be refused\n'
    if env ZINE_TRACE= ZINE_BENCH_SKIP_BUILD=1 ZINE_BENCH_DURATION_MS=200 ZINE_BENCH_RANK=benchgate \
        ZINE_BENCH_LINUX64="$scratch/zerohost64" \
        ZINE_BENCH_LINUX32="$scratch/nope32" \
        ZINE_BENCH_DIR="$scratch/trace" bash tests/benchmark.sh >"$scratch/trace.log" 2>&1; then
        printf 'check_bench: traced run was accepted; log follows\n' >&2
        cat "$scratch/trace.log" >&2
        status=1
    elif grep -qF 'Benchmark complete.' "$scratch/trace.log"; then
        printf 'check_bench: traced run refused but still printed a success banner\n' >&2
        status=1
    elif ! grep -qF 'ZINE_TRACE is set' "$scratch/trace.log"; then
        printf 'check_bench: traced run refused for an unnamed reason; log follows\n' >&2
        cat "$scratch/trace.log" >&2
        status=1
    fi
    rm -rf "$scratch"
    return "$status"
}

# The untrusted-input parsers. A function rather than a literal command, so
# the budget expands here: 10 seconds keeps the local gate short, and CI
# raises it with ZINE_FUZZ_SECONDS.
#
# The budget is validated before it reaches zig: an empty, non-numeric or zero
# value is a configuration error. Zig's build would report a non-numeric value
# without naming the variable, and a zero would run no inputs and report
# success.
fuzz() {
    local seconds="${ZINE_FUZZ_SECONDS:-10}"
    # 10# forces decimal, as in benchmark.sh positive_int(): a bare $seconds in
    # (( )) reads a leading zero as octal, so "08" would be an unnamed
    # arithmetic error and "010" would read as 8. Normalise before the zero
    # check (so "00" is refused too) and pass the normalised value to zig.
    if [[ ! "$seconds" =~ ^[0-9]+$ ]] || ((10#$seconds == 0)); then
        printf 'ZINE_FUZZ_SECONDS must be a positive integer, got <%s>\n' "$seconds" >&2
        return 1
    fi
    seconds=$((10#$seconds))
    zig build fuzz -Dfuzz-seconds="$seconds" --summary all
}

# Two install trees of the same target must be identical. A file one build
# emits and the other does not is as much a difference as a differing byte, so
# the file lists are compared first and then each file's bytes, with cmp, which
# stops at the first difference and names the file.
compare_installs() {
    local a=$1 b=$2 scratch=$3 label=$4 rel
    if [[ ! -d "$a" || ! -d "$b" ]]; then
        printf 'not reproducible (%s): %s or %s was never installed\n' "$label" "$a" "$b" >&2
        return 1
    fi
    (cd "$a" && find . -type f | sort) >"$scratch/list-a"
    (cd "$b" && find . -type f | sort) >"$scratch/list-b"
    if ! cmp -s "$scratch/list-a" "$scratch/list-b"; then
        printf 'not reproducible (%s): the two installs hold different files\n' "$label" >&2
        diff "$scratch/list-a" "$scratch/list-b" >&2 || true
        return 1
    fi
    while IFS= read -r rel; do
        if ! cmp -s "$a/$rel" "$b/$rel"; then
            printf 'not reproducible (%s): %s differs between two builds of one source tree\n' "$label" "$rel" >&2
            return 1
        fi
    done <"$scratch/list-a"
    printf 'reproducible (%s): every installed file is byte-identical across builds\n' "$label"
}

# Byte-for-byte reproducibility of a shipped artifact. Both native executables,
# both wasm executables and the external-stub DLLs are built twice into two
# install prefixes, the second run starting from a copy of the tree at a
# different path, so anything the compiler records about the checkout
# directory or the toolchain's own lib path shows up as a byte difference. The
# wasm targets ship to browsers and the DLLs ship as the external-stub set.
# Stripping removes their DWARF in safe mode, and comparing them catches
# checkout paths that re-enabled debug info would leak.
#
# The second build also runs under a different locale and timezone, because a
# sort order, a formatted date or a number format that reached an artifact would
# agree under the pinned LC_ALL/TZ both runs otherwise share.
#
# The second build is cold: the copy carries only what reaches the compiler, and
# recompiles from scratch, since a warm cache would prove only that Zig's cache
# is stable. The gate header above pins ZIG_LOCAL_CACHE_DIR to an absolute path
# in the main checkout, so a plain `zig build` inside the copied tree would hit
# the first build's entries (in a trial it took 0.3 s and compared a file
# against itself). Each second-build subshell therefore repoints both caches and
# the package dir at the copy's own scratch subtree, which starts empty and
# recompiles. The source copy is made under the gitignored .scratch/ directory
# and removed on the way out, not under TMPDIR, which on many hosts is a tmpfs:
# two full install trees plus a cold cache do not belong in RAM.
#
# Removal happens on return, so both install trees and the cold cache are not on
# disk for every later gate step. The EXIT trap covers the main loop's INT/TERM
# trap, which exits the process mid-step; reproducible_cleanup clears it, so it
# stays scoped to this step.
reproducible_cleanup() {
    trap - EXIT
    if [[ -n "${reproducible_scratch:-}" && -d "$reproducible_scratch" ]]; then
        rm -rf "$reproducible_scratch"
    fi
    reproducible_scratch=''
}
reproducible() {
    local scratch a b status=0
    mkdir -p .scratch
    # Absolute: the copy below builds from inside the copied tree, and a
    # relative prefix would name a directory that does not exist there.
    scratch="$PWD/$(mktemp -d .scratch/reproducible.XXXXXX)"
    reproducible_scratch="$scratch"
    trap reproducible_cleanup EXIT
    a="$scratch/out-a"
    b="$scratch/out-b"
    zig build -p "$a" --summary all || status=1
    zig build -Darch=x86_64 -p "$a-64" --summary all || status=1
    zig build -Darch=wasm32 -p "$a-wasm32" --summary all || status=1
    zig build -Darch=wasm64 -p "$a-wasm64" --summary all || status=1
    zig build -Ddll=all -p "$a-dll" --summary all || status=1
    mkdir -p "$scratch/tree"
    # -a keeps the copy's timestamps, and only src/ plus the two build files
    # reach the compiler; the rest of the checkout is not an input. zig-pkg
    # comes along when it exists so the copied tree resolves the pinned TOML
    # dependency from disk rather than over the network. LICENSE comes along
    # too: build.zig installs it (share/licenses/zine/LICENSE) on every target,
    # so a tree without it fails the second build.
    cp -a src build.zig build.zig.zon LICENSE "$scratch/tree/" || status=1
    # Without zig-pkg the copied tree fetches the pinned TOML over the network,
    # so name that fetch: it changes the second build's inputs and time.
    if [[ -d zig-pkg ]]; then
        cp -a zig-pkg "$scratch/tree/" || status=1
    else
        printf 'reproducible: zig-pkg not present, so the second build fetches the pinned zig-toml dependency over the network\n' >&2
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'reproducible: zig-pkg not present, so the second build fetches the pinned zig-toml dependency over the network\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    # C.UTF-8 and C differ in collation and character classification, and the
    # POSIX TZ form is honoured without a tzdata entry, so neither depends on
    # what the host installed. The subshell keeps the variation off the first
    # build and off the rest of the gate. SOURCE_DATE_EPOCH differs between
    # the builds for the same reason: back-to-back runs share a wall clock
    # at coarse timestamp granularity, so a stamp truncated to days would
    # agree unless the epoch itself moves. Zig derives PE timestamps from
    # content; moving the epoch proves no producer reads it into the bytes.
    # Cold caches: see the note above. ZIG_LOCAL_PKG_DIR points at the copy's
    # own zig-pkg (already copied above when present) so the second build
    # resolves the pinned TOML from the copy, not the main checkout's package
    # dir.
    (cd "$scratch/tree" && LC_ALL=C.UTF-8 TZ=JST-9 SOURCE_DATE_EPOCH=1700000000 ZIG_LOCAL_CACHE_DIR="$scratch/tree/.zig-cache/local" ZIG_GLOBAL_CACHE_DIR="$scratch/tree/.zig-cache/global" ZIG_LOCAL_PKG_DIR="$scratch/tree/zig-pkg" zig build -p "$b" --summary all) || status=1
    (cd "$scratch/tree" && LC_ALL=C.UTF-8 TZ=JST-9 SOURCE_DATE_EPOCH=1700000000 ZIG_LOCAL_CACHE_DIR="$scratch/tree/.zig-cache/local" ZIG_GLOBAL_CACHE_DIR="$scratch/tree/.zig-cache/global" ZIG_LOCAL_PKG_DIR="$scratch/tree/zig-pkg" zig build -Darch=x86_64 -p "$b-64" --summary all) || status=1
    (cd "$scratch/tree" && LC_ALL=C.UTF-8 TZ=JST-9 SOURCE_DATE_EPOCH=1700000000 ZIG_LOCAL_CACHE_DIR="$scratch/tree/.zig-cache/local" ZIG_GLOBAL_CACHE_DIR="$scratch/tree/.zig-cache/global" ZIG_LOCAL_PKG_DIR="$scratch/tree/zig-pkg" zig build -Darch=wasm32 -p "$b-wasm32" --summary all) || status=1
    (cd "$scratch/tree" && LC_ALL=C.UTF-8 TZ=JST-9 SOURCE_DATE_EPOCH=1700000000 ZIG_LOCAL_CACHE_DIR="$scratch/tree/.zig-cache/local" ZIG_GLOBAL_CACHE_DIR="$scratch/tree/.zig-cache/global" ZIG_LOCAL_PKG_DIR="$scratch/tree/zig-pkg" zig build -Darch=wasm64 -p "$b-wasm64" --summary all) || status=1
    (cd "$scratch/tree" && LC_ALL=C.UTF-8 TZ=JST-9 SOURCE_DATE_EPOCH=1700000000 ZIG_LOCAL_CACHE_DIR="$scratch/tree/.zig-cache/local" ZIG_GLOBAL_CACHE_DIR="$scratch/tree/.zig-cache/global" ZIG_LOCAL_PKG_DIR="$scratch/tree/zig-pkg" zig build -Ddll=all -p "$b-dll" --summary all) || status=1
    if ((status != 0)); then
        printf 'reproducible: a build failed, so there is nothing to compare (see above)\n' >&2
        reproducible_cleanup
        return 1
    fi
    # Every target is compared even when the first one fails: the report should
    # name every difference, and any one fails the step.
    compare_installs "$a" "$b" "$scratch" x86 || status=1
    compare_installs "$a-64" "$b-64" "$scratch" x86_64 || status=1
    compare_installs "$a-wasm32" "$b-wasm32" "$scratch" wasm32 || status=1
    compare_installs "$a-wasm64" "$b-wasm64" "$scratch" wasm64 || status=1
    compare_installs "$a-dll" "$b-dll" "$scratch" dll || status=1
    reproducible_cleanup
    return "$status"
}

# No argument means the whole gate. Named steps always run in gate order, so
# `check.sh test build` runs the same two steps as `check.sh build test`.
# `--list` prints the step names and runs nothing.
if (($# == 1)) && [[ "$1" == --list ]]; then
    printf '%s\n' "${step_names[@]}"
    exit 0
fi

selected=("$@")
if (($# == 0)); then
    selected=("${step_names[@]}")
fi
# Repeating a step name runs it once: the count check below compares
# selected against matched indices, so a duplicate would read as unknown.
unique=()
for name in "${selected[@]}"; do
    seen=0
    for kept in "${unique[@]:-}"; do
        if [[ -n "$kept" && "$kept" == "$name" ]]; then
            seen=1
            break
        fi
    done
    if ((seen == 0)); then
        unique+=("$name")
    else
        printf 'note: step %s named more than once, running it once\n' "$name"
    fi
done
selected=("${unique[@]}")

run_indices=()
for i in "${!step_names[@]}"; do
    for name in "${selected[@]}"; do
        if [[ "${step_names[$i]}" == "$name" ]]; then
            run_indices+=("$i")
            break
        fi
    done
done
if ((${#run_indices[@]} != ${#selected[@]})); then
    printf 'unknown step; known steps: %s\n' "${step_names[*]}" >&2
    exit 2
fi

pos=0
gate_start=$SECONDS
step_times=()
current_step='' current_command='' current_start=0
# A cancelled run (the job's concurrency group, a timeout, SIGINT) kills this
# script mid-step: trapping TERM/INT appends the step times collected so far to
# the summary before exiting; the trap is cleared where a step
# exits normally below so a passing run is not recorded twice.
record_interrupted() {
    local elapsed=$((SECONDS - current_start))
    printf 'INTERRUPTED: %s: %s (after %ss)\n' "$current_step" "$current_command" "$elapsed" >&2
    step_times+=("$current_step $elapsed INTERRUPTED")
    printf 'step times (seconds): %s\n' "${step_times[*]}" >&2
    printf 'selected-steps total so far: %ss (preflight and interrupted/remaining steps excluded)\n' "$((SECONDS - gate_start))" >&2
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
            printf 'INTERRUPTED step: %s (%ss)\n' "$current_step" "$elapsed"
            printf 'gate step times (seconds): %s\n' "${step_times[*]}"
            printf 'selected-steps total so far: %ss (preflight and interrupted/remaining steps excluded)\n' "$((SECONDS - gate_start))"
        } >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
    fi
    exit 130
}
trap record_interrupted INT TERM
for i in "${run_indices[@]}"; do
    pos=$((pos + 1))
    printf '\n== %s: %s\n' "${step_names[$i]}" "${step_commands[$i]}"
    start=$SECONDS
    current_step="${step_names[$i]}" current_command="${step_commands[$i]}" current_start=$start
    # The `if !` suspends errexit for the whole command, including the body of
    # a step function it calls and including a `set -e` in that body, so a step
    # made of more than one command has to collect its own status: without that,
    # the last command decides the result.
    #
    # Word splitting is what runs each step; the command in step_commands
    # is a literal from this file, not input. shellcheck does not flag an
    # unquoted expansion in command position, so no SC2086 suppression is
    # needed.
    if ! ${step_commands[$i]}; then
        printf 'FAILED: %s: %s (after %ss)\n' "${step_names[$i]}" "${step_commands[$i]}" "$((SECONDS - start))" >&2
        # Print the step times on failure too, with the failed step's own time
        # included, before naming what was skipped.
        step_times+=("${step_names[$i]} $((SECONDS - start)) FAILED")
        printf 'step times (seconds): %s\n' "${step_times[*]}" >&2
        printf 'selected-steps total so far: %ss (preflight and remaining steps excluded)\n' "$((SECONDS - gate_start))" >&2
        # In CI each step is its own `check.sh <step>` invocation, so append the
        # same lines to GITHUB_STEP_SUMMARY when the runner provides it. The run
        # page then keeps the durations (and the failure) of every step. Locally
        # the variable is unset and nothing is written.
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            {
                printf 'FAILED step: %s (%ss)\n' "${step_names[$i]}" "$((SECONDS - start))"
                printf 'gate step times (seconds): %s\n' "${step_times[*]}"
                printf 'selected-steps total so far: %ss (preflight and remaining steps excluded)\n' "$((SECONDS - gate_start))"
            } >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
        remaining=()
        for j in "${run_indices[@]:pos}"; do
            remaining+=("${step_names[$j]}")
        done
        if ((${#remaining[@]} > 0)); then
            printf 'skipped (not run because %s failed): %s\n' "${step_names[$i]}" "${remaining[*]}" >&2
        fi
        trap - INT TERM
        exit 1
    fi
    step_times+=("${step_names[$i]} $((SECONDS - start))")
    printf '== %s: ok (%ss)\n' "${step_names[$i]}" "$((SECONDS - start))"
done

trap - INT TERM
printf '\nstep times (seconds): %s\n' "${step_times[*]}"
# Named steps run a subset in gate order, so this sum is the selected
# steps' time, not the gate's: preflight (tool/version checks before
# gate_start) is excluded, and in CI each step is its own invocation whose
# preflight repeats. The printed line says so.
if (($# == 0)); then
    printf 'selected-steps total: %ss (all steps; preflight excluded)\n' "$((SECONDS - gate_start))"
else
    printf 'selected-steps total: %ss (selected steps only; preflight and unselected steps excluded)\n' "$((SECONDS - gate_start))"
fi
# Keep the durations where a later run can be compared: in CI the step
# summary is the durable form of the log's step-times line, and locally it
# is simply absent. Writing is best-effort, so a summary failure does not fail
# the gate.
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        printf 'gate step times (seconds): %s\n' "${step_times[*]}"
        if (($# == 0)); then
            printf 'selected-steps total: %ss (all steps; preflight excluded)\n' "$((SECONDS - gate_start))"
        else
            printf 'selected-steps total: %ss (selected steps only; preflight and unselected steps excluded)\n' "$((SECONDS - gate_start))"
        fi
    } >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
fi
if (($# == 0)); then
    printf '\nall checks passed\n'
else
    printf '\nall selected steps passed: %s\n' "${selected[*]}"
fi
