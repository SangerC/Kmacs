#!/usr/bin/env python3
"""Send one expression to a running Phase 2 Kmacs session."""

import socket
import sys


def read_exact(connection: socket.socket, count: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < count:
        chunk = connection.recv(count - len(chunks))
        if not chunk:
            raise RuntimeError("session closed during response")
        chunks.extend(chunk)
    return bytes(chunks)


def main() -> int:
    if len(sys.argv) != 3:
        print(f"usage: {sys.argv[0]} <socket-path> <scheme-expression>", file=sys.stderr)
        return 2
    payload = sys.argv[2].encode()
    request = f"EVAL {len(payload)}\n".encode() + payload
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.connect(sys.argv[1])
        connection.sendall(request)
        header = bytearray()
        while not header.endswith(b"\n"):
            header.extend(read_exact(connection, 1))
        kind, raw_length = header[:-1].decode().split(" ", 1)
        if kind != "OK":
            raise RuntimeError(f"unexpected response: {header!r}")
        result = read_exact(connection, int(raw_length)).decode()
    print(result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
