#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
capability_map=$test_tmp/capabilities
server_log=$test_tmp/server.log
server_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    for path in "$socket_path" "$capability_map" "$server_log" \
                "$test_tmp/readonly.jsonl" "$test_tmp/editor.jsonl" \
                "$test_tmp/hostile.jsonl" "$test_tmp/hostile.err" \
                "$test_tmp/refactor.jsonl"; do
        [ ! -e "$path" ] || rm "$path"
    done
    rmdir "$test_tmp" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

printf '%s\n' 'readonly-agent readonly' 'editor-agent editor' 'hostile-agent readonly' \
    'refactor-agent editor' >"$capability_map"
bin/kmacs-core --server kmacs.scm abc "$socket_path" "$capability_map" \
    >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

KMACS_SOCKET=$socket_path KMACS_CLIENT=readonly-agent ./kmacs-mcp.py \
    >"$test_tmp/readonly.jsonl" <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"core_buffer_text","arguments":{}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"set_selections","arguments":{"ranges":[[0,1]]}}}
EOF

KMACS_SOCKET=$socket_path KMACS_CLIENT=editor-agent ./kmacs-mcp.py \
    >"$test_tmp/editor.jsonl" <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_selections","arguments":{"ranges":[[0,1]]}}}
EOF

# A realistic agent refactor over the SAME signed surface a human uses: locate
# a symbol with a regex, rewrite every occurrence with a capture reference, and
# read the result back. This is the AI-native claim in concrete form — the
# agent drives the editor's own operations, not a parallel text-manipulation API.
KMACS_SOCKET=$socket_path KMACS_CLIENT=refactor-agent ./kmacs-mcp.py \
    >"$test_tmp/refactor.jsonl" <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"regex_matches","arguments":{"pattern":"get_([a-z]+)","text":"get_name get_age"}}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"regex_replace_all","arguments":{"pattern":"([a-c])","template":"<\\1>"}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"core_buffer_text","arguments":{}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"pipe_selections","arguments":{"command":"tr a-z A-Z"}}}
EOF

python3 - "$test_tmp/refactor.jsonl" <<'PY'
import json
import sys

replies = {item["id"]: item for item in map(json.loads, open(sys.argv[1])) if "id" in item}
# the agent can locate matches and rewrite them through the signed surface
assert replies[2]["result"]["content"][0]["text"] == '((0 8) (9 16))', replies[2]
assert replies[3]["result"]["content"][0]["text"] == '3', replies[3]
assert replies[4]["result"]["content"][0]["text"] == '"<a><b><c>"', replies[4]
# but arbitrary shell is Tier A and never reachable, even for an editor agent
assert replies[5]["result"]["isError"] is True, replies[5]
PY

python3 - "$test_tmp/readonly.jsonl" "$test_tmp/editor.jsonl" <<'PY'
import json
import sys

readonly = {item["id"]: item for item in map(json.loads, open(sys.argv[1]))}
editor = {item["id"]: item for item in map(json.loads, open(sys.argv[2]))}
assert readonly[1]["result"]["serverInfo"]["name"] == "kmacs-phase2"
readonly_names = {tool["name"] for tool in readonly[2]["result"]["tools"]}
assert "core_buffer_text" in readonly_names
assert "set_selections" not in readonly_names
assert readonly[3]["result"]["content"][0]["text"] == '"abc"'
assert readonly[4]["result"]["isError"] is True
editor_names = {tool["name"] for tool in editor[2]["result"]["tools"]}
assert "set_selections" in editor_names
assert editor[3]["result"]["content"][0]["text"] == '((0 1))'
PY

# A malformed line must cost that line and nothing else. Parsing sat outside
# the handler, so ONE bad line killed the bridge with a Python traceback and
# every later request went unanswered -- and a truncated write from the agent
# host is enough to produce one. JSON-RPC has an answer for exactly this: a
# -32700 with a null id.
KMACS_SOCKET=$socket_path KMACS_CLIENT=hostile-agent ./kmacs-mcp.py \
    >"$test_tmp/hostile.jsonl" 2>"$test_tmp/hostile.err" <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{
}
[]
null
3
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":[1,2]}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"core_buffer_slice","arguments":null}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"no_such_tool","arguments":{}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call"}
{"jsonrpc":"2.0","id":6,"method":"core_buffer_text"}
{"jsonrpc":"2.0","id":999,"method":"tools/call","params":{"name":"core_buffer_text","arguments":{}}}
EOF

python3 - "$test_tmp/hostile.jsonl" "$test_tmp/hostile.err" <<'PY'
import json
import sys

lines = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
errors = open(sys.argv[2]).read()
assert "Traceback" not in errors, errors
answers = {item.get("id"): item for item in lines if item.get("id") is not None}
# the request AFTER all of it is what proves the bridge survived
assert answers[999]["result"]["content"][0]["text"].startswith('"'), answers.get(999)
# a parse error is reported, not raised, and carries a null id
parse_errors = [item for item in lines
                if item.get("id") is None
                and item.get("error", {}).get("code") == -32700]
assert parse_errors, lines
# valid JSON that is not an object is an invalid request, not a crash
assert any(item.get("error", {}).get("code") == -32600 for item in lines), lines
# a tool call with the wrong shape of params, missing arguments, or an unknown
# name comes back as a tool error rather than as an exit
assert answers[2]["result"]["isError"] is True, answers[2]
assert answers[3]["result"]["isError"] is True, answers[3]
assert answers[4]["result"]["isError"] is True, answers[4]
assert answers[5]["result"]["isError"] is True, answers[5]
assert answers[6]["error"]["code"] == -32601, answers[6]
PY

./kmacs-client.py --client stop "$socket_path" '(core-stop)' >/dev/null 2>&1 || true
kill "$server_pid" 2>/dev/null || true
wait "$server_pid" 2>/dev/null || true
server_pid=
printf 'phase2 MCP bridge: ok\n'
