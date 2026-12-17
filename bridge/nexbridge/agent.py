"""AgentRelay - the bridge's window into Hermes.

The app never talks to Hermes directly; this module holds one WebSocket to the
Hermes dashboard's ``/api/ws`` (JSON-RPC frames: ``prompt.submit``,
``approval.respond``, ...) and a reader thread that parks event frames
(``approval.request``, dispatcher emits, ...) in a bounded deque the SSE
endpoint drains. History reads (sessions, messages) go over plain HTTP with
the same Bearer token, because the dashboard serves them as REST.

Frame contracts (read from the Hermes checkout, see docs/agent-interface.md):

- request:  ``{"jsonrpc": "2.0", "id": N, "method": M, "params": {...}}``
- response: ``{"jsonrpc": "2.0", "id": N, "result": ...}`` or ``{"error": ...}``
- ``prompt.submit`` params: ``session_id``, ``input_id`` (uuid hex), ``text``
- ``approval.respond`` params: ``prompt_id``, ``choice`` (plus
  ``session_id`` / ``execution_generation`` when the client tracks them)

Stdlib only: the WebSocket is ``wsclient.WSClient``, HTTP is ``urllib``.
"""
from __future__ import annotations

import json
import threading
import time
import urllib.error
import urllib.request
import uuid
from collections import deque

from .wsclient import WSClient, WSError

EVENT_SINK_MAX = 300          # bounded event history for late SSE clients
RPC_TIMEOUT_S = 60.0          # a turn receipt may take a moment; never a hang
HTTP_TIMEOUT_S = 15.0


class AgentError(Exception):
    """One error code the app renders: ``agent_unreachable``, ``agent_timeout``, ``agent_error``."""

    def __init__(self, code: str, message: str = ""):
        super().__init__(message or code)
        self.code = code
        self.message = message


class AgentRelay:
    def __init__(self, printer=print):
        self.printer = printer
        self._lock = threading.Lock()
        self._ws: WSClient | None = None
        self._reader: threading.Thread | None = None
        self._url: str | None = None
        self._token: str | None = None
        self._next_id = 0
        self._responses: dict[int, dict] = {}
        self._events: deque = deque(maxlen=EVENT_SINK_MAX)
        self._event_id = 0
        self._closed = False

    # ------------------------------------------------------------- config
    def configure(self, cfg: dict) -> None:
        """Point the relay at a dashboard; empty/missing keys keep it unconfigured."""
        url = str(cfg.get("agent_url") or "").strip().rstrip("/")
        token = str(cfg.get("agent_token") or "").strip() or None
        with self._lock:
            changed = url != self._url
            self._url = url or None
            self._token = token
        if changed and self._ws is not None:
            self.close()  # re-pointing drops the old socket; next use reconnects

    @property
    def configured(self) -> bool:
        with self._lock:
            return self._url is not None

    # ------------------------------------------------------------- socket
    def _ensure(self) -> WSClient:
        with self._lock:
            if self._ws is not None:
                return self._ws
            url, token = self._url, self._token
        if not url:
            raise AgentError("agent_unreachable", "no agent_url configured")
        headers = {"Authorization": f"Bearer {token}"} if token else None
        ws = WSClient(url + "/api/ws", subprotocols=["hermes-gateway-v1"],
                      headers=headers, timeout=RPC_TIMEOUT_S)
        try:
            ws.connect()
        except (OSError, WSError, TimeoutError) as exc:
            raise AgentError("agent_unreachable", f"dashboard unreachable: {exc}") from exc
        with self._lock:
            self._ws = ws
            self._closed = False
            self._reader = threading.Thread(target=self._read_loop, args=(ws,),
                                            daemon=True, name="agent-relay-reader")
            self._reader.start()
        return ws

    def _read_loop(self, ws: WSClient) -> None:
        """Park responses by id; everything else is an event for the SSE feed."""
        while True:
            try:
                text = ws.recv(timeout=30.0)
            except (OSError, WSError, TimeoutError):
                text = None
            if text is None:
                with self._lock:
                    if self._ws is ws:
                        self._ws = None
                return
            try:
                frame = json.loads(text)
            except json.JSONDecodeError:
                continue
            if not isinstance(frame, dict):
                continue
            rid = frame.get("id")
            if rid is not None and frame.get("method") is None:
                with self._lock:
                    self._responses[int(rid)] = frame
                continue
            with self._lock:
                self._event_id += 1
                self._events.append({"id": self._event_id, "frame": frame})

    def close(self) -> None:
        with self._lock:
            ws, self._ws, self._closed = self._ws, None, True
        if ws is not None:
            ws.close()

    # ---------------------------------------------------------------- rpc
    def rpc(self, method: str, **params) -> object:
        ws = self._ensure()
        with self._lock:
            self._next_id += 1
            rid = self._next_id
        try:
            ws.send(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method,
                                "params": params}))
        except (OSError, WSError) as exc:
            with self._lock:
                if self._ws is ws:
                    self._ws = None
            raise AgentError("agent_unreachable", f"send failed: {exc}") from exc
        deadline = time.monotonic() + RPC_TIMEOUT_S
        while True:
            with self._lock:
                frame = self._responses.pop(rid, None)
            if frame is not None:
                break
            if time.monotonic() > deadline:
                raise AgentError("agent_timeout", f"no answer for {method}")
            time.sleep(0.05)
        if "error" in frame:
            err = frame["error"]
            if isinstance(err, dict):
                raise AgentError(str(err.get("code") or "agent_error"),
                                 str(err.get("message") or ""))
            raise AgentError("agent_error", str(err))
        return frame.get("result")

    # ----------------------------------------------------------- commands
    def submit(self, text: str, session_id: str | None = None) -> dict:
        result = self.rpc("prompt.submit", session_id=session_id,
                          input_id=uuid.uuid4().hex, text=text)
        return result if isinstance(result, dict) else {"receipt": result}

    def interrupt(self, session_id: str) -> dict:
        result = self.rpc("session.interrupt", session_id=session_id)
        return result if isinstance(result, dict) else {}

    def respond(self, prompt_id: str, choice: str, session_id: str | None = None,
                execution_generation: int | None = None) -> dict:
        params: dict = {"prompt_id": prompt_id, "choice": choice}
        if session_id is not None:
            params["session_id"] = session_id
        if execution_generation is not None:
            params["execution_generation"] = execution_generation
        result = self.rpc("approval.respond", **params)
        return result if isinstance(result, dict) else {}

    # ------------------------------------------------------------- events
    def events_since(self, last_id: int) -> tuple[list, int]:
        with self._lock:
            fresh = [e for e in self._events if e["id"] > last_id]
            tail = self._event_id
        return fresh, tail

    # -------------------------------------------------------------- http
    def http_get(self, path: str) -> object:
        with self._lock:
            url, token = self._url, self._token
        if not url:
            raise AgentError("agent_unreachable", "no agent_url configured")
        req = urllib.request.Request(url + path)
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_S) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            raise AgentError("agent_error", f"dashboard {path} -> {exc.code}") from exc
        except (urllib.error.URLError, OSError, TimeoutError, json.JSONDecodeError) as exc:
            raise AgentError("agent_unreachable", f"dashboard {path}: {exc}") from exc

    def sessions(self) -> list:
        data = self.http_get("/api/sessions")
        if isinstance(data, dict):
            for key in ("sessions", "items", "data"):
                if isinstance(data.get(key), list):
                    return data[key]
            return []
        return data if isinstance(data, list) else []

    def messages(self, session_id: str) -> list:
        data = self.http_get(f"/api/sessions/{session_id}/messages")
        if isinstance(data, dict):
            for key in ("messages", "items", "data"):
                if isinstance(data.get(key), list):
                    return data[key]
            return []
        return data if isinstance(data, list) else []