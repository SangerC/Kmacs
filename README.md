# Kmacs

Kakoune's editing model with Emacs's soul, designed for the AI era from day 1.

A fantasy editor project combining:

- **Kakoune's primitives** — selections first, native multicursor,
  client-server architecture, orthogonal composable commands
- **Emacs's extensibility** — a thin core exposed to an embedded interpreter,
  live and late-bound, so Magit-class extensions are possible
- **AI as a peer** — agents attach as ordinary clients; the extension API
  doubles as the model tool schema; edits are transactional with authorship

The base decision, language evaluation, three-phase roadmap, and the
architectural commitments behind all of this are in **[DESIGN.md](DESIGN.md)**
— the constitution. It forks Kakoune (not Emacs, not from-scratch yet); the
extension language is **s7 Scheme**, chosen over Janet by a working-code
bake-off ([phase0/](phase0/)).

## Status: all three roadmap phases are complete

[phase2/](phase2/) is the completed from-scratch thin-core architecture and the
active Kmacs implementation. Its Scheme
editor image owns commands, late-bound keymaps, modes, hooks, options,
registers, Unicode-safe selection movement, and composable editing operators
over a small native versioned transaction substrate. A Unix-socket session now
keeps that Scheme image live across multiple identity-bound clients and exposes
their presence to Scheme; the live roster now derives per-buffer edit counts
and recency from authored transactions rather than self-reporting.
Server-assigned capability profiles confine each
client in an injected Scheme world. Typed Scheme signatures generate runtime
contracts, live documentation, and an authority-filtered agent tool schema from
one declaration. Versioned transactions now reject stale writes or forward-map
non-conflicting stale edits through the complete delta history; immutable rope
snapshots structurally share unchanged text across edits and undo. That history
now exposes exact replacement bytes to incremental LSP, journal, syntax, and
replication consumers. Opt-in write-ahead journals flush those same authored
records before mutation and recover exact text and history after `SIGKILL`,
including edit, undo, and redo transactions. Recovery also rebuilds the
snapshot stacks, so earlier transactions remain undoable and redo branches
remain usable in the new process. Named
buffers carry independent histories while connections retain per-buffer views
and selections. File paths now open as shared named buffers, with native dirty
tracking, atomic saves, and clean-buffer disk reloads exposed only to
editor-capability clients. Reload enters the same history as author `disk` and
refuses to overwrite unsaved local edits. The native event loop detects external
replacement automatically: clean buffers reload; dirty buffers warn by default
or use the Scheme-owned `autoreload=merge` diff3 policy to preserve disjoint
local work and mark conflicts in-buffer. Merge results use the same authored
history and journal path as every other edit. Named
buffers can also fork an immutable rope root in O(1), providing the
copy-on-write branch mechanism for Scheme-owned proposal workflows. Readonly
agents can create or withdraw inert branches; accepting one requires editor
authority and conflict-aware rebasing onto its source. Pending proposal edits
are projected as viewer-neutral ghost overlays and painted by the terminal
client without entering buffer text or history. Multiple current-buffer
proposals can be preflighted and accepted together, preserving each author, or
withdrawn together by a readonly client. A thin MCP
stdio adapter serves and invokes that live schema without handwritten
editor-tool glue. A first terminal viewer sends keys
through the same Scheme command path and paints a signed, viewer-neutral state
model, subscribing to server-pushed content and same-version view events. Modes,
selections, and menu state are client-local, so one viewer's key dispatch does
not leak into another's. Command messages are client-targeted, while genuinely
session-wide async notices remain visible to every client with independent
clear cursors. Same-version view events follow that ownership too, avoiding
spurious peer repaints and waking async menu owners even when another buffer is
active; session-wide roster and async-notice events explicitly fan out to every
live viewer, including membership changes on connection and disconnection.
Subprocess output now runs through that same nonblocking event loop into
Scheme-owned job state, hooks, and line-stream continuations, with process
creation kept trusted-only and callback failures contained. A Scheme
`spawn-buffer-job` policy turns streams into ordinary append-only buffers whose
process-authored transactions wake viewers and feed the same change history.
The local Unix socket is owner-only and rejects peers whose OS user ID differs
from the server before applying the configured client-identity capability map.
The Phase 2 LSP client is live over a bidirectional subprocess: Scheme owns
Content-Length framing, JSON, position encoding, handshake and incremental sync,
diagnostics, definition, references, hover, and references picker presentation;
workspace symbols use the same client-owned picker jump path, and the viewer
paints diagnostics from the neutral render model. Hover results enter the
ordinary message stream, while diagnostics also open as navigable picker
entries. Published diagnostic positions forward-map through unsynchronized
local edits using the same versioned change stream as proposal overlays.
Requested inlay hints use that anchor path too: label parts normalize in
Scheme, the render model carries virtual text, and the terminal paints it
without changing buffer bytes or history. The first request opts a document
into refreshes after each successful LSP sync, and per-document generations
prevent an out-of-order older response from replacing newer hints.
Server-initiated `workspace/inlayHint/refresh` requests refresh every subscribed
URI from its stored synchronized snapshot without switching a client's buffer;
the acknowledgement is sent before follow-up requests to avoid peer deadlock.
Document symbols normalize either flat `SymbolInformation` or nested
`DocumentSymbol` trees into hierarchical names and the same client-owned jump
picker used by workspace symbols. Picker actions retain their source
version/text and forward-map same-document positions through edits made while
the menu is open. References and workspace-symbol pickers share the same
version-aware action.
The high-level `lsp-definition-jump` captures that coordinate space before its
async request too, so intervening edits cannot stale the eventual jump.
The generic completion menu is also Scheme-owned and LSP-independent, with
client-local filtering/navigation and version-stamped stale-result rejection;
the viewer paints its neutral model. LSP completion captures request context,
normalizes `CompletionList` results into that menu, and safely rejects a reply
that raced with a newer edit.
Document formatting converts returned TextEdits against the captured snapshot
and lands them as one exact-version `lsp-format` changeset; a response that
races with local typing rejects without overwriting user work.
Primary-selection range formatting shares that boundary and normalizes oriented
selection endpoints before producing protocol positions.
Formatting options are live Scheme policy per filetype, with validated tab size
and tabs-versus-spaces settings shared by document and range requests.
The stock Git surface now includes porcelain one-line blame as well as status,
stage, unstage, and refresh; every path-bearing action safely quotes apostrophes.
Phase 2 now also has exact-version atomic multi-buffer changesets: every named
part and next rope snapshot preflights before any live buffer changes, all parts
share authorship and a changeset history identity, and viewers of every affected
buffer are notified. Journaled changesets prepare and sync every buffer WAL,
then sync one session-ledger commit before publishing any live snapshot. That
single durable point makes recovery all-or-nothing; mixed journal authority is
rejected because an unjournaled part could not survive a crash.
LSP rename now consumes that boundary: Scheme normalizes either WorkspaceEdit
encoding and lands multi-file results as one `lsp-rename` changeset. A tested
edit-before-response race makes one stale target reject every part.
Code actions share the route: picker-selected edits become `code-action`
changesets, commands use `workspace/executeCommand`, and pushed
`workspace/applyEdit` requests become acknowledged `lsp-server` changesets.
Server-initiated configuration, workspace-folder, dynamic-registration, and
progress requests are answered as Scheme policy; unknown methods receive an
honest JSON-RPC Method-not-found error.
The second large subsystem migration is complete too: Phase 2 links the
vendored tree-sitter runtime with C and Scheme grammars and exposes signed
grammar discovery, current-snapshot parsing, and query capture byte ranges as
the base for structural selection and highlighting. Query-driven
multi-selection, node-at, parent expansion, and named-child selection now run as
Scheme policy over those native byte-range services.
Per-buffer/version trees now replay exact transaction deltas through
`TSInputEdit` and reuse unchanged subtrees; equivalence tests compare the
incremental captures with a fresh full parse. Multi-edit transactions apply
those tree edits in their shared original coordinate space and rebuild the
cached source once per transaction instead of once per delta; one forward pass
also derives all original edit points without repeated prefix scans.
Each incremental replacement retains tree-sitter's version-stamped syntactic
changed ranges, including byte and row/column endpoints, for downstream
incremental consumers.
The query service can execute inside validated byte windows, and the highlight
cache now forward-maps intact spans while re-querying only merged text and
syntax damage. Query accounting proves a one-token edit in a many-capture
buffer returns only the damaged capture. Cache/history discontinuities retain
a full-query fallback.
Scheme-configured tree-sitter highlight queries now produce neutral byte/face
spans in the render model, backed by compiled-query reuse; the terminal viewer
paints them with selection precedence and row-damage compatibility. Stable
buffer versions reuse their computed span list across renders, with query
execution counters proving unchanged views do no repeated traversal.
The stock C and Scheme policies now match Phase 1's keyword, type, literal,
comment, call-site, and structural-command coverage.
The terminal viewer now requests a cursor-centered 64 KiB source window rather
than serializing the whole buffer. Rope-native slices, UTF-8-safe boundaries,
locally rebased overlays/selections, and window-bounded syntax queries make
repaint payload and highlight result volume independent of total buffer size.
File-backed buffers infer grammar routes, and O(1) forks/proposal branches
inherit those routes while retaining independent incremental parse caches.
Phase 2 also migrates the explicit cross-session register bank: trusted code
configures an owner-only directory, editors publish atomic fsynced multi-value
registers, and readonly agents may consume them without receiving raw
filesystem authority.
The live register bank now has typed lanes: copy text and a global mark can
share address `a` without collision. Kakoune's `Z`/`z` and `"aZ`/`"az` grammar
saves and restores complete oriented selection sets across buffers while
mapping through later transactions. `Space Z` adds unnamed marks and `Space z`
opens their buffer-grouped picker; `Space "` opens the existing copy registers
without changing their storage or paste semantics.
Investigation structure is likewise layered above the core: a Scheme-owned
typed relation graph renders nested source locations in `*investigation*`,
with mutable sidecar note buffers attached to any node. `Space i` opens that
view, while the `Space b` ibuffer extension can visit, annotate, or add live
buffers to it without introducing native buffer hierarchy. Ibuffer defaults to
a derived workspace → Git repository tree with separate External and Internal
sections; flat and explicit graph-backed custom group projections use the same
renderer without storing derived groups in the graph.
[kakoune/](kakoune/)
remains the completed Phase 1
reference implementation, with s7 Scheme compiled into the editor
and a broad FFI on top. Everything below runs in-process and is covered by
end-to-end tests: **upstream's 533-test suite still passes with zero
regressions**, the phase-1 suite asserts 123 behaviors, and the MCP bridge
suite drives the real agent protocol. Build and test with `make` / `make test`.

### The extension substrate

- **Live in-process Scheme.** `s7 %{ … }` evaluates in the running server;
  definitions persist; `(kak-exec …)` calls back into the command engine.
  Errors are contained both ways (scheme errors never abort the server; kak
  errors become catchable scheme errors).
- **A real FFI** — buffer/selection reads, the multicursor
  `kak-replace-selections`, scheme-defined commands and hooks, registers,
  options, filesystem, synchronous shell capture.
- **Typed signatures, one source → three projections** (`kak-defsig`):
  runtime contract checks, in-editor docs, and the **MCP tool schema** are all
  generated from one signature per primitive — the agent tool surface can't
  drift from what the primitives accept.
- **Async on the editor's own event loop** — `kak-spawn-stream` /
  `kak-stream-lines` with a call/cc task library, so streaming code reads
  sequentially while the editor stays responsive.
- **Capability sandboxing** — `kak-defcap` profiles evaluate code in an
  injected world (safe base + granted primitives; everything else denied by an
  allowlist sweep that closes the confused-deputy escape). Profiles bind to
  client identity, so an agent connection is confined without its cooperation.
- **Twelve stock extensions**, autoloaded from [kakoune/scm/](kakoune/scm/) and
  written entirely in the extension language: interactive Magit-class
  `git-status`, menu pickers, cross-session shared registers, workspace
  resolution + switcher, the agent roster, crash-recovery commands, the LSP
  client, proposal states, 3-way reload-merge, and tree-sitter objects +
  highlighting.

### AI as a first-class client (DESIGN §4)

- **One API, two consumers.** The same signed primitives that give the
  extension language its contracts are projected as MCP tools; the
  [bridge/](bridge/) is an out-of-process MCP server (~150 lines) that serves
  them to a model. No hand-written tool glue.
- **Agent-as-client, both halves.** *Authority*: the bridge runs bounded by a
  capability profile (`KMACS_PROFILE`), an ungranted call denied, not
  executed. *Presence*: agents announce into a session roster and attach as a
  genuine kakoune client (`KMACS_CLIENT`) — visible in the native client list,
  addressable via `evaluate-commands -client`, with **jump** (an agent drives a
  human's view) and continuous **follow** (a human tracks the agent's live
  cursor).
- **Transactional edits with authorship + optimistic concurrency** (§4.3/§8.1).
  Edits are authored, atomic, and carry the buffer version they were computed
  against: the core **rejects** a stale edit — the read-reason-edit race that
  hits agents worst — or **rebases** it, forward-mapping its coordinates
  through the intervening changes (true conflicts still rejected). Multi-buffer
  edits land as an all-or-nothing **changeset** (`kak-apply-changeset`) — the
  cross-repo-rename payoff. The change log is **complete** — interactive
  keystrokes are folded in alongside authored edits (derived from the buffer's
  native change stream, no per-keystroke hook) and external file changes are
  attributed to author **"disk"** (§9.3) — so it doubles as a gapless
  `didChange` stream, and `kak-author-stats` reads it as per-agent blame that
  the roster surfaces as live "who's working" presence. When disk and buffer
  both changed, a **3-way merge** rebases your unsaved edits onto the external change
  (conflicts marked in-buffer) instead of a reload prompt — automatically
  via `autoreload=merge`. The "file changed on disk" modal dies.
- **Proposal states — "agent proposes, human accepts"** (§4.4). A proposal
  is a not-yet-applied authored edit: it renders as **ghost text** in the
  display pipeline (verified drawn on screen while absent from the buffer)
  and becomes real only through the transaction layer — accept rebases a
  proposal the buffer moved past, rejects a true conflict with the ghost
  kept, and reject never touches anything. Several proposals can be
  pending at once (each a ghost, accepted by id or together). Even a **readonly** agent can
  propose and withdraw — suggesting never mutates a buffer, so only *accept*
  needs edit trust (the ghost-paint path is injection-audited).
- **Crash recovery from the write-ahead log** (§7.5). Opt in and every edit —
  keystroke, transaction, undo — is journaled to a per-buffer WAL with
  authorship as it happens; `kill -9` the server and any other session
  replays the WAL into content **byte-identical** to the buffer at the moment
  of death (replay runs through kakoune's own buffer machinery, so it is
  identical by construction). `:journal-recover` opens a dead session's WAL
  in a scratch buffer.
- **Transport-agnostic reply channel** (§7.3) — the session replies to a
  client over a real socket stream (unix path or `host:port`), no polling, no
  temp-file race; the same primitive serves a remote / SSH-tunneled session.

### Structural syntax (DESIGN §7.1/§8.2)

- **tree-sitter as an in-process library service** — vendored runtime + C and
  Scheme grammars, built on the s7 pattern.
- **selections × syntax trees** — `kak-ts-select` sets the selection list from
  a query ("select every function body", "all parameters"); structural text
  objects (`kak-ts-expand` walks expression → statement → block → function,
  `kak-ts-children`, `kak-ts-node-at`).
- **Incremental highlighting on the render path** — a `tree-sitter` highlighter
  in kakoune's registry, configured from scheme, reparsing incrementally
  (prefix/suffix diff → one `ts_tree_edit`) with the query compiled ahead of
  time. Verified byte-identical to a full parse after live edits.

### Language intelligence (DESIGN §6)

- **The LSP client, split the eglot way** — core owns the transport
  (`kak-lsp-spawn` runs the server as a persistent coprocess; JSON-RPC framed
  on the editor's own event loop; JSON ↔ scheme data directly), while the
  whole protocol lives in [lsp.scm](kakoune/scm/lsp.scm), redefinable live:
  handshake, request correlation, per-buffer diagnostics, definition jumps,
  references, project-wide symbols (multi-root fan-out), and hover in the
  picker, completion
  through kakoune's own
  insert-menu machinery, workspace rename as one atomic changeset, and
  code actions (including server-driven applyEdit).
  `didOpen`/`didChange` are stamped with the same buffer version the
  transaction layer uses — one version-stamp story across editing and
  language intelligence. Sync is **incremental**: `didChange` events come
  straight from the editor's own change stream (a content-carrying edit ring
  at the journal choke point), no rediffing, with automatic full-text
  fallback on any continuity gap — verified byte-identical against a
  server's independent reconstruction. Diagnostics **render in-buffer**
  through kakoune's stock ranges machinery with severity faces — and because
  LSP document versions are buffer timestamps here, lagged diagnostics
  forward-map onto moved text automatically.

### Workspaces (DESIGN §9)

Core knows the shape — ordered roots, opaque metadata, identity, longest-prefix
resolution — while git/worktrees/layout live in a provider chain. A session
registry makes workspaces discoverable; the switcher asks a window provider
(default tmux in Phase 1) to focus panes, never moving the view itself. Phase 2
has migrated the provider-driven switcher and its owner-checked, atomically
published session registry; host-window activation remains injectable policy.
The accepted [workspace fabric plan](phase2/workspace-fabric-plan.md) keeps that
one-server-per-workspace boundary while specifying seamless agent/worktree
switching and independently scoped registers, notes, and investigations.
Its first increment now publishes backward-compatible structured registry
metadata for repository/worktree identity, agents, activity, modifications,
proposals, and host placement.
The switcher now preserves per-identity buffer, selection, mode,
investigation, and ibuffer context across reconnects, and exposes separate
workspace-switch and agent-follow activation paths.
Its tmux adapter focuses stable advertised targets and delegates missing-window
creation and agent following to trusted host policy without executing registry
metadata.
The Git status surface now opens a worktree picker that joins porcelain
worktrees to running sessions, preserves context when switching, and delegates
explicit worktree creation and inactive launches to trusted providers.
Workspace advertisements now include buffer previews, and the switcher groups
agent and buffer child rows beneath each workspace. Remote-buffer actions
re-resolve advertised metadata and preserve local return context before
delegating activation to trusted host policy.
Sidecar notes are now durable and explicitly workspace-, repository-, or
global-scoped. Repository notes use common-Git identity plus worktree-relative
anchors, allowing the same annotation to recover in sibling worktrees while
the core continues to treat note buffers as ordinary flat buffers.
Investigations can now be exported as versioned JSON or persisted in the same
three scopes. Imports allocate fresh graph identities, remap typed relations,
and relocate repository-relative source anchors into the current worktree.
The workspace dashboard now combines agent activity, modifications, proposals,
build/test state, and explicit attention messages from every advertisement,
sorting actionable workspaces first while switching through the same
context-preserving host policy.
The shipped compile workflow feeds independent build and test
running/passing/failed state into that dashboard, including failure attention
and advertisement refreshes when either job starts or finishes.

## Layout

| path | what |
|------|------|
| [DESIGN.md](DESIGN.md) | the design constitution — decisions, roadmap, retrofit radar, the §-numbers referenced throughout |
| [kakoune/](kakoune/) | the fork tree (Kakoune 2022.10.31 base); `src/scheme.cc` is the embedding + FFI, `scm/` the stock extensions, `src/tree-sitter/` the vendored grammars |
| [phase1/](phase1/) | the in-process phase: progress log ([README](phase1/README.md)) and the e2e suite (`run.sh`) |
| [phase2/](phase2/) | the from-scratch thin core: native mechanisms with editor policy in Scheme |
| [bridge/](bridge/) | the MCP bridge and its client-driven test |
| [phase0/](phase0/) | the original external-daemon bake-off (s7 vs Janet), kept as a comparison artifact |

## Build & test

```sh
make            # builds the Phase 1 reference and Phase 2 thin core
make test       # upstream (533) + Phase 1 + bridge + Phase 2 suites
```

Requires a C++20 compiler; tree-sitter and s7 are vendored (no external
dependencies). Linux and macOS are supported and both build in CI; no Windows.
