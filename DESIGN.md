# Kmacs — Design Document

> Kakoune's editing model with Emacs's soul, designed for the AI era from day 1.

This document captures the founding design discussion: what Kmacs is, why it
starts as a Kakoune fork rather than an Emacs fork or a from-scratch build,
which extension language it should embed, and the architectural commitments
that make AI editing a first-class citizen instead of a bolt-on.

---

## 1. Vision

Two editors got something deeply right, and no editor has both:

- **Kakoune** got the *editing model* right: selections as the primitive
  (not the cursor), native multicursor, orthogonal composable commands, and a
  client-server architecture that delegates panes/tabs/windowing to outside
  providers instead of reimplementing them.
- **Emacs** got the *extensibility model* right: a thin core with the editor
  written in its own extension language, so every primitive is a live,
  introspectable, redefinable object. That is what makes Magit-class
  extensions possible.

Kmacs is the combination: **Kakoune's primitives + an embedded interpreter
layer that exposes them the way Emacs exposes elisp**, with the architecture
shaped from the start by the assumption that AI agents are peers in the
editing session.

### The bar for "extensible"

The Emacs property is not "has a scripting language." It is that the system is
**live and late-bound**: any function can be redefined at runtime, everything
is introspectable, and there is no privileged core the extension language
cannot reach. That is the bar Kmacs holds itself to.

The concrete test is a Magit-class extension. Magit works because elisp can
build full interactive UIs inside buffers. That yields a four-point checklist
for the interpreter layer:

1. **Synchronous reads** of editor state (buffers, selections, options, LSP data)
2. **Defining commands and keymaps** from the extension language itself
3. **A rich buffer-manipulation API**
4. **Event hooks** across the editor lifecycle

Kakoune's `%sh{}` model fails on (1) and (2). Closing that gap is the reason
Kmacs exists.

---

## 2. Base decision: fork Kakoune

Three options were on the table: fork Emacs, fork Kakoune, or build from
scratch.

### Why not fork Emacs

What is lovable about Emacs is the architecture, not the C codebase. Emacs's
core model is the philosophical opposite of Kakoune's: one point per buffer,
point/mark instead of first-class selections, no client-server in the Kakoune
sense, and a display engine famously hostile to modification. The existing
ecosystem is the proof: `multiple-cursors.el` is a pile of hacks precisely
because the C core understands only one cursor, and `meow`/`kakoune.el` get
the keybindings but hit a ceiling on the actual selection primitive. Forking
Emacs means fighting decades of C core to change its most fundamental
assumption, while inheriting an ecosystem that would not survive the semantic
changes anyway.

### Why Kakoune

Kakoune already has everything that is expensive to build and impossible to
retrofit: selections as the primitive, native multicursor, client-server, the
orthogonal command language, hooks/options/registers. The codebase is
comparatively small (~40k lines of well-factored C++) and readable.

The one thing it lacks — an interpreter — it lacks *by deliberate philosophy*
(all scripting goes through `%sh{}`). The internals were therefore never
designed as a public API. Embedding an interpreter is mechanically easy; the
real work is defining the FFI surface onto buffers, selections, hooks, and the
highlighter pipeline. That is exactly the interesting design problem of this
project, so the effort lands on the vision instead of on rebuilding table
stakes.

### Why not from scratch (yet)

From scratch is the "correct" answer for the pure vision — Emacs's magic comes
from the editor being written *in* its extension language, which is only fully
achievable when selections-as-primitive are baked into the interpreter's data
model from day one. But it is a 10x cost, and Helix is the cautionary tale:
years without a plugin system because it was not designed in from the start
(they have since adopted Steel). From-scratch stays on the roadmap as the v2
fantasy, informed by everything the fork teaches.

Prior art to study for the from-scratch phase:

- **vis** — the closest existing relative: sam-style structural regex editing,
  small C core, Lua extension layer.
- **lem** — an editor written in Common Lisp; the thin-core pattern done right.
- **Helix + Steel** — a live case study in retrofitting a plugin language.

### Roadmap

| Phase | What | Why |
|---|---|---|
| **0** | External interpreter daemon speaking to stock `kak` over the session socket (the kakoune-lsp pattern) | Zero fork cost. Every wall hit (especially the lack of a synchronous query path — `%sh{}` expansion is the only sync channel) becomes a line item in the fork's API spec. |
| **1** | Fork Kakoune; move the interpreter in-process with the API learned in phase 0 | The real Kmacs. Close the sync-read and define-commands gaps; ship the four-point checklist. |
| **2** | From-scratch thin core, editor rewritten in the extension language | The v2 fantasy, attempted only once the API is proven. |

All three roadmap phases are complete. Phase 2 is the active implementation;
future work is incremental product hardening and extension growth rather than
another planned architecture phase.

Phase 0 is deliberately unglamorous and deliberately first: a Scheme/Lua
process that registers hooks, receives events, and drives the editor via
`kak -p`/RPC. A toy Magit clone is plausibly buildable this way (scratch
buffers + buffer-local keymaps + external process), and its awkwardness is
the API spec.

---

## 3. Extension language

### Criteria

1. **The Emacs property** — live, late-bound, introspectable; ideally a lisp,
   for the macro/DSL story and image-like interactivity.
2. **Embedding quality into C++** — the phase-1 host is Kakoune's C++.
3. **First-class async** — LLM calls are slow and streaming; the interpreter
   must never block the edit loop. (See §4.)
4. **LLM fluency** — a genuinely new criterion: if agents are day-1 citizens,
   they will *write extensions on the fly* ("make me a command that…" → agent
   defines it live in the running editor). A language models write badly is a
   permanent tax.

### The field

| Option | Live/lisp soul | Embedding into C++ | Async story | LLM fluency |
|---|---|---|---|---|
| **s7 Scheme** | excellent | excellent — built for it | DIY on continuations | decent |
| **Janet** | very good | excellent | excellent (fibers) | weak — niche |
| **LuaJIT (+Fennel)** | partial | excellent, proven (nvim) | coroutines, workable | excellent (Lua) |
| **QuickJS (JS/TS)** | partial | good | native async/await | best there is |
| **Guile** | excellent | historically painful | threads, heavy | decent |
| **ECL (Common Lisp)** | the most Emacs | workable but heavy | threads | good (elisp halo) |
| **WASM components** | none — it's an ABI | great isolation | n/a | n/a |

Notes beyond the table:

- **s7** is the hidden gem: a single-file C Scheme built specifically for
  embedding (it powers the Snd audio ecosystem) with the nicest C FFI of any
  lisp. Kakoune's selection lists can be exposed as native Scheme values in an
  afternoon.
- **Janet** is the dark horse: born to be embedded, and its fiber-based event
  loop is exactly the async substrate wanted for streaming tokens into
  buffers. But it is niche enough that both humans and models write it worse.
- **Guile** is ruled out despite being GNU's official answer; its embedding
  story has burned everyone including guile-emacs itself.
- **WASM** is not an answer to the extension-language question — a live,
  redefine-everything system cannot exist across a WASM boundary — but it is a
  fine *second-tier* plugin ABI later, the way Zed uses it.
- **LuaJIT + Fennel** is the pragmatist's lisp: proven at editor scale by
  Neovim, models are extremely fluent in Lua, and Fennel adds lisp syntax and
  macros on top. The costs: Lua's semantics (no images, weaker introspection)
  cap how Emacs-like the system can feel, and LuaJIT's bus factor is a known
  worry.

### Why not Python — and the two-tier extension story

Python deserves a serious answer: on criteria (4) and on human familiarity it
wins outright, and the ecosystem argument (extensions importing tree-sitter,
numpy, ML libraries) is real. It loses because the interpretation layer's job
description is dominated by the criteria where Python is structurally — not
marginally — weakest:

- **Embedding CPython is a known swamp.** The interpreter assumes it owns the
  process: signals, global state, the GIL, and the eternal "which Python,
  whose venv?" bug class of every Python-embedded tool (vim, GDB, Sublime).
  s7 is a C file compiled in; CPython is a system dependency with a version
  matrix, plus tens of milliseconds of startup in an editor whose clients
  spawn constantly.
- **The GIL collides with the async core (§4.5).** One GIL-holding thread of
  Python-level progress means a single busy plugin stalls all others and the
  editor bridge; marrying asyncio's loop to the core C++ loop is the classic
  two-event-loops problem. Telling case study: Sublime Text — the flagship
  Python-scripted editor — moved plugin execution out of process entirely
  (`plugin_host`). Even Python's biggest editor success went viewer-not-host
  about Python.
- **The Emacs property fails.** Redefinition does not propagate through
  `from x import y` bindings, `importlib.reload` is half-broken, and there is
  no macro system to make keymaps/modes/commands a declarative substrate.
  Emacs config is a program; Python config is a script that calls functions.
  For agents writing extensions live in the running editor, code-as-data is
  the mechanism, not an aesthetic.
- **Capabilities (§4.6) become nearly impossible.** Python is notoriously
  unsandboxable in-process — ambient authority everywhere (`os`, `socket`,
  `ctypes`), and the pysandbox postmortem declared the approach broken by
  design. With s7 or Lua, the world available to an extension is *only what
  the core injects* — the capability model is the environment itself.

The resolution is the project's own principle applied to plugin runtimes:
**viewer-not-host, so Python does not need to be embedded to be first-class.**
The session protocol is language-agnostic; a plugin that wants numpy is an
external process speaking to the FFI over the socket — the phase-0 daemon
pattern, the way Neovim's remote-plugin API admits any language while Lua
stays embedded, and what MCP/ACP already are. This is the **two-tier
extension story**:

- **Tier A (embedded):** the live layer — UI, keymaps, commands, synchronous
  editing logic — in the embedded language, chosen for embeddability,
  liveness, and sandboxability.
- **Tier B (out-of-process):** heavy analysis, ML tooling, agent harnesses —
  any language, speaking the session protocol; Python is the natural citizen
  here.

Python wins every criterion about *who writes the code* and loses every
criterion about *being the code's runtime inside an editor*. The two-tier
answer takes both wins.

### Why the embedded tier can't be replaced by a fatter API

The symmetric question: if Tier B is language-agnostic, why not delete
Tier A and just expand the editor's API until any language suffices? That
experiment has been run — **stock Kakoune is exactly this design** (rich
command/hook/option surface, `%sh{}` as universal FFI, deliberately no
interpreter), and its result is this project's founding observation:
Magit-class extensions never materialized, and kakoune-lsp is heroic and
contorted. Four mechanisms, not one, break at the wire:

1. **Call direction.** An API serves extension-calls-editor; it cannot
   serve *editor-calls-extension synchronously on the hot path* —
   completion filters per keystroke, indentation mid-edit, highlighters
   inside the render pass, text objects during a selection operation.
   Being part of the editor means being callable by it at editing-loop
   speed, not just calling it.
2. **Grain.** Magit renders via thousands of tiny buffer/keymap/property
   calls. In-process that is free; over RPC it is either chatty jank or
   mega-endpoints ("send me a UI description") — a worse display protocol,
   not an extension mechanism.
3. **The shared heap.** Packages composing with packages — advice,
   cross-extension calls, shared state — requires cohabiting one live
   image. External processes are silos, and live redefinition only means
   something for code living in the editor's image; nobody can advise
   another process's internals.
4. **Consistency.** External extensions race buffer state (kakoune-lsp's
   position-drift bugs); in-process synchronous calls see consistent
   snapshots for free.

The natural experiment with a clean readout: Neovim shipped msgpack-RPC
remote plugins in any language (2014); by 2019 the ecosystem had voted for
in-process Lua, and remote plugins are a footnote. And the phase-2 endgame
— the editor's own upper layers written in the extension language — is
definitionally impossible through an external API.

The right framing, then, is not "real extensions plus a service hatch" but
**one API at two grains**: the same primitives projected in-process for s7
(fine-grained, synchronous, hot-path, composable) and over the wire for
everything else (coarse-grained, async, any language — which is also
exactly the projection agents need). Tier B is the better projection for
heavy computation and ecosystem access; Tier A is the projection Kakoune
proved you cannot skip.

### Second pass: sharpened criteria

Design decisions made after the first survey change the rankings:

1. **Capabilities-as-injected-world (§4.6).** The question is no longer "can
   it be sandboxed?" but "is the extension's world *only what the core
   injects*?" Promotes languages with no ambient stdlib authority.
2. **One event loop (§4.5, §6.3).** The core owns the loop; the interpreter
   must yield into it cheaply. Languages bringing their own loop are a
   liability — the two-loops problem killed Python.
3. **The two-tier story deletes "ecosystem" as a Tier-A criterion** —
   ecosystem access comes from Tier B in any language. It also weakens
   LLM-fluency pressure, since agents can write Tier B plugins in Python.

Re-scored:

| Candidate | Live/late-bound | Embed in C++ | Async, one loop | Injected-world capabilities | LLM fluency |
|---|---|---|---|---|---|
| **s7** | excellent | excellent (one C file) | build on continuations | excellent | decent |
| **Janet** | good | excellent (amalgamated C) | **excellent — fibers, loop-agnostic** | excellent | weak |
| **LuaJIT + Fennel** | partial | excellent, proven | good (coroutines) | excellent (env whitelisting idiomatic) | excellent |
| **QuickJS-ng** | partial | good | good (job queue pumps into host loop) | good — bare QuickJS has no ambient I/O | excellent |
| **Tcl** | very good | excellent (born for this) | good (notifier integrates) | **excellent — safe interps built in** | weak-ish |
| **Chibi-Scheme** | good | good | build it | excellent | decent |
| **ECL (CL)** | the most Emacs | heavy | poor | poor (whole CL image) | good |

What moved:

- **Janet is the big riser.** Fibers are exactly the "interpreter yields into
  the core loop" shape needed — no second loop, cooperative by construction —
  and the single-file embed matches s7. Under current criteria Janet arguably
  beats s7 on paper; its losses are the soft ones (niche → weak LLM fluency,
  smaller macro tradition, less soul).
- **Tcl enters, half-seriously.** It was literally designed as an embeddable
  extension language for C tools (Ousterhout, 1988), everything-is-a-command
  mirrors Kakoune's command language, and **safe interpreters are a shipping
  capability model** — required reading for the §4.6 design even if not
  picked. Loses on string-based (not structural) code-as-data, performance,
  and fluency.
- **QuickJS quietly improved:** bare QuickJS has no filesystem, network, or
  timers — the world genuinely is what the core injects — and quickjs-ng
  handles maintenance. Still fails the Emacs property (no macros, module
  bindings resist live redefinition); strongest non-lisp candidate.
- **Lua holds third — the documented pragmatic fallback.** Neovim proves it
  at editor scale, but Neovim's bar was "better than vimscript," not the
  Emacs property: Lua has no images, no structural code-as-data, and advice
  only works where call sites go through a patchable table. Fennel narrows
  the macro gap. Environment whitelisting makes capabilities natural — a
  discipline Neovim itself never applies (plugins get full ambient `os`/`io`).
- **ECL is out for Tier A** — the most Emacs soul in the field, but a whole
  CL image flunks injected-world capabilities and the embedding weight
  contradicts the Kakoune lineage. Phase-2 inspiration (lem) and Tier B.
  **Chibi** remains "s7 with a cleaner standard, slower" — the fallback if
  s7's quirks bite. **Steel** stays parked as the phase-2/Rust candidate.

### Static types and correctness feedback

Strong static typing is attractive for agent-written code: a compiler is
mechanical correctness feedback. The honest scorecard for the front-runners:
**both are dynamically typed with no meaningful static-checking story.** s7
is a pure (fast) interpreter — every error is a runtime error. Janet compiles
to bytecode and `janet -k` gives a compile-only flycheck pass, but it catches
only syntax and macro-expansion errors; there is no type checker.

**Decision: liveness wins.** The live image gives agents a different — and
in-editor, arguably stronger — correctness loop: a type checker says "this
would be wrong if run"; a live system lets the agent run the form and inspect
what actually happened, in the real session, in milliseconds, compounded by
the diagnostics × authorship loop (§6.3). This is why agents write elisp
respectably today: the REPL is the type checker. Static and behavioral
feedback are complements; Kmacs bets on the behavioral side. The bet is
hedged three ways:

1. **Type the boundary, not the language.** Most agent errors happen at the
   API boundary, and the MCP tool-schema projection (§4.2) already requires
   machine-readable schemas for every FFI primitive. So each primitive gets
   one typed signature as the source of truth, generating the MCP schema,
   the docs, and runtime contract checks with structured errors
   (Racket-style contracts at the FFI and plugin interfaces). Core
   architecture regardless of language choice.
2. **Tier B is statically typed whenever wanted** — out-of-process plugins
   in Rust or TypeScript with real compilers.
3. **A designated pivot, if the bet fails.** One candidate is built on
   exactly the "static writing, interpreted running" pattern: QuickJS-ng +
   TypeScript, with types erased and `tsc --noEmit` as an out-of-process
   checker (viewer-not-host: the type checker is an external engine). Its
   unchanged weakness is the Emacs property, which is why it is the pivot
   and not a bake-off entrant: QuickJS+TS maximizes agent-written
   correctness; the lisps maximize agent-live interaction — and the fantasy
   is the latter. (Also noted: Lua has Teal, a weaker TS-analogue; Typed
   Racket is the real typed lisp but far too heavy to embed; SBCL's
   compile-time type inference is the dream and remains unembeddable.)

### Recommendation and decision procedure

A two-horse race: **s7 vs Janet — soul versus async.** Phase 0 is the exact
experiment that decides it: the external daemon is all async plumbing (socket
I/O, event streams, driving kak) — Janet's home turf and s7's weakest flank.

**Decision procedure: build the phase-0 daemon twice, once in s7 and once in
Janet** (a few hundred lines each). Judged on: (a) whether the async layer
feels effortless while the language still feels like the one to live in, and
(b) **quality of mechanical correctness feedback for agent-written code** —
have an agent write a nontrivial chunk of each daemon and compare how far
runtime errors (plus Janet's `-k` pass) actually get it. LuaJIT+Fennel is the
documented pragmatic fallback if both lisps disappoint; QuickJS-ng behind it.

Working default until the bake-off: **s7 Scheme**.

### Verdict: s7 (bake-off complete)

The bake-off ran as specified — both daemons built, identical behavior,
e2e-tested against headless Kakoune; running notes in `phase0/README.md`.
Three rounds:

1. **Basics** (attach, live eval, hooks): parity. Janet ahead on batteries
   (s7 needed ~35 lines of hand-rolled string library); the round's only
   semantic bug was s7's (`eval-string` scope, fixed with `(rootlet)`),
   caught at runtime by the suite.
2. **Concurrent streaming**: Janet passed with ~30 lines of fiber code and
   no host changes; s7's blocking loop failed by construction and forced
   the host to grow a poll() event loop with scheme as callback target —
   which is exactly the phase-1 architecture (§4.5, core owns the loop).
3. **The decider**: a ~60-line `call/cc` task library gave s7 sequential
   fiber ergonomics on that single scheduler — continuations captured in
   one host callback and resumed from later ones work, multiple suspended
   tasks interleave cleanly, suite unchanged.

Round 3 neutralized async as a discriminator: fiber ergonomics are a small
library in s7 on the one scheduler the core wants to own, whereas Janet's
come bundled with a second scheduler that in-process embedding would have
to reconcile. With async off the table, s7's remaining advantages (deepest
liveness and introspection, macro tradition, single-file 0BSD embed, no
scheduler marriage) beat Janet's (batteries, a maintained rather than
homegrown task abstraction). Agent-written-code feedback, for what the
small sample is worth: one semantic error in s7, zero in Janet, all caught
by the e2e suite — not decisive either way.

**Decision: the Kmacs extension language is s7 Scheme.** Janet exits as a
respected runner-up; the phase-0 Janet daemon stays in-tree as the
comparison artifact. The standing costs accepted with s7 — thin batteries
(Kmacs ships its own standard library) and runtime-only correctness
feedback (hedged by the typed FFI boundary) — are recorded above.

---

## 4. AI editing as an architecture input

The stance: **consider AI heavily in architecture decisions without designing
the editor around it.** The AI-native part of Kmacs is the substrate, not a
model integration. Providers and protocols churn; primitives do not — so there
is deliberately no LLM client in the core.

The happy discovery is that **Kakoune's architecture is accidentally AI-native
already**; the fork makes it deliberate. Six commitments, locked in from day 1:

### 4.1 An agent is just another client

The client-server split means an AI agent attaches to the session headlessly,
exactly like a second human would. There is no special "AI integration"
subsystem — the agent gets the same client protocol. Combined with
multicursor-as-primitive, the agent's activity is representable as *its own
selection set*, visible like a pair programmer's cursor. This falls out nearly
free from Kakoune's design and is something Emacs and VS Code have to fake.

**Clients are addressable within a session.** Kakoune's
`evaluate-commands -client <name>` runs commands in another client's
context, and its jumpclient/toolsclient/docsclient conventions already
build on this. Consequence for agents: "show me the validation logic" →
the agent steers the *human's* viewport to the buffer and line
(`kak-show-location` in the phase-1 FFI). Isolation is the session
boundary (§9.6), not the client boundary; whether a given agent may drive
a given client's view is a capability grant (§4.6) — low-stakes display
state, instantly reversible. Two modes fall out: **jump** (agent drives
your client directly) and **follow** (agent moves its own visible
selections; an extension mirrors its location into your client on
demand).

*Delivered, first form (phase 1): presence + steering.* Two halves of
agent-as-client are now real. **Authority**: the MCP bridge can be bound to
a capability profile (`KMACS_PROFILE`), so a tool call runs in that
profile's injected world and an ungranted call is denied — the security
half, resting on the §4.6a confused-deputy fix. **Presence**: an agent
roster (`scm/agents.scm`, pure scheme over the FFI per §5) lets agents
announce identity and status into in-memory session state, shared by every
client and `-p` connection; `kak-agent-goto` steers a client to an agent's
announced location (the human jumping *to* an agent, inverse of
`kak-show-location`), and `:kmacs-agents` is the roster picker. The bridge
announces itself on `initialize`, flips `working`/`idle` around each tool
call, and leaves on exit — so a confined agent is also visible and
steerable.

*Full citizenship (phase 1): the headless agent is a genuine client.* With
`KMACS_CLIENT=1` the bridge attaches a real kakoune client (dummy UI) named
for the agent, so it appears in the **native** client list, takes
`evaluate-commands -client` directly, and its tool calls run in its own
client context — buffer/selection tools operate on the agent's real
viewport (verified: `kak-current-client` returns the agent's name from an
attached tool call, `""` in `-p` mode). The agent client carries no bound
profile, so the trusted reply-writing still works while confinement stays
with the `kak-eval-capability` wrapper: a genuine, addressable client that
is *also* confined — the two properties compose. Both §4.1 modes now exist:
**jump** (`kak-show-location`, an agent driving a human) and **follow**
(`kak-agent-sync` publishes the agent's live buffer:cursor from its own
context into the roster; `kak-agent-goto` mirrors it into a human's client).
Follow is now **continuous**: `kak-agent-autosync` installs a window-scoped
`NormalIdle` hook so the agent republishes its cursor on every idle — the
roster location tracks the agent in real time, so a human jumping to it lands
where the agent actually is. The bridge installs it automatically when
attached as a client.

### 4.2 One API surface, two consumers

The FFI designed for the extension language **is** the tool schema for models.
If `buffer-text`, `set-selections`, `apply-edit`, `query-lsp` are clean,
introspectable primitives for Scheme, then exposing them as MCP-style tools to
a model is a codegen exercise, not a project. The "context problem" (what can
the model see?) and the extensibility problem become the same problem. Design
the API once, with both callers in mind.

### 4.3 Transactional edits with authorship

The undo history is built as named, atomic transactions tagged with their
author — this client, that plugin, agent X — from the first commit.
Multi-file atomic edits ("apply this refactor as one undoable unit") are what
agents need; authorship metadata is what makes agent edits reviewable and
selectively revertible. Retrofitting authorship into an undo system is
miserable; adding it on day 1 is a struct field.

*Delivered, first form (phase 1).* Kakoune already version-stamps buffers
(`timestamp()` = change count) and records structured deltas
(`changes_since`) — the delta substrate this design assumed. The transaction
layer adds what agents need on top: `(kak-apply-transaction author
base-version edits)` applies a list of range edits as **one undoable group**
tagged with its **author**, and `(kak-transactions since-version)` returns
the authored log for a buffer — `(author base result deltas)` — which is
simultaneously the authorship/undo trail, the `didChange` stream for §7.1,
and the write-ahead journal for §7.5. All three primitives project to MCP,
so an agent edits through the same versioned, authored, atomic path a plugin
does (§4.2).

*Also delivered: cross-file atomicity.* `(kak-apply-changeset author entries)`
composes per-buffer edits into an all-or-nothing changeset (§9.2, the cross-
repo-rename payoff): every entry's base version is validated *before* any edit
is applied, so a single stale part rejects the whole changeset with nothing
changed, and an exception mid-apply rolls back the buffers already touched
(`buffer.undo`). Kakoune's undo is per-buffer, so this composes buffer-level
undo groups into a changeset rather than one cross-buffer undo unit — but the
atomicity guarantee agents need for multi-file refactors holds, and every part
is logged under one shared changeset id (the log tuple is now `(author base
result changeset deltas)`).

*Also delivered: a complete log — interactive edits included.* The authored log
is no longer only API edits. Kakoune version-stamps every buffer change whatever
its source, so rather than fire a hook on every keystroke, `(kak-transactions
since-version)` **derives** the non-transaction edits: any version span not
claimed by an authored transaction is recovered from the buffer's native change
stream and labelled `interactive`, producing a gapless log (each authored span's
`result` is the next span's `base`) that cannot double-count because the
interactive spans are exactly the log's complement. The `didChange` stream and
§7.5 journal now miss no edit — human keystrokes, the multicursor primitive, and
authored transactions all appear, each carrying its author. `(kak-author-stats)`
aggregates the log per author, and the §4.1 roster reads it to show who is
actually working, backed by the change record rather than self-reported status
(§8.4).

### 4.4 Proposal states, not just edits

The winning interaction pattern is "agent proposes, human accepts" — ghost
text, diff previews. Architecturally that wants two things: virtual/overlay
text in the display pipeline (Kakoune's highlighters get partway), and **cheap
buffer forking** — the agent edits a *fork* of the buffer, the editor diffs
it, and merge happens on accept. A persistent rope (structural sharing) makes
forking O(1) and this whole feature class cheap. This is the one place Kmacs
deviates from Kakoune's internals early.

*Delivered, first form (phase 1): range-shaped proposals.* "Highlighters get
partway" turned out to be all the way for this class: kakoune's stock
`replace-ranges` highlighter is virtual text, so a **proposal is a
not-yet-applied authored edit** — `(kak-propose author range text)` renders
ghost text in the display pipeline (verified: on screen in a real draw,
absent from the buffer) and the edit becomes real only through the §4.3
transaction layer. That reuse is the design working as one system: accept
carries the proposal's author and base version, so a proposal against a
buffer that moved **rebases** through the intervening edits, and one whose
target text changed underneath is **rejected with the ghost kept** for the
human to reconsider. Reject clears the ghost; nothing ever touched the
buffer. The trust story completes the picture: proposing never mutates a
buffer, so after an injection audit of the ghost-paint path (every
confined-caller value reaching `kak-exec` made inert — verified with a
hostile proposal whose text is crafted command syntax), `kak-propose` and
`kak-proposal-reject` are granted to the **readonly** profile. An
observation-only agent can suggest and withdraw; only accept — the moment
an edit actually happens — requires edit trust. **Several proposals coexist
in one buffer** — the agent proposes a batch of edits, each a separate ghost,
accepted or rejected individually by id or all together; they share one
range-specs option stamped at their common base, so kakoune forward-maps
every ghost through later edits (including an accepted sibling's), and
accept-all applies bottom-up so earlier edits never shift later ones. Scope
honesty: simultaneous proposals assume a shared buffer version (a batch, no
intervening keystrokes); multi-line text ghosts as first-line + `…` while the
full text applies; the persistent-rope fork for whole-buffer proposals
remains v2's deviation.

### 4.5 Async in the core, not bolted on

Kakoune's synchronous `%sh{}` model is the anti-pattern. The core event loop
treats "long-running job streaming results into the editor" as a primitive —
serving LSP, grep, and token streaming identically. This requirement also
weighs on the extension language choice (§3, criterion 3).

### 4.6a Implementation note: how injection actually works in s7

Phase 1 revealed a precision the "world is what you inject" claim needed.
s7 environments chain to `(rootlet)`, so an isolated environment does not
automatically hide ambient authority — isolation is achieved by
*shadowing* dangerous names with denial stubs in the capability
environment, on top of a safe pure base plus the granted primitives. The
load-bearing fact is that the dangerous surface is **small and
enumerable** (unlike Python): the reflection escapes (`rootlet`,
`curlet`, `symbol->value`, `funclet`, …) and eval/load are the airtight
core that must be denied so code cannot rebuild authority, and file/
process I/O is a best-effort denylist. Deny those and a profile can call
only its granted primitives plus pure computation — verified by driving
file-IO, `system`, reflection, and rootlet escapes through a `readonly`
profile and confirming all are blocked with no side effects. This is the
concrete cash value of choosing an embeddable lisp over Python for §3
criterion 4.

*Correction — the denylist had the wrong polarity (found and fixed in phase
1).* Denying "known dangerous names" is airtight for s7's own built-ins,
but the surface is not only built-ins: every **extension** defines rootlet
procedures (`git-run`, `git-status-entries`, the `kmacs--*` internals),
and s7 runs a closure in its *definition* environment. So confined code
that merely names such a helper is a **confused deputy** — `(git-run
"status; rm -rf ~")` reaches the real `kak-capture` through `git-run`'s
rootlet closure, fully escaping a `readonly` profile. A denylist can never
keep up, because the dangerous set grows with every extension loaded. The
fix inverts the polarity to match the model's actual promise ("the world is
only what you inject"): the capability environment shadows the **complement
of the allowlist** — every rootlet *procedure* (and macro) not in the safe
base and not granted gets a denial stub. Syntactic keywords are not
procedures, so control flow is untouched; safe-base and granted names are
bound explicitly and skipped. The airtight built-in denials remain as
defense in depth and to cover the few dangerous *non*-procedures (e.g.
`*load-path*`). Regression-tested: `git-run` under `readonly` is denied and
cannot shell out, while `if`/`map`/arithmetic and granted primitives still
work. The lesson generalizes: with ambient-by-default globals, isolation
must enumerate what is *allowed*, never what is *forbidden*.

### 4.6 Capabilities, because plugins and agents share the API

If one API serves both plugins and agents, one permission model covers both:
"this agent may edit buffers in this project but not run shell commands."
Cheap to design in now, near-impossible to retrofit honestly.

### 4.7 Harness integration: the TUI question

Most agent harnesses today are TUIs (Claude Code and friends). The agent
itself attaches to Kmacs as a client through the tool surface (§4.1–4.2), but
the human still needs the harness's conversation UI somewhere. The plan is
tiered, and it surfaces a principle worth naming:

> **Viewer, not host: Kmacs never embeds engines; it views them over a
> protocol.** Window management → tmux/kitty/WM. Agent loop → ACP. Terminal
> emulation → an external emulator. The core owns semantic editing state and
> renders other systems' state; it does not absorb their state machines.

**Tier 1 (day 1): delegate the TUI, exactly like windowing.** The harness runs
in a sibling pane via the window provider. Kmacs ships the glue: an
`:agent-attach` command that spawns the harness with the session socket
exported into its environment, and a bridge binary (`kmacs-mcp`) that speaks
MCP on one side and the session protocol on the other — §4.2 made concrete.
Any MCP-speaking harness works; its edits appear live with authorship and its
own visible selection set. Cost: loose coupling (focus management,
file-reference jumping need per-terminal glue; OSC hyperlinks get partway).

**Tier 2 (destination): stop viewing the TUI — replace it.** A harness TUI is
itself just a client of an agent loop, and that loop is separately
addressable: headless modes, agent SDKs, and increasingly **ACP (Agent Client
Protocol)** — the Zed-initiated protocol for "editor is the UI, agent is a
server" (Claude Code has an ACP adapter; Gemini CLI speaks it natively).
Tier 2 is an ACP client written in the extension language: conversation
renders in a buffer, streaming arrives through the async core (§4.5),
permission requests surface through the capability model (§4.6), proposed
edits land as buffer forks with diff preview (§4.4). The chat is then just a
buffer — every editing primitive works on it, because it is text. This is the
Magit test applied to AI: an interpreter layer good enough to build Magit is
good enough to build the harness UI itself.

The two tiers are symmetric and compose: the MCP server is *the agent calling
into the editor*; the ACP client is *the editor calling into the agent*. Same
session, both directions.

**Tier 3: terminal viewing — viewer, not host.** For arbitrary TUIs (and
harnesses that never grow a protocol), Kmacs does not embed a terminal
emulator; a plugin *views* one. The emulation state lives in an external
process that owns the PTY: **tmux control mode** (`tmux -CC`) is literally a
protocol for being a tmux viewer — it is how iTerm2 does native tmux
integration — and for users outside tmux, the plugin spawns a small headless
mux daemon wrapping libvterm. Kmacs likely never writes an emulator at all.

Two sub-cases with different fits:

- **Scrollback-as-text** (builds, logs, agent transcripts): append-only text
  in a buffer — the comint model, not the vterm model. Fits perfectly; nearly
  free once async streaming (§4.5) exists, and all editing primitives apply.
- **Live full-screen TUIs**: a cell grid that redraws constantly. The buffer
  is a read-only mirror plus a key-forwarding mode when focused. Still pays
  rent (selecting and yanking out of a running TUI with structural selections
  is genuinely useful), but it is a viewer, not a home — fine at TUI refresh
  rates, not a place to live inside vim all day.

The terminal viewer is thereby not a feature but a **test of the primitive
set**: it needs only overlay/virtual text with display attributes (§4.4),
async streaming (§4.5), a "grab keys and route to a plugin" primitive (needed
anyway for transient menus), and capabilities gating that key-grab (§4.6). If
those four cannot support a terminal viewer as a plain plugin, they are not
rich enough for Magit-class extensions either.

---

## 5. The provider boundary: what is core, what is delegated

Kakoune's provider pattern (windows/panes belong to tmux, not the editor) and
the viewer-not-host principle (§4.7) raise the question of how far delegation
goes. The tempting maximal version: delegate *buffer switching* too — one
buffer per tmux window, switching buffers is switching windows, the buffer
list is `choose-tree`. It has real charm (with agents as clients, the tmux
tree becomes a live map of who is looking at what), but it breaks in three
places:

1. **Buffers are semantic, windows are presentational.** A window is an
   arrangement of screen cells — a domain tmux genuinely owns. A buffer
   carries undo history, selections, hooks, buffer-local options, LSP
   association, and authorship-tagged transactions. Tmux has no opinion about
   undo trees, so the editor would own all that state anyway while pretending
   the provider does.
2. **The buffer↔view binding changes at editing speed.** Goto-definition,
   jumplist motion, and grep-result hopping rebind what a client shows many
   times a minute, synchronously, and scripts do it constantly. Window
   switching changes *where you look*; buffer switching changes *what this
   spot shows*. Different operation, wrong provider — and an async detour on
   the hottest path in editing.
3. **The headless agent kills it outright.** An agent attached to the session
   editing ten files needs ten buffers and zero terminals. If buffer
   existence or switching depends on a windowing provider, the
   agent-as-client model (§4.1) breaks for any client with no screen.

The third objection generalizes into the litmus test for every such decision:

> **The headless test: does a headless client with no terminal attached still
> need this object?** Yes → core semantic state, Kmacs owns it (buffers,
> selections, transactions, hooks). No → presentation, delegate it (windows,
> panes, pickers, terminal grids).

The test re-derives every call made so far, including viewer-not-host.

What survives of the idea — and is adopted:

- **Delegate the switching UI, not the buffers.** The buffer list, jumplist
  browser, and grep-results picker need no native menu widget in core. The
  FFI exposes the lists; providers render the chooser (fzf in a tmux popup,
  `choose-tree`-style menus, rofi). Kakoune's fzf plugins prove the pattern.
  The switch itself remains a core primitive (`buffer-switch`) that works
  identically for a human picking from fzf and an agent calling the API.
- **Publish editor state to providers — integration, not delegation.** Tmux
  window titles reflecting each client's current buffer, status-line
  integration: the provider reflects editor state without owning it.

---

## 6. Language intelligence (LSP)

The goal: LSP support that is good, smooth, and powerful, fits the
philosophy, and is designed with AI agents in mind — not around them.

### 6.1 LSP already embodies viewer-not-host

The language server owns the engine (parsing, indexing, semantic state); the
editor is a client over a protocol. LSP was designed editor-agnostic out of
necessity, but the result is exactly the §4.7 principle. Kmacs never writes
an indexer; it views language servers. The only real design question is
**where the client-side plumbing lives**: core C++ or the extension language.

Prior art: Helix bakes the client into core (smooth, but protocol churn lives
in core forever). kakoune-lsp bolts it on externally, and its contortions —
no synchronous queries, options abused as a data channel, string-escaping
hell — are precisely the `%sh{}` pain this project exists to fix; treat it as
phase-0 prior art. **Emacs's eglot is the model to steal**: the entire client
is elisp on top of general-purpose primitives, and it is good.

### 6.2 Mechanism in core, policy in the extension language

The Emacs pattern, applied: hot paths are core mechanisms — JSON-RPC framing,
async transport, UTF-16 position conversion, completion candidate filtering.
Everything with an opinion is extension code, redefinable live — which
servers to run, when to trigger completion, how to render diagnostics, code
action flows. This is how "deeply hackable" and "smooth" coexist.

What the client needs from core is nothing LSP-specific:

- **Structured change deltas** — §4.3 transactions provide these for free;
  `didChange` falls straight out of the transaction log, no rediffing.
- **Async subprocess streams** (§4.5) for the server connection.
- **Overlays/virtual text** (§4.4) for diagnostics underlines and inlay hints.
- **The picker interface** (§5) for references and symbol lists.

For the third time — after Magit-class UIs and the terminal viewer — a hard
feature reduces to a test of the same primitive set. That convergence is the
strongest evidence yet that the core API is shaped right.

*Delivered, first form (phase 1): the client spine, split exactly as this
section prescribes.* Core owns the transport: `kak-lsp-spawn` runs the server
as a persistent coprocess (§8.5 fix 1) with replies arriving on the editor's
own event loop (§8.3), `kak-lsp-send` frames JSON-RPC, and JSON converts to
s7 data directly — objects are alists, arrays vectors, `null` is `'null`
(kakoune's own json.cc lacks null/floats, which real traffic uses).
Everything with an opinion is `scm/lsp.scm`, redefinable live: the
initialize/initialized state machine, request/response correlation with
continuation callbacks, per-uri diagnostic state, full-text `didOpen`/
`didChange` stamped with the live `kak-buffer-version`, definition jumps,
polite shutdown, and the `:lsp-*` command surface. Verified against a real
JSON-RPC server process end to end (phase1 test 34).

*Also delivered: incremental `didChange` — the first bullet above, kept
literally.* The coordinate-only transaction log cannot feed LSP inserts
(they need the inserted *text*), so the §7.5 journal choke point gained a
second consumer: a per-buffer **edit ring** of content-carrying records
(`kak-track-edits` / `kak-edits-since`), aligned 1:1 with the buffer's
version stamps. Each record is already in apply-order coordinates — exactly
LSP's `contentChanges` semantics — so the mapping to events is positional,
no rediffing. Continuity is self-checking: anything that bypasses the funnel
(a reload) or misaligns the ring answers `'gap`, and the client falls back
to one full-text sync and re-anchors — **wrong deltas are impossible by
construction; at worst the answer is "resync"**. Proven end to end: the fake
server *applies* the incremental events to its own stored document, and the
reconstruction is byte-identical to the buffer through a multi-line insert,
an interactive multicursor edit, and a cross-line replace (phase1 test 34b).
Scope honesty: positions are byte offsets (right for ASCII and for a
`positionEncoding: utf-8` negotiation; UTF-16 conversion for legacy servers
is the next layer), along with completion.

*Also delivered: in-buffer diagnostics, riding stock machinery.* No overlay
system was needed for this layer: `publishDiagnostics` paints a
`range-specs` option and the stock `ranges` highlighter renders it with
severity faces (`LspError`/`LspWarning`/`LspInfo`). The convergence pays
again: because this client stamps `didChange` with `kak-buffer-version`
(== the buffer timestamp), a server's `publishDiagnostics.version` **is** a
kakoune timestamp — so kakoune's own range forward-mapping keeps lagged
diagnostics glued to the text they were computed against while the human
keeps typing, the §8.1 transform reused for free. `:lsp-diag-info` echoes
the cursor line's messages. (Ghost/virtual text now exists too — see §4.4's
proposal layer, built on the stock `replace-ranges` highlighter — so LSP
inlay hints are a straightforward follow-on; true overlays for what neither
`ranges` nor `replace-ranges` can express remain future work.)

*Also delivered: references through the picker, and hover.* The fourth
bullet above ("the picker interface (§5) for references"), cashed:
`:lsp-references` normalizes the server's locations and presents them in
the same picker primitive the workspace switcher and Magit-class UIs use —
select to jump. `:lsp-hover` shows the server's hover text in an info box
(contents normalized across the string / `{kind,value}` / array shapes the
spec allows). `:lsp-symbol <query>` is project-wide symbol search — the
query agents reach for constantly — normalized to `(name path line col)` and
jumped to from the picker. All three are the established
request/correlate/surface pattern in scheme.

*Also delivered: completion* — the §6.2 bullet "completion candidate
filtering" stays in core exactly as written, because kakoune's own
insert-completion machinery does it: the client declares a
`completions`-typed option, adds it to the buffer's completer chain, and
paints it when the server answers; kakoune filters, ranks, and shows the
menu. The option header carries `line.col@version` — and kakoune itself
validates that stamp against the buffer's change stream before showing
anything, so a stale server reply drops itself and typing ahead of a
pending reply narrows the menu rather than corrupting it: the fourth payoff
of version = timestamp. An `InsertIdle` hook (scheme, three lines) triggers
requests whenever the buffer's filetype has a live server. Verified with
real key events through the json UI: type, idle, menu option painted, no
explicit call anywhere.

*Also delivered: code actions* (§6.3.4's "code actions … through the same
transactional path"). `:lsp-code-action` requests `textDocument/codeAction`
over the cursor range with the buffer's stored diagnostics as context,
offers the returned actions in the §5 picker, and — on select — lands the
action's `WorkspaceEdit` through the very same `kak-apply-changeset` path as
rename (authored `"code-action"`, atomic, revertible). Quickfixes and
refactors are agent-and-human edits like any other. Verified against a real
server (phase1 test 36b). Command-form actions send `workspace/executeCommand`,
and the server's follow-up **`workspace/applyEdit`** request is applied through
the same changeset path (authored `"lsp-server"`) and acked `{applied}` —
server-initiated edits are reviewable, revertible transactions too (phase1
test 36c). §6.3.4's "code actions … through the same transactional path" now
holds for both action encodings and for server-driven edits.

*Also delivered: positionEncoding negotiation* (the "negotiation first" half
of the UTF-16 story). Initialize offers `general.positionEncodings:
["utf-8", "utf-16"]`; our columns are byte offsets, so when the server picks
**utf-8** — the LSP 3.17 modern default (rust-analyzer, clangd, gopls,
recent pyright) — every position is correct with zero conversion, and the
negotiated encoding is stored (`kak-lsp-encoding`). A legacy server that
falls back to utf-16 gets per-line byte↔utf-16 conversion (`kak-utf16-column`
/ `kak-byte-column`, core per-byte work per §8.4) on the functional paths —
outgoing cursor requests and incoming edits — so non-ASCII lines are correct
there too. Verified (phase1 tests 34, 36d): the server selects utf-8; and
against a utf-16-forced server a cursor at byte column 6 on a non-ASCII line
goes out as utf-16 column 5 and an incoming edit at utf-16 column 5 lands at
byte column 6. Jump/diagnostic *display* columns stay byte-based (cosmetic,
converges for ASCII).

### 6.3 Designed with agents in mind

The headless test says agents emphatically need LSP — and today's editors
fail it everywhere: an agent re-runs `tsc --noEmit` in a subprocess while the
editor holds the same diagnostics live in memory, unreachable. The agent and
the editor each maintain a private, redundant picture of the code. This
architecture deletes that failure mode:

1. **LSP is a session-level service, not a client feature.** The client
   attaches to the session, so the human and every agent share one server
   instance, one cache, one diagnostics state. The editor is the natural
   multiplexer that single-client-ish LSP servers need anyway.
2. **LSP results land in queryable session state — and become agent tools
   for free.** §4.2 paying out: if diagnostics, definitions, references, and
   hover live in introspectable editor state rather than inside a plugin's UI
   code, then `lsp-diagnostics`, `lsp-references`, `lsp-rename` are
   automatically part of the FFI, and therefore automatically MCP tools.
   Agents get semantic navigation — real references, not grep — at zero
   marginal design cost.
3. **Diagnostics × authorship = the verification loop.** Transactions are
   authorship-tagged (§4.3); diagnostics arrive per-change. Cross them and
   "your last transaction introduced three new errors in two files" is a
   structured event an agent can subscribe to — the edit→check→fix loop
   agents currently cobble together with shell commands, native to the
   editor. Likely the single biggest AI win in the design.
4. **Capabilities split reads from writes.** Hover, references, and
   diagnostics are read-only — granted cheaply. Code actions, rename, and
   `executeCommand` mutate, so they go through the same transactional,
   capability-gated path as any agent edit (§4.6): an LSP-powered rename by
   an agent is reviewable and revertible like any other authored transaction.
5. **Priority lanes in the async core.** An agent grinding through fifty
   references queries must not starve the human's completion popup:
   interactive-client requests outrank batch/agent requests in the
   scheduler. Cheap to design in now, ugly to retrofit.

### 6.4 LSP × multi-repo workspaces

The §9.5 workspace model is already wire-aligned: `workspaceFolders` is
LSP's native multi-root shape, and our roots list feeds it without
translation. The rest is four decisions:

1. **Instance topology is per-server policy.** Multi-root support in the
   wild is wildly inconsistent (gopls and rust-analyzer mostly yes;
   tsserver and clangd effectively per-project). The session-service
   supervisor offers both shapes — one multi-root instance or one
   instance per root — and `lsp.scm` picks per server (§6.2 split: messy
   per-server knowledge lives in redefinable scheme). Mid-session root
   changes map to `didChangeWorkspaceFolders` where supported, restart
   where not.
2. **The session layer aggregates what LSP can't federate.** No server
   answers queries across another server's repo. Workspace-wide
   references/symbols are a session-level fan-out-and-merge across
   instances, tagged by (root, server), landing in the same queryable
   state as everything else — one picker for humans, one tool call for
   agents.
3. **Cross-repo linkage is workspace-metadata-driven.** Servers resolve
   inter-repo references only if the build layer is wired (`go.work`,
   cargo path overrides, tsconfig paths). That wiring is workspace
   knowledge: provider metadata declares the links, `lsp.scm` generates
   or points servers at the overrides. The editor configures the
   toolchains' existing cross-repo semantics rather than inventing its
   own.
4. **Resource multiplication is the real operational problem.** N
   workspaces × M servers is the RAM apocalypse agent fleets already hit.
   Levers, all policy-side: lazy start (server starts when a root has
   open buffers or agent activity), idle shutdown, §6.3 priority lanes so
   background workspaces' indexing never starves the foreground, and
   per-service metering exposed through the FFI for supervision
   dashboards.

The composite payoff: **cross-repo rename as one changeset.** LSP rename
is per-server; the editor fans out to each instance and lands all edits
as a single workspace-scoped transaction (§9.2) — atomic, reviewable,
revertible cross-repo refactoring composed entirely from committed
pieces. The atomic-changeset half of this is delivered:
`(kak-apply-changeset …)` (§4.3) applies a multi-buffer edit all-or-nothing
across buffers, so once the LSP fan-out produces the per-file edit lists,
landing them as one changeset is a call, not a project.

*Delivered, first form (phase 1): rename lands as one changeset.*
`:lsp-rename <name>` requests `textDocument/rename`, normalizes the returned
WorkspaceEdit (both `documentChanges` and `changes` encodings — LSP TextEdit
ranges are already the transaction edit shape, 0-based end-exclusive, no
translation), opens each affected file, and applies the whole thing through
`kak-apply-changeset` authored `"lsp-rename"`. It is therefore one
all-or-nothing unit sharing a single changeset id in the log — reviewable
and revertible exactly like an agent's changeset, §6.3.4's "same
transactional path" made literal. Verified against a real server process
(phase1 test 36): a rename spanning two files lands atomically in both,
recorded as one authored `cs-N` changeset. Per-file staleness checks wait on
`documentChanges` versions (v1 applies unchecked — atomicity and rollback
still hold).

*Delivered, first form (phase 1): multi-instance fan-out* (§6.4 point 2, "the
session layer aggregates what LSP can't federate"). A filetype can have
several server instances (one per workspace root); the client tracks them all
(`kmacs--lsp-instances`), and a workspace-wide query — `workspace/symbol` —
**scatters to every instance and gathers into one merged, de-duplicated
result** (`kmacs--lsp-fanout`), presented in a single picker. No server
answers across another's repo, so the aggregation is the editor's job, done
here. Verified (phase1 test 36e): two instances for one filetype, a symbol
query merged from both. File-specific requests still use the primary instance;
routing each to the instance owning its root is the remaining multi-root
refinement.

---

## 7. Retrofit radar

AI and LSP are the two domains this design already treats as day-1 concerns
that legacy editors had to bolt on post-design. This section is the
systematic sweep for the *rest* of that category: everything major editors
retrofitted painfully, checked against this design, so nothing lands here by
accident. Items already covered elsewhere (async → §4.5, plugin security →
§4.6, package UIs → §5 pickers) are omitted.

### 7.1 Structural syntax — the biggest catch

Regex highlighting was every editor's original sin; tree-sitter retrofits
(Neovim core, Emacs 29) took years and still sit awkwardly beside the old
engines. Kmacs treats **incremental parsing as a session-level service**,
exactly parallel to §6: tree-sitter is viewer-not-host-compatible (a library
with no loop of its own), its incremental reparse consumes the same
structured deltas that transactions (§4.3) already produce for `didChange`,
and its trees land in queryable session state — so structural queries become
agent tools for free, like LSP results do. The special prize is
Kakoune-native: **selections × syntax trees = structural multi-selection**
("select all arguments of this call", "every function body in the buffer")
— the editing-model payoff that regex-based object selection only
approximates. The §6 pattern (server/library owns the engine, session owns
shared state, extension language owns policy) generalizes verbatim to DAP
and any future `*-server` protocol; that pattern is now load-bearing enough
to name: **session services**.

*Delivered, first form (phase 1):* tree-sitter v0.25.9 is vendored and
compiled into the binary as an in-process library service (per §8.2), the
runtime amalgamation and the C grammar built as C objects on the s7 pattern.
The FFI exposes `(kak-ts-languages)`, `(kak-ts-parse lang)`,
`(kak-ts-query lang query)` — the queryable syntax tree as a structural
search surface — and the special prize, `(kak-ts-select lang query)`:
**selections × syntax trees**, verified end to end ("select every function
body", "select all parameters"). Each carries a `kak-defsig` signature, so
the structural-query tools project into the MCP schema for agents *for free*,
exactly as this section predicted. tree-sitter columns are byte offsets and
kakoune indexes columns in bytes, so node points map directly (the §7.2
typed-position boundary made concrete); the exclusive node end maps to
kakoune's inclusive cursor via a codepoint-correct `char_prev`. One honest
scope cut remains on the query/select/text-object primitives: they **full-
reparse on each call** — acceptable because they are one-shot user actions,
not the render path. **Highlighting, which is the render path, reparses
incrementally** (§8.4): the highlighter caches its tree and, on change,
computes the exact changed span as the region between the longest common
prefix and suffix of the previously parsed text and the current text, applies
it as a single `ts_tree_edit`, and lets `ts_parser_parse` reuse every subtree
outside the span. Deriving the edit from old-vs-new text rather than replaying
the transaction deltas (which record coordinates but not inserted content)
makes it correct for *any* edit source — transaction, keystroke, paste — and
the descriptor is exact by construction, so a bad edit can never corrupt
reuse. Verified by equivalence: after a live edit, the incrementally-reparsed
highlighting is byte-identical to a full parse of the same final text. (The
transaction deltas still enable a future O(edit-size) refinement that skips
even the prefix/suffix scan; the diff form is the safe first delivery.)
Highlighting was the ambitious half — grafting into kakoune's C++
`Highlighter` render pipeline under the §8.4 hot-path budget; structural
selection was delivered first as the lower-risk, founding-thesis payoff.

*Phase 2 refinement:* exact transaction deltas now remove the per-delta source
copy from incremental replay. All edits in one transaction are applied to the
tree in descending original coordinates, their cached source is rebuilt once,
their original points are collected in one forward source pass, and multiline
replacement end points are derived directly from inserted bytes.
Observable counters and fresh-parse equivalence tests cover the optimization.
Phase 2 also memoizes rendered highlight spans by buffer version and live query
configuration. Repainting unchanged state therefore performs neither a parse
nor a query traversal; edits and configuration replacement invalidate the
memoized neutral spans, verified by native query-execution accounting.
The core now also preserves tree-sitter's own `TSRange` comparison between the
edited old tree and its replacement, stamped with the full cached-to-current
version interval. That gives partial highlight invalidation an authoritative
syntactic damage surface instead of reconstructing one from display state.

*Also delivered: structural text objects.* `(kak-ts-expand)` /
`(kak-ts-children)` / `(kak-ts-node-at)` make the tree an *interactive*
editing surface: expand grows each selection to the smallest containing
named node and climbs to the named ancestor when the selection already
covers a node exactly, so repeated invocations walk expression → statement
→ block → function. The split follows §8.4 to the letter — per-node work in
core primitives, policy in a stock extension (`ts-objects.scm`) that routes
filetypes to grammars so the interactive commands (`:ts-expand`,
`:ts-select`) infer the grammar from the buffer.

*Also delivered: highlighting — the render-pipeline graft, and §8.4 became
law rather than aspiration.* A `tree-sitter` highlighter type in kakoune's
registry consumes the cached tree synchronously inside the render pass
(§8.2's whole argument for in-process); scheme configures it —
`(kak-ts-set-highlighting lang query capture=face-map)`, query compiled at
registration so authors get structured errors, not render-time surprises —
and zero scheme executes while drawing. The tree caches per highlighter and
reparses only when buffer content changes; the query cursor is scoped to
the displayed range. Two verification notes worth recording: (1) *live
restyling holds* — replacing the registered query at the REPL restyles the
next draw, extending the live/late-bound bar to the render pipeline; (2)
the first version of the highlighting test passed *spuriously*, because the
test server loaded kakoune's stock rc and its regex highlighters styled the
same faces — the test now runs on a `-n` server where every styled atom is
attributable to the tree-sitter highlighter alone. A reminder that §7.1's
"sits awkwardly beside the old engine" warning applies to test isolation
too: both engines coexist by design (the regex highlighters still work),
so proof of the new one requires silencing the old.

### 7.2 Unicode discipline — the silent killer

Grapheme clusters, CJK width, bidi, emoji: terminal editors suffer
retrofitted half-fixes forever (Kakoune has open bidi issues; the UTF-16
madness already surfaced in §6). The cheap day-1 decision: **positions are
typed, never bare integers** — byte offset, codepoint, grapheme, and
UTF-16-code-unit (LSP's poison) are distinct types in the FFI with explicit
conversions in core. Buffers store bytes with an explicit encoding layer;
display measures graphemes. Retrofitting position types into a shipped API
is close to impossible; declaring them in the typed signatures (§3) is a
day-1 line item.

### 7.3 Remote sessions — client-server's unfinished promise

VS Code Remote is arguably *the* feature that won it the decade, and it was
a retrofit; TRAMP is Emacs's heroic hack. Kakoune's client-server stops at
the local unix socket. Kmacs commits only to this: **the client↔session
protocol is transport-agnostic** (works over an SSH-tunneled stream, no
shared-filesystem assumptions like phase 0's fifo, latency-conscious
framing). Then "the session runs on the server, clients attach from
anywhere" — including headless agents attaching from other machines — is
deployment, not architecture.

*First step delivered (phase 1): the reply channel is transport-agnostic.*
The early bridge got results back over a shared-filesystem temp file with a
`.done` sentinel and a polling loop — exactly the phase-0 fifo assumption
this section warns against. `(kak-reply-send address data)` replaces it with
a genuine stream: the client listens, the session connects back and writes,
the read blocks until complete (no polling, no half-written race). Crucially
`address` is a unix socket path *or* `host:port`, so the same primitive
carries a reply to a local client or across a TCP/SSH-tunneled link — the
transport-agnostic reply this section commits to, made concrete for the one
direction (session→client) the agent bridge needed first. It is trusted
infrastructure: no `kak-defsig` (not a projected tool), and the §4.6a sweep
denies it to every capability profile, so only trusted outer programs can
open a socket. The remaining protocol work is framing and the client→session
direction; the reply half is proven, including a 100 KB payload streaming
back intact.

### 7.4 Collaboration is the same problem as agents

Real-time collab was bolted onto every editor (LiveShare) except the ones
built around it (Zed). Kmacs is already structurally multi-author: several
clients, human and agent, concurrently editing one session with
authorship-tagged transactions (§4.3). The day-1 commitment is modest:
**keep the transaction log ordered, replayable, and author-attributed** —
an op-based history. Cross-machine sync (CRDTs or otherwise) stays out of
scope until someone wants it, but it becomes an engineering problem on top
of the log, not a rearchitecture. Agent coexistence already paid for the
hard part.

### 7.5 Crash recovery is a free consequence — take it

Swap files and undo-persistence were retrofits everywhere. A transaction
log (§4.3) *is* a write-ahead log: journal it, and crash recovery,
persistent undo across sessions, and "replay what agent X did yesterday"
are one feature. Day-1 cost: journaling designed into the transaction
format rather than around it.

*Delivered, first form (phase 1): crash recovery.* A hook at the buffer's
single mutation choke point (`do_insert`/`do_erase` — where keystrokes, API
transactions, and undo/redo all funnel) appends every edit to a per-buffer
write-ahead file as it happens: a snapshot record when a buffer is first
seen, one record per mutation after, flushed per record; `reload()` — the
one path outside the funnel — re-baselines with a fresh snapshot. Records
carry authorship whenever the transaction layer is the writer, so the WAL is
the §4.3 authored log, persisted — human-readable, replayable, per session.
`(kak-journal-enable)` turns it on; `(kak-journal-recover wal-path)` replays
a WAL **through kakoune's own buffer machinery** (a real, unregistered
Buffer, applied below `insert`/`erase` coordinate re-normalization at the
raw level records are captured at), so recovery is byte-identical to the
in-memory buffer at the moment of the crash by construction — verified
against a SIGKILLed server from a different session, undo records included.
Stock commands `:journal-enable` / `:journal-recover` (journal.scm) are the
human surface; recovery lands in a scratch buffer, never touching the file.
Scope honesty: records are fflush()ed, not fsync()ed — the journal survives
an editor crash, not an OS crash (per-keystroke fsync fails the §8.4
budget); file-backed buffers only; persistent undo and cross-session replay
remain the unclaimed parts of the §7.5 trio.

*Delivered in phase 2: persistent undo.* Native WAL recovery now reconstructs
the same immutable snapshot stacks maintained by live edit, undo, and redo
commits. Recovered history remains undoable across the process boundary, redo
branches resume normally, and an undo/redo record that cannot match the
reconstructed stack rejects the WAL as corrupt. Cross-session selective replay
remains separate product work.

### 7.6 API stability, and the new twist: agents have knowledge cutoffs

Emacs never breaks and is immortal; Neovim breaks often and churns. Kmacs
must pick a contract early because plugins are cheap to generate now — and
here is the genuinely new consideration: **the most prolific plugin authors
will be LLMs whose training data lags the API by months or years.** The
mitigation is already in the architecture, stated here as policy: the API
is **self-describing at runtime** — typed signatures (§3), docstrings, and
introspection queryable from inside the session — so an agent that writes
against a stale memory of the API can discover, diff, and correct itself
live instead of failing against a moved target. Versioned schemas for the
tool projection; conservative deprecation for the core FFI.

### 7.7 Accessibility falls out of the architecture — if declared now

Screen-reader support is the industry's most shameful retrofit (emacspeak
exists because Emacs is introspectable; most editors never recover). Kmacs
gets it nearly free from commitments already made: the UI protocol carries
**semantic content** (text, roles, structure — not painted cells), so a
speech or braille renderer is just another client, and the headless test
(§5) already guarantees nothing requires a visual terminal. Declared now so
no future decision quietly assumes pixels.

### 7.8 TUI-first is safe — because the UI protocol carries the decision

GUI vs TUI is a false dichotomy under this architecture. The core is
UI-agnostic behind a **semantic UI protocol** (already required by §7.7:
text, faces, roles, structure — never painted cells); the TUI is the
first-class reference client, and a GUI is *just another client* someone
can build later without touching core. This is the proven Neovim path —
headless core + UI protocol yielded Neovide and a whole GUI ecosystem for
free — and Kakoune's own JSON UI is the seed of it in our tree already.

What staying TUI actually costs, honestly: proportional fonts and mixed
type sizes (real for prose/org-style work, cosmetic for code); polished
inline rich media; pixel-level rendering effects. Two mitigations narrow
the gap from inside the terminal: modern terminal protocols (kitty
graphics for inline images, kitty keyboard for full key fidelity — the
ctrl-i/tab class of TUI pain is a solved protocol problem now), and the
provider philosophy for the rest (an image/preview viewer is a provider
pane, like everything else). The one loss that matters in the AI era —
an agent handing back a screenshot or diagram to review — is covered by
either path. Decision: **TUI-first forever, GUI-possible always**, and
the only day-1 obligation is the one already made: nothing in core may
assume a cell grid.

### 7.9 Big buffers set the data-structure bar

Editors die in 2 GB logs and minified single-line JS — unfixable later
because naive buffer/highlight assumptions metastasize. The §4.4 persistent
rope already implies the fix; stated as a bar: **core operations are
O(log n) in buffer size, display cost is O(viewport), and nothing walks the
whole buffer on the hot path** — enforced from the first phase-1 benchmark,
with long-line pathology in the test suite from the start.

*Delivered in phase 2, first form:* the terminal render request is
cursor-centered and byte-bounded. `core-buffer-slice` copies a range by walking
the persistent rope without materializing the complete snapshot;
`render-view-window` makes UTF-8-safe bounds and rebases neutral selections,
syntax spans, proposals, and inlay hints into that local text. Tree-sitter query
execution is bounded to the same window and cached by version/configuration.
The full render API remains an explicit inspection surface, not the terminal's
per-repaint path.

---

## 8. The chattiness audit: latency budgets for every boundary

The §3 argument against API-only extension cuts both ways, so this section
audits our *own* externalization decisions against the four wire failure
modes. The tool is a volume taxonomy — every interaction sorts into:

| band | budget | wire policy |
|---|---|---|
| per-render / per-keystroke | sub-ms | never awaits the wire; in-process or async-cached only |
| per-edit | ms | fire-and-forget notifications fine; round trips not |
| per-user-action | tens of ms | wire fine |
| per-agent-turn | seconds+ | anything is fine; model inference dominates |

Audit results: agents out-of-process (per-turn: fine), terminal viewer
(damage-batched, key forwarding one-way: fine), window providers
(per-action: fine — but integrations publishing editor state to providers
must debounce on idle), pickers (bulk throughput, not chattiness: fine).
Two genuine footguns and two laws emerged:

### 8.1 The agent staleness race (footgun)

Consistency races hit agents *worst*: think time is seconds, so "read
buffer, reason, edit" spans hundreds of human keystrokes. The fix is core,
not per-client: **reads are version-stamped, and edit application carries
the base version — the core rejects or rebases stale applications**
(optimistic concurrency on the transaction log; §4.4 buffer forks are the
escape hatch for large proposals). Amends §4.3.

*Delivered (phase 1): reject.* `(kak-buffer-version)` is the stamp an agent
reads alongside content and passes back as an edit's `base-version`;
`(kak-apply-transaction …)` rejects with a structured `stale` error when the
buffer has moved on. Verified: agent A and agent B read the same version;
A's edit lands and bumps the version; B's edit against the now-stale base is
rejected, leaving no trace, and only A's transaction is logged.

*Also delivered: rebase — reject becomes recovery.* `(kak-rebase-transaction
author base-version edits)` replays a stale edit instead of rejecting it: the
edit coordinates, computed against `base-version`, are forward-mapped through
every intervening change to the current version (reusing kakoune's own
selection-update transform — `update_insert`/`update_erase`), then applied.
The staleness *race* becomes automatic *recovery* for the common case where
the concurrent change was elsewhere in the buffer. It is not blindly
optimistic: an edit conflicts — and the whole transaction is rejected rather
than mis-applied — when its target region was itself concurrently changed,
detected by two signals: a non-empty target that forward-maps to a point (its
text was erased under the agent) or a mapped target that overlaps a
concurrently-modified range (e.g. an insert split into it). Verified: an edit
computed against line 2 is rebased onto line 3 after a line is inserted at the
top (where plain apply is rejected), and an edit onto text another author
replaced is rejected as a conflict, leaving no trace. This is operational
transformation in first form, built on the delta log; full CRDT-style merge
stays out of scope (§7.4), but the log now supports transform, not just
reject.

### 8.2 Session services come in two flavors (footgun)

§7.1 grouped tree-sitter with LSP; the hot-path test splits them.
Highlighting consumes the syntax tree synchronously inside the render pass,
so tree-sitter must be an **in-process library service** (as Neovim and
Emacs both concluded); LSP and DAP are **out-of-process protocol services**
consumed async-only. The classifying question for any future service: *is
it consumed synchronously by the render or edit path?*

### 8.3 Law: the hot path never awaits the wire

Per-keystroke LSP traffic is safe only under the standard discipline:
notifications fire-and-forget, queries async-with-cancellation, render
never blocks. The same law covers AI ghost text — the one agent feature
that is per-keystroke — safe because suggestions are async overlays that
arrive when they arrive. FFI corollary: Tier A exposes LSP/agent queries
exclusively as awaitables on the task system (phase 0 round 3 is the
shape); no synchronous blocking variant exists to misuse.

### 8.4 Law: the interpreter is budgeted on the hot path

In-process s7 is ~100x faster than a socket and still slower than C++, and
it pauses for GC. Discipline (per Emacs's jit-lock lesson): scheme
*configures* hot paths — declares highlighters, supplies queries, defines
text objects — while per-cell work executes in core/library code, and any
scheme hook on the render path carries a time budget with demotion to
async on overrun. Side benefit: per-plugin/per-agent latency blame, which
the capability model can act on.

*Delivered, first form (phase 1): blame.* The authored transaction log (§4.3)
is the blame substrate — every recorded change carries its author, and once
interactive edits are folded in the log covers all activity.
`(kak-author-stats)` aggregates it per author across every buffer:
`(author tx-count delta-count last-seq)`. `last-seq` (the author's most recent
position in the global log) is a clock-free recency signal — s7 here has no wall
clock, so ordering by log position stands in for wall-time latency until a clock
primitive is warranted. The §4.1 roster consumes it directly: presence is
ordered and annotated by real edit activity, not self-report. Time-based latency
(and the render-path hook budget with async demotion) remain future work.

### 8.5 The wire's answer to chattiness: ship code, push deltas

Kakoune's external-interface pain has four escalating fixes, all
available here:

1. **Persistent coprocesses, not spawn-per-call.** The original sin was
   fork+exec per interaction; a connection amortizes to microseconds.
2. **Push deltas, never poll.** High-input tools subscribe to the
   transaction log (§4.3/§7.5) and hook events, maintaining a mirror the
   way LSP's `didChange` does — state sync by log-shipping.
3. **Batch the mechanical cases** (pipelining, atomic multi-call à la
   `nvim_call_atomic`) — weakest fix; only helps independent calls.
4. **Ship code, not calls.** When a tool needs a *conversation* with
   editor state — read, decide, read again, edit conditionally — no
   batching helps, because each call depends on the last. The fix is the
   Redis-Lua / stored-procedure insight: the tool sends one scheme
   expression, it runs in-process at Tier-A grain, one result returns.
   This is what `emacsclient --eval` has always gotten right (Emacs's
   external interface *is* remote eval, not a command protocol) and what
   `kak -p` could never do (the command language cannot compute). Wire
   callers get capability-scoped environments — world-injection applies
   to remote eval exactly as to plugins. The missing piece is only the
   reply channel for `kak -p`-style sends, which lands with the §7.3
   session-protocol work.

(Fifth, for payload *size* rather than count: fd/shm passing over the
unix socket for bulk handoffs — the Wayland trick; mechanism, not
architecture.)

Summary: **the embedded interpreter is the wire's compression layer.**
The two tiers compose — the coarse grain carries fine-grained programs.

Deferred, honestly: remote sessions (§7.3) are latency-bound at the
keystroke level by physics; the transport commitment stands and mosh-style
local prediction is a future problem, not a design input today.

---

## 9. Worktrees and parallel agents

Multi-agent development runs on git worktrees — one isolated checkout per
agent — and a tool ecosystem has grown around managing them. This is a
live §7-radar item: editors will retrofit worktree awareness badly in a
few years, so Kmacs designs for it now.

### 9.1 The unification: worktrees are buffer forks on disk

A worktree is a filesystem-level fork of the repo the way a §4.4 proposal
is an in-memory fork of a buffer and a branch is a repo-level fork. One
concept, three persistence levels: **variant states of one logical file**.
The design consequences:

- **Buffer identity is (root, relative-path)** — a logical file that may
  have N live variants — never a flat absolute path.
- **Cross-variant diff/review/merge is one first-class operation**,
  identical whether the variant lives in memory (agent proposal), on disk
  (worktree), or in the repo (branch). Comparing three agents' takes on
  one file across three worktrees is the same editor operation as
  reviewing one agent's in-memory proposal.

### 9.2 The unit of work is the workspace, and context is per-client

In practice the unit of agent work is not one worktree but a
**workspace**: a set of (repo, worktree) pairs spanning multiple
repositories, plus provider-defined metadata (existing workspace-manager
tools already have this shape — task, status, agent assignment, custom
fields). Kmacs adopts the workspace as the primitive:

- **Per-client working context binds to a workspace** — a set of roots,
  not a single directory. (Stock Kakoune's global `:cd` is the textbook
  retrofit pain this replaces.) Buffer identity's `root` component (§9.1)
  ranges over the workspace's roots.
- **The workspace is the capability scope** (§4.6): "agent A edits only
  inside workspace A" — the isolation worktrees provide by convention,
  enforced by the editor across all of the task's repos at once.
- **Metadata is provider-defined key/value state the editor exposes but
  never interprets**: queryable through the FFI, therefore visible to
  plugins, dashboards, and — the sleeper use — attaching agents, who get
  their task briefing ("workspace X, ticket Y, repos A/B/C") through the
  same tool projection as everything else.
- **The workspace is the changeset boundary git cannot express.** Git has
  no cross-repo atomic changeset; a workspace-scoped transaction log does:
  "everything this agent did for this task, across three repos" is one
  ordered, authored, reviewable unit. The editor's history layer offers
  something the VCS structurally cannot.

### 9.3 Disk is just another author

With agents writing to disk in parallel, external file modification stops
being exceptional, and the "file changed on disk — reload?" modal is
exposed as a single-author-era assumption. External changes arrive as
authored transactions ("disk/agent-X") through the same §8.1 rebase
machinery as any concurrent author: attributable, reviewable, mergeable
with unsaved local edits. The modal dies.

*Delivered, first form (phase 1): attribution.* `reload()` is the one path
where content enters a buffer from outside the editor — a git checkout, a
build step, another process writing the file — and its diff lands in the
native change stream like any edit. A session-lifetime observer
(`g_reload_notify`, carrying the pre-reload version) logs the span into the
authored transaction log as author **"disk"**, always on: an agent reading
`kak-transactions` sees the external change attributed as such, not blurred
into "interactive", and `kak-author-stats` counts disk as an author. The
§7.5 WAL re-baselines across the reload (a fresh snapshot record), so crash
recovery stays byte-identical even after external content arrived.

*Also delivered: per-agent disk attribution.* `kak-disk-attribute path
author` lets a writer name itself: the next external reload of that file is
logged as **"disk/<agent>"** instead of anonymous "disk" (one-shot; an
unused tag simply expires). So when an agent writes a file the editor has
open, the transaction log shows *which* agent's disk write it was — the
§9.3 "disk/agent-X" promise.

*Also delivered: reload-as-rebase — the modal dies.* When a file changes on
disk while the buffer has unsaved edits, `kak-reload-merge` (scm/merge.scm)
does a **3-way merge** instead of the "reload and lose your work / keep yours
and ignore disk" prompt: base `S` (last-saved content, snapshotted on
open/save/reload), current buffer `C`, disk `D`. `diff3(S, C, D)` auto-merges
disjoint changes, collapses identical ones, and reports a **conflict** — the
buffer left untouched, no data loss — only where both sides changed the same
region differently. The diff *mechanism* is kakoune's own tested Myers diff
exposed as `kak-line-diff`; the diff3 *policy* is scheme (§8.4); the merged
result lands via `kak-set-buffer-text` as one authored, journaled transaction.
Verified (phase1 test 37): a disjoint disk change + local edit merge with both
preserved; a same-region divergent change is written as a git-style conflict
block (`<<<<<<< buffer / ======= / >>>>>>> disk`) for in-buffer resolution;
a change with no local edits reloads wholesale.

The modal dies *literally*: a new `autoreload=merge` mode routes kakoune's own
external-change detection (timestamp+size+hash on the fs-check timer) to the
scheme merge command instead of the reload prompt — so the merge fires the
instant a change is noticed, no keystroke (phase1 test 37b). Core detects,
scheme decides (§8.4). This closes §9.3: external changes are attributable
*and* mergeable, on-demand or automatically.

### 9.4 Workspace providers, not workspace management

Viewer-not-host: the editor never reimplements workspace or worktree
lifecycle. It speaks to a **workspace provider** — plain git for the
degenerate one-repo case, or a dedicated workspace manager — the way it
speaks to tmux: list/create/assign/status and the metadata map delegated
out, state flowing back for display, navigation, and the FFI. The
supervision dashboard (N workspaces, which agent is where, cross-repo
diff-vs-base at a glance) is a plugin over session + provider state:
Magit-test material, not core.

### 9.5 The core workspace model: roots + metadata, meaning lives in providers

Does the vanilla editor have a workspace concept? Yes — but core knows
the *shape* while providers know the *meaning*. The entire core model:

- a workspace = an **ordered set of roots** (directories) + an **opaque
  metadata map** + an identity;
- buffers map to roots by longest prefix (feeding §9.1 buffer identity);
  files outside every root are simply rootless and still editable;
- core never assumes roots share a parent, never assumes the workspace
  directory is an ancestor of its roots, and never interprets layout —
  "these roots are worktrees of different repos under a `repos/` folder"
  is provider knowledge, not core knowledge. Git, branches, and repos do
  not appear in the core model at all.

Precedents triangulate this shape: **project.el** (a tiny detection
protocol, providers answer "what project contains this path?"),
**VS Code multi-root workspaces** (a workspace is literally a folder list
plus settings, and the open directory needn't be a repo — the proof case
for workspace-dir-isn't-a-repo layouts), and **LSP `workspaceFolders`**
(multi-root is already the wire model, so the roots list feeds §6 session
services directly).

**Resolution is a provider chain**, asked in order when the editor opens
at a path: explicit user config → dedicated workspace-manager providers
(recognize their own workspace structure, return N roots + metadata) →
stock git fallback (walk up to `.git`, single-root workspace) →
bare-directory fallback (cwd as lone root). Plain-repo workflows get a
one-root workspace and never notice the machinery.

VCS integration follows the kak precedent (`git.kak` ships in the box
but not in core): a stock `git.scm` — blame, diff state, and the git
fallback provider itself — written entirely against the FFI. Core stays
VCS-agnostic; a post-git future is a provider swap, not surgery.

### 9.6 Decided: one server per workspace

The agent-per-workspace workflow settles the topology: **each workspace
is its own kmacs server** (kak lineage: session = server process),
hosting its agents, its LSP instances, and its own live s7 image. The
human attaches a client to whichever workspace they are inspecting —
window-provider territory, one pane per workspace. Why this wins for
agent-heavy work:

1. **Containment by topology, not checks.** An agent cannot touch a
   workspace whose server it is not connected to; the process boundary is
   the blast wall, with §4.6 capabilities governing behavior inside it.
2. **Live-image hygiene.** Each workspace's s7 image is isolated: an
   agent redefining functions in one workspace cannot corrupt another's
   runtime. Non-optional in an editor whose thesis is agents writing
   live code.
3. **Crash containment.** A wedged agent, plugin, or server takes down
   one workspace, not the fleet.
4. **Lifecycle = process lifecycle.** Workspace done → server exits →
   LSPs, tasks, and state die with it. Background workspace → suspend or
   nice the process; the OS schedules across workspaces, §6.3 lanes only
   arbitrate within one.

**Read and write scopes split at the wall.** Write scope is absolute:
agents edit only inside their own workspace. Read scope is separately
grantable — workspace-only by default, extendable to sibling worktrees or
arbitrary paths, because a worktree is just a directory and "base your
work on what's in workspace B" is a filesystem read, not a breach of the
write wall (agents save constantly, so a worktree's disk state trails its
live state closely). For the rare case where another session's *unsaved*
state matters, an agent process can hold a second, **read-only client
attachment** to that session — a grant the observed session controls.
Multiple agents (plus humans) in one session remain ordinary: clients are
cheap, each with its own selections and authorship trail.

The supervision surface returns as a *client*: a dashboard attaches to
all workspace servers over the §7.3 transport-agnostic protocol and
aggregates agent activity, diagnostics deltas, and changeset summaries.
Supporting primitive: a **session registry** — `kak -l` extended so each
session advertises its workspace identity and metadata, giving pickers,
dashboards, and orchestrators a discovery surface. §9.1's variant-aware
buffer identity still permits a future spanning-session mode if one is
ever wanted; nothing above depends on its absence.

*Delivered (phase 1): the registry and its reaping.*
`kak-workspace-announce` writes this session's identity/metadata beside its
socket and `kak-workspace-sessions` lists every live session (iterating
sockets, so a dead session's leftover file is already invisible);
`kak-workspace-reap` — run opportunistically at announce — removes those
leftovers, conservatively (only a *missing* socket condemns a registry
file; a stale socket left by a crash is kakoune's concern, never ours).

*Delivered in phase 2:* the switcher again composes session discovery and
window activation as providers over the stock picker. Both providers are
injectable trusted policy, so the host remains outside the editor. Default
discovery is now a native same-owner registry beside the actual session socket:
advertisements publish atomically, reads reject unsafe file types/owners, and
reaping retains the conservative missing-socket rule above.

**The reference extension: the workspace switcher.** The supervision
dashboard doubles as the design's proof piece — an in-editor scheme
extension that enumerates servers via the session registry, shows each
workspace's agents and status (read-only observation grants), edits
workspace metadata through the workspace provider, and on "switch" asks
the **window provider** to focus — or spawn — the pane whose client is
attached to the chosen server. The editor never moves the user's view
itself; it asks tmux. One extension exercising the registry, observation
grants, both provider families, and the picker UI: the Magit test in
workspace form.

---

## 10. Platforms

**Tier 1: Linux and macOS.** This is inheritance, not aspiration — Kakoune
has always been macOS-native (poll-family event loop, no epoll in core),
s7 is portable C, and every Kmacs addition targets that same portable
layer. BSDs likely work for free via the same lineage. **Windows is WSL,
explicitly**: Kakoune never supported native Windows and Kmacs inherits
the stance. CI builds and tests both tier-1 platforms on every push —
the macOS claim is continuously verified, not asserted.

The three watchpoints where cross-platform editors classically rot:

1. **File watching is the one real platform fork** (inotify vs
   FSEvents/kqueue). It sits in the per-edit latency band, so it goes
   behind an interface from the first line — either a platform-abstracted
   core module or, on-philosophy, a small per-platform watcher *provider*
   speaking the wire. Never inline inotify calls.
2. **Case-insensitive filesystems vs buffer identity.** APFS defaults
   case-insensitive; the §9.1 (root, relative-path) identity spec must
   include an explicit path-normalization policy so the same logical file
   cannot double on one platform and collide on the other.
3. **Capabilities stay portable by construction.** Enforcement is
   in-interpreter world-injection (§4.6), identical everywhere; OS-level
   hardening (Landlock/seccomp vs Seatbelt) is an optional per-platform
   extra, never the primary mechanism.

---

## 11. Open questions

- ~~Final extension language call~~ — **decided: s7 Scheme**, via the
  phase-0 bake-off (§3 verdict; notes in `phase0/README.md`).
- Persistent-rope buffer storage: adopt in the phase-1 fork, or defer to
  phase 2 and approximate proposal states another way?
- Capability model granularity (per-command? per-buffer? per-project?).
- What the tool-schema projection of the FFI looks like concretely
  (MCP-shaped? bespoke?).
- ACP client scope: which protocol surface to implement first (sessions,
  streaming, permission requests, edit proposals), and how ACP permission
  requests map onto the native capability model.
- The key-grab primitive: exact shape (per-client input routing to a plugin?)
  and how capabilities gate it.
- Grid rendering for the terminal viewer: are batched damage updates
  rewriting a buffer region sufficient, or does the display pipeline need a
  cell-attribute overlay primitive?
- The picker-provider interface: what the FFI exposes for external choosers
  (fzf, rofi, tmux menus) so list + select + act round-trips cleanly.
- ~~The typed-signature format for FFI primitives~~ — **v1 decided and
  implemented** (`kak-defsig` in the phase-1 bootstrap: one declaration
  per primitive → runtime contracts, `kak-doc`, and the MCP tool-schema
  projection). Still open: position types (§7.2) and richer schema
  vocabulary as the FFI grows.
- Session-service lifecycle shared by LSP/tree-sitter/DAP (§7.1): one
  supervisor design or per-service?
- Transport framing for remote sessions (§7.3): what does the client
  protocol need beyond the local socket case (auth, reconnection, latency
  hiding)?
- Transaction journal format (§7.5): granularity, compaction, and what
  replay guarantees agents can rely on.
- Version-stamped reads and rebase-on-apply (§8.1): rebase semantics for
  non-conflicting concurrent edits — line-relative, anchor-relative, or
  reject-only in v1?
- Hook time budgets (§8.4): budget values, measurement points, and the
  demotion protocol for over-budget scheme hooks.
- ~~Session topology for workspaces~~ — **decided: one server per
  workspace** (§9.6), settled by the agent-per-workspace workflow.
- Session registry (§9.6): advertisement format (workspace identity +
  metadata), and what the supervisor-dashboard protocol needs beyond
  ordinary client attachment.
- Workspace resolution chain details (§9.5): provider registration order,
  tie-breaking when multiple providers claim a path, and re-resolution
  when roots change mid-session.
- The workspace-provider interface (§9.4): the minimal
  list/create/assign/status + metadata contract that both plain git and
  dedicated workspace managers can satisfy.
- Async scheduler priority lanes: how interactive vs batch/agent request
  classes are expressed and enforced (per-client priority? per-request
  tags?).
- LSP server lifecycle: who starts/stops servers (session-scoped service
  manager?), multi-root workspaces, and how many of LSP's capability
  negotiations surface into extension-language policy.
