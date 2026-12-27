"""The bridge's side of nex_guard.py (4.8): see there for how it works."""

from __future__ import annotations

import json
import os

RESTART = 75        # exit code: start me again

# Taken out of the environment so that programs started from here, such as
# the terminal, don't think they are guarded too.
_STARTED_BY_GUARD = os.environ.pop("NEX_GUARD", "") == "1"
_NOTE = os.environ.pop("NEX_GUARD_NOTE", "")


def note() -> dict:
    """What the guard had to do before this start, {} when nothing."""
    try:
        value = json.loads(_NOTE) if _NOTE else {}
    except ValueError:
        return {}
    return value if isinstance(value, dict) and value.get("text") else {}


def running(data_dir: str) -> bool:
    """Is there a guard that will start this bridge again? Asked by its lock
    and not only by who started us: somebody may have ended it since."""
    if not _STARTED_BY_GUARD:
        return False
    try:
        with open(os.path.join(data_dir, "guard.lock"), "a+b") as handle:
            if os.name == "nt":
                import msvcrt
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                import fcntl
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False            # nobody holds it
    except OSError:
        return True


def pending_path(data_dir: str) -> str:
    return os.path.join(data_dir, "update-pending.json")
