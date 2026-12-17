"""LM Studio access: lms CLI wrapper, model list, load/unload, chat streaming.

Real mode talks to `lms` and the OpenAI-compatible API on lmstudio_url.
Fake mode (see fake.py) needs neither. All outputs decoded defensively:
PowerShell pipes and lms may emit UTF-8 or UTF-16.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import threading
import time
import urllib.error
import urllib.request

_CREATE_NO_WINDOW = 0x08000000

_STREAM_POLL_S = 0.5     # cancel responsiveness while waiting for data (M11)
_STREAM_IDLE_S = 600.0   # give up after this much upstream silence (M11)


class LmsBusy(Exception):
    """Another load/unload is already running."""


class LmsMissing(Exception):
    """The lms CLI was not found."""


class LmsFailed(Exception):
    def __init__(self, message: str, output: str = "") -> None:
        super().__init__(message)
        self.output = output


class LmUnreachable(Exception):
    pass


def decode_bytes(data: bytes) -> str:
    """Defensive decode: BOM detection, utf-8 first, then utf-16."""
    if data.startswith(b"\xff\xfe") or data.startswith(b"\xfe\xff"):
        return data.decode("utf-16", errors="replace")
    if b"\x00" in data[:64]:
        try:
            return data.decode("utf-16", errors="replace")
        except UnicodeDecodeError:
            pass
    return data.decode("utf-8", errors="replace")


def find_lms(cfg: dict) -> str | None:
    """config lms_path, else %USERPROFILE%\\.lmstudio\\bin\\lms.exe, else PATH."""
    configured = (cfg.get("lms_path") or "").strip()
    if configured and os.path.isfile(configured):
        return configured
    candidate = os.path.join(os.environ.get("USERPROFILE", ""), ".lmstudio", "bin", "lms.exe")
    if os.path.isfile(candidate):
        return candidate
    return shutil.which("lms")


def parse_json_array(text: str) -> list:
    """Parse a JSON array from CLI output that may contain BOM/whitespace/prefixes."""
    text = text.lstrip("\ufeff\ufffe \t\r\n")
    start = text.find("[")
    if start < 0:
        return []
    depth = 0
    for i in range(start, len(text)):
        ch = text[i]
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
            if depth == 0:
                try:
                    value = json.loads(text[start:i + 1])
                    return value if isinstance(value, list) else []
                except json.JSONDecodeError:
                    return []
    return []


class LMStudio:
    """Thread-safe access to lms CLI + LM Studio HTTP API, with a 5 s model cache."""

    def __init__(self, cfg: dict, fake: bool = False) -> None:
        self.cfg = cfg
        self.fake = fake
        self._cache_lock = threading.Lock()
        self._cache: tuple | None = None
        self._reach_lock = threading.Lock()
        self._reach: tuple | None = None
        self._action_lock = threading.Lock()  # one load/unload at a time

    # ---------------------------------------------------------------- lms CLI

    def lms_path(self) -> str | None:
        if self.fake:
            return None
        return find_lms(self.cfg)

    def run_lms(self, args: list, timeout: float = 30.0) -> tuple:
        exe = self.lms_path()
        if exe is None:
            raise LmsMissing("lms CLI not found")
        kwargs: dict = {"capture_output": True, "timeout": timeout}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        try:
            proc = subprocess.run([exe] + args, **kwargs)
        except subprocess.TimeoutExpired:
            raise LmsFailed("lms timed out after %.0f s" % timeout)
        except OSError as exc:
            raise LmsFailed("lms failed to start: %s" % exc)
        out = decode_bytes(proc.stdout or b"") + decode_bytes(proc.stderr or b"")
        return proc.returncode, out.strip()

    # ----------------------------------------------------------------- models

    def models(self) -> dict:
        """Cached (5 s) model list: {"models": [...], "source": "lms"|"openai"}."""
        if self.fake:
            from .fake import FAKE_MODELS
            return {"models": FAKE_MODELS(), "source": "lms"}
        with self._cache_lock:
            now = time.time()
            if self._cache and now - self._cache[0] < 5.0:
                return self._cache[1]
            result = self._fetch_models()
            self._cache = (now, result)
            return result

    def _fetch_models(self) -> dict:
        try:
            rc_ls, ls_out = self.run_lms(["ls", "--json"], timeout=15)
        except (LmsMissing, LmsFailed):
            return self._fallback_models()
        if rc_ls != 0:
            return self._fallback_models()
        entries = parse_json_array(ls_out)
        if not entries:
            return self._fallback_models()
        try:
            rc_ps, ps_out = self.run_lms(["ps", "--json"], timeout=15)
        except (LmsMissing, LmsFailed):
            rc_ps, ps_out = 1, ""
        ps_by_key: dict = {}
        if rc_ps == 0:
            for entry in parse_json_array(ps_out):
                if isinstance(entry, dict):
                    key = entry.get("modelKey") or entry.get("identifier")
                    if key:
                        ps_by_key[key] = entry
        models = [self._map_model(e, ps_by_key) for e in entries if isinstance(e, dict)]
        return {"models": models, "source": "lms"}

    def _map_model(self, entry: dict, ps_by_key: dict) -> dict:
        key = entry.get("modelKey") or entry.get("identifier") or ""
        quant = entry.get("quantization") or {}
        ps = ps_by_key.get(key) or {}
        return {
            "key": key,
            "name": entry.get("displayName") or key,
            "size_bytes": entry.get("sizeBytes"),
            "quant": quant.get("name") if isinstance(quant, dict) else None,
            "arch": entry.get("architecture"),
            "params": entry.get("paramsString"),
            "vision": bool(entry.get("vision", False)),
            "max_context": entry.get("maxContextLength"),
            "loaded": bool(ps),
            "loaded_context": ps.get("contextLength"),
        }

    def _fallback_models(self) -> dict:
        """No lms: LM Studio GET /v1/models (only key + loaded known)."""
        url = self.cfg.get("lmstudio_url", "").rstrip("/") + "/v1/models"
        try:
            req = urllib.request.Request(url, headers={"Accept": "application/json"})
            with urllib.request.urlopen(req, timeout=4) as resp:
                data = json.loads(decode_bytes(resp.read()))
            models = [{"key": m.get("id"), "name": m.get("id"), "size_bytes": None,
                       "quant": None, "arch": None, "params": None, "vision": None,
                       "max_context": None, "loaded": True, "loaded_context": None}
                      for m in data.get("data", []) if isinstance(m, dict)]
            return {"models": models, "source": "openai"}
        except (OSError, urllib.error.URLError, json.JSONDecodeError, KeyError, AttributeError):
            return {"models": [], "source": "openai"}

    def loaded(self) -> list:
        """Loaded models for /v1/status: [{"key", "context_length"}]."""
        if self.fake:
            return [m for m in self.models()["models"] if m.get("loaded")]
        try:
            rc, out = self.run_lms(["ps", "--json"], timeout=15)
        except (LmsMissing, LmsFailed):
            return []
        if rc != 0:
            return []
        result = []
        for entry in parse_json_array(out):
            if isinstance(entry, dict):
                key = entry.get("modelKey") or entry.get("identifier")
                if key:
                    result.append({"key": key, "context_length": entry.get("contextLength")})
        return result

    def reachable(self) -> bool:
        """Is the LM Studio HTTP server up? Cached 5 s."""
        if self.fake:
            return True
        with self._reach_lock:
            now = time.time()
            if self._reach and now - self._reach[0] < 5.0:
                return self._reach[1]
            url = self.cfg.get("lmstudio_url", "").rstrip("/") + "/v1/models"
            try:
                req = urllib.request.Request(url, headers={"Accept": "application/json"})
                with urllib.request.urlopen(req, timeout=3) as resp:
                    ok = resp.status == 200
            except (OSError, urllib.error.URLError):
                ok = False
            self._reach = (now, ok)
            return ok

    def invalidate(self) -> None:
        with self._cache_lock:
            self._cache = None
        with self._reach_lock:
            self._reach = None

    # ----------------------------------------------------------- load/unload

    def load(self, key: str, context_length: int | None = None) -> float:
        """Synchronous `lms load`. Raises LmsBusy / LmsMissing / LmsFailed."""
        if self.fake:
            from .fake import fake_load
            return fake_load(key, context_length)
        if not self._action_lock.acquire(blocking=False):
            raise LmsBusy("another load/unload is running")
        try:
            args = ["load", key, "--yes"]
            if context_length:
                args += ["--context-length", str(int(context_length))]
            started = time.time()
            rc, out = self.run_lms(args, timeout=600)
            seconds = time.time() - started
            if rc != 0:
                raise LmsFailed("lms load failed (exit %d)" % rc, out)
            self.invalidate()
            return seconds
        finally:
            self._action_lock.release()

    def unload(self, key: str | None = None, all_models: bool = False) -> None:
        if self.fake:
            from .fake import fake_unload
            fake_unload(key, all_models)
            return
        if not self._action_lock.acquire(blocking=False):
            raise LmsBusy("another load/unload is running")
        try:
            args = ["unload", "--all"] if all_models else ["unload", key or ""]
            rc, out = self.run_lms(args, timeout=120)
            if rc != 0:
                raise LmsFailed("lms unload failed (exit %d)" % rc, out)
            self.invalidate()
        finally:
            self._action_lock.release()

    def server_start(self) -> None:
        if self.fake:
            return
        rc, out = self.run_lms(["server", "start"], timeout=60)
        if rc != 0:
            raise LmsFailed("lms server start failed (exit %d)" % rc, out)
        self.invalidate()

    # --------------------------------------------------------- chat streaming

    def chat_stream(self, model: str, messages: list, params: dict,
                    should_stop=None):
        """Yield upstream chunks: {"c": str, "r": str, "usage": dict|None,
        "finish_reason": str|None, "timings": dict|None}. should_stop()
        checks cancel; timings is llama.cpp's block when sent (M12)."""
        if self.fake:
            from .fake import fake_chat_stream
            yield from fake_chat_stream(messages, params, should_stop)
            return
        body: dict = {
            "model": model,
            "messages": messages,
            "stream": True,
            "stream_options": {"include_usage": True},
        }
        for key in ("temperature", "top_p", "top_k", "min_p",
                    "repeat_penalty", "max_tokens"):
            if key in params and params[key] is not None:
                body[key] = params[key]
        url = self.cfg.get("lmstudio_url", "").rstrip("/") + "/v1/chat/completions"
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(url, data=data, method="POST",
                                     headers={"Content-Type": "application/json",
                                              "Accept": "text/event-stream"})
        resp = open_sse_stream(req, "LM Studio")
        yield from stream_sse(resp, should_stop)


def _parse_upstream_chunk(chunk: dict) -> dict:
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


def open_sse_stream(req, label: str = "LM Studio"):
    """Open an SSE request with short timeouts, retrying through slow
    connects (e.g. model load) until the idle cap; real errors raise."""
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
                result = _parse_upstream_chunk(chunk)
                if result is not None:
                    yield result
            if done:
                break
    finally:
        try:
            resp.close()
        except OSError:
            pass