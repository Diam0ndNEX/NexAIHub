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


def aux_path(data_dir: str | None, filename: str) -> str:
    """Side-by-side config files (services.json, commands.json) live next
    to config.json: in the data dir with --data-dir, in bridge/ otherwise."""
    if data_dir:
        return os.path.join(data_dir, filename)
    return os.path.join(_BRIDGE_DIR, filename)


def project_root() -> str:
    """The repo root (the parent of bridge/)."""
    return os.path.dirname(_BRIDGE_DIR)


def default_config() -> dict:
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
        # Engine (M12 key, kept for old configs and ops scripts): the
        # bridge always talks OpenAI protocol to 127.0.0.1:8080 (Basalt
        # or llama-server) since M19.
        "engine": "llamacpp",
        "llamacpp_url": "http://127.0.0.1:8080/v1",
        "keep_awake_when_connected": True,
        # M19: the free terminal is off until the owner turns it on.
        "terminal_enabled": False,
        # M21 bug 1: creating/editing saved commands from the phone
        # needs the terminal switch OR this dedicated switch (both off
        # by default). Running EXISTING saved commands stays allowed
        # either way. Set this to true to allow editing without
        # opening the free terminal.
        "commands_editable": False,
        # M19: model key the emergency chat uses when the app does not
        # name one. Empty = the model server's first model.
        "chat_model": "",
        # M19: Basalt log to read model speed (pp/tg/acc) from. Empty =
        # take the log path from services.json (the "basalt" service).
        "basalt_log": "",
        # M21 bug 8: Basalt's JSON stats endpoint (GET /metrics) is the
        # primary model-speed source — it works whether the bridge or
        # the owner's "Start Basalt.bat" started Basalt. Empty = derive
        # it from llamacpp_url (http://127.0.0.1:8080/v1 -> /metrics).
        "basalt_metrics_url": "",
        # M21 phase 3: push alerts via ntfy.sh (off by default). The
        # topic acts like a password: it is generated once, long and
        # random, stored here only, and never written to the log.
        "ntfy_enabled": False,
        "ntfy_topic": "",
        # M21 phase 3: watchdog — auto-restart services that stop
        # unexpectedly (per-service on/off, capped restarts per hour)
        # and alert when available RAM stays under the threshold.
        "watchdog_enabled": False,
        "watchdog_services": {
            "basalt": {"enabled": True, "max_restarts_per_hour": 3},
            "hermes-gateway": {"enabled": True, "max_restarts_per_hour": 3},
        },
        "watchdog_ram_alert_mb": 1024,
        "watchdog_gpu_alert_c": 87,
        "watchdog_disk_alert_gb": 10,
        # 4.0: what "Start everything" starts, in order. Empty = automatic
        # (every service with a start command, one per port).
        "stack_services": [],
        # 4.0: look for updates of Basalt, Hermes and the bridge once a day.
        # Nothing is installed without a tap in the app.
        "updates_check_daily": True,
        "basalt_repo": "jesdga95/basalt",
        # 4.3: folders the app may download files from. Set in the app.
        "download_folders": [],
        # M21 phase 3: the speed test's history + optional daily run.
        "speedtest_daily": False,
        "speedtest_daily_at": "09:30",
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