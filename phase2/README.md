# Phase 2: the thin core

Phase 2 is the from-scratch editor. It keeps the architecture proved by the
Kakoune fork while removing Kakoune as the host: a small native substrate owns
only the state and mechanisms that must be safe and fast; editor policy lives
in the extension language.

The Phase 1 tree remains the executable specification. Phase 2 does not need
feature parity before it can grow, but every migrated behavior needs a test
that states which Phase 1 invariant it preserves.

## Boundary

Native code owns:

- persistent buffer storage, byte coordinates, versions, and atomic edits;
- the event loop, process and socket I/O, terminal transport, and rendering;
- capability-enforced handles to those resources.

Scheme owns:

- commands, keymaps, modes, hooks, options, registers, and editor policy;
- selections and editing operators built from atomic buffer transactions;
- workspaces, language clients, pickers, and agent-facing workflows.

The boundary is intentionally narrower than Phase 1's FFI. A feature belongs
in native code only when correctness, latency, or resource authority requires
it there.

## Milestones

1. **Bootstrap (done):** a native host loads the Scheme image; versioned
   buffer primitives support the first Scheme-defined editing command.
2. **Editing kernel (in progress):** persistent rope, selections, atomic transactions,
   undo/redo, authorship, and conflict/rebase semantics.
3. **Server:** one event loop, session socket, multiple clients, and the
   generated API projection.
4. **Viewer:** terminal input and incremental grid rendering.
5. **Migration:** move Phase 1's stock Scheme extensions across, extending
   the native boundary only when a measured constraint demands it.

## Scheme editor image

The rewrite has begun above the transaction boundary. `kmacs.scm` is a small,
relocatable bootstrap for modules in `scm/`:

- `runtime.scm` contains pure data helpers;
- `editor.scm` owns the live command registry, late-bound dispatch, hooks,
  validated options, multi-value registers, modes, and keymaps;
- `editing.scm` owns selections, multicursor transforms, yank/delete/paste,
  insertion, and the Scheme-facing undo/redo policy;
- `movement.scm` owns character, line, and word movement over decoded Unicode
  records, including oriented extension selections;
- `stock.scm` defines the initial normal/insert mode commands and mappings.

The behavioral test drives the whole intended route—key input to a Scheme
mode/keymap, through a re-definable Scheme command and editing operator, into
one native transaction. Redefining a mapped command changes the next keypress
without remapping it. Hook failures are contained so later hooks still run.
Movement and operators are independent: `w` selects the next word and `d`
deletes whatever is selected, so `w d` composes without an operator-specific
native command. Character motion preserves UTF-8 byte boundaries and selection
orientation; decoding is a narrow native storage service, while Scheme decides
line, word, movement, and extension policy.

This is not yet an interactive terminal editor. The batch host is retained as
a deterministic image harness while command semantics grow. Character, line,
and next-word motion plus operator composition are now present. Next comes a
session event loop and client protocol so this same image can serve more than a
batch expression; the persistent rope can replace snapshot copying behind the
already-tested transaction API when workload demands it.

## Bootstrap

The initial executable is deliberately a batch harness, not a pretend editor.
It now has immutable buffer snapshots, exact-version atomic transactions,
authorship, undo/redo, and a queryable transaction log in the native layer.
The Scheme image owns selection normalization and multicursor replacement.
Undo and redo restore old snapshots but allocate new public versions, preserving
the rule that a stale reader can never become current again by coincidence.

Snapshots currently copy their text on commit. Replacing that representation
with a structurally shared rope is the next editing-kernel step; the public
transaction and selection semantics do not depend on the representation.

```sh
make phase2-test
phase2/bin/kmacs-core phase2/kmacs.scm "hello" \
  '(begin (replace-selection 1 4 "i") (core-buffer-text))'
```
