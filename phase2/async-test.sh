#!/bin/sh
set -eu

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
server_log=$test_tmp/server.log
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -f "$socket_path" "$server_log"
    rmdir "$test_tmp" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

bin/kmacs-core --server kmacs.scm '' "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

job_id=$(./kmacs-client.py --client runner "$socket_path" \
    '(begin
       (set-register "test-lines" (list))
       (spawn-line-job
         "printf '\''first\\npar'\''; sleep 0.25; printf '\''tial\\nlast'\''"
         (lambda (line)
           (set-register "test-lines" (append (register "test-lines") (list line))))))')
test "$job_id" -gt 0

assertion=$(./kmacs-client.py --client responsive "$socket_path" '(+ 20 22)')
test "$assertion" = 42

attempt=0
state=
while [ "$attempt" -lt 100 ]; do
    state=$(./kmacs-client.py --client observer "$socket_path" \
        "(let ((state (job-state $job_id)))
           (list (cadr state) (caddr state) (register \"test-lines\")))")
    case "$state" in
        '(#t 0 ("first" "partial" "last"))') break ;;
    esac
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$state" = '(#t 0 ("first" "partial" "last"))'

failing_job=$(./kmacs-client.py --client failure-source "$socket_path" \
    '(begin (clear-messages)
            (spawn-line-job "printf boom" (lambda (line) (error '\''test-error "boom"))))')
attempt=0
failure_state=
while [ "$attempt" -lt 100 ]; do
    failure_state=$(./kmacs-client.py --client failure-observer "$socket_path" \
        "(list (cadr (job-state $failing_job)) (messages))")
    [ "$failure_state" != '(#t ("job line handler error"))' ] || break
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$failure_state" = '(#t ("job line handler error"))'
test "$(./kmacs-client.py --client still-responsive "$socket_path" '(+ 1 2)')" = 3

./kmacs-client.py --client stopper "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -f "$server_log"
rmdir "$test_tmp"
printf 'phase2 asynchronous jobs: ok\n'
