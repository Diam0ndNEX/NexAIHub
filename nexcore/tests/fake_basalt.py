"""A stand-in for Basalt: its help, its health, and answers, streamed or not."""
import http.server, json, sys, time
if "--help" in sys.argv and "serve" not in sys.argv:
    # The engine's own list, the way the real one writes it.
    print("""basalt --model FILE.basalt [options]
  --kv fp16|int8       K/V storage: int8 is half the VRAM; default fp16
  --kv nvfp4           4-bit K/V: about half of int8's memory
  --max-context N      K/V capacity (default 8192)
  --spec N             windows of at most N tokens (default: the pack's drafter decides)
  --prompt-cache N     --serve: keep N conversation checkpoints (default 6, 118 MB each)
  --dump-routing PATH  for tests
  --brand-new-thing N  only this version knows it (default 3)""")
    raise SystemExit
if "--help" in sys.argv:
    print("""usage: server.py [-h] [--lazy]

options:
  -h, --help            show this help message and exit
  --port PORT           the TCP port to listen on (default 8080)
  --max-running N       the most requests that run at once, 1..64 (default 1)
  --grammar, --no-grammar
                        hold every tool call to a grammar (on by default)
  --lazy                load on first request""")
    raise SystemExit
args = sys.argv[1:]
get = lambda k, d: args[args.index(k) + 1] if k in args else d
if int(get("--max-context", "0")) > 300000:
    print("error: not enough VRAM: need 9.9 GiB, free 7.1 GiB", flush=True)
    raise SystemExit(1)
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        if self.path == "/props":
            return self.say(json.dumps({"default_generation_settings": {"n_ctx": int(get("--max-context", "0")), "params": {"temperature": 0.7}}, "args": args}).encode())
        self.say(json.dumps({"loaded": True, "status": "ok", "n_ctx": int(get("--max-context", "0")), "args": args}).encode())
    def say(self, data):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if not body.get("stream"):
            return self.say(b'{"choices": [{"message": {"content": "OK"}}]}')
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Connection", "close"); self.end_headers()
        for i in range(body.get("max_tokens", 60)):
            self.wfile.write(b'data: {"choices": [{"delta": {"content": "x"}}]}\n\n'); self.wfile.flush(); time.sleep(0.02)
        self.wfile.write(b"data: [DONE]\n\n"); self.close_connection = True
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(get("--port", "0"))), H).serve_forever()
