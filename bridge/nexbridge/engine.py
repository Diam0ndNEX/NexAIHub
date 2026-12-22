"""Model engines (M19): Basalt / llama-server behind one OpenAI client.

Basalt serves Qwen4-35B-A3B on port 8080 with the same OpenAI API
llama-server had, so one engine class covers both (they never run at the
same time - same port). LM Studio is gone; ``--fake-llm`` swaps in
``FakeEngine`` (deterministic streaming from fake.py).
"""

from __future__ import annotations

import json
import socket
import time
import urllib.error
import urllib.request
from urllib.parse import urlsplit

from .upstream import LmUnreachable, open_sse_stream, stream_sse

_CACHE_S = 5.0


class LlamaCppEngine:
    """llama-server / Basalt behind its OpenAI-compatible /v1 API."""

    def __init__(self, cfg: dict) -> None:
        url = str(cfg.get("llamacpp_url")
                  or "http://127.0.0.1:8080/v1").rstrip("/")
        self.url = url
        self._models_cache: tuple | None = None    # (expires_at, result)
        self._health_cache: tuple | None = None
        self._props_cache: tuple | None = None
        self._port_cache: tuple | None = None
        self._counts: dict[int, int] = {}

    # ------------------------------------------------------------- helpers

    def _root(self) -> str:
        """The server root: strip a trailing /v1 (health and props live there)."""
        return self.url[:-3] if self.url.endswith("/v1") else self.url

    def _listening(self) -> bool:
        """Is anything on the port? Windows needs about two seconds to report
        a closed local port, and one status answer asked several times."""
        now = time.time()
        if self._port_cache and now < self._port_cache[0]:
            return self._port_cache[1]
        parts = urlsplit(self.url)
        local = parts.hostname in ("127.0.0.1", "localhost", "::1")
        try:
            socket.create_connection(
                (parts.hostname, parts.port or 80),
                timeout=0.4 if local else 3.0).close()
            up = True
        except (OSError, ValueError):
            up = False
        self._port_cache = (time.time() + 2.0, up)
        return up

    def _get_json(self, url: str, timeout: float = 5.0):
        if not self._listening():
            raise OSError("nothing is listening")
        req = urllib.request.Request(url,
                                     headers={"Accept": "application/json"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def _health_ok(self) -> bool:
        now = time.time()
        if self._health_cache and now < self._health_cache[0]:
            return self._health_cache[1]
        try:
            if not self._listening():
                raise OSError("nothing is listening")
            with urllib.request.urlopen(
                    urllib.request.Request(self._root() + "/health"),
                    timeout=5.0) as resp:
                ok = resp.status == 200
        except (OSError, urllib.error.URLError, ValueError):
            ok = False
        self._health_cache = (now + _CACHE_S, ok)
        return ok

    def _context_length(self):
        """n_ctx from /props when the server reports it; None otherwise."""
        now = time.time()
        if self._props_cache and now < self._props_cache[0]:
            return self._props_cache[1]
        ctx = None
        try:
            data = self._get_json(self._root() + "/props")
            n = data.get("n_ctx")
            if n:
                ctx = int(n)
        except (OSError, urllib.error.URLError, ValueError, TypeError):
            pass
        self._props_cache = (now + _CACHE_S, ctx)
        return ctx

    def context_limit(self) -> int | None:
        return self._context_length()

    def count_tokens(self, text: str) -> int | None:
        """The model's own count; None when it can't say. Does not disturb
        a reply that is being written."""
        if not text:
            return 0
        key = hash(text)
        known = self._counts.get(key)
        if known is not None:
            return known
        if not self._listening():
            return None
        request = urllib.request.Request(
            self._root() + "/tokenize",
            data=json.dumps({"content": text, "parse_special": False}
                            ).encode("utf-8"),
            headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=15) as resp:
                tokens = json.loads(resp.read().decode("utf-8"))["tokens"]
            count = len(tokens)
        except (OSError, ValueError, KeyError, TypeError):
            return None
        if len(self._counts) > 2000:
            self._counts.clear()
        self._counts[key] = count
        return count

    # ------------------------------------------------------------ interface

    def reachable(self) -> bool:
        return self._health_ok()

    def models(self) -> dict:
        now = time.time()
        if self._models_cache and now < self._models_cache[0]:
            return self._models_cache[1]
        result: dict = {"models": [], "source": "openai"}
        try:
            data = self._get_json(self.url + "/models")
            ctx = self._context_length()
            for item in data.get("data") or []:
                key = str(item.get("id") or "")
                if not key:
                    continue
                result["models"].append({
                    "key": key, "name": key, "size_bytes": None,
                    "quant": None, "arch": None, "params": None,
                    "vision": None, "max_context": ctx,
                    "loaded": True, "loaded_context": ctx,
                })
        except (OSError, urllib.error.URLError, ValueError, TypeError):
            pass  # server down: empty list; reachable() explains why
        self._models_cache = (now + _CACHE_S, result)
        return result

    def default_model(self) -> str:
        """Model key for chat when the client does not name one (M19)."""
        models = self.models()["models"]
        return str(models[0]["key"]) if models else "default"

    def loaded(self) -> list:
        # Basalt / llama-server serve exactly the model they started with.
        ctx = self._context_length()
        return [{"key": m["key"], "context_length": ctx}
                for m in self.models()["models"]]

    def load(self, key: str, context_length: int | None = None) -> float:
        # The model is loaded at server startup; nothing to do.
        return 0.0

    def unload(self, key: str | None = None,
               all_models: bool = False) -> None:
        pass

    def server_start(self) -> None:
        pass  # the server is managed from the Services screen / by hand.

    def invalidate(self) -> None:
        self._models_cache = None
        self._health_cache = None
        self._props_cache = None

    def chat_stream(self, model: str, messages: list, params: dict,
                    should_stop=None):
        params = params or {}
        body = {"model": model, "messages": messages, "stream": True,
                "stream_options": {"include_usage": True}}
        for key in ("temperature", "top_p", "top_k", "min_p",
                    "repeat_penalty", "max_tokens"):
            if key in params and params[key] is not None:
                body[key] = params[key]
        # M21 phase 2: the app's "thinking" toggle - llama-server-style
        # chat template kwargs ({"enable_thinking": false} for Qwen3).
        # A server that does not know the key ignores it.
        ctk = params.get("chat_template_kwargs")
        if isinstance(ctk, dict) and ctk:
            body["chat_template_kwargs"] = ctk
        if params.get("tools"):         # set by jobs.py, never by a client
            body["tools"] = params["tools"]
        req = urllib.request.Request(
            self.url + "/chat/completions",
            data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json",
                     "Accept": "text/event-stream"})
        resp = open_sse_stream(req, "model server")
        yield from stream_sse(resp, should_stop)


class FakeEngine:
    """Deterministic streaming from fake.py (--fake-llm)."""

    def __init__(self, cfg: dict) -> None:
        self.url = "fake://local"

    def reachable(self) -> bool:
        return True

    def models(self) -> dict:
        from .fake import FAKE_MODELS
        return {"models": FAKE_MODELS(), "source": "fake"}

    def default_model(self) -> str:
        return "fakellm_qwen4-8b-instruct"

    def context_limit(self) -> int:
        return 8192

    def count_tokens(self, text: str) -> int:
        return (len(text) + 3) // 4

    def loaded(self) -> list:
        from .fake import FAKE_MODELS
        return [{"key": m["key"], "context_length": m.get("loaded_context")}
                for m in FAKE_MODELS() if m.get("loaded")]

    def load(self, key: str, context_length: int | None = None) -> float:
        from .fake import fake_load
        return fake_load(key, context_length)

    def unload(self, key: str | None = None,
               all_models: bool = False) -> None:
        from .fake import fake_unload
        fake_unload(key, all_models)

    def server_start(self) -> None:
        pass

    def invalidate(self) -> None:
        pass

    def chat_stream(self, model: str, messages: list, params: dict,
                    should_stop=None):
        from .fake import fake_chat_stream
        yield from fake_chat_stream(messages, params, should_stop)


def make_engine(cfg: dict, fake: bool = False):
    """Pick the engine: fake mode always uses FakeEngine."""
    if fake:
        return FakeEngine(cfg)
    return LlamaCppEngine(cfg)