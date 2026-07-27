#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
journal_path=$test_tmp/recovery.wal
other_journal=$test_tmp/other.wal
ledger_path=$test_tmp/session.ledger
ledger_backup=$test_tmp/session.ledger.backup
prepare_a=$test_tmp/prepare-a.wal
prepare_b=$test_tmp/prepare-b.wal
prepare_ledger=$test_tmp/prepare.ledger
commit_a=$test_tmp/commit-a.wal
commit_b=$test_tmp/commit-b.wal
commit_ledger=$test_tmp/commit.ledger
corrupt_path=$test_tmp/corrupt.wal
invalid_path=$test_tmp/invalid.wal
invalid_undo_path=$test_tmp/invalid-undo.wal
server_log=$test_tmp/server.log
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill -9 "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -f "$socket_path" "$journal_path" "$corrupt_path" "$invalid_path" "$invalid_undo_path" \
          "$other_journal" "$ledger_path" "$ledger_backup" "$server_log" "$test_tmp/live.out"
    rm -f "$prepare_a" "$prepare_b" "$prepare_ledger" \
          "$commit_a" "$commit_b" "$commit_ledger"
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

# Journaled groups fail before writing until the trusted session ledger exists.
ledger_required=$(./kmacs-client.py --client writer "$socket_path" \
    "(begin
       (core-buffer-create \"other\" \"other\")
       (switch-buffer \"other\")
       (journal-enable \"$other_journal\")
       (let ((result (catch #t
                       (lambda ()
                         (apply-changeset \"no-ledger\"
                           (list (list \"*scratch*\" 4 (list (list 0 1 \"Q\")))
                                 (list \"other\" 0 (list (list 0 1 \"R\")))))
                         \"applied\")
                       (lambda failure \"journal-ledger-inactive\"))))
         (let ((other-text (core-buffer-text)) (other-version (core-buffer-version)))
           (switch-buffer \"*scratch*\")
           (list result (core-buffer-text) (core-buffer-version)
                 other-text other-version))))")
test "$ledger_required" = \
    '("journal-ledger-inactive" "XbcDEF!" 4 "other" 0)'

# Every buffer WAL is prepared and flushed before the single session-ledger
# commit point. The already-built snapshots publish only after that durable
# append, preserving the same all-or-nothing boundary live and after recovery.
changeset_result=$(./kmacs-client.py --client writer "$socket_path" \
    "(begin
       (journal-ledger-enable \"$ledger_path\")
       (let ((result
               (apply-changeset \"group\"
                 (list (list \"*scratch*\" 4 (list (list 0 1 \"Q\")))
                       (list \"other\" 0 (list (list 0 1 \"R\")))))))
         (switch-buffer \"other\")
         (let ((other-text (core-buffer-text)) (other-version (core-buffer-version)))
           (switch-buffer \"*scratch*\")
           (list result (core-buffer-text) (core-buffer-version)
                 other-text other-version))))")
test "$changeset_result" = \
    '((("*scratch*" 5) ("other" 1)) "QbcDEF!" 5 "Rther" 1)'

scratch_wal_size=$(wc -c <"$journal_path")
other_wal_size=$(wc -c <"$other_journal")
ledger_size=$(wc -c <"$ledger_path")
stale_rejected=$(./kmacs-client.py --client writer "$socket_path" \
    "(catch #t
       (lambda ()
         (apply-changeset \"stale\"
           (list (list \"*scratch*\" 99 (list (list 0 1 \"Z\")))
                 (list \"other\" 1 (list (list 0 1 \"X\")))))
         \"applied\")
       (lambda failure \"stale\"))")
test "$stale_rejected" = '"stale"'
test "$(wc -c <"$journal_path")" -eq "$scratch_wal_size"
test "$(wc -c <"$other_journal")" -eq "$other_wal_size"
test "$(wc -c <"$ledger_path")" -eq "$ledger_size"

mixed_rejected=$(./kmacs-client.py --client writer "$socket_path" \
    "(begin
       (core-buffer-create \"plain\" \"plain\")
       (let ((result (catch #t
                       (lambda ()
                         (apply-changeset \"mixed\"
                           (list (list \"*scratch*\" 5 (list (list 0 1 \"Z\")))
                                 (list \"plain\" 0 (list (list 0 1 \"X\")))))
                         \"applied\")
                       (lambda failure \"journal-group-mixed\"))))
         (switch-buffer \"*scratch*\")
         (list result (core-buffer-text) (core-buffer-version))))")
test "$mixed_rejected" = '("journal-group-mixed" "QbcDEF!" 5)'

kill -9 "$server_pid"
wait "$server_pid" 2>/dev/null || true
server_pid=
rm -f "$socket_path"

recovered=$(bin/kmacs-core kmacs.scm '' \
    "(begin
       (journal-recover \"$journal_path\" \"recovered\")
       (journal-recover \"$other_journal\" \"other-recovered\")
       (let ((other (list (core-buffer-text) (core-buffer-version)
                          (core-transactions))))
         (switch-buffer \"recovered\")
         (let ((changes (core-changes-since 0)))
         (list (core-buffer-text) (core-buffer-version) (core-buffer-modified?)
               (map (lambda (entry) (list (car entry) (cadr entry) (caddr entry)))
                    changes)
               (map (lambda (entry) (cadddr entry)) changes)
               other))))")

expected='("QbcDEF!" 5 #t ((1 "agent" "edit") (2 "human" "edit") (3 "human" "undo") (4 "human" "redo") (5 "group" "changeset-1")) (((0 1 "X")) ((3 6 "DEF!")) ((0 7 "Xbcdef")) ((0 6 "XbcDEF!")) ((0 1 "Q"))) ("Rther" 1 ((1 "group" "changeset-1"))))'
test "$recovered" = "$expected"

# Replay rebuilds the live snapshot stacks, rather than only reproducing the
# final bytes. The committed changeset and the earlier edit remain undoable,
# and redo resumes from the recovered branch.
persistent_undo=$(bin/kmacs-core kmacs.scm '' \
    "(begin
       (journal-recover \"$journal_path\" \"persistent-undo\")
       (undo \"recovery\")
       (let ((first (list (core-buffer-text) (core-buffer-version))))
         (undo \"recovery\")
         (let ((second (list (core-buffer-text) (core-buffer-version))))
           (redo \"recovery\")
           (list first second (core-buffer-text) (core-buffer-version)))))")
test "$persistent_undo" = '(("XbcDEF!" 6) ("Xbcdef" 7) "XbcDEF!" 8)'

cp "$journal_path" "$corrupt_path"
corrupt_size=$(wc -c <"$corrupt_path")
truncate -s "$((corrupt_size - 1))" "$corrupt_path"
torn_result=$(bin/kmacs-core kmacs.scm '' \
    "(begin (journal-recover \"$corrupt_path\" \"torn-tail\")
            (list (core-buffer-text) (core-buffer-version)))")
test "$torn_result" = '("XbcDEF!" 4)'

# With a valid ledger header but no commit record, every prepared part remains
# inert. This models a crash after all prepares and before the linearization
# point; neither recovered buffer sees half of the refactor.
cp "$ledger_path" "$ledger_backup"
python3 - "$ledger_path" <<'PY'
import struct
import sys

path = sys.argv[1]
data = open(path, "rb").read()
identity_length = struct.unpack_from("<Q", data, 8)[0]
open(path, "wb").write(data[:16 + identity_length])
PY
uncommitted=$(bin/kmacs-core kmacs.scm '' \
    "(begin
       (journal-recover \"$journal_path\" \"before-commit\")
       (let ((first (list (core-buffer-text) (core-buffer-version))))
         (journal-recover \"$other_journal\" \"other-before-commit\")
         (list first (core-buffer-text) (core-buffer-version))))")
test "$uncommitted" = '(("XbcDEF!" 4) "other" 0)'

# A torn ledger tail has the same meaning: only complete durable commits count.
cp "$ledger_backup" "$ledger_path"

# Deterministic crash hooks exercise the two boundaries that normal process
# timing cannot target reliably. After one prepare, neither part replays.
KMACS_TEST_CRASH_AFTER_PREPARE=1 \
    bin/kmacs-core --server kmacs.scm left "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
./kmacs-client.py --client crash-before-commit "$socket_path" \
    "(begin
       (journal-enable \"$prepare_a\")
       (journal-ledger-enable \"$prepare_ledger\")
       (core-buffer-create \"right\" \"right\")
       (switch-buffer \"right\")
       (journal-enable \"$prepare_b\")
       (apply-changeset \"crash\"
         (list (list \"*scratch*\" 0 (list (list 0 1 \"L\")))
               (list \"right\" 0 (list (list 0 1 \"R\"))))))" \
    >/dev/null 2>&1 || true
wait "$server_pid" 2>/dev/null || true
server_pid=
rm -f "$socket_path"
prepare_recovery=$(bin/kmacs-core kmacs.scm '' \
    "(begin
       (journal-recover \"$prepare_a\" \"prepare-left\")
       (let ((left (list (core-buffer-text) (core-buffer-version))))
         (journal-recover \"$prepare_b\" \"prepare-right\")
         (list left (core-buffer-text) (core-buffer-version))))")
test "$prepare_recovery" = '(("left" 0) "right" 0)'

# Once the sole ledger commit is durable, both parts recover even when the
# process dies before either live snapshot is published.
KMACS_TEST_CRASH_AFTER_LEDGER_COMMIT=1 \
    bin/kmacs-core --server kmacs.scm left "$socket_path" >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
./kmacs-client.py --client crash-after-commit "$socket_path" \
    "(begin
       (journal-enable \"$commit_a\")
       (journal-ledger-enable \"$commit_ledger\")
       (core-buffer-create \"right\" \"right\")
       (switch-buffer \"right\")
       (journal-enable \"$commit_b\")
       (apply-changeset \"crash\"
         (list (list \"*scratch*\" 0 (list (list 0 1 \"L\")))
               (list \"right\" 0 (list (list 0 1 \"R\"))))))" \
    >/dev/null 2>&1 || true
wait "$server_pid" 2>/dev/null || true
server_pid=
rm -f "$socket_path"
commit_recovery=$(bin/kmacs-core kmacs.scm '' \
    "(begin
       (journal-recover \"$commit_a\" \"commit-left\")
       (let ((left (list (core-buffer-text) (core-buffer-version))))
         (journal-recover \"$commit_b\" \"commit-right\")
         (list left (core-buffer-text) (core-buffer-version))))")
test "$commit_recovery" = '(("Left" 1) "Right" 1)'
ledger_size=$(wc -c <"$ledger_path")
truncate -s "$((ledger_size - 1))" "$ledger_path"
torn_ledger=$(bin/kmacs-core kmacs.scm '' \
    "(begin (journal-recover \"$journal_path\" \"torn-ledger\")
            (list (core-buffer-text) (core-buffer-version)))")
test "$torn_ledger" = '("XbcDEF!" 4)'

# A missing ledger cannot prove whether the prepare committed, so recovery
# fails closed instead of guessing.
cp "$ledger_backup" "$ledger_path"
rm "$ledger_path"
missing_ledger=$(bin/kmacs-core kmacs.scm '' \
    "(catch #t
       (lambda () (journal-recover \"$journal_path\" \"missing-ledger\") \"accepted\")
       (lambda failure \"rejected\"))")
test "$missing_ledger" = '"rejected"'
cp "$ledger_backup" "$ledger_path"

python3 - "$ledger_path" <<'PY'
import sys

path = sys.argv[1]
data = bytearray(open(path, "rb").read())
data[16] ^= 1
open(path, "wb").write(data)
PY
mismatched_ledger=$(bin/kmacs-core kmacs.scm '' \
    "(catch #t
       (lambda () (journal-recover \"$journal_path\" \"mismatched-ledger\") \"accepted\")
       (lambda failure \"rejected\"))")
test "$mismatched_ledger" = '"rejected"'
cp "$ledger_backup" "$ledger_path"

printf 'not-a-journal' >"$invalid_path"
invalid_result=$(bin/kmacs-core kmacs.scm '' \
    "(let ((result
             (catch #t
               (lambda () (journal-recover \"$invalid_path\" \"broken\") \"accepted\")
               (lambda failure \"rejected\"))))
       (list result (core-buffer-names)))")
test "$invalid_result" = '("rejected" ("*scratch*"))'

# A syntactically valid undo transaction without an earlier snapshot cannot
# have arisen from the core. Reject it instead of manufacturing an undo stack.
python3 - "$invalid_undo_path" <<'PY'
import struct
import sys

path = sys.argv[1]
baseline = b"abc"
author = b"forged"
kind = b"undo"
replacement = b"xyz"
record = (
    b"KMACSJ1\n" + b"S" + struct.pack("<Q", len(baseline)) + baseline +
    b"T" + struct.pack("<Q", 1) +
    struct.pack("<Q", len(author)) + author +
    struct.pack("<Q", len(kind)) + kind +
    struct.pack("<Q", 1) + struct.pack("<Q", len(replacement)) +
    struct.pack("<QQQ", 0, len(baseline), len(replacement)) + replacement
)
open(path, "wb").write(record)
PY
invalid_undo=$(bin/kmacs-core kmacs.scm '' \
    "(catch #t
       (lambda () (journal-recover \"$invalid_undo_path\" \"forged-undo\") \"accepted\")
       (lambda failure \"rejected\"))")
test "$invalid_undo" = '"rejected"'

trap - EXIT HUP INT TERM
rm -f "$journal_path" "$other_journal" "$ledger_path" "$ledger_backup" "$corrupt_path" "$invalid_path" "$invalid_undo_path" \
      "$prepare_a" "$prepare_b" "$prepare_ledger" \
      "$commit_a" "$commit_b" "$commit_ledger" "$server_log" "$test_tmp/live.out"
rmdir "$test_tmp"
printf 'phase2 crash journal: ok\n'
