"""Laptop power actions (M20): sleep / restart / shutdown / cancel.

Windows performs the real work; everything else degrades to an honest
``{"ok": false, "message": ...}`` rather than pretending. ``dry_run``
returns the command that WOULD run without running it — the test suite
uses it so CI never reboots the runner.

Security note: this endpoint lets the token holder suspend, restart or
shut the laptop down. That is the point of the control panel, and it
stays behind the same token/Tailscale-only wall as the terminal.
"""

from __future__ import annotations

import ctypes
import os
import subprocess

_CREATE_NO_WINDOW = 0x08000000
_ACTIONS = ("sleep", "restart", "shutdown")
_MAX_DELAY_S = 600


def system_uptime_s() -> float | None:
    """Seconds since boot. Windows: GetTickCount64. POSIX: /proc/uptime.
    None when neither answers."""
    if os.name == "nt":
        try:
            kernel32 = ctypes.windll.kernel32
            kernel32.GetTickCount64.restype = ctypes.c_ulonglong
            return round(kernel32.GetTickCount64() / 1000.0, 1)
        except OSError:
            return None
    try:
        with open("/proc/uptime", "r", encoding="ascii") as fh:
            return round(float(fh.read().split()[0]), 1)
    except (OSError, ValueError, IndexError):
        return None


def power_command(action: str, delay_s: int) -> list[str] | None:
    """The argv that performs ``action``; None when unsupported."""
    if os.name != "nt":
        return None
    if action == "sleep":
        # 0,1,0 = suspend (not hibernate), force, hibernate-events off.
        return ["rundll32.exe", "powrprof.dll,SetSuspendState", "0,1,0"]
    if action == "restart":
        return ["shutdown", "/r", "/t", str(delay_s)]
    if action == "shutdown":
        return ["shutdown", "/s", "/t", str(delay_s)]
    return None


def cancel_command() -> list[str] | None:
    """Abort a pending scheduled restart/shutdown."""
    if os.name != "nt":
        return None
    return ["shutdown", "/a"]


def _run(argv: list[str]) -> subprocess.CompletedProcess:
    kwargs: dict = {"capture_output": True, "text": True, "timeout": 20}
    kwargs["creationflags"] = _CREATE_NO_WINDOW
    return subprocess.run(argv, **kwargs)


def _result(argv: list[str], action: str,
            out: subprocess.CompletedProcess) -> dict:
    ok = out.returncode == 0
    detail = ((out.stderr or "") + (out.stdout or "")).strip()
    if ok:
        message = {"sleep": "going to sleep",
                   "restart": "restarting",
                   "shutdown": "shutting down"}.get(action, "done")
        if action in ("restart", "shutdown"):
            message += " in %d s" % int(argv[3]) if len(argv) > 3 else ""
        return {"ok": True, "action": action, "exit_code": 0,
                "message": message}
    return {"ok": False, "action": action, "exit_code": out.returncode,
            "message": "power action failed (exit %s)%s"
                       % (out.returncode,
                          (" — %s" % detail[:200]) if detail else "")}


def run_power(action: str, delay_s: int = 0,
              dry_run: bool = False) -> dict:
    """Sleep / restart / shutdown the laptop. See BRIDGE_API.md §13."""
    action = (action or "").strip().lower()
    if action not in _ACTIONS:
        return {"ok": False, "action": action,
                "message": "unknown action: %s (sleep, restart, shutdown)"
                           % action}
    try:
        delay_s = max(0, min(_MAX_DELAY_S, int(delay_s)))
    except (TypeError, ValueError):
        delay_s = 0
    argv = power_command(action, delay_s)
    if argv is None:
        return {"ok": False, "action": action,
                "message": "power actions are Windows-only"}
    if dry_run:
        return {"ok": True, "dry_run": True, "action": action,
                "command": " ".join(argv),
                "message": "dry run — nothing was executed"}
    try:
        out = _run(argv)
    except (OSError, subprocess.SubprocessError) as exc:
        return {"ok": False, "action": action,
                "message": "could not run the power command: %s" % exc}
    return _result(argv, action, out)


def cancel_power(dry_run: bool = False) -> dict:
    """Cancel a pending scheduled restart/shutdown (shutdown /a)."""
    argv = cancel_command()
    if argv is None:
        return {"ok": False, "message": "power cancel is Windows-only"}
    if dry_run:
        return {"ok": True, "dry_run": True, "command": " ".join(argv),
                "message": "dry run — nothing was executed"}
    try:
        out = _run(argv)
    except (OSError, subprocess.SubprocessError) as exc:
        return {"ok": False, "message": "could not cancel: %s" % exc}
    if out.returncode != 0:
        detail = ((out.stderr or "") + (out.stdout or "")).strip()
        return {"ok": False,
                "message": "nothing to cancel (exit %s)%s"
                           % (out.returncode,
                              (" — %s" % detail[:120]) if detail else "")}
    return {"ok": True, "message": "pending restart/shutdown cancelled"}