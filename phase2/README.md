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

1. **Bootstrap:** a native host loads the Scheme image; versioned buffer
   primitives support the first Scheme-defined editing command.
2. **Editing kernel:** persistent rope, selections, atomic transactions,
   undo/redo, authorship, and conflict/rebase semantics.
3. **Server:** one event loop, session socket, multiple clients, and the
   generated API projection.
4. **Viewer:** terminal input and incremental grid rendering.
5. **Migration:** move Phase 1's stock Scheme extensions across, extending
   the native boundary only when a measured constraint demands it.

## Bootstrap

The initial executable is deliberately a batch harness, not a pretend editor.
It proves the ownership split with three native primitives:
`core-buffer-text`, `core-buffer-version`, and `core-replace`. The Scheme image
implements `replace-selection` on top.

```sh
make phase2-test
phase2/bin/kmacs-core phase2/kmacs.scm "hello" \
  '(begin (replace-selection 1 4 "i") (core-buffer-text))'
```

