#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"

# Every signed procedure called with type-correct nonsense. The bar is that a
# call comes back -- raising is a fine answer, taking the process down or never
# returning is not. A hang is a real failure mode here, so the whole sweep runs
# under a timeout: without one, a procedure that never returns would stall the
# build instead of failing it.
if output=$(timeout 120 ./bin/kmacs-core kmacs.scm x '(load "surface-suite.scm")' 2>&1); then
    :
else
    status=$?
    if [ "$status" -eq 124 ]; then
        printf 'phase2 signed surface: FAILED (a signed procedure never returned)\n'
    else
        printf 'phase2 signed surface: FAILED (exit %s)\n%s\n' "$status" "$output"
    fi
    exit 1
fi

printf '%s\n' "$output" | grep -v '^"' | sed 's/^/  /'
case "$output" in
    *"surface: ok"*) ;;
    *) printf 'phase2 signed surface: FAILED\n'; exit 1 ;;
esac

printf 'phase2 signed surface: ok\n'
