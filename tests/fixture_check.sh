#!/usr/bin/env bash
# The suites CI cannot run: they need the proprietary MSVC 6.0 fixtures under
# tools/MSVC600 (see docs/USER_GUIDE.md, Testing). Runs the MSVC integration suite in
# the native, native64 and interpreter modes, then the FLTK smoke test on a
# private Xvfb display. Stops at the first failing suite.
#
# Usage:
#   bash tests/fixture_check.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [[ ! -d tools/MSVC600 ]]; then
    printf 'fixture_check: MSVC 6.0 fixtures missing at tools/MSVC600\n' >&2
    printf 'see docs/USER_GUIDE.md (Testing) for the directories to place there\n' >&2
    exit 1
fi
command -v Xvfb >/dev/null 2>&1 || {
    printf 'fixture_check: Xvfb is required for the FLTK smoke test\n' >&2
    exit 1
}

for mode in --native --native64 --interpret; do
    printf '\n== test_msvc_cli.sh %s\n' "$mode"
    bash tests/test_msvc_cli.sh "$mode"
done

# -displayfd picks a free display and writes its number once the server
# accepts connections, so no fixed display can collide with a running one.
mkdir -p .scratch
display_file=$(mktemp .scratch/xvfb-display.XXXXXX)
# Arm cleanup before starting Xvfb: a signal landing between the
# background launch and the trap line would orphan the server on a
# private display. Cleanup reaps the child (kill, then wait) instead
# of only signalling it, so the EXIT path cannot leave a zombie or a
# still-running Xvfb holding a lock the next run collides with.
xvfb_pid=''
cleanup_xvfb() {
    trap - EXIT INT TERM
    if [[ -n "$xvfb_pid" ]]; then
        kill "$xvfb_pid" 2>/dev/null || true
        wait "$xvfb_pid" 2>/dev/null || true
    fi
    rm -f "$display_file"
}
trap cleanup_xvfb EXIT INT TERM
Xvfb -displayfd 3 -nolisten tcp 3>"$display_file" 2>/dev/null &
xvfb_pid=$!
for _ in $(seq 100); do
    [[ -s "$display_file" ]] && break
    kill -0 "$xvfb_pid" 2>/dev/null || { printf 'fixture_check: Xvfb exited at startup\n' >&2; exit 1; }
    sleep 0.1
done
[[ -s "$display_file" ]] || { printf 'fixture_check: Xvfb did not report a display within 10s\n' >&2; exit 1; }

printf '\n== fltk_smoke.sh on :%s\n' "$(cat "$display_file")"
DISPLAY_NO=":$(cat "$display_file")" bash tests/fltk_smoke.sh

printf '\nfixture suites passed\n'
