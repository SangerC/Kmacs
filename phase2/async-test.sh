#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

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

./kmacs-client.py --client buffer-runner "$socket_path" \
    '(spawn-buffer-job "build-output"
       "sleep 0.15; printf '\''alpha\\n'\''; sleep 0.15; printf beta")' >/dev/null

python3 - "$socket_path" <<'PY'
import socket
import sys

path = sys.argv[1]
client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
client.connect(path)

def frame(kind, payload):
    data = payload.encode()
    return f"{kind} {len(data)}\n".encode() + data

def receive():
    header = bytearray()
    while not header.endswith(b"\n"):
        header.extend(client.recv(1))
    kind, length = header[:-1].decode().split(" ", 1)
    payload = bytearray()
    while len(payload) < int(length):
        payload.extend(client.recv(int(length) - len(payload)))
    return kind, payload.decode()

def request(kind, payload):
    client.sendall(frame(kind, payload))
    while True:
        response, value = receive()
        if response == "EVENT":
            continue
        assert response == "OK", (response, value)
        return value

assert request("HELLO", "build-watcher") == "#t"
assert request("EVAL", '(switch-buffer "build-output")') == '"build-output"'
assert request("WATCH", "version") == "#t"

response, version = receive()
assert response == "EVENT" and version == "1", (response, version)
response, version = receive()
assert response == "EVENT" and version == "2", (response, version)
final = request("EVAL", '''
  (let* ((changes (core-changes-since 0))
         (first (car changes)) (second (cadr changes))
         (first-edit (car (cadddr first))) (second-edit (car (cadddr second))))
    (list (string=? (core-buffer-text) "alpha\\nbeta\\n")
          (= (length changes) 2)
          (= (car first) 1) (= (car second) 2)
          (= (car first-edit) 0) (= (car second-edit) 6)
          (string=? (caddr first-edit) "alpha\\n")
          (string=? (caddr second-edit) "beta\\n")))''')
assert final == '(#t #t #t #t #t #t #t #t)', final
client.close()
PY

# Bidirectional transport: a long-lived process with writable stdin. `cat`
# echoes what we write, proving stdin write + clean stdout read on the event
# loop; job-kill then terminates it. This is the LSP transport substrate.
proc_id=$(./kmacs-client.py --client echo-runner "$socket_path" '(spawn-process "cat")')
test "$proc_id" -gt 0
./kmacs-client.py --client echo-writer "$socket_path" \
    "(job-write $proc_id \"ping
\")" >/dev/null
attempt=0
echo_state=
while [ "$attempt" -lt 100 ]; do
    echo_state=$(./kmacs-client.py --client echo-observer "$socket_path" \
        "(car (job-state $proc_id))")
    [ "$echo_state" != '"ping
"' ] || break
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$echo_state" = '"ping
"'
killed=$(./kmacs-client.py --client echo-killer "$socket_path" "(job-kill $proc_id)")
test "$killed" = '#t'

# Backpressure must not block the editor loop. This child leaves stdin unread
# long enough to fill the kernel pipe; a 1 MiB write is accepted into the
# bounded native queue immediately, and another client remains responsive.
slow_id=$(./kmacs-client.py --client slow-reader "$socket_path" \
    '(spawn-process "sleep 0.8; cat >/dev/null")')
python3 - "$socket_path" "$slow_id" <<'PY'
import socket
import sys
import time

path, job_id = sys.argv[1], sys.argv[2]

def frame(kind, payload):
    data = payload.encode()
    return f"{kind} {len(data)}\n".encode() + data

def receive(client):
    header = bytearray()
    while not header.endswith(b"\n"):
        header.extend(client.recv(1))
    kind, length = header[:-1].decode().split(" ", 1)
    payload = bytearray()
    while len(payload) < int(length):
        payload.extend(client.recv(int(length) - len(payload)))
    return kind, payload.decode()

writer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
writer.connect(path)
writer.sendall(frame("HELLO", "backpressure-writer"))
assert receive(writer) == ("OK", "#t")
payload = f'(job-write {job_id} "' + ("x" * (1024 * 1024)) + '")'
started = time.monotonic()
writer.sendall(frame("EVAL", payload))
assert receive(writer) == ("OK", "1048576")
assert time.monotonic() - started < 0.5

peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
peer.connect(path)
peer.sendall(frame("HELLO", "backpressure-observer"))
assert receive(peer) == ("OK", "#t")
peer.sendall(frame("EVAL", "(+ 40 2)"))
assert receive(peer) == ("OK", "42")
writer.close()
peer.close()
PY

# Content-Length framing over a real process on the event loop: one frame, then
# a second frame emitted after a pause, must reassemble to two payloads. Proves
# spawn-frame-job wiring end to end, not just the pure framing logic in test.sh.
./kmacs-client.py --client frame-runner "$socket_path" \
    '(begin
       (set-register "frames" (list))
       (spawn-frame-job
         "printf '\''Content-Length: 2\r\n\r\n{}'\''; sleep 0.2; printf '\''Content-Length: 7\r\n\r\n[1,2,3]'\''"
         (lambda (msg)
           (unless (eq? msg (quote closed))
             (set-register "frames" (append (register "frames") (list msg)))))))' >/dev/null
attempt=0
frames_state=
while [ "$attempt" -lt 100 ]; do
    frames_state=$(./kmacs-client.py --client frame-observer "$socket_path" '(register "frames")')
    [ "$frames_state" != '("{}" "[1,2,3]")' ] || break
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$frames_state" = '("{}" "[1,2,3]")'
attempt=0
done_state=
while [ "$attempt" -lt 100 ]; do
    done_state=$(./kmacs-client.py --client echo-done "$socket_path" \
        "(cadr (job-state $proc_id))")
    [ "$done_state" != '#t' ] || break
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$done_state" = '#t'

./kmacs-client.py --client stopper "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -f "$server_log"
rmdir "$test_tmp"
printf 'phase2 asynchronous jobs: ok\n'
