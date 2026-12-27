"""JSON persistence: pairings, conversations, messages, settings.

Data dir: %APPDATA%\\NexAIHub (override with env NEX_DATA_DIR). All writes go
through a temp file + os.replace so a crash never truncates data.json.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import secrets
import tempfile
import threading
import time
import uuid

_PAIRINGS_SAVE_INTERVAL_S = 300.0  # throttle last_used writes (M11)
_TOKEN_DAYS = 365          # after the last use
_HASHED_KEY = re.compile("[0-9a-f]{64}")


def sanitize_conv_id(conv_id) -> str:
    """Filename-safe conversation id: letters, digits, dash, underscore,
    max 64 characters (M11)."""
    cleaned = "".join(ch for ch in str(conv_id) if ch.isalnum() or ch in "-_")
    return cleaned[:64] or "conv"


def _token_hash(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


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
        self._migrate_plaintext_tokens()
        self._last_pairings_save = time.time()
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

    def _migrate_plaintext_tokens(self) -> None:
        """Re-key old plaintext tokens to SHA-256 hashes (M11)."""
        migrated = False
        for key in list(self.pairings):
            if _HASHED_KEY.fullmatch(key):
                continue
            self.pairings[_token_hash(key)] = self.pairings.pop(key)
            migrated = True
        if migrated:
            self._save("pairings")

    def issue_token(self, device_name: str, ip: str, ttl_days: int) -> str:
        token = secrets.token_urlsafe(32)
        with self._lock:
            self.pairings[_token_hash(token)] = {
                "name": device_name or "iPhone",
                "ip": ip,
                "created": time.time(),
                "last_used": None,
                "expires": time.time() + ttl_days * 86400,
            }
            self._save("pairings")
            self._last_pairings_save = time.time()
        return token  # the only place the plaintext token exists

    def check_token(self, token: str) -> bool:
        want = _token_hash(token)
        with self._lock:
            match = None
            for key in self.pairings:
                # Constant-time comparison against every stored hash with no
                # early exit, so timing does not leak the entry position.
                if hmac.compare_digest(key, want):
                    match = key
            if match is None:
                return False
            entry = self.pairings[match]
            if entry.get("expires") and entry["expires"] < time.time():
                del self.pairings[match]
                self._save("pairings")
                self._last_pairings_save = time.time()
                return False
            now = time.time()
            entry["last_used"] = now
            if entry.get("expires") \
                    and entry["expires"] < now + (_TOKEN_DAYS - 1) * 86400:
                # A device in use never has to pair again. Written at once,
                # and at most once a day.
                entry["expires"] = now + _TOKEN_DAYS * 86400
                self._save("pairings")
                self._last_pairings_save = now
            else:
                self._save_pairings_throttled()
            return True

    def _save_pairings_throttled(self) -> None:
        """last_used is written at most every few minutes (M11);
        flush_pairings() covers issue, expiry and shutdown."""
        now = time.time()
        if now - self._last_pairings_save < _PAIRINGS_SAVE_INTERVAL_S:
            return
        self._save("pairings")
        self._last_pairings_save = now

    def flush_pairings(self) -> None:
        with self._lock:
            self._save("pairings")
            self._last_pairings_save = time.time()

    def list_devices(self) -> list:
        with self._lock:
            return [{"token": k, **v} for k, v in self.pairings.items()]

    def delete_by_hash_prefix(self, prefix: str) -> str | None:
        """M21 phase 3 (security page): remove the pairing whose token
        hash starts with ``prefix`` (the app addresses devices by a
        12-char hash prefix — the full hash never leaves the laptop).
        Returns the device name, None when nothing matched."""
        prefix = str(prefix or "").strip()
        if not prefix:
            return None
        with self._lock:
            matches = [k for k in self.pairings if k.startswith(prefix)]
            if len(matches) != 1:
                return None
            name = str(self.pairings[matches[0]].get("name") or "")
            del self.pairings[matches[0]]
            self._save("pairings")
            return name

    def rotate_tokens(self, current_token: str) -> tuple[str, int]:
        """M21 phase 3 (security page): issue a fresh token for the
        calling device and drop every other pairing. Returns
        (new_token, removed_count). When the caller used the config
        token (not a pairing), nothing is kept and a fresh pairing is
        issued."""
        want = _token_hash(str(current_token or ""))
        with self._lock:
            kept = None
            for key in list(self.pairings):
                if hmac.compare_digest(key, want):
                    kept = key
                    break
            kept_name = (str(self.pairings[kept].get("name") or "iPhone")
                         if kept else "iPhone")
            removed = 0
            for key in list(self.pairings):
                if key != kept:
                    del self.pairings[key]
                    removed += 1
            if kept is not None:
                # The caller's OLD entry is replaced by the fresh token
                # issued below — rotation means the old token dies.
                del self.pairings[kept]
            self._save("pairings")
        if kept is None:
            return self.issue_token("iPhone", "", 365), removed
        return self.issue_token(kept_name, "", 365), removed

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
        return os.path.join(self.dir,
                            "messages_%s.json" % sanitize_conv_id(conv_id))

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