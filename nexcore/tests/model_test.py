"""Settings of the model, presets, and the live view, with a stand-in for Basalt.

    python nexcore/tests/model_test.py
"""
import json, os, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
NT = os.name == "nt"
PROGRAM = os.environ.get("NEX_PROGRAM") or os.path.join(ROOT, "nexcore", "target", "release", "nexcore" + (".exe" if NT else ""))
FAILS = []
BASALT = r'''
import http.server, json, sys, time
if "--help" in sys.argv:
    print("""usage: basalt serve MODEL

options:
  -h, --help                 show this
  --max-context N            longest context in tokens
  --kv {fp16,int8,nvfp4}     format of the context
  --parallel N               answers at once
  --lazy                     load on demand
  --port PORT                where it listens
  --brand-new-thing N        only this version knows it""")
    raise SystemExit
args = sys.argv[1:]
get = lambda k, d: args[args.index(k) + 1] if k in args else d
if int(get("--max-context", "0")) > 300000:
    print("error: not enough VRAM: need 9.9 GiB, free 7.1 GiB", flush=True)
    raise SystemExit(1)
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        self.say(json.dumps({"loaded": True, "status": "ok", "n_ctx": int(get("--max-context", "0")), "args": args}).encode())
    def say(self, data):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if not body.get("stream"):
            return self.say(b'{"choices": [{"message": {"content": "OK"}}]}')
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Connection", "close"); self.end_headers()
        for i in range(body.get("max_tokens", 60)):
            self.wfile.write(b'data: {"choices": [{"delta": {"content": "x"}}]}\n\n'); self.wfile.flush(); time.sleep(0.02)
        self.wfile.write(b"data: [DONE]\n\n"); self.close_connection = True
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(get("--port", "0"))), H).serve_forever()
'''


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  " + str(detail)[:900]), flush=True)
    if not ok:
        FAILS.append(name)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def main():
    folder = tempfile.mkdtemp(prefix="nex-model-")
    port, model, gate = free_port(), free_port(), free_port()
    at = lambda *p: os.path.join(folder, *p)
    with open(at("fake.py"), "w") as f:
        f.write(BASALT)
    exe = at("basalt.cmd" if NT else "basalt")
    with open(exe, "w") as f:
        f.write('@"%s" "%s" %%*\n' % (sys.executable, at("fake.py")) if NT else '#!/bin/sh\nexec "%s" "%s" "$@"\n' % (sys.executable, at("fake.py")))
    os.chmod(exe, 0o755)
    for name in ("Qwen4-35B-NVFP4.basalt", "Agnes-3.1-Flash.basalt"):
        open(at(name), "w").close()
    command = '"%s" serve "%s" --port %d --max-context 262144 --kv nvfp4' % (at("basalt"), at("Qwen4-35B-NVFP4.basalt"), model)
    json.dump({"services": [{"id": "basalt", "name": "Basalt", "port": model, "health_url": "http://127.0.0.1:%d/health" % model, "log": at("basalt.log"),
                             "start": {"command": command, "cwd": folder}}]}, open(at("services.json"), "w"))
    json.dump({"token": "secret-token", "port": port, "home_access": False, "tailscale_keep": False, "gate_port": gate, "updates_check_daily": False,
               "llamacpp_url": "http://127.0.0.1:%d/v1" % model}, open(at("config.json"), "w"))
    bridge = subprocess.Popen([PROGRAM, "run", "--data-dir", folder])

    def call(method, path, body=None):
        r = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), method=method, data=json.dumps(body).encode() if body is not None else None,
                                   headers={"Authorization": "Bearer secret-token"})
        try:
            with urllib.request.urlopen(r, timeout=60) as a:
                return a.status, json.load(a)
        except urllib.error.HTTPError as e:
            return e.code, json.load(e)

    def finished(seconds=60):
        end = time.time() + seconds
        while time.time() < end:
            run = call("GET", "/v1/engines/run")[1]
            if run and not run["running"]:
                return run
            time.sleep(0.2)
        return run
    running = lambda: json.load(urllib.request.urlopen("http://127.0.0.1:%d/props" % model, timeout=5))["args"]
    line = lambda: json.load(open(at("services.json")))["services"][0]["start"]["command"]
    try:
        for _ in range(100):
            try:
                call("GET", "/v1/status")
                break
            except OSError:
                time.sleep(0.1)
        call("POST", "/v1/services/basalt/start", {})
        all_ = call("GET", "/v1/engines")[1]
        one = all_["engines"][0]
        keys = {s["key"]: s for s in one["settings"]}
        check("the settings that run now", keys["max-context"]["value"] == "262144" and keys["kv"]["value"] == "nvfp4" and one["model"]["name"] == "Qwen4 35B", one)
        check("only what this version knows", "vision" not in keys and "port" not in keys, sorted(keys))
        if not NT:    # a .cmd is not asked for its help
            check("... and all it knows", keys["brand-new-thing"]["group"] == "Everything else" and keys["kv"]["options"] == ["fp16", "int8", "nvfp4"] and keys["lazy"]["kind"] == "switch", keys)
        check("both models are found", sorted(m["name"] for m in all_["models"]) == ["Agnes 3.1 Flash", "Qwen4 35B"], all_["models"])
        code, out = call("POST", "/v1/engines/basalt/apply", {"values": {"max-context": "65536", "kv": None}})
        run = finished()
        check("a change is tried at once", code == 200 and run["ok"], run)
        check("... and the model runs with it", "65536" in running() and "--kv" not in running() and "65536" in line(), line())
        before = line()
        call("POST", "/v1/engines/basalt/apply", {"values": {"max-context": "999999"}})
        run = finished(90)
        check("what does not work goes back", run["ok"] is False and "not enough VRAM" in run["message"] and "running again" in run["message"], run)
        check("... really", line() == before and "65536" in running(), line())
        code, out = call("POST", "/v1/engines/basalt/apply", {"values": {"max-context": "1 & calc"}})
        check("nothing else can be started", code == 400 and line() == before, out)
        check("the port is not for changing", call("POST", "/v1/engines/basalt/apply", {"values": {"port": "1"}})[0] == 400)
        call("POST", "/v1/engines/presets/fast/use", {})
        run = finished()
        check("a preset", run["ok"] and "32768" in running(), run)
        time.sleep(1)
        check("... is marked", call("GET", "/v1/engines")[1]["presets"]["active"] == "fast")
        call("POST", "/v1/engines/presets/everyday/use", {})
        run = finished()
        check("back to everyday: as it was", run["ok"] and line() == before, line())
        time.sleep(1)
        code, out = call("POST", "/v1/engines/presets", {"name": "Mine", "icon": "star", "values": {"basalt": {"max-context": "8192"}}})
        mine = [p for p in out["list"] if p["name"] == "Mine"]
        check("an own preset", code == 200 and len(mine) == 1, out)
        check("... can go again", len(call("DELETE", "/v1/engines/presets/" + mine[0]["id"])[1]["list"]) == 4)
        call("POST", "/v1/engines/basalt/apply", {"model": at("Agnes-3.1-Flash.basalt")})
        check("another model", finished()["ok"] and "Agnes" in line(), line())
        # --- live ---------------------------------------------------------
        got = []

        def ask(tokens):
            body = json.dumps({"stream": True, "max_tokens": tokens}).encode()
            r = urllib.request.Request("http://127.0.0.1:%d/v1/chat/completions" % gate, body, {"Content-Type": "application/json"})
            try:
                got.append(urllib.request.urlopen(r, timeout=30).read().count(b'"x"'))
            except Exception as e:
                got.append(str(e))
        t = threading.Thread(target=ask, args=(150,))
        t.start()
        time.sleep(1.5)
        live = call("GET", "/v1/live")[1]
        check("the gate shows it while it writes", len(live["asks"]) == 1 and live["asks"][0]["state"] == "writing" and 20 < (live["asks"][0]["tps"] or 0) < 60, live)
        sample = call("GET", "/v1/system")[1]
        check("it is among the numbers of the laptop", len(sample["model"]["asks"]) == 1, sample["model"])
        t.join()
        live = call("GET", "/v1/live")[1]
        check("every byte arrived, and it is over", got == [150] and live["asks"] == [] and live["last"]["tokens"] == 150, (got, live))
        t = threading.Thread(target=ask, args=(2000,))
        t.start()
        time.sleep(1)
        id_ = call("GET", "/v1/live")[1]["asks"][0]["id"]
        code, live = call("POST", "/v1/live/%d/stop" % id_)
        t.join(5)
        check("stopped from the phone", code == 200 and not t.is_alive() and got[-1] != 2000, got)
        check("the line of speed", any(p > 5 for p in call("GET", "/v1/live")[1]["line"]), live)
    finally:
        try:
            call("POST", "/v1/services/basalt/stop", {})
        except OSError:
            pass
        bridge.terminate()
        bridge.wait(20)
    print("\n" + ("FAILED: " + ", ".join(FAILS) if FAILS else "ALL GOOD"))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
