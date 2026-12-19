"""SSE helpers for the OpenAI-compatible model server (M19).

Moved out of lmstudio.py when LM Studio was dropped: Basalt (and
llama-server) speak the same OpenAI streaming API, and the job manager
needs the same cancel-aware reading and idle cap as before.
"""

from __future__ import annotations

import json
import time

_STREAM_POLL_S = 0.5     # cancel responsiveness while waiting for data (M11)
_STREAM_IDLE_S = 600.0   # give up after this much upstream silence (M11)


class LmUnreachable(Exception):
    """The model server did not answer (kept name: jobs.py catches it)."""


def parse_upstream_chunk(chunk: dict) -> dict:
    """Extract content/reasoning/usage/finish_reason from one upstream SSE chunk."""
    result = {"c": None, "r": None, "usage": None, "finish_reason": None,
              "timings": None}
    choices = chunk.get("choices") or []
    if choices and isinstance(choices[0], dict):
        delta = choices[0].get("delta") or {}
        content = delta.get("content")
        if isinstance(content, str):
            result["c"] = content
        reasoning = delta.get("reasoning_content")
        if not isinstance(reasoning, str):
            reasoning = delta.get("reasoning")
        if isinstance(reasoning, str):
            result["r"] = reasoning
        finish = choices[0].get("finish_reason")
        if isinstance(finish, str):
            result["finish_reason"] = finish
    usage = chunk.get("usage")
    if isinstance(usage, dict):
        result["usage"] = usage
    timings = chunk.get("timings")
    if isinstance(timings, dict):
        result["timings"] = timings  # llama.cpp timing block (M12)
    return result


def open_sse_stream(req, label: str = "model server"):
    """Open an SSE request with short timeouts, retrying through slow
    connects (e.g. model load) until the idle cap; real errors raise."""
    import urllib.error
    import urllib.request
    try:
        return urllib.request.urlopen(req, timeout=_STREAM_POLL_S)
    except TimeoutError:  # slow connect/headers: retry until the deadline
        deadline = time.time() + _STREAM_IDLE_S
        while True:
            if time.time() > deadline:
                raise LmUnreachable("upstream did not answer in time")
            try:
                return urllib.request.urlopen(req, timeout=_STREAM_POLL_S)
            except TimeoutError:
                continue
            except (OSError, urllib.error.URLError) as exc:
                raise LmUnreachable("%s is not reachable: %s" % (label, exc))
    except (OSError, urllib.error.URLError) as exc:
        raise LmUnreachable("%s is not reachable: %s" % (label, exc))


def stream_sse(resp, should_stop=None):
    """Yield parsed chunks from an open SSE response.

    Polls in short slices instead of blocking on the socket, so a cancel
    is noticed during long waits (e.g. a slow first token) and not only
    between incoming lines (M11). Raises LmUnreachable when the stream
    stays silent past the idle cap. Closes the response when done.
    """
    pending = b""
    last_data = time.time()
    try:
        while True:
            if should_stop is not None and should_stop():
                break
            try:
                blob = resp.read1(4096)
            except TimeoutError:
                if time.time() - last_data > _STREAM_IDLE_S:
                    raise LmUnreachable("upstream went silent for %d s"
                                        % int(_STREAM_IDLE_S))
                continue
            except OSError:
                break
            if not blob:  # EOF
                break
            last_data = time.time()
            pending += blob
            done = False
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                text = line.decode("utf-8", errors="replace").strip()
                if not text.startswith("data:"):
                    continue
                payload = text[5:].strip()
                if payload == "[DONE]":
                    done = True
                    break
                try:
                    chunk = json.loads(payload)
                except json.JSONDecodeError:
                    continue
                yield parse_upstream_chunk(chunk)
            if done:
                break
    finally:
        try:
            resp.close()
        except OSError:
            pass