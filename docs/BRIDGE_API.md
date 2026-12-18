# Nex Bridge API contract (v1)

Both the bridge (`bridge/nex_bridge.py`) and the app (`BridgeClient`) follow this
exactly. If you must change something, change this file first, then both sides.

## 1. General

- Base URL: `http://<host>:8765` (host = LAN IP, Tailscale IP `100.x.y.z`, or MagicDNS name).
- All bodies are JSON UTF-8 (`Content-Type: application/json`), except SSE streams.
- Auth: every endpoint except `GET /ping` and `POST /v1/pair` requires
  `Authorization: Bearer <token>`. Missing/wrong token -> `401 {"error":"unauthorized"}`.
  Compare tokens with `hmac.compare_digest`.
- Errors: non-2xx with body `{"error": "<code>", "message": "<human text>"}`.
  Codes: `unauthorized`, `not_found`, `bad_request`, `forbidden`, `conflict`,
  `rate_limited`, `lmstudio_unreachable`, `agent_unreachable`, `lms_failed`,
  `too_large`, `internal`.
- Rate limiting (M13): failed token and PIN attempts are rate limited per
  client (IP) with growing cooldowns (1 s, 2 s, 4 s, ... capped at 60 s).
  While cooling down the client gets `429 {"error":"rate_limited"}` plus a
  `retry_after` field (seconds); any successful request resets the counter.
- Every response carries header `X-Nex-Bridge: 1.0.0`.
- Server: `http.server.ThreadingHTTPServer`, `daemon_threads = True`, bind
  `127.0.0.1` by default (config key `bind_host`; `"0.0.0.0"` = whole LAN).
  JSON responses use `Content-Length` and keep-alive (HTTP/1.1). SSE responses
  send `Connection: close`, no Content-Length, flush after every event.
- Times are Unix seconds (float) unless the name ends in `_ms`.
- Every client request updates `last_client_seen` (used by keep-awake).

## 2. Config (`bridge/config.json`, created on first run)

```json
{
  "port": 8765,
  "bind_host": "127.0.0.1",         // loopback by default (M13); tailscale serve proxies to it
  "token": "***",
  "device_name": "<socket.gethostname()>",
  "engine": "llamacpp",             // "llamacpp" (default for new configs) or "lmstudio" (M12); pre-M12 configs keep "lmstudio"
  "llamacpp_url": "http://127.0.0.1:8080/v1",
  "lmstudio_url": "http://127.0.0.1:1234",
  "lms_path": "",                      // "" = auto: %USERPROFILE%\.lmstudio\bin\lms.exe, then PATH
  "auto_start_server": true,
  "keep_awake_when_connected": true,
  "allow_file_write": true,
  "agent_url": "",                  // Hermes dashboard base URL, e.g. http://127.0.0.1:9119 ("" = relay off, M14)
  "agent_token": "",                // Bearer token for the dashboard (its API token; not the bridge token)
  "roots": [ {"name": "<repo folder name>", "path": "<repo folder>"} ],  // default: the project folder itself (M11)
  "max_file_bytes": 1048576
}
```
CLI flags: `--port N`, `--data-dir PATH` (default `bridge/data`, config lives
there too when given), `--fake-llm`, `--print-token`, `--new-token`.
Windows console: call `sys.stdout.reconfigure(encoding="utf-8")` at start.

## 3. Discovery and pairing

`GET /ping` (no auth) -> `{"app":"nex-bridge","version":"1.0.0","name":"LEGION","pairing":true}`

The bridge creates a random 6-digit PIN at start and every 10 minutes, printed
in the console with a box around it. `POST /v1/pair` (no auth):
request `{"pin":"123456","device":"iPad Pro"}` ->
```json
{"token":"...","name":"LEGION","port":8765,
 "addresses":[{"kind":"lan","host":"192.168.1.23"},
              {"kind":"tailscale","host":"100.101.102.103"},
              {"kind":"tailscale_dns","host":"legion.tailnet-xyz.ts.net"}]}
```
Wrong PIN -> 403. After 5 wrong PINs the PIN is replaced (new PIN printed) and
`/v1/pair` returns 429 for 60 s. Addresses: LAN IPv4s from
`socket.getaddrinfo(hostname)` + UDP-connect trick (`8.8.8.8`, no packet sent);
Tailscale via `tailscale ip -4` and `tailscale status --json` (`Self.DNSName`,
strip trailing dot) if the CLI exists; ignore failures.

Pairing URL printed in console too:
`nexai://pair?name=LEGION&port=8765&token=...&hosts=192.168.1.23,100.101.102.103`
(M17) `nexai://pair?url=<address>&pin=<pin>` — the app pairs with the PIN
through `/v1/pair` and stores the returned token; the token is never typed.

## 4. Status and system

`GET /v1/status` ->
```json
{"version":"1.0.0","name":"LEGION","uptime_s":1234.5,"fake":false,
 "lmstudio":{"reachable":true,"url":"http://127.0.0.1:8080/v1","engine":"llamacpp",
             "loaded":[{"key":"openuncensored_qwen4-35b-a3b-uncensored","context_length":131072}]},
 "keep_awake":{"enabled":true,"active":true},
 "jobs_running":0,
 "public_url":"https://legion15ahp10.tail625cd0.ts.net:8443",
 "bind_host":"127.0.0.1",
 "issues":[]}
```

`public_url` (M17): the address the phone should use — `""` until
`ops/doctor.ps1` fills it from `tailscale serve status`. `bind_host`: what
the bridge actually listens on (default `127.0.0.1`). `issues` (M17):
plain-word diagnostics, empty list = nothing wrong; the rules live in
`nexbridge/health.py` (stale engine, loopback without `public_url`, file
roots outside the project folder or missing).

`GET /v1/system` -> latest sample (sampler thread every 2 s, ring buffer 30 min):
```json
{"t":1765620000.0,
 "gpu":{"name":"NVIDIA GeForce RTX 5060 Laptop GPU","util_pct":87,"vram_used_mb":7480,
        "vram_total_mb":8151,"temp_c":71,"power_w":78.5},
 "cpu_pct":34.2,"ram_used_mb":28100,"ram_total_mb":32480,
 "battery":{"percent":100,"charging":false,"on_ac":true}}
```
Any unknown value is `null` (for example `gpu` is `null` when nvidia-smi is missing).
Sources: `nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits`
(timeout 3 s, `CREATE_NO_WINDOW` flag on Windows); CPU via `ctypes` `GetSystemTimes`
delta; RAM via `GlobalMemoryStatusEx`; battery via `GetSystemPowerStatus`
(`BatteryLifePercent` 255 = unknown -> null). If `psutil` imports, you may use it instead.

`GET /v1/system/history?seconds=600` -> `{"samples":[<sample>, ...]}` (oldest first, max 900).

## 5. Models (via `lms` CLI)

`GET /v1/models` ->
```json
{"models":[{"key":"openuncensored_qwen4-35b-a3b-uncensored","name":"Qwen4 35B A3B Uncensored",
            "size_bytes":34600000000,"quant":"IQ4_XS","arch":"qwen4moe","params":"35B",
            "vision":false,"max_context":262144,"loaded":true,"loaded_context":131072}],
 "source":"lms"}
```
Build from `lms ls --json` and `lms ps --json` (run them once read-only during
development to learn the real field names; map defensively with `.get`). If
`lms` is missing, fall back to LM Studio `GET /v1/models` (`source:"openai"`,
only `key`, `loaded:true`). Cache 5 s.

`POST /v1/models/load` `{"key":"...","context_length":131072}` (context optional) ->
runs `lms load <key> --yes [--context-length N]` (check `lms load --help` for the
exact flag names; read-only help is allowed). Synchronous, timeout 600 s.
-> `{"ok":true,"seconds":41.2}` or `502 {"error":"lms_failed","message":"<last 20 lines>"}`.
Only one load/unload at a time (lock) -> second caller gets `409 conflict`.

`POST /v1/models/unload` `{"key":"..."}` or `{"all":true}` -> `lms unload <key>` / `lms unload --all`.

`POST /v1/server/start` -> `lms server start` -> `{"ok":true}`.

In `--fake-llm` mode: three fake models (one loaded, one vision), load sleeps 2 s.

## 6. Chat jobs (core feature)

A job is one generation. It runs in a bridge thread independent of any client
connection, so the phone can disconnect and resume.

`POST /v1/chat/jobs`
```json
{"model":"openuncensored_qwen4-35b-a3b-uncensored",
 "messages":[{"role":"system","content":"..."},
             {"role":"user","content":"Hi"},
             {"role":"user","content":[{"type":"text","text":"What is this?"},
                                       {"type":"image_url","image_url":{"url":"data:image/jpeg;base64,..."}}]}],
 "params":{"temperature":0.7,"top_p":0.95,"top_k":20,"min_p":0.0,"repeat_penalty":1.05,"max_tokens":4096},
 "conversation_id":"<uuid>","message_id":"<uuid>"}
```
All `params` keys optional; only send what is set. -> `201 {"job_id":"<uuid>"}`.
Bridge forwards to `POST <engine>/v1/chat/completions` with `stream:true`
(llama-server engine: `{llamacpp_url}/chat/completions`; LM Studio engine:
`{lmstudio_url}/v1/chat/completions`), `stream_options:{"include_usage":true}`
and the params (map `max_tokens`,
`temperature`, `top_p`, `top_k`, `min_p`, `repeat_penalty` as top-level keys).
Request max body 25 MB (images).

Parsing upstream SSE: each `data:` line is JSON; `choices[0].delta.content` ->
content delta; `choices[0].delta.reasoning_content` or `.reasoning` -> reasoning
delta; `usage` (last chunk) -> token counts; `data: [DONE]` ends. The bridge does
NOT split `<think>` tags (the app does).

Job state kept in memory, 2 hours after finish, max 200 jobs:
`id, state (queued|running|done|error|cancelled), created, model, deltas[] ({"i","c","r"}),
content, reasoning, stats, error, conversation_id, message_id`.

`GET /v1/chat/jobs/{id}/stream?from=0` -> `text/event-stream`:
```
event: delta
data: {"i":0,"c":"Hel","r":""}

event: stats
data: {"ttft_ms":812,"tokens":42,"tokens_per_s":16.4,"elapsed_ms":3370}

event: done
data: {"state":"done","finish_reason":"stop","stats":{"prompt_tokens":1520,"completion_tokens":389,
       "ttft_ms":812,"tokens_per_s":15.9,"total_ms":25280,"tokens_estimated":false}}

event: error
data: {"message":"LM Studio is not reachable"}
```
- First sends all stored deltas with `i >= from`, then live ones. `i` is 0-based and contiguous.
Parsing upstream SSE: each `data:` line is JSON; `choices[0].delta.content` ->
content delta; `choices[0].delta.reasoning_content` or `.reasoning` -> reasoning
delta; `usage` (last chunk) -> token counts; `timings` (llama-server, last
chunk) -> kept for the speed stats (`predicted_per_second` is preferred for
`tokens_per_s`, M12); `data: [DONE]` ends. The bridge does
NOT split `</think><tool_call>
<function=patch>
<parameter=new_string>
- `stats` event every 1 s while running. `tokens` = usage if known else number of
  content+reasoning chunks (`tokens_estimated:true`). `tokens_per_s` = llama.cpp's
  `timings.predicted_per_second` when the engine sent it, else tokens / wall-clock.
- Ends with exactly one `done` or `error` event, then closes. A `: ping` comment every 15 s.
- If the job is already finished: send remaining deltas, then `done`/`error`, close.

`GET /v1/chat/jobs/{id}` -> full job (without `deltas`): `{"id","state","content","reasoning","stats","error","model","created"}`.
`GET /v1/chat/jobs` -> last 50 jobs (same shape, content truncated to 200 chars).
`POST /v1/chat/jobs/{id}/cancel` -> closes upstream response (LM Studio stops), state `cancelled`, `{"ok":true}`.
Only one job runs upstream at a time (LM Studio runs 1 parallel slot); others wait in `queued` (FIFO).

Fake mode: TTFT ~600 ms, 25 reasoning chunks, then a markdown answer (heading,
list, a ```python block, a table), ~30 chunks/s, usage at the end.

## 7. Files

`GET /v1/files/roots` -> `{"roots":[{"name":"NexAIHub","writable":true}]}` (never send real paths).
`GET /v1/files/list?root=NexAIHub&path=NexAIHub/docs` ->
`{"path":"NexAIHub/docs","entries":[{"name":"API.md","dir":false,"size":1234,"modified":1765620000.0}]}`
(dirs first, then files, case-insensitive name sort; hide `.git`, `node_modules`, `__pycache__`, `build`, `DerivedData`).
`GET /v1/files/search?root=NexAIHub&q=notes` ->
`{"query":"notes","results":[{"name":"notes.md","path":"docs/notes.md","size":12,"modified":1765620000.0}]}`
(case-insensitive substring match on root-relative paths; skips hidden dirs and secret files; max 50 results;
empty `q` returns the first 50 files in walk order - backs the ⌘P quick open sheet, M16 A4).
`GET /v1/files/read?root=NexAIHub&path=...` -> `{"content":"...","size":1234,"modified":...,"language":"python","truncated":false}`
(binary detection: NUL byte in first 8 KB -> `415 {"error":"bad_request","message":"binary file"}`; > max_file_bytes -> first max bytes, `truncated:true`; decode utf-8 with `errors="replace"`).
`POST /v1/files/write` `{"root","path","content","expected_modified","force"}` -> `{"ok":true,"modified":...}`;
`409 conflict` if file modified time differs from `expected_modified` (null = new file must not exist); `force: true` skips the check; `403` if `allow_file_write` is false.
Path safety: reject absolute paths, drive letters, `..` parts, NUL; resolve with
`os.path.realpath` and require the result to be inside the root's realpath (`os.path.commonpath`). Violations -> 403.
NTFS alternate data streams (`file.txt::$DATA`) resolve to the base file;
trailing dots/spaces and letter case follow the filesystem (Windows rules).
Secrets are blocked in list, read and write (M11): `.env*`, `config.json`,
`pairings.json`, anything under `bridge/data` or `.git`, `*.pem`, `*.key`,
`id_rsa*` — name matching ignores case, trailing dots/spaces and ADS. Violations -> 403.

Language from extension: py, swift, js, ts, tsx, jsx, json, html, css, md, sh, bat, ps1, c, cpp, h, cs, java, kt, go, rs, yml, yaml, toml, xml, sql, txt.

## 8. Conversations sync

Stored as `data/conversations/<id>.json` (the full conversation object from the app, see ARCHITECTURE.md).
`GET /v1/conversations?since=<t>` -> `{"items":[{"id","title","updated_at","deleted","pinned"}],"now":<t>}`.
`GET /v1/conversations/{id}` -> full object or 404.
`PUT /v1/conversations/{id}` body = full object (must contain `id`, `updated_at`) ->
`200 {"ok":true}`; if stored `updated_at` > incoming -> `409 {"error":"conflict","server":<stored object>}`.
`DELETE /v1/conversations/{id}` -> keeps a tombstone `{"id","deleted":true,"updated_at":now}`.
Write files atomically (write `.tmp`, then `os.replace`).

## 9. Keep awake

`GET /v1/keepawake` -> `{"enabled":true,"active":true,"reason":"job running"}`
`POST /v1/keepawake` `{"enabled":true}` -> same shape; persists `keep_awake_when_connected` in config.
Active when: a job is running, OR (enabled and a client request in the last 120 s).
Windows: a dedicated thread calls `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)`
every 30 s while active and `SetThreadExecutionState(ES_CONTINUOUS)` when it becomes inactive. Other OS: no-op.

## 10. Agent relay (M14)

The bridge relays to a Hermes dashboard (config `agent_url` + `agent_token`).
One long-lived WebSocket (`<agent_url>/api/ws`, subprotocol `hermes-gateway-v1`,
`Authorization: Bearer <agent_token>`) carries JSON-RPC calls and pushed events;
REST reads (`/api/sessions...`) go over plain HTTP with the same token.
Frame contract and reasoning: `docs/agent-interface.md`.
With `agent_url` empty every `/v1/agent/*` route answers
`503 {"error":"agent_unreachable"}`. The relay never crashes the bridge:
errors surface as `502 {"error":"agent_unreachable"}` (WS) or `502` with the
dashboard's message (HTTP).

`POST /v1/agent/tasks` `{"prompt":"...","session_id":"optional"}` ->
`200 {"accepted":true,"receipt_id":"...","session_id":"..."}` (sends
`prompt.submit`; `input_id` is generated by the bridge). Empty prompt -> 400.

`GET /v1/agent/events?since=<n>` -> SSE (`text/event-stream`), same auth:
```
data: {"id":17,"frame":{"jsonrpc":"2.0","method":"approval.request","params":{...}}}
```
One `data:` line per pushed gateway frame (`id` = bridge-assigned sequence
number, `frame` = the raw JSON-RPC frame). `since` skips events already seen
(the relay keeps the last 200 frames). Idle feed ends after 120 s with
`data: {"idle":true}`; the client reconnects with the last seen id.

`GET /v1/agent/sessions` -> `{"sessions":[...]}` (dashboard `/api/sessions`).
`GET /v1/agent/sessions/{id}` -> `{"session":{...}}` (dashboard `/api/sessions/{id}`).
`GET /v1/agent/sessions/{id}/messages` -> `{"messages":[...]}` (dashboard
`/api/sessions/{id}/messages`).

`POST /v1/agent/approvals/{prompt_id}/respond` `{"choice":"approve|deny",
"session_id":"optional","execution_generation":n?}` -> `{"ok":true}`
(sends `approval.respond`; empty choice -> 400).

`POST /v1/agent/interrupt` `{"session_id":"..."}` -> `{"ok":true}`
(sends `session.interrupt`; missing session_id -> 400).

## 11. Git (M16 A3, read-only)

Same auth as everything else. Roots use the same allowed folders and
secret-file blocking as §7 Files, and git runs with a fixed argv and no
shell: a client-supplied path only ever lands after `--`, so nothing the
client sends can be read as a git option. Only `rev-parse`, `status`,
`ls-files` and `diff` are ever executed - nothing writes.

`GET /v1/git/status?root=<name>` ->
`200 {"repo":true,"branch":"main","entries":[{"path":"a.txt","status":"M"},{"path":"new.md","status":"??"}]}`.
`status` is one porcelain letter (M, A, D, R, C, or `??` for untracked);
detached HEADs report `"detached@<sha>"`. When the root is not a repo
(or git is missing): `{"repo":false,"reason":"not_a_repo"}` /
`"git_not_found"` - still 200.

`GET /v1/git/diff?root=<name>&path=<rel>` ->
`200 {"repo":true,"path":"a.txt","untracked":false,"diff":"<unified diff>"}`.
Tracked files (including deleted ones) diff against HEAD; untracked files
diff against /dev/null so new files show as pure additions. The unified
text is parsed client-side by `LineDiff.parseUnifiedDiff` (M16 A3).
Missing file -> 404 `not_found`; unsafe path or secret file -> 403;
a failing git call -> `{"diff":"","error":"git_diff_failed"}`.
