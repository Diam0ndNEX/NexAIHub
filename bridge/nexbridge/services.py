"""Services screen backend (M19, M21 rework): start/stop/restart the
laptop's services.

The service list lives in a config file on the laptop
(``services.json`` next to the bridge config, ``services.example.json``
committed as the template), so paths and commands can change without a
new app build. Each entry may define:

    id, name, port, process, log, health_url,
    status_command, status_only,
    start: {command, cwd}, stop: {command}, restart: {command},
    restart_warning, stop_warning

Running/stopped detection: port services are probed with a TCP connect,
process services with tasklist/pgrep, and services with a
``status_command`` ask that command (M21 bug 6: the Hermes gateway uses
``hermes gateway status`` — counting any hermes.exe was wrong, the
dashboard and chat windows are hermes.exe too). PIDs of services the
bridge started itself are tracked; others are found via netstat
(Windows) or lsof. Services the bridge starts run hidden and detached
with stdout appended to the log file, so they survive a bridge restart.

M21 bug 5 — states: every card now carries ``state`` (stopped /
starting / loading / ready / crashed), ``state_elapsed_s`` and, when
the service answers its ``health_url``, ``details`` (Basalt's /health
carries model, context and the loaded flag). Basalt opens its port
BEFORE the model is in memory and takes 20-25 s+ to be ready; the old
20 s port wait called that "did not come up". A service with a
health_url now keeps a "loading" state (with the elapsed time on the
card) until its health answer says ``loaded`` — the bridge waits up to
2 minutes before anything is called a failure, and a started service
whose process died before becoming ready is "crashed", not a silent
"stopped".

M21 bug 7 — status-only cards: ``status_only: true`` (Tailscale, and
the bridge's own card) hides the start/stop buttons: stopping it from
the phone cuts the connection the phone itself uses.

Two services sharing a port conflict (Basalt vs llama-server on 8080):
starting one while the other runs answers 409 with the conflict, unless
the caller asks to stop the other first (``stop_conflicts``).
"""

from __future__ import annotations

import http.client
import json
import os
import re
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request

_CREATE_NO_WINDOW = 0x08000000
_NEW_GROUP = 0x00000200         # NOT DETACHED_PROCESS: it breaks stdout
                                # redirection to the log file (verified)
_LOG_TAIL_BYTES = 65536
_LOG_TAIL_LINES = 40
_LOG_VIEW_BYTES = 4 * 1024 * 1024   # M21 phase 2: the log viewer reads
                                    # up to 4 MiB from the end of the file
_PORT_PROBE_TIMEOUT = 0.4
_PROC_TABLE_TTL = 2.0           # seconds the full-tasklist cache lives
# M21 bug 5: the synchronous wait inside a start action is short (the
# HTTP call must answer); the real waiting happens in the state machine,
# which keeps a started service "loading" for up to this long before
# anything is called a failure. Basalt needs 20-25 s+ to load a model.
_START_PORT_WAIT_S = 10.0
_HEALTH_WAIT_S = 120.0
_STATUS_CMD_TTL = 8.0           # status_command answers are cached
_STATUS_FIRST_WAIT_S = 2.5      # how long a list waits for the very first one
_ACTING = {"start": "starting", "stop": "stopping", "restart": "restarting"}
_HEALTH_TTL = 5.0               # health_url answers are cached
_GATEWAY_RUNNING_RE = re.compile(r"gateway process running|running manually",
                                 re.IGNORECASE)
_PID_RE = re.compile(r"PID:?\s*(\d+)")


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


def hermes_gateway_log() -> str | None:
    """The log the Hermes gateway writes by itself. Hermes keeps its files in
    HERMES_HOME, %LOCALAPPDATA%\\hermes on Windows, ~/.hermes elsewhere; the
    one written to last is the one in use."""
    homes = [os.environ.get("HERMES_HOME") or "",
             os.path.join(os.environ.get("LOCALAPPDATA") or "", "hermes")
             if os.environ.get("LOCALAPPDATA") else "",
             os.path.join(os.path.expanduser("~"), ".hermes")]
    found = []
    for home in homes:
        path = os.path.join(home, "logs", "gateway.log")
        if home and os.path.isfile(path):
            try:
                found.append((os.path.getmtime(path), path))
            except OSError:
                pass
    return max(found)[1] if found else None


def process_started(pid: int) -> float | None:
    """When a process started (epoch seconds), so "running for" is right for
    services the bridge did not start itself. None when it can't be read."""
    if os.name != "nt":
        try:
            with open("/proc/%d/stat" % pid, "rb") as handle:
                ticks = int(handle.read().rsplit(b")", 1)[1].split()[19])
            with open("/proc/stat", "rb") as handle:
                boot = next(int(line.split()[1]) for line in handle
                            if line.startswith(b"btime"))
            return boot + ticks / os.sysconf("SC_CLK_TCK")
        except (OSError, ValueError, IndexError, StopIteration):
            return None
    import ctypes
    kernel = ctypes.WinDLL("kernel32")
    handle_t, moment = ctypes.c_void_p, ctypes.c_ulonglong
    kernel.OpenProcess.restype = handle_t
    kernel.OpenProcess.argtypes = [ctypes.c_ulong, ctypes.c_int, ctypes.c_ulong]
    kernel.GetProcessTimes.argtypes = [handle_t] + [ctypes.POINTER(moment)] * 4
    kernel.CloseHandle.argtypes = [handle_t]
    process = kernel.OpenProcess(0x1000, 0, pid)    # QUERY_LIMITED_INFORMATION
    if not process:
        return None
    try:
        times = [moment() for _ in range(4)]
        if not kernel.GetProcessTimes(process, *map(ctypes.byref, times)):
            return None
        return times[0].value / 1e7 - 11644473600.0
    finally:
        kernel.CloseHandle(process)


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
        # M21 bug 6/7: a command whose output decides "running" (the
        # Hermes CLI for the gateway), and a status-only card.
        status = raw.get("status")
        status = status if isinstance(status, dict) else {}
        self.status_command = str(raw.get("status_command")
                                  or status.get("command") or "").strip() or None
        self.status_only = bool(raw.get("status_only"))
        start = raw.get("start") or {}
        self.start_command = str(start.get("command") or "").strip() or None
        self.start_cwd = str(start.get("cwd") or "").strip() or None
        stop = raw.get("stop") or {}
        self.stop_command = str(stop.get("command") or "").strip() or None
        restart = raw.get("restart") or {}
        self.restart_command = str(restart.get("command") or "").strip() or None
        self.restart_warning = str(raw.get("restart_warning") or "").strip()
        self.stop_warning = str(raw.get("stop_warning") or "").strip()

    @property
    def shown_log(self) -> str | None:
        """The log to show. ``log`` is also where the bridge sends the output
        of what it starts, so a file Hermes writes itself is never put there."""
        if self.log:
            return self.log
        if "hermes gateway" in (self.status_command
                                or self.start_command or "").lower():
            return hermes_gateway_log()
        return None

    @property
    def controllable(self) -> bool:
        """Can the bridge start/stop it at all?"""
        return bool(self.start_command) and not self.status_only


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
        # id -> (pid, first time it was seen running): the uptime when
        # Windows does not say when the process started.
        self._first_seen: dict[str, tuple[int | None, float]] = {}
        # M21: ids that became ready at least once - a started service
        # that later dies is then "stopped", not "crashed".
        self._reached_ready: set[str] = set()
        # M21: short caches for health_url / status_command answers so
        # the watcher's 10 s cycle never spawns Basalt's /health or the
        # Hermes CLI more than a few times per minute.
        self._health_cache: dict[str, tuple[float, dict | None]] = {}
        # Did the health address say anything at all, an error included?
        self._answers: dict[str, bool] = {}
        self._status_cache: dict[str, tuple[float, tuple[bool, int | None]]] = {}
        # A status command can take many seconds (the Hermes CLI is a Python
        # program). Lists never wait for it: they show the last answer and a
        # thread asks again. The number tells an answer apart that was asked
        # for before an action and came after it.
        self._status_lock = threading.Lock()
        self._status_asking: set[str] = set()
        self._status_round: dict[str, int] = {}
        self._status_took: dict[str, float] = {}
        # One action at a time per service (services on the same port count
        # as one); different services don't wait for each other.
        self._action_locks: dict[str, threading.Lock] = {}
        self._acting: dict[str, tuple[str, float]] = {}
        self._last_list: tuple[float, list] | None = None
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
        """Output of a command, at most ``timeout`` seconds.

        Into a file, not a pipe: a program that the command leaves running
        (the gateway) keeps a pipe open, and reading it then waited until
        that program ended, long past the timeout."""
        from .commands import _decode, _kill_tree
        kwargs: dict = {"stdin": subprocess.DEVNULL,
                        "stderr": subprocess.STDOUT}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        else:
            kwargs["start_new_session"] = True
        with tempfile.TemporaryFile() as out:
            try:
                proc = subprocess.Popen(cmd, shell=True, stdout=out, **kwargs)
            except OSError:
                return ""
            try:
                proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                _kill_tree(proc)
                return ""
            out.seek(0)
            return _decode(out.read())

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
            # A listener's far end is always port 0; the state word itself is
            # translated on non-English Windows.
            if len(parts) >= 5 and parts[2].endswith(":0"):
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
        self._reap(pid)
        try:
            os.kill(pid, 0)
            return True
        except (OSError, ProcessLookupError):
            return False

    def health(self, defn: ServiceDef) -> dict | None:
        """Cached JSON GET of the service's health_url (M21 bug 5).

        None when there is no health_url or it does not answer.
        Basalt's /health carries {"loaded": true/false, "loading": ...,
        "model": ..., "max_context": ...}; other servers may answer a
        plain 200 without a "loaded" field.
        """
        if not defn.health_url:
            return None
        now = time.time()
        cached = self._health_cache.get(defn.id)
        if cached is not None and now - cached[0] < _HEALTH_TTL:
            return cached[1]
        result = None
        answers = False
        try:
            # A closed port is quick to notice this way, slow through HTTP.
            if defn.port and not self.port_open(defn.port):
                raise OSError("not listening")
            request = urllib.request.Request(
                defn.health_url, headers={"Accept": "application/json"})
            with urllib.request.urlopen(request, timeout=2.5) as response:
                answers = True
                if 200 <= int(response.status) < 300:
                    data = json.loads(response.read().decode("utf-8",
                                                             "replace"))
                    if isinstance(data, dict):
                        result = data
        except urllib.error.HTTPError:
            answers = True
        except (OSError, ValueError, http.client.HTTPException):
            result = None
        self._answers[defn.id] = answers
        self._health_cache[defn.id] = (now, result)
        return result

    def _forget_status(self, service_id: str) -> None:
        self._status_round[service_id] = \
            self._status_round.get(service_id, 0) + 1
        self._status_cache.pop(service_id, None)

    def _status_soon(self, defn: ServiceDef) -> tuple[bool, int | None] | None:
        """The last answer of the status command, at once. An old one is
        renewed in the background; None = there is no answer yet."""
        cached = self._status_cache.get(defn.id)
        # A slow command is asked less often, or it would run all the time.
        ttl = max(_STATUS_CMD_TTL, 3 * self._status_took.get(defn.id, 0.0))
        if cached is not None and time.time() - cached[0] < ttl:
            return cached[1]
        with self._status_lock:
            ask = defn.id not in self._status_asking
            self._status_asking.add(defn.id)
        if ask:
            def work() -> None:
                try:
                    self.status_probe(defn, renew=True)
                finally:
                    with self._status_lock:
                        self._status_asking.discard(defn.id)
            thread = threading.Thread(target=work, name="nex-status",
                                      daemon=True)
            thread.start()
            if cached is None:
                thread.join(_STATUS_FIRST_WAIT_S)
        cached = self._status_cache.get(defn.id) or cached
        return cached[1] if cached is not None else None

    def status_probe(self, defn: ServiceDef,
                     renew: bool = False) -> tuple[bool, int | None] | None:
        """(running, pid) from the service's status_command (M21 bug 6).

        The Hermes CLI is the authority for the gateway: ``hermes
        gateway status`` prints "Gateway process running (PID: N)" or
        "Running manually" when up. Counting any hermes.exe was wrong -
        the dashboard and chat windows are hermes.exe too. Cached
        briefly so the watcher's cycle never spawns the CLI constantly.
        """
        if not defn.status_command:
            return None
        now = time.time()
        cached = self._status_cache.get(defn.id)
        if not renew and cached is not None \
                and now - cached[0] < _STATUS_CMD_TTL:
            return cached[1]
        asked_in = self._status_round.get(defn.id, 0)
        out = self._run(defn.status_command, timeout=30)
        self._status_took[defn.id] = time.time() - now
        if not out.strip() and cached is not None:
            # It said nothing at all (too slow): that is not "stopped".
            self._status_cache[defn.id] = (time.time(), cached[1])
            return cached[1]
        running = bool(_GATEWAY_RUNNING_RE.search(out))
        pid = None
        match = _PID_RE.search(out)
        if match:
            try:
                pid = int(match.group(1))
            except ValueError:
                pid = None
        result: tuple[bool, int | None] = (running, pid)
        if asked_in == self._status_round.get(defn.id, 0):
            self._status_cache[defn.id] = (time.time(), result)
        return result

    def _running(self, defn: ServiceDef, quick: bool = False) -> bool:
        if defn.status_command:
            probe = self._status_soon(defn) if quick \
                else self.status_probe(defn)
            return bool(probe and probe[0])
        if defn.port:
            if not self.port_open(defn.port):
                return False
            # Shared-port ambiguity (Basalt vs llama-server on 8080): the
            # open port may belong to another service we started. Attribute
            # the port's pid through the spawned registry before believing
            # this service is up.
            pid = self.pid_for_port(defn.port)
            if pid is not None:
                for other_id, (other_pid, _) in list(self._spawned.items()):
                    if other_id != defn.id and other_pid == pid:
                        return False
            if defn.process:
                return self.process_running(defn.process)
            return True
        if defn.process:
            return self.process_running(defn.process)
        return False

    # ------------------------------------------------------------- state

    def _compute_state(self, defn: ServiceDef, running: bool,
                       spawned: tuple[int, float] | None) -> tuple[str, float | None]:
        """M21 bug 5: (state, elapsed_s) — stopped / starting / loading /
        ready / crashed.

        A service with a health_url is "loading" while its health answer
        does not say loaded (Basalt opens its port before the model is
        in memory). A started service whose process died before becoming
        ready is "crashed"; one that became ready and later stopped is
        "stopped" again, not a crash.
        """
        now = time.time()
        if defn.status_command:
            return ("ready" if running else "stopped"), None
        if running:
            health = self.health(defn)
            if health is not None and "loaded" in health:
                if health.get("loaded") is True:
                    self._reached_ready.add(defn.id)
                    return "ready", None
                elapsed = (now - spawned[1]) if spawned else None
                return "loading", elapsed
            self._reached_ready.add(defn.id)
            return "ready", None
        if not spawned:
            return "stopped", None
        elapsed = now - spawned[1]
        # The process list is up to two seconds old, so a process that was
        # just started may not be in it yet. That is not a crash.
        if elapsed > _PROC_TABLE_TTL + 1.0 and not self.pid_alive(spawned[0]):
            if defn.id in self._reached_ready:
                # It ran for a while, then stopped: a stop, not a crash.
                self._reached_ready.discard(defn.id)
                return "stopped", None
            return "crashed", elapsed
        health = self.health(defn)
        if defn.health_url and (health is None
                                or health.get("loaded") is not True):
            return "loading", elapsed
        return "starting", elapsed

    def _details_for(self, defn: ServiceDef) -> dict | None:
        """The interesting bits of a service's health answer (M21:
        Basalt's model / context / loaded flag on the card)."""
        health = self.health(defn)
        if not health:
            return None
        details: dict = {}
        for key in ("model", "max_context", "loaded", "loading",
                    "percent", "service"):
            if key in health:
                details[key] = health[key]
        return details or None

    @staticmethod
    def _actions_for(defn: ServiceDef) -> list[str]:
        """Which buttons the app may show for this card (M21 bug 7:
        status-only cards get none)."""
        if defn.status_only or not defn.start_command:
            return []
        return ["start", "stop", "restart"]

    def public_state(self, defn: ServiceDef, with_log: bool = True,
                     quick: bool = False) -> dict:
        spawned = self._spawned.get(defn.id)
        running = self._running(defn, quick)
        pid = None
        uptime = None
        source = None
        if running:
            if defn.status_command:
                probe = self._status_soon(defn) if quick \
                    else self.status_probe(defn)
                pid = probe[1] if probe else None
                source = "external"
            elif spawned and self.pid_alive(spawned[0]):
                pid, source = spawned[0], "bridge"
                uptime = max(0.0, time.time() - spawned[1])
            else:
                pid = self.pid_for_port(defn.port) if defn.port else None
                if pid is None and defn.process:
                    pids = self.process_pids(defn.process)
                    pid = pids[0] if pids else None
                source = "external"
            seen = self._first_seen.get(defn.id)
            if seen is None or seen[0] != pid:
                seen = (pid, time.time())
                self._first_seen[defn.id] = seen
            if uptime is None:
                since = (process_started(pid) if pid else None) or seen[1]
                uptime = max(0.0, time.time() - since)
        else:
            self._first_seen.pop(defn.id, None)
        state, elapsed = self._compute_state(defn, running, spawned)
        if quick and defn.status_command \
                and defn.id not in self._status_cache:
            state = "checking"
        shown_log = defn.shown_log
        if not running and state == "stopped":
            # A clean stop clears the spawn record (a "crashed" record
            # stays so the card keeps showing what happened until the
            # next start or stop).
            # Only the record this answer is based on: a start on another
            # thread may have written a new one in the meantime.
            if self._spawned.get(defn.id) == spawned:
                self._spawned.pop(defn.id, None)
                self._reached_ready.discard(defn.id)
        return {
            "id": defn.id,
            "name": defn.name,
            "running": running,
            "state": state,
            # For the watchdog: false = it runs but says nothing. None = it
            # has no health address.
            "answers": (self._answers.get(defn.id)
                        if running and defn.health_url else None),
            "state_elapsed_s": round(elapsed, 1) if elapsed is not None else None,
            "port": defn.port,
            "pid": pid,
            "uptime_s": round(uptime, 1) if uptime is not None else None,
            "started_by": source,
            "controllable": defn.controllable,
            "status_only": defn.status_only,
            "actions": self._actions_for(defn),
            "details": self._details_for(defn),
            "restart_warning": defn.restart_warning,
            "stop_warning": defn.stop_warning,
            "has_log": shown_log is not None,
            "log_tail": (self.log_tail(shown_log)
                         if with_log and shown_log else []),
        }

    def list_public(self) -> dict:
        """Everything the Services screen needs (GET /v1/services)."""
        defs, error = self.definitions()
        asked = time.monotonic()
        with self._lock:
            # While this call waited for its turn another one may have looked
            # already. Several screens and watchers ask at the same time.
            if self._last_list is not None and self._last_list[0] >= asked:
                states = self._last_list[1]
            else:
                began = time.monotonic()
                states = [self.public_state(defn, quick=True)
                          for defn in defs]
                self._last_list = (began, states)
        states = [dict(state) for state in states]
        for state in states:
            doing = self._acting.get(state["id"])
            if doing is not None:
                state["state"] = _ACTING.get(doing[0], state["state"])
                state["state_elapsed_s"] = round(time.time() - doing[1], 1)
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

    def log_lines(self, service_id: str, lines: int = 200) -> dict:
        """The last N lines of a service's log file (M21 phase 2: the
        full-screen log viewer with live tail). ``lines`` is clamped
        to 1..5000; the viewer polls this endpoint and appends.

        Raises KeyError for an unknown service id (the route answers
        404).
        """
        lines = max(1, min(int(lines), 5000))
        defn = self._find(service_id)
        log = defn.shown_log
        if not log:
            return {"id": defn.id, "name": defn.name, "log": None,
                    "lines": [], "truncated": False}
        try:
            size = os.path.getsize(log)
            with open(log, "rb") as handle:
                if size > _LOG_VIEW_BYTES:
                    handle.seek(size - _LOG_VIEW_BYTES)
                data = handle.read()
        except OSError:
            return {"id": defn.id, "name": defn.name, "log": log,
                    "lines": [], "truncated": False}
        all_lines = data.decode("utf-8", errors="replace").splitlines()
        tail = all_lines[-lines:]
        return {"id": defn.id, "name": defn.name, "log": log,
                "lines": tail, "truncated": len(all_lines) > len(tail)}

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
        # M21 bug 6: services whose lifecycle a CLI owns (the Hermes
        # gateway) are started THROUGH that command; there is no pid to
        # track, the status_command decides when it is up.
        if defn.status_command:
            self._printer("[services] start %s via its start command"
                          % defn.id)
            self._run(defn.start_command, timeout=60)
            self._forget_status(defn.id)
            came_up = self._wait_until(lambda: self._running(defn), 30.0)
            state = self.public_state(defn)
            if not came_up:
                state["note"] = ("%s is not reporting running yet after "
                                 "its start command - check it in a moment"
                                 % defn.name)
            return {"ok": True, "already": False, "service": state}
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
        spawned_at = time.time()
        self._spawned[defn.id] = (proc.pid, spawned_at)
        self._reached_ready.discard(defn.id)
        self._proc_table = None  # the fresh process must show up at once
        self._netstat_cache = None  # ...and its listener must be found
        self._health_cache.pop(defn.id, None)
        self._printer("[services] start %s (pid %d)%s"
                      % (defn.id, proc.pid,
                         " (stop_conflicts)" if conflicts else ""))
        # M21 bug 5: wait briefly for the port (or the process); a
        # service that is still loading keeps its "loading" state on
        # the card with the elapsed time instead of a false failure.
        if defn.port:
            came_up = self._wait_until(lambda: self.port_open(defn.port),
                                       _START_PORT_WAIT_S)
            # shell=True records the shell's pid; the socket belongs to
            # the real listener - re-resolve so port attribution works.
            if came_up:
                actual = self.pid_for_port(defn.port)
                if actual:
                    self._spawned[defn.id] = (actual, spawned_at)
        elif defn.process:
            came_up = self._wait_until(
                lambda: self.process_running(defn.process), 8.0)
        else:
            came_up = True
        state = self.public_state(defn)
        if not came_up:
            if state.get("state") in ("starting", "loading"):
                state["note"] = ("started (pid %d) - it is not answering "
                                 "yet; the card shows its state" % proc.pid)
                return {"ok": True, "already": False, "service": state}
            state["note"] = ("started (pid %d) but it did not come up within "
                             "the wait - check its log" % proc.pid)
            return {"ok": False, "already": False, "service": state}
        return {"ok": True, "already": False, "service": state}

    def _kill(self, defn: ServiceDef, quiet: bool = False) -> bool:
        """Stop one service. Returns True when it is gone afterwards."""
        if defn.status_command:
            # M21 bug 6: the CLI owns the lifecycle - stop through its
            # stop command, never by killing a pid we do not track.
            gone = False
            if defn.stop_command:
                self._printer("[services] stop %s via its stop command"
                              % defn.id)
                self._run(defn.stop_command, timeout=30)
                self._forget_status(defn.id)
                gone = self._wait_until(lambda: not self._running(defn),
                                        20.0)
            else:
                gone = not self._running(defn)
            self._spawned.pop(defn.id, None)
            self._first_seen.pop(defn.id, None)
            if not quiet:
                self._printer("[services] stop %s (%s)"
                              % (defn.id, "gone" if gone else "still up"))
            return gone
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
            # "Gone" means the process too: a service that is still loading
            # has no open port yet, but it is very much alive.
            def stopped() -> bool:
                self._proc_table = None
                return not self._running(defn) and not self.pid_alive(pid)
            gone = self._wait_until(stopped, 6.0)
            if not gone:
                self._run(("taskkill /F /PID %d /T" % pid) if os.name == "nt"
                          else "kill -9 %d" % pid, timeout=10)
                self._reap(pid)
                gone = self._wait_until(stopped, 5.0)
        elif defn.process or defn.port:
            gone = self._wait_until(lambda: not self._running(defn), 2.0)
        else:
            gone = True
        self._spawned.pop(defn.id, None)
        self._first_seen.pop(defn.id, None)
        self._reached_ready.discard(defn.id)
        if not quiet:
            self._printer("[services] stop %s (%s)"
                          % (defn.id, "gone" if gone else "still up"))
        return gone

    @staticmethod
    def _reap(pid: int) -> None:
        """POSIX only: collect our own dead child so it stops counting as
        alive."""
        if os.name != "nt":
            try:
                os.waitpid(pid, os.WNOHANG)
            except OSError:
                pass

    def stop(self, service_id: str) -> dict:
        defn = self._find(service_id)
        was_running = self._running(defn)
        gone = self._kill(defn)
        return {"ok": gone, "was_running": was_running,
                "service": self.public_state(defn)}

    def restart(self, service_id: str,
                stop_conflicts: bool = False) -> dict:
        defn = self._find(service_id)
        if defn.status_command and defn.restart_command:
            # M21 bug 6: one CLI call does the whole restart.
            self._printer("[services] restart %s via its restart command"
                          % defn.id)
            self._run(defn.restart_command, timeout=60)
            self._forget_status(defn.id)
            came_up = self._wait_until(lambda: self._running(defn), 30.0)
            result = {"ok": came_up, "restarted": True,
                      "service": self.public_state(defn)}
            if not came_up:
                result["service"]["note"] = ("%s is not reporting running "
                                             "yet after its restart"
                                             % defn.name)
            return result
        self._kill(defn, quiet=True)
        result = self.start(service_id, stop_conflicts=stop_conflicts)
        result["restarted"] = True
        return result

    def action(self, service_id: str, action: str,
               stop_conflicts: bool = False) -> dict:
        """The entry point for the server routes."""
        defn = self._find(service_id)
        key = "port-%d" % defn.port if defn.port else defn.id
        with self._status_lock:
            lock = self._action_locks.setdefault(key, threading.Lock())
        with lock:
            self._acting[service_id] = (action, time.time())
            try:
                return self._act(service_id, action, stop_conflicts)
            finally:
                self._acting.pop(service_id, None)

    def _act(self, service_id: str, action: str,
             stop_conflicts: bool) -> dict:
        if action == "start":
            return self.start(service_id, stop_conflicts)
        if action == "stop":
            return self.stop(service_id)
        if action == "restart":
            return self.restart(service_id, stop_conflicts)
        raise KeyError("unknown action: %s" % action)