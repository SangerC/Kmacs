#!/bin/sh
set -eu

# The ACP agent client (config/plugins/70-acp.scm). It needs a live session
# rather than the batch host, because every interesting message arrives from
# the event loop: the transcript is written by notifications, and the file
# read, the permission answer, and the write all happen while the prompt
# request is still open.
#
# The invariant that matters is the last one: a `fs/write_text_file` must land
# as a PROPOSAL, not as an edit. The buffer's text is unchanged until a person
# accepts it.

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
server_log=$test_tmp/server.log
target=$test_tmp/notes.txt
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$test_tmp"
}
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    exit 1
}

# The plugin under test is the shipped one, so this also proves the shipped
# configuration loads and its plugins are in force in a real session.
KMACS_INIT=$PWD/config/init.scm \
    bin/kmacs-core --server kmacs.scm '' "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 200 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

printf 'first\nmiddle\nlast\n' > "$target"

# Wait until a probe expression returns the expected value, or give up. Every
# assertion here is over asynchronous state, so polling is the only honest way
# to read it.
await() {
    label=$1
    want=$2
    expression=$3
    attempt=0
    got=
    while [ "$attempt" -lt 300 ]; do
        got=$(./kmacs-client.py --client observer "$socket_path" "$expression")
        [ "$got" != "$want" ] || return 0
        sleep 0.02
        attempt=$((attempt + 1))
    done
    fail "$label" "$want" "$got"
}

./kmacs-client.py --client runner "$socket_path" \
    "(begin
       (set-option \"permission-mode\" \"allow\")
       (acp-register-agent \"fake\" \"python3 $PWD/fake-acp.py $target\")
       (acp-start \"fake\"))" >/dev/null

# the handshake: initialize, then session/new, both answered from the event loop
await "the agent handshake reaches a session" '"session-1"' \
    '(let ((id (car (acp-connections)))) (acp-get id "session"))'

./kmacs-client.py --client runner "$socket_path" \
    '(acp-send-prompt "please edit it")' >/dev/null

# a streamed reply lands in the transcript buffer, and the thought chunk does
# NOT, because acp-show-thoughts is off by default
await "the transcript streams the reply and hides thoughts" '(#t #f #t)' \
    '(let ((previous (core-buffer-name)))
       (core-buffer-switch "*acp:fake*")
       (let ((text (core-buffer-text)))
         (core-buffer-switch previous)
         (list (and (string-position "reading the file" text) #t)
               (and (string-position "(thinking)" text) #t)
               (and (string-position "-- done" text) #t))))'

# the agent read the file; serving it opened it as a buffer, which is how a
# read is served at all -- and what makes an unsaved edit visible to the agent
await "the file the agent read is an open buffer" '#t' \
    "(and (member \"$target\" (map (lambda (name)
              (let ((previous (core-buffer-name)))
                (core-buffer-switch name)
                (let ((path (core-buffer-path))) (core-buffer-switch previous) path)))
            (core-buffer-names))) #t)"

# THE invariant: the write arrived as a proposal and the buffer is untouched
await "the write is a proposal and the buffer is unchanged" '(1 "first
middle
last
")' \
    '(let* ((name (car (proposal-names)))
            (source (car (proposal name)))
            (previous (core-buffer-name)))
       (core-buffer-switch source)
       (let ((text (core-buffer-text)))
         (core-buffer-switch previous)
         (list (length (proposal-names)) text)))'

# the reduction: one edit spanning only the changed middle line, not the file
await "the proposal is one edit over the changed span" '((6 12 "MIDDLE"))' \
    '(let* ((name (car (proposal-names))) (state (proposal name)))
       (cadddr state))'

# and accepting it is what changes the text
./kmacs-client.py --client runner "$socket_path" \
    '(let* ((name (car (proposal-names))) (source (car (proposal name))))
       (switch-buffer source)
       (accept-proposals))' >/dev/null

test "$(./kmacs-client.py --client observer "$socket_path" \
    '(let* ((previous (core-buffer-name)))
       (core-buffer-switch "'"$target"'")
       (let ((text (core-buffer-text)))
         (core-buffer-switch previous)
         (list (length (proposal-names)) text)))')" \
    = '(0 "first
MIDDLE
last
")' || fail "accepting a proposal applies it" '(0 "first\nMIDDLE\nlast\n")' \
    "$(./kmacs-client.py --client observer "$socket_path" '(core-buffer-text)')"

# The agent's permission request goes through the SAME broker a pipe does --
# `permission-mode`, the same rules, the same prompt. ACP is the case the broker
# is best at: it is asynchronous, so a pending request simply goes unanswered
# until a human decides, rather than the retry the socket path is forced into.
# Denying answers with the agent's own reject option, so the agent gets a
# decision rather than a hang.
./kmacs-client.py --client runner "$socket_path" \
    '(begin (acp-stop) (set-option "permission-mode" "deny"))' >/dev/null
await "stopping the agent clears the connection" '()' '(acp-connections)'

printf 'first\nmiddle\nlast\n' > "$target"
./kmacs-client.py --client runner "$socket_path" \
    "(begin (switch-buffer \"*scratch*\")
            (catch #t (lambda () (core-buffer-delete \"$target\")) (lambda e #f))
            (acp-start \"fake\"))" >/dev/null
await "a second session starts" '"session-1"' \
    '(let ((id (car (acp-connections)))) (acp-get id "session"))'
./kmacs-client.py --client runner "$socket_path" \
    '(acp-send-prompt "please edit it")' >/dev/null

await "a denied permission ends the turn without a proposal" '(0 #t)' \
    '(let ((previous (core-buffer-name)))
       (core-buffer-switch "*acp:fake*")
       (let ((text (core-buffer-text)))
         (core-buffer-switch previous)
         (list (length (proposal-names))
               (and (string-position "not permitted" text) #t))))'

# The ASK path, which is the one ACP is best at: the agent's request goes
# pending and its JSON-RPC reply is simply not sent until a human answers. No
# retry, because the protocol is asynchronous -- the deferral the socket path
# cannot have. Two persistent connections, because the asker and the answerer
# both have to be present at the moment the agent asks.
printf 'first\nmiddle\nlast\n' > "$target"
python3 - "$socket_path" "$target" "$PWD/fake-acp.py" <<'ASKPY'
import socket
import sys
import time

socket_path, target, agent_command = sys.argv[1:4]


def request(connection, kind, text):
    payload = text.encode()
    connection.sendall(f"{kind} {len(payload)}\n".encode() + payload)
    while True:
        header = bytearray()
        while not header.endswith(b"\n"):
            header.extend(connection.recv(1))
        response, length = header[:-1].decode("utf-8", "replace").split(" ", 1)
        body = b""
        while len(body) < int(length):
            body += connection.recv(int(length) - len(body))
        if response == "EVENT":
            continue
        return response, body.decode("utf-8", "replace")


def connect(name):
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.connect(socket_path)
    request(connection, "HELLO", name)
    return connection


def until(connection, expression, wanted, label):
    body = None
    for _ in range(300):
        response, body = request(connection, "EVAL", expression)
        if body == wanted:
            return
        time.sleep(0.02)
    raise SystemExit(f"FAIL: {label}\n  expected: {wanted}\n  actual:   {body}")


# the human connects first and stays, so it is the supervisor
human = connect("human")
driver = connect("driver")

request(driver, "EVAL", '(begin (set-option "permission-mode" "ask")'
                        ' (permission-forget-rules)'
                        f' (acp-register-agent "ask" "python3 {agent_command} {target}")'
                        ' (acp-start "ask"))')
until(human, '(let ((id (car (acp-connections)))) (acp-get id "session"))',
      '"session-1"', "the second agent reaches a session")
request(driver, "EVAL", '(acp-send-prompt "please edit it")')

# the prompt names the agent's OWN classification of the call -- toolCall.kind
# -- which is what makes "allow every agent edit" a meaningful answer
until(human, "(picker-items)",
      '("allow once: batch: agent edit write ' + target + '" "allow always"'
      ' "allow every agent edit" "deny" "deny always" "deny every agent edit")',
      "the supervisor is asked, keyed on the agent's classification")

# and the standing count is what tells you so without opening the transcript
until(human, '(jget (json-parse (render-view-window 64)) "approvals")', "1",
      "a waiting approval is counted for the status line")

request(human, "EVAL", '(handle-key "\\r")')      # allow once
until(human, "(length (proposal-names))", "1",
      "the deferred reply lets the agent proceed")
until(human, '(jget (json-parse (render-view-window 64)) "approvals")', "0",
      "answering clears the count")

human.close()
driver.close()
ASKPY

printf 'phase2 acp agent client: ok\n'
