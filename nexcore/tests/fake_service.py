"""Tiny fake service for the bridge test suite (M19).

Stands in for Basalt / llama-server / anything else the Services screen
manages: prints a startup line (the Services card shows log tails, so
the line proves the log plumbing), serves /health on --port, and stays
alive until the bridge kills it.

    python bridge/fake_service.py --port 51234 [--tag something]
"""

from __future__ import annotations

import argparse
import http.server
import socketserver


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--tag", default="")
    args = parser.parse_args()
    tag = (" " + args.tag) if args.tag else ""
    print("fake service up on port %d%s" % (args.port, tag), flush=True)

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = b'{"status":"ok"}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):
            pass

    class Server(http.server.ThreadingHTTPServer):
        def server_bind(self):   # no name lookup: slow on some machines
            socketserver.TCPServer.server_bind(self)
            self.server_name, self.server_port = self.server_address[:2]

    server = Server(("127.0.0.1", args.port), Handler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())