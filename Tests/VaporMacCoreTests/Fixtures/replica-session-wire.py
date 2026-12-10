# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Push two previously queued session records to an isolated loopback relay."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sqlite3
import sys
from threading import Thread

database = Path(sys.argv[1])
value = {"note": "private-fixture"}
session = {key: "private-fixture" for key in ("prompt", "cwd", "project", "headline", "rex_session", "title")}
session.update(id="fixture-session", title_pinned=False, facets={"example/notes": value})
facet_key = json.dumps(["session", "fixture-session", "example/notes"], separators=(",", ":"))


def seed():
    with sqlite3.connect(database) as db:
        for table, key, envelope in [("core_tasks", "fixture-session", session), ("core_record_facets", facet_key, {"value": value})]:
            db.execute(
                "INSERT INTO _vapor_outbox(namespace,table_name,pk,op,hlc,fence,changed_cols_json,envelope_json) "
                "VALUES('core',?,?,'upsert','00000000000010000-0000000000000001',0,?,?)",
                (table, key, json.dumps(list(envelope)), json.dumps(envelope)),
            )


class Relay(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, value):
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/device/current":
            self.reply({"device": {"id": "fixture-device"}, "user": {"id": "fixture-user"}})
        elif self.path.startswith("/api/relay/v1/sync/pull?"):
            self.reply({"changes": [], "headSeq": 0, "watermarkSeq": 0})
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != "/api/relay/v1/sync/push":
            return self.send_error(404)
        ops = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["ops"]
        database.with_name("push.json").write_text(json.dumps(ops))
        self.reply({"accepted": len(ops), "serverSeq": 0})


with HTTPServer(("127.0.0.1", 0), Relay) as server:
    worker = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02})
    worker.start()
    try:
        print(server.server_port, flush=True)
        if sys.stdin.buffer.readline() == b"seed\n":
            seed()
            print("seeded", flush=True)
            sys.stdin.buffer.read(1)
    finally:
        server.shutdown()
        worker.join()
