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
#   KILL / segfault   a SUPERVISOR per job, watching a LIFELINE pipe
#
# The last one is the interesting one, and it replaced a mechanism that only
# half worked. PR_SET_PDEATHSIG is not inherited across fork, so it reached the
# `/bin/sh` we forked and nothing that shell went on to fork: six jobs left
# twelve orphans behind a SIGKILLed editor.
#
# Now each job runs under a supervisor -- a forked copy of the editor that
# leads the job's process group and waits on two things: the shell exiting, and
# the read end of a pipe whose only writer is the editor. That pipe reports
# end-of-file when and only when the editor's last descriptor is gone, which
# the kernel guarantees however the editor died. On end-of-file the supervisor
# kills its whole group -- the shell AND everything the shell started.
#
# Both directions are asserted below: nothing may survive, and the supervisor
# must not cost anything either -- an exit status has to arrive unchanged
# through the process now standing in between.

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

# THE case PDEATHSIG could not reach: a child that ignores stdin, was forked BY
# the shell, and has no reason of its own to stop. This is where six jobs used
# to leave twelve orphans.
expect_reaped "a SIGKILLed editor takes its GRANDCHILDREN with it" \
    KILL "sleep 120"
expect_reaped "and a pipeline of them" KILL "sleep 120 | cat"
expect_reaped "and one the shell backgrounded and stopped waiting for" \
    KILL "sleep 120 & sleep 120"

# A segfault is the other death nothing of ours can run through, and it is not
# the same code path as a signal from outside.
expect_reaped "a segfaulting editor takes them too" SEGV "sleep 120 & sleep 120"

# The supervisor must be invisible in every way except that one. An exit status
# has to arrive unchanged through the process now standing between the editor
# and the shell -- both a plain exit code and a death by signal, which the
# editor reports as 128 plus the signal.
status_tmp=$(mktemp -d)
status_socket=$status_tmp/session.sock
bin/kmacs-core --server kmacs.scm '' "$status_socket" >"$status_tmp/log" 2>&1 &
status_pid=$!
attempt=0
while [ ! -S "$status_socket" ] && [ "$attempt" -lt 300 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
statuses=$(./kmacs-client.py --client runner "$status_socket" \
    '(list (car (core-capture "exit 7"))
           (car (core-capture "kill -TERM $$"))
           (car (core-capture "exit 0")))')
if [ "$statuses" != "(7 143 0)" ]; then
    printf 'FAIL: an exit status did not survive the supervisor\n  got: %s\n' \
        "$statuses" >&2
    kill -9 "$status_pid" 2>/dev/null || true
    exit 1
fi

# And a job that ignores SIGTERM must not hang the editor's own exit: the
# supervisor waits on the shell, so a shell that will not die is a shell the
# editor would wait on forever if nothing escalated.
./kmacs-client.py --client runner "$status_socket" \
    "(spawn-job \"trap '' TERM; sleep 120\")" >/dev/null 2>&1
sleep 0.4
stubborn=$(descendants "$status_pid")
kill -TERM "$status_pid" 2>/dev/null || true
waited=0
while alive "$status_pid" && [ "$waited" -lt 100 ]; do
    sleep 0.05
    waited=$((waited + 1))
done
if alive "$status_pid"; then
    printf 'FAIL: a job that ignores SIGTERM hung the editor on the way out\n' >&2
    kill -9 "$status_pid" 2>/dev/null || true
    for process in $stubborn; do kill -9 "$process" 2>/dev/null || true; done
    exit 1
fi
left=$(survivors "$stubborn")
for process in $stubborn; do kill -9 "$process" 2>/dev/null || true; done
rm -rf "$status_tmp"
if [ -n "$left" ]; then
    printf 'FAIL: a job that ignores SIGTERM survived the editor\n  leaked:%s\n' \
        "$left" >&2
    exit 1
fi

printf 'phase2 subprocess lifecycle: ok\n'
