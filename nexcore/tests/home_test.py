"""The way at home without Tailscale, and keeping Tailscale running.

    python nexcore/tests/home_test.py
"""
import hashlib, http.client, ipaddress, json, os, socket, ssl, subprocess, sys, tempfile, time, urllib.error, urllib.request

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


def own_ip():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("10.255.255.255", 1))
            ip = s.getsockname()[0]
        except OSError:
            return "127.0.0.1"
    # Test machines can have odd addresses; the door is only for home ones.
    a = ipaddress.ip_address(ip)
    return ip if any(a in ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")) else "127.0.0.1"


FAKE = """#!/bin/sh
state=$(cat "$NEX_FAKE_TAILSCALE")
echo "$*" >> "$NEX_FAKE_TAILSCALE.log"
case "$1" in
  status) echo "{\\"BackendState\\": \\"$state\\", \\"Self\\": {\\"DNSName\\": \\"legion.x.ts.net.\\"}}";;
  up) echo Running > "$NEX_FAKE_TAILSCALE";;
  ip) [ "$state" = Running ] && echo 100.101.102.103;;
esac
exit 0
"""


def main():
    folder = tempfile.mkdtemp(prefix="nex-home-")
    port, door = free_port(), free_port()
    with open(os.path.join(folder, "config.json"), "w") as f:
        json.dump({"token": "secret-token", "port": port, "home_port": door, "public_url": "https://legion.x.ts.net:8443",
                   "updates_check_daily": False}, f)
    env = dict(os.environ)
    state = os.path.join(folder, "tailscale-state")
    if not NT:
        with open(os.path.join(folder, "tailscale"), "w") as f:
            f.write(FAKE)
        os.chmod(f.name, 0o755)
        with open(state, "w") as f:
            f.write("Stopped")
        env.update(PATH=folder + os.pathsep + env["PATH"], NEX_FAKE_TAILSCALE=state)
    elif os.environ.get("CI"):
        # The rule of Windows' firewall, the way the owner gets it.
        subprocess.run([PROGRAM, "doctor", "--data-dir", folder], timeout=180, env=env)
    bridge = subprocess.Popen([PROGRAM, "run", "--fake-llm", "--data-dir", folder], env=env)

    def call(method, path, body=None, seconds=60):
        r = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), method=method, data=json.dumps(body).encode() if body is not None else None,
                                   headers={"Authorization": "Bearer secret-token"})
        try:
            with urllib.request.urlopen(r, timeout=seconds) as a:
                return a.status, json.load(a)
        except urllib.error.HTTPError as e:
            return e.code, json.load(e)

    def until(what, seconds=45):
        end = time.time() + seconds
        while time.time() < end:
            try:
                value = call("GET", "/v1/access")[1]
                if what(value):
                    return value
            except OSError:
                pass
            time.sleep(0.25)
        return value

    context = ssl.create_default_context()
    context.check_hostname, context.verify_mode = False, ssl.CERT_NONE
    host = own_ip()

    def home():
        c = http.client.HTTPSConnection(host, door, context=context, timeout=20)
        c.connect()
        return c

    def ask(c, method, path, body=None, token="secret-token"):
        c.request(method, path, body, {"Authorization": "Bearer " + token} if token else {})
        a = c.getresponse()
        return a.status, a.read()
    try:
        ready = until(lambda v: v["home"]["ready"])
        check("the door at home opens", ready["home"]["ready"] and ready["home"]["allowed"], ready)
        c = home()
        seen = hashlib.sha256(c.sock.getpeercert(True)).hexdigest()
        check("its certificate is the one the app is told", seen == ready["home"]["fp"], (seen, ready))
        check("TLS 1.3", c.sock.version() == "TLSv1.3", c.sock.version())
        check("ping", ask(c, "GET", "/ping", token=None)[0] == 200)
        check("the same connection is used again", ask(c, "GET", "/v1/status")[0] == 200 and c.sock is not None)
        big = b'{"texts": ["' + b"a " * 400000 + b'"]}'
        code, _ = ask(c, "POST", "/v1/chat/count", big)
        check("a large body arrives", code == 200, code)
        check("no token, no entry", ask(home(), "GET", "/v1/status", token="wrong")[0] == 401)
        c = home()
        c.request("GET", "/v1/system/stream", headers={"Authorization": "Bearer secret-token"})
        a = c.getresponse()
        lines = [a.readline() for _ in range(6)]
        check("live numbers flow", sum(line.startswith(b"data: ") for line in lines) >= 2, lines)
        c.close()
        with socket.create_connection((host, door), 5) as s:
            s.settimeout(5)
            s.sendall(b"GET /v1/status HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer secret-token\r\n\r\n")
            try:
                got = s.recv(200)
            except OSError:
                got = b""
            check("nothing without encryption", b"HTTP/1.1" not in got, got)
        lan = [a for a in call("GET", "/v1/access")[1]["addresses"] if a["kind"] == "lan"]
        check("the address says how", not lan or (lan[0]["port"], lan[0]["scheme"], lan[0]["fp"]) == (door, "https", seen), lan)
        where = {a["host"]: a for a in call("GET", "/v1/access")[1]["addresses"]}
        check("the address of Tailscale is always there", where["legion.x.ts.net"]["port"] == 8443, where)
        code, off = call("POST", "/v1/access", {"home": False})
        check("switched off: closed at once", off["home"]["on"] is False and ask(home(), "GET", "/v1/status")[0] == 403, off)
        call("POST", "/v1/access", {"home": True})
        check("... and open again", ask(home(), "GET", "/v1/status")[0] == 200)
        if not NT:
            up = until(lambda v: v["tailscale"]["connected"])
            check("Tailscale is started with the laptop", up["tailscale"]["connected"], up)
            with open(state, "w") as f:
                f.write("Stopped")
            code, up = call("POST", "/v1/access/tailscale")
            check("Tailscale from the phone", code == 200 and up["tailscale"]["connected"], up)
            check("... and its address is known", any(a["host"] == "100.101.102.103" for a in up["addresses"]), up)
            with open(state, "w") as f:
                f.write("NeedsLogin")
            code, up = call("POST", "/v1/access/tailscale")
            check("it says when a sign-in is needed", code == 502 and "sign in" in up["message"], up)
            problems = json.dumps(call("GET", "/v1/checkup")[1])
            check("the checkup says so too", "Tailscale is not connected" in problems, problems)
    finally:
        bridge.terminate()
        bridge.wait(20)
    print("\n" + ("FAILED: " + ", ".join(FAILS) if FAILS else "ALL GOOD"))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
