#!/usr/bin/env bash
# End-to-end test for the MCP bridge: acts as an MCP client, spawns the
# bridge against a live kmacs session, and drives the real JSON-RPC
# handshake — initialize, tools/list, tools/call — asserting the editor's
# generated schemas are served and a tool call actually drives the editor.
set -u
here=$(cd "$(dirname "$0")" && pwd)
kak="$here/../kakoune/src/kak"
export KAK="$kak"
export KMACS_RUNTIME="$here/../kakoune/scm"
fails=0
tmp=$(mktemp -d)
export XDG_RUNTIME_DIR="$tmp/run"; mkdir -p "$XDG_RUNTIME_DIR"
S="kmacs-mcp-$$"

[ -x "$kak" ] || { echo "build first: make -C kakoune/src"; exit 1; }

"$kak" -d -s "$S" & kakpid=$!
sleep 0.8

# Drive the bridge with a scripted MCP session on stdin; capture stdout.
python3 "$here/kmacs-mcp.py" "$S" > "$tmp/out.jsonl" 2>"$tmp/err.log" <<EOF
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"kak_exec","arguments":{"cmds":"echo -to-file $tmp/toolfx -- driven-by-agent"}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"kak_session","arguments":{}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"kak_agents","arguments":{}}}
EOF
sleep 0.5

assert() { if [ "$2" = "$3" ]; then echo "  ok: $1 -> $3"; else echo "  FAIL: $1: expected [$2] got [$3]"; fails=$((fails+1)); fi; }

py() { python3 -c "$1" 2>&1; }

# initialize returned serverInfo
srv=$(py "
import json
for l in open('$tmp/out.jsonl'):
    m=json.loads(l)
    if m.get('id')==1: print(m['result']['serverInfo']['name'])
")
assert "initialize handshake" "kmacs-mcp" "$srv"

# tools/list served the editor-generated schemas
toolcount=$(py "
import json
for l in open('$tmp/out.jsonl'):
    m=json.loads(l)
    if m.get('id')==2:
        names=[t['name'] for t in m['result']['tools']]
        print('ok' if ('kak_exec' in names and 'kak_buffer_text' in names and 'kak_define_command' not in names) else 'bad')
")
assert "tools/list serves generated schemas" "ok" "$toolcount"

# tools/call kak_exec actually drove the editor
assert "tools/call drove the editor" "driven-by-agent" "$(cat "$tmp/toolfx" 2>/dev/null)"

# tools/call kak_session returned a result through the bridge
sess=$(py "
import json
for l in open('$tmp/out.jsonl'):
    m=json.loads(l)
    if m.get('id')==4: print(m['result']['content'][0]['text'])
")
assert "tools/call returns a result" "$S" "$sess"

# the bridge announced itself into the session roster (agents.scm), so it is a
# visible, addressable citizen — its own kak_agents tool call sees it.
roster=$(py "
import json
for l in open('$tmp/out.jsonl'):
    m=json.loads(l)
    if m.get('id')==5:
        t=m['result']['content'][0]['text']
        print('present' if 'mcp-$S' in t else 'absent:'+t)
")
assert "bridge announces itself as a session citizen" "present" "$roster"

# ---- capability confinement: same bridge, bound to the readonly profile ----
# a granted tool (kak_session) works; an ungranted one (kak_exec) is denied
# and its side effect never happens.
KMACS_PROFILE=readonly python3 "$here/kmacs-mcp.py" "$S" > "$tmp/ro.jsonl" 2>>"$tmp/err.log" <<EOF
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"kak_session","arguments":{}}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"kak_exec","arguments":{"cmds":"echo -to-file $tmp/pwnfx -- should-not-happen"}}}
EOF
sleep 0.5

# initialize advertises the bound profile
prof=$(py "
import json
for l in open('$tmp/ro.jsonl'):
    m=json.loads(l)
    if m.get('id')==1: print(m['result']['serverInfo'].get('profile'))
")
assert "confined bridge advertises its profile" "readonly" "$prof"

# granted tool still works under readonly. The capability boundary stringifies
# results (object->string) so no live scheme object escapes the sandbox, so a
# confined string result comes back in readable form (quoted).
rosess=$(py "
import json
for l in open('$tmp/ro.jsonl'):
    m=json.loads(l)
    if m.get('id')==2: print(m['result']['content'][0]['text'])
")
assert "readonly bridge: granted tool works" "\"$S\"" "$rosess"

# ungranted tool is denied AND its side effect did not occur
rodeny=$(py "
import json
for l in open('$tmp/ro.jsonl'):
    m=json.loads(l)
    if m.get('id')==3:
        t=m['result']['content'][0]['text']
        print('denied' if 'capability-denied' in t else 'LEAKED:'+t)
")
assert "readonly bridge: ungranted tool denied" "denied" "$rodeny"
assert "readonly bridge: denied tool had no side effect" "" "$(cat "$tmp/pwnfx" 2>/dev/null)"

# ---- genuine client: the bridge attaches as a real kakoune client ----------
# with KMACS_CLIENT=1 the agent is a first-class client, so a tool call runs in
# its context: kak_current_client returns the agent name (it is "" in -p mode).
KMACS_CLIENT=1 python3 "$here/kmacs-mcp.py" "$S" > "$tmp/cl.jsonl" 2>>"$tmp/err.log" <<EOF
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"kak_current_client","arguments":{}}}
EOF
sleep 0.5

clflag=$(py "
import json
for l in open('$tmp/cl.jsonl'):
    m=json.loads(l)
    if m.get('id')==1: print(m['result']['serverInfo'].get('client'))
")
assert "bridge advertises genuine-client mode" "True" "$clflag"

curclient=$(py "
import json
for l in open('$tmp/cl.jsonl'):
    m=json.loads(l)
    if m.get('id')==2: print(m['result']['content'][0]['text'])
")
assert "attached bridge: tool runs in the agent's client context" "mcp-$S" "$curclient"

echo "kill!" | "$kak" -p "$S"; sleep 0.3; kill "$kakpid" 2>/dev/null; wait "$kakpid" 2>/dev/null
rm -rf "$tmp"
echo
if [ "$fails" -eq 0 ]; then echo "all bridge tests passed"; else echo "$fails bridge test(s) FAILED"; cat "$tmp/err.log" 2>/dev/null; exit 1; fi
