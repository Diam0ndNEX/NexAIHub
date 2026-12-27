"""One place to see and install updates: bridge, Basalt, Hermes (4.0).

Basalt has no updater of its own, so this one is careful:

1. download the release zip and compare its SHA-256 with the one GitHub
   publishes for the file
2. unpack it NEXT TO the old version, carry over the cuBLAS files the owner
   put beside basalt.exe, and build its Python environment (uv sync)
3. only then stop the old one, point services.json at the new folder, start,
   wait until the model is loaded and ask it one real question
4. if anything in step 3 fails: put services.json back and start the old
   version again. (0.10.0 for Windows shipped unable to serve any model, so
   this is not theory.)

Hermes brings its own updater (``hermes update``). Its services are stopped
first because Windows can't replace files in use, and started again whatever
the result. There is no automatic way back: Hermes says old code can't run on
data a newer version has written, and makes its own backup before updating.

The bridge goes last because it restarts itself. The state is kept on disk,
so the app sees the result after the restart.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import zipfile

_CREATE_NO_WINDOW = 0x08000000
_API = "https://api.github.com"
_CHECK_EVERY_S = 24 * 3600.0
_ORDER = ("hermes", "basalt", "bridge")
_NAMES = {"basalt": "Basalt", "hermes": "Hermes", "bridge": "Nex Bridge"}
_VERSION_RE = re.compile(r"(\d+\.\d+(?:\.\d+)?)")

# A version folder as the download names it, or one set aside by _unpack.
_DOWNLOAD_RE = re.compile(r"^basalt-v\d+(\.\d+)+-windows-x64(\.old-\d+)?$",
                          re.IGNORECASE)


class UpdateFailed(Exception):
    """Shown to the owner as is."""


class Cancelled(Exception):
    pass


class UpdatesBusy(Exception):
    pass


def version_tuple(text) -> tuple:
    match = _VERSION_RE.search(str(text or ""))
    if not match:
        return ()
    parts = [int(p) for p in match.group(1).split(".")]
    return tuple(parts + [0] * (3 - len(parts)))


def read_hermes_check(output: str) -> str:
    """"current", "available" or "unknown" from ``hermes update --check``.
    Its wording is not documented, so anything unclear stays unknown and the
    app shows the text itself."""
    text = output.lower()
    if re.search(r"up[ -]to[ -]date|already (on|at)|no updates?\b|"
                 r"checkout is newer|newer than", text):
        return "current"
    if re.search(r"update available|updates? (is|are) available|behind|"
                 r"new(er)? (version|release)|can be updated", text):
        return "available"
    return "unknown"


def http_get(url: str, timeout: float = 20.0):
    request = urllib.request.Request(url, headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "nex-bridge"})
    return urllib.request.urlopen(request, timeout=timeout)


class Updates:
    def __init__(self, cfg: dict, cfg_dir: str, state_path: str, services,
                 act, updater, bridge_version: str, restart_bridge=None,
                 note=None, printer=None, opener=None, run=None,
                 ready_wait_s: float = 300.0, asset_tag: str = "windows-x64",
                 poll_s: float = 1.0, trial_path: str | None = None,
                 guarded: bool = False, trial_wait_s: float = 420.0) -> None:
        self.cfg = cfg
        self.cfg_dir = cfg_dir
        self.state_path = state_path
        self.services = services
        self._act = act                      # act(service_id, action)
        self.updater = updater
        self.bridge_version = bridge_version
        self._restart_bridge = restart_bridge or (lambda: None)
        self._note = note or (lambda kind, text, level="info": None)
        self._print = printer or (lambda line: None)
        self._open = opener or http_get
        self._run = run or self._exec
        self._ready_wait_s = ready_wait_s
        self._asset_tag = asset_tag
        self._poll_s = poll_s
        # 4.8: the note that asks nex_guard.py to try a new bridge version
        # out, and to go back when it does not work.
        self._trial_path = trial_path
        self._guarded = guarded
        self._trial_wait_s = trial_wait_s
        self._bad_commit: str | None = None
        self._lock = threading.RLock()
        self._checking = False
        self._cancel = threading.Event()
        self._releases: dict = {}            # raw Basalt release, for install
        self._components: list[dict] = []
        self._checked_at: float | None = None
        self._job: dict | None = None
        self._load()

    # ------------------------------------------------------------- helpers

    def _exec(self, argv, timeout: float = 60.0, cwd: str | None = None,
              on_line=None) -> tuple[int, str]:
        """Run a program, optionally handing out each line as it comes."""
        kwargs: dict = {"stdout": subprocess.PIPE,
                        "stderr": subprocess.STDOUT,
                        "stdin": subprocess.DEVNULL, "text": True,
                        "encoding": "utf-8", "errors": "replace", "cwd": cwd,
                        "shell": isinstance(argv, str),
                        "env": dict(os.environ, PYTHONUTF8="1",
                                    PYTHONUNBUFFERED="1", NO_COLOR="1")}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        try:
            proc = subprocess.Popen(argv, **kwargs)
        except OSError as exc:
            return 127, str(exc)
        timed_out = threading.Event()

        def kill() -> None:
            timed_out.set()
            if os.name == "nt":
                subprocess.run(["taskkill", "/F", "/T", "/PID",
                                str(proc.pid)], capture_output=True,
                               creationflags=_CREATE_NO_WINDOW)
            else:
                proc.kill()
        timer = threading.Timer(timeout, kill)
        timer.daemon = True
        timer.start()
        lines: list[str] = []
        try:
            for line in proc.stdout:
                line = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "",
                              line).strip()
                if line:
                    lines.append(line)
                    if on_line is not None:
                        on_line(line)
            code = proc.wait()
        finally:
            timer.cancel()
        if timed_out.is_set():
            return 124, "\n".join(lines + ["it took too long"])
        return code, "\n".join(lines)

    def _json(self, url: str):
        with self._open(url) as response:
            return json.loads(response.read().decode("utf-8"))

    def _card(self, service_id: str) -> dict:
        for card in self.services.list_public().get("services", []):
            if card.get("id") == service_id:
                return card
        return {}

    # --------------------------------------------------------------- state

    def _load(self) -> None:
        try:
            with open(self.state_path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            return
        if not isinstance(data, dict):
            return
        self._components = [c for c in data.get("components") or []
                            if isinstance(c, dict) and c.get("id")]
        self._checked_at = data.get("checked_at")
        self._bad_commit = data.get("bad_commit")
        trying = bool(self._trial_path) and os.path.exists(self._trial_path)
        if trying and not self._guarded:
            # Nobody will look at it, and an old note must not make a later
            # guard go back by mistake.
            try:
                os.remove(self._trial_path)
            except OSError:
                pass
            trying = False
        job = data.get("job")
        if isinstance(job, dict) and job.get("running"):
            # This process is the restarted bridge, or the old one died.
            wanted = job.get("restarting")
            if wanted and trying:
                self._job = job
                self._step("bridge-start", "working",
                           "checking that the new version works")
                threading.Thread(target=self._await_trial, daemon=True,
                                 name="nex-trial").start()
                return
            job["running"] = False
            job["finished"] = time.time()
            if wanted:
                self._bridge_done(job)
            else:
                job["ok"] = False
                job["message"] = "The bridge was stopped in the middle of it."
        self._job = job if isinstance(job, dict) else None

    def _bridge_done(self, job: dict) -> None:
        for step in job.get("steps") or []:
            if step.get("state") in ("working", "pending"):
                step.update(state="done", progress=None, message="")
        job.update(running=False, restarting=False, finished=time.time())
        job["ok"] = not any(s.get("state") == "failed"
                            for s in job.get("steps") or [])
        job["message"] = (job.get("message")
                          or "Bridge %s is running" % self.bridge_version)
        for component in self._components:
            if component["id"] == "bridge":
                component.update(state="current", current=self.bridge_version,
                                 detail="", latest=None)

    def _await_trial(self) -> None:
        """The guard deletes its note when the new version is fine. When it
        is not, this process is gone before that."""
        deadline = time.time() + self._trial_wait_s
        while os.path.exists(self._trial_path) and time.time() < deadline:
            time.sleep(self._poll_s)
        with self._lock:
            if self._job is not None and self._job.get("running"):
                self._bridge_done(self._job)
                self._save()

    def went_back(self, text: str, commit: str | None) -> None:
        """The guard took the last update back: say so where it was asked
        for."""
        with self._lock:
            self._bad_commit = commit
            job = self._job
            if job is not None and "bridge" in (job.get("ids") or []):
                for step in job.get("steps") or []:
                    if step.get("id") == "bridge-start":
                        step.update(state="failed", progress=None, message="")
                job.update(running=False, restarting=False, ok=False,
                           finished=job.get("finished") or time.time(),
                           message=text)
            for component in self._components:
                if component["id"] == "bridge":
                    component.update(state="available", detail=text,
                                     current=self.bridge_version)
            self._save()

    def _save(self) -> None:
        tmp = self.state_path + ".tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as handle:
                json.dump({"components": self._components,
                           "checked_at": self._checked_at,
                           "bad_commit": self._bad_commit,
                           "job": self._job}, handle, ensure_ascii=False)
            os.replace(tmp, self.state_path)
        except OSError:
            pass

    def state(self) -> dict:
        with self._lock:
            return json.loads(json.dumps({
                "checking": self._checking, "checked_at": self._checked_at,
                "components": self._components, "job": self._job}))

    # --------------------------------------------------------------- check

    def check(self, wait: bool = False) -> dict:
        with self._lock:
            busy = self._checking or (self._job or {}).get("running")
            if not busy:
                self._checking = True
        if not busy:
            thread = threading.Thread(target=self._check, daemon=True,
                                      name="nex-update-check")
            thread.start()
            if wait:
                thread.join()
        return self.state()

    def _check(self) -> None:
        found = []
        before = {c["id"]: c.get("latest") for c in self._components}
        for component_id in ("basalt", "hermes", "bridge"):
            try:
                found.append(getattr(self, "_check_" + component_id)())
            except Exception as exc:  # noqa: BLE001 - shown on its row
                old = next((c for c in self._components
                            if c["id"] == component_id), {})
                found.append(dict(self._component(
                    component_id, old.get("current"), None, "unknown"),
                    detail="Could not check: %s" % str(exc)[:200]))
        with self._lock:
            self._components = found
            self._checked_at = time.time()
            self._checking = False
            self._save()
        for component in found:
            latest = component.get("latest")
            if component["state"] == "available" and latest \
                    and before.get(component["id"]) != latest:
                self._note("update", "%s %s is available" % (
                    component["name"], latest), "info")

    @staticmethod
    def _component(component_id, current, latest, state, **more) -> dict:
        return dict({"id": component_id, "name": _NAMES[component_id],
                     "current": current, "latest": latest, "state": state,
                     "detail": "", "notes": "", "url": None, "size": None,
                     "reports": []}, **more)

    def _check_bridge(self) -> dict:
        info = self.updater.check()
        if not info.get("supported"):
            return self._component("bridge", self.bridge_version, None,
                                   "unknown", detail=info.get("message", ""))
        behind = info["behind"]
        notes = "\n".join("- " + c["subject"] for c in info["commits"][:15])
        detail = info.get("message") or ""
        if behind and info.get("local_changes"):
            detail = ("There are uncommitted changes in the project folder. "
                      "Commit them first, or the update will refuse.")
        elif behind and self._bad_commit and str(self._bad_commit).startswith(
                info["commits"][0]["id"]):
            detail = ("This version did not run properly last time, so the "
                      "old one came back. Better wait for the next one.")
        return self._component(
            "bridge", self.bridge_version,
            "%d change%s" % (behind, "" if behind == 1 else "s")
            if behind else None,
            "unknown" if info.get("message")
            else ("available" if behind else "current"),
            detail=detail, notes=notes)

    def _check_hermes(self) -> dict:
        code, out = self._run("hermes --version", timeout=60)
        if code != 0:
            return self._component("hermes", None, None, "missing",
                                   detail="The hermes command was not found.")
        match = _VERSION_RE.search(out)
        current = match.group(1) if match else (out.splitlines() or [""])[0]
        code, out = self._run("hermes update --check", timeout=180)
        state = read_hermes_check(out) if code in (0, 1) else "unknown"
        versions = [v for v in _VERSION_RE.findall(out)
                    if version_tuple(v) > version_tuple(current)]
        return self._component(
            "hermes", current,
            versions[-1] if state == "available" and versions else None,
            state, detail="" if state == "current"
            else "\n".join(out.splitlines()[-3:])[:400],
            url="https://github.com/NousResearch/hermes-agent/releases")

    # ---- Basalt: where it is

    def _basalt_def(self):
        for defn in self.services.definitions()[0]:
            if defn.id == "basalt":
                return defn
        return None

    def basalt_root(self) -> str | None:
        """The folder that holds bin/basalt.exe, from the start command."""
        defn = self._basalt_def()
        if defn is None:
            return None
        text = "%s\n%s" % (defn.start_cwd or "", defn.start_command or "")
        for candidate in re.findall(r'"([^"]+)"|([A-Za-z]:\\\S+|/\S+)', text) \
                + [(defn.start_cwd or "", "")]:
            path = (candidate[0] or candidate[1]).strip()
            for folder in (path, os.path.dirname(path)):
                root = (os.path.dirname(folder.rstrip("\\/"))
                        if os.path.basename(folder.rstrip("\\/")).lower()
                        == "bin" else folder)
                if root and os.path.isfile(
                        os.path.join(root, "bin", "basalt.exe")):
                    return os.path.normpath(root)
        return None

    @staticmethod
    def basalt_version(root: str) -> str | None:
        """From the folder name (basalt-v0.10.0-windows-x64), or when the
        folder was renamed from the newest page of the changelog it ships.
        Its pyproject.toml always says "0"."""
        match = _VERSION_RE.search(os.path.basename(root))
        if match:
            return match.group(1)
        try:
            pages = os.listdir(os.path.join(root, "docs", "changelog"))
        except OSError:
            return None
        versions = [m.group(1) for m in map(_VERSION_RE.search, pages) if m]
        return max(versions, key=version_tuple, default=None)

    def _repo(self) -> str:
        return str(self.cfg.get("basalt_repo") or "jesdga95/basalt")

    def _check_basalt(self) -> dict:
        root = self.basalt_root()
        if root is None:
            return self._component(
                "basalt", None, None, "missing",
                detail="basalt.exe was not found through the start command "
                       "in services.json.")
        current = self.basalt_version(root)
        release = self._json("%s/repos/%s/releases/latest"
                             % (_API, self._repo()))
        latest = str(release.get("tag_name") or "").lstrip("v")
        newer = version_tuple(latest) > version_tuple(current)
        asset = self._asset(release)
        component = self._component(
            "basalt", current, latest if newer else None,
            "available" if newer else "current",
            notes=str(release.get("body") or "")[:4000],
            url=release.get("html_url"),
            size=(asset or {}).get("size"))
        if newer:
            self._releases["basalt"] = release
            component["reports"] = self._reports(latest)
            if asset is None:
                component.update(state="unknown", detail="Version %s has no "
                                 "download for this laptop." % latest)
        return component

    def _asset(self, release: dict) -> dict | None:
        for asset in release.get("assets") or []:
            name = str(asset.get("name") or "").lower()
            if self._asset_tag in name and name.endswith(".zip"):
                return asset
        return None

    def _reports(self, version: str) -> list[dict]:
        """Open bug reports whose title names this version: the quickest
        hint that a release is broken."""
        query = 'repo:%s is:issue is:open in:title "%s"' % (
            self._repo(), version)
        try:
            data = self._json("%s/search/issues?per_page=8&q=%s" % (
                _API, urllib.parse.quote(query)))
        except (OSError, ValueError):
            return []
        return [{"title": str(i.get("title") or "")[:200],
                 "url": i.get("html_url")}
                for i in data.get("items") or [] if isinstance(i, dict)]

    # ----------------------------------------------------------------- run

    def run(self, ids, wait: bool = False) -> dict:
        if not isinstance(ids, list) or not ids \
                or any(i not in _ORDER for i in ids):
            raise ValueError("nothing to update")
        wanted = [i for i in _ORDER if i in ids]
        with self._lock:
            if (self._job or {}).get("running") or self._checking:
                raise UpdatesBusy("already busy with updates")
            self._cancel.clear()
            self._job = {"running": True, "restarting": False,
                         "ids": wanted, "steps": [], "can_cancel": False,
                         "started": time.time(), "finished": None,
                         "ok": None, "message": ""}
            for component_id in wanted:
                self._job["steps"] += [
                    {"id": "%s-%s" % (component_id, step),
                     "component": component_id, "title": title,
                     "state": "pending", "message": "", "progress": None}
                    for step, title in self._plan(component_id)]
            self._save()
        thread = threading.Thread(target=self._work, args=(wanted,),
                                  daemon=True, name="nex-update")
        thread.start()
        if wait:
            thread.join()
        return self.state()

    @staticmethod
    def _plan(component_id: str) -> list[tuple[str, str]]:
        return {
            "basalt": [("download", "Download"), ("unpack", "Unpack"),
                       ("prepare", "Prepare"),
                       ("switch", "Stop the old version"),
                       ("start", "Load the model"),
                       ("test", "Ask a test question")],
            "hermes": [("stop", "Stop the Hermes services"),
                       ("install", "Install"),
                       ("start", "Start them again")],
            "bridge": [("install", "Install"), ("start", "Restart")],
        }[component_id]

    def cancel(self) -> dict:
        self._cancel.set()
        return self.state()

    def _step(self, step_id: str, state: str | None = None,
              message: str | None = None, progress=None) -> None:
        with self._lock:
            for step in (self._job or {}).get("steps") or []:
                if step["id"] == step_id:
                    if state is not None:
                        step["state"] = state
                    if message is not None:
                        step["message"] = message[:300]
                    step["progress"] = progress

    def _work(self, ids: list[str]) -> None:
        results: list[tuple[bool, str]] = []
        for component_id in ids:
            name = _NAMES[component_id]
            try:
                message = getattr(self, "_update_" + component_id)()
                results.append((True, message))
                self._note("update", message, "good")
            except Cancelled:
                results.append((False, "%s: cancelled" % name))
            except Exception as exc:  # noqa: BLE001 - reported to the owner
                results.append((False, "%s: %s" % (name, exc)))
                self._print("[update] %s failed: %s" % (component_id, exc))
                self._note("update", "%s was not updated: %s"
                           % (name, exc), "bad")
            with self._lock:
                failed = not results[-1][0]
                for step in self._job["steps"]:
                    if step["component"] != component_id:
                        continue
                    if step["state"] == "working":
                        step["state"] = "failed" if failed else "done"
                    elif step["state"] == "pending" and failed:
                        step["state"] = "skipped"
                    step["progress"] = None
                self._job["can_cancel"] = False
                if (not failed and component_id != "bridge"):
                    for component in self._components:
                        if component["id"] == component_id:
                            component.update(
                                current=component.get("latest")
                                or component.get("current"),
                                latest=None, state="current", detail="",
                                reports=[])
                self._job["message"] = "\n".join(m for _, m in results if m)
                self._save()
        restart = bool((self._job or {}).get("restarting"))
        with self._lock:
            if restart:
                self._save()
            else:
                self._job.update(running=False, finished=time.time(),
                                 ok=all(ok for ok, _ in results))
                self._save()
        if restart:
            self._restart_bridge()

    # ---- bridge

    def _update_bridge(self) -> str:
        self._step("bridge-install", "working")
        result = self.updater.apply()
        if not result["ok"]:
            raise UpdateFailed(result["message"])
        self._step("bridge-install", "done", result["message"])
        if not result["updated"]:
            self._step("bridge-start", "skipped", "not needed")
            return "Nex Bridge was already up to date"
        self._step("bridge-start", "working")
        if self._trial_path and result.get("before") and result.get("after"):
            tmp = self._trial_path + ".tmp"
            try:
                with open(tmp, "w", encoding="utf-8") as handle:
                    json.dump({"before": result["before"],
                               "after": result["after"]}, handle)
                os.replace(tmp, self._trial_path)
            except OSError as exc:
                self._print("[update] no way back noted: %s" % exc)
        with self._lock:
            self._job["restarting"] = True
        return "Nex Bridge is updated"

    # ---- Hermes

    def _update_hermes(self) -> str:
        self._step("hermes-stop", "working")
        running = [d.id for d in self.services.definitions()[0]
                   if d.id.startswith("hermes") and d.controllable
                   and self._card(d.id).get("running")]
        problem = None
        try:
            for service_id in running:
                if not self._act(service_id, "stop").get("ok"):
                    raise UpdateFailed("%s did not stop" % service_id)
            # Windows can't replace files another Hermes window has open.
            # Older versions don't know this option; they answer otherwise.
            code, out = self._run("hermes update --list-venv-holders",
                                  timeout=60)
            if code == 3:
                raise UpdateFailed(
                    "Hermes is still open on the laptop. Close its windows "
                    "and try again. (%s)"
                    % ", ".join(out.splitlines()[:4])[:200])
            self._step("hermes-stop", "done",
                       "%d stopped" % len(running) if running
                       else "none was running")
            self._step("hermes-install", "working")
            code, out = self._run(
                "hermes update --yes", timeout=1800,
                on_line=lambda line: self._step("hermes-install",
                                                message=line))
            if code != 0:
                raise UpdateFailed("hermes update failed: %s"
                                   % " / ".join(out.splitlines()[-3:])[:300])
            self._step("hermes-install", "done", "")
        except UpdateFailed as exc:
            problem = exc
            with self._lock:
                for step in self._job["steps"]:
                    if step["component"] == "hermes" \
                            and step["state"] == "working":
                        step["state"] = "failed"
        # Whatever happened, what ran before runs again.
        self._step("hermes-start", "working")
        dead = [i for i in running if not self._start(i, "hermes-start")]
        if dead:
            text = "%s did not start again" % ", ".join(dead)
            raise UpdateFailed("%s; %s" % (problem, text) if problem else text)
        self._step("hermes-start", "done",
                   "running again" if running else "nothing to start")
        if problem:
            raise problem
        _, out = self._run("hermes --version", timeout=60)
        match = _VERSION_RE.search(out)
        version = match.group(1) if match else ""
        with self._lock:
            for component in self._components:
                if component["id"] == "hermes" and version:
                    component.update(current=version, latest=None)
        return ("Hermes %s is running" % version).replace("  ", " ")

    def _start(self, service_id: str, step_id: str) -> bool:
        """Start one service and wait until it is really ready."""
        self._act(service_id, "start")
        deadline = time.time() + self._ready_wait_s
        while time.time() < deadline:
            card = self._card(service_id)
            state = card.get("state")
            if state == "ready":
                return True
            if state in ("crashed", "stopped"):
                return False
            elapsed = card.get("state_elapsed_s")
            percent = (card.get("details") or {}).get("percent")
            self._step(step_id,
                       message="%d s" % elapsed if elapsed else "starting",
                       progress=percent / 100.0
                       if isinstance(percent, (int, float)) else None)
            time.sleep(self._poll_s)
        return False

    # ---- Basalt

    def _check_cancel(self) -> None:
        if self._cancel.is_set():
            raise Cancelled()

    def _update_basalt(self) -> str:
        old_root = self.basalt_root()
        if old_root is None:
            raise UpdateFailed("basalt.exe was not found")
        release = self._releases.get("basalt") or self._json(
            "%s/repos/%s/releases/latest" % (_API, self._repo()))
        version = str(release.get("tag_name") or "").lstrip("v")
        old_version = self.basalt_version(old_root) or "the old version"
        if version_tuple(version) <= version_tuple(old_version):
            for step, _ in self._plan("basalt"):
                self._step("basalt-" + step, "skipped", "")
            return "Basalt %s is already the newest" % old_version
        asset = self._asset(release)
        if asset is None:
            raise UpdateFailed("version %s has no download for this laptop"
                               % version)
        home = os.path.dirname(old_root)
        new_root = os.path.join(home, os.path.splitext(
            os.path.basename(str(asset["name"])))[0])
        with self._lock:
            self._job["can_cancel"] = True
        if shutil.disk_usage(home).free < 3 * 1024 ** 3:
            raise UpdateFailed("there are less than 3 GB free on the disk")
        work = os.path.join(home, ".nex-update")
        shutil.rmtree(work, ignore_errors=True)
        os.makedirs(work)
        try:
            archive = os.path.join(work, "basalt.zip")
            self._download(asset, archive)
            self._check_cancel()
            self._unpack(archive, work, new_root, old_root)
            self._check_cancel()
            self._prepare(old_root, new_root)
            self._check_cancel()
        finally:
            shutil.rmtree(work, ignore_errors=True)
        with self._lock:
            self._job["can_cancel"] = False
        message = self._switch_basalt(old_root, new_root, old_version, version)
        # Only now: the new version answers.
        self._repoint_scripts(old_root, new_root)
        removed = self._remove_old_versions(old_root, new_root)
        if removed:
            message += ". Removed %s" % ", ".join(removed)
        return message

    def _repoint_scripts(self, old_root: str, new_root: str) -> None:
        """The owner's own .bat files beside the versions follow along."""
        home = os.path.dirname(old_root)
        pattern = re.compile(re.escape(os.fsencode(old_root)), re.IGNORECASE)
        target = os.fsencode(new_root)
        for name in os.listdir(home):
            if not name.lower().endswith(".bat"):
                continue
            path = os.path.join(home, name)
            try:
                with open(path, "rb") as handle:
                    before = handle.read()
                after = pattern.sub(lambda _: target, before)
                if after != before:
                    with open(path, "wb") as handle:
                        handle.write(after)
            except OSError as exc:
                self._print("[update] %s was not changed: %s" % (name, exc))

    def _remove_old_versions(self, old_root: str, new_root: str) -> list[str]:
        """Keeps the new version and the one before it, removes the rest."""
        home = os.path.dirname(new_root)
        keep = {os.path.normcase(old_root), os.path.normcase(new_root)}
        removed = []
        for name in sorted(os.listdir(home)):
            path = os.path.join(home, name)
            if not _DOWNLOAD_RE.match(name) or os.path.normcase(path) in keep \
                    or os.path.islink(path) or not os.path.isdir(path):
                continue
            try:
                # A model someone put in there is not ours to delete.
                if any(file.lower().endswith(".basalt")
                       for _, _, files in os.walk(path) for file in files):
                    continue
                shutil.rmtree(path)
                removed.append(name)
            except OSError as exc:
                self._print("[update] %s was not removed: %s" % (name, exc))
        return removed

    def _download(self, asset: dict, target: str) -> None:
        self._step("basalt-download", "working", "", 0.0)
        digest = str(asset.get("digest") or "")
        if not digest.startswith("sha256:"):
            raise UpdateFailed("GitHub lists no checksum for this file, so it "
                               "can't be verified")
        url = str(asset["browser_download_url"])
        if not url.startswith("https://github.com/%s/" % self._repo()):
            raise UpdateFailed("unexpected download address")
        size = int(asset.get("size") or 0)
        done = 0
        sha = hashlib.sha256()
        try:
            with self._open(url, 60.0) as response, \
                    open(target, "wb") as handle:
                while True:
                    self._check_cancel()
                    block = response.read(256 * 1024)
                    if not block:
                        break
                    handle.write(block)
                    sha.update(block)
                    done += len(block)
                    self._step("basalt-download", message="%.0f of %.0f MB"
                               % (done / 1e6, size / 1e6),
                               progress=done / size if size else None)
        except OSError as exc:
            raise UpdateFailed("the download stopped: %s" % exc)
        if sha.hexdigest() != digest[7:].lower():
            raise UpdateFailed("the downloaded file is damaged (its checksum "
                               "does not match)")
        self._step("basalt-download", "done", "%.0f MB, verified"
                   % (done / 1e6))

    def _unpack(self, archive: str, work: str, new_root: str,
                old_root: str) -> None:
        self._step("basalt-unpack", "working")
        fresh = os.path.join(work, "files")
        try:
            with zipfile.ZipFile(archive) as bundle:
                bundle.extractall(fresh)     # drops ".." and absolute paths
        except (OSError, zipfile.BadZipFile) as exc:
            raise UpdateFailed("could not unpack it: %s" % exc)
        inside = os.listdir(fresh)
        if len(inside) == 1 and not os.path.isfile(
                os.path.join(fresh, "bin", "basalt.exe")):
            fresh = os.path.join(fresh, inside[0])
        if not os.path.isfile(os.path.join(fresh, "bin", "basalt.exe")):
            raise UpdateFailed("basalt.exe is missing in the download")
        if os.path.normcase(new_root) == os.path.normcase(old_root):
            raise UpdateFailed("the new version would replace the one in use")
        # Left over from an earlier attempt that did not work out.
        if os.path.isdir(new_root):
            os.rename(new_root, "%s.old-%d" % (new_root, time.time()))
        for attempt in range(10):
            try:
                os.rename(fresh, new_root)
                break
            except PermissionError:
                # A virus scanner still has the new files open.
                if attempt == 9:
                    raise
                time.sleep(1)
        self._step("basalt-unpack", "done", os.path.basename(new_root))

    def _prepare(self, old_root: str, new_root: str) -> None:
        self._step("basalt-prepare", "working", "copying cuBLAS")
        old_bin = os.path.join(old_root, "bin")
        new_bin = os.path.join(new_root, "bin")
        for name in os.listdir(old_bin):
            target = os.path.join(new_bin, name)
            if name.lower().startswith("cublas") \
                    and name.lower().endswith(".dll") \
                    and not os.path.exists(target):
                shutil.copy2(os.path.join(old_bin, name), target)
        if os.path.isfile(os.path.join(new_root, "uv.lock")):
            self._step("basalt-prepare", message="Python packages")
            code, out = 127, ""
            for argv in (["uv", "sync"], [sys.executable, "-m", "uv",
                                          "sync"]):
                code, out = self._run(
                    argv, timeout=1200, cwd=new_root,
                    on_line=lambda line: self._step("basalt-prepare",
                                                    message=line))
                if code == 0:
                    break
            if code != 0:
                raise UpdateFailed("uv sync failed: %s" % " / ".join(
                    out.splitlines()[-2:])[:300])
        self._step("basalt-prepare", "done", "")

    def _services_file(self) -> str:
        return os.path.join(self.cfg_dir, "services.json")

    def _point_to(self, old_root: str, new_root: str) -> bytes | None:
        """Swap the folder in Basalt's entry. Returns the old file."""
        path = self._services_file()
        previous = None
        source = path
        if os.path.isfile(path):
            with open(path, "rb") as handle:
                previous = handle.read()
        else:
            source = os.path.join(self.cfg_dir, "services.example.json")
        with open(source, "r", encoding="utf-8") as handle:
            data = json.load(handle)
        pattern = re.compile(re.escape(old_root), re.IGNORECASE)

        def swap(value):
            if isinstance(value, str):
                return pattern.sub(lambda _: new_root, value)
            if isinstance(value, dict):
                return {k: swap(v) for k, v in value.items()}
            if isinstance(value, list):
                return [swap(v) for v in value]
            return value
        data["services"] = [swap(s) if isinstance(s, dict)
                            and s.get("id") == "basalt" else s
                            for s in data["services"]]
        self._write_services(json.dumps(data, indent=2, ensure_ascii=False)
                             .encode("utf-8"))
        return previous

    def _write_services(self, content: bytes | None) -> None:
        path = self._services_file()
        if content is None:
            if os.path.isfile(path):
                os.remove(path)
            return
        with open(path + ".tmp", "wb") as handle:
            handle.write(content)
        os.replace(path + ".tmp", path)

    def _switch_basalt(self, old_root: str, new_root: str, old_version: str,
                       version: str) -> str:
        self._step("basalt-switch", "working")
        if self._card("basalt").get("running") \
                and not self._act("basalt", "stop").get("ok"):
            raise UpdateFailed("the running version did not stop, nothing "
                               "was changed")
        previous = self._point_to(old_root, new_root)
        self._step("basalt-switch", "done", "")
        reason = None
        try:
            self._step("basalt-start", "working")
            if not self._start("basalt", "basalt-start"):
                tail = [line for line in self._card("basalt").get("log_tail")
                        or [] if line.strip()]
                reason = "it did not load the model%s" % (
                    ": " + " / ".join(tail[-2:])[:220] if tail else "")
            else:
                self._step("basalt-start", "done", "")
                self._step("basalt-test", "working")
                reason = self._ask()
        except Exception as exc:  # noqa: BLE001 - must reach the way back
            reason = str(exc)
        if reason is None:
            self._step("basalt-test", "done", "it answers")
            return "Basalt %s is running" % version
        with self._lock:
            for step in self._job["steps"]:
                if step["component"] == "basalt" \
                        and step["state"] == "working":
                    step["state"] = "failed"
            self._job["steps"].append(
                {"id": "basalt-back", "component": "basalt",
                 "title": "Go back to %s" % old_version, "state": "working",
                 "message": "", "progress": None})
        self._act("basalt", "stop")
        self._write_services(previous)
        back = self._start("basalt", "basalt-back")
        self._step("basalt-back", "done" if back else "failed", "")
        if not back:
            raise UpdateFailed("%s did not work (%s), and %s did not start "
                               "again. Its log says why."
                               % (version, reason, old_version))
        raise UpdateFailed("%s does not work here: %s. You are back on %s."
                           % (version, reason, old_version))

    def _ask(self) -> str | None:
        """None when the model answers, otherwise what went wrong."""
        port = self._basalt_def().port or 8080
        request = urllib.request.Request(
            "http://127.0.0.1:%d/v1/chat/completions" % port,
            data=json.dumps({"model": "default", "max_tokens": 16,
                             "messages": [{"role": "user",
                                           "content": "Say OK."}]}
                            ).encode("utf-8"),
            headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                data = json.loads(response.read().decode("utf-8"))
            if data.get("choices"):
                return None
            return "the test question got no answer"
        except (OSError, ValueError, AttributeError) as exc:
            return "the test question failed: %s" % exc

    # --------------------------------------------------------------- timer

    def start_timer(self) -> None:
        def loop() -> None:
            time.sleep(120)
            while True:
                if self.cfg.get("updates_check_daily", True) \
                        and time.time() - (self._checked_at or 0) \
                        > _CHECK_EVERY_S:
                    self.check(wait=True)
                time.sleep(1800)
        threading.Thread(target=loop, daemon=True,
                         name="nex-update-timer").start()
