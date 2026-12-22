"""Nex Bridge entry point.

Runs the HTTP server that proxies LM Studio for the NexCore app.
See docs/BRIDGE_API.md for the contract. Usage:

    python bridge/nex_bridge.py [--port N] [--data-dir PATH]
                                [--fake-llm] [--print-token] [--new-token]
"""

from __future__ import annotations

import argparse
import os
import sys

# Make the package importable when run as a script from anywhere.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from nexbridge.server import run  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser(prog="nex_bridge", description="Nex Bridge for LM Studio")
    parser.add_argument("--port", type=int, default=None, help="port to listen on (default: config)")
    parser.add_argument("--data-dir", type=str, default=None,
                        help="data directory (default: bridge/data); config.json lives here when given")
    parser.add_argument("--fake-llm", action="store_true", help="fake LM Studio (tests, no real model)")
    parser.add_argument("--print-token", action="store_true", help="print the token and exit")
    parser.add_argument("--new-token", action="store_true", help="generate a fresh token before starting")
    args = parser.parse_args()

    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass

    return run(port=args.port, data_dir=args.data_dir, fake_llm=args.fake_llm,
               print_token=args.print_token, new_token=args.new_token)


if __name__ == "__main__":
    raise SystemExit(main())