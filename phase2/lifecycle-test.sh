#!/bin/sh
set -eu

# What happens to a session's subprocesses when the editor goes away.
#
# This matters more than it looks. A long-lived child is no longer hypothetical:
# a language server, an ACP agent, a `tmux -CC` client. An agent that outlives
# the editor is not just a stray process -- it holds a model session open and
# keeps costing money, and nothing will ever tell it to stop.
#
# The mechanisms are layered, because no single one covers everything:
#
#   clean exit        stop_jobs kills each job's PROCESS GROUP
#   TERM / INT / HUP  a handler drops out of the loop, so stop_jobs runs
#   KILL / segfault   PR_SET_PDEATHSIG on Linux; the kernel has to do it,
#                     because nothing of ours can run
#
# The residue is exact and is asserted below rather than hoped about:
# PDEATHSIG reaches the process we forked, which is `/bin/sh`, and NOT what
# that shell went on to fork. So a SIGKILLed editor leaves a job's grandchildren
# behind -- unless they exit on stdin EOF, which every stdio protocol child
# (LSP, ACP) does, and which is the case that actually matters.

cd "$(dirname "$0")"
export KMACS_INIT=""

# A zombie still answers `kill -0`, so liveness has to read the process state.
# Getting this wrong makes a reaped child look like a leak, which is how an
# afternoon disappears.
alive() {
    state=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
    case "$state" in
        "" | Z*) return 1 ;;
        *) return 0 ;;
    esac
}

descendants() {
    found=""
    for child in $(pgrep -P "$1" 2>/dev/null); do
        found="$found $child $(pgrep -P "$child" 2>/dev/null | tr '\n' ' ')"
    done
    echo $found
}

survivors() {
    left=""
    for process in $1; do
        alive "$process" && left="$left $process"
    done
    echo $left
}

# Run `command` as a job, end the session with `signal`, and report which of the
# spawned processes are still running.
probe() {
    signal=$1
    command=$2
    test_tmp=$(mktemp -d)
    socket_path=$test_tmp/session.sock
    bin/kmacs-core --server kmacs.scm '' "$socket_path" >"$test_tmp/log" 2>&1 &
    server_pid=$!
    attempt=0
    while [ ! -S "$socket_path" ] && [ "$attempt" -lt 300 ]; do
        sleep 0.01
        attempt=$((attempt + 1))
    done
    ./kmacs-client.py --client runner "$socket_path" \
        "(core-spawn-process \"$command\")" >/dev/null 2>&1
    sleep 0.4
    spawned=$(descendants "$server_pid")
    kill -"$signal" "$server_pid" 2>/dev/null || true
    sleep 1.2
    left=$(survivors "$spawned")
    for process in $spawned; do kill -9 "$process" 2>/dev/null || true; done
    kill -9 "$server_pid" 2>/dev/null || true
    rm -rf "$test_tmp"
    echo "$left"
}

expect_reaped() {
    label=$1
    left=$(probe "$2" "$3")
    if [ -n "$left" ]; then
        printf 'FAIL: %s\n  leaked:%s\n' "$label" "$left" >&2
        exit 1
    fi
}

# A pipeline is several processes and the shell may not exec into any of them,
# so signalling the pid we forked is not enough -- the whole group has to go.
expect_reaped "SIGTERM reaps a job's whole pipeline" TERM "sleep 120 | cat"
expect_reaped "SIGINT reaps a job's whole pipeline" INT "sleep 120 | cat"
expect_reaped "SIGHUP reaps a job's whole pipeline" HUP "sleep 120 | cat"

# THE case that matters: an agent speaks a protocol over stdin, so when the
# editor dies its end of the pipe closes and the agent reads EOF. That covers
# SIGKILL, which no handler of ours can.
expect_reaped "a stdio protocol child exits on EOF when the editor is killed" \
    KILL "python3 -c 'import sys; sys.stdin.read()'"

# ...and the honest residue, asserted so it cannot rot into a surprise: a child
# that ignores stdin and was forked BY the shell survives a SIGKILLed editor.
# The shell itself does not -- PR_SET_PDEATHSIG reaches it.
leaked=$(probe KILL "sleep 120")
if [ -z "$leaked" ]; then
    printf 'NOTE: grandchildren now survive a SIGKILL; the docs say they do not\n'
    printf '      (this is an improvement -- update lifecycle-test.sh and the README)\n'
    exit 1
fi
for process in $leaked; do
    name=$(ps -o comm= -p "$process" 2>/dev/null || true)
    case "$name" in
        sh | dash | bash)
            printf 'FAIL: the shell we forked survived a SIGKILL; PDEATHSIG is not working\n' >&2
            exit 1
            ;;
    esac
done

printf 'phase2 subprocess lifecycle: ok\n'
