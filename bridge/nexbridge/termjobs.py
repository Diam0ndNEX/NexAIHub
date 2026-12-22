"""Streaming terminal jobs (M21 phase 2).

POST /v1/terminal/run starts a command and answers with a job id;
GET /v1/terminal/run/<id>?after=N returns the output grown since the
caller's last read; POST /v1/terminal/run/<id>/cancel stops it. The
old synchronous /v1/terminal stays for one-shot callers and tests.

Why polling instead of server-sent events: the phone already polls
everything else, a suspended app would waste an SSE connection it
cannot read, and "streaming" here means "output grows while the
command runs" - 1 s polling delivers exactly that and nothing more.

Output buffer: capped at _MAX_BUFFER characters; when exceeded the
head is dropped and ``base`` marks the first character still held, so
an ``after`` offset below ``base`` simply returns from ``base``.
"""

from __future__ import annotations

import os
import signal
import subprocess
import threading
import time
import uuid

from .commands import POWERSHELL_UTF8

_CREATE_NO_WINDOW = 0x08000000
_MAX_BUFFER = 2_000_000          # characters; the head is dropped past this
_JOB_TTL = 3600.0                # finished jobs stay readable for an hour
_MAX_JOBS = 20


class TerminalJob:
    """One terminal command, streaming its output as it runs."""

    def __init__(self, command: str, timeout: float) -> None:
        self.id = uuid.uuid4().hex[:16]
        self.command = command
        self.timeout = max(1.0, min(float(timeout), 3600.0))
        self.started = time.time()
        self.finished: float | None = None
        self.exit_code: int | None = None
        self.timed_out = False
        self.cancelled = False
        self._lock = threading.Lock()
        self._chunks: list[str] = []
        self._buf_size = 0        # characters currently held
        self._total = 0           # characters produced since the start
        self._base = 0            # first character still in the buffer
        self._proc: subprocess.Popen | None = None
        self._done = threading.Event()
        self._thread = threading.Thread(
            target=self._run, name="nex-term-%s" % self.id, daemon=True)

    def start(self) -> "TerminalJob":
        self._thread.start()
        return self

    # ------------------------------------------------------------- runner

    def _run(self) -> None:
        # The app calls this "PowerShell on your laptop", so run it there.
        argv: object = self.command
        if os.name == "nt":
            argv = ["powershell", "-NoProfile", "-NonInteractive",
                    "-Command", POWERSHELL_UTF8 + self.command]
        kwargs: dict = {"shell": os.name != "nt", "stdout": subprocess.PIPE,
                        "stderr": subprocess.STDOUT, "text": True,
                        "encoding": "utf-8", "errors": "replace"}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        else:
            kwargs["start_new_session"] = True
        try:
            self._proc = subprocess.Popen(argv, **kwargs)
        except OSError as exc:
            self._append("[could not start: %s]\n" % exc)
            self.exit_code = -1
            self._finish()
            return

        def reader() -> None:
            stdout = self._proc.stdout if self._proc is not None else None
            if stdout is None:
                return
            try:
                for line in stdout:
                    self._append(line)
            except (ValueError, OSError):
                pass

        thread = threading.Thread(target=reader, daemon=True)
        thread.start()
        deadline = self.started + self.timeout
        try:
            self.exit_code = self._proc.wait(
                timeout=max(0.1, deadline - time.time()))
        except subprocess.TimeoutExpired:
            self.timed_out = True
            self._kill_tree()
            try:
                self.exit_code = self._proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        except (ValueError, OSError):
            pass
        thread.join(timeout=2)
        if self._proc is not None and self.exit_code is None:
            self.exit_code = self._proc.poll()
        self._finish()

    def _finish(self) -> None:
        self.finished = time.time()
        self._done.set()

    def _append(self, text: str) -> None:
        if not text:
            return
        with self._lock:
            self._chunks.append(text)
            self._buf_size += len(text)
            self._total += len(text)
            if self._buf_size > _MAX_BUFFER:
                joined = "".join(self._chunks)
                kept = joined[-(_MAX_BUFFER // 2):]
                self._chunks = [kept]
                self._buf_size = len(kept)
                self._base = self._total - self._buf_size

    def _kill_tree(self) -> None:
        proc = self._proc
        if proc is None or proc.poll() is not None:
            return
        if os.name == "nt":
            try:
                subprocess.run("taskkill /PID %d /T /F" % proc.pid,
                               shell=True, capture_output=True,
                               creationflags=_CREATE_NO_WINDOW, timeout=10)
            except (OSError, subprocess.SubprocessError):
                pass
        else:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
            except OSError:
                pass

    # --------------------------------------------------------------- API

    def output(self, after: int) -> dict:
        """Everything produced since character offset ``after``."""
        with self._lock:
            after = max(int(after), self._base)
            text = "".join(self._chunks)
            out = text[after - self._base:] if after <= self._total else ""
        return {
            "job_id": self.id,
            "command": self.command,
            "state": "done" if self._done.is_set() else "running",
            "output": out,
            "total": self._total,
            "exit_code": self.exit_code,
            "timed_out": self.timed_out,
            "cancelled": self.cancelled,
            "seconds": round((self.finished or time.time()) - self.started,
                             1),
        }

    def cancel(self) -> bool:
        """Stop the command (its whole process tree). False if already
        finished."""
        if self._done.is_set():
            return False
        self.cancelled = True
        self._kill_tree()
        return True


class TerminalJobs:
    """Bounded registry of terminal jobs: at most _MAX_JOBS, finished
    ones dropped first (and only after _JOB_TTL), then the oldest."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._jobs: dict[str, TerminalJob] = {}

    def submit(self, command: str, timeout: float) -> TerminalJob:
        job = TerminalJob(command, timeout)
        with self._lock:
            self._purge()
            self._jobs[job.id] = job
        job.start()
        return job

    def get(self, job_id: str) -> TerminalJob | None:
        with self._lock:
            return self._jobs.get(job_id)

    def _purge(self) -> None:
        now = time.time()
        for job_id in list(self._jobs):
            job = self._jobs[job_id]
            if job.finished is not None and now - job.finished > _JOB_TTL:
                del self._jobs[job_id]
        while len(self._jobs) > _MAX_JOBS:
            finished = [j for j in self._jobs.values()
                        if j.finished is not None]
            pool = finished if finished else list(self._jobs.values())
            oldest = min(pool, key=lambda j: j.started)
            self._jobs.pop(oldest.id, None)