"""What the model may do in a chat: make, change and read files (4.3).

Text files are written directly into the chat's folder. Everything else
(Word, Excel, PDF, pictures, ZIP ...) is made by a Python script. A script
can do anything the owner can, so each one is shown on the phone and only
runs after a tap there. Scripts use their own Python environment, so nothing
is installed system-wide.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import threading
import time

from .chatfiles import (PRIVATE, FileProblem, Workspace, clean_path,
                        read_text)
from .commands import _decode, _kill_tree

PACKAGES = ("python-docx", "openpyxl", "python-pptx", "reportlab", "pypdf",
            "pillow", "matplotlib")
_SCRIPT_TIMEOUT_S = 180.0
_READ_CHARS = 40_000
_OUTPUT_CHARS = 8_000
_OUTPUT_BYTES = 20 * 1024 * 1024    # what a script may print at most
_CREATE_NO_WINDOW = 0x08000000


def _tool(name: str, description: str, required: list[str],
          **properties) -> dict:
    return {"type": "function", "function": {
        "name": name, "description": description,
        "parameters": {"type": "object", "required": required,
                       "properties": {k: {"type": "string", "description": v}
                                      for k, v in properties.items()}}}}


WRITE = _tool("write_file", "Create or replace one text file (code, HTML, "
              "CSV, Markdown, JSON, SVG, ...).", ["path", "content"],
              path="File name, e.g. index.html",
              content="The complete content of the file")
EDIT = _tool("edit_file", "Change part of an existing text file.",
             ["path", "find", "replace"], path="File name",
             find="Exact text to replace. It must occur exactly once.",
             replace="The new text")
READ = _tool("read_file", "Read a text, Word, Excel, PowerPoint or PDF file "
             "of this chat.", ["path"], path="File name")
RUN = _tool("run_python", "Run a Python script in the folder of this chat, "
            "to make or change files that are not plain text (.docx, .xlsx, "
            ".pptx, .pdf, .png, .zip, ...). The user has to approve it.",
            ["title", "code"],
            title="What the script does, in a few words the user understands",
            code="The complete script. Save results with relative file names.")

_GUIDE = """You can give the user real files. When they ask for a file, or \
for something that is naturally a file, make it with the tools instead of \
only printing it. Every file you make appears in the chat as a card they can \
open and save, so don't repeat its content and don't write links or paths. \
Finish with one or two sentences.
- Text files of any kind: write_file. Change them with edit_file."""
_GUIDE_RUN = """
- Any other type: run_python. Installed: python-docx, openpyxl, python-pptx, \
reportlab, pypdf, Pillow, matplotlib and the standard library. Use one \
complete script per task, relative file names and no input(). If it fails, \
fix it and run it again."""
_GUIDE_NO_RUN = """
- You can't make other types here, because running scripts is switched off \
on the laptop. Say so if the user asks for one."""


class ScriptPython:
    """The separate Python environment for scripts."""

    def __init__(self, folder: str, override: str | None = None) -> None:
        self._folder = folder
        self._override = override
        self._lock = threading.Lock()

    @property
    def exe(self) -> str:
        if self._override:
            return self._override
        return os.path.join(self._folder, *(
            ("Scripts", "python.exe") if os.name == "nt"
            else ("bin", "python")))

    def _marker(self) -> str:
        return os.path.join(self._folder, "nex-ready.json")

    def ready(self) -> bool:
        if self._override:
            return True
        try:
            with open(self._marker(), "r", encoding="utf-8") as handle:
                return json.load(handle) == list(PACKAGES) \
                    and os.path.isfile(self.exe)
        except (OSError, ValueError):
            return False

    def prepare(self, say, should_stop) -> None:
        """Create it on first use. FileProblem says what went wrong."""
        with self._lock:
            if self.ready():
                return
            say("Getting ready, only needed once")
            if not os.path.isfile(self.exe):
                self._call([sys.executable, "-m", "venv", self._folder],
                           "create the Python environment", should_stop)
            for number, package in enumerate(PACKAGES):
                say("Getting ready, only needed once: %s (%d of %d)"
                    % (package, number + 1, len(PACKAGES)))
                self._call([self.exe, "-m", "pip", "install",
                            "--disable-pip-version-check", "--no-input",
                            package], "install %s" % package, should_stop)
            with open(self._marker(), "w", encoding="utf-8") as handle:
                json.dump(list(PACKAGES), handle)

    @staticmethod
    def _call(argv: list[str], what: str, should_stop) -> None:
        code, output = run(argv, None, 900.0, should_stop)
        if code != 0:
            raise FileProblem("could not %s: %s"
                              % (what, output.strip()[-300:] or "stopped"))


def run(argv: list[str], cwd: str | None, timeout: float,
        should_stop) -> tuple[int | None, str]:
    """Output and exit code; None when it was stopped or took too long."""
    import tempfile
    env = {k: v for k, v in os.environ.items()
           if not any(word in k.upper() for word in
                      ("TOKEN", "SECRET", "PASSWORD", "API_KEY"))}
    env.update(PYTHONUTF8="1", PYTHONIOENCODING="utf-8", MPLBACKEND="Agg",
               PYTHONDONTWRITEBYTECODE="1")
    kwargs: dict = {"cwd": cwd, "env": env, "stdin": subprocess.DEVNULL,
                    "stderr": subprocess.STDOUT}
    if os.name == "nt":
        kwargs["creationflags"] = _CREATE_NO_WINDOW
    else:
        kwargs["start_new_session"] = True
    with tempfile.TemporaryFile() as out:
        try:
            proc = subprocess.Popen(argv, stdout=out, **kwargs)
        except OSError as exc:
            return 1, str(exc)
        end = time.monotonic() + timeout
        note = ""
        while proc.poll() is None:
            too_much = os.fstat(out.fileno()).st_size > _OUTPUT_BYTES
            if should_stop() or too_much or time.monotonic() > end:
                note = "\n(stopped by the user)" if should_stop() else \
                    "\n(stopped: it printed too much)" if too_much else \
                    "\n(stopped after %d s)" % timeout
                _kill_tree(proc)
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass
                break
            time.sleep(0.05)
        out.seek(0)
        data = out.read(_OUTPUT_BYTES)
        text = _decode(data) + note
        return (None if note else proc.returncode), text


class ChatTools:
    """The tools of one reply."""

    def __init__(self, workspace: Workspace, python: ScriptPython,
                 scripts: bool, always: bool, log=lambda text: None) -> None:
        self.workspace = workspace
        self._python = python
        self._scripts = scripts
        self._always = always
        self._log = log
        self.specs = [WRITE, EDIT, READ] + ([RUN] if scripts else [])

    def messages(self, messages: list) -> list:
        """The conversation with the guide in its system message."""
        guide = _GUIDE + (_GUIDE_RUN if self._scripts else _GUIDE_NO_RUN)
        files = self.workspace.public()
        if files:
            guide += "\nFiles in this chat now: " + ", ".join(
                "%s (%d bytes)" % (f["path"], f["size"]) for f in files[:60])
        result = [dict(m) for m in messages if isinstance(m, dict)]
        if result and result[0].get("role") == "system" \
                and isinstance(result[0].get("content"), str):
            result[0]["content"] = guide + "\n\n" + result[0]["content"]
        else:
            result.insert(0, {"role": "system", "content": guide})
        return result

    @staticmethod
    def title(name: str, arguments: dict | None = None) -> str:
        path = str((arguments or {}).get("path") or "").strip()[:120]
        if name == "run_python":
            return str((arguments or {}).get("title")
                       or "Run a script").strip()[:160]
        return {"write_file": "Writing %s", "edit_file": "Changing %s",
                "read_file": "Reading %s"}.get(name, "Using %s") \
            % (path or ("a file" if name.endswith("_file") else name))

    def run(self, name: str, arguments, step, ask, should_stop) -> str:
        """Do one call. ``step(**changes)`` updates its line on the phone,
        ``ask(code)`` waits for the owner's answer. The result is the text
        for the model."""
        try:
            if not isinstance(arguments, dict):
                raise FileProblem("the call was cut off or is not valid "
                                  "JSON. Send it again, shorter if needed")
            if name == "write_file":
                if not isinstance(arguments.get("content"), str):
                    raise FileProblem("content is missing")
                path = self.workspace.write_text(arguments.get("path"),
                                                 arguments["content"])
                self._file(step, path)
                return "Saved %s. The user sees it now." % path
            if name == "edit_file":
                return self._edit(arguments, step)
            if name == "read_file":
                return self._read(arguments, step, should_stop)
            if name == "run_python" and self._scripts:
                return self._script(arguments, step, ask, should_stop)
            raise FileProblem("there is no tool %s" % name[:60])
        except FileProblem as exc:
            step(state="failed", detail=str(exc)[:300])
            return "Failed: %s" % exc
        except OSError as exc:
            step(state="failed", detail=str(exc)[:300])
            return "Failed: %s" % exc

    def _file(self, step, path: str, **extra) -> None:
        size = os.path.getsize(self.workspace.locate(path))
        step(kind="file", state="done", title=path, path=path, size=size,
             detail="", **extra)

    def _edit(self, arguments: dict, step) -> str:
        path = self.workspace.locate(arguments.get("path"))
        find = arguments.get("find")
        replace = arguments.get("replace")
        if not isinstance(find, str) or not find \
                or not isinstance(replace, str):
            raise FileProblem("find and replace are required")
        try:
            with open(path, "r", encoding="utf-8", newline="") as handle:
                text = handle.read()
        except FileNotFoundError:
            raise FileProblem("there is no file %s" % arguments.get("path"))
        except UnicodeDecodeError:
            raise FileProblem("this is not a text file; use run_python")
        if "\r\n" in text and "\r\n" not in find:
            find = find.replace("\n", "\r\n")
            replace = replace.replace("\n", "\r\n")
        count = text.count(find)
        if count != 1:
            raise FileProblem("the text to replace occurs %d times, it must "
                              "occur exactly once" % count)
        name = self.workspace.write_text(arguments.get("path"),
                                         text.replace(find, replace))
        self._file(step, name)
        return "Changed %s. The user sees the new version." % name

    def _read(self, arguments: dict, step, should_stop) -> str:
        path = self.workspace.locate(arguments.get("path"))
        if not os.path.isfile(path):
            raise FileProblem("there is no file %s" % arguments.get("path"))
        if path.lower().endswith(".pdf") and self._python.ready():
            code, text = run(
                [self._python.exe, "-c",
                 "import sys, pypdf\n"
                 "for p in pypdf.PdfReader(sys.argv[1]).pages:\n"
                 "    print(p.extract_text())", path],
                None, 60.0, should_stop)
            if code != 0:
                raise FileProblem("the PDF could not be read")
        else:
            text = read_text(path)
        if text is None:
            raise FileProblem("this file has no readable text")
        step(state="done", title="Read %s" % clean_path(
            arguments.get("path")), detail="")
        if len(text) > _READ_CHARS:
            text = text[:_READ_CHARS] + "\n(cut: %d more characters)" \
                % (len(text) - _READ_CHARS)
        return text or "(empty)"

    def _script(self, arguments: dict, step, ask, should_stop) -> str:
        code = arguments.get("code")
        if not isinstance(code, str) or not code.strip():
            raise FileProblem("code is missing")
        title = self.title("run_python", arguments)
        if not self._always:
            answer = ask(code, first_time=not self._python.ready())
            if answer == "always":
                self._always = True
            elif answer != "allow":
                step(state="refused", detail="")
                return ("The user did not allow this script. Don't try "
                        "again; ask what they would like instead.")
        step(state="running", code=code, detail="")
        self._python.prepare(lambda text: step(detail=text), should_stop)
        step(detail="")
        self._log("Ran a chat script: %s" % title)
        self.workspace.make()
        private = os.path.join(self.workspace.root, PRIVATE)
        os.makedirs(private, exist_ok=True)
        script = os.path.join(private, "script.py")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write(code)
        before = {f["path"]: (f["size"], f["stamp"])
                  for f in self.workspace.files()}
        # The guard "if __name__" works, and files of this chat can be used.
        exit_code, output = run([self._python.exe, script],
                                self.workspace.root, _SCRIPT_TIMEOUT_S,
                                should_stop)
        made = [f for f in reversed(self.workspace.files())
                if before.get(f["path"]) != (f["size"], f["stamp"])]
        output = output.strip()
        if len(output) > _OUTPUT_CHARS:
            output = output[:2000] + "\n...\n" + output[-_OUTPUT_CHARS:]
        step(state="done" if exit_code == 0 else "failed",
             detail="" if exit_code == 0 else
             (output.splitlines() or ["it stopped"])[-1][:300],
             output=output)
        for item in made[:40]:
            step.new(kind="file", state="done", title=item["path"],
                     path=item["path"], size=item["size"])
        lines = ["Exit code %s." % exit_code if exit_code is not None
                 else "The script was stopped."]
        if made:
            lines.append("The user now sees: " + ", ".join(
                f["path"] for f in made[:40]))
        elif exit_code == 0:
            lines.append("No file was made or changed.")
        if output:
            lines.append("Output:\n" + output)
        return "\n".join(lines)
