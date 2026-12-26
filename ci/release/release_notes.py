#!/usr/bin/env python3
"""The newest CHANGELOG.md entry, for the GitHub release and the FlareStore source.

usage: release_notes.py <out.md>
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def newest_entry():
    """(version, text) of the first "## x.y.z - date" section."""
    with open(os.path.join(ROOT, "CHANGELOG.md"), encoding="utf-8") as f:
        text = f.read()
    m = re.search(r"^## (\d+\.\d+\.\d+)[^\n]*\n(.*?)(?=^## |\Z)", text, re.M | re.S)
    return (m.group(1), m.group(2).strip()) if m else ("", "")


if __name__ == "__main__":
    version, body = newest_entry()
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        f.write("## NexCore %s\n\n%s\n\nUnsigned IPA: sign it with your own certificate, "
                "or update through the FlareStore source.\n" % (version, body))
