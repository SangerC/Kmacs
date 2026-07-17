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

### Recommendation

**s7 if the soul wins; LuaJIT+Fennel if the ecosystem wins.** The tiebreaker
is what Kmacs should *feel* like. If the fantasy is "Kakoune with Emacs's
soul," Scheme is the soul, and s7 is the best-engineered way to embed one in
C++. The async gap is closable: the core needs one event loop anyway (LSP, AI
streaming), and exposing it to Scheme via continuations/callbacks is a solved
pattern.

Working default until overturned: **s7 Scheme**.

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

### 4.4 Proposal states, not just edits

The winning interaction pattern is "agent proposes, human accepts" — ghost
text, diff previews. Architecturally that wants two things: virtual/overlay
text in the display pipeline (Kakoune's highlighters get partway), and **cheap
buffer forking** — the agent edits a *fork* of the buffer, the editor diffs
it, and merge happens on accept. A persistent rope (structural sharing) makes
forking O(1) and this whole feature class cheap. This is the one place Kmacs
deviates from Kakoune's internals early.

### 4.5 Async in the core, not bolted on

Kakoune's synchronous `%sh{}` model is the anti-pattern. The core event loop
treats "long-running job streaming results into the editor" as a primitive —
serving LSP, grep, and token streaming identically. This requirement also
weighs on the extension language choice (§3, criterion 3).

### 4.6 Capabilities, because plugins and agents share the API

If one API serves both plugins and agents, one permission model covers both:
"this agent may edit buffers in this project but not run shell commands."
Cheap to design in now, near-impossible to retrofit honestly.

---

## 5. Open questions

- Final extension language call: s7 vs LuaJIT+Fennel (working default: s7).
- Phase-0 daemon language — same as the eventual embedded language, so the
  prototype extensions carry forward.
- Persistent-rope buffer storage: adopt in the phase-1 fork, or defer to
  phase 2 and approximate proposal states another way?
- Capability model granularity (per-command? per-buffer? per-project?).
- What the tool-schema projection of the FFI looks like concretely
  (MCP-shaped? bespoke?).
