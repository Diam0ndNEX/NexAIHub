"""Keep the machine awake while the app is active. Windows: SetThreadExecutionState."""

from __future__ import annotations

import ctypes
import os
import threading
import time

_ES_CONTINUOUS = 0x80000000
_ES_SYSTEM_REQUIRED = 0x00000001


class KeepAwake:
    """Active when a job runs OR (enabled and a client request within 120 s)."""

    def __init__(self, config) -> None:
        self._config = config          # callable -> bool (enabled flag)
        self._last_seen: float = 0.0
        self._job_active: bool = False
        self._active: bool = False
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._wake = threading.Event()
        self._thread = threading.Thread(target=self._loop, name="nex-keepawake",
                                        daemon=True)

    def touch(self) -> None:
        """Record a client request."""
        with self._lock:
            self._last_seen = time.time()

    def set_enabled(self, enabled: bool) -> None:
        self._config(enabled)
        self._wake.set()

    def enabled(self) -> bool:
        return bool(self._config(None))

    def force_active(self, active: bool) -> None:
        """Job-driven activation, independent of the client-touch rule."""
        with self._lock:
            self._job_active = active
            self._active = self._wanted()
        self._wake.set()

    def _wanted(self) -> bool:
        """A running job always counts; a recent client only counts
        while the owner's switch is on."""
        if self._job_active:
            return True
        return self.enabled() and (time.time() - self._last_seen) < 120.0

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._wake.set()

    def is_active(self) -> bool:
        with self._lock:
            return self._active

    def tick(self) -> bool:
        with self._lock:
            self._active = self._wanted()
            return self._active

    def _loop(self) -> None:
        # SetThreadExecutionState belongs to the calling thread, so only
        # this thread ever calls it. Before 4.0 the chat worker set it on
        # its own thread and nothing could clear it again.
        while not self._stop.is_set():
            self._apply(self.tick())
            self._wake.wait(15)
            self._wake.clear()
        self._apply(False)

    def _apply(self, active: bool) -> None:
        if os.name != "nt":
            return
        try:
            if active:
                ctypes.windll.kernel32.SetThreadExecutionState(
                    _ES_CONTINUOUS | _ES_SYSTEM_REQUIRED)
            else:
                ctypes.windll.kernel32.SetThreadExecutionState(_ES_CONTINUOUS)
        except OSError:
            pass