"""Model speed from the Basalt log (M19).

Basalt writes a line per finished generation; lines containing "done"
carry ``pp=...t/s`` (prompt reading), ``tg=...t/s`` (generation) and
``acc=..%`` (drafts accepted). This module tails that log file and
keeps the latest values plus a small history for the Stats screen.
"""

from __future__ import annotations

import os
import re
import threading
import time
from collections import deque

_POLL_S = 2.0
_KEEP = 30

_PP_RE = re.compile(r"pp=([0-9]+(?:\.[0-9]+)?)\s*t/s", re.IGNORECASE)
_TG_RE = re.compile(r"tg=([0-9]+(?:\.[0-9]+)?)\s*t/s", re.IGNORECASE)
_ACC_RE = re.compile(r"acc=([0-9]+(?:\.[0-9]+)?)\s*%", re.IGNORECASE)


def parse_speed_line(line: str) -> dict | None:
    """One Basalt "done" line -> {"pp_tps","tg_tps","acc_pct"} or None.

    Missing pieces stay None; a line without "done" or without any of
    the three values returns None.
    """
    if "done" not in line.lower():
        return None
    pp = _PP_RE.search(line)
    tg = _TG_RE.search(line)
    acc = _ACC_RE.search(line)
    if not (pp or tg or acc):
        return None
    def _num(match):
        return float(match.group(1)) if match else None
    return {"pp_tps": _num(pp), "tg_tps": _num(tg), "acc_pct": _num(acc)}


class SpeedMonitor:
    """Background tail of the model server log; thread-safe accessors."""

    def __init__(self, path_provider, poll_s: float = _POLL_S,
                 keep: int = _KEEP) -> None:
        self._path_provider = path_provider   # callable -> str | None
        self._poll_s = poll_s
        self._lock = threading.Lock()
        self._history: deque = deque(maxlen=keep)
        self._pos = 0
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop,
                                        name="nex-modelspeed", daemon=True)

    def start(self) -> None:
        self._read_once(initial=True)  # parse whatever is already in the log
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def _loop(self) -> None:
        while not self._stop.wait(self._poll_s):
            try:
                self._read_once()
            except Exception:
                pass  # a broken log file must not kill the monitor

    def _read_once(self, initial: bool = False) -> None:
        path = None
        try:
            path = self._path_provider()
        except Exception:
            path = None
        if not path:
            self._pos = 0
            return
        try:
            size = os.path.getsize(path)
        except OSError:
            self._pos = 0
            return
        if size < self._pos:
            self._pos = 0  # the log was truncated or rotated
        if size == self._pos and not initial:
            return
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                if self._pos:
                    fh.seek(self._pos)
                data = fh.read()
        except OSError:
            return
        self._pos = size
        now = time.time()
        entries = []
        for line in data.splitlines():
            parsed = parse_speed_line(line)
            if parsed:
                entries.append({"t": now, **parsed})
        if entries:
            with self._lock:
                self._history.extend(entries)

    def latest(self) -> dict | None:
        with self._lock:
            return dict(self._history[-1]) if self._history else None

    def history(self) -> list:
        with self._lock:
            return [dict(item) for item in self._history]