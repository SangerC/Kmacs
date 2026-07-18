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
  shell quoting can be broken by the payload). Since `kak -p` is
  fire-and-forget, the session replies over a **real stream** (DESIGN §7.3):
  the bridge listens on a per-request unix socket and the editor connects back
  via `(kak-reply-send address data)`. The read blocks until the reply is
  complete — no polling, no `.done` sentinel, no half-written file to race.
  `kak-reply-send` also takes `host:port`, so the same channel serves a remote
  / SSH-tunneled session; only the address the bridge advertises changes.

## Capability confinement (§4.6)

Set `KMACS_PROFILE` to a capability profile and every tool call is evaluated
in that profile's injected world:

```sh
KMACS_PROFILE=readonly KMACS_SESSION=mysession python3 bridge/kmacs-mcp.py
```

Under a profile the agent can call only that profile's granted primitives; an
ungranted call (e.g. `kak_exec` under `readonly`) returns a structured
`capability-denied` error and never executes — verified in `test.sh`, which
also asserts the denied call's side effect does not occur. The confinement
reuses the exact mechanism the extension language uses (`kak-eval-capability`,
DESIGN §4.6a): the tool call runs sandboxed while the outer program that
writes the reply stays trusted (a confined profile cannot open files). The
capability boundary stringifies results (`object->string`) so no live scheme
object escapes the sandbox — confined string results therefore come back in
readable (quoted) form. `initialize` advertises the bound profile in
`serverInfo.profile` (`"trusted"` when unset). Unset `KMACS_PROFILE` keeps the
trusted-connection behavior.

## Genuine client (§4.1)

Set `KMACS_CLIENT=1` and the bridge attaches as a real kakoune client (dummy
UI) named `$KMACS_AGENT`:

```sh
KMACS_CLIENT=1 KMACS_AGENT=claude-1 KMACS_SESSION=mysession python3 bridge/kmacs-mcp.py
```

The agent then appears in the **native** client list, takes
`evaluate-commands -client` directly, and tool calls run **in its own client
context** — so buffer/selection tools operate on the agent's real viewport
(verified in `test.sh`: `kak_current_client` returns the agent name when
attached, `""` in `-p` mode). The agent client carries no bound capability
profile, so the trusted reply-writing still works; confinement stays with the
`kak-eval-capability` wrapper — you get a genuine, addressable client that is
*also* confined. `serverInfo.client` reports whether the bridge attached.
Unset `KMACS_CLIENT` keeps stateless `-p` mode (fine for context-free tools),
the v1 default.

Combined with the roster (`agents.scm`), this delivers both halves of
agent-as-client: **authority** (capability confinement) and **presence** (a
visible, steerable, native client, with `kak-agent-sync` publishing its live
cursor for follow mode) — and, with the §7.3 socket reply channel above, over
a transport that generalizes to remote sessions.

## Test

`bridge/test.sh` acts as an MCP client: spawns the bridge against a live
session and drives the real JSON-RPC handshake (initialize, tools/list,
tools/call), asserting the generated schemas are served and a tool call
actually drives the editor.
