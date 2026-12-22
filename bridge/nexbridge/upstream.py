"""SSE helpers for the OpenAI-compatible model server (M19).

Moved out of lmstudio.py when LM Studio was dropped: Basalt (and
llama-server) speak the same OpenAI streaming API, and the job manager
needs the same cancel-aware reading and idle cap as before.
"""

from __future__ import annotations

import http.client
import json
import queue
import socket
import threading
import time
from urllib.parse import urlsplit

_STREAM_POLL_S = 0.5     # cancel responsiveness while waiting for data (M11)
_STREAM_IDLE_S = 600.0   # give up after this much upstream silence (M11)


class LmUnreachable(Exception):
    """The model server did not answer (kept name: jobs.py catches it)."""


def parse_upstream_chunk(chunk: dict) -> dict:
    """Extract content/reasoning/usage/finish_reason from one upstream SSE chunk."""
    result = {"c": None, "r": None, "usage": None, "finish_reason": None,
              "timings": None, "tools": None}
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
        calls = delta.get("tool_calls")
        if isinstance(calls, list) and calls:
            result["tools"] = [c for c in calls if isinstance(c, dict)]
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


class _SseStream:
    """One streaming request, read on its own thread.

    Before 4.0 the socket had a 0.5 s timeout so a cancel was noticed
    quickly. That had two bad effects: a model that needed longer than
    0.5 s to answer got the same request again and again, and any pause
    longer than 0.5 s in the middle of a reply ended it early (Python
    refuses to read a socket after a timeout). Now the request is sent
    exactly once, a thread does the blocking reads, and the caller polls
    a queue - so cancelling stays quick.
    """

    def __init__(self, req, label: str) -> None:
        self._req = req
        self._label = label
        self._queue: queue.Queue = queue.Queue()
        self._conn = None
        self._closed = False
        threading.Thread(target=self._read, name="nex-upstream",
                         daemon=True).start()

    def _read(self) -> None:
        try:
            parts = urlsplit(self._req.full_url)
            cls = (http.client.HTTPSConnection if parts.scheme == "https"
                   else http.client.HTTPConnection)
            self._conn = cls(parts.netloc, timeout=_STREAM_IDLE_S)
            path = parts.path or "/"
            if parts.query:
                path += "?" + parts.query
            self._conn.request(self._req.get_method(), path,
                               body=self._req.data,
                               headers=dict(self._req.header_items()))
            resp = self._conn.getresponse()
            if resp.status >= 400:
                detail = resp.read(500).decode("utf-8", "replace").strip()
                raise LmUnreachable("%s answered HTTP %d%s" % (
                    self._label, resp.status,
                    (": " + detail) if detail else ""))
            while not self._closed:
                line = resp.readline()
                if not line:
                    break
                self._queue.put(("line", line))
            self._queue.put(("end", None))
        except LmUnreachable as exc:
            self._queue.put(("error", exc))
        except Exception as exc:  # noqa: BLE001 - reported to the caller
            self._queue.put(("error", LmUnreachable(
                "%s is not reachable: %s" % (self._label, exc))))

    def get(self, timeout: float):
        return self._queue.get(timeout=timeout)

    def close(self) -> None:
        """Unblock the reader and drop the connection, which also tells
        the model server to stop generating."""
        self._closed = True
        sock = getattr(self._conn, "sock", None)
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def open_sse_stream(req, label: str = "model server") -> _SseStream:
    """Send one SSE request. Errors surface while reading."""
    return _SseStream(req, label)


def stream_sse(stream, should_stop=None):
    """Yield parsed chunks. Raises LmUnreachable when the server fails or
    stays silent past the idle cap."""
    last_data = time.time()
    try:
        while True:
            if should_stop is not None and should_stop():
                return
            try:
                kind, value = stream.get(_STREAM_POLL_S)
            except queue.Empty:
                if time.time() - last_data > _STREAM_IDLE_S:
                    raise LmUnreachable("the model server went silent for "
                                        "%d s" % int(_STREAM_IDLE_S))
                continue
            if kind == "error":
                raise value
            if kind == "end":
                return
            last_data = time.time()
            text = value.decode("utf-8", errors="replace").strip()
            if not text.startswith("data:"):
                continue
            payload = text[5:].strip()
            if payload == "[DONE]":
                return
            try:
                chunk = json.loads(payload)
            except json.JSONDecodeError:
                continue
            if isinstance(chunk, dict):
                yield parse_upstream_chunk(chunk)
    finally:
        stream.close()
