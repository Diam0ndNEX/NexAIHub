"""Chat jobs: one generation per job, resumable SSE streaming, cancel.

A job runs in its own thread, independent of any client connection, so the
phone can disconnect and resume with `from`. Only one of them uses the model
at a time.

With tools (4.3) one reply is several rounds: the model asks for a tool, the
bridge does it and answers, until the model is done. What happened travels in
the same numbered stream as the text, as `e` (one step, updated by id).
"""

from __future__ import annotations

import json
import queue
import threading
import time
import uuid

from .upstream import LmUnreachable

_FINISHED = ("done", "error", "cancelled")
_MAX_JOBS = 200
_KEEP_AFTER_FINISH_S = 2 * 3600.0
_MAX_ROUNDS = 24                # tool rounds in one reply
_ANSWER_WAIT_S = 3600.0         # how long a script waits for the owner
_MAX_SAME = 3                   # the same failing call, or a cut-off one


class _Step:
    """One line of what the model did, as the phone shows it."""

    def __init__(self, manager: "JobManager", job: "Job", **fields) -> None:
        self._manager = manager
        self._job = job
        self.fields = {"id": uuid.uuid4().hex[:12], **fields}
        manager._emit(job, self.fields)

    def __call__(self, **changes) -> None:
        self.fields.update(changes)
        self._manager._emit(self._job, self.fields)

    def new(self, **fields) -> None:
        _Step(self._manager, self._job, **fields)


class Job:
    def __init__(self, job_id: str, model, messages: list, params: dict,
                 conversation_id, message_id, tools=None) -> None:
        self.id = job_id
        self.tools = tools            # ChatTools, or None for plain text
        self.answers: dict = {}       # step id -> allow | always | deny
        self.waiting: str | None = None
        self.written = 0              # tokens of finished rounds
        self.busy_s = 0.0             # their writing time
        self.call_chunks = 0
        self.state = "queued"
        self.created = time.time()
        self.model = model
        self.messages = messages
        self.pictures = 0             # how many the question carries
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
        self.on_waiting = None        # optional: a script needs the owner
        self._jobs: dict = {}
        self._order: list = []          # job ids, oldest first
        self._lock = threading.Lock()
        self._queue: queue.Queue = queue.Queue()
        self._model = threading.Lock()
        self._worker = threading.Thread(target=self._work, name="nex-jobs", daemon=True)
        self._worker.start()

    # ------------------------------------------------------------------ API

    def submit(self, model, messages: list, params: dict,
               conversation_id=None, message_id=None, tools=None,
               pictures: int = 0) -> Job:
        params = {k: v for k, v in (params or {}).items() if k != "tools"}
        job = Job(str(uuid.uuid4()), model, messages, params,
                  conversation_id, message_id, tools)
        job.pictures = pictures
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
        with job.cond:
            job.cond.notify_all()
        return True

    def answer(self, job_id: str, step_id: str, answer: str) -> bool:
        """The owner's decision about a script. False: nobody waits."""
        job = self.get(job_id)
        if job is None or answer not in ("allow", "always", "deny"):
            return False
        with job.cond:
            if job.waiting != step_id:
                return False
            job.answers[step_id] = answer
            job.cond.notify_all()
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
            if job.tools is not None:
                # It may wait for the owner; other chats go on meanwhile.
                threading.Thread(target=self._run, args=(job,),
                                 name="nex-job", daemon=True).start()
                continue
            self._run(job)

    def _take_turn(self, job: Job) -> bool:
        while not job.cancelled():
            if self._model.acquire(timeout=0.2):
                return True
        return False

    def _run(self, job: Job) -> None:
        if job.cancelled():
            self._finish(job, "cancelled")
            return
        with job.cond:
            job.state = "running"
            job.started_at = time.time()
        if self.keepawake is not None:
            self.keepawake.force_active(True)
        try:
            if job.tools is None:
                self._round(job, job.messages, job.params)
            else:
                self._with_tools(job)
        except LmUnreachable as exc:
            text = str(exc)
            if job.pictures and "HTTP " in text:
                text = ("The model server did not take the picture. If "
                        "vision is off there, start Basalt with --vision "
                        "dynamic. It said: " + text)
            self._fail(job, text)
            return
        except Exception as exc:  # noqa: BLE001 - job must not kill the worker
            self._fail(job, "internal error: %s" % exc)
            return
        finally:
            job.messages = []   # finished jobs are kept, pictures are big
        self._finish(job, "cancelled" if job.cancelled() else "done")

    def _round(self, job: Job, messages: list, params: dict) -> list:
        """One request to the model. Returns the tool calls it made."""
        calls: dict[int, dict] = {}
        if not self._take_turn(job):
            return []
        first = last = None
        job.usage = None
        job.finish_reason = None
        chunks = 0
        try:
            for chunk in self.engine.chat_stream(job.model, messages, params,
                                                 should_stop=job.cancelled):
                if job.cancelled():
                    break
                self._absorb(job, chunk)
                if chunk.get("c") or chunk.get("r") or chunk.get("tools"):
                    last = time.time()
                    first = first or last
                    chunks += 1
                for part in chunk.get("tools") or []:
                    self._collect(job, calls, part)
        finally:
            self._model.release()
            if job.tools is not None:
                usage = job.usage or {}
                job.written += int(usage.get("completion_tokens") or chunks)
                job.busy_s += (last or 0) - (first or 0)
        return [calls[i] for i in sorted(calls)]

    def _collect(self, job: Job, calls: dict, part: dict) -> None:
        """Tool calls arrive in pieces, like the text."""
        index = part.get("index")
        if not isinstance(index, int):
            index = len(calls)
        call = calls.setdefault(index, {"id": "", "name": "", "text": "",
                                        "step": None, "shown": 0.0})
        function = part.get("function") or {}
        call["id"] = part.get("id") or call["id"]
        call["name"] += function.get("name") or ""
        text = function.get("arguments")
        if isinstance(text, dict):
            text = json.dumps(text)
        call["text"] += text or ""
        with job.cond:
            job.call_chunks += 1
        # A long file takes a while to write: show that it is growing.
        now = time.time()
        if call["name"] and now - call["shown"] >= 1.0:
            call["shown"] = now
            title = job.tools.title(call["name"], _partial(call["text"])) \
                if job.tools else call["name"]
            detail = "%s characters" % format(len(call["text"]), ",") \
                if len(call["text"]) > 400 else ""
            if call["step"] is None:
                call["step"] = _Step(self, job, kind="tool", state="running",
                                     title=title, detail=detail)
            else:
                call["step"](title=title, detail=detail)

    def _with_tools(self, job: Job) -> None:
        messages = job.tools.messages(job.messages)
        params = dict(job.params, tools=job.tools.specs)
        failed: dict = {}
        for number in range(_MAX_ROUNDS):
            content, reasoning = len(job.content), len(job.reasoning)
            try:
                calls = self._round(job, messages, params)
            except LmUnreachable as exc:
                # A server without tool support still gives an answer.
                if number or "HTTP 400" not in str(exc) \
                        or "tool" not in str(exc).lower():
                    raise
                self._round(job, job.messages, job.params)
                return
            if job.cancelled() or not calls:
                return
            for index, call in enumerate(calls):
                call["id"] = call["id"] or "call_%d_%d" % (number, index)
            message = {"role": "assistant",
                       "content": job.content[content:],
                       "tool_calls": [
                           {"id": c["id"], "type": "function",
                            "function": {"name": c["name"],
                                         "arguments": c["text"]
                                         if isinstance(_parse(c["text"]),
                                                       dict) else "{}"}}
                           for c in calls]}
            if len(job.reasoning) > reasoning:
                message["reasoning_content"] = job.reasoning[reasoning:]
            messages.append(message)
            cut = job.finish_reason == "length"
            for call in calls:
                arguments = _parse(call["text"])
                title = job.tools.title(call["name"], arguments)
                step = call["step"]
                if step is None:
                    step = _Step(self, job, kind="tool", state="running",
                                 title=title, detail="")
                else:
                    step(title=title, detail="")

                def ask(code: str, first_time: bool, step=step) -> str:
                    return self._ask(job, step, code, first_time)
                result = job.tools.run(call["name"], arguments, step, ask,
                                       job.cancelled)
                if job.cancelled():
                    if step.fields.get("state") in ("running", "waiting"):
                        step(state="stopped")
                    return
                messages.append({"role": "tool", "tool_call_id": call["id"],
                                 "content": result})
                if step.fields.get("state") != "failed":
                    continue
                # Trying the same thing again and again helps nobody.
                key = "cut" if cut and arguments is None \
                    else (call["name"], call["text"])
                failed[key] = failed.get(key, 0) + 1
                if failed[key] >= (2 if key == "cut" else _MAX_SAME):
                    self._absorb(job, {"c": "\n\n" + (
                        "The file is longer than the length limit allows. "
                        "Choose a higher \"Longest reply\" in the chat "
                        "settings and ask again." if key == "cut" else
                        "I stopped, because the same step failed several "
                        "times.")})
                    job.finish_reason = "stop"
                    return
        self._absorb(job, {"c": "\n\nI stopped here, because this took too "
                                "many steps. Say \"continue\" to go on."})

    def _ask(self, job: Job, step: _Step, code: str,
             first_time: bool) -> str:
        step_id = step.fields["id"]
        with job.cond:
            job.waiting = step_id
        step(state="waiting", code=code, first_time=first_time)
        if self.on_waiting is not None:
            threading.Thread(target=self.on_waiting, daemon=True).start()
        end = time.time() + _ANSWER_WAIT_S
        with job.cond:
            while step_id not in job.answers and not job.cancelled() \
                    and time.time() < end:
                job.cond.wait(1.0)
            job.waiting = None
            return job.answers.get(step_id, "deny")

    def _emit(self, job: Job, fields: dict) -> None:
        with job.cond:
            job.deltas.append({"i": len(job.deltas), "c": "", "r": "",
                               "e": dict(fields)})
            job.cond.notify_all()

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
        if job.tools is not None:
            running = job.state not in _FINISHED
            return (len(job.deltas) + job.call_chunks if running
                    else job.written), running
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
        if job.tools is not None and job.busy_s > 0:
            # Waiting for a tool or the owner is not writing time.
            return round(job.written / job.busy_s, 1)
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
            "completion_tokens": (tokens if job.tools is not None
                                  else usage.get("completion_tokens")),
            "ttft_ms": round(job.ttft_ms, 1) if job.ttft_ms is not None else None,
            "tokens_per_s": self._speed(job),
            "total_ms": round(total_ms, 1),
            "tokens_estimated": estimated,
            # How full the model's memory is after this reply (4.3).
            "context_tokens": (int(usage.get("prompt_tokens") or 0)
                               + int(usage.get("completion_tokens") or 0))
            or None,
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


def _parse(text: str):
    try:
        return json.loads(text or "{}")
    except ValueError:
        return None


def _partial(text: str) -> dict:
    """The file name or title, readable before the call is complete."""
    import re
    found = {}
    for key in ("path", "title"):
        match = re.search(r'"%s"\s*:\s*"((?:[^"\\]|\\.)*)"' % key, text[:2000])
        if match:
            try:
                found[key] = json.loads('"%s"' % match.group(1))
            except ValueError:
                pass
    return found
