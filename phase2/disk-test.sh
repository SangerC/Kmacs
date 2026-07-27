#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
file_path=$test_tmp/document.txt
server_log=$test_tmp/server.log
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -f "$socket_path" "$file_path" "$server_log"
    rmdir "$test_tmp" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

printf alpha >"$file_path"
bin/kmacs-core --server kmacs.scm '' "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

python3 - "$socket_path" "$file_path" <<'PY'
import os
import socket
import sys
import time

socket_path, file_path = sys.argv[1:]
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

def request(kind, payload):
    client.sendall(frame(kind, payload))
    while True:
        response, value = receive()
        if response == "EVENT":
            continue
        assert response == "OK", (response, value)
        return value

assert request("HELLO", "disk-watcher") == "#t"
assert request("EVAL", f'(open-file "{file_path}")') == f'"{file_path}"'
assert request("WATCH", "version") == "#t"

with open(file_path, "w", encoding="utf-8") as output:
    output.write("beta")
kind, version = receive()
assert kind == "EVENT" and version == "1", (kind, version)
state = request("EVAL", '(list (core-buffer-text) (core-buffer-version) '
                                '(core-buffer-modified?) (core-changes-since 0))')
assert state == '("beta" 1 #f ((1 "disk" "reload" ((0 5 "beta")))))', state

request("EVAL", '(core-apply-transaction "human" 1 (list (list 0 4 "BETA")))')
kind, version = receive()
assert kind == "EVENT" and version == "2", (kind, version)
with open(file_path, "w", encoding="utf-8") as output:
    output.write("gamma")
kind, version = receive()
assert kind == "EVENT" and version == "2", (kind, version)
dirty = request("EVAL", '(list (core-buffer-text) (core-buffer-version) '
                                '(core-buffer-modified?) (messages))')
expected_warning = f'file changed on disk with unsaved edits: {file_path}'
assert dirty == f'("BETA" 2 #t ("{expected_warning}"))', dirty

os.unlink(file_path)
kind, version = receive()
assert kind == "EVENT" and version == "2", (kind, version)
missing = request("EVAL", '(messages)')
expected_missing = f'file disappeared on disk: {file_path}'
assert missing == f'("{expected_warning}" "{expected_missing}")', missing
time.sleep(0.4)
assert request("EVAL", '(messages)') == missing
client.close()
PY

./kmacs-client.py --client stopper "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -f "$server_log"
rmdir "$test_tmp"
printf 'phase2 disk watcher: ok\n'
