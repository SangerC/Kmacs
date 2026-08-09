#!/bin/sh
# Run the QA harnesses.
#
#   ./qa/run.sh smoke     a handful of cases each, seconds -- wired into `make test`
#   ./qa/run.sh           full volume, minutes -- `make qa`
#   ./qa/run.sh full 7    full volume from seed 7
#
# The smoke mode is not a weaker test, it is a different one: it exists to
# catch a harness that has stopped working, which is what actually happens to
# test code that is not run. One of these silently rotted between sessions --
# the view model gained a field, the harness kept building the old shape, and
# it crashed on import the next time anybody reached for it. Running two cases
# of everything on every `make test` makes that a build failure the day it
# happens rather than a discovery months later.
set -eu

export KMACS_INIT=""
cd "$(dirname "$0")/.."

mode=${1:-full}
seed=${2:-1}

case "$mode" in
    smoke) rounds=2  ; label="smoke" ;;
    full)  rounds=30 ; label="full"  ;;
    *) printf 'usage: run.sh [smoke|full] [seed]\n' >&2; exit 2 ;;
esac

# Harnesses that take (seed, rounds). The rest take no arguments and pick
# their own volume, so smoke mode simply skips the slowest of those.
seeded="differential_buffer differential_rebase differential_regex \
differential_lsp_position differential_json differential_paint \
property_merge property_proposals property_boundaries fuzz_journal \
fuzz_signed fuzz_parsers"

# No arguments. `fuzz_protocol` takes a seed only.
unseeded="fuzz_mcp fuzz_render shared_register_race"
slow="fuzz_protocol stress_orphans stress_session"

failures=0
run() {
    name=$1
    shift
    printf '  %-28s' "$name"
    if output=$(timeout 900 python3 "qa/$name.py" "$@" 2>&1); then
        # the summary is the last line that counts something, not the first:
        # several of these print a header before they start
        summary=$(printf '%s' "$output" | grep -E "problems|divergence|failures|sessions|ok$" | tail -1)
        printf '%s\n' "${summary:-$(printf '%s' "$output" | tail -1)}"
    else
        status=$?
        failures=$((failures + 1))
        if [ "$status" -eq 124 ]; then
            printf 'TIMED OUT\n'
        else
            printf 'FAILED\n'
            printf '%s\n' "$output" | sed 's/^/      /' | head -20
        fi
    fi
}

printf 'phase2 qa (%s, seed %s)\n' "$label" "$seed"
for name in $seeded; do run "$name" "$seed" "$rounds"; done
for name in $unseeded; do run "$name"; done
if [ "$mode" = full ]; then
    run fuzz_protocol "$seed"
    for name in stress_orphans stress_session; do run "$name"; done
else
    printf '  %-28s(full only)\n' "$slow"
fi

if [ "$failures" -ne 0 ]; then
    printf 'phase2 qa: FAILED (%s harness(es))\n' "$failures"
    exit 1
fi
printf 'phase2 qa: ok\n'
