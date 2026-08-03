#!/bin/sh
set -eu

# The shipped configuration through the REAL stack: a profiled client, the
# actual keymap, and the actual viewer painting actual rows.
#
# The batch suite covers what these plugins compute. It cannot cover two
# things. Batch code runs trusted, so it never proves a confined client can
# reach a PLUGIN's commands at all — the keymap dispatches through
# `handle-key`, and whether the command behind a key is reachable from an
# `editor` profile is a different question from whether it works. And a fold
# range is only useful if the viewer paints fewer rows for it, which nothing
# short of rendering can show.

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
capability_map=$test_tmp/capabilities
server_log=$test_tmp/server.log
notes=$test_tmp/notes.org
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$test_tmp"
}
trap cleanup EXIT HUP INT TERM

cat > "$notes" <<'ORG'
* Project alpha
Some text under alpha.
** TODO write the parser
* Project beta
** TODO buy milk
ORG

printf '%s\n' 'folder editor' 'setup editor' 'builder trusted' \
    >"$capability_map"
KMACS_INIT=$PWD/config/init.scm \
    bin/kmacs-core --server kmacs.scm '' "$socket_path" "$capability_map" \
    >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 200 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

# Every step is a key a person presses: `:edit <path>` to open the file, then
# space m c -- the extension leader, the org leader, and cycle. A client's
# current buffer is its own, so the file has to be opened by THIS client; that
# is also what makes this a test of reachability from an `editor` profile
# rather than of the commands in isolation.
fold_keys=$(python3 -c '
import json, sys
keys = [":"] + list("edit " + sys.argv[1]) + ["\r"]
keys += [" ", "m", "c"]
print(json.dumps(keys))' "$notes")
./kmacs-view.py --client folder --keys-json "$fold_keys" \
    "$socket_path" >"$test_tmp/model.json"

python3 - "$test_tmp/model.json" ./kmacs-view.py <<'PY'
import importlib.util
import json
import sys

model = json.load(open(sys.argv[1]))
assert model["folds"] == [[15, 64]], model["folds"]

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[2])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)
visible = lambda rows: [viewer.ANSI.sub("", row) for row in rows]

# the shipped config turns line numbers on, so this also shows them staying
# ABSOLUTE across the fold: 1, then 4 -- what a fold removes is rows, not lines
rows = visible(viewer.screen_rows(model, None, (40, 10), viewer.Viewports()))
assert rows[:3] == ["1 * Project alpha…", "4 * Project beta",
                    "5 ** TODO buy milk"], rows
assert "write the parser" not in "\n".join(rows), rows

# and with no folds the same model paints every line, so what changed is the
# folding and not the fixture
rows = visible(viewer.screen_rows(dict(model, folds=[]), None, (40, 10),
                                  viewer.Viewports()))
assert rows[:5] == ["1 * Project alpha", "2 Some text under alpha.",
                    "3 ** TODO write the parser", "4 * Project beta",
                    "5 ** TODO buy milk"], rows
PY

# unfolding through the same path returns every row
unfold_keys=$(python3 -c '
import json, sys
print(json.dumps([":"] + list("edit " + sys.argv[1]) + ["\r", " ", "m", "s"]))' "$notes")
./kmacs-view.py --client folder --keys-json "$unfold_keys" \
    "$socket_path" >"$test_tmp/open.json"
test "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["folds"])' \
    "$test_tmp/open.json")" = "[]"

# org-roam through the same real stack: the roam leader, the prompt, and a file
# that has to actually appear on disk. `set-option` is granted to the editor
# profile, so pointing the vault at the scratch directory is itself done as the
# confined client would do it.
vault=$test_tmp/vault
mkdir -p "$vault"
./kmacs-client.py --client setup "$socket_path" \
    "(set-option \"org-roam-directory\" \"$vault\")" >/dev/null

capture_keys=$(python3 -c '
import json
print(json.dumps([" ", "r", "c"] + list("End to end note") + ["\r"]))')
./kmacs-view.py --client folder --keys-json "$capture_keys" \
    "$socket_path" >/dev/null

created=$(ls "$vault" | head -1)
case "$created" in
    *-end_to_end_note.org) ;;
    *) printf 'FAIL: capture did not create a slugged note (got %s)\n' "$created" >&2
       ls -la "$vault" >&2
       exit 1 ;;
esac
grep -q '^:ID:' "$vault/$created" || {
    printf 'FAIL: the captured note has no id drawer\n' >&2
    cat "$vault/$created" >&2
    exit 1
}
grep -q '^#+title: End to end note$' "$vault/$created" || {
    printf 'FAIL: the captured note has no title\n' >&2
    cat "$vault/$created" >&2
    exit 1
}

# a daily note is idempotent: pressing the key twice on the same day opens the
# note rather than making a second one
./kmacs-view.py --client folder --keys-json '[" ","r","d"]' \
    "$socket_path" >/dev/null
./kmacs-view.py --client folder --keys-json '[" ","r","d"]' \
    "$socket_path" >/dev/null
daily_count=$(ls "$vault/daily" | wc -l)
test "$daily_count" -eq 1 || {
    printf 'FAIL: expected one daily note, found %s\n' "$daily_count" >&2
    ls -la "$vault/daily" >&2
    exit 1
}
grep -q '^#+title: [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$' \
    "$vault/daily/$(ls "$vault/daily" | head -1)" || {
    printf 'FAIL: the daily note is not titled with its date\n' >&2
    cat "$vault/daily"/* >&2
    exit 1
}

# ediff through the same path. Splitting, moving between windows and copying a
# hunk are all editor-profile operations, and the session is per client -- none
# of which a batch run exercises.
ediff_keys=$(python3 -c '
import json, sys
keys = [":"] + list("edit " + sys.argv[1]) + ["\r"]
keys += [":"] + list("edit " + sys.argv[2]) + ["\r"]
keys += [" ", "="] + list("left") + ["\r"]        # pick the other buffer
keys += ["a"]                                      # copy the left hunk rightwards
print(json.dumps(keys))' "$test_tmp/left.txt" "$test_tmp/right.txt")
printf 'one\ntwo\nthree\n' > "$test_tmp/left.txt"
printf 'one\nTWO\nthree\n' > "$test_tmp/right.txt"
./kmacs-view.py --client folder --keys-json "$ediff_keys" \
    "$socket_path" >"$test_tmp/ediff.json"

test "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["windowCount"])' \
    "$test_tmp/ediff.json")" = 2 || {
    printf 'FAIL: ediff did not lay out two windows\n' >&2
    exit 1
}
# The copy lands in the BUFFERS, not on disk -- ediff edits, saving is still
# yours -- so the check has to read the buffers. Both panes now hold the
# version that was copied, and neither file has been written.
# Read with granted primitives only. `ediff--with-buffer` is a plugin helper
# and the sweep denies it to a confined profile -- which is the confinement
# working, and a reminder that a test client is a real client.
agreed=$(./kmacs-client.py --client setup "$socket_path" \
    "(let ((a (begin (switch-buffer \"$test_tmp/left.txt\") (core-buffer-text)))
           (b (begin (switch-buffer \"$test_tmp/right.txt\") (core-buffer-text))))
       (list (equal? a b) (equal? a \"one\nTWO\nthree\n\")))")
test "$agreed" = '(#t #t)' || {
    printf 'FAIL: copying a hunk did not make the buffers agree (got %s)\n' "$agreed" >&2
    exit 1
}
test "$(cat "$test_tmp/left.txt")" = "$(printf 'one\ntwo\nthree\n')" || {
    printf 'FAIL: ediff wrote to disk; it should only edit the buffer\n' >&2
    exit 1
}

# Compile end to end: the job streams into a buffer while it runs, the errors
# are collected as they arrive, and the summary lands when it exits. Nothing
# about that is visible to a batch run, which is where the parsing is tested.
cat > "$test_tmp/build.sh" <<BUILD
echo "cc -c src.c"
echo "$test_tmp/src.c:2:6: error: something is wrong"
echo "$test_tmp/src.c:4:1: warning: unused thing"
exit 1
BUILD
printf 'line one\nline two\nline three\nline four\n' > "$test_tmp/src.c"

python3 - "$socket_path" "$test_tmp" <<'BUILDPY'
import socket
import sys
import time

socket_path, scratch = sys.argv[1:3]


def request(connection, kind, text):
    payload = text.encode()
    connection.sendall(f"{kind} {len(payload)}\n".encode() + payload)
    while True:
        header = bytearray()
        while not header.endswith(b"\n"):
            piece = connection.recv(1)
            if not piece:                  # refused or closed: do not spin
                raise SystemExit("FAIL: the session closed on the build client")
            header.extend(piece)
        response, length = header[:-1].decode("utf-8", "replace").split(" ", 1)
        body = b""
        while len(body) < int(length):
            body += connection.recv(int(length) - len(body))
        if response == "EVENT":
            continue
        return response, body.decode("utf-8", "replace")


connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
connection.connect(socket_path)
request(connection, "HELLO", "builder")
request(connection, "EVAL", f'(compile-run "sh {scratch}/build.sh")')

for _ in range(300):
    if request(connection, "EVAL", "(compile-error-count)")[1] == "2":
        break
    time.sleep(0.02)
else:
    raise SystemExit("FAIL: the build's errors were not collected")

output = request(connection, "EVAL",
                 '(begin (switch-buffer "*compile*") (core-buffer-text))')[1]
assert "cc -c src.c" in output, output
assert "$ sh" in output, output

# and next-error lands on the byte the compiler named
place = request(connection, "EVAL",
                "(begin (compile-move 1) (list (core-buffer-path) (car (selection-ranges))))")[1]
assert place == f'("{scratch}/src.c" (14 14))', place
connection.close()
BUILDPY

printf 'phase2 shipped configuration: ok\n'
