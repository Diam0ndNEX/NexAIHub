"""Update the bridge from GitHub without touching the laptop (4.0).

``check`` fetches and lists what is new; ``apply`` fast-forwards, makes
sure the new code at least loads, and goes back if it does not. It never
runs over local edits (Hermes may be working in the same folder).
"""

from __future__ import annotations

import os
import subprocess
import sys

_CREATE_NO_WINDOW = 0x08000000


class Updater:
    def __init__(self, root: str, run=None) -> None:
        self.root = root
        self._run = run or self._exec

    def _exec(self, argv: list, timeout: float = 60.0) -> tuple[int, str]:
        kwargs: dict = {"capture_output": True, "text": True,
                        "encoding": "utf-8", "errors": "replace",
                        "timeout": timeout, "cwd": self.root,
                        "stdin": subprocess.DEVNULL,
                        "env": dict(os.environ, GIT_TERMINAL_PROMPT="0")}
        if os.name == "nt":
            kwargs["creationflags"] = _CREATE_NO_WINDOW
        try:
            out = subprocess.run(argv, **kwargs)
        except (OSError, subprocess.SubprocessError) as exc:
            return 1, str(exc)
        return out.returncode, (out.stdout or out.stderr or "").strip()

    def _git(self, *args) -> tuple[int, str]:
        return self._run(["git", *args])

    def check(self, fetch: bool = True) -> dict:
        code, branch = self._git("rev-parse", "--abbrev-ref", "HEAD")
        if code != 0:
            return {"supported": False, "behind": 0, "commits": [],
                    "message": "The project folder is not a git checkout."}
        message = ""
        if fetch:
            code, out = self._git("fetch", "--quiet", "origin", branch)
            if code != 0:
                message = "GitHub did not answer: %s" % out[-200:]
        _, current = self._git("rev-parse", "--short", "HEAD")
        code, log = self._git("log", "--format=%h%x1f%s%x1f%ct",
                              "HEAD..origin/%s" % branch)
        commits = []
        for line in (log.splitlines() if code == 0 else []):
            parts = line.split("\x1f")
            if len(parts) == 3 and parts[2].isdigit():
                commits.append({"id": parts[0], "subject": parts[1],
                                "t": int(parts[2])})
        _, dirty = self._git("status", "--porcelain",
                             "--untracked-files=no")
        return {"supported": True, "branch": branch, "current": current,
                "behind": len(commits), "commits": commits[:30],
                "local_changes": bool(dirty), "message": message}

    def apply(self) -> dict:
        state = self.check()
        if not state.get("supported"):
            return {"ok": False, "updated": False,
                    "message": state["message"]}
        if state["message"]:
            return {"ok": False, "updated": False,
                    "message": state["message"]}
        if state["behind"] == 0:
            return {"ok": True, "updated": False,
                    "message": "Already up to date."}
        if state["local_changes"]:
            return {"ok": False, "updated": False,
                    "message": "There are uncommitted changes in the project "
                               "folder (is Hermes working on it?). Commit "
                               "them first."}
        _, before = self._git("rev-parse", "HEAD")
        code, out = self._git("merge", "--ff-only",
                              "origin/%s" % state["branch"])
        if code != 0:
            return {"ok": False, "updated": False,
                    "message": "The laptop has commits GitHub doesn't: %s"
                               % out[-200:]}
        # The guard is only read, not run; not every old version has one.
        code, out = self._run([sys.executable, "-c",
                               "import os, sys; sys.path.insert(0, 'bridge')"
                               "; import nexbridge.server\n"
                               "if os.path.exists('bridge/nex_guard.py'): "
                               "import nex_guard"])
        if code != 0:
            # --keep refuses to touch local edits, unlike --hard.
            self._git("reset", "--keep", before)
            return {"ok": False, "updated": False,
                    "message": "The new version does not start, so the old "
                               "one was kept: %s" % out[-200:]}
        _, after = self._git("rev-parse", "HEAD")
        return {"ok": True, "updated": True, "before": before, "after": after,
                "message": "Updated with %d change(s)." % state["behind"]}
