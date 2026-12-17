"""Conversation sync: data/conversations/<id>.json objects with tombstones."""

from __future__ import annotations

import json
import os
import threading
import time

from .filesapi import MAX_BODY_BYTES
from .store import sanitize_conv_id


def write_json_atomic(path: str, value) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False)
    os.replace(tmp, path)


class ConversationStore:
    """Full conversation objects from the app, stored one file each."""

    def __init__(self, data_dir: str) -> None:
        self.dir = os.path.join(data_dir, "conversations")
        os.makedirs(self.dir, exist_ok=True)
        self._lock = threading.RLock()

    def _path(self, conv_id: str) -> str:
        # ids are uuid4 strings from the app; keep them filename-safe
        # (letters, digits, dash, underscore, max 64 - M11)
        return os.path.join(self.dir, sanitize_conv_id(conv_id) + ".json")

    def list_since(self, since: float) -> list:
        with self._lock:
            items = []
            try:
                names = os.listdir(self.dir)
            except OSError:
                return items
            for name in names:
                if not name.endswith(".json"):
                    continue
                obj = self._read(os.path.join(self.dir, name))
                if obj is None:
                    continue
                updated = float(obj.get("updated_at") or 0)
                if since is not None and updated < float(since):
                    continue
                items.append({"id": obj.get("id"),
                              "title": obj.get("title") or "New chat",
                              "updated_at": updated,
                              "deleted": bool(obj.get("deleted")),
                              "pinned": bool(obj.get("pinned"))})
            items.sort(key=lambda i: i["updated_at"], reverse=True)
            return items

    def get(self, conv_id: str) -> dict | None:
        with self._lock:
            path = self._path(conv_id)
            if not os.path.isfile(path):
                return None
            return self._read(path)

    def put(self, obj: dict) -> dict:
        """Store a full object. Returns the stored object (conflict) or None."""
        conv_id = obj.get("id")
        with self._lock:
            path = self._path(conv_id)
            stored = self._read(path) if os.path.isfile(path) else None
            incoming = float(obj.get("updated_at") or 0)
            if stored is not None and float(stored.get("updated_at") or 0) > incoming:
                return stored
            obj.setdefault("id", conv_id)
            obj.setdefault("updated_at", time.time())
            write_json_atomic(path, obj)
            return None

    def delete(self, conv_id: str) -> dict:
        tombstone = {"id": conv_id, "deleted": True, "updated_at": time.time(),
                     "title": "New chat", "pinned": False}
        with self._lock:
            stored = self._read(self._path(conv_id)) if os.path.isfile(
                self._path(conv_id)) else None
            if stored is not None and float(stored.get("updated_at") or 0) >= tombstone["updated_at"]:
                write_json_atomic(self._path(conv_id), stored)
                return stored
            write_json_atomic(self._path(conv_id), tombstone)
            return None

    def set_pinned(self, conv_id: str, pinned: bool) -> dict | None:
        with self._lock:
            obj = self.get(conv_id)
            if obj is None:
                return None
            obj["pinned"] = bool(pinned)
            obj["updated_at"] = time.time()
            write_json_atomic(self._path(conv_id), obj)
            return obj

    def _read(self, path: str) -> dict | None:
        try:
            with open(path, "r", encoding="utf-8") as handle:
                value = json.load(handle)
            return value if isinstance(value, dict) else None
        except (OSError, json.JSONDecodeError):
            return None