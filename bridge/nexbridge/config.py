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


def default_config() -> dict:
    # Default root: the parent folder of the repo folder (e.g. .../Projects).
    repo_root = os.path.dirname(_BRIDGE_DIR)   # _BRIDGE_DIR is <repo>/bridge
    parent = os.path.dirname(repo_root)
    return {
        "port": 8765,
        "token": secrets.token_urlsafe(32),
        "device_name": socket.gethostname(),
        "lmstudio_url": "http://127.0.0.1:1234",
        "lms_path": "",
        "auto_start_server": True,
        "keep_awake_when_connected": True,
        "allow_file_write": True,
        "roots": [{"name": os.path.basename(parent) or "Projects", "path": parent}],
        "max_file_bytes": 1048576,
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