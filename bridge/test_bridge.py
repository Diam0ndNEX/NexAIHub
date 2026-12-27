"""Bridge test: start the bridge with --fake-llm on a free port and walk
the whole M19 API (pairing, status, system, services, commands,
terminal, model speed, chat jobs, keep awake). Prints ALL BRIDGE TESTS
PASSED when green.

The services tests start real tiny fake services (bridge/fake_service.py)
on spare ports - never the real Basalt on 8080.
"""

from __future__ import annotations

import atexit
import faulthandler
import http.client
import io
import json
import os
import queue
import re
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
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


# A command that just waits, for the shell each platform really uses.
SLEEP_30 = "Start-Sleep -Seconds 30" if os.name == "nt" else "sleep 30"


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


PORT = free_port()
BASE = "http://127.0.0.1:%d" % PORT


def bridge_version() -> str:
    """The version the bridge package itself declares — the HTTP checks
    compare against this instead of hardcoding, so version bumps do not
    break the suite."""
    sys.path.insert(0, "bridge")
    from nexbridge import VERSION
    return VERSION


def unit_tests() -> None:
    """In-process checks for pure bridge logic (no server needed)."""
    sys.path.insert(0, "bridge")

    # --- model speed line parsing (M19) ---------------------------------
    from nexbridge.modelspeed import parse_speed_line
    parsed = parse_speed_line(
        "2026-12-19 10:00:00 done: prompt=120 completion=340 "
        "pp=123.4t/s tg=45.6t/s acc=87.5%")
    check("speed line: pp/tg/acc parsed",
          parsed == {"pp_tps": 123.4, "tg_tps": 45.6, "acc_pct": 87.5},
          str(parsed))
    partial = parse_speed_line("done: tg=12.0t/s")
    check("speed line: missing pieces stay None",
          partial == {"pp_tps": None, "tg_tps": 12.0, "acc_pct": None},
          str(partial))
    check("speed line: no 'done' -> None",
          parse_speed_line("loading checkpoint pp=9.9t/s") is None)
    check("speed line: 'done' without values -> None",
          parse_speed_line("done: all ok") is None)

    # --- services config parsing (M19) ----------------------------------
    import tempfile
    from nexbridge.services import (ServiceConflict, ServiceDef,
                                    ServiceManager, load_definitions,
                                    parse_definitions)
    defs, errors = parse_definitions([
        {"id": "a", "name": "A", "port": "8080", "log": "x.log"},
        {"id": "a"},                      # duplicate id
        {"name": "no id"},                # skipped
        {"id": "b", "process": "foo.exe"},
    ])
    check("parse_definitions: ids/names/ports",
          len(defs) == 2 and defs[0].id == "a" and defs[0].port == 8080
          and defs[0].log == "x.log" and defs[1].process == "foo.exe"
          and defs[1].controllable is False,
          str([(d.id, d.port) for d in defs]))
    check("parse_definitions: duplicate + missing id reported",
          len(errors) == 2, str(errors))
    conflict = ServiceConflict(ServiceDef({"id": "b", "port": 8080}),
                               [ServiceDef({"id": "a", "name": "A"})])
    check("ServiceConflict message names the owner",
          "A" in str(conflict) and "8080" in str(conflict), str(conflict))

    with tempfile.TemporaryDirectory() as tmp:
        # real file wins over the example
        with open(os.path.join(tmp, "services.json"), "w",
                  encoding="utf-8") as fh:
            json.dump({"services": [{"id": "real"}]}, fh)
        with open(os.path.join(tmp, "services.example.json"), "w",
                  encoding="utf-8") as fh:
            json.dump({"services": [{"id": "example"}]}, fh)
        items, error = load_definitions(tmp, "services")
        check("load_definitions: real file wins, no error",
              items == [{"id": "real"}] and error is None, str(items))
        # missing real file -> example with a note
        os.remove(os.path.join(tmp, "services.json"))
        items, error = load_definitions(tmp, "services")
        check("load_definitions: falls back to the example",
              items == [{"id": "example"}] and error is not None
              and "example" in error, str((items, error)))
        # broken file -> error, empty list
        with open(os.path.join(tmp, "services.json"), "w",
                  encoding="utf-8") as fh:
            fh.write("{not json")
        items, error = load_definitions(tmp, "services")
        check("load_definitions: broken file reports an error",
              items == [] and error is not None, str((items, error)))
        os.remove(os.path.join(tmp, "services.json"))
        os.remove(os.path.join(tmp, "services.example.json"))
        items, error = load_definitions(tmp, "services")
        check("load_definitions: no files at all -> empty, silent",
              items == [] and error is None, str((items, error)))

        # log tail
        log_path = os.path.join(tmp, "x.log")
        with open(log_path, "w", encoding="utf-8") as fh:
            for i in range(100):
                fh.write("line %d\n" % i)
        tail = ServiceManager.log_tail(log_path, max_bytes=1024, lines=5)
        check("log_tail: last lines of the file",
              tail == ["line 95", "line 96", "line 97", "line 98",
                       "line 99"], str(tail))
        check("log_tail: missing file -> empty",
              ServiceManager.log_tail(os.path.join(tmp, "gone.log")) == [])

    # port probing against a live socket
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        probe_port = listener.getsockname()[1]
        check("port_open: true for a listening port",
              ServiceManager.port_open(probe_port))
    check("port_open: false for a closed port",
          not ServiceManager.port_open(probe_port))

    # --- saved command loading (M19) ------------------------------------
    from nexbridge.commands import load_commands
    with tempfile.TemporaryDirectory() as tmp:
        with open(os.path.join(tmp, "commands.json"), "w",
                  encoding="utf-8") as fh:
            json.dump({"commands": [
                {"id": "ok", "name": "OK", "command": "echo hi",
                 "timeout_s": "12", "confirm": True},
                {"id": "ok", "command": "dup"},          # duplicate
                {"id": "no-cmd", "name": "x"},            # no command
                {"command": "no id"},                     # no id
                {"id": "capped", "command": "x", "timeout_s": 9999},
            ]}, fh)
        cmds, error = load_commands(tmp)
        check("load_commands: validated list",
              len(cmds) == 2 and cmds[0]["id"] == "ok"
              and cmds[0]["timeout_s"] == 12 and cmds[0]["confirm"]
              and cmds[1]["timeout_s"] == 600
              and error is None, str(cmds))

    # --- llama-server / Basalt engine against a mock server (M12/M19) ---
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    from nexbridge.engine import FakeEngine, LlamaCppEngine, make_engine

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
    check("llamacpp default_model", eng.default_model() == "mockllm_qwen4-8b")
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
    dead = LlamaCppEngine({"llamacpp_url": "http://127.0.0.1:1/v1"})
    check("llamacpp unreachable", dead.reachable() is False
          and dead.models()["models"] == []
          and dead.default_model() == "default")
    msrv.shutdown()

    # --- cancel closes the upstream stream during a long wait (M11) ---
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
    slow_eng = LlamaCppEngine(
        {"llamacpp_url": "http://127.0.0.1:%d/v1" % srv.server_address[1]})
    stop = threading.Event()
    threading.Thread(target=lambda: (time.sleep(0.3), stop.set()),
                     daemon=True).start()
    chunks = []
    t0 = time.time()
    for chunk in slow_eng.chat_stream("mock-model",
                                      [{"role": "user", "content": "hi"}], {},
                                      should_stop=stop.is_set):
        chunks.append(chunk)
    cancel_elapsed = time.time() - t0
    check("cancel during long wait stops upstream reads",
          cancel_elapsed < 1.0 and len(chunks) == 0,
          "elapsed=%.2fs chunks=%d" % (cancel_elapsed, len(chunks)))
    srv.shutdown()

    # --- engine selection + fake engine (M19) ---------------------------
    check("make_engine default is llamacpp",
          isinstance(make_engine({}), LlamaCppEngine))
    check("make_engine fake -> FakeEngine",
          isinstance(make_engine({}, fake=True), FakeEngine))
    fake_eng = FakeEngine({})
    check("FakeEngine models/reachable",
          fake_eng.reachable() is True
          and len(fake_eng.models()["models"]) == 3
          and fake_eng.default_model() == "fakellm_qwen4-8b-instruct")
    fchunks = list(fake_eng.chat_stream("m",
                                        [{"role": "user", "content": "hi"}],
                                        {}))
    check("FakeEngine streams content + reasoning",
          any(c.get("r") for c in fchunks)
          and any(c.get("c") for c in fchunks))

    # --- timings-driven speed (M12, still used by jobs) -----------------
    from nexbridge.jobs import JobManager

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

    # --- per-client rate limiter (M13) ----------------------------------
    from nexbridge import config
    from nexbridge.ratelimit import RateLimiter
    check("default bind_host is loopback",
          config.default_config()["bind_host"] == "127.0.0.1")
    check("M19 defaults: terminal off, chat_model empty",
          config.default_config()["terminal_enabled"] is False
          and config.default_config()["chat_model"] == "")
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

    # --- store: hashed tokens, migration, throttled pairings writes (M11) -
    from nexbridge.store import Store, _token_hash, sanitize_conv_id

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

    check("sanitize_conv_id keeps [A-Za-z0-9_-], caps at 64",
          sanitize_conv_id("abc-123_XY") == "abc-123_XY"
          and sanitize_conv_id("a b/c.d") == "abcd"
          and sanitize_conv_id("x" * 100) == "x" * 64
          and sanitize_conv_id("") == "conv",
          sanitize_conv_id("a b/c.d"))

    # --- health diagnostics (M19) ---------------------------------------
    from nexbridge import health
    issues = health.diagnose({"bind_host": "0.0.0.0",
                              "public_url": "https://x.ts.net:8443"},
                             llamacpp_reachable=True)
    check("diagnose: quiet when reachable + public", issues == [],
          str(issues))
    issues = health.diagnose({"bind_host": "127.0.0.1", "public_url": ""},
                             llamacpp_reachable=True)
    check("diagnose: loopback without public_url",
          any("public_url" in i for i in issues), str(issues))
    issues = health.diagnose({"bind_host": "0.0.0.0",
                              "public_url": "https://x"},
                             llamacpp_reachable=False)
    check("diagnose: down model server mentioned",
          any("model server" in i.lower() for i in issues), str(issues))


def m17_unit_tests() -> None:
    """M17: PIN log reading, config fixes (still part of the bridge)."""
    import contextlib
    import tempfile

    from nexbridge import fixconfig, pinlog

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

    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "config.json")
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
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({**fixed, "engine": "lmstudio"}, fh)
        check("fixconfig keeps lmstudio while LM Studio answers",
              fixconfig.fix_engine(path, probe=lambda url: True) == "unchanged")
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


def m20_unit_tests() -> None:
    """M20 pure-function checks: schedules, command management, events,
    power. No server needed."""
    import datetime
    from nexbridge import power as power_mod
    from nexbridge.commands import slugify
    from nexbridge.events import EventHub, Watcher
    from nexbridge.scheduler import Scheduler, next_run_for, parse_at

    # --- parse_at -----------------------------------------------------
    check("parse_at accepts HH:MM",
          parse_at("09:30") == (9, 30) and parse_at("00:00") == (0, 0)
          and parse_at("23:59") == (23, 59))
    check("parse_at rejects junk",
          parse_at("24:00") is None and parse_at("9:3") is None
          and parse_at("") is None and parse_at(None) is None
          and parse_at("noon") is None)

    # --- slugify --------------------------------------------------------
    check("slugify normalizes ids",
          slugify("Restart Basalt!") == "restart-basalt"
          and slugify("  ") == "" and slugify("a" * 100) == "a" * 64)

    # --- next_run_for ----------------------------------------------------
    now = 1_000_000.0
    sched = {"mode": "interval", "created": now - 5, "last_run": None,
             "every_minutes": 30}
    check("interval: first run is immediate",
          abs(next_run_for(sched, now) - (now - 5)) < 0.001)
    sched["last_run"] = now - 60
    check("interval: next run is last_run + every_minutes",
          abs(next_run_for(sched, now) - (now - 60 + 1800)) < 0.001)

    base = datetime.datetime(2026, 12, 19, 9, 0, 0)  # a Saturday
    now_ts = base.timestamp()
    daily = {"mode": "daily", "at": "09:30"}
    check("daily: before the time -> today",
          abs(next_run_for(daily, now_ts)
              - base.replace(hour=9, minute=30).timestamp()) < 1)
    later = base.replace(hour=10, minute=0).timestamp()
    check("daily: after the time -> tomorrow",
          abs(next_run_for(daily, later)
              - base.replace(hour=9, minute=30).timestamp() - 86400) < 1)

    weekly_sun = {"mode": "weekly", "at": "09:30", "day": 0}
    nxt = next_run_for(weekly_sun, now_ts)
    check("weekly: rolls to the right weekday (Saturday -> Sunday)",
          datetime.datetime.fromtimestamp(nxt).weekday() == 6)
    weekly_sat = {"mode": "weekly", "at": "09:30", "day": 6}
    nxt_sat = next_run_for(weekly_sat, now_ts)
    check("weekly: same-day future time stays today",
          datetime.datetime.fromtimestamp(nxt_sat).weekday() == 5
          and abs(nxt_sat
                  - base.replace(hour=9, minute=30).timestamp()) < 1)
    check("weekly: past time rolls a week",
          abs(next_run_for(weekly_sat, later)
              - base.replace(hour=9, minute=30).timestamp()
              - 7 * 86400) < 1)

    # --- EventHub ---------------------------------------------------------
    hub = EventHub()
    sid_a, qa = hub.subscribe()
    _sid_b, qb = hub.subscribe()
    hub.publish("x", {"a": 1})
    check("EventHub fans out to every subscriber",
          qa.get_nowait()["data"] == {"a": 1}
          and qb.get_nowait()["data"] == {"a": 1})
    hub.unsubscribe(sid_a)
    hub.publish("x", {"a": 2})
    check("unsubscribe stops delivery", qa.empty()
          and qb.get_nowait()["data"] == {"a": 2})
    _sid_c, qc = hub.subscribe()
    for i in range(150):
        hub.publish("x", {"i": i})
    check("slow subscriber drops oldest, keeps the newest",
          qc.qsize() == 100 and qc.get_nowait()["data"] == {"i": 50})

    # --- Watcher: service_state + battery thresholds ----------------------
    published = []

    class _FakeHub:
        def publish(self, event_type, payload):
            published.append((event_type, payload))

    services_state = [{"id": "s1", "name": "S1", "running": True,
                       "pid": 1}]
    watcher = Watcher(lambda: services_state, lambda: None, _FakeHub())
    watcher.check_services()
    check("watcher: baseline publishes nothing", published == [])
    services_state[0]["running"] = False
    watcher.check_services()
    check("watcher: service_state on a running change",
          len(published) == 1 and published[0][0] == "service_state"
          and published[0][1]["id"] == "s1"
          and published[0][1]["running"] is False)

    published.clear()
    battery = {"percent": 80.0, "on_ac": True, "charging": False}
    bwatcher = Watcher(lambda: [], lambda: battery, _FakeHub())
    bwatcher.check_battery()
    check("watcher: battery baseline publishes nothing", published == [])
    battery = {"percent": 80.0, "on_ac": False, "charging": False}
    bwatcher.check_battery()
    check("watcher: unplugged -> on_battery",
          len(published) == 1 and published[0][1]["why"] == "on_battery")
    published.clear()
    battery = {"percent": 19.0, "on_ac": False, "charging": False}
    bwatcher.check_battery()
    check("watcher: dropping to <=20% -> low_battery",
          len(published) == 1 and published[0][1]["why"] == "low_battery")
    published.clear()
    battery = {"percent": 18.0, "on_ac": False, "charging": False}
    bwatcher.check_battery()
    check("watcher: steady below 20% publishes nothing", published == [])
    published.clear()
    battery = {"percent": 9.0, "on_ac": False, "charging": False}
    bwatcher.check_battery()
    check("watcher: dropping to <=10% -> low_battery",
          len(published) == 1 and published[0][1]["why"] == "low_battery")
    published.clear()
    battery = {"percent": 9.0, "on_ac": True, "charging": True}
    bwatcher.check_battery()
    whys = {p.get("why") for _t, p in published}
    check("watcher: plugged in + charging -> both events",
          whys == {"plugged_in", "charging_resumed"})

    # --- power -------------------------------------------------------------
    if os.name == "nt":
        check("power: Windows argv shapes",
              power_mod.power_command("restart", 5)
              == ["shutdown", "/r", "/t", "5"]
              and power_mod.power_command("shutdown", 0)
              == ["shutdown", "/s", "/t", "0"]
              and power_mod.power_command("sleep", 0)[0] == "rundll32.exe"
              and power_mod.cancel_command() == ["shutdown", "/a"])
        check("power: dry_run does not execute",
              power_mod.run_power("restart", 5, dry_run=True)
              .get("dry_run") is True)
    check("power: unknown action is refused",
          power_mod.run_power("explode").get("ok") is False)
    uptime = power_mod.system_uptime_s()
    check("power: uptime is None or positive",
          uptime is None or uptime > 0)

    # --- Scheduler: validation + persistence -------------------------------
    fake_commands = [{"id": "c1", "name": "C1", "command": "echo",
                      "timeout_s": 15, "confirm": False, "cwd": None}]
    td = tempfile.mkdtemp(prefix="nexai-sched-test-")
    try:
        sched_store = Scheduler(td, command_provider=lambda: fake_commands)
        made = sched_store.create({"command_id": "c1", "mode": "interval",
                                   "every_minutes": 5})
        check("scheduler: create interval",
              made["mode"] == "interval" and made["every_minutes"] == 5
              and made["enabled"] is True and bool(made["id"]))
        for bad, why in (
                ({"command_id": "ghost", "mode": "interval"},
                 "unknown command"),
                ({"command_id": "c1", "mode": "hourly"}, "bad mode"),
                ({"command_id": "c1", "mode": "interval",
                  "every_minutes": 0}, "zero interval"),
                ({"command_id": "c1", "mode": "daily"}, "daily without at"),
                ({"command_id": "c1", "mode": "daily", "at": "9:3"},
                 "malformed at"),
                ({"command_id": "c1", "mode": "weekly", "at": "09:00"},
                 "weekly without day"),
                ({"command_id": "c1", "mode": "weekly", "at": "09:00",
                  "day": 9}, "day out of range"),
        ):
            try:
                sched_store.create(bad)
                check("scheduler rejects: %s" % why, False)
            except ValueError:
                check("scheduler rejects: %s" % why, True)
        listed = sched_store.list_schedules()["schedules"]
        check("scheduler: list shows the command name",
              len(listed) == 1 and listed[0]["command_name"] == "C1"
              and listed[0]["missing_command"] is False)
        reloaded = Scheduler(td, command_provider=lambda: fake_commands)
        check("scheduler: persists to schedules.json and reloads",
              len(reloaded.list_schedules()["schedules"]) == 1)
        reloaded.toggle(made["id"], False)
        check("scheduler: toggle off persists",
              reloaded.list_schedules()["schedules"][0]["enabled"] is False)
        reloaded.delete(made["id"])
        check("scheduler: delete",
              len(reloaded.list_schedules()["schedules"]) == 0)
        try:
            reloaded.delete("nope")
            check("scheduler: delete unknown -> KeyError", False)
        except KeyError:
            check("scheduler: delete unknown -> KeyError", True)
    finally:
        shutil.rmtree(td, ignore_errors=True)


def m21_unit_tests() -> None:
    """M21: in-process checks for the new bridge logic (no server)."""
    # --- M21 bug 8: Basalt /metrics -> speed entries --------------------
    from nexbridge.modelspeed import parse_metrics_requests
    seen: set = set()
    payload = {"requests": [
        {"id": "r1", "time": 1797684585.0, "prompt_tokens": 1000,
         "reused": 0, "prompt_ms": 2000, "output_tokens": 50,
         "decode_tok_s": 40.0, "drafts_offered": 100,
         "drafts_accepted": 80},
        {"id": "r2", "time": 1797684600.0, "prompt_tokens": 800,
         "reused": 800, "prompt_ms": 100, "output_tokens": 10,
         "decode_tok_s": 30.0, "drafts_offered": 0, "drafts_accepted": 0},
        {"id": "r3", "prompt_tokens": 500, "reused": 0, "prompt_ms": 0,
         "output_tokens": 0, "decode_tok_s": None},
    ]}
    entries = parse_metrics_requests(payload, seen)
    check("metrics: two finished requests become entries",
          len(entries) == 2, str(entries))
    e1 = entries[0] if entries else {}
    check("metrics: generation speed is the request's decode_tok_s",
          e1.get("tg_tps") == 40.0 and e1.get("t") == 1797684585.0,
          str(e1))
    check("metrics: prompt speed = fresh tokens / prompt_ms",
          e1.get("pp_tps") == 500.0, str(e1))  # 1000 fresh / 2.0 s
    check("metrics: drafts acceptance percent", e1.get("acc_pct") == 80.0,
          str(e1))
    e2 = entries[1] if len(entries) > 1 else {}
    check("metrics: fully cached prompt has no prompt speed",
          e2.get("pp_tps") is None, str(e2))
    check("metrics: seen set guards against double recording",
          parse_metrics_requests(payload, seen) == []
          and {s.split("@")[0] for s in seen} == {"r1", "r2"}, str(seen))
    check("metrics: request without speed is skipped, not marked",
          "r3" not in seen)
    payload["requests"][2]["decode_tok_s"] = 25.0
    payload["requests"][2]["output_tokens"] = 5
    later = parse_metrics_requests(payload, seen)
    check("metrics: a skipped request is picked up when it finishes",
          len(later) == 1 and later[0]["request_id"] == "r3", str(later))

    # --- M21 bug 1: the editing gate ------------------------------------
    from nexbridge.server import Bridge
    b = Bridge.__new__(Bridge)
    b.cfg = {}
    check("gate: off when both switches are off",
          b.commands_editable() is False)
    b.cfg = {"terminal_enabled": True}
    check("gate: terminal_enabled allows editing",
          b.commands_editable() is True)
    b.cfg = {"terminal_enabled": False, "commands_editable": True}
    check("gate: commands_editable alone allows editing",
          b.commands_editable() is True)

    # --- config defaults (M21) -------------------------------------------
    from nexbridge import config as config_mod
    defaults = config_mod.default_config()
    check("config: commands_editable defaults to off",
          defaults["commands_editable"] is False)
    check("config: basalt_metrics_url defaults to empty",
          defaults["basalt_metrics_url"] == "")

    # --- M21 bug 6: status_command parsing --------------------------------
    tmp = tempfile.mkdtemp(prefix="nexai-m21-")
    from nexbridge.services import ServiceDef, ServiceManager
    mgr = ServiceManager(tmp)
    defn = ServiceDef({"id": "gw", "name": "GW",
                       "status_command": "hermes gateway status"})
    answers = {"hermes gateway status":
               "\u2713 Windows login item installed.\n"
               "\u2713 Gateway process running (PID: 21172)\n"}
    mgr._run = lambda cmd, timeout=8: answers.get(cmd, "")
    probe = mgr.status_probe(defn)
    check("status: 'Gateway process running (PID: N)' -> running + pid",
          probe == (True, 21172), str(probe))
    answers["hermes gateway status"] = "Gateway is not running.\n"
    mgr._status_cache.clear()
    probe = mgr.status_probe(defn)
    check("status: stopped output -> not running",
          probe == (False, None), str(probe))
    answers["hermes gateway status"] = "Running manually\n"
    mgr._status_cache.clear()
    check("status: 'Running manually' counts as running",
          mgr.status_probe(defn)[0] is True)

    # --- M21 bug 5: the state machine -------------------------------------
    health_defn = ServiceDef({"id": "basalt", "name": "B", "port": 8080,
                              "health_url": "http://127.0.0.1:8080/health",
                              "start": {"command": "x"}})
    mgr.health = lambda d: {"loaded": False, "loading": True}
    state, _elapsed = mgr._compute_state(health_defn, True, None)
    check("state: port open but health not loaded -> loading",
          state == "loading", state)
    mgr.health = lambda d: {"loaded": True}
    state, _elapsed = mgr._compute_state(health_defn, True, None)
    check("state: health loaded -> ready", state == "ready", state)
    # A started process that died before becoming ready is crashed:
    mgr._reached_ready.clear()   # the "ready" check above primed it
    mgr._spawned["basalt"] = (4242, time.time() - 5.0)
    mgr.pid_alive = lambda pid: False
    state, elapsed = mgr._compute_state(health_defn, False,
                                        mgr._spawned["basalt"])
    check("state: died before ready -> crashed with elapsed time",
          state == "crashed" and elapsed is not None and elapsed >= 4.0,
          "%s %s" % (state, elapsed))
    # ...but one that became ready and later stopped is stopped:
    mgr._reached_ready.add("basalt")
    state, _elapsed = mgr._compute_state(health_defn, False,
                                         mgr._spawned["basalt"])
    check("state: ready once, died later -> stopped", state == "stopped",
          state)
    # Status-command services never use the pid state machine:
    gw = ServiceDef({"id": "gw2", "name": "G", "status_command": "x"})
    state, _elapsed = mgr._compute_state(gw, False, None)
    check("state: status-command service stopped -> stopped",
          state == "stopped", state)

    # --- M21 bug 7: which buttons a card offers ----------------------------
    plain = ServiceDef({"id": "p", "name": "P", "start": {"command": "x"}})
    status_only = ServiceDef({"id": "s", "name": "S", "status_only": True,
                              "start": {"command": "x"}})
    no_start = ServiceDef({"id": "n", "name": "N"})
    check("buttons: controllable service -> start/stop/restart",
          ServiceManager._actions_for(plain) == ["start", "stop", "restart"]
          and plain.controllable is True)
    check("buttons: status-only -> none",
          ServiceManager._actions_for(status_only) == []
          and status_only.controllable is False)
    check("buttons: no start command -> none",
          ServiceManager._actions_for(no_start) == [])

    # --- ServiceDef parsing of the M21 fields ------------------------------
    full = ServiceDef({"id": "x", "name": "X", "status_command": "sc",
                       "status": {"command": "from-status-dict"},
                       "restart": {"command": "rc"},
                       "status_only": True})
    check("ServiceDef: status_command / restart / status_only parse",
          full.status_command == "sc" and full.restart_command == "rc"
          and full.status_only is True)
    via_dict = ServiceDef({"id": "y", "status": {"command": "dc"}})
    check("ServiceDef: status.command fallback parses",
          via_dict.status_command == "dc")
    shutil.rmtree(tmp, ignore_errors=True)

    # --- M21 phase 2: streaming terminal jobs -----------------------------
    from nexbridge.termjobs import TerminalJobs
    tj = TerminalJobs()
    job = tj.submit("echo unit-job-marker", 20)
    done = False
    for _ in range(200):     # PowerShell can need seconds to start
        out = job.output(0)
        if out["state"] == "done":
            done = True
            break
        time.sleep(0.1)
    check("termjob: short command finishes with its output",
          done and "unit-job-marker" in out["output"]
          and out["exit_code"] == 0, str(out)[:200])
    check("termjob: offsets return nothing new when caught up",
          job.output(out["total"])["output"] == "")
    check("termjob: unknown id is None", tj.get("zzz") is None)
    slow = tj.submit(SLEEP_30, 60)
    time.sleep(1.0)
    check("termjob: cancel stops a running command", slow.cancel() is True)
    for _ in range(40):
        if slow.output(0)["state"] == "done":
            break
        time.sleep(0.1)
    out = slow.output(0)
    check("termjob: cancelled command reports done + cancelled",
          out["state"] == "done" and out["cancelled"] is True, str(out)[:200])

    # --- M21 phase 2: the 24 h coarse history ring ------------------------
    from nexbridge.sysinfo import Sampler
    sampler = Sampler()
    sampler._collector.sample = lambda: {
        "t": time.time(), "gpu": None, "cpu_pct": None,
        "ram_used_mb": 1, "ram_total_mb": 2, "ram_available_mb": 3,
        "battery": None}
    for _ in range(30):
        sampler._sample_now()
    check("history: 30 fine samples keep 2 coarse ones",
          len(sampler._coarse) == 2, str(len(sampler._coarse)))
    check("history: a 6 h request answers from the coarse ring",
          len(sampler.history(6 * 3600)) == 2)
    check("history: a 60 s request answers from the fine ring",
          len(sampler.history(60)) == 30)

    # --- M21 phase 2: the log viewer tail ----------------------------------
    tmp2 = tempfile.mkdtemp(prefix="nexai-m21-log-")
    log_path = os.path.join(tmp2, "svc.log")
    with open(log_path, "w", encoding="utf-8") as fh:
        for i in range(50):
            fh.write("line %02d\n" % i)
    with open(os.path.join(tmp2, "services.json"), "w",
              encoding="utf-8") as fh:
        json.dump({"services": [{"id": "x", "name": "X", "log": log_path}]},
                  fh)
    mgr2 = ServiceManager(tmp2)
    tail = mgr2.log_lines("x", 10)
    check("log viewer: the last 10 lines with truncated=true",
          tail["lines"] == ["line %02d" % i for i in range(40, 50)]
          and tail["truncated"] is True, str(tail)[:200])
    check("log viewer: asking for more than exists returns all",
          len(mgr2.log_lines("x", 5000)["lines"]) == 50
          and mgr2.log_lines("x", 5000)["truncated"] is False)
    try:
        mgr2.log_lines("nosuch", 10)
        check("log viewer: unknown service raises KeyError", False)
    except KeyError:
        check("log viewer: unknown service raises KeyError", True)
    shutil.rmtree(tmp2, ignore_errors=True)

    # --- M21 phase 2: the scheduler reloads after a backup import ---------
    from nexbridge.scheduler import Scheduler
    tmp3 = tempfile.mkdtemp(prefix="nexai-m21-sched-")
    sched = Scheduler(tmp3)
    with open(os.path.join(tmp3, "schedules.json"), "w",
              encoding="utf-8") as fh:
        json.dump({"schedules": [{"id": "s1", "command_id": "c1"}]}, fh)
    sched.reload()
    check("scheduler: reload() picks up an imported schedules.json",
          any(s.get("id") == "s1" for s in sched._schedules),
          str(sched._schedules))
    shutil.rmtree(tmp3, ignore_errors=True)


def m21_p3_unit_tests() -> None:
    """M21 phase 3 pure-logic checks: speed test math, watchdog,
    ntfy, process parsing, store rotation. No server needed."""
    from nexbridge.ntfy import NtfyClient
    from nexbridge.processes import parse_gpu_csv, parse_process_csv
    from nexbridge.speedtest import (SpeedTester, median_tps, parse_hhmm,
                                     slowdown)
    from nexbridge.store import Store, _token_hash
    from nexbridge.watchdog import Watchdog

    # --- speed test math -------------------------------------------------
    check("speedtest: parse_hhmm",
          parse_hhmm("09:30") == (9, 30) and parse_hhmm("25:00") is None
          and parse_hhmm("noon") is None and parse_hhmm("") is None)
    entries = [{"gen_tps": 40.0}, {"gen_tps": 42.0}, {"gen_tps": 41.0}]
    check("speedtest: median of the last runs",
          median_tps(entries) == 41.0)
    check("speedtest: baseline needs 3 runs",
          median_tps(entries[:2]) is None)
    warn = slowdown(20.0, 40.0)
    check("speedtest: 50% of usual -> slowdown warning",
          warn is not None and warn["ratio"] == 0.5
          and warn["suggest_restart"] is True
          and "restart" in warn["message"], str(warn))
    check("speedtest: 80% of usual -> no warning",
          slowdown(32.0, 40.0) is None)
    check("speedtest: unknown baseline -> no warning",
          slowdown(20.0, None) is None)

    # --- SpeedTester end to end with a stub engine ------------------------
    class StubEngine:
        def default_model(self):
            return "stub-model"

        def chat_stream(self, model, messages, params, should_stop=None):
            yield {"c": "one ", "r": None}
            time.sleep(0.05)
            yield {"c": "two", "r": None,
                   "usage": {"prompt_tokens": 12, "completion_tokens": 2},
                   "timings": {"predicted_per_second": 55.0}}

    td = tempfile.mkdtemp(prefix="nexai-m21-p3-")
    tester = SpeedTester(StubEngine(), {}, os.path.join(td, "st.json"),
                         metrics_url_provider=lambda: None)
    entry = tester.run()
    check("speedtest: stub run records timings-driven speed",
          entry.get("ok") is True and entry.get("gen_tps") == 55.0
          and entry.get("prompt_tokens") == 12
          and entry.get("source") == "wall", str(entry)[:200])
    state = tester.state()
    check("speedtest: state exposes history + daily settings",
          state["running"] is False and len(state["history"]) == 1
          and state["baseline_tps"] is None   # needs 3 runs
          and state["daily"]["enabled"] is False, str(state)[:240])
    shutil.rmtree(td, ignore_errors=True)

    # --- ntfy --------------------------------------------------------------
    sent = []

    class FakeOpener:
        def __call__(self, req, timeout=None):
            sent.append(req)

            class _Resp:
                status = 200

                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False
            return _Resp()

    cfg = {"ntfy_enabled": False, "ntfy_topic": ""}
    ntfy = NtfyClient(cfg, opener=FakeOpener())
    check("ntfy: off by default, no topic",
          ntfy.state()["enabled"] is False and ntfy.state()["topic"] == "")
    ntfy.set_enabled(True)
    topic = cfg["ntfy_topic"]
    check("ntfy: enabling generates a long random topic",
          len(topic) >= 32)
    ok = ntfy.send("Title here", "Body text", priority="high", tags="x")
    check("ntfy: send posts to the topic URL with headers",
          ok is True and len(sent) == 1
          and ("ntfy.sh/" + topic) in sent[0].full_url
          and sent[0].get_header("Title") == "Title here"
          and sent[0].get_header("Priority") == "high",
          sent[0].full_url if sent else "nothing sent")
    res = ntfy.test()
    check("ntfy: test alert goes through", res["ok"] is True)
    ntfy.set_enabled(False)
    check("ntfy: disabled -> send is a no-op",
          ntfy.send("x", "y") is False)

    # --- watchdog ------------------------------------------------------------
    cards = [{"id": "basalt", "name": "B", "running": True},
             {"id": "bridge", "name": "bridge", "running": True}]
    wcfg = {"watchdog_enabled": True,
            "watchdog_services": {"basalt": {"enabled": True,
                                             "max_restarts_per_hour": 1}},
            "watchdog_ram_alert_mb": 1024}
    restarted = []
    wd = Watchdog(wcfg, lambda: cards,
                  lambda sid: restarted.append(sid),
                  ram_provider=lambda: {"ram_available_mb": 5000})
    wd.tick()                       # first sight: nothing happens
    cards[0]["running"] = False     # unexpected stop
    actions = wd.tick()
    check("watchdog: unexpected stop -> auto-restart",
          restarted == ["basalt"]
          and any(a["action"] == "auto-restart" for a in actions),
          str((restarted, actions)))
    cards[0]["running"] = True      # the restart "worked"
    wd.tick()                       # records it running again
    cards[0]["running"] = False     # dies again: the cap stops the loop
    restarted.clear()
    actions = wd.tick()
    check("watchdog: the hourly cap stops the loop",
          restarted == []
          and not any(a["action"] == "auto-restart" for a in actions),
          str((restarted, actions)))
    cards[0]["running"] = True
    wd.tick()
    cards[0]["running"] = False
    wd.note_user_action("basalt")   # the owner stopped it by hand
    restarted.clear()
    wd.tick()
    check("watchdog: a recent owner action is not a crash",
          restarted == [], str(restarted))
    # The bridge card is never watched (restarting it would restart
    # the watchdog itself).
    cards_b = [{"id": "bridge", "name": "bridge", "running": True},
               {"id": "gw", "name": "GW", "running": True}]
    wcfg_b = {"watchdog_enabled": True,
              "watchdog_services": {"bridge": {"enabled": True,
                                               "max_restarts_per_hour": 5}},
              "watchdog_ram_alert_mb": 1024}
    wd_b = Watchdog(wcfg_b, lambda: cards_b,
                    lambda sid: restarted.append(sid),
                    ram_provider=lambda: None)
    wd_b.tick()
    cards_b[0]["running"] = False
    restarted.clear()
    wd_b.tick()
    check("watchdog: the bridge card is never restarted by the watchdog",
          restarted == [], str(restarted))
    # RAM alert once per crossing
    wd2 = Watchdog(wcfg, lambda: [], lambda sid: None,
                   ram_provider=lambda: {"ram_available_mb": 500})
    acts = wd2.tick()
    check("watchdog: low RAM alerts once",
          any(a["action"] == "ram-low" for a in acts)
          and not any(a["action"] == "ram-low" for a in wd2.tick()))
    wd3 = Watchdog({"watchdog_enabled": False, "watchdog_services": {}},
                   lambda: [], lambda sid: None)
    check("watchdog: disabled -> tick does nothing", wd3.tick() == [])

    # --- process parsing ------------------------------------------------------
    csv_text = ('"id","name","ram_mb","cpu_pct"\r\n'
                '"4242","basalt.exe","8123.4","12.5"\r\n'
                '"1","System","100.0","0.1"\r\n')
    parsed = parse_process_csv(csv_text)
    check("processes: CSV parsed into public entries",
          len(parsed) == 2 and parsed[0]["pid"] == 4242
          and parsed[0]["ram_mb"] == 8123.4 and parsed[0]["cpu_pct"] == 12.5,
          str(parsed))
    check("processes: broken rows are skipped",
          parse_process_csv('"id","name","ram_mb","cpu_pct"\r\n'
                            '"x","bad","y","z"\r\n') == [])
    gpu = parse_gpu_csv("25508, basalt.exe, 7480\n1, other-app, 12\n")
    check("processes: nvidia-smi CSV parsed",
          len(gpu) == 2 and gpu[0]["pid"] == 25508
          and gpu[0]["vram_mb"] == 7480.0, str(gpu))

    # --- store: device removal + token rotation (security page) -------------
    td2 = tempfile.mkdtemp(prefix="nexai-m21-store-")
    store = Store(td2)
    tok_a = store.issue_token("Phone A", "10.0.0.1", 365)
    tok_b = store.issue_token("Phone B", "10.0.0.2", 365)
    hash_a = _token_hash(tok_a)
    removed = store.delete_by_hash_prefix(hash_a[:12])
    check("store: delete by hash prefix",
          removed == "Phone A" and not store.check_token(tok_a)
          and store.check_token(tok_b))
    new_tok, n_removed = store.rotate_tokens(tok_b)
    check("store: rotate keeps the caller, drops the rest",
          n_removed == 0 and store.check_token(new_tok)
          and new_tok != tok_b)
    tok_c = store.issue_token("Phone C", "", 365)
    new_tok2, n2 = store.rotate_tokens(tok_c)
    check("store: rotate signs out the other devices",
          n2 == 1 and not store.check_token(new_tok)
          and store.check_token(new_tok2))
    shutil.rmtree(td2, ignore_errors=True)

    # --- event hub observer -> ntfy forwarder -------------------------------
    from nexbridge.events import EventHub
    from nexbridge.server import Bridge

    hub = EventHub()
    seen = []
    hub.add_observer(lambda t, p: seen.append((t, p)))

    def bad_observer(t, p):
        raise ValueError("boom")
    hub.add_observer(bad_observer)
    hub.publish("x", {"a": 1})
    check("events: observers run; one that raises never breaks fan-out",
          seen == [("x", {"a": 1})])

    class FakeNtfySink:
        def __init__(self):
            self.sent = []

        def send(self, title, message, priority="default", tags=None):
            self.sent.append((title, message, priority))
            return True

    class _Holder:
        pass
    holder = _Holder()
    holder.ntfy = FakeNtfySink()
    Bridge._ntfy_alert(holder, "service_state",
                       {"name": "Basalt", "running": False})
    check("ntfy forwarder: service stopped -> short alert",
          holder.ntfy.sent
          and holder.ntfy.sent[0][0] == "NexCore: service"
          and holder.ntfy.sent[0][1] == "Basalt stopped.",
          str(holder.ntfy.sent))
    Bridge._ntfy_alert(holder, "battery",
                       {"why": "low_battery", "percent": 12})
    check("ntfy forwarder: low battery -> high priority",
          holder.ntfy.sent[-1] == ("NexCore: battery low",
                                   "Battery is at 12%.", "high"),
          str(holder.ntfy.sent[-1]))
    Bridge._ntfy_alert(holder, "schedule_run",
                       {"command_name": "Backup", "ok": True,
                        "exit_code": 0})
    check("ntfy forwarder: schedule result -> alert",
          holder.ntfy.sent[-1][0] == "NexCore: schedule"
          and "Backup finished (ok)" in holder.ntfy.sent[-1][1],
          str(holder.ntfy.sent[-1]))
    Bridge._ntfy_alert(holder, "watchdog", {"message": "basalt restarted"})
    check("ntfy forwarder: watchdog event -> alert",
          holder.ntfy.sent[-1][0] == "NexCore watchdog")
    Bridge._ntfy_alert(holder, "ram_low",
                       {"ram_available_mb": 512.0, "threshold_mb": 1024})
    check("ntfy forwarder: RAM low -> alert",
          holder.ntfy.sent[-1][0] == "NexCore: RAM is low"
          and "0.5 GB" in holder.ntfy.sent[-1][1],
          str(holder.ntfy.sent[-1]))
    Bridge._ntfy_alert(holder, "unrelated_event", {"x": 1})
    check("ntfy forwarder: unknown events are ignored",
          holder.ntfy.sent[-1][0] == "NexCore: RAM is low")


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


def read_events(req, names, timeout=30):
    """Read an SSE stream (GET /v1/events) until at least one event for
    each name in `names` has arrived, or the timeout passes. The stream
    is infinite (it pings forever), so this always returns what it saw.
    Returns {name: [payload dicts]}."""
    seen = {n: [] for n in names}
    deadline = time.time() + timeout
    current = None
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            for raw in resp:
                if time.time() > deadline:
                    break
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if line.startswith("event: "):
                    current = line[7:].strip()
                elif line.startswith("data: "):
                    if current in seen:
                        try:
                            seen[current].append(json.loads(line[6:]))
                        except json.JSONDecodeError:
                            pass
                    current = None
                if all(seen[n] for n in names):
                    break
    except (OSError, urllib.error.URLError):
        pass  # connection closed / timed out: return what arrived
    return seen


def start_bridge(proc_args: list) -> subprocess.Popen:
    return subprocess.Popen(
        [sys.executable, "bridge/nex_bridge.py"] + proc_args,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        encoding="utf-8", errors="replace")


def v48_watchdog_tests() -> None:
    """4.8: the watchdog tries again, says what it does, and sees a service
    that hangs. Pairings renew themselves."""
    from nexbridge.services import ServiceDef, ServiceManager
    from nexbridge.store import Store
    from nexbridge.watchdog import Watchdog

    class _World:
        def __init__(self, limit=3, **card):
            self.now = 1000.0
            self.card = dict({"id": "basalt", "name": "Basalt",
                              "running": True, "state": "ready",
                              "answers": True}, **card)
            self.said, self.calls = [], []
            self.result = True
            self.dog = Watchdog(
                {"watchdog_enabled": True, "watchdog_services": {
                    "basalt": {"enabled": True,
                               "max_restarts_per_hour": limit}}},
                lambda: [dict(self.card)], self.start, hub=self,
                revive=lambda i: self.start(i, "restart"),
                clock=lambda: self.now)

        def publish(self, kind, payload):
            self.said.append(payload["message"])

        def start(self, service_id, how="start"):
            self.calls.append((self.now, how))
            return self.result

        def run(self, seconds):
            for _ in range(int(seconds / 30)):
                self.now += 30
                self.dog.tick()

    w = _World(limit=10)
    w.dog.tick()
    w.card.update(running=False, state="crashed", answers=None)
    w.result = False
    w.run(1200)
    gaps = [int(b[0] - a[0]) for a, b in zip(w.calls, w.calls[1:])]
    check("4.8 watchdog: a failed start is tried again, later each time",
          gaps[:3] == [60, 180, 600], str(gaps))
    check("4.8 watchdog: says once that it could not start it",
          len(w.said) == 1 and "could not be started" in w.said[0],
          str(w.said))
    w.card.update(running=True, state="ready", answers=True)
    w.run(30)
    check("4.8 watchdog: ... and that it is back",
          w.said[-1] == "Basalt is running again.", str(w.said))

    w = _World(limit=3)
    w.dog.tick()
    w.card.update(running=False, state="crashed")
    w.run(3000)
    check("4.8 watchdog: the limit is kept and said once",
          len(w.calls) == 3
          and sum("already restarted 3 times" in s for s in w.said) == 1,
          "%s %s" % (w.calls, w.said))
    w.run(1800)
    check("4.8 watchdog: an hour later it tries again", len(w.calls) > 3,
          str(w.calls))

    w = _World()
    w.dog.tick()
    w.card.update(running=False, state="loading")
    w.run(600)
    check("4.8 watchdog: loading is not a crash", w.calls == [])
    w.card.update(state="crashed")
    w.run(30)
    check("4.8 watchdog: a crash while loading is one", len(w.calls) == 1)
    w.dog.begin_action("basalt")
    w.card.update(state="stopped")
    w.dog.end_action("basalt", "stop")
    w.run(3600)
    check("4.8 watchdog: stopped by the owner in between -> stays off",
          len(w.calls) == 1, str(w.calls))

    w = _World()
    w.run(60)
    w.card.update(answers=False)
    w.run(180)
    check("4.8 watchdog: three silent minutes are not a hang", w.calls == [])
    w.card.update(answers=True)
    w.run(30)
    w.card.update(answers=False)
    w.run(180)
    check("4.8 watchdog: one answer starts the count again", w.calls == [])
    w.run(120)
    check("4.8 watchdog: a service that hangs is restarted",
          [c[1] for c in w.calls] == ["restart"]
          and "does not answer" in w.said[-1], str((w.calls, w.said)))
    w = _World()
    w.run(60)
    w.card.update(answers=False)
    w.result = False
    w.run(600)
    check("4.8 watchdog: one that hangs and can't be restarted stays in view",
          len(w.calls) == 3 and len(w.said) == 1
          and "could not be started" in w.said[0], str((w.calls, w.said)))
    w = _World(answers=False)
    w.run(1800)
    check("4.8 watchdog: never answered = wrong address, hands off",
          w.calls == [])
    w = _World()
    w.run(60)
    w.card.update(answers=False)
    w.run(210)
    w.now += 8 * 3600       # the laptop slept
    w.run(120)
    check("4.8 watchdog: sleeping is not hanging", w.calls == [])

    # Stopping from the phone does not wait for a slow automatic restart.
    begun, go_on = threading.Event(), threading.Event()
    slow_card = {"id": "basalt", "running": True}

    def slow(_):
        begun.set()
        go_on.wait(10)
    dog = Watchdog({"watchdog_enabled": True, "watchdog_services": {
        "basalt": {"enabled": True}}}, lambda: [slow_card], slow)
    dog.tick()
    slow_card["running"] = False
    ticking = threading.Thread(target=dog.tick)
    ticking.start()
    begun.wait(5)
    asked = time.time()
    dog.begin_action("basalt")
    waited = time.time() - asked
    go_on.set()
    ticking.join()
    check("4.8 watchdog: the phone does not wait for it", waited < 1.0)

    # --- "answers" on the card, against real sockets ----------------------
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    mode = {"now": "ok"}

    class _Health(BaseHTTPRequestHandler):
        def do_GET(self):
            if mode["now"] == "hang":
                time.sleep(4)
            self.send_response(503 if mode["now"] == "503" else 200)
            self.send_header("Content-Length", "15")
            self.end_headers()
            self.wfile.write(b'{"loaded":true}')

        def log_message(self, *args):
            pass

        def handle(self):
            try:
                super().handle()
            except OSError:
                pass
    server = ThreadingHTTPServer(("127.0.0.1", 0), _Health)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    defn = ServiceDef({"id": "m", "name": "M", "port": port,
                       "health_url": "http://127.0.0.1:%d/health" % port})
    manager = ServiceManager(tempfile.mkdtemp(prefix="nexai-h-"),
                             printer=lambda line: None)
    seen = {}
    for name in ("ok", "503", "hang"):
        mode["now"] = name
        manager._health_cache.clear()
        seen[name] = manager.public_state(defn)["answers"]
    server.shutdown()
    check("4.8 services: an error is an answer, silence is not",
          seen == {"ok": True, "503": True, "hang": False}, str(seen))

    # --- pairings ----------------------------------------------------------
    folder = tempfile.mkdtemp(prefix="nexai-p-")
    atexit.register(shutil.rmtree, folder, True)
    store = Store(folder)
    token = store.issue_token("phone", "", 365)
    day = 86400
    entry = next(iter(store.pairings.values()))
    entry["expires"] = time.time() + 3 * day
    store.check_token(token)
    left = next(iter(Store(folder).pairings.values()))["expires"] \
        - time.time()
    check("4.8 pairing: using it renews it, on the disk too",
          left > 364 * day, str(left / day))
    entry["expires"] = time.time() - 1
    check("4.8 pairing: one that ran out stays out",
          store.check_token(token) is False)


_STUB_BRIDGE = '''import http.server, json, os, sys, time
MODE, VERSION = %r, %r
if MODE == "crash":
    raise RuntimeError("this version is broken")
quiet = []
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/crash":
            sys.stderr.write("RuntimeError: out of luck\\n")
            sys.stderr.flush()
            os._exit(1)
        if self.path in ("/75", "/0"):
            os._exit(int(self.path[1:]))
        if self.path == "/hang":
            quiet.append(1)
        elif quiet:
            time.sleep(60)
        body = json.dumps({"pid": os.getpid(), "version": VERSION,
                           "note": os.environ.get("NEX_GUARD_NOTE")}).encode()
        bad = MODE == "mute" and self.path == "/v1/status"
        self.send_response(500 if bad else 200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
print("stub", VERSION, flush=True)
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])),
                                H).serve_forever()
'''


def v48_guard_tests() -> None:
    """4.8: nex_guard.py with real processes and a real git repository."""
    tmp = tempfile.mkdtemp(prefix="nexai guard ")
    atexit.register(shutil.rmtree, tmp, True)
    repo, data = os.path.join(tmp, "repo"), os.path.join(tmp, "data")
    os.makedirs(os.path.join(repo, "bridge"))
    os.makedirs(data)
    script = os.path.join(repo, "bridge", "nex_bridge.py")
    pending = os.path.join(data, "update-pending.json")
    driver = os.path.join(tmp, "driver.py")
    with open(driver, "w") as fh:
        fh.write('''import sys
sys.path.insert(0, %r)
import nex_guard
class Quick(nex_guard.Guard):
    waits = (0.3, 0.3)
    ping_every_s, ping_timeout_s, silent_pings = 0.4, 1.0, 3
    trial_s, trial_settle_s, poll_s = 6.0, 0.6, 0.1
script, root = sys.argv[1:3]
sys.exit(Quick(sys.argv[3:], script if script != "-" else None,
               root if root != "-" else None).run())
''' % os.path.abspath("bridge"))

    def git(*args):
        return subprocess.run(
            ["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t",
             "-c", "core.autocrlf=false", *args], check=True,
            capture_output=True, text=True).stdout.strip()

    def version(name, mode):
        with open(script, "w") as fh:
            fh.write(_STUB_BRIDGE % (mode, name))
        git("add", "-A")
        git("commit", "-m", name)
        return git("rev-parse", "HEAD")

    port = free_port()

    def ask(path="/", base=port, token=None):
        request = urllib.request.Request(
            "http://127.0.0.1:%d%s" % (base, path),
            headers={"Authorization": "Bearer %s" % token} if token else {})
        try:
            with urllib.request.urlopen(request, timeout=5) as answer:
                return json.loads(answer.read())
        except (OSError, ValueError, http.client.HTTPException):
            return None

    def until(test, seconds=40.0):
        deadline = time.time() + seconds
        while time.time() < deadline:
            value = ask()
            if value is not None and test(value):
                return value
            time.sleep(0.1)
        return {}

    def guard(*args, script_path=script, root=repo):
        return subprocess.Popen(
            [sys.executable, driver, script_path, root, *args],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def log(name="guard.log"):
        try:
            with open(os.path.join(data, name), encoding="utf-8",
                      errors="replace") as fh:
                return fh.read()
        except OSError:
            return ""

    subprocess.run(["git", "init", "-q", "-b", "main", repo], check=True,
                   capture_output=True)
    first = version("v1", "good")
    args = ("--port", str(port), "--data-dir", data)
    proc = guard(*args)
    pids = set()
    try:
        one = until(lambda a: True)
        pids.add(one.get("pid"))
        check("4.8 guard: starts the bridge", one.get("version") == "v1",
              log())
        ask("/crash")
        two = until(lambda a: a["pid"] not in pids)
        pids.add(two.get("pid"))
        note = json.loads(two.get("note") or "{}")
        check("4.8 guard: starts it again after a crash, and says why",
              "crashed" in note.get("text", "")
              and note.get("detail") == "RuntimeError: out of luck",
              str(note) + log())
        check("4.8 guard: the log from before the crash is still there",
              log("bridge.log").count("stub v1") == 2
              and "out of luck" in log("bridge.err.log"))
        ask("/75")
        three = until(lambda a: a["pid"] not in pids)
        pids.add(three.get("pid"))
        check("4.8 guard: a restart that was asked for is no crash",
              bool(three) and three.get("note") is None, str(three))
        time.sleep(1.0)     # it has to be heard once before it can hang
        ask("/hang")
        four = until(lambda a: a["pid"] not in pids)
        pids.add(four.get("pid"))
        check("4.8 guard: a bridge that hangs is replaced",
              "stopped answering" in (four.get("note") or ""), log())
        check("4.8 guard: a second one is not needed",
              guard(*args).wait(20) == 3)

        def update(name, mode, before):
            after = version(name, mode)
            with open(pending, "w") as fh:
                json.dump({"before": before, "after": after}, fh)
            old = ask()["pid"]
            ask("/75")
            return after, old
        second, old = update("v2", "good", first)
        found = until(lambda a: a["pid"] != old)
        for _ in range(100):
            if not os.path.exists(pending):
                break
            time.sleep(0.1)
        check("4.8 guard: a good update stays",
              found.get("version") == "v2" and not os.path.exists(pending)
              and git("rev-parse", "HEAD") == second, log())
        for name, mode, reason in (
                ("v3", "crash", "this version is broken"),
                ("v4", "mute", "did not answer")):
            bad, old = update(name, mode, second)
            found = until(lambda a: a["version"] == "v2" and a["pid"] != old)
            note = json.loads(found.get("note") or "{}")
            check("4.8 guard: an update is taken back (%s)" % mode,
                  note.get("kind") == "rollback" and note["commit"] == bad
                  and reason in note["detail"]
                  and git("rev-parse", "HEAD") == second
                  and not os.path.exists(pending), str(note) + log())
        ask("/0")
        try:
            code = proc.wait(15)
        except subprocess.TimeoutExpired:
            code = None
        check("4.8 guard: stopped by the owner -> both end", code == 0
              and ask() is None, str(code) + log())
    finally:
        proc.kill()
        proc.wait()
        ask("/0")

    # --- the real bridge under the guard -----------------------------------
    shutil.rmtree(data, True)
    os.makedirs(data)
    proc = guard(*args, "--fake-llm", script_path="-", root="-")
    try:
        until(lambda a: False, 0.1)
        for _ in range(300):
            if ask("/ping"):
                break
            time.sleep(0.1)
        with open(os.path.join(data, "config.json")) as fh:
            token = json.load(fh)["token"]

        def status():
            return ask("/v1/status", token=token) or {}

        def bridge_pid():
            cards = (ask("/v1/services", token=token) or {}).get("services")
            return cards[0]["pid"] if cards else None

        def comes_back(old):
            for _ in range(400):
                pid = bridge_pid()
                if pid and pid != old:
                    return pid
                time.sleep(0.1)
            return None
        check("4.8 bridge: knows that it is guarded",
              status().get("guarded") is True, log() + log("bridge.err.log"))
        first_pid = bridge_pid()
        os.kill(first_pid, signal.SIGTERM if os.name == "nt"
                else signal.SIGKILL)
        second_pid = comes_back(first_pid)
        events = (ask("/v1/timeline", token=token) or {}).get("events", [])
        check("4.8 bridge: back after being killed, and in the timeline",
              second_pid is not None and any(
                  "crashed and was restarted" in e["text"] for e in events),
              str(events)[:300] + log())

        def restart():
            request = urllib.request.Request(
                "http://127.0.0.1:%d/v1/services/bridge/restart" % port,
                data=b"{}", headers={"Authorization": "Bearer " + token})
            with urllib.request.urlopen(request, timeout=20) as answer:
                return json.loads(answer.read())
        restart()
        third_pid = comes_back(second_pid)
        check("4.8 bridge: restart from the phone goes through the guard",
              third_pid is not None and "restart asked for" in log(), log())
        proc.kill()
        proc.wait()
        check("4.8 bridge: notices that the guard is gone",
              status().get("guarded") is False)
        if os.name != "nt":     # there the script starts a real guard
            restart()
            fourth_pid = comes_back(third_pid)
            check("4.8 bridge: restarts without a guard too",
                  fourth_pid is not None)
    finally:
        proc.kill()
        last = bridge_pid()
        if last:
            os.kill(last, signal.SIGTERM if os.name == "nt"
                    else signal.SIGKILL)


def v48_trial_tests() -> None:
    """4.8: what the updates page says while a new bridge is tried out."""
    from nexbridge.updates import Updates
    tmp = tempfile.mkdtemp(prefix="nexai-trial-")
    atexit.register(shutil.rmtree, tmp, True)
    pending = os.path.join(tmp, "update-pending.json")
    state = os.path.join(tmp, "updates.json")

    class _Git:
        def check(self):
            return {"supported": True, "behind": 1, "local_changes": False,
                    "commits": [{"id": "bbbbbbb", "subject": "x", "t": 1}]}

        def apply(self):
            return {"ok": True, "updated": True, "message": "1 change",
                    "before": "a" * 40, "after": "b" * 40}

    def make(guarded=True):
        return Updates({}, tmp, state, None, None, _Git(), "4.8.0",
                       trial_path=pending, guarded=guarded, poll_s=0.05)

    def finished(updates):
        for _ in range(100):
            job = updates.state()["job"]
            if not job["running"]:
                return job
            time.sleep(0.05)
        return updates.state()["job"]
    updates = make()
    updates.run(["bridge"], wait=True)
    with open(pending) as fh:
        noted = json.load(fh)
    check("4.8 trial: the update leaves a way back",
          noted == {"before": "a" * 40, "after": "b" * 40})
    updates = make()
    job = updates.state()["job"]
    check("4.8 trial: not called done before it is", job["running"] is True
          and job["steps"][-1]["state"] == "working", str(job))
    os.remove(pending)
    job = finished(updates)
    check("4.8 trial: done when the guard says so", job["ok"] is True
          and job["steps"][-1]["state"] == "done", str(job))
    make().run(["bridge"], wait=True)
    make()                      # the bad version
    os.remove(pending)          # the guard goes back
    updates = make()            # the old version again
    updates.went_back("the old one is back", "b" * 40)
    job = make().state()["job"]
    check("4.8 trial: an update taken back is shown as failed",
          job["ok"] is False and job["running"] is False
          and job["steps"][-1]["state"] == "failed"
          and "old one is back" in job["message"], str(job))
    card = make()._check_bridge()
    check("4.8 trial: warns about the same version",
          "did not run properly" in card["detail"], str(card))
    make().run(["bridge"], wait=True)
    job = make(guarded=False).state()["job"]
    check("4.8 trial: without a guard the note does not stay",
          job["ok"] is True and not os.path.exists(pending), str(job))


def v4_unit_tests() -> None:
    """4.0: the review's bugs stay fixed, plus the new modules."""
    sys.path.insert(0, "bridge")
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    from nexbridge import config, server, stack, upstream
    from nexbridge.insights import Timeline, Usage, checkup, describe_event
    from nexbridge.keepawake import KeepAwake
    from nexbridge.processes import parse_gpu_csv, parse_process_csv
    from nexbridge.scheduler import Scheduler
    from nexbridge.update import Updater
    from nexbridge.watchdog import Watchdog

    tmp = tempfile.mkdtemp(prefix="nexai-v4-")
    atexit.register(shutil.rmtree, tmp, True)

    # --- "Restart bridge" keeps the config it was started with -----------
    class _B:
        cfg = {"port": 8765}
        data_dir = config.default_data_dir()
        data_dir_arg = None

        def _self_exit(self, **kwargs):
            pass
    captured = []
    real_popen, real_name = subprocess.Popen, os.name
    subprocess.Popen = lambda argv, **kw: captured.append(argv)
    os.name = "nt"
    try:
        server.Bridge._bridge_self_action(_B(), "restart")
    finally:
        subprocess.Popen, os.name = real_popen, real_name
    check("4.0 restart: the default data folder is not passed as -DataDir",
          "-DataDir" not in captured[0][-1], captured[0][-1])

    # --- watchdog: an owner stop holds until the service runs again -------
    up = {"on": True}
    restarts = []
    cfg = {"watchdog_enabled": True, "watchdog_services": {
        "basalt": {"enabled": True, "max_restarts_per_hour": 5}}}
    dog = Watchdog(cfg, lambda: [{"id": "basalt", "running": up["on"]}],
                   lambda sid: restarts.append(sid))
    dog.tick()
    dog.begin_action("basalt")
    up["on"] = False
    dog.tick()
    dog.end_action("basalt", "stop")
    dog.tick()
    dog.tick()
    check("4.0 watchdog: an owner stop is never undone", restarts == [],
          str(restarts))
    up["on"] = True
    dog.tick()
    up["on"] = False
    dog.tick()
    check("4.0 watchdog: a later crash is still caught",
          restarts == ["basalt"], str(restarts))
    events = []

    class _Hub:
        def publish(self, kind, payload):
            events.append((kind, payload))
    hot = Watchdog({"watchdog_enabled": True}, lambda: [], lambda s: None,
                   ram_provider=lambda: {"gpu": {"temp_c": 91},
                                         "disk": {"free_gb": 3}}, hub=_Hub())
    hot.tick()
    hot.tick()
    check("4.0 watchdog: heat and disk alert once each",
          [e[1]["kind"] for e in events] == ["temperature", "disk"],
          str(events))

    # --- keep-awake ---------------------------------------------------------
    switch = {"on": False}

    def keep(value=None):
        if value is not None:
            switch["on"] = value
        return switch["on"]
    awake = KeepAwake(keep)
    awake.touch()
    check("4.0 keep-awake: off means off", awake.tick() is False)
    awake.force_active(True)
    check("4.0 keep-awake: a running reply keeps it awake", awake.tick())
    awake.force_active(False)
    check("4.0 keep-awake: released after the reply", not awake.tick())
    awake.set_enabled(True)
    check("4.0 keep-awake: on + recent client", awake.tick())

    # --- one request per message, pauses do not cut a reply --------------
    hits = []

    class _Slow(BaseHTTPRequestHandler):
        def do_POST(self):
            hits.append(1)
            self.rfile.read(int(self.headers["Content-Length"]))
            time.sleep(0.8)
            self.send_response(200)
            self.end_headers()
            for word in ("one", "two"):
                self.wfile.write(b'data: {"choices":[{"delta":{"content":"'
                                 + word.encode() + b'"}}]}\n\n')
                self.wfile.flush()
                time.sleep(0.8)
            self.wfile.write(b"data: [DONE]\n\n")

        def log_message(self, *args):
            pass
    slow = ThreadingHTTPServer(("127.0.0.1", 0), _Slow)
    threading.Thread(target=slow.serve_forever, daemon=True).start()

    def request():
        return urllib.request.Request(
            "http://127.0.0.1:%d/v1/chat" % slow.server_port, data=b"{}")
    text = "".join(c["c"] or "" for c in upstream.stream_sse(
        upstream.open_sse_stream(request())))
    check("4.0 stream: a slow model gets one request and is read to the end",
          text == "onetwo" and len(hits) == 1, "%r %d" % (text, len(hits)))
    began = time.time()
    list(upstream.stream_sse(upstream.open_sse_stream(request()),
                             lambda: True))
    check("4.0 stream: cancel is quick", time.time() - began < 0.7)
    slow.shutdown()
    try:
        list(upstream.stream_sse(upstream.open_sse_stream(
            urllib.request.Request("http://127.0.0.1:%d/" % free_port(),
                                   data=b"{}"))))
        check("4.0 stream: a dead server is reported", False)
    except upstream.LmUnreachable:
        check("4.0 stream: a dead server is reported", True)

    # --- parsing on a German laptop with a laptop GPU --------------------
    rows = parse_process_csv('"id","name","ram_mb","cpu_pct"\n'
                             '"42","basalt","8123,4","12,5"\n')
    check("4.0 processes: comma decimals", rows and rows[0]["ram_mb"] == 8123.4,
          str(rows))
    gpu = parse_gpu_csv("25508, C:\\x\\basalt.exe, [N/A]")
    check("4.0 processes: [N/A] memory still lists the process",
          gpu == [{"pid": 25508, "name": "basalt.exe", "vram_mb": None}],
          str(gpu))

    # --- an old backup's schedules wait for their time -------------------
    with open(os.path.join(tmp, "schedules.json"), "w") as fh:
        json.dump({"schedules": [
            {"id": "a", "command_id": "x", "mode": "daily", "at": "03:00",
             "enabled": True, "next_run": 1},
            {"id": "b", "command_id": "x", "mode": "interval",
             "every_minutes": 5, "enabled": True, "last_run": 1}]}, fh)
    sched = Scheduler(tmp, command_provider=lambda: [])
    sched.reload()
    check("4.0 import: old schedules do not fire at once",
          all(s["next_run"] > time.time() + 1 for s in sched._schedules),
          str(sched._schedules))

    # --- stack -------------------------------------------------------------
    class _Def:
        def __init__(self, sid, port=None, controllable=True):
            self.id, self.name, self.port = sid, sid.title(), port
            self.controllable = controllable

    class _Services:
        def __init__(self):
            self.defs = [_Def("basalt", 8080), _Def("llama", 8080),
                         _Def("gateway"), _Def("tailscale",
                                               controllable=False)]
            self.states = {}

        def definitions(self):
            return self.defs, None

        def list_public(self):
            return {"services": [
                {"id": d.id, "state": self.states.get(d.id, "stopped")}
                for d in self.defs]}
    services = _Services()
    order = []

    def act(sid, action):
        order.append((action, sid))
        services.states[sid] = "ready" if action == "start" else "stopped"
        if sid == "gateway" and action == "start":
            services.states[sid] = "crashed"
        return {"ok": True, "was_running": True}
    st = stack.Stack({}, services, act, poll_s=0.01, ready_wait_s=1)
    check("4.0 stack: one service per port, status-only left out",
          st.selected() == ["basalt", "gateway"], str(st.selected()))
    done = st.run("start", wait=True)
    check("4.0 stack: runs in order and names what failed",
          order == [("start", "basalt"), ("start", "gateway")]
          and [s["state"] for s in done["steps"]] == ["done", "failed"]
          and done["ok"] is False, str(done["steps"]))
    order.clear()
    done = st.run("stop", wait=True)
    check("4.0 stack: stops in reverse",
          order == [("stop", "gateway"), ("stop", "basalt")] and done["ok"])
    try:
        st.select(["basalt", "llama"])
        check("4.0 stack: refuses two services on one port", False)
    except ValueError:
        check("4.0 stack: refuses two services on one port", True)

    # --- timeline + usage ------------------------------------------------
    line = Timeline(os.path.join(tmp, "timeline.json"))
    line.on_event("service_state", {"name": "Basalt", "running": False,
                                    "state": "crashed"})
    line.on_event("snapshot", {})
    again = Timeline(os.path.join(tmp, "timeline.json"))
    check("4.0 timeline: survives a restart",
          [(e["text"], e["level"]) for e in again.recent()]
          == [("Basalt crashed", "bad")], str(again.recent()))
    check("4.0 timeline: every alert type has words", all(
        describe_event(k, p) for k, p in (
            ("battery", {"why": "low_battery", "percent": 9.6}),
            ("schedule_run", {"command_name": "x", "ok": False}),
            ("ram_low", {"ram_available_mb": 500}),
            ("alert", {"kind": "disk", "message": "m"}))))
    usage = Usage(os.path.join(tmp, "usage.json"))
    now = time.time()
    entry = {"t": now, "prompt_tokens": 100, "output_tokens": 50,
             "tg_tps": 60.0}
    usage.add_requests([entry])
    usage = Usage(os.path.join(tmp, "usage.json"))
    usage.add_requests([entry])
    usage.add_sample({"t": now, "gpu": {"power_w": 90}, "cpu_power_w": 18})
    usage.add_sample({"t": now + 20, "gpu": {"power_w": 90},
                      "cpu_power_w": 18})
    usage.add_sample({"t": now + 22, "gpu": None})
    today = usage.public()["days"][-1]
    check("4.0 usage: counted once, energy added up",
          today["requests"] == 1 and today["output_tokens"] == 50
          and today["avg_tps"] == 60.0 and today["gpu_wh"] == 0.5
          and today["cpu_wh"] == 0.1
          and len(usage.public()["days"]) == 14, str(today))

    # --- Hermes gateway log (4.1) -----------------------------------------
    from nexbridge.services import ServiceDef
    home = os.path.join(tmp, "hermes-home")
    os.makedirs(os.path.join(home, "logs"))
    log = os.path.join(home, "logs", "gateway.log")
    with open(log, "w", encoding="utf-8") as fh:
        fh.write("gateway is up\n")
    os.utime(log, (time.time() + 60, time.time() + 60))
    saved_home = os.environ.get("HERMES_HOME")
    os.environ["HERMES_HOME"] = home
    try:
        gateway = ServiceDef({"id": "g", "status_command":
                              "hermes gateway status"})
        check("4.1 gateway log: found, and never written to by the bridge",
              gateway.shown_log == log and gateway.log is None)
        check("4.1 gateway log: other services and own settings unchanged",
              ServiceDef({"id": "d", "start": {
                  "command": "hermes dashboard"}}).shown_log is None
              and ServiceDef({"id": "g", "log": "mine.log", "status_command":
                              "hermes gateway status"}).shown_log
              == "mine.log")
    finally:
        if saved_home is None:
            del os.environ["HERMES_HOME"]
        else:
            os.environ["HERMES_HOME"] = saved_home

    # --- chat tools without a server (4.3) -------------------------------
    from nexbridge import chatfiles
    from nexbridge.chattools import ChatTools, ScriptPython
    space = chatfiles.Workspace(os.path.join(tmp, "cf"),
                                "11111111-2222-3333-4444-555555555501")
    tools = ChatTools(space, ScriptPython("", sys.executable),
                      scripts=False, always=False)
    said: list = []

    def use(tool, **arguments):
        return tools.run(tool, arguments, lambda **c: said.append(c),
                         None, lambda: False)
    use("write_file", path="a/b.txt", content="one two\nthree")
    check("4.3 tools: edit needs exactly one match",
          use("edit_file", path="a/b.txt", find="t", replace="x")
          .startswith("Failed")
          and use("edit_file", path="a/b.txt", find="two", replace="2")
          .startswith("Changed")
          and use("read_file", path="a/b.txt") == "one 2\nthree")
    use("write_file", path="s.ps1", content="'ü'\n'b'\n")
    use("edit_file", path="s.ps1", find="'b'\n", replace="'c'\n'd'\n")
    use("write_file", path="s.bat", content="@echo off\r\ngoto x\n:x\n")
    with open(space.locate("s.ps1"), "rb") as fh:
        power = fh.read()
    with open(space.locate("s.bat"), "rb") as fh:
        batch = fh.read()
    check("4.3.1 tools: scripts are saved the way Windows reads them",
          power == b"\xef\xbb\xbf'\xc3\xbc'\r\n'c'\r\n'd'\r\n"
          and batch == b"@echo off\r\ngoto x\r\n:x\r\n",
          str((power, batch)))
    check("4.3 tools: scripts are not offered while they are off",
          "run_python" not in str(tools.specs)
          and use("run_python", title="x", code="1").startswith("Failed")
          and "switched off" in tools.messages([])[0]["content"])
    merged = tools.messages([{"role": "system", "content": "Be brief"},
                             {"role": "user", "content": "Hi"}])
    check("4.3 tools: own instructions stay, files are named",
          len(merged) == 2 and merged[0]["content"].endswith("Be brief")
          and "a/b.txt" in merged[0]["content"])
    check("4.3 tools: a cut-off call is explained to the model",
          "not valid JSON" in tools.run("write_file", None,
                                        lambda **c: None, None,
                                        lambda: False))
    if os.environ.get("NEX_TEST_PACKAGES"):
        # The real thing: downloads the packages and makes every type once.
        python = ScriptPython(os.path.join(tmp, "chat python ü"))
        lines: list = []
        tools = ChatTools(space, python, scripts=True, always=False)
        made: list = []

        class Line:
            def __call__(self, **changes):
                lines.append(changes)

            def new(self, **fields):
                made.append(fields["path"])
        code = """
import docx, openpyxl, pptx
from reportlab.pdfgen import canvas
from PIL import Image
import matplotlib.pyplot as plt
d = docx.Document(); d.add_paragraph('Grüß dich'); d.save('w.docx')
b = openpyxl.Workbook(); b.active.append(['a', 1]); b.save('x.xlsx')
p = pptx.Presentation(); s = p.slides.add_slide(p.slide_layouts[0])
s.shapes.title.text = 'Titel'; p.save('p.pptx')
c = canvas.Canvas('p.pdf'); c.drawString(72, 720, 'Hello PDF'); c.save()
Image.new('RGB', (9, 9), 'red').save('i.png')
plt.plot([1, 3, 2]); plt.savefig('chart.png')
"""
        answer = tools.run("run_python", {"title": "All", "code": code},
                           Line(), lambda code, first_time:
                           "allow" if first_time else "deny", lambda: False)
        check("4.3 packages: Word, Excel, PowerPoint, PDF and pictures",
              sorted(made) == ["chart.png", "i.png", "p.pdf", "p.pptx",
                               "w.docx", "x.xlsx"], answer[-900:])
        read = {n: tools.run("read_file", {"path": n}, Line(), None,
                             lambda: False)
                for n in ("w.docx", "x.xlsx", "p.pptx", "p.pdf")}
        check("4.3 packages: and all of them can be read again",
              "Grüß dich" in read["w.docx"] and "A1=a" in read["x.xlsx"]
              and "Titel" in read["p.pptx"] and "Hello PDF" in read["p.pdf"],
              str(read))

    import zipfile
    word = os.path.join(tmp, "t.docx")
    with zipfile.ZipFile(word, "w") as bundle:
        bundle.writestr("word/document.xml",
                        '<w:document xmlns:w="http://schemas.openxmlformats.'
                        'org/wordprocessingml/2006/main"><w:body><w:p><w:r>'
                        '<w:t>Hello </w:t></w:r><w:r><w:t>Word</w:t></w:r>'
                        '</w:p></w:body></w:document>')
    check("4.3 files: Word text is readable",
          chatfiles.read_text(word) == "Hello Word")

    from nexbridge.chattools import run as run_script
    code, output = run_script(
        [sys.executable, "-c", "while True: print('x' * 9999)"], None, 60,
        lambda: False)
    check("4.4 scripts: endless output is stopped",
          code is None and output.endswith("printed too much)"))
    from nexbridge.engine import LlamaCppEngine
    off = LlamaCppEngine({"llamacpp_url": "http://127.0.0.1:9/v1"})
    check("4.4 context: no model, no count",
          off.count_tokens("abc") is None and off.count_tokens("") == 0)

    # --- 4.5: a slow Hermes command must not hold up the list --------------
    from nexbridge.services import ServiceManager as Manager
    from nexbridge.services import process_started
    slow_dir = tempfile.mkdtemp(prefix="nexai-slow-")
    answer = os.path.join(slow_dir, "answer.txt")
    script = os.path.join(slow_dir, "status.py")
    with open(script, "w") as fh:
        fh.write("import time\ntime.sleep(4)\nprint(open(%r).read())" % answer)
    with open(answer, "w") as fh:
        fh.write("Gateway process running (PID: %d)" % os.getpid())
    flag = os.path.join(slow_dir, "flag.py")
    with open(flag, "w") as fh:
        fh.write("import time\ntime.sleep(3)")
    status = '"%s" "%s"' % (sys.executable, script)
    wait3 = '"%s" "%s"' % (sys.executable, flag)
    with open(os.path.join(slow_dir, "services.json"), "w") as fh:
        json.dump({"services": [
            {"id": "gw", "name": "Gateway", "status_command": status,
             "start": {"command": wait3}, "stop": {"command": wait3},
             "restart": {"command": wait3}},
            {"id": "other", "name": "Other", "status_command": status,
             "start": {"command": wait3}, "restart": {"command": wait3}}]}, fh)
    slow_mgr = Manager(slow_dir, printer=lambda line: None)
    slow_mgr.list_public()
    for _ in range(100):
        gateway = slow_mgr.list_public()["services"][0]
        if gateway["state"] != "checking":
            break
        time.sleep(0.1)
    check("4.5 services: the answer of a slow command arrives",
          gateway["state"] == "ready", str(gateway)[:300])
    real = process_started(os.getpid())
    check("4.5 services: running for = since the process started",
          real is not None and 0 < time.time() - real < 3600
          and abs(gateway["uptime_s"] - (time.time() - real)) < 5,
          "%s %s" % (real, gateway["uptime_s"]))
    slow_mgr._status_cache = {k: (0.0, v[1]) for k, v
                              in slow_mgr._status_cache.items()}
    began = time.monotonic()
    old = slow_mgr.list_public()["services"][0]
    check("4.5 services: the list never waits for a slow command",
          time.monotonic() - began < 2.0 and old["state"] == "ready",
          "%.1f s" % (time.monotonic() - began))
    began = time.monotonic()
    results: list = []
    both = [threading.Thread(target=lambda i=i: results.append(
        slow_mgr.action(i, "restart"))) for i in ("gw", "other")]
    for thread in both:
        thread.start()
    time.sleep(1.0)
    shown = [s["state"] for s in slow_mgr.list_public()["services"]]
    for thread in both:
        thread.join()
    took = time.monotonic() - began
    check("4.5 services: two restarts at once, both shown",
          shown == ["restarting", "restarting"] and len(results) == 2
          and all(r["ok"] for r in results) and took < 13.0,
          "%s %.1f s" % (shown, took))
    with open(answer, "w") as fh:
        fh.write("Gateway is not running")
    slow_mgr.action("gw", "stop")
    check("4.5 services: after a stop the card says so at once",
          slow_mgr.list_public()["services"][0]["state"] == "stopped")
    # A program left running must not hold the call (it did, with a pipe).
    child = os.path.join(slow_dir, "child.py")
    with open(child, "w") as fh:
        fh.write("import subprocess, sys\nsubprocess.Popen([sys.executable, "
                 "'-c', 'import time; time.sleep(12)'])\nprint('left')")
    began = time.monotonic()
    said = Manager._run('"%s" "%s"' % (sys.executable, child), timeout=10)
    check("4.5 services: a program left running does not block",
          "left" in said and time.monotonic() - began < 8.0,
          "%r %.1f s" % (said, time.monotonic() - began))

    # --- 4.6: pictures ----------------------------------------------------
    from nexbridge.chatfiles import Workspace
    from nexbridge.jobs import JobManager as PictureJobs
    from nexbridge.pictures import put_in
    from nexbridge.upstream import LmUnreachable as Refused
    album = Workspace(slow_dir, "0A0A0A0A-1111-2222-3333-444444444444")
    album.make()
    for number in range(10):
        with open(os.path.join(album.root, "p%d.jpg" % number), "wb") as fh:
            fh.write(b"jpeg%d" % number)

    def shot(name):
        return {"type": "image_url", "image_url": {"url": "chat-file:" + name}}
    asked = [{"role": "user", "content": [
        {"type": "text", "text": "Look %d" % n}, shot("p%d.jpg" % n)]}
        for n in range(10)] + [{"role": "user", "content": "plain"}]
    ready, used = put_in(asked, lambda: album)
    check("4.6 pictures: the newest eight go to the model, in order",
          used == 8 and isinstance(ready[1]["content"], str)
          and "p1.jpg" in ready[1]["content"]
          and ready[2]["content"][1]["image_url"]["url"]
          == "data:image/jpeg;base64,anBlZzI="
          and ready[-1]["content"] == "plain", str(ready)[:400])
    ready, used = put_in([{"role": "user", "content": [
        shot("../../x.jpg"), shot("gone.png"), shot("p1.txt")]}],
        lambda: album)
    check("4.6 pictures: nothing from outside the chat, missing ones named",
          used == 0 and "gone.png" in ready[0]["content"], str(ready))

    class Blind:
        def chat_stream(self, *args, **kwargs):
            raise Refused("model server answered HTTP 400: no vision")
            yield
    blind = PictureJobs(Blind())
    refused = blind.submit("m", [{"role": "user", "content": "x"}], {},
                           pictures=1)
    for _ in range(50):
        if refused.state == "error":
            break
        time.sleep(0.1)
    check("4.6 pictures: a model without vision is explained",
          "--vision dynamic" in str(refused.error), str(refused.error))

    # --- 4.5: more numbers for Monitor ------------------------------------
    from nexbridge.modelspeed import SpeedMonitor
    from nexbridge.sysinfo import _IfRow, _SystemSample as Reader, slowed_by
    import ctypes
    check("4.5 monitor: what slows the GPU down",
          [slowed_by(v) for v in ("0x0000000000000004", "0x20", "0x1",
                                  "[N/A]")] == ["power", "heat", None, None])
    check("4.5 monitor: adapter row has Windows' size",
          ctypes.sizeof(_IfRow) == 1352 and _IfRow.received.offset == 1208
          and _IfRow.sent.offset == 1280, str(ctypes.sizeof(_IfRow)))
    reader = Reader()
    reader.sample()
    time.sleep(1.2)
    second_sample = reader.sample()
    check("4.5 monitor: network speed is measured",
          second_sample["net"] is not None
          and second_sample["net"]["down_bps"] >= 0,
          str(second_sample["net"]))
    if os.name == "nt":
        check("4.5 monitor: disk speed is measured",
              second_sample["disk_io"] is not None,
              str(second_sample["disk_io"]))
    speeds = os.path.join(slow_dir, "speeds.json")
    monitor = SpeedMonitor(lambda: None, path=speeds)
    monitor._history.extend({"t": 1.0 + n, "tg_tps": 50.0 + n,
                             "request_id": "r%d" % n} for n in range(40))
    monitor._save()
    again = SpeedMonitor(lambda: None, path=speeds)
    check("4.5 speed: kept across a restart, 30 unless asked for more",
          len(again.history()) == 30 and len(again.history(200)) == 40
          and "r5" in again._seen_set)

    # --- the 24 h graph survives a restart (4.2) --------------------------
    from nexbridge.sysinfo import Sampler
    graph = os.path.join(tmp, "graphs.json")
    first = Sampler(path=graph)
    first._coarse.extend({"t": time.time() - age, "cpu_pct": 1.0}
                         for age in (90000, 7200, 60))
    first.save()
    second = Sampler(path=graph)
    check("4.2 graphs: kept across a restart, a day at most",
          len(second.history(86400)) == 2 and len(second.history(600)) == 1)
    with open(graph, "w") as fh:
        fh.write("{broken")
    check("4.2 graphs: a damaged file is no error",
          Sampler(path=graph).history(86400) == [])

    # --- CPU power (4.1) --------------------------------------------------
    from nexbridge.sysinfo import PdhCounter, _SystemSample
    reader = _SystemSample()
    for raw, want in ((20080.0, 20.1), (0.0, None), (None, None)):
        reader._cpu_meter = type("Meter", (), {"read": lambda self: raw})()
        check("4.1 cpu power: %s mW" % raw, reader._cpu_power_w() == want)
    check("4.1 cpu power: a missing meter is no error",
          PdhCounter([r"\Energy Meter(nope)\Power"]).read() is None)
    if os.name == "nt":
        # The build machine has no energy meter; memory proves the reading.
        free = PdhCounter([r"\Energy Meter(nope)\Power",
                           r"\Memory\Available MBytes"]).read()
        check("4.1 counters: falls through to one that exists",
              free is not None and free > 10, str(free))

    # --- checkup ----------------------------------------------------------
    result = checkup(
        cards=[{"id": "basalt", "name": "Basalt", "running": True,
                "state": "ready", "port": 8080},
               {"id": "gateway", "name": "Gateway", "running": False,
                "state": "stopped"}],
        sample={"ram_available_mb": 5000, "gpu": {"temp_c": 90},
                "battery": {"on_ac": False, "percent": 40}},
        stack_ids=["basalt", "gateway"], slowdown=None, issues=[],
        uptime_s=100, startup={"mode": "scheduled-task"},
        disk={"free_gb": 200, "total_gb": 900})
    levels = {c["id"]: c["level"] for c in result}
    check("4.0 checkup: finds the problems, worst first",
          levels.get("service-gateway") == "bad"
          and levels.get("gpu-temp") == "bad" and levels.get("power") == "warn"
          and levels.get("service-basalt") == "ok"
          and result[0]["level"] == "bad", str(levels))

    # --- update, against real git repositories -----------------------------
    origin, clone = os.path.join(tmp, "origin"), os.path.join(tmp, "clone")

    def git(where, *args):
        subprocess.run(["git", "-C", where, "-c", "user.name=t", "-c",
                        "user.email=t@t", *args], check=True,
                       capture_output=True)

    def commit(where, body, message):
        folder = os.path.join(where, "bridge", "nexbridge")
        os.makedirs(folder, exist_ok=True)
        for name, content in (("__init__.py", ""), ("server.py", body)):
            with open(os.path.join(folder, name), "w") as handle:
                handle.write(content)
        git(where, "add", "-A")
        git(where, "commit", "-m", message)
    os.makedirs(origin)
    git(origin, "init", "-b", "main")
    commit(origin, "A = 1\n", "first")
    subprocess.run(["git", "clone", "-q", origin, clone], check=True,
                   capture_output=True)
    updater = Updater(clone)
    check("4.0 update: up to date", updater.check()["behind"] == 0
          and updater.apply()["updated"] is False)
    commit(origin, "A = 2\n", "second")
    seen = updater.check()
    check("4.0 update: lists what is new",
          [c["subject"] for c in seen["commits"]] == ["second"], str(seen))
    check("4.0 update: applies it", updater.apply()["updated"] is True)
    commit(origin, "this is not python\n", "broken")
    broken = updater.apply()
    check("4.0 update: a version that does not start is taken back",
          broken["ok"] is False and updater.check()["behind"] == 1,
          str(broken))
    with open(os.path.join(clone, "bridge", "nexbridge", "server.py"),
              "a") as fh:
        fh.write("# local edit\n")
    check("4.0 update: never runs over local changes",
          "uncommitted" in updater.apply()["message"])


def v4_update_tests() -> None:
    """4.0 updates against a small stand-in for Basalt and for GitHub: a good
    release, one that can't serve, a damaged download, and Hermes."""
    import hashlib
    import zipfile

    from nexbridge.services import ServiceManager
    from nexbridge.updates import (Updates, read_hermes_check, version_tuple)

    check("updates: versions compare as numbers",
          version_tuple("v0.10.0") > version_tuple("0.9.0")
          and version_tuple("1.2") == (1, 2, 0) and version_tuple("x") == ())
    check("updates: hermes --check wording", [read_hermes_check(t) for t in (
        "Already up to date.", "Update available: 0.23.2 -> 0.24.0",
        "Your checkout is newer than the latest release", "???")]
        == ["current", "available", "current", "unknown"])

    tmp = tempfile.mkdtemp(prefix="nexai upd ")    # a space, like "Ai Model"
    atexit.register(shutil.rmtree, tmp, True)
    port = free_port()
    engine = '''import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
MODE = %r
if MODE == "broken":
    print("error: this build has no such model")
    sys.exit(1)
class H(BaseHTTPRequestHandler):
    def reply(self, code, value):
        body = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        self.reply(200, {"loaded": True, "model": MODE})
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        if MODE == "mute":
            self.reply(500, {"error": "no tokenizer"})
        else:
            self.reply(200, {"choices": [{"message": {"content": "OK"}}]})
    def log_message(self, *a):
        pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''

    def folder(name, mode):
        root = os.path.join(tmp, name)
        os.makedirs(os.path.join(root, "bin"))
        with open(os.path.join(root, "bin", "basalt.exe"), "w") as fh:
            fh.write(engine % mode)
        with open(os.path.join(root, "pyproject.toml"), "w") as fh:
            # What the real one says in every release.
            fh.write('[project]\nname = "basalt"\nversion = "0"   # never\n')
        with open(os.path.join(root, "uv.lock"), "w") as fh:
            fh.write("")
        return root
    old = folder("basalt-v0.9.0-windows-x64", "v9")
    renamed = os.path.join(tmp, "my engine")
    os.makedirs(os.path.join(renamed, "docs", "changelog"))
    check("updates: no version found is not version 0",
          Updates.basalt_version(renamed) is None)
    for page in ("0.9.0.md", "0.10.0.md", "README.md"):
        open(os.path.join(renamed, "docs", "changelog", page), "w").close()
    check("updates: a renamed Basalt folder still has its version",
          Updates.basalt_version(renamed) == "0.10.0"
          and Updates.basalt_version(old) == "0.9.0")
    with open(os.path.join(old, "bin", "cublas64_13.dll"), "w") as fh:
        fh.write("dll")
    exe = os.path.join(old, "bin", "basalt.exe")
    services_file = os.path.join(tmp, "services.json")
    with open(services_file, "w") as fh:
        json.dump({"_readme": "mine", "services": [
            {"id": "basalt", "name": "Basalt", "port": port,
             "health_url": "http://127.0.0.1:%d/health" % port,
             "log": os.path.join(old, "bin", "basalt.log"),
             "start": {"command": '"%s" -u "%s" %d'
                       % (sys.executable, exe, port),
                       "cwd": os.path.join(old, "bin")}}]}, fh)
    files: dict = {}

    def publish(version, mode, damaged=False, nested=True):
        name = "basalt-v%s-windows-x64" % version
        source = folder("src-" + version, mode)
        blob_path = os.path.join(tmp, name + ".zip")
        with zipfile.ZipFile(blob_path, "w") as bundle:
            for base, _, names in os.walk(source):
                for item in names:
                    full = os.path.join(base, item)
                    rel = os.path.relpath(full, source)
                    bundle.write(full, os.path.join(name, rel)
                                 if nested else rel)
        with open(blob_path, "rb") as fh:
            blob = fh.read()
        url = "https://github.com/jesdga95/basalt/releases/download/%s" % name
        files[url] = blob
        files["https://api.github.com/repos/jesdga95/basalt/releases/latest"] \
            = json.dumps({"tag_name": "v" + version, "body": "notes",
                          "assets": [{"name": name + ".zip",
                                      "size": len(blob),
                                      "browser_download_url": url,
                                      "digest": "sha256:" + (
                                          "0" * 64 if damaged else
                                          hashlib.sha256(blob).hexdigest())
                                      }]}).encode()

    def opener(url, timeout=20.0):
        if "/search/issues" in url:
            return io.BytesIO(b'{"items": [{"title": "0.10.0 is broken"}]}')
        return io.BytesIO(files[url])
    ran: list = []
    hermes = {"version": "0.23.1", "fail": False, "holders": 0}

    def run(argv, timeout=60.0, cwd=None, on_line=None):
        text = argv if isinstance(argv, str) else " ".join(argv)
        ran.append(text)
        if text == "hermes --version":
            return 0, "Hermes Agent v%s" % hermes["version"]
        if text == "hermes update --check":
            return 0, "Update available: 0.23.1 -> 0.24.0"
        if text == "hermes update --list-venv-holders":
            return hermes["holders"], "hermes.exe 4242"
        if text == "hermes update --yes":
            on_line("Installing dependencies")
            if hermes["fail"]:
                return 1, "network down"
            hermes["version"] = "0.24.0"
        return 0, ""

    class _NoGit:
        def check(self):
            return {"supported": True, "behind": 0, "commits": []}
    manager = ServiceManager(tmp, printer=lambda line: None)
    notes: list = []
    state_file = os.path.join(tmp, "updates.json")

    def make():
        return Updates({}, tmp, state_file, manager, manager.action, _NoGit(),
                       "4.0.0", note=lambda *a: notes.append(a),
                       opener=opener, run=run, ready_wait_s=20, poll_s=0.1)

    def answer():
        with urllib.request.urlopen("http://127.0.0.1:%d/" % port,
                                    timeout=3) as response:
            return json.loads(response.read())["model"]
    stale = folder("basalt-v0.8.0-windows-x64", "v8")
    script = os.path.join(tmp, "Start Basalt.bat")
    with open(script, "wb") as fh:
        fh.write(os.fsencode('cd /d "%s"\r\n' % os.path.join(old, "bin")))
    manager.start("basalt")
    try:
        publish("0.9.1", "mute")
        updates = make()
        found = {c["id"]: c for c in updates.check(wait=True)["components"]}
        check("updates: check finds versions and open reports",
              (found["basalt"]["current"], found["basalt"]["latest"],
               found["basalt"]["state"]) == ("0.9.0", "0.9.1", "available")
              and found["basalt"]["reports"][0]["title"] == "0.10.0 is broken"
              and found["hermes"]["latest"] == "0.24.0"
              and found["bridge"]["state"] == "current", str(found)[:400])
        with open(services_file, "rb") as fh:
            before = fh.read()
        job = updates.run(["basalt"], wait=True)["job"]
        with open(services_file, "rb") as fh:
            after = fh.read()
        check("updates: a release that can't answer is rolled back",
              job["ok"] is False and answer() == "v9" and before == after
              and "back on 0.9.0" in job["message"]
              and job["steps"][-1]["state"] == "done", str(job)[:900])
        publish("0.10.0", "broken")
        updates = make()
        job = updates.run(["basalt"], wait=True)["job"]
        check("updates: a release that does not start is rolled back",
              job["ok"] is False and answer() == "v9"
              and "no such model" in job["message"], job["message"])
        publish("0.10.1", "v10", damaged=True)
        job = make().run(["basalt"], wait=True)["job"]
        check("updates: a damaged download changes nothing",
              job["ok"] is False and "checksum" in job["message"]
              and answer() == "v9", job["message"])
        shutil.rmtree(os.path.join(tmp, "src-0.10.1"))
        publish("0.10.1", "v10", nested=False)
        updates = make()
        updates.check(wait=True)
        job = updates.run(["basalt"], wait=True)["job"]
        new = os.path.join(tmp, "basalt-v0.10.1-windows-x64")
        with open(services_file) as fh:
            written = json.load(fh)
        check("updates: a good release takes over",
              job["ok"] is True and answer() == "v10"
              and all(s["state"] == "done" for s in job["steps"])
              and new in written["services"][0]["start"]["command"]
              and written["_readme"] == "mine", str(job)[:900])
        check("updates: cuBLAS and the Python environment come along",
              os.path.isfile(os.path.join(new, "bin", "cublas64_13.dll"))
              and "uv sync" in ran)
        check("updates: the old version stays on the disk",
              os.path.isfile(exe))
        check("updates: versions before that one are removed",
              not os.path.exists(stale))
        with open(script, "rb") as fh:
            check("updates: the owner's .bat follows the new version",
                  os.fsencode(os.path.join(new, "bin")) in fh.read())
        check("updates: nothing newer -> nothing to do",
              updates.run(["basalt"], wait=True)["job"]["ok"] is True
              and answer() == "v10")

        job = updates.run(["hermes"], wait=True)["job"]
        check("updates: hermes", job["ok"] is True
              and "0.24.0" in job["message"], str(job)[:500])
        hermes["holders"] = 3
        job = updates.run(["hermes"], wait=True)["job"]
        check("updates: hermes in use is explained", job["ok"] is False
              and "Close its windows" in job["message"], job["message"])
        hermes.update(holders=0, fail=True)
        job = updates.run(["hermes"], wait=True)["job"]
        check("updates: hermes failure keeps its reason", job["ok"] is False
              and "network down" in job["message"], job["message"])

        class _Git(_NoGit):
            def apply(self):
                return {"ok": True, "updated": True, "message": "1 change"}
        updates = make()
        updates.updater = _Git()
        restarted = []
        updates._restart_bridge = lambda: restarted.append(1)
        updates.run(["bridge"], wait=True)
        after_restart = make().state()["job"]
        check("updates: the bridge's own update is finished by the new copy",
              restarted == [1] and after_restart["running"] is False
              and after_restart["ok"] is True, str(after_restart)[:500])
    finally:
        manager.stop("basalt")


def v43_chat_file_tests(token: str) -> None:
    """Files in chats and downloads from the laptop, over real HTTP."""
    import io
    import tempfile
    import urllib.error
    import zipfile
    chat = "11111111-2222-3333-4444-5555555555F1"

    def raw(method, path, data=None, use=token):
        request = urllib.request.Request(
            BASE + path, data=data, method=method,
            headers={"Authorization": "Bearer " + use})
        try:
            with urllib.request.urlopen(request, timeout=20) as answer:
                return answer.status, answer.read(), dict(answer.headers)
        except urllib.error.HTTPError as error:
            return error.code, error.read(), {}

    def ask(text, answer=None, **tools):
        """One reply. ``answer`` is what the owner says to a script."""
        code, job = call("POST", "/v1/chat/jobs", token, {
            "messages": [{"role": "user", "content": text}],
            "chat_id": chat, "tools": {"files": True, **tools}})
        steps, content, cursor = {}, "", 0
        for _ in range(200):
            state = call("GET", "/v1/chat/jobs/" + job["job_id"], token)[1]
            request = urllib.request.Request(
                BASE + "/v1/chat/jobs/%s/stream?from=%d"
                % (job["job_id"], cursor),
                headers={"Authorization": "Bearer " + token})
            with urllib.request.urlopen(request, timeout=20) as stream:
                kind = ""
                for line in stream:
                    line = line.decode("utf-8").strip()
                    if line.startswith("event:"):
                        kind = line[7:]
                    elif line.startswith("data:") and kind == "delta":
                        delta = json.loads(line[5:])
                        cursor = delta["i"] + 1
                        content += delta["c"]
                        step = delta.get("e")
                        if step:
                            steps[step["id"]] = step
                            if step["state"] == "waiting" and answer:
                                call("POST", "/v1/chat/jobs/%s/answer"
                                     % job["job_id"], token,
                                     {"step": step["id"], "answer": answer})
                    elif line.startswith("data:") and kind in ("done",
                                                               "error"):
                        return list(steps.values()), content, \
                            json.loads(line[5:]), job["job_id"]
        raise AssertionError("the reply never ended")

    upload = urllib.request.Request(
        BASE + "/v1/chat/files/%s?path=cat.jpg" % chat, data=b"cat",
        method="POST", headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(upload, timeout=20) as resp:
        picture = json.loads(resp.read())["path"]
    _, content, _, _ = ask([
        {"type": "text", "text": "What is this?"},
        {"type": "image_url", "image_url": {"url": "chat-file:" + picture}}])
    check("4.6 pictures: the model gets the picture itself",
          content == "I see 1: data:image/jpeg, 27 characters", content)
    call("DELETE", "/v1/chat/files/%s?path=cat.jpg" % chat, token)

    steps, content, done, _ = ask("Make a page please")
    check("chat files: the model writes a file and the phone hears of it",
          [(s["kind"], s["state"], s["path"]) for s in steps]
          == [("file", "done", "page.html")]
          and content == "On it.\n\nHere it is.", str(steps) + content)
    check("chat files: numbers cover both rounds",
          done["stats"]["completion_tokens"] == 40
          and done["stats"]["context_tokens"] == 70, str(done))
    code, data, headers = raw("GET", "/v1/chat/files/%s/content?path=page.html"
                              % chat)
    check("chat files: download is exact, with umlauts", code == 200
          and "Grüß dich" in data.decode("utf-8")
          and headers["Content-Type"].startswith("text/html"), str(headers))

    steps, content, _, _ = ask("Make a zip", answer="deny")
    check("chat scripts: nothing runs when the owner says no",
          steps[0]["state"] == "refused" and "no file" in content
          and len(steps) == 1, str(steps))
    steps, content, _, job_id = ask("Make a zip", answer="allow")
    check("chat scripts: an approved script makes any type of file",
          steps[0]["state"] == "done" and "zipfile" in steps[0]["code"]
          and steps[0]["output"] == "made it"
          and steps[1]["path"] == "archive.zip", str(steps)[:600])
    data = raw("GET", "/v1/chat/files/%s/content?path=archive.zip" % chat)[1]
    check("chat scripts: the file is usable", zipfile.ZipFile(
        io.BytesIO(data)).read("a.txt").decode("utf-8") == "ä")
    steps, _, _, _ = ask("Make a zip", always_run=True)
    check("chat scripts: 'always' does not ask again",
          steps[0]["state"] == "done", str(steps)[:300])
    code, _ = call("POST", "/v1/chat/jobs/%s/answer" % job_id, token,
                   {"step": steps[0]["id"], "answer": "allow"})
    check("chat scripts: an answer nobody waits for -> 409", code == 409)

    steps, content, done, _ = ask("Make it too long")
    check("chat files: a cut-off file is not tried forever",
          len(steps) == 2 and "Longest reply" in content
          and done["finish_reason"] == "stop", str(steps) + content)
    steps, content, _, _ = ask("Fail again and again")
    check("chat files: the same failing step stops after three",
          len(steps) == 3 and "several times" in content, content)
    code, count = call("POST", "/v1/chat/count", token, {
        "texts": ["", "abcd" * 10], "chat_id": chat,
        "tools": {"files": True}})
    check("context: every text is counted, and the hidden part",
          code == 200 and count["counts"] == [0, 10] and count["exact"]
          and count["limit"] == 8192 and count["tools"] > 200, str(count))
    check("context: without tools nothing is hidden",
          call("POST", "/v1/chat/count", token, {"texts": ["a"]})[1]["tools"]
          == 0)

    base = "/v1/chat/files/%s" % chat
    twin = chat[:-1] + "2"
    copied = call("POST", "/v1/chat/files/%s/copy" % twin, token,
                  {"from": chat})[1]["files"]
    check("chat files: a duplicated chat has its own copies",
          {f["path"] for f in copied} == {"page.html", "archive.zip"},
          str(copied))
    raw("DELETE", "/v1/chat/files/%s" % twin)
    code, body, _ = raw("POST", base + "?path=My%20list.csv", b"a;b\n1;2")
    code2, body2, _ = raw("POST", base + "?path=My%20list.csv", b"new")
    check("chat files: uploads keep both versions of a name",
          code == 201 and json.loads(body)["text"] == "a;b\n1;2"
          and json.loads(body2)["path"] == "My list 2.csv",
          str(body) + str(body2))
    listed = {f["path"] for f in call("GET", base, token)[1]["files"]}
    check("chat files: list shows files, not the scripts",
          listed == {"page.html", "archive.zip", "My list.csv",
                     "My list 2.csv"}, str(listed))
    packed = raw("GET", base + "/zip")[1]
    check("chat files: everything as one ZIP", set(zipfile.ZipFile(
        io.BytesIO(packed)).namelist()) == listed)
    bad = [raw("GET", base + "/content?path=" + p)[0] for p in (
        "../../config.json", "..%5C..%5Cconfig.json", "C:%5CWindows",
        "/etc/passwd", ".nex/script.py", "a%00b", "CON", "x:y")]
    check("chat files: no way out of the folder", bad == [400] * 8, str(bad))
    check("chat files: a missing one -> 404",
          raw("GET", base + "/content?path=nope.txt")[0] == 404)
    check("chat files: not without the token",
          raw("GET", base, use="wrong")[0] == 401)
    call("POST", "/v1/chats/sync", token, {"put": [
        {"id": chat, "updated": 10, "chat": {"title": "x"}}]})
    call("POST", "/v1/chats/sync", token, {"deleted": {chat: 20}})
    check("chat files: deleting the chat deletes them",
          call("GET", base, token)[1]["files"] == [])

    # Folders the owner opened. Not in the temp folder: that is in AppData
    # on Windows, which is never shared.
    share = tempfile.mkdtemp(prefix="nex-share-", dir=os.path.expanduser("~"))
    try:
        os.makedirs(os.path.join(share, "sub", ".ssh"))
        for name in ("plan.txt", ".env", "server.key", "sub/ü.txt",
                     "sub/.ssh/config"):
            with open(os.path.join(share, name), "w") as fh:
                fh.write("text")
        code, state = call("POST", "/v1/laptop-files", token, {"path": share})
        number = next(f["id"] for f in state["folders"] if f["path"] == share)
        url = "/v1/laptop-files/list?folder=%d&path=" % number
        top = [e["name"] for e in call("GET", url, token)[1]["entries"]]
        sub = [e["name"] for e in call("GET", url + "sub", token)[1]
               ["entries"]]
        check("laptop files: list hides passwords and keys",
              code == 200 and top == ["sub", "plan.txt"] and sub == ["ü.txt"],
              str((code, top, sub)))
        get = "/v1/laptop-files/content?folder=%d&path=" % number
        check("laptop files: download", raw("GET", get + "plan.txt")[1]
              == b"text")
        bad = [raw("GET", get + p)[0] for p in (
            ".env", "server.key", "sub/.ssh/config", "../x", "sub/../../x")]
        check("laptop files: secrets and other folders stay closed",
              bad == [400] * 5, str(bad))
        code, _ = call("POST", "/v1/laptop-files", token,
                       {"path": os.path.expanduser("~")})
        check("laptop files: not the whole user folder", code == 400)
        state = call("DELETE", "/v1/laptop-files", token, {"path": share})[1]
        check("laptop files: a folder can be closed again",
              share not in [f["path"] for f in state["folders"]]
              and raw("GET", get + "plan.txt")[0] == 400)
    finally:
        shutil.rmtree(share, ignore_errors=True)


def v4_http_tests(token: str) -> None:
    """4.0 routes over real HTTP. Runs with the terminal switched on."""
    code, state = call("GET", "/v1/stack", token)
    check("GET /v1/stack", code == 200 and state["running"] is False
          and [s["id"] for s in state["services"] if s["included"]]
          == ["fake1"], str(state)[:300])
    code, _ = call("POST", "/v1/stack/services", token,
                   {"services": ["fake1", "fake2"]})
    check("stack: two services on one port -> 400", code == 400)

    def settle():
        latest = {}
        for _ in range(80):
            latest = call("GET", "/v1/stack", token)[1]
            if not latest["running"]:
                break
            time.sleep(0.25)
        return latest
    code, _ = call("POST", "/v1/stack/start", token, {}, timeout=20)
    done = settle()
    check("stack start brings the service up", code == 202
          and done["ok"] is True, str(done["steps"]))
    code, _ = call("POST", "/v1/stack/stop", token, {}, timeout=20)
    done = settle()
    check("stack stop takes it down", done["ok"] is True, str(done["steps"]))
    # --- chats on every device (4.2) --------------------------------------
    one = "11111111-2222-3333-4444-55555555555A"
    two = "11111111-2222-3333-4444-55555555555B"

    def sync(**body):
        return call("POST", "/v1/chats/sync", token, body)[1]
    check("chats: the bridge asks for what it lacks",
          sync(have={one: 100.5})["wanted"] == [one])
    done = sync(have={one: 100.5}, put=[
        {"id": one, "updated": 100.5, "chat": {"title": "Ünï"}}])
    check("chats: after sending there is nothing left to do",
          not (done["wanted"] or done["newer"] or done["conflicts"]),
          str(done))
    fresh = sync(have={})["newer"]
    check("chats: another device gets it", [
        (c["id"], c["updated"], c["chat"]["title"]) for c in fresh]
        == [(one, 100.5, "Ünï")], str(fresh))
    sync(put=[{"id": one, "updated": 200, "base": 100.5,
               "chat": {"title": "B"}}], have={one: 200})
    clash = sync(put=[{"id": one, "updated": 300, "base": 100.5,
                       "chat": {"title": "A"}}], have={one: 300})
    check("chats: a change the sender has not seen is never overwritten",
          clash["conflicts"][0]["chat"]["title"] == "B"
          and not clash["newer"] and not clash["wanted"]
          and sync(have={})["newer"][0]["chat"]["title"] == "B", str(clash))
    check("chats: a chat being written is left alone",
          not sync(have={}, skip=[one])["newer"])
    check("chats: an old deletion loses against a newer change",
          sync(have={}, deleted={one: 150})["newer"][0]["id"] == one)
    sync(have={}, deleted={one: 400})
    gone = sync(have={one: 200})
    check("chats: a deletion reaches the other device",
          gone["newer"] == [{"id": one, "updated": 400, "deleted": True}]
          and not sync(have={})["newer"], str(gone))
    code, _ = call("POST", "/v1/chats/sync", token,
                   {"put": [{"id": "../../x", "updated": 1, "chat": {"a": 1}}]})
    check("chats: ids can't leave the folder", code == 400)
    big = {"text": "x" * 4_000_000}
    for chat_id, when in ((one, 500), (two, 501)):
        sync(put=[{"id": chat_id, "updated": when, "chat": big}])
    check("chats: everything arrives, also in several answers",
          {c["id"] for c in sync(have={})["newer"]} == {one, two})
    sync(deleted={one: 600, two: 600})
    code, _ = call("POST", "/v1/chats/sync", "wrong-token", {"have": {}})
    check("chats: not without the token", code == 401)

    v43_chat_file_tests(token)

    def settings(**values):
        return call("POST", "/v1/app-settings/sync", token,
                    {"values": values})[1]["values"]
    settings(accent={"v": "ice", "t": 100})
    check("settings: the later change wins, both ways",
          settings(accent={"v": "moss", "t": 50})["accent"]["v"] == "ice"
          and settings(accent={"v": ["a"], "t": 150})["accent"]["v"] == ["a"]
          and settings()["accent"]["t"] == 150)

    code, line = call("GET", "/v1/timeline", token)
    check("GET /v1/timeline has the stack run", code == 200 and any(
        "everything" in e["text"] for e in line["events"]),
        str(line)[:300])
    code, used = call("GET", "/v1/usage", token)
    check("GET /v1/usage", code == 200 and len(used["days"]) == 14)
    code, health = call("GET", "/v1/checkup", token, timeout=20)
    check("GET /v1/checkup", code == 200 and any(
        c["id"] == "stack" and c["fix"] == {"kind": "stack"}
        for c in health["checks"]), str(health)[:300])
    code, ups = call("GET", "/v1/updates", token)
    check("GET /v1/updates", code == 200 and ups["checking"] is False
          and ups["job"] is None, str(ups)[:200])
    code, _ = call("POST", "/v1/updates/run", token, {"ids": ["windows"]})
    check("updates: unknown component -> 400", code == 400)
    code, _ = call("POST", "/v1/quick", token, {"action": "explode"})
    check("quick: unknown action -> 400", code == 400)
    code, res = call("POST", "/v1/quick", token,
                     {"action": "lock", "dry_run": True})
    check("quick: dry run", code == 200 and res["ok"] is True)
    code, _ = call("POST", "/v1/clipboard", token, {})
    check("clipboard: text is required", code == 400)
    code, invite = call("POST", "/v1/security/invite", token,
                        {"name": "iPad"})
    code2, _ = call("GET", "/v1/status", invite.get("token", ""))
    _, listed = call("GET", "/v1/security/devices", token)
    check("invite: a separate token that works and is listed",
          code == 201 and code2 == 200 and any(
              d["name"] == "iPad" for d in listed["devices"]),
          str(listed)[:300])
    code, _ = call("POST", "/v1/backup/import", token,
                   {"commands": ["not an object"]})
    check("import: a damaged file changes nothing", code == 400)
    # A refused request must not leave its body on the connection.
    with socket.create_connection(("127.0.0.1", PORT), timeout=5) as conn:
        conn.sendall(b"POST /v1/commands HTTP/1.1\r\nHost: a\r\n"
                     b"Content-Length: 7\r\n\r\n" + b'{"x":1}')
        data = b""
        while True:
            part = conn.recv(4096)
            if not part:
                break
            data += part
    check("401 with a body closes the connection",
          data.startswith(b"HTTP/1.1 401") and data.count(b"HTTP/1.1") == 1,
          str(data[:200]))


def wait_ping(proc: subprocess.Popen, lines: "queue.Queue | None" = None,
              timeout: float = 30) -> "str | bool | None":
    """Wait until /ping answers AND (when a line stream is attached) the
    PIN line has been read; returns the PIN, True (no line stream) or
    None on timeout."""
    deadline = time.time() + timeout
    pin = None
    ping_ok = False
    while time.time() < deadline:
        if not ping_ok:
            try:
                code, _ping = call("GET", "/ping", timeout=2)
                if code == 200:
                    ping_ok = True
            except OSError:
                pass
        if lines is not None and pin is None:
            try:
                line = lines.get(timeout=0.5)
            except queue.Empty:
                continue
            if line is None:
                continue
            OUT.write("[bridge] " + line.rstrip() + "\n")
            match = _PIN_RE.search(line)
            if match:
                pin = match.group(1)
        if ping_ok and (lines is None or pin is not None):
            return pin if lines is not None else True
        if lines is None:
            time.sleep(0.25)
    return pin


def main() -> int:
    # Dump all thread stacks if the test hangs (stderr, so it lands in the log).
    faulthandler.dump_traceback_later(480, exit=True)

    # In-process checks first (fast, no server needed).
    unit_tests()
    m17_unit_tests()
    m20_unit_tests()
    m21_unit_tests()
    m21_p3_unit_tests()
    v4_unit_tests()
    v4_update_tests()
    v48_watchdog_tests()
    v48_trial_tests()
    v48_guard_tests()

    # Fresh, ISOLATED data dir. It must NOT be bridge/data: that is the
    # real bridge's store dir, and its pairings.json holds the phone's
    # paired token. A test run that wiped it logged the phone out with
    # 401 "token rejected" (and the failed-token rate limiter then
    # answered 429 for a while). Everything the suite writes — config,
    # fixtures, pairings — stays in the temp dir; the real data dir is
    # never touched.
    data_dir = tempfile.mkdtemp(prefix="nexai-test-")
    atexit.register(shutil.rmtree, data_dir, True)
    for name in ("config.json", "pairings.json", "settings.json",
                 "services.json", "commands.json", "smoke_trace.txt",
                 "test_out.txt", "test_err.txt", "basalt-test.log"):
        try:
            os.remove(os.path.join(data_dir, name))
        except OSError:
            pass

    # --- M19 fixtures: services, commands, a Basalt-style log -----------
    fake_port1 = free_port()
    fake_port2 = free_port()
    script = os.path.abspath(os.path.join("bridge", "fake_service.py"))
    py = sys.executable
    basalt_log = os.path.abspath(os.path.join(data_dir, "basalt-test.log"))
    with open(basalt_log, "w", encoding="utf-8") as fh:
        fh.write("starting basalt\n")
        fh.write("2026-12-19 09:00:00 done: prompt=10 completion=200 "
                 "pp=101.0t/s tg=40.0t/s acc=80.0%\n")
        fh.write("some unrelated line\n")
        fh.write("2026-12-19 09:05:00 done: prompt=30 completion=500 "
                 "pp=123.4t/s tg=45.6t/s acc=87.5%\n")
    services = {"services": [
        {"id": "fake1", "name": "Fake One", "port": fake_port1,
         "log": os.path.abspath(os.path.join(data_dir, "fake1.log")),
         "start": {"command": '"%s" "%s" --port %d --tag one'
                            % (py, script, fake_port1)},
         "restart_warning": "fake one restart"},
        {"id": "fake2", "name": "Fake Two", "port": fake_port1,
         "log": os.path.abspath(os.path.join(data_dir, "fake2.log")),
         "start": {"command": '"%s" "%s" --port %d --tag two'
                            % (py, script, fake_port1)},
         "stop_warning": "fake two stop"},
        {"id": "basalt", "name": "Basalt (test)", "port": None,
         "log": basalt_log},
        # M21: a status-only card (no buttons) whose running state comes
        # from a status_command, not from a pid or a port.
        {"id": "statusonly", "name": "Status Only",
         "status_command": 'cmd /c echo gateway is not running',
         "status_only": True},
    ]}
    with open(os.path.join(data_dir, "services.json"), "w",
              encoding="utf-8") as fh:
        json.dump(services, fh)
    with open(os.path.join(data_dir, "commands.json"), "w",
              encoding="utf-8") as fh:
        json.dump({"commands": [
            {"id": "hello", "name": "Hello", "command": "echo hello-world-marker",
             "timeout_s": 15, "confirm": True},
            {"id": "slow", "name": "Slow",
             "command": '"%s" -c "import time; time.sleep(30)"' % py,
             "timeout_s": 60},
        ]}, fh)
    with open(os.path.join(data_dir, "config.json"), "w",
              encoding="utf-8") as fh:
        # llamacpp_url points at a DEAD port on purpose: the M21
        # model-speed monitor derives Basalt's /metrics URL from it,
        # and the real Basalt on 8080 would answer and mask the
        # fixture log this test reads. The /metrics parsing itself is
        # covered by m21_unit_tests().
        json.dump({"terminal_enabled": False,
                   "llamacpp_url": "http://127.0.0.1:%d/v1" % free_port()},
                  fh)

    proc = start_bridge(["--fake-llm", "--port", str(PORT),
                         "--data-dir", data_dir])
    lines: "queue.Queue" = queue.Queue()

    def _pump(p: subprocess.Popen, q: "queue.Queue") -> None:
        try:
            if p.stdout is None:
                return
            for line in p.stdout:
                q.put(line)
        finally:
            q.put(None)

    threading.Thread(target=_pump, daemon=True, args=(proc, lines)).start()

    spawned_pids: list[int] = []   # fake services + restarted bridges to kill

    def service_pids(token: str) -> list[int]:
        try:
            code, payload = call("GET", "/v1/services", token, timeout=5)
        except OSError:
            return []
        if code != 200:
            return []
        pids = [s["pid"] for s in payload.get("services", [])
                if s.get("pid") and s["id"] != "bridge"]
        return pids

    try:
        pin = wait_ping(proc, lines, timeout=30)
        check("bridge started + PIN printed", pin is not None, str(pin))
        if pin is None:
            OUT.flush()
            sys.stdout.write(OUT.getvalue())
            return 1
        wrong_pin = "999999" if pin != "999999" else "111111"

        status_code, ping = call("GET", "/ping")
        check("GET /ping", status_code == 200 and ping.get("app") == "nex-bridge")
        check("/ping reports the package version",
              ping.get("version") == bridge_version(), str(ping.get("version")))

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
        check("pair returns addresses",
              isinstance(pair.get("addresses"), list) and len(pair["addresses"]) >= 1)

        # --- status (M19 fields) ----------------------------------------
        status_code, st = call("GET", "/v1/status", token)
        check("GET /v1/status", status_code == 200 and st.get("fake") is True)
        check("status version is the package version",
              st.get("version") == bridge_version(),
              str(st.get("version")))
        check("status carries terminal_enabled (off)",
              st.get("terminal_enabled") is False, str(st.get("terminal_enabled")))
        check("GET /v1/status carries the M17 fields",
              isinstance(st.get("public_url"), str)
              and isinstance(st.get("bind_host"), str)
              and isinstance(st.get("issues"), list))

        # --- system + history (ram_available_mb added in M19) -----------
        status_code, sysinfo = call("GET", "/v1/system", token)
        check("GET /v1/system", status_code == 200 and "t" in sysinfo)
        check("system sample carries ram_available_mb",
              "ram_available_mb" in sysinfo, str(sorted(sysinfo.keys())))

        status_code, hist = call("GET", "/v1/system/history?seconds=60", token)
        check("GET /v1/system/history",
              status_code == 200 and isinstance(hist.get("samples"), list))

        # --- routes removed in M19 --------------------------------------
        for path in ("/v1/models", "/v1/files/roots", "/v1/conversations?since=0",
                     "/v1/agent/sessions", "/v1/server/start"):
            method = "POST" if path.startswith("/v1/server") else "GET"
            status_code, _body = call(method, path, token)
            check("removed route 404: %s" % path, status_code == 404,
                  str(status_code))

        # --- services (M19) ----------------------------------------------
        status_code, svcs = call("GET", "/v1/services", token)
        ids = {s["id"] for s in svcs.get("services", [])}
        check("GET /v1/services lists config services + the bridge card",
              status_code == 200
              and {"fake1", "fake2", "basalt", "bridge"} <= ids, str(ids))
        bridge_card = next((s for s in svcs.get("services", [])
                            if s["id"] == "bridge"), {})
        check("bridge card: running with pid + uptime",
              bridge_card.get("running") is True
              and isinstance(bridge_card.get("pid"), int)
              and bridge_card.get("uptime_s") is not None, str(bridge_card))
        status_code, own_log = call("GET", "/v1/services/bridge/log?lines=50",
                                    token)
        check("4.5: the bridge's own log can be opened",
              status_code == 200 and isinstance(own_log.get("lines"), list)
              and bridge_card.get("has_log") is True, str(own_log)[:200])
        # M21 bug 7: the bridge card is restart-only, and every card
        # carries its state + the buttons the app may show.
        check("bridge card: restart-only, state ready (M21 bug 7)",
              bridge_card.get("actions") == ["restart"]
              and bridge_card.get("state") == "ready"
              and bridge_card.get("status_only") is False,
              str(bridge_card))
        statusonly_card = next((s for s in svcs.get("services", [])
                                if s["id"] == "statusonly"), {})
        check("status-only card: no buttons, stopped (M21 bug 7)",
              statusonly_card.get("status_only") is True
              and statusonly_card.get("actions") == []
              and statusonly_card.get("running") is False
              and statusonly_card.get("state") == "stopped",
              str(statusonly_card))
        fake1_card = next((s for s in svcs.get("services", [])
                           if s["id"] == "fake1"), {})
        check("regular card: start/stop/restart buttons + state field",
              fake1_card.get("actions") == ["start", "stop", "restart"]
              and fake1_card.get("state") == "stopped"
              and fake1_card.get("status_only") is False,
              str(fake1_card))
        # M21 phase 2: has_log tells the app which cards offer the
        # full-screen log viewer.
        basalt_card = next((s for s in svcs.get("services", [])
                            if s["id"] == "basalt"), {})
        check("has_log: true with a log file, false without (M21 p2)",
              basalt_card.get("has_log") is True
              and statusonly_card.get("has_log") is False,
              "basalt=%s statusonly=%s" % (basalt_card.get("has_log"),
                                           statusonly_card.get("has_log")))

        status_code, start1 = call("POST", "/v1/services/fake1/start", token, {})
        check("start fake1 (hidden detached fake service)",
              status_code == 200 and start1.get("ok") is True
              and start1["service"].get("running") is True
              and start1["service"].get("pid"),
              str(start1)[:200])
        spawned_pids.extend(service_pids(token))

        status_code, logcheck = call("GET", "/v1/services", token)
        fake1 = next((s for s in logcheck.get("services", [])
                      if s["id"] == "fake1"), {})
        check("service log tail shows the startup line",
              any("fake service up" in line
                  for line in fake1.get("log_tail", [])),
              str(fake1.get("log_tail"))[:160])

        # Port conflict: fake2 shares fake1's port.
        status_code, conflict = call("POST", "/v1/services/fake2/start", token, {})
        check("same-port start -> 409 with the conflict named",
              status_code == 409 and conflict.get("error") == "conflict"
              and any(c["id"] == "fake1" for c in conflict.get("conflicts", [])),
              str(conflict)[:200])

        status_code, forced = call("POST", "/v1/services/fake2/start", token,
                                   {"stop_conflicts": True})
        check("start with stop_conflicts stops the other first",
              status_code == 200 and forced.get("ok") is True
              and forced["service"].get("running") is True,
              str(forced)[:200])
        status_code, after = call("GET", "/v1/services", token)
        f1 = next((s for s in after.get("services", []) if s["id"] == "fake1"), {})
        f2 = next((s for s in after.get("services", []) if s["id"] == "fake2"), {})
        check("conflict resolved: fake1 stopped, fake2 running",
              f1.get("running") is False and f2.get("running") is True,
              "fake1=%s fake2=%s" % (f1.get("running"), f2.get("running")))
        spawned_pids.extend(service_pids(token))

        status_code, stopres = call("POST", "/v1/services/fake2/stop", token, {})
        check("stop fake2", status_code == 200 and stopres.get("ok") is True
              and stopres["service"].get("running") is False,
              str(stopres)[:200])

        status_code, restart = call("POST", "/v1/services/fake1/restart", token, {})
        check("restart fake1", status_code == 200 and restart.get("ok") is True
              and restart.get("restarted") is True
              and restart["service"].get("running") is True,
              str(restart)[:200])
        spawned_pids.extend(service_pids(token))

        status_code, nf = call("POST", "/v1/services/nope/start", token, {})
        check("unknown service -> 404", status_code == 404, str(status_code))

        # --- saved commands (M19) ----------------------------------------
        status_code, cmds = call("GET", "/v1/commands", token)
        by_id = {c["id"]: c for c in cmds.get("commands", [])}
        # M20: the public shape carries command/cwd now (BRIDGE_API.md
        # section 7); the old M19 contract hid the command text.
        check("GET /v1/commands (ids + names, confirm flags, M20 shape)",
              status_code == 200 and "hello" in by_id
              and by_id["hello"]["confirm"] is True
              and by_id["hello"]["name"] == "Hello"
              and by_id["hello"].get("command") == "echo hello-world-marker"
              and "cwd" in by_id["hello"],
              str(cmds)[:200])
        # --- M21 bug 1: command editing is gated ---------------------------
        check("GET /v1/commands reports commands_editable (off)",
              cmds.get("commands_editable") is False,
              str(cmds.get("commands_editable")))
        status_code, gated = call("POST", "/v1/commands", token,
                                  {"name": "Gated", "command": "echo gated"})
        check("command create with editing off -> 403 (M21 bug 1)",
              status_code == 403 and gated.get("error") == "forbidden"
              and "commands_editable" in gated.get("message", ""),
              str(gated)[:200])
        status_code, gated = call("PUT", "/v1/commands/hello", token,
                                  {"name": "Gated Edit"})
        check("command update with editing off -> 403", status_code == 403)
        status_code, gated = call("DELETE", "/v1/commands/hello", token)
        check("command delete with editing off -> 403", status_code == 403)
        # Running existing saved commands stays allowed either way
        # (checked just below with "hello").

        # Turn the dedicated switch on and restart; editing must work.
        with open(os.path.join(data_dir, "config.json"), "r",
                  encoding="utf-8") as fh:
            cfg_now = json.load(fh)
        cfg_now["commands_editable"] = True
        with open(os.path.join(data_dir, "config.json"), "w",
                  encoding="utf-8") as fh:
            json.dump(cfg_now, fh)
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        lines = queue.Queue()
        proc = start_bridge(["--fake-llm", "--port", str(PORT),
                             "--data-dir", data_dir])
        threading.Thread(target=_pump, daemon=True, args=(proc, lines)).start()
        ready = wait_ping(proc, None, timeout=30) is not None
        check("bridge restarted with commands_editable on", ready)
        status_code, st = call("GET", "/v1/status", token)
        check("status reports commands_editable on + startup info (M21)",
              status_code == 200 and st.get("commands_editable") is True
              and isinstance(st.get("startup"), dict)
              and isinstance(st["startup"].get("description"), str),
              str(st)[:240])
        status_code, cmds2 = call("GET", "/v1/commands", token)
        check("GET /v1/commands reports commands_editable (on)",
              status_code == 200 and cmds2.get("commands_editable") is True)

        status_code, run = call("POST", "/v1/commands/hello/run", token, {})
        check("run saved command by id -> output",
              status_code == 200 and run.get("ok") is True
              and "hello-world-marker" in run.get("output", ""),
              str(run)[:200])

        status_code, nf = call("POST", "/v1/commands/nope/run", token, {})
        check("unknown command -> 404", status_code == 404, str(status_code))

        status_code, slow = call("POST", "/v1/commands/slow/run", token,
                                 {"timeout_s": 1}, timeout=30)
        check("command timeout -> timed_out",
              status_code == 200 and slow.get("timed_out") is True,
              str(slow)[:200])

        # --- M20: command management -------------------------------------
        status_code, created = call("POST", "/v1/commands", token,
                                    {"name": "Temp Cmd",
                                     "command": "echo m20-temp-marker"})
        temp_id = (created.get("command") or {}).get("id") or ""
        check("POST /v1/commands creates (slugified id)",
              status_code == 201 and temp_id == "temp-cmd",
              str(created)[:200])
        created_cmd = created.get("command") or {}
        check("created command carries its text (M20 public shape)",
              created_cmd.get("command") == "echo m20-temp-marker"
              and "cwd" in created_cmd,
              str(created_cmd)[:200])
        status_code, dup = call("POST", "/v1/commands", token,
                                {"name": "Temp Cmd", "command": "echo dup"})
        check("duplicate id gets a -2 suffix",
              status_code == 201
              and (dup.get("command") or {}).get("id") == "temp-cmd-2",
              str(dup)[:200])
        status_code, upd = call("PUT", "/v1/commands/" + temp_id, token,
                                {"name": "Temp Cmd Renamed",
                                 "confirm": True})
        check("PUT /v1/commands/{id} updates in place",
              status_code == 200
              and (upd.get("command") or {}).get("name")
              == "Temp Cmd Renamed"
              and (upd.get("command") or {}).get("confirm") is True,
              str(upd)[:200])
        status_code, nf = call("PUT", "/v1/commands/nope", token,
                               {"name": "x"})
        check("PUT unknown command -> 404", status_code == 404)
        status_code, badcmd = call("POST", "/v1/commands", token,
                                   {"name": "  ", "command": "echo x"})
        check("POST /v1/commands without a name -> 400",
              status_code == 400)

        # --- M20: command run history -------------------------------------
        status_code, hist = call("GET", "/v1/commands/history", token)
        hello_entry = next((h for h in hist.get("history", [])
                            if h.get("id") == "hello"), None)
        check("GET /v1/commands/history records runs",
              status_code == 200 and hello_entry is not None
              and hello_entry.get("ok") is True
              and hello_entry.get("exit_code") == 0
              and "hello-world-marker" in hello_entry.get("output_head", ""),
              str(hist)[:240])

        # --- M20: laptop power (dry runs: CI never reboots) ----------------
        status_code, pwr = call("GET", "/v1/power", token)
        check("GET /v1/power reports uptime + supported actions",
              status_code == 200 and "sleep" in pwr.get("actions", [])
              and isinstance(pwr.get("system_uptime_s"),
                             (int, float))
              and pwr.get("supported") is (os.name == "nt"),
              str(pwr)[:200])
        status_code, dry = call("POST", "/v1/power", token,
                                {"action": "restart", "delay_s": 5,
                                 "dry_run": True})
        check("power dry_run returns the command without running it",
              os.name != "nt" or (
                  status_code == 200 and dry.get("dry_run") is True
                  and dry.get("command") == "shutdown /r /t 5"),
              str(dry)[:200])
        status_code, badp = call("POST", "/v1/power", token,
                                 {"action": "explode"})
        check("unknown power action -> 400", status_code == 400)
        status_code, canc = call("POST", "/v1/power/cancel", token,
                                 {"dry_run": True})
        check("power cancel dry_run",
              os.name != "nt" or (
                  status_code == 200 and canc.get("dry_run") is True
                  and canc.get("command") == "shutdown /a"),
              str(canc)[:200])

        # --- M20: schedules ------------------------------------------------
        status_code, sched = call("POST", "/v1/schedules", token,
                                  {"command_id": "hello",
                                   "mode": "interval", "every_minutes": 1})
        sched_id = (sched.get("schedule") or {}).get("id") or ""
        check("POST /v1/schedules (interval) -> 201",
              status_code == 201 and bool(sched_id), str(sched)[:200])
        status_code, listed = call("GET", "/v1/schedules", token)
        item = next((s for s in listed.get("schedules", [])
                     if s.get("id") == sched_id), {})
        check("GET /v1/schedules lists with command name + next_run",
              status_code == 200 and item.get("command_name") == "Hello"
              and item.get("missing_command") is False
              and item.get("next_run") is not None,
              str(item)[:240])
        for bad, why in (
                ({"command_id": "ghost", "mode": "interval"},
                 "unknown command"),
                ({"command_id": "hello", "mode": "hourly"}, "bad mode"),
                ({"command_id": "hello", "mode": "daily", "at": "25:99"},
                 "malformed at"),
                ({"command_id": "hello", "mode": "weekly", "at": "09:00"},
                 "weekly without day"),
        ):
            status_code, _b = call("POST", "/v1/schedules", token, bad)
            check("schedule validation -> 400 (%s)" % why,
                  status_code == 400, str(status_code))
        # A fresh interval schedule is due at once; the runner ticks every
        # 10 s, so wait for the first run to land.
        fired = None
        for _ in range(30):
            time.sleep(0.5)
            _c, lst = call("GET", "/v1/schedules", token)
            item = next((s for s in lst.get("schedules", [])
                         if s.get("id") == sched_id), {})
            if item.get("last_run"):
                fired = item
                break
        check("scheduled command runs on its own",
              fired is not None and fired.get("last_ok") is True
              and fired.get("last_exit") == 0,
              str(fired)[:240])
        status_code, toggled = call("POST",
                                    "/v1/schedules/%s/toggle" % sched_id,
                                    token, {"enabled": False})
        check("toggle schedule off",
              status_code == 200
              and (toggled.get("schedule") or {}).get("enabled") is False,
              str(toggled)[:200])
        status_code, gone = call("DELETE", "/v1/schedules/%s" % sched_id,
                                 token)
        check("DELETE /v1/schedules/{id}",
              status_code == 200 and gone.get("removed") == sched_id,
              str(gone)[:200])
        status_code, nf = call("DELETE", "/v1/schedules/nope", token)
        check("DELETE unknown schedule -> 404", status_code == 404)

        # --- M20: the events stream ---------------------------------------
        # fake1 is running at this point; flipping its state must surface
        # as a service_state event while the SSE connection is open.
        def _flip_fake1():
            time.sleep(1.5)
            try:
                _c, _sv = call("GET", "/v1/services", token)
                _f1 = next((s for s in _sv.get("services", [])
                            if s.get("id") == "fake1"), {})
                _act = "stop" if _f1.get("running") else "start"
                call("POST", "/v1/services/fake1/" + _act, token, {})
            except OSError:
                pass
        threading.Thread(target=_flip_fake1, daemon=True).start()
        req = urllib.request.Request(
            BASE + "/v1/events",
            headers={"Authorization": "Bearer " + token})
        seen = read_events(req, ["snapshot", "service_state"], timeout=35)
        snap = seen.get("snapshot") or []
        check("GET /v1/events sends the snapshot first",
              len(snap) == 1 and isinstance(snap[0].get("services"), list)
              and any(s.get("id") == "fake1" for s in snap[0]["services"])
              and "battery" in snap[0],
              str(snap)[:200])
        check("GET /v1/events publishes service_state on a change",
              any(e.get("id") == "fake1"
                  for e in seen.get("service_state", [])),
              str(seen.get("service_state"))[:200])

        # Clean up the managed commands.
        call("DELETE", "/v1/commands/" + temp_id, token)
        call("DELETE", "/v1/commands/temp-cmd-2", token)
        status_code, nf = call("DELETE", "/v1/commands/nope", token)
        check("DELETE unknown command -> 404", status_code == 404)

        # --- terminal (M19): off first -----------------------------------
        status_code, term = call("POST", "/v1/terminal", token,
                                 {"command": "echo nex-terminal"})
        check("terminal off -> 403 with the config hint",
              status_code == 403 and "terminal_enabled" in term.get("message", ""),
              str(term)[:200])

        # --- model speed from the Basalt log (M19) -----------------------
        status_code, speed = call("GET", "/v1/model/speed", token)
        check("GET /v1/model/speed reads the log",
              status_code == 200
              and (speed.get("latest") or {}).get("tg_tps") == 45.6
              and (speed.get("latest") or {}).get("pp_tps") == 123.4
              and (speed.get("latest") or {}).get("acc_pct") == 87.5
              and len(speed.get("history", [])) >= 2
              and speed.get("log", "").endswith("basalt-test.log"),
              str(speed)[:240])

        # --- chat jobs: emergency chat + resume + cancel -----------------
        status_code, job = call("POST", "/v1/chat/jobs", token,
                                {"messages": [{"role": "user", "content": "Hi"}],
                                 "params": {"temperature": 0.7}})
        check("POST /v1/chat/jobs without a model -> 201 (bridge picks one)",
              status_code == 201 and bool(job.get("job_id")), str(job)[:160])
        job_id = job.get("job_id")

        req = urllib.request.Request(
            BASE + "/v1/chat/jobs/" + job_id + "/stream?from=0",
            headers={"Authorization": "Bearer " + token})
        events1, _ = read_sse(req, max_deltas=10)
        check("first stream delivered 10 deltas then closed",
              events1["delta"] == 10 and events1["done"] == 0)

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

        status_code, recent = call("GET", "/v1/chat/jobs", token)
        check("GET /v1/chat/jobs (recent)",
              status_code == 200 and len(recent.get("jobs", [])) >= 1)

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

        status_code, nf = call("GET", "/v1/chat/jobs/zzz", token)
        check("unknown job -> 404", status_code == 404)

        status_code, badjob = call("POST", "/v1/chat/jobs", token, {"model": "x"})
        check("bad job body -> 400", status_code == 400)

        # --- keep awake ----------------------------------------------------
        status_code, ka = call("GET", "/v1/keepawake", token)
        check("GET /v1/keepawake", status_code == 200 and "enabled" in ka)

        status_code, ka_set = call("POST", "/v1/keepawake", token, {"enabled": True})
        check("POST /v1/keepawake", status_code == 200 and ka_set.get("enabled") is True)

        # --- PIN lockout + rate limiting (M13) ------------------------------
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

        status_code, rt = call("GET", "/v1/status", "wrong-token")
        check("bad token -> 401 + retry_after",
              status_code == 401 and rt.get("retry_after", 0) >= 1, str(rt))
        status_code, rl429 = call("GET", "/v1/status", "wrong-token")
        check("bad token while cooling -> 429",
              status_code == 429 and rl429.get("error") == "rate_limited",
              str(rl429))
        status_code, _ok = call("GET", "/v1/status", token)
        check("valid token resets the limiter", status_code == 200)

        # --- header budget (M11) --------------------------------------------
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

        # --- turn the terminal on; the token must survive a restart --------
        with open(os.path.join(data_dir, "config.json"), "r",
                  encoding="utf-8") as fh:
            cfg_now = json.load(fh)
        cfg_now["terminal_enabled"] = True
        with open(os.path.join(data_dir, "config.json"), "w",
                  encoding="utf-8") as fh:
            json.dump(cfg_now, fh)
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        lines = queue.Queue()
        proc = start_bridge(["--fake-llm", "--port", str(PORT),
                            "--data-dir", data_dir])
        threading.Thread(target=_pump, daemon=True, args=(proc, lines)).start()
        ready = wait_ping(proc, None, timeout=30) is not None
        check("restarted bridge answers /ping", ready)
        status_code, st = call("GET", "/v1/status", token)
        check("pairing token survives bridge restart (PIN only once)",
              status_code == 200 and st.get("fake") is True)
        check("terminal_enabled survived the restart",
              st.get("terminal_enabled") is True, str(st.get("terminal_enabled")))

        status_code, term = call("POST", "/v1/terminal", token,
                                 {"command": "echo nex-terminal-marker"})
        check("terminal on -> runs and returns output",
              status_code == 200 and term.get("ok") is True
              and "nex-terminal-marker" in term.get("output", ""),
              str(term)[:200])

        status_code, term_to = call(
            "POST", "/v1/terminal", token,
            {"command": SLEEP_30,
             "timeout_s": 1}, timeout=30)
        check("terminal timeout -> timed_out",
              status_code == 200 and term_to.get("timed_out") is True,
              str(term_to)[:200])

        status_code, term_bad = call("POST", "/v1/terminal", token, {"command": ""})
        check("empty terminal command -> 400", status_code == 400)

        v4_http_tests(token)

        # --- M21 phase 2: streaming terminal jobs --------------------------
        status_code, tjob = call("POST", "/v1/terminal/run", token,
                                 {"command": "echo nex-stream-job"})
        check("POST /v1/terminal/run -> 201 with a job id",
              status_code == 201 and bool(tjob.get("job_id")), str(tjob)[:160])
        tjob_id = tjob.get("job_id", "")
        tout = {}
        for _ in range(60):
            status_code, tout = call("GET", "/v1/terminal/run/" + tjob_id,
                                     token)
            if tout.get("state") == "done":
                break
            time.sleep(0.2)
        check("terminal job streams its output and finishes",
              status_code == 200 and tout.get("state") == "done"
              and "nex-stream-job" in tout.get("output", "")
              and tout.get("exit_code") == 0, str(tout)[:240])
        total_chars = tout.get("total", 0)
        status_code, tout2 = call(
            "GET", "/v1/terminal/run/%s?after=%d" % (tjob_id, total_chars),
            token)
        check("terminal job offset past the end returns nothing",
              status_code == 200 and tout2.get("output") == "",
              str(tout2)[:160])
        status_code, tslow = call(
            "POST", "/v1/terminal/run", token,
            {"command": SLEEP_30, "timeout_s": 60})
        tslow_id = tslow.get("job_id", "")
        time.sleep(1.0)
        status_code, tcancel = call("POST",
                                    "/v1/terminal/run/%s/cancel" % tslow_id,
                                    token)
        check("terminal Stop: cancel accepted",
              status_code == 200 and tcancel.get("cancelled") is True,
              str(tcancel)[:160])
        tfin = {}
        for _ in range(40):
            status_code, tfin = call("GET", "/v1/terminal/run/" + tslow_id,
                                     token)
            if tfin.get("state") == "done":
                break
            time.sleep(0.2)
        check("cancelled terminal job reaches done",
              status_code == 200 and tfin.get("state") == "done"
              and tfin.get("cancelled") is True, str(tfin)[:200])
        status_code, tnfb = call("GET", "/v1/terminal/run/zzz", token)
        check("unknown terminal job -> 404", status_code == 404)

        # --- M21 phase 2: the log viewer endpoint ---------------------------
        status_code, blog = call("GET", "/v1/services/basalt/log?lines=3",
                                 token)
        check("GET /v1/services/<id>/log returns the tail",
              status_code == 200 and blog.get("id") == "basalt"
              and isinstance(blog.get("lines"), list)
              and len(blog["lines"]) >= 1, str(blog)[:200])
        status_code, blog2 = call("GET", "/v1/services/statusonly/log",
                                  token)
        check("a service without a log answers empty, not 404",
              status_code == 200 and blog2.get("log") is None
              and blog2.get("lines") == [], str(blog2)[:160])
        status_code, blog3 = call("GET", "/v1/services/nosuch/log", token)
        check("log of an unknown service -> 404", status_code == 404)

        # --- M21 phase 2: backup export + import round-trip -----------------
        status_code, backup = call("GET", "/v1/backup/export", token)
        check("GET /v1/backup/export carries services/commands/schedules",
              status_code == 200 and backup.get("kind") == "nexai-backup"
              and any(s.get("id") == "fake1"
                      for s in backup.get("services", []))
              and any(c.get("id") == "hello"
                      for c in backup.get("commands", [])),
              str(backup)[:240])
        modified = json.loads(json.dumps(backup))
        for cmd in modified.get("commands", []):
            if cmd.get("id") == "hello":
                cmd["name"] = "hello-backup-test"
        modified["schedules"] = [{
            "id": "bk-test", "command_id": "hello", "mode": "interval",
            "every_minutes": 60, "enabled": False,
            "next_run": time.time() + 3600}]
        status_code, bimport = call("POST", "/v1/backup/import", token,
                                    modified)
        check("POST /v1/backup/import writes what it is given",
              status_code == 200 and bimport.get("ok") is True
              and bimport.get("written", {}).get("commands") == 2
              and bimport.get("written", {}).get("schedules") == 1,
              str(bimport)[:200])
        status_code, cmds_after = call("GET", "/v1/commands", token)
        check("imported commands are live",
              status_code == 200
              and any(c.get("name") == "hello-backup-test"
                      for c in cmds_after.get("commands", [])),
              str(cmds_after)[:200])
        status_code, scheds_after = call("GET", "/v1/schedules", token)
        check("imported schedules are live (scheduler reloaded)",
              status_code == 200
              and any(s.get("id") == "bk-test"
                      for s in scheds_after.get("schedules", [])),
              str(scheds_after)[:200])
        status_code, restore = call("POST", "/v1/backup/import", token,
                                    backup)
        check("re-importing the original export restores everything",
              status_code == 200 and restore.get("ok") is True,
              str(restore)[:160])
        status_code, cmds_restored = call("GET", "/v1/commands", token)
        check("the restore brought 'hello' back",
              status_code == 200
              and any(c.get("id") == "hello"
                      for c in cmds_restored.get("commands", []))
              and not any(c.get("name") == "hello-backup-test"
                          for c in cmds_restored.get("commands", [])),
              str(cmds_restored)[:200])

        # --- M21 phase 2: history zoom (30 min / 6 h / 24 h) ----------------
        status_code, hist60 = call("GET", "/v1/system/history?seconds=60",
                                   token)
        check("history zoom: 60 s answers with fine samples",
              status_code == 200 and len(hist60.get("samples", [])) >= 1,
              str(hist60)[:160])
        status_code, hist24 = call("GET", "/v1/system/history?seconds=86400",
                                   token)
        check("history zoom: 24 h is accepted (clamped)",
              status_code == 200 and "samples" in hist24)
        status_code, hist_big = call(
            "GET", "/v1/system/history?seconds=999999", token)
        check("history zoom: beyond 24 h is clamped, not rejected",
              status_code == 200 and "samples" in hist_big)

        # --- the bridge restarts itself (M19 services card) -----------------
        status_code, selfrestart = call("POST", "/v1/services/bridge/restart",
                                        token, {}, timeout=15)
        check("bridge self-restart accepted",
              status_code == 200 and selfrestart.get("ok") is True,
              str(selfrestart)[:200])
        # The old copy exits on its own (~0.8 s after answering). The
        # new hidden copy needs the script's 2 s sleep plus Python
        # startup. Wait for the OLD process to be gone first, otherwise
        # the ping below hits the dying old bridge and the next request
        # lands in the gap before the new copy binds the port.
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            pass
        back = wait_ping(proc, None, timeout=25) is not None
        check("bridge is back after its self-restart", back)
        status_code, st = call("GET", "/v1/status", token)
        check("token survives the self-restart too",
              status_code == 200 and st.get("version") == bridge_version())
        try:
            code, payload = call("GET", "/v1/services", token, timeout=5)
            if code == 200:
                card = next((s for s in payload.get("services", [])
                             if s["id"] == "bridge"), {})
                if card.get("pid"):
                    spawned_pids.append(card["pid"])
        except OSError:
            pass

        # --- M21 phase 3: speed test ---------------------------------------
        status_code, speedst = call("GET", "/v1/speedtest", token)
        check("GET /v1/speedtest shape",
              status_code == 200 and speedst.get("running") is False
              and isinstance(speedst.get("history"), list)
              and isinstance(speedst.get("daily"), dict)
              and speedst.get("prompt"),
              str(speedst)[:200])
        status_code, st_run = call("POST", "/v1/speedtest/run", token, {})
        check("POST /v1/speedtest/run starts",
              status_code == 200 and st_run.get("ok") is True,
              str(st_run)[:160])
        st_done = {}
        for _ in range(80):
            time.sleep(0.25)
            _c, st_done = call("GET", "/v1/speedtest", token)
            if st_done.get("running") is False and st_done.get("latest"):
                break
        check("speed test finishes with measured speeds",
              st_done.get("running") is False
              and (st_done.get("latest") or {}).get("gen_tps") is not None
              and len(st_done.get("history", [])) >= 1,
              str(st_done)[:240])
        status_code, st_daily = call("POST", "/v1/speedtest/daily", token,
                                     {"enabled": True, "at": "09:30"})
        check("daily speed test setting",
              status_code == 200
              and st_daily.get("daily", {}).get("enabled") is True
              and st_daily.get("daily", {}).get("at") == "09:30",
              str(st_daily)[:160])
        status_code, _st_bad = call("POST", "/v1/speedtest/daily", token,
                                    {"enabled": True, "at": "25:99"})
        check("daily with a bad time -> 400", status_code == 400)
        call("POST", "/v1/speedtest/daily", token, {"enabled": False})

        # --- M21 phase 3: watchdog ----------------------------------------
        status_code, wd = call("GET", "/v1/watchdog", token)
        check("GET /v1/watchdog shape",
              status_code == 200 and wd.get("enabled") is False
              and isinstance(wd.get("services"), dict)
              and wd.get("ram_alert_mb") == 1024, str(wd)[:200])
        status_code, wdup = call("POST", "/v1/watchdog", token,
                                 {"enabled": True,
                                  "services": {"basalt": {"enabled": True,
                                                          "max_restarts_per_hour": 2}},
                                  "ram_alert_mb": 512})
        check("POST /v1/watchdog persists",
              status_code == 200 and wdup.get("enabled") is True
              and wdup.get("ram_alert_mb") == 512
              and wdup.get("services", {}).get("basalt", {})
              .get("max_restarts_per_hour") == 2, str(wdup)[:240])
        status_code, wd2 = call("GET", "/v1/watchdog", token)
        check("watchdog settings survive a read-back",
              status_code == 200 and wd2.get("enabled") is True
              and wd2.get("ram_alert_mb") == 512)

        # --- M21 phase 3: ntfy ----------------------------------------------
        status_code, ntfy_st = call("GET", "/v1/ntfy", token)
        check("GET /v1/ntfy (off by default)",
              status_code == 200 and ntfy_st.get("enabled") is False
              and ntfy_st.get("topic") == ""
              and "ntfy.sh" in ntfy_st.get("honesty", ""),
              str(ntfy_st)[:200])
        status_code, ntfy_on = call("POST", "/v1/ntfy", token,
                                    {"enabled": True})
        check("enabling ntfy generates a long random topic",
              status_code == 200 and ntfy_on.get("enabled") is True
              and len(ntfy_on.get("topic", "")) >= 32,
              str(ntfy_on)[:160])
        status_code, ntfy_test = call("POST", "/v1/ntfy/test", token)
        check("ntfy test answers with a plain-word result",
              status_code == 200
              and isinstance(ntfy_test.get("ok"), bool)
              and isinstance(ntfy_test.get("message"), str),
              str(ntfy_test)[:160])
        status_code, ntfy_off = call("POST", "/v1/ntfy", token,
                                     {"enabled": False})
        check("ntfy turns off again (topic kept)",
              status_code == 200 and ntfy_off.get("enabled") is False
              and ntfy_off.get("topic") == ntfy_on.get("topic"))

        # --- M21 phase 3: processes -----------------------------------------
        status_code, procs = call("GET", "/v1/processes?limit=5", token)
        check("GET /v1/processes shape",
              status_code == 200
              and isinstance(procs.get("processes"), list)
              and isinstance(procs.get("gpu"), list)
              and isinstance(procs.get("supported"), bool)
              and len(procs["processes"]) <= 5, str(procs)[:200])
        status_code, pend = call("POST", "/v1/processes/end", token,
                                 {"pid": 0})
        check("ending pid 0 is refused",
              status_code == 200 and pend.get("ok") is False,
              str(pend)[:160])

        # --- M21 phase 3: security page --------------------------------------
        status_code, devs = call("GET", "/v1/security/devices", token)
        check("GET /v1/security/devices shows this device",
              status_code == 200
              and any(d.get("current") is True
                      for d in devs.get("devices", []))
              and all("token" not in d
                      for d in devs.get("devices", [])),
              str(devs)[:240])
        status_code, rot = call("POST", "/v1/security/rotate", token)
        check("rotate keeps this device, signs out the rest",
              status_code == 200 and rot.get("ok") is True
              and bool(rot.get("token")), str(rot)[:200])
        token = rot.get("token", token)
        status_code, devs2 = call("GET", "/v1/security/devices", token)
        check("the new token is this device",
              status_code == 200
              and any(d.get("current") is True
                      for d in devs2.get("devices", [])))
        dev_id = next((d["id"] for d in devs2.get("devices", [])
                       if d.get("current")), "")
        status_code, devdel = call("DELETE",
                                   "/v1/security/devices/" + dev_id, token)
        check("remove a paired device",
              status_code == 200 and devdel.get("ok") is True,
              str(devdel)[:160])
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        # Kill the fake services and any bridge copy the tests spawned.
        for pid in spawned_pids:
            try:
                if os.name == "nt":
                    subprocess.run(["taskkill", "/F", "/PID", str(pid), "/T"],
                                   capture_output=True, timeout=10)
                else:
                    os.kill(pid, 9)
            except (OSError, subprocess.SubprocessError):
                pass

    OUT.write("\n")
    if FAILURES:
        OUT.write("FAILED: " + ", ".join(FAILURES) + "\n")
    else:
        OUT.write("ALL BRIDGE TESTS PASSED\n")
    sys.stdout.write(OUT.getvalue())
    return 0 if not FAILURES else 1


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except SystemExit:
        raise
    except BaseException:
        import traceback
        OUT.write("\n--- CRASH (results so far) ---\n")
        traceback.print_exc(file=OUT)
        sys.stdout.write(OUT.getvalue())
        raise SystemExit(1)