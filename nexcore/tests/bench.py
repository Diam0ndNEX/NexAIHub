"""Speed of two bridges with the same data and the same requests, taking turns.

    python nexcore/tests/bench.py '["python3","old/bridge/nex_bridge.py"]' '["nexcore","run"]'
"""
import http.client, json, os, shutil, socket, statistics, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HEAD = {"Authorization": "Bearer t", "Content-Type": "application/json"}


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Model(BaseHTTPRequestHandler):
    """Sends the time with each piece, so the way through the bridge can be measured."""
    def do_GET(self):
        body = b'{"loaded": true, "data": [{"id": "m"}], "n_ctx": 262144, "requests": []}'
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_POST(self):
        n = int(json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"][0]["content"])
        self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.send_response(200); self.end_headers()
        for _ in range(n):
            self.wfile.write(b'data: {"choices":[{"delta":{"content":"%.6f "}}]}\n\n' % time.time())
            if n < 1000:
                time.sleep(0.0125)      # 80 tokens a second, like Basalt
        self.wfile.write(b"data: [DONE]\n\n")

    def log_message(self, *a): pass


def fill(data, model, service):
    def put(name, value):
        os.makedirs(os.path.dirname(os.path.join(data, name)), exist_ok=True)
        with open(os.path.join(data, name), "w") as f:
            json.dump(value, f)
    t = time.time()
    put("config.json", {"token": "t", "device_name": "bench", "llamacpp_url": "http://127.0.0.1:%d/v1" % model})
    fake = '"%s" "%s" --port ' % (sys.executable, os.path.join(ROOT, "nexcore", "tests", "fake_service.py"))
    put("services.json", {"services": [{"id": "s%d" % n, "name": "S", "port": p, "log": os.path.join(data, "s%d.log" % n), "start": {"command": fake + str(p)}} for n, p in enumerate(service)]})
    put("commands.json", {"commands": [{"id": "hi", "name": "Hi", "command": "echo hi"}]})
    put("graphs.json", [{"t": t - 30 * n, "gpu": {"name": "NVIDIA GeForce RTX 5060 Laptop GPU", "util_pct": 87.0, "vram_used_mb": 7480.0, "vram_total_mb": 8151.0, "temp_c": 71.0, "power_w": 78.5, "clock_mhz": 2100.0, "slowed_by": None},
                         "cpu_pct": 34.2, "cpu_power_w": 20.1, "ram_used_mb": 28100, "ram_total_mb": 32480, "ram_available_mb": 4380, "battery": {"percent": 100, "charging": False, "on_ac": True, "minutes_left": None},
                         "disk": {"free_gb": 113.2, "total_gb": 952.0}, "net": {"down_bps": 1200, "up_bps": 800}, "disk_io": {"read_bps": 0, "write_bps": 0}} for n in range(2870, 0, -1)])
    index = {}
    for n in range(150):
        key = "11111111-2222-3333-4444-%012X" % n
        index[key] = {"updated": t - n, "deleted": False}
        put("chats/%s.json" % key, {"title": "Chat %d" % n, "messages": [{"role": "user", "content": "Eine Frage über Wien. " * 20, "id": str(i)} for i in range(40)]})
    put("chats/index.json", index)


def main(commands):
    server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    results = [{}, {}]

    def note(who, name, value):
        results[who].setdefault(name, []).append(value)
    for turn in range(3):
        for who, command in enumerate(commands):
            data, port, services = tempfile.mkdtemp(prefix="bench-"), free_port(), [free_port() for _ in range(3)]
            fill(data, server.server_address[1], services)
            began = time.perf_counter()
            proc = subprocess.Popen(command + ["--port", str(port), "--data-dir", data], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            while True:
                try:
                    socket.create_connection(("127.0.0.1", port), 1).close()
                    break
                except OSError:
                    time.sleep(0.002)
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=60)

            def ask(method, path, body=None, c=conn):
                c.request(method, path, None if body is None else json.dumps(body), HEAD)
                r = c.getresponse()
                text = r.read()
                assert r.status < 300, (path, r.status, text[:200])
                return text
            ask("GET", "/ping")
            note(who, "start until the first answer, ms", (time.perf_counter() - began) * 1000)
            time.sleep(2)

            def cpu():
                f = open("/proc/%d/stat" % proc.pid).read().rsplit(")", 1)[1].split()
                return sum(map(int, f[11:15])) * 10.0   # ms, with the programs it started

            def ram():
                return int(open("/proc/%d/smaps_rollup" % proc.pid).read().split("Pss:")[1].split()[0]) / 1024
            note(who, "RAM at rest, MB", ram())
            for s in range(3):
                ask("POST", "/v1/services/s%d/start" % s, {})
            before = cpu()
            time.sleep(10)
            note(who, "CPU at rest, ms per minute", (cpu() - before) * 6)

            def many(name, count, method, path, body=None, pause=0.0):
                times = []
                for _ in range(count):
                    if pause:
                        time.sleep(pause)
                    t = time.perf_counter()
                    ask(method, path, body)
                    times.append((time.perf_counter() - t) * 1000)
                note(who, name + ", ms", statistics.median(times))
            many("ping", 500, "GET", "/ping")
            many("status", 200, "GET", "/v1/status")
            fresh = []
            for _ in range(200):
                t = time.perf_counter()
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
                c.request("GET", "/v1/status", None, dict(HEAD, Connection="close"))
                c.getresponse().read()
                fresh.append((time.perf_counter() - t) * 1000)
            note(who, "status over a new connection, ms", statistics.median(fresh))
            many("system numbers", 300, "GET", "/v1/system")
            many("services (3 running)", 12, "GET", "/v1/services", pause=2.2)
            many("graph of 24 hours", 20, "GET", "/v1/system/history?seconds=86400")
            many("checkup", 10, "GET", "/v1/checkup")
            many("run a saved command", 20, "POST", "/v1/commands/hi/run", {})
            many("chat sync, 150 chats to a new device", 5, "POST", "/v1/chats/sync", {"have": {}})
            many("service stop", 1, "POST", "/v1/services/s0/stop", {})
            many("service start", 1, "POST", "/v1/services/s0/start", {})

            def stream(n):
                job = json.loads(ask("POST", "/v1/chat/jobs", {"messages": [{"role": "user", "content": str(n)}]}))["job_id"]
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
                began, lags = time.perf_counter(), []
                c.request("GET", "/v1/chat/jobs/%s/stream" % job, None, HEAD)
                for line in c.getresponse():
                    if line.startswith(b'data: {"i"'):
                        lags.append((time.time() - float(json.loads(line[6:])["c"])) * 1000)
                return lags, time.perf_counter() - began
            lags, _ = stream(200)
            note(who, "chat: delay of one token, ms", statistics.median(lags))
            note(who, "chat: slowest 1 % of tokens, ms", sorted(lags)[-2])
            lags, took = stream(20000)
            assert len(lags) == 20000
            note(who, "chat: most tokens per second", 20000 / took)
            done, end = [0] * 16, time.perf_counter() + 4

            def client(i):
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
                while time.perf_counter() < end:
                    ask("GET", "/v1/system", c=c)
                    done[i] += 1
            threads = [threading.Thread(target=client, args=(i,)) for i in range(16)]
            [t.start() for t in threads]
            [t.join() for t in threads]
            note(who, "16 clients at once, requests per second", sum(done) / 4)
            note(who, "RAM after all that, MB", ram())
            for s in range(3):
                ask("POST", "/v1/services/s%d/stop" % s, {})
            proc.kill()
            proc.wait()
            shutil.rmtree(data)
    print("%-44s %10s %10s %8s" % ("", "first", "second", "factor"))
    for name in results[0]:
        a, b = (statistics.median(r[name]) for r in results)
        print("%-44s %10.2f %10.2f %7.1fx" % (name, a, b, (b / a if "per second" in name else a / b) if a and b else 0))


if __name__ == "__main__":
    main([json.loads(a) for a in sys.argv[1:3]])
