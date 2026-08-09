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
cat > "$test_tmp/test.sh" <<TESTS
echo "running focused tests"
echo "one test failed"
exit 1
TESTS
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

for _ in range(300):
    dashboard = request(
        connection, "EVAL",
        '(let ((status (workspace-dashboard-current-status))) '
        '  (list (jget status "buildStatus") '
        '        (vector->list (jget status "attention"))))',
    )[1]
    if dashboard == '("failed" ("build failed · 2 locations"))':
        break
    time.sleep(0.02)
else:
    raise SystemExit(f"FAIL: build status did not reach the dashboard: {dashboard}")

output = request(connection, "EVAL",
                 '(begin (switch-buffer "*compile*") (core-buffer-text))')[1]
assert "cc -c src.c" in output, output
assert "$ sh" in output, output

# and next-error lands on the byte the compiler named
place = request(connection, "EVAL",
                "(begin (compile-move 1) (list (core-buffer-path) (car (selection-ranges))))")[1]
assert place == f'("{scratch}/src.c" (14 14))', place

# tests have an independent job, output buffer, and dashboard lane
request(connection, "EVAL", f'(test-run "sh {scratch}/test.sh")')
for _ in range(300):
    dashboard = request(
        connection, "EVAL",
        '(let ((status (workspace-dashboard-current-status))) '
        '  (list (jget status "buildStatus") (jget status "testStatus") '
        '        (vector->list (jget status "attention"))))',
    )[1]
    if dashboard == '("failed" "failed" ("build failed · 2 locations" "tests failed"))':
        break
    time.sleep(0.02)
else:
    raise SystemExit(f"FAIL: test status did not reach the dashboard: {dashboard}")

test_output = request(connection, "EVAL",
                      '(begin (switch-buffer "*test*") (core-buffer-text))')[1]
assert "running focused tests" in test_output, test_output
assert "one test failed" in test_output, test_output
connection.close()
BUILDPY

# Language servers, reached the way a person reaches them. Everything below the
# plugin was already built and tested -- transport, framing, positions,
# lifecycle, sync, diagnostics, navigation, hover, actions, formatting -- and a
# person could not press a key to get at ANY of it: thirty-two signed
# procedures, no commands, no bindings. So this test presses keys.
#
# The hermetic fake server from lsp-test.sh stands in for a real one, which is
# what makes this runnable anywhere.
lsp_source=$test_tmp/hello.c
printf 'int main(void) {\n    return 0;\n}\n' > "$lsp_source"
python3 - "$socket_path" "$lsp_source" "$PWD/fake-lsp.py" <<'LSPPY'
import socket, sys, time
path, source, fake = sys.argv[1], sys.argv[2], sys.argv[3]

def frame(kind, payload):
    body = payload.encode()
    return f"{kind} {len(body)}\n".encode() + body

def receive(connection):
    header = b""
    while not header.endswith(b"\n"):
        header += connection.recv(1)
    kind, length = header[:-1].decode().split(" ", 1)
    body = b""
    while len(body) < int(length):
        body += connection.recv(int(length) - len(body))
    return body.decode()

connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
connection.connect(path)
connection.sendall(frame("HELLO", "builder"))
receive(connection)

def evaluate(expression):
    connection.sendall(frame("EVAL", expression))
    return receive(connection)

def until(expression, unwanted, tries=100):
    for _ in range(tries):
        value = evaluate(expression)
        if value != unwanted:
            return value
        time.sleep(0.05)
    return evaluate(expression)

# Point the shipped registry at the fake -- the one thing a real machine
# differs on. The compile step above already opened a .c file, so a clangd
# spawn has been tried and remembered; the memo is keyed on the COMMAND, so
# pointing it somewhere else is enough to make it try again.
evaluate(f'(lsp-register-server "c" "python3 {fake}")')
evaluate(f'(set! *lsp-servers* (list (cons "c" "python3 {fake}")))')

# opening a .c file must START a server with no further ceremony
evaluate(f'(open-file "{source}")')
# The compile step above already opened a .c file, so a clangd spawn was tried
# and failed. Recovering from that is exactly what `space L !` is for, and it
# is the path a user takes after installing a server -- so the test takes it
# too, rather than reaching behind the plugin to reset its state.
evaluate('(begin (handle-key " ") (handle-key "L") (handle-key "!") #t)')
assert until('(lsp-ready? "c")', "#f") == "#t", "restart did not bring a server up"

# `space L` is the leader, and it must ANNOUNCE itself -- a leader that opens
# onto a blank hint bar is a leader nobody discovers
hints = evaluate('(begin (handle-key " ") (handle-key "L") '
                 '(list (mode) (length (key-hints))))')
assert hints.startswith('("lsp-leader"'), hints
assert hints != '("lsp-leader" 0)', "the lsp leader shows no which-key hints"
evaluate('(handle-key "escape")')

# diagnostics arrive without anyone asking, and reach the picker on `space L e`
# Diagnostics must arrive from ORDINARY editing -- the handshake finishes after
# the file is open, so the buffer is announced on the next request in the
# client's own context. Pressing a movement key is the whole ceremony.
for _ in range(60):
    evaluate('(handle-key "j")')
    if evaluate('(length (lsp-diagnostics "c"))') != "0":
        break
    time.sleep(0.05)
assert evaluate('(length (lsp-diagnostics "c"))') != "0", "no diagnostics arrived"
evaluate('(begin (handle-key " ") (handle-key "L") (handle-key "e"))')
picker = evaluate('(list (mode) (length (picker-items)))')
assert picker == '("picker" 1)', picker
evaluate('(handle-key "escape")')

# `g d` moves the cursor -- the fake answers definition with line 0 character 2
evaluate('(set-selections (list (list 4 4)))')
evaluate('(begin (handle-key "g") (handle-key "d") #t)')
assert until('(selection-ranges)', "((4 4))") == "((2 2))", "g d did not jump"

# and the pickers that take a round trip actually fill
for key, label in (("r", "references"), ("a", "code actions"), ("s", "symbols")):
    evaluate('(set-selections (list (list 4 4)))')
    evaluate(f'(begin (handle-key " ") (handle-key "L") (handle-key "{key}") #t)')
    filled = until('(list (mode) (length (picker-items)))', '("normal" 0)')
    assert filled.startswith('("picker"') and not filled.endswith("0)"), \
        f"{label} picker stayed empty: {filled}"
    evaluate('(handle-key "escape")')

# a filetype with no registered server must SAY so rather than do nothing
evaluate('(core-buffer-create "plain.txt" "hello")')
evaluate('(switch-buffer "plain.txt")')
evaluate('(begin (handle-key " ") (handle-key "L") (handle-key "k") #t)')
said = evaluate('(car (reverse (messages)))')
assert "no language server" in said or "no filetype" in said, said
connection.close()
LSPPY

printf 'phase2 shipped configuration: ok\n'
