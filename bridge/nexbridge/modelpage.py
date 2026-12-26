"""Basalt's own web page, for the phone.

The model server stays on 127.0.0.1. Tailscale forwards one port of the
laptop's Tailscale address to it, so only the owner's own devices get in. A
plain TCP forward, opened by IP: Basalt refuses names it does not know, and it
does not let such a visitor change its settings.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess

PAGE_PORT = 8444
MODEL_PORT = 8080


class PageError(Exception):
    """A plain sentence the app can show."""


def _tailscale() -> str:
    found = shutil.which("tailscale")
    if found:
        return found
    fixed = os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"),
                         "Tailscale", "tailscale.exe")
    if os.path.isfile(fixed):
        return fixed
    raise PageError("Tailscale is not installed on the laptop.")


def _run(args: list) -> str:
    try:
        done = subprocess.run(
            [_tailscale()] + args, capture_output=True, text=True, timeout=20,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.TimeoutExpired):
        raise PageError("Tailscale on the laptop did not answer.")
    if done.returncode != 0:
        lines = (done.stderr or done.stdout or "").strip().splitlines()
        raise PageError("Tailscale: %s" % (lines[0] if lines else "it failed"))
    return done.stdout


def page_url(run=_run) -> str:
    """The address of the page, setting up the forward the first time."""
    addresses = run(["ip", "-4"]).split()
    if not addresses:
        raise PageError("Tailscale is not connected on the laptop.")
    try:
        config = json.loads(run(["serve", "status", "--json"]) or "{}")
    except ValueError:
        config = {}
    entry = (config.get("TCP") or {}).get(str(PAGE_PORT))
    if entry is None:
        run(["serve", "--bg", "--tcp=%d" % PAGE_PORT,
             "tcp://127.0.0.1:%d" % MODEL_PORT])
    elif not str(entry.get("TCPForward", "")).endswith(":%d" % MODEL_PORT):
        raise PageError("Port %d on the laptop's Tailscale is already used "
                        "for something else." % PAGE_PORT)
    return "http://%s:%d/" % (addresses[0], PAGE_PORT)
