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
- **The first real FFI surface** (DESIGN §1's four-point checklist, first
  form):
  1. *Synchronous reads*: `(kak-buffer-name)`, `(kak-buffer-text)`,
     `(kak-selections)`, `(kak-selection-ranges)`, `(kak-option name)`.
  2. *Commands from scheme*: `(kak-define-command name func)` — a kak
     command whose handler is a live scheme closure; errors surface as
     ordinary kak command errors.
  3. *Buffer manipulation*: `(kak-replace-selections strings)` — the
     multicursor primitive exposed: scheme computes one replacement per
     selection, applied as a single undoable edition. Plus everything
     reachable through `(kak-exec ...)`.
  4. *Hooks*: `(kak-on-hook hook filter func)` — editor events dispatch
     into scheme closures with the hook param.

  Checklist status: all four items now exist in first form, in-process
  and synchronous — the gap that defined the project (§1) is closed at
  prototype depth. Note: line-wise selections include their trailing
  newline, matching kakoune semantics.

## Verify

```sh
cd kakoune/src && make          # builds kak with s7 embedded
cd ../test && LC_ALL=C.UTF-8 ./run   # upstream suite: 533 tests, 0 failures
../../phase1/run.sh             # embedding e2e: eval, persistence, kak-exec, errors
```

- **Cross-client steering**: `(kak-show-location client file line)` —
  clients are addressable within the session
  (`evaluate-commands -client`), so an agent client can drive what a
  human client displays: "show me this" → the buffer appears at the
  right line in your window. DESIGN §4.1.
- **Async on the editor's own loop** (DESIGN §8.3 made real): kakoune's
  EventManager is the only scheduler. `(kak-spawn-stream cmd)` runs a
  subprocess as an FDWatcher source; the phase-0 continuation task
  library is ported into the bootstrap (`kak-spawn-task`,
  `kak-await-line`, `kak-stream-lines`), so streaming code reads
  sequentially while the editor stays fully responsive — verified by an
  eval answered mid-stream. Stream callbacks run in an empty context;
  errors are logged to `*debug*`, never thrown into the event loop.

- **Typed signatures — one source, three projections** (DESIGN §3 hedge,
  §4.2 promise): `(kak-defsig ...)` declares each primitive's signature
  once; from it come **runtime contracts** (structured errors:
  `kak-exec: expected string for parameter cmds, got 42`), **in-editor
  docs** (`(kak-doc name)`, `(kak-signatures)` — the §7.6 runtime
  self-description story), and the **MCP tool-schema projection**
  (`(kak-tool-schemas)` emits JSON tool definitions; closure-taking /
  task-semantics primitives are marked tier-a-only and excluded). The
  editor's agent tool surface is now generated, not hand-written.

- **Session registry** (DESIGN §9.6): `(kak-workspace-announce info)`
  writes this session's workspace identity/metadata beside its socket;
  `(kak-workspace-sessions)` lists every live session with its info —
  the discovery surface for workspace switchers, dashboards, and
  orchestrators. `kak-workspace-reap` (run opportunistically at announce)
  removes registry files whose session socket is gone — conservative disk
  hygiene: only a *missing* socket condemns a file, never a stale one.
- **Wire schema fetch**: `echo "kmacs-tools <file>" | kak -p <session>`
  writes the MCP tool projection for external harnesses — and the
  command itself is scheme-defined in the bootstrap (self-hosting has
  begun). The interpreter is eagerly initialized at startup so
  scheme-defined commands exist before the first wire request.

- **Registers in the FFI**: `(kak-register name)` /
  `(kak-set-register name strings)` expose kakoune's multi-value
  registers to scheme, alongside general filesystem primitives
  (`kak-session-dir`, `kak-mkdir`).
- **Stock extensions** (`../kakoune/scm/*.scm`, loaded sorted at
  startup; `$KMACS_RUNTIME` overrides the directory for dev/test). The
  first one is `shared-regs.scm` — the cross-session **shared register
  bank** (`kak-shared-reg-set/-get`, `kmacs-reg-push`/`-pull` bridge
  commands): named multi-value channels as files beside the session
  sockets, clipboard-free so headless agents can use them. It is pure
  scheme over general primitives — per DESIGN §5, the feature lives in
  an extension, not core — and it declares its own signatures, so its
  functions get the same contracts, docs, and MCP tool projection as
  core primitives. Per-session registers stay isolated by default; the
  system clipboard remains the OS-interop boundary.

- **Workspace model** (DESIGN §9.5, core-knows-the-shape): identity
  (`kak-workspace-id`/`-set-id`, defaulting to the session name),
  ordered roots (`kak-workspace-roots`/`-add-root`), opaque metadata
  (`kak-workspace-meta-set`/`-get`/`-keys`), and longest-prefix root
  resolution with path-boundary correctness (`kak-root-of` — nested
  roots win; `/w/frontends` does not match root `/w/frontend`). Git,
  worktrees, and layout meaning stay in providers, per the design.

- **Workspace resolution provider chain** (`scm/workspace-resolve.scm`,
  DESIGN §9.5): providers register with a priority
  (`kak-workspace-register-provider`); resolution asks them in order
  and the first claimant configures the workspace. Stock chain:
  *explicit* (an already-configured workspace is never re-resolved
  over) → [workspace managers plug in here] → *git* (walk up to
  `.git`, dir or worktree-file) → *bare directory*. A `KakBegin` hook
  auto-resolves the server's working directory at startup — start the
  editor anywhere in a repo and the workspace is the repo. A dedicated
  workspace manager's provider is a few lines: recognize your layout,
  return `(id roots meta)`, register between explicit and git.

- **Capability profiles** (DESIGN §4.6/§4.6a): `(kak-defcap profile
  grants)` defines a named profile; `(kak-eval-capability profile
  expr)` evaluates in a genuinely **injected world** — a safe pure base
  plus the granted primitives, with denial stubs shadowing every
  ungranted primitive *and* s7's ambient-authority built-ins
  (reflection escapes, eval/load, file/process I/O). Verified: under
  `readonly`, pure computation works while file IO, `system`,
  `symbol->value` reflection, the `rootlet` escape, and ungranted
  primitives are all denied with structured errors and zero side
  effects. Stock profiles `readonly` and `editor`; `s7-as <profile>
  <expr>` runs capability-scoped from the command line.
- **Capabilities bound to client identity**: `(kak-set-client-capability
  client profile)` confines a client; the `s7` command routes every
  evaluation through the calling client's profile automatically
  (`kak-current-client` + a client→profile registry), so an agent
  connection is scoped *without its cooperation* — it cannot escape by
  calling the plain `s7` command. Unassigned clients stay trusted (full
  power). Verified: an `agent` client assigned `readonly` cannot
  `system`-touch a file through `s7`, while a trusted connection still
  drives the editor.

- **Menu pickers** (`scm/pickers.scm`): `(kak-picker client items)` maps
  labels to scheme thunks and presents them via kakoune's `menu`; the
  label→action binding lives in scheme, kak reports the chosen index
  back through a dispatcher command. The in-editor half of the §5 picker
  story.
- **The workspace switcher** (`scm/workspace-switcher.scm`, DESIGN §9.6
  reference extension — the Magit test in workspace form):
  `:kmacs-workspaces` enumerates workspace servers from the session
  registry, shows each with its announced metadata in a picker, and on
  select asks the **window provider** (default tmux, pluggable via
  `kak-set-window-provider`) to focus the pane holding that server's
  client. The editor never moves the view itself — it asks tmux.
  Verified headlessly: the switcher lists two live registry workspaces
  and selecting one drives the (test-overridden) provider with the
  right session. One extension, entirely in the extension language,
  exercising the registry + picker + window provider together.

- **`git.scm`** (the Magit test, first form): `kak-capture` (new core
  primitive — synchronous shell capture, user-action band, never the hot
  path) underpins `git-current-branch`, `git-status-entries` (parsed
  `--porcelain`), `git-status-text`, and commands `git-status` (a
  Magit-style scratch buffer, filled via a register to sidestep
  execute-keys escaping) and `git-blame-line`. Verified against a real
  temp repo: correct branch and parsed `( " M" "tracked.txt")` /
  `("??" "untracked.txt")` entries. Pure scheme over the FFI, core stays
  VCS-agnostic (git.kak precedent, DESIGN §9.5).

- **Interactive `git-status`** (the Magit surface): the status buffer
  installs a buffer-local keymap — `s` stage, `u` unstage, `g` refresh —
  each acting on the file under the cursor. The cursor line maps back to
  a `(code path)` entry via the stored render list, the action shells out
  (`git add`/`git reset`), and the buffer re-renders. Verified against a
  real repo: opening status, moving to an entry, and pressing-the-
  equivalent of `s` flips `tracked.txt` from `" M"` (unstaged) to `"M "`
  (staged). Real editor-state reads (`kak-selection-ranges`) driving real
  side effects, all in scheme.

- **The MCP bridge** (`../bridge/kmacs-mcp.py`, DESIGN §4.2 closed on the
  agent side): an out-of-process MCP server (Tier B, Python) that serves
  the editor's generated `kak-tool-schemas` as MCP tools and translates
  `tools/call` into scheme evaluated in the session. Verified end to end
  by an MCP-client test driving the real JSON-RPC handshake — a tool call
  writing a file proves an agent harness can drive the editor through the
  generated schema surface with no hand-written glue. Details and v1
  scope in `../bridge/README.md`.

- **Tree-sitter structural syntax** (`../kakoune/src/tree-sitter/`, the FFI
  in `scheme.cc`, DESIGN §7.1/§8.2): tree-sitter v0.25.9 + the C grammar are
  vendored and compiled into the binary as an **in-process library service**
  (a pure-C library with no loop, built on the s7 pattern). `(kak-ts-parse
  lang)` parses the current buffer; `(kak-ts-query lang query)` returns
  `(type start-line start-col end-line end-col)` per captured node — the
  queryable syntax tree as a structural search surface; and the payoff,
  `(kak-ts-select lang query)`, sets the selection list from the tree —
  **selections × syntax trees = structural multi-selection**. Verified
  headlessly: "select every function definition" and "select all parameters"
  in a real C buffer. Node byte-columns map directly to kakoune's byte
  columns (§7.2); the exclusive node end becomes kakoune's inclusive cursor
  via a codepoint-correct `char_prev`. Each primitive has a `kak-defsig`, so
  the structural tools project into the MCP schema for agents automatically.
  Scope cuts: v1 is full reparse on demand (incremental waits for the §4.3
  delta layer); highlighting is a follow-on (it means the C++ render-pipeline
  graft, §8.4). See `../kakoune/src/tree-sitter/VENDOR.md` for provenance.

- **Structural text objects** (`scm/ts-objects.scm` + three core
  primitives): the tree as an *interactive* editing surface, split per §8.4
  — per-node work in core, policy in scheme. `(kak-ts-expand lang)` grows
  each selection to the smallest named node containing it, and a selection
  already covering a node exactly climbs to the nearest named ancestor, so
  repeated calls walk the tree: verified ladder `a + b` → `return a + b;` →
  `{ return a + b; }` → the whole function. `(kak-ts-children lang)` is the
  inverse (function → its declaration parts); `(kak-ts-node-at lang line
  col)` reports the innermost named node at a point. Selections that
  converge on one ancestor merge. The extension owns the policy:
  `kak-ts-register-filetype` routes kakoune filetypes to grammars, so the
  interactive commands `:ts-expand`, `:ts-children`, `:ts-select <query>`
  infer the grammar from the buffer — no explicit lang at the keyboard.

- **Tree-sitter highlighting** (the render-pipeline graft, §8.4 made law):
  a `tree-sitter` highlighter type joins kakoune's highlighter registry
  (`add-highlighter window/x tree-sitter c`). Scheme **configures** the hot
  path — `(kak-ts-set-highlighting lang query capture=face-list)` compiles
  the query at registration time (malformed queries are structured errors to
  their author, never render-time surprises) — and the render pass executes
  entirely in C: cached tree per highlighter (reparse only on buffer/content
  change), query cursor scoped to the displayed range, atom split-and-merge
  identical to stock highlighters. No scheme runs while drawing. Captures
  resolve to faces by exact name then dotted-prefix fallback; unresolved
  faces skip gracefully. `ts-highlight.scm` ships the stock C query and
  auto-enables on registered filetypes via a WinSetOption hook. **Live
  restyling verified**: swapping the registered query at the REPL restyles
  the next draw — the live/late-bound bar holds for the render pipeline.
  Verified on an isolated `-n` server (kakoune's stock regex highlighters
  and default faces cannot load), asserting real drawn atoms from the json
  UI carry the mapped faces before and after a mid-session query swap.

- **Second grammar: scheme — the dogfood** (`grammars/scheme/`,
  tree-sitter-scheme v0.24.7): the editor's own extension language parses
  through the machinery its extensions define. The N-grammar design is now
  proven with N>1: one line in `ts_languages()`, one Makefile object, one
  `kak-ts-register-filetype` call, one highlight registration — no other
  code changed. Verified: the expand ladder works on scheme code
  (`2` → `(* 2 x)` → the whole define form), and the editor structurally
  queries **its own stock extension**, finding the `ts-expand` command name
  inside the file that defines it.

- **The bridge, capability-confined** (`../bridge/`, DESIGN §4.6): set
  `KMACS_PROFILE=readonly` (or `editor`) and every MCP tool call is evaluated
  in that profile's injected world via `kak-eval-capability` — the agent can
  call only granted primitives, and an ungranted call (e.g. `kak_exec` under
  `readonly`) returns a structured `capability-denied` error and never
  executes. The tool call runs sandboxed while the trusted outer program
  writes the reply; the boundary stringifies results so no live object
  escapes. `bridge/test.sh` drives the same bridge bound to `readonly` and
  asserts a granted tool works, an ungranted one is denied, and the denied
  call's side effect never happens. This closes the *authority* half of
  §4.1's agent-as-client; addressable citizenship is a further step. Depended
  on the confused-deputy fix (§4.6a) — a confined bridge is only as safe as
  the sandbox it runs in.

- **The agent roster** (`scm/agents.scm`, DESIGN §4.1 — agents as citizens):
  agents announce identity and status into in-memory session state (one
  server, one s7 instance, one roster shared by every client and -p
  connection — no files, unlike the cross-session workspace registry).
  `kak-agent-announce`/`-set`/`-get`/`-field`/`-agents`/`-forget` maintain the
  roster; `kak-agent-goto` steers a client to an agent's announced
  buffer:line (the human jumping *to* an agent — the inverse of
  `kak-show-location`); `:kmacs-agents` is the roster picker. Pure scheme over
  existing primitives, per §5. The **MCP bridge announces itself**: on
  `initialize` it joins the roster, flips to `working` (with the tool name)
  around each call and back to `idle`, and leaves on exit — so a confined
  agent is not just bounded but *visible and steerable* (the bridge does the
  announcing as trusted infrastructure, so nothing need be granted to the
  sandbox). Verified: roster visible across connections, a client steered to
  an agent's location, forget removes it (phase1 test 25), and the bridge
  appearing in its own `kak_agents` result (bridge test).

- **The agent as a genuine client + follow mode** (`bridge/`, `agents.scm`,
  DESIGN §4.1 full citizenship): with `KMACS_CLIENT=1` the bridge attaches a
  real named kakoune client (dummy UI), so the headless agent appears in the
  **native** client list, takes `evaluate-commands -client` directly, and its
  tool calls run **in its own client context** (verified: `kak_current_client`
  returns the agent name when attached, `""` in `-p` mode). The client carries
  no bound profile, so trusted reply-writing still works while confinement
  stays with the `kak-eval-capability` wrapper — a genuine client that is also
  confined. `kak-agent-sync` (run in the agent's context) publishes its live
  buffer:cursor into the roster, so a human `kak-agent-goto` **follows** the
  agent's real viewport — verified end to end (native client-list membership,
  self-sync to line 15, human following there).

- **The session reply channel** (`kak-reply-send`, DESIGN §7.3): the session
  replies to a client over a **real stream** instead of the shared-filesystem
  temp-file round-trip. `(kak-reply-send address data)` connects to a unix
  socket path or a `host:port` and writes — the same primitive for local and
  remote/SSH-tunneled sessions, the transport-agnostic reply §7.3 asks for.
  The bridge now listens on a per-request unix socket and the editor connects
  back, so the read blocks until the reply is complete: no polling, no `.done`
  sentinel, no half-written-file race. Trusted infrastructure (no signature,
  so not a projected tool; the §4.6a sweep denies it to every capability
  profile — the bridge calls it only from its trusted outer program).
  Verified: a 100 KB payload streams back intact over the socket (phase1 test
  27), and the whole bridge suite now runs over this channel — including the
  large generated-schema fetch.

- **Transactional edits with authorship + optimistic concurrency**
  (`scheme.cc`, DESIGN §4.3/§8.1): kakoune already version-stamps buffers and
  records deltas; this adds what agents need on top. `(kak-buffer-version)` is
  the stamp read alongside content; `(kak-apply-transaction author
  base-version edits)` applies range edits `(sl sc el ec text)` as one
  undoable group tagged with its author, and **rejects with a `stale` error
  if the buffer moved past `base-version`** — the §8.1 read-reason-edit race
  that hits agents worst, fixed in core. `(kak-transactions since-version)`
  returns the authored log `(author base result deltas)` — the authorship
  trail, the `didChange` stream (unblocking incremental tree-sitter, §7.1),
  and the §7.5 journal substrate in one. All three project to MCP, so agents
  edit through the same versioned/authored/atomic path plugins do. Verified
  (phase1 test 28): an authored atomic multi-edit advances the version and
  logs its deltas; a concurrent edit against a now-stale base is rejected and
  leaves no trace.

- **Incremental tree-sitter reparse** (the highlighter, DESIGN §7.1/§8.4):
  the render path no longer full-reparses on every edit. The highlighter
  caches its tree and, on change, computes the exact changed span as the
  region between the longest common prefix and suffix of the previously
  parsed text and the current text, applies it as a single `ts_tree_edit`,
  and `ts_parser_parse` reuses every subtree outside the span. Deriving the
  edit from old-vs-new text (rather than replaying deltas, which lack the
  inserted content) makes it correct for any edit source and impossible to
  corrupt reuse with a bad descriptor. Verified by **equivalence** (phase1
  test 23b): after a live edit, the incrementally-reparsed highlighting is
  byte-identical to a full parse of the same final text. (query/select/text-
  object primitives still full-reparse per call — they are one-shot user
  actions, not the render path.)

- **Rebase — the staleness race becomes recovery** (§8.1): where
  `kak-apply-transaction` *rejects* a stale edit, `(kak-rebase-transaction
  author base-version edits)` *replays* it — forward-mapping the edit's
  coordinates through every intervening change (via kakoune's own
  `update_insert`/`update_erase` transform) to the current version, then
  applying. A genuinely overlapping edit — its target text erased or split by
  a concurrent change — is still rejected as a conflict rather than
  mis-applied. Verified (phase1 test 28b): an edit computed against line 2 is
  rebased onto line 3 after a line is inserted at the top (plain apply is
  rejected there), and an edit onto concurrently-replaced text is rejected as
  a conflict, leaving no trace. Operational transformation in first form, on
  the transaction delta log.

- **Continuous follow** (`agents.scm`, DESIGN §4.1): `kak-agent-autosync`
  installs a window-scoped `NormalIdle` hook so the agent republishes its
  cursor to the roster on every idle — presence is real-time, not
  manually-refreshed, so a human jumping to an agent lands where it actually
  is. The bridge installs it automatically when attached as a client
  (`KMACS_CLIENT=1`). Verified (phase1 test 26b): moving the agent's cursor
  updates its roster location on idle with no explicit sync call.

- **Cross-file atomic changesets** (§4.3/§9.2, the cross-repo-rename payoff):
  `(kak-apply-changeset author entries)` applies a multi-buffer edit
  all-or-nothing. Every entry's base version is validated *before* anything is
  applied, so a single stale part rejects the whole changeset with every
  buffer untouched; an exception mid-apply rolls back the buffers already
  edited (`buffer.undo`). Each part is logged under one shared changeset id
  (the log tuple gained a `changeset` field: `(author base result changeset
  deltas)`). Verified (phase1 test 29): two files edited together as one
  changeset, and a changeset with one stale part rejected with *both* buffers
  left untouched. Kakoune's undo is per-buffer, so this composes buffer-level
  undo groups into a changeset rather than one cross-buffer undo unit.

- **Interactive edits folded into the authored log** (`scheme.cc`, DESIGN
  §4.3): the authored log is now **complete**, not just API edits. Kakoune
  version-stamps every buffer change whatever its source, but only
  transaction-API edits were recorded with an author; a human typing (or any
  non-transaction edit, e.g. the multicursor primitive) advanced the version
  invisibly. Rather than fire a hook on every keystroke, `kak-transactions`
  now **derives** those edits: any version span between `since` and now not
  claimed by an authored transaction is recovered from the buffer's own native
  change stream (which retains every change) and labelled `interactive`. The
  result is a gapless log — every authored span's `result` is the next span's
  `base` — that cannot double-count, because the interactive spans are exactly
  the log's complement. The didChange stream and §7.5 journal now miss no edit.
  (Querying from `since=0` surfaces the initial file load as the first
  interactive span, since from the empty buffer loading content *is* a change;
  agents track from a known baseline where this doesn't arise.) Verified
  (phase1 test 30): an edit made outside the transaction API appears as an
  `interactive` span interleaved gaplessly between two authored transactions.

- **Per-agent blame in the roster** (`kak-author-stats`, `agents.scm`, DESIGN
  §8.4): the now-complete authored log is the presence layer's activity source.
  `(kak-author-stats)` aggregates it per author across every buffer —
  `(author tx-count delta-count last-seq)`, where `last-seq` is the position of
  the author's most recent transaction in the global log, a clock-free recency
  signal (s7 here has no wall clock). The roster picker reads it: each agent's
  label carries its edit count, and agents sort by recency so **"who is working
  right now" is answered from the change record, not self-reported status**.
  Presence is backed by what agents actually did. Verified (phase1 test 31):
  blame aggregated per author, the roster labelled with edit counts and ordered
  most-recently-active first.

- **The edit journal — crash recovery from the WAL** (`scheme.cc`,
  `buffer.{hh,cc}`, `scm/journal.scm`, DESIGN §7.5): the complete log, made
  durable. A hook at the buffer's single mutation choke point
  (`do_insert`/`do_erase` — keystrokes, API transactions, and undo/redo all
  funnel through it; `reload()` is the one bypass and re-baselines) appends
  every edit to a per-buffer write-ahead file as it happens: snapshot record
  on first sight (the hook fires pre-change, so the snapshot is the true
  base), then one record per mutation, flushed per record, with authorship
  records whenever the transaction layer is the writer — the WAL *is* the
  §4.3 authored log, persisted and human-readable. Recovery
  (`kak-journal-recover`) replays the WAL through kakoune's own buffer
  machinery — a real, unregistered `Buffer`, applied at the raw `do_*` level
  records are captured at, below `insert`/`erase` coordinate re-normalization
  (undo records carry un-normalized coordinates that renormalization would
  silently corrupt) — so recovered content is byte-identical by construction.
  Verified (phase1 test 32): interactive + authored + real-client
  delete-then-undo edits journaled, server killed with SIGKILL, a *different*
  session replays the WAL byte-identical to the buffer at the moment of
  death; `:journal-recover` (the stock command) opens a dead session's WAL in
  a scratch buffer. Durability honesty: fflush per record, not fsync —
  survives an editor crash, not an OS crash; that is the §7.5 target and
  per-keystroke fsync fails the §8.4 budget. Off by default; `:journal-enable`
  opts a session in.

- **Disk is just another author** (`buffer.{hh,cc}`, `scheme.cc`, DESIGN
  §9.3): external file changes are now attributed, not anonymous. `reload()`
  is the one path where content enters a buffer from outside the editor (git
  checkout, build step, another process); its diff already lands in the
  native change stream, so a session-lifetime observer — `g_reload_notify`,
  fired with the pre-reload version — logs the span into the authored
  transaction log as author **"disk"**. Always on, no opt-in: an agent
  reading `kak-transactions` sees `("claude" …) ("disk" …) ("interactive" …)`
  gaplessly, and `kak-author-stats` counts disk as an author. The §7.5 WAL
  re-baselines across the reload with a fresh snapshot record, so crash
  recovery stays byte-identical even after external content arrived. Zero
  new API — pure semantics on the existing log. Verified (phase1 test 33):
  an external write + `edit!` shows up as a "disk" transaction between an
  authored and an interactive one, and post-reload recovery is
  byte-identical. Refactoring note: the journal's overloaded Reload edit
  event became this dedicated hook — reload attribution needed the
  pre-reload version stamp, which the edit-record shape couldn't carry.

- **The LSP client spine** (`scheme.cc` transport, `scm/lsp.scm` protocol,
  DESIGN §6 — language intelligence begins): eglot's architecture, realized.
  Core owns exactly what §6.2 assigns it — `kak-lsp-spawn` runs a language
  server as a persistent coprocess (§8.5) with framed JSON-RPC replies
  arriving on the editor's own event loop (§8.3), and JSON maps to s7 data
  directly (objects↔alists, arrays↔vectors, null↔'null; kakoune's own json.cc
  lacks null/floats so the converter is new). Everything with an opinion is
  `lsp.scm`, live-redefinable scheme: the handshake state machine,
  request/response correlation via continuation callbacks, per-uri diagnostic
  state, full-text didOpen/didChange stamped with the live
  `kak-buffer-version`, definition jumps, polite shutdown, and `:lsp-start`
  / `:lsp-diagnostics` / `:lsp-definition` commands. Verified against a real
  JSON-RPC server process (`fake-lsp.py`, deterministic) — phase1 test 34
  asserts the handshake completes, didOpen pushes diagnostics back, didChange
  carries the version a real authored transaction produced, and definition
  round-trips through request correlation. v1 sync is full-text; the
  transaction log's delta stream is the designed upgrade path to incremental
  didChange. UTF-16 positions, overlay diagnostics, and completion are the
  next layers.

- **Incremental didChange from the edit ring** (`scheme.cc`, `lsp.scm` —
  §6.2's headline promise, kept): sync no longer re-sends the buffer. The
  journal choke point gained a second consumer — a per-buffer ring of
  content-carrying edit records (`kak-track-edits`/`kak-edits-since`),
  aligned 1:1 with version stamps, each already in apply-order coordinates —
  which is exactly LSP `contentChanges` semantics, so record→event mapping is
  positional, no rediffing. Continuity is self-checking: a reload or any
  misalignment answers `'gap` and the client falls back to one full-text sync
  and re-anchors — wrong deltas are impossible by construction. The fake
  server now *applies* incremental events to its own document copy; test 34b
  proves the reconstruction byte-identical to the buffer through a multi-line
  insert, an interactive multicursor edit, and a cross-line replace. The
  ring primitives are signed and granted to the `editor` profile — an agent
  can consume the same content-carrying delta stream (§8.5 log-shipping).

- **In-buffer diagnostics** (`lsp.scm` only — pure policy, zero core
  changes): `publishDiagnostics` now paints each buffer's `range-specs`
  option and the stock `ranges` highlighter renders it, severities mapped to
  `LspError`/`LspWarning`/`LspInfo` faces. The version-stamp convergence
  pays a third time: the server's `publishDiagnostics.version` is a kakoune
  timestamp (because didChange versions are `kak-buffer-version`), so
  kakoune's own range forward-mapping keeps lagged diagnostics glued to the
  right text while the user keeps typing — the §8.1 coordinate transform
  reused for free, no new machinery. `kak-lsp-line-diags` +
  `:lsp-diag-info` echo the cursor line's messages. Verified (test 34c):
  the painted option carries `1.1,1.3|LspError` stamped with the server
  version, and the cursor-line echo surfaces the live message.

- **References + hover + workspace symbols through the picker** (`lsp.scm`):
  §6.2's fourth bullet — "the picker interface (§5) for references" — cashed
  literally. `:lsp-references` normalizes the server's locations to `(path
  line col)` and presents them in the same `kak-picker` the workspace
  switcher uses; selecting jumps via `kak-show-location`. `:lsp-hover` shows
  hover text in an info box (contents normalized across the string /
  `{kind,value}` / array shapes). `:lsp-symbol <query>` is project-wide
  symbol search — normalized to `(name path line col)`, jumped to from the
  picker. All reuse `kmacs--lsp-cursor-params`/`kmacs--lsp-location->list`
  and the request/correlate/surface pattern. Verified (test 34d): references
  and workspace symbols normalize to picker-ready locations; hover to text.

- **Multi-instance fan-out** (`lsp.scm`, §6.4 — "the session layer aggregates
  what LSP can't federate"): a filetype can run several server instances (one
  per workspace root); the client tracks them all (`kmacs--lsp-instances`) and
  a workspace-wide `workspace/symbol` query scatters to every instance and
  gathers into one merged, de-duplicated result (`kmacs--lsp-fanout`) — no
  single server sees across another's repo, so the editor does the merge.
  Verified (test 36e): two instances for one filetype, a symbol query returns
  the union from both. File-specific requests use the primary instance;
  per-root routing is the remaining refinement.

- **Completion** (`lsp.scm` — again pure policy): kakoune's own
  insert-completion machinery is the mechanism, exactly as §6.2 assigned it
  ("completion candidate filtering" in core). The client declares a
  `completions`-typed option, prepends it to the buffer's completer chain at
  `lsp-open`, and paints it when the server answers — kakoune filters,
  ranks, and draws the menu. The header is `line.col@version` anchored at
  the word start, and **kakoune validates that stamp against the change
  stream before showing anything**: a stale reply drops itself, typing ahead
  narrows instead of corrupting — version-as-timestamp pays for the fourth
  time. Items map insertText/label + detail into `text||menu {MenuInfo}`
  form with proper `|`/`{` escaping. A three-line `InsertIdle` hook triggers
  requests for any buffer whose filetype has a live server. Verified (test
  34e): the painted option carries the word-start header and faced items;
  and end-to-end with REAL key events through the json UI — type `okm`, go
  idle, the option fills with no explicit call anywhere (execute-keys can't
  test this: it runs keys in a throwaway input handler that never idles).

- **Proposal states — "agent proposes, human accepts"** (`scm/proposals.scm`,
  DESIGN §4.4 first form; zero core changes): a proposal is a
  **not-yet-applied authored edit**. `(kak-propose author sl sc el ec text)`
  renders ghost text through kakoune's stock `replace-ranges` highlighter —
  virtual text in the display pipeline, the buffer untouched — and
  `kak-proposal-accept` makes it real through the §4.3 transaction layer:
  author + base version travel with the proposal, so accepting against a
  buffer that moved **rebases** through the intervening edits, and a genuine
  conflict rejects with the ghost kept for reconsideration.
  `kak-proposal-reject` clears the ghost. Trust: proposing never mutates a
  buffer, so after an injection audit of the ghost-paint path (coordinates
  are contract-checked ints, text is spec-escaped + `kak-quote`d, the buffer
  name is `kak-quote`d, the author is never interpolated) `kak-propose` and
  `kak-proposal-reject` are granted to the **readonly** profile — suggest and
  withdraw need no edit rights; only accept does. Verified (tests 35, 35b):
  the ghost is drawn in a real json-UI frame while `kak-buffer-text` lacks
  it; accept lands `GHOST-beta` via the transaction path and clears the
  ghost; a proposal made stale by a concurrent insert rebases one line down;
  reject leaves no trace; an `editor` agent proposes and a `readonly` agent
  proposes-and-withdraws but is **denied accept**; a hostile proposal whose
  text is crafted command syntax stays inert display data. v1 scope: one
  pending proposal per buffer; multi-line ghosts show first line + `…`.

- **Readonly proposing — suggest without edit rights** (`proposals.scm`,
  `scheme.cc` grants): proposing never mutates a buffer, so after the
  injection audit the grant required (every confined-caller value reaching
  `kak-exec` on the ghost-paint path made inert: contract-checked integer
  coordinates, spec-escaped + kak-quoted text, kak-quoted buffer name,
  author never interpolated), `kak-propose`/`kak-proposal`/
  `kak-proposal-reject` joined the **readonly** profile. An observation-only
  agent can suggest and withdraw; accept — the moment an edit happens —
  still requires the editor profile. Verified (test 35b): a readonly agent
  proposes and withdraws; accept is denied; and a hostile proposal whose
  text is crafted kakoune command syntax stays inert display data (the
  injected command never runs).

- **Simultaneous ghosts** (`proposals.scm`): several proposals can be pending
  in one buffer at once — the agent proposes a batch, each a separate ghost,
  accepted/rejected individually by id (`kak-proposal-accept id`) or all
  together (no arg). They share one range-specs option stamped at their common
  base version, so kakoune forward-maps every ghost through later edits
  (including an accepted sibling's); accept-all applies bottom-up so earlier
  edits never shift later ones. `kak-proposals` lists them. Verified (test
  35c): two ghosts render together, accepting one by id applies only it and
  the other stays pending, then applies correctly afterward. Scope: a batch
  assumes a shared buffer version (no keystrokes between proposals).

- **LSP rename as one atomic changeset** (`lsp.scm` — the convergence
  capstone, §6.3.4 / §9.2): `:lsp-rename <name>` requests
  `textDocument/rename`, normalizes the WorkspaceEdit (both `documentChanges`
  and `changes` encodings; LSP TextEdit ranges *are* the transaction edit
  shape, no translation), opens each affected file, and lands the whole thing
  through `kak-apply-changeset` authored `"lsp-rename"` — all-or-nothing
  across buffers, one shared changeset id in the log, reviewable and
  revertible like any agent edit. The LSP arc meets the cross-file changeset
  layer with no new edit machinery. Verified (test 36): a rename spanning two
  files lands atomically in both, recorded as one authored `cs-N` changeset.
  Single-instance today; per-server fan-out is the multi-root extension.

- **LSP code actions** (`lsp.scm` — reuses the rename machinery):
  `:lsp-code-action` requests `textDocument/codeAction` over the cursor range
  (buffer diagnostics as context), lists the actions in the picker, and
  applies the selected one's `WorkspaceEdit` through the shared
  `kmacs--lsp-apply-workspace-edit` → `kak-apply-changeset` path authored
  `"code-action"`. Quickfixes/refactors are atomic, revertible edits like any
  other. Command-form actions send `workspace/executeCommand`, and the
  server's follow-up `workspace/applyEdit` request lands through the same
  changeset path (authored `"lsp-server"`) and is acked — server-initiated
  edits are reviewable transactions too. Verified (tests 36b/36c): the edit
  action lands its WorkspaceEdit; the command action drives executeCommand →
  applyEdit → a `"lsp-server"`-authored change in the log.

- **Per-agent disk attribution** (`scheme.cc`, §9.3): `kak-disk-attribute
  path author` tags a file so its next external reload logs as
  `disk/<agent>` rather than anonymous `disk` — a writing agent names itself,
  and the transaction log shows which agent's disk write landed. One-shot;
  an unused tag expires. Verified (test 33b): a tagged write reloads as
  author `disk/agent-42`. Reload-as-rebase (merging an external change
  against unsaved edits) is the last open §9.3 piece; its substrates
  (attribution + rebase) are now both in place.

- **LSP positionEncoding negotiation** (`lsp.scm` — the "negotiation first"
  half of the UTF-16 story): initialize offers `general.positionEncodings:
  ["utf-8", "utf-16"]`. Our columns are byte offsets, so when the server
  picks **utf-8** (the LSP 3.17 modern default) positions are correct with
  zero conversion; the choice is stored (`kak-lsp-encoding`). A legacy server
  that falls back to utf-16 gets per-line byte↔utf-16 conversion
  (`kak-utf16-column` / `kak-byte-column`, core per-byte work per §8.4) on the
  functional paths — outgoing cursor requests and incoming edits. Verified
  (tests 34, 36d): the server selects utf-8; and against a utf-16-forced
  server, a cursor at byte col 6 on a non-ASCII line goes out as utf-16 col 5
  and an incoming edit at utf-16 col 5 lands at byte col 6. Jump/diagnostic
  display columns stay byte-based (cosmetic, converges for ASCII).

- **Reload-as-rebase — the disk-change modal dies** (`scm/merge.scm`, two
  core primitives, DESIGN §9.3, closing the section): when a file changes on
  disk while the buffer has unsaved edits, `:reload-merge` does a 3-way merge
  instead of "reload or ignore." Base `S` is the last-saved content
  (snapshotted on open/save/reload hooks), `C` the buffer, `D` the disk;
  `diff3(S,C,D)` auto-merges disjoint changes, collapses identical ones, and
  flags a conflict — buffer untouched, no data loss — only where both sides
  changed the same region differently. The diff is kakoune's own Myers diff
  (`kak-line-diff`), the diff3 policy is scheme (§8.4), and the result lands
  via `kak-set-buffer-text` (whole-buffer replace through `end_coord`, past
  the coordinate clamp `kak-apply-transaction` would hit) as one authored,
  journaled transaction. Same-region divergence is written as a **git-style
  conflict block** (`<<<<<<< buffer / ======= / >>>>>>> disk`) for in-buffer
  resolution — both sides preserved. And it fires **automatically**: a new
  `autoreload=merge` mode (one core enum value) routes kakoune's own
  external-change detection to the merge command instead of the reload modal,
  so the merge happens the instant a change is noticed — no keystroke, core
  detects and scheme decides (§8.4). Verified (tests 37/37b): disjoint change
  + local edit merge with both kept; divergence produces conflict markers;
  no-local-edits reloads wholesale; and `autoreload=merge` auto-merges a live
  external change with no user action.

## Phase-1 status: COMPLETE — the thesis is demonstrated

Phase 1 is closed as of the `phase1-complete` milestone branch. Every item
below is built and green (`make test`: upstream 533/0, this suite 123
assertions, bridge 11/11); the only open entries in "Next" are deliberate
deferrals (the reparse micro-opt, the v2 persistent-rope fork) and minor
refinements that phase 2 naturally absorbs.

Every architectural claim phase 1 set out to prove is now built and
end-to-end tested (upstream 533/0, this suite 123 assertions, bridge 11/11):

- the in-process extension substrate — §1's four-point checklist, live and
  synchronous, errors contained both ways;
- **one API, two consumers** (§4.2) — signed primitives project to both the
  extension-language contracts and a generated MCP tool surface that can't
  drift, driven by a real agent over the bridge;
- **capability confinement** with the confused-deputy hole closed by an
  allowlist sweep (§4.6/§4.6a), bound to client identity;
- **agent as a first-class client** (§4.1) — authority *and* presence: a
  confined, genuine, roster-visible, jump/followable citizen;
- **transactional edits** (§4.3/§8.1) — authored, atomic, version-stamped,
  reject-or-rebase, cross-file changesets; a complete log that folds in
  interactive keystrokes and attributes disk (§9.3), which also 3-way-merges
  external changes into unsaved edits (the reload modal dies);
- **crash recovery** from the write-ahead journal (§7.5), byte-identical
  replay verified across a SIGKILL;
- **structural syntax** (§7.1/§8.2) — in-process tree-sitter, N grammars,
  structural selections + text objects, incremental highlighting on the
  render path;
- **language intelligence** (§6) — the eglot-split LSP client: utf-8
  positionEncoding negotiation, incremental sync from the change stream,
  in-buffer diagnostics, definition, references, hover, completion, and
  rename + code actions landing as authored cross-file changesets (server
  applyEdit included);
- **proposal states** (§4.4) — "agent proposes, human accepts" as ghost text
  + the transaction layer, proposing granted even to readonly.

The convergence the design bet on held: each hard feature reduced to the
same small primitive set, and one design choice — version = buffer timestamp
— paid off across concurrency control, the journal, disk attribution, LSP
sync, diagnostic anchoring, completion staleness, and proposal rebase.

## Next

Phase 1's remaining work is small and incremental, not architectural:

- **LSP:** per-file routing to the instance owning a file's root (fan-out for
  workspace-wide queries is done); code-lens; inlay hints (now that ghost
  text exists — see proposals).
- **Proposals:** the persistent-rope buffer fork for whole-buffer proposals
  (§4.4's v2 deviation).

One micro-optimization stays open **by choice**: an O(edit-size) tree-sitter
reparse consuming transaction deltas directly instead of the prefix/suffix
diff. The prefix/suffix approach derives the edit from old-vs-new text,
correct for *any* edit source and impossible to corrupt subtree reuse with a
bad descriptor; raw deltas would trade that robustness for a constant-factor
win on already-fast code. Worth doing only if profiling on very large
buffers shows the scan to be a real cost, which it is not today.

Then: **phase 2** — the from-scratch thin core, the editor rewritten in the
extension language, attempted only now that the API is proven (roadmap §
"Phase 2").
