#!/usr/bin/env bash
# Full pre-pull-request gate: the checks CI runs on .github/workflows/ci.yml
# (static-analysis job), in the same order, stopping at the first failure.
#
# Usage:
#   bash tests/check.sh                 # the whole gate, in order
#   bash tests/check.sh --list          # the step names
#   bash tests/check.sh <step> [step..] # only the named steps, still in order
#
# Environment:
#   ZINE_FUZZ_SECONDS  seconds each fuzz target runs (default 10; CI raises it)
#
# The named steps are the ones in the step_names list below; `bash
# tests/check.sh` with no argument runs all of them. Every CI step calls this
# script by name, so the commands and the file lists live here once: a step
# added to the lists below reaches CI without a second copy.
set -euo pipefail

# Sort order, formatted numbers and the tool's own diagnostics follow the
# ambient locale, and dates follow the ambient timezone, so a gate that runs
# under a developer's locale can disagree with CI about which step failed.
# SOURCE_DATE_EPOCH is pinned for the same reason: a toolchain that honours
# it must not stamp the gate's artifacts with the wall clock, and one that
# ignores it (Zig derives PE/DLL timestamps from content) is unaffected. A
# caller-supplied value is kept so a downstream reproducible-build harness
# can drive the whole gate from one epoch; the reproducible step varies it
# between its two builds to prove the artifacts do not depend on it.
export LC_ALL=C TZ=UTC
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"
# Hash randomization seeds Python's hash() and dict/set iteration order per
# process, and py_compile embeds the source mtime in the .pyc it writes; both
# make a gate artifact or diagnostic depend on ambient process state, so pin
# them the same way locale and epoch are pinned above.
export PYTHONHASHSEED=0
export PYTHONDONTWRITEBYTECODE=1

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# The system `cc` link for zine-host and any other C/C++ TU the gate
# compiles outside Zig's linker honour BUILD_PATH_PREFIX_MAP for debug and
# macro paths; Zig itself ignores it for DWARF (see docs/USER_GUIDE.md, Build), and the
# build script names its own -ffile-prefix-map arguments for the units it
# owns. Exporting the checkout map here keeps a bare `cc` compile inside
# the gate from embedding the checkout path just because the caller did
# not set it. A caller-supplied value is kept, like SOURCE_DATE_EPOCH.
# Stated after the `cd` above: invoked from a subdirectory, $PWD there
# would map a directory that is not the checkout, and the bare `cc`
# compiles this gate runs from the root would embed the real one.
export BUILD_PATH_PREFIX_MAP="${BUILD_PATH_PREFIX_MAP:-$PWD=.}"

# Zig resolves packages and compiler-rt out of the global cache by default
# (~/.cache/zig), so an ambient ZIG_GLOBAL_CACHE_DIR (or a poisoned global
# cache left by another project) can change what a build fetches or reuses
# without any in-tree input changing. Pin both caches inside the gitignored
# .zig-cache/ so the gate is hermetic to the checkout and the host $HOME;
# a caller that sets either explicitly is kept, like SOURCE_DATE_EPOCH above.
# Absolute paths: the exports run before this script's callers change
# directory, and a relative pin would name whatever directory zig runs in.
mkdir -p "$PWD/.zig-cache/global" "$PWD/.zig-cache/local"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$PWD/.zig-cache/global}"
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$PWD/.zig-cache/local}"
export ZIG_LOCAL_PKG_DIR="${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}";

required=(zig shellcheck node uv uvx python3 git cmp diff grep sed awk readelf mktemp find sort cp basename timeout head dpkg-query)
missing=()
for cmd in "${required[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if ((${#missing[@]} > 0)); then
    printf 'missing required tool(s): %s\n' "${missing[*]}" >&2
    printf 'install them, then re-run: bash tests/check.sh\n' >&2
    exit 1
fi

# check_shell and check_c enumerate sources with `git ls-files`, which needs a
# work tree. A source archive (GitHub's "Download ZIP") has none, and without
# this the first tracked-file step dies with git's own exit 128 and a name the
# contributor has to decode.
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
# An exact match, not a prefix: the shipped artifacts are compiled by the
# exact toolchain CI installs, and a patch release is free to change codegen,
# so a newer zig that passes a `0.17.1*` test can produce bytes and diagnostics
# the maintainers never see. Bumping the field in build.zig.zon is what moves
# the project forward; zig enforces the same version as its own floor.
have_zig=$(zig version)
if [[ "$have_zig" != "$minimum_zig" ]]; then
    printf 'zig %s is installed, this project builds with exactly %s (see build.zig.zon)\n' "$have_zig" "$minimum_zig" >&2
    printf 'install it from https://ziglang.org/download/\n' >&2
    exit 1
fi

# node only parses the web UI scripts, which is a syntax check a newer node
# can pass on constructs an older browser rejects (and vice versa), so the
# gate pins the exact version CI installs rather than whatever the host has.
# .nvmrc is the one declaration; CI reads it with setup-node and checks the
# installed version against it, so a bump cannot leave the two on different
# releases. JSON syntax itself is stable, so an exact pin here is about
# comparability of the gate, not about byte-identical artifacts.
pinned_node=$(cat .nvmrc)
if [[ -z "$pinned_node" ]]; then
    printf 'cannot read the pinned node version from .nvmrc\n' >&2
    exit 1
fi
have_node=$(node --version)
if [[ "$have_node" != "v$pinned_node" ]]; then
    printf 'node %s is installed, this project checks web scripts with exactly %s (see .nvmrc)\n' "$have_node" "$pinned_node" >&2
    printf 'install it from https://nodejs.org/download/\n' >&2
    exit 1
fi

# python3 parses the inline websocket clients and the workflow/menu JSON,
# so the gate pins the exact interpreter CI installs rather than whatever
# the host has: a newer interpreter can accept syntax the pinned one
# rejects (and vice versa), and py_compile diagnostics follow its version.
# .python-version is the one declaration, like .nvmrc for node; CI reads it
# with uv and this check refuses any other installed
# version, so a bump cannot leave the two on different releases. Unlike the
# Zig and Node pins this is about comparability of the gate, not about
# byte-identical shipped artifacts: python never compiles one.
pinned_python=$(cat .python-version)
if [[ -z "$pinned_python" ]]; then
    printf 'cannot read the pinned python version from .python-version\n' >&2
    exit 1
fi
have_python=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}")')
if [[ "$have_python" != "$pinned_python" ]]; then
    printf 'python3 %s is installed, this project checks scripts with exactly %s (see .python-version)\n' "$have_python" "$pinned_python" >&2
    printf 'install it from https://www.python.org/downloads/\n' >&2
    exit 1
fi

# ShellCheck and readelf (binutils) run gate steps whose findings and output
# format follow their version, so the gate pins them like the interpreters
# above instead of taking the host's copy: a newer shellcheck can reject
# constructs an older one accepts (and vice versa), and readelf column
# layout is not a stable interface. Check the Debian package version via
# dpkg (`readelf --version` names only the binutils release, and the
# package patch revision is what apt installs). The one declaration is the
# `version=` line of the pinned install in .github/workflows/ci.yml, read
# out of it here, so a bump cannot leave the gate checking another version
# than CI installs. `dpkg-query` is a required tool above, so its absence
# fails preflight by name; the fallback below still covers a dpkg-query
# that answers nothing for these packages, and a host whose dpkg database
# is absent. A host without either reports none and fails here by name
# rather than as a step traceback.
pinned_shellcheck=$(sed -n 's/^ *shellcheck_version=\([0-9][^ ]*\).*/\1/p' .github/workflows/ci.yml)
pinned_binutils=$(sed -n 's/^ *binutils_version=\([0-9][^ ]*\).*/\1/p' .github/workflows/ci.yml)
# Both reads must yield exactly one line: a second matching line would
# otherwise be taken silently (head) or compared as one multi-line value
# and refused under a wrong-version message instead of naming the
# duplicate pin line CI's own cache-key read already refuses on.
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
# `dpkg-query` is a required tool above, so it is present here; what varies
# is whether it answers for these packages. Fall back to each tool's own
# version line only when dpkg-query answers nothing for that package (a
# host with no dpkg database, or a tool installed outside dpkg): an empty
# answer is not a version mismatch, and the Debian branch below would
# otherwise refuse a correct upstream install with "none". A non-empty
# answer that differs from the pin is still a hard refusal.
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
    hardening
    build-wasm32
    build-wasm64
    # The external-stub DLLs are a shipped target with its own root sources
    # (src/dll/, src/win32_dll_api.zig); without this they are never compiled
    # and a break in them merges unnoticed.
    dll
    # Embedding stubs is the default; external-stubs is the other half of
    # that switch and compiles src/dll/ through a different path.
    external-stubs
    reproducible
    check_sbom
    test
    # After test: check_tests proves collection against the test
    # binary the test step just built (see its stale-binary note).
    check_tests
    test-shipped
    test-cli
    test-cli-x86_64
    # The benchmark harness self-check: it runs no zine build, only the
    # host bench pair at a short guest budget, and proves its own
    # verdicts refuse the wrong binary and the doubled workload.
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
    # Short budget locally; the untrusted-input parsers otherwise never run
    # outside a hand-run `zig build fuzz`. CI raises it through
    # ZINE_FUZZ_SECONDS, which the function below reads, so the command stays
    # in this file.
    'fuzz'
)

# The gate and CI have to run the same steps. .github/workflows/ci.yml names
# them one per CI step so a failure names the target that broke, which is a
# second list to keep: a step added to step_names below reaches neither a pull
# request nor a push to main until the workflow names it, and every other step
# still passes, so the check silently stops existing. This compares the two
# lists in both directions and fails on any step either side never invokes:
# a workflow line naming a step the gate does not have would pass the
# one-way check while running nothing locally, and a duplicated name in
# step_names would make the gate's own count lie. AGENTS.md asks for a new
# gate to land in both files; this is what makes that ask enforceable rather
# than a rule a reviewer has to remember.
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
    # The other direction: every step the workflow invokes must be a step
    # the gate runs, or CI runs a name no local gate knows (check.sh would
    # exit 2 there only if CI actually reached that line).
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

# Every tracked script, wherever it lives, must stay shellcheck-clean. This
# matches the CI command so a script outside tests/ cannot slip through locally.
# The NUL-delimited read keeps paths with spaces intact, and the array keeps
# the argument list off xargs, whose -r is a GNU extension BSD xargs rejects.
#
# The workflow's inline `run: |` blocks are shell too, and the apt install
# among them runs under sudo, so they are extracted and checked here as file
# scripts: a quoting or word-splitting bug there otherwise reaches CI long
# after this gate reported clean. Only block scalars are extracted; a
# one-line `run: bash tests/check.sh ...` carries no logic to check.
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
    # the whole body, so a failing shellcheck here would be printed and then
    # forgotten: the status is collected and returned, the way the workflow
    # block loop below does.
    local status=0
    # --severity=style is also the .shellcheckrc severity; passing it here keeps the
    # gate strict even where an ambient rc (or `--norc` in a wrapper) would
    # otherwise drop style findings to warnings nobody reads.
    shellcheck -x --severity=style "${scripts[@]}" || status=1
    # Mode guard: a command that times, benchmarks or profiles must name
    # the optimized mode, or a figure taken in safe/debug stands beside
    # the shipped one as a faster wrong answer. Lines using the
    # benchmark/profile vocabulary are required to carry
    # -Doptimize=fast (the mode tests/benchmark.sh selects for every
    # timed build); the gate's own debug/safe builds never use that
    # vocabulary, so no allowlist is needed today. A build line that
    # merely mentions the word in a comment or echo is not a timing
    # command, so only lines invoking `zig build` are checked.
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
        # preamble instead of excluding SC2154 wholesale: a misspelled
        # runner variable in a block then still fails, while the runner's
        # own variables pass. GitHub `${{ ... }}` expressions are substituted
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
# not by `zig build`). Every tracked C source is enumerated repo-wide, so a
# C file added outside tests/ is analyzed instead of merging unseen.
# `zig cc` is already a required tool and is pinned to the same
# version CI installs, so it is the analyzer, and the warnings it would print
# are errors here. Only compilation runs, so the objects land in the gitignored
# .scratch/ instead of the repo root.
#
# src/gui/fltk_bridge.cpp is deliberately absent: it is C++ and needs the
# FLTK headers from libfltk1.3-dev, so check_cxx below covers it instead.
check_c() {
    local objdir=".scratch/c-check"
    mkdir -p "$objdir"
    # -Weverything is the whole clang set rather than the handful -Wall names,
    # and every tracked source compiles clean under it except the suppression
    # below. -Wunsafe-buffer-usage flags the pointer arithmetic both benchmark
    # loops are written as; drop it only with those loops. Drop a suppression
    # when its findings are fixed, not before. -Wpadded was dropped: no tracked
    # source trips it, verified by compiling without it. The per-file
    # -Wno-declaration-after-statement for tests/cpubench_win32.c was dropped
    # the same way once its two mixed-declaration sites moved to the top of
    # their blocks, so both tracked C sources now compile under the one flag
    # set; only the x86-windows-gnu target still differs for that file.
    # -Wno-gcc-install-dir-libstdcxx is not a source finding at all: it is a
    # clang driver notice about which host GCC directory would be preferred
    # (both 13 and 14 are installed on some hosts), and -Werror promotes the
    # notice to a failure before any source is read. Silencing the driver
    # notice keeps -Weverything -Werror meaningful for the sources.
    local flags=(
        -std=c99
        -Werror -Weverything -Wno-gcc-install-dir-libstdcxx
        -Wno-unsafe-buffer-usage
    )
    # The gate runs each step inside `if ! ...`, which suspends errexit for the
    # whole body, so a compile that fails does not stop the loop. The status is
    # collected and returned here: without it a warning in the first source is
    # printed and then forgotten, and the step reports success on a C file that
    # does not compile.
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
    # fltk_bridge.h is the one tracked header, consumed as C by zig's
    # translate-c (which carries no warning flags) and as C++ by the bridge
    # (check_cxx above), so its C face is analyzed nowhere. Compile it as a
    # C translation unit under the same flag set; a warning there then
    # blocks here instead of surfaceing only in a -Dfltk build. The staged
    # TU is regenerated each run under .scratch/ and needs no tracked file.
    # A missing header is a failure by name, not a skipped branch: the
    # file is tracked and build.zig names it as the translate-c root, so
    # its absence breaks the C face whatever this step says. Testing for
    # it and compiling only when present let a deleted header pass this
    # step on the remaining sources alone.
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
# only reaches it under `zig build -Darch=x86_64 -Dfltk`, so without a step
# here nothing in the gate analyzes it: a warning, or a syntax error, merges
# unseen and surfaces only in someone's FLTK build. `zig build check-cxx`
# compiles the file alone with the flags build.zig gives the -Dfltk
# executable, so the include paths and the warning set stay defined once, in
# build.zig. It links nothing: the FLTK executable also needs X11, Xft and
# fontconfig, and the gate has no business requiring a display stack to
# check one file's warnings. The FLTK development headers are the only
# requirement, CI installs them, and build.zig names the packages when it
# finds them in neither the Arch nor the Debian layout.
check_cxx() {
    zig build check-cxx --summary all
}

# src/gui/app.js and src/gui/dialogs.js are embedded into the wasm artifact
# and served to a browser, so a syntax error in either ships and surfaces
# only as a page that does not run.
# Nothing else in the gate reads it: the Zig build only carries the bytes, and
# the CLI suites drive the emulator, not the Web UI. `node --check` parses the
# file and stops, so a construct a browser would accept is not the gate's
# business. node is the version .nvmrc pins, installed by CI's setup-node
# step, and the vendored VanJS bundle is checked with the rest: it is a local
# repackaging, not an upstream artifact, and a browser parses it the same way.
# Inline <script> blocks in tracked HTML are scripts too and *.js never
# sees them: tests/gui_file_dialog.html carries its harness inline, so a
# syntax error there passed this step and surfaced only when someone opened
# the page. They are extracted (src-bearing tags skipped, those files are
# checked above) and parsed the same way. Extraction is the python3 the
# gate preflight already pins, writing under the gitignored .scratch/ the
# way check_shell and check_scripts stage their extracted bodies. A tree
# with tracked HTML but no inline block at all fails rather than passing
# on an empty list, the way the other file-list steps do.
check_web() {
    # The gate runs each step inside `if ! ...`, which suspends errexit for the
    # whole body, so a failing command in the loop below does not abort it.
    # The status is collected and returned here instead, or the step would
    # report success on a script that does not parse.
    local script status=0 count=0
    while IFS= read -r script; do
        count=$((count + 1))
        node --check "$script" || status=1
    done < <(git ls-files '*.js')
    if ((count == 0)); then
        printf 'check_web: no tracked scripts found, so nothing was checked\n' >&2
        return 1
    fi
    local objdir=".scratch/web-check" html_count=0 inline_count=0 inline_expected=0
    mkdir -p "$objdir"
    rm -f "$objdir"/*.js
    # Basenames only would collide: two pages in different directories with
    # inline blocks would stage under one name, the later overwriting the
    # earlier, and the count below would still pass on the survivors. Number
    # each staged file by its position in the tracked list instead.
    local html_index=0
    while IFS= read -r script; do
        html_count=$((html_count + 1))
        html_index=$((html_index + 1))
        local blocks
        if ! blocks=$(python3 - "$script" "$objdir" "$html_index" <<'PYEOF'
import re, sys, os
html = open(sys.argv[1]).read()
outdir = sys.argv[2]
index = sys.argv[3]
blocks = re.findall(r"<script(?![^>]*\bsrc\s*=)[^>]*>(.*?)</script>", html, re.S | re.I)
for i, body in enumerate(blocks):
    open(os.path.join(outdir, "%s-inline-%d.js" % (index, i)), "w").write(body + "\n")
print(len(blocks))
PYEOF
        )
        then
            printf 'check_web: extracting inline scripts from %s failed\n' "$script" >&2
            rm -f "$objdir"/*.js
            return 1
        fi
        if [[ ! "$blocks" =~ ^[0-9]+$ ]]; then
            printf 'check_web: extracting inline scripts from %s printed no block count\n' "$script" >&2
            rm -f "$objdir"/*.js
            return 1
        fi
        inline_expected=$((inline_expected + blocks))
    done < <(git ls-files '*.html')
    if ((html_count == 0)); then
        printf 'check_web: no tracked HTML found, so no inline scripts were checked\n' >&2
        rm -f "$objdir"/*.js
        return 1
    fi
    # Total the extracted files actually staged: the per-file extraction
    # above runs in heredoc subshells, so a counter there cannot reach
    # this loop.
    local inline
    for inline in "$objdir"/*.js; do
        [[ -f "$inline" ]] || continue
        inline_count=$((inline_count + 1))
        node --check "$inline" || status=1
    done
    rm -f "$objdir"/*.js
    rmdir "$objdir" 2>/dev/null || true
    if ((inline_count != inline_expected)); then
        printf 'check_web: staged %d of %d inline script(s) from tracked HTML, so some were not checked\n' "$inline_count" "$inline_expected" >&2
        return 1
    fi
    if ((inline_count == 0)); then
        printf 'check_web: no inline scripts found in tracked HTML, so nothing was checked\n' >&2
        return 1
    fi
    count=$((count + inline_count))
    ((status == 0)) || return 1
    printf 'check_web: every tracked script parses (%d, including %d inline)\n' "$count" "$inline_count"
}

# The secondary languages the main gate steps do not reach: the inline
# Python websocket clients tests/test_msvc_cli.sh writes from heredocs
# (they are not tracked files, so no .py file list ever sees them, and a
# syntax error surfaces only when that long script reaches them) and the
# CI workflow itself, whose YAML nothing else parses. python3 is already
# a test dependency (tests/requirements.txt), so the gate requires it
# rather than adding a tool, and PyYAML parses the workflow. Its release
# is pinned in tests/requirements.txt with sha256 hashes like every other
# Python dependency here, from the same hash-pinned manifest as the Zig,
# Node and Python pins: the runner image's ambient copy is a different
# parser on every run, and a gate that rejects no version of it passes on
# one machine and fails on the next for a reason no file in the tree
# records. Preflighted below by version so a missing or wrong-version
# PyYAML fails by name, with the install command, instead of surfacing
# later as a one-line traceback.
# The heredoc bodies are extracted with
# the markers read from the script itself, so a renamed client is still
# found, and a run that finds no client fails instead of passing on an
# empty list, the way the other file-list steps do.
check_scripts() {
    local status=0 count=0
    local -a python_files=()
    mapfile -d '' -t python_files < <(git ls-files -z '*.py')
    if (( ${#python_files[@]} )); then
        uvx --from ty==1.3.0 ty check --python "$(command -v python3)" "${python_files[@]}" || status=1
    fi
    if ! python3 -c 'import yaml' >/dev/null 2>&1; then
        printf 'check_scripts: PyYAML is not importable by python3 %s, so the workflow cannot be parsed; install it from tests/requirements.txt (uv pip sync --require-hashes tests/requirements.txt)\n' "$have_python" >&2
        return 1
    fi
    # tests/requirements.txt is the one declaration, like .nvmrc and
    # build.zig.zon for the interpreters: the pin is read out of it, not
    # restated here, so a bump cannot leave the gate checking another
    # version than CI installs. An unparseable pin or a version mismatch
    # fails here with the install command, not as a traceback below.
    local pinned_pyyaml have_pyyaml
    # Exactly one pin line, read the way the shellcheck/binutils pins in
    # preflight are: head -n 1 silently took the first of two, so a
    # duplicated or edited second pin line never fired and the installed
    # version could differ from what a later line declares. A second
    # match is a named failure, as in preflight.
    pinned_pyyaml=$(sed -n 's/^PyYAML==\([^ \\]*\).*/\1/p' tests/requirements.txt)
    if [[ -z "$pinned_pyyaml" || $(printf '%s\n' "$pinned_pyyaml" | grep -c .) -ne 1 ]]; then
        printf 'check_scripts: expected exactly one pinned PyYAML version line in tests/requirements.txt, found: %s\n' "${pinned_pyyaml:-none}" >&2
        return 1
    fi
    have_pyyaml=$(python3 -c 'import yaml; print(yaml.__version__)' 2>/dev/null || true)
    if [[ "$have_pyyaml" != "$pinned_pyyaml" ]]; then
        printf 'check_scripts: PyYAML %s is available to python3 %s, this gate checks the workflow with exactly %s (see tests/requirements.txt)\n' "${have_pyyaml:-none}" "$have_python" "$pinned_pyyaml" >&2
        printf 'install it with: uv pip sync --require-hashes tests/requirements.txt\n' >&2
        return 1
    fi
    mkdir -p .scratch/check-scripts
    rm -f .scratch/check-scripts/*.py
    # The count printed is every `cat > *.py` heredoc header in the script,
    # extracted or not; the compile loop below must stage that many files.
    # Matching the ws_* names and *_EOF delimiters only would let a renamed
    # client, or a body holding a line like AWS_X_EOF, pass unchecked while
    # this step still reports the rest as covered. Capture the actual
    # delimiter and require every header to yield one extracted file.
    local found_msgs
    if ! found_msgs=$(python3 - tests/test_msvc_cli.sh .scratch/check-scripts <<'PYEOF'
import os, re, sys
src = open(sys.argv[1]).read()
outdir = sys.argv[2]
headers = re.findall(r"^cat > ([A-Za-z0-9_./-]+\.py) <<'([^']+)'[ \t]*$", src, re.M)
found = []
for name, delim in headers:
    body = re.search(r"^cat > %s <<'%s'[ \t]*\n(.*?)\n%s[ \t]*$" % (re.escape(name), re.escape(delim), re.escape(delim)), src, re.S | re.M)
    if body is None:
        print("no terminating %s for %s" % (delim, name))
        continue
    found.append(name)
    open(os.path.join(outdir, name), "w").write(body.group(1) + "\n")
print("%d/%d" % (len(found), len(headers)))
PYEOF
    )
    then
        printf 'check_scripts: extracting the inline Python clients failed\n' >&2
        rm -rf .scratch/check-scripts
        return 1
    fi
    local extracted="${found_msgs##*$'\n'}"
    if [[ "$extracted" != */* || "${extracted%/*}" != "${extracted#*/}" ]]; then
        printf 'check_scripts: extracting the inline Python clients from tests/test_msvc_cli.sh failed:\n%s\n' "$found_msgs" >&2
        rm -rf .scratch/check-scripts
        return 1
    fi
    # -W error turns compile-time warnings (invalid escape sequences and
    # other SyntaxWarnings) into failures: without it py_compile prints
    # them and still returns 0, so a client carrying a warning passes the
    # gate and only shows it when test_msvc_cli.sh runs it. Every extracted
    # client compiles warning-free under the pinned python3, verified by
    # running them under -W error before enabling it here.
    local client
    for client in .scratch/check-scripts/*.py; do
        [[ -f "$client" ]] || continue
        count=$((count + 1))
        python3 -W error -m py_compile "$client" || status=1
    done
    rm -rf .scratch/check-scripts
    if ((count == 0)); then
        printf 'check_scripts: no inline Python clients found in tests/test_msvc_cli.sh, so nothing was checked\n' >&2
        return 1
    fi
    if ((count != ${extracted#*/})); then
        printf 'check_scripts: staged %d of %s inline Python client(s) from tests/test_msvc_cli.sh, so some were not compile-checked\n' "$count" "${extracted#*/}" >&2
        return 1
    fi
    # This script's own heredoc Python runs as `python3 -` (stdin),
    # where -W error does not promote SyntaxWarnings (verified: a
    # stdin program with an invalid escape sequence exits 0 under
    # -W error), so the bodies get the same py_compile -W error the
    # extracted clients get: stage each heredoc body and compile it,
    # failing if none is found. The extractor below is itself one of
    # the bodies it stages, so the count includes it.
    local heredoc_py=".scratch/check-scripts/heredoc"
    mkdir -p "$heredoc_py"
    rm -f "$heredoc_py"/*.py
    if ! found_heredocs=$(python3 - "$heredoc_py" <<'PYEOF'
import os, sys
outdir = sys.argv[1]
cur = None
found = 0
for line in open("tests/check.sh"):
    if cur is None and "<<'PYEOF'" in line:
        cur = []
    elif cur is not None and line.rstrip("\n") == "PYEOF":
        open(os.path.join(outdir, "heredoc-%d.py" % found), "w").write("\n".join(cur) + "\n")
        found += 1
        cur = None
    elif cur is not None:
        cur.append(line.rstrip("\n"))
print(found)
PYEOF
)
    then
        printf 'check_scripts: extracting the gate heredoc Python failed\n' >&2
        rm -rf "$heredoc_py"
        return 1
    fi
    if [[ ! "$found_heredocs" =~ ^[0-9]+$ ]]; then
        printf 'check_scripts: extracting the gate heredoc Python printed no block count\n' >&2
        rm -rf "$heredoc_py"
        return 1
    fi
    local hcount=0 heredoc_client
    for heredoc_client in "$heredoc_py"/*.py; do
        [[ -f "$heredoc_client" ]] || continue
        hcount=$((hcount + 1))
        python3 -W error -m py_compile "$heredoc_client" || status=1
    done
    rm -rf "$heredoc_py"
    if ((hcount == 0)); then
        printf 'check_scripts: no heredoc Python found in tests/check.sh, so the gate scripts were not compile-checked\n' >&2
        return 1
    fi
    if ((hcount != found_heredocs)); then
        printf 'check_scripts: staged %d of %s heredoc Python block(s), so some were not compile-checked\n' "$hcount" "$found_heredocs" >&2
        return 1
    fi
    # Strict parsers: safe_load / plain json.load silently keep the last
    # value when a key repeats, so a duplicated step name or env key in
    # the workflow (or a duplicated menu entry) would parse clean and the
    # earlier definition would vanish unnoticed. Reject duplicates here.
    # dependabot.yml gets the same StrictLoader parse as ci.yml: a
    # duplicate key there would silently drop an update entry or a pin
    # rule, and nothing else parses the file. registry.toml is embedded
    # and only parsed at guest startup (a malformed edit exits the guest
    # process, not the gate), so tomllib parses it here ahead of time;
    # tomllib already rejects duplicate keys/tables, the strictness the
    # YAML/JSON parsers above have to add themselves.
    # The GUI SVGs are XML served to the browser and nothing else parses
    # them, so a malformed one ships a broken icon silently; ElementTree
    # parses well-formedness for the same stdlib reason YAML/JSON are
    # parsed here, and it does not resolve external entities. A missing
    # asset directory fails rather than parsing an empty list. The docs
    # SVGs (README logos) get the same parse: they are XML too, and a
    # malformed one breaks the front page. Tracked HTML gets a tag-balance
    # parse (HTMLParser tolerates everything, so balance is the check that
    # can fail: a stray or mismatched close, or a non-optional element
    # left open at EOF) and the shipped stylesheet a brace-balance scan
    # (strings and comments skipped, so a brace inside a data URI or a
    # comment cannot mask a missing close): node --check covers the
    # scripts inside the HTML, but nothing else reads the markup or the
    # CSS, so a dropped close tag or brace ships a broken page silently.
    # An empty file list for any of them fails rather than passing on
    # nothing, the way the other file-list steps do.
    if ! python3 - <<'PYEOF'
import glob, json, re, tomllib, xml.etree.ElementTree, yaml
from html.parser import HTMLParser

class StrictLoader(yaml.SafeLoader):
    pass

def _construct_mapping(loader, node):
    seen = {}
    for key_node, _value_node in node.value:
        key = loader.construct_object(key_node, deep=True)
        try:
            duplicate = key in seen
        except TypeError:
            duplicate = False
        if duplicate:
            raise ValueError("duplicate key %r at line %d" % (key, key_node.start_mark.line + 1))
        seen[key] = True
    return yaml.SafeLoader.construct_mapping(loader, node)

StrictLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping)
yaml.load(open(".github/workflows/ci.yml"), Loader=StrictLoader)
yaml.load(open(".github/dependabot.yml"), Loader=StrictLoader)

def _no_duplicates(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError("duplicate key %r" % (key,))
        obj[key] = value
    return obj

json.load(open("src/gui/menu.json"), object_pairs_hook=_no_duplicates)
tomllib.load(open("src/win32/advapi32/registry.toml", "rb"))

svgs = sorted(glob.glob("src/gui/assets/*.svg"))
if not svgs:
    raise ValueError("no GUI SVGs found under src/gui/assets, so nothing was checked")
docs_svgs = sorted(glob.glob("docs/*.svg"))
if not docs_svgs:
    raise ValueError("no docs SVGs found under docs/, so nothing was checked")
for svg in svgs + docs_svgs:
    xml.etree.ElementTree.parse(svg)

_VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"}
_OPTIONAL = {"p", "li", "dt", "dd", "tr", "td", "th", "thead", "tbody", "option", "optgroup", "caption", "colgroup"}

class _Balance(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []
        self.errors = []
    def handle_starttag(self, tag, attrs):
        if tag not in _VOID:
            self.stack.append(tag)
    def handle_startendtag(self, tag, attrs):
        pass
    def handle_endtag(self, tag):
        if tag in _VOID:
            return
        while self.stack and self.stack[-1] in _OPTIONAL and self.stack[-1] != tag:
            self.stack.pop()
        if not self.stack:
            self.errors.append("stray close for " + tag)
        elif self.stack[-1] == tag:
            self.stack.pop()
        else:
            self.errors.append("mismatched close for " + tag)

htmls = sorted(glob.glob("src/**/*.html", recursive=True) + glob.glob("tests/*.html"))
if not htmls:
    raise ValueError("no tracked HTML found, so nothing was checked")
for path in htmls:
    _parser = _Balance()
    _parser.feed(open(path).read())
    _parser.close()
    _unclosed = [t for t in _parser.stack if t not in _OPTIONAL]
    if _parser.errors or _unclosed:
        raise ValueError("%s: %s unclosed=%r" % (path, _parser.errors, _unclosed))

css_files = sorted(glob.glob("src/**/*.css", recursive=True))
if not css_files:
    raise ValueError("no shipped stylesheet found under src/, so nothing was checked")
for path in css_files:
    _css = open(path).read()
    _depth = 0
    _state = None
    _i = 0
    while _i < len(_css):
        _c = _css[_i]
        if _state == "comment":
            if _css[_i:_i + 2] == "*/":
                _state = None
                _i += 2
                continue
        elif _state in ("'", '"'):
            if _c == chr(92):
                _i += 2
                continue
            if _c == _state:
                _state = None
        elif _css[_i:_i + 2] == "/*":
            _state = "comment"
            _i += 2
            continue
        elif _c in ("'", '"'):
            _state = _c
        elif _c == "{":
            _depth += 1
        elif _c == "}":
            _depth -= 1
            if _depth < 0:
                raise ValueError("%s: stray close brace" % path)
        _i += 1
    if _depth != 0 or _state is not None:
        raise ValueError("%s: unbalanced braces or unterminated string/comment" % path)

# Cache wiring: every ${{ steps.<id>.outputs.<name> }} the workflow reads
# must be written by that step's run block, and every ${{ env.<name> }} it
# reads must be defined in a workflow/job/step env: block. A typoed output
# or an undefined env name expands empty in the runner, so a cache key or
# restore prefix built from it silently never matches: the zig restore
# prefix was built from an env name no env: block defines while the key
# itself carried the runner shell var of the same spelling. A step whose
# `if:` compares cache-matched-key against its cache step is likewise
# dead unless that cache step sets restore-keys: without them the matched
# key is only ever the exact key or empty, so the comparison can never
# fire. Both are properties of the parsed workflow, checked here rather
# than by grepping spellings that comments also contain.
def _walk(node):
    if isinstance(node, dict):
        for _v in node.values():
            yield from _walk(_v)
    elif isinstance(node, list):
        for _v in node:
            yield from _walk(_v)
    elif isinstance(node, str):
        yield node

_workflow = yaml.load(open(".github/workflows/ci.yml"), Loader=StrictLoader)
_env_defined = set()
_env_defined.update((_workflow.get("env") or {}).keys())
_outputs_written = {}
_steps_by_id = {}
for _job in (_workflow.get("jobs") or {}).values():
    _env_defined.update((_job.get("env") or {}).keys())
    for _step in (_job.get("steps") or []):
        _env_defined.update((_step.get("env") or {}).keys())
        if _step.get("id"):
            _steps_by_id[_step["id"]] = _step
            _written = set()
            for _m in re.finditer(r'["\']([A-Za-z_][A-Za-z0-9_-]*)=', _step.get("run", "")):
                _written.add(_m.group(1))
            # Action-provided outputs of a uses: step (cache-hit,
            # cache-matched-key) are written by the action, not a run block.
            if str(_step.get("uses", "")).startswith("actions/cache@"):
                _written.update(("cache-hit", "cache-matched-key", "cache-primary-key"))
            _outputs_written[_step["id"]] = _written
for _text in _walk(_workflow):
    for _m in re.finditer(r"\$\{\{\s*steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)\s*\}\}", _text):
        if _m.group(2) not in _outputs_written.get(_m.group(1), set()):
            raise ValueError("workflow reads steps.%s.outputs.%s but that step never writes it" % (_m.group(1), _m.group(2)))
    for _m in re.finditer(r"\$\{\{\s*env\.([A-Za-z_][A-Za-z0-9_]*)\s*\}\}", _text):
        if _m.group(1) not in _env_defined:
            raise ValueError("workflow reads env.%s but no env: block defines it, so it expands empty" % _m.group(1))
for _job in (_workflow.get("jobs") or {}).values():
    for _step in (_job.get("steps") or []):
        _cond = _step.get("if", "")
        if isinstance(_cond, str) and "cache-matched-key" in _cond:
            for _m in re.finditer(r"steps\.([A-Za-z0-9_-]+)\.outputs\.cache-matched-key", _cond):
                _cache_step = _steps_by_id.get(_m.group(1), {})
                if "restore-keys" not in (_cache_step.get("with") or {}):
                    raise ValueError("step %s compares cache-matched-key of %s, which sets no restore-keys, so the comparison can never fire" % (_step.get("name"), _m.group(1)))
PYEOF
    then
        printf 'check_scripts: the workflow, dependabot config, menu JSON or registry TOML failed to parse (duplicate keys included), or a GUI/docs SVG, tracked HTML tag balance, or shipped stylesheet brace balance failed\n' >&2
        status=1
    fi
    ((status == 0)) || return 1
    printf 'check_scripts: %d inline Python client(s) compile and the workflow, dependabot config, menu JSON, registry TOML, GUI/docs SVGs, HTML tag balance and stylesheet braces parse\n' "$count"
}

# A test block only runs when src/test_root.zig reaches its file, directly or
# through another import, so a new test file nobody imports compiles clean and
# runs nowhere: the suite stays green with its tests silently absent. This
# walks the static @import graph from the test root and fails on every tracked
# source holding a test declaration that walk does not reach, and on every
# test-bearing source not named directly in the root: transitive reach can
# vanish with one import refactor while the suite stays green, so a note
# nobody reads is the silent-loss case this check exists to close. Every spelling
# counts — `test "name" {`, anonymous `test {`, and `test decl {` — or a file
# using one of the others held tests this walk never looked for. An unreadable
# file fails by name rather than counting as test-free. The walk follows every
# literal import textually, including conditional ones (runner.zig's
# `if (embed_stubs) @import(...) else void`), so it can over-count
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
    # the tree is kept); "." and empty segments drop. The old regex loop
    # removed only the "/../" text and relied on a `%/*` strip for the
    # segment before it, right for one ".." but wrong for two: its
    # greedy first group swallows the earlier "..", so "a/b/../../c"
    # became "a/b/c" and files reached only through a double-".."
    # import were queued under names that do not exist and never walked.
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
        # A queued file the walk cannot read would otherwise end its
        # branch silently: grep's failure is swallowed below and every
        # test-bearing file only it imports reads as unreached (or, when
        # it carries no tests itself, the loss never surfaces at all).
        # Fail by name here so an unreadable or vanished import target
        # is never a silent shrink of the reached set.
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
    # Collection proof beyond file reach: the walk above proves every
    # test-bearing file is imported, not that the compiler collected
    # its tests (a comptime-false conditional import reaches textually
    # and collects nothing). Zig 0.17's test runner has no --list (it
    # panics on unknown args), so the collected set is read from the
    # newest cached test binary this tree's `zig build test` produced:
    # every collected test's qualified name is baked into rodata.
    # No binary yet (this step runs alone on a clean tree) is not a
    # failure here -- the test step that precedes it in the full gate
    # leaves the binary this reads.
    # A stale binary (older than a tracked source) proves nothing
    # about today's declarations, so it is skipped with a note rather
    # than failing on names added since it was built.
    # A current binary that lacks a declared name is a failure: the
    # name is absent from the collected set even though its file is
    # reached.
    local test_bin="" candidate cache_root
    for cache_root in "${ZIG_LOCAL_CACHE_DIR:-}" "${ZIG_GLOBAL_CACHE_DIR:-}" "$PWD/.zig-cache"; do
        [[ -n "$cache_root" ]] || continue
        for candidate in "$cache_root"/o/*/test; do
            [[ -f "$candidate" && -x "$candidate" ]] || continue
            if [[ -z "$test_bin" || "$candidate" -nt "$test_bin" ]]; then
                test_bin="$candidate"
            fi
        done
    done
    local stale_src=""
    if [[ -n "$test_bin" ]]; then
        while IFS= read -r -d '' tsrc; do
            if [[ "$tsrc" -nt "$test_bin" ]]; then
                stale_src="$tsrc"
                break
            fi
        done < <(git ls-files -z 'src/')
        if [[ -n "$stale_src" ]]; then
            printf 'check_tests: collected-test binary %s predates %s, so collection proof skipped (run the test step to refresh it)\n' "$test_bin" "$stale_src"
            test_bin=""
        fi
    fi
    if [[ -n "$test_bin" ]]; then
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
                strings -e S "$test_bin" >"$collected_file" 2>/dev/null || true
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
    fi
    ((status == 0)) || return 1
    printf 'check_tests: all %d test-bearing source(s) are reached from %s\n' "$total" "$root"
}

# The shipped SBOM, validated as the inventory downstream scanners consume
# it: build.zig re-checks the pins it transcribes at configure, but a
# malformed document (invalid JSON, a dependency ref no component carries,
# a licenseFile the install never ships, a component with no license) would
# still install silently. This parses the generated document, resolves
# every dependsOn ref, and cross-checks each pinned component against the
# manifest it transcribes (build.zig.zon for zig-toml, tests/requirements.txt
# for the Python pair, the vendored bytes for VanJS). When the host carries
# the -Dhost/-Dfltk headers it also builds those inventories and requires
# the system component to carry the exact version the header declares, the
# same rule build.zig enforces at configure; a host without them skips only
# that branch, never the default inventory. Each skipped branch says so by
# name below, so a host missing both headers cannot read as a full pass.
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
    python3 - "$sbom" <<'PYEOF' || status=1
import hashlib, json, re, sys

sbom_path = sys.argv[1]
doc = json.load(open(sbom_path))
errors = []

def fail(msg):
    errors.append(msg)

if doc.get("bomFormat") != "CycloneDX" or doc.get("specVersion") != "1.5":
    fail("not a CycloneDX 1.5 document")

components = doc.get("components", [])
by_ref = {}
for comp in components:
    ref = comp.get("bom-ref")
    if not ref:
        fail("component %r has no bom-ref" % comp.get("name"))
        continue
    if ref in by_ref:
        fail("duplicate bom-ref %s" % ref)
    by_ref[ref] = comp
    name = comp.get("name", "?")
    if not comp.get("licenses"):
        fail("component %s carries no license" % name)
    for lic in comp.get("licenses", []):
        lic_id = lic.get("license", {}).get("id", "")
        if lic_id == "NOASSERTION":
            fail("component %s license is NOASSERTION" % name)

root_ref = doc.get("metadata", {}).get("component", {}).get("bom-ref")
known = set(by_ref) | ({root_ref} if root_ref else set())
for dep in doc.get("dependencies", []):
    if dep.get("ref") not in known:
        fail("dependency ref %r is not a component" % dep.get("ref"))
    for target in dep.get("dependsOn", []):
        if target not in known:
            fail("dependsOn target %r (from %r) is not a component" % (target, dep.get("ref")))

def component_named(name):
    for comp in components:
        if comp.get("name") == name:
            return comp
    return None

zon = open("build.zig.zon").read()

toml = component_named("zig-toml")
if toml is None:
    fail("zig-toml component missing")
else:
    props = {p.get("name"): p.get("value") for p in toml.get("properties", [])}
    zig_hash = props.get("zine:zigContentHash", "")
    if not zig_hash or zig_hash not in zon:
        fail("zig-toml zigContentHash %r is not the build.zig.zon pin" % zig_hash)
    m = re.search(r'sam701/zig-toml\.git#([0-9a-f]{40})', zon)
    if not m or m.group(1) not in toml.get("bom-ref", ""):
        fail("zig-toml bom-ref does not carry the build.zig.zon commit pin")
    lic_file = props.get("zine:licenseFile", "")
    if lic_file != "share/licenses/zine/zig-toml.LICENSE":
        fail("zig-toml licenseFile is %r" % lic_file)

van = component_named("vanjs")
if van is None:
    fail("vanjs component missing")
else:
    digest = hashlib.sha256(open("src/gui/van.min.js", "rb").read()).hexdigest()
    hashes = [h.get("content") for h in van.get("hashes", [])]
    if digest not in hashes:
        fail("vanjs hashes do not carry the vendored bytes digest")
    props = {p.get("name"): p.get("value") for p in van.get("properties", [])}
    if props.get("zine:licenseFile") != "share/licenses/zine/van.LICENSE":
        fail("vanjs licenseFile is %r" % props.get("zine:licenseFile"))

requirements = open("tests/requirements.txt").read()
for pkg in ("websocket-client", "PyYAML"):
    comp = component_named(pkg)
    if comp is None:
        fail("%s component missing" % pkg)
        continue
    m = re.search(re.escape(pkg) + r"==([^ \\\n]+)", requirements)
    if not m:
        fail("tests/requirements.txt does not pin %s" % pkg)
        continue
    if comp.get("version") != m.group(1):
        fail("%s SBOM version %r is not the requirements.txt pin %r" % (pkg, comp.get("version"), m.group(1)))
    hashes = [h.get("content") for h in comp.get("hashes", [])]
    if not hashes or any(h not in requirements for h in hashes):
        fail("%s SBOM hashes are not the requirements.txt hashes" % pkg)
    if comp.get("scope") != "excluded":
        fail("%s scope is %r, expected excluded (test/gate only)" % (pkg, comp.get("scope")))

import os
installed = []
if os.path.isdir("zig-out/share/licenses"):
    for dirpath, _dirs, files in os.walk("zig-out/share/licenses"):
        for f in files:
            installed.append(os.path.relpath(os.path.join(dirpath, f), "zig-out"))
# No license files installed is a failure, not a skipped branch: build.zig
# installs zig-toml.LICENSE and van.LICENSE (and the own LICENSE) on every
# target, so an empty directory means the install step did not ship what the
# inventory claims. Passing here would let a broken install ref read as a
# full SBOM pass. Fail by name, like the missing-document case above.
if installed:
    for comp in components:
        for prop in comp.get("properties", []):
            if prop.get("name") == "zine:licenseFile" and prop.get("value") not in installed:
                fail("licenseFile %r for %s was not installed" % (prop.get("value"), comp.get("name")))
else:
    fail("no license files under zig-out/share/licenses, so licenseFile installs were not checked")

if errors:
    for e in errors:
        print("check_sbom: %s" % e, file=sys.stderr)
    sys.exit(1)
print("check_sbom: %d components, pins and refs resolve" % len(components))
PYEOF
    if [[ -f /usr/include/wasmer.h ]]; then
        zig build sbom -Dhost=true -p .scratch/sbom-host --summary all || status=1
        local host_sbom=.scratch/sbom-host/share/zine/sbom/zine.cdx.json
        python3 - "$host_sbom" <<'PYEOF' || status=1
import json, re, sys
doc = json.load(open(sys.argv[1]))
header = open("/usr/include/wasmer.h").read()
def define(name):
    m = re.search(r"#define %s\s+([0-9]+)" % name, header)
    return m.group(1) if m else None
major, minor, patch = (define("WASMER_VERSION_" + part) for part in ("MAJOR", "MINOR", "PATCH"))
expected = "%s.%s.%s" % (major, minor, patch) if None not in (major, minor, patch) else None
comp = next((c for c in doc.get("components", []) if c.get("name") == "wasmer"), None)
if comp is None:
    print("check_sbom: -Dhost inventory has no wasmer component", file=sys.stderr); sys.exit(1)
if expected is None:
    print("check_sbom: wasmer.h declares no WASMER_VERSION triple", file=sys.stderr); sys.exit(1)
if comp.get("version") != expected or "@" + expected not in comp.get("bom-ref", ""):
    print("check_sbom: wasmer version %r is not the header triple %r" % (comp.get("version"), expected), file=sys.stderr); sys.exit(1)
if not comp.get("licenses"):
    print("check_sbom: wasmer component carries no license", file=sys.stderr); sys.exit(1)
print("check_sbom: -Dhost wasmer entry names %s" % expected)
PYEOF
    else
        # Not a silent pass: name the skipped branch in the durable step
        # summary as well as the log, so a run page shows the -Dhost entry
        # was never checked instead of reading the step as a full pass.
        printf 'check_sbom: skipped: /usr/include/wasmer.h not present, so the -Dhost wasmer entry was not checked\n'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'check_sbom: skipped: /usr/include/wasmer.h not present, so the -Dhost wasmer entry was not checked\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    local fltk_header=""
    if [[ -f /usr/include/fltk1.3/FL/Enumerations.H ]]; then
        fltk_header=/usr/include/fltk1.3/FL/Enumerations.H
    elif [[ -f /usr/include/FL/Enumerations.H ]]; then
        fltk_header=/usr/include/FL/Enumerations.H
    fi
    if [[ -n "$fltk_header" ]]; then
        zig build sbom -Darch=x86_64 -Dfltk=true -p .scratch/sbom-fltk --summary all || status=1
        local fltk_sbom=.scratch/sbom-fltk/share/zine/sbom/zine.cdx.json
        python3 - "$fltk_sbom" "$fltk_header" <<'PYEOF' || status=1
import json, re, sys
doc = json.load(open(sys.argv[1]))
header = open(sys.argv[2]).read()
def define(name):
    m = re.search(r"#define %s\s+([0-9]+)" % name, header)
    return m.group(1) if m else None
major, minor, patch = (define("FL_" + part + "_VERSION") for part in ("MAJOR", "MINOR", "PATCH"))
expected = "%s.%s.%s" % (major, minor, patch) if None not in (major, minor, patch) else None
comp = next((c for c in doc.get("components", []) if c.get("name") == "fltk"), None)
if comp is None:
    print("check_sbom: -Dfltk inventory has no fltk component", file=sys.stderr); sys.exit(1)
if expected is None:
    print("check_sbom: FLTK header declares no version triple", file=sys.stderr); sys.exit(1)
if comp.get("version") != expected or "@" + expected not in comp.get("bom-ref", ""):
    print("check_sbom: fltk version %r is not the header triple %r" % (comp.get("version"), expected), file=sys.stderr); sys.exit(1)
print("check_sbom: -Dfltk fltk entry names %s" % expected)
PYEOF
    else
        printf 'check_sbom: skipped: no FLTK Enumerations.H under /usr/include, so the -Dfltk entry was not checked\n'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'check_sbom: skipped: no FLTK Enumerations.H under /usr/include, so the -Dfltk entry was not checked\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    ((status == 0)) || return 1
}

# The link properties the shipped native executables are only able to carry,
# read out of the linked artifact rather than assumed from build.zig. The rest of
# the usual hardening set is unavailable here and each exclusion is deliberate:
# the images load at a fixed 0x70000000 so the low addresses stay free for guest
# PEs, which rules out PIE; a static binary has no dynamic relocations, so RELRO
# and BIND_NOW have nothing to protect; and Zig's stack protector requires libc,
# whose dynamic loader would give up the self-contained static artifact. What
# survives is a non-executable stack, and a static link, so an INTERP segment
# here means the link changed rather than that the check got stricter.
#
# Both native targets are built first so the step stands alone; in the gate the
# two build steps above already produced them and this is a cache hit.
#
# The gate runs a step inside `if ! ...`, which suspends errexit for the whole
# body, so a build that fails here would be followed by a check of whatever the
# previous step left in zig-out: the stale binaries carry the same headers the
# step looks for, it prints its pass line, and the gate reports success on a
# build that never happened. The status is collected here instead, the way
# check_c and check_web do, and the function returns before it reads a file.
hardening() {
    local status=0
    zig build --summary all || status=1
    zig build -Darch=x86_64 --summary all || status=1
    if ((status != 0)); then
        printf 'hardening: a build failed, so the linked artifacts were not checked\n' >&2
        return 1
    fi
    local binary headers stack_flags
    for binary in zig-out/bin/zine.x86 zig-out/bin/zine.x86_64; do
        # A missing file is its own failure: readelf's error is not the
        # diagnosis, and running the checks on its empty output reports the
        # artifact as having unstated stack permissions.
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
        # Not a silent pass: this step builds without -Dhost, so a plain
        # gate run never produces zine-host and its cc-link hardening was
        # not checked. Name the skip in the log and the durable summary
        # the way check_sbom names its header-gated branches, instead of
        # letting the pass line below read as if every shipped artifact
        # was checked.
        printf 'hardening: skipped: zig-out/bin/zine-host not present (this step builds without -Dhost), so its PIE/RELRO/BIND_NOW/non-exec-stack properties were not checked\n'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf 'hardening: skipped: zig-out/bin/zine-host not present (this step builds without -Dhost), so its PIE/RELRO/BIND_NOW/non-exec-stack properties were not checked\n' >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
        fi
    fi
    printf 'hardening: both native executables are static with a non-executable stack\n'
}

# The benchmark harness must prove its own verdicts before anyone
# reads a rate from it: tests/benchmark.sh decides what a mode's
# lines mean (rank tag, case order, wall floor, A/A spread), and a
# harness that passes a stale binary or a doubled workload would
# pass any regression dressed the same way. This step runs only the
# host pair at a 200 ms guest budget: no zine build, no wasm, no wine
# (each is its own slow door; the gate already builds zine elsewhere,
# and modes 3-8 verdicts rest on the same run() this step exercises).
#
# Sixteen verdicts, each against a constructed wrong run:
#   1. unchanged host binary twice (A/A): accepted, and the A/A line
#      says the pair agreed. Mode 2's 32-bit binary cannot build
#      everywhere, so only mode 1 must appear; a missing 32-bit
#      compiler SKIPs that mode inside benchmark.sh and is not a
#      failure here.
#   2. the same binary prebuilt with a different rank (a stale or
#      foreign binary at a supplied path): refused — the script exits
#      1 and prints no "Benchmark complete." success banner.
#   3. a binary printing the right tagged lines instantly, far under
#      the guest budget its rates claim (a doubled sample in the only
#      form exact on any machine): refused as INCONCLUSIVE — exit 1
#      and an INCONCLUSIVE line, no success banner.
#   4. a stateful binary whose second A/A run prints rates 1000x the
#      first (a planted spread past the noise floor): the pair must
#      be INCONCLUSIVE, not "agree within 2x". This is the verdict
#      aa_within() exists for; case 1 alone cannot tell a working
#      comparison from one that never compares.
#   5. slow binaries whose tagged lines carry no number, or a zero
#      rate: refused by name (the unit words alone used to pass in
#      order, and A/A "agreed" on zero extracted rates). A printed 0
#      is a run that did no counted work, not a stable measurement,
#      so identical zero runs must not read as A/A agreement either.
#   6. a leading-zero budget (08): normalised to decimal instead of
#      dying as an octal arithmetic error before any mode runs.
#   7. a forged line carrying a positive integer beside a negative
#      printed rate ("999 -50 Kops/s"): refused, because the rate is
#      the token immediately before the unit and exactly one integer
#      token may appear on the line -- the any-integer-field scan
#      read the 999 as the rate and printed A/A agreement over it.
#   8. every mode skipped (no compiler, no zine, no guest PE):
#      refused with exit 1 and no success banner, because a run that
#      measured nothing must not read as a passed benchmark.
#   9. a binary whose tag has this run's rank as a prefix
#      ("benchgate-extra" for rank "benchgate"): refused, because
#      the rank must be the whole token, not a substring -- a
#      prefix match banked a foreign-tagged binary's rates under
#      this run's fingerprint, A/A agreement included.
#  10. a binary replaced during its own single run (ROUNDS=1, the
#      default the A/A path uses): refused INCONCLUSIVE, because a
#      re-fingerprint only after round 1 let the header name the
#      bytes it started as over rates from other bytes, with the
#      second A/A header showing a third hash and no line naming
#      the disagreement.
#  11. an even-round median with no python3 on PATH: the exact
#      (a+b)/2, not the lower middle value flagged inexact on the
#      "[median of N rounds]" line a reader quotes.
#  12. a binary that replaces itself with different bytes (equal
#      printed rates) on its first A/A invocation: refused as
#      INCONCLUSIVE, because the two "identical" runs executed
#      different builds. run() used to re-fingerprint only under
#      ROUNDS>1, so this default single-sample path printed A/A
#      agreement over two different fingerprints and exited 0.
#  13. a leading-zero all-zero budget (00): refused by name before
#      any mode runs. "00" slipped the literal-0 pattern, normalised
#      to a 0 ms budget, and printed rates for work that never ran.
#  14. pooled rounds whose per-round extraction does not find the
#      four rates run_once() accepted: refused by name. The median
#      line was already guarded on a full count, but the round was
#      dropped silently and the run still printed its success
#      banner over fewer samples than ROUNDS claimed.
#  15. an all-zero host budget ("000"): refused by name, because
#      the dedicated case pattern matched only the single token
#      "0" -- "000" normalised to a zero wall floor over zero
#      guest work, and the A/A pair agreed on rates for a run
#      that measured nothing.
# The scratch binaries are built here and handed to benchmark.sh by
# path; benchmark.sh preserves supplied binaries, so the prebuilt
# ranks are exactly what its run() judges.
check_bench() {
    local scratch=".scratch/bench-check"
    mkdir -p "$scratch"
    local status=0
    # The host binaries are built here, with known ranks, and handed
    # to benchmark.sh by path (which preserves supplied binaries).
    # This step needs a C compiler; the gate's preflight already
    # requires zig and cc is zig cc's fallback inside benchmark.sh,
    # so build with zig cc and fail by name if it cannot.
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
    # The planted fault is a doubled sample in the only form exact
    # on any machine: a run whose wall time cannot cover the budget
    # its rates claim. A sleep-based plant would flake with the
    # clock it tests.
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
    # 6. Leading-zero budgets are decimal, not octal: 08 must not die
    # in positive_int arithmetic or reach the guest C parse as 08.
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
    # one-token-before-the-unit parse can refuse it, and it must do
    # so by name with no success banner and no A/A agreement line:
    # the any-field scan used to bank the 999 as the rate.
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
    # and modes 3-8 on the skipped build. The run measured nothing,
    # so it must refuse by name, exit 1, and print no success banner.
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
    # ("benchgate-extra"): the rank is the whole token, so a
    # prefix match must refuse it -- including banking no A/A
    # agreement over its rates. Slow enough to clear the wall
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
    # lands mid-run, so the header fingerprint names the mutator
    # over rates the replacement would print. Only a
    # re-fingerprint after the single round can refuse it, and the
    # verdict is INCONCLUSIVE (the bytes, not the code, changed).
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
    # two-round host run. The median line must carry the exact
    # value with no inexact flag: the lower middle value is not
    # the median, and a reader quoting that line quoted it as one.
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
    # build, so the agreement line must not print. The replacement
    # carries the same rates but different bytes (an extra comment
    # line), which is exactly the change a fingerprint exists to
    # catch and rates cannot. The fake copies the replacement onto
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
    # The literal-0 pattern missed "00", it normalised to 0 ms, and
    # the host loops ran no work against a 0 ms wall floor. Refuse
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
    # tagged lines are not the four cases), so the mode fails and
    # no median pools the surviving round as if it were the claimed
    # two. The extra line is a fifth case-named line, which the
    # units-in-order check catches; without the refusal the run
    # would bank round 1's rates and print a median line over one
    # sample labelled as two rounds. slow enough (sleep 1) to clear
    # the wall floor so only the line-count refusal can fire.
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
    # 15. All-zero host budget ("000"): the case pattern that used
    # to guard ZINE_BENCH_DURATION_MS matched only the single
    # token "0", so "000" normalised to a zero wall floor over
    # zero guest work and the A/A pair agreed over rates measured
    # from nothing -- exit 0 and a success banner. The fake
    # binary is slow enough to clear any nonzero floor, so only
    # the budget refusal itself can catch it, and it must name
    # the variable with no success banner.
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
    # 16. An inherited tracing/profiling variable (ZINE_TRACE here,
    # set to empty -- config.zig treats presence, even empty, as on):
    # refused before any mode runs, by name, with no success banner.
    # Such variables reach every guest mode (a spawned child inherits
    # them), so guest rates measured with instrumentation inside the
    # timed loops while host modes ran untraced -- and the run still
    # printed "Benchmark complete." The fake runs no zine build, so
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
# value is a configuration error here, not a fuzz run. Zig's build would
# otherwise take a non-numeric value as a usage error with no name for the
# variable at fault, and a zero would run no inputs and report success.
fuzz() {
    local seconds="${ZINE_FUZZ_SECONDS:-10}"
    # 10# forces decimal, as benchmark.sh positive_int() does: a bare
    # $seconds in (( )) reads a leading zero as octal, so "08" died
    # with an unnamed arithmetic error and "010" read as 8 -- and the
    # raw token then reached -Dfuzz-seconds= verbatim, so the run the
    # gate budgeted as one number executed another (or none).
    # Normalise before the zero check (so "00" refuses too) and pass
    # only the normalised value to zig.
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
# directory or the toolchain's own lib path shows up as a byte difference
# rather than as a report the maintainers have to take on trust. The wasm
# targets ship to browsers and the DLLs ship as the external-stub set, so
# both count as artifacts a rebuild must match; stripping already removes
# their DWARF in safe mode today, and comparing them is what stops a
# re-enabled debug-info path from leaking checkout paths back in unnoticed.
#
# The second build also runs under a different locale and timezone, which is
# what makes the two runs independent of the ambient environment rather than
# merely of the path. A sort order, a formatted date or a number format that
# reached an artifact would agree under the pinned LC_ALL/TZ both runs
# otherwise share, so the variation is what proves the toolchain ignores them.
#
# The second build is cold: the copy carries only what reaches the compiler, so
# it has no .zig-cache of its own and recompiles from scratch. That is the point,
# not the cost. A warm cache would prove only that Zig's cache is stable, not
# that the artifacts are. The copy having no cache directory of its own is not
# enough: the gate header above pins ZIG_LOCAL_CACHE_DIR to an absolute path in
# the main checkout, so a plain `zig build` inside the copied tree still hits
# the first build's entries and reports `cached` in milliseconds (verified:
# the copy build took 0.3 s and compared a file against itself). Each
# second-build subshell therefore repoints both caches and the package dir at
# the copy's own scratch subtree, which starts empty and recompiles. The
# source copy is made under the gitignored
# .scratch/ directory and removed on the way out, so the step writes inside the
# project and not into whatever TMPDIR happens to be (on many hosts that is a
# tmpfs, and two full install trees plus a cold cache do not belong in RAM).
#
# Removal happens on return, not only at script exit: an EXIT trap set here
# would otherwise keep both install trees and the cold cache on disk for
# every later gate step (and a restored EXIT trap would also survive a
# failed step's `exit 1` only by accident of process exit). A single-quoted
# trap body reading the global at trap time also removed whatever path a
# reused variable later named; clearing the trap and removing the local
# path explicitly keeps cleanup scoped to this step. The main loop's
# INT/TERM trap still exits the process mid-step, and an EXIT trap armed
# only for that path removes the scratch on the way out.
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
    # dependency from disk rather than over the network. LICENSE comes
    # along too: build.zig installs it (share/licenses/zine/LICENSE) on
    # every target, so a tree without it fails the second build before
    # any comparison, as it did when the install was added without
    # updating this copy list.
    cp -a src build.zig build.zig.zon LICENSE "$scratch/tree/" || status=1
    # build.zig embeds tests/requirements.txt to check the SBOM pins, so the
    # copied tree needs it or the second build fails before comparing bytes.
    mkdir -p "$scratch/tree/tests" && cp -a tests/requirements.txt "$scratch/tree/tests/" || status=1
    # Unreadable/missing key input means no reuse, said out loud: without
    # zig-pkg the copied tree fetches the pinned TOML over the network, so
    # name that fetch (and its time) instead of silently changing the second
    # build's inputs. The comparison still runs; the log now shows why the
    # second build was cold in a second way too.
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
    # resolves the pinned TOML from the copy, never the network and never the
    # main checkout's package dir.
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
    # Every target is compared even when the first one fails: a report of what
    # the gate is about to reject is worth more than the first difference, and
    # either result failing the step is the point.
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
# selected against matched indices, so a duplicate would read as unknown
# and name every known step instead of saying the repeat was ignored.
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
# script mid-step: without a record the summary loses the step times already
# collected, the very evidence a slow or flaky step leaves behind. Trapping
# TERM/INT appends them before exiting; the trap is cleared where a step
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
    # the last command decides the result and an earlier failure is printed and
    # then forgotten. A step that needs errexit has to return the status of the
    # command that failed rather than the status of the last one it ran.
    #
    # Word splitting is what runs each step; the command in step_commands
    # is a literal from this file, not input. No SC2086 suppression is
    # needed here: shellcheck does not flag an unquoted expansion in
    # command position, which is the intentional-splitting case (verified
    # by running shellcheck with the old bare disable removed).
    if ! ${step_commands[$i]}; then
        printf 'FAILED: %s: %s (after %ss)\n' "${step_names[$i]}" "${step_commands[$i]}" "$((SECONDS - start))" >&2
        # The passing path prints a step-times summary at the end; a failure
        # used to print none, so the record of how long every earlier step
        # took (and that this one was the slow one) existed only if someone
        # had kept the whole log. Print it here too, with the failed step's
        # own time included, before naming what was skipped.
        step_times+=("${step_names[$i]} $((SECONDS - start)) FAILED")
        printf 'step times (seconds): %s\n' "${step_times[*]}" >&2
        printf 'selected-steps total so far: %ss (preflight and remaining steps excluded)\n' "$((SECONDS - gate_start))" >&2
        # In CI each step is its own `check.sh <step>` invocation, so this
        # per-invocation summary alone gives no run-level record to compare
        # a later run against. Append the same lines to GITHUB_STEP_SUMMARY
        # when the runner provides it, so the run page keeps the durations
        # (and the failure) after the log scrolls away. Locally the variable
        # is unset and nothing is written.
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
# gate_start) is excluded, and in CI each step is its own invocation
# whose preflight repeats. Say so instead of printing a total a later
# comparison reads as whole-gate wall time.
if (($# == 0)); then
    printf 'selected-steps total: %ss (all steps; preflight excluded)\n' "$((SECONDS - gate_start))"
else
    printf 'selected-steps total: %ss (selected steps only; preflight and unselected steps excluded)\n' "$((SECONDS - gate_start))"
fi
# Keep the durations where a later run can be compared: in CI the step
# summary is the durable form of the log's step-times line, and locally it
# is simply absent. Writing is best-effort so a summary failure can never
# turn a passing gate red.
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
