"""A stand-in for Basalt: its help, its health, and answers, streamed or not."""
import http.server, json, sys, time
if "--help" in sys.argv:
    print("""usage: basalt serve MODEL

options:
  -h, --help                 show this
  --max-context N            longest context in tokens
  --kv {fp16,int8,nvfp4}     format of the context
  --parallel N               answers at once
  --lazy                     load on demand
  --port PORT                where it listens
  --brand-new-thing N        only this version knows it""")
    raise SystemExit
args = sys.argv[1:]
get = lambda k, d: args[args.index(k) + 1] if k in args else d
if int(get("--max-context", "0")) > 300000:
    print("error: not enough VRAM: need 9.9 GiB, free 7.1 GiB", flush=True)
    raise SystemExit(1)
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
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
