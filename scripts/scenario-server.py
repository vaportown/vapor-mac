#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Zero-dependency mock vapord + vapor-browser scenario server for Vapor macOS dogfooding."""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import json
import os
import signal
import socket
import struct
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def now_secs() -> int:
    return int(time.time())


def ws_encode_frame(payload: bytes, opcode: int = 0x1) -> bytes:
    header = bytearray([0x80 | (opcode & 0x0F)])
    length = len(payload)
    if length < 126:
        header.append(length)
    elif length < 65536:
        header.append(126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(127)
        header.extend(struct.pack("!Q", length))
    return bytes(header) + payload


def ws_read_frame(conn: socket.socket, buffered: bytearray | None = None) -> tuple[int, bytes] | None:
    def read_exact(n: int) -> bytes | None:
        buf = bytearray()
        if buffered:
            consumed = min(n, len(buffered))
            buf.extend(buffered[:consumed])
            del buffered[:consumed]
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    head = read_exact(2)
    if not head:
        return None
    opcode = head[0] & 0x0F
    masked = (head[1] & 0x80) != 0
    length = head[1] & 0x7F
    if length == 126:
        ext = read_exact(2)
        if not ext:
            return None
        length = struct.unpack("!H", ext)[0]
    elif length == 127:
        ext = read_exact(8)
        if not ext:
            return None
        length = struct.unpack("!Q", ext)[0]
    mask_key = read_exact(4) if masked else None
    if masked and mask_key is None:
        return None
    payload = read_exact(length) if length > 0 else b""
    if payload is None:
        return None
    if masked and mask_key is not None:
        payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))
    return opcode, payload


# What `GET /v1/plugins` answers: one built-in extension, one from the extensions folder,
# and one whose last run failed.
SCENARIO_PLUGINS: list[dict[str, Any]] = [
    {
        "name": "builtin:session-namer",
        "mode": "builtin",
        "events": [],
        "capabilities": ["name_task"],
        "command": [],
        "manifest_path": "",
        "enabled": True,
        "builtin": True,
    },
    {
        "name": "claude-reset",
        "mode": "worker",
        "events": ["reset_eligible"],
        "capabilities": ["claim_reset:claude"],
        "command": ["vapor-plugin-claude-reset"],
        "manifest_path": "/Users/dev/.config/vapor/plugins/claude-reset/plugin.toml",
        "enabled": True,
    },
    {
        "name": "notify",
        "mode": "hook",
        "events": ["task_lifecycle"],
        "capabilities": [],
        "command": ["./notify.sh"],
        "manifest_path": "/Users/dev/.config/vapor/plugins/notify/plugin.toml",
        "enabled": True,
        "last_error": "exit 1: WEBHOOK_URL is not set",
    },
]


class ScenarioState:
    def __init__(self, scenario: str) -> None:
        self.scenario = scenario
        self.lock = threading.Lock()
        self.ws_clients: list[socket.socket] = []
        self.task_counter = 2
        self.focus_log: list[str] = []
        t = now_secs()

        self.projects: list[dict[str, Any]] = [
            {"name": "vapor-mac", "path": "/Users/dev/src/vapor-mac", "active_rex_session": True},
            {"name": "vapor", "path": "/Users/dev/src/vapor", "active_rex_session": True},
            {"name": "vapor-browser", "path": "/Users/dev/src/vapor-browser", "active_rex_session": False},
        ]

        if scenario == "empty-pool":
            self.accounts: list[dict[str, Any]] = []
            self.leases: list[dict[str, Any]] = []
            self.tasks: list[dict[str, Any]] = []
        else:
            self.accounts = [
                {
                    "id": "claude:work",
                    "label": "work@vapor.town",
                    "provider": "claude",
                    "pinned_host": None,
                    "config_dir": "/Users/dev/.config/vapor/profiles/claude/work",
                    "readiness": "ready",
                    "usage": {
                        "observed_at_secs": t - 20,
                        "five_hour": {"used": 3400, "resets_at_secs": t + 11400, "window_secs": 18000},
                        "weekly": {"used": 4800, "resets_at_secs": t + 345600, "window_secs": 604800},
                        "groups": [],
                        "earned_reset_available": False,
                    },
                    "active_sessions": 1,
                    "active_frontier_sessions": 1,
                    "supports_images": True,
                },
                {
                    "id": "codex:team",
                    "label": "team@vapor.town",
                    "provider": "codex",
                    "pinned_host": None,
                    "config_dir": "/Users/dev/.codex",
                    "readiness": (
                        {"limited": {"resets_at_secs": t + 4200, "reason": "5h rate limit reached"}}
                        if scenario == "limit-storm"
                        else "ready"
                    ),
                    "usage": {
                        "observed_at_secs": t - 15,
                        "five_hour": {
                            "used": 9800 if scenario == "limit-storm" else 1900,
                            "resets_at_secs": t + 4200,
                            "window_secs": 18000,
                        },
                        "weekly": {"used": 2200, "resets_at_secs": t + 420000, "window_secs": 604800},
                        "groups": [],
                        "earned_reset_available": scenario == "limit-storm",
                    },
                    "active_sessions": 0,
                    "active_frontier_sessions": 0,
                    "supports_images": True,
                },
            ]
            self.leases = [
                {
                    "token": 7,
                    "session_id": "sess-01",
                    "host_id": "macbook-pro",
                    "account_id": "claude:work",
                    "provider": "claude",
                    "tier": "frontier",
                    "acquired_at_secs": t - 300,
                    "expires_at_secs": t + 600,
                }
            ]
            self.tasks = [
                {
                    "id": "task-01",
                    "prompt": "Verify Vapor Browser companion card layout",
                    "title": "verify-browser-card",
                    "provider": "claude",
                    "cwd": "/Users/dev/src/vapor-mac",
                    "project": "vapor-mac",
                    "rex_session": "vapor-mac",
                    "rex_window": "ui",
                    "rex_block": "blk-11",
                    "account_id": "claude:work",
                    "session_id": "sess-01",
                    "pid": 4102,
                    "state": "working",
                    "headline": "Running SwiftUI accessibility pass",
                    "created_at_secs": t - 180,
                    "updated_at_secs": t - 10,
                },
                {
                    "id": "task-02",
                    "prompt": "Audit vapord WebSocket reconnect backoff",
                    "title": "audit-ws-backoff",
                    "provider": "codex",
                    "cwd": "/Users/dev/src/vapor",
                    "project": "vapor",
                    "rex_session": "vapor",
                    "rex_window": "core",
                    "rex_block": "blk-12",
                    "account_id": "codex:team",
                    "session_id": "sess-02",
                    "pid": 4108,
                    "state": "waiting",
                    "headline": "Allow Bash: cargo test --workspace",
                    "created_at_secs": t - 420,
                    "updated_at_secs": t - 45,
                    "attention": {
                        "kind": "permission",
                        "message": "Allow Bash: cargo test --workspace",
                        "since_secs": t - 45,
                    },
                },
            ]

        self.browser_tabs: list[dict[str, Any]] = [
            {
                "tabId": "tab-1",
                "profile": "default",
                "url": "https://github.com/vaportown/vapor-mac",
                "title": "vaportown/vapor-mac",
                "epoch": 2,
            },
            {
                "tabId": "tab-2",
                "profile": "work",
                "url": "https://docs.vapor.town/observability",
                "title": "Vapor Observability Guide",
                "epoch": 1,
            },
        ]
        self.browser_tab_counter = len(self.browser_tabs)
        self.browser_shown_tab_id: str | None = None

    def snapshot_dict(self) -> dict[str, Any]:
        return {
            "generated_at_secs": now_secs(),
            "accounts": self.accounts,
            "leases": self.leases,
            "metadata": {"daemon": "vapord", "scenario": self.scenario},
        }

    def browser_profiles_payload(self) -> dict[str, Any]:
        counts: dict[str, int] = {"default": 0, "work": 0}
        for tab in self.browser_tabs:
            prof = tab.get("profile", "default")
            counts[prof] = counts.get(prof, 0) + 1
        profiles = [
            {
                "profile": name,
                "storeId": f"store-{idx + 1}",
                "openTabs": count,
                "persisted": True,
            }
            for idx, (name, count) in enumerate(counts.items())
        ]
        return {"persistedStoreCount": len(profiles), "profiles": profiles}

    def broadcast(self, event: dict[str, Any]) -> None:
        frame = ws_encode_frame(json.dumps(event).encode("utf-8"), opcode=0x1)
        dead: list[socket.socket] = []
        with self.lock:
            clients = list(self.ws_clients)
        for sock in clients:
            try:
                sock.sendall(frame)
            except OSError:
                dead.append(sock)
        if dead:
            with self.lock:
                for sock in dead:
                    if sock in self.ws_clients:
                        self.ws_clients.remove(sock)


def make_vapord_handler(state: ScenarioState) -> type[BaseHTTPRequestHandler]:
    class VapordHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            return

        def send_json(self, payload: Any, status: int = 200) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def read_json_body(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0:
                return {}
            raw = self.rfile.read(length)
            try:
                parsed = json.loads(raw.decode("utf-8"))
                return parsed if isinstance(parsed, dict) else {}
            except json.JSONDecodeError:
                return {}

        def handle_websocket(self) -> None:
            ws_key = self.headers.get("Sec-WebSocket-Key")
            if not ws_key:
                self.send_json({"error": "missing Sec-WebSocket-Key"}, status=400)
                return
            accept = base64.b64encode(hashlib.sha1((ws_key + WS_GUID).encode("utf-8")).digest()).decode("ascii")
            handshake = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            )
            self.connection.sendall(handshake.encode("ascii"))
            with state.lock:
                state.ws_clients.append(self.connection)
                initial = {"type": "snapshot", **state.snapshot_dict()}
            self.connection.sendall(ws_encode_frame(json.dumps(initial).encode("utf-8"), opcode=0x1))

            if state.scenario == "limit-storm":
                threading.Thread(target=self._run_limit_storm, daemon=True).start()

            try:
                while True:
                    frame = ws_read_frame(self.connection)
                    if frame is None:
                        break
                    opcode, payload = frame
                    if opcode == 0x8:  # Close
                        try:
                            self.connection.sendall(ws_encode_frame(b"", opcode=0x8))
                        except OSError:
                            pass
                        break
                    elif opcode == 0x9:  # Ping
                        self.connection.sendall(ws_encode_frame(payload, opcode=0xA))
            except OSError:
                pass
            finally:
                with state.lock:
                    if self.connection in state.ws_clients:
                        state.ws_clients.remove(self.connection)

        def _run_limit_storm(self) -> None:
            events = [
                (
                    0.8,
                    {
                        "type": "limit_hit",
                        "session_id": "sess-01",
                        "account_id": "codex:team",
                        "provider": "codex",
                        "reason": "5h rate limit reached",
                    },
                ),
                (
                    1.6,
                    {
                        "type": "handoff_committed",
                        "session_id": "sess-01",
                        "swap_epoch": 2,
                        "from_account": "codex:team",
                        "to_account": "claude:work",
                        "to_provider": "claude",
                        "committed_at_secs": now_secs(),
                    },
                ),
                (
                    2.4,
                    {
                        "type": "reset_eligible",
                        "account_id": "codex:team",
                        "provider": "codex",
                        "claim_url": "https://chatgpt.com/codex/settings/usage",
                    },
                ),
            ]
            for delay, ev in events:
                time.sleep(delay)
                state.broadcast(ev)

        def do_GET(self) -> None:
            path = urllib.parse.urlsplit(self.path).path
            if path == "/v1/events" and self.headers.get("Upgrade", "").lower() == "websocket":
                self.handle_websocket()
                return
            if path == "/v1/health":
                self.send_json({"status": "ok", "version": "0.3.1-scenario"})
                return
            if path == "/v1/snapshot":
                with state.lock:
                    self.send_json(state.snapshot_dict())
                return
            if path == "/v1/tasks":
                with state.lock:
                    self.send_json(state.tasks)
                return
            if path == "/v1/projects":
                with state.lock:
                    self.send_json(state.projects)
                return
            if path == "/v1/plugins":
                self.send_json(SCENARIO_PLUGINS)
                return
            if path == "/__scenario/focus-log":
                # Test hook: which sessions the app asked to bring forward, in order.
                with state.lock:
                    self.send_json(list(state.focus_log))
                return
            self.send_json({"error": "not found"}, status=404)

        def do_POST(self) -> None:
            path = urllib.parse.urlsplit(self.path).path
            body = self.read_json_body()

            if path == "/v1/dispatch":
                prompt = str(body.get("prompt", "")).strip()
                project = body.get("project") or "vapor-mac"
                provider = body.get("provider") or "claude"
                t = now_secs()
                with state.lock:
                    state.task_counter += 1
                    task_id = f"task-{state.task_counter:02d}"
                    slug = "-".join(prompt.lower().split()[:4])[:28] or task_id
                    task = {
                        "id": task_id,
                        "prompt": prompt,
                        "title": slug,
                        "provider": provider,
                        "cwd": f"/Users/dev/src/{project}",
                        "project": project,
                        "rex_session": project,
                        "rex_window": "dispatch",
                        "rex_block": f"blk-{state.task_counter}",
                        "account_id": "claude:work" if provider == "claude" else "codex:team",
                        "session_id": f"sess-{state.task_counter:02d}",
                        "pid": 5000 + state.task_counter,
                        "state": "working",
                        "headline": prompt[:80],
                        "created_at_secs": t,
                        "updated_at_secs": t,
                    }
                    state.tasks.insert(0, task)
                state.broadcast({"type": "task_updated", **task})
                self.send_json({"task": task})
                return

            if path == "/v1/probe":
                with state.lock:
                    snap = {"type": "snapshot", **state.snapshot_dict()}
                state.broadcast(snap)
                self.send_json({"ok": True})
                return

            if path == "/v1/accounts/import":
                t = now_secs()
                imported: list[dict[str, Any]] = []
                with state.lock:
                    existing_ids = {a["id"] for a in state.accounts}
                    if "claude:local" not in existing_ids:
                        acct = {
                            "id": "claude:local",
                            "label": "local@vapor.town",
                            "provider": "claude",
                            "pinned_host": None,
                            "config_dir": "/Users/dev/.claude",
                            "readiness": "ready",
                            "usage": {
                                "observed_at_secs": t,
                                "five_hour": {"used": 1200, "resets_at_secs": t + 14400, "window_secs": 18000},
                                "weekly": None,
                                "groups": [],
                                "earned_reset_available": False,
                            },
                            "active_sessions": 0,
                            "active_frontier_sessions": 0,
                            "supports_images": True,
                        }
                        state.accounts.append(acct)
                        imported.append(acct)
                for acct in imported:
                    state.broadcast({"type": "account_updated", **acct})
                self.send_json({"imported": imported, "skipped": []})
                return

            if path.startswith("/v1/tasks/") and path.endswith("/rename"):
                task_id = urllib.parse.unquote(path[len("/v1/tasks/") : -len("/rename")])
                title = body.get("title")
                with state.lock:
                    match = next((t for t in state.tasks if t["id"] == task_id), None)
                    if match is not None:
                        if isinstance(title, str) and title.strip():
                            match["title"] = title.strip()
                            match["title_pinned"] = True
                        else:
                            # Back to the automatic name: the first words of the prompt.
                            match["title"] = "-".join(str(match.get("prompt", "")).lower().split()[:4])[:28] or task_id
                            match.pop("title_pinned", None)
                        match["updated_at_secs"] = now_secs()
                        renamed = dict(match)
                if match is None:
                    self.send_json({"error": "task not found"}, status=404)
                    return
                state.broadcast({"type": "task_updated", **renamed})
                self.send_json(renamed)
                return

            if path == "/v1/plugins/reload":
                self.send_json(SCENARIO_PLUGINS)
                return

            if path.startswith("/v1/tasks/") and path.endswith("/focus"):
                task_id = urllib.parse.unquote(path[len("/v1/tasks/") : -len("/focus")])
                with state.lock:
                    match = next((t for t in state.tasks if t["id"] == task_id), None)
                    state.focus_log.append(task_id)
                self.send_json(
                    {
                        "focused_block": True,
                        "needs_app_activate": False,
                        "rex_session": match["rex_session"] if match else "vapor-mac",
                        "rex_window": match["rex_window"] if match else "main",
                        "rex_block": match["rex_block"] if match else None,
                        "rex_session_label": match["rex_session"] if match else "vapor-mac",
                    }
                )
                return

            if path.startswith("/v1/accounts/"):
                rest = path[len("/v1/accounts/") :]
                parts = rest.split("/")
                if len(parts) == 2:
                    acct_id = urllib.parse.unquote(parts[0])
                    action = parts[1]
                    with state.lock:
                        acct = next((a for a in state.accounts if a["id"] == acct_id), None)
                        if acct is None:
                            self.send_json({"error": "account not found"}, status=404)
                            return
                        if action == "claim-reset":
                            mode = os.environ.get("VAPOR_SCENARIO_CLAIM_RESET_MODE", "restored")
                            if mode == "needs-signin":
                                updated = None
                                resp = {
                                    "account_id": acct_id,
                                    "provider": acct["provider"],
                                    "status": "not_claimed",
                                    "reason": "Claude session requires sign-in",
                                    "claim_url": "https://claude.ai/settings/usage",
                                    "source": "scenario",
                                }
                            elif mode == "missing-handler":
                                updated = None
                                resp = {
                                    "account_id": acct_id,
                                    "provider": acct["provider"],
                                    "status": "unavailable",
                                    "reason": f"no claim_reset handler configured for provider '{acct['provider']}'",
                                    "claim_url": None,
                                    "source": "scenario",
                                }
                            else:
                                acct["readiness"] = "ready"
                                if acct.get("usage"):
                                    acct["usage"]["earned_reset_available"] = False
                                updated = dict(acct)
                                resp = {
                                    "account_id": acct_id,
                                    "provider": acct["provider"],
                                    "status": "restored",
                                    "reason": "redeemed in scenario",
                                    "claim_url": None,
                                    "source": "scenario",
                                }
                        elif action == "hold":
                            reason = body.get("reason") or "held by operator"
                            acct["readiness"] = {"held": {"reason": reason}}
                            updated = dict(acct)
                            resp = {"ok": True}
                        elif action == "unhold":
                            acct["readiness"] = "ready"
                            updated = dict(acct)
                            resp = {"ok": True}
                        else:
                            self.send_json({"error": "unknown action"}, status=404)
                            return
                    if updated is not None:
                        state.broadcast({"type": "account_updated", **updated})
                    self.send_json(resp)
                    return

            self.send_json({"error": "not found"}, status=404)

        def do_DELETE(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            if path.startswith("/v1/accounts/"):
                acct_id = urllib.parse.unquote(path[len("/v1/accounts/") :])
                qs = urllib.parse.parse_qs(parsed.query)
                force = qs.get("force", ["false"])[0].lower() == "true"
                with state.lock:
                    acct = next((a for a in state.accounts if a["id"] == acct_id), None)
                    if acct is None:
                        self.send_json({"error": "account not found"}, status=404)
                        return
                    active = int(acct.get("active_sessions", 0))
                    if active > 0 and not force:
                        self.send_json({"error": "account has active sessions", "active_sessions": active}, status=409)
                        return
                    state.accounts = [a for a in state.accounts if a["id"] != acct_id]
                state.broadcast({"type": "account_removed", "account_id": acct_id})
                self.send_json({"ok": True, "removed": acct_id})
                return
            if path.startswith("/v1/tasks/"):
                task_id = urllib.parse.unquote(path[len("/v1/tasks/") :])
                with state.lock:
                    before = len(state.tasks)
                    state.tasks = [t for t in state.tasks if t["id"] != task_id]
                    removed = len(state.tasks) < before
                if removed:
                    state.broadcast({"type": "task_removed", "task_id": task_id})
                self.send_json({"dismissed": removed})
                return
            self.send_json({"error": "not found"}, status=404)

    return VapordHandler


def make_browser_handler(state: ScenarioState) -> type[BaseHTTPRequestHandler]:
    class BrowserHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            return

        def send_json(self, payload: Any, status: int = 200) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            path = urllib.parse.urlsplit(self.path).path
            if path == "/health":
                self.send_json({"status": "ok", "version": "0.1.0"})
                return
            if path == "/profiles":
                with state.lock:
                    self.send_json({"ok": True, "data": state.browser_profiles_payload()})
                return
            self.send_json({"ok": False, "error": "not found"}, status=404)

        def do_POST(self) -> None:
            path = urllib.parse.urlsplit(self.path).path
            if path != "/rpc":
                self.send_json({"ok": False, "error": "not found"}, status=404)
                return
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                req = json.loads(raw.decode("utf-8"))
            except json.JSONDecodeError:
                self.send_json({"ok": False, "error": "invalid json"}, status=400)
                return
            if "listTabs" in req:
                with state.lock:
                    self.send_json({"ok": True, "data": list(state.browser_tabs)})
                return
            if "openTab" in req:
                command = req["openTab"]
                with state.lock:
                    state.browser_tab_counter += 1
                    tab = {"tabId": f"tab-{state.browser_tab_counter}", "profile": command.get("profile") or "default",
                           "url": command["url"], "title": "", "epoch": 0}
                    state.browser_tabs.append(tab)
                self.send_json({"ok": True, "data": tab})
                return
            if "showWindow" in req:
                command = req["showWindow"]
                with state.lock:
                    tab_id = command.get("tabId") or (state.browser_tabs[-1]["tabId"] if state.browser_tabs else None)
                    exists = any(tab["tabId"] == tab_id for tab in state.browser_tabs)
                    if exists:
                        state.browser_shown_tab_id = tab_id if command.get("visible", True) else None
                if exists:
                    self.send_json({"ok": True, "data": {"message": "shown"}})
                else:
                    self.send_json({"ok": False, "error": "No matching tab to show"})
                return
            if "closeTab" in req:
                tab_id = req["closeTab"].get("tabId")
                with state.lock:
                    before = len(state.browser_tabs)
                    state.browser_tabs = [t for t in state.browser_tabs if t["tabId"] != tab_id]
                    closed = len(state.browser_tabs) < before
                if closed:
                    self.send_json({"ok": True})
                else:
                    self.send_json({"ok": False, "error": f"Tab {tab_id} not found"})
                return
            self.send_json({"ok": False, "error": "unsupported rpc"}, status=400)

    return BrowserHandler


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def run_self_test() -> int:
    state = ScenarioState("active-workspace")
    vapord = ReusableThreadingHTTPServer(("127.0.0.1", 0), make_vapord_handler(state))
    browser = ReusableThreadingHTTPServer(("127.0.0.1", 0), make_browser_handler(state))
    v_port = vapord.server_address[1]
    b_port = browser.server_address[1]
    threading.Thread(target=vapord.serve_forever, daemon=True).start()
    threading.Thread(target=browser.serve_forever, daemon=True).start()
    try:
        # 1. HTTP health + tasks
        conn = http.client.HTTPConnection("127.0.0.1", v_port, timeout=5)
        conn.request("GET", "/v1/health")
        assert json.loads(conn.getresponse().read())["status"] == "ok"
        conn.request("GET", "/v1/tasks")
        assert len(json.loads(conn.getresponse().read())) == 2

        # 1b. Rename pins a name, null hands it back; extensions list; focus is logged.
        conn.request("POST", "/v1/tasks/task-01/rename", body=json.dumps({"title": "  My name  "}),
                     headers={"Content-Type": "application/json"})
        renamed = json.loads(conn.getresponse().read())
        assert renamed["title"] == "My name" and renamed["title_pinned"] is True
        conn.request("POST", "/v1/tasks/task-01/rename", body=json.dumps({"title": None}),
                     headers={"Content-Type": "application/json"})
        unpinned = json.loads(conn.getresponse().read())
        assert "title_pinned" not in unpinned and unpinned["title"]
        conn.request("POST", "/v1/tasks/nope/rename", body=json.dumps({"title": "x"}),
                     headers={"Content-Type": "application/json"})
        missing = conn.getresponse()
        missing.read()
        assert missing.status == 404
        conn.request("GET", "/v1/plugins")
        assert [p["name"] for p in json.loads(conn.getresponse().read())][0] == "builtin:session-namer"
        conn.request("POST", "/v1/tasks/task-02/focus", body="{}", headers={"Content-Type": "application/json"})
        assert json.loads(conn.getresponse().read())["focused_block"] is True
        conn.request("GET", "/__scenario/focus-log")
        assert json.loads(conn.getresponse().read()) == ["task-02"]

        # 2. WebSocket handshake + snapshot + dispatch broadcast
        ws = socket.create_connection(("127.0.0.1", v_port), timeout=5)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        ws.sendall(
            (
                f"GET /v1/events HTTP/1.1\r\nHost: 127.0.0.1:{v_port}\r\n"
                f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
            ).encode("ascii")
        )
        resp_buf = b""
        while b"\r\n\r\n" not in resp_buf:
            resp_buf += ws.recv(1024)
        assert b"101 Switching Protocols" in resp_buf
        # A single recv may include the handshake and part of the first frame.
        # Preserve that prefix for both this frame and any coalesced next frame.
        buffered = bytearray(resp_buf.split(b"\r\n\r\n", 1)[1])
        frame = ws_read_frame(ws, buffered)
        assert frame is not None and json.loads(frame[1])["type"] == "snapshot"

        conn.request(
            "POST",
            "/v1/dispatch",
            body=json.dumps({"prompt": "Smoke test prompt", "project": "vapor-mac", "provider": "claude"}),
            headers={"Content-Type": "application/json"},
        )
        dispatched = json.loads(conn.getresponse().read())
        assert dispatched["task"]["prompt"] == "Smoke test prompt"
        pushed = ws_read_frame(ws, buffered)
        assert pushed is not None and json.loads(pushed[1])["type"] == "task_updated"
        ws.close()
        conn.close()

        # 3. Browser mock
        bconn = http.client.HTTPConnection("127.0.0.1", b_port, timeout=5)
        bconn.request("GET", "/health")
        assert json.loads(bconn.getresponse().read())["status"] == "ok"
        bconn.request("POST", "/rpc", body=json.dumps({"listTabs": {}}), headers={"Content-Type": "application/json"})
        tabs = json.loads(bconn.getresponse().read())["data"]
        assert len(tabs) == 2
        bconn.request(
            "POST",
            "/rpc",
            body=json.dumps({"closeTab": {"tabId": "tab-1"}}),
            headers={"Content-Type": "application/json"},
        )
        assert json.loads(bconn.getresponse().read())["ok"] is True
        bconn.request("POST", "/rpc", body=json.dumps({"listTabs": {}}), headers={"Content-Type": "application/json"})
        assert len(json.loads(bconn.getresponse().read())["data"]) == 1
        bconn.request("POST", "/rpc", body=json.dumps({"showWindow": {"tabId": "tab-2", "visible": True}}),
                      headers={"Content-Type": "application/json"})
        assert json.loads(bconn.getresponse().read())["ok"] is True
        assert state.browser_shown_tab_id == "tab-2"
        bconn.request("POST", "/rpc", body=json.dumps({"openTab": {"url": "about:blank", "profile": "default"}}),
                      headers={"Content-Type": "application/json"})
        new_tab = json.loads(bconn.getresponse().read())["data"]
        assert new_tab["url"] == "about:blank"
        bconn.request("POST", "/rpc", body=json.dumps({"showWindow": {"tabId": new_tab["tabId"], "visible": True}}),
                      headers={"Content-Type": "application/json"})
        assert json.loads(bconn.getresponse().read())["ok"] is True
        assert state.browser_shown_tab_id == new_tab["tabId"]
        bconn.close()
        print("scenario-server self-test passed")
        return 0
    finally:
        vapord.shutdown()
        browser.shutdown()


def main() -> int:
    parser = argparse.ArgumentParser(description="Mock vapord + vapor-browser scenario server")
    parser.add_argument(
        "--scenario",
        choices=["active-workspace", "offline", "empty-pool", "limit-storm", "browser-missing"],
        default="active-workspace",
    )
    parser.add_argument("--port", type=int, default=17845)
    parser.add_argument("--browser-port", type=int, default=17846)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    state = ScenarioState(args.scenario)
    servers: list[ReusableThreadingHTTPServer] = []

    if args.scenario != "offline":
        vapord = ReusableThreadingHTTPServer(("127.0.0.1", args.port), make_vapord_handler(state))
        threading.Thread(target=vapord.serve_forever, daemon=True).start()
        servers.append(vapord)
        print(f"scenario-server: vapord ({args.scenario}) listening on http://127.0.0.1:{args.port}", flush=True)
    else:
        print(f"scenario-server: vapord offline (port {args.port} closed)", flush=True)

    if args.scenario != "browser-missing":
        browser = ReusableThreadingHTTPServer(("127.0.0.1", args.browser_port), make_browser_handler(state))
        threading.Thread(target=browser.serve_forever, daemon=True).start()
        servers.append(browser)
        print(f"scenario-server: vapor-browser listening on http://127.0.0.1:{args.browser_port}", flush=True)
    else:
        print(f"scenario-server: vapor-browser missing (port {args.browser_port} closed)", flush=True)

    stop_event = threading.Event()

    def handle_signal(_signum: int, _frame: Any) -> None:
        stop_event.set()

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    while not stop_event.is_set():
        stop_event.wait(0.5)

    for srv in servers:
        srv.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
