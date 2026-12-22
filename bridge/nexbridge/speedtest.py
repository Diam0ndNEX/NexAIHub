"""Speed test + slowdown watch (M21 phase 3).

One standard prompt goes to the model server; the bridge measures
prompt reading (time to first token) and generation speed, keeps a
history, and warns when the generation speed drops clearly below the
usual value — the model has had slowdowns after a day or more of
uptime, and a Basalt restart usually fixes it.

Measurement sources, in order of trust:

1. Basalt's own ``/metrics`` JSON (same endpoint as the model-speed
   card, M21 bug 8): the request finished after the test started
   carries ``prompt_ms`` and ``decode_tok_s`` — the server's own
   numbers, independent of how Basalt was started.
2. Wall-clock from the SSE stream: time to first token ~ prompt
   reading, tokens/span ~ generation speed.

History is persisted to ``speedtests.json`` next to the config.
"""

from __future__ import annotations

import json
import os
import statistics
import threading
import time

_MAX_HISTORY = 100
_BASELINE_WINDOW = 10        # runs compared for the "usual" speed
_MIN_BASELINE_RUNS = 3
_SLOWDOWN_RATIO = 0.7        # warn below 70% of the usual speed
_PROMPT = ("Name the capital of France, then the capital of Japan. "
           "One short sentence each.")
_MAX_TOKENS = 96


def median_tps(entries: list) -> float | None:
    """Median generation speed of successful entries (None = unknown)."""
    values = [e["gen_tps"] for e in entries
              if isinstance(e.get("gen_tps"), (int, float))
              and e["gen_tps"] > 0]
    if len(values) < _MIN_BASELINE_RUNS:
        return None
    return statistics.median(values[-_BASELINE_WINDOW:])


def slowdown(latest_tps: float | None, baseline_tps: float | None) -> dict | None:
    """None = fine, otherwise a plain-word warning about the drop."""
    if (latest_tps is None or baseline_tps is None
            or baseline_tps <= 0 or latest_tps <= 0):
        return None
    ratio = latest_tps / baseline_tps
    if ratio >= _SLOWDOWN_RATIO:
        return None
    return {
        "ratio": round(ratio, 2),
        "latest_tps": round(latest_tps, 1),
        "baseline_tps": round(baseline_tps, 1),
        "message": ("Generation speed is %d%% of its usual value "
                    "(%.0f vs %.0f tok/s). After a day or more of "
                    "uptime this usually means a Basalt restart is "
                    "due." % (round(ratio * 100), latest_tps,
                              baseline_tps)),
        "suggest_restart": True,
    }


def parse_hhmm(text: str) -> tuple[int, int] | None:
    """\"09:30\" -> (9, 30); None when it does not parse."""
    try:
        hour_text, minute_text = str(text).strip().split(":")
        hour = int(hour_text)
        minute = int(minute_text)
    except (ValueError, AttributeError):
        return None
    if 0 <= hour <= 23 and 0 <= minute <= 59:
        return (hour, minute)
    return None


class SpeedTester:
    """Runs the standard prompt, records history, watches for slowdowns.

    ``engine`` speaks the M19 engine interface (chat_stream).
    ``metrics_url_provider`` returns Basalt's /metrics URL or None.
    ``path`` is the speedtests.json file. ``hub``/``ntfy`` are optional
    alert sinks. ``cfg`` is the live config dict (daily schedule keys).
    """

    def __init__(self, engine, cfg: dict, path: str,
                 metrics_url_provider=None, hub=None, ntfy=None,
                 printer=None) -> None:
        self.engine = engine
        self.cfg = cfg
        self.path = path
        self._metrics_url = metrics_url_provider
        self.hub = hub
        self.ntfy = ntfy
        self._print = printer or (lambda line: None)
        self._lock = threading.Lock()
        self._running = False
        self._result: dict | None = None
        self._error: str | None = None
        self._history: list = self._load()
        # Remembered on disk: a bridge restart after the daily time must
        # not run the test a second time.
        self._last_daily: str = self._load_last_daily()
        self._timer: threading.Thread | None = None

    # ------------------------------------------------------------ history

    def _load(self) -> list:
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
            items = data.get("history") if isinstance(data, dict) else data
            return items if isinstance(items, list) else []
        except (OSError, ValueError):
            return []

    def _load_last_daily(self) -> str:
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
            return str(data.get("last_daily") or "") \
                if isinstance(data, dict) else ""
        except (OSError, ValueError):
            return ""

    def _save(self) -> None:
        try:
            directory = os.path.dirname(self.path) or "."
            tmp = self.path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as handle:
                json.dump({"history": self._history[-_MAX_HISTORY:],
                           "last_daily": self._last_daily},
                          handle, indent=1, ensure_ascii=False)
            os.replace(tmp, self.path)
        except OSError:
            pass

    # --------------------------------------------------------------- state

    def state(self) -> dict:
        with self._lock:
            running = self._running
            result = self._result
            error = self._error
        earlier = [e for e in self._history if e is not result]
        baseline = median_tps(earlier) or median_tps(self._history)
        latest_tps = None
        if isinstance(result, dict):
            latest_tps = result.get("gen_tps")
        return {
            "running": running,
            "latest": result,
            "error": error,
            "history": self._history[-_MAX_HISTORY:],
            "baseline_tps": round(baseline, 1) if baseline else None,
            "baseline_runs": min(len(self._history), _BASELINE_WINDOW),
            "slowdown": slowdown(latest_tps, baseline) if result else None,
            "prompt": _PROMPT,
            "max_tokens": _MAX_TOKENS,
            "daily": {"enabled": bool(self.cfg.get("speedtest_daily")),
                      "at": str(self.cfg.get("speedtest_daily_at") or "")},
        }

    # ------------------------------------------------------------ running

    def start(self, prompt: str | None = None,
              max_tokens: int = _MAX_TOKENS) -> bool:
        """Start a test in the background. False when one is running."""
        with self._lock:
            if self._running:
                return False
            self._running = True
            self._result = None
            self._error = None
        thread = threading.Thread(
            target=self._run_guarded,
            kwargs={"prompt": prompt, "max_tokens": max_tokens},
            name="nex-speedtest", daemon=True)
        thread.start()
        return True

    def _run_guarded(self, prompt: str | None = None,
                     max_tokens: int = _MAX_TOKENS) -> None:
        try:
            self.run(prompt, max_tokens)
        except Exception as exc:  # noqa: BLE001 - never kill the thread
            with self._lock:
                self._error = "internal error: %s" % exc
        finally:
            with self._lock:
                self._running = False

    def run(self, prompt: str | None = None,
            max_tokens: int = _MAX_TOKENS) -> dict:
        """Synchronous measurement (used by tests and the timer)."""
        started = time.time()
        model = "default"
        try:
            model = self.engine.default_model()
        except Exception:  # noqa: BLE001
            pass
        messages = [{"role": "user",
                     "content": prompt or _PROMPT}]
        params = {"max_tokens": max_tokens, "temperature": 0.0}
        started_at = time.time()
        first_delta_at: float | None = None
        last_delta_at: float | None = None
        chunks = 0
        usage: dict = {}
        timings: dict = {}
        try:
            for chunk in self.engine.chat_stream(model, messages, params):
                if chunk.get("usage"):
                    usage = chunk["usage"]
                if chunk.get("timings"):
                    timings = chunk["timings"]
                if chunk.get("c") or chunk.get("r"):
                    now = time.time()
                    if first_delta_at is None:
                        first_delta_at = now
                    last_delta_at = now
                    chunks += 1
        except Exception as exc:  # noqa: BLE001
            with self._lock:
                self._result = None
                self._error = str(exc)
            return {"t": started, "ok": False, "error": str(exc)}

        # Wall-clock numbers (fallback + cross-check).
        ttft_ms = ((first_delta_at - started_at) * 1000.0
                   if first_delta_at is not None else None)
        gen_tps = None
        pps = timings.get("predicted_per_second")
        if isinstance(pps, (int, float)) and pps > 0:
            gen_tps = float(pps)
        elif first_delta_at and last_delta_at and last_delta_at > first_delta_at:
            gen_tps = chunks / (last_delta_at - first_delta_at)
        prompt_tokens = usage.get("prompt_tokens")
        completion_tokens = usage.get("completion_tokens")
        if completion_tokens is None:
            completion_tokens = chunks

        # Basalt's own numbers win when the /metrics request matches.
        source = "wall"
        prompt_tps = None
        if prompt_tokens and ttft_ms and ttft_ms > 0:
            prompt_tps = prompt_tokens / (ttft_ms / 1000.0)
        metrics = self._read_metrics(started - 5.0)
        if metrics:
            prompt_ms = metrics.get("prompt_ms")
            decode = metrics.get("decode_tok_s")
            if isinstance(prompt_ms, (int, float)) and prompt_ms > 0 \
                    and metrics.get("prompt_tokens"):
                prompt_tps = metrics["prompt_tokens"] / (prompt_ms / 1000.0)
                source = "metrics"
            if isinstance(decode, (int, float)) and decode > 0:
                gen_tps = float(decode)
                source = "metrics"

        entry = {
            "t": started,
            "ok": True,
            "model": model,
            "ttft_ms": round(ttft_ms, 1) if ttft_ms is not None else None,
            "prompt_tps": round(prompt_tps, 1) if prompt_tps else None,
            "gen_tps": round(gen_tps, 1) if gen_tps else None,
            "prompt_tokens": prompt_tokens,
            "completion_tokens": completion_tokens,
            "source": source,
            "prompt": (prompt or _PROMPT)[:200],
        }
        with self._lock:
            self._history.append(entry)
            self._history = self._history[-_MAX_HISTORY:]
            self._result = entry
            self._error = None
        self._save()
        self._print("[speedtest] gen %.1f tok/s (%s)"
                    % (entry["gen_tps"] or 0.0, source))
        # Slowdown watch: alert once per clear drop.
        baseline = median_tps(self._history[:-1])
        warn = slowdown(entry["gen_tps"], baseline)
        if warn and self.ntfy is not None:
            self.ntfy.send("NexCore: model is slowing down",
                           warn["message"], priority="high",
                           tags="turtle,warning")
        return entry

    def _read_metrics(self, since: float) -> dict | None:
        """The /metrics request finished after ``since``, if any."""
        url = self._metrics_url() if self._metrics_url else None
        if not url:
            return None
        import urllib.request
        try:
            req = urllib.request.Request(url,
                                         headers={"Accept": "application/json"})
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                data = json.loads(resp.read().decode("utf-8"))
        except (OSError, ValueError):
            return None
        requests = data.get("requests") if isinstance(data, dict) else None
        if not isinstance(requests, list):
            return None
        candidates = [r for r in requests
                      if isinstance(r, dict)
                      and isinstance(r.get("time"), (int, float))
                      and r["time"] >= since]
        if not candidates:
            return None
        return max(candidates, key=lambda r: r["time"])

    # ------------------------------------------------------- daily timer

    def start_timer(self) -> None:
        self._timer = threading.Thread(target=self._timer_loop,
                                       name="nex-speedtest-daily",
                                       daemon=True)
        self._timer.start()

    def _timer_loop(self) -> None:
        while True:
            time.sleep(60)
            try:
                if not self.cfg.get("speedtest_daily"):
                    continue
                parsed = parse_hhmm(
                    str(self.cfg.get("speedtest_daily_at") or ""))
                if parsed is None:
                    continue
                now = time.localtime()
                today = time.strftime("%Y-%m-%d", now)
                if (now.tm_hour, now.tm_min) >= parsed \
                        and self._last_daily != today:
                    self._last_daily = today
                    self._save()
                    if not self._running:
                        self._print("[speedtest] daily run")
                        self._run_guarded()
            except Exception:  # noqa: BLE001 - the timer must survive
                pass