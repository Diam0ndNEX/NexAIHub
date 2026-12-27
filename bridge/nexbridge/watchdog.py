"""Watchdog (M21 phase 3): keep the important services alive.

- If Basalt or the Hermes gateway stops UNEXPECTEDLY (not via a
  phone action in the last few seconds), restart it automatically —
  on/off per service, with a cap on restarts per hour so a crash
  loop cannot restart forever. A start that fails is tried again, a
  little later each time, and the owner hears about it (4.8).
- If a service runs but its health address says nothing for minutes, it
  hangs and is restarted too (4.8). It must have answered before, so a
  wrong address in services.json never gets a healthy service killed.
- Alert when available RAM stays under the threshold (default
  1 GB), once per crossing.

Every restart and every RAM alert is published on the events hub and
sent via ntfy when ntfy is enabled.
"""

from __future__ import annotations

import threading
import time
from collections import deque

_TICK_S = 30.0
_RETRY_S = (60.0, 180.0, 600.0)  # wait after the 1st, 2nd, later attempts
_HANGS_S = 240.0              # this long without an answer ...
_HANGS_CHECKS = 6             # ... and at least so many checks in a row
_GAP_S = 120.0                # a longer pause between checks: it slept
_RAM_RECOVER_FACTOR = 1.5     # the RAM alert re-arms above 1.5x the
                              # threshold


class Watchdog:
    """``services_provider`` returns the public card list; ``restart``
    restarts one service by id; ``ram_provider`` returns the latest
    system sample (or None). All injectable for tests."""

    def __init__(self, cfg: dict, services_provider, restart,
                 ram_provider=None, hub=None, ntfy=None,
                 printer=None, revive=None, clock=time.monotonic) -> None:
        """``revive`` restarts a service that hangs (stop, then start)."""
        self.cfg = cfg
        self._revive = revive or restart
        self._clock = clock
        self._services = services_provider
        self._restart = restart
        self._ram = ram_provider
        self.hub = hub
        self.ntfy = ntfy
        self._print = printer or (lambda line: None)
        self._lock = threading.Lock()
        self._wanted: set[str] = set()    # seen running, nobody stopped it
        self._trouble: dict[str, dict] = {}  # id -> what was tried so far
        self._answered: set[str] = set()     # its health answered once
        self._silent: dict[str, list] = {}   # id -> [since, checks]
        self._last_tick: float | None = None
        # Services the owner stopped: never restarted until they have been
        # seen running again. (A 10 s grace against a 30 s check meant most
        # owner stops looked like crashes.)
        self._held: set[str] = set()
        self._busy: dict[str, int] = {}   # an action is running right now
        self._temp_alerted = False
        self._disk_alerted = False
        self._restarts: dict[str, deque] = {}
        self._ram_alerted = False
        self._timer: threading.Thread | None = None

    # ------------------------------------------------------------ config

    def settings(self) -> dict:
        return {
            "enabled": bool(self.cfg.get("watchdog_enabled")),
            "services": self.cfg.get("watchdog_services") or {},
            "ram_alert_mb": int(self.cfg.get("watchdog_ram_alert_mb", 1024)),
            "gpu_alert_c": int(self.cfg.get("watchdog_gpu_alert_c", 87)),
            "disk_alert_gb": int(self.cfg.get("watchdog_disk_alert_gb", 10)),
        }

    def update(self, body: dict) -> dict:
        """Merge owner settings; persists through the bridge's save."""
        with self._lock:
            if "enabled" in body:
                self.cfg["watchdog_enabled"] = bool(body["enabled"])
            services = body.get("services")
            if isinstance(services, dict):
                current = dict(self.cfg.get("watchdog_services") or {})
                for service_id, entry in services.items():
                    if not isinstance(entry, dict):
                        continue
                    slot = dict(current.get(service_id)
                                or {"enabled": True,
                                    "max_restarts_per_hour": 3})
                    if "enabled" in entry:
                        slot["enabled"] = bool(entry["enabled"])
                    if "max_restarts_per_hour" in entry:
                        try:
                            slot["max_restarts_per_hour"] = max(
                                1, min(20, int(entry["max_restarts_per_hour"])))
                        except (TypeError, ValueError):
                            pass
                    current[service_id] = slot
                self.cfg["watchdog_services"] = current
            if "ram_alert_mb" in body:
                try:
                    self.cfg["watchdog_ram_alert_mb"] = max(
                        128, min(8192, int(body["ram_alert_mb"])))
                except (TypeError, ValueError):
                    pass
            for key, low, high in (("gpu_alert_c", 60, 100),
                                   ("disk_alert_gb", 1, 500)):
                if key in body:
                    try:
                        self.cfg["watchdog_" + key] = max(
                            low, min(high, int(body[key])))
                    except (TypeError, ValueError):
                        pass
            if self._save is not None:
                self._save()
        return self.settings()

    _save = None  # set by the bridge (cfg save callback)

    # ------------------------------------------------------------- wiring

    def note_user_action(self, service_id: str) -> None:
        """The owner stopped this service: leave it alone until it runs
        again."""
        with self._lock:
            self._held.add(service_id)

    def begin_action(self, service_id: str) -> None:
        with self._lock:
            self._busy[service_id] = self._busy.get(service_id, 0) + 1

    def end_action(self, service_id: str, action: str) -> None:
        with self._lock:
            left = self._busy.get(service_id, 1) - 1
            if left > 0:
                self._busy[service_id] = left
            else:
                self._busy.pop(service_id, None)
            if action == "stop":
                self._held.add(service_id)
            else:
                self._held.discard(service_id)

    def start(self) -> None:
        self._timer = threading.Thread(target=self._loop,
                                       name="nex-watchdog", daemon=True)
        self._timer.start()

    def _loop(self) -> None:
        while True:
            time.sleep(_TICK_S)
            try:
                self.tick()
            except Exception:  # noqa: BLE001 - the watchdog must survive
                pass

    # --------------------------------------------------------------- tick

    def _restarts_in_last_hour(self, service_id: str) -> int:
        now = self._clock()
        bucket = self._restarts.setdefault(service_id, deque())
        while bucket and now - bucket[0] > 3600.0:
            bucket.popleft()
        return len(bucket)

    def _say(self, service_id: str, message: str) -> None:
        # The timeline, the app and ntfy all listen on the hub.
        self._print("[watchdog] %s" % message)
        if self.hub is not None:
            self.hub.publish("watchdog",
                             {"id": service_id, "message": message})

    def _hangs(self, card: dict, now: float) -> bool:
        """It runs, answered before, and has been silent for minutes."""
        service_id = card["id"]
        if card.get("answers") is not False:
            self._silent.pop(service_id, None)
            if card.get("answers"):
                self._answered.add(service_id)
            return False
        if service_id not in self._answered:
            return False
        since = self._silent.setdefault(service_id, [now, 0])
        since[1] += 1
        return since[1] >= _HANGS_CHECKS and now - since[0] >= _HANGS_S

    def _look(self, cards: list, now: float) -> list[tuple]:
        """Compare with the last check. Returns what to restart:
        (card, "stopped" or "hangs", restarts so far, limit)."""
        rules = self.cfg.get("watchdog_services") or {}
        todo = []
        for card in cards:
            service_id = str(card.get("id"))
            # Restarting the bridge would restart the watchdog itself;
            # nex_guard.py looks after that one.
            if service_id == "bridge" or card.get("state") == "checking":
                continue
            if service_id in self._busy:
                self._silent.pop(service_id, None)
                continue        # look again once the action is over
            rule = rules.get(service_id)
            watched = isinstance(rule, dict) and rule.get("enabled")
            why = None
            if card.get("running"):
                self._held.discard(service_id)
                self._wanted.add(service_id)
                if self._hangs(card, now):
                    why = "hangs"
                elif card.get("state") in (None, "ready") \
                        and card.get("answers") is not False:
                    # A model that is still loading may crash again.
                    trouble = self._trouble.pop(service_id, None)
                    if trouble and trouble.get("told") and watched:
                        todo.append((card, "fine", 0, 0))
            else:
                self._silent.pop(service_id, None)
                self._answered.discard(service_id)
                if service_id in self._held:
                    self._wanted.discard(service_id)
                    self._trouble.pop(service_id, None)
                elif service_id in self._wanted \
                        and card.get("state") not in ("starting", "loading"):
                    why = "stopped"
            if why is None or not watched:
                continue
            trouble = self._trouble.setdefault(
                service_id, {"next": 0.0, "tries": 0, "told": False,
                             "full": False})
            if now < trouble["next"]:
                continue
            todo.append((card, why, self._restarts_in_last_hour(service_id),
                         rule.get("max_restarts_per_hour", 3)))
        return todo

    def _help(self, card: dict, why: str, used: int, limit: int,
              actions: list) -> None:
        service_id = str(card.get("id"))
        name = str(card.get("name") or service_id)
        if why == "fine":
            self._say(service_id, "%s is running again." % name)
            return
        with self._lock:
            trouble = self._trouble.get(service_id)
            # The owner may have stopped it while this check was going on.
            if trouble is None or service_id in self._held \
                    or service_id in self._busy:
                return
            if used >= limit:
                if trouble["full"]:
                    return
                trouble["full"] = trouble["told"] = True
            else:
                trouble["full"] = False
                self._restarts[service_id].append(self._clock())
        what = ("does not answer" if why == "hangs"
                else "stopped unexpectedly")
        if used >= limit:
            self._say(service_id, "%s %s, and it was already restarted %d "
                      "time%s this hour. The next try is within the hour; "
                      "its log may say why." % (name, what, limit,
                                                "" if limit == 1 else "s"))
            actions.append({"service": service_id, "action": "gave-up"})
            return
        problem = None
        try:
            # None counts as fine: only an explicit False is a failure.
            if (self._revive if why == "hangs"
                    else self._restart)(service_id) is False:
                problem = "it did not come up"
        except Exception as exc:  # noqa: BLE001 - said below
            problem = str(exc)[:200] or type(exc).__name__
        with self._lock:
            trouble = self._trouble.get(service_id)
            if trouble is None:     # the owner stopped it meanwhile
                return
            if problem is None:     # a new process: watch it from the start
                self._silent.pop(service_id, None)
                self._answered.discard(service_id)
            trouble["tries"] += 1
            trouble["next"] = self._clock() + _RETRY_S[
                min(trouble["tries"], len(_RETRY_S)) - 1]
            tell = problem is None or not trouble["told"]
            if problem is not None:
                trouble["told"] = True
        if problem is None:
            actions.append({"service": service_id, "action": "auto-restart",
                            "restarts_this_hour": used + 1})
            self._say(service_id, "%s %s and was restarted automatically "
                      "(%d of %d per hour)." % (name, what, used + 1, limit))
        else:
            actions.append({"service": service_id,
                            "action": "restart-failed"})
            self._print("[watchdog] restart %s failed: %s"
                        % (service_id, problem))
            if tell:
                self._say(service_id, "%s %s and could not be started again "
                          "(%s). It will be tried again."
                          % (name, what, problem))

    def _limits(self, actions: list) -> None:
        try:
            sample = (self._ram() if self._ram else None) or {}
        except Exception:  # noqa: BLE001
            return
        limits = self.settings()
        temp = (sample.get("gpu") or {}).get("temp_c")
        if isinstance(temp, (int, float)):
            if temp >= limits["gpu_alert_c"] and not self._temp_alerted:
                self._temp_alerted = True
                self._alert(actions, "gpu-hot", "temperature",
                            "The GPU is at %d °C" % temp)
            elif temp < limits["gpu_alert_c"] - 5:
                self._temp_alerted = False
        free = (sample.get("disk") or {}).get("free_gb")
        if isinstance(free, (int, float)):
            if free < limits["disk_alert_gb"] and not self._disk_alerted:
                self._disk_alerted = True
                self._alert(actions, "disk-low", "disk",
                            "Only %.0f GB of disk space left" % free)
            elif free > limits["disk_alert_gb"] * 1.2:
                self._disk_alerted = False

    def _alert(self, actions: list, action: str, kind: str,
               message: str) -> None:
        actions.append({"service": None, "action": action})
        self._print("[watchdog] %s" % message)
        if self.hub is not None:
            self.hub.publish("alert", {"kind": kind, "message": message})

    def tick(self) -> list[dict]:
        """One check. Returns what happened (for tests + the log)."""
        actions: list[dict] = []
        if not self.cfg.get("watchdog_enabled"):
            return actions
        try:
            cards = [c for c in self._services() or [] if isinstance(c, dict)]
        except Exception:  # noqa: BLE001
            cards = []
        now = self._clock()
        with self._lock:
            if self._last_tick is not None \
                    and now - self._last_tick > _GAP_S:
                # The laptop slept (or a restart took long): that silence
                # was not the service's.
                self._silent.clear()
            todo = self._look(cards, now)
        # Outside the lock: a restart takes a while, and stopping a service
        # from the phone must not wait for it.
        for card, why, used, limit in todo:
            self._help(card, why, used, limit, actions)
        self._last_tick = self._clock()
        # Temperature, disk and RAM alerts: once per crossing.
        self._limits(actions)
        if self._ram is not None:
            try:
                sample = self._ram() or {}
            except Exception:  # noqa: BLE001
                sample = {}
            available = sample.get("ram_available_mb")
            threshold = int(self.cfg.get("watchdog_ram_alert_mb", 1024))
            if isinstance(available, (int, float)):
                if available < threshold and not self._ram_alerted:
                    self._ram_alerted = True
                    actions.append({"service": None, "action": "ram-low",
                                    "ram_available_mb": available})
                    self._print("[watchdog] RAM low: %.0f MB free "
                                "(under %d MB)" % (available, threshold))
                    if self.hub is not None:
                        self.hub.publish("ram_low", {
                            "ram_available_mb": available,
                            "threshold_mb": threshold})
                    # ntfy: forwarded by the bridge's event observer.
                elif available >= threshold * _RAM_RECOVER_FACTOR:
                    self._ram_alerted = False
        return actions