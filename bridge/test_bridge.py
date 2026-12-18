"""Bridge test: start the bridge with --fake-llm on a free port and walk
the whole API (M1 + M2). Prints ALL BRIDGE TESTS PASSED when green."""

from __future__ import annotations

import faulthandler
import io
import json
import os
import queue
import re
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

_PIN_RE = re.compile(r"(?<!\d)(\d{6})(?!\d)")
FAILURES = []
OUT = io.StringIO()


def check(name: str, ok: bool, detail: str = "") -> None:
    OUT.write(("PASS " if ok else "FAIL ") + name
               + (("  " + detail) if detail else "") + "\n")
    if not ok:
        FAILURES.append(name)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


PORT = free_port()
BASE = "http://127.0.0.1:%d" % PORT


def unit_tests() -> None:
    """In-process checks for pure bridge logic (no server needed, M11)."""
    sys.path.insert(0, "bridge")
    from nexbridge import filesapi

    check("is_secret: .env* blocked",
          filesapi.is_secret(".env") and filesapi.is_secret(".env.local"))
    check("is_secret: config/pairings blocked",
          filesapi.is_secret("config.json")
          and filesapi.is_secret("bridge/pairings.json"))
    check("is_secret: pem/key/id_rsa blocked",
          filesapi.is_secret("cert.pem") and filesapi.is_secret("host.key")
          and filesapi.is_secret("id_rsa"))
    check("is_secret: under .git and bridge/data blocked",
          filesapi.is_secret(".git/config")
          and filesapi.is_secret("bridge/data/x.json"))
    check("is_secret: normal files allowed",
          not filesapi.is_secret("docs/BRIDGE_API.md")
          and not filesapi.is_secret("bridge/nexbridge/server.py"))
    check("is_secret: case/ADS/trailing dots normalized",
          filesapi.is_secret("CONFIG.JSON.")
          and filesapi.is_secret("config.json::$DATA"))

    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp, "root")
        outside = os.path.join(tmp, "outside")
        os.makedirs(root)
        os.makedirs(outside)
        with open(os.path.join(root, "inside.txt"), "w") as fh:
            fh.write("x")
        with open(os.path.join(outside, "outside.txt"), "w") as fh:
            fh.write("y")
        made = False
        try:  # symlink; on Windows this is a junction for directories
            os.symlink(outside, os.path.join(root, "out_link"),
                       target_is_directory=True)
            made = True
        except OSError:
            pass
        if made:
            check("junction outside root rejected",
                  filesapi.safe_join(root, "out_link/outside.txt") is None)
        check("plain file inside root allowed",
              filesapi.safe_join(root, "inside.txt") is not None)
        made = False
        try:
            os.symlink(root, os.path.join(root, "in_link"),
                       target_is_directory=True)
            made = True
        except OSError:
            pass
        if made:
            check("junction inside root allowed",
                  filesapi.safe_join(root, "in_link/inside.txt") is not None)

    # --- git porcelain parsing (M16 A3) ---
    from nexbridge import gitapi
    entries = gitapi.parse_status(
        " M a.txt\0?? b.txt\0R  old.md\0new.md\0MM d.txt\0")
    check("parse_status: modified/untracked/rename/staged letters",
          entries == [{"path": "a.txt", "status": "M"},
                      {"path": "b.txt", "status": "??"},
                      {"path": "new.md", "status": "R"},
                      {"path": "d.txt", "status": "M"}],
          str(entries))
    check("parse_status: empty text -> no entries",
          gitapi.parse_status("") == [])
    if gitapi.available():
        with tempfile.TemporaryDirectory() as tmp:
            result = gitapi.status(tmp)
            check("git status: non-repo dir -> repo False",
                  result.get("repo") is False
                  and result.get("reason") == "not_a_repo", str(result))

    # --- quick open search (M16 A4) ---
    with tempfile.TemporaryDirectory() as tmp:
        os.makedirs(os.path.join(tmp, "docs"))
        os.makedirs(os.path.join(tmp, ".git"))
        for rel, body in [("README.md", "readme\n"),
                          ("docs/notes.md", "notes\n"),
                          ("config.json", "{}\n"),
                          (".git/x.md", "hidden\n")]:
            with open(os.path.join(tmp, rel.replace("/", os.sep)), "w",
                      encoding="utf-8") as fh:
                fh.write(body)
        check("search_files: case-insensitive substring",
              [h["path"] for h in filesapi.search_files(tmp, "ReAdMe")]
              == ["README.md"],
              str(filesapi.search_files(tmp, "ReAdMe")))
        check("search_files: matches nested paths",
              [h["path"] for h in filesapi.search_files(tmp, "notes")]
              == ["docs/notes.md"])
        check("search_files: skips secret files",
              filesapi.search_files(tmp, "config") == [])
        check("search_files: skips hidden dirs",
              filesapi.search_files(tmp, "hidden") == [])
        check("search_files: empty query returns capped listing",
              len(filesapi.search_files(tmp, "", limit=1)) == 1)

    # --- cancel closes the upstream stream during a long wait (M11) ---
    # A mock upstream that goes quiet for 2 s before its first SSE line, then
    # streams slowly. Cancelling at ~0.3 s must stop the read well before the
    # first line would arrive; the old blocking read would wait the full 2 s.
    import threading
    import time
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from nexbridge.lmstudio import LMStudio

    class SlowSSEHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            try:
                length = int(self.headers.get("Content-Length", 0))
                self.rfile.read(length)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                time.sleep(2.0)  # long quiet wait (the cancel window)
                for i in range(40):
                    self.wfile.write(('data: {"choices":[{"delta":{"content":"tok%d"}}]}\n\n'
                                      % i).encode("utf-8"))
                    self.wfile.flush()
                    time.sleep(0.1)
                self.wfile.write(b"data: [DONE]\n\n")
            except OSError:  # client cancelled and closed the connection
                pass

        def log_message(self, format, *args):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), SlowSSEHandler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    lm = LMStudio({"lmstudio_url":
                   "http://127.0.0.1:%d" % srv.server_address[1]}, fake=False)
    stop = threading.Event()
    threading.Thread(target=lambda: (time.sleep(0.3), stop.set()),
                     daemon=True).start()
    chunks = []
    t0 = time.time()
    for chunk in lm.chat_stream("mock-model",
                                [{"role": "user", "content": "hi"}], {},
                                should_stop=stop.is_set):
        chunks.append(chunk)
    cancel_elapsed = time.time() - t0
    check("cancel during long wait stops upstream reads",
          cancel_elapsed < 1.0 and len(chunks) == 0,
          "elapsed=%.2fs chunks=%d" % (cancel_elapsed, len(chunks)))
    srv.shutdown()

    # --- llama-server engine against a mock server (M12) ---
    from nexbridge.engine import LlamaCppEngine, make_engine
    from nexbridge.jobs import JobManager

    class MockLlamaHandler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/v1/models":
                body = {"data": [{"id": "mockllm_qwen4-8b"},
                                 {"id": "mockllm_vision7b"}]}
            elif self.path == "/health":
                body = {"status": "ok"}
            elif self.path == "/props":
                body = {"n_ctx": 4096}
            else:
                self.send_error(404)
                return
            raw = json.dumps(body).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_POST(self):
            if self.path != "/v1/chat/completions":
                self.send_error(404)
                return
            length = int(self.headers.get("Content-Length", 0))
            self.rfile.read(length)
            chunks = [
                {"choices": [{"delta": {"reasoning_content": "hmm..."}}]},
                {"choices": [{"delta": {"content": "Hello"}}]},
                {"choices": [{"delta": {"content": " world"},
                              "finish_reason": "stop"}],
                 "usage": {"prompt_tokens": 5, "completion_tokens": 2},
                 "timings": {"predicted_per_second": 42.5}},
            ]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for c in chunks:
                self.wfile.write(b"data: " + json.dumps(c).encode("utf-8")
                                 + b"\n\n")
            self.wfile.write(b"data: [DONE]\n\n")

        def log_message(self, format, *args):
            pass

    msrv = ThreadingHTTPServer(("127.0.0.1", 0), MockLlamaHandler)
    msrv.daemon_threads = True
    threading.Thread(target=msrv.serve_forever, daemon=True).start()
    mbase = "http://127.0.0.1:%d/v1" % msrv.server_address[1]
    eng = LlamaCppEngine({"llamacpp_url": mbase})
    check("llamacpp health", eng.reachable() is True)
    mkeys = [m["key"] for m in eng.models()["models"]]
    check("llamacpp model list",
          mkeys == ["mockllm_qwen4-8b", "mockllm_vision7b"], str(mkeys))
    check("llamacpp loaded context",
          eng.loaded()[0]["context_length"] == 4096)
    mchunks = list(eng.chat_stream("mockllm_qwen4-8b",
                                   [{"role": "user", "content": "hi"}], {}))
    mtext = "".join(c["c"] or "" for c in mchunks)
    mthink = "".join(c["r"] or "" for c in mchunks)
    mfin = [c for c in mchunks if c["finish_reason"]]
    check("llamacpp streaming content", mtext == "Hello world", mtext)
    check("llamacpp reasoning_content -> thinking", mthink == "hmm...",
          mthink)
    check("llamacpp usage + timings",
          bool(mfin) and mfin[0]["usage"]["completion_tokens"] == 2
          and mfin[0]["timings"]["predicted_per_second"] == 42.5)
    check("llamacpp cancel before first token",
          list(eng.chat_stream("m", [], {},
                               should_stop=lambda: True)) == [])
    check("llamacpp load/unload/server_start are no-ops",
          eng.load("mockllm_qwen4-8b") == 0.0
          and eng.unload() is None and eng.server_start() is None)
    dead = LlamaCppEngine({"llamacpp_url": "http://127.0.0.1:1/v1"})
    check("llamacpp unreachable", dead.reachable() is False
          and dead.models()["models"] == [])
    msrv.shutdown()

    # --- engine selection + timings-driven speed (M12) ---
    check("make_engine default is lmstudio",
          isinstance(make_engine({}), LMStudio))
    check("make_engine llamacpp",
          isinstance(make_engine({"engine": "llamacpp"}), LlamaCppEngine))
    check("make_engine fake ignores engine",
          isinstance(make_engine({"engine": "llamacpp"}, fake=True),
                     LMStudio))

    class TimingStub:
        def chat_stream(self, model, messages, params, should_stop=None):
            yield {"c": "tok", "r": None,
                   "usage": {"completion_tokens": 3},
                   "finish_reason": "stop",
                   "timings": {"predicted_per_second": 99.0}}

    mgr = JobManager(TimingStub())
    tjob = mgr.submit("m", [{"role": "user", "content": "x"}], {})
    tdeadline = time.time() + 5.0
    while tjob.state not in ("done", "error", "cancelled") \
            and time.time() < tdeadline:
        time.sleep(0.02)
    check("stats prefer timings.predicted_per_second",
          tjob.state == "done" and (tjob.stats or {}).get("tokens_per_s")
          == 99.0,
          "state=%s stats=%s" % (tjob.state, tjob.stats))

    # --- per-client rate limiter (M13) ---
    from nexbridge import config
    from nexbridge.ratelimit import RateLimiter
    check("default bind_host is loopback",
          config.default_config()["bind_host"] == "127.0.0.1")
    rl = RateLimiter()
    check("limiter: free client", rl.blocked_for("ip:token") == 0.0)
    d1 = rl.note_fail("ip:token")
    d2 = rl.note_fail("ip:token")
    check("limiter: growing delays", d1 == 1.0 and d2 == 2.0,
          "%s %s" % (d1, d2))
    check("limiter: blocked", rl.blocked_for("ip:token") > 0)
    rl.reset("ip:token")
    check("limiter: reset", rl.blocked_for("ip:token") == 0.0)
    dcap = 0.0
    for _ in range(10):
        dcap = rl.note_fail("cap:token")
    check("limiter: delay cap 60 s", dcap == 60.0, str(dcap))

    # --- agent relay (M14) ---
    from nexbridge.agent import AgentError, AgentRelay
    check("default agent_url is empty",
          config.default_config()["agent_url"] == "")
    relay = AgentRelay(printer=lambda *a: None)
    check("relay unconfigured by default", relay.configured is False)
    try:
        relay.submit("hi")
        agent_ok = False
    except AgentError as exc:
        agent_ok = exc.code == "agent_unreachable"
    check("unconfigured submit -> agent_unreachable", agent_ok)

    # --- store: hashed tokens, migration, throttled pairings writes (M11) ---
    import tempfile
    from nexbridge.store import Store, _token_hash

    with tempfile.TemporaryDirectory() as tmp:
        store = Store(tmp)
        plain = store.issue_token("Test iPhone", "127.0.0.1", 365)
        keys = list(store.pairings)
        check("pairing stored as SHA-256 hash",
              len(keys) == 1 and len(keys[0]) == 64
              and all(c in "0123456789abcdef" for c in keys[0]),
              keys[0][:8] if keys else "none")
        check("check_token accepts the plaintext token",
              store.check_token(plain))
        check("check_token rejects unknown tokens",
              not store.check_token("nope"))

        # Throttling: a second check within the interval must not rewrite.
        path = store._paths["pairings"]
        with open(path, "r", encoding="utf-8") as fh:
            before = fh.read()
        store.check_token(plain)
        with open(path, "r", encoding="utf-8") as fh:
            after = fh.read()
        check("last_used write throttled", before == after)
        store.flush_pairings()
        with open(path, "r", encoding="utf-8") as fh:
            flushed = fh.read()
        check("flush_pairings persists on demand", flushed != before)

    # Migration: a fresh Store over a plaintext-keyed file re-keys on load.
    with tempfile.TemporaryDirectory() as tmp2:
        legacy_path = os.path.join(tmp2, "pairings.json")
        with open(legacy_path, "w", encoding="utf-8") as fh:
            json.dump({"oldplaintexttoken": {"name": "Old", "ip": "",
                                             "created": 1.0,
                                             "last_used": None,
                                             "expires": None}}, fh)
        store2 = Store(tmp2)
        check("plaintext tokens migrate to hashes on load",
              list(store2.pairings) == [_token_hash("oldplaintexttoken")]
              and store2.check_token("oldplaintexttoken"))

    # --- conv_id sanitisation (M11) ---
    from nexbridge.store import sanitize_conv_id
    check("sanitize_conv_id keeps [A-Za-z0-9_-], caps at 64",
          sanitize_conv_id("abc-123_XY") == "abc-123_XY"
          and sanitize_conv_id("a b/c.d") == "abcd"
          and sanitize_conv_id("x" * 100) == "x" * 64
          and sanitize_conv_id("") == "conv",
          sanitize_conv_id("a b/c.d"))


def _ws_server_read(rfile):
    """One server-side frame read (client frames are masked)."""
    import struct as _st
    while True:
        head = rfile.read(2)
        if len(head) < 2:
            return None
        opcode = head[0] & 0x0F
        n = head[1] & 0x7F
        if n == 126:
            n = _st.unpack(">H", rfile.read(2))[0]
        elif n == 127:
            n = _st.unpack(">Q", rfile.read(8))[0]
        mask = rfile.read(4) if head[1] & 0x80 else b""
        payload = rfile.read(n)
        if len(payload) < n:
            return None
        if mask:
            payload = bytes(c ^ mask[i % 4] for i, c in enumerate(payload))
        if opcode in (0x8, 0x9, 0xA):
            if opcode == 0x8:
                return None
            continue  # ping/pong: skip, keep reading
        return payload.decode("utf-8", "replace")


def _ws_server_send(wfile, obj) -> None:
    """One unmasked server-side text frame."""
    import struct as _st
    payload = json.dumps(obj).encode("utf-8")
    header = bytearray([0x81])
    n = len(payload)
    if n < 126:
        header.append(n)
    elif n < (1 << 16):
        header.append(126)
        header += _st.pack(">H", n)
    else:
        header.append(127)
        header += _st.pack(">Q", n)
    wfile.write(bytes(header) + payload)
    wfile.flush()


def start_mock_agent():
    """Mock Hermes dashboard (M14): /api/ws JSON-RPC + REST session reads.

    Speaks the same frame contract the relay uses: ``prompt.submit`` answers
    with a receipt and pushes an ``approval.request`` event; ``approval.respond``
    and ``session.interrupt`` answer ``{"ok": true}``. Records what it saw so
    the HTTP checks can assert on the wire, not just the responses.
    """
    import base64 as _b64
    import hashlib as _hl
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    state = {"submits": [], "responds": [], "interrupts": []}

    class AgentHandler(BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def _json(self, status, payload):
            data = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path == "/api/ws":
                self._ws()
            elif path == "/api/sessions":
                self._json(200, {"sessions": [{"id": "s1", "title": "Mock session"}]})
            elif path == "/api/sessions/s1/messages":
                self._json(200, {"messages": [
                    {"role": "user", "content": "hi"},
                    {"role": "assistant", "content": "hello"}]})
            elif path.startswith("/api/sessions/"):
                self._json(200, {"session": {"id": path.rsplit("/", 1)[1]}})
            else:
                self._json(404, {"error": "not_found"})

        def _ws(self):
            import base64 as _b64
            import hashlib as _hl
            # BaseHTTPRequestHandler already parsed the request headers;
            # rfile sits right after the blank line, so read frames from here.
            key = self.headers.get("Sec-WebSocket-Key", "")
            accept = _b64.b64encode(
                _hl.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
            ).decode("ascii")
            self.wfile.write((
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                "Sec-WebSocket-Accept: %s\r\n"
                "Sec-WebSocket-Protocol: hermes-gateway-v1\r\n\r\n" % accept
            ).encode("ascii"))
            self.wfile.flush()
            while True:
                text = _ws_server_read(self.rfile)
                if text is None:
                    break
                try:
                    msg = json.loads(text)
                except json.JSONDecodeError:
                    continue
                method = msg.get("method")
                rid = msg.get("id")
                params = msg.get("params") or {}
                if method == "prompt.submit":
                    state["submits"].append(params)
                    _ws_server_send(self.wfile, {
                        "jsonrpc": "2.0", "id": rid,
                        "result": {"accepted": True, "receipt_id": "r1",
                                   "session_id": params.get("session_id") or "s1"}})
                    _ws_server_send(self.wfile, {
                        "jsonrpc": "2.0", "method": "approval.request",
                        "params": {"prompt_id": "p1", "command": "ls -la",
                                   "description": "list files"}})
                elif method == "approval.respond":
                    state["responds"].append(params)
                    _ws_server_send(self.wfile,
                                    {"jsonrpc": "2.0", "id": rid,
                                     "result": {"ok": True}})
                elif method == "session.interrupt":
                    state["interrupts"].append(params)
                    _ws_server_send(self.wfile,
                                    {"jsonrpc": "2.0", "id": rid,
                                     "result": {"ok": True}})
                elif rid is not None:
                    _ws_server_send(self.wfile,
                                    {"jsonrpc": "2.0", "id": rid,
                                     "result": {"ok": True}})

    srv = ThreadingHTTPServer(("127.0.0.1", 0), AgentHandler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, state


def call(method: str, path: str, token: str | None = None, body=None, timeout=60):
    headers = {}
    if token:
        headers["Authorization"] = "Bearer " + token
    data = json.dumps(body).encode("utf-8") if body is not None else None
    if data:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        payload = json.loads(exc.read().decode("utf-8") or "{}")
        return exc.code, payload


def read_sse(req, max_deltas: int | None = None):
    """Read SSE events until the terminal event, or until max_deltas delta
    events have arrived (then the connection is closed early).
    Returns (event_counts, content_parts)."""
    events = {"delta": 0, "stats": 0, "done": 0, "error": 0}
    content_parts = []
    with urllib.request.urlopen(req, timeout=90) as resp:
        for raw in resp:
            line = raw.decode("utf-8", errors="replace").strip()
            if line.startswith("event: "):
                name = line[7:]
                if name in events:
                    events[name] += 1
                if (max_deltas is not None and name == "delta"
                        and events["delta"] >= max_deltas):
                    return events, content_parts
            if line.startswith("data: "):
                try:
                    payload = json.loads(line[6:])
                except json.JSONDecodeError:
                    continue
                if isinstance(payload.get("c"), str):
                    content_parts.append(payload["c"])
    return events, content_parts


def m17_unit_tests() -> None:
    """M17: plain-word status diagnostics, PIN log reading, config fixes."""
    import contextlib
    import io
    import json
    import os
    import tempfile

    from nexbridge import fixconfig, health, pinlog

    # --- health.diagnose: plain-word issues ------------------------------
    # Stale engine: "lmstudio" + LM down + llama up -> names the key to fix.
    cfg = {"engine": "lmstudio", "bind_host": "0.0.0.0",
           "public_url": "https://x.ts.net:8443", "roots": []}
    issues = health.diagnose(cfg, lm_reachable=False, llamacpp_reachable=True)
    check("diagnose flags a stale lmstudio engine",
          any('Chat engine is "lmstudio"' in i and '"engine"' in i
              for i in issues), str(issues))
    issues2 = health.diagnose({**cfg, "engine": "llamacpp"},
                              lm_reachable=False, llamacpp_reachable=True)
    check("diagnose is quiet when the engine is llamacpp",
          not any("Chat engine" in i for i in issues2), str(issues2))

    # Loopback bind without a public address.
    cfg3 = {"engine": "llamacpp", "bind_host": "127.0.0.1",
            "public_url": "", "roots": []}
    issues3 = health.diagnose(cfg3, lm_reachable=True, llamacpp_reachable=True)
    check("diagnose flags a loopback bind without public_url",
          any("public_url" in i for i in issues3), str(issues3))

    # File roots: one outside the project folder, one without a path.
    cfg4 = {"engine": "llamacpp", "bind_host": "0.0.0.0",
            "public_url": "https://x", "roots": [
                {"name": "elsewhere", "path": tempfile.gettempdir()},
                {"name": "ghost", "path": ""}]}
    issues4 = health.diagnose(cfg4, lm_reachable=True, llamacpp_reachable=True)
    check("diagnose flags a root outside the project folder",
          any("elsewhere" in i and "outside" in i for i in issues4),
          str(issues4))
    check("diagnose flags a root without a path",
          any("ghost" in i for i in issues4), str(issues4))

    # --- pinlog: the newest PIN box wins ----------------------------------
    def box(pin: str) -> str:
        return ("+---------------------------+\n"
                "|   Nex Bridge pairing PIN  |\n"
                "|                           |\n"
                "|          %s           |\n"
                "|                           |\n"
                "+---------------------------+\n" % pin)

    log = box("111111") + "noise\n" + box("222222") + box("333333")
    check("pinlog reads the newest PIN", pinlog.latest_pin(log) == "333333")
    check("pinlog returns None without a box",
          pinlog.latest_pin("nothing here") is None)

    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "bridge.log")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(box("424242"))
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = pinlog.main(["pinlog", path])
        check("pinlog CLI prints the PIN (exit 0)",
              rc == 0 and buf.getvalue().strip() == "424242")
        empty = os.path.join(td, "empty.log")
        with open(empty, "w", encoding="utf-8") as fh:
            fh.write("no boxes here\n")
        check("pinlog CLI exits 1 without a box",
              pinlog.main(["pinlog", empty]) == 1)

    # --- fixconfig: surgical edits ----------------------------------------
    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "config.json")
        # Missing engine + LM down + llama up -> fixed to llamacpp.
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"token": "tok", "engine": "",
                       "bind_host": "127.0.0.1",
                       "lmstudio_url": "http://127.0.0.1:1234",
                       "llamacpp_url": "http://127.0.0.1:8080/v1"}, fh)
        llama_answers = lambda url: url.endswith("/health")
        check("fixconfig fixes a missing engine",
              fixconfig.fix_engine(path, probe=llama_answers) == "fixed")
        with open(path, encoding="utf-8") as fh:
            raw = fh.read()
        check("fixconfig writes UTF-8 without a BOM",
              not raw.startswith("\ufeff"))
        fixed = json.loads(raw)
        check("fixconfig set engine=llamacpp", fixed["engine"] == "llamacpp")
        check("fixconfig kept every other key",
              fixed["token"] == "tok" and fixed["bind_host"] == "127.0.0.1"
              and fixed["llamacpp_url"] == "http://127.0.0.1:8080/v1")
        check("fixconfig leaves llamacpp alone",
              fixconfig.fix_engine(path, probe=llama_answers) == "unchanged")
        # Stale lmstudio but LM Studio answers -> unchanged.
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({**fixed, "engine": "lmstudio"}, fh)
        check("fixconfig keeps lmstudio while LM Studio answers",
              fixconfig.fix_engine(path, probe=lambda url: True) == "unchanged")
        # public_url fill.
        check("fixconfig fills public_url",
              fixconfig.set_public_url(path, "https://x.ts.net:8443") == "fixed")
        with open(path, encoding="utf-8") as fh:
            check("fixconfig wrote the public_url",
                  json.load(fh)["public_url"] == "https://x.ts.net:8443")
        check("fixconfig public_url is unchanged on re-run",
              fixconfig.set_public_url(path, "https://x.ts.net:8443")
              == "unchanged")
        check("fixconfig reports no-file",
              fixconfig.fix_engine(os.path.join(td, "gone.json")) == "no-file")


def main() -> int:
    # Dump all thread stacks if the test hangs (stderr, so it lands in the log).
    faulthandler.dump_traceback_later(120, exit=True)

    # In-process checks first (fast, no server needed).
    unit_tests()
    m17_unit_tests()

    # Fresh data dir so the default config (project-folder root) applies
    # deterministically on every run (M11).
    for name in ("config.json", "pairings.json", "settings.json"):
        try:
            os.remove(os.path.join("bridge/data", name))
        except OSError:
            pass

    # Mock Hermes dashboard (M14): WS RPC + REST reads on one server; the
    # bridge subprocess picks it up through config.json (load() merges
    # defaults, so the two agent keys are enough).
    agent_srv, agent_state = start_mock_agent()
    with open(os.path.join("bridge/data", "config.json"), "w", encoding="utf-8") as fh:
        json.dump({"agent_url": "http://127.0.0.1:%d" % agent_srv.server_address[1],
                   "agent_token": "agenttok"}, fh)

    proc = subprocess.Popen(
        [sys.executable, "bridge/nex_bridge.py", "--fake-llm",
         "--port", str(PORT), "--data-dir", "bridge/data"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        encoding="utf-8", errors="replace")
    trace = open("bridge/data/smoke_trace.txt", "w", encoding="utf-8")

    def step(text: str) -> None:
        trace.write(text + "\n")
        trace.flush()

    # Reader thread so the deadline loop below never blocks on readline.
    lines: "queue.Queue" = queue.Queue()

    def _pump() -> None:
        try:
            for line in proc.stdout:
                lines.put(line)
        finally:
            lines.put(None)

    threading.Thread(target=_pump, daemon=True).start()

    try:
        pin = None
        deadline = time.time() + 30
        while time.time() < deadline and pin is None:
            try:
                line = lines.get(timeout=1.0)
            except queue.Empty:
                continue
            if line is None:
                break
            OUT.write("[bridge] " + line.rstrip() + "\n")
            match = _PIN_RE.search(line)
            if match:
                pin = match.group(1)
        check("bridge started + PIN printed", pin is not None, str(pin))
        if pin is None:
            OUT.flush()
            sys.stdout.write(OUT.getvalue())
            return 1
        step("pin %s" % pin)
        wrong_pin = "999999" if pin != "999999" else "111111"
        status_code, ping = call("GET", "/ping")
        check("GET /ping", status_code == 200 and ping.get("app") == "nex-bridge")
        step("ping ok")

        status_code, bad = call("GET", "/v1/status")
        check("GET /v1/status without token -> 401",
              status_code == 401 and bad.get("error") == "unauthorized")

        status_code, wrong = call("POST", "/v1/pair",
                                  body={"pin": wrong_pin, "device": "tester"})
        check("wrong PIN -> 403", status_code == 403)

        status_code, pair = call("POST", "/v1/pair",
                                 body={"pin": pin, "device": "tester"})
        check("pair with PIN -> 200 + token",
              status_code == 200 and bool(pair.get("token")))
        token = pair.get("token")
        step("paired")
        check("pair returns addresses",
              isinstance(pair.get("addresses"), list) and len(pair["addresses"]) >= 1)

        status_code, st = call("GET", "/v1/status", token)
        check("GET /v1/status", status_code == 200 and st.get("fake") is True)
        check("GET /v1/status carries the M17 fields",
              isinstance(st.get("public_url"), str)
              and isinstance(st.get("bind_host"), str)
              and isinstance(st.get("issues"), list))

        status_code, sysinfo = call("GET", "/v1/system", token)
        check("GET /v1/system", status_code == 200 and "t" in sysinfo)

        status_code, hist = call("GET", "/v1/system/history?seconds=60", token)
        check("GET /v1/system/history",
              status_code == 200 and isinstance(hist.get("samples"), list))

        status_code, models = call("GET", "/v1/models", token)
        check("GET /v1/models (fake: 3 models, 1 loaded, 1 vision)",
              status_code == 200 and len(models.get("models", [])) == 3
              and any(m["loaded"] for m in models["models"])
              and any(m["vision"] for m in models["models"]))

        status_code, load = call("POST", "/v1/models/load", token,
                                 {"key": "fakellm_tiny3b", "context_length": 4096})
        check("POST /v1/models/load (~2 s fake)",
              status_code == 200 and load.get("ok") and load.get("seconds", 0) >= 1.5)

        status_code, unload = call("POST", "/v1/models/unload", token,
                                   {"key": "fakellm_tiny3b"})
        check("POST /v1/models/unload", status_code == 200 and unload.get("ok"))
        step("models ok")

        status_code, job = call("POST", "/v1/chat/jobs", token,
                                {"model": "fakellm_qwen4-8b-instruct",
                                 "messages": [{"role": "user", "content": "Hi"}],
                                 "params": {"temperature": 0.7}})
        check("POST /v1/chat/jobs -> 201 + job_id",
              status_code == 201 and bool(job.get("job_id")))
        job_id = job["job_id"]
        step("job submitted")

        # Disconnect after 10 deltas (TASK.md resume scenario).
        req = urllib.request.Request(BASE + "/v1/chat/jobs/" + job_id + "/stream?from=0",
                                     headers={"Authorization": "Bearer " + token})
        events1, _ = read_sse(req, max_deltas=10)
        check("first stream delivered 10 deltas then closed",
              events1["delta"] == 10 and events1["done"] == 0)

        status_code, partial = call("GET", "/v1/chat/jobs/" + job_id, token)
        check("GET job after disconnect",
              status_code == 200 and partial["state"] in ("running", "done"))
        step("disconnected, state=%s" % partial.get("state"))

        # Resume from delta 10 and read to the end.
        req = urllib.request.Request(
            BASE + "/v1/chat/jobs/" + job_id + "/stream?from=10",
            headers={"Authorization": "Bearer " + token})
        events, content_parts = read_sse(req)
        check("resume stream has deltas + exactly one done",
              events["delta"] > 0 and events["done"] == 1)
        resumed_text = "".join(content_parts)
        status_code, final = call("GET", "/v1/chat/jobs/" + job_id, token)
        check("resumed text equals GET job content",
              status_code == 200 and final["state"] == "done"
              and resumed_text == final.get("content"))
        check("job finished with stats",
              status_code == 200 and final.get("stats")
              and final["stats"].get("ttft_ms") is not None)
        step("resume ok")

        status_code, recent = call("GET", "/v1/chat/jobs", token)
        check("GET /v1/chat/jobs (recent)",
              status_code == 200 and len(recent.get("jobs", [])) >= 1)

        # Cancel a new job during its first-token wait (M11): the worker must
        # notice the cancel before the fake TTFT (~0.6 s) elapses and the job
        # must carry no deltas.
        status_code, job2 = call("POST", "/v1/chat/jobs", token,
                                 {"model": "fakellm_vision7b",
                                  "messages": [{"role": "user", "content": "long"}]})
        job_id2 = job2.get("job_id")
        t_cancel = time.time()
        status_code, cancel = call("POST", "/v1/chat/jobs/%s/cancel" % job_id2, token)
        check("cancel accepted", status_code == 200)
        cancelled_state = None
        cancelled = {}
        for _ in range(20):
            status_code, cancelled = call("GET", "/v1/chat/jobs/" + job_id2, token)
            cancelled_state = cancelled.get("state")
            if cancelled_state in ("done", "error", "cancelled"):
                break
            time.sleep(0.25)
        cancel_latency = time.time() - t_cancel
        check("cancel before first token (< TTFT, no deltas)",
              status_code == 200 and cancelled_state == "cancelled"
              and cancel_latency < 0.55 and cancelled.get("content") == "",
              "state=%s latency=%.2fs" % (cancelled_state, cancel_latency))

        status_code, roots = call("GET", "/v1/files/roots", token)
        check("GET /v1/files/roots (one project root)",
              status_code == 200 and isinstance(roots.get("roots"), list)
              and len(roots["roots"]) == 1)
        step("roots ok")

        root_name = roots["roots"][0]["name"] if roots.get("roots") else None
        root_path = None
        if root_name:
            # The API exposes root names only; resolve the path from config.
            try:
                with open("bridge/data/config.json", encoding="utf-8") as fh:
                    cfg_roots = json.load(fh).get("roots") or []
                root_path = next((r.get("path") for r in cfg_roots
                                  if r.get("name") == root_name), None)
            except (OSError, ValueError):
                pass
            if root_path is None:
                # config.json may carry only the agent keys (M14 tests);
                # the suite always runs from the project root.
                root_path = os.getcwd()
        if root_name:
            status_code, listing = call(
                "GET", "/v1/files/list?root=%s&path=" % root_name, token)
            names = {e["name"] for e in listing.get("entries", [])}
            check("GET /v1/files/list (project root)",
                  status_code == 200 and "NexAIHub" in names
                  and "bridge" in names)

            status_code, blist = call(
                "GET", "/v1/files/list?root=%s&path=bridge" % root_name, token)
            bnames = {e["name"] for e in blist.get("entries", [])}
            check("bridge listing hides data/ and config.json",
                  status_code == 200 and "nexbridge" in bnames
                  and "data" not in bnames and "config.json" not in bnames)

            status_code, docs = call(
                "GET", "/v1/files/list?root=%s&path=docs" % root_name, token)
            check("GET /v1/files/list (docs)",
                  status_code == 200
                  and any(e["name"] == "BRIDGE_API.md"
                          for e in docs.get("entries", [])))

            status_code, read = call(
                "GET", "/v1/files/read?root=%s&path=docs/BRIDGE_API.md"
                % root_name, token)
            check("GET /v1/files/read (markdown)",
                  status_code == 200 and read.get("language") == "markdown")

            status_code, bad_path = call(
                "GET", "/v1/files/read?root=%s&path=../secret.txt" % root_name, token)
            check("path traversal rejected (403/404)", status_code in (403, 404))

            status_code, case = call(
                "GET", "/v1/files/read?root=%s&path=readme.md"
                % root_name, token)
            check("case-insensitive path resolves", status_code == 200)

            status_code, dots = call(
                "GET", "/v1/files/read?root=%s&path=README.md." % root_name, token)
            check("trailing dot resolves to the file", status_code == 200)

            status_code, ads = call(
                "GET", "/v1/files/read?root=%s&path=README.md::$DATA"
                % root_name, token)
            check("NTFS ADS path resolves to the file", status_code == 200)

            status_code, sec = call(
                "GET", "/v1/files/read?root=%s&path=bridge/config.json"
                % root_name, token)
            check("secret file read blocked (403)", status_code == 403)

            status_code, sec2 = call(
                "GET", "/v1/files/read?root=%s&path=.env" % root_name, token)
            check("secret pattern read blocked (403)", status_code == 403)

            status_code, secw = call("POST", "/v1/files/write", token,
                                     {"root": root_name,
                                      "path": "bridge/config.json",
                                      "content": "x", "expected_modified": None})
            check("secret file write blocked (403)", status_code == 403)

            rel = "docs/_bridge_write_test.md"
            try:  # idempotent: a crashed run may have left the file behind
                os.remove(os.path.join(root_path or os.getcwd(),
                                       rel.replace("/", os.sep)))
            except OSError:
                pass
            status_code, wr = call("POST", "/v1/files/write", token,
                                   {"root": root_name, "path": rel,
                                    "content": "bridge write test\n",
                                    "expected_modified": None})
            check("POST /v1/files/write (new file)",
                  status_code == 200 and wr.get("ok"), str(status_code) + " " + str(wr)[:160])

            status_code, back = call(
                "GET", "/v1/files/read?root=%s&path=%s" % (root_name, rel), token)
            check("read back the written file",
                  status_code == 200 and back.get("content") == "bridge write test\n")

            status_code, conf = call("POST", "/v1/files/write", token,
                                     {"root": root_name, "path": rel,
                                      "content": "x", "expected_modified": 0})
            check("stale expected_modified -> 409 with disk modified",
                  status_code == 409 and conf.get("error") == "conflict"
                  and "modified" in conf,
                  str(status_code) + " " + str(conf)[:160])

            # M16 A2: an explicit overwrite (expected_modified None)
            # wins over the conflict.
            status_code, over = call("POST", "/v1/files/write", token,
                                     {"root": root_name, "path": rel,
                                      "content": "overwrite\n",
                                      "expected_modified": 0, "force": True})
            check("force overwrite beats a stale expected_modified",
                  status_code == 200 and over.get("ok"), str(status_code))

            if root_path:
                try:
                    os.remove(os.path.join(root_path, rel.replace("/", os.sep)))
                except OSError:
                    pass

            # --- quick open search (M16 A4) ---
            status_code, srch = call(
                "GET", "/v1/files/search?root=%s&q=BRIDGE_API" % root_name,
                token)
            check("GET /v1/files/search finds nested file",
                  status_code == 200
                  and any(h["path"] == "docs/BRIDGE_API.md"
                          for h in srch.get("results", [])),
                  str(status_code) + " " + str(srch)[:160])

            status_code, snone = call(
                "GET", "/v1/files/search?root=%s&q=zzz-no-such-file"
                % root_name, token)
            check("GET /v1/files/search no match -> empty results",
                  status_code == 200 and snone.get("results") == [])
            step("files ok")

            # --- git (M16 A3): read-only routes over the project repo ---
            from nexbridge import gitapi
            if gitapi.available():
                status_code, gstat = call(
                    "GET", "/v1/git/status?root=%s" % root_name, token)
                check("GET /v1/git/status (project repo)",
                      status_code == 200 and gstat.get("repo") is True
                      and isinstance(gstat.get("branch"), str),
                      str(status_code) + " " + str(gstat)[:160])
                step("git status ok")

                # A path that looks like a git option must stay a
                # pathspec: it lands after "--" in the fixed argv.
                dash_rel = "docs/-dash-file.md"
                dash_path = os.path.join(
                    root_path or os.getcwd(), dash_rel.replace("/", os.sep))
                try:
                    with open(dash_path, "w", encoding="utf-8") as fh:
                        fh.write("-dash content\n")
                    status_code, gdash = call(
                        "GET", "/v1/git/diff?root=%s&path=%s"
                        % (root_name, dash_rel), token)
                    check("git diff: leading-dash path stays a pathspec",
                          status_code == 200 and gdash.get("untracked") is True
                          and "-dash content" in gdash.get("diff", ""),
                          str(status_code) + " " + str(gdash)[:160])
                    status_code, gstat2 = call(
                        "GET", "/v1/git/status?root=%s" % root_name, token)
                    paths = {e["path"] for e in gstat2.get("entries", [])}
                    check("git status lists the new dash file as untracked",
                          status_code == 200 and dash_rel in paths,
                          str(sorted(paths))[:160])
                finally:
                    try:
                        os.remove(dash_path)
                    except OSError:
                        pass

                status_code, gsec = call(
                    "GET", "/v1/git/diff?root=%s&path=bridge/config.json"
                    % root_name, token)
                check("git diff: secret file blocked (403)",
                      status_code == 403, str(status_code))

                status_code, gtrav = call(
                    "GET", "/v1/git/diff?root=%s&path=../secret.txt"
                    % root_name, token)
                check("git diff: path traversal rejected (403)",
                      status_code == 403, str(status_code))

                # Untracked-or-tracked: must return 200 either way.
                status_code, gclean = call(
                    "GET",
                    "/v1/git/diff?root=%s&path=bridge/nexbridge/gitapi.py"
                    % root_name, token)
                check("git diff: new/tracked file returns 200 with diff key",
                      status_code == 200 and "diff" in gclean,
                      str(status_code) + " " + str(gclean)[:160])
                step("git ok")

        status_code, convs = call("GET", "/v1/conversations?since=0", token)
        check("GET /v1/conversations", status_code == 200 and "items" in convs)

        now = time.time()
        status_code, put = call("PUT", "/v1/conversations/conv-test-1", token,
                                {"id": "conv-test-1", "title": "Sync test",
                                 "updated_at": now})
        check("PUT conversation", status_code == 200 and put.get("ok"))

        status_code, older = call("PUT", "/v1/conversations/conv-test-1", token,
                                  {"id": "conv-test-1", "title": "Older",
                                   "updated_at": now - 100})
        check("PUT older -> 409 conflict", status_code == 409 and "server" in older)

        status_code, get_conv = call("GET", "/v1/conversations/conv-test-1", token)
        check("GET conversation",
              status_code == 200 and get_conv["title"] == "Sync test")

        status_code, dele = call("DELETE", "/v1/conversations/conv-test-1", token)
        status_code, tomb = call("GET", "/v1/conversations/conv-test-1", token)
        check("DELETE keeps tombstone", status_code == 200 and tomb.get("deleted") is True)
        step("conversations ok")

        status_code, ka = call("GET", "/v1/keepawake", token)
        check("GET /v1/keepawake", status_code == 200 and "enabled" in ka)

        status_code, ka_set = call("POST", "/v1/keepawake", token, {"enabled": True})
        check("POST /v1/keepawake", status_code == 200 and ka_set.get("enabled") is True)

        status_code, nf = call("GET", "/v1/chat/jobs/zzz", token)
        check("unknown job -> 404", status_code == 404)

        status_code, badjob = call("POST", "/v1/chat/jobs", token, {"model": "x"})
        check("bad job body -> 400", status_code == 400)

        # PIN lockout: wrong PINs (counting the one above) eventually replace
        # the PIN, and per-client cooldowns (M13) answer 429 while the
        # growing delay runs out.
        statuses = []
        for _ in range(5):
            status_code, _body = call("POST", "/v1/pair",
                                      body={"pin": wrong_pin, "device": "tester"})
            statuses.append(status_code)
        check("wrong PINs rotate then lock (403 then 429)",
              403 in statuses and statuses[-1] == 429, str(statuses))
        status_code, locked = call("POST", "/v1/pair",
                                   body={"pin": wrong_pin, "device": "tester"})
        check("pair while locked -> 429", status_code == 429)

        # Rate limiting (M13): failed token attempts grow a per-client
        # cooldown; any valid request resets it.
        status_code, rt = call("GET", "/v1/status", "wrong-token")
        check("bad token -> 401 + retry_after",
              status_code == 401 and rt.get("retry_after", 0) >= 1, str(rt))
        status_code, rl429 = call("GET", "/v1/status", "wrong-token")
        check("bad token while cooling -> 429",
              status_code == 429 and rl429.get("error") == "rate_limited",
              str(rl429))
        status_code, _ok = call("GET", "/v1/status", token)
        check("valid token resets the limiter", status_code == 200)
        status_code, _rt2 = call("GET", "/v1/status", "wrong-token")
        check("limiter reset -> 401 again", status_code == 401)

        # Header budget: oversized request headers get 431 (M11).
        import socket as _socket
        from nexbridge.server import _MAX_HEADER_BYTES
        sock = _socket.create_connection(("127.0.0.1", PORT), timeout=5)
        big = "y" * (_MAX_HEADER_BYTES + 1)
        sock.sendall(("GET /v1/ping HTTP/1.1\r\nHost: x\r\n"
                      "X-Big: %s\r\n\r\n" % big).encode("ascii"))
        resp_head = sock.recv(200).decode("utf-8", "replace")
        sock.close()
        check("oversized headers -> 431",
              resp_head.startswith("HTTP/1.1 431"),
              resp_head.splitlines()[0] if resp_head else "no response")
        step("lockout ok")

        # Agent relay (M14): everything goes to the mock dashboard.
        status_code, receipt = call("POST", "/v1/agent/tasks", token,
                                    {"prompt": "list files"})
        check("POST /v1/agent/tasks -> receipt",
              status_code == 200 and receipt.get("accepted") is True, str(receipt))
        check("mock saw prompt.submit with the text",
              any(s.get("text") == "list files" for s in agent_state["submits"]))

        status_code, _bad = call("POST", "/v1/agent/tasks", token, {"prompt": ""})
        check("empty prompt -> 400", status_code == 400)

        # The SSE feed carries the approval.request event the mock pushed.
        saw_approval = False
        req = urllib.request.Request(BASE + "/v1/agent/events?since=0",
                                     headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(req, timeout=30) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data: "):
                    continue
                try:
                    payload = json.loads(line[6:])
                except json.JSONDecodeError:
                    continue
                frame = payload.get("frame") or {}
                if frame.get("method") == "approval.request":
                    saw_approval = (frame.get("params") or {}).get("prompt_id") == "p1"
                    break
        check("GET /v1/agent/events carries approval.request", saw_approval)

        status_code, resp_body = call("POST", "/v1/agent/approvals/p1/respond", token,
                                      {"choice": "approve", "session_id": "s1"})
        check("POST /v1/agent/approvals/<id>/respond",
              status_code == 200 and resp_body.get("ok") is True)
        check("mock saw approval.respond with prompt_id + choice",
              any(r.get("prompt_id") == "p1" and r.get("choice") == "approve"
                  for r in agent_state["responds"]))

        status_code, _bad = call("POST", "/v1/agent/approvals/p1/respond", token,
                                 {"choice": ""})
        check("respond without choice -> 400", status_code == 400)

        status_code, sessions = call("GET", "/v1/agent/sessions", token)
        check("GET /v1/agent/sessions",
              status_code == 200
              and any(s.get("id") == "s1" for s in sessions.get("sessions", [])))

        status_code, msgs = call("GET", "/v1/agent/sessions/s1/messages", token)
        check("GET /v1/agent/sessions/s1/messages",
              status_code == 200 and len(msgs.get("messages", [])) == 2)

        status_code, intr = call("POST", "/v1/agent/interrupt", token,
                                 {"session_id": "s1"})
        check("POST /v1/agent/interrupt",
              status_code == 200 and intr.get("ok") is True)
        step("agent ok")

        # --- pairing survives a bridge restart (M16 p0) ---
        # Terminate the server, start a fresh one over the SAME data dir:
        # the token issued before the restart must still authenticate,
        # so the PIN is only ever needed once per device.
        step("restart")
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        proc = subprocess.Popen(
            [sys.executable, "bridge/nex_bridge.py", "--fake-llm",
             "--port", str(PORT), "--data-dir", "bridge/data"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ready = False
        for _ in range(40):
            try:
                code, _ping = call("GET", "/ping", timeout=2)
                ready = code == 200
                break
            except OSError:
                time.sleep(0.25)
        check("restarted bridge answers /ping", ready)
        status_code, st = call("GET", "/v1/status", token)
        check("pairing token survives bridge restart (PIN only once)",
              status_code == 200 and st.get("fake") is True)
        status_code, bad = call("GET", "/v1/status", "wrongtoken")
        check("unknown token still 401 after restart", status_code == 401)
    finally:
        proc.terminate()
        agent_srv.shutdown()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        try:
            trace.close()
        except OSError:
            pass

    OUT.write("\n")
    if FAILURES:
        OUT.write("FAILED: " + ", ".join(FAILURES) + "\n")
    else:
        OUT.write("ALL BRIDGE TESTS PASSED\n")
    sys.stdout.write(OUT.getvalue())
    return 0 if not FAILURES else 1


if __name__ == "__main__":
    raise SystemExit(main())