#!/bin/sh
set -eu

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
server_log=$test_tmp/server.log
source_file=$test_tmp/main.txt
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$test_tmp"
}
trap cleanup EXIT HUP INT TERM

printf 'hello\n' > "$source_file"
bin/kmacs-core --server kmacs.scm '' "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 200 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

# One persistent client drives the whole flow: LSP responses steer THIS live
# connection, so an ephemeral request/response client would not be a valid
# steer target.
python3 - "$socket_path" "$source_file" "$PWD/fake-lsp.py" "$test_tmp" <<'PY'
import ast
import json
import socket
import sys
import time

sock_path, source_file, server_cmd, root = sys.argv[1:5]

client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
client.connect(sock_path)


def frame(kind, payload):
    data = payload.encode()
    return f"{kind} {len(data)}\n".encode() + data


def receive():
    header = bytearray()
    while not header.endswith(b"\n"):
        header.extend(client.recv(1))
    kind, length = header[:-1].decode().split(" ", 1)
    body = bytearray()
    while len(body) < int(length):
        body.extend(client.recv(int(length) - len(body)))
    return kind, body.decode()


def evaluate(expression):
    client.sendall(frame("EVAL", expression))
    kind, value = receive()
    assert kind == "OK", (kind, value)
    return value


def poll(expression, expected, tries=200):
    for _ in range(tries):
        value = evaluate(expression)
        if value == expected:
            return value
        time.sleep(0.02)
    raise AssertionError(f"{expression!r} => {value!r}, wanted {expected!r}")


client.sendall(frame("HELLO", "dev"))
assert receive() == ("OK", "#t")

# Register + start the fake server, open the file.
evaluate(f'(begin '
         f'  (lsp-register-server "txt" "python3 {server_cmd}") '
         f'  (open-file "{source_file}") '
         f'  (lsp-start "txt" (get-entry "txt" *lsp-servers*) "{root}"))')

# Handshake completes asynchronously; utf-8 is negotiated.
poll('(lsp-ready? "txt")', "#t")
assert evaluate('(lsp-encoding "txt")') == '"utf-8"'

# didOpen -> one published diagnostic, read back.
evaluate('(lsp-open "txt")')
poll('(lsp-diagnostics "txt")', '((0 0 1 "boom"))')

# The diagnostic reaches the viewer-neutral render model for the current buffer.
model = json.loads(ast.literal_eval(evaluate('(render-view)')))
assert model["diagnostics"] == [
    {"line": 0, "character": 0, "severity": 1, "message": "boom"}], model["diagnostics"]

# Hover text arrives through the async callback (stored in a register here).
evaluate('(begin (set-register "hover" (list)) '
         '  (lsp-hover "txt" (lambda (text) (set-register "hover" (list (or text "none"))))))')
poll('(register "hover")', '("hovered")')

# References: list of (path line character); check count and first coordinates.
evaluate('(begin (set-register "refs" (list)) '
         '  (lsp-references "txt" '
         '    (lambda (locs) (set-register "refs" '
         '      (list (number->string (length locs)) '
         '            (number->string (cadr (car locs))) '
         '            (number->string (caddr (car locs))))))))')
poll('(register "refs")', '("2" "1" "0")')

# Definition steers THIS live client to the target: the async callback names
# the captured identity, opens the file, and seeds the cursor at (0,2) = byte 2.
evaluate('(begin (set-selections (list (list 0 0))) '
         '  (lsp-definition "txt" (lambda (loc) (lsp-goto "dev" "txt" loc))))')
poll('(list (core-buffer-name) (selections))', f'("{source_file}" ((2 2)))')

# A confined readonly client may read diagnostics but not control the server.
assert evaluate('(eval-string "(lsp-diagnostics \\"txt\\")" (capability-environment "readonly"))') \
    == '((0 0 1 "boom"))'
assert evaluate('(catch #t (lambda () '
                '  (eval-string "(lsp-stop \\"txt\\")" (capability-environment "readonly")) "allowed") '
                '(lambda error "denied"))') == '"denied"'

# Polite shutdown terminates the server process.
assert evaluate('(lsp-stop "txt")') == "#t"
evaluate('(core-stop)')
client.close()
PY

wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -rf "$test_tmp"
printf 'phase2 lsp client: ok\n'
