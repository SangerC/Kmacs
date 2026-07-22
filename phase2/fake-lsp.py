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


def inlay_result(request_id, version, count):
    return {"jsonrpc": "2.0", "id": request_id, "result": [
        {"position": {"line": 0, "character": 1},
         "label": [{"value": ": "},
                   {"value": "text@" + str(version) + "#" + str(count)}],
         "kind": 2}]}


def byte_offset(text, position):
    lines = text.splitlines(keepends=True)
    line = min(position["line"], len(lines) - 1)
    return len("".join(lines[:line]).encode()) + position["character"]


def main():
    open_uri = None
    document = ""
    documents = {}
    versions = {}
    client_requests = {"configuration": False, "registration": False,
                       "folders": False, "hint-refresh": False,
                       "refresh-order": True}
    held_hint = None
    inlay_count = 0
    refresh_sent = False
    refresh_pending = False
    while True:
        message = read_message()
        if message is None:
            break
        method = message.get("method")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"capabilities": {"positionEncoding": "utf-8",
                                              "textDocumentSync": 2,
                                              "inlayHintProvider": True}}})
        elif method == "initialized":
            send({"jsonrpc": "2.0", "id": 900,
                  "method": "workspace/configuration",
                  "params": {"items": [{"section": "phase2"},
                                        {"section": "missing"}]}})
            send({"jsonrpc": "2.0", "id": 901,
                  "method": "client/registerCapability",
                  "params": {"registrations": []}})
            send({"jsonrpc": "2.0", "id": 902,
                  "method": "workspace/workspaceFolders", "params": {}})
        elif method is None and message.get("id") == 900:
            client_requests["configuration"] = (
                message.get("result") == [{"enabled": True}, None])
        elif method is None and message.get("id") == 901:
            client_requests["registration"] = (
                "result" in message and message["result"] is None)
        elif method is None and message.get("id") == 902:
            folders = message.get("result") or []
            client_requests["folders"] = bool(
                folders and folders[0].get("uri", "").startswith("file://"))
        elif method is None and message.get("id") == 903:
            client_requests["hint-refresh"] = (
                "result" in message and message["result"] is None)
            refresh_pending = False
        elif method == "textDocument/didOpen":
            open_uri = message["params"]["textDocument"]["uri"]
            document = message["params"]["textDocument"]["text"]
            documents[open_uri] = document
            versions[open_uri] = message["params"]["textDocument"]["version"]
            send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
                  "params": {"uri": open_uri,
                             "version": message["params"]["textDocument"]["version"],
                             "diagnostics": [
                      {"range": {"start": {"line": 0, "character": 0},
                                 "end": {"line": 0, "character": 1}},
                       "severity": 1, "message": "boom"}]}})
        elif method == "textDocument/didChange":
            change_uri = message["params"]["textDocument"]["uri"]
            document = documents[change_uri]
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
                  "params": {"uri": change_uri,
                             "version": message["params"]["textDocument"]["version"],
                             "diagnostics": [
                      {"range": {"start": {"line": 0, "character": 0},
                                 "end": {"line": 0, "character": 1}},
                       "severity": 3,
                       "message": ("incremental:" if incremental else "full:") + document}]}})
            documents[change_uri] = document
            versions[change_uri] = message["params"]["textDocument"]["version"]
        elif method == "textDocument/definition":
            # jump to line 0, character 2 of the same document
            time.sleep(0.03)  # deterministic stale-position race window
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": location(open_uri, 0, 2)})
        elif method == "textDocument/references":
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": [location(open_uri, 1, 0), location(open_uri, 0, 2)]})
        elif method == "textDocument/hover":
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"contents": (
                      "hovered" if all(client_requests.values())
                      else "server-request-failed:" + ",".join(
                          key for key, value in client_requests.items() if not value))}})
        elif method == "textDocument/inlayHint":
            if refresh_pending:
                client_requests["refresh-order"] = False
            uri = message["params"]["textDocument"]["uri"]
            inlay_count += 1
            response = inlay_result(message["id"], versions[uri], inlay_count)
            if versions[uri] >= 3 and held_hint is None:
                held_hint = response
            elif held_hint is not None:
                send(response)
                send(held_hint)
                held_hint = None
            else:
                send(response)
            if not refresh_sent:
                refresh_sent = True
                refresh_pending = True
                send({"jsonrpc": "2.0", "id": 903,
                      "method": "workspace/inlayHint/refresh", "params": {}})
        elif method == "textDocument/completion":
            time.sleep(0.03)  # leave a deterministic window for stale-reply tests
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"isIncomplete": False, "items": [
                      {"label": "maxAX", "insertText": "maxAX"},
                      {"label": "AXIOM", "textEdit": {"newText": "AXIOM",
                                                        "range": {
                          "start": message["params"]["position"],
                          "end": message["params"]["position"]}}}]}})
        elif method == "textDocument/rename":
            uri = message["params"]["textDocument"]["uri"]
            other = uri.replace("rename-a.txt", "rename-b.txt")
            new_name = message["params"]["newName"]
            if new_name == "stale":
                time.sleep(0.03)
            send({"jsonrpc": "2.0", "id": message["id"],
                  "result": {"documentChanges": [
                      {"textDocument": {"uri": uri, "version": versions[uri]},
                       "edits": [{"range": {"start": {"line": 0, "character": 0},
                                             "end": {"line": 0, "character": 4}},
                                  "newText": new_name}]},
                      {"textDocument": {"uri": other, "version": versions[other]},
                       "edits": [{"range": {"start": {"line": 0, "character": 0},
                                             "end": {"line": 0, "character": 4}},
                                  "newText": new_name}]}]}})
        elif method == "textDocument/formatting":
            time.sleep(0.03)  # deterministic stale-format response window
            send({"jsonrpc": "2.0", "id": message["id"], "result": [
                {"range": {"start": {"line": 0, "character": 0},
                           "end": {"line": 0, "character": 5}},
                 "newText": "pretty"}]})
        elif method == "textDocument/rangeFormatting":
            options = message["params"]["options"]
            replacement = ("RANGE2" if options == {"tabSize": 2,
                                                     "insertSpaces": False}
                           else "RANGE")
            send({"jsonrpc": "2.0", "id": message["id"], "result": [
                {"range": message["params"]["range"], "newText": replacement}]})
        elif method == "textDocument/codeAction":
            uri = message["params"]["textDocument"]["uri"]
            other = uri.replace("rename-a.txt", "rename-b.txt")
            send({"jsonrpc": "2.0", "id": message["id"], "result": [
                {"title": "Fix name", "kind": "quickfix",
                 "edit": {"documentChanges": [
                     {"textDocument": {"uri": uri, "version": versions[uri]},
                      "edits": [{"range": {"start": {"line": 0, "character": 0},
                                            "end": {"line": 0, "character": 7}},
                                 "newText": "fixed"}]}]}},
                {"title": "Server command", "kind": "refactor",
                 "command": {"title": "server", "command": "fake.apply",
                             "arguments": [other]}}]})
        elif method == "workspace/executeCommand":
            target = message["params"]["arguments"][0]
            send({"jsonrpc": "2.0", "id": 9001, "method": "workspace/applyEdit",
                  "params": {"edit": {"documentChanges": [
                      {"textDocument": {"uri": target, "version": versions[target]},
                       "edits": [{"range": {"start": {"line": 0, "character": 0},
                                             "end": {"line": 0, "character": 0}},
                                  "newText": "server-"}]}]}}})
            send({"jsonrpc": "2.0", "id": message["id"], "result": None})
        elif method == "textDocument/documentSymbol":
            send({"jsonrpc": "2.0", "id": message["id"], "result": [
                {"name": "Document", "kind": 2,
                 "range": {"start": {"line": 0, "character": 0},
                           "end": {"line": 1, "character": 1}},
                 "selectionRange": {"start": {"line": 0, "character": 0},
                                    "end": {"line": 0, "character": 1}},
                 "children": [
                     {"name": "member", "kind": 12,
                      "range": {"start": {"line": 0, "character": 2},
                                "end": {"line": 0, "character": 5}},
                      "selectionRange": {
                          "start": {"line": 0, "character": 2},
                          "end": {"line": 0, "character": 3}}}]}]})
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
