"""Plain-word diagnostics for /v1/status (M17, reworked in M19).

diagnose() is pure: config in, one reachability boolean in, issue
sentences out. server.py feeds it the engine probe; test_bridge.py
feeds it fixed values. Empty list = nothing wrong.

M19 dropped the stale-engine and file-root checks with the LM Studio
engine and the Files feature; the loopback/public_url check stays, and
a down model server is now worth a plain-word note (the Services
screen can start it).
"""

from __future__ import annotations


def diagnose(cfg: dict, *, llamacpp_reachable: bool) -> list[str]:
    """Issues in plain words; empty list = nothing wrong."""
    issues: list[str] = []

    # Loopback bind without a public address: a phone away from the laptop
    # cannot reach the bridge yet.
    bind = str(cfg.get("bind_host") or "127.0.0.1").strip().lower()
    public = str(cfg.get("public_url") or "").strip()
    if bind in ("127.0.0.1", "localhost", "::1", "") and not public:
        issues.append(
            "The bridge listens only on %s and \"public_url\" is empty, so a "
            "phone away from the laptop cannot reach it yet. Run "
            "ops\\doctor.ps1: it adds the tailscale serve entry (https on "
            "port 8443) and fills \"public_url\"." % (bind or "127.0.0.1"))

    # The model server (Basalt or llama-server) is not answering.
    if not llamacpp_reachable:
        issues.append(
            "The model server at 127.0.0.1:8080 is not answering. Start "
            "Basalt or llama-server from the Services screen (only one of "
            "them can run at a time - they share port 8080).")

    return issues