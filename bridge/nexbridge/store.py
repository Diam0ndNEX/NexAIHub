"""JSON persistence: pairings, conversations, messages, settings.

Data dir: %APPDATA%\\NexAIHub (override with env NEX_DATA_DIR). All writes go
through a temp file + os.replace so a crash never truncates data.json.
"""

from __future__ import annotations

import json
import os
import secrets
import tempfile
import threading
import time
import uuid


def data_dir() -> str:
    override = os.environ.get("NEX_DATA_DIR")
    if override:
        return override
    appdata = os.environ.get("APPDATA") or os.path.join(
        os.path.expanduser("~"), ".nexaihub")
    path = os.path.join(appdata, "NexAIHub")
    os.makedirs(path, exist_ok=True)
    return path


def write_json(path: str, value) -> None:
    directory = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=directory, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(value, handle, ensure_ascii=False, indent=1)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.remove(tmp)
            except OSError:
                pass


class Store:
    """Thread-safe in-memory store persisted to one JSON file per section."""

    def __init__(self, directory: str) -> None:
        self.dir = directory
        os.makedirs(directory, exist_ok=True)
        self._lock = threading.RLock()
        self._paths = {
            "pairings": os.path.join(directory, "pairings.json"),
            "conversations": os.path.join(directory, "conversations.json"),
            "settings": os.path.join(directory, "settings.json"),
        }
        self.pairings: dict = self._load("pairings")
        self.conversations: dict = self._load("conversations")
        self.settings: dict = self._load("settings")

    def _load(self, name: str) -> dict:
        path = self._paths[name]
        if not os.path.isfile(path):
            return {}
        try:
            with open(path, "r", encoding="utf-8") as handle:
                value = json.load(handle)
            return value if isinstance(value, dict) else {}
        except (OSError, json.JSONDecodeError):
            return {}

    def _save(self, name: str) -> None:
        write_json(self._paths[name], getattr(self, name))

    # -------------------------------------------------------------- pairings

    def issue_token(self, device_name: str, ip: str, ttl_days: int) -> str:
        token = secrets.token_urlsafe(32)
        with self._lock:
            self.pairings[token] = {
                "name": device_name or "iPhone",
                "ip": ip,
                "created": time.time(),
                "last_used": None,
                "expires": time.time() + ttl_days * 86400,
            }
            self._save("pairings")
        return token

    def check_token(self, token: str) -> bool:
        with self._lock:
            entry = self.pairings.get(token)
            if entry is None:
                return False
            if entry.get("expires") and entry["expires"] < time.time():
                del self.pairings[token]
                self._save("pairings")
                return False
            entry["last_used"] = time.time()
            self._save("pairings")
            return True

    def list_devices(self) -> list:
        with self._lock:
            return [{"token": k, **v} for k, v in self.pairings.items()]

    # --------------------------------------------------------- conversations

    def create_conversation(self, title: str = "New chat") -> dict:
        conv = {"id": str(uuid.uuid4()), "title": title,
                "created": time.time(), "updated": time.time()}
        with self._lock:
            self.conversations[conv["id"]] = conv
            self._save("conversations")
        return conv

    def rename_conversation(self, conv_id: str, title: str) -> bool:
        with self._lock:
            conv = self.conversations.get(conv_id)
            if conv is None:
                return False
            conv["title"] = title
            conv["updated"] = time.time()
            self._save("conversations")
            return True

    def delete_conversation(self, conv_id: str) -> bool:
        with self._lock:
            if conv_id not in self.conversations:
                return False
            del self.conversations[conv_id]
            self._save("conversations")
        path = self._messages_path(conv_id)
        if os.path.isfile(path):
            os.remove(path)
        return True

    def _messages_path(self, conv_id: str) -> str:
        return os.path.join(self.dir, "messages_%s.json" % conv_id)

    def messages(self, conv_id: str) -> list:
        path = self._messages_path(conv_id)
        if not os.path.isfile(path):
            return []
        try:
            with open(path, "r", encoding="utf-8") as handle:
                value = json.load(handle)
            return value if isinstance(value, list) else []
        except (OSError, json.JSONDecodeError):
            return []

    def save_message(self, conv_id: str, message: dict) -> str:
        message.setdefault("id", str(uuid.uuid4()))
        with self._lock:
            items = self.messages(conv_id)
            items.append(message)
            write_json(self._messages_path(conv_id), items)
            self.touch_conversation(conv_id)
        return message["id"]

    def touch_conversation(self, conv_id: str) -> None:
        with self._lock:
            conv = self.conversations.get(conv_id)
            if conv:
                conv["updated"] = time.time()
                self._save("conversations")

    def set_message_stats(self, conv_id: str, message_id: str,
                          stats: dict, content: str, model: str) -> None:
        path = self._messages_path(conv_id)
        with self._lock:
            items = self.messages(conv_id)
            for item in items:
                if item.get("id") == message_id:
                    item["stats"] = stats
                    item["content"] = content
                    item["model"] = model
                    break
            write_json(path, items)

    def list_conversations(self) -> list:
        with self._lock:
            return sorted(self.conversations.values(),
                          key=lambda c: c.get("updated", 0), reverse=True)

    # -------------------------------------------------------------- settings

    def set_setting(self, key: str, value) -> None:
        with self._lock:
            self.settings[key] = value
            self._save("settings")

    def get_setting(self, key: str, default=None):
        with self._lock:
            return self.settings.get(key, default)