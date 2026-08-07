#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

phase2_dir=$(cd "$(dirname "$0")" && pwd)

# Run from a THROWAWAY directory. Some signed procedures take a path and
# create a file there, and the sweep feeds every string parameter its garbage
# -- which quietly dropped a journal ledger named `x` into the source tree the
# first time this ran, and it got committed. A skip list would have to stay
# complete forever; a working directory that is deleted afterwards does not.
sweep_tmp=$(mktemp -d)
cleanup() { rm -rf "$sweep_tmp"; }
trap cleanup EXIT INT TERM

# Every signed procedure called with type-correct nonsense. The bar is that a
# call comes back -- raising is a fine answer, taking the process down or never
# returning is not. A hang is a real failure mode here, so the whole sweep runs
# under a timeout: without one, a procedure that never returns would stall the
# build instead of failing it.
if output=$(cd "$sweep_tmp" && timeout 120 "$phase2_dir/bin/kmacs-core" \
        "$phase2_dir/kmacs.scm" x \
        "(load \"$phase2_dir/surface-suite.scm\")" 2>&1); then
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

# Nothing the sweep touched may have escaped the throwaway directory.
if [ -n "$(git -C "$phase2_dir" status --porcelain -- "$phase2_dir" 2>/dev/null | grep '^??' || true)" ]; then
    printf 'phase2 signed surface: FAILED (the sweep left files in the tree)\n'
    git -C "$phase2_dir" status --porcelain -- "$phase2_dir" | grep '^??'
    exit 1
fi

printf 'phase2 signed surface: ok\n'
