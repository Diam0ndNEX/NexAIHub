"""Saved commands and the free terminal (M19).

Both run a shell command on the laptop and return its output. Saved
commands live in ``commands.json`` next to the bridge config
(``commands.example.json`` committed as the template); the app only
ever sends a command id, never the command text. The terminal is a
single arbitrary command, OFF unless ``terminal_enabled`` is true in
the bridge config.

Commands run through the shell (cmd on Windows, sh elsewhere); the
terminal runs PowerShell explicitly on Windows. Only the command text
is logged - never the output.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import threading
import time

from .services import load_definitions

_CREATE_NO_WINDOW = 0x08000000
_MAX_OUTPUT_CHARS = 200_000
_DEFAULT_TIMEOUT_S = 60
_MAX_TIMEOUT_S = 600
# Windows PowerShell writes the old console code page into a pipe, which
# breaks umlauts; this switches the output to UTF-8 first.
POWERSHELL_UTF8 = "[Console]::OutputEncoding=[Text.Encoding]::UTF8; "
_SLUG_RUNS = re.compile(r"[^a-z0-9]+")


def load_commands(cfg_dir: str) -> tuple[list[dict], str | None]:
    """Validated command list: commands.json -> commands.example.json."""
    items, error = load_definitions(cfg_dir, "commands")
    result: list[dict] = []
    seen: set[str] = set()
    for raw in items:
        if not isinstance(raw, dict):
            continue
        command_id = str(raw.get("id") or "").strip()
        command = str(raw.get("command") or "").strip()
        if not command_id or not command or command_id in seen:
            continue
        seen.add(command_id)
        try:
            timeout = int(raw.get("timeout_s") or _DEFAULT_TIMEOUT_S)
        except (TypeError, ValueError):
            timeout = _DEFAULT_TIMEOUT_S
        result.append({
            "id": command_id,
            "name": str(raw.get("name") or command_id).strip(),
            "command": command,
            "cwd": str(raw.get("cwd") or "").strip() or None,
            "timeout_s": max(1, min(_MAX_TIMEOUT_S, timeout)),
            "confirm": bool(raw.get("confirm", False)),
        })
    return result, error


def _decode(data: bytes) -> str:
    return (data or b"").decode("utf-8", errors="replace")


# ------------------------------------------------------- M20: management

def slugify(text: str) -> str:
    """"Restart Basalt!" -> "restart-basalt" (max 64 chars, no empties)."""
    slug = _SLUG_RUNS.sub("-", (text or "").strip().lower()).strip("-")
    return slug[:64]


def commands_file(cfg_dir: str) -> str:
    return os.path.join(cfg_dir, "commands.json")


def _read_raw(cfg_dir: str) -> dict:
    """The raw commands.json; seeded from the committed example when it
    does not exist yet (management must not lose the example buttons).
    Unknown keys (_readme etc.) survive every write."""
    path = commands_file(cfg_dir)
    if os.path.isfile(path):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict) and isinstance(data.get("commands"),
                                                   list):
                return data
        except (OSError, json.JSONDecodeError):
            pass
    example = os.path.join(cfg_dir, "commands.example.json")
    if os.path.isfile(example):
        try:
            with open(example, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                data.setdefault("commands", [])
                return data
        except (OSError, json.JSONDecodeError):
            pass
    return {"_readme": ["Managed from the app (M20)."], "commands": []}


def _write_raw(cfg_dir: str, data: dict) -> None:
    """Atomic write (tmp + replace), matching config.save()."""
    path = commands_file(cfg_dir)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, ensure_ascii=False)
    os.replace(tmp, path)


def _unique_id(data: dict, wanted: str) -> str:
    """wanted, or wanted-2, wanted-3, ... when the id is taken."""
    taken = {str(item.get("id") or "")
             for item in data["commands"] if isinstance(item, dict)}
    if wanted not in taken:
        return wanted
    counter = 2
    while "%s-%d" % (wanted, counter) in taken:
        counter += 1
    return "%s-%d" % (wanted, counter)


def _validated_entry(entry: dict) -> dict:
    """The public shape the app sees for one managed command."""
    try:
        timeout = int(entry.get("timeout_s") or _DEFAULT_TIMEOUT_S)
    except (TypeError, ValueError):
        timeout = _DEFAULT_TIMEOUT_S
    return {"id": str(entry.get("id") or ""),
            "name": str(entry.get("name") or ""),
            "command": str(entry.get("command") or ""),
            "cwd": entry.get("cwd") or None,
            "confirm": bool(entry.get("confirm", False)),
            "timeout_s": max(1, min(_MAX_TIMEOUT_S, timeout))}


def create_command(cfg_dir: str, body: dict) -> dict:
    """Add one command to commands.json. Raises ValueError (400) or
    returns the public entry. Duplicate ids get a -2/-3 suffix."""
    if not isinstance(body, dict):
        raise ValueError("body must be an object")
    name = str(body.get("name") or "").strip()
    command = str(body.get("command") or "").strip()
    if not name:
        raise ValueError("name is required")
    if not command:
        raise ValueError("command is required")
    try:
        timeout = int(body.get("timeout_s") or _DEFAULT_TIMEOUT_S)
    except (TypeError, ValueError):
        timeout = _DEFAULT_TIMEOUT_S
    timeout = max(1, min(_MAX_TIMEOUT_S, timeout))
    cwd = str(body.get("cwd") or "").strip()
    confirm = bool(body.get("confirm", False))
    with _management_lock(cfg_dir):
        data = _read_raw(cfg_dir)
        wanted = slugify(str(body.get("id") or "")) or slugify(name) \
            or "command"
        command_id = _unique_id(data, wanted)
        entry: dict = {"id": command_id, "name": name, "command": command,
                       "timeout_s": timeout, "confirm": confirm}
        if cwd:
            entry["cwd"] = cwd
        data["commands"].append(entry)
        _write_raw(cfg_dir, data)
    return _validated_entry(entry)


def update_command(cfg_dir: str, command_id: str, body: dict) -> dict:
    """Update one command in place. Raises ValueError (400) / KeyError
    (404 handled by the server)."""
    if not isinstance(body, dict):
        raise ValueError("body must be an object")
    command_id = (command_id or "").strip()
    if not command_id:
        raise ValueError("command id is required")
    with _management_lock(cfg_dir):
        data = _read_raw(cfg_dir)
        entry = next((item for item in data["commands"]
                      if isinstance(item, dict)
                      and item.get("id") == command_id), None)
        if entry is None:
            raise KeyError(command_id)
        for key in ("name", "command"):
            if key in body:
                value = str(body[key] or "").strip()
                if not value:
                    raise ValueError("%s must not be empty" % key)
                entry[key] = value
        if "cwd" in body:
            cwd = str(body.get("cwd") or "").strip()
            if cwd:
                entry["cwd"] = cwd
            else:
                entry.pop("cwd", None)
        if "timeout_s" in body and body["timeout_s"] is not None:
            try:
                entry["timeout_s"] = max(1, min(_MAX_TIMEOUT_S,
                                                int(body["timeout_s"])))
            except (TypeError, ValueError):
                raise ValueError("timeout_s must be a whole number")
        if "confirm" in body:
            entry["confirm"] = bool(body["confirm"])
        _write_raw(cfg_dir, data)
        return _validated_entry(entry)


def delete_command(cfg_dir: str, command_id: str) -> str:
    """Remove one command. Raises KeyError when it does not exist."""
    command_id = (command_id or "").strip()
    with _management_lock(cfg_dir):
        data = _read_raw(cfg_dir)
        remaining = [item for item in data["commands"]
                     if not (isinstance(item, dict)
                             and item.get("id") == command_id)]
        if len(remaining) == len(data["commands"]):
            raise KeyError(command_id)
        data["commands"] = remaining
        _write_raw(cfg_dir, data)
    return command_id


_MANAGEMENT_LOCKS: dict[str, threading.Lock] = {}
_MANAGEMENT_LOCKS_GUARD = threading.Lock()


def _management_lock(cfg_dir: str) -> threading.Lock:
    """One lock per commands.json: create/update/delete serialize
    (read-modify-write) across handler threads."""
    with _MANAGEMENT_LOCKS_GUARD:
        lock = _MANAGEMENT_LOCKS.get(cfg_dir)
        if lock is None:
            lock = threading.Lock()
            _MANAGEMENT_LOCKS[cfg_dir] = lock
        return lock


def _trim(text: str) -> tuple[str, bool]:
    if len(text) <= _MAX_OUTPUT_CHARS:
        return text, False
    return text[:_MAX_OUTPUT_CHARS] + "\n... output truncated ...", True


def _kill_tree(proc: "subprocess.Popen") -> None:
    """Kill the whole process tree: with shell=True the recorded pid is
    the shell, and the real worker (a grandchild) would otherwise keep
    the output pipes open and block us forever."""
    try:
        if os.name == "nt":
            kwargs: dict = {"capture_output": True, "timeout": 10}
            kwargs["creationflags"] = _CREATE_NO_WINDOW
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                           **kwargs)
        else:
            import signal
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except (OSError, subprocess.SubprocessError):
        try:
            proc.kill()
        except OSError:
            pass


def run_shell(command: str, cwd: str | None = None,
              timeout: float = _DEFAULT_TIMEOUT_S,
              powershell: bool = False) -> dict:
    """Run one command, capture output, respect the timeout.

    Output goes to temp files (not pipes): when the timeout fires we
    kill the whole process tree, and a surviving grandchild can no
    longer keep us blocked on a pipe EOF that never comes.
    """
    timeout = max(1.0, min(float(_MAX_TIMEOUT_S), float(timeout)))
    if powershell and os.name == "nt":
        argv: object = ["powershell", "-NoProfile", "-NonInteractive",
                        "-Command", POWERSHELL_UTF8 + command]
        shell = False
    else:
        argv = command
        shell = True
    kwargs: dict = {"shell": shell}
    if cwd:
        kwargs["cwd"] = cwd
    if os.name == "nt":
        kwargs["creationflags"] = _CREATE_NO_WINDOW
    else:
        kwargs["start_new_session"] = True  # so killpg can reach the tree
    import tempfile
    started = time.time()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = os.path.join(tmp, "stdout.txt")
            err_path = os.path.join(tmp, "stderr.txt")
            with open(out_path, "wb") as fout, open(err_path, "wb") as ferr:
                try:
                    proc = subprocess.Popen(argv, stdout=fout, stderr=ferr,
                                            **kwargs)
                except OSError as exc:
                    return {"ok": False, "exit_code": None,
                            "output": "could not run the command: %s" % exc,
                            "truncated": False, "timed_out": False,
                            "seconds": round(time.time() - started, 1)}
                timed_out = False
                try:
                    returncode = proc.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    timed_out = True
                    _kill_tree(proc)
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        pass
                    returncode = None
            def _read(path: str) -> str:
                try:
                    with open(path, "rb") as fh:
                        return _decode(fh.read())
                except OSError:
                    return ""
            output = _read(out_path)
            err = _read(err_path)
            if err:
                output += ("\n" if output else "") + err
            text, truncated = _trim(output)
            return {"ok": not timed_out and returncode == 0,
                    "exit_code": returncode,
                    "output": text,
                    "truncated": truncated,
                    "timed_out": timed_out,
                    "seconds": round(time.time() - started, 1)}
    except OSError as exc:
        return {"ok": False, "exit_code": None,
                "output": "could not run the command: %s" % exc,
                "truncated": False, "timed_out": False,
                "seconds": round(time.time() - started, 1)}