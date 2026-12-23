"""Pictures in chat questions (4.6).

The phone uploads a picture into the folder of the chat and only names it in
the question: {"type": "image_url", "image_url": {"url": "chat-file:a.jpg"}}.
The bridge puts the picture itself in just before the model is asked, as the
data URI that every OpenAI-compatible server takes. So a question stays small
on the way, and the same chat works on every device.
"""

from __future__ import annotations

import base64
import os

from .chatfiles import FileProblem, Workspace

SCHEME = "chat-file:"
_MAX_PICTURES = 8                       # servers refuse more in one request
_MAX_BYTES = 20 * 1024 * 1024
_TYPES = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
          ".webp": "image/webp"}


def _data_uri(workspace: Workspace, name: str) -> str | None:
    kind = _TYPES.get(os.path.splitext(name)[1].lower())
    if kind is None:
        return None
    try:
        path = workspace.locate(name)
        if os.path.getsize(path) > _MAX_BYTES:
            return None
        with open(path, "rb") as handle:
            data = handle.read()
    except (OSError, FileProblem):
        return None
    return "data:%s;base64,%s" % (kind, base64.b64encode(data).decode("ascii"))


def put_in(messages: list, workspace) -> tuple[list, int]:
    """(messages with the real pictures, how many). ``workspace`` is called
    only when there is a picture. The newest pictures win; one that is gone
    or too many is named in words, so the model knows about it."""
    left = _MAX_PICTURES
    used = 0
    result = []
    for message in reversed(messages):
        content = message.get("content") if isinstance(message, dict) else None
        if not isinstance(content, list):
            result.append(message)
            continue
        parts = []
        for part in content:
            url = str(((part.get("image_url") or {}) if isinstance(part, dict)
                       else {}).get("url") or "")
            if not url.startswith(SCHEME):
                parts.append(part)
                continue
            name = url[len(SCHEME):]
            data = _data_uri(workspace(), name) if left > 0 else None
            if data is None:
                parts.append({"type": "text", "text":
                              "(The picture %s is not shown any more.)" % name})
                continue
            left -= 1
            used += 1
            parts.append({"type": "image_url", "image_url": {"url": data}})
        if all(isinstance(p, dict) and p.get("type") == "text" for p in parts):
            # Plain text again: a server without vision takes only that.
            parts = "\n\n".join(str(p.get("text") or "") for p in parts)
        result.append(dict(message, content=parts))
    result.reverse()
    return result, used
