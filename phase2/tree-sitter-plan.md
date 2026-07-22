# Phase 2 tree-sitter migration

Status: **checkpoints 1–15 implemented.** Phase 2 links the repository's vendored
tree-sitter v0.25.9 runtime plus C and Scheme grammars as an in-process pure-C
library service. `ts-languages` and `ts-parse` prove grammar discovery and
current-buffer parsing through signed read authority. `ts-query` compiles
Scheme-supplied queries and returns capture name, node type, and exact half-open
byte ranges.

The thin-core boundary follows DESIGN §7.1/§8.2:

- Native owns linked grammar authority, parser/tree/query handles, incremental
  tree edits, query execution, and returning byte ranges quickly enough for the
  render path.
- Scheme owns filetype-to-grammar routing, structural commands, selection
  policy, highlight query/capture-to-face configuration, and when services run.
- The viewer paints neutral highlight spans; it never parses source text.

## Checkpoints

1. **Runtime + grammar linking (done):** reuse the Phase 1 vendor tree, cache a
   parser per grammar, expose registered names, and parse the immutable current
   snapshot. Tests cover C, Scheme, and unknown-grammar containment.
2. **Queryable trees (done):** the native query service returns capture name,
   node type, and start/end byte offsets. Query source and structural meaning
   remain Scheme policy; compile errors use the normal contained error boundary.
3. **Selections × syntax (done, first form):** Scheme converts query byte ranges
   into selections. Narrow native services return node-at, next containing
   named node, and named children as byte records; Scheme owns multicursor
   replacement policy for `ts-select`, `ts-expand`, and `ts-children`.
4. **Incremental tree handles (done, first form):** cache a tree and its source
   snapshot per `(buffer, grammar, version)`. Replay exact history deltas in
   transaction order, compensating for several edits sharing one base, apply
   `TSInputEdit`s, and pass the edited tree back to `ts_parser_parse_string` for
   subtree reuse. `ts-status` proves the incremental path ran; tests compare its
   captures with a fresh full parse of identical bytes. Every adjusted edit and
   resulting length is checked before conversion to tree-sitter's 32-bit byte
   coordinates; oversized inputs take the explicit `input-too-large` error
   boundary instead of truncating.
5. **Highlight model (done, first form):** Scheme registers live grammar queries
   and capture-to-face mappings and enables them per buffer. Native query caches
   reuse the last compiled query per grammar; `render-view` emits neutral
   `(start,end,face,capture)` objects. The terminal viewer composes ANSI faces
   with proposals and gives selections precedence, covered by paint tests and
   incremental-edit span tests.
6. **Filetype routing (done):** Scheme maps filetypes to grammars and stores a
   filetype per named buffer. Setting it enables the configured highlighter;
   `syntax-select`, `syntax-node-at`, `syntax-expand`, and `syntax-children`
   infer the grammar, preserving the Phase 1 policy boundary. An extensible,
   case-insensitive filename-extension registry activates C and Scheme syntax
   automatically when file-backed buffers open.
7. **Derived-buffer routing (done):** O(1) forks and proposal branches inherit
   their source filetype/highlighter policy. Their native parse caches remain
   independent and lazy; after the first branch parse, edits use the ordinary
   incremental tree path. Accept/reject cleanup removes branch routing state.
8. **Transaction-linear source replay (done):** a transaction with N disjoint
   deltas applies its `TSInputEdit`s from the end of the original coordinate
   space toward the start, then rebuilds the cached source once in a forward
   pass. Inserted-newline points are computed directly from replacement bytes,
   so no intermediate full-buffer strings are needed. `ts-status` reports both
   replayed edits and cached-source rebuilds; a three-edit multiline test proves
   one rebuild and capture equivalence with a fresh full parse.
9. **Stable-version highlight cache (done):** Scheme retains neutral highlight
   spans per buffer, version, grammar, and live configuration. Repeated renders
   of unchanged state perform no native query traversal; edits, enable/disable,
   buffer cleanup, and configuration replacement invalidate exactly. Native
   `ts-status` query-execution accounting proves a cache hit does no query work
   and the next edited version executes once and returns moved spans.
10. **Transaction-linear point derivation (done):** incremental replay scans
    each transaction's original cached source coordinates once in ascending
    order to retain every start/old-end `TSPoint`, then consumes those points
    while applying edits in descending order. N edits no longer rescan the
    source prefix 2N times. `ts-status` exposes successful point passes, and the
    multiline three-edit equivalence case proves one coordinate pass.
11. **Version-stamped changed ranges (done):** after incremental parsing, the
    core asks tree-sitter to compare the edited old tree with the new tree and
    retains its syntactic `TSRange`s. `ts-changed-ranges` returns `(from-version
    to-version ranges)` with byte and row/byte-column endpoints. If several
    versions accumulated since the cached tree, the ranges describe that whole
    transition. Full parses reset the stamp to `(version version ())`. Tests
    cover multiline points and a two-version catch-up; this is the authoritative
    substrate for later partial highlight-query invalidation.
12. **Partial highlight queries (done, first form):** checkpoint 12a adds
    `ts-query-range`, a signed read-only primitive that bounds query execution
    to a validated half-open byte window in the current syntax tree. It returns
    the same neutral capture records as `ts-query`, reuses the compiled-query
    cache, and preserves the ordinary parse/update path. Tests prove capture
    filtering and invalid-range containment. Checkpoint 12b forward-maps intact
    cached spans through the content-bearing transaction stream, drops spans
    touched by raw or syntactic damage, and splices captures from bounded
    queries over the merged damage windows. Text-only edits receive a one-byte
    query anchor even when tree-sitter reports no structural change. A cache or
    history stamp mismatch retains the full-query fallback. Tests prove a
    harmless coordinate shift performs no query traversal, while an edit inside
    a capture executes a bounded query and remains equal to a fresh full query.
13. **Bounded-work accounting (done):** `ts-status` now reports cumulative
    captures returned as well as query executions. This measures the Scheme-side
    result volume that bounded refresh avoids, without claiming visibility into
    tree-sitter's internal cursor traversal. A ten-declaration regression edits
    one primitive type and proves the refresh returns one capture, preserves the
    other cached spans, and remains equal to a fresh full query.
14. **Stock policy parity (done):** the default C and Scheme highlight queries
    now carry Phase 1's complete capture policy: C control/declaration keywords,
    named types, system and character literals, preprocessor directives, and
    call sites; Scheme block comments and character literals join its existing
    forms. `syntax-select` is registered as a late-bound interactive command,
    completing the Phase 1 structural command trio. Tests cover the added
    capture classes and command dispatch through inferred buffer filetype.
15. **Viewport-bounded queries (done):** `ts-highlight-spans-range` caches one
    version/configuration-stamped byte window per buffer and runs the compiled
    query only inside that range. `render-view-window` clips/rebases returned
    spans, and a large multi-capture regression proves the query result volume
    stays bounded by the requested display window.

Phase 2 currently references the single vendored source under
`kakoune/src/tree-sitter`; this avoids duplicating third-party code during the
migration. Relocating it to a repository-level vendor directory is mechanical
and should happen only when the Phase 1 build can change in the same commit.
