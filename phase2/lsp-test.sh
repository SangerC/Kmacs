#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
server_log=$test_tmp/server.log
source_file=$test_tmp/main.txt
rename_a=$test_tmp/rename-a.txt
rename_b=$test_tmp/rename-b.txt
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
printf 'same alpha\n' > "$rename_a"
printf 'same beta\n' > "$rename_b"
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
python3 - "$socket_path" "$source_file" "$PWD/fake-lsp.py" "$test_tmp" \
    "$rename_a" "$rename_b" <<'PY'
import ast
import json
import socket
import sys
import time

sock_path, source_file, server_cmd, root, rename_a, rename_b = sys.argv[1:7]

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
         f'  (lsp-set-configuration "phase2" (list (cons "enabled" #t))) '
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

# Inlay hints are async, viewer-neutral virtual text. Label parts normalize to
# one string and the buffer remains byte-identical.
before_hints = evaluate('(core-buffer-text)')
assert evaluate('(lsp-inlay-hints "txt")') == '#t'
poll('(lsp-current-inlay-hints)', '((1 ": text@0#2" 2))')
model = json.loads(ast.literal_eval(evaluate('(render-view)')))
assert model["inlayHints"] == [{"offset": 1, "label": ": text@0#2", "kind": 2}]
assert evaluate('(core-buffer-text)') == before_hints

# Diagnostics retain their published version/text coordinate space and map
# through later content-bearing edits before the server refreshes them.
evaluate('(replace-selection 0 0 "XX" "human")')
assert evaluate('(lsp-diagnostics "txt")') == '((0 2 1 "boom"))'
assert evaluate('(lsp-current-inlay-hints)') == '((3 ": text@0#2" 2))'
model = json.loads(ast.literal_eval(evaluate('(render-view)')))
assert model["diagnostics"][0]["character"] == 2, model["diagnostics"]

# Hover text arrives through the async callback (stored in a register here).
evaluate('(begin (set-register "hover" (list)) '
         '  (lsp-hover "txt" (lambda (text) (set-register "hover" (list (or text "none"))))))')
poll('(register "hover")', '("hovered")')

# The user-facing hover surface posts into the ordinary message stream, causing
# a viewer event through the same Scheme policy path as other editor messages.
evaluate('(clear-messages)')
evaluate('(lsp-hover-message "txt")')
poll('(messages)', '("hovered")')

# Published diagnostics are also actionable through the stock picker.  The
# label carries severity and coordinates; choosing it jumps to the diagnostic.
evaluate('(lsp-diagnostic-picker "txt")')
poll('(picker-items)', '("error 1:3  boom")')
evaluate('(handle-key "\\r")')
poll('(list (picker-open?) (selections))', '(#f ((2 2)))')

# References: list of (path line character); check count and first coordinates.
evaluate('(begin (set-register "refs" (list)) '
         '  (lsp-references "txt" '
         '    (lambda (locs) (set-register "refs" '
         '      (list (number->string (length locs)) '
         '            (number->string (cadr (car locs))) '
         '            (number->string (caddr (car locs))))))))')
poll('(register "refs")', '("2" "1" "0")')

# The user-facing references command captures this client, then opens its stock
# picker when the asynchronous response arrives.  Choosing the first entry
# reuses lsp-goto and lands at line 1, column 0 (byte 8 after the local insert).
evaluate('(lsp-reference-picker "txt")')
poll('(picker-items)', f'("{source_file}:2:1" "{source_file}:1:3")')
evaluate('(handle-key "\\r")')
poll('(list (picker-open?) (selections))', '(#f ((8 8)))')

# Workspace symbols use the same async, client-owned picker path.  The raw API
# preserves Phase 1's (name path line character) representation; the high-level
# command labels both results and choosing one jumps through lsp-goto.
evaluate('(begin (set-register "symbols" (list)) '
         '  (lsp-workspace-symbols "txt" "hello" '
         '    (lambda (symbols) (set-register "symbols" '
         '      (list (car (car symbols)) (number->string (length symbols)))))))')
poll('(register "symbols")', '("hello_symbol" "2")')
evaluate('(lsp-symbol-picker "txt" "hello")')
poll('(picker-items)',
     f'("hello_symbol  {source_file}:1:3" "line_symbol  {source_file}:2:1")')
evaluate('(handle-key "\\r")')
poll('(list (picker-open?) (selections))', '(#f ((2 2)))')

# Document symbols flatten nested DocumentSymbol trees into hierarchical names
# and reuse the ordinary captured-client jump picker.
evaluate('(begin (set-register "document-symbols" (list)) '
         '  (lsp-document-symbols "txt" '
         '    (lambda (symbols) (set-register "document-symbols" '
         '      (list (car (car symbols)) (car (cadr symbols)) '
         '            (number->string (caddr (cadr symbols))))))))')
poll('(register "document-symbols")',
     '("Document" "Document / member" "0")')
evaluate('(lsp-document-symbol-picker "txt")')
poll('(picker-items)',
     f'("Document  {source_file}:1:1" "Document / member  {source_file}:1:3")')
evaluate('(handle-key "j")')
evaluate('(handle-key "\\r")')
poll('(list (picker-open?) (selections))', '(#f ((2 2)))')

# A second root gets its own server instance. Workspace-symbol search fans out
# to both and invokes its continuation once with the merged result, while the
# current source file continues routing buffer-local requests to the longest
# matching (original) root.
second_root = f"{root}/nested-root"
evaluate(f'(lsp-start "txt" "python3 {server_cmd} nested" "{second_root}")')
poll('(lsp-ready? "txt")', '#t')
assert evaluate('(length (lsp-ids-of "txt"))') == '2'
evaluate('(begin (set-register "fanout" (list)) '
         '  (lsp-workspace-symbols "txt" "hello" '
         '    (lambda (symbols) (set-register "fanout" '
         '      (list (number->string (length symbols)) '
         '            (if (member "hello_symbol" (map car symbols)) "primary" "missing") '
         '            (if (member "nested_hello_symbol" (map car symbols)) "nested" "missing"))))))')
poll('(register "fanout")', '("4" "primary" "nested")')
assert evaluate('(lsp-encoding "txt")') == '"utf-8"'

# Definition steers THIS live client to the target: the async callback names
# the captured identity, opens the file, and seeds the cursor at (0,2) = byte 2.
evaluate('(begin (set-selections (list (list 0 0))) '
         '  (lsp-definition "txt" (lambda (loc) (lsp-goto "dev" "txt" loc))))')
poll('(list (core-buffer-name) (selections))', f'("{source_file}" ((2 2)))')

# Incremental sync replays both the earlier insert and a new multi-edit
# transaction from the didOpen snapshot. The fake server independently applies
# the ranged changes and reports both the transport kind and reconstructed text.
evaluate('(core-apply-transaction "human" (core-buffer-version) '
         '  (list (list 0 0 "A") (list 2 4 "YY")))')
current_text = evaluate('(core-buffer-text)')
assert current_text == '"AXXYYllo\n"', current_text
assert evaluate('(lsp-sync "txt")') == '#t'
poll('(cadddr (car (lsp-diagnostics "txt")))', '"incremental:AXXYYllo\n"')
poll('(lsp-current-inlay-hints)', '((1 ": text@2#3" 2))')

# LSP CompletionList results feed the generic menu. The request captured
# client/buffer/version and the "AX" prefix range; generic ranking puts the
# prefix match first, and choosing its textEdit.newText replaces only that word.
assert evaluate('(lsp-completion "txt")') == '#t'
poll('(completion-items)', '("AXIOM" "maxAX")')
assert evaluate('(completion-query)') == '"AX"'
assert evaluate('(completion-choose)') == '"AXIOM"'
assert evaluate('(core-buffer-text)') == '"AXIOMXYYllo\n"'

# A completion response arriving after another edit can open for inspection,
# but its captured version prevents it from mutating the newer buffer.
evaluate('(begin (set-selections (list (list (core-byte-length (core-buffer-text)) '
         '                                      (core-byte-length (core-buffer-text))))) '
         '       (lsp-completion "txt"))')
evaluate('(insert-text "!" "human")')
poll('(completion-open?)', '#t')
assert evaluate('(completion-choose)') == '#f'
assert evaluate('(core-buffer-text)') == '"AXIOMXYYllo\n!"'

# Servers may complete hint requests out of order. The fake peer holds the
# version-4 response, then sends version 5 before it. Only the newest per-URI
# request generation may publish into the render state.
assert evaluate('(lsp-sync "txt")') == '#t'
evaluate('(insert-text "?" "human")')
assert evaluate('(lsp-sync "txt")') == '#t'
poll('(lsp-current-inlay-hints)', '((1 ": text@5#5" 2))')
time.sleep(0.05)
assert evaluate('(lsp-current-inlay-hints)') == '((1 ": text@5#5" 2))'

# A confined readonly client may read diagnostics but not control the server.
assert evaluate('(eval-string "(length (lsp-diagnostics \\"txt\\"))" '
                '  (capability-environment "readonly"))') == '1'
assert evaluate('(catch #t (lambda () '
         '  (eval-string "(lsp-stop \\"txt\\")" (capability-environment "readonly")) "allowed") '
         '(lambda error "denied"))') == '"denied"'

# A document-symbol picker retains the version/text its coordinates describe.
# If the file shifts before selection, the jump maps through exact history.
evaluate(f'(begin (open-file "{rename_a}") (lsp-open "txt") '
         f'       (set-selections (list (list 0 0))) '
         f'       (lsp-document-symbol-picker "txt"))')
poll('(picker-items)',
     f'("Document  {rename_a}:1:1" "Document / member  {rename_a}:1:3")')
evaluate('(replace-selection 0 0 "X" "human")')
evaluate('(handle-key "j")')
evaluate('(handle-key "\\r")')
poll('(list (picker-open?) (selections))', '(#f ((3 3)))')
assert evaluate('(undo)') == '2'
assert evaluate('(lsp-sync "txt")') == '#t'

# Reference pickers use the same versioned action. Choose the second reference
# (line 0, byte 2) after another leading insertion; it must land at byte 3.
evaluate('(begin (set-selections (list (list 0 0))) '
         '       (lsp-reference-picker "txt"))')
poll('(picker-items)', f'("{rename_a}:2:1" "{rename_a}:1:3")')
evaluate('(replace-selection 0 0 "Y" "human")')
evaluate('(handle-key "j")')
evaluate('(handle-key "\\r")')
poll('(list (picker-open?) (selections))', '(#f ((3 3)))')
assert evaluate('(undo)') == '4'
assert evaluate('(lsp-sync "txt")') == '#t'

# High-level definition jumps capture the request coordinate space too. The
# fake server delays its reply while a leading edit shifts byte 2 to byte 3.
evaluate('(begin (set-selections (list (list 0 0))) '
         '       (lsp-definition-jump "txt"))')
evaluate('(replace-selection 0 0 "Z" "human")')
poll('(selections)', '((3 3))')
assert evaluate('(undo)') == '6'
assert evaluate('(lsp-sync "txt")') == '#t'

# Rename returns a versioned two-file WorkspaceEdit. Scheme opens and converts
# both targets, then the native changeset publishes them under one history id.
evaluate(f'(begin (open-file "{rename_a}") (lsp-open "txt") '
         f'       (open-file "{rename_b}") (lsp-open "txt") '
         f'       (open-file "{rename_a}") (set-selections (list (list 0 0))) '
         f'       (lsp-rename "txt" "renamed"))')
poll('(core-buffer-text)', '"renamed alpha\n"')
assert evaluate(f'(begin (switch-buffer "{rename_b}") (core-buffer-text))') == '"renamed beta\n"'
kind_b = evaluate('(caddr (car (reverse (core-changes-since 0))))')
assert kind_b.startswith('"changeset-'), kind_b
assert evaluate(f'(begin (switch-buffer "{rename_a}") '
                '       (caddr (car (reverse (core-changes-since 0)))))') == kind_b

# After both renamed files sync, race a delayed second rename with a local edit
# in only B. B's stale exact version rejects the whole changeset: A remains
# byte-identical and the contained async error leaves the session responsive.
evaluate('(lsp-sync "txt")')
evaluate(f'(begin (switch-buffer "{rename_b}") (lsp-sync "txt") '
         f'       (switch-buffer "{rename_a}") (lsp-rename "txt" "stale"))')
evaluate(f'(begin (switch-buffer "{rename_b}") '
         '       (set-selections (list (list 0 0))) (insert-text "!" "human"))')
poll('(if (member "lsp frame handler error" (messages)) "contained" "waiting")',
     '"contained"')
assert evaluate(f'(begin (switch-buffer "{rename_a}") (core-buffer-text))') == '"renamed alpha\n"'
assert evaluate(f'(begin (switch-buffer "{rename_b}") (core-buffer-text))') == '"!renamed beta\n"'

# Code actions use the same client-owned picker. The first carries an embedded
# WorkspaceEdit and lands as author code-action through a changeset.
evaluate(f'(begin (switch-buffer "{rename_a}") (lsp-code-action-picker "txt"))')
poll('(picker-items)', '("Fix name" "Server command")')
evaluate('(handle-key "\\r")')
poll('(core-buffer-text)', '"fixed alpha\n"')
assert evaluate('(cadr (car (reverse (core-transactions))))') == '"code-action"'

# The command-only action triggers workspace/executeCommand; the fake server
# pushes workspace/applyEdit, which is acknowledged and applied as lsp-server.
evaluate(f'(begin (switch-buffer "{rename_b}") (lsp-sync "txt") '
         f'       (switch-buffer "{rename_a}") (lsp-code-action-picker "txt"))')
poll('(picker-items)', '("Fix name" "Server command")')
evaluate('(picker-move 1)')
evaluate('(handle-key "\\r")')
poll(f'(begin (switch-buffer "{rename_b}") (core-buffer-text))',
     '"server-!renamed beta\n"')
assert evaluate('(cadr (car (reverse (core-transactions))))') == '"lsp-server"'

# Formatting converts TextEdits against the captured source and lands through
# one exact-version changeset. A delayed second response races with local input
# and rejects atomically instead of overwriting it.
evaluate(f'(begin (switch-buffer "{rename_a}") (lsp-sync "txt") '
         f'       (lsp-format "txt"))')
poll('(core-buffer-text)', '"pretty alpha\n"')
assert evaluate('(cadr (car (reverse (core-transactions))))') == '"lsp-format"'
evaluate('(begin (lsp-sync "txt") (clear-messages) '
         '       (set-selections (list (list 0 0))) (lsp-format "txt"))')
evaluate('(insert-text "!" "human")')
poll('(if (member "lsp frame handler error" (messages)) "contained" "waiting")',
     '"contained"')
assert evaluate('(core-buffer-text)') == '"!pretty alpha\n"'

# Range formatting derives protocol bounds from an oriented primary selection
# but applies the returned edit to normalized byte bounds in one transaction.
assert evaluate('(lsp-format-options "txt")') == '(("tabSize" . 4) ("insertSpaces" . #t))'
evaluate('(begin (lsp-set-format-options "txt" 2 #f) '
         '       (set-selections (list (list 7 1))) '
         '       (lsp-range-format "txt"))')
poll('(core-buffer-text)', '"!RANGE2 alpha\n"')
assert evaluate('(cadr (car (reverse (core-transactions))))') == '"lsp-range-format"'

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
