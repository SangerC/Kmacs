#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
server_log=$test_tmp/server.log
journal_path=$test_tmp/merge.wal
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -f "$socket_path" "$server_log" "$journal_path" \
          "$test_tmp/disjoint.txt" "$test_tmp/identical.txt" \
          "$test_tmp/conflict.txt" "$test_tmp/automatic.txt"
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

python3 - "$socket_path" "$test_tmp" "$journal_path" <<'PY'
import os
import socket
import sys
import time

socket_path, directory, journal_path = sys.argv[1:]
client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
client.settimeout(3)
client.connect(socket_path)

def frame(kind, payload):
    data = payload.encode()
    return f"{kind} {len(data)}\n".encode() + data

def receive():
    header = bytearray()
    while not header.endswith(b"\n"):
        header.extend(client.recv(1))
    kind, raw_length = header[:-1].decode().split(" ", 1)
    payload = bytearray()
    while len(payload) < int(raw_length):
        payload.extend(client.recv(int(raw_length) - len(payload)))
    return kind, payload.decode()

def request(expression):
    client.sendall(frame("EVAL", expression))
    while True:
        kind, value = receive()
        if kind == "EVENT":
            continue
        assert kind == "OK", (kind, value)
        return value

def write(name, text):
    path = os.path.join(directory, name)
    with open(path, "w", encoding="utf-8", newline="") as output:
        output.write(text)
    return path

client.sendall(frame("HELLO", "merge-tester"))
assert receive() == ("OK", "#t")

base = "one\ntwo\nthree\n"
disjoint = write("disjoint.txt", base)
assert request(f'(open-file "{disjoint}")') == f'"{disjoint}"'
assert request(f'(journal-enable "{journal_path}")') == f'"{journal_path}"'
assert request('(core-apply-transaction "human" 0 (list (list 0 3 "ONE")))') == "1"
write("disjoint.txt", "one\ntwo\nTHREE\n")
assert request('(merge-disk-buffer)') == "merged"
state = request('(list (core-buffer-text) (core-buffer-version) '
                '(core-buffer-modified?) (core-changes-since 0))')
assert state == '("ONE\ntwo\nTHREE\n" 2 #t ((1 "human" "edit" ((0 3 "ONE"))) (2 "disk" "merge" ((0 14 "ONE\ntwo\nTHREE\n")))))', state
assert request('(journal-disable)') == "#t"
assert request(f'(journal-recover "{journal_path}" "merge-recovery")') == '"merge-recovery"'
recovered = request('(list (core-buffer-text) (core-buffer-version) '
                    '(map (lambda (change) (caddr change)) (core-changes-since 0)))')
assert recovered == '("ONE\ntwo\nTHREE\n" 2 ("edit" "merge"))', recovered

identical = write("identical.txt", base)
request(f'(open-file "{identical}")')
request('(core-apply-transaction "human" 0 (list (list 4 7 "TWO")))')
write("identical.txt", "one\nTWO\nthree\n")
assert request('(merge-disk-buffer)') == "in-sync"
assert request('(list (core-buffer-text) (core-buffer-version) (core-buffer-modified?))') == '("one\nTWO\nthree\n" 1 #f)'

conflict = write("conflict.txt", base)
request(f'(open-file "{conflict}")')
request('(core-apply-transaction "human" 0 (list (list 4 7 "TWO-LOCAL")))')
write("conflict.txt", "one\nTWO-DISK\nthree\n")
assert request('(merge-disk-buffer)') == '(conflict . 1)'
expected = "one\n<<<<<<< buffer\nTWO-LOCAL\n=======\nTWO-DISK\n>>>>>>> disk\nthree\n"
assert request('(core-buffer-text)') == '"' + expected + '"'
assert request('(list (core-buffer-version) (core-buffer-modified?) '
               '(map (lambda (change) (list (cadr change) (caddr change))) '
               '     (core-changes-since 0)))') == '(2 #t (("human" "edit") ("disk" "merge")))'

automatic = write("automatic.txt", base)
request(f'(open-file "{automatic}")')
request('(set-option "autoreload" "merge")')
request('(core-apply-transaction "human" 0 (list (list 0 3 "ONE")))')
write("automatic.txt", "one\ntwo\nTHREE\n")
deadline = time.monotonic() + 3
while time.monotonic() < deadline:
    if request('(core-buffer-version)') == "2":
        break
    time.sleep(0.05)
else:
    raise AssertionError("automatic merge did not arrive")
assert request('(list (core-buffer-text) (core-buffer-modified?) '
               '(map (lambda (change) (caddr change)) (core-changes-since 0)))') == '("ONE\ntwo\nTHREE\n" #t ("edit" "merge"))'

client.close()
PY

./kmacs-client.py --client stopper "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -f "$server_log" "$journal_path" "$test_tmp"/*.txt
rmdir "$test_tmp"
printf 'phase2 three-way merge: ok\n'
