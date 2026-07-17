# Phase 0: the external interpreter daemon

This is the experiment described in `../DESIGN.md` §2 (roadmap) and §3
(decision procedure): attach an interpreter to a **stock, unmodified
Kakoune** over its client-server seam, implemented twice — once in s7 Scheme,
once in Janet — so the language bake-off is decided by working code instead
of taste.

The daemon is a preview of the Kmacs thesis in miniature: it self-registers
with a running kak session (agent-as-client), receives editor events, and
holds a **live interpreter** whose state persists across events — you can
`kmacs-eval` a function definition from inside the editor and call it in the
next keystroke.

## Layout

```
kak/register.kak     kak-side integration, sent by the daemon at attach time
                     (@FIFO@ substituted); shared by both daemons
s7/host.c            C shim: fifo setup + kak-send/log-line primitives for s7
s7/daemon.scm        the s7 daemon
janet/host.c         C shim: runs daemon.janet, then drives janet_loop()
janet/daemon.janet   the Janet daemon (fifo reads via ev, the async story)
vendor/              vendored single-file interpreters (see VENDOR.md files)
test/run.sh          end-to-end suite against a headless kak server
```

## Build and run

```sh
make            # builds bin/kmacs-s7d and bin/kmacs-janetd (compiles vendors)
make test       # runs the e2e suite (needs kak on PATH)

# manual use against a real session:
kak -s mysession                                    # terminal 1
bin/kmacs-s7d s7/daemon.scm mysession kak/register.kak     # terminal 2
# then inside kak:
#   :kmacs-eval (define (double x) (* 2 x))
#   :kmacs-eval (double 21)          <- info box shows 42; state is live
#   :kmacs-detach
# writing any buffer updates %opt{kmacs_last_wc} (word count) via the daemon
```

The Janet daemon is identical in behavior: `bin/kmacs-janetd
janet/daemon.janet mysession kak/register.kak`, with Janet syntax in
`kmacs-eval`.

## Wire protocol (deliberately primitive)

Events flow kak → daemon as single lines into a fifo
(`/tmp/kmacs-<session>.fifo`), `type|field|rest` split at the first two pipes:

| event | field | rest | daemon action |
|---|---|---|---|
| `eval` | client | expr | eval; `info` box back to that client |
| `evalf` | outfile | expr | eval; `echo -to-file` the result (testing) |
| `write` | path | — | word-count the file; set `kmacs_last_wc` |
| `quit` | — | — | detach and exit |

Replies flow daemon → kak by piping commands into `kak -p <session>`.

## What this already demonstrates

- **Self-registration**: zero kak config; the daemon installs its own
  commands, options, and hooks over `kak -p` (DESIGN §4.1 in embryo).
- **Live interpreter state** across editor events — the §1 checklist's
  items 2–4 in miniature.
- **The walls, on schedule** (they are the fork's API spec, per the roadmap):
  no synchronous query path (`evalf` has to round-trip through a file);
  single-line events mean no multiline exprs; results are smuggled through
  kakoune string quoting; hook `%sh{}` writers block if the daemon dies.

## Bake-off notes (running)

First round, implementing identical daemons (an agent wrote both; e2e suite
caught the errors):

- **Hosts**: both trivial (~70 lines C each). s7's host must donate
  primitives (`kak-send`); Janet's host donates nothing — batteries are in
  the language (`os/spawn`, `ev/read`, `slurp`).
- **s7**: hand-rolled `file->string`, `string-replace-all`, event splitting,
  word counting (~35 lines of string library Janet got for free). Blocking
  fifo open/reopen loop worked first try and reads naturally. One semantic
  bug: `eval-string` evaluates in the caller's transient scope, so `define`s
  vanished between events — fixed with `(eval-string expr (rootlet))`;
  runtime-only discovery, caught by the e2e test (relevant to the DESIGN §3
  correctness-feedback criterion).
- **Janet**: `os/open :rw` on the fifo + `ev/read` on the event loop worked
  first try; O_RDWR dodges fifo EOF churn. Manual line buffering (ev has no
  line reader). PEG word count. Zero language-level bugs this round.
- Both compiled first try; all integration bugs were kakoune-side
  (`kak -c` vs `-s` for attaching clients), not language-side.

Score so far: Janet ahead on batteries and async ergonomics, as predicted;
s7's blocking model was not painful *yet* because this daemon is
single-tasked — the gap should widen when concurrent handlers (LSP-ish
queries, streaming) enter. Liveness is equivalent. Too early to call.
