"""The app's chats, so every paired device shows the same ones (4.2).

The devices own the chats; the bridge keeps a copy of each and compares
times. One request does everything: it takes deletions and changed chats,
then answers what the device is missing and what the bridge is missing.
Nothing is ever overwritten that the sender had not seen: such a chat comes
back as a conflict, and the app merges it.
"""

from __future__ import annotations

import json
import os
import re
import threading
import time

from .insights import _read, _write

_ID_RE = re.compile(r"[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}")
_EPS = 0.01                     # clocks travel as JSON numbers
_ANSWER_BYTES = 6 * 1024 * 1024
_MAX_CHATS = 5000


def _time(value) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value) if 0 < value < 1e11 else None


class ChatStore:
    def __init__(self, folder: str, on_delete=None) -> None:
        self._folder = folder
        self._on_delete = on_delete     # callable(chat id)
        self._index_path = os.path.join(folder, "index.json")
        self._lock = threading.Lock()
        # id -> {"updated": float, "deleted": bool}
        self._index: dict = {
            key: value for key, value in _read(self._index_path, {}).items()
            if _ID_RE.fullmatch(key) and isinstance(value, dict)
            and _time(value.get("updated"))}

    def _file(self, chat_id: str) -> str:
        return os.path.join(self._folder, chat_id + ".json")

    def _record(self, chat_id: str) -> dict | None:
        entry = self._index[chat_id]
        record = {"id": chat_id, "updated": entry["updated"],
                  "deleted": bool(entry.get("deleted"))}
        if not record["deleted"]:
            record["chat"] = _read(self._file(chat_id), {})
            if not record["chat"]:
                return None     # the file is gone: ask for it again
        return record

    def _delete(self, chat_id: str, when: float) -> bool:
        entry = self._index.get(chat_id)
        if entry is None or entry.get("deleted") \
                or entry["updated"] > when + _EPS:
            return False
        self._index[chat_id] = {"updated": when, "deleted": True}
        try:
            os.remove(self._file(chat_id))
        except OSError:
            pass
        if self._on_delete is not None:
            self._on_delete(chat_id)
        return True

    def sync(self, body: dict) -> dict:
        def times(key: str) -> dict:
            raw = body.get(key)
            return {str(k).upper(): _time(v)
                    for k, v in (raw if isinstance(raw, dict) else {}).items()
                    if _ID_RE.fullmatch(str(k).upper()) and _time(v)}

        have, deleted = times("have"), times("deleted")
        skip = {str(i).upper() for i in body.get("skip") or []}
        newer, wanted, conflicts = [], [], []
        more = False
        with self._lock:
            os.makedirs(self._folder, exist_ok=True)
            changed = False
            for chat_id, when in deleted.items():
                changed = self._delete(chat_id, when) or changed
            for item in body.get("put") or []:
                if not isinstance(item, dict):
                    continue
                chat_id = str(item.get("id") or "").upper()
                when = _time(item.get("updated"))
                chat = item.get("chat")
                if not _ID_RE.fullmatch(chat_id) or when is None \
                        or not isinstance(chat, dict) or not chat:
                    raise ValueError("a chat without an id, time or content")
                entry = self._index.get(chat_id)
                if entry is None and len(self._index) >= _MAX_CHATS:
                    raise ValueError("more than %d chats" % _MAX_CHATS)
                if entry is not None:
                    if entry.get("deleted"):
                        if entry["updated"] >= when:
                            continue
                    elif abs(entry["updated"] - when) > _EPS and \
                            entry["updated"] > (_time(item.get("base"))
                                                or 0.0) + _EPS:
                        record = self._record(chat_id)
                        if record is not None:
                            conflicts.append(record)
                            continue
                _write(self._file(chat_id), chat)
                self._index[chat_id] = {"updated": when, "deleted": False}
                changed = True
                if chat_id in have:
                    have[chat_id] = max(have[chat_id] or 0, when)
            if changed:
                _write(self._index_path, self._index)

            answered = {c["id"] for c in conflicts}
            size = 0
            for chat_id in sorted(
                    self._index, reverse=True,
                    key=lambda i: self._index[i]["updated"]):
                entry = self._index[chat_id]
                mine = have.get(chat_id)
                if chat_id in skip or chat_id in answered:
                    continue
                if mine is None and entry.get("deleted"):
                    continue
                if mine is not None and mine >= entry["updated"] - _EPS:
                    if mine > entry["updated"] + _EPS or (
                            not entry.get("deleted")
                            and not os.path.isfile(self._file(chat_id))):
                        wanted.append(chat_id)
                    continue
                if size > _ANSWER_BYTES:
                    more = True
                    break
                record = self._record(chat_id)
                if record is None:
                    if mine is not None:
                        wanted.append(chat_id)
                    continue
                size += len(json.dumps(record))
                newer.append(record)
            wanted += [i for i in have
                       if i not in self._index and i not in skip]
        return {"t": time.time(), "newer": newer, "wanted": wanted,
                "conflicts": conflicts, "more": more}


class SharedSettings:
    """App settings that are the same on every device: each value with the
    time it was changed, and the later change wins."""

    def __init__(self, path: str) -> None:
        self._path = path
        self._lock = threading.Lock()
        self._values: dict = _read(path, {})

    def sync(self, body: dict) -> dict:
        sent = body.get("values")
        with self._lock:
            changed = False
            for key, item in (sent if isinstance(sent, dict) else {}).items():
                when = _time(item.get("t")) if isinstance(item, dict) else None
                if when is None or not re.fullmatch(r"[A-Za-z.]{1,60}", key) \
                        or "v" not in item \
                        or len(json.dumps(item["v"])) > 50_000 \
                        or (key not in self._values
                            and len(self._values) >= 100):
                    continue
                known = self._values.get(key) or {}
                if when > (_time(known.get("t")) or 0.0) + _EPS:
                    self._values[key] = {"v": item["v"], "t": when}
                    changed = True
            if changed:
                _write(self._path, self._values)
            return {"values": dict(self._values)}
