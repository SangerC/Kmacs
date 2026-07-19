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
    '(spawn-job "printf first; sleep 0.25; printf second")')
test "$job_id" -gt 0

assertion=$(./kmacs-client.py --client responsive "$socket_path" '(+ 20 22)')
test "$assertion" = 42

attempt=0
state=
while [ "$attempt" -lt 100 ]; do
    state=$(./kmacs-client.py --client observer "$socket_path" "(job-state $job_id)")
    case "$state" in
        '("firstsecond" #t 0)') break ;;
    esac
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$state" = '("firstsecond" #t 0)'

./kmacs-client.py --client stopper "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -f "$server_log"
rmdir "$test_tmp"
printf 'phase2 asynchronous jobs: ok\n'
