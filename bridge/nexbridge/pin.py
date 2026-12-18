"""Pairing PIN with a console box, 10-minute rotation, 5 wrong tries -> 60 s lock."""

from __future__ import annotations

import secrets
import threading
import time


def _box(lines: list) -> str:
    width = max(len(line) for line in lines) + 4
    out = ["+" + "-" * width + "+"]
    for line in lines:
        out.append("|" + (" " * ((width - len(line)) // 2)) + line +
                    (" " * (width - len(line) - (width - len(line)) // 2)) + "|")
    out.append("+" + "-" * width + "+")
    return "\n".join(out)


class PinManager:
    def __init__(self, printer=print) -> None:
        # RLock: check() may call rotate() while holding the lock.
        self._lock = threading.RLock()
        self._pin: str | None = None
        self._expires_at: float = 0.0
        self._wrong = 0
        self._locked_until: float = 0.0
        self._printer = printer
        self.rotate()

    def rotate(self) -> str:
        with self._lock:
            self._pin = "%06d" % secrets.randbelow(1_000_000)
            self._expires_at = time.time() + 600
            self._wrong = 0
        self._printer(_box(["Nex Bridge pairing PIN", "", self._pin, ""]))
        return self._pin

    def maybe_rotate(self) -> None:
        """Rotate on the 10-minute schedule (call from a timer or each request)."""
        with self._lock:
            if self._pin is not None and time.time() >= self._expires_at:
                self.rotate()

    def check(self, pin: str) -> str:
        """Return "" on success, or "wrong" / "locked" / "rotated"."""
        with self._lock:
            now = time.time()
            if now < self._locked_until:
                return "locked"
            if self._pin is None or now >= self._expires_at:
                self.rotate()
            if (pin or "").strip() != self._pin:
                self._wrong += 1
                if self._wrong >= 5:
                    self._locked_until = now + 60
                    self.rotate()  # M17: print a fresh box for the log
                    return "rotated"
                return "wrong"
            return ""

    def locked_remaining(self) -> float:
        with self._lock:
            return max(0.0, self._locked_until - time.time())

    @property
    def pin(self) -> str:
        with self._lock:
            return self._pin or ""