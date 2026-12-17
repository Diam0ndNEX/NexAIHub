"""Chat jobs: one generation per job, resumable SSE streaming, cancel.

A job runs in the manager's worker thread, independent of any client
connection, so the phone can disconnect and resume with `from`.
"""

from __future__ import annotations

import json
import queue
import threading
import time
import uuid

from .lmstudio import LmUnreachable

_FINISHED = ("done", "error", "cancelled")
_MAX_JOBS = 200
_KEEP_AFTER_FINISH_S = 2 * 3600.0


class Job:
    def __init__(self, job_id: str, model, messages: list, params: dict,
                 conversation_id, message_id) -> None:
        self.id = job_id
        self.state = "queued"
        self.created = time.time()
        self.model = model
        self.messages = messages
        self.params = params or {}
        self.conversation_id = conversation_id
        self.message_id = message_id
        self.deltas: list = []
        self.content = ""
        self.reasoning = ""
        self.stats: dict | None = None
        self.error: str | None = None
        self.finish_reason: str | None = None
        self.usage: dict | None = None
        self.timings: dict | None = None   # llama.cpp "timings" (M12)
        self.cancel_event = threading.Event()
        self.cond = threading.Condition()
        # timing
        self.started_at: float | None = None
        self.first_delta_at: float | None = None
        self.last_delta_at: float | None = None
        self.ttft_ms: float | None = None

    def cancelled(self) -> bool:
        return self.cancel_event.is_set()

    def public(self, truncate_content: int | None = None) -> dict:
        content = self.content
        if truncate_content is not None and len(content) > truncate_content:
            content = content[:truncate_content]
        return {
            "id": self.id,
            "state": self.state,
            "content": content,
            "reasoning": self.reasoning,
            "stats": self.stats,
            "error": self.error,
            "model": self.model,
            "created": self.created,
        }


class JobManager:
    def __init__(self, engine, store=None, keepawake=None) -> None:
        self.engine = engine
        self.store = store            # optional: persist finished jobs
        self.keepawake = keepawake    # optional: force awake while running
        self._jobs: dict = {}
        self._order: list = []          # job ids, oldest first
        self._lock = threading.Lock()
        self._queue: queue.Queue = queue.Queue()
        self._worker = threading.Thread(target=self._work, name="nex-jobs", daemon=True)
        self._worker.start()

    # ------------------------------------------------------------------ API

    def submit(self, model, messages: list, params: dict,
               conversation_id=None, message_id=None) -> Job:
        job = Job(str(uuid.uuid4()), model, messages, params,
                  conversation_id, message_id)
        with self._lock:
            self._jobs[job.id] = job
            self._order.append(job.id)
            self._prune()
        self._queue.put(job)
        return job

    def get(self, job_id: str) -> Job | None:
        with self._lock:
            return self._jobs.get(job_id)

    def recent(self, limit: int = 50) -> list:
        with self._lock:
            ids = self._order[-limit:]
            return [self._jobs[i].public(truncate_content=200)
                    for i in ids if i in self._jobs]

    def running_count(self) -> int:
        with self._lock:
            return sum(1 for i in self._order
                       if i in self._jobs and self._jobs[i].state in ("queued", "running"))

    def cancel(self, job_id: str) -> bool:
        job = self.get(job_id)
        if job is None:
            return False
        if job.state in _FINISHED:
            return job.state == "cancelled"
        job.cancel_event.set()
        return True

    def _prune(self) -> None:
        now = time.time()
        keep = []
        for i in self._order:
            job = self._jobs.get(i)
            if job is None:
                continue
            if job.state in _FINISHED and now - job.created >= _KEEP_AFTER_FINISH_S:
                continue
            keep.append(i)
        if len(keep) > _MAX_JOBS:
            for i in list(keep):
                if len(keep) <= _MAX_JOBS:
                    break
                if self._jobs[i].state in _FINISHED:
                    keep.remove(i)
        for i in self._order:
            if i not in keep:
                self._jobs.pop(i, None)
        self._order = keep

    # ---------------------------------------------------------------- worker

    def _work(self) -> None:
        while True:
            job = self._queue.get()
            if job.cancelled():
                self._finish(job, "cancelled")
                continue
            self._run(job)

    def _run(self, job: Job) -> None:
        with job.cond:
            job.state = "running"
            job.started_at = time.time()
        if self.keepawake is not None:
            self.keepawake.force_active(True)
        try:
            for chunk in self.engine.chat_stream(job.model, job.messages,
                                                 job.params,
                                                 should_stop=job.cancelled):
                if job.cancelled():
                    break
                self._absorb(job, chunk)
        except LmUnreachable as exc:
            self._fail(job, str(exc))
            return
        except Exception as exc:  # noqa: BLE001 - job must not kill the worker
            self._fail(job, "internal error: %s" % exc)
            return
        self._finish(job, "cancelled" if job.cancelled() else "done")

    def _absorb(self, job: Job, chunk: dict) -> None:
        content = chunk.get("c") or ""
        reasoning = chunk.get("r") or ""
        with job.cond:
            if chunk.get("usage"):
                job.usage = chunk["usage"]
            if chunk.get("timings"):
                job.timings = chunk["timings"]
            if chunk.get("finish_reason"):
                job.finish_reason = chunk["finish_reason"]
            if content or reasoning:
                now = time.time()
                if job.first_delta_at is None:
                    job.first_delta_at = now
                    if job.started_at is not None:
                        job.ttft_ms = (now - job.started_at) * 1000.0
                job.last_delta_at = now
                job.deltas.append({"i": len(job.deltas), "c": content, "r": reasoning})
                job.content += content
                job.reasoning += reasoning
                job.cond.notify_all()

    def _fail(self, job: Job, message: str) -> None:
        with job.cond:
            job.state = "error"
            job.error = message
            job.stats = self._final_stats(job)
            job.cond.notify_all()
        # Mirror _finish: release keep-awake when nothing is left running.
        if self.keepawake is not None and self.running_count() == 0:
            self.keepawake.force_active(False)

    def _finish(self, job: Job, state: str) -> None:
        with job.cond:
            job.state = state
            job.stats = self._final_stats(job)
            job.cond.notify_all()
        if self.keepawake is not None and self.running_count() == 0:
            self.keepawake.force_active(False)
        if self.store is not None and job.conversation_id and job.message_id:
            try:
                self.store.set_message_stats(job.conversation_id, job.message_id,
                                             job.stats, job.content, job.model)
            except OSError:
                pass

    # ----------------------------------------------------------------- stats

    def _token_count(self, job: Job) -> tuple:
        usage = job.usage or {}
        if usage.get("completion_tokens") is not None:
            return int(usage["completion_tokens"]), False
        return len(job.deltas), True

    def _speed(self, job: Job) -> float:
        # llama.cpp reports its own decode speed in "timings" (M12);
        # prefer it over the wall-clock estimate.
        timings = job.timings or {}
        pps = timings.get("predicted_per_second")
        if isinstance(pps, (int, float)) and pps > 0:
            return round(float(pps), 1)
        if job.first_delta_at is None or job.last_delta_at is None:
            return 0.0
        tokens, _ = self._token_count(job)
        span = job.last_delta_at - job.first_delta_at
        if span <= 0:
            return float(tokens)
        return round(tokens / span, 1)

    def _final_stats(self, job: Job) -> dict:
        tokens, estimated = self._token_count(job)
        usage = job.usage or {}
        total_ms = 0.0
        if job.started_at is not None:
            end = job.last_delta_at or time.time()
            total_ms = (end - job.started_at) * 1000.0
        return {
            "prompt_tokens": usage.get("prompt_tokens"),
            "completion_tokens": usage.get("completion_tokens"),
            "ttft_ms": round(job.ttft_ms, 1) if job.ttft_ms is not None else None,
            "tokens_per_s": self._speed(job),
            "total_ms": round(total_ms, 1),
            "tokens_estimated": estimated,
        }

    def _live_stats(self, job: Job) -> dict:
        tokens, _ = self._token_count(job)
        elapsed_ms = 0.0
        if job.started_at is not None:
            elapsed_ms = (time.time() - job.started_at) * 1000.0
        return {
            "ttft_ms": round(job.ttft_ms, 1) if job.ttft_ms is not None else None,
            "tokens": tokens,
            "tokens_per_s": self._speed(job),
            "elapsed_ms": round(elapsed_ms, 1),
        }

    # ----------------------------------------------------------- SSE stream

    def stream(self, job_id: str, from_i: int = 0):
        """Generator of SSE text chunks for one job, resumable at any offset."""
        job = self.get(job_id)
        if job is None:
            yield _sse("error", {"message": "job not found"})
            return
        cursor = max(0, int(from_i))
        last_stats = 0.0
        last_ping = time.time()
        while True:
            events: list = []
            terminal = False
            with job.cond:
                while cursor < len(job.deltas):
                    delta = job.deltas[cursor]
                    cursor += 1
                    events.append(("delta", delta))
                terminal = job.state in _FINISHED
                now = time.time()
                if not terminal:
                    if job.state == "running" and now - last_stats >= 1.0:
                        events.append(("stats", self._live_stats(job)))
                        last_stats = now
                    if not events and now - last_ping >= 15.0:
                        events.append(("ping", None))
                        last_ping = now
                    if not events:
                        job.cond.wait(0.25)
            for kind, data in events:
                if kind == "ping":
                    yield ": ping\n\n"
                else:
                    yield _sse(kind, data)
            if terminal:
                if job.state == "error":
                    yield _sse("error", {"message": job.error or "unknown error"})
                else:
                    yield _sse("done", {"state": job.state,
                                        "finish_reason": job.finish_reason,
                                        "stats": job.stats})
                return


def _sse(event: str, data) -> str:
    return "event: %s\ndata: %s\n\n" % (event, json.dumps(data, ensure_ascii=False))