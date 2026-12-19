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

import os
import subprocess
import time

from .services import load_definitions

_CREATE_NO_WINDOW = 0x08000000
_MAX_OUTPUT_CHARS = 200_000
_DEFAULT_TIMEOUT_S = 60
_MAX_TIMEOUT_S = 600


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
                        "-Command", command]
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