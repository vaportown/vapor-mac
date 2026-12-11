#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Serve generated Sessions pages only on the Unix socket passed by the native test."""
import base64
import hashlib
import json
import os
from pathlib import Path
import select
import socket
import struct
import sys
import threading

directory, mode = Path(sys.argv[1]), sys.argv[2]
assert mode in ("live", "old", "denied")
grant = "g-" + "1" * 32


def exit_with_test():
    # The owned write end closes when XCTest finishes or dies, including when its
    # Python launcher inserts an intermediate process.
    sys.stdin.buffer.read(1)
    os._exit(0)


threading.Thread(target=exit_with_test, daemon=True).start()


def note(message):
    with (directory / "requests").open("a") as file:
        file.write(message + "\n")


def row(number):
    return {"id": "r-" + f"{number:032x}", "revision": "v-" + f"{number:032x}",
            "name": "Quarterly estimates" if number == 1 else f"Reviewed session {number}",
            "project": "Release review", "status": "working", "mode": "saved" if number == 1 else "live"}


def reply(sock, text, opcode=1):
    size = len(text)
    prefix = bytes([0x80 | opcode, size]) if size < 126 else bytes([0x80 | opcode, 126]) + struct.pack(">H", size)
    sock.sendall(prefix + text)


def read_exact(file, size):
    result = bytearray()
    while len(result) < size:
        part = file.read(size - len(result))
        if not part:
            raise EOFError
        result.extend(part)
    return result


def incoming(file):
    try:
        header = read_exact(file, 2)
    except EOFError:
        return None, None
    opcode = header[0] & 15
    size = header[1] & 127
    if size == 126:
        size = struct.unpack(">H", read_exact(file, 2))[0]
    assert size < 8192 and header[1] & 128
    mask = read_exact(file, 4)
    return opcode, bytes(ch ^ mask[i % 4] for i, ch in enumerate(read_exact(file, size)))


def serve(sock):
    with sock.makefile("rb", buffering=0) as file:
        method, path, _ = file.readline().decode("ascii").split()
        headers = {}
        while True:
            line = file.readline()
            if line in (b"\r\n", b""):
                break
            name, value = line.decode().split(":", 1)
            headers[name.lower()] = value.strip()
        note(f"{method} {path}")
        approved = headers.get("authorization") == "Bearer vapor-view-" + "a" * 64
        if not approved or mode == "denied":
            sock.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        if mode == "old" or (method, path) != ("GET", "/v2/subscriptions"):
            sock.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        key = base64.b64encode(hashlib.sha1((headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
        sock.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
                     + key + b"\r\n\r\n")
        subscription = None
        while True:
            if subscription and (directory / "withdraw").exists():
                reply(sock, json.dumps({"subscription": subscription, "result": {"kind": "unavailable"}}).encode())
                return
            if not select.select([sock], [], [], 0.05)[0]:
                continue
            opcode, payload = incoming(file)
            if opcode is None or opcode == 8:
                return
            if opcode == 9:
                reply(sock, payload, 10)
                continue
            command = json.loads(payload)
            if command["op"] == "unsubscribe":
                note("unsubscribe")
                continue
            query = command["request"]
            assert query["host_id"] == "fixture" and query["grant_id"] == grant and query["query"] == "sessions.list"
            subscription = command["subscription"]
            if query.get("locate") is not None:
                assert query["locate"] == {"id": row(1)["id"], "revision": row(1)["revision"]}
                offset, rows = 50, [row(i) for i in range(52, 101)] + [row(1)]
                note("locate exact saved row")
            else:
                offset = query["offset"]
                rows = [row(i) for i in range(1, 51)] if offset == 0 else [row(i) for i in range(51, 101)]
                note(f"page {offset}")
            frame = {"kind": "snapshot", "offset": offset, "total": 100, "rows": rows,
                     "cursor": "c-" + "2" * 32, "previous": None, "reset": False}
            reply(sock, json.dumps({"subscription": subscription, "result": frame}).encode())


with socket.socket(socket.AF_UNIX) as server:
    server.bind(str(directory / "reader.sock"))
    server.listen()
    while True:
        client, _ = server.accept()
        with client:
            try:
                serve(client)
            except (ConnectionResetError, BrokenPipeError, EOFError):
                pass
