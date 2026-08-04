#!/usr/bin/env python3
"""Send one expression to a running Phase 2 Kmacs session."""

import socket
import sys
import os


def read_exact(connection: socket.socket, count: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < count:
        chunk = connection.recv(count - len(chunks))
        if not chunk:
            raise RuntimeError("session closed during response")
        chunks.extend(chunk)
    return bytes(chunks)


def request(connection: socket.socket, kind: str, payload: str) -> str:
    encoded = payload.encode()
    connection.sendall(f"{kind} {len(encoded)}\n".encode() + encoded)
    header = bytearray()
    while not header.endswith(b"\n"):
        header.extend(read_exact(connection, 1))
    response_kind, raw_length = header[:-1].decode().split(" ", 1)
    # `replace` rather than strictly: the session answers in BYTES, and a
    # buffer holding something that is not UTF-8 must not take the client
    # down. Printing is all this does with the answer, so byte-exactness is
    # the shell's problem and not this one.
    result = read_exact(connection, int(raw_length)).decode("utf-8", "replace")
    if response_kind == "ERR":
        raise RuntimeError(f"session error: {result}")
    if response_kind != "OK":
        raise RuntimeError(f"unexpected response: {header!r}")
    return result


def main() -> int:
    arguments = sys.argv[1:]
    name = f"cli-{os.getpid()}"
    if len(arguments) == 4 and arguments[0] == "--client":
        name = arguments[1]
        arguments = arguments[2:]
    if len(arguments) != 2:
        print(
            f"usage: {sys.argv[0]} [--client NAME] <socket-path> <scheme-expression>",
            file=sys.stderr,
        )
        return 2
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.connect(arguments[0])
        if request(connection, "HELLO", name) != "#t":
            raise RuntimeError("session rejected client identity")
        result = request(connection, "EVAL", arguments[1])
    print(result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
