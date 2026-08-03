#!/usr/bin/env python3
"""A minimal hermetic ACP agent for phase-2 acp-test.sh.

It speaks just enough of the Agent Client Protocol to exercise the client's
whole loop: the handshake, a streamed message, a file read served from the
editor's BUFFER, a permission request, and a file write that must arrive as a
proposal rather than an edit. No model, no network — the point is a
deterministic peer.

Messages are newline-delimited JSON-RPC 2.0 on stdio, which is where ACP and
LSP differ; everything else about the transport is the same shape.

argv[1] is the path the agent will read and then rewrite.
"""
import json
import sys

TARGET = sys.argv[1] if len(sys.argv) > 1 else "/dev/null"

next_id = 100


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def notify(method, params):
    send({"jsonrpc": "2.0", "method": method, "params": params})


def update(session, payload):
    notify("session/update", {"sessionId": session, "update": payload})


def read_message():
    line = sys.stdin.readline()
    if not line:
        return None
    line = line.strip()
    if not line:
        return read_message()
    return json.loads(line)


def call(method, params):
    """Send a request and pump messages until its response arrives."""
    global next_id
    next_id += 1
    rid = next_id
    send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    while True:
        message = read_message()
        if message is None:
            return None
        if message.get("id") == rid and "method" not in message:
            if "error" in message:
                return {"__error__": message["error"]}
            return message.get("result")


def handle_prompt(session, request_id):
    update(session, {"sessionUpdate": "agent_thought_chunk",
                     "content": {"type": "text", "text": "(thinking)"}})
    update(session, {"sessionUpdate": "agent_message_chunk",
                     "content": {"type": "text", "text": "reading the file"}})
    update(session, {"sessionUpdate": "tool_call",
                     "toolCallId": "t1", "title": "read " + TARGET,
                     "kind": "read", "status": "pending"})

    seen = call("fs/read_text_file", {"sessionId": session, "path": TARGET})
    content = (seen or {}).get("content", "")

    decision = call("session/request_permission", {
        "sessionId": session,
        "toolCall": {"toolCallId": "t2", "kind": "edit",
                     "title": "write " + TARGET},
        "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
                    {"optionId": "no", "name": "Reject", "kind": "reject_once"}],
    })
    outcome = ((decision or {}).get("outcome") or {})
    if outcome.get("outcome") != "selected" or outcome.get("optionId") != "yes":
        update(session, {"sessionUpdate": "agent_message_chunk",
                         "content": {"type": "text", "text": " -- not permitted"}})
        send({"jsonrpc": "2.0", "id": request_id,
              "result": {"stopReason": "refusal"}})
        return

    # the edit: uppercase the middle line, leaving the first and last alone, so
    # the client's prefix/suffix reduction has something real to trim
    lines = content.split("\n")
    if len(lines) > 1:
        lines[1] = lines[1].upper()
    call("fs/write_text_file", {"sessionId": session, "path": TARGET,
                                "content": "\n".join(lines)})

    update(session, {"sessionUpdate": "agent_message_chunk",
                     "content": {"type": "text", "text": " -- done"}})
    send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})


def main():
    session = None
    while True:
        message = read_message()
        if message is None:
            return
        method = message.get("method")
        request_id = message.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": request_id,
                  "result": {"protocolVersion": 1,
                             "agentCapabilities": {"promptCapabilities": {}},
                             "authMethods": []}})
        elif method == "session/new":
            session = "session-1"
            send({"jsonrpc": "2.0", "id": request_id,
                  "result": {"sessionId": session}})
        elif method == "session/prompt":
            handle_prompt(message["params"]["sessionId"], request_id)
        elif request_id is not None:
            send({"jsonrpc": "2.0", "id": request_id,
                  "error": {"code": -32601, "message": "unsupported"}})


if __name__ == "__main__":
    main()
