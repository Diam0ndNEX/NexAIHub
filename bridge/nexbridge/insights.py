"""What happened, how much was used, and is everything healthy (4.0).

- Timeline: every alert and every action, kept on the laptop, so the app
  can show what happened while it was closed.
- Usage: requests, tokens and GPU energy per day.
- checkup(): a plain-word list of checks, each with a one-tap fix where
  one exists.
"""

from __future__ import annotations

import json
import os
import threading
import time

_KEEP_EVENTS = 1000
_KEEP_DAYS = 60
_SAVE_EVERY_S = 60.0


def _write(path: str, value) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False)
    os.replace(tmp, path)


def _read(path: str, fallback):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, type(fallback)) else fallback
    except (OSError, ValueError):
        return fallback


class Timeline:
    def __init__(self, path: str) -> None:
        self._path = path
        self._lock = threading.Lock()
        self._items: list = [i for i in _read(path, [])
                             if isinstance(i, dict) and "n" in i]
        self._next = max([int(i["n"]) for i in self._items] or [0]) + 1

    def add(self, kind: str, text: str, level: str = "info") -> None:
        """``level`` is info, good, warn or bad."""
        with self._lock:
            self._items.append({"n": self._next, "t": time.time(),
                                "kind": kind, "level": level,
                                "text": str(text)[:300]})
            self._next += 1
            self._items = self._items[-_KEEP_EVENTS:]
            try:
                _write(self._path, self._items)
            except OSError:
                pass

    def recent(self, limit: int = 100) -> list:
        with self._lock:
            return [dict(i) for i in reversed(self._items[-limit:])]

    def clear(self) -> None:
        with self._lock:
            self._items = []
            try:
                _write(self._path, self._items)
            except OSError:
                pass

    def on_event(self, event_type: str, payload: dict) -> None:
        """Event-hub observer: turn live events into timeline lines."""
        described = describe_event(event_type, payload)
        if described:
            self.add(*described)


def describe_event(event_type: str, payload: dict):
    """(kind, text, level) for a hub event, or None."""
    if not isinstance(payload, dict):
        return None
    if event_type == "service_state":
        name = payload.get("name") or payload.get("id") or "A service"
        if payload.get("running"):
            loading = payload.get("state") == "loading"
            return ("service", "%s %s" % (
                name, "is loading its model" if loading else "started"),
                "good")
        crashed = payload.get("state") == "crashed"
        return ("service", "%s %s" % (name,
                                      "crashed" if crashed else "stopped"),
                "bad" if crashed else "info")
    if event_type == "battery":
        percent = payload.get("percent")
        shown = "" if percent is None else " (%d%%)" % round(percent)
        why = payload.get("why")
        if why == "low_battery":
            return ("battery", "Battery is low%s" % shown, "bad")
        if why == "plugged_in":
            return ("battery", "Plugged in%s" % shown, "good")
        if why == "on_battery":
            return ("battery", "Running on battery%s" % shown, "warn")
        return None
    if event_type == "schedule_run":
        name = payload.get("command_name") or payload.get("command_id")
        if payload.get("ok"):
            return ("schedule", "Scheduled: %s finished" % name, "good")
        return ("schedule", "Scheduled: %s failed (exit %s)"
                % (name, payload.get("exit_code")), "bad")
    if event_type == "watchdog":
        return ("watchdog", str(payload.get("message") or "Watchdog acted"),
                "warn")
    if event_type == "ram_low":
        return ("memory", "Only %.1f GB of RAM left"
                % (float(payload.get("ram_available_mb") or 0) / 1024.0),
                "bad")
    if event_type == "alert":
        return (str(payload.get("kind") or "alert"),
                str(payload.get("message") or ""), "bad")
    return None


class Usage:
    """Per-day counters fed by the speed monitor and the sampler."""

    def __init__(self, path: str) -> None:
        self._path = path
        self._lock = threading.Lock()
        data = _read(path, {})
        self._days: dict = data.get("days") if isinstance(
            data.get("days"), dict) else {}
        self._last_request = float(data.get("last_request") or 0.0)
        self._last_sample: float | None = None
        self._saved = time.time()

    def _day(self, when: float) -> dict:
        key = time.strftime("%Y-%m-%d", time.localtime(when))
        day = self._days.setdefault(key, {})
        for field in ("requests", "prompt_tokens", "output_tokens",
                      "gpu_wh", "cpu_wh", "tps_sum", "tps_count"):
            day.setdefault(field, 0)
        return day

    def add_requests(self, entries: list) -> None:
        """``entries`` come from modelspeed. After a bridge restart Basalt
        still lists old requests, so anything not newer than the last one
        counted is skipped."""
        with self._lock:
            newest = self._last_request
            for entry in entries:
                when = float(entry.get("t") or 0)
                if when <= self._last_request:
                    continue
                newest = max(newest, when)
                day = self._day(when)
                day["requests"] += 1
                day["prompt_tokens"] += int(entry.get("prompt_tokens") or 0)
                day["output_tokens"] += int(entry.get("output_tokens") or 0)
                if entry.get("tg_tps"):
                    day["tps_sum"] += float(entry["tg_tps"])
                    day["tps_count"] += 1
            self._last_request = newest
            self._save()

    def add_sample(self, sample: dict) -> None:
        """Add up GPU and CPU power over time into watt-hours."""
        used = {"gpu_wh": ((sample or {}).get("gpu") or {}).get("power_w"),
                "cpu_wh": (sample or {}).get("cpu_power_w")}
        now = float((sample or {}).get("t") or time.time())
        with self._lock:
            last, self._last_sample = self._last_sample, now
            # A gap means sleep or a restart: nothing was measured then.
            if last is None or not 0 < now - last < 30:
                return
            day = self._day(now)
            for key, power in used.items():
                if power is not None:
                    day[key] = (float(day.get(key) or 0)
                                + float(power) * (now - last) / 3600.0)
            if now - self._saved > _SAVE_EVERY_S:
                self._save()

    def _save(self) -> None:
        self._saved = time.time()
        for key in sorted(self._days)[:-_KEEP_DAYS]:
            del self._days[key]
        try:
            _write(self._path, {"days": self._days,
                                "last_request": self._last_request})
        except OSError:
            pass

    def public(self, days: int = 14) -> dict:
        """Newest day last, with empty days filled in for the chart."""
        now = time.time()
        result = []
        with self._lock:
            for back in range(days - 1, -1, -1):
                key = time.strftime("%Y-%m-%d",
                                    time.localtime(now - back * 86400))
                day = self._days.get(key) or {}
                count = day.get("tps_count") or 0
                result.append({
                    "day": key,
                    "requests": int(day.get("requests") or 0),
                    "prompt_tokens": int(day.get("prompt_tokens") or 0),
                    "output_tokens": int(day.get("output_tokens") or 0),
                    "gpu_wh": round(float(day.get("gpu_wh") or 0), 1),
                    "cpu_wh": round(float(day.get("cpu_wh") or 0), 1),
                    "avg_tps": (round(day["tps_sum"] / count, 1)
                                if count else None)})
        return {"days": result}


def checkup(*, cards: list, sample: dict, stack_ids: list, slowdown,
            issues: list, uptime_s, startup: dict, disk,
            watching: bool = True, guarded: bool = True) -> list[dict]:
    """The Checkup screen. Worst first; ``fix`` is something the app can
    do with one tap: {"kind": "service", "id", "action"} or
    {"kind": "stack"}."""
    checks: list[dict] = []

    def add(check_id, level, title, detail, fix=None):
        checks.append({"id": check_id, "level": level, "title": title,
                       "detail": detail, "fix": fix})

    by_id = {c.get("id"): c for c in cards}
    down = [i for i in stack_ids if not (by_id.get(i) or {}).get("running")]
    if stack_ids and len(down) == len(stack_ids):
        add("stack", "bad", "Nothing is running",
            "The model and the Hermes services are all off.",
            {"kind": "stack"})
    else:
        for service_id in stack_ids:
            card = by_id.get(service_id) or {}
            name = card.get("name") or service_id
            state = card.get("state")
            if state in ("loading", "starting", "stopping", "restarting",
                         "checking"):
                add("service-" + service_id, "warn", "%s is %s" % (
                    name, "being checked" if state == "checking" else state),
                    "Give it a moment.")
            elif not card.get("running"):
                add("service-" + service_id, "bad", "%s is %s" % (
                    name, "crashed" if state == "crashed" else "off"),
                    "Its log usually says why." if state == "crashed"
                    else "Start it to use it from your phone.",
                    {"kind": "service", "id": service_id, "action": "start"})
            else:
                add("service-" + service_id, "ok", "%s is running" % name, "")
    tailscale = by_id.get("tailscale")
    if tailscale is not None and not tailscale.get("running"):
        add("tailscale", "bad", "Tailscale is off",
            "Away from home the app can't reach the laptop without it.")

    if slowdown:
        model = next((i for i in stack_ids
                      if (by_id.get(i) or {}).get("port") == 8080), None)
        add("slowdown", "warn", "The model is slower than usual",
            str(slowdown.get("message") or ""),
            {"kind": "service", "id": model, "action": "restart"}
            if model else None)

    available = sample.get("ram_available_mb")
    if available is not None:
        low = available < 1024
        add("ram", "bad" if low else "ok",
            "RAM is nearly full" if low else "RAM is fine",
            "%.1f GB available" % (available / 1024.0))
    gpu = sample.get("gpu") or {}
    temp = gpu.get("temp_c")
    if temp is not None:
        hot = temp >= 87
        add("gpu-temp", "bad" if hot else "ok",
            "The GPU is hot" if hot else "GPU temperature is fine",
            "%d °C" % temp)
    if disk:
        free_gb = disk.get("free_gb") or 0
        low = free_gb < 15
        add("disk", "bad" if free_gb < 5 else ("warn" if low else "ok"),
            "The disk is nearly full" if low else "Disk space is fine",
            "%.0f GB free of %.0f GB" % (free_gb, disk.get("total_gb") or 0))
    battery = sample.get("battery") or {}
    if battery.get("on_ac") is False:
        percent = battery.get("percent")
        add("power", "warn", "The laptop is on battery",
            "The model runs slower and the battery drains fast%s."
            % ("" if percent is None else " (%d%% left)" % percent))
    if uptime_s and uptime_s > 7 * 86400:
        add("uptime", "warn", "No restart for %d days" % (uptime_s // 86400),
            "A laptop restart often clears up slowdowns.")
    if startup.get("mode") != "scheduled-task" \
            and not startup.get("task_installed"):
        add("startup", "warn", "Starts only after you log in",
            "After a restart the laptop waits at the login screen. Run "
            "ops\\install-startup-task.ps1 once as admin to fix that.")
    if not watching:
        add("watchdog", "warn", "Crashed services stay off",
            "Turn on Settings > Watchdog, and Basalt and the Hermes gateway "
            "are started again after a crash or when they hang.")
    if not guarded:
        add("guard", "warn", "Nobody restarts the bridge after a crash",
            "Restart Nex Bridge once in Control to fix that.")
    for index, issue in enumerate(issues):
        add("issue-%d" % index, "warn", "Bridge setup", str(issue))
    order = {"bad": 0, "warn": 1, "ok": 2}
    checks.sort(key=lambda c: order[c["level"]])
    return checks
