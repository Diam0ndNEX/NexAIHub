"""Start or stop the whole AI setup with one call (4.0).

The same code runs behind the app's big button, "Start Everything.bat"
and the Shortcuts action, so all three behave the same: services start
one after the other, a service that is already up is left alone, and a
model server counts as started only when its model is loaded.

``stack_services`` in config.json holds the ids to include, in order.
Empty = automatic: everything with a start command, and only the first
service per port (Basalt and llama-server share 8080).
"""

from __future__ import annotations

import threading
import time

_READY_WAIT_S = 240.0
_POLL_S = 1.0


def auto_selection(defs: list) -> list[str]:
    """The default stack for a list of ServiceDef."""
    chosen: list[str] = []
    ports: set = set()
    for defn in defs:
        if not defn.controllable:
            continue
        if defn.port is not None:
            if defn.port in ports:
                continue
            ports.add(defn.port)
        chosen.append(defn.id)
    return chosen


class StackBusy(Exception):
    """A start or stop is already running."""


class Stack:
    def __init__(self, cfg: dict, services, act, save_cfg=None, note=None,
                 poll_s: float = _POLL_S,
                 ready_wait_s: float = _READY_WAIT_S) -> None:
        """``services`` is the ServiceManager; ``act(id, action)`` runs one
        service action (the bridge's wrapper, so the watchdog knows)."""
        self.cfg = cfg
        self.services = services
        self._act = act
        self._save_cfg = save_cfg
        self._note = note or (lambda kind, text: None)
        self._poll_s = poll_s
        self._ready_wait_s = ready_wait_s
        self._lock = threading.Lock()
        self._running = False
        self._cancel = False
        self._action: str | None = None
        self._steps: list[dict] = []
        self._started: float | None = None
        self._finished: float | None = None

    # ---------------------------------------------------------- selection

    def _defs(self) -> list:
        return self.services.definitions()[0]

    def selected(self) -> list[str]:
        defs = self._defs()
        known = {d.id for d in defs if d.controllable}
        saved = self.cfg.get("stack_services")
        if isinstance(saved, list) and saved:
            return [str(i) for i in saved if str(i) in known]
        return auto_selection(defs)

    def select(self, ids) -> dict:
        if not isinstance(ids, list):
            raise ValueError("services must be a list of ids")
        defs = {d.id: d for d in self._defs() if d.controllable}
        wanted = [str(i) for i in ids]
        unknown = [i for i in wanted if i not in defs]
        if unknown:
            raise ValueError("cannot start: %s" % ", ".join(unknown))
        ports: dict = {}
        for service_id in wanted:
            port = defs[service_id].port
            if port is not None and port in ports:
                raise ValueError("%s and %s both use port %s - pick one"
                                 % (defs[ports[port]].name,
                                    defs[service_id].name, port))
            ports[port] = service_id
        self.cfg["stack_services"] = wanted
        if self._save_cfg is not None:
            self._save_cfg()
        return self.state()

    # -------------------------------------------------------------- state

    def state(self) -> dict:
        selected = self.selected()
        options = [{"id": d.id, "name": d.name, "port": d.port,
                    "included": d.id in selected}
                   for d in self._defs() if d.controllable]
        with self._lock:
            failed = any(s["state"] == "failed" for s in self._steps)
            return {"running": self._running, "action": self._action,
                    "steps": [dict(s) for s in self._steps],
                    "started": self._started, "finished": self._finished,
                    "ok": (None if self._running or not self._steps
                           else not failed),
                    "services": options}

    def _set(self, service_id: str, state: str, message: str = "") -> None:
        with self._lock:
            for step in self._steps:
                if step["id"] == service_id:
                    step["state"] = state
                    step["message"] = message

    # --------------------------------------------------------------- runs

    def run(self, action: str, wait: bool = False) -> dict:
        if action not in ("start", "stop"):
            raise ValueError("action must be start or stop")
        ids = self.selected()
        names = {d.id: d.name for d in self._defs()}
        if action == "stop":
            ids = list(reversed(ids))
        with self._lock:
            if self._running:
                raise StackBusy("already busy: %s everything" % self._action)
            self._running = True
            self._cancel = False
            self._action = action
            self._started = time.time()
            self._finished = None
            self._steps = [{"id": i, "name": names.get(i, i),
                            "state": "pending", "message": ""} for i in ids]
        thread = threading.Thread(target=self._work, args=(action, ids),
                                  name="nex-stack", daemon=True)
        thread.start()
        if wait:
            thread.join()
        return self.state()

    def cancel(self) -> dict:
        """Skip what has not been started yet."""
        with self._lock:
            self._cancel = True
        return self.state()

    def _work(self, action: str, ids: list[str]) -> None:
        try:
            for service_id in ids:
                if self._cancel:
                    self._set(service_id, "skipped", "cancelled")
                    continue
                self._set(service_id, "working")
                try:
                    if action == "start":
                        self._start_one(service_id)
                    else:
                        self._stop_one(service_id)
                except Exception as exc:  # noqa: BLE001 - shown on the step
                    self._set(service_id, "failed", str(exc)[:300])
        finally:
            with self._lock:
                self._running = False
                self._finished = time.time()
                failed = [s["name"] for s in self._steps
                          if s["state"] == "failed"]
            word = "Started" if action == "start" else "Stopped"
            self._note("stack", "%s everything%s" % (
                word, (" - problem with " + ", ".join(failed))
                if failed else ""))

    def _card(self, service_id: str) -> dict | None:
        for card in self.services.list_public().get("services", []):
            if card.get("id") == service_id:
                return card
        return None

    def _start_one(self, service_id: str) -> None:
        result = self._act(service_id, "start")
        already = bool(result.get("already"))
        deadline = time.time() + self._ready_wait_s
        while True:
            card = self._card(service_id) or {}
            state = card.get("state")
            if state == "ready":
                self._set(service_id, "done",
                          "was already running" if already else "running")
                return
            if state in ("crashed", "stopped"):
                self._set(service_id, "failed",
                          result.get("message")
                          or ("it stopped right after starting - open its "
                              "log"))
                return
            if time.time() >= deadline:
                self._set(service_id, "failed",
                          "still not ready after %d s" % self._ready_wait_s)
                return
            elapsed = card.get("state_elapsed_s")
            self._set(service_id, "working",
                      "loading%s" % (" %d s" % elapsed if elapsed else ""))
            time.sleep(self._poll_s)

    def _stop_one(self, service_id: str) -> None:
        result = self._act(service_id, "stop")
        if result.get("ok"):
            self._set(service_id, "done",
                      "stopped" if result.get("was_running")
                      else "was not running")
        else:
            self._set(service_id, "failed", "it is still running")
