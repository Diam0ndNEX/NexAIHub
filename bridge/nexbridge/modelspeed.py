"""Model speed: Basalt's own numbers, from its log OR its /metrics (M21).

M19 read the speed out of Basalt's log file (lines containing "done"
carry ``pp=...t/s`` prompt reading, ``tg=...t/s`` generation and
``acc=..%`` drafts accepted). That only worked when the BRIDGE started
Basalt: the owner's own "Start Basalt.bat" does not redirect anything,
so the log file never existed and the Stats screen stayed empty.

M21 bug 8: Basalt serves a JSON stats endpoint on the same port
(``GET http://127.0.0.1:8080/metrics``) whether the bridge or the
owner started it. The monitor now polls that first and derives the
same {pp_tps, tg_tps, acc_pct} history from it:

- generation speed   = the request's own ``decode_tok_s``
- prompt speed       = (prompt_tokens - reused) / prompt_ms  — the
                       tokens actually read from disk; a fully cached
                       prompt has nothing to read, so pp stays None
- drafts accepted    = drafts_accepted / drafts_offered

Finished requests are tracked by their id so nothing is recorded twice.
When /metrics does not answer (an older Basalt, or another model
server), the log-file tail stays as the fallback — exactly the old
behaviour.
"""

from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from collections import deque

_POLL_S = 2.0
_KEEP = 500             # requests, also across a restart
_METRICS_TIMEOUT_S = 1.5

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


def parse_metrics_requests(payload: dict, seen: set) -> list[dict]:
    """Basalt's GET /metrics -> speed entries for finished requests the
    monitor has not seen yet (M21 bug 8).

    ``seen`` is mutated: every recorded request id is added, so a poll
    never records the same finished request twice. Entries without any
    speed information (prompt-only requests) are skipped without being
    marked seen — they may carry numbers on a later poll.
    """
    entries: list[dict] = []
    requests = payload.get("requests")
    if not isinstance(requests, list):
        return entries
    for req in requests:
        if not isinstance(req, dict):
            continue
        rid = str(req.get("id") or "")
        # Numbers can start again when Basalt restarts, times don't.
        if rid and isinstance(req.get("time"), (int, float)) \
                and req["time"] >= 1_000_000_000:
            rid = "%s@%d" % (rid, req["time"])
        if rid and rid in seen:
            continue
        decode = req.get("decode_tok_s")
        output = req.get("output_tokens") or 0
        prompt = req.get("prompt_tokens") or 0
        reused = req.get("reused") or 0
        prompt_ms = req.get("prompt_ms") or 0
        offered = req.get("drafts_offered") or 0
        accepted = req.get("drafts_accepted") or 0
        if not decode and not output:
            continue  # nothing finished generating yet
        # Prompt reading speed: only the tokens NOT served from the
        # prefix cache are actually read; a fully reused prompt read
        # nothing, so its pp stays None.
        pp_tps = None
        fresh = prompt - (reused if isinstance(reused, (int, float)) else 0)
        if fresh > 0 and isinstance(prompt_ms, (int, float)) and prompt_ms > 0:
            pp_tps = round(fresh / (prompt_ms / 1000.0), 1)
        acc_pct = None
        if offered and accepted is not None:
            try:
                acc_pct = round(100.0 * float(accepted) / float(offered), 1)
            except (TypeError, ValueError, ZeroDivisionError):
                acc_pct = None
        # Basalt stamps finished requests with epoch seconds; anything
        # else falls back to "now" (honest enough for a chart).
        when = req.get("time")
        if not isinstance(when, (int, float)) or when < 1_000_000_000:
            when = time.time()
        entries.append({"t": float(when),
                        "pp_tps": pp_tps,
                        "tg_tps": round(float(decode), 1) if decode else None,
                        "acc_pct": acc_pct,
                        "prompt_tokens": int(prompt),
                        "output_tokens": int(output),
                        "request_id": rid or None})
        if rid:
            seen.add(rid)
    return entries


class SpeedMonitor:
    """Background poll of Basalt's /metrics with a log-file tail as
    fallback; thread-safe accessors."""

    def __init__(self, path_provider, poll_s: float = _POLL_S,
                 keep: int = _KEEP,
                 metrics_url_provider=None, on_entries=None,
                 path: str | None = None) -> None:
        self._path = path               # where the history is kept
        self._on_entries = on_entries   # callable(list) for new requests
        self._path_provider = path_provider   # callable -> str | None
        self._metrics_url_provider = metrics_url_provider  # callable -> str | None
        self._poll_s = poll_s
        self._lock = threading.Lock()
        self._history: deque = deque(maxlen=keep)
        self._pos = 0
        # Finished-request ids already recorded (bounded).
        self._seen_ids: deque = deque(maxlen=1000)
        self._seen_set: set = set()
        self._load()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop,
                                        name="nex-modelspeed", daemon=True)

    def _load(self) -> None:
        if not self._path:
            return
        try:
            with open(self._path, "r", encoding="utf-8") as handle:
                saved = json.load(handle)
        except (OSError, ValueError):
            return
        for entry in saved if isinstance(saved, list) else []:
            if isinstance(entry, dict) \
                    and isinstance(entry.get("t"), (int, float)):
                self._history.append(entry)
                if entry.get("request_id"):
                    self._seen_ids.append(entry["request_id"])
                    self._seen_set.add(entry["request_id"])

    def _save(self) -> None:
        if not self._path:
            return
        with self._lock:
            entries = list(self._history)
        try:
            with open(self._path + ".tmp", "w", encoding="utf-8") as handle:
                json.dump(entries, handle)
            os.replace(self._path + ".tmp", self._path)
        except OSError:
            pass

    def start(self) -> None:
        self._read_log(initial=True)  # parse whatever is already in the log
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()

    def _loop(self) -> None:
        while not self._stop.wait(self._poll_s):
            try:
                if not self._poll_metrics():
                    self._read_log()
            except Exception:
                pass  # a broken endpoint must not kill the monitor

    # ------------------------------------------------------------ metrics

    def _poll_metrics(self) -> bool:
        """True when /metrics answered (the log tail is then skipped)."""
        url = None
        try:
            url = self._metrics_url_provider() if self._metrics_url_provider else None
        except Exception:
            url = None
        if not url:
            return False
        try:
            request = urllib.request.Request(url,
                                             headers={"Accept": "application/json"})
            with urllib.request.urlopen(request,
                                        timeout=_METRICS_TIMEOUT_S) as response:
                payload = json.loads(response.read().decode("utf-8", "replace"))
        except (OSError, ValueError, urllib.error.URLError):
            return False
        if not isinstance(payload, dict):
            return False
        with self._lock:
            if len(self._seen_ids) == self._seen_ids.maxlen:
                self._seen_set.discard(self._seen_ids[0])
            entries = parse_metrics_requests(payload, self._seen_set)
            for entry in entries:
                rid = entry.get("request_id")
                if rid:
                    self._seen_ids.append(rid)
            if entries:
                self._history.extend(entries)
        if entries:
            self._save()
        if entries and self._on_entries is not None:
            self._on_entries(entries)
        return True

    # ---------------------------------------------------------------- log

    def _read_log(self, initial: bool = False) -> None:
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

    # ---------------------------------------------------------- accessors

    def latest(self) -> dict | None:
        with self._lock:
            return dict(self._history[-1]) if self._history else None

    def history(self, limit: int = 30) -> list:
        with self._lock:
            return [dict(item) for item in list(self._history)[-limit:]]