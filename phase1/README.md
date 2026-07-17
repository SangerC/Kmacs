# Phase 1: the in-process embedding

The fork proper. `../kakoune/` is the Kmacs tree (based on Kakoune
2022.10.31, see the fork-base commit); this phase moves the phase-0
interpreter inside it.

## What exists so far

- **s7 compiled into the editor** (`kakoune/src/s7.{c,h}`, built as a C
  object alongside the C++ tree — see the Makefile's `.s7*.o` rule).
- **`scheme.cc` / `scheme.hh`**: a session-lived s7 instance and the first
  two primitives of the Tier-A FFI:
  - the **`s7` command** — `s7 %{(...)}` evaluates scheme in-process;
    definitions persist for the life of the server (evaluated in
    `(rootlet)`); the result echoes to the client status line and the
    `*debug*` buffer.
  - **`(kak-exec "commands")`** — scheme calling back into the command
    engine, synchronously, in the invoking context. This is the
    editor-calls-interpreter / interpreter-calls-editor loop closed
    in-process — the thing phase 0 proved impossible over `%sh{}`.
- **Error containment both ways**: scheme errors return as strings (never
  aborting the server); kak command errors convert to catchable scheme
  errors at the C boundary (C++ exceptions never unwind through s7).

## Verify

```sh
cd kakoune/src && make          # builds kak with s7 embedded
cd ../test && LC_ALL=C.UTF-8 ./run   # upstream suite: 533 tests, 0 failures
../../phase1/run.sh             # embedding e2e: eval, persistence, kak-exec, errors
```

## Next

In rough order: expose real editor state (buffers, selections, options) as
scheme values; hooks dispatching into scheme (editor-calls-extension);
port the phase-0 task library onto the server's event loop; then the
typed-signature FFI layer from DESIGN §3.
