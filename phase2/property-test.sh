#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"

# Thousands of generated cases per module, run in ONE image rather than one
# process per case -- which is what makes the volume affordable at all. The
# properties themselves live in property-suite.scm next to the oracles they
# check against.
output=$(./bin/kmacs-core kmacs.scm x '(load "property-suite.scm")' 2>&1)
printf '%s\n' "$output" | grep -v '^"' | sed 's/^/  /'
case "$output" in
    *"properties: ok"*) ;;
    *) printf 'phase2 property suite: FAILED\n'; exit 1 ;;
esac

printf 'phase2 property suite: ok\n'
