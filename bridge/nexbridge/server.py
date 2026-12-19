"""HTTP server: ThreadingHTTPServer + a small route table per BRIDGE_API.md.

M19: the bridge is the laptop side of the Nex AI control panel. Routes:
pairing, status, system stats, chat jobs (the emergency chat), keep
awake, services (start/stop/restart), saved commands, the terminal and
model speed from the Basalt log. The old Models / Files / Git /
Conversations / Agent routes are gone (fewer routes = less that can
reach into the laptop).
"""

from __future__ import annotations

import hmac
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import VERSION
from .commands import (_validated_entry, create_command, delete_command,
                       load_commands, run_shell, update_command)
from .config import config_path, default_data_dir, load as load_config, save as save_config
from .engine import make_engine
from .events import EventHub, Watcher
from .health import diagnose
from .jobs import JobManager
from .keepawake import KeepAwake
from .modelspeed import SpeedMonitor
from .netinfo import NetInfo
from .pin import PinManager
from .power import cancel_power, run_power, system_uptime_s
from .ratelimit import RateLimiter
from .scheduler import Scheduler
from .services import ServiceConflict, ServiceManager
from .store import Store
from .sysinfo import Sampler


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str, extra: dict | None = None):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message
        self.extra = extra or {}


_BRIDGE_SERVICE_ID = "bridge"

# M20: one server-sent event frame (the events stream, BRIDGE_API.md §15).
def _sse(event: str, payload: dict) -> str:
    return "event: %s\ndata: %s\n\n" % (event,
                                        json.dumps(payload, ensure_ascii=False))


class Bridge:
    """Everything the handlers need; owns lifecycle of the worker threads."""

    def __init__(self, cfg: dict, store: Store, fake: bool, data_dir: str,
                 cfg_dir: str):
        self.cfg = cfg
        self.store = store
        self.fake = fake
        self.data_dir = data_dir
        self.cfg_dir = cfg_dir
        self.started_at = time.time()
        self.last_client_seen = 0.0
        self.engine = make_engine(cfg, fake=fake)
        self.sampler = Sampler()
        self.netinfo = NetInfo()
        self.jobs = JobManager(self.engine, store=store)
        # M17: flush every line - with stdout redirected to bridge.log,
        # bare print() block-buffers and the rotating PIN boxes never
        # reached the file, so pin.ps1 kept reporting the startup PIN.
        self._print = lambda line: print(line, flush=True)
        self.pin = PinManager(printer=self._print)
        self.limiter = RateLimiter()  # per-client failed-attempt cooldowns (M13)
        self.keepawake = KeepAwake(self._keepawake_enabled)
        self.jobs.keepawake = self.keepawake
        # M19: services, model speed from the Basalt log.
        self.services = ServiceManager(cfg_dir, printer=self._print)
        self.speed = SpeedMonitor(self._speed_log_path)
        # M20: live events (services watcher + battery thresholds),
        # laptop power actions, scheduled commands, command run history.
        self.events = EventHub()
        self.watcher = Watcher(
            services_provider=lambda:
                self.services.list_public().get("services", []),
            battery_provider=lambda:
                (self.sampler.latest() or {}).get("battery"),
            hub=self.events)
        self.scheduler = Scheduler(self.cfg_dir, hub=self.events,
                                   printer=self._print)
        self._command_history: deque = deque(maxlen=50)
        self._pin_timer = None
        self._exiting = False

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

    def _speed_log_path(self) -> str | None:
        """Basalt's log file: config key first, then the services list."""
        configured = str(self.cfg.get("basalt_log") or "").strip()
        if configured:
            return configured
        return self.services.log_path_for("basalt")

    def start(self) -> None:
        self.sampler.start()
        self.netinfo.start()
        self.keepawake.start()
        self.speed.start()
        self.watcher.start()
        self.scheduler.start()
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
        self.speed.stop()
        self.watcher.stop()
        self.scheduler.stop()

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
        """Plain-word list of what is wrong (M17). Empty = all good."""
        return diagnose(self.cfg,
                        llamacpp_reachable=bool(self.engine.reachable()))

    def status(self) -> dict:
        return {
            "version": VERSION,
            "name": self.cfg.get("device_name", ""),
            "uptime_s": round(time.time() - self.started_at, 1),
            "fake": self.fake,
            "lmstudio": {"reachable": self.engine.reachable(),
                         "url": getattr(self.engine, "url", ""),
                         "loaded": self.engine.loaded(),
                         "engine": "llamacpp"},
            "keep_awake": self.keepawake_state(),
            "jobs_running": self.jobs.running_count(),
            # M17: the address the phone should use + plain-word diagnostics.
            "public_url": str(self.cfg.get("public_url") or ""),
            "bind_host": str(self.cfg.get("bind_host") or "127.0.0.1"),
            "issues": self.issues(),
            # M19: the free terminal is off unless the owner turned it on.
            "terminal_enabled": bool(self.cfg.get("terminal_enabled")),
        }

    def system(self) -> dict:
        return self.sampler.latest() or {"t": time.time(), "gpu": None,
                                         "cpu_pct": None, "ram_used_mb": None,
                                         "ram_total_mb": None,
                                         "ram_available_mb": None,
                                         "battery": None}

    def system_history(self, seconds: int) -> dict:
        return {"samples": self.sampler.history(seconds)}

    # ------------------------------------------------------------- services

    def services_list(self) -> dict:
        result = self.services.list_public()
        # The bridge itself is a service card (M19): always running.
        bridge_log = os.path.join(self.data_dir, "bridge.log")
        result["services"].insert(0, {
            "id": _BRIDGE_SERVICE_ID,
            "name": "Nex Bridge (this app)",
            "running": True,
            "port": int(self.cfg.get("port", 8765)),
            "pid": os.getpid(),
            "uptime_s": round(time.time() - self.started_at, 1),
            "started_by": "bridge",
            "controllable": True,
            "restart_warning": "",
            "stop_warning": "Stopping the bridge drops the app connection "
                            "until it is started again.",
            "log_tail": (ServiceManager.log_tail(bridge_log)
                         if os.path.isfile(bridge_log) else []),
        })
        return result

    def service_action(self, service_id: str, action: str,
                       stop_conflicts: bool = False) -> dict:
        if service_id == _BRIDGE_SERVICE_ID:
            return self._bridge_self_action(action)
        try:
            return self.services.action(service_id, action,
                                        stop_conflicts=stop_conflicts)
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such service: %s" % service_id)

    def _bridge_self_action(self, action: str) -> dict:
        """Stop/restart the bridge itself: answer first, then exit."""
        if action == "start":
            return {"ok": True, "already": True, "service": {}}
        argv = [sys.executable] + [
            arg for arg in sys.argv[1:] if arg != "--print-token"]
        log_path = os.path.join(self.data_dir, "bridge.log")
        if action == "stop":
            self._self_exit(delay=0.8, relaunch=False, argv=argv,
                            log_path=log_path)
            return {"ok": True, "was_running": True, "service": {},
                    "message": "the bridge is stopping"}
        if action == "restart":
            # Spawn a detached copy; it retries the bind until this
            # process is gone (run() binds with retries).
            kwargs: dict = {"stdout": subprocess.DEVNULL,
                            "stderr": subprocess.STDOUT}
            try:
                if os.path.isfile(log_path):
                    kwargs["stdout"] = open(log_path, "ab")
                if os.name == "nt":
                    kwargs["creationflags"] = 0x00000200
                else:
                    kwargs["start_new_session"] = True
                subprocess.Popen(argv, **kwargs)
            except OSError as exc:
                raise ApiError(502, "internal",
                               "could not relaunch the bridge: %s" % exc)
            self._self_exit(delay=0.8, relaunch=False, argv=argv,
                            log_path=log_path)
            return {"ok": True, "restarted": True, "service": {},
                    "message": "the bridge is restarting"}
        raise ApiError(400, "bad_request", "unknown action")

    def _self_exit(self, delay: float, relaunch: bool, argv: list,
                   log_path: str) -> None:
        self._exiting = True
        def _exit() -> None:
            time.sleep(delay)
            self.store.flush_pairings()
            os._exit(0)
        threading.Thread(target=_exit, name="nex-exit", daemon=True).start()

    # ------------------------------------------------------- saved commands

    def commands_list(self) -> dict:
        commands, error = load_commands(self.cfg_dir)
        # M20: the public shape now carries command/cwd so the phone can
        # edit commands (BRIDGE_API.md section 7).
        return {"commands": [_validated_entry(c) for c in commands],
                "config_error": error}

    def command_run(self, command_id: str, timeout_s=None) -> dict:
        commands, _ = load_commands(self.cfg_dir)
        defn = next((c for c in commands if c["id"] == command_id), None)
        if defn is None:
            raise ApiError(404, "not_found",
                           "no such command: %s" % command_id)
        timeout = defn["timeout_s"]
        if timeout_s is not None:
            try:
                timeout = max(1, min(600, int(timeout_s)))
            except (TypeError, ValueError):
                pass
        self._print("[command] %s (%s) running" % (defn["id"], defn["name"]))
        result = run_shell(defn["command"], cwd=defn["cwd"], timeout=timeout)
        self._print("[command] %s -> exit %s (%.1fs)%s"
                    % (defn["id"], result["exit_code"], result["seconds"],
                       " TIMED OUT" if result["timed_out"] else ""))
        result["name"] = defn["name"]
        result["id"] = defn["id"]
        # M20: run history (id + exit code + a short output head only —
        # the full output never leaves the laptop outside the run itself).
        self._command_history.appendleft({
            "id": defn["id"], "name": defn["name"], "at": time.time(),
            "ok": bool(result["ok"]), "exit_code": result["exit_code"],
            "seconds": result["seconds"],
            "output_head": (result["output"] or "")[:300]})
        return result

    # ------------------------------------------------------------ M20: power

    def power_info(self) -> dict:
        return {"system_uptime_s": system_uptime_s(),
                "supported": os.name == "nt",
                "actions": ["sleep", "restart", "shutdown"]}

    def power_action(self, body: dict) -> dict:
        if not isinstance(body, dict):
            raise ApiError(400, "bad_request", "body must be an object")
        action = str(body.get("action") or "").strip().lower()
        if action not in ("sleep", "restart", "shutdown"):
            raise ApiError(400, "bad_request",
                           "action must be sleep, restart or shutdown")
        delay_s = body.get("delay_s")
        try:
            delay_s = int(delay_s) if delay_s is not None else 0
        except (TypeError, ValueError):
            delay_s = 0
        return run_power(action, delay_s, dry_run=bool(body.get("dry_run")))

    def power_cancel(self, body: dict) -> dict:
        if not isinstance(body, dict):
            body = {}
        return cancel_power(dry_run=bool(body.get("dry_run")))

    # ------------------------------------------------- M20: command management

    def commands_history(self) -> dict:
        return {"history": list(self._command_history)}

    def command_create(self, body: dict) -> dict:
        try:
            return create_command(self.cfg_dir, body)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    def command_update(self, command_id: str, body: dict) -> dict:
        try:
            return update_command(self.cfg_dir, command_id, body)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such command: %s" % command_id)

    def command_delete(self, command_id: str) -> dict:
        try:
            removed = delete_command(self.cfg_dir, command_id)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such command: %s" % command_id)
        return {"ok": True, "removed": removed}

    # ----------------------------------------------------- M20: schedules

    def schedules_list(self) -> dict:
        return self.scheduler.list_schedules()

    def schedules_create(self, body: dict) -> dict:
        try:
            return self.scheduler.create(body)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    def schedules_toggle(self, schedule_id: str, body: dict) -> dict:
        if not isinstance(body, dict):
            body = {}
        try:
            return self.scheduler.toggle(schedule_id,
                                         bool(body.get("enabled")))
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such schedule: %s" % schedule_id)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    def schedules_delete(self, schedule_id: str) -> dict:
        try:
            removed = self.scheduler.delete(schedule_id)
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such schedule: %s" % schedule_id)
        return {"ok": True, "removed": removed}

    # ------------------------------------------------------- M20: events

    def events_snapshot(self) -> dict:
        """The state a fresh /v1/events subscriber needs to prime itself."""
        services = self.services_list()["services"]
        sample = self.sampler.latest() or {}
        return {"services": [{"id": s.get("id"), "name": s.get("name"),
                              "running": bool(s.get("running")),
                              "pid": s.get("pid")} for s in services],
                "battery": sample.get("battery")}

    def terminal(self, body: dict) -> dict:
        if not self.cfg.get("terminal_enabled"):
            raise ApiError(403, "forbidden",
                           "The terminal is off. Set \"terminal_enabled\": "
                           "true in bridge/config.json and restart the "
                           "bridge (ops/start-bridge.ps1).")
        command = str(body.get("command") or "").strip()
        if not command:
            raise ApiError(400, "bad_request", "command is required")
        timeout = 30
        if body.get("timeout_s") is not None:
            try:
                timeout = max(1, min(300, int(body["timeout_s"])))
            except (TypeError, ValueError):
                pass
        shown = command if len(command) <= 200 else command[:200] + "..."
        self._print("[terminal] %s" % shown)
        result = run_shell(command, timeout=timeout, powershell=True)
        self._print("[terminal] -> exit %s (%.1fs)%s"
                    % (result["exit_code"], result["seconds"],
                       " TIMED OUT" if result["timed_out"] else ""))
        return result

    # ----------------------------------------------------------- chat jobs

    def _default_model(self) -> str:
        configured = str(self.cfg.get("chat_model") or "").strip()
        if configured:
            return configured
        try:
            return self.engine.default_model()
        except Exception:
            return "default"

    def create_job(self, body: dict) -> dict:
        # M19: the emergency chat does not pick a model; the bridge
        # resolves one (chat_model config, else the server's first model).
        model = str(body.get("model") or "").strip() or self._default_model()
        messages = body.get("messages")
        if not isinstance(messages, list) or not messages:
            raise ApiError(400, "bad_request", "messages are required")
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


_JOB_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")

_READ_TIMEOUT_S = 60.0          # idle keep-alive connections (M11)
_MAX_HEADER_BYTES = 32 * 1024   # request header budget (M11)
_MAX_HEADERS = 100
_MAX_BODY_BYTES = 25 * 1024 * 1024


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
        if length > _MAX_BODY_BYTES:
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
        # ------------------------------------------------------ chat jobs
        elif method == "POST" and path == "/v1/chat/jobs":
            self.send_json(201, bridge.create_job(self.read_body()))
        elif method == "GET" and path == "/v1/chat/jobs":
            self.send_json(200, bridge.recent_jobs())
        elif (method == "GET" and path.startswith("/v1/chat/jobs/")) or \
                (method == "POST" and path.startswith("/v1/chat/jobs/")
                 and path.endswith("/cancel")):
            self._route_job(bridge, query, path[len("/v1/chat/jobs/"):])
        # ------------------------------------------------------ keep awake
        elif method == "GET" and path == "/v1/keepawake":
            self.send_json(200, bridge.keepawake_state())
        elif method == "POST" and path == "/v1/keepawake":
            body = self.read_body()
            bridge.keepawake.set_enabled(bool(body.get("enabled")))
            self.send_json(200, bridge.keepawake_state())
        # ------------------------------------------------- services (M19)
        elif method == "GET" and path == "/v1/services":
            self.send_json(200, bridge.services_list())
        elif (method == "POST" and path.startswith("/v1/services/")
              and path.rsplit("/", 1)[-1] in ("start", "stop", "restart")):
            self._route_service_action(bridge, path)
        # ------------------------------------------- commands (M19)
        elif method == "GET" and path == "/v1/commands":
            self.send_json(200, bridge.commands_list())
        elif method == "POST" and path.startswith("/v1/commands/") \
                and path.endswith("/run"):
            self.send_json(200, bridge.command_run(
                path[len("/v1/commands/"):-len("/run")],
                self.read_body().get("timeout_s")))
        # ------------------------------------------------ commands (M20)
        elif method == "GET" and path == "/v1/commands/history":
            self.send_json(200, bridge.commands_history())
        elif method == "POST" and path == "/v1/commands":
            self.send_json(201, {"command": bridge.command_create(self.read_body())})
        elif method == "PUT" and path.startswith("/v1/commands/") \
                and not path.endswith("/run"):
            self.send_json(200, {"command": bridge.command_update(
                path[len("/v1/commands/"):], self.read_body())})
        elif method == "DELETE" and path.startswith("/v1/commands/") \
                and not path.endswith("/run"):
            self.send_json(200, bridge.command_delete(
                path[len("/v1/commands/"):]))
        # -------------------------------------------- power (M20)
        elif method == "GET" and path == "/v1/power":
            self.send_json(200, bridge.power_info())
        elif method == "POST" and path == "/v1/power":
            self.send_json(200, bridge.power_action(self.read_body()))
        elif method == "POST" and path == "/v1/power/cancel":
            self.send_json(200, bridge.power_cancel(self.read_body()))
        # ------------------------------------------ schedules (M20)
        elif method == "GET" and path == "/v1/schedules":
            self.send_json(200, bridge.schedules_list())
        elif method == "POST" and path == "/v1/schedules":
            self.send_json(201, {"schedule": bridge.schedules_create(self.read_body())})
        elif method == "POST" and path.startswith("/v1/schedules/") \
                and path.endswith("/toggle"):
            self.send_json(200, {"schedule": bridge.schedules_toggle(
                path[len("/v1/schedules/"):-len("/toggle")],
                self.read_body())})
        elif method == "DELETE" and path.startswith("/v1/schedules/"):
            self.send_json(200, bridge.schedules_delete(
                path[len("/v1/schedules/"):]))
        # -------------------------------------------- events (M20)
        elif method == "GET" and path == "/v1/events":
            self._route_events(bridge)
        # -------------------------------------------- terminal (M19)
        elif method == "POST" and path == "/v1/terminal":
            self.send_json(200, bridge.terminal(self.read_body()))
        # --------------------------------------- model speed (M19)
        elif method == "GET" and path == "/v1/model/speed":
            self.send_json(200, {
                "latest": bridge.speed.latest(),
                "history": bridge.speed.history(),
                "log": bridge._speed_log_path() or "",
            })
        # ------------------------------------- removed in M19 (proves it)
        elif path.startswith(("/v1/models", "/v1/files", "/v1/git",
                              "/v1/conversations", "/v1/agent",
                              "/v1/server")):
            self.reply_error(404, "not_found",
                             "no such endpoint: %s %s (removed in M19)"
                             % (method, path))
        else:
            self.reply_error(404, "not_found", "no such endpoint: %s %s" % (method, path))

    def _route_service_action(self, bridge: Bridge, path: str) -> None:
        parts = path[len("/v1/services/"):]
        service_id, _, action = parts.rpartition("/")
        body = self.read_body()
        stop_conflicts = bool(body.get("stop_conflicts"))
        try:
            result = bridge.service_action(service_id, action,
                                           stop_conflicts=stop_conflicts)
        except ServiceConflict as exc:
            self.reply_error(409, "conflict", str(exc),
                             {"conflicts": [{"id": c.id, "name": c.name}
                                            for c in exc.conflicts],
                              "port": exc.target.port})
            return
        self.send_json(200, result)

    def _route_events(self, bridge: Bridge) -> None:
        """M20: GET /v1/events — the live stream (BRIDGE_API.md §15).

        Sends the snapshot frame immediately (the app needs no extra
        request to prime its state), then each published event as it
        arrives. A ``: ping`` comment goes out whenever the queue has
        been idle for the ping interval, so intermediaries never time
        the connection out. Ends when the client disconnects.
        """
        sub_id, q = bridge.events.subscribe()
        ping_every = 20.0

        def generate():
            try:
                yield _sse("snapshot", bridge.events_snapshot())
                last_ping = time.time()
                while True:
                    try:
                        item = q.get(timeout=1.0)
                    except queue.Empty:
                        item = None
                    if item is not None:
                        yield _sse(item["event"], item["data"])
                        last_ping = time.time()
                        continue
                    if time.time() - last_ping >= ping_every:
                        yield ": ping\n\n"
                        last_ping = time.time()
            finally:
                bridge.events.unsubscribe(sub_id)

        self.send_sse(generate())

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


def _make_server(bind_host: str, port: int) -> ThreadingHTTPServer:
    """Bind with retries: a bridge restart spawns its replacement before
    the old process has fully exited, so the port may be busy for a moment."""
    last: OSError | None = None
    deadline = time.time() + 10.0
    while True:
        try:
            return ThreadingHTTPServer((bind_host, port), Handler)
        except OSError as exc:
            last = exc
            if time.time() > deadline:
                raise
            time.sleep(0.5)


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
    cfg_dir = os.path.dirname(cfg_path) or "."

    if print_token:
        print(cfg["token"])
        return 0

    store = Store(data_directory)
    bridge = Bridge(cfg, store, fake=fake_llm, data_dir=data_directory,
                    cfg_dir=cfg_dir)
    bridge.start()

    httpd = _make_server(str(cfg.get("bind_host", "127.0.0.1")),
                         int(cfg["port"]))
    httpd.daemon_threads = True
    httpd.bridge = bridge
    thread = threading.Thread(target=httpd.serve_forever,
                              name="nex-http", daemon=True)
    thread.start()

    print("Nex Bridge %s on port %d (fake-llm: %s)"
          % (VERSION, cfg["port"], "on" if fake_llm else "off"), flush=True)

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