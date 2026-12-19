"""Watchdog (M21 phase 3): keep the important services alive.

- If Basalt or the Hermes gateway stops UNEXPECTEDLY (not via a
  phone action in the last few seconds), restart it automatically —
  on/off per service, with a cap on restarts per hour so a crash
  loop cannot restart forever.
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
_USER_ACTION_GRACE_S = 10.0   # a stop right after a phone action is
                              # the owner's own doing, not a crash
_RAM_RECOVER_FACTOR = 1.5     # the RAM alert re-arms above 1.5x the
                              # threshold


class Watchdog:
    """``services_provider`` returns the public card list; ``restart``
    restarts one service by id; ``ram_provider`` returns the latest
    system sample (or None). All injectable for tests."""

    def __init__(self, cfg: dict, services_provider, restart,
                 ram_provider=None, hub=None, ntfy=None,
                 printer=None) -> None:
        self.cfg = cfg
        self._services = services_provider
        self._restart = restart
        self._ram = ram_provider
        self.hub = hub
        self.ntfy = ntfy
        self._print = printer or (lambda line: None)
        self._lock = threading.Lock()
        self._seen_running: dict[str, bool] = {}
        self._user_actions: dict[str, float] = {}
        self._restarts: dict[str, deque] = {}
        self._ram_alerted = False
        self._timer: threading.Thread | None = None

    # ------------------------------------------------------------ config

    def settings(self) -> dict:
        return {
            "enabled": bool(self.cfg.get("watchdog_enabled")),
            "services": self.cfg.get("watchdog_services") or {},
            "ram_alert_mb": int(self.cfg.get("watchdog_ram_alert_mb", 1024)),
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
            if self._save is not None:
                self._save()
        return self.settings()

    _save = None  # set by the bridge (cfg save callback)

    # ------------------------------------------------------------- wiring

    def note_user_action(self, service_id: str) -> None:
        """The owner just acted on this service from the phone: do not
        treat the resulting state change as a crash."""
        with self._lock:
            self._user_actions[service_id] = time.time()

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
        now = time.time()
        bucket = self._restarts.setdefault(service_id, deque())
        while bucket and now - bucket[0] > 3600.0:
            bucket.popleft()
        return len(bucket)

    def tick(self) -> list[dict]:
        """One check. Returns what happened (for tests + the log)."""
        actions: list[dict] = []
        if not self.cfg.get("watchdog_enabled"):
            return actions
        try:
            cards = self._services() or []
        except Exception:  # noqa: BLE001
            cards = []
        running_by_id = {str(c.get("id")): bool(c.get("running"))
                         for c in cards if isinstance(c, dict)}
        per_service = self.cfg.get("watchdog_services") or {}
        with self._lock:
            for service_id, was_running in list(self._seen_running.items()):
                # The bridge's own card can never be watched: restarting
                # it would restart the watchdog itself.
                if service_id == "bridge":
                    continue
                entry = per_service.get(service_id)
                if not isinstance(entry, dict) or not entry.get("enabled"):
                    continue
                now_running = running_by_id.get(service_id)
                if now_running is None:
                    continue  # service disappeared from the list
                if was_running and not now_running:
                    # Unexpected stop: the owner did not just act.
                    last_action = self._user_actions.get(service_id, 0.0)
                    if time.time() - last_action < _USER_ACTION_GRACE_S:
                        self._seen_running[service_id] = now_running
                        continue
                    max_restarts = entry.get("max_restarts_per_hour", 3)
                    used = self._restarts_in_last_hour(service_id)
                    if used >= max_restarts:
                        continue
                    try:
                        self._restart(service_id)
                    except Exception as exc:  # noqa: BLE001
                        self._print("[watchdog] restart %s failed: %s"
                                    % (service_id, exc))
                        self._seen_running[service_id] = now_running
                        continue
                    self._restarts[service_id].append(time.time())
                    actions.append({"service": service_id,
                                    "action": "auto-restart",
                                    "restarts_this_hour": used + 1})
                    self._print("[watchdog] %s stopped unexpectedly — "
                                "restarting (%d/%d this hour)"
                                % (service_id, used + 1, max_restarts))
                    if self.hub is not None:
                        self.hub.publish("watchdog", {
                            "id": service_id,
                            "message": "%s stopped unexpectedly and was "
                                       "restarted automatically (%d of %d "
                                       "per hour)."
                                       % (service_id, used + 1,
                                          max_restarts)})
                    # ntfy: the bridge's event observer forwards this
                    # hub event — the watchdog does not send directly.
                self._seen_running[service_id] = now_running
            # First sight: remember the state without acting on it.
            for service_id, now_running in running_by_id.items():
                if service_id not in self._seen_running:
                    self._seen_running[service_id] = now_running
        # RAM alert: once per crossing.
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