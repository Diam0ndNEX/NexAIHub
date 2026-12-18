"""HTTP server: ThreadingHTTPServer + a small route table per BRIDGE_API.md."""

from __future__ import annotations

import hmac
import json
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import VERSION
from .agent import AgentError, AgentRelay
from . import filesapi as files
from . import gitapi
from .config import config_path, default_data_dir, load as load_config, save as save_config
from .convsync import ConversationStore
from .jobs import JobManager
from .keepawake import KeepAwake
from .engine import LlamaCppEngine, make_engine
from .health import diagnose
from .lmstudio import LMStudio, LmsBusy, LmsFailed, LmsMissing
from .netinfo import NetInfo
from .pin import PinManager
from .ratelimit import RateLimiter
from .store import Store
from .sysinfo import Sampler


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str, extra: dict | None = None):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message
        self.extra = extra or {}


class Bridge:
    """Everything the handlers need; owns lifecycle of the worker threads."""

    def __init__(self, cfg: dict, store: Store, fake: bool, data_dir: str):
        self.cfg = cfg
        self.store = store
        self.fake = fake
        self.data_dir = data_dir
        self.started_at = time.time()
        self.last_client_seen = 0.0
        self.engine = make_engine(cfg, fake=fake)
        # Diagnostic engines for /v1/status issues (M17): separate instances
        # so the 5-second health caches do the probing, not the request path.
        self._diag_lm = LMStudio(cfg, fake=fake)
        self._diag_llamacpp = LlamaCppEngine(cfg)
        self.sampler = Sampler()
        self.netinfo = NetInfo()
        self.jobs = JobManager(self.engine, store=store)
        self.convs = ConversationStore(data_dir)
        # M17: flush every line — with stdout redirected to bridge.log,
        # bare print() block-buffers and the rotating PIN boxes never
        # reached the file, so pin.ps1 kept reporting the startup PIN.
        self.pin = PinManager(printer=lambda line: print(line, flush=True))
        self.limiter = RateLimiter()  # per-client failed-attempt cooldowns (M13)
        self.agent = AgentRelay(printer=lambda line: print(line, flush=True))  # Hermes dashboard relay (M14)
        self.agent.configure(cfg)
        self.keepawake = KeepAwake(self._keepawake_enabled)
        self.jobs.keepawake = self.keepawake
        self._pin_timer = None

    def _keepawake_enabled(self, value=None) -> bool:
        if value is not None:
            self.cfg["keep_awake_when_connected"] = bool(value)
        return bool(self.cfg.get("keep_awake_when_connected"))

    def keepawake_state(self) -> dict:
        enabled = self._keepawake_enabled()
        active = self.keepawake.is_active()
        if active and self.jobs.running_count() > 0:
            reason = "job running"
        elif active:
            reason = "client seen recently"
        else:
            reason = "idle"
        return {"enabled": enabled, "active": active, "reason": reason}

    def start(self) -> None:
        self.sampler.start()
        self.netinfo.start()
        self.keepawake.start()
        self._pin_timer = threading.Thread(target=self._pin_loop,
                                           name="nex-pin", daemon=True)
        self._pin_timer.start()

    def _pin_loop(self) -> None:
        while True:
            time.sleep(600)
            self.pin.rotate()

    def stop(self) -> None:
        self.sampler.stop()
        self.netinfo.stop()
        self.keepawake.stop()

    # ------------------------------------------------------------------ pair

    def pair(self, body: dict, client_ip: str) -> dict:
        # Rate-limit wrong PINs per client with growing delays (M13).
        # A correct PIN always goes through and resets the cooldown.
        key = "%s:pin" % client_ip
        result = self.pin.check(str(body.get("pin", "")))
        if result == "locked":
            wait = int(self.pin.locked_remaining()) + 1
            raise ApiError(429, "conflict", "PIN locked, try again in %d s" % wait)
        if result == "wrong" or result == "rotated":
            remaining = self.limiter.blocked_for(key)
            if remaining > 0:
                raise ApiError(429, "rate_limited",
                               "too many wrong PINs, retry in %d s"
                               % (int(remaining) + 1),
                               {"retry_after": round(remaining, 1)})
            self.limiter.note_fail(key)
            message = ("wrong PIN, new PIN was printed" if result == "rotated"
                       else "wrong PIN")
            raise ApiError(403, "forbidden", message,
                           {"retry_after": round(self.limiter.blocked_for(key), 1)})
        self.limiter.reset(key)
        device = str(body.get("device", ""))[:80]
        token = self.store.issue_token(device, client_ip, 365)
        return {"token": token, "name": self.cfg.get("device_name", ""),
                "port": int(self.cfg.get("port", 8765)),
                "addresses": self.netinfo.addresses()}

    # ---------------------------------------------------------------- status

    def issues(self) -> list[str]:
        """Plain-word list of what is wrong (M17 item 5). Empty = all good."""
        return diagnose(self.cfg,
                        lm_reachable=bool(self._diag_lm.reachable()),
                        llamacpp_reachable=bool(self._diag_llamacpp.reachable()))

    def status(self) -> dict:
        return {
            "version": VERSION,
            "name": self.cfg.get("device_name", ""),
            "uptime_s": round(time.time() - self.started_at, 1),
            "fake": self.fake,
            "lmstudio": {"reachable": self.engine.reachable(),
                         "url": getattr(self.engine, "url", ""),
                         "loaded": self.engine.loaded(),
                         "engine": str(self.cfg.get("engine") or "lmstudio")},
            "keep_awake": self.keepawake_state(),
            "jobs_running": self.jobs.running_count(),
            # M17: the address the phone should use + plain-word diagnostics.
            "public_url": str(self.cfg.get("public_url") or ""),
            "bind_host": str(self.cfg.get("bind_host") or "127.0.0.1"),
            "issues": self.issues(),
        }

    def system(self) -> dict:
        return self.sampler.latest() or {"t": time.time(), "gpu": None,
                                         "cpu_pct": None, "ram_used_mb": None,
                                         "ram_total_mb": None, "battery": None}

    def system_history(self, seconds: int) -> dict:
        return {"samples": self.sampler.history(seconds)}

    # ---------------------------------------------------------------- models

    def models(self) -> dict:
        return self.engine.models()

    def _lms_error(self, exc) -> ApiError:
        if isinstance(exc, LmsBusy):
            return ApiError(409, "conflict", str(exc))
        tail = "\n".join((getattr(exc, "output", "") or "").splitlines()[-20:])
        return ApiError(502, "lms_failed", tail or str(exc))

    def load_model(self, body: dict) -> dict:
        key = str(body.get("key", ""))
        if not key:
            raise ApiError(400, "bad_request", "key is required")
        context = body.get("context_length")
        try:
            seconds = self.engine.load(key, int(context) if context else None)
        except (LmsBusy, LmsFailed, LmsMissing) as exc:
            raise self._lms_error(exc)
        return {"ok": True, "seconds": round(seconds, 1)}

    def unload_model(self, body: dict) -> dict:
        try:
            self.engine.unload(key=body.get("key"),
                               all_models=bool(body.get("all")))
        except (LmsBusy, LmsFailed, LmsMissing) as exc:
            raise self._lms_error(exc)
        return {"ok": True}

    def start_server(self) -> dict:
        try:
            self.engine.server_start()
        except (LmsFailed, LmsMissing) as exc:
            raise self._lms_error(exc)
        return {"ok": True}

    # ----------------------------------------------------------- chat jobs

    def create_job(self, body: dict) -> dict:
        model = str(body.get("model", ""))
        messages = body.get("messages")
        if not model or not isinstance(messages, list) or not messages:
            raise ApiError(400, "bad_request", "model and messages are required")
        params = body.get("params") or {}
        if not isinstance(params, dict):
            raise ApiError(400, "bad_request", "params must be an object")
        job = self.jobs.submit(model, messages, params,
                               conversation_id=body.get("conversation_id"),
                               message_id=body.get("message_id"))
        return {"job_id": job.id}

    def job(self, job_id: str) -> dict:
        found = self.jobs.get(job_id)
        if found is None:
            raise ApiError(404, "not_found", "job not found")
        return found.public()

    def recent_jobs(self) -> dict:
        return {"jobs": self.jobs.recent(50)}

    def cancel_job(self, job_id: str) -> dict:
        if self.jobs.get(job_id) is None:
            raise ApiError(404, "not_found", "job not found")
        self.jobs.cancel(job_id)
        return {"ok": True}

    # ---------------------------------------------------------------- files

    def file_roots(self) -> dict:
        roots = [r for r in (self.cfg.get("roots") or []) if isinstance(r, dict)]
        return {"roots": [{"name": r.get("name"),
                           "writable": bool(self.cfg.get("allow_file_write"))}
                          for r in roots]}

    def _root(self, name: str) -> str:
        root = files.resolve_root(self.cfg, name)
        if root is None:
            raise ApiError(404, "not_found", "unknown root: %s" % name)
        return root

    def file_list(self, root: str, path: str) -> dict:
        base = self._root(root)
        rel = path or ""
        if files.is_secret(rel):
            raise ApiError(403, "forbidden", "secret file")
        full = files.safe_join(base, rel) if rel else base
        if full is None:
            raise ApiError(403, "forbidden", "unsafe path")
        if not os.path.isdir(full):
            raise ApiError(404, "not_found", "directory not found")
        entries = files.list_dir(full, "")
        # Hide secret entries inside the listing too (M11).
        prefix = rel.strip().strip("/")
        return {"path": rel,
                "entries": [e for e in entries if not files.is_secret(
                    (prefix + "/" + e["name"]) if prefix else e["name"])]}

    def file_search(self, root: str, query: str) -> dict:
        # Quick open (M16 A4): same root rules as file_list; secrets and
        # hidden dirs are skipped inside the walk.
        base = self._root(root)
        return {"query": query,
                "results": files.search_files(base, query)}

    def file_read(self, root: str, path: str) -> dict:
        base = self._root(root)
        full = files.safe_join(base, path or "")
        if full is None:
            raise ApiError(403, "forbidden", "unsafe path")
        if files.is_secret(path or ""):
            raise ApiError(403, "forbidden", "secret file")
        if not os.path.isfile(full):
            raise ApiError(404, "not_found", "file not found")
        result = files.read_text(full, int(self.cfg.get("max_file_bytes", 1048576)))
        if result["binary"]:
            raise ApiError(415, "bad_request", "binary file")
        return {"content": result["content"], "size": result["size"],
                "modified": result["modified"], "language": result["language"],
                "truncated": result["truncated"]}

    def file_write(self, body: dict) -> dict:
        if not self.cfg.get("allow_file_write", True):
            raise ApiError(403, "forbidden", "file write disabled")
        base = self._root(str(body.get("root", "")))
        path = str(body.get("path", ""))
        full = files.safe_join(base, path)
        if full is None:
            raise ApiError(403, "forbidden", "unsafe path")
        if files.is_secret(path):
            raise ApiError(403, "forbidden", "secret file")
        content = body.get("content")
        if not isinstance(content, str):
            raise ApiError(400, "bad_request", "content is required")
        parent = os.path.dirname(full)
        if parent and not os.path.isdir(parent):
            os.makedirs(parent, exist_ok=True)
        result = files.write_text(full, content, body.get("expected_modified"),
                                  bool(body.get("force", False)))
        if not result["ok"]:
            raise ApiError(409, "conflict", "file changed on disk",
                           extra={"modified": result["modified"]})
        return {"ok": True, "modified": result["modified"]}

    # ----------------------------------------------------------------- git

    def git_status(self, root: str) -> dict:
        base = self._root(root)
        return gitapi.status(base)

    def git_diff(self, root: str, path: str) -> dict:
        base = self._root(root)
        rel = path or ""
        full = files.safe_join(base, rel) if rel else base
        if full is None:
            raise ApiError(403, "forbidden", "unsafe path")
        if files.is_secret(rel):
            raise ApiError(403, "forbidden", "secret file")
        result = gitapi.diff(base, rel, exists=os.path.isfile(full))
        if result.get("error") == "file_not_found":
            raise ApiError(404, "not_found", "file not found")
        return result

    # ------------------------------------------------------- conversation sync

    def conversations(self, since: float) -> dict:
        return {"items": self.convs.list_since(since), "now": time.time()}

    def conversation(self, conv_id: str) -> dict:
        obj = self.convs.get(conv_id)
        if obj is None:
            raise ApiError(404, "not_found", "conversation not found")
        return obj

    def put_conversation(self, conv_id: str, body: dict) -> dict:
        body.setdefault("id", conv_id)
        conflict = self.convs.put(body)
        if conflict is not None:
            raise ApiError(409, "conflict", "server is newer",
                           extra={"server": conflict})
        return {"ok": True}

    def delete_conversation(self, conv_id: str) -> dict:
        self.convs.delete(conv_id)
        return {"ok": True}

    def pin_conversation(self, conv_id: str, pinned: bool) -> dict:
        obj = self.convs.set_pinned(conv_id, bool(pinned))
        if obj is None:
            raise ApiError(404, "not_found", "conversation not found")
        return obj


_JOB_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")

_READ_TIMEOUT_S = 60.0          # idle keep-alive connections (M11)
_MAX_HEADER_BYTES = 32 * 1024   # request header budget (M11)
_MAX_HEADERS = 100
_AGENT_FEED_IDLE_S = 120.0      # agent SSE feed ends after this much silence (M14)


class Handler(BaseHTTPRequestHandler):
    server_version = "NexBridge/" + VERSION
    protocol_version = "HTTP/1.1"

    def setup(self) -> None:
        super().setup()
        if self.connection is not None:
            # Read/write timeout so a stalled client cannot pin a worker
            # thread forever; idle keep-alive connections expire (M11).
            self.connection.settimeout(_READ_TIMEOUT_S)

    def handle(self) -> None:
        try:
            super().handle()
        except (TimeoutError, OSError):
            pass  # idle keep-alive expiry or vanished client

    # -------------------------------------------------------------- plumbing

    @property
    def bridge(self) -> Bridge:
        return self.server.bridge

    def log_message(self, fmt, *args) -> None:
        pass  # quiet by default; the app shows activity in status

    def client_ip(self) -> str:
        return self.client_address[0] if self.client_address else ""

    def authorized(self) -> bool:
        header = self.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return False
        token = header[7:].strip()
        if hmac.compare_digest(token, str(self.bridge.cfg.get("token", ""))):
            return True
        # Tokens issued by /v1/pair live in the pairing store.
        return self.bridge.store.check_token(token)

    def read_body(self) -> dict:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length > files.MAX_BODY_BYTES:
            raise ApiError(413, "too_large", "body larger than 25 MB")
        raw = self.rfile.read(length) if length else b""
        if not raw:
            return {}
        try:
            value = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise ApiError(400, "bad_request", "invalid JSON body")
        return value if isinstance(value, dict) else {}

    def query(self) -> dict:
        from urllib.parse import parse_qs, urlparse
        parsed = urlparse(self.path)
        return {k: v[0] for k, v in parse_qs(parsed.query).items()}

    # ---------------------------------------------------------------- output

    def send_json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Nex-Bridge", VERSION)
        self.end_headers()
        self.wfile.write(data)

    def reply_error(self, status: int, code: str, message: str = "",
                    extra: dict | None = None) -> None:
        # Distinct name: BaseHTTPRequestHandler.send_error(code, message)
        # stays intact for the built-in paths (e.g. 501 unsupported method).
        payload = {"error": code, "message": message}
        if extra:
            payload.update(extra)
        self.send_json(status, payload)

    def send_sse(self, generator) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.send_header("X-Nex-Bridge", VERSION)
        self.end_headers()
        self.close_connection = True
        try:
            for chunk in generator:
                self.wfile.write(chunk.encode("utf-8"))
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass  # client disconnected; the job keeps running

    # ------------------------------------------------------------- dispatch

    def do_GET(self) -> None:
        self._dispatch("GET")

    def do_POST(self) -> None:
        self._dispatch("POST")

    def do_PUT(self) -> None:
        self._dispatch("PUT")

    def do_DELETE(self) -> None:
        self._dispatch("DELETE")

    def do_HEAD(self) -> None:
        self._dispatch("GET", head=True)

    def _dispatch(self, method: str, head: bool = False) -> None:
        bridge = self.bridge
        path = self.path.split("?", 1)[0]
        bridge.last_client_seen = time.time()
        bridge.keepawake.touch()
        header_bytes = sum(len(k) + len(v) + 4 for k, v in self.headers.items())
        if len(self.headers) > _MAX_HEADERS or header_bytes > _MAX_HEADER_BYTES:
            self.reply_error(431, "too_large", "request headers too large")
            self.close_connection = True
            return
        try:
            if path == "/ping":
                self._route_ping(bridge)
                return
            if path == "/v1/pair" and method == "POST":
                self._route_pair(bridge)
                return
            if not self.authorized():
                # Rate-limit failed token attempts per client (M13).
                key = "%s:token" % self.client_ip()
                remaining = self.bridge.limiter.blocked_for(key)
                if remaining > 0:
                    self.reply_error(
                        429, "rate_limited",
                        "too many failed attempts, retry in %d s"
                        % (int(remaining) + 1),
                        {"retry_after": round(remaining, 1)})
                else:
                    delay = self.bridge.limiter.note_fail(key)
                    self.reply_error(401, "unauthorized",
                                     "missing or wrong token",
                                     {"retry_after": delay})
                return
            self.bridge.limiter.reset("%s:token" % self.client_ip())
            self._route_authed(bridge, method, path)
        except ApiError as exc:
            self.reply_error(exc.status, exc.code, exc.message, exc.extra)
        except BrokenPipeError:
            pass
        except Exception as exc:  # noqa: BLE001 - never kill a worker thread
            self.reply_error(500, "internal", "internal error: %s" % exc)
        finally:
            if head:
                try:
                    self.wfile.flush()
                except OSError:
                    pass

    def _route_authed(self, bridge: Bridge, method: str, path: str) -> None:
        query = self.query()
        if method == "GET" and path == "/v1/status":
            self.send_json(200, bridge.status())
        elif method == "GET" and path == "/v1/system":
            self.send_json(200, bridge.system())
        elif method == "GET" and path == "/v1/system/history":
            try:
                seconds = max(1, int(query.get("seconds", "600")))
            except ValueError:
                seconds = 600
            self.send_json(200, bridge.system_history(seconds))
        elif method == "GET" and path == "/v1/models":
            self.send_json(200, bridge.models())
        elif method == "POST" and path == "/v1/models/load":
            self.send_json(200, bridge.load_model(self.read_body()))
        elif method == "POST" and path == "/v1/models/unload":
            self.send_json(200, bridge.unload_model(self.read_body()))
        elif method == "POST" and path == "/v1/server/start":
            self.send_json(200, bridge.start_server())
        elif method == "POST" and path == "/v1/chat/jobs":
            self.send_json(201, bridge.create_job(self.read_body()))
        elif method == "GET" and path == "/v1/chat/jobs":
            self.send_json(200, bridge.recent_jobs())
        elif (method == "GET" and path.startswith("/v1/chat/jobs/")) or \
                (method == "POST" and path.startswith("/v1/chat/jobs/")
                 and path.endswith("/cancel")):
            self._route_job(bridge, query, path[len("/v1/chat/jobs/"):])
        elif method == "GET" and path == "/v1/keepawake":
            self.send_json(200, bridge.keepawake_state())
        elif method == "POST" and path == "/v1/keepawake":
            body = self.read_body()
            bridge.keepawake.set_enabled(bool(body.get("enabled")))
            self.send_json(200, bridge.keepawake_state())
        elif method == "GET" and path == "/v1/files/roots":
            self.send_json(200, bridge.file_roots())
        elif method == "GET" and path == "/v1/files/list":
            self.send_json(200, bridge.file_list(query.get("root", ""),
                                                 query.get("path", "")))
        elif method == "GET" and path == "/v1/files/read":
            self.send_json(200, bridge.file_read(query.get("root", ""),
                                                 query.get("path", "")))
        elif method == "GET" and path == "/v1/files/search":
            self.send_json(200, bridge.file_search(query.get("root", ""),
                                                   query.get("q", "")))
        elif method == "POST" and path == "/v1/files/write":
            self.send_json(200, bridge.file_write(self.read_body()))
        # ------------------------------------------------------------- git (M16)
        elif method == "GET" and path == "/v1/git/status":
            self.send_json(200, bridge.git_status(query.get("root", "")))
        elif method == "GET" and path == "/v1/git/diff":
            self.send_json(200, bridge.git_diff(query.get("root", ""),
                                                query.get("path", "")))
        elif method == "GET" and path == "/v1/conversations":
            try:
                since = float(query.get("since", "0"))
            except ValueError:
                since = 0.0
            self.send_json(200, bridge.conversations(since))
        elif path.startswith("/v1/conversations/"):
            self._route_conversation(bridge, method, path[len("/v1/conversations/"):])
        # ---------------------------------------------------------- agent (M14)
        elif method == "POST" and path == "/v1/agent/tasks":
            self._route_agent_task(bridge, self.read_body())
        elif method == "GET" and path == "/v1/agent/events":
            self._route_agent_events(bridge, query)
        elif method == "GET" and path == "/v1/agent/sessions":
            self.send_json(200, {"sessions": bridge.agent.sessions()})
        elif method == "GET" and path.startswith("/v1/agent/sessions/"):
            self._route_agent_session(bridge, path[len("/v1/agent/sessions/"):])
        elif method == "POST" and path.startswith("/v1/agent/approvals/"):
            self._route_agent_respond(bridge, path[len("/v1/agent/approvals/"):],
                                      self.read_body())
        elif method == "POST" and path == "/v1/agent/interrupt":
            body = self.read_body()
            sid = str(body.get("session_id") or "")
            if not sid:
                self.reply_error(400, "bad_request", "session_id required")
            else:
                self.send_json(200, bridge.agent.interrupt(sid))
        else:
            self.reply_error(404, "not_found", "no such endpoint: %s %s" % (method, path))

    def _agent_error(self, exc: AgentError) -> None:
        status = {"agent_unreachable": 503, "agent_timeout": 504}.get(exc.code, 502)
        self.reply_error(status, exc.code, exc.message)

    def _route_agent_task(self, bridge: Bridge, body: dict) -> None:
        text = str(body.get("prompt") or body.get("text") or "").strip()
        if not text:
            self.reply_error(400, "bad_request", "prompt required")
            return
        sid = body.get("session_id")
        try:
            receipt = bridge.agent.submit(text, session_id=str(sid) if sid else None)
        except AgentError as exc:
            self._agent_error(exc)
        else:
            self.send_json(200, receipt)

    def _route_agent_events(self, bridge: Bridge, query: dict) -> None:
        try:
            last = int(query.get("since", "0"))
        except ValueError:
            last = 0
        self.send_sse(self._agent_event_feed(bridge, last))

    def _agent_event_feed(self, bridge: Bridge, last: int):
        """SSE feed of parked agent events; ends after 120 s of silence."""
        idle_deadline = time.monotonic() + _AGENT_FEED_IDLE_S
        while True:
            fresh, tail = bridge.agent.events_since(last)
            for event in fresh:
                last = event["id"]
                yield "data: %s\n\n" % json.dumps(event, ensure_ascii=False)
            if fresh:
                idle_deadline = time.monotonic() + _AGENT_FEED_IDLE_S
                continue
            if time.monotonic() > idle_deadline:
                yield 'data: {"done": true}\n\n'
                return
            time.sleep(0.5)

    def _route_agent_session(self, bridge: Bridge, rest: str) -> None:
        if rest.endswith("/messages"):
            sid = rest[: -len("/messages")]
            self.send_json(200, {"messages": bridge.agent.messages(sid)})
        elif rest:
            session = bridge.agent.http_get("/api/sessions/" + rest)
            self.send_json(200, session if isinstance(session, dict)
                           else {"session": session})
        else:
            self.reply_error(404, "not_found", "no such endpoint")

    def _route_agent_respond(self, bridge: Bridge, rest: str, body: dict) -> None:
        prompt_id = rest[: -len("/respond")] if rest.endswith("/respond") else rest
        if not prompt_id:
            self.reply_error(404, "not_found", "no such endpoint")
            return
        choice = str(body.get("choice") or body.get("decision") or "")
        if not choice:
            self.reply_error(400, "bad_request", "choice required")
            return
        sid = body.get("session_id")
        gen = body.get("execution_generation")
        try:
            result = bridge.agent.respond(
                prompt_id, choice,
                session_id=str(sid) if sid else None,
                execution_generation=int(gen) if gen is not None else None)
        except AgentError as exc:
            self._agent_error(exc)
        else:
            self.send_json(200, result)

    def _route_ping(self, bridge: Bridge) -> None:
        self.send_json(200, {"app": "nex-bridge", "version": VERSION,
                             "name": bridge.cfg.get("device_name", ""),
                             "pairing": True})

    def _route_pair(self, bridge: Bridge) -> None:
        body = self.read_body()
        result = bridge.pair(body, self.client_ip())
        hosts = ",".join(a["host"] for a in result["addresses"][:2])
        url = ("nexai://pair?name=%s&port=%d&token=%s&hosts=%s"
               % (result["name"], result["port"], result["token"], hosts))
        print(url, flush=True)
        self.send_json(200, result)

    def _route_job(self, bridge: Bridge, query: dict, rest: str) -> None:
        if rest.endswith("/stream"):
            job_id = rest[: -len("/stream")]
            try:
                from_i = max(0, int(query.get("from", "0")))
            except ValueError:
                from_i = 0
            if not _JOB_ID_RE.match(job_id):
                self.reply_error(404, "not_found", "job not found")
                return
            self.send_sse(bridge.jobs.stream(job_id, from_i))
        elif rest.endswith("/cancel"):
            job_id = rest[: -len("/cancel")]
            self.send_json(200, bridge.cancel_job(job_id))
        elif _JOB_ID_RE.match(rest):
            self.send_json(200, bridge.job(rest))
        else:
            self.reply_error(404, "not_found", "no such endpoint")

    def _route_conversation(self, bridge: Bridge, method: str, conv_id: str) -> None:
        if method == "GET":
            self.send_json(200, bridge.conversation(conv_id))
        elif method == "PUT":
            self.send_json(200, bridge.put_conversation(conv_id, self.read_body()))
        elif method == "DELETE":
            self.send_json(200, bridge.delete_conversation(conv_id))
        else:
            self.reply_error(404, "not_found", "no such endpoint")


def run(port: int | None = None, data_dir: str | None = None,
        fake_llm: bool = False, print_token: bool = False,
        new_token: bool = False) -> int:
    """Entry point called from nex_bridge.py."""
    cfg_path = config_path(data_dir)
    cfg = load_config(cfg_path)
    if new_token:
        import secrets
        cfg["token"] = secrets.token_urlsafe(32)
        save_config(cfg_path, cfg)
    if port:
        cfg["port"] = int(port)
    data_directory = data_dir or default_data_dir()

    if print_token:
        print(cfg["token"])
        return 0

    store = Store(data_directory)
    bridge = Bridge(cfg, store, fake=fake_llm, data_dir=data_directory)
    bridge.start()

    httpd = ThreadingHTTPServer((str(cfg.get("bind_host", "127.0.0.1")),
                                 int(cfg["port"])), Handler)
    httpd.daemon_threads = True
    httpd.bridge = bridge
    thread = threading.Thread(target=httpd.serve_forever,
                              name="nex-http", daemon=True)
    thread.start()

    print("Nex Bridge %s on port %d (fake-llm: %s)"
          % (VERSION, cfg["port"], "on" if fake_llm else "off"), flush=True)

    # Auto-start the model server unless disabled or fake mode
    # (a no-op for the llamacpp engine; llama-server runs standalone).
    if cfg.get("auto_start_server", True) and not fake_llm:
        try:
            if not bridge.engine.reachable():
                bridge.engine.server_start()
        except (LmsFailed, LmsMissing):
            print("warning: could not start the LM Studio server", flush=True)

    try:
        while thread.is_alive():
            thread.join(0.5)
    except KeyboardInterrupt:
        print("\nshutting down...", flush=True)
    finally:
        httpd.shutdown()
        bridge.stop()
        store.flush_pairings()  # persist last_used on shutdown (M11)
    return 0