"""ntfy push alerts (M21 phase 3).

The bridge can publish alerts to an ntfy.sh topic so the owner gets
them on the phone even when the app is closed and iOS has suspended
the events stream. Off by default; the topic acts like a password —
it is generated once (long and random), lives in config.json only,
and is never written to the log file.

Honesty note the app repeats: ntfy.sh is an outside server that sees
the alert text, so alert texts stay short and free of secrets.
"""

from __future__ import annotations

import json
import secrets
import threading
import urllib.request

_NTFY_URL = "https://ntfy.sh/%s"


class NtfyClient:
    """Fire-and-forget publisher. ``opener`` is injectable for tests."""

    def __init__(self, cfg: dict, save_cfg=None, printer=None,
                 opener=None) -> None:
        self.cfg = cfg
        self._save_cfg = save_cfg
        self._print = printer or (lambda line: None)
        self._opener = opener or urllib.request.urlopen
        self._lock = threading.Lock()
        self.failures = 0

    # ------------------------------------------------------------ config

    def state(self) -> dict:
        topic = str(self.cfg.get("ntfy_topic") or "")
        return {
            "enabled": bool(self.cfg.get("ntfy_enabled")),
            "topic": topic,   # the owner's phone may see it; the log
                              # never does. The topic IS the password.
            "configured": bool(topic),
            "honesty": ("ntfy.sh is an outside server: it sees the "
                        "alert text. Keep alert texts short and free "
                        "of secrets."),
        }

    def set_enabled(self, enabled: bool) -> dict:
        with self._lock:
            self.cfg["ntfy_enabled"] = bool(enabled)
            if enabled and not str(self.cfg.get("ntfy_topic") or "").strip():
                # Generate the topic once, long and random. It is a
                # password: config file only, never the log.
                self.cfg["ntfy_topic"] = secrets.token_urlsafe(24)
            if self._save_cfg is not None:
                self._save_cfg()
        return self.state()

    # -------------------------------------------------------------- send

    def send(self, title: str, message: str, priority: str = "default",
             tags: str | None = None) -> bool:
        topic = str(self.cfg.get("ntfy_topic") or "").strip()
        if not topic or not self.cfg.get("ntfy_enabled"):
            return False
        headers = {"Title": title[:200], "Priority": priority}
        if tags:
            headers["Tags"] = tags
        req = urllib.request.Request(
            _NTFY_URL % topic,
            data=str(message)[:4000].encode("utf-8"),
            headers=headers,
            method="POST")
        try:
            with self._opener(req, timeout=10) as resp:
                ok = getattr(resp, "status", 200) == 200
        except (OSError, ValueError) as exc:
            self.failures += 1
            self._print("[ntfy] send failed: %s" % exc)
            return False
        if not ok:
            self.failures += 1
        return ok

    def test(self) -> dict:
        if not self.cfg.get("ntfy_enabled"):
            return {"ok": False,
                    "message": "ntfy is off — turn it on first"}
        topic = str(self.cfg.get("ntfy_topic") or "").strip()
        if not topic:
            return {"ok": False, "message": "no topic configured"}
        sent = self.send("NexCore test",
                         "If you can read this, ntfy alerts work.",
                         tags="wave")
        return {"ok": sent,
                "message": ("test alert sent — subscribe to the topic "
                            "in the ntfy app to receive it" if sent
                            else "the test alert did not go through "
                                 "(check the laptop's internet)")}