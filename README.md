# Kmacs

Kakoune's editing model with Emacs's soul, designed for the AI era from day 1.

A fantasy editor project combining:

- **Kakoune's primitives** — selections first, native multicursor,
  client-server architecture, orthogonal composable commands
- **Emacs's extensibility** — a thin core exposed to an embedded interpreter,
  live and late-bound, so Magit-class extensions are possible
- **AI as a peer** — agents attach as ordinary clients; the extension API
  doubles as the model tool schema; edits are transactional with authorship

Status: design phase. Read [DESIGN.md](DESIGN.md) — it covers the base
decision (fork Kakoune, not Emacs, not from scratch yet), the extension
language evaluation (working default: s7 Scheme), the three-phase roadmap,
and the six architectural commitments for AI-native editing.
