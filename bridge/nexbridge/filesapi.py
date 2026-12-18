"""Files API: roots, listing, reading, writing with path-safety rules."""

from __future__ import annotations

import os
import time

HIDDEN = {".git", "node_modules", "__pycache__", "build", "DerivedData",
          ".DS_Store", ".next", "dist"}

LANGUAGES = {
    "py": "python", "swift": "swift", "js": "javascript", "ts": "typescript",
    "tsx": "typescript", "jsx": "javascript", "json": "json", "html": "html",
    "css": "css", "md": "markdown", "sh": "shell", "bat": "batch",
    "ps1": "powershell", "c": "c", "cpp": "cpp", "h": "c", "cs": "csharp",
    "java": "java", "kt": "kotlin", "go": "go", "rs": "rust", "yml": "yaml",
    "yaml": "yaml", "toml": "toml", "xml": "xml", "sql": "sql", "txt": "text",
}

MAX_BODY_BYTES = 25 * 1024 * 1024   # chat jobs with images

# Blocked in list, read and write (M11): secrets by exact file name.
SECRET_EXACT={"config.json", "pairings.json"}


def _norm_name(part: str) -> str:
    """Lower-case a path part and strip NTFS ADS + trailing dots/spaces so
    'CONFIG.JSON.', 'config.json::$DATA' and 'config.json' all match."""
    low = part.lower()
    if "::" in low:
        low = low.split("::", 1)[0]
    return low.rstrip(". ")


def is_secret(rel: str) -> bool:
    """True when a relative path is a secret: .env*, config.json,
    pairings.json, anything under bridge/data or .git, *.pem, *.key, id_rsa*."""
    parts = [p for p in (rel or "").replace("\\", "/").split("/")
             if p not in ("", ".")]
    for i, part in enumerate(parts):
        low = _norm_name(part)
        if low == ".git":  # config, hooks, anything holding credentials
            return True
        if low == "bridge" and i + 1 < len(parts) \
                and _norm_name(parts[i + 1]) == "data":
            return True
        if i == len(parts) - 1:  # only the final component is a file name
            if (low.startswith(".env") or low in SECRET_EXACT
                    or low.endswith(".pem") or low.endswith(".key")
                    or low.startswith("id_rsa")):
                return True
    return False


def language_of(path: str) -> str:
    ext = os.path.splitext(path)[1].lstrip(".").lower()
    return LANGUAGES.get(ext, "")


def resolve_root(cfg: dict, name: str) -> str | None:
    for root in cfg.get("roots") or []:
        if isinstance(root, dict) and root.get("name") == name:
            path = root.get("path")
            return path if isinstance(path, str) and os.path.isdir(path) else None
    return None


def safe_join(root: str, rel: str) -> str | None:
    """Join rel inside root, or None when unsafe. Rejects absolute paths,
    drive letters, `..` parts, NUL; realpath must stay inside root."""
    rel = (rel or "").strip()
    if not rel or "\x00" in rel:
        return None
    if rel.startswith(("/", "\\")):
        return None
    if len(rel) > 1 and rel[1] == ":":   # C: on Windows
        return None
    parts = rel.replace("\\", "/").split("/")
    cleaned = []
    for part in parts:
        if part == "..":
            return None
        if "::" in part:  # NTFS alternate data stream: file.txt::$DATA
            part = part.split("::", 1)[0]
        if part:
            cleaned.append(part)
    if not cleaned:
        return None
    real_root = os.path.realpath(root)
    candidate = os.path.realpath(os.path.join(real_root, *cleaned))
    try:
        common = os.path.commonpath([real_root, candidate])
    except ValueError:
        return None
    if common != real_root:
        return None
    return candidate


def list_dir(root: str, rel: str) -> list:
    target = root if not rel else os.path.join(root, rel)
    entries = []
    try:
        names = os.listdir(target)
    except OSError:
        return entries
    for name in names:
        if name in HIDDEN:
            continue
        full = os.path.join(target, name)
        try:
            is_dir = os.path.isdir(full)
            stat = os.stat(full)
        except OSError:
            continue
        entries.append({"name": name, "dir": is_dir,
                        "size": None if is_dir else stat.st_size,
                        "modified": stat.st_mtime})
    entries.sort(key=lambda e: (not e["dir"], e["name"].lower()))
    return entries


def search_files(root: str, query: str, limit: int = 50) -> list:
    """Recursive quick-open search (M16 A4): case-insensitive substring
    match on root-relative paths. Files only; hidden dirs (HIDDEN) and
    secret files are skipped; results are walk-sorted and capped."""
    needle = (query or "").strip().lower()
    results = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in HIDDEN)
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace("\\", "/")
            if needle and needle not in rel.lower():
                continue
            if is_secret(rel):
                continue
            try:
                stat = os.stat(full)
            except OSError:
                continue
            results.append({"name": name, "path": rel,
                            "size": stat.st_size, "modified": stat.st_mtime})
            if len(results) >= limit:
                return results
    return results


def read_text(path: str, max_bytes: int) -> dict:
    stat = os.stat(path)
    size = stat.st_size
    truncated = False
    with open(path, "rb") as handle:
        head = handle.read(8192)
        if b"\x00" in head:
            return {"binary": True, "content": "", "size": size,
                    "modified": stat.st_mtime, "language": language_of(path),
                    "truncated": False}
        if size > max_bytes:
            # Cap TOTAL content at max_bytes (head already holds 8192 bytes).
            data = head + handle.read(max(0, max_bytes - len(head)))
            truncated = True
        else:
            handle.seek(0)
            data = handle.read()
    return {"binary": False, "content": data.decode("utf-8", errors="replace"),
            "size": size, "modified": stat.st_mtime,
            "language": language_of(path), "truncated": truncated}


def write_text(path: str, content: str, expected_modified, force: bool = False) -> dict:
    if not force and os.path.isfile(path):
        modified = os.stat(path).st_mtime
        if expected_modified is None or abs(modified - float(expected_modified)) > 1e-3:
            return {"ok": False, "error": "conflict", "modified": modified}
    elif not force and expected_modified is not None:
        return {"ok": False, "error": "conflict", "modified": None}
    data = content.encode("utf-8")
    tmp = path + ".tmp"
    with open(tmp, "wb") as handle:
        handle.write(data)
    os.replace(tmp, path)
    return {"ok": True, "error": None, "modified": os.stat(path).st_mtime}