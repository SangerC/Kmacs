# Phase 2 LSP migration — scoping notes

Status: **v1 implemented.** Steps 1–8 below now provide transport, JSON,
framing, coordinate conversion, lifecycle and incremental sync, diagnostics,
definition/hover/references, references picker presentation, and viewer-painted
diagnostics. Multi-root workspace-symbol search and picker jumps are present;
hover posts through the normal message stream, diagnostics can be opened as
navigable picker entries, inlay hints render as version-mapped virtual text,
and server requests cover configuration, workspace
folders, dynamic registration/progress acknowledgement, and atomic applyEdit.
This document
records the deliberately
deferred v2 work from
Phase 1's LSP client (`kakoune/scm/lsp.scm`, ~860 lines).
Read `README.md` first for the architecture and the migration rule ("extend the
native boundary only when a measured constraint demands it").

The headline: the client is almost entirely protocol *policy* and ports as
Scheme. The one real native gap is a **bidirectional subprocess transport** —
today's jobs are stdout-only with stderr merged and no stdin, which cannot carry
LSP. A second, larger gap is *presentation* (Phase 1 rode Kakoune's highlighters
and completion menu; Phase 2 has neither yet).

## What Phase 1 depended on, and where it lands in Phase 2

Phase-1 `lsp.scm` sits on these native FFI calls. Mapping each to Phase 2:

| Phase-1 primitive | Purpose | Phase-2 status |
| --- | --- | --- |
| `kak-lsp-spawn` / `kak-lsp-send` / `kak-lsp-on-message` / `kak-lsp-kill` | coprocess transport: spawn, framed write, framed read → callback, kill | **Have:** protocol-neutral bidirectional jobs plus Scheme framing. |
| JSON ⇄ scheme (inside `send`/`on-message`) | encode requests, decode responses | **Have:** pure-Scheme parser and serializer. |
| `kak-track-edits` / `kak-edits-since` | edit ring for incremental `didChange` | **Have** `core-changes-since` (content-bearing stream), but flat byte coords, not (line,col). See "Coordinates". |
| `kak-utf16-column` / `kak-byte-column` | byte ↔ utf-16 column conversion | **Derivable in Scheme** from `core-buffer-codepoints` (gives codepoint + byte span per char); a codepoint > 0xFFFF is two utf-16 units. No native helper needed. |
| `kak-read-file` | read a file's text for workspace-edit column conversion | **Have** `open-file` / `core-buffer-open`. |
| `kak-apply-changeset` | multi-file all-or-nothing edit (rename, code action) | **Have:** `apply-changeset` preflights exact versions and constructs every next rope snapshot before publishing any; journaled groups use one durable session-ledger commit point. |
| `kak-show-location` | jump a client to a file:line (definition) | **Have** `steer-to` / `core-steer-client` (byte-offset cursor). |
| `kak-picker` | references / symbols / code actions menu | **Have** `open-picker`. |
| `kak-buffer-name/text/version`, `kak-selection-ranges` | buffer + cursor reads | **Have** `core-buffer-name/text/version`, `selections`/`selection-ranges`. |
| Kakoune highlighters (`range-specs`), completion option, `info` boxes | diagnostics paint, completion menu, hover box | **Have:** diagnostics paint through `render-view`, completion uses the generic client-local menu, and hover posts through the normal message surface. |

## Native gap (the only hard core work): bidirectional framed transport

**DONE.** `spawn-process` / `job-write` / `job-kill` are implemented in
`core.c` (`core-spawn-process`/`core-job-write`/`core-job-kill`) with Scheme
wrappers in `jobs.scm`, signed Tier-A trusted. The child gets a writable stdin
and a clean stdout (stderr inherited, not merged), output flows on the existing
`job-output` hook, and `SIGPIPE` is ignored process-wide. Child stdin is
nonblocking: `job-write` accepts bytes into a 16 MiB per-process ordered queue,
and the server poll loop drains it under `POLLOUT` without stalling clients.
`async-test.sh` proves both the `cat` echo round trip and responsiveness while a
1 MiB write is held behind an unread full pipe. The rest of this section is the
original rationale.

Today's `AsyncJob` (`core.c`): one fd = stdout with stderr `dup2`'d onto it, no
stdin, chunk delivery via the `job-output` hook, killed only en masse at
shutdown. LSP cannot use it because:

1. **No stdin.** LSP is request/response over the child's stdin/stdout. We must
   write to the server.
2. **stderr is merged.** Language servers log to stderr; merged into stdout it
   corrupts the `Content-Length` frame stream. stdout must be clean.
3. **No per-job kill.** `shutdown`/`exit` then kill one server needs a targeted
   kill.

Proposed minimal native addition (keep it protocol-agnostic — the core learns
about *pipes*, not about LSP or Content-Length):

- A spawn variant that creates **three** fds: child stdin (parent writes), child
  stdout (parent reads, unmerged), child stderr (parent reads separately →
  surfaced as messages, or sent to `/dev/null` in v1). Reuse the existing
  nonblocking-stdout + event-loop polling; the implemented stdin pipe is also
  nonblocking and is polled only while its bounded queue contains bytes.
- `core-job-write id bytes` — write raw bytes to the job's stdin.
- `core-job-kill id` — SIGTERM one job and reap it.
- Keep stdout delivery on the existing `job-output` hook path (so the Scheme
  framing layer is just another consumer, exactly like `spawn-line-job`).

Everything above is *mechanism* (pipes, bytes, lifecycle) — it belongs in the
core by the same logic as `core-capture` and `core-spawn-job`. It is trusted
authority: process spawning stays Tier-A / trusted-only, denied to confined
profiles by the allowlist-complement sweep, exactly like `spawn-job`.

Rough size: ~80–120 lines of C (a second `AsyncJob`-like struct or three extra
fds on the existing one, one spawn fn, two tiny primitives), plus registration.

## Scheme layers (all policy — the bulk of the port)

These are new `scm/` modules, built over the raw transport. None needs core work.

1. **Content-Length framing** (`scm/lsp-frame.scm`): **DONE (step 3).**
   `spawn-frame-job` accumulates stdout chunks and cuts on
   `Content-Length: N\r\n\r\n` + N bytes; the handler gets each payload string
   and the symbol `'closed` at exit. Extra headers (e.g. `Content-Type`) are
   skipped, header names matched case-insensitively, and a partial tail is
   retained across chunks. It uses `core-spawn-process` directly, and
   `job-output` now only buffers explicitly-registered jobs so a long-lived
   server does not grow an unbounded string. `test.sh` covers the pure framing
   (single cut, incomplete body, chunk reassembly, extra header + `'closed`);
   `async-test.sh` proves the real-process wiring.

2. **JSON** (`scm/json.scm`): **DONE (step 2).** `json-parse` and
   `json-serialize`, objects = alists of `("key" . value)`, arrays = vectors,
   null = `'null`. `\uXXXX` escapes (including surrogate pairs) decode to UTF-8
   bytes; empty object is `'()`, empty array is `#()`. `test.sh` covers nested
   parsing, unicode/surrogate escapes, round-trip, and the empty-object/array
   distinction.

3. **Coordinates** (`scm/lsp-position.scm`): **DONE (step 4).**
   `lsp-position-of-byte` and `lsp-byte-of-position` translate between LSP
   `(line, character)` and flat byte offsets under a utf-8 or utf-16 encoding.
   Pure functions over any text string (live buffer or a file), so no
   `core-buffer-codepoints` dependency: a UTF-8 lead byte gives the sequence
   length and a 4-byte sequence is exactly the astral case (two utf-16 units).
   `test.sh` covers line/column mapping, round-trips, the astral utf-16-vs-utf-8
   difference, and column clamping past the line end.

4. **Protocol** (`scm/lsp.scm`): **v1 DONE (steps 5–8).**
   Per-connection state is an alist in `*lsp-state*`; `next-id`, a
   pending-continuation map, the `initialize`/`initialized` handshake with
   positionEncoding negotiation, `didOpen`, negotiated incremental `didChange`, and a per-uri
   diagnostics store are implemented and tested against a fake server. The async
   wiring is `job-output` chunk → `lsp-frame` → `lsp-receive` (JSON parse) →
   `lsp-on-message`. Definition, references, hover, captured-client jumps, and
   references picker presentation, and workspace-symbol search/presentation are
   implemented. Multiple instances of one filetype route buffer-local requests
   by longest matching root and fan out workspace symbols (§6.4). Deferred to
   Deferred to later work: completion and rename/code actions.

5. **Presentation** (in `scm/lsp.scm` + `view.scm`): see next section.

## Presentation gap (the sneaky-big one)

Phase 1 delegated all display to Kakoune. Phase 2 must render it:

- **Diagnostics.** Store per uri (ports directly). Surface by: (a) a
  `render-view` field carrying the current buffer's diagnostic ranges + severity
  (the viewer paints them — same pattern as `proposals` and `picker`) — **DONE
  (step 7)**, plus a navigable `lsp-diagnostic-picker` over the same stored
  results. Ranges **forward-map through edits** so lagging diagnostics stay
  glued to their text while the human types: each publication retains its
  version and synchronized text, converts the old protocol position to a byte
  anchor, reuses the proposal overlay's change-stream mapper, then converts the
  current byte back under the negotiated encoding. No server refresh is needed
  for an intervening local edit.
- **Definition** → `steer-to` (already have jump).
- **References / workspace symbols / code actions** → `open-picker` (already
  have the menu; selecting a location steers there).
- **Hover** → `message` — **DONE:** `lsp-hover-message` posts the asynchronous
  result through the standard viewer-visible message stream.
- **Inlay hints** → **DONE (first form):** `lsp-inlay-hints` requests the
  current document range, normalizes both label encodings, stamps results to
  their source version/text, and forward-maps virtual-text anchors through the
  transaction stream. The viewer paints neutral `inlayHints` without changing
  buffer content or history.
- **Completion** → **DONE.** The generic UI lives in `completion.scm`:
  filtering/ranking, client-local navigation, render-model/viewer presentation,
  and version-stamped stale-result rejection are editor policy independent of
  LSP. `lsp-completion` captures its asynchronous request context and normalizes
  array/`CompletionList` results plus `insertText`/`textEdit.newText` into that
  menu. A late response remains visible but cannot apply across a newer version.

## JSON: build in Scheme, not core

The one genuine boundary judgment call. Phase 1 put JSON in C. For Phase 2:

- JSON is pure data transformation — no resource authority, not on the rope
  hot-path (LSP responses are interactive-frequency, not per-keystroke-critical).
  By the migration rule, that argues for **Scheme**.
- Risk: a correct parser must handle string escapes (`\uXXXX`, surrogate pairs),
  numbers, nesting, and s7's byte-strings make some of this fiddly; large
  responses (completion lists, workspace/symbol) could stress s7.
- Decision: **write `scm/json.scm` in Scheme.** It keeps the native gap to just
  the transport (the whole point of the migration rule). Add a focused test with
  awkward inputs (unicode escapes, deep nesting, big arrays). Only if profiling a
  real server shows parse latency hurting interactivity do we move JSON to C —
  and if so, a single `core-json-parse`/`core-json-emit` pair, not a transport
  entanglement.

## Coordinates: incremental sync

Phase 1's edit ring emitted `(line, col)` events in apply-order that *were*
LSP `contentChanges` — no rediff. Phase 2's `core-changes-since` gives flat
byte-offset edits `(start old-end replacement)`, and the OLD end's `(line,col)`
must be computed against the buffer **as it was before that edit**, which the
flat stream does not hand you directly.

**DONE.** `lsp-open` retains the synchronized text and version. `lsp-sync`
walks chronological `core-changes-since` transactions, converts each old byte
range against the running pre-edit text, and replays replacements so later
coordinates—including several edits sharing one transaction's original
snapshot—remain correct. It sends ranged changes when the server negotiates
`textDocumentSync=2`; a continuity gap or a full-sync server gets an automatic
whole-text fallback.

Encoding: negotiate utf-8 first (modern servers pick it; then byte columns go on
the wire with zero conversion). For a legacy utf-16 server, convert per line
from `core-buffer-codepoints`. Jump/diagnostic display columns can stay byte-based
(cosmetic on utf-16), as in Phase 1.

## Capability / authority

- Transport primitives (`core-job-write`, `core-job-kill`, the spawn variant):
  trusted-only, like `spawn-job`/`core-capture`. Denied to readonly/editor by
  the sweep.
- Read-only LSP surface (diagnostics, hover, definition, references, symbols,
  completion query): sign as `read` so readonly agents and MCP can use it — this
  is exactly the "agents get language intelligence" payoff.
- Mutating surface (rename, apply-code-action, anything landing a WorkspaceEdit):
  `edit` authority.
- `lsp-start`/`lsp-stop` (spawns a process): `edit` at least, arguably trusted;
  a confined agent should not be able to launch arbitrary server binaries. Have
  the *editor/human* start servers; agents consume them.

## Suggested implementation order

1. ~~Native: bidirectional transport (spawn-3-fd, `core-job-write`,
   `core-job-kill`) + a raw echo test (spawn `cat`, write, read it back).~~
   **DONE** — `spawn-process`/`job-write`/`job-kill`, `async-test.sh` echo case.
2. ~~`scm/json.scm` + tests (round-trip, awkward inputs).~~ **DONE.**
3. ~~`scm/lsp-frame.scm` (Content-Length framing over chunks) + test.~~ **DONE.**
4. ~~`scm/lsp-position.scm` (byte ↔ line/char, utf-8/utf-16) + test.~~ **DONE.**
5. ~~`scm/lsp.scm` handshake + `didOpen` + `didChange` +
   diagnostics store; prove against a small server with a session test.~~
   **DONE** — `lsp-test.sh` drives `fake-lsp.py`: handshake, utf-8 negotiation,
   didOpen, diagnostic read-back, and readonly confinement.
6. ~~Read features: definition (→ steer), hover (→ message), references~~
   **DONE** — `lsp-definition`/`lsp-hover`/`lsp-references` request procedures;
   `lsp-goto` jumps the captured client via `core-steer-client` (the async
   callback runs with no current client, so definition/references presentation
   must name the client — the reason cross-client steering was built first).
   `lsp-test.sh` drives all three against `fake-lsp.py` on one persistent
   connection. Workspace symbols and references picker presentation were
   completed in steps 8–9 below.
7. ~~`render-view` diagnostics field + viewer painting~~ **DONE, including
   forward-mapping.** `lsp-current-diagnostics` finds the current buffer's
   diagnostics across servers; render-view carries a `diagnostics` array;
   `kmacs-view.py` shows a count in the status line and a colored row per
   diagnostic. Published version/text snapshots let positions map through
   `core-changes-since` using the proposal overlay coordinate rules;
   `lsp-test.sh` inserts text without syncing and proves both the API and render
   model advance the diagnostic character.
8. ~~References picker presentation~~ **DONE.** `lsp-reference-picker` captures
   the requesting identity, turns asynchronous locations into labeled stock
   picker actions, and each choice reuses `lsp-goto`. `lsp-test.sh` proves the
   correct client's picker opens and choosing a result steers its cursor.
9. ~~Workspace symbols~~ **DONE, including multi-root fan-out.**
   `lsp-workspace-symbols` normalizes both protocol symbol shapes to Phase 1's
   `(name path line character)` representation; `lsp-symbol-picker` turns them
   into captured-client jump actions. Each `lsp-start` adds an instance for its
   root; local requests choose the longest boundary-correct root, while symbol
   search scatters to every filetype instance, stably de-duplicates results,
   and invokes its continuation once after all responses arrive.
10. ~~Hover and diagnostic actions~~ **DONE.** `lsp-hover-message` presents
    hover through the ordinary render-model message stream;
    `lsp-diagnostic-picker` labels stored diagnostics by severity and coordinate
    and turns each into a captured-client jump.
11. ~~Incremental `didChange`~~ **DONE.** Exact native transactions replay from
    the stored synchronized snapshot into sequential LSP ranges under utf-8 or
    utf-16. The hermetic server independently reconstructs a document spanning
    multiple transactions and a multi-edit transaction; full-text fallback
    remains for server preference or continuity loss.
12. ~~Generic completion menu~~ **DONE.** `completion.scm` owns stable
    prefix-before-substring ranking, per-client state, navigation, a signed API,
    and version/range validation before one authored replacement. `render-view`
    and the terminal viewer carry and paint only neutral labels/index/query.
13. ~~Wire `textDocument/completion` into the generic menu~~ **DONE.** The
    request captures client, buffer, version, prefix range, and source text;
    response normalization feeds the generic ranker. The end-to-end test covers
    `CompletionList`, both replacement payload shapes, application, and a
    deterministic edit-before-response stale rejection.
14. ~~Native cross-buffer atomic apply~~ **DONE (first form).**
    `core-apply-changeset` accepts `(buffer base-version edits)` entries,
    rejects unknown/duplicate/stale/invalid parts before mutation, preconstructs
    every next immutable rope, then publishes all parts with one shared
    `changeset-N` history kind and authorship. Per-buffer pending notifications
    wake viewers of every changed buffer. Journaled changesets prepare every
    buffer WAL and commit through one durable session ledger before publishing;
    mixed journal authority rejects before writing.
    [`changeset-wal-plan.md`](changeset-wal-plan.md) specifies the implemented
    commit point and recovery matrix.
15. ~~WorkspaceEdit normalization + rename~~ **DONE.** Scheme accepts both
    `documentChanges` and `changes`, opens targets, converts ranges against each
    file under the negotiated encoding, and preserves response/synchronized
    base versions. `lsp-rename` applies the normalized entries as author
    `lsp-rename`; the test covers a successful two-file shared changeset and a
    one-stale-part race that leaves the valid file untouched.
16. ~~Code actions + server-driven applyEdit~~ **DONE.** Queries carry the
    current selection range and stored diagnostics, results open in the
    captured client's stock picker, embedded edits land as `code-action`, and
    commands use `workspace/executeCommand`. Incoming `workspace/applyEdit`
    requests reuse WorkspaceEdit normalization and the changeset boundary as
    `lsp-server`, with an `{applied}` response. The fake peer drives both paths.
17. ~~Inlay hints~~ **DONE (first form).** Initialize capabilities advertise
    support; a whole-document request stores version-stamped results per URI,
    label parts normalize in Scheme, and anchors forward-map through unsynced
    edits. Render-model and terminal tests prove the hint is visible while the
    underlying text remains byte-identical.
18. ~~Inlay hint sync lifecycle~~ **DONE (first form).** The first explicit hint
    request opts its URI into refresh. After a later successful `lsp-sync`, the
    client sends `didChange` and then a new hint request through the same ordered
    pipe. The fake server labels results with its document version; the test
    observes old hints forward-map while unsynced, then become version-2 hints
    at the newly synchronized protocol position.
19. ~~Out-of-order hint replies~~ **DONE.** Every URI carries a monotonically
    increasing hint-request generation captured by its continuation. A reply
    publishes only if its generation is still current. The fake peer
    deliberately holds version 4, replies with version 5 first, then releases
    version 4; the render state remains on version 5.
20. ~~Server-driven hint refresh~~ **DONE.**
    `workspace/inlayHint/refresh` iterates subscribed URI records and requests
    each against its stored synchronized version/text, rather than switching an
    arbitrary user's current buffer during an async callback. The request is
    acknowledged with JSON null. The fake peer sends a refresh after the first
    result and proves a second hint request arrives before hover can succeed.
21. ~~Refresh response ordering~~ **DONE.** The JSON null response is written
    before any refreshed hint request. This avoids deadlock with peers that do
    not process new client requests until their outstanding server request is
    answered. The fake peer marks the handshake failed if it observes a hint
    request while its refresh response is still pending.
22. ~~Document symbols~~ **DONE.** `lsp-document-symbols` normalizes flat
    `SymbolInformation` and recursive `DocumentSymbol` results to hierarchical
    `(name path line character)` entries. `lsp-document-symbol-picker` captures
    the requesting client and reuses the existing location labels and jump
    actions. The fake peer returns a parent/member tree; tests cover flattening,
    labels, picker navigation, and the member jump.
23. ~~Versioned document-symbol jumps~~ **DONE.** Picker creation captures the
    source version and text. A same-document choice converts its old protocol
    coordinate, forward-maps the byte anchor through `core-changes-since`, and
    only then steers the client. A regression inserts before a pending member
    and proves byte 2 advances to byte 3. Cross-file SymbolInformation retains
    the ordinary jump path because the captured history belongs only to the
    source document.
24. ~~Versioned location-picker policy~~ **DONE.** References and workspace
    symbols now capture the same source version/text and route choices through
    the shared version-aware picker action. Same-document targets forward-map;
    cross-file targets use the ordinary jump. A reference regression repeats
    the leading-insert race and proves byte 2 advances to byte 3.
25. ~~Versioned definition jump~~ **DONE.** `lsp-definition-jump` captures the
    requesting client plus source version/text before dispatch, then applies
    the shared version-aware action to the asynchronous result. The fake
    definition response is delayed while a leading edit lands; its byte-2
    target correctly advances to byte 3.
26. ~~Document formatting~~ **DONE.** `lsp-format` converts returned TextEdits
    against its captured text and applies one exact-version `lsp-format`
    changeset. The fake peer delays responses: the first formats successfully,
    while local input racing the second makes its stale base reject without
    overwriting or partially applying any edit.
27. ~~Range formatting~~ **DONE.** `lsp-range-format` converts the normalized
    primary selection to protocol positions and applies returned TextEdits as
    one exact-version `lsp-range-format` changeset. A reversed-selection test
    proves orientation does not leak into the request. Whole- and range-format
    responses share one captured-snapshot edit applicator.
28. ~~Live formatting options~~ **DONE.** `lsp-set-format-options` validates and
    stores per-filetype `tabSize`/`insertSpaces` policy in Scheme. Document and
    range formatting share it, defaulting to four spaces. The fake peer varies
    its edit only when it receives the configured two-column tab policy,
    proving the live options reach the wire.

## Testing strategy

- Native transport: a `cat`/`sh` echo round-trip proves stdin write + clean
  stdout read + kill, no LSP server needed.
- JSON / framing / position: pure batch tests (`test.sh` style), each naming the
  invariant (e.g. "utf-16 column counts a surrogate pair as two units").
- End-to-end: prefer a **tiny fake LSP server** (a Python script speaking the
  handshake + `publishDiagnostics` + `definition`, like Phase 1's
  `phase1/fake-lsp.py`) so the test is hermetic and fast, mirroring how
  `mcp-test.sh` drives real bridges. Assert: handshake completes, a diagnostic
  round-trips, a definition steers the client.

Unknown server→client requests receive JSON-RPC Method not found (`-32601`),
never a misleading successful null response.
