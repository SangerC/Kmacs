#!/usr/bin/env python3
"""A deterministic fake language server for the phase-1 LSP e2e tests.

Speaks real JSON-RPC over stdio with Content-Length framing. Behavior:
- initialize          -> capabilities (full-text sync, definitionProvider)
- textDocument/didOpen  -> publishDiagnostics: "opened v<version> len<len>"
- textDocument/didChange-> publishDiagnostics: "synced v<version> len<len>"
- textDocument/definition -> one fixed location (file:///DEF/target.c 41:2)
- shutdown            -> null result;  exit -> terminate
Everything the tests assert flows through the same framing/parsing path a
real server would use.
"""
import json
import sys


def read_msg():
    headers = {}
    line = sys.stdin.buffer.readline()
    while line and line.strip():
        key, value = line.decode().split(":", 1)
        headers[key.strip().lower()] = value.strip()
        line = sys.stdin.buffer.readline()
    if not line:
        return None
    length = int(headers.get("content-length", 0))
    body = sys.stdin.buffer.read(length)
    if len(body) < length:
        return None
    return json.loads(body)


def send(obj):
    body = json.dumps(obj).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()


def diag(uri, message):
    send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
          "params": {"uri": uri, "diagnostics": [
              {"range": {"start": {"line": 0, "character": 0},
                         "end": {"line": 0, "character": 3}},
               "severity": 1, "message": message}]}})


while True:
    msg = read_msg()
    if msg is None:
        break
    method = msg.get("method")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": {"capabilities": {"textDocumentSync": 1,
                                          "definitionProvider": True},
                         "serverInfo": {"name": "fake-lsp"}}})
    elif method == "textDocument/didOpen":
        td = msg["params"]["textDocument"]
        diag(td["uri"], "opened v%d len%d" % (td["version"], len(td["text"])))
    elif method == "textDocument/didChange":
        td = msg["params"]["textDocument"]
        text = msg["params"]["contentChanges"][0]["text"]
        diag(td["uri"], "synced v%d len%d" % (td["version"], len(text)))
    elif method == "textDocument/definition":
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": [{"uri": "file:///DEF/target.c",
                          "range": {"start": {"line": 41, "character": 2},
                                    "end": {"line": 41, "character": 5}}}]})
    elif method == "shutdown":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": None})
    elif method == "exit":
        break
