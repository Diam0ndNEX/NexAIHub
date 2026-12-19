"""Services screen backend (M19): start/stop/restart the laptop's services.

The service list lives in a config file on the laptop
(``services.json`` next to the bridge config, ``services.example.json``
committed as the template), so paths and commands can change without a
new app build. Each entry may define:

    id, name, port, process, log, health_url,
    start: {command, cwd}, stop: {command},
    restart_warning, stop_warning

Running/stopped detection: port services are probed with a TCP connect,
process services with tasklist/pgrep. PIDs of services the bridge
started itself are tracked; others are found via netstat (Windows) or
lsof. Services the bridge starts run hidden and detached with stdout
appended to the log file, so they survive a bridge restart.

Two services sharing a port conflict (Basalt vs llama-server on 8080):
starting one while the other runs answers 409 with the conflict, unless
the caller asks to stop the other first (``stop_conflicts``).
"""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import threading
import time

_CREATE_NO_WINDOW = 0x08000000
_NEW_GROUP = 0x00000200         # NOT DETACHED_PROCESS: it breaks stdout
                                # redirection to the log file (verified)
_LOG_TAIL_BYTES = 65536
_LOG_TAIL_LINES = 40
_PORT_PROBE_TIMEOUT = 0.4
_PROC_TABLE_TTL = 2.0           # seconds the full-tasklist cache lives


def _read_json_list(path: str) -> tuple[list | None, str | None]:
    """Load a {"services": [...]} / {"commands": [...]} file.

    Returns (list, error); (None, error) when the file is missing,
    ([], error) when it exists but is broken.
    """
    if not os.path.isfile(path):
        return None, None
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        return [], "%s could not be read: %s" % (os.path.basename(path), exc)
    if not isinstance(data, dict):
        return [], "%s is not a JSON object" % os.path.basename(path)
    items = data.get("services", data.get("commands"))
    if not isinstance(items, list):
        return [], "%s has no list under %r" % (
            os.path.basename(path),
            "services" if "services" in data else "commands")
    return items, None


def load_definitions(cfg_dir: str, key: str) -> tuple[list[dict], str | None]:
    """services.json -> services.example.json -> [] (with a note)."""
    real = os.path.join(cfg_dir, "%s.json" % key)
    example = os.path.join(cfg_dir, "%s.example.json" % key)
    items, error = _read_json_list(real)
    if items is None:
        items, error = _read_json_list(example)
        if items is None:
            return [], None
        if error is None:
            error = ("%s.json is missing; using %s.example.json"
                     % (key, key))
    return items, error


class ServiceDef:
    """One validated service definition."""

    def __init__(self, raw: dict) -> None:
        self.id = str(raw.get("id") or "").strip()
        self.name = str(raw.get("name") or self.id).strip()
        port = raw.get("port")
        if isinstance(port, str) and port.strip().isdigit():
            port = int(port.strip())  # hand-edited configs: "8080"
        self.port = int(port) if isinstance(port, (int, float)) and port else None
        process = raw.get("process")
        self.process = str(process).strip() if process else None
        log = raw.get("log")
        self.log = str(log).strip() if log else None
        self.health_url = str(raw.get("health_url") or "").strip()
        start = raw.get("start") or {}
        self.start_command = str(start.get("command") or "").strip() or None
        self.start_cwd = str(start.get("cwd") or "").strip() or None
        stop = raw.get("stop") or {}
        self.stop_command = str(stop.get("command") or "").strip() or None
        self.restart_warning = str(raw.get("restart_warning") or "").strip()
        self.stop_warning = str(raw.get("stop_warning") or "").strip()

    @property
    def controllable(self) -> bool:
        """Can the bridge start/stop it at all?"""
        return bool(self.start_command)


def parse_definitions(items: list) -> tuple[list[ServiceDef], list[str]]:
    defs: list[ServiceDef] = []
    errors: list[str] = []
    seen: set[str] = set()
    for raw in items:
        if not isinstance(raw, dict) or not str(raw.get("id") or "").strip():
            errors.append("service entry without an id was skipped")
            continue
        defn = ServiceDef(raw)
        if defn.id in seen:
            errors.append("duplicate service id %r was skipped" % defn.id)
            continue
        seen.add(defn.id)
        defs.append(defn)
    return defs, errors


class ServiceConflict(Exception):
    """Another service owns the port; the caller may stop it first."""

    def __init__(self, target: ServiceDef, conflicts: list[ServiceDef]) -> None:
        self.target = target
        self.conflicts = conflicts
        names = ", ".join(c.name for c in conflicts)
        super().__init__("%s is already using port %s (%s). "
                         "Stop %s first, or start %s with stop_conflicts."
                         % (names, target.port, target.id,
                            "it" if len(conflicts) == 1 else "them",
                            target.name))


def _make_port_gone(manager: "ServiceManager", defn: ServiceDef):
    """Predicate: the service's port is closed (or it has none)."""
    def check() -> bool:
        port = defn.port
        if port is None:
            return True
        return not manager.port_open(port)
    return check


class ServiceManager:
    """Owns the service list, detection and the start/stop/restart actions."""

    def __init__(self, cfg_dir: str,
                 printer=lambda line: print(line, flush=True)) -> None:
        self.cfg_dir = cfg_dir
        self._printer = printer
        self._lock = threading.Lock()
        # id -> (pid, started_at) for services this bridge started.
        self._spawned: dict[str, tuple[int, float]] = {}
        # id -> first time it was seen running (uptime estimate for
        # services started outside the bridge).
        self._first_seen: dict[str, float] = {}
        self._action_lock = threading.Lock()  # one action at a time
        # Brief cache of the full tasklist table (see _process_table):
        # one tasklist call per detection cycle instead of one per
        # service — /v1/services went from seconds to ~1 s.
        self._proc_table: tuple[float, dict, set] | None = None
        # Same idea for "netstat -ano": one call per cycle instead of
        # one per service that needs a port's pid.
        self._netstat_cache: tuple[float, dict] | None = None

    # ------------------------------------------------------------- config

    def definitions(self) -> tuple[list[ServiceDef], str | None]:
        items, error = load_definitions(self.cfg_dir, "services")
        defs, parse_errors = parse_definitions(items)
        if parse_errors and error is None:
            error = "; ".join(parse_errors)
        return defs, error

    def log_path_for(self, service_id: str) -> str | None:
        for defn in self.definitions()[0]:
            if defn.id == service_id and defn.log:
                return defn.log
        return None

    # ---------------------------------------------------------- detection

    @staticmethod
    def port_open(port: int) -> bool:
        try:
            with socket.create_connection(("127.0.0.1", int(port)),
                                          timeout=_PORT_PROBE_TIMEOUT):
                return True
        except (OSError, ValueError):
            return False

    @staticmethod
    def _run(cmd, timeout=8) -> str:
        kwargs: dict = {"capture_output": True, "text": True,
                        "timeout": timeout}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        try:
            out = subprocess.run(cmd, shell=True, **kwargs)
        except (OSError, subprocess.SubprocessError):
            return ""
        return (out.stdout or "") + (out.stderr or "")

    def _process_table(self) -> tuple[dict, set]:
        """The full process table as ({lowercased image: [pids]},
        {all pids}), from ONE tasklist call, cached for _PROC_TABLE_TTL
        seconds. Detection used to run one filtered tasklist per
        service; a services cycle checks up to six, which made
        /v1/services take seconds. One unfiltered call is cheaper than
        three filtered ones, and the short cache keeps a whole cycle
        (list + states + pids) to a single spawn."""
        now = time.time()
        if self._proc_table and now - self._proc_table[0] < _PROC_TABLE_TTL:
            return self._proc_table[1], self._proc_table[2]
        out = self._run("tasklist /NH /FO CSV", timeout=10)
        by_name: dict[str, list[int]] = {}
        all_pids: set[int] = set()
        for line in out.splitlines():
            parts = [p.strip('"') for p in line.split(",")]
            if len(parts) >= 2 and parts[1].isdigit():
                pid = int(parts[1])
                by_name.setdefault(parts[0].lower(), []).append(pid)
                all_pids.add(pid)
        self._proc_table = (now, by_name, all_pids)
        return by_name, all_pids

    def process_running(self, name: str) -> bool:
        name = name.strip().lower()
        if os.name == "nt":
            by_name, _ = self._process_table()
            return name in by_name
        return bool(self._run("pgrep -x %s" % name).strip())

    def process_pids(self, name: str) -> list[int]:
        name = name.strip()
        if os.name == "nt":
            by_name, _ = self._process_table()
            return list(by_name.get(name.lower(), []))
        out = self._run("pgrep -x %s" % name)
        return [int(p) for p in out.split() if p.isdigit()]

    def _netstat_table(self) -> dict[int, int]:
        """Listening port -> pid, from ONE netstat call, cached for
        _PROC_TABLE_TTL seconds. pid_for_port used to run netstat -ano
        per service; a detection cycle needed it for every port
        service, which dominated the /v1/services latency."""
        now = time.time()
        if self._netstat_cache and now - self._netstat_cache[0] < _PROC_TABLE_TTL:
            return self._netstat_cache[1]
        out = self._run("netstat -ano -p tcp", timeout=10)
        table: dict[int, int] = {}
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 5 and parts[3].upper().startswith("LISTEN"):
                port_s = parts[1].rsplit(":", 1)[-1]
                if port_s.isdigit():
                    try:
                        table.setdefault(int(port_s), int(parts[4]))
                    except ValueError:
                        pass
        self._netstat_cache = (now, table)
        return table

    def pid_for_port(self, port: int) -> int | None:
        if os.name != "nt":
            out = self._run("lsof -nP -iTCP:%d -sTCP:LISTEN -t" % port)
            pids = [int(p) for p in out.split() if p.isdigit()]
            return pids[0] if pids else None
        return self._netstat_table().get(int(port))

    def pid_alive(self, pid: int) -> bool:
        if os.name == "nt":
            _, all_pids = self._process_table()
            return pid in all_pids
        try:
            os.kill(pid, 0)
            return True
        except (OSError, ProcessLookupError):
            return False

    def _running(self, defn: ServiceDef) -> bool:
        if defn.port:
            if not self.port_open(defn.port):
                return False
            # Shared-port ambiguity (Basalt vs llama-server on 8080): the
            # open port may belong to another service we started. Attribute
            # the port's pid through the spawned registry before believing
            # this service is up.
            pid = self.pid_for_port(defn.port)
            if pid is not None:
                for other_id, (other_pid, _) in self._spawned.items():
                    if other_id != defn.id and other_pid == pid:
                        return False
            if defn.process:
                return self.process_running(defn.process)
            return True
        if defn.process:
            return self.process_running(defn.process)
        return False

    # ------------------------------------------------------------- state

    def public_state(self, defn: ServiceDef, with_log: bool = True) -> dict:
        spawned = self._spawned.get(defn.id)
        running = self._running(defn)
        pid = None
        uptime = None
        source = None
        if running:
            if spawned and self.pid_alive(spawned[0]):
                pid, source = spawned[0], "bridge"
                uptime = max(0.0, time.time() - spawned[1])
            else:
                pid = self.pid_for_port(defn.port) if defn.port else None
                if pid is None and defn.process:
                    pids = self.process_pids(defn.process)
                    pid = pids[0] if pids else None
                source = "external"
                first = self._first_seen.get(defn.id)
                if first is None:
                    first = time.time()
                    self._first_seen[defn.id] = first
                uptime = max(0.0, time.time() - first)
        else:
            self._first_seen.pop(defn.id, None)
            self._spawned.pop(defn.id, None)
        return {
            "id": defn.id,
            "name": defn.name,
            "running": running,
            "port": defn.port,
            "pid": pid,
            "uptime_s": round(uptime, 1) if uptime is not None else None,
            "started_by": source,
            "controllable": defn.controllable,
            "restart_warning": defn.restart_warning,
            "stop_warning": defn.stop_warning,
            "log_tail": self.log_tail(defn.log) if (with_log and defn.log) else [],
        }

    def list_public(self) -> dict:
        """Everything the Services screen needs (GET /v1/services)."""
        defs, error = self.definitions()
        with self._lock:
            states = [self.public_state(defn) for defn in defs]
        return {"services": states, "config_error": error}

    @staticmethod
    def log_tail(path: str, max_bytes: int = _LOG_TAIL_BYTES,
                 lines: int = _LOG_TAIL_LINES) -> list[str]:
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as handle:
                if size > max_bytes:
                    handle.seek(size - max_bytes)
                data = handle.read()
        except OSError:
            return []
        text = data.decode("utf-8", errors="replace")
        return text.splitlines()[-lines:]

    # ------------------------------------------------------------ actions

    def _find(self, service_id: str) -> ServiceDef:
        for defn in self.definitions()[0]:
            if defn.id == service_id:
                return defn
        raise KeyError(service_id)

    def _conflicts_for(self, defn: ServiceDef) -> list[ServiceDef]:
        if not defn.port:
            return []
        result = []
        for other in self.definitions()[0]:
            if other.id != defn.id and other.port == defn.port:
                if self._running(other):
                    result.append(other)
        return result

    def _wait_until(self, predicate, timeout: float) -> bool:
        deadline = time.time() + timeout
        while time.time() < deadline:
            if predicate():
                return True
            time.sleep(0.4)
        return predicate()

    def start(self, service_id: str, stop_conflicts: bool = False) -> dict:
        defn = self._find(service_id)
        if self._running(defn):
            return {"ok": True, "already": True,
                    "service": self.public_state(defn)}
        conflicts = self._conflicts_for(defn)
        if conflicts and not stop_conflicts:
            raise ServiceConflict(defn, conflicts)
        for other in conflicts:
            self._kill(other, quiet=True)
            self._wait_until(_make_port_gone(self, other), 15.0)
        if not defn.start_command:
            return {"ok": False,
                    "message": "%s has no start command configured "
                               "(edit %s)." % (defn.name,
                                               os.path.join(
                                                   self.cfg_dir,
                                                   "services.json")),
                    "service": self.public_state(defn)}
        log_handle = None
        try:
            if defn.log:
                os.makedirs(os.path.dirname(defn.log) or ".", exist_ok=True)
                log_handle = open(defn.log, "ab")
        except OSError as exc:
            return {"ok": False,
                    "message": "could not open the log file %s: %s"
                               % (defn.log, exc),
                    "service": self.public_state(defn)}
        kwargs: dict = {"shell": True,
                        "stdout": log_handle if log_handle else subprocess.DEVNULL,
                        "stderr": subprocess.STDOUT}
        if defn.start_cwd:
            kwargs["cwd"] = defn.start_cwd
        if os.name == "nt":
            kwargs["creationflags"] = _NEW_GROUP
        try:
            proc = subprocess.Popen(defn.start_command, **kwargs)
        except OSError as exc:
            if log_handle:
                log_handle.close()
            return {"ok": False,
                    "message": "could not start %s: %s" % (defn.name, exc),
                    "service": self.public_state(defn)}
        finally:
            if log_handle:
                try:
                    log_handle.close()
                except OSError:
                    pass
        self._spawned[defn.id] = (proc.pid, time.time())
        self._proc_table = None  # the fresh process must show up at once
        self._netstat_cache = None  # ...and its listener must be found
        self._printer("[services] start %s (pid %d)%s"
                      % (defn.id, proc.pid,
                         " (stop_conflicts)" if conflicts else ""))
        # Wait for the port (or the process) to come up, then report.
        if defn.port:
            came_up = self._wait_until(lambda: self.port_open(defn.port),
                                       20.0)
            # shell=True records the shell's pid; the socket belongs to
            # the real listener - re-resolve so port attribution works.
            if came_up:
                actual = self.pid_for_port(defn.port)
                if actual:
                    self._spawned[defn.id] = (actual,
                                              self._spawned[defn.id][1])
        elif defn.process:
            came_up = self._wait_until(
                lambda: self.process_running(defn.process), 8.0)
        else:
            came_up = True
        state = self.public_state(defn)
        if not came_up:
            state["note"] = ("started (pid %d) but it did not come up within "
                             "the wait - check its log" % proc.pid)
        return {"ok": came_up, "already": False, "service": state}

    def _kill(self, defn: ServiceDef, quiet: bool = False) -> bool:
        """Stop one service. Returns True when it is gone afterwards."""
        spawned = self._spawned.get(defn.id)
        pid = spawned[0] if spawned and self.pid_alive(spawned[0]) else None
        if pid is None and defn.port:
            pid = self.pid_for_port(defn.port)
        if pid is None and defn.process:
            pids = self.process_pids(defn.process)
            pid = pids[0] if pids else None
        if defn.stop_command:
            self._printer("[services] stop %s via its stop command" % defn.id)
            self._run(defn.stop_command, timeout=30)
        if pid is not None:
            # Graceful first (tree kill), then force.
            self._run("taskkill /PID %d /T" % pid if os.name == "nt"
                      else "kill %d" % pid, timeout=10)
            gone = self._wait_until(
                lambda: not self._running(defn), 6.0)
            if not gone:
                self._run(("taskkill /F /PID %d /T" % pid) if os.name == "nt"
                          else "kill -9 %d" % pid, timeout=10)
                gone = self._wait_until(
                    lambda: not self._running(defn), 5.0)
        elif defn.process or defn.port:
            gone = self._wait_until(lambda: not self._running(defn), 2.0)
        else:
            gone = True
        self._spawned.pop(defn.id, None)
        self._first_seen.pop(defn.id, None)
        if not quiet:
            self._printer("[services] stop %s (%s)"
                          % (defn.id, "gone" if gone else "still up"))
        return gone

    def stop(self, service_id: str) -> dict:
        defn = self._find(service_id)
        was_running = self._running(defn)
        gone = self._kill(defn)
        return {"ok": gone, "was_running": was_running,
                "service": self.public_state(defn)}

    def restart(self, service_id: str,
                stop_conflicts: bool = False) -> dict:
        defn = self._find(service_id)
        self._kill(defn, quiet=True)
        result = self.start(service_id, stop_conflicts=stop_conflicts)
        result["restarted"] = True
        return result

    def action(self, service_id: str, action: str,
               stop_conflicts: bool = False) -> dict:
        """One locked action entry point for the server routes."""
        with self._action_lock:
            if action == "start":
                return self.start(service_id, stop_conflicts)
            if action == "stop":
                return self.stop(service_id)
            if action == "restart":
                return self.restart(service_id, stop_conflicts)
            raise KeyError("unknown action: %s" % action)