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
        ./kmacs-client.py --client stopper "$socket_path" '(core-stop)' >/dev/null 2>&1 || true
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

# Register the hermetic fake server for the "txt" filetype, open a file, and
# start + initialize the server. lsp-start is trusted-only; the dev client here
# runs in the default trusted profile.
./kmacs-client.py --client dev "$socket_path" "(begin
    (lsp-register-server \"txt\" \"python3 $PWD/fake-lsp.py\")
    (open-file \"$source_file\")
    (lsp-start \"txt\" (get-entry \"txt\" *lsp-servers*) \"$test_tmp\"))" >/dev/null

# The handshake completes asynchronously on the event loop: initialize response
# negotiates utf-8, then the client sends initialized and marks the server ready.
attempt=0
ready=
while [ "$attempt" -lt 200 ]; do
    ready=$(./kmacs-client.py --client dev "$socket_path" '(lsp-ready? "txt")')
    [ "$ready" != '#t' ] || break
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$ready" = '#t'
test "$(./kmacs-client.py --client dev "$socket_path" '(lsp-encoding "txt")')" = '"utf-8"'

# didOpen the buffer; the fake server answers with one diagnostic for its uri.
./kmacs-client.py --client dev "$socket_path" \
    "(begin (switch-buffer \"$source_file\") (lsp-open \"txt\"))" >/dev/null

attempt=0
diagnostics=
while [ "$attempt" -lt 200 ]; do
    diagnostics=$(./kmacs-client.py --client dev "$socket_path" \
        "(begin (switch-buffer \"$source_file\") (lsp-diagnostics \"txt\"))")
    [ "$diagnostics" = '()' ] || break
    sleep 0.02
    attempt=$((attempt + 1))
done
test "$diagnostics" = '((0 0 1 "boom"))'

# A confined readonly client may read diagnostics but cannot start or stop a
# server (trusted-only) — language intelligence is visible, control is not.
readonly_diags=$(./kmacs-client.py --client dev "$socket_path" \
    "(begin (switch-buffer \"$source_file\")
            (eval-string \"(lsp-diagnostics \\\"txt\\\")\" (capability-environment \"readonly\")))")
test "$readonly_diags" = '((0 0 1 "boom"))'
denied=$(./kmacs-client.py --client dev "$socket_path" \
    '(catch #t (lambda () (eval-string "(lsp-stop \"txt\")" (capability-environment "readonly")) "allowed")
              (lambda error "denied"))')
test "$denied" = '"denied"'

# Polite shutdown terminates the server process.
test "$(./kmacs-client.py --client dev "$socket_path" '(lsp-stop "txt")')" = '#t'

./kmacs-client.py --client dev "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
trap - EXIT HUP INT TERM
rm -rf "$test_tmp"
printf 'phase2 lsp client: ok\n'
