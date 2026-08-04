#!/usr/bin/env python3
"""MCP stdio adapter for a live Phase 2 Kmacs session."""

import ast
import json
import os
import socket
import sys


SOCKET_PATH = os.environ.get("KMACS_SOCKET")
CLIENT_NAME = os.environ.get("KMACS_CLIENT", f"mcp-{os.getpid()}")


def scheme(value):
    if value is None:
        return "#f"
    if value is True:
        return "#t"
    if value is False:
        return "#f"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    if isinstance(value, list):
        return "(list " + " ".join(scheme(item) for item in value) + ")"
    raise TypeError(f"unsupported tool argument: {type(value).__name__}")


class Session:
    def __init__(self, path, name):
        self.connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.connection.connect(path)
        if self.request("HELLO", name) != "#t":
            raise RuntimeError("session rejected client identity")

    def close(self):
        self.connection.close()

    def _read_exact(self, count):
        result = bytearray()
        while len(result) < count:
            chunk = self.connection.recv(count - len(result))
            if not chunk:
                raise RuntimeError("session closed during response")
            result.extend(chunk)
        return bytes(result)

    def request(self, kind, text):
        payload = text.encode()
        self.connection.sendall(f"{kind} {len(payload)}\n".encode() + payload)
        header = bytearray()
        while not header.endswith(b"\n"):
            header.extend(self._read_exact(1))
        response_kind, raw_length = header[:-1].decode().split(" ", 1)
        # The session answers in bytes and a tool result can carry any of
        # them, so a strict decode here took the whole bridge down on a buffer
        # holding Cyrillic, an arrow, or an emoji -- s7 writes some UTF-8
        # continuation bytes as `\xNN;` escapes and leaves the rest raw, which
        # is not valid UTF-8 in the middle.
        result = self._read_exact(int(raw_length)).decode("utf-8", "replace")
        if response_kind == "ERR":
            raise RuntimeError(result)
        if response_kind != "OK":
            raise RuntimeError(f"unexpected session frame: {response_kind}")
        return result

    def evaluate(self, expression):
        return self.request("EVAL", expression)


class Bridge:
    def __init__(self, session):
        self.session = session
        self.schemas = None

    def load_schemas(self):
        rendered = self.session.evaluate("(tool-schemas)")
        self.schemas = json.loads(ast.literal_eval(rendered))
        return self.schemas

    def call(self, name, arguments):
        if self.schemas is None:
            self.load_schemas()
        schema_by_name = {item["name"]: item for item in self.schemas}
        if name not in schema_by_name:
            raise RuntimeError(f"unknown or ungranted tool: {name}")
        schema_item = schema_by_name[name]
        properties = schema_item["inputSchema"].get("properties", {})
        order = schema_item["inputSchema"].get("required", list(properties))
        missing = [key for key in order if key not in arguments]
        extra = [key for key in arguments if key not in properties]
        if missing or extra:
            raise RuntimeError(f"invalid arguments: missing={missing}, extra={extra}")
        values = [arguments[key] for key in order]
        expression = f"(invoke-tool {scheme(name)} {scheme(values)})"
        return self.session.evaluate(expression)


def respond(request_id, result):
    print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}), flush=True)


def respond_error(request_id, code, message):
    print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                      "error": {"code": code, "message": message}}), flush=True)


def main():
    if not SOCKET_PATH:
        print("KMACS_SOCKET is required", file=sys.stderr)
        return 2
    session = Session(SOCKET_PATH, CLIENT_NAME)
    bridge = Bridge(session)
    try:
        for line in sys.stdin:
            if not line.strip():
                continue
            # Parsing was outside the handler, so ONE malformed line killed the
            # bridge with a Python traceback and every later request went
            # unanswered. A truncated write from the agent host is enough to
            # produce one, and JSON-RPC has an answer for exactly this case:
            # -32700 with a null id, rather than an exit.
            try:
                message = json.loads(line)
            except ValueError as error:
                respond_error(None, -32700, f"parse error: {error}")
                continue
            # Valid JSON that is not an object -- `[]`, `null`, `3` -- reached
            # `.get` and raised there instead.
            if not isinstance(message, dict):
                respond_error(None, -32600, "invalid request: not an object")
                continue
            method = message.get("method")
            request_id = message.get("id")
            try:
                if method == "initialize":
                    respond(request_id, {
                        "protocolVersion": "2024-11-05",
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "kmacs-phase2", "version": "0.1",
                                       "client": CLIENT_NAME},
                    })
                elif method == "notifications/initialized":
                    continue
                elif method == "tools/list":
                    respond(request_id, {"tools": bridge.load_schemas()})
                elif method == "tools/call":
                    params = message.get("params") or {}
                    if not isinstance(params, dict):
                        raise RuntimeError("params must be an object")
                    arguments = params.get("arguments") or {}
                    if not isinstance(arguments, dict):
                        raise RuntimeError("arguments must be an object")
                    result = bridge.call(params.get("name"), arguments)
                    respond(request_id, {"content": [{"type": "text", "text": result}]})
                elif request_id is not None:
                    respond_error(request_id, -32601, f"method not found: {method}")
            except Exception as error:  # surface tool failures through MCP
                if method == "tools/call":
                    respond(request_id, {"content": [{"type": "text", "text": str(error)}],
                                         "isError": True})
                else:
                    respond_error(request_id, -32000, str(error))
    finally:
        session.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
