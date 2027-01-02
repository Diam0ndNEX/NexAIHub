"""The bridge from the outside: every route over real HTTP.

Runs the program as the owner's laptop does, with a fake model. By default the
Rust program from `cargo build --release`; NEX_BRIDGE_CMD can name another one
(the Python bridge up to 4.8.1 was tested with the same file).

    python nexcore/tests/http_test.py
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
import urllib.parse
import urllib.request
from pathlib import Path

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


ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PROGRAM = os.environ.get("NEX_PROGRAM") or os.path.join(
    ROOT, "nexcore", "target", "release",
    "nexcore.exe" if os.name == "nt" else "nexcore")
COMMAND = json.loads(os.environ.get("NEX_BRIDGE_CMD") or "null") or [PROGRAM, "run"]
RUST = "NEX_BRIDGE_CMD" not in os.environ
_MAX_HEADER_BYTES = 32 * 1024


def bridge_version() -> str:
    return call("GET", "/ping")[1]["version"]


def start_bridge(proc_args: list) -> subprocess.Popen:
    return subprocess.Popen(
        COMMAND + proc_args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding="utf-8", errors="replace")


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


def request(method: str, path: str, token: str, data: bytes | None = None):
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.status, resp.read(), dict(resp.headers)
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read(), dict(exc.headers)


def v52_files_tests(token: str) -> None:
    """Every folder of the laptop."""
    quote = urllib.parse.quote
    ground = os.path.realpath(tempfile.mkdtemp(prefix="nex-all-",
                                               dir=os.path.expanduser("~")))

    def work(body):
        code, w = call("POST", "/v1/files/work", token, body)
        end = time.time() + 30
        while code == 202 and w["state"] == "working" and time.time() < end:
            time.sleep(0.05)
            w = call("GET", "/v1/files/work/" + w["id"], token)[1]
        return w

    def names(folder):
        return [e["name"] for e in call(
            "GET", "/v1/files/list?path=" + quote(folder), token)[1]["entries"]]

    try:
        code, places = call("GET", "/v1/files/places", token)
        root = "C:\\" if os.name == "nt" else "/"
        check("files: drives with their space", code == 200 and any(
            d["path"] == root and 0 < d["free"] < d["total"]
            for d in places["drives"]), str(places)[:400])
        code, top = call("GET", "/v1/files/list?path=" + quote(root), token)
        check("files: the whole drive can be opened",
              code == 200 and len(top["entries"]) > 3 and top["parent"] is None
              and any(e["folder"] for e in top["entries"]), str(top)[:300])
        a, b = os.path.join(ground, "a"), os.path.join(ground, "b")
        for folder in (a, b):
            code, made = call("POST", "/v1/files/make", token, {
                "folder": ground, "name": os.path.basename(folder)})
            check("files: new folder", code == 201 and made["path"] == folder,
                  str(made))
        code, _ = call("POST", "/v1/files/make", token,
                       {"folder": ground, "name": "../x"})
        check("files: a name is only a name", code == 400)
        url = "/v1/files/upload?path=%s&name=%s" % (quote(a), quote("Grüße & co.txt"))
        up = [json.loads(request("POST", url, token, b"hallo\r\n")[1])["name"]
              for _ in range(2)]
        check("files: upload never replaces",
              up == ["Grüße & co.txt", "Grüße & co (2).txt"], str(up))
        file = os.path.join(a, up[0])
        get = "/v1/files/content?path=" + quote(file)
        check("files: download", request("GET", get, token)[1] == b"hallo\r\n")
        check("files: not without the token",
              request("GET", get, "wrong")[0] == 401)
        text = call("GET", "/v1/files/text?path=" + quote(file), token)[1]
        check("files: text", text["text"] == "hallo\n" and text["crlf"] is True,
              str(text))
        text["text"] = "neu\n"
        code, _ = call("PUT", "/v1/files/text", token, text)
        with open(file, "rb") as fh:
            check("files: edited, with its line ends",
                  code == 200 and fh.read() == b"neu\r\n")
        code, clash = call("PUT", "/v1/files/text", token,
                           dict(text, modified=text["modified"] - 60))
        check("files: an old version is not written over a newer one",
              code == 409 and clash["error"] == "changed", str(clash))
        with open(os.path.join(a, ".env"), "w") as fh:
            fh.write("x")
        entry = [e for e in call("GET", "/v1/files/list?path=" + quote(a),
                                 token)[1]["entries"] if e["name"] == ".env"][0]
        check("files: what may hold passwords is marked", entry["secret"] is True)
        done = work({"action": "copy", "paths": [a], "to": b})
        check("files: copy", done["state"] == "done" and len(
            names(os.path.join(b, "a"))) == 3, str(done))
        done = work({"action": "zip", "paths": [a], "to": b, "name": "all"})
        check("files: zip", done["state"] == "done" and "all.zip" in names(b),
              str(done))
        done = work({"action": "unzip", "paths": [os.path.join(b, "all.zip")],
                     "to": b})
        check("files: unzip", done["state"] == "done" and "all" in names(b),
              str(done))
        found = work({"action": "search", "paths": [ground], "text": "CO (2)"})
        check("files: search", len(found["results"]) == 3, str(found)[:400])
        sizes = work({"action": "sizes", "paths": [ground]})
        check("files: sizes", sizes["results"][0]["name"] == "b"
              and len(sizes["largest"]) > 3, str(sizes)[:400])
        code, _ = call("POST", "/v1/files/rename", token,
                       {"path": a, "name": "b"})
        check("files: rename onto another one -> 409", code == 409)
        done = work({"action": "delete", "paths": [a]})
        check("files: into the Recycle Bin", done["state"] == "done"
              and not os.path.exists(a), str(done))
        done = work({"action": "delete", "paths": [b], "forever": True})
        check("files: deleted for good", done["state"] == "done"
              and not os.path.exists(b), str(done))
        code, said = call("POST", "/v1/files/work", token,
                          {"action": "delete", "paths": [os.path.expanduser("~")]})
        check("files: the user folder can't be deleted", code == 400, str(said))
    finally:
        shutil.rmtree(ground, ignore_errors=True)


def v52_screen_tests(token: str) -> None:
    code, screen = call("GET", "/v1/screen", token)
    check("screen: state", code == 200 and screen["state"] == "ok"
          and screen["screens"][0]["main"], str(screen))
    code, picture, head = request("GET", "/v1/screen/frame?width=640", token)
    about = json.loads(head.get("X-Frame", "{}"))
    check("screen: a picture", code == 200 and picture[:2] == b"\xff\xd8"
          and about["width"] == 1600, str(about))
    code, picture, head = request(
        "GET", "/v1/screen/frame?width=640&part=0.5,0.5,0.25,0.25&seen="
        + about["n"], token)
    check("screen: a part of it, and only when it is new",
          code == 200 and len(picture) > 500
          and json.loads(head["X-Frame"])["part"] == [0.5, 0.5, 0.25, 0.25])
    code, done = call("POST", "/v1/screen/input", token, {"events": [
        {"do": "move", "x": 0.5, "y": 0.5}, {"do": "down"}, {"do": "up"},
        {"do": "text", "text": "Grüße"},
        {"do": "key", "key": "c", "with": ["ctrl"]}]})
    check("screen: mouse and keys", code == 200 and done["count"] == 5)
    code, _ = call("POST", "/v1/screen/input", token,
                   {"events": [{"do": "key", "key": "nope"}]})
    check("screen: an unknown key -> 409", code == 409)


def v52_project_tests(token: str) -> None:
    ground = os.path.realpath(tempfile.mkdtemp(prefix="nex-git-",
                                               dir=os.path.expanduser("~")))
    try:
        repo = os.path.join(ground, "demo")
        for line in (["init", "-b", "main", repo],
                     ["-C", repo, "config", "user.name", "T"],
                     ["-C", repo, "config", "user.email", "t@example.com"]):
            subprocess.run(["git"] + line, check=True, capture_output=True)
        with open(os.path.join(repo, "x y.txt"), "w") as fh:
            fh.write("one\n")
        code, all_ = call("POST", "/v1/projects/folders", token, {"path": ground})
        mine = [p for p in all_.get("projects", []) if p["name"] == "demo"]
        check("projects: found in a folder", code == 200 and len(mine) == 1
              and mine[0]["changes"] == 1 and all_["git"] is True, str(all_)[:500])
        url = "/v1/projects/" + mine[0]["id"]
        code, diff = call("GET", url + "/diff?file=x%20y.txt", token)
        check("projects: what is new", code == 200 and "+one" in diff["text"])
        code, one = call("POST", url, token,
                         {"action": "commit", "message": "Erstes"})
        check("projects: commit", code == 200 and one["changes"] == 0
              and one["commits"][0]["message"] == "Erstes", str(one)[:400])
        code, said = call("GET", url + "/builds", token)
        check("projects: not on GitHub", code == 400 and "GitHub" in said["message"])
        check("projects: unknown -> 404",
              call("GET", "/v1/projects/nope", token)[0] == 404)
        call("DELETE", "/v1/projects/folders", token, {"path": ground})
    finally:
        def writable(func, path, _):
            os.chmod(path, 0o700)
            func(path)
        shutil.rmtree(ground, onerror=writable)


def v53_inside_tests(token: str) -> None:
    code, found = call("GET", "/v1/logs", token)
    check("logs: all at one glance", code == 200 and found["logs"][0]["id"]
          == "bridge" and found["logs"][0]["size"] is not None
          or code == 200 and len(found["logs"]) >= 1, str(found)[:300])
    code, found = call("GET", "/v1/logs/search?errors=1", token)
    check("logs: only errors", code == 200
          and isinstance(found["results"], list), str(found)[:300])
    code, report = call("GET", "/v1/report", token)
    check("report: complete, and without the token", code == 200
          and "== Checkup ==" in report["text"] and token not in report["text"]
          and "== Services ==" in report["text"], report["text"][:300])
    line = call("GET", "/v1/timeline", token)[1]["events"]
    check("timeline: what was done to files and projects",
          {"files", "project"} <= {e["kind"] for e in line}, str(line)[:300])
    keys = {"battery": "history", "about": "disks", "problems": "problems",
            "programs": "programs", "services": "services",
            "startup": "items", "network": "adapters", "ports": "ports"}
    for what, key in keys.items():
        code, found = call("GET", "/v1/inside/%s?days=7" % what, token, timeout=90)
        check("inside: " + what, code == 200 and isinstance(found.get(key), list),
              str(found)[:300])
    check("inside: NexCore's own port is among them", any(
        p["port"] == PORT for p in found["ports"]), str(found)[:300])
    check("inside: unknown -> 404",
          call("GET", "/v1/inside/nope", token)[0] == 404)
    code, _ = call("POST", "/v1/inside/services", token,
                   {"id": "x*", "action": "stop"})
    check("inside: a pattern is no service", code == 400)
    rule = {"when": "number", "metric": "disk_free", "above": True, "value": 0,
            "minutes": 0, "then": "notify", "message": "There is space"}
    code, made = call("POST", "/v1/automations", token, rule)
    check("automation about a number", code == 201
          and made["automation"]["metric"] == "disk_free", str(made))
    ident = made["automation"]["id"]
    for _ in range(40):
        mine = [a for a in call("GET", "/v1/automations", token)[1]["automations"]
                if a["id"] == ident][0]
        if mine["last_run"]:
            break
        time.sleep(0.25)
    check("automation about a number: it runs by itself", mine["last_run"]
          and mine["last_ok"], str(mine))
    call("DELETE", "/v1/automations/" + ident, token)
    code, _ = call("POST", "/v1/automations", token, dict(rule, metric="x"))
    check("automation about a number: unknown -> 400", code == 400)


def v54_tests(token: str) -> None:
    # --- days ---
    code, found = call("GET", "/v1/usage?days=30", token)
    check("days: as many as asked, with all numbers", code == 200
          and len(found["days"]) == 30
          and {"on_s", "battery_s", "max_temp_c", "down_bytes",
               "up_bytes"} <= set(found["days"][-1]), str(found)[:300])
    # --- apps, windows, display ---
    _, apps = call("GET", "/v1/inside/apps", token)
    _, shown = call("GET", "/v1/inside/windows", token)
    _, display = call("GET", "/v1/inside/display", token)
    check("apps, windows and display answer", apps["apps"]
          and shown["windows"] and display["modes"], str(shown)[:300])
    good = [call("POST", "/v1/inside/" + where, token, body)[0]
            for where, body in (
                ("apps", {"id": apps["apps"][0]["id"]}),
                ("windows", {"id": shown["windows"][0]["id"],
                             "action": "front"}),
                ("display", {"brightness": 40, "mode": "saver"}))]
    check("apps, windows and display can be used", good == [200] * 3, str(good))
    wrong = [call("POST", "/v1/inside/" + where, token, body)[0]
             for where, body in (("apps", {"id": "calc.exe & del"}),
                                 ("apps", {}),
                                 ("windows", {"id": "5", "action": "close"}))]
    check("apps and windows: only what is in the lists", wrong == [400] * 3,
          str(wrong))
    # --- files: undo, versions, backups ---
    base = tempfile.mkdtemp(prefix="nex-v54-")
    for name in ("src", "to"):
        os.mkdir(os.path.join(base, name))
    note = os.path.join(base, "src", "note.txt")
    Path(note).write_text("first", encoding="utf-8")
    q = "?path=" + urllib.parse.quote(note)
    _, text = call("GET", "/v1/files/text" + q, token)
    call("PUT", "/v1/files/text", token, dict(text, text="second"))
    _, found = call("GET", "/v1/files/versions" + q, token)
    code, old = call("GET", "/v1/files/versions/%s%s" % (
        (found.get("versions") or [{}])[0].get("id"), q), token)
    check("files: what was in a text before", code == 200
          and old["text"] == "first"
          and Path(note).read_text(encoding="utf-8") == "second", str(found))
    call("POST", "/v1/files/rename", token, {"path": note, "name": "b.txt"})
    step = call("GET", "/v1/files/steps", token)[1]["steps"][0]
    code, work = call("POST", "/v1/files/work", token,
                      {"action": "undo", "step": step["id"]})
    for _ in range(40):
        if os.path.exists(note):
            break
        time.sleep(0.1)
    check("files: a new name can be taken back", os.path.exists(note),
          str((step, code, work)))
    plan = {"paths": [os.path.join(base, "src")], "mode": "daily",
            "at": "03:00", "copies": 1, "name": "T"}
    check("backup: not into itself", call("POST", "/v1/files/keeps", token, dict(
        plan, to=os.path.join(base, "src")))[0] == 400)
    code, made = call("POST", "/v1/files/keeps", token, dict(
        plan, to=os.path.join(base, "to")))
    where = "/v1/files/keeps/" + made["id"]
    for _ in range(2):
        call("POST", where + "/run", token, {})
        for _ in range(80):
            mine = [k for k in call("GET", "/v1/files/keeps", token)[1]["keeps"]
                    if k["id"] == made["id"]][0]
            if not mine["running"]:
                break
            time.sleep(0.1)
    zips = os.listdir(os.path.join(base, "to"))
    check("backup: runs, and keeps as many as wanted", code == 201
          and mine["last_ok"] and len(zips) == 1 and len(mine["made"]) == 1,
          str((mine, zips)))
    code, found = call("POST", where + "/enable", token, {"enabled": False})
    check("backup: can be paused", code == 200
          and found["keeps"][-1]["enabled"] is False, str(found)[:300])
    call("DELETE", where, token)
    check("backup: the plan goes, the backups stay",
          call("GET", "/v1/files/keeps", token)[1]["keeps"] == []
          and os.listdir(os.path.join(base, "to")) == zips)
    shutil.rmtree(base, ignore_errors=True)
    # --- who did what ---
    lines = call("GET", "/v1/security/log", token)[1]["deeds"]
    check("log of the devices: names what was done", any(
        e["device"] == "tester" and e["text"] == "Started a program" and e["ok"]
        for e in lines) and any(
        e["text"] == "Started a program" and not e["ok"] for e in lines),
          str(lines)[:400])
    # --- rights ---
    _, pair = call("POST", "/v1/security/invite", token, {"name": "guest"})
    guest = pair["token"]
    _, all_of_them = call("GET", "/v1/security/devices", token)
    ids = {d["name"]: d["id"] for d in all_of_them["devices"]}
    check("rights: full at first",
          call("GET", "/v1/status", guest)[1]["rights"] == "all")
    code, found = call("POST", "/v1/security/devices/" + ids["guest"], token,
                       {"rights": "look"})
    check("rights: another device can be limited", code == 200 and [
        d["rights"] for d in found["devices"] if d["name"] == "guest"]
        == ["look"], str(found))
    seen = {p: call("GET", "/v1/" + p, guest)[0] for p in (
        "status", "system", "services", "usage", "inside/battery")}
    check("rights: it sees how the laptop is",
          set(seen.values()) == {200}, str(seen))
    shut = {p: call("GET", "/v1/" + p, guest)[0] for p in (
        "files/places", "screen", "terminals", "chats", "chat/jobs",
        "clipboard", "backup/export", "projects", "security/devices", "pin",
        "report", "logs", "logs/search?q=a", "timeline", "commands/history",
        "services/llm/log", "inside/windows", "laptop-files?path=x", "nope")}
    check("rights: not what is on it", set(shut.values()) == {403}, str(shut))
    acts = {p: call("POST", "/v1/" + p, guest, {})[0] for p in (
        "chat", "terminals", "stack/stop", "power/sleep", "clipboard",
        "security/devices/" + ids["guest"], "inside/display")}
    check("rights: and it changes nothing", set(acts.values()) == {403},
          str(acts))
    check("rights: nobody changes his own", call(
        "POST", "/v1/security/devices/" + ids["tester"], token,
        {"rights": "look"})[0] == 400)
    check("rights: unknown device -> 404", call(
        "POST", "/v1/security/devices/0123456789ab", token,
        {"rights": "look"})[0] == 404)
    call("POST", "/v1/security/devices/" + ids["guest"], token,
         {"rights": "all"})
    check("rights: and back",
          call("GET", "/v1/files/places", guest)[0] == 200)
    call("DELETE", "/v1/security/devices/" + ids["guest"], token)
    _, pair = call("POST", "/v1/security/invite", token,
                   {"name": "screen", "rights": "look"})
    check("rights: limited from the first moment",
          call("GET", "/v1/status", pair["token"])[1]["rights"] == "look"
          and call("GET", "/v1/files/places", pair["token"])[0] == 403)
    call("DELETE", "/v1/security/devices/" + next(
        d["id"] for d in call("GET", "/v1/security/devices", token)[1][
            "devices"] if d["name"] == "screen"), token)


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
    v52_files_tests(token)
    v52_screen_tests(token)
    v52_project_tests(token)
    v53_inside_tests(token)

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
    script = os.path.join(ROOT, "nexcore", "tests", "fake_service.py")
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
        for path in ("/v1/models", "/v1/git/status", "/v1/conversations?since=0",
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
        check("power: nothing is planned", "pending" in pwr and pwr["pending"] is None and pwr["longest_delay_s"] == 86400, str(pwr)[:200])
        check("power: a delay of hours", os.name != "nt" or call("POST", "/v1/power", token, {"action": "shutdown", "delay_s": 7200, "dry_run": True})[1].get("command") == "shutdown /s /t 7200")
        check("open: only web pages", [call("POST", "/v1/open", token, {"url": u})[0] for u in ("file:///C:/x.exe", "calc.exe", "https://a b", "")] == [400] * 4)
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
        v54_tests(token)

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
        if RUST:    # after its restart it has a guard
            subprocess.run([PROGRAM, "stop", "--port", str(PORT),
                            "--data-dir", data_dir], timeout=60)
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

        raise SystemExit(1)