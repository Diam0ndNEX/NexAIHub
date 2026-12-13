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
        self._thread = threading.Thread(target=self._loop, name="nex-keepawake",
                                        daemon=True)

    def touch(self) -> None:
        """Record a client request."""
        with self._lock:
            self._last_seen = time.time()

    def set_enabled(self, enabled: bool) -> None:
        self._config(enabled)

    def enabled(self) -> bool:
        return bool(self._config(None))

    def force_active(self, active: bool) -> None:
        """Job-driven activation, independent of the client-touch rule."""
        with self._lock:
            self._job_active = active
            if active:
                self._active = True
            elif (time.time() - self._last_seen) >= 120.0:
                self._active = False
            self._apply(self._active)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def is_active(self) -> bool:
        with self._lock:
            return self._active

    def _loop(self) -> None:
        while not self._stop.wait(30):
            now = time.time()
            client_active = (now - self._last_seen) < 120.0
            with self._lock:
                if client_active and not self._job_active:
                    self._active = True
                elif not client_active and not self._job_active:
                    self._active = False
                self._apply(self._active)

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