"""Small laptop controls: lock, screen off, volume, media keys and the
clipboard (4.0). Windows only; ``dry_run`` validates without acting.

They need the bridge to run in the signed-in session. A bridge started
before login by the scheduled task has no desktop, and says so.
"""

from __future__ import annotations

import ctypes
import os
import subprocess
import time

_CREATE_NO_WINDOW = 0x08000000
_KEYS = {"mute": 0xAD, "volume_down": 0xAE, "volume_up": 0xAF,
         "next": 0xB0, "previous": 0xB1, "play_pause": 0xB3}
ACTIONS = ("lock", "display_off") + tuple(_KEYS)
_MAX_CLIPBOARD = 200_000


def has_desktop() -> bool:
    """False in session 0 (started before login)."""
    if os.name != "nt":
        return False
    session = ctypes.c_ulong()
    if not ctypes.windll.kernel32.ProcessIdToSessionId(
            os.getpid(), ctypes.byref(session)):
        return True
    return session.value != 0


def _blocked() -> dict | None:
    if os.name != "nt":
        return {"ok": False, "message": "this works on Windows only"}
    if not has_desktop():
        return {"ok": False,
                "message": "The bridge was started before login, so it can't "
                           "reach the desktop. Log in, then restart the "
                           "bridge from Start Everything.bat."}
    return None


def run_quick(action: str, dry_run: bool = False) -> dict:
    if action not in ACTIONS:
        raise ValueError("action must be one of: %s" % ", ".join(ACTIONS))
    if dry_run:
        return {"ok": True, "action": action, "message": "dry run"}
    blocked = _blocked()
    if blocked:
        return dict(blocked, action=action)
    user32 = ctypes.windll.user32
    if action == "lock":
        ok = bool(user32.LockWorkStation())
        return {"ok": ok, "action": action,
                "message": "Locked" if ok else "Windows refused to lock"}
    if action == "display_off":
        # Broadcast, WM_SYSCOMMAND, SC_MONITORPOWER, 2 = off. Posted, so a
        # hung window can't block the bridge.
        user32.PostMessageW(0xFFFF, 0x0112, 0xF170, 2)
        return {"ok": True, "action": action, "message": "Screen off"}
    key = _KEYS[action]
    for _ in range(3 if action.startswith("volume") else 1):
        user32.keybd_event(key, 0, 1, 0)
        user32.keybd_event(key, 0, 3, 0)
        time.sleep(0.01)
    return {"ok": True, "action": action, "message": "Done"}


def _powershell(script: str, stdin: str | None = None) -> tuple[int, str]:
    kwargs: dict = {"capture_output": True, "timeout": 15,
                    "input": (stdin or "").encode("utf-8")}
    if os.name == "nt":
        kwargs["creationflags"] = _CREATE_NO_WINDOW
    try:
        out = subprocess.run(["powershell", "-NoProfile", "-Command",
                              script], **kwargs)
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, str(exc)
    return out.returncode, out.stdout.decode("utf-8", "replace")


def clipboard_get() -> dict:
    blocked = _blocked()
    if blocked:
        return dict(blocked, text="")
    code, text = _powershell("[Console]::OutputEncoding = "
                             "[Text.Encoding]::UTF8; Get-Clipboard -Raw")
    return {"ok": code == 0, "text": text.rstrip("\r\n")[:_MAX_CLIPBOARD],
            "message": "" if code == 0 else "could not read the clipboard"}


def clipboard_set(text: str) -> dict:
    blocked = _blocked()
    if blocked:
        return blocked
    if len(text) > _MAX_CLIPBOARD:
        return {"ok": False, "message": "that text is too long"}
    code, _ = _powershell("[Console]::InputEncoding = [Text.Encoding]::UTF8; "
                          "Set-Clipboard -Value ([Console]::In.ReadToEnd())",
                          text)
    return {"ok": code == 0,
            "message": "Copied to the laptop" if code == 0
            else "could not set the clipboard"}
