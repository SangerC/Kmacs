#!/bin/sh
set -eu

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
capability_map=$test_tmp/capabilities
server_log=$test_tmp/server.log
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    for path in "$socket_path" "$capability_map" "$server_log" \
                "$test_tmp/editor.json" "$test_tmp/observer.json"; do
        [ ! -e "$path" ] || rm "$path"
    done
    rmdir "$test_tmp" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

printf '%s\n' 'viewer editor' 'observer readonly' 'stop editor' >"$capability_map"
bin/kmacs-core --server kmacs.scm '' "$socket_path" "$capability_map" \
    >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

./kmacs-view.py --client viewer --keys-json '["i","H","i","escape"]' \
    "$socket_path" >"$test_tmp/editor.json"
./kmacs-view.py --client observer --keys-json '[]' \
    "$socket_path" >"$test_tmp/observer.json"

python3 - "$test_tmp/editor.json" "$test_tmp/observer.json" <<'PY'
import json
import sys

editor = json.load(open(sys.argv[1]))
observer = json.load(open(sys.argv[2]))
assert editor["text"] == "Hi"
assert editor["mode"] == "normal"
assert editor["version"] == 2
assert editor["selections"] == [[2, 2]]
assert editor["client"] == "viewer"
assert editor["profile"] == "editor"
assert observer["text"] == "Hi"
assert observer["version"] == 2
assert observer["client"] == "observer"
assert observer["profile"] == "readonly"
PY

./kmacs-client.py --client stop "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
printf 'phase2 terminal viewer: ok\n'
