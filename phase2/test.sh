#!/bin/sh
set -eu

cd "$(dirname "$0")"

result=$(bin/kmacs-core kmacs.scm hello \
    '(begin (replace-selection 1 4 "i") (list (core-buffer-text) (core-buffer-version)))')
test "$result" = '("hio" 1)'

result=$(bin/kmacs-core kmacs.scm abc \
    '(begin (replace-selection 1 1 "XY") (replace-selection 0 1 "z") (core-buffer-text))')
test "$result" = '"zXYbc"'

printf 'phase2 bootstrap: ok\n'

