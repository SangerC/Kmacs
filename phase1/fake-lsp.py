#!/usr/bin/env python3
"""A deterministic fake language server for the phase-1 LSP e2e tests.

Speaks real JSON-RPC over stdio with Content-Length framing, and maintains
real document state so incremental sync is genuinely exercised:
- initialize            -> capabilities (INCREMENTAL sync, definitionProvider)
- textDocument/didOpen  -> store text; publish "opened v<version> len<len>"
- textDocument/didChange-> APPLY the contentChanges events to the stored
                           text (range events spliced in order; a rangeless
                           event replaces wholesale); publish
                           "isynced v.. len.." (incremental) or
                           "fsynced v.. len.." (full); if a dump path was
                           given on argv, write the reconstructed text there
                           so tests can prove byte-identity with the buffer
- textDocument/definition -> one fixed location (file:///DEF/target.c 41:2)
- shutdown / exit       -> the polite goodbye
"""
import json
import os
import sys

DUMP = sys.argv[1] if len(sys.argv) > 1 else None
FORCE_ENC = os.environ.get("KMACS_FAKE_ENC")  # e.g. "utf-16" to refuse utf-8
TAG = os.environ.get("KMACS_FAKE_TAG", "")    # distinguishes multiple instances
docs = {}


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


def diag(uri, message, version):
    send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
          "params": {"uri": uri, "version": version, "diagnostics": [
              {"range": {"start": {"line": 0, "character": 0},
                         "end": {"line": 0, "character": 3}},
               "severity": 1, "message": message}]}})


def offset(text, pos):
    lines = text.split("\n")
    return sum(len(l) + 1 for l in lines[:pos["line"]]) + pos["character"]


def apply_event(text, event):
    if "range" not in event:
        return event["text"]
    start = offset(text, event["range"]["start"])
    end = offset(text, event["range"]["end"])
    return text[:start] + event["text"] + text[end:]


while True:
    msg = read_msg()
    if msg is None:
        break
    method = msg.get("method")
    if method == "initialize":
        # honor positionEncoding negotiation: pick utf-8 if the client offers
        offered = (msg["params"].get("capabilities", {})
                   .get("general", {}).get("positionEncodings", []))
        encoding = FORCE_ENC or ("utf-8" if "utf-8" in offered else "utf-16")
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": {"capabilities": {"textDocumentSync": 2,
                                          "definitionProvider": True,
                                          "positionEncoding": encoding},
                         "serverInfo": {"name": "fake-lsp"}}})
    elif method == "textDocument/didOpen":
        td = msg["params"]["textDocument"]
        docs[td["uri"]] = td["text"]
        diag(td["uri"], "opened v%d len%d" % (td["version"], len(td["text"])), td["version"])
    elif method == "textDocument/didChange":
        td = msg["params"]["textDocument"]
        uri = td["uri"]
        text = docs.get(uri, "")
        mode = "f"
        for event in msg["params"]["contentChanges"]:
            if "range" in event:
                mode = "i"
            text = apply_event(text, event)
        docs[uri] = text
        if DUMP:
            with open(DUMP, "w") as f:
                f.write(text)
        diag(uri, "%ssynced v%d len%d" % (mode, td["version"], len(text)), td["version"])
    elif method == "textDocument/definition":
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": [{"uri": "file:///DEF/target.c",
                          "range": {"start": {"line": 41, "character": 2},
                                    "end": {"line": 41, "character": 5}}}]})
    elif method == "textDocument/references":
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": [{"uri": "file:///REF/a.c",
                          "range": {"start": {"line": 4, "character": 1},
                                    "end": {"line": 4, "character": 5}}},
                         {"uri": "file:///REF/b.c",
                          "range": {"start": {"line": 9, "character": 3},
                                    "end": {"line": 9, "character": 7}}}]})
    elif method == "textDocument/completion":
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": {"isIncomplete": False, "items": [
                  {"label": "kmacs_alpha", "detail": "int",
                   "insertText": "kmacs_alpha"},
                  {"label": "kmacs_beta", "detail": "void"}]}})
    elif method == "textDocument/rename":
        # rename every open document's leading token [0,0)-(0,4) to newName,
        # as a documentChanges WorkspaceEdit — proves cross-file atomicity
        new = msg["params"]["newName"]
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": {"documentChanges": [
                  {"textDocument": {"uri": uri, "version": None},
                   "edits": [{"range": {"start": {"line": 0, "character": 0},
                                        "end": {"line": 0, "character": 4}},
                              "newText": new}]}
                  for uri in sorted(docs)]}})
    elif method == "textDocument/codeAction":
        uri = msg["params"]["textDocument"]["uri"]
        send({"jsonrpc": "2.0", "id": msg["id"], "result": [
            {"title": "Replace leading token with FIXED",
             "kind": "quickfix",
             "edit": {"documentChanges": [
                 {"textDocument": {"uri": uri, "version": None},
                  "edits": [{"range": {"start": {"line": 0, "character": 0},
                                       "end": {"line": 0, "character": 4}},
                             "newText": "FIXED"}]}]}},
            {"title": "Server-side command action",
             "command": {"title": "run", "command": "fake.doThing",
                         "arguments": [uri]}}]})
    elif method == "workspace/executeCommand":
        # do the work server-side, then push the result back as an applyEdit
        # (a server->client request the client must apply and ack)
        args = msg["params"].get("arguments", [])
        if args:
            send({"jsonrpc": "2.0", "id": 9001, "method": "workspace/applyEdit",
                  "params": {"edit": {"documentChanges": [
                      {"textDocument": {"uri": args[0], "version": None},
                       "edits": [{"range": {"start": {"line": 0, "character": 0},
                                            "end": {"line": 0, "character": 4}},
                                  "newText": "CMDEDIT"}]}]}}})
        send({"jsonrpc": "2.0", "id": msg["id"], "result": None})
    elif method == "workspace/symbol":
        # symbols are tagged per instance so a multi-instance fan-out shows a
        # distinguishable merge; the untagged default keeps the single tests
        if TAG:
            send({"jsonrpc": "2.0", "id": msg["id"], "result": [
                {"name": "sym_" + TAG, "kind": 12,
                 "location": {"uri": "file:///SYM/%s.c" % TAG,
                              "range": {"start": {"line": 1, "character": 0},
                                        "end": {"line": 1, "character": 3}}}}]})
        else:
            send({"jsonrpc": "2.0", "id": msg["id"], "result": [
                {"name": "main", "kind": 12,
                 "location": {"uri": "file:///SYM/a.c",
                              "range": {"start": {"line": 2, "character": 0},
                                        "end": {"line": 2, "character": 4}}}},
                {"name": "helper", "kind": 12,
                 "location": {"uri": "file:///SYM/b.c",
                              "range": {"start": {"line": 7, "character": 0},
                                        "end": {"line": 7, "character": 6}}}}]})
    elif method == "textDocument/hover":
        send({"jsonrpc": "2.0", "id": msg["id"],
              "result": {"contents": {"kind": "markdown",
                                      "value": "fake hover: TODO is doomed"}}})
    elif method == "shutdown":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": None})
    elif method == "exit":
        break
