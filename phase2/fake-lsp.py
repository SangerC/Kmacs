#!/usr/bin/env python3
"""A minimal hermetic LSP server for phase-2 lsp-test.sh.

It speaks just enough of the protocol to exercise the client's handshake,
buffer sync, and diagnostics path: it negotiates utf-8, and on didOpen it
publishes one diagnostic anchored to the start of the file. No language
intelligence, no dependencies — the point is a deterministic peer.
"""
import json
import sys
import time

TAG = sys.argv[1] if len(sys.argv) > 1 else ""


def read_message():
    headers = {}
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        text = line.decode("ascii")
        if text in ("\r\n", "\n"):
            break
        if ":" in text:
            key, value = text.split(":", 1)
            headers[key.strip().lower()] = value.strip()
    length = int(headers.get("content-length", 0))
    body = sys.stdin.buffer.read(length)
    if not body:
        return None
    return json.loads(body.decode("utf-8"))


def send(message):
    data = json.dumps(message).encode("utf-8")
    sys.stdout.buffer.write(b"Content-Length: " + str(len(data)).encode() + b"\r\n\r\n" + data)
    sys.stdout.buffer.flush()


def location(uri, line, character):
    return {"uri": uri, "range": {"start": {"line": line, "character": character},
                                  "end": {"line": line, "character": character + 1}}}


def byte_offset(text, position):
    lines = text.splitlines(keepends=True)
    line = min(position["line"], len(lines) - 1)
    return len("".join(lines[:line]).encode()) + position["character"]


def main():
    open_uri = None
    document = ""
    while True:
        message = read_message()
        if message is None:
            break
        method = message.get("method")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"capabilities": {"positionEncoding": "utf-8",
                                              "textDocumentSync": 2}}})
        elif method == "textDocument/didOpen":
            open_uri = message["params"]["textDocument"]["uri"]
            document = message["params"]["textDocument"]["text"]
            send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
                  "params": {"uri": open_uri,
                             "version": message["params"]["textDocument"]["version"],
                             "diagnostics": [
                      {"range": {"start": {"line": 0, "character": 0},
                                 "end": {"line": 0, "character": 1}},
                       "severity": 1, "message": "boom"}]}})
        elif method == "textDocument/didChange":
            incremental = all("range" in change
                              for change in message["params"]["contentChanges"])
            for change in message["params"]["contentChanges"]:
                if "range" not in change:
                    document = change["text"]
                else:
                    start = byte_offset(document, change["range"]["start"])
                    end = byte_offset(document, change["range"]["end"])
                    data = document.encode()
                    document = (data[:start] + change["text"].encode() + data[end:]).decode()
            send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
                  "params": {"uri": open_uri,
                             "version": message["params"]["textDocument"]["version"],
                             "diagnostics": [
                      {"range": {"start": {"line": 0, "character": 0},
                                 "end": {"line": 0, "character": 1}},
                       "severity": 3,
                       "message": ("incremental:" if incremental else "full:") + document}]}})
        elif method == "textDocument/definition":
            # jump to line 0, character 2 of the same document
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": location(open_uri, 0, 2)})
        elif method == "textDocument/references":
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": [location(open_uri, 1, 0), location(open_uri, 0, 2)]})
        elif method == "textDocument/hover":
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"contents": "hovered"}})
        elif method == "textDocument/completion":
            time.sleep(0.03)  # leave a deterministic window for stale-reply tests
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"isIncomplete": False, "items": [
                      {"label": "maxAX", "insertText": "maxAX"},
                      {"label": "AXIOM", "textEdit": {"newText": "AXIOM",
                                                        "range": {
                          "start": message["params"]["position"],
                          "end": message["params"]["position"]}}}]}})
        elif method == "workspace/symbol":
            prefix = f"{TAG}_" if TAG else ""
            send({"jsonrpc": "2.0", "id": message["id"], "result": [
                {"name": prefix + "hello_symbol", "kind": 12,
                 "location": location(open_uri, 0, 2)},
                {"name": prefix + "line_symbol", "kind": 12,
                 "location": location(open_uri, 1, 0)}]})
        elif method == "shutdown":
            send({"jsonrpc": "2.0", "id": message["id"], "result": None})
        elif method == "exit":
            break


if __name__ == "__main__":
    main()
