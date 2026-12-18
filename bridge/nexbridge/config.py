"""Config file handling: bridge/config.json (or <data-dir>/config.json)."""

from __future__ import annotations

import json
import os
import secrets
import socket

from . import VERSION

_BRIDGE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def default_data_dir() -> str:
    return os.path.join(_BRIDGE_DIR, "data")


def config_path(data_dir: str | None) -> str:
    # When --data-dir is given, config lives there; otherwise bridge/config.json.
    if data_dir:
        return os.path.join(data_dir, "config.json")
    return os.path.join(_BRIDGE_DIR, "config.json")


def project_root() -> str:
    """The repo root (the parent of bridge/)."""
    return os.path.dirname(_BRIDGE_DIR)


def default_config() -> dict:
    # Default root: the project folder itself (M11). _BRIDGE_DIR is <repo>/bridge.
    repo_root = os.path.dirname(_BRIDGE_DIR)
    return {
        "port": 8765,
        # Bind address (M13): loopback by default; tailscale serve proxies
        # to it. Set "0.0.0.0" to serve the whole LAN.
        "bind_host": "127.0.0.1",
        # Public address the phone should use (M17). Empty until
        # ops/doctor.ps1 fills it from `tailscale serve status`.
        "public_url": "",
        "token": secrets.token_urlsafe(32),
        "device_name": socket.gethostname(),
        # Engine (M12): "lmstudio" or "llamacpp". llama-server is the
        # default for configs created from now on; configs written before
        # M12 keep "lmstudio" (handled in load()).
        "engine": "llamacpp",
        "llamacpp_url": "http://127.0.0.1:8080/v1",
        "lmstudio_url": "http://127.0.0.1:1234",
        "lms_path": "",
        "auto_start_server": True,
        "keep_awake_when_connected": True,
        "allow_file_write": True,
        # Agent (M14): Hermes dashboard origin and Bearer token. Empty values
        # leave the /v1/agent/* endpoints answering agent_unreachable.
        "agent_url": "",
        "agent_token": "",
        # Default allowed root: the project folder itself (M11).
        "roots": [{"name": os.path.basename(repo_root) or "NexAIHub",
                   "path": repo_root}],
        "max_file_bytes": 1048576
    }


def load(path: str) -> dict:
    """Load config, creating it with defaults on first run."""
    cfg = default_config()
    if os.path.isfile(path):
        try:
            with open(path, "r", encoding="utf-8") as f:
                stored = json.load(f)
            if isinstance(stored, dict):
                cfg.update(stored)
                if "engine" not in stored:
                    # Config written before M12: keep LM Studio.
                    cfg["engine"] = "lmstudio"
        except (OSError, json.JSONDecodeError):
            pass
    else:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        save(path, cfg)
    cfg["_path"] = path
    cfg["_version"] = VERSION
    return cfg


def save(path: str, cfg: dict) -> None:
    """Atomic write (tmp + replace), skipping the bookkeeping keys."""
    data = {k: v for k, v in cfg.items() if not k.startswith("_")}
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
    os.replace(tmp, path)