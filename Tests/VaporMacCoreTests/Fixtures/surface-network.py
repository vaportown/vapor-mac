# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Expose the existing synthetic daemon fixture through TCP, paired relay and Unix sockets."""
from http.server import ThreadingHTTPServer
from pathlib import Path
import runpy
import socketserver
import sys
import threading

scenario = runpy.run_path(sys.argv[1])
handler = scenario["make_vapord_handler"](scenario["ScenarioState"]("active-workspace"))


class Handler(handler):
    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass  # Session.stop cancels pending reads as part of this fixture.


class Relay(Handler):
    def do_GET(self):
        if self.headers.get("Authorization") != "Bearer fixture-only":
            self.send_json({"error": "unauthorized"}, status=401)
            return
        if not self.path.startswith("/api/relay/v1/"):
            self.send_json({"error": "invalid relay prefix"}, status=404)
            return
        self.path = self.path.removeprefix("/api/relay")
        super().do_GET()


class TCPServer(ThreadingHTTPServer):
    # A live SurfaceSession starts its WebSocket and multiple snapshot requests
    # concurrently, and its caller can issue a request before any are accepted.
    request_queue_size = 128


class UnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    request_queue_size = 128


servers = [TCPServer(("127.0.0.1", 0), Handler), TCPServer(("127.0.0.1", 0), Relay),
           UnixServer(sys.argv[2], Handler)]
for server in servers:
    threading.Thread(target=server.serve_forever, daemon=True).start()
print(servers[0].server_port, servers[1].server_port, flush=True)
sys.stdin.read(1)
for server in servers:
    server.shutdown()
    server.server_close()
Path(sys.argv[2]).unlink(missing_ok=True)
