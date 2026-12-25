#!/usr/bin/env bash
# benchmark.sh: run the CPU benchmark across all available execution modes
#
# Modes tested:
#   1. Linux native 64-bit
#   2. Linux native 32-bit
#   3. Wine 32-bit
#   4. Zine native (Win32 PE on x86-linux)
#   5. Zine interpreted (x86 software interpreter)
#   6. Zine WASM via wasmtime
#   7. Zine WASM via wasmer
#   8. Zine WASM via zine-host (JIT enabled)
#
# Environment:
#   ZINE_BENCH_DIR       scratch directory for the built binaries
#                        (default .scratch/benchmark; timed zine builds
#                        install into <dir>/prefix, never zig-out/bin)
#   ZINE_BENCH_WIN32     path of the Win32 PE built from tests/cpubench_win32.c
#   ZINE_BENCH_WIN32_SLOW  path of the short-budget PE the interpreters run
#   ZINE_BENCH_MS        guest ms per test for the near-native modes
#   ZINE_BENCH_BATCH     loop iterations between clock reads, same modes
#   ZINE_BENCH_MS_SLOW   guest ms per test for the interpreter modes
#   ZINE_BENCH_BATCH_SLOW  loop iterations between clock reads, interpreter modes
#   ZINE_BENCH_LINUX64   path of the host 64-bit benchmark binary
#   ZINE_BENCH_LINUX32   path of the host 32-bit benchmark binary
#   ZINE_BENCH_KEEP      set to keep those files instead of deleting them
#   ZINE_BENCH_RANK      rank string the guest result lines must carry
#                        (default: generated per run; set it to the rank
#                        baked into binaries supplied by path)
#   ZINE_BENCH_DURATION_MS  host-mode guest budget in ms (default 3000;
#                        setting it also takes the short A/A smoke path)
#   ZINE_BENCH_SKIP_BUILD set to skip building zine/wasm/zine-host
#                        (smoke runs over the host modes only)
#   ZINE_BENCH_ROUNDS    runs per mode (default 1 = one sample, no noise
#                        floor; 3+ recommended before quoting a difference)
#   ZINE_BENCH_TIMEOUT, ZINE_BENCH_TIMEOUT_INTERP, ZINE_BENCH_TIMEOUT_WASM
#                        wall-clock seconds a mode may take (positive ints)
#
# Refuse ZINE_VIRTUAL_CLOCK_NS/ZINE_CLOCK_STEP_NS (virtual ticks skew rates)
# and ZINE_TRACE/ZINE_TRACE_INSN/ZINE_PROFILE (any value incl. empty enables
# instrumentation inside guest loops). Unbuildable modes report SKIPPED.

set -euo pipefail
cd "$(dirname "$0")/.."

BENCH_SRC="tests/cpubench_int.c"
BENCH_WIN_SRC="tests/cpubench_win32.c"

# Artifacts live under gitignored .scratch/ and are cleaned up on exit.
SCRATCH="${ZINE_BENCH_DIR:-.scratch/benchmark}"
# Private install prefix: never overwrite shipped safe binaries in zig-out/bin.
BENCH_PREFIX="$SCRATCH/prefix"
BENCH_OPTIMIZE=fast
mkdir -p "$SCRATCH" "$BENCH_PREFIX"
BENCH_WIN32="${ZINE_BENCH_WIN32:-$SCRATCH/cpubench.exe}"
BENCH_WIN32_SLOW="${ZINE_BENCH_WIN32_SLOW:-$SCRATCH/cpubench_slow.exe}"
BENCH_LINUX64="${ZINE_BENCH_LINUX64:-$SCRATCH/cpubench_linux64}"
BENCH_LINUX32="${ZINE_BENCH_LINUX32:-$SCRATCH/cpubench_linux32}"
KEEP="${ZINE_BENCH_KEEP:-}"

# Clean up temp files on exit
cleanup() {
    if [ -n "$KEEP" ]; then return; fi
    # Guard wasm vars with :- since early exit (e.g. exit 2) fires trap before assignment.
    rm -f "$BENCH_LINUX64" "$BENCH_LINUX32" "$BENCH_WIN32" "$BENCH_WIN32_SLOW" "${ZINE_WASM_PLAIN:-}" "${ZINE_WASM_JIT:-}" "$SCRATCH"/*.pdb "$SCRATCH"/mode.log "$SCRATCH"/aa-first.log
    rmdir "$SCRATCH" 2>/dev/null || true
}
trap cleanup EXIT

# Drop stale binary on build failure so modes are skipped, never mismeasured.
drop_stale() { rm -f "$1"; }
# Rank tag baked into every benchmark binary this run builds and
# printed on all four result lines. The tag is fresh per run (or ZINE_BENCH_RANK
# names the tag a supplied binary was built with), so run() refuses a stale or
# foreign binary at a supplied path. Charset-restricted so it
# is grep-safe in both the runner and the guest.
RANK="${ZINE_BENCH_RANK:-}"
if [ -z "$RANK" ]; then
    RANK="rank-$$-$(date +%s)"
fi
case "$RANK" in
    ""|*[!A-Za-z0-9_-]*)
        echo "Error: ZINE_BENCH_RANK must match [A-Za-z0-9_-]+, got <$RANK>" >&2
        exit 2
        ;;
    *)
        ;;
esac

# Host-mode guest budget in ms. The host binary runs DURATION=3 s unless
# ZINE_BENCH_DURATION_MS overrides it at run time (smoke runs); a supplied host
# binary must honour the same override or carry no rank and refuse itself.
# Validated here and, for the other knobs, by positive_int() below. Both
# normalise via 10#, because "000" or "00" as a zero budget would give a 0 ms
# wall floor and rates for work that never ran.
HOST_MS="${ZINE_BENCH_DURATION_MS:-3000}"
case "$HOST_MS" in
    ""|*[!0-9]*)
        echo "Error: ZINE_BENCH_DURATION_MS must be a positive integer (ms), got <$HOST_MS>" >&2
        exit 2
        ;;
    *)
        ;;
esac
# Cap the digits too, as positive_int() below does: an over-long token overflows
# shell arithmetic and could normalise into a small positive budget.
if (( ${#HOST_MS} > 9 )); then
    echo "Error: ZINE_BENCH_DURATION_MS must be a positive integer of at most 9 digits (ms), got <$HOST_MS>" >&2
    exit 2
fi
# 10# keeps a leading-zero budget ("0300") out of the octal trap in
# arithmetic expansion, which would read it as 192 (or error on 08/09).
# Zero is refused by name here, since "00" passes the pattern above.
HOST_MS=$((10#$HOST_MS))
if ((HOST_MS == 0)); then
    echo "Error: ZINE_BENCH_DURATION_MS must be a positive integer (ms), got <${ZINE_BENCH_DURATION_MS:-0}>" >&2
    exit 2
fi

ZINE="$BENCH_PREFIX/bin/zine.x86"
ZINE_WASM="$BENCH_PREFIX/bin/zine.wasm32.wasm"
ZINE_HOST="$BENCH_PREFIX/bin/zine-host"
# Mode 8 executes JIT blocks, which needs a wasm build linked with the
# jit host imports (-Djit_host=true); the plain build only validates
# compilation while the interpreter executes (see AGENTS.md). Both
# builds install to the same zig-out path, so each is copied aside
# under the scratch dir and modes 6-7 and 8 never share bytes: running
# the plain build under --jit and labelling it "JIT enabled" times the
# interpreter plus compile validation, a different workload.
ZINE_WASM_PLAIN="$SCRATCH/zine.wasm32.wasm"
ZINE_WASM_JIT="$SCRATCH/zine_jit.wasm32.wasm"

# Guest milliseconds each test runs. The two software interpreters execute a
# given guest millisecond one to three orders of magnitude slower than native
# code, so at the native 3 s budget the first WASM test alone takes minutes and
# times out. The interpreted modes therefore get a second PE built with a short
# budget; each PE prints its own duration and its rates are per second, so the
# two stay comparable.
DURATION_MS="${ZINE_BENCH_MS:-3000}"
BATCH="${ZINE_BENCH_BATCH:-10000}"
# The clock is read once per batch, so batch and duration together decide
# whether an interpreter finishes a test. Measured: with the 10000-iteration
# default the integer test had not returned after four minutes under the WASM
# interpreter, while the short-budget PE finishes the whole suite in 0.4 s on
# the native interpreter. Under WASM the same PE is still bound by the guest's
# per-iteration clock read, not by the arithmetic, and test 1 does not return
# within 150 s; the WASM modes report that exit status, and
# ZINE_BENCH_BATCH_SLOW is the knob to turn.
DURATION_MS_SLOW="${ZINE_BENCH_MS_SLOW:-100}"
BATCH_SLOW="${ZINE_BENCH_BATCH_SLOW:-200}"

# Wall-clock seconds a mode may take. Each default is sized for the guest budget
# that mode runs, and each can be overridden.
TIMEOUT="${ZINE_BENCH_TIMEOUT:-30}"                    # native binaries
TIMEOUT_INTERP="${ZINE_BENCH_TIMEOUT_INTERP:-180}"    # zine interpreted
TIMEOUT_WASM="${ZINE_BENCH_TIMEOUT_WASM:-300}"        # zine WASM (interpreter)
ROUNDS="${ZINE_BENCH_ROUNDS:-1}"

# Every knob that sizes the work or bounds the run must be a positive
# integer. A zero or negative guest budget builds a PE whose loops exit
# before doing any work and whose rates divide by a fallback budget
# (all zeros); a non-numeric budget fails the guest C parse, and every mode
# reports SKIPPED as if the tool were missing. Refuse here, before any build,
# naming the variable.
positive_int() {
    local name=$1 value=$2
    # 10# forces decimal: bare $value in (( )) reads a leading zero as
    # octal, so 08/019 would end in an arithmetic error that names no variable.
    if [[ ! $value =~ ^[0-9]+$ ]] || ((10#$value == 0)); then
        echo "Error: $name must be a positive integer, got <$value>" >&2
        exit 1
    fi
    # Normalise in the caller's variable (010 -> 10) so every later
    # arithmetic use and the -DDURATION_MS= guest parse see decimal.
    # Cap the digits too: an over-long token overflows shell arithmetic
    # (99999999999999999999 reads back as a small or negative number), so a huge
    # budget could pass as a small positive one.
    if [[ ! $value =~ ^[0-9]{1,9}$ ]]; then
        echo "Error: $name must be a positive integer of at most 9 digits, got <$value>" >&2
        exit 1
    fi
    printf -v "$name" '%s' "$((10#$value))"
}
if [[ -n "${ZINE_VIRTUAL_CLOCK_NS:-}" || -n "${ZINE_CLOCK_STEP_NS:-}" ]]; then
    echo "Error: ZINE_VIRTUAL_CLOCK_NS/ZINE_CLOCK_STEP_NS are set; the guest clock would advance by a fixed step per read, so the rates would be per simulated millisecond, not per wall second. Unset them for a measured run." >&2
    exit 1
fi
for bench_trace_var in ZINE_TRACE ZINE_TRACE_INSN ZINE_PROFILE; do
    if [[ -n "${!bench_trace_var+x}" ]]; then
        echo "Error: $bench_trace_var is set; it turns on tracing/profiling inside every guest mode's timed loops, so the guest rates would measure an instrumented workload the host modes never run. Unset it for a measured run." >&2
        exit 1
    fi
done
positive_int DURATION_MS "$DURATION_MS"
positive_int BATCH "$BATCH"
positive_int DURATION_MS_SLOW "$DURATION_MS_SLOW"
positive_int BATCH_SLOW "$BATCH_SLOW"
positive_int TIMEOUT "$TIMEOUT"
positive_int TIMEOUT_INTERP "$TIMEOUT_INTERP"
positive_int TIMEOUT_WASM "$TIMEOUT_WASM"
positive_int ROUNDS "$ROUNDS"
positive_int HOST_MS "$HOST_MS"

RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

header() { echo -e "\n${BOLD}${CYAN}=== $1 ===${NC}"; }
# skip() is defined here so every caller has it; SKIPPED_MODES is declared with
# the other counters below.
skip()   { echo -e "${YELLOW}  SKIPPED: $1${NC}"; SKIPPED_MODES=$((SKIPPED_MODES + 1)); }
fail()   { echo -e "${RED}  FAILED: $1${NC}"; }

# Modes that were attempted but produced no usable numbers. A run the
# script itself refuses (partial output, result lines not carrying
# this run's rank tag in case order, wall time under the guest budget)
# or that exits non-zero is a failure of that mode, and the script's exit status
# must say so. SKIPPED modes (tool or binary absent before the run starts) do
# not count: the mode never ran.
#
# A wall time below the guest budget is INCONCLUSIVE, not FAILED. It
# proves the guest clock ran ahead of the host wall clock; load and
# preemption only stretch wall time, so they cannot cause it, but a
# virtual or stepped guest clock can, on an unchanged build. The rates are still
# refused, because they are not per wall second, but the verdict blames the
# machine: rerun on a quiet one. Inconclusive also exits 1 at the end, and the
# banner names it separately.
FAILED_MODES=0
INCONCLUSIVE_MODES=0
# Modes never attempted (tool or binary absent). Counted so the final report can
# say how many of the eight modes produced no numbers.
SKIPPED_MODES=0
# Set when a host mode ran the A/A pair (run_aa below); the final
# report says so when none did, so a single-run rate is never read as
# if its noise floor were known.
AA_MEASURED=0

inconclusive() { echo -e "${YELLOW}  INCONCLUSIVE: $1${NC}"; }

# Fingerprint of the bytes about to run: size plus SHA-256. Two runs are only
# comparable when it is the same on both sides; a rebuild between rounds changes
# it. Without bun there is no hash, and the fingerprint says NOHASH, since a
# size alone does not prove the bytes matched. Callers must read NOHASH off the
# printed prefix: every call site captures the output with $(...), and a flag
# set in that subshell would be lost.
fingerprint() {
    local path=$1 size hash=""
    size=$(wc -c < "$path" | tr -d ' ')
    if command -v bun >/dev/null 2>&1; then
        hash=$(bun -e 'const h = new Bun.CryptoHasher("sha256"); h.update(await Bun.file(Bun.argv[1]!).bytes()); console.log(h.digest("hex"));' "$path" | cut -c1-16)
    fi
    if [ -n "$hash" ]; then
        echo "${hash}/size=${size}"
    else
        echo "NOHASH/size=${size}"
    fi
}

# run_once <limit> <reason> <guest_ms> <log> <command...>: the body of a mode.
# Output is streamed and kept, and a non-zero exit reports the status and the
# reason.
#
# A zero exit is not enough either: a guest killed by SIGKILL (OOM,
# timeout's TERM at the limit raced with exit 0) or exiting 0 after
# test 1 leaves numbers that look complete. Refuse any run whose
# result lines are not exactly the four cases, in order, each tagged
# with this run's rank (see RANK above): a count of rate-shaped lines
# alone also passes a run that printed the same case four times, or
# printed rates from a stale binary at a supplied path. Refuse any
# run whose wall time is below the guest budget it ran: its rates are not
# per-second (verdict: INCONCLUSIVE, see above). Both refusals name the
# shortfall; the partial output stays in the log.
#
# The third argument is the guest budget the command's binary was
# built with, so the wall floor is 4 tests x that budget. It is taken in
# milliseconds from date +%s%N, as $SECONDS is too coarse for a short-budget run
# (4 x 100 ms guest, 458 ms wall measured), with 250 ms slack for clock
# resolution and process start-up.
#
# A mode that was attempted and failed makes the script exit 1 at the end, and
# the report says how many did. SKIPPED modes (missing tool or binary) do not
# fail the run.
run_once() {
    local limit=$1 reason=$2 guest_ms=$3 log=$4
    shift 4
    local status=0 floor_ms=$((4 * guest_ms))
    local started_ns ended_ns elapsed_ms
    started_ns=$(date +%s%N)
    timeout "$limit" "$@" 2>&1 | tee "$log" || status=$?
    ended_ns=$(date +%s%N)
    elapsed_ms=$(( (ended_ns - started_ns) / 1000000 ))
    if ((status != 0)); then
        fail "$reason (exit status $status)"
        FAILED_MODES=$((FAILED_MODES + 1))
        return 1
    fi
    local untagged units
    # Rank must be the whole last token: a bare `grep -F "$RANK"` also matches a
    # foreign tag that has this run's rank as a prefix ("benchgate-extra" for
    # rank "benchgate"). Require the token boundary: space before the rank, then
    # end-of-line or whitespace.
    untagged=$({ grep -E 'Kops/s|MB/s|KB/s|iterations/sec' "$log" | grep -vcE " ${RANK}([[:space:]]|$)" || true; })
    if [[ "$untagged" != "0" ]]; then
        fail "$reason ($untagged rate line(s) carry no <$RANK> tag; wrong or stale binary, rates refused)"
        FAILED_MODES=$((FAILED_MODES + 1))
        return 1
    fi
    units=$({ grep -oE '(Kops/s|MB/s|KB/s|iterations/sec) '"$RANK"'([[:space:]]|$)' "$log" | awk '{print $1}' | paste -sd, - || true; })
    case "$units" in
        "Kops/s,MB/s,Kops/s,iterations/sec"|"Kops/s,KB/s,Kops/s,iterations/sec") ;;
        *)
            fail "$reason (tagged result lines are <$units>, not the 4 cases in order; rates refused)"
            FAILED_MODES=$((FAILED_MODES + 1))
            return 1
            ;;
    esac
    # The checks above read only the unit words, so "abc Kops/s" and "0 Kops/s"
    # pass them. Require a numeric rate on each tagged line: a non-numeric line
    # is malformed and refuses as FAILED. A zero rate means the batch that
    # should have filled the budget ran no work (or the count overflowed it),
    # which says nothing about the code under test, and refuses as INCONCLUSIVE.
    # The zero match is textual ('0+'), so a leading zero ("0123") is not one.
    #
    # The rate is the token immediately before the unit, and no other integer
    # token may stand on the line: "1. Integer... 999 -50 Kops/s <rank>" must
    # not pass on the 999. Every reader of a rate uses this rule.
    local tagged_lines last4 tagged_count bad_rates=0
    tagged_lines=$({ grep -E '(Kops/s|MB/s|KB/s|iterations/sec) '"$RANK"'([[:space:]]|$)' "$log" || true; })
    last4=$(printf '%s\n' "$tagged_lines" | tail -n 4)
    tagged_count=$(printf '%s\n' "$last4" | grep -cE '[0-9]+ (Kops/s|MB/s|KB/s|iterations/sec) '"$RANK"'([[:space:]]|$)' || true)
    printf '%s\n' "$last4" | awk '{ if (NF < 2) bad = 1; else { u = NF - 1; if ($(u-1) !~ /^[0-9]+$/) bad = 1; else if ($(u-1) + 0 <= 0) bad = 1; for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/ && i != u-1) bad = 1; } } END { exit bad }' || bad_rates=1
    if [[ "$tagged_count" != "4" ]] || ((bad_rates)); then
        local rates
        rates=$({ grep -oE '[0-9]+ (Kops/s|MB/s|KB/s|iterations/sec)' "$log" | cut -d' ' -f1 || true; })
        if grep -qxE '0+' <<< "$rates"; then
            inconclusive "$reason (a rate printed 0: the batch that should have filled the budget ran no counted work, rates refused; tagged result lines do not carry four positive numeric rates)"
            INCONCLUSIVE_MODES=$((INCONCLUSIVE_MODES + 1))
        else
            fail "$reason (tagged result lines do not carry four positive numeric rates; rates refused)"
            FAILED_MODES=$((FAILED_MODES + 1))
        fi
        return 1
    fi
    if ((elapsed_ms + 250 < floor_ms)); then
        inconclusive "$reason (finished in ${elapsed_ms}ms wall; below the ${floor_ms}ms guest budget, rates refused; rerun on a quiet machine with the real clock)"
        INCONCLUSIVE_MODES=$((INCONCLUSIVE_MODES + 1))
        return 1
    fi
    return 0
}

# run <limit> <reason> <guest_ms> <binaries...> -- <command...>
# One sample per mode (ROUNDS=1, the default) carries no noise floor. With
# ROUNDS>=2 the median per test is printed beside its min/max spread. Rounds
# repeat one mode back to back; they do not interleave modes (the mode order is
# fixed for readability), so they shrink sampling noise without removing drift
# between modes; set ROUNDS=3 before quoting a cross-mode gap. A refused round
# fails the mode at once and is not retried. The fingerprint line names the
# exact bytes and budgets each mode ran, so two runs are comparable only when
# those match.
run() {
    local limit=$1 reason=$2 guest_ms=$3
    shift 3
    local bins=()
    while (($# > 0)) && [[ $1 != "--" ]]; do
        bins+=("$1")
        shift
    done
    shift # the --
    local fps=()
    local b fp_hashless=0 fp_missing=0
    for b in "${bins[@]}"; do
        if [[ -f $b ]]; then
            fps+=("$(basename "$b")=$(fingerprint "$b")")
            # fingerprint() runs in a subshell, so read the verdict off its
            # printed NOHASH/ prefix.
            [[ ${fps[-1]} == *"=NOHASH/"* ]] && fp_hashless=1
        else
            # Record a named binary absent at fingerprint time, so that the
            # checks below see it appear or disappear.
            fps+=("$(basename "$b")=MISSING")
            fp_missing=1
        fi
    done
    local fps_first="${fps[*]:-}"
    local hashless_note=""
    if ((fp_hashless)); then
        hashless_note=" hashless(no bun): fingerprints decide nothing"
    fi
    # A named binary was absent before round 1, so the header cannot name the
    # bytes the rates come from. The mode still runs (the command may recreate
    # it), and the re-fingerprint after the rounds refuses if the bytes changed.
    local missing_note=""
    if ((fp_missing)); then
        missing_note=" missing-binary(no file at header time)"
    fi
    echo "  [run guest_ms=${guest_ms} limit=${limit}s rounds=${ROUNDS} ${fps_first}${hashless_note}${missing_note}] $reason: $*"
    local round log="$SCRATCH/mode.log"
    local -a rates1=() rates2=() rates3=() rates4=()
    for ((round = 1; round <= ROUNDS; round++)); do
        if ! run_once "$limit" "$reason" "$guest_ms" "$log" "$@"; then
            return 0
        fi
        local -a vals=()
        local num
        while IFS= read -r num; do
            vals+=("$num")
        done < <(grep -oE '[0-9]+ (Kops/s|MB/s|KB/s|iterations/sec) '"$RANK"'([[:space:]]|$)' "$log" | awk '{print $1}')
        if ((${#vals[@]} == 4)); then
            rates1+=("${vals[0]}")
            rates2+=("${vals[1]}")
            rates3+=("${vals[2]}")
            rates4+=("${vals[3]}")
        else
            # run_once() accepted exactly four tagged result lines, so the
            # extraction must find exactly four rates. Anything else fails the
            # mode by name, because dropping the round would print a success
            # line over fewer samples than ROUNDS claims.
            fail "$reason (round $round extracted ${#vals[@]} rates, not the 4 run_once() accepted; pooled rates refused)"
            FAILED_MODES=$((FAILED_MODES + 1))
            return 0
        fi
        echo "  [round $round/$ROUNDS done]"
    done
    # Re-fingerprint after the rounds, for every ROUNDS value: a binary rebuilt
    # or replaced meanwhile, even by its own single run, would put rates from
    # other bytes under the header's fingerprint, or pool two binaries into one
    # median. Refuse INCONCLUSIVE rather than print them. A binary missing now
    # records MISSING, as in the header, so a disappearance is a change too.
    local fps_last=""
    for b in "${bins[@]}"; do
        if [[ -f $b ]]; then
            [[ -n $fps_last ]] && fps_last+=" "
            fps_last+="$(basename "$b")=$(fingerprint "$b")"
        else
            [[ -n $fps_last ]] && fps_last+=" "
            fps_last+="$(basename "$b")=MISSING"
        fi
    done
    if [[ "$fps_last" != "$fps_first" ]]; then
        inconclusive "$reason (binaries changed during the run / changed between rounds: <$fps_first> -> <$fps_last>; rates refused)"
        INCONCLUSIVE_MODES=$((INCONCLUSIVE_MODES + 1))
        return 0
    fi
    if ((ROUNDS > 1 && ${#rates1[@]} == ROUNDS)); then
        median_line() {
            local -a v=("$@")
            local sorted a b
            sorted=$(printf '%s\n' "${v[@]}" | sort -n)
            local n=${#v[@]}
            local mid_idx=$((n / 2))
            if ((n % 2 == 1)); then
                printf '%s' "$(printf '%s\n' "$sorted" | sed -n "$((mid_idx + 1))p")"
            else
                a=$(printf '%s\n' "$sorted" | sed -n "${mid_idx}p")
                b=$(printf '%s\n' "$sorted" | sed -n "$((mid_idx + 1))p")
                # Exact median: (a+b)/2 in shell arithmetic, printed as an
                # integer when the sum is even and with ".5" when it is odd. 10#
                # keeps a leading zero decimal; a+b overflows only past 9e18,
                # far above any printed rate.
                local sum=$((10#$a + 10#$b))
                if ((sum % 2 == 0)); then
                    printf '%s' "$((sum / 2))"
                else
                    printf '%s.5' "$((sum / 2))"
                fi
            fi
        }
        echo "  [median of ${ROUNDS} rounds] int=$(median_line "${rates1[@]}") mem=$(median_line "${rates2[@]}") str=$(median_line "${rates3[@]}") sieve=$(median_line "${rates4[@]}")"
        echo "  [spread min..max] int: $(printf '%s\n' "${rates1[@]}" | sort -n | head -1)..$(printf '%s\n' "${rates1[@]}" | sort -n | tail -1) mem: $(printf '%s\n' "${rates2[@]}" | sort -n | head -1)..$(printf '%s\n' "${rates2[@]}" | sort -n | tail -1) str: $(printf '%s\n' "${rates3[@]}" | sort -n | head -1)..$(printf '%s\n' "${rates3[@]}" | sort -n | tail -1) sieve: $(printf '%s\n' "${rates4[@]}" | sort -n | head -1)..$(printf '%s\n' "${rates4[@]}" | sort -n | tail -1)"
    fi
}

# extract_rates <log>: the rate numbers of a log, in case order, one per line:
# the token immediately before the unit. Only called on logs run_once()
# accepted, whose four lines each carry exactly one integer there.
extract_rates() {
    grep -E '(Kops/s|MB/s|KB/s|iterations/sec)' "$1" | awk '{ u=NF-1; if (u>=1) print $(u-1) }' || true
}

# aa_within <logA> <logB>: two identical runs agree within 2x on every rate. The
# factor is wide on purpose: it catches a machine or workload whose numbers move
# by multiples between back-to-back identical runs, not ordinary jitter, and it
# is the only noise floor this script measures. A zero rate never agrees: the
# guest ran no counted work (or the count overflowed).
aa_within() {
    local -a ra=() rb=()
    local num
    while IFS= read -r num; do ra+=("$num"); done < <(extract_rates "$1")
    while IFS= read -r num; do rb+=("$num"); done < <(extract_rates "$2")
    if (( ${#ra[@]} != 4 || ${#rb[@]} != 4 )); then
        return 1
    fi
    local i
    for i in 0 1 2 3; do
        # Integer form of 0.5 <= rb/ra <= 2.0, no float needed.
        # 10# on every operand: a printed rate with a leading zero
        # ("08") is octal in arithmetic, so it errors or reads as a smaller
        # number.
        if (( 10#${ra[i]} <= 0 || 10#${rb[i]} <= 0 || 10#${rb[i]} * 2 < 10#${ra[i]} || 10#${ra[i]} * 2 < 10#${rb[i]} )); then
            return 1
        fi
    done
    return 0
}

# run_aa <limit> <reason> <guest_ms> <binaries...> -- <command...>: run the
# identical command twice (A/A) and compare the accepted rates. The spread
# between the two is the noise floor: beyond 2x on any rate the machine's
# numbers cannot be trusted, so the mode is INCONCLUSIVE. A refused first run is
# not retried: the counters are compared around each run, and any refusal ends
# the pair.
run_aa() {
    local limit=$1 reason=$2 guest_ms=$3
    shift 3
    local failed0=$FAILED_MODES inconclusive0=$INCONCLUSIVE_MODES
    # Fingerprint the named binaries before the first run. run() checks each run
    # against its own header, but the pair is two run() calls, and a binary
    # replaced between them would still compare as two "identical" runs. The
    # bins are the leading args before the "--" separator run() consumes.
    local -a aa_bins=()
    local aa_arg
    for aa_arg in "$@"; do
        [[ $aa_arg == "--" ]] && break
        aa_bins+=("$aa_arg")
    done
    local aa_fps_first="" aa_b
    for aa_b in "${aa_bins[@]}"; do
        if [[ -f $aa_b ]]; then
            [[ -n $aa_fps_first ]] && aa_fps_first+=" "
            aa_fps_first+="$(basename "$aa_b")=$(fingerprint "$aa_b")"
        else
            [[ -n $aa_fps_first ]] && aa_fps_first+=" "
            aa_fps_first+="$(basename "$aa_b")=MISSING"
        fi
    done
    run "$limit" "$reason" "$guest_ms" "$@"
    if ((FAILED_MODES > failed0 || INCONCLUSIVE_MODES > inconclusive0)); then
        return 0
    fi
    cp "$SCRATCH/mode.log" "$SCRATCH/aa-first.log"
    run "$limit" "$reason" "$guest_ms" "$@"
    if ((FAILED_MODES > failed0 || INCONCLUSIVE_MODES > inconclusive0)); then
        return 0
    fi
    AA_MEASURED=1
    local aa_fps_last=""
    for aa_b in "${aa_bins[@]}"; do
        if [[ -f $aa_b ]]; then
            [[ -n $aa_fps_last ]] && aa_fps_last+=" "
            aa_fps_last+="$(basename "$aa_b")=$(fingerprint "$aa_b")"
        else
            [[ -n $aa_fps_last ]] && aa_fps_last+=" "
            aa_fps_last+="$(basename "$aa_b")=MISSING"
        fi
    done
    if [[ "$aa_fps_last" != "$aa_fps_first" ]]; then
        inconclusive "$reason (binaries changed between A/A runs: <$aa_fps_first> -> <$aa_fps_last>; rates refused as inconclusive)"
        INCONCLUSIVE_MODES=$((INCONCLUSIVE_MODES + 1))
        return 0
    fi
    if aa_within "$SCRATCH/aa-first.log" "$SCRATCH/mode.log"; then
        printf '  A/A: two identical runs agree within 2x on every rate\n'
    else
        inconclusive "$reason (A/A identical runs spread beyond 2x; rates refused as inconclusive)"
        INCONCLUSIVE_MODES=$((INCONCLUSIVE_MODES + 1))
    fi
}

# Ensure benchmark source exists
if [ ! -f "$BENCH_SRC" ]; then
    echo "Error: benchmark source not found at $BENCH_SRC"
    exit 1
fi

echo -e "${BOLD}CPU Benchmark Suite${NC}"
echo "Compiling benchmarks..."
echo "Rank tag: $RANK (result lines without it are refused)"

# Compile Linux benchmarks.
# A missing compiler or an unsupported target is tolerated (each mode below
# reports SKIPPED), but the compiler's diagnostics are not discarded and
# warnings are not muted, so "skipped" stays distinguishable from "broken".
if command -v zig &>/dev/null; then
    # Binaries supplied by path are neither dropped nor overwritten; run()
    # judges their rank (or its absence).
    if [ -z "${ZINE_BENCH_LINUX64:-}" ]; then
        drop_stale "$BENCH_LINUX64"
        # The host bench takes the same -DDURATION_MS= budget and rank as the
        # PE, so the printed budget and the wall floor match what it runs.
        zig cc -target x86_64-linux-musl -O2 -std=c99 -static "-DDURATION_MS=$DURATION_MS" -DBENCH_RANK="\"$RANK\"" -o "$BENCH_LINUX64" "$BENCH_SRC" || \
            cc -O2 -std=c99 -static "-DDURATION_MS=$DURATION_MS" -DBENCH_RANK="\"$RANK\"" -o "$BENCH_LINUX64" "$BENCH_SRC" || true
    fi
    if [ -z "${ZINE_BENCH_LINUX32:-}" ]; then
        drop_stale "$BENCH_LINUX32"
        zig cc -target x86-linux-musl -O2 -std=c99 -static "-DDURATION_MS=$DURATION_MS" -DBENCH_RANK="\"$RANK\"" -o "$BENCH_LINUX32" "$BENCH_SRC" || true
    fi
    # Win32 benchmark: no CRT, only KERNEL32.dll, so it works in all modes
    # (native, interpret, WASM). -fno-builtin keeps the source's hand-written
    # string loops from turning into CRT memcpy/memset calls the link cannot
    # resolve.
    if [ -f "$BENCH_WIN_SRC" ] && [ -z "${ZINE_BENCH_WIN32:-}" ] && [ -z "${ZINE_BENCH_WIN32_SLOW:-}" ]; then
        drop_stale "$BENCH_WIN32"; drop_stale "$BENCH_WIN32_SLOW"
        # spec is <path>:<duration_ms>:<batch>. ${spec#*:} strips only the
        # path, leaving "<duration>:<batch>" for DURATION_MS, so split the
        # remainder: duration is before its colon, batch after its last one.
        for spec in "$BENCH_WIN32:$DURATION_MS:$BATCH" "$BENCH_WIN32_SLOW:$DURATION_MS_SLOW:$BATCH_SLOW"; do
            rest="${spec#*:}"
            zig cc -target x86-windows-gnu -O2 -nostdlib -fno-builtin -lkernel32 \
                -e mainCRTStartup "-DDURATION_MS=${rest%%:*}" "-DBENCH_BATCH=${rest##*:}" "-DBENCH_RANK=\"${RANK}\"" \
                -o "${spec%%:*}" "$BENCH_WIN_SRC" || true
        done
    fi
else
    if [ -z "${ZINE_BENCH_LINUX64:-}" ]; then
        drop_stale "$BENCH_LINUX64"
        cc -O2 -std=c99 -static "-DDURATION_MS=$DURATION_MS" -DBENCH_RANK="\"$RANK\"" -o "$BENCH_LINUX64" "$BENCH_SRC" || true
    fi
    if [ -z "${ZINE_BENCH_LINUX32:-}" ]; then
        drop_stale "$BENCH_LINUX32"
        cc -m32 -O2 -std=c99 -static "-DDURATION_MS=$DURATION_MS" -DBENCH_RANK="\"$RANK\"" -o "$BENCH_LINUX32" "$BENCH_SRC" || true
    fi
fi

# Build zine (fast for fair comparison), unless ZINE_BENCH_SKIP_BUILD
# is set (smoke runs of the host modes only: the installed zine is left
# untouched, and every mode below that needs it is SKIPPED).
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && ! command -v zig &>/dev/null; then
    # No zig means no timed zine build, so modes 4-8 would measure
    # whatever stale bytes a previous build left in the prefix. Refuse the run.
    echo "Error: zig is required to build the timed zine binaries (or set ZINE_BENCH_SKIP_BUILD=1 for host-only smoke runs)" >&2
    exit 2
fi
if command -v zig &>/dev/null && [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ]; then
    echo "Building zine ($BENCH_OPTIMIZE)..."
    # No fallback to a default build: the report would label safe or debug
    # numbers as fast, so a failed build ends the run.
    drop_stale "$ZINE"
    zig build --prefix "$BENCH_PREFIX" -Doptimize="$BENCH_OPTIMIZE" --summary all
    # The remaining builds are optional. Each is removed first, so a build
    # that fails reports SKIPPED below rather than running whatever bytes an
    # earlier run left behind.
    echo "Building zine.wasm (fast)..."
    # Plain build (no -Djit_host): modes 6-7 interpret. Mode 8 needs
    # the -Djit_host=true build, whose host imports execute JIT blocks; without
    # it --jit only compiles blocks and then interprets them (see
    # wasm_main.zig), so a "JIT enabled" label on the plain build reports
    # interpreter numbers. Both builds install to the same path, so mode 8
    # rebuilds after modes 6-7 have run.
    drop_stale "$ZINE_WASM"
    drop_stale "$ZINE_WASM_PLAIN"
    drop_stale "$ZINE_WASM_JIT"
    zig build --prefix "$BENCH_PREFIX" -Darch=wasm32 -Doptimize="$BENCH_OPTIMIZE" --summary all || true
    if [ -f "$ZINE_WASM" ]; then cp "$ZINE_WASM" "$ZINE_WASM_PLAIN"; fi
    echo "Building zine.wasm jit_host (fast, for mode 8)..."
    zig build --prefix "$BENCH_PREFIX" -Darch=wasm32 -Djit_host=true -Doptimize="$BENCH_OPTIMIZE" --summary all || true
    if [ -f "$ZINE_WASM" ]; then cp "$ZINE_WASM" "$ZINE_WASM_JIT"; fi
    echo "Building zine-host..."
    drop_stale "$ZINE_HOST"
    zig build --prefix "$BENCH_PREFIX" -Dhost -Doptimize="$BENCH_OPTIMIZE" --summary all || true
fi

echo -e "Done.\n"
echo "================================================================"
echo "  4 tests per mode. Guest budget: ${DURATION_MS} ms for the modes that"
echo "  run the PE near natively, ${DURATION_MS_SLOW} ms for the software"
echo "  interpreters, ${HOST_MS} ms for the host modes. Every rate"
echo "  printed below is per second. zine optimize=$BENCH_OPTIMIZE (host binaries -O2, prefix: $BENCH_PREFIX)"
echo "================================================================"

# --- 1. Linux native 64-bit ---
header "1. Linux Native (64-bit, -O2)"
if [ -x "$BENCH_LINUX64" ]; then
    if [ -n "${ZINE_BENCH_DURATION_MS:-}" ]; then
        run_aa "$TIMEOUT" "host binary failed" "$HOST_MS" "$BENCH_LINUX64" -- env ZINE_BENCH_DURATION_MS="$HOST_MS" "$BENCH_LINUX64"
    else
        run "$TIMEOUT" "host binary failed" "$HOST_MS" "$BENCH_LINUX64" -- env ZINE_BENCH_DURATION_MS="$HOST_MS" "$BENCH_LINUX64"
    fi
else
    skip "could not compile 64-bit binary"
fi

# --- 2. Linux native 32-bit ---
header "2. Linux Native (32-bit, -O2)"
if [ -x "$BENCH_LINUX32" ]; then
    if [ -n "${ZINE_BENCH_DURATION_MS:-}" ]; then
        run_aa "$TIMEOUT" "host binary failed" "$HOST_MS" "$BENCH_LINUX32" -- env ZINE_BENCH_DURATION_MS="$HOST_MS" "$BENCH_LINUX32"
    else
        run "$TIMEOUT" "host binary failed" "$HOST_MS" "$BENCH_LINUX32" -- env ZINE_BENCH_DURATION_MS="$HOST_MS" "$BENCH_LINUX32"
    fi
else
    skip "could not compile 32-bit binary"
fi

# --- 3. Wine ---
header "3. Wine (Win32 PE)"
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && command -v wine &>/dev/null && [ -f "$BENCH_WIN32" ]; then
    # The runner is part of the workload: fingerprint it beside the
    # PE, or a wine upgrade between sessions reads as a zine change
    # in a guest-vs-wine comparison. fingerprint() on a path works
    # for an ELF or script alike; a bare name resolves via PATH.
    WINE_BIN="$(command -v wine)"
    run "$TIMEOUT" "wine failed" $((DURATION_MS)) "$BENCH_WIN32" "$WINE_BIN" -- wine "$BENCH_WIN32"
else
    skip "wine not installed or Win32 binary missing"
fi

# --- 4. Zine native ---
header "4. Zine Native (Win32 PE on x86-linux)"
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && [ -x "$ZINE" ] && [ -f "$BENCH_WIN32" ]; then
    run "$TIMEOUT" "zine failed" $((DURATION_MS)) "$ZINE" "$BENCH_WIN32" -- "$ZINE" "$BENCH_WIN32"
else
    skip "zine or Win32 binary missing"
fi

# --- 5. Zine interpreted ---
# Runs the short-budget PE, like modes 6-8.
header "5. Zine Interpreted (x86 software interpreter)"
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && [ -x "$ZINE" ] && [ -f "$BENCH_WIN32_SLOW" ]; then
    run "$TIMEOUT_INTERP" "zine --interpret failed" $((DURATION_MS_SLOW)) "$ZINE" "$BENCH_WIN32_SLOW" -- "$ZINE" --interpret "$BENCH_WIN32_SLOW"
else
    skip "zine or Win32 binary missing"
fi

# --- 6. Zine WASM via wasmtime ---
header "6. Zine WASM (wasmtime)"
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && command -v wasmtime &>/dev/null && [ -f "$ZINE_WASM_PLAIN" ] && [ -f "$BENCH_WIN32_SLOW" ]; then
    WASMTIME_BIN="$(command -v wasmtime)"
    run "$TIMEOUT_WASM" "wasmtime failed" $((DURATION_MS_SLOW)) "$ZINE_WASM_PLAIN" "$BENCH_WIN32_SLOW" "$WASMTIME_BIN" -- wasmtime --dir=. "$ZINE_WASM_PLAIN" -- "$BENCH_WIN32_SLOW"
else
    skip "wasmtime not installed or WASM binary missing"
fi

# --- 7. Zine WASM via wasmer ---
header "7. Zine WASM (wasmer)"
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && command -v wasmer &>/dev/null && [ -f "$ZINE_WASM_PLAIN" ] && [ -f "$BENCH_WIN32_SLOW" ]; then
    PROJECT_DIR="$(pwd)"
    WASMER_BIN="$(command -v wasmer)"
    run "$TIMEOUT_WASM" "wasmer failed" $((DURATION_MS_SLOW)) "$ZINE_WASM_PLAIN" "$BENCH_WIN32_SLOW" "$WASMER_BIN" -- wasmer run --volume "$PROJECT_DIR:$PROJECT_DIR" --volume . \
        "$ZINE_WASM_PLAIN" -- "$PROJECT_DIR/$BENCH_WIN32_SLOW"
else
    skip "wasmer not installed or WASM binary missing"
fi

# --- 8. Zine WASM via zine-host (JIT executed by the host) ---
header "8. Zine WASM + JIT (zine-host)"
if [ -z "${ZINE_BENCH_SKIP_BUILD:-}" ] && [ -x "$ZINE_HOST" ] && [ -f "$BENCH_WIN32_SLOW" ]; then
    if [ -f "$ZINE_WASM_JIT" ]; then
        run "$TIMEOUT_WASM" "zine-host failed" $((DURATION_MS_SLOW)) \
            "$ZINE_HOST" "$ZINE_WASM_JIT" "$BENCH_WIN32_SLOW" -- "$ZINE_HOST" "$ZINE_WASM_JIT" -- --jit "$BENCH_WIN32_SLOW"
    elif command -v zig >/dev/null 2>&1; then
        echo "Building zine.wasm with JIT host execution (-Djit_host=true)..."
        drop_stale "$ZINE_WASM"
        drop_stale "$ZINE_WASM_JIT"
        if zig build --prefix "$BENCH_PREFIX" -Darch=wasm32 -Djit_host=true -Doptimize="$BENCH_OPTIMIZE" --summary all; then
            if [ -f "$ZINE_WASM" ]; then cp "$ZINE_WASM" "$ZINE_WASM_JIT"; fi
            run "$TIMEOUT_WASM" "zine-host failed" $((DURATION_MS_SLOW)) \
                "$ZINE_HOST" "$ZINE_WASM_JIT" "$BENCH_WIN32_SLOW" -- "$ZINE_HOST" "$ZINE_WASM_JIT" -- --jit "$BENCH_WIN32_SLOW"
        else
            skip "zine.wasm JIT-host build failed"
        fi
    else
        skip "zine-host or WASM binary missing (build with -Dhost)"
    fi
else
    skip "zine-host or WASM binary missing (build with -Dhost)"
fi

echo ""
echo "================================================================"
if ((FAILED_MODES > 0)); then
    echo -e "${RED}${BOLD}Benchmark complete with ${FAILED_MODES} failed/refused mode(s).${NC}"
fi
if ((INCONCLUSIVE_MODES > 0)); then
    echo -e "${YELLOW}${BOLD}Benchmark complete with ${INCONCLUSIVE_MODES} inconclusive mode(s) (rates refused; rerun on a quiet machine).${NC}"
fi
if ((SKIPPED_MODES > 0)); then
    echo -e "${YELLOW}Note: ${SKIPPED_MODES} mode(s) SKIPPED (tool or binary absent); those modes produced no numbers.${NC}"
fi
if ((AA_MEASURED == 0)); then
    echo "Note: host modes ran once; no A/A noise floor was measured."
    echo "Set ZINE_BENCH_DURATION_MS (ms) for short A/A-checked host runs (the check_bench gate step does this)."
fi
# Logged at every round count: with ROUNDS>1 the modes still run in fixed order,
# so the medians have the same caveat.
echo "Note: modes run in fixed order, never interleaved; a cross-mode gap inside one session may be drift, not code. Set ZINE_BENCH_ROUNDS>=2 before quoting one."
if ((FAILED_MODES > 0 || INCONCLUSIVE_MODES > 0)); then
    echo "================================================================"
    exit 1
fi
if ((SKIPPED_MODES == 8)); then
    # A run where every mode skipped (no compiler, no zine, no guest PE)
    # measured nothing, so it is refused with exit 1. Partial skips stay a note,
    # since a headless CI box may have no wine or wasmer.
    echo -e "${RED}${BOLD}Benchmark refused: all 8 modes SKIPPED, no rates measured.${NC}"
    echo "================================================================"
    exit 1
fi
echo -e "${BOLD}Benchmark complete.${NC}"
echo "================================================================"
