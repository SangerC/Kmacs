# Vendored tree-sitter

In-process structural-syntax library service (DESIGN §7.1, §8.2). tree-sitter
is a pure-C library with no event loop — it links into the binary exactly like
s7, and is called synchronously.

## Contents & provenance
- `lib/` — tree-sitter runtime, from https://github.com/tree-sitter/tree-sitter
  tag **v0.25.9**. Compile unit is `lib/src/lib.c` (the amalgamation, which
  `#include`s the sibling `.c` files). Built WITHOUT `TREE_SITTER_FEATURE_WASM`,
  so no wasmtime dependency (`wasm_store.c`'s body is fully `#ifdef`-guarded).
- `grammars/c/` — tree-sitter-c grammar, from
  https://github.com/tree-sitter/tree-sitter-c tag **v0.24.2**. Compile unit is
  `parser.c`; exports `tree_sitter_c()`. No external scanner.
- `grammars/scheme/` — tree-sitter-scheme grammar, from
  https://github.com/6cdh/tree-sitter-scheme tag **v0.24.7**. Compile unit is
  `parser.c`; exports `tree_sitter_scheme()`. No external scanner. The dogfood
  grammar: the editor's own extension language.

ABI: c grammar language version 15, scheme grammar 14; runtime v0.25.9 loads
ABI 13–15. Matched.

## Build
Compiled as C objects with `$(CC)` (see ../Makefile `.ts-*.o` rules), linked
into the C++ tree — the same pattern as the vendored s7 interpreter.

## Updating
Re-copy `lib/src`, `lib/include` from a runtime tag and `grammars/<lang>/src`
from a grammar tag; keep grammar ABI within the runtime's supported range.
