#!/bin/sh
# What one keystroke costs, end to end, as a function of buffer size.
#
# This measures the thing that actually decides whether the editor feels alive:
# dispatch a key, then render a frame -- which is what a viewer does on every
# press, on the single-threaded session loop that every client and agent
# shares. Each size runs in a FRESH process against a freshly opened buffer, so
# no measurement can inherit history, caches, or undo state from another.
#
# The render radius matches what kmacs-view.py asks for on an 80x24 terminal.
# Frames are measured with the cursor MOVING, since holding it still lets every
# window cache hit and flatters the result.
set -eu
cd "$(dirname "$0")"
export KMACS_INIT=""

radius=${KMACS_BENCH_RADIUS:-7680}
iterations=${KMACS_BENCH_ITERATIONS:-50}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM

printf 'one keystroke (dispatch + frame), radius %s\n\n' "$radius"
printf '%-12s %-12s %s\n' "lines" "bytes" "per keystroke"

for lines in 1000 5000 20000; do
    source=$work/f$lines.c
    awk -v n="$lines" 'BEGIN { for (i = 1; i <= n; i++) printf "int name_%d = %d;\n", i, i }' \
        > "$source"
    printf '%-12s %-12s ' "$lines" "$(wc -c < "$source")"
    bin/kmacs-core kmacs.scm '' "(begin
        (open-file \"$source\")
        (set-buffer-filetype \"c\")
        (set-selections (list (list 200 200)))
        (render-view-window $radius)
        (let ((start (*s7* (quote cpu-time))))
          (let loop ((k 0))
            (if (= k $iterations)
                #t
                (begin (handle-key \"l\") (render-view-window $radius) (loop (+ k 1)))))
          (round (* 1000 (/ (- (*s7* (quote cpu-time)) start) $iterations)))))" \
        | tr -d '\n'
    printf 'ms\n'
done
