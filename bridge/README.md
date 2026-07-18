# The kmacs MCP bridge

`kmacs-mcp.py` exposes a running kmacs session's FFI to an agent harness as
MCP tools. It is the agent-facing half of DESIGN §4.2 — **one API surface,
two consumers**: the same primitive signatures that give the extension
language its contracts and docs are projected (`kak-tool-schemas`) into MCP
tool definitions, and this bridge serves them to a model.

It is Tier B (DESIGN §3): an out-of-process consumer, in any language —
here Python — speaking the language-agnostic session protocol. Nothing about
the agent integration lives in core; the bridge is ~150 lines over `kak -p`.

## Run

```sh
KMACS_SESSION=mysession python3 bridge/kmacs-mcp.py     # or: kmacs-mcp.py mysession
```

Then point an MCP-speaking harness at it (stdio transport). `tools/list`
returns the editor's generated schemas; `tools/call` drives the session.

## How it works

- **Schemas**: `tools/list` fetches `(kak-tool-schemas)` from the session —
  the projection the editor generates from its own FFI signatures, so the
  tool surface can never drift from what the primitives actually accept.
  Closure-taking / task primitives are marked tier-a-only in their
  signatures and are excluded from the projection automatically.
- **Calls**: an MCP `tools/call` is translated to a scheme expression
  (`kak_show_location` → `(kak-show-location …)`), argument order and types
  taken from the schema.
- **Transport**: scheme is written to a file and `load`ed (no kak `%{}` or
  shell quoting can be broken by the payload); results return through a temp
  file guarded by a `.done` sentinel (so a poll never races a half-written
  reply), since `kak -p` is fire-and-forget.

## Scope (v1)

The bridge drives the session as a trusted `kak -p` connection. Confining it
to a capability profile (§4.6) means attaching as a *named client* and
assigning it a profile (e.g. `readonly` or `editor`) — the enforcement
mechanism exists (`kak-set-client-capability`); wiring the bridge through a
named client attachment is the remaining step. A real reply channel (vs the
temp-file round-trip) arrives with the §7.3 session-protocol work.

## Test

`bridge/test.sh` acts as an MCP client: spawns the bridge against a live
session and drives the real JSON-RPC handshake (initialize, tools/list,
tools/call), asserting the generated schemas are served and a tool call
actually drives the editor.
