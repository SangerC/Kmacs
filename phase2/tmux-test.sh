#!/bin/sh
set -eu

# The tmux control-mode client, against REAL tmux. A fake peer would be
# possible and would be worth much less: what this needs to be right about is
# tmux's actual behaviour, including the part that a reading of the protocol
# does not tell you -- that a client attaching gets a %begin/%end block of
# tmux's own before it has asked anything, which is what made the first version
# hand that empty block to the first command's continuation and never learn the
# pane id.
#
# It also needs a live session rather than the batch host: every line of the
# protocol arrives on the event loop, which a batch run does not have.

cd "$(dirname "$0")"

if ! command -v tmux >/dev/null 2>&1; then
    printf 'phase2 tmux control mode: skipped (no tmux)\n'
    exit 0
fi

test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
server_log=$test_tmp/server.log
tmux_session=kmacs-test-$$
server_pid=

cleanup() {
    tmux kill-session -t "$tmux_session" 2>/dev/null || true
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$test_tmp"
}
trap cleanup EXIT HUP INT TERM

unset TMUX 2>/dev/null || true
KMACS_INIT=$PWD/config/init.scm \
    bin/kmacs-core --server kmacs.scm '' "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 300 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

python3 - "$socket_path" "$tmux_session" <<'PY'
import socket
import sys
import time

socket_path, session_name = sys.argv[1:3]


def request(connection, kind, text):
    payload = text.encode()
    connection.sendall(f"{kind} {len(payload)}\n".encode() + payload)
    while True:
        header = bytearray()
        while not header.endswith(b"\n"):
            piece = connection.recv(1)
            if not piece:
                raise SystemExit("FAIL: the session closed")
            header.extend(piece)
        response, length = header[:-1].decode("utf-8", "replace").split(" ", 1)
        body = b""
        while len(body) < int(length):
            body += connection.recv(int(length) - len(body))
        if response == "EVENT":
            continue
        return response, body.decode("utf-8", "replace")


def until(connection, expression, accept, label):
    body = None
    for _ in range(400):
        body = request(connection, "EVAL", expression)[1]
        if accept(body):
            return body
        time.sleep(0.05)
    raise SystemExit(f"FAIL: {label}\n  last saw: {body}")


connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
connection.connect(socket_path)
request(connection, "HELLO", "runner")
request(connection, "EVAL", f'(set-option "tmux-session" "{session_name}")')
request(connection, "EVAL", "(begin (tmux-start) 'started)")

# THE case a protocol reading does not warn you about: tmux emits its own
# %begin/%end block on attach, so the pane id is only learned if that block is
# not mistaken for the first command's reply.
until(connection, "(tmux-pane)", lambda body: body != "#f",
      "the pane id was never learned")

# keys go to the pane as tmux's own key names or as literal text, and the
# screen comes back RENDERED -- no escape sequence is interpreted on this side
request(connection, "EVAL",
        '(for-each tmux-send-key (list "e" "c" "h" "o" " " "z" "e" "b" "r" "a"))')
request(connection, "EVAL", '(tmux-send-key "ret")')
screen = until(connection,
               '(begin (switch-buffer "*tmux*") (core-buffer-text))',
               lambda body: "zebra" in body,
               "the pane's output never reached the buffer")
assert "\\033" not in screen and "\x1b" not in screen, repr(screen[:200])

# attaching again finds the SAME session rather than making a second one --
# without -A a crash-restart loop leaves a drift of detached sessions
request(connection, "EVAL", "(begin (tmux-detach) 'detached)")
until(connection, "(tmux-running?)", lambda body: body == "#f",
      "the client did not detach")
request(connection, "EVAL", "(begin (tmux-start) 'restarted)")
until(connection, "(tmux-pane)", lambda body: body != "#f",
      "reattaching did not find the pane")
screen = until(connection,
               '(begin (switch-buffer "*tmux*") (core-buffer-text))',
               lambda body: "zebra" in body,
               "the reattached session lost its scrollback")
connection.close()
PY

# ...and the session it left behind is the named one, not a drift of anonymous
# ones. Detaching must never have killed the server: that is the whole point.
count=$(tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -c "^$tmux_session$" || true)
if [ "$count" != "1" ]; then
    printf 'FAIL: expected exactly one named session, found %s\n' "$count" >&2
    tmux list-sessions >&2 2>/dev/null || true
    exit 1
fi

printf 'phase2 tmux control mode: ok\n'
