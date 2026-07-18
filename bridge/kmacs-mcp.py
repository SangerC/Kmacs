#!/usr/bin/env python3
"""kmacs MCP bridge — exposes a kmacs session's FFI to an agent harness.

Speaks MCP (JSON-RPC 2.0 over stdio) to a harness on one side and drives a
kmacs session via `kak -p` on the other. The tool list is the schema
projection the editor generates from its own FFI signatures
(`kak-tool-schemas`) — DESIGN §4.2, one API surface for both the extension
language and models. This is Tier B: an out-of-process consumer in any
language, here Python.

Mechanics:
  - `kak -p` is fire-and-forget, so the session replies over a real stream
    (DESIGN §7.3): the bridge listens on a per-request unix socket and the
    editor connects back via (kak-reply-send). The read blocks until the reply
    is complete — no polling, no half-written file to race. The same channel
    takes host:port for a remote / SSH-tunneled session.
  - Scheme to evaluate is written to a file and `load`ed, so no kak %{} or
    shell quoting can be broken by the payload.

Capability confinement (§4.6): set KMACS_PROFILE to a capability profile
(e.g. readonly or editor) and every tool call is evaluated in that profile's
injected world via (kak-eval-capability ...) — the agent can touch only its
granted primitives, and an ungranted call returns a structured
capability-denied error instead of executing. The bridge's own schema fetch
stays trusted. Unset KMACS_PROFILE keeps the v1 trusted-connection behavior.
"""
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import uuid

SESSION = os.environ.get("KMACS_SESSION") or (sys.argv[1] if len(sys.argv) > 1 else None)
KAK = os.environ.get("KAK", "kak")
PROFILE = os.environ.get("KMACS_PROFILE")  # None = trusted; else confine tool calls
AGENT = os.environ.get("KMACS_AGENT") or ("mcp-" + (SESSION or "agent"))
# KMACS_CLIENT truthy => attach as a genuine kakoune client (dummy UI) named
# AGENT, so the agent shows in native client lists, takes evaluate-commands
# -client directly, and has a real viewport tool calls operate in. Unset =>
# stateless -p mode (fine for context-free tools), the v1 default.
ATTACH = (os.environ.get("KMACS_CLIENT", "").lower() in ("1", "true", "yes"))
REPLYDIR = tempfile.mkdtemp(prefix="kmacs-mcp-")

_schemas_by_name = {}  # mcp tool name -> schema dict
_client_proc = None    # the attached kakoune client process, if any


def kak_send(cmds: str) -> None:
    subprocess.run([KAK, "-p", SESSION], input=cmds.encode(), check=False)


def in_client(cmd: str) -> str:
    """Wrap a command to run in the agent's client context when attached.

    Running tool evals via `evaluate-commands -client AGENT` gives them the
    agent's real buffer/selection/viewport (and makes the agent a first-class
    client). The agent client carries no bound capability profile, so the
    trusted reply-writing part of the program still works; confinement stays
    with the (kak-eval-capability ...) wrapper inside `cmd`.
    """
    if not ATTACH:
        return cmd
    return "evaluate-commands -client %s %%{ %s }" % (AGENT, cmd)


def attach_client(timeout: float = 4.0) -> None:
    """Attach a headless (dummy-UI) kakoune client named AGENT and wait for it."""
    global _client_proc
    _client_proc = subprocess.Popen(
        [KAK, "-c", SESSION, "-ui", "dummy", "-e", "rename-client %s" % AGENT],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        env={**os.environ, "TERM": "dumb"})
    marker = os.path.join(REPLYDIR, "clients")
    deadline = time.time() + timeout
    while time.time() < deadline:
        kak_send("echo -to-file %s %%val{client_list}" % marker)
        try:
            if AGENT in open(marker).read():
                return
        except OSError:
            pass
        time.sleep(0.1)


def detach_client() -> None:
    """Quit the agent client cleanly, then reap the process."""
    if _client_proc is None:
        return
    kak_send("evaluate-commands -client %s quit!" % AGENT)
    try:
        _client_proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        _client_proc.terminate()


def scheme_str(s: str) -> str:
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"') + '"'


def announce(status: str, tool: str = None) -> None:
    """Publish this agent's presence/status to the session roster (agents.scm).

    Announcement is trusted bridge infrastructure — not wrapped in a capability
    profile — so a confined agent still becomes visible and steerable without
    needing kak-agent-* granted. Fire-and-forget; the roster is best-effort.
    The values are controlled (agent name, profile, status, tool name), so a
    simple `s7 %{...}` cannot be broken by untrusted payload.
    """
    info = '(list (cons "profile" %s) (cons "status" %s))' % (
        scheme_str(PROFILE or "trusted"), scheme_str(status))
    kak_send("s7 %%{(kak-agent-announce %s %s)}" % (scheme_str(AGENT), info))
    if tool:
        kak_send('s7 %%{(kak-agent-set %s "tool" %s)}' % (scheme_str(AGENT), scheme_str(tool)))


def eval_capture(expr: str, timeout: float = 5.0, profile: str = None) -> str:
    """Evaluate a scheme expression in the session, return its result.

    The session replies over a real stream (DESIGN §7.3): the bridge listens on
    a per-request unix socket and the editor connects back via (kak-reply-send),
    so the read blocks until the reply is complete — no polling, no half-written
    file to race. The same channel takes host:port for a remote/SSH-tunneled
    session; only the address the bridge advertises would change.

    When `profile` is set, `expr` is evaluated confined via
    (kak-eval-capability profile ...) — the tool call runs in the profile's
    injected world, while the outer program that sends the reply stays trusted
    (a confined profile cannot open sockets). Errors, including capability
    denials, come back as the reply string.
    """
    token = uuid.uuid4().hex
    sockpath = os.path.join(REPLYDIR, token + ".sock")
    exprf = os.path.join(REPLYDIR, token + ".scm")
    if profile:
        # kak-eval-capability catches internally and returns a string
        inner = "(kak-eval-capability %s %s)" % (scheme_str(profile), scheme_str(expr))
    else:
        inner = ('(catch #t (lambda () %s)'
                 ' (lambda (t i) (string-append "error: " (object->string t)'
                 ' " " (object->string i))))') % expr
    # a string value is sent as-is; any other value is rendered readably
    program = ('(let ((v %s))'
               ' (kak-reply-send %s (if (string? v) v (object->string v))))') % (
        inner, scheme_str(sockpath))
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sockpath)
    srv.listen(1)
    srv.settimeout(timeout)
    try:
        with open(exprf, "w") as f:
            f.write(program)
        kak_send(in_client('s7 %%{(load "%s")}' % exprf))
        try:
            conn, _ = srv.accept()
        except socket.timeout:
            raise TimeoutError("no reply for: " + expr)
        with conn:
            conn.settimeout(timeout)
            chunks = []
            while True:
                b = conn.recv(65536)
                if not b:
                    break
                chunks.append(b)
        return b"".join(chunks).decode("utf-8", "replace")
    finally:
        srv.close()
        try:
            os.unlink(sockpath)
        except OSError:
            pass


def load_schemas():
    global _schemas_by_name
    tools = json.loads(eval_capture("(kak-tool-schemas)"))
    _schemas_by_name = {t["name"]: t for t in tools}
    return tools


def build_call(name: str, arguments: dict) -> str:
    """Translate an MCP tool call into a scheme expression."""
    schema = _schemas_by_name[name]
    fn = name.replace("_", "-")
    props = schema["inputSchema"]["properties"]
    order = schema["inputSchema"].get("required", list(props.keys()))
    args = []
    for pname in order:
        val = arguments.get(pname)
        typ = props[pname].get("type", "string")
        if typ == "integer":
            args.append(str(int(val)))
        elif typ == "boolean":
            args.append("#t" if val else "#f")
        elif typ == "array":
            args.append("(list " + " ".join(scheme_str(x) for x in (val or [])) + ")")
        else:
            args.append(scheme_str(val))
    return "(" + " ".join([fn] + args) + ")"


# ---- JSON-RPC / MCP loop -------------------------------------------------

def respond(rid, result):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": rid, "result": result}) + "\n")
    sys.stdout.flush()


def respond_error(rid, code, message):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": rid,
                                 "error": {"code": code, "message": message}}) + "\n")
    sys.stdout.flush()


def handle(msg):
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        if ATTACH:
            attach_client()      # become a genuine kakoune client
            # keep the roster location live from the agent client's own context
            kak_send('evaluate-commands -client %s %%{ s7 %%{(kak-agent-autosync %s)} }'
                     % (AGENT, scheme_str(AGENT)))
        announce("idle")         # become a visible citizen of the session roster
        respond(rid, {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "kmacs-mcp", "version": "0.1",
                           "profile": PROFILE or "trusted", "agent": AGENT,
                           "client": ATTACH},
        })
    elif method == "notifications/initialized":
        pass  # notification, no reply
    elif method == "tools/list":
        respond(rid, {"tools": load_schemas()})
    elif method == "tools/call":
        params = msg.get("params", {})
        name = params.get("name")
        arguments = params.get("arguments", {})
        try:
            if not _schemas_by_name:
                load_schemas()
            announce("working", tool=name)
            result = eval_capture(build_call(name, arguments), profile=PROFILE)
            respond(rid, {"content": [{"type": "text", "text": result}]})
        except Exception as e:  # noqa: BLE001 — surface as MCP tool error
            respond(rid, {"content": [{"type": "text", "text": "error: %s" % e}],
                          "isError": True})
        finally:
            announce("idle")
    elif rid is not None:
        respond_error(rid, -32601, "method not found: %s" % method)


def main():
    if not SESSION:
        sys.stderr.write("usage: KMACS_SESSION=<name> kmacs-mcp.py  (or pass session as arg1)\n")
        return 2
    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                handle(json.loads(line))
            except json.JSONDecodeError:
                continue
    finally:
        kak_send("s7 %%{(kak-agent-forget %s)}" % scheme_str(AGENT))  # leave the roster
        detach_client()
    return 0


if __name__ == "__main__":
    sys.exit(main())
