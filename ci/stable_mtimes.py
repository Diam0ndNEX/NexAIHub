#!/usr/bin/env python3
"""Taken from NexPlay: gives every source file a modification date that depends only on its content.

A fresh checkout stamps every file with "now", so Xcode recompiles everything even with last run's build folder
restored. With dates made from the content, a file that didn't change has the same date as in the run that filled
the build cache, and only changed files are compiled again.

Usage: stable_mtimes.py <repo root> [extra folder ...]
 - files git tracks: date from their blob hash (git ls-files -s),
 - extra folders (the generated project) and files git doesn't track but Xcode reads: date from path + size,
 - every date lies between 2001 and 2004, far before any build.
"""
import os
import subprocess
import sys
import zlib

BASE = 1_000_000_000          # 2001-09-09
SPAN = 100_000_000            # ~3 years


def stamp(text: str) -> int:
    return BASE + (zlib.crc32(text.encode("utf-8", "surrogateescape")) % SPAN)


def main() -> None:
    root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".")
    out = subprocess.run(["git", "-C", root, "ls-files", "-s", "-z"], capture_output=True, check=True).stdout
    done = 0
    for entry in out.split(b"\0"):
        if not entry:
            continue
        meta, _, path = entry.partition(b"\t")
        parts = meta.split()
        if len(parts) < 2:
            continue
        full = os.path.join(root, path.decode("utf-8", "surrogateescape"))
        try:
            t = stamp(parts[1].decode())
            os.utime(full, (t, t), follow_symlinks=False)
            done += 1
        except OSError:
            pass
    extra = 0
    for folder in sys.argv[2:]:
        top = os.path.join(root, folder)
        for dirpath, dirnames, filenames in os.walk(top):
            for name in filenames + dirnames:
                full = os.path.join(dirpath, name)
                try:
                    size = os.lstat(full).st_size if name in filenames else 0
                    t = stamp(os.path.relpath(full, root) + "|" + str(size))
                    os.utime(full, (t, t), follow_symlinks=False)
                    extra += 1
                except OSError:
                    pass
    print(f"stable dates: {done} tracked files, {extra} files in {', '.join(sys.argv[2:]) or 'no extra folders'}")


if __name__ == "__main__":
    main()
