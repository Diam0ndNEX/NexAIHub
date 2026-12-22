"""Scheduled commands (M20): saved commands on a clock.

A schedule references a saved command's id and fires on a clock:
every N minutes (``interval``), every day at HH:MM (``daily``), or
every week on a weekday at HH:MM (``weekly``). State lives in
``schedules.json`` next to the config (atomic writes, same pattern as
the other side-car files); the runner thread checks every 10 s and
executes due schedules through the same ``run_shell`` path the app's
buttons use — the command text never travels anywhere.

Design notes:
- ``next_run`` is COMPUTED and stored, never derived at check time:
  a daily schedule must fire exactly once even when the 10 s tick
  straddles its minute. After a run the next occurrence is computed
  from "now", so a schedule that was due while the bridge was down
  fires once on startup (catch-up) and then settles on its clock.
- Runs are sequential: one schedule running blocks the tick loop
  until it finishes (a command's own timeout bounds the wait).
- ``missing_command`` schedules stay in the file but are skipped and
  rolled forward, so deleting a command never breaks the scheduler.

Pure functions (``parse_at``, ``next_run_for``) are unit-tested
without a clock; the HTTP tests exercise the real runner.
"""

from __future__ import annotations

import datetime
import json
import os
import re
import threading
import time
import uuid

_CHECK_INTERVAL = 10.0   # seconds between due-checks
_MAX_INTERVAL_MIN = 10080  # 7 days
_AT_RE = re.compile(r"^([01]?\d|2[0-3]):([0-5]\d)$")


def parse_at(value) -> tuple[int, int] | None:
    """Parse "HH:MM" (24 h) -> (hour, minute); None when unusable."""
    if not isinstance(value, str):
        return None
    match = _AT_RE.match(value.strip())
    if not match:
        return None
    return int(match.group(1)), int(match.group(2))


def next_run_for(sched: dict, now: float) -> float:
    """The next fire time (unix seconds) for one schedule.

    interval: first run at ``created`` (immediate when already past),
    then ``last_run + every_minutes`` — an overdue schedule is due at
    once, which is the catch-up behaviour after a bridge restart.
    daily/weekly: the next occurrence of the wall-clock time, rolled
    forward past ``now`` (never in the past).
    """
    mode = sched.get("mode")
    if mode == "interval":
        try:
            minutes = max(1, int(sched.get("every_minutes") or 60))
        except (TypeError, ValueError):
            minutes = 60
        last = sched.get("last_run")
        if last is None:
            return float(sched.get("created") or now)
        return float(last) + minutes * 60.0
    parsed = parse_at(sched.get("at"))
    hour, minute = parsed if parsed else (9, 0)
    local = datetime.datetime.fromtimestamp(now)
    candidate = local.replace(hour=hour, minute=minute,
                              second=0, microsecond=0).timestamp()
    if mode == "weekly":
        try:
            target_day = int(sched.get("day") or 0) % 7
        except (TypeError, ValueError):
            target_day = 0
        # Python weekday(): Monday=0..Sunday=6 -> Sunday=0 convention.
        py_target = (target_day + 6) % 7
        days_ahead = (py_target - local.weekday()) % 7
        candidate += days_ahead * 86400.0
    while candidate <= now:
        candidate += 7 * 86400.0 if mode == "weekly" else 86400.0
    return candidate


class Scheduler:
    """Runs due schedules; persists to ``<cfg_dir>/schedules.json``.

    ``command_provider`` returns the current validated command list
    (injected for tests); ``printer`` receives the same one-line log
    records the saved-command runner writes.
    """

    def __init__(self, cfg_dir: str, hub=None, printer=None,
                 command_provider=None) -> None:
        self._cfg_dir = cfg_dir
        self._path = os.path.join(cfg_dir, "schedules.json")
        self._hub = hub
        self._printer = printer or (lambda _line: None)
        self._command_provider = command_provider
        self._lock = threading.Lock()
        self._schedules: list[dict] = []
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._load()

    # ------------------------------------------------------------ storage

    def _load(self) -> None:
        if not os.path.isfile(self._path):
            return
        try:
            with open(self._path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, json.JSONDecodeError):
            return
        items = data.get("schedules") if isinstance(data, dict) else data
        if not isinstance(items, list):
            return
        kept = []
        for item in items:
            if isinstance(item, dict) and item.get("id") \
                    and item.get("command_id"):
                kept.append(item)
        self._schedules = kept

    def _save_locked(self) -> None:
        """Atomic write (tmp + replace), matching config.save()."""
        tmp = self._path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump({"schedules": self._schedules}, fh,
                      indent=2, ensure_ascii=False)
        os.replace(tmp, self._path)

    def reload(self) -> None:
        """Re-read schedules.json (M21 phase 2: after a backup import
        the scheduler must see the imported schedules without a
        bridge restart)."""
        with self._lock:
            self._load()
            # An old backup carries run times from the past. Without this
            # every schedule in it fires at once - a shutdown included.
            now = time.time()
            for sched in self._schedules:
                fresh = dict(sched, last_run=now)
                sched["next_run"] = next_run_for(fresh, now)
            self._save_locked()

    # ------------------------------------------------------------- thread

    def start(self) -> None:
        self._stop.clear()
        self._thread = threading.Thread(target=self._loop,
                                        name="nex-scheduler", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def _loop(self) -> None:
        while not self._stop.wait(_CHECK_INTERVAL):
            try:
                self._tick()
            except Exception:
                pass  # a failed tick must never kill the scheduler

    def _tick(self) -> None:
        now = time.time()
        with self._lock:
            due = [s for s in self._schedules
                   if s.get("enabled")
                   and now >= float(s.get("next_run") or 0)]
        for sched in due:
            self._run(sched)

    def _commands(self) -> list[dict]:
        if self._command_provider is not None:
            return self._command_provider()
        from .commands import load_commands
        return load_commands(self._cfg_dir)[0]

    def _run(self, sched: dict) -> None:
        now = time.time()
        commands = self._commands()
        defn = next((c for c in commands
                     if c["id"] == sched.get("command_id")), None)
        with self._lock:
            if defn is None:
                # The command was deleted: roll forward, stay silent.
                sched["next_run"] = next_run_for(sched, now)
                self._save_locked()
                return
            self._printer("[schedule] %s (%s) running"
                          % (sched["command_id"], defn["name"]))
        # Run OUTSIDE the lock: a command can take minutes.
        from .commands import run_shell
        result = run_shell(defn["command"], cwd=defn["cwd"],
                           timeout=defn["timeout_s"])
        now = time.time()
        with self._lock:
            sched["last_run"] = now
            sched["last_ok"] = bool(result["ok"])
            sched["last_exit"] = result["exit_code"]
            sched["next_run"] = next_run_for(sched, now)
            self._save_locked()
        self._printer("[schedule] %s -> exit %s (%.1fs)%s"
                      % (sched["command_id"], result["exit_code"],
                         result["seconds"],
                         " TIMED OUT" if result["timed_out"] else ""))
        if self._hub is not None:
            self._hub.publish("schedule_run", {
                "id": sched["id"],
                "command_id": sched["command_id"],
                "command_name": defn["name"],
                "ok": bool(result["ok"]),
                "exit_code": result["exit_code"],
                "seconds": result["seconds"]})

    # ---------------------------------------------------------- public API

    def list_schedules(self) -> dict:
        """Public list with command names + next_run computed for display."""
        commands = {c["id"]: c["name"] for c in self._commands()}
        with self._lock:
            items = [dict(s) for s in self._schedules]
        for item in items:
            item["command_name"] = commands.get(item.get("command_id"), "")
            item["missing_command"] = item.get("command_id") not in commands
            stored = item.get("next_run")
            item["next_run"] = (float(stored) if stored is not None
                                else next_run_for(item, time.time()))
        return {"schedules": items, "config_error": None}

    def create(self, body: dict) -> dict:
        """Validate + persist one new schedule. Raises ValueError (400)."""
        if not isinstance(body, dict):
            raise ValueError("body must be an object")
        command_id = str(body.get("command_id") or "").strip()
        if not command_id:
            raise ValueError("command_id is required")
        known = {c["id"] for c in self._commands()}
        if command_id not in known:
            raise ValueError("no such command: %s" % command_id)
        mode = str(body.get("mode") or "").strip().lower()
        if mode not in ("interval", "daily", "weekly"):
            raise ValueError("mode must be interval, daily or weekly")
        every_minutes = None
        if mode == "interval":
            raw = body.get("every_minutes", 60)
            try:
                every_minutes = int(raw)
            except (TypeError, ValueError):
                raise ValueError("every_minutes must be a whole number")
            if not 1 <= every_minutes <= _MAX_INTERVAL_MIN:
                raise ValueError("every_minutes must be 1..%d"
                                 % _MAX_INTERVAL_MIN)
        day = None
        at = None
        if mode in ("daily", "weekly"):
            parsed = parse_at(body.get("at"))
            if parsed is None:
                raise ValueError("at must look like HH:MM (24 h)")
            hour, minute = parsed
            at = "%02d:%02d" % (hour, minute)
            if mode == "weekly":
                raw_day = body.get("day")
                if raw_day is None:
                    raise ValueError("weekly schedules need day "
                                     "(0=Sun..6=Sat)")
                try:
                    day = int(raw_day)
                except (TypeError, ValueError):
                    raise ValueError("day must be 0 (Sunday) .. 6 "
                                     "(Saturday)")
                if not 0 <= day <= 6:
                    raise ValueError("day must be 0 (Sunday) .. 6 "
                                     "(Saturday)")
        now = time.time()
        sched = {
            "id": uuid.uuid4().hex[:12],
            "command_id": command_id,
            "mode": mode,
            "every_minutes": every_minutes,
            "day": day,
            "at": at,
            "enabled": bool(body.get("enabled", True)),
            "created": now,
            "last_run": None,
            "last_ok": None,
            "last_exit": None,
        }
        sched["next_run"] = next_run_for(sched, now)
        with self._lock:
            self._schedules.append(sched)
            self._save_locked()
        return dict(sched)

    def toggle(self, schedule_id: str, enabled: bool) -> dict:
        with self._lock:
            sched = next((s for s in self._schedules
                          if s.get("id") == schedule_id), None)
            if sched is None:
                raise KeyError(schedule_id)
            sched["enabled"] = bool(enabled)
            if enabled:
                # Re-enable: compute the next occurrence from now.
                sched["next_run"] = next_run_for(sched, time.time())
            self._save_locked()
            return dict(sched)

    def delete(self, schedule_id: str) -> str:
        with self._lock:
            remaining = [s for s in self._schedules
                         if s.get("id") != schedule_id]
            if len(remaining) == len(self._schedules):
                raise KeyError(schedule_id)
            self._schedules = remaining
            self._save_locked()
        return schedule_id