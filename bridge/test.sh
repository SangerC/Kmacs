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

echo "kill!" | "$kak" -p "$S"; sleep 0.3; kill "$kakpid" 2>/dev/null; wait "$kakpid" 2>/dev/null
rm -rf "$tmp"
echo
if [ "$fails" -eq 0 ]; then echo "all bridge tests passed"; else echo "$fails bridge test(s) FAILED"; cat "$tmp/err.log" 2>/dev/null; exit 1; fi
