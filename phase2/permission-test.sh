#!/bin/sh
set -eu

# The permission broker (scm/permissions.scm) needs a live session with TWO
# clients, because the whole point is that the one asking and the one answering
# are different actors. A batch run is trusted, so it is never brokered at all,
# and a single client has nobody to approve it.

cd "$(dirname "$0")"
export KMACS_INIT=""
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
    rm -rf "$test_tmp"
}
trap cleanup EXIT HUP INT TERM

printf '%s\n' 'human editor' 'agent editor' 'lone editor' 'boss trusted' \
    >"$capability_map"
bin/kmacs-core --server kmacs.scm 'hello world' "$socket_path" "$capability_map" \
    >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 200 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

python3 - "$socket_path" <<'PY'
import socket
import sys

failures = []


def check(label, expected, actual):
    if expected != actual:
        failures.append(f"FAIL: {label}\n  expected: {expected!r}\n  actual:   {actual!r}")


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
        if response == "EVENT":            # unsolicited view notifications
            continue
        return response, body.decode("utf-8", "replace")


def connect(name):
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.connect(sys.argv[1])
    request(connection, "HELLO", name)
    return connection


def evaluate(connection, expression):
    return request(connection, "EVAL", expression)


# The human connects FIRST, which is what makes it the supervisor: the oldest
# client is the person who started the session.
human = connect("human")
agent = connect("agent")
select = '(set-selections (list (list 0 5)))'


def pipe(command):
    return evaluate(agent, f'(begin {select} (pipe-selections "{command}"))')


def key(name):
    return evaluate(human, f'(handle-key "{name}")')


# A program naming the procedure is asked; the answer is not "no", it is
# "pending" -- a distinguishable outcome the caller can retry.
response, detail = pipe("tr a-z A-Z")
check("an agent's pipe is brokered, not refused", "ERR", response)
check("pending is distinguishable from denied",
      '(permission-pending ("pipe awaiting approval, try again: tr a-z A-Z"))', detail)

# ...and the human is looking at the answers a person actually has. The two
# "every <kind>" entries are the grain that makes "always" useful against an
# agent, where the detail differs on every call and the KIND does not.
check("the supervisor is asked, at both grains",
      ('OK', '("picker" ("allow once: agent: pipe tr a-z A-Z" "allow always"'
              ' "allow every pipe" "deny" "deny always" "deny every pipe"))'),
      evaluate(human, '(list (mode) (picker-items))'))

key("\\r")                                  # allow once
check("the retry after approval succeeds", ("OK", "1"), pipe("tr a-z A-Z"))
check("and it is what changed the buffer", ("OK", '"HELLO world"'),
      evaluate(agent, "(core-buffer-text)"))

# the grant was for THAT command and was consumed, so the next one asks again
check("a one-shot grant covers one command, once", "ERR", pipe("tr a-z A-Z")[0])
check("a different command asks separately", "ERR", pipe("whoami")[0])
evaluate(human, '(handle-key "escape")')

# "always" is remembered, so the retry works and nothing is asked after it
pipe("cat")
key("j")
key("\\r")                                  # allow always
check("allow always survives the retry", ("OK", "1"), pipe("cat"))
check("...and is not asked again", ("OK", "1"), pipe("cat"))
check("the supervisor is left alone", ("OK", '"normal"'), evaluate(human, "(mode)"))

pipe("id")
for _ in range(4):
    key("j")
key("\\r")                                  # deny always
check("deny always refuses without asking again",
      ('ERR', '(permission-denied ("pipe denied: id"))'), pipe("id"))


# the auto mode every agent client has, and its opposite
evaluate(agent, '(set-option "permission-mode" "allow")')
check("allow mode approves without asking", ("OK", "1"), pipe("rev"))
evaluate(agent, '(set-option "permission-mode" "deny")')
check("deny mode refuses without asking",
      ('ERR', '(permission-denied ("pipe denied: sort"))'), pipe("sort"))
evaluate(agent, '(set-option "permission-mode" "ask")')

# THE distinction the broker rests on: a keystroke is a human's intent, an
# expression is a program's. The same client, the same authority, no prompt.
# (the buffer says OLLEH because the allow-mode case above piped it through rev)
check("a key pressed at a keyboard is not brokered",
      ('OK', '("normal" "OLLEH WORLD")'),
      evaluate(human, '(begin (set-selections (list (list 6 11))) (handle-key "|")'
                      ' (for-each (lambda (character) (handle-key character))'
                      '  (list "t" "r" " " "a" "-" "z" " " "A" "-" "Z"))'
                      ' (handle-key "\\r") (list (mode) (core-buffer-text)))'))

# answering is granted to nobody: a client that could NAME it could approve
# another agent's request. The supervisor reaches it through the picker.
check("an agent cannot answer or enumerate requests",
      ('ERR', '(capability-denied ("permission-answer is not granted"))'),
      evaluate(agent, '(permission-answer 1 "always")'))
check("...nor read the queue",
      ('ERR', '(capability-denied ("permission-requests is not granted"))'),
      evaluate(agent, "(permission-requests)"))

# The kind grain, done LAST because a kind-wide allow would otherwise answer
# every case after it. One answer covers a whole class of request, which is how
# "let it get on with it" stays one keystroke rather than one per command --
# and it is the grain an agent's own classifier hands us.
pipe("tr a-z a-z")
for _ in range(2):
    key("j")
key("\\r")                                  # allow every pipe
check("allow every <kind> covers a command never seen before",
      ("OK", "1"), pipe("tr A-Z A-Z"))
check("...and an exact deny still outranks it",
      ('ERR', '(permission-denied ("pipe denied: id"))'), pipe("id"))

human.close()
agent.close()

# Clearing the rules is a TRUSTED operation -- a client that could forget them
# could forget a "deny always" someone meant. Only a trusted profile can.
boss = connect("boss")
evaluate(boss, "(permission-forget-rules)")
boss.close()

# Nobody to ask is not the same as nobody objecting. The lone client is its own
# requester, so there is no supervisor, and the answer is no.
lone = connect("lone")
check("with no one to approve, the answer is no",
      ('ERR', '(permission-denied ("pipe denied: uname"))'),
      evaluate(lone, f'(begin {select} (pipe-selections "uname"))'))
lone.close()

for failure in failures:
    print(failure)
sys.exit(1 if failures else 0)
PY

printf 'phase2 permission broker: ok\n'
