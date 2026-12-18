"""Surgical config.json edits for the ops scripts (M17 item 6).

start-bridge.ps1 fixes ONLY the "engine" key; doctor.ps1 fills "public_url".
Everything else in the file survives the round-trip (json preserves key
order), and the write matches config.save(): atomic tmp + replace, indent 2,
UTF-8 without a byte-order mark.

    python -m nexbridge.fixconfig engine <config.json>
    python -m nexbridge.fixconfig public-url <config.json> <url>

Both print one word: fixed / unchanged / no-file.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import urllib.request

DEFAULT_LM_URL = "http://127.0.0.1:1234"
DEFAULT_LLAMA_URL = "http://127.0.0.1:8080/v1"


def _default_probe(url: str, timeout: float = 2.0) -> bool:
    """GET url; True when it answers. Used for the engine-fix rule."""
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return 200 <= resp.status < 400
    except Exception:
        return False


def _lm_probe_url(cfg: dict) -> str:
    """Same probe URL as LMStudio.reachable()."""
    return str(cfg.get("lmstudio_url") or DEFAULT_LM_URL).rstrip("/") + "/v1/models"


def _llama_probe_url(cfg: dict) -> str:
    """Same probe URL as LlamaCppEngine.reachable() (health lives at the root)."""
    url = str(cfg.get("llamacpp_url") or DEFAULT_LLAMA_URL).rstrip("/")
    if url.endswith("/v1"):
        url = url[:-3]
    return url + "/health"


def _read(path: str) -> dict | None:
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def _write(path: str, cfg: dict) -> None:
    directory = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=directory, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(cfg, handle, indent=2, ensure_ascii=False)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def fix_engine(path: str, probe=_default_probe) -> str:
    """Fix ONLY the "engine" key. Returns "fixed" / "unchanged" / "no-file".

    Rule (M17): the key is missing, or it says "lmstudio" while LM Studio is
    unreachable and llama-server answers. Everything else stays untouched.
    """
    cfg = _read(path)
    if cfg is None:
        return "no-file"
    engine = str(cfg.get("engine") or "").strip().lower()
    if engine not in ("", "lmstudio"):
        return "unchanged"  # "llamacpp" or a value we do not recognize
    if engine == "lmstudio":
        if probe(_lm_probe_url(cfg)) or not probe(_llama_probe_url(cfg)):
            return "unchanged"  # LM Studio is fine, or nothing answers
    cfg["engine"] = "llamacpp"
    _write(path, cfg)
    return "fixed"


def set_public_url(path: str, url: str) -> str:
    """Fill "public_url" when empty. Returns "fixed" / "unchanged" / "no-file"."""
    cfg = _read(path)
    if cfg is None:
        return "no-file"
    if str(cfg.get("public_url") or "").strip() == url.strip():
        return "unchanged"
    cfg["public_url"] = url.strip()
    _write(path, cfg)
    return "fixed"


def main(argv: list[str]) -> int:
    if len(argv) == 3 and argv[1] == "engine":
        print(fix_engine(argv[2]))
        return 0
    if len(argv) == 4 and argv[1] == "public-url":
        print(set_public_url(argv[2], argv[3]))
        return 0
    sys.stderr.write(
        "usage: python -m nexbridge.fixconfig engine <config.json>\n"
        "       python -m nexbridge.fixconfig public-url <config.json> <url>\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))