# Kmacs

Kakoune's editing model with Emacs's soul, designed for the AI era from day 1.

A fantasy editor project combining:

- **Kakoune's primitives** — selections first, native multicursor,
  client-server architecture, orthogonal composable commands
- **Emacs's extensibility** — a thin core exposed to an embedded interpreter,
  live and late-bound, so Magit-class extensions are possible
- **AI as a peer** — agents attach as ordinary clients; the extension API
  doubles as the model tool schema; edits are transactional with authorship

Status: **phase 1 underway** — [kakoune/](kakoune/) is the fork tree with
s7 embedded in-process: the `s7` command evaluates live scheme inside the
server and `(kak-exec ...)` calls back into the command engine
([phase1/](phase1/) has the e2e tests; upstream's 533-test suite still
passes). The extension language is decided — **s7 Scheme**, chosen over
Janet by a working-code bake-off. Read
[DESIGN.md](DESIGN.md) — it covers the base decision (fork Kakoune, not
Emacs, not from scratch yet), the language evaluation and verdict, the
three-phase roadmap, and the six architectural commitments for AI-native
editing.

[phase0/](phase0/) is the first working code: the external interpreter
daemon from the roadmap, built twice (s7 Scheme and Janet) as the language
bake-off, attaching a live interpreter to stock Kakoune with end-to-end
tests. `cd phase0 && make test`.
