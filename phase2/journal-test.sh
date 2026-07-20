#!/bin/sh
set -eu

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
journal_path=$test_tmp/recovery.wal
other_journal=$test_tmp/other.wal
corrupt_path=$test_tmp/corrupt.wal
invalid_path=$test_tmp/invalid.wal
server_log=$test_tmp/server.log
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill -9 "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -f "$socket_path" "$journal_path" "$corrupt_path" "$invalid_path" \
          "$other_journal" "$server_log" "$test_tmp/live.out"
    rmdir "$test_tmp" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

bin/kmacs-core --server kmacs.scm abcdef "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

./kmacs-client.py --client writer "$socket_path" \
    "(begin
       (journal-enable \"$journal_path\")
       (core-apply-transaction \"agent\" 0 (list (list 0 1 \"X\")))
       (core-apply-transaction \"human\" 1 (list (list 3 6 \"DEF!\")))
       (undo \"human\")
       (redo \"human\")
       (list (core-buffer-text) (core-buffer-version)))" \
    >"$test_tmp/live.out"
test "$(sed -n '1p' "$test_tmp/live.out")" = '("XbcDEF!" 4)'

# Separate per-buffer WAL commit markers cannot provide group atomicity. Until
# the session commit-ledger design lands, reject before writing or mutating any
# part and keep both buffers byte/version identical.
changeset_rejected=$(./kmacs-client.py --client writer "$socket_path" \
    "(begin
       (core-buffer-create \"other\" \"other\")
       (switch-buffer \"other\")
       (journal-enable \"$other_journal\")
       (let ((result
               (catch #t
                 (lambda ()
                   (apply-changeset \"group\"
                     (list (list \"*scratch*\" 4 (list (list 0 1 \"Q\")))
                           (list \"other\" 0 (list (list 0 1 \"R\")))))
                   \"applied\")
                 (lambda failure \"journal-group-unsupported\"))))
         (let ((other-text (core-buffer-text)) (other-version (core-buffer-version)))
           (switch-buffer \"*scratch*\")
           (list result (core-buffer-text) (core-buffer-version)
                 other-text other-version))))")
test "$changeset_rejected" = \
    '("journal-group-unsupported" "XbcDEF!" 4 "other" 0)'

kill -9 "$server_pid"
wait "$server_pid" 2>/dev/null || true
server_pid=
rm -f "$socket_path"

recovered=$(bin/kmacs-core kmacs.scm '' \
    "(begin
       (journal-recover \"$journal_path\" \"recovered\")
       (let ((changes (core-changes-since 0)))
         (list (core-buffer-text) (core-buffer-version) (core-buffer-modified?)
               (map (lambda (entry) (list (car entry) (cadr entry) (caddr entry)))
                    changes)
               (map (lambda (entry) (cadddr entry)) changes))))")

expected='("XbcDEF!" 4 #t ((1 "agent" "edit") (2 "human" "edit") (3 "human" "undo") (4 "human" "redo")) (((0 1 "X")) ((3 6 "DEF!")) ((0 7 "Xbcdef")) ((0 6 "XbcDEF!"))))'
test "$recovered" = "$expected"

cp "$journal_path" "$corrupt_path"
corrupt_size=$(wc -c <"$corrupt_path")
truncate -s "$((corrupt_size - 1))" "$corrupt_path"
torn_result=$(bin/kmacs-core kmacs.scm '' \
    "(begin (journal-recover \"$corrupt_path\" \"torn-tail\")
            (list (core-buffer-text) (core-buffer-version)))")
test "$torn_result" = '("Xbcdef" 3)'

printf 'not-a-journal' >"$invalid_path"
invalid_result=$(bin/kmacs-core kmacs.scm '' \
    "(let ((result
             (catch #t
               (lambda () (journal-recover \"$invalid_path\" \"broken\") \"accepted\")
               (lambda failure \"rejected\"))))
       (list result (core-buffer-names)))")
test "$invalid_result" = '("rejected" ("*scratch*"))'

trap - EXIT HUP INT TERM
rm -f "$journal_path" "$other_journal" "$corrupt_path" "$invalid_path" \
      "$server_log" "$test_tmp/live.out"
rmdir "$test_tmp"
printf 'phase2 crash journal: ok\n'
