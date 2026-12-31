"""The program as a whole: guard, command line, and what is new in 5.0.

    python nexcore/tests/e2e_test.py
"""
import gzip, json, os, re, shutil, signal, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
NT = os.name == "nt"
PROGRAM = os.environ.get("NEX_PROGRAM") or os.path.join(ROOT, "nexcore", "target", "release", "nexcore" + (".exe" if NT else ""))
FAILS = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  " + str(detail)[:600]), flush=True)
    if not ok:
        FAILS.append(name)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Model(BaseHTTPRequestHandler):
    """A small Basalt: health, metrics, tokenize and a streamed reply."""
    asked = []

    def send(self, data, kind="application/json"):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.send(json.dumps({"/health": {"loaded": True, "model": "m"}, "/v1/models": {"data": [{"id": "qwen"}]}, "/props": {"n_ctx": 262144},
                              "/metrics": {"requests": [{"id": 1, "time": time.time() - 5, "decode_tok_s": 78.9, "output_tokens": 300,
                                                         "prompt_tokens": 1000, "reused": 0, "prompt_ms": 400}]}}.get(self.path, {})).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/tokenize":
            return self.send(json.dumps({"tokens": body["content"].split()}).encode())
        Model.asked.append(body)
        self.send_response(200)
        self.end_headers()
        for piece in ("Hal", "lo", None):
            chunk = {"choices": [{"delta": {"content": piece} if piece else {}, "finish_reason": None if piece else "stop"}]}
            if not piece:
                chunk.update(usage={"prompt_tokens": 9, "completion_tokens": 2}, timings={"predicted_per_second": 80.04})
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
            self.wfile.flush()
            time.sleep(0.05)
        self.wfile.write(b"data: [DONE]\n\n")

    def log_message(self, *a):
        pass


def consoles(call, raw, base, data):
    """5.1: real consoles. On Windows this is ConPTY with PowerShell and cmd."""
    class Console:
        def __init__(self, **body):
            code, answer = call("POST", "/v1/terminals", {"cols": 90, "rows": 25, **body})
            self.code, self.info = code, answer.get("terminal", answer)
            self.id, self.text, self.states, self.over = self.info.get("id"), "", [], False
            threading.Thread(target=self.read, daemon=True).start()

        def read(self):
            request = urllib.request.Request(base + "/v1/terminals/%s/stream" % self.id, headers={"Authorization": "Bearer secret-token"})
            name = ""
            try:
                for line in urllib.request.urlopen(request, timeout=60):
                    line = line.decode("utf-8").rstrip("\n")
                    if line.startswith("event: "):
                        name = line[7:]
                    elif line.startswith("data: "):
                        value = json.loads(line[6:])
                        if name == "data":
                            self.text += value["d"]
                        elif name == "state":
                            self.states.append(value)
                        elif name == "over":
                            self.states.append(value)
                            self.over = True
            except OSError:
                pass

        def type(self, text):
            return call("POST", "/v1/terminals/%s/input" % self.id, {"data": text})[0]

        def wait(self, test, seconds=25):
            end = time.time() + seconds
            while time.time() < end:
                if test(self):
                    return True
                time.sleep(0.05)
            return False

        def now(self):
            return call("GET", "/v1/terminals/%s" % self.id)[1]["terminal"]

        def tail(self):
            return repr(self.text[-700:]) + " " + json.dumps(self.now())

    listed = call("GET", "/v1/terminals")[1]
    ids = [s["id"] for s in listed["shells"]]
    print("shells:", ids, flush=True)
    check("terminals: the shells of this laptop", ("cmd" in ids and ("pwsh" in ids or "powershell" in ids)) if NT else "bash" in ids, listed)
    for shell in [i for i in ids if i in ("pwsh", "powershell")] or ["bash"]:
        power = shell != "bash"
        t = Console(shell=shell, name="Main")
        check(shell + ": opens and shows a prompt", t.code == 201 and t.wait(lambda t: "133;B" in t.text if power else "133;A" in t.text, 40), t.tail())
        t.type("$env:NEXA = 'kept'; cd $env:TEMP\r" if power else "NEXA=kept; cd /tmp\r")
        check(shell + ": the folder is known", t.wait(lambda t: "temp" in t.now()["cwd"].lower() or "tmp" in t.now()["cwd"].lower()), t.tail())
        t.type("echo \"is-$env:NEXA-$((Get-Location).Path.Length -gt 0)\"\r" if power else "echo is-$NEXA\r")
        check(shell + ": what was set before is still there", t.wait(lambda t: "is-kept" in t.text), t.tail())
        t.type("$a = Read-Host 'Your name'; echo \"Hi-$a\"\r" if power else "read -p 'Your name: ' a; echo Hi-$a\r")
        t.wait(lambda t: t.text.count("Your name") >= 2, 10)
        t.type("grün\r")
        check(shell + ": a question can be answered, also with umlauts", t.wait(lambda t: "Hi-grün" in t.text), t.tail())
        t.type("Write-Host 'colour' -ForegroundColor Red\r" if power else "printf '\\033[31mcolour\\033[0m\\n'\r")
        # The word itself in red, not the line one typed with its own colours.
        red = lambda t: re.search(r"\x1b\[(?:(?:\d+;)*[39]1|38;5;[19])(?:;\d+)*m(?:\x1b\[[\d;?]*[A-Za-z])*colour", t.text)
        check(shell + ": colours arrive", t.wait(red), [repr(t.text[max(0, m.start() - 40):m.end() + 10]) for m in re.finditer("colour", t.text)])
        t.type((sys.executable if not power else "& '%s'" % sys.executable) + " -c \"import sys,shutil;print('tty',sys.stdin.isatty(),sys.stdout.isatty(),shutil.get_terminal_size().columns)\"\r")
        check(shell + ": programs see a real console", t.wait(lambda t: "tty True True 90" in t.text), t.tail())
        call("POST", "/v1/terminals/%s/resize" % t.id, {"cols": 120, "rows": 30})
        time.sleep(0.5)
        t.type((sys.executable if not power else "& '%s'" % sys.executable) + " -c \"import shutil;print('now',shutil.get_terminal_size().columns)\"\r")
        check(shell + ": another size reaches them", t.wait(lambda t: "now 120" in t.text), t.tail())
        if power:
            time.sleep(0.5)
            t.type("ping -t 127.0.0.1\r")
            check(shell + ": the running command is known", t.wait(lambda t: (t.now()["command"] or "").startswith("ping")), t.tail())
        else:
            t.type("sleep 60\r")
            check(shell + ": it is known to be busy", t.wait(lambda t: t.now()["busy"]), t.tail())
        time.sleep(1.5)
        t.type("\x03")
        check(shell + ": Ctrl+C ends a command", t.wait(lambda t: not t.now()["busy"]), t.tail())
        t.type("cmd /c exit 7\r" if power else "(exit 7)\r")
        check(shell + ": how a command ended", t.wait(lambda t: (t.now()["last_command"] or {}).get("exit_code") == 7), t.tail())
        if power:
            history = call("GET", "/v1/terminals/history")[1]["commands"]
            check(shell + ": the history", any(h["command"].startswith("ping") for h in history), history[:3])
        # Files in both directions.
        request = urllib.request.Request(base + "/v1/terminals/%s/file?name=nex%%20t%%C3%%A4st.txt" % t.id, method="POST", data=b"hello", headers={"Authorization": "Bearer secret-token"})
        sent = json.loads(urllib.request.urlopen(request, timeout=20).read())
        check(shell + ": a file arrives in its folder", os.path.isfile(sent["path"]) and raw("GET", "/v1/terminals/%s/file?path=%s" % (t.id, urllib.parse.quote(sent["name"])))[1] == b"hello", sent)
        os.remove(sent["path"])
        other = Console(shell=shell, command="echo typed-$(40+2)" if power else "echo typed-$((40+2))")
        check(shell + ": a second one, with a command", other.wait(lambda o: "typed-42" in o.text, 40), other.tail())
        check(shell + ": both are listed", len(call("GET", "/v1/terminals")[1]["terminals"]) == 2)
        call("DELETE", "/v1/terminals/" + other.id)
        t.type("exit 3\r")
        check(shell + ": its end", t.wait(lambda t: t.over and t.states[-1]["exit_code"] == 3), t.tail())
        call("DELETE", "/v1/terminals/" + t.id)
        check(shell + ": closed ones are gone", call("GET", "/v1/terminals")[1]["terminals"] == [])
    if NT:
        rows = call("GET", "/v1/processes?limit=50")[1]["processes"]
        check("processes: what each Python is there for", any("e2e_test" in (p["what"] or "") for p in rows), [p for p in rows if "python" in p["name"].lower()])
        check("processes: NexCore knows itself", any(p["service"] for p in rows if p["name"].lower().startswith("nexcore")) or not any(p["name"].lower().startswith("nexcore") for p in rows), [p for p in rows if p["service"]])
        t = Console(shell="cmd")
        t.wait(lambda t: "133;B" in t.text)
        t.type("cd /d %TEMP%\r")
        check("cmd: the folder is known", t.wait(lambda t: "temp" in t.now()["cwd"].lower()), t.tail())
        t.type("set /p x=Question? \r")
        t.wait(lambda t: t.text.count("Question?") >= 2, 10)
        t.type("42\r")
        t.type("echo got-%x%\r")
        check("cmd: a question can be answered", t.wait(lambda t: "got-42" in t.text), t.tail())
        pid = t.now()["pid"]
        call("DELETE", "/v1/terminals/" + t.id)
        time.sleep(1.5)
        left = subprocess.run(["tasklist", "/FI", "PID eq %d" % pid], capture_output=True, text=True).stdout
        check("cmd: closing the terminal ends the program", str(pid) not in left, left)
    check("terminals: a missing one", call("GET", "/v1/terminals/nope")[0] == 404)


def main():
    home, data = tempfile.mkdtemp(prefix="nex-home-"), tempfile.mkdtemp(prefix="nex-e2e-")
    port, service, model = free_port(), free_port(), free_port()
    server = ThreadingHTTPServer(("127.0.0.1", model), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    exe = os.path.join(home, os.path.basename(PROGRAM))
    shutil.copy(PROGRAM, exe)
    fake = os.path.join(ROOT, "nexcore", "tests", "fake_service.py")

    def put(name, value):
        with open(os.path.join(data, name), "w", encoding="utf-8") as f:
            json.dump(value, f)
    put("config.json", {"token": "secret-token", "terminal_enabled": True, "llamacpp_url": "http://127.0.0.1:%d/v1" % model, "device_name": "Läptop"})
    put("services.json", {"services": [{"id": "one", "name": "One", "port": service, "log": os.path.join(data, "one.log"),
                                       "start": {"command": '"%s" "%s" --port %d --tag needle' % (sys.executable, fake, service)}}]})
    mark = os.path.join(data, "ran.txt")
    put("commands.json", {"commands": [{"id": "mark", "name": "Mark", "command": 'echo ran > "%s"' % mark}]})
    base = "http://127.0.0.1:%d" % port

    def raw(method, path, body=None, headers=None, token="secret-token", timeout=30):
        h = {"Authorization": "Bearer " + token, **(headers or {})}
        request = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(), headers=h)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as r:
                return r.status, r.read(), r.headers
        except urllib.error.HTTPError as e:
            return e.code, e.read(), e.headers

    def call(method, path, body=None, **more):
        code, text, _ = raw(method, path, body, **more)
        return code, json.loads(text)

    def nex(*args, timeout=90):
        out = os.path.join(data, "cli.txt")     # not a pipe: the guard lives on
        with open(out, "wb") as f:
            done = subprocess.run([exe, *args, "--port", str(port), "--data-dir", data], stdout=f, stderr=f, timeout=timeout)
        with open(out, encoding="utf-8", errors="replace") as f:
            return done.returncode, f.read()

    def bridge_pid():
        try:
            return call("GET", "/v1/services", timeout=5)[1]["services"][0]["pid"]
        except (OSError, KeyError, ValueError):
            return None

    def new_pid(old, seconds=40):
        end = time.time() + seconds
        while time.time() < end:
            pid = bridge_pid()
            if pid and pid != old:
                return pid
            time.sleep(0.1)

    def events(path, wanted, act=None, seconds=20):
        """Reads a stream until `wanted(name, data)` says so."""
        request = urllib.request.Request(base + path, headers={"Authorization": "Bearer secret-token"})
        end = time.time() + seconds
        with urllib.request.urlopen(request, timeout=seconds) as r:
            if act:
                act()
            name = ""
            for line in r:
                line = line.decode("utf-8").strip()
                if line.startswith("event: "):
                    name = line[7:]
                elif line.startswith("data: ") and wanted(name, json.loads(line[6:])):
                    return json.loads(line[6:])
                if time.time() > end:
                    return None
    try:
        code, out = nex("up")
        check("up: starts the bridge and everything", code == 0 and "Everything is up" in out, out)
        code, out = nex("up")
        check("up twice: nothing is started again", "was already running" in out, out)
        status = call("GET", "/v1/status")[1]
        check("the bridge has a guard and sees the model", status["guarded"] and status["lmstudio"]["loaded"] == [{"key": "qwen", "context_length": 262144}], status)
        code, out = nex("status")
        check("status", code == 0 and "One: ready" in out, out)
        code, out = nex("pin")
        check("pin: shows the six digits", code == 0 and any(w.isdigit() and len(w) == 6 for w in out.split()), out)
        code, out = nex("doctor")
        check("doctor: never shows the token", code == 0 and "secret-token" not in out and "LISTENING" in out, out)
        # --- crash, restart ---------------------------------------------------
        old = bridge_pid()
        if NT:
            subprocess.run(["taskkill", "/F", "/PID", str(old)], capture_output=True)
        else:
            os.kill(old, signal.SIGKILL)
        began = time.time()
        new = new_pid(old)
        check("a killed bridge comes back", bool(new), new)
        print("     back after %.1f s" % (time.time() - began))
        check("... and the services did not notice", socket.create_connection(("127.0.0.1", service), 2).close() is None)
        call("POST", "/v1/services/bridge/restart", {})
        began = time.time()
        again = new_pid(new)
        check("restart from the phone", bool(again))
        print("     back after %.1f s" % (time.time() - began))
        line = [e["text"] for e in call("GET", "/v1/timeline")[1]["events"]]
        check("the timeline says what happened", any("crashed and was restarted" in t for t in line), line)
        # --- the real chat ------------------------------------------------------
        job = call("POST", "/v1/chat/jobs", {"messages": [{"role": "user", "content": "Hi"}], "params": {"chat_template_kwargs": {"enable_thinking": False}}})[1]["job_id"]
        done = events("/v1/chat/jobs/%s/stream" % job, lambda n, d: n == "done")
        check("chat: a reply of the model server", call("GET", "/v1/chat/jobs/" + job)[1]["content"] == "Hallo"
              and done["stats"]["tokens_per_s"] == 80.0 and Model.asked[-1]["model"] == "qwen"
              and Model.asked[-1]["chat_template_kwargs"] == {"enable_thinking": False}, done)
        check("chat: the model's own token count", call("POST", "/v1/chat/count", {"texts": ["a b c"]})[1]["counts"] == [3])
        speeds = {}
        for _ in range(40):
            speeds = call("GET", "/v1/model/speed")[1]
            if speeds["latest"]:
                break
            time.sleep(0.25)
        check("speed: from the server's /metrics", speeds["latest"] and speeds["latest"]["pp_tps"] == 2500.0, speeds)
        # --- new in 5.0 -----------------------------------------------------------
        packed, headers = raw("GET", "/", headers={"Accept-Encoding": "gzip"})[1:]
        check("long answers are packed", headers["Content-Encoding"] == "gzip" and b"NexCore" in gzip.decompress(packed))
        seen = []
        sample = events("/v1/system/stream", lambda n, d: n == "system" and seen.append(d) is None and len(seen) > 2)
        check("live numbers without asking again", sample and len(seen) == 3 and seen[2]["t"] > seen[1]["t"], seen)
        code, hits = call("GET", "/v1/logs/search?q=NEEDLE")
        check("search in all logs", any(h["service"] == "one" and "needle" in h["line"] for h in hits["results"]), hits)
        check("search: q is required", call("GET", "/v1/logs/search")[0] == 400)
        chat = "11111111-2222-3333-4444-55555555555A"
        call("POST", "/v1/chats/sync", {"put": [{"id": chat, "updated": 5, "chat": {"title": "Miete", "messages": [{"content": "Was kostet die Wohnung?"}]}}]})
        check("search in all chats", [r["id"] for r in call("GET", "/v1/chats/search?q=wohnung")[1]["results"]] == [chat])
        job = call("POST", "/v1/terminal/run", {"command": "echo a; sleep 1; echo b" if not NT else "echo a; Start-Sleep 1; echo b", "timeout_s": 60})[1]["job_id"]
        parts = []
        events("/v1/terminal/run/%s/stream" % job, lambda n, d: parts.append(d["output"].strip()) or n == "done", seconds=60)
        check("the terminal streams while it runs", parts[0] == "a" and "".join(parts) == "ab", parts)
        consoles(call, raw, base, data)
        check("numbers about the bridge", call("GET", "/v1/bridge/stats")[1]["requests"] > 10)
        code, rule = call("POST", "/v1/automations", {"name": "Mark it", "when": "service_stopped", "service": "one", "then": "command", "command_id": "mark"})
        check("automation: created", code == 201, rule)
        check("automation: a wrong one is refused", call("POST", "/v1/automations", {"when": "service_stopped", "service": "x", "then": "sleep"})[0] == 400)
        heard = events("/v1/events", lambda n, d: n == "automation", act=lambda: call("POST", "/v1/services/one/stop", {}))
        check("automation: stops -> runs the command", heard and heard["ok"] and os.path.exists(mark), heard)
        check("automation: in the timeline", any(e["kind"] == "automation" for e in call("GET", "/v1/timeline")[1]["events"]) or time.sleep(0))
        kept = call("GET", "/v1/backup/export")[1]
        call("DELETE", "/v1/automations/" + rule["automation"]["id"])
        check("automation: deleted", call("GET", "/v1/automations")[1]["automations"] == [])
        call("POST", "/v1/backup/import", kept)
        check("automation: part of the backup", len(call("GET", "/v1/automations")[1]["automations"]) == 1)
        code, page, headers = raw("GET", "/", token="none")
        check("the page in the browser", code == 200 and b"NexCore" in page and "default-src 'none'" in headers["Content-Security-Policy"])
        check("... shows nothing without a token", raw("GET", "/v1/services", token="wrong")[0] == 401)
        call("GET", "/v1/status")
        code, invite = call("POST", "/v1/security/invite", {"name": "x"})
        check("the PIN is only for the laptop itself", call("GET", "/v1/pin", token=invite["token"])[0] == 404)
        # --- a broken update: the way back, with the real program ------------------
        old = bridge_pid()
        shutil.copy(exe, os.path.join(home, "nexcore-old" + (".exe" if NT else "")))
        broken = os.path.join(home, "new")
        with open(broken, "wb") as f:
            f.write(b"#!/bin/sh\necho 'broken on purpose' >&2\nexit 1\n" if not NT else b"not a program")
        os.chmod(broken, 0o755)
        put("update-pending.json", {"before": os.path.join(home, "nexcore-old" + (".exe" if NT else "")), "after": "9.9.9"})
        os.rename(exe, exe + ".was")
        os.rename(broken, exe)
        call("POST", "/v1/services/bridge/restart", {})
        time.sleep(1.5)
        check("a broken update is taken back", bool(new_pid(old)))
        line = [e["text"] for e in call("GET", "/v1/timeline")[1]["events"]]
        check("... and the timeline says so", any("the old one is back" in t for t in line), line[:6])
        code, out = nex("down")
        check("down: stops the rest, not the bridge", code == 0 and "Everything is stopped" in out and bridge_pid(), out)
        code, out = nex("stop")
        time.sleep(2)
        check("stop: the guard does not bring it back", code == 0 and bridge_pid() is None, out)
        log = open(os.path.join(data, "bridge.log"), encoding="utf-8").read()
        check("the token is in no log", "secret-token" not in log and log.count("--- started") >= 3)
        check("nothing crashed on the way", "panicked" not in open(os.path.join(data, "bridge.err.log"), encoding="utf-8").read(),
              open(os.path.join(data, "bridge.err.log"), encoding="utf-8").read()[-500:])
    finally:
        nex("stop")
        shutil.rmtree(data, True)
        shutil.rmtree(home, True)
    print("FAILED: " + ", ".join(FAILS) if FAILS else "ALL END-TO-END TESTS PASSED")
    return bool(FAILS)


if __name__ == "__main__":
    raise SystemExit(main())
