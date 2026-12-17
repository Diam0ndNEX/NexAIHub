"""Per-client rate limiting for failed token and PIN attempts (M13).

Keys are "<client_ip>:<kind>" with kind "token" or "pin". Every failed
attempt grows that client's cooldown: 1 s, 2 s, 4 s, ... capped at 60 s.
While a client is cooling down, requests that would fail auth (wrong or
missing token, wrong PIN) are answered 429 with the remaining delay in
the "retry_after" field. Any success resets the counter.

Per client (not global) so one spamming device cannot lock out the
others; the PIN itself still rotates on the 10-minute schedule.
"""

from __future__ import annotations

import threading
import time

MAX_DELAY_S = 60.0


class RateLimiter:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._fails: dict[str, int] = {}
        self._until: dict[str, float] = {}

    def blocked_for(self, key: str) -> float:
        """Seconds this client is still cooling down (0 when free)."""
        with self._lock:
            return max(0.0, self._until.get(key, 0.0) - time.time())

    def note_fail(self, key: str) -> float:
        """Record a failure; return the new cooldown in seconds."""
        with self._lock:
            fails = self._fails.get(key, 0) + 1
            self._fails[key] = fails
            delay = min(MAX_DELAY_S, float(2 ** (fails - 1)))
            self._until[key] = time.time() + delay
            return delay

    def reset(self, key: str) -> None:
        with self._lock:
            self._fails.pop(key, None)
            self._until.pop(key, None)