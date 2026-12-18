"""Plain-word diagnostics for /v1/status (M17 item 5).

diagnose() is pure: config in, two reachability booleans in, issue sentences
out. server.py feeds it the engine probes; test_bridge.py feeds it fixed
values. Empty list = nothing wrong.
"""

from __future__ import annotations

import os

from .config import project_root


def _is_under(path: str, root: str) -> bool:
    p = os.path.normcase(os.path.realpath(path))
    r = os.path.normcase(os.path.realpath(root))
    return p == r or p.startswith(r + os.sep)


def diagnose(cfg: dict, *, lm_reachable: bool,
             llamacpp_reachable: bool) -> list[str]:
    """Issues in plain words; empty list = nothing wrong."""
    issues: list[str] = []

    # Engine mismatch: the config still says "lmstudio" (written before M12)
    # while LM Studio is down and llama-server answers.
    engine = str(cfg.get("engine") or "lmstudio").strip().lower()
    llama_url = str(cfg.get("llamacpp_url") or "http://127.0.0.1:8080/v1")
    if engine == "lmstudio" and not lm_reachable and llamacpp_reachable:
        issues.append(
            'Chat engine is "lmstudio" but LM Studio is not answering, while '
            "llama-server at %s is. Change \"engine\" to \"llamacpp\" in "
            "bridge\\config.json and restart the bridge "
            "(ops\\start-bridge.ps1 fixes that key by itself)." % llama_url)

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

    # File roots: missing paths, missing directories, roots outside the repo.
    root = project_root()
    for entry in cfg.get("roots") or []:
        name = str(entry.get("name") or "?")
        path = str(entry.get("path") or "")
        if not path:
            issues.append('File root "%s" has no path.' % name)
        elif not os.path.isdir(path):
            issues.append('File root "%s" (%s) does not exist on disk.'
                          % (name, path))
        elif not _is_under(path, root):
            issues.append('File root "%s" (%s) sits outside the project '
                          "folder (%s)." % (name, path, root))
    return issues