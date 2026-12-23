"""Live event bus + background watcher (M20).

EventHub is a tiny publish/subscribe hub: every subscriber of
``GET /v1/events`` gets a queue; ``publish`` fans out without ever
blocking the publisher (a slow client drops its oldest events — the
newest state matters more than a complete history).

Watcher is the background thread that turns the bridge's own state
into events the phone can react to:
- ``service_state`` when a watched service changes ``running``
  (checked every 10 s with the same detection the Services screen
  uses, so the app is never told something the UI would disagree with);
- ``battery`` on threshold crossings only (plugged in / unplugged /
  dropped to <=20% / dropped to <=10% while not charging / charging
  resumed) — every 2 s sample would otherwise flood the phone.

The app consumes both as local notifications (Settings > Alerts).
"""

from __future__ import annotations

import queue
import threading
import time

_WATCH_INTERVAL = 10.0   # seconds between service/battery checks
_MAX_QUEUE = 100         # per-subscriber buffer before old events drop


class EventHub:
    """Publish/subscribe fan-out for the events stream."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._subscribers: list[tuple[int, "queue.Queue[dict]"]] = []
        self._observers: list = []
        self._next_id = 1

    def add_observer(self, fn) -> None:
        """M21: an observer is called with (event_type, payload) on
        every published event — the bridge uses it to forward
        alert-worthy events to ntfy. An observer exception never
        breaks the fan-out."""
        with self._lock:
            self._observers.append(fn)

    def subscribe(self) -> tuple[int, "queue.Queue[dict]"]:
        q: "queue.Queue[dict]" = queue.Queue(maxsize=_MAX_QUEUE)
        with self._lock:
            sub_id = self._next_id
            self._next_id += 1
            self._subscribers.append((sub_id, q))
        return sub_id, q

    def unsubscribe(self, sub_id: int) -> None:
        with self._lock:
            self._subscribers = [(i, q) for i, q in self._subscribers
                                 if i != sub_id]

    def publish(self, event_type: str, payload: dict) -> None:
        with self._lock:
            subscribers = list(self._subscribers)
            observers = list(self._observers)
        event = {"event": event_type, "data": payload}
        for _, q in subscribers:
            try:
                q.put_nowait(event)
            except queue.Full:
                # Slow client: drop its OLDEST event, keep the newest —
                # state events matter more than a complete history.
                try:
                    q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    q.put_nowait(event)
                except queue.Full:
                    pass
        for fn in observers:
            try:
                fn(event_type, payload)
            except Exception:
                pass  # an observer must never break the fan-out

    def subscriber_count(self) -> int:
        with self._lock:
            return len(self._subscribers)


class Watcher:
    """Publishes service_state and battery events (see module docstring).

    ``services_provider`` returns the current public service list (the
    same data the Services screen shows); ``battery_provider`` returns
    the latest battery sample (or None). Both are injected so the
    watcher is unit-testable without a running bridge.
    """

    def __init__(self, services_provider, battery_provider,
                 hub: EventHub,
                 interval: float = _WATCH_INTERVAL) -> None:
        self._services = services_provider
        self._battery = battery_provider
        self._hub = hub
        self._interval = interval
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._last_running: dict[str, bool] = {}
        self._last_battery: dict | None = None
        self._primed = False

    def start(self) -> None:
        self._primed = False
        self._last_running = {}
        self._last_battery = None
        self._thread = threading.Thread(target=self._loop,
                                        name="nex-watcher", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def _loop(self) -> None:
        while not self._stop.wait(self._interval):
            try:
                self.check_services()
            except Exception:
                pass  # a failed check must never kill the watcher
            try:
                self.check_battery()
            except Exception:
                pass

    # ------------------------------------------------------------ services

    def check_services(self) -> None:
        """Publish service_state for every service whose running flag
        changed since the last check. The first check only establishes
        the baseline (no events — the app gets a snapshot on connect).

        M21: the payload also carries the card state (starting /
        loading / ready / crashed) so the phone can show Basalt's
        model-load progress without polling.
        """
        services = self._services() or []
        current: dict[str, bool] = {}
        names: dict[str, str] = {}
        pids: dict[str, int | None] = {}
        states: dict[str, str | None] = {}
        for svc in services:
            sid = str(svc.get("id") or "")
            if not sid or svc.get("state") == "checking":
                continue
            current[sid] = bool(svc.get("running"))
            names[sid] = str(svc.get("name") or sid)
            pids[sid] = svc.get("pid")
            states[sid] = svc.get("state")
        if self._primed:
            for sid, running in current.items():
                previous = self._last_running.get(sid)
                if previous is not None and previous != running:
                    self._hub.publish("service_state", {
                        "id": sid, "name": names.get(sid, sid),
                        "running": running, "pid": pids.get(sid),
                        "state": states.get(sid)})
        self._last_running.update(current)
        self._primed = True

    # ------------------------------------------------------------- battery

    @staticmethod
    def _bucket(percent: float | None) -> int:
        """2 = fine, 1 = at or below 20%, 0 = at or below 10%."""
        if percent is None:
            return 2
        if percent <= 10:
            return 0
        if percent <= 20:
            return 1
        return 2

    def check_battery(self) -> None:
        """Publish battery events on threshold crossings only.

        Crossings: AC line flips (plugged_in / on_battery), charging
        resumes, and the charge bucket dropping to <=20% or <=10%
        while not charging. A steady battery publishes nothing.
        """
        battery = self._battery()
        if not isinstance(battery, dict):
            return
        percent = battery.get("percent")
        on_ac = battery.get("on_ac")
        charging = battery.get("charging")
        previous = self._last_battery
        self._last_battery = {"percent": percent, "on_ac": on_ac,
                              "charging": charging}
        if previous is None:
            return
        if (on_ac is not None and previous.get("on_ac") is not None
                and on_ac != previous.get("on_ac")):
            self._hub.publish("battery", {
                "percent": percent, "charging": charging, "on_ac": on_ac,
                "why": "plugged_in" if on_ac else "on_battery"})
        if (charging and previous.get("charging") is False):
            self._hub.publish("battery", {
                "percent": percent, "charging": charging, "on_ac": on_ac,
                "why": "charging_resumed"})
        if not charging:
            now_bucket = self._bucket(percent)
            was_bucket = self._bucket(previous.get("percent"))
            if now_bucket < was_bucket and now_bucket <= 1:
                self._hub.publish("battery", {
                    "percent": percent, "charging": charging,
                    "on_ac": on_ac, "why": "low_battery"})