#!/usr/bin/env bash
# End-to-end test for the phase-1 in-process s7 embedding.
# Asserts: live eval, state persistence across invocations, scheme->kak
# command execution (kak-exec), and error containment.
set -u
here=$(cd "$(dirname "$0")" && pwd)
kak="$here/../kakoune/src/kak"
fails=0
S="kmacs-p1-$$"
tmp=$(mktemp -d)

assert_eq() {
    if [ "$2" = "$3" ]; then echo "  ok: $1 -> $3"
    else echo "  FAIL: $1: expected [$2] got [$3]"; fails=$((fails + 1)); fi
}

[ -x "$kak" ] || { echo "build first: cd kakoune/src && make"; exit 1; }

"$kak" -d -s "$S" & kakpid=$!
sleep 0.7

# 1. live eval + state persistence + scheme->kak round trip
echo 's7 %{(define (double x) (* 2 x))}' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(kak-exec (string-append "echo -to-file '"$tmp"'/rt -- " (object->string (double 21))))}' | "$kak" -p "$S"
sleep 0.5
assert_eq "define + call + kak-exec round trip" "42" "$(cat "$tmp/rt" 2>/dev/null)"

# 2. scheme errors are contained (server keeps serving)
echo 's7 %{(+ 1 bogus)}' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(kak-exec "echo -to-file '"$tmp"'/alive -- yes")}' | "$kak" -p "$S"
sleep 0.5
assert_eq "server alive after scheme error" "yes" "$(cat "$tmp/alive" 2>/dev/null)"

# 3. kak-side errors surface as scheme errors, also contained
echo 's7 %{(catch #t (lambda () (kak-exec "no-such-command")) (lambda (t i) (kak-exec "echo -to-file '"$tmp"'/kerr -- caught")))}' | "$kak" -p "$S"
sleep 0.5
assert_eq "kak error becomes catchable scheme error" "caught" "$(cat "$tmp/kerr" 2>/dev/null)"

# 4. scheme-defined kak commands
echo 's7 %{(kak-define-command "greet" (lambda (who) (kak-exec (string-append "echo -to-file '"$tmp"'/greet -- hello-" who))))}' | "$kak" -p "$S"
sleep 0.3
echo 'greet world' | "$kak" -p "$S"
sleep 0.5
assert_eq "scheme-defined command" "hello-world" "$(cat "$tmp/greet" 2>/dev/null)"

# 5. hooks dispatching into scheme (needs a client + buffer)
echo 's7 %{(kak-on-hook "BufWritePost" ".*" (lambda (p) (kak-exec (string-append "echo -to-file '"$tmp"'/hook -- saw " p))))}' | "$kak" -p "$S"
sleep 0.3
"$kak" -c "$S" -ui dummy -e "edit! $tmp/words.txt" >/dev/null 2>&1 & cpid=$!
sleep 0.7
echo 'evaluate-commands -client client0 %{ execute-keys %{ialpha<ret>beta<ret>gamma<esc>} ; write }' | "$kak" -p "$S"
sleep 0.7
assert_eq "BufWritePost hook into scheme" "saw $tmp/words.txt" "$(cat "$tmp/hook" 2>/dev/null)"

# 6. programmable multicursor: split into per-line selections, transform in
# scheme (line selections include their trailing newline, hence the layout)
echo 'evaluate-commands -client client0 %{ execute-keys %{%<a-s>} ; s7 %{(kak-replace-selections (map (lambda (s) (string-append "<" s ">")) (kak-selections)))} ; execute-keys %{<esc>} ; write }' | "$kak" -p "$S"
sleep 0.7
assert_eq "kak-replace-selections over multicursor" "<alpha,><beta,><gamma,>" "$(paste -sd, "$tmp/words.txt" 2>/dev/null)"

kill "$cpid" 2>/dev/null

echo "kill!" | "$kak" -p "$S"
sleep 0.3
kill "$kakpid" 2>/dev/null
wait "$kakpid" 2>/dev/null
rm -rf "$tmp"

echo
if [ "$fails" -eq 0 ]; then echo "all tests passed"; else echo "$fails test(s) FAILED"; exit 1; fi
