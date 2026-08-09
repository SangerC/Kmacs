# QA harnesses

```sh
make qa                 # full volume, about ninety seconds
./qa/run.sh smoke       # a few cases each, nine seconds -- also run by `make test`
./qa/run.sh full 7      # full volume from seed 7
```

These are the harnesses that found the defects, kept because the harness is
worth more than the finding. A written test asserts the answer somebody already
knew; these ask a question nobody had asked, and they can be re-asked with a
new seed after every change.

They live outside `make test` because they take minutes at volume, and inside
it in smoke mode because **test code that is not run stops working**. One of
these rotted between sessions — the view model gained a field, the harness kept
building the old shape, and it crashed on import the next time anyone reached
for it. Two cases of everything on every `make test` turns that into a build
failure the day it happens.

## What each one asks

**Differential — against a second implementation.** The only kind that finds a
*different* answer rather than a wrong one.

| harness | oracle |
| --- | --- |
| `differential_buffer` | a Python string model of the rope |
| `differential_rebase` | a sentinel: mark the span, check the mark is what moved |
| `differential_regex` | Python's `re` |
| `differential_lsp_position` | `.encode("utf-16-le")` for utf-16 code units |
| `differential_json` | Python's `json`, once it is clear which is the lenient one |
| `differential_paint` | a full repaint of the same rows, through a modelled terminal |
| `property_merge` | GNU `diff3`, but only where diff3 is a sound oracle |
| `property_proposals` | a sentinel again: unique tokens, so the expectation is a substitution |

**Property — checked after every step**, for the things with no second
implementation. `property_boundaries` drives random keys over multibyte text
and asserts every offset the editor hands out is still a character boundary.

**Fuzz — hostile input from whoever is on the other end.** `fuzz_protocol` and
`fuzz_mcp` are the two places an untrusted peer speaks to the editor;
`fuzz_parsers` covers everything that reads text somebody else wrote;
`fuzz_journal` truncates and corrupts a crash journal; `fuzz_render` pushes
hostile buffer content at the viewer; `fuzz_signed` throws wrong-typed
arguments at every signed procedure.

**Concurrency and durability, with real processes.** `stress_orphans` kills the
editor every way there is and looks for surviving grandchildren;
`stress_session` runs many clients editing at once; `shared_register_race` has
eight sessions writing one register while four read it.

## Two rules these are held to

**Every harness has been made to fail on purpose.** A clean result from a test
that cannot fail is worth nothing, and several of these were worth nothing
until that was checked — most memorably a proposal test that an off-by-one
sailed through, because it exercised the C path while the bug was in the Scheme
one. If you change a harness, break the thing it watches and confirm it
notices.

**A harness that checks nothing must fail, not pass.** `fuzz_parsers` skips a
probe whose procedure is undefined, so an image that fails to load skipped
every probe and reported success on zero parses. It now treats that as a
failure. The same discipline shows up as work-counters in `property-suite.scm`:
a property that holds because the setup silently did not happen is not a
property that holds.

## When one fails

Every seeded harness takes `(seed, rounds)`, and the seed reproduces the run
exactly:

```sh
python3 qa/differential_regex.py 7 200
```

Failures print the input that produced them. `fuzz_parsers` batches its cases
into one process for speed and re-runs them one at a time when a batch fails,
so a real finding still names the input that caused it.
