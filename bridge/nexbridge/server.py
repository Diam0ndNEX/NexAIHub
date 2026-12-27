"""HTTP server: ThreadingHTTPServer + a small route table per BRIDGE_API.md.

M19: the bridge is the laptop side of the NexCore control panel. Routes:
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
import secrets
import shutil
import socketserver
import subprocess
import sys
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import VERSION, guard
from .modelpage import PageError, page_url
from .commands import (_validated_entry, create_command, delete_command,
                       load_commands, run_shell, update_command)
from .chatfiles import (FileProblem, LaptopFolders, Workspace, content_type,
                        read_text)
from .chats import ChatStore, SharedSettings
from .chattools import ChatTools, ScriptPython
from .config import (config_path, default_data_dir, project_root,
                     load as load_config, save as save_config)
from .engine import make_engine
from .events import EventHub, Watcher
from .health import diagnose
from .jobs import JobManager
from .keepawake import KeepAwake
from .modelspeed import SpeedMonitor
from .pictures import put_in
from .netinfo import NetInfo
from .pin import PinManager
from .power import cancel_power, run_power, sleep_note, system_uptime_s
from .processes import ProcessMonitor
from .ntfy import NtfyClient
from .ratelimit import RateLimiter
from .scheduler import Scheduler
from .insights import Timeline, Usage, checkup
from .quick import clipboard_get, clipboard_set, has_desktop, run_quick
from .services import (ServiceConflict, ServiceManager,
                       load_definitions)
from .speedtest import SpeedTester, parse_hhmm
from .stack import Stack, StackBusy
from .store import Store
from .sysinfo import Sampler
from .termjobs import TerminalJobs
from .update import Updater
from .updates import Updates, UpdatesBusy
from .watchdog import Watchdog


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
                 cfg_dir: str, data_dir_arg: str | None = None):
        # The --data-dir the bridge was started with; None = repo layout.
        self.data_dir_arg = data_dir_arg
        self.cfg = cfg
        self.store = store
        self.fake = fake
        self.data_dir = data_dir
        self.cfg_dir = cfg_dir
        self.started_at = time.time()
        self.last_client_seen = 0.0
        self.engine = make_engine(cfg, fake=fake)
        self.timeline = Timeline(os.path.join(data_dir, "timeline.json"))
        self.chats = ChatStore(
            os.path.join(data_dir, "chats"),
            on_delete=lambda i: self.workspace(i).remove_all())
        self.chat_folder = os.path.join(data_dir, "chat-files")
        self.script_python = ScriptPython(
            os.path.join(data_dir, "chat-python"),
            sys.executable if fake else None)
        self.laptop_folders = LaptopFolders(
            cfg, self._save_cfg, [data_dir, os.path.join(
                project_root(), "bridge")])
        self.shared_settings = SharedSettings(
            os.path.join(data_dir, "app-settings.json"))
        self.usage = Usage(os.path.join(data_dir, "usage.json"))
        self.sampler = Sampler(on_sample=self.usage.add_sample,
                               path=os.path.join(data_dir, "graphs.json"))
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
        self.jobs.on_waiting = lambda: self.ntfy.send(
            "NexCore: a script is waiting",
            "Open the chat to allow or refuse it.")
        # M19: services, model speed from the Basalt log.
        self.services = ServiceManager(cfg_dir, printer=self._print)
        # M21 phase 2: streaming terminal jobs (the synchronous
        # /v1/terminal stays for one-shot callers).
        self.term_jobs = TerminalJobs()
        # M21 bug 8: Basalt's own /metrics JSON is the primary speed
        # source - it works whether the bridge or the owner's
        # "Start Basalt.bat" started Basalt. The log tail stays as the
        # fallback for servers without /metrics.
        self.speed = SpeedMonitor(self._speed_log_path,
                                  metrics_url_provider=self._speed_metrics_url,
                                  on_entries=self.usage.add_requests,
                                  path=os.path.join(data_dir, "speeds.json"))
        # M21 bug 3: whether the before-login scheduled task exists is
        # checked with schtasks and cached (it changes rarely).
        self._startup_task_cache: tuple[float, bool] | None = None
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
        # M21 phase 3: ntfy push alerts (off by default; the topic is
        # generated on first enable, config-only, never logged), the
        # watchdog (auto-restart + RAM alert), the speed test +
        # slowdown watch, and the process list.
        self.ntfy = NtfyClient(cfg, save_cfg=self._save_cfg,
                               printer=self._print)
        self.processes = ProcessMonitor(printer=self._print)
        self.speedtest = SpeedTester(
            self.engine, cfg,
            os.path.join(data_dir, "speedtests.json"),
            metrics_url_provider=self._speed_metrics_url,
            hub=self.events, ntfy=self.ntfy, printer=self._print)
        self.watchdog = Watchdog(
            cfg,
            services_provider=lambda: self.services_list()["services"],
            restart=self._watchdog_restart,
            ram_provider=self.sampler.latest,
            hub=self.events, ntfy=self.ntfy, printer=self._print,
            revive=lambda service_id: self._watchdog_restart(
                service_id, "restart"))
        self.watchdog._save = self._save_cfg
        # Every alert-worthy event goes through the hub; this observer
        # forwards them to ntfy when it is enabled (off by default).
        # On its own thread: ntfy.sh being slow must not hold up the
        # watcher or the live stream.
        self.events.add_observer(lambda event_type, payload: threading.Thread(
            target=self._ntfy_alert, args=(event_type, payload),
            daemon=True).start())
        self.events.add_observer(self.timeline.on_event)
        self.stack = Stack(cfg, self.services, self._stack_action,
                           save_cfg=self._save_cfg, note=self.timeline.add)
        self.updates = Updates(
            cfg, cfg_dir, os.path.join(data_dir, "updates.json"),
            self.services, self._stack_action, Updater(project_root()),
            VERSION, restart_bridge=lambda: self._bridge_self_action("restart"),
            note=self.timeline.add, printer=self._print,
            trial_path=guard.pending_path(data_dir),
            guarded=self.guarded())
        self._guard_note = guard.note()
        if self._guard_note.get("kind") == "rollback":
            self.updates.went_back(self._guard_note["text"],
                                   self._guard_note.get("commit"))
        self._command_history: deque = deque(maxlen=50)
        self._pin_timer = None
        self._exiting = False

    def guarded(self) -> bool:
        """Will somebody start this bridge again when it dies? (4.8)"""
        return guard.running(self.data_dir)

    def _save_cfg(self) -> None:
        """Persist config.json (ntfy topic, watchdog settings, ...)."""
        path = self.cfg.get("_path")
        if not path:
            return
        try:
            save_config(path, self.cfg)
        except OSError:
            pass

    def _watchdog_restart(self, service_id: str,
                          action: str = "start") -> bool:
        """The watchdog's restart callback: start the stopped service, or
        restart the one that hangs."""
        result = self.services.action(service_id, action)
        self._print("[watchdog] %s %s -> %s"
                    % (action, service_id,
                       "ok" if result.get("ok") else "failed"))
        return bool(result.get("ok"))

    def _stack_action(self, service_id: str, action: str) -> dict:
        """One service action the watchdog knows about."""
        self.watchdog.begin_action(service_id)
        try:
            return self.services.action(service_id, action)
        finally:
            self.watchdog.end_action(service_id, action)

    def _keepawake_enabled(self, value=None) -> bool:
        if value is not None:
            self.cfg["keep_awake_when_connected"] = bool(value)
            self._save_cfg()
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

    def _speed_metrics_url(self) -> str | None:
        """M21 bug 8: Basalt's JSON stats endpoint on the same port.

        Config key ``basalt_metrics_url`` first; otherwise derived from
        the engine URL (http://127.0.0.1:8080/v1 -> /metrics).
        """
        configured = str(self.cfg.get("basalt_metrics_url") or "").strip()
        if configured:
            return configured
        base = str(self.cfg.get("llamacpp_url") or "").strip()
        if not base:
            return None
        from urllib.parse import urlsplit
        try:
            parts = urlsplit(base)
            if not parts.netloc:
                return None
            return "%s://%s/metrics" % (parts.scheme or "http", parts.netloc)
        except ValueError:
            return None

    # ------------------------------------------------- M21: startup mode

    def _startup_task_installed(self) -> bool:
        """Does the before-login scheduled task exist? (M21 bug 3.)

        ``schtasks /Query`` answers 0 when the task is registered.
        Cached 5 minutes: the app polls /v1/status regularly and the
        task is installed/uninstalled by hand, rarely.
        """
        now = time.time()
        if (self._startup_task_cache is not None
                and now - self._startup_task_cache[0] < 300.0):
            return self._startup_task_cache[1]
        installed = False
        if os.name == "nt":
            try:
                kwargs: dict = {"capture_output": True, "text": True,
                                "timeout": 10,
                                "creationflags": 0x08000000}
                out = subprocess.run(["schtasks", "/Query", "/TN", "NexBridge",
                                      "/NH"], **kwargs)
                installed = out.returncode == 0
            except (OSError, subprocess.SubprocessError):
                installed = False
        self._startup_task_cache = (now, installed)
        return installed

    def startup_info(self) -> dict:
        """M21 bug 3: how THIS bridge copy was started, and whether the
        before-login task exists.

        ops/install-startup-task.ps1 sets NEX_BRIDGE_STARTUP=scheduled-task
        for the task's copy and rewrites the Startup-folder shortcut to
        set startup-folder; the bridge reports what it inherits.
        """
        mode = str(os.environ.get("NEX_BRIDGE_STARTUP") or "").strip()
        task_installed = self._startup_task_installed()
        if mode == "scheduled-task":
            description = ("starts before login (Windows scheduled task "
                           "\"NexBridge\")")
        elif mode == "startup-folder":
            description = ("starts after login from the Startup folder - "
                           "run ops\\install-startup-task.ps1 to start the "
                           "bridge before login")
        elif task_installed:
            description = ("this copy was started outside the scheduled "
                           "task; the task is installed and starts the "
                           "bridge before login")
        else:
            description = ("starts after login from the Startup folder - "
                           "run ops\\install-startup-task.ps1 to start the "
                           "bridge before login")
        return {"mode": mode or "unknown",
                "task_installed": task_installed,
                "description": description}

    # ------------------------------------------------ M21: command editing

    def commands_editable(self) -> bool:
        """M21 bug 1: creating/editing saved commands needs the terminal
        switch or the dedicated commands_editable switch (both off by
        default). Running EXISTING saved commands stays allowed either
        way - the owner's complaint was that the editor bypassed the
        terminal switch entirely."""
        return (bool(self.cfg.get("terminal_enabled"))
                or bool(self.cfg.get("commands_editable")))

    def _require_commands_editable(self) -> None:
        if not self.commands_editable():
            raise ApiError(
                403, "forbidden",
                "Command editing is off. Set \"terminal_enabled\" or "
                "\"commands_editable\" to true in bridge/config.json and "
                "restart the bridge. Running saved commands still works.")

    def start(self) -> None:
        self.sampler.start()
        self.netinfo.start()
        self.keepawake.start()
        self.speed.start()
        self.watcher.start()
        self.scheduler.start()
        # M21 phase 3: watchdog loop + the daily speed-test timer.
        self.watchdog.start()
        self.speedtest.start_timer()
        self.updates.start_timer()
        if self._guard_note:
            # Goes to the timeline and ntfy. The reason stays on the laptop
            # and in the app: it can hold file names.
            self.events.publish("alert", {
                "kind": "bridge", "message": self._guard_note["text"]})
            detail = str(self._guard_note.get("detail") or "")
            if detail:
                self.timeline.add("bridge", "The reason: %s" % detail, "bad")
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
            # M21 bug 1: command create/edit needs the terminal switch
            # or commands_editable; the app hides the editor otherwise.
            "commands_editable": self.commands_editable(),
            # M21 bug 3: whether this bridge copy starts before login.
            "startup": self.startup_info(),
            # 4.8: started again after a crash by nex_guard.py.
            "guarded": self.guarded(),
            # 4.0: lock/volume/clipboard need the signed-in desktop.
            "desktop": has_desktop(),
        }

    def system(self) -> dict:
        sample = self.sampler.latest() or {
            "t": time.time(), "gpu": None, "cpu_pct": None,
            "cpu_power_w": None, "ram_used_mb": None, "ram_total_mb": None,
            "ram_available_mb": None, "battery": None}
        return {**sample, "uptime_s": system_uptime_s()}

    def system_history(self, seconds: int) -> dict:
        return {"samples": self.sampler.history(seconds)}

    # ------------------------------------------------------------- services

    def services_list(self) -> dict:
        result = self.services.list_public()
        # The bridge itself is a service card (M19): always running.
        # M21 bug 7: the bridge card is restart-only — stopping the
        # bridge from the phone cuts the app off and nothing can turn
        # it back on, so the card offers "Restart bridge" instead: a
        # new hidden copy is spawned via ops/start-bridge.ps1 and the
        # app reconnects by itself.
        result["services"].insert(0, {
            "id": _BRIDGE_SERVICE_ID,
            "name": "Nex Bridge (this app)",
            "running": True,
            "state": "ready",
            "state_elapsed_s": None,
            "port": int(self.cfg.get("port", 8765)),
            "pid": os.getpid(),
            "uptime_s": round(time.time() - self.started_at, 1),
            "started_by": "bridge",
            "controllable": True,
            "status_only": False,
            "actions": ["restart"],
            "details": None,
            "restart_warning": "",
            "stop_warning": "Stopping the bridge drops the app connection "
                            "until it is started again.",
            "note": "Restarting the bridge drops the app connection for a "
                    "few seconds; the app reconnects by itself.",
            "has_log": True,
            "log_tail": self._bridge_log(40)["lines"],
        })
        return result

    def _bridge_log(self, lines: int) -> dict:
        """The bridge's own log, then what Python itself complained about.
        Without the pairing PINs: the app can share a log."""
        found: list[str] = []
        for name in ("bridge.log", "bridge.err.log"):
            tail = ServiceManager.log_tail(
                os.path.join(self.data_dir, name), 4 * 1024 * 1024, 5000)
            if tail and name.endswith("err.log"):
                found.append("--- errors ---")
            found += tail
        found = [re.sub(r"^(\|\s*)\d{6}(\s*\|)$", r"\1******\2", line)
                 for line in found]
        return {"id": _BRIDGE_SERVICE_ID, "name": "Nex Bridge",
                "log": os.path.join(self.data_dir, "bridge.log"),
                "lines": found[-lines:], "truncated": len(found) > lines}

    def service_action(self, service_id: str, action: str,
                       stop_conflicts: bool = False) -> dict:
        if service_id == _BRIDGE_SERVICE_ID:
            return self._bridge_self_action(action)
        self.watchdog.begin_action(service_id)
        try:
            if stop_conflicts:
                # The services that make room were stopped on purpose too.
                target = self.services._find(service_id)
                for other in self.services._conflicts_for(target):
                    self.watchdog.note_user_action(other.id)
            result = self.services.action(service_id, action,
                                          stop_conflicts=stop_conflicts)
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such service: %s" % service_id)
        finally:
            self.watchdog.end_action(service_id, action)
        name = (result.get("service") or {}).get("name") or service_id
        self.timeline.add("phone", "You asked to %s %s" % (action, name))
        return result

    def _bridge_self_action(self, action: str) -> dict:
        """Stop/restart the bridge itself: answer first, then exit."""
        if action == "start":
            return {"ok": True, "already": True, "service": None}
        argv = [sys.executable] + [
            arg for arg in sys.argv[1:] if arg != "--print-token"]
        log_path = os.path.join(self.data_dir, "bridge.log")
        if action == "stop":
            self._self_exit(delay=0.8, relaunch=False, argv=argv,
                            log_path=log_path)
            return {"ok": True, "was_running": True, "service": None,
                    "message": "the bridge is stopping"}
        if action == "restart" and guard.running(self.data_dir):
            self._self_exit(delay=0.8, relaunch=False, argv=argv,
                            log_path=log_path, code=guard.RESTART)
            return {"ok": True, "restarted": True, "service": None,
                    "message": "the bridge is restarting — the app "
                               "reconnects in a few seconds"}
        if action == "restart":
            # Nobody is watching (started by hand, or the guard was ended).
            # M21 bug 7: relaunch through ops/start-bridge.ps1 — the
            # same hidden, detached, log-redirected start the Startup
            # folder and the scheduled task use — instead of re-execing
            # sys.argv. The script pings the port first, so the new copy
            # waits 2 s for this one to exit before it checks. Port,
            # data dir and extra flags (tests run with --fake-llm on a
            # spare port) are passed through explicitly.
            ops_script = os.path.join(project_root(), "ops",
                                      "start-bridge.ps1")
            extra: list[str] = []
            skip_next = False
            for arg in sys.argv[1:]:
                if skip_next:
                    skip_next = False
                    continue
                if arg in ("--port", "--data-dir"):
                    skip_next = True
                    continue
                if arg == "--print-token":
                    continue
                extra.append(arg)
            ps_parts = ["-Port", str(int(self.cfg.get("port", 8765)))]
            # Only what was passed in: naming the default folder here made the
            # new copy read bridge/data/config.json, so services, commands and
            # the terminal switch were gone after a restart from the phone.
            if self.data_dir_arg:
                ps_parts += ["-DataDir",
                             "'%s'" % self.data_dir_arg.replace(
                                 "'", "''")]
            if extra:
                ps_parts += ["-ExtraArgs",
                             "'%s'" % " ".join(extra).replace("'", "''")]
            command = "Start-Sleep -Seconds 2; & '%s' %s" % (
                ops_script.replace("'", "''"), " ".join(ps_parts))
            if os.name == "nt" and os.path.isfile(ops_script):
                spawn_argv = ["powershell", "-NoProfile",
                              "-ExecutionPolicy", "Bypass", "-Command",
                              command]
            else:
                spawn_argv = [sys.executable, os.path.abspath(sys.argv[0])] + [
                    arg for arg in sys.argv[1:] if arg != "--print-token"]
            kwargs: dict = {"stdout": subprocess.DEVNULL,
                            "stderr": subprocess.STDOUT}
            try:
                if os.name == "nt":
                    kwargs["creationflags"] = 0x00000200
                else:
                    kwargs["start_new_session"] = True
                subprocess.Popen(spawn_argv, **kwargs)
            except OSError as exc:
                raise ApiError(502, "internal",
                               "could not relaunch the bridge: %s" % exc)
            self._self_exit(delay=0.8, relaunch=False, argv=spawn_argv,
                            log_path=log_path)
            return {"ok": True, "restarted": True, "service": None,
                    "message": "the bridge is restarting — the app "
                               "reconnects in a few seconds"}
        raise ApiError(400, "bad_request", "unknown action")

    def _self_exit(self, delay: float, relaunch: bool, argv: list,
                   log_path: str, code: int = 0) -> None:
        self._exiting = True
        def _exit() -> None:
            time.sleep(delay)
            self.store.flush_pairings()
            os._exit(code)
        threading.Thread(target=_exit, name="nex-exit", daemon=True).start()

    # ------------------------------------------------------- saved commands

    def commands_list(self) -> dict:
        commands, error = load_commands(self.cfg_dir)
        # M20: the public shape now carries command/cwd so the phone can
        # edit commands (BRIDGE_API.md section 7).
        # M21 bug 1: the app also learns whether editing is allowed at
        # all (terminal_enabled or commands_editable) and hides the
        # editor otherwise; the routes enforce it anyway.
        return {"commands": [_validated_entry(c) for c in commands],
                "config_error": error,
                "commands_editable": self.commands_editable()}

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
        self.timeline.add("command", "Ran %s%s" % (
            defn["name"], "" if result["ok"] else " - it failed"),
            "good" if result["ok"] else "bad")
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
                "actions": ["sleep", "restart", "shutdown"],
                # M21 bug 4: honest words about what "sleep" does here —
                # the phone cannot wake it, and whether Windows might
                # hibernate instead.
                "sleep_note": sleep_note()}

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
        dry_run = bool(body.get("dry_run"))
        result = run_power(action, delay_s, dry_run=dry_run)
        if result.get("ok") and not dry_run:
            self.timeline.add("power", {"sleep": "Sleep",
                                        "restart": "Restart",
                                        "shutdown": "Shutdown"}[action]
                              + " from your phone", "warn")
        return result

    def power_cancel(self, body: dict) -> dict:
        if not isinstance(body, dict):
            body = {}
        return cancel_power(dry_run=bool(body.get("dry_run")))

    # ------------------------------------------------- M20: command management

    def commands_history(self) -> dict:
        return {"history": list(self._command_history)}

    def command_create(self, body: dict) -> dict:
        self._require_commands_editable()   # M21 bug 1
        try:
            return create_command(self.cfg_dir, body)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    def command_update(self, command_id: str, body: dict) -> dict:
        self._require_commands_editable()   # M21 bug 1
        try:
            return update_command(self.cfg_dir, command_id, body)
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such command: %s" % command_id)

    def command_delete(self, command_id: str) -> dict:
        self._require_commands_editable()   # M21 bug 1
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

    # ------------------------------------- streaming terminal (M21 p2)

    def terminal_run(self, body: dict) -> dict:
        """POST /v1/terminal/run: start a command, return its job id.
        Same terminal_enabled gate as the synchronous route; the app
        then polls /v1/terminal/run/<id> for growing output (M21
        phase 2: streaming output + a Stop button)."""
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
                timeout = max(1, min(3600, int(body["timeout_s"])))
            except (TypeError, ValueError):
                pass
        shown = command if len(command) <= 200 else command[:200] + "..."
        self._print("[terminal-run] %s" % shown)
        job = self.term_jobs.submit(command, timeout)
        return {"job_id": job.id, "state": "running"}

    def terminal_output(self, job_id: str, after: int) -> dict:
        job = self.term_jobs.get(job_id)
        if job is None:
            raise ApiError(404, "not_found", "no such terminal job")
        return job.output(after)

    def terminal_cancel(self, job_id: str) -> dict:
        job = self.term_jobs.get(job_id)
        if job is None:
            raise ApiError(404, "not_found", "no such terminal job")
        cancelled = job.cancel()
        self._print("[terminal-run] %s cancel -> %s"
                    % (job.command[:120], "ok" if cancelled else "already done"))
        return {"ok": True, "cancelled": cancelled,
                "state": job.output(0)["state"]}

    # ------------------------------------------------ M21 phase 2: logs

    def services_log(self, service_id: str, lines: int) -> dict:
        """GET /v1/services/<id>/log: the log viewer's tail source."""
        if service_id == _BRIDGE_SERVICE_ID:
            return self._bridge_log(lines)
        try:
            return self.services.log_lines(service_id, lines)
        except KeyError:
            raise ApiError(404, "not_found",
                           "no such service: %s" % service_id)

    # -------------------------------------------- M21 phase 2: backup

    def backup_export(self) -> dict:
        """GET /v1/backup/export: services + commands + schedules as
        one JSON backup. Raw file contents, so an import round-trips
        exactly; the app shares the whole file."""
        services, _services_error = load_definitions(self.cfg_dir,
                                                     "services")
        commands, _commands_error = load_definitions(self.cfg_dir,
                                                     "commands")
        schedules: list = []
        sched_path = os.path.join(self.cfg_dir, "schedules.json")
        try:
            with open(sched_path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
            items = data.get("schedules") if isinstance(data, dict) else data
            if isinstance(items, list):
                schedules = items
        except (OSError, ValueError):
            schedules = []
        return {"kind": "nexai-backup", "version": 1,
                "exported": time.strftime("%Y-%m-%dT%H:%M:%S"),
                "services": services,
                "commands": commands,
                "schedules": schedules}

    def backup_import(self, body: dict) -> dict:
        """POST /v1/backup/import: replace services/commands/schedules
        from a backup file. A missing key is left alone; a key that is
        present must be a list. services.json and commands.json are
        re-read per request; the scheduler reloads without a restart.
        """
        if isinstance(body.get("services"), list) \
                or isinstance(body.get("commands"), list):
            # Both carry command lines, so a backup is a command editor.
            self._require_commands_editable()
        for key in ("services", "commands", "schedules"):
            items = body.get(key)
            if items is not None and (
                    not isinstance(items, list)
                    or not all(isinstance(i, dict) and i.get("id")
                               for i in items)):
                raise ApiError(400, "bad_request",
                               "%s in this file is damaged" % key)
        written: dict[str, int] = {}
        for key in ("services", "commands"):
            items = body.get(key)
            if not isinstance(items, list):
                continue
            path = os.path.join(self.cfg_dir, "%s.json" % key)
            if os.path.isfile(path):
                shutil.copyfile(path, path + ".bak")   # one step back
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as handle:
                json.dump({key: items}, handle, indent=2,
                          ensure_ascii=False)
            os.replace(tmp, path)
            written[key] = len(items)
        schedules = body.get("schedules")
        if isinstance(schedules, list):
            path = os.path.join(self.cfg_dir, "schedules.json")
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as handle:
                json.dump({"schedules": schedules}, handle, indent=2,
                          ensure_ascii=False)
            os.replace(tmp, path)
            written["schedules"] = len(schedules)
            self.scheduler.reload()
        self._print("[backup] imported %s" % (written or "nothing"))
        return {"ok": True, "written": written,
                "message": ("backup imported (%s)"
                            % ", ".join("%d %s" % (n, k)
                                        for k, n in written.items())
                            if written else
                            "nothing in the file matched services, "
                            "commands or schedules")}

    # ------------------------------------- M21 phase 3: speed test

    def speedtest_state(self) -> dict:
        return self.speedtest.state()

    def speedtest_run(self, body: dict) -> dict:
        """POST /v1/speedtest/run: one standard prompt in the
        background; the app polls GET /v1/speedtest while it runs."""
        body = body if isinstance(body, dict) else {}
        prompt = str(body.get("prompt") or "").strip() or None
        max_tokens = 96
        if body.get("max_tokens") is not None:
            try:
                max_tokens = max(16, min(2048, int(body["max_tokens"])))
            except (TypeError, ValueError):
                pass
        if not self.speedtest.start(prompt=prompt, max_tokens=max_tokens):
            return {"ok": False, "running": True,
                    "message": "a speed test is already running"}
        return {"ok": True, "running": True,
                "message": "speed test started — poll /v1/speedtest"}

    def speedtest_daily(self, body: dict) -> dict:
        """POST /v1/speedtest/daily: the optional daily run."""
        body = body if isinstance(body, dict) else {}
        enabled = bool(body.get("enabled"))
        at = str(body.get("at") or "").strip()
        if at:
            if parse_hhmm(at) is None:
                raise ApiError(400, "bad_request",
                               "at must be HH:MM (24 h)")
            self.cfg["speedtest_daily_at"] = at
        self.cfg["speedtest_daily"] = enabled
        self._save_cfg()
        return {"ok": True,
                "daily": {"enabled": enabled,
                          "at": str(self.cfg.get("speedtest_daily_at")
                                    or "")}}

    # -------------------------------------- M21 phase 3: watchdog

    def watchdog_settings(self) -> dict:
        return self.watchdog.settings()

    def watchdog_update(self, body: dict) -> dict:
        if not isinstance(body, dict):
            raise ApiError(400, "bad_request", "body must be an object")
        return self.watchdog.update(body)

    # ------------------------------------------ M21 phase 3: ntfy

    def _ntfy_alert(self, event_type: str, payload: dict) -> None:
        """Event-hub observer: forward alert-worthy events to ntfy
        (off by default — send() is a no-op while disabled). ntfy.sh
        is an outside server that sees the text: keep it short and
        free of secrets."""
        if not isinstance(payload, dict):
            return
        if event_type == "service_state":
            name = payload.get("name") or payload.get("id") or "service"
            self.ntfy.send(
                "NexCore: service",
                "%s %s." % (name,
                            "started" if payload.get("running")
                            else "stopped"))
        elif event_type == "battery":
            percent = payload.get("percent")
            if payload.get("why") == "low_battery":
                self.ntfy.send("NexCore: battery low",
                               "Battery is at %s%%." % percent,
                               priority="high", tags="battery")
            elif payload.get("why") in ("plugged_in", "on_battery"):
                self.ntfy.send(
                    "NexCore: power",
                    "Laptop %s." % ("plugged in" if payload.get("on_ac")
                                    else "on battery"))
        elif event_type == "schedule_run":
            name = (payload.get("command_name")
                    or payload.get("command_id") or "scheduled command")
            self.ntfy.send(
                "NexCore: schedule",
                "%s finished (%s)." % (
                    name,
                    "ok" if payload.get("ok")
                    else "exit %s" % payload.get("exit_code")),
                priority="default" if payload.get("ok") else "high")
        elif event_type == "watchdog":
            self.ntfy.send("NexCore watchdog",
                           str(payload.get("message") or "")[:300],
                           priority="high", tags="dog,warning")
        elif event_type == "alert":
            self.ntfy.send("NexCore alert",
                           str(payload.get("message") or "")[:300],
                           priority="high", tags="warning")
        elif event_type == "ram_low":
            available = payload.get("ram_available_mb")
            if isinstance(available, (int, float)):
                self.ntfy.send(
                    "NexCore: RAM is low",
                    "Available RAM is %.1f GB, under the %s MB limit."
                    % (available / 1024.0, payload.get("threshold_mb")),
                    priority="high", tags="hourglass")

    def ntfy_state(self) -> dict:
        return self.ntfy.state()

    def ntfy_set_enabled(self, body: dict) -> dict:
        return self.ntfy.set_enabled(
            bool((body if isinstance(body, dict) else {}).get("enabled")))

    def ntfy_test(self) -> dict:
        return self.ntfy.test()

    # --------------------------------------- M21 phase 3: processes

    def processes_top(self, limit: int) -> dict:
        return self.processes.top(limit)

    def process_end(self, body: dict) -> dict:
        if not isinstance(body, dict):
            raise ApiError(400, "bad_request", "body must be an object")
        # Ending a watched service from the list is the owner's doing.
        for card in self.services.list_public().get("services", []):
            if card.get("pid") and card["pid"] == body.get("pid"):
                self.watchdog.note_user_action(str(card.get("id")))
        result = self.processes.end(body.get("pid"))
        if result.get("ok"):
            self.timeline.add("phone", "You ended process %s"
                              % body.get("pid"), "warn")
        return result

    # ------------------------------------------------------- 4.0: stack

    def stack_run(self, action: str) -> dict:
        try:
            return self.stack.run(action)
        except StackBusy as exc:
            raise ApiError(409, "busy", str(exc))
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    def stack_select(self, body: dict) -> dict:
        try:
            return self.stack.select(body.get("services"))
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    # ---------------------------------------------- 4.0: checkup, usage

    def checkup(self) -> dict:
        speed = self.speedtest.state()
        sample = self.sampler.latest() or {}
        return {"t": time.time(), "checks": checkup(
            cards=self.services_list()["services"], sample=sample,
            stack_ids=self.stack.selected(), slowdown=speed.get("slowdown"),
            issues=self.issues(), uptime_s=system_uptime_s(),
            startup=self.startup_info(), disk=sample.get("disk"),
            watching=bool(self.cfg.get("watchdog_enabled")),
            guarded=self.guarded())}

    # -------------------------------------------------- 4.0: updates

    def updates_run(self, body: dict) -> dict:
        try:
            return self.updates.run(body.get("ids"))
        except UpdatesBusy as exc:
            raise ApiError(409, "busy", str(exc))
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    # ----------------------------------------- 4.0: laptop quick actions

    def quick(self, body: dict) -> dict:
        try:
            return run_quick(str(body.get("action") or ""),
                             dry_run=bool(body.get("dry_run")))
        except ValueError as exc:
            raise ApiError(400, "bad_request", str(exc))

    def clipboard_write(self, body: dict) -> dict:
        text = body.get("text")
        if not isinstance(text, str) or not text:
            raise ApiError(400, "bad_request", "text is required")
        return clipboard_set(text)

    # ---------------------------------------- M21 phase 3: security

    def security_devices(self, current_token: str) -> dict:
        """GET /v1/security/devices: paired devices with last-seen
        time. Only hash prefixes leave the laptop — never a token."""
        from .store import _token_hash
        current_hash = _token_hash(str(current_token or ""))
        devices = []
        for entry in self.store.list_devices():
            digest = str(entry.get("token") or "")
            devices.append({
                "id": digest[:12],
                "name": entry.get("name") or "iPhone",
                "ip": entry.get("ip") or "",
                "created": entry.get("created"),
                "last_used": entry.get("last_used"),
                "expires": entry.get("expires"),
                "current": hmac.compare_digest(digest, current_hash),
            })
        devices.sort(key=lambda d: d.get("last_used") or 0, reverse=True)
        return {"devices": devices}

    def security_remove(self, device_id: str) -> dict:
        name = self.store.delete_by_hash_prefix(str(device_id or ""))
        if name is None:
            raise ApiError(404, "not_found", "no such paired device")
        self.store.flush_pairings()
        return {"ok": True, "removed": str(device_id),
                "message": "removed %s" % (name or "the device")}

    def security_rotate(self, current_token: str) -> dict:
        """POST /v1/security/rotate: every other device is signed
        out; this phone gets a fresh token and keeps working."""
        new_token, removed = self.store.rotate_tokens(
            str(current_token or ""))
        self.store.flush_pairings()
        # The laptop's own token opens the same doors, so it goes too. The
        # scripts read it from config.json each time.
        self.cfg["token"] = secrets.token_urlsafe(32)
        self._save_cfg()
        return {"ok": True, "token": new_token, "removed": removed,
                "message": ("token rotated — %d other device(s) were "
                            "signed out; they pair again with a new "
                            "PIN, this phone keeps working" % removed)}

    def security_invite(self, body: dict) -> dict:
        """POST /v1/security/invite: a separate token for another device,
        shown as a QR code. It appears in the device list, so it can be
        removed on its own."""
        name = str(body.get("name") or "").strip()[:80] or "New device"
        token = self.store.issue_token(name, "", 365)
        self.timeline.add("security", "Added a device: %s" % name, "warn")
        return {"token": token, "name": self.cfg.get("device_name", "")}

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
        messages, pictures = put_in(
            messages, lambda: self.workspace(body.get("chat_id")))
        job = self.jobs.submit(model, messages, params, pictures=pictures,
                               tools=self._chat_tools(body),
                               conversation_id=body.get("conversation_id"),
                               message_id=body.get("message_id"))
        return {"job_id": job.id}

    def _chat_tools(self, body: dict) -> ChatTools | None:
        wanted = body.get("tools")
        if not isinstance(wanted, dict) or not wanted.get("files"):
            return None
        return ChatTools(
            self.workspace(body.get("chat_id")), self.script_python,
            scripts=bool(self.cfg.get("terminal_enabled")),
            always=bool(wanted.get("always_run")),
            log=lambda text: self.timeline.add("command", text))

    def chat_count(self, body: dict) -> dict:
        """How many tokens each text has, for the context view."""
        texts = body.get("texts")
        if not isinstance(texts, list) or len(texts) > 2000 \
                or not all(isinstance(t, str) for t in texts):
            raise ApiError(400, "bad_request", "texts must be a list")
        tools = self._chat_tools(body)
        hidden = ""
        if tools is not None:
            hidden = tools.messages([])[0]["content"] \
                + json.dumps(tools.specs, ensure_ascii=False)
        exact = True
        counts = []
        for text in [hidden] + texts:
            # After one failure the rest is estimated too: a closed port
            # would otherwise cost time for every single text.
            count = self.engine.count_tokens(text) if exact else None
            if count is None:
                exact = False
                count = (len(text.encode("utf-8")) * 2 + 6) // 7
            counts.append(count)
        return {"tools": counts[0], "counts": counts[1:], "exact": exact,
                "limit": self.engine.context_limit()}

    def workspace(self, chat_id) -> Workspace:
        return Workspace(self.chat_folder, str(chat_id or ""))

    def answer_script(self, job_id: str, body: dict) -> dict:
        if not self.jobs.answer(job_id, str(body.get("step") or ""),
                                str(body.get("answer") or "")):
            raise ApiError(409, "not_waiting",
                           "This script is no longer waiting for an answer.")
        return {"ok": True}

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
    # The token the current request presented (set by authorized()).
    _presented_token: str = ""
    _body_read: bool = False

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
        # Remember which token the caller used: the security routes
        # need it to mark "this device" and to rotate around it.
        self._presented_token = token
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
        self._body_read = True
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
        if self._body_pending():
            # Refused before the body was read. Its bytes would be taken for
            # the next request on this connection, so close it.
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(data)

    def _body_pending(self) -> bool:
        return (not self._body_read
                and str(self.headers.get("Content-Length") or "0") != "0")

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
        self._body_read = False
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
                # M21 phase 2: the app zooms 30 min / 6 h / 24 h; the
                # bridge keeps 24 h (fine samples for 30 min, coarse
                # beyond) and clamps anything else.
                seconds = max(1, min(int(query.get("seconds", "600")),
                                     86400))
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
                 and path.endswith(("/cancel", "/answer"))):
            self._route_job(bridge, query, path[len("/v1/chat/jobs/"):])
        elif method == "POST" and path == "/v1/chat/count":
            try:
                self.send_json(200, bridge.chat_count(self.read_body()))
            except FileProblem as exc:
                raise ApiError(400, "file", str(exc))
        # ------------------------------------------------ files (4.3)
        elif path.startswith(("/v1/chat/files/", "/v1/laptop-files")):
            try:
                self._route_files(bridge, method, path, query)
            except FileProblem as exc:
                raise ApiError(400, "file", str(exc))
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
        elif method == "POST" and path == "/v1/model/page":
            try:
                self.send_json(200, {"url": page_url()})
            except PageError as exc:
                self.reply_error(502, "model_page", str(exc))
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
        # --------------------------- streaming terminal (M21 phase 2)
        elif method == "POST" and path == "/v1/terminal/run":
            self.send_json(201, bridge.terminal_run(self.read_body()))
        elif (method == "GET" and path.startswith("/v1/terminal/run/")
              and _JOB_ID_RE.match(path[len("/v1/terminal/run/"):])):
            try:
                after = max(0, int(query.get("after", "0")))
            except ValueError:
                after = 0
            self.send_json(200, bridge.terminal_output(
                path[len("/v1/terminal/run/"):], after))
        elif method == "POST" and path.startswith("/v1/terminal/run/") \
                and path.endswith("/cancel"):
            job_id = path[len("/v1/terminal/run/"):-len("/cancel")]
            if not _JOB_ID_RE.match(job_id):
                self.reply_error(404, "not_found", "no such terminal job")
            else:
                self.send_json(200, bridge.terminal_cancel(job_id))
        # -------------------------------------- service log viewer (M21)
        elif method == "GET" and path.startswith("/v1/services/") \
                and path.endswith("/log") \
                and len(path) > len("/v1/services//log"):
            service_id = path[len("/v1/services/"):-len("/log")]
            try:
                lines = max(1, min(5000, int(query.get("lines", "200"))))
            except ValueError:
                lines = 200
            self.send_json(200, bridge.services_log(service_id, lines))
        # ------------------------------------- backup (M21 phase 2)
        elif method == "GET" and path == "/v1/backup/export":
            self.send_json(200, bridge.backup_export())
        elif method == "POST" and path == "/v1/backup/import":
            body = self.read_body()
            if not isinstance(body, dict):
                raise ApiError(400, "bad_request", "body must be an object")
            self.send_json(200, bridge.backup_import(body))
        # --------------------------------- speed test (M21 phase 3)
        elif method == "GET" and path == "/v1/speedtest":
            self.send_json(200, bridge.speedtest_state())
        elif method == "POST" and path == "/v1/speedtest/run":
            self.send_json(200, bridge.speedtest_run(self.read_body()))
        elif method == "POST" and path == "/v1/speedtest/daily":
            self.send_json(200, bridge.speedtest_daily(self.read_body()))
        # ------------------------------------ watchdog (M21 phase 3)
        elif method == "GET" and path == "/v1/watchdog":
            self.send_json(200, bridge.watchdog_settings())
        elif method == "POST" and path == "/v1/watchdog":
            self.send_json(200, bridge.watchdog_update(self.read_body()))
        # --------------------------------------- ntfy (M21 phase 3)
        elif method == "GET" and path == "/v1/ntfy":
            self.send_json(200, bridge.ntfy_state())
        elif method == "POST" and path == "/v1/ntfy":
            self.send_json(200, bridge.ntfy_set_enabled(self.read_body()))
        elif method == "POST" and path == "/v1/ntfy/test":
            self.send_json(200, bridge.ntfy_test())
        # ------------------------------------ processes (M21 phase 3)
        elif method == "GET" and path == "/v1/processes":
            try:
                limit = max(1, min(50, int(query.get("limit", "15"))))
            except ValueError:
                limit = 15
            self.send_json(200, bridge.processes_top(limit))
        elif method == "POST" and path == "/v1/processes/end":
            self.send_json(200, bridge.process_end(self.read_body()))
        # ------------------------------------- security (M21 phase 3)
        elif method == "GET" and path == "/v1/security/devices":
            self.send_json(200, bridge.security_devices(
                self._presented_token or ""))
        elif method == "DELETE" and path.startswith("/v1/security/devices/"):
            self.send_json(200, bridge.security_remove(
                path[len("/v1/security/devices/"):]))
        elif method == "POST" and path == "/v1/security/rotate":
            self.send_json(200, bridge.security_rotate(
                self._presented_token or ""))
        elif method == "POST" and path == "/v1/security/invite":
            self.send_json(201, bridge.security_invite(self.read_body()))
        # ------------------------------------------------- 4.0
        elif method == "GET" and path == "/v1/stack":
            self.send_json(200, bridge.stack.state())
        elif method == "POST" and path in ("/v1/stack/start",
                                           "/v1/stack/stop"):
            self.read_body()
            self.send_json(202, bridge.stack_run(path.rsplit("/", 1)[-1]))
        elif method == "POST" and path == "/v1/stack/cancel":
            self.read_body()
            self.send_json(200, bridge.stack.cancel())
        elif method == "POST" and path == "/v1/stack/services":
            self.send_json(200, bridge.stack_select(self.read_body()))
        elif method == "GET" and path == "/v1/timeline":
            try:
                limit = max(1, min(500, int(query.get("limit", "100"))))
            except ValueError:
                limit = 100
            self.send_json(200, {"events": bridge.timeline.recent(limit)})
        elif method == "DELETE" and path == "/v1/timeline":
            bridge.timeline.clear()
            self.send_json(200, {"ok": True})
        elif method == "POST" and path == "/v1/app-settings/sync":
            self.send_json(200, bridge.shared_settings.sync(self.read_body()))
        elif method == "POST" and path == "/v1/chats/sync":
            try:
                self.send_json(200, bridge.chats.sync(self.read_body()))
            except ValueError as exc:
                raise ApiError(400, "bad_request", str(exc))
        elif method == "GET" and path == "/v1/usage":
            self.send_json(200, bridge.usage.public())
        elif method == "GET" and path == "/v1/checkup":
            self.send_json(200, bridge.checkup())
        elif method == "GET" and path == "/v1/updates":
            self.send_json(200, bridge.updates.state())
        elif method == "POST" and path == "/v1/updates/check":
            self.read_body()
            self.send_json(202, bridge.updates.check())
        elif method == "POST" and path == "/v1/updates/run":
            self.send_json(202, bridge.updates_run(self.read_body()))
        elif method == "POST" and path == "/v1/updates/cancel":
            self.read_body()
            self.send_json(200, bridge.updates.cancel())
        elif method == "POST" and path == "/v1/quick":
            self.send_json(200, bridge.quick(self.read_body()))
        elif method == "GET" and path == "/v1/clipboard":
            self.send_json(200, clipboard_get())
        elif method == "POST" and path == "/v1/clipboard":
            self.send_json(200, bridge.clipboard_write(self.read_body()))
        # --------------------------------------- model speed (M19)
        elif method == "GET" and path == "/v1/model/speed":
            try:
                limit = max(1, min(500, int(query.get("limit", "30"))))
            except ValueError:
                limit = 30
            self.send_json(200, {
                "latest": bridge.speed.latest(),
                "history": bridge.speed.history(limit),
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
        # Never the token: this goes to bridge.log, and the app shows that
        # log to every paired device.
        print("[pair] a new device was paired: %s"
              % (str(body.get("device") or "unnamed")[:80]), flush=True)
        bridge.timeline.add("security", "Paired a new device: %s"
                            % (str(body.get("device") or "unnamed")[:80]),
                            "warn")
        self.send_json(200, result)

    def _route_files(self, bridge: Bridge, method: str, path: str,
                     query: dict) -> None:
        if path.startswith("/v1/laptop-files"):
            folders = bridge.laptop_folders
            what = path[len("/v1/laptop-files"):]
            if method == "GET" and what == "":
                self.send_json(200, folders.public())
            elif method in ("POST", "DELETE") and what == "":
                body = self.read_body()
                if not bridge.cfg.get("terminal_enabled"):
                    raise ApiError(403, "forbidden", "Set \"terminal_enabled\""
                                   " to true in bridge/config.json to choose "
                                   "folders from the phone.")
                change = folders.add if method == "POST" else folders.remove
                self.send_json(200, change(body.get("path")))
            elif method == "GET" and what == "/list":
                self.send_json(200, folders.list(query.get("folder"),
                                                 query.get("path")))
            elif method == "GET" and what == "/content":
                self.send_file(folders.locate(query.get("folder"),
                                              query.get("path")))
            else:
                self.reply_error(404, "not_found", "no such endpoint")
            return
        chat_id, _, what = path[len("/v1/chat/files/"):].partition("/")
        space = bridge.workspace(chat_id)
        name = query.get("path")
        if method == "GET" and what == "":
            self.send_json(200, {"files": space.public()})
        elif method == "GET" and what == "content":
            self.send_file(space.locate(name))
        elif method == "GET" and what == "zip":
            self.send_file(space.zip_all())
        elif method == "POST" and what == "":
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            saved = space.receive(name, self.rfile, length)
            self._body_read = True
            full = space.locate(saved)
            self.send_json(201, {"path": saved,
                                 "size": os.path.getsize(full),
                                 "text": read_text(full)})
        elif method == "POST" and what == "copy":
            space.copy_from(bridge.workspace(self.read_body().get("from")))
            self.send_json(200, {"files": space.public()})
        elif method == "DELETE" and what == "":
            if name:
                space.remove(name)
            else:
                space.remove_all()
            self.send_json(200, {"ok": True})
        else:
            self.reply_error(404, "not_found", "no such endpoint")

    def send_file(self, path: str) -> None:
        try:
            handle = open(path, "rb")
        except FileNotFoundError:
            raise ApiError(404, "gone", "This file is no longer on the "
                                        "laptop.")
        except OSError as exc:
            raise ApiError(400, "file", "Could not open it: %s" % exc)
        with handle:
            size = os.fstat(handle.fileno()).st_size
            self.send_response(200)
            self.send_header("Content-Type", content_type(path))
            self.send_header("Content-Length", str(size))
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            if self.command == "HEAD":
                return
            left = size
            try:
                while left > 0:
                    block = handle.read(min(left, 256 * 1024))
                    if not block:
                        self.close_connection = True   # it shrank meanwhile
                        return
                    self.wfile.write(block)
                    left -= len(block)
            except OSError:
                self.close_connection = True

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
        elif rest.endswith("/answer") and self.command == "POST":
            self.send_json(200, bridge.answer_script(
                rest[: -len("/answer")], self.read_body()))
        elif rest.endswith("/cancel"):
            job_id = rest[: -len("/cancel")]
            self.send_json(200, bridge.cancel_job(job_id))
        elif _JOB_ID_RE.match(rest):
            self.send_json(200, bridge.job(rest))
        else:
            self.reply_error(404, "not_found", "no such endpoint")


class _Server(ThreadingHTTPServer):
    daemon_threads = True
    # On Windows this option lets two programs listen on one port at once, and
    # then the phone talks to either of them.
    allow_reuse_address = os.name != "nt"

    def server_bind(self) -> None:
        # The standard version also looks up this computer's full name, which
        # nobody needs and which takes half a minute when DNS is slow.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def _make_server(bind_host: str, port: int) -> ThreadingHTTPServer:
    """Bind with retries: a bridge restart spawns its replacement before
    the old process has fully exited, so the port may be busy for a moment."""
    last: OSError | None = None
    deadline = time.time() + 10.0
    while True:
        try:
            return _Server((bind_host, port), Handler)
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
                    cfg_dir=cfg_dir, data_dir_arg=data_dir)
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
        # Nobody asked for this: the guard has to see a crash.
        print("the web server ended by itself", file=sys.stderr, flush=True)
        os._exit(1)
    except KeyboardInterrupt:
        print("\nshutting down...", flush=True)
    finally:
        httpd.shutdown()
        bridge.stop()
        store.flush_pairings()  # persist last_used on shutdown (M11)
    return 0