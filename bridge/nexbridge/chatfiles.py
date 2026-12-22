"""Files for the chat (4.3).

- Workspace: one folder per chat under data/chat-files. The model writes
  there, the phone uploads to it and downloads from it. Nothing else on the
  laptop can be reached through it.
- LaptopFolders: folders the owner opened for downloading. Read only, and
  files that usually hold passwords or keys are never handed out.
"""

from __future__ import annotations

import fnmatch
import mimetypes
import os
import re
import shutil
import threading
import zipfile
from xml.etree import ElementTree

CHAT_ID_RE = re.compile(r"[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")
PRIVATE = ".nex"                # scripts and drafts; never listed
MAX_FILE_BYTES = 500 * 1024 * 1024
MAX_FOLDER_BYTES = 2 * 1024 ** 3
_MAX_LISTED = 500
_TEXT_LIMIT = 400_000
_RESERVED = re.compile(r"(?i)(con|prn|aux|nul|com\d|lpt\d)(\..*)?")

_SECRET_NAMES = (
    ".env", ".env.*", "*.env", "*.pem", "*.key", "*.pfx", "*.p12", "*.kdbx",
    "*.ppk", "*.jks", "*.keystore", "*.mobileprovision", "id_rsa*",
    "id_dsa*", "id_ecdsa*", "id_ed25519*", "*.ovpn", ".netrc", "_netrc",
    ".git-credentials", ".npmrc", ".pypirc", "auth.json", "credentials*",
    "secrets*", "*token*.json", "*token*.txt", "*password*", "*passwort*",
    "wallet.dat", "login data", "cookies", "key4.db", "logins.json")
_SECRET_FOLDERS = {".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker",
                   ".gcloud", ".hermes", "appdata",
                   "$recycle.bin", "system volume information"}


class FileProblem(Exception):
    """Shown to the user or the model as it is."""


def clean_path(raw) -> str:
    """A relative path with forward slashes, or FileProblem."""
    text = str(raw or "").strip().replace("\\", "/")
    while text.startswith("./"):
        text = text[2:]
    parts = text.split("/")
    if not text or len(text) > 240 or text.startswith("/") or len(parts) > 8:
        raise FileProblem("use a short relative path like notes/plan.md")
    for part in parts:
        if part in ("", ".", "..") or part != part.strip() \
                or part.endswith(".") or _RESERVED.fullmatch(part) \
                or re.search(r'[<>:"|?*\x00-\x1f]', part):
            raise FileProblem("\"%s\" is not a usable file name" % part[:60])
    if parts[0].lower() == PRIVATE:
        raise FileProblem("that folder is reserved")
    return "/".join(parts)


def file_bytes(name: str, text: str) -> bytes:
    """A text as Windows expects it: cmd stumbles over Unix line ends, and
    Windows PowerShell reads umlauts wrong without the mark at the start.
    The app does the same for files it saves (FileFormat)."""
    ending = os.path.splitext(name)[1].lower()
    if ending in (".bat", ".cmd", ".ps1", ".psm1", ".psd1", ".reg", ".vbs"):
        text = text.lstrip("\ufeff").replace("\r\n", "\n").replace(
            "\n", "\r\n")
    if ending in (".ps1", ".psm1", ".psd1"):
        text = "\ufeff" + text
    return text.encode("utf-8")


def content_type(name: str) -> str:
    kind = mimetypes.guess_type(name)[0] or "application/octet-stream"
    if kind.startswith("text/") or kind in ("application/json",
                                            "application/javascript"):
        kind += "; charset=utf-8"
    return kind


class Workspace:
    """The folder of one chat."""

    def __init__(self, base: str, chat_id: str) -> None:
        if not CHAT_ID_RE.fullmatch(chat_id or ""):
            raise FileProblem("unknown chat")
        self.root = os.path.join(base, chat_id.upper())

    def make(self) -> None:
        os.makedirs(self.root, exist_ok=True)

    def locate(self, raw) -> str:
        """The absolute path, guaranteed to be inside the folder."""
        path = os.path.join(self.root, *clean_path(raw).split("/"))
        root = os.path.realpath(self.root)
        real = os.path.realpath(path)
        if os.path.commonpath([root, real]) != root:
            raise FileProblem("that file is outside this chat")
        return path

    def files(self) -> list[dict]:
        found = []
        for base, folders, names in os.walk(self.root):
            if base == self.root:
                folders[:] = [f for f in folders if f.lower() != PRIVATE]
            folders[:] = [f for f in folders if f != "__pycache__"
                          and not os.path.islink(os.path.join(base, f))]
            for name in names:
                full = os.path.join(base, name)
                try:
                    if os.path.islink(full):
                        continue
                    info = os.stat(full)
                except OSError:
                    continue
                found.append({
                    "path": os.path.relpath(full, self.root)
                    .replace("\\", "/"),
                    "size": info.st_size, "modified": info.st_mtime,
                    "stamp": info.st_mtime_ns})
        found.sort(key=lambda f: f["modified"], reverse=True)
        return found[:_MAX_LISTED]

    def public(self) -> list[dict]:
        return [{k: f[k] for k in ("path", "size", "modified")}
                for f in self.files()]

    def _check_room(self, extra: int) -> None:
        if extra > MAX_FILE_BYTES:
            raise FileProblem("a file can have 500 MB at most")
        if sum(f["size"] for f in self.files()) + extra > MAX_FOLDER_BYTES:
            raise FileProblem("the files of this chat are over 2 GB")

    def write_text(self, raw, text: str) -> str:
        data = file_bytes(clean_path(raw), text)
        self.make()
        path = self.locate(raw)
        self._check_room(len(data))
        if os.path.isdir(path):
            raise FileProblem("there is a folder with that name")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".part", "wb") as handle:
            handle.write(data)
        os.replace(path + ".part", path)
        return clean_path(raw)

    def receive(self, raw, stream, length: int) -> str:
        """An upload. An existing name gets a number: nothing is lost."""
        self.make()
        name = clean_path(raw)
        self._check_room(length)
        stem, ending = os.path.splitext(name)
        path, number = self.locate(name), 2
        while os.path.exists(path):
            name = "%s %d%s" % (stem, number, ending)
            path = self.locate(name)
            number += 1
        os.makedirs(os.path.dirname(path), exist_ok=True)
        left = length
        try:
            with open(path + ".part", "wb") as handle:
                while left > 0:
                    block = stream.read(min(left, 256 * 1024))
                    if not block:
                        raise FileProblem("the upload stopped halfway")
                    handle.write(block)
                    left -= len(block)
            os.replace(path + ".part", path)
        except BaseException:
            try:
                os.remove(path + ".part")
            except OSError:
                pass
            raise
        return name

    def remove(self, raw) -> None:
        try:
            os.remove(self.locate(raw))
        except FileNotFoundError:
            pass
        except OSError as exc:
            raise FileProblem("could not delete it: %s" % exc)

    def copy_from(self, other: "Workspace") -> None:
        """For a duplicated chat."""
        if os.path.isdir(other.root) and not os.path.exists(self.root):
            shutil.copytree(other.root, self.root, symlinks=True,
                            ignore=shutil.ignore_patterns(PRIVATE, "*.part"))

    def remove_all(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)

    def zip_all(self) -> str:
        """Everything in one archive, written next to the scripts."""
        folder = os.path.join(self.root, PRIVATE)
        os.makedirs(folder, exist_ok=True)
        target = os.path.join(folder, "all-files.zip")
        with zipfile.ZipFile(target + ".part", "w",
                             zipfile.ZIP_DEFLATED) as bundle:
            for item in self.files():
                bundle.write(self.locate(item["path"]), item["path"])
        os.replace(target + ".part", target)
        return target


# ------------------------------------------------------------- reading text

def _xml_texts(bundle: zipfile.ZipFile, name: str, paragraph: str,
               text: str) -> str:
    if bundle.getinfo(name).file_size > 60_000_000:
        raise FileProblem("the document is too large to read")
    lines = []
    root = ElementTree.fromstring(bundle.read(name))
    for block in root.iter(paragraph):
        lines.append("".join(t.text or "" for t in block.iter(text)))
    return "\n".join(lines)


def _sheet_text(bundle: zipfile.ZipFile) -> str:
    space = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
    shared: list[str] = []
    if "xl/sharedStrings.xml" in bundle.namelist():
        root = ElementTree.fromstring(bundle.read("xl/sharedStrings.xml"))
        shared = ["".join(t.text or "" for t in item.iter(space + "t"))
                  for item in root.iter(space + "si")]
    result = []
    for name in sorted(n for n in bundle.namelist()
                       if re.fullmatch(r"xl/worksheets/sheet\d+\.xml", n)):
        result.append("[%s]" % os.path.basename(name)[:-4])
        for row in ElementTree.fromstring(bundle.read(name)).iter(
                space + "row"):
            cells = []
            for cell in row.iter(space + "c"):
                value = cell.find(space + "v")
                text = value.text if value is not None else "".join(
                    t.text or "" for t in cell.iter(space + "t"))
                if cell.get("t") == "s" and text and text.isdigit() \
                        and int(text) < len(shared):
                    text = shared[int(text)]
                cells.append("%s=%s" % (cell.get("r") or "", text or ""))
            result.append(" | ".join(cells))
    return "\n".join(result)


def read_text(path: str, limit: int = _TEXT_LIMIT) -> str | None:
    """What a file says, for text and Office files. None: not readable."""
    ending = os.path.splitext(path)[1].lower()
    word = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
    draw = "{http://schemas.openxmlformats.org/drawingml/2006/main}"
    if ending in (".docx", ".xlsx", ".xlsm", ".pptx"):
        try:
            with zipfile.ZipFile(path) as bundle:
                if ending == ".docx":
                    text = _xml_texts(bundle, "word/document.xml",
                                      word + "p", word + "t")
                elif ending == ".pptx":
                    slides = [n for n in bundle.namelist() if re.fullmatch(
                        r"ppt/slides/slide\d+\.xml", n)]
                    slides.sort(key=lambda n: int(re.findall(r"\d+", n)[-1]))
                    text = "\n\n".join("[Slide %d]\n%s" % (
                        i + 1, _xml_texts(bundle, n, draw + "p", draw + "t"))
                        for i, n in enumerate(slides))
                else:
                    text = _sheet_text(bundle)
        except (OSError, KeyError, zipfile.BadZipFile,
                ElementTree.ParseError, FileProblem):
            return None
        return text[:limit]
    try:
        with open(path, "rb") as handle:
            data = handle.read(limit * 4)
    except OSError:
        return None
    if b"\x00" in data[:8000]:
        return None
    for encoding in ("utf-8-sig", "cp1252"):
        try:
            return data.decode(encoding)[:limit]
        except UnicodeDecodeError as exc:
            # A cut in the middle of the last character is fine.
            if encoding == "utf-8-sig" and exc.start > len(data) - 4:
                return data[:exc.start].decode("utf-8", "replace")[:limit]
    return None


# ------------------------------------------------------- folders to download

class LaptopFolders:
    def __init__(self, cfg: dict, save_cfg, own_folders: list[str]) -> None:
        self._cfg = cfg
        self._save = save_cfg
        self._own = [self._real(p) for p in own_folders]
        self._lock = threading.Lock()

    @staticmethod
    def _real(path: str) -> str:
        return os.path.normcase(os.path.realpath(path))

    def paths(self) -> list[str]:
        raw = self._cfg.get("download_folders")
        return [str(p) for p in raw if str(p).strip()] \
            if isinstance(raw, list) else []

    def public(self) -> dict:
        home = os.path.expanduser("~")
        guesses = [os.path.join(home, name) for name in
                   ("Documents\\Projects" if os.name == "nt"
                    else "Documents/Projects",
                    "Documents", "Downloads", "Desktop", "Pictures")]
        added = {self._real(p) for p in self.paths()}
        return {"folders": [{"id": i, "name": os.path.basename(
                                p.rstrip("\\/")) or p,
                             "path": p, "exists": os.path.isdir(p)}
                            for i, p in enumerate(self.paths())],
                "suggestions": [p for p in guesses if os.path.isdir(p)
                                and self._real(p) not in added]}

    def add(self, raw) -> dict:
        path = os.path.normpath(os.path.expanduser(str(raw or "").strip()
                                                   .strip('"')))
        if not os.path.isabs(path) or not os.path.isdir(path):
            raise FileProblem("there is no folder %s" % path[:200])
        real = self._real(path)
        if os.path.dirname(real) == real \
                or real == self._real(os.path.expanduser("~")):
            raise FileProblem("choose a folder inside it, not the whole "
                              "drive or your user folder")
        if self._is_secret(real):
            raise FileProblem("that folder holds passwords or keys")
        with self._lock:
            if real not in {self._real(p) for p in self.paths()}:
                self._cfg["download_folders"] = self.paths() + [path]
                self._save()
        return self.public()

    def remove(self, raw) -> dict:
        with self._lock:
            self._cfg["download_folders"] = [
                p for p in self.paths() if p != str(raw)]
            self._save()
        return self.public()

    def _is_secret(self, real: str) -> bool:
        if any(real == own or real.startswith(own + os.sep)
               for own in self._own):
            return True
        parts = [p.lower() for p in re.split(r"[\\/]", real) if p]
        return any(p in _SECRET_FOLDERS for p in parts) or bool(parts) and any(
            fnmatch.fnmatch(parts[-1], pattern) for pattern in _SECRET_NAMES)

    def locate(self, folder, raw) -> str:
        paths = self.paths()
        try:
            root = paths[int(folder)]
        except (TypeError, ValueError, IndexError):
            raise FileProblem("that folder is no longer shared")
        relative = str(raw or "").replace("\\", "/").strip("/")
        if any(p in ("..", ".") or ":" in p for p in relative.split("/")):
            raise FileProblem("not allowed")
        base = self._real(root)
        path = os.path.join(root, *relative.split("/")) if relative else root
        real = self._real(path)
        if real != base and not real.startswith(base.rstrip(os.sep) + os.sep):
            raise FileProblem("that is outside the shared folder")
        if self._is_secret(real):
            raise FileProblem("this file may hold passwords or keys, so it "
                              "stays on the laptop")
        return path

    def list(self, folder, raw) -> dict:
        path = self.locate(folder, raw)
        entries = []
        try:
            with os.scandir(path) as found:
                for item in found:
                    try:
                        if self._is_secret(self._real(item.path)):
                            continue
                        self.locate(folder, os.path.relpath(
                            item.path, self.paths()[int(folder)]))
                        info = item.stat()
                        is_folder = item.is_dir()
                    except (OSError, FileProblem, ValueError):
                        continue
                    entries.append({"name": item.name, "folder": is_folder,
                                    "size": None if is_folder
                                    else info.st_size,
                                    "modified": info.st_mtime})
        except OSError as exc:
            raise FileProblem("could not open it: %s" % exc.strerror)
        entries.sort(key=lambda e: (not e["folder"], e["name"].lower()))
        return {"entries": entries[:2000], "more": len(entries) > 2000}


