#!/usr/bin/env bash
# End-to-end test for the phase-0 daemons against a headless kakoune server.
# For each daemon: start kak -d, attach the daemon, then assert
#   1. registration: the daemon self-installed kmacs_* options/commands
#   2. eval round trip: kmacs-eval-to-file evaluates in the daemon language
#   3. hook round trip: BufWritePost -> daemon word count -> kmacs_last_wc
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
fails=0

poll_file() { # path timeout_sec -> prints content, rc 1 on timeout
    local path=$1 timeout=$2 i=0
    while [ "$i" -lt $((timeout * 10)) ]; do
        if [ -s "$path" ]; then cat "$path"; return 0; fi
        sleep 0.1; i=$((i + 1))
    done
    return 1
}

assert_eq() { # label expected actual
    if [ "$2" = "$3" ]; then
        echo "  ok: $1 -> $3"
    else
        echo "  FAIL: $1: expected [$2] got [$3]"
        fails=$((fails + 1))
    fi
}

run_suite() { # name daemon_bin daemon_script eval_expr expected
    local name=$1 bin=$2 script=$3 expr=$4 expected=$5
    local S="kmt-$name-$$"
    local tmp; tmp=$(mktemp -d)
    echo "== $name =="

    kak -d -s "$S" & local kakpid=$!
    sleep 0.5
    "$bin" "$script" "$S" "$root/kak/register.kak" >"$tmp/daemon.log" 2>&1 &
    local dpid=$!

    # 1. registration
    local got=""
    for _ in $(seq 1 30); do
        echo "echo -to-file '$tmp/reg' %opt{kmacs_fifo}" | kak -p "$S" 2>/dev/null
        got=$(poll_file "$tmp/reg" 1) && break
        sleep 0.2
    done
    assert_eq "registration (kmacs_fifo)" "/tmp/kmacs-$S.fifo" "${got:-<none>}"

    # 2. eval round trip
    echo "kmacs-eval-to-file '$tmp/eval' %{$expr}" | kak -p "$S" 2>/dev/null
    got=$(poll_file "$tmp/eval" 5) || got="<timeout>"
    assert_eq "eval [$expr]" "$expected" "$got"

    # 3. hook round trip: write a buffer from a dummy-ui client
    kak -c "$S" -ui dummy -e "edit! $tmp/words.txt" >/dev/null 2>&1 & local cpid=$!
    sleep 0.5
    echo "evaluate-commands -client client0 %{ execute-keys 'ihello brave new world<esc>' ; write }" | kak -p "$S" 2>/dev/null
    sleep 1
    echo "echo -to-file '$tmp/wc' %opt{kmacs_last_wc}" | kak -p "$S" 2>/dev/null
    got=$(poll_file "$tmp/wc" 5) || got="<timeout>"
    assert_eq "BufWritePost word count" "4" "$got"

    # 4. concurrency: eval must be answered while a stream is in flight
    echo 'kmacs-run %{for i in 1 2 3; do echo tok-$i; sleep 0.9; done}' | kak -p "$S" 2>/dev/null
    sleep 0.4
    echo "kmacs-eval-to-file '$tmp/eval2' %{$expr}" | kak -p "$S" 2>/dev/null
    got=$(poll_file "$tmp/eval2" 1) || got="<timeout>"
    assert_eq "eval answered mid-stream" "$expected" "$got"
    echo "echo -to-file '$tmp/snap' %opt{kmacs_stream}" | kak -p "$S" 2>/dev/null
    sleep 0.3
    case "$(cat "$tmp/snap" 2>/dev/null)" in
        *tok-3*) echo "  FAIL: stream already complete at eval time (not concurrent)"; fails=$((fails + 1)) ;;
        *)       echo "  ok: stream still in flight at eval time" ;;
    esac
    got=""
    for _ in $(seq 1 40); do
        rm -f "$tmp/stream"
        echo "echo -to-file '$tmp/stream' %opt{kmacs_stream}" | kak -p "$S" 2>/dev/null
        got=$(poll_file "$tmp/stream" 1) || got=""
        case "$got" in *"<done>"*) break ;; esac
        sleep 0.2
    done
    case "$got" in
        *"tok-1"*"tok-2"*"tok-3"*"<done>"*) echo "  ok: stream complete in order -> $got" ;;
        *) echo "  FAIL: bad final stream state: [$got]"; fails=$((fails + 1)) ;;
    esac

    # 5. detach cleanly
    echo "kmacs-detach" | kak -p "$S" 2>/dev/null
    sleep 0.5
    if kill -0 "$dpid" 2>/dev/null; then
        echo "  FAIL: daemon still running after kmacs-detach"
        kill "$dpid" 2>/dev/null
        fails=$((fails + 1))
    else
        echo "  ok: daemon exited on kmacs-detach"
    fi

    echo "kill!" | kak -p "$S" 2>/dev/null
    sleep 0.3
    kill "$kakpid" "$cpid" 2>/dev/null
    wait "$kakpid" "$dpid" "$cpid" 2>/dev/null
    sed 's/^/  [daemon] /' "$tmp/daemon.log"
    rm -rf "$tmp" "/tmp/kmacs-$S.fifo"
}

run_suite s7    "$root/bin/kmacs-s7d"    "$root/s7/daemon.scm"    "(+ 1 2)" "3"
run_suite janet "$root/bin/kmacs-janetd" "$root/janet/daemon.janet" "(+ 1 2)" "3"

echo
if [ "$fails" -eq 0 ]; then
    echo "all tests passed"
else
    echo "$fails test(s) FAILED"
    exit 1
fi
