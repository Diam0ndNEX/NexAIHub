"""Read the newest pairing PIN from the bridge log (M17 item 3).

The bridge prints a "Nex Bridge pairing PIN" box whenever the PIN rotates
(startup, every 10 minutes, and after 5 wrong tries). ops\\pin.ps1 shells
out to this module so the parsing rule lives in one place:

    python -m nexbridge.pinlog <bridge.log>   -> prints the PIN, exit 0
                                              -> nothing, exit 1 when no box

The box format (pin._box):

    +---------------------------+
    |   Nex Bridge pairing PIN  |
    |                           |
    |          123456           |
    |                           |
    +---------------------------+
"""

from __future__ import annotations

import re
import sys

_BOX_EDGE = re.compile(r"^\+[-+]+\+$")
_PIN_LINE = re.compile(r"^\|\s*(\d{6})\s*\|$")


def latest_pin(text: str) -> str | None:
    """The 6 digits of the newest PIN box in `text`, or None."""
    pin: str | None = None
    inside = False
    for raw in text.splitlines():
        line = raw.strip()
        if _BOX_EDGE.match(line):
            inside = False
            continue
        if "Nex Bridge pairing PIN" in line:
            inside = True
        elif inside:
            match = _PIN_LINE.match(line)
            if match:
                pin = match.group(1)
                inside = False
    return pin


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        sys.stderr.write("usage: python -m nexbridge.pinlog <bridge.log>\n")
        return 2
    try:
        with open(argv[1], encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return 1
    pin = latest_pin(text)
    if pin is None:
        return 1
    print(pin)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))