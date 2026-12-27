"""Nex Guard: starts the bridge and keeps it running (4.8).

    python nex_guard.py [the same options as nex_bridge.py]

The watchdog lives inside the bridge, so it can't help when the bridge itself
dies. This small program stays outside. It

- starts nex_bridge.py and starts it again after a crash
- ends a bridge that runs but has stopped answering, and starts it again
- after an update watches the new version; when that does not run or does not
  answer, it goes back to the version before and starts that
- adds to the logs instead of overwriting them, so a crash can be read later

It uses nothing from the nexbridge package on purpose: an update that breaks
the package must not break the way back.

Between the two (keep it compatible: after an update the old guard goes on
running with the new bridge until the next full start):
- exit code 0: the owner stopped the bridge, the guard ends too
- exit code 75: start me again
- anything else is a crash
- <data>/guard.lock is locked while a guard runs
- <data>/update-pending.json {"before", "after"}: an update to try out; the
  guard deletes it when the new version is fine, or after going back
- NEX_GUARD=1 and NEX_GUARD_NOTE (JSON: kind, text, detail, commit) in the
  environment of the bridge
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import urllib.request

RESTART = 75
NO_ANSWER = "it did not answer"
ALREADY = 3     # this guard is not needed, another one is there

HERE = os.path.dirname(os.path.abspath(__file__))
_NO_WINDOW = 0x08000000
_LOG_LIMIT = 2 * 1024 * 1024


def lock(path: str):
    """The open, locked file, or None when somebody else has it. The system
    lets go of it when the process ends, however it ends."""
    handle = open(path, "a+b")
    try:
        if os.name == "nt":
            import msvcrt
            handle.seek(0)
            msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


def option(args: list, name: str) -> str | None:
    for index, arg in enumerate(args):
        if arg == name and index + 1 < len(args):
            return args[index + 1]
        if arg.startswith(name + "="):
            return arg[len(name) + 1:]
    return None


class Guard:
    waits = (2, 5, 15, 30, 60)      # before the next start after a crash
    calm_s = 600.0                  # ran this long: count crashes from zero
    ping_every_s = 30.0
    ping_timeout_s = 10.0
    silent_pings = 6                # that many in a row = it hangs
    trial_s = 150.0                 # a new version has to answer by then
    trial_settle_s = 15.0           # ... and still answer this much later
    poll_s = 0.5

    def __init__(self, args: list, script: str | None = None,
                 root: str | None = None) -> None:
        self.args = args
        self.script = script or os.path.join(HERE, "nex_bridge.py")
        self.root = root or os.path.dirname(HERE)
        given = option(args, "--data-dir")
        self.data = os.path.abspath(given) if given \
            else os.path.join(HERE, "data")
        self.config = os.path.join(self.data if given else HERE,
                                   "config.json")
        self.pending = os.path.join(self.data, "update-pending.json")
        self.wake = os.path.join(self.data, "guard.wake")
        self.note: dict | None = None
        self._err_from = 0
        os.makedirs(self.data, exist_ok=True)

    # ---------------------------------------------------------------- files

    def log(self, text: str) -> None:
        line = "%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), text)
        try:
            with self.open_log("guard.log") as handle:
                handle.write(line.encode("utf-8", "replace"))
        except OSError:
            pass

    def open_log(self, name: str):
        path = os.path.join(self.data, name)
        try:
            if os.path.getsize(path) > _LOG_LIMIT:
                os.replace(path, path + ".1")
        except OSError:
            pass
        return open(path, "ab")

    def read_json(self, path: str) -> dict:
        try:
            with open(path, "r", encoding="utf-8-sig") as handle:
                value = json.load(handle)
            return value if isinstance(value, dict) else {}
        except (OSError, ValueError):
            return {}

    @staticmethod
    def remove(path: str) -> bool:
        try:
            os.remove(path)
            return True
        except OSError:
            return False

    def last_error(self) -> str:
        """The last line Python wrote before this bridge died."""
        try:
            with open(os.path.join(self.data, "bridge.err.log"),
                      "rb") as handle:
                handle.seek(0, os.SEEK_END)
                size = handle.tell()
                handle.seek(max(min(self._err_from, size), size - 8192))
                lines = handle.read().decode("utf-8", "replace").split("\n")
        except OSError:
            return ""
        lines = [line.strip() for line in lines if line.strip()]
        return lines[-1][:200] if lines else ""

    # --------------------------------------------------------------- bridge

    def spawn(self) -> subprocess.Popen:
        env = dict(os.environ, NEX_GUARD="1")
        env.pop("NEX_GUARD_NOTE", None)
        if self.note:
            env["NEX_GUARD_NOTE"] = json.dumps(self.note)
        start = "\n--- started %s ---\n" % time.strftime("%Y-%m-%d %H:%M:%S")
        with self.open_log("bridge.log") as out, \
                self.open_log("bridge.err.log") as err:
            out.write(start.encode())
            out.flush()
            err.seek(0, os.SEEK_END)
            self._err_from = err.tell()
            return subprocess.Popen(
                [sys.executable, "-X", "faulthandler", self.script]
                + self.args, cwd=os.path.dirname(self.script), env=env,
                stdin=subprocess.DEVNULL, stdout=out, stderr=err)

    def get(self, path: str, timeout: float) -> bool:
        config = self.read_json(self.config)
        host = str(config.get("bind_host") or "")
        if host in ("", "0.0.0.0", "localhost"):
            host = "127.0.0.1"
        port = option(self.args, "--port") or config.get("port") or 8765
        request = urllib.request.Request(
            "http://%s:%s%s" % (host, port, path),
            headers={"Authorization": "Bearer %s" % config.get("token", "")})
        # Never through a proxy: this is the laptop talking to itself.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=timeout) as response:
                response.read()
                return response.status == 200
        except Exception:  # noqa: BLE001 - any trouble means "no answer"
            return False

    def works(self) -> bool:
        """What the app needs first: signing in, status, services."""
        return (self.get("/ping", self.ping_timeout_s)
                and self.get("/v1/status", 30)
                and self.get("/v1/services", 30))

    def end(self, proc) -> None:
        """Only this one process: Basalt and Hermes are its children and
        have to go on running."""
        proc.kill()
        try:
            proc.wait(20)
        except subprocess.TimeoutExpired:
            pass

    def watch(self, proc) -> int | None:
        """Until the bridge ends: its exit code. None = it hung."""
        silent = 0
        answered = False        # never heard of it: rather don't touch it
        next_ping = time.monotonic() + self.ping_every_s
        while True:
            code = proc.poll()
            if code is not None:
                return code
            if time.monotonic() >= next_ping:
                if self.get("/ping", self.ping_timeout_s):
                    silent = 0
                    answered = True
                elif answered:
                    silent += 1
                    if silent >= self.silent_pings and proc.poll() is None:
                        self.end(proc)
                        return None
                next_ping = time.monotonic() + self.ping_every_s
            time.sleep(self.poll_s)

    # --------------------------------------------------------------- update

    def git(self, *args) -> tuple[int, str]:
        kwargs: dict = {}
        if os.name == "nt":
            kwargs["creationflags"] = _NO_WINDOW
        try:
            done = subprocess.run(
                ["git", *args], cwd=self.root, capture_output=True, text=True,
                encoding="utf-8", errors="replace", timeout=60,
                stdin=subprocess.DEVNULL, **kwargs)
        except (OSError, subprocess.SubprocessError) as exc:
            return 1, str(exc)
        return done.returncode, (done.stdout or done.stderr or "").strip()

    def trial(self, proc) -> str | None:
        """Watch a new version. None = it is fine, else what is wrong."""
        deadline = time.monotonic() + self.trial_s
        good_since = None
        while True:
            code = proc.poll()
            if code == RESTART or code == 0:
                return None         # the owner did that, so it answered
            if code is not None:
                return self.last_error() or "it stopped with code %s" % code
            if self.works():
                now = time.monotonic()
                good_since = good_since or now
                if now - good_since >= self.trial_settle_s:
                    return None
            else:
                good_since = None
                if time.monotonic() >= deadline:
                    self.end(proc)
                    return NO_ANSWER
            time.sleep(self.poll_s)

    def go_back(self, pending: dict, why: str) -> None:
        before = str(pending.get("before") or "")
        after = str(pending.get("after") or "")
        code, head = self.git("rev-parse", "HEAD")
        if code == 0 and head == after and before:
            # --keep refuses to touch files somebody has edited since.
            code, out = self.git("reset", "--keep", before)
        else:
            code, out = 1, "the project folder has changed since"
        self.remove(self.pending)
        if code == 0:
            self.log("went back to %s: %s" % (before[:7], why))
            self.note = {"kind": "rollback", "commit": after, "detail": why,
                         "text": "The new bridge version did not run "
                                 "properly, so the old one is back."}
        else:
            self.log("could not go back: %s" % out)
            self.note = {"kind": "crash",
                         "text": "The new bridge version does not run "
                                 "properly, and going back failed.",
                         "detail": "%s; %s" % (why, out[-200:])}

    # ----------------------------------------------------------------- loop

    def pause(self, seconds: float) -> None:
        """Wait, unless somebody asks for the bridge right now."""
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            if self.remove(self.wake):
                return
            time.sleep(min(self.poll_s, seconds))

    def run(self) -> int:
        held = lock(os.path.join(self.data, "guard.lock"))
        if held is None:
            with open(self.wake, "w"):
                pass
            return ALREADY
        self.remove(self.wake)
        self.log("guard started (pid %d)" % os.getpid())
        crashes = 0
        trial_failed = 0
        while True:
            pending = self.read_json(self.pending)
            proc = self.spawn()
            began = time.monotonic()
            self.log("bridge started (pid %d)" % proc.pid)
            self.note = None
            if pending:
                why = self.trial(proc)
                if why is None:
                    self.remove(self.pending)
                    self.log("the new version is fine")
                else:
                    trial_failed += 1
                    self.log("the new version failed: %s" % why)
                    # One crash can be bad luck, such as a port still in use.
                    if trial_failed >= 2 or why == NO_ANSWER:
                        self.go_back(pending, why)
                        trial_failed = 0
                    else:
                        self.pause(self.waits[0])
                    continue
            trial_failed = 0
            code = self.watch(proc)
            if code == 0:
                self.log("the bridge was stopped, guard ends")
                return 0
            if code == RESTART:
                self.log("restart asked for")
                crashes = 0
                continue
            if time.monotonic() - began >= self.calm_s:
                crashes = 0
            if code is None:
                text = "The bridge had stopped answering and was restarted."
                why = ""
            else:
                text = "The bridge crashed and was restarted."
                why = self.last_error() or "code %s" % code
            wait = self.waits[min(crashes, len(self.waits) - 1)]
            crashes += 1
            self.log("%s %s Next start in %s s." % (text, why, wait))
            self.note = {"kind": "crash", "text": text, "detail": why}
            self.pause(wait)


if __name__ == "__main__":
    raise SystemExit(Guard(sys.argv[1:]).run())
