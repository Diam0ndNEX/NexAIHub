"""The step from the Python bridge (up to 4.8.1) to nexcore.exe (5.0).

A 4.x bridge that updates itself pulls the project and lets its guard start
this file. It gets the finished program, tries it, hands over to it and ends
with 0, which tells the old guard that all is well. Anything that goes wrong
ends with 1: the old guard then brings the Python version back.

Delete this file and nexbridge/ when no laptop runs 4.x any more.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
NT = os.name == "nt"
PROGRAM = os.path.join(HERE, "nexcore.exe" if NT else "nexcore")
NAME = re.compile(r"nexcore-(\d+\.\d+\.\d+)-%s" % (
    r"windows-x64\.exe" if NT else "linux-x64"))
API = os.environ.get("NEX_API") or "https://api.github.com"
FLAGS = 0x08000000 if NT else 0     # no window


def fetch(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "nex-bridge"})
    with urllib.request.urlopen(request, timeout=60) as answer:
        return answer.read()


def download() -> None:
    for release in json.loads(fetch(
            API + "/repos/Diam0ndNEX/NexCore/releases?per_page=20")):
        for asset in release.get("assets") or []:
            if NAME.fullmatch(str(asset.get("name"))):
                data = fetch(asset["browser_download_url"])
                if "sha256:" + hashlib.sha256(data).hexdigest() \
                        != asset.get("digest"):
                    raise RuntimeError("the downloaded program is damaged")
                with open(PROGRAM + ".part", "wb") as handle:
                    handle.write(data)
                os.chmod(PROGRAM + ".part", 0o755)
                os.replace(PROGRAM + ".part", PROGRAM)
                return
    raise RuntimeError("GitHub has no finished program yet, try again later")


def try_out() -> None:
    """Does it run and answer on this laptop? With its own folder and port."""
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    folder = tempfile.mkdtemp(prefix="nexcore-try-")
    proc = subprocess.Popen(
        [PROGRAM, "run", "--fake-llm", "--port", str(port), "--data-dir",
         folder], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, creationflags=FLAGS)
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        for _ in range(100):
            try:
                with opener.open("http://127.0.0.1:%d/ping" % port,
                                 timeout=2) as answer:
                    if json.loads(answer.read())["app"] == "nex-bridge":
                        return
            except (OSError, ValueError):
                if proc.poll() is not None:
                    break
                time.sleep(0.2)
        raise RuntimeError("the new program does not run on this laptop")
    finally:
        proc.kill()
        proc.wait()
        shutil.rmtree(folder, True)


def main() -> int:
    try:
        if not os.path.isfile(PROGRAM):
            download()
        try_out()
        env = {k: v for k, v in os.environ.items()
               if k not in ("NEX_GUARD", "NEX_GUARD_NOTE")}
        more = {} if NT else {"start_new_session": True}
        # It waits until the old guard has let go of its lock.
        subprocess.Popen(
            [PROGRAM, "guard", "--wait", "60"] + sys.argv[1:], cwd=HERE,
            env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, creationflags=FLAGS, **more)
        return 0
    except Exception as exc:  # noqa: BLE001 - the old guard reads this line
        print("could not switch to nexcore: %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
