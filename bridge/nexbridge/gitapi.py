"""Read-only git helpers for the Code section (M16 A3).

Fixed argv, no shell: the root comes from config (files.resolve_root)
and a client-supplied path always lands after ``--`` so nothing the
client sends can be read as a git option. Read-only: the bridge only
ever runs ``rev-parse``, ``status``, ``ls-files`` and ``diff``.
"""

from __future__ import annotations

import os
import shutil
import subprocess

GIT_TIMEOUT_S = 15.0


def available() -> bool:
    return shutil.which("git") is not None


def _env() -> dict:
    env = dict(os.environ)
    env["LC_ALL"] = "C"  # stable status letters across locales
    env["GIT_OPTIONAL_LOCKS"] = "0"  # never block on another git's lock
    return env


def _run(root: str, args: list) -> "subprocess.CompletedProcess | None":
    """Run git in *root* with a fixed argv; None when git is missing or
    the call fails (missing binary, timeout)."""
    git = shutil.which("git")
    if git is None:
        return None
    try:
        return subprocess.run([git, "-C", root] + list(args),
                              capture_output=True, timeout=GIT_TIMEOUT_S,
                              env=_env())
    except (OSError, subprocess.TimeoutExpired):
        return None


def _out(proc: "subprocess.CompletedProcess") -> str:
    return (proc.stdout or b"").decode("utf-8", "replace")


def is_repo(root: str) -> bool:
    proc = _run(root, ["rev-parse", "--is-inside-work-tree"])
    return proc is not None and proc.returncode == 0 \
        and _out(proc).strip() == "true"


def branch(root: str) -> "str | None":
    proc = _run(root, ["rev-parse", "--abbrev-ref", "HEAD"])
    if proc is None or proc.returncode != 0:
        return None
    name = _out(proc).strip()
    if name and name != "HEAD":
        return name
    # Detached HEAD: label with the short sha so the UI stays honest.
    short = _run(root, ["rev-parse", "--short", "HEAD"])
    if short is not None and short.returncode == 0:
        sha = _out(short).strip()
        return "detached@%s" % sha if sha else None
    return None


def parse_status(text: str) -> list:
    """Parse `git status --porcelain=v1 -z` into {path, status} entries.

    Status is one porcelain letter (X when staged, else Y): "M", "A",
    "D", "R", "C" or "??" for untracked. Rename/copy records carry the
    old path in the status record; the bare new path is taken from the
    following NUL record.
    """
    entries = []
    records = text.split("\0")
    i = 0
    while i < len(records):
        record = records[i]
        i += 1
        if not record:
            continue
        xy, path = record[:2], record[3:]
        if xy[0] in "RC" or xy[1] in "RC":
            # Rename/copy records carry the OLD path here; the bare new
            # path is the following NUL record (no status prefix).
            if i < len(records):
                path = records[i]
            i += 1
        if xy == "??":
            status = "??"
        elif xy[0].strip():
            status = xy[0]
        else:
            status = xy[1] or "??"
        entries.append({"path": path, "status": status})
    return entries


def status(root: str) -> dict:
    if not available():
        return {"repo": False, "reason": "git_not_found"}
    if not is_repo(root):
        return {"repo": False, "reason": "not_a_repo"}
    result = {"repo": True, "branch": branch(root), "entries": []}
    proc = _run(root, ["status", "--porcelain=v1", "-z"])
    if proc is not None and proc.returncode == 0:
        result["entries"] = parse_status(_out(proc))
    return result


def diff(root: str, rel: str, exists: bool = True) -> dict:
    """Unified diff of *rel* against HEAD.

    Tracked files (including deleted ones) diff against HEAD; untracked
    files diff against /dev/null so new files show as pure additions.
    *exists* says whether the file is on disk (the caller resolved it).
    """
    if not available():
        return {"repo": False, "reason": "git_not_found"}
    if not is_repo(root):
        return {"repo": False, "reason": "not_a_repo"}
    if not rel:
        return {"repo": True, "path": "", "untracked": False, "diff": ""}
    tracked = _run(root, ["ls-files", "--error-unmatch", "--", rel])
    untracked = tracked is None or tracked.returncode != 0
    if not untracked:
        # HEAD vs working tree covers staged + unstaged changes.
        proc = _run(root, ["diff", "--no-color", "--no-ext-diff",
                           "--unified=3", "HEAD", "--", rel])
    elif exists:
        # Whole new file against /dev/null; exit 1 means "differs" (ok).
        proc = _run(root, ["diff", "--no-color", "--no-ext-diff",
                           "--unified=3", "--no-index", "--",
                           os.devnull, rel])
    else:
        return {"repo": True, "path": rel, "untracked": True,
                "diff": "", "error": "file_not_found"}
    if proc is None or proc.returncode not in (0, 1):
        return {"repo": True, "path": rel, "untracked": untracked,
                "diff": "", "error": "git_diff_failed"}
    return {"repo": True, "path": rel, "untracked": untracked,
            "diff": _out(proc)}