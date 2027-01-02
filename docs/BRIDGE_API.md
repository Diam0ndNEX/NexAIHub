# Nex Bridge API contract (v2 — M19)

Both the bridge (`nexcore/`) and the app (`BridgeClient`) follow this
exactly. If you must change something, change this file first, then both sides.

M19 redefined the bridge: NexCore is now the **control panel for the laptop**.
The chat is demoted to an emergency fallback, the model server is Basalt
(llama-server is the fallback, same port 8080), and the bridge gained service
control, saved commands, a gated free terminal and model-speed reading from
Basalt's log. Old routes (models, files, git, conversations, agent) are gone —
fewer routes, less that can reach into the laptop.

## 1. General

- Base URL: `http://<host>:8765` (host = LAN IP, Tailscale IP `100.x.y.z`, or
  MagicDNS name). The bridge is **Tailscale-only in practice**: `bind_host`
  defaults to `127.0.0.1` and `tailscale serve` proxies to it; nothing is
  exposed to the internet.
- All bodies are JSON UTF-8 (`Content-Type: application/json`), except SSE streams.
- Auth: every endpoint except `GET /ping` and `POST /v1/pair` requires
  `Authorization: Bearer *** Missing/wrong token -> `401 {"error":"unauthorized"}`.
  Tokens are compared in constant time.
- Errors: non-2xx with body `{"error": "<code>", "message": "<human text>"}`
  plus any endpoint-specific extra fields. Codes: `unauthorized`, `not_found`,
  `bad_request`, `forbidden`, `conflict`, `rate_limited`, `internal`.
- Rate limiting (M13, kept): failed token and PIN attempts are rate limited per
  client (IP) with growing cooldowns (1 s, 2 s, 4 s, ... capped at 60 s).
  While cooling down the client gets `429 {"error":"rate_limited"}` plus a
  `retry_after` field (seconds); any successful request resets the counter.
- Every response carries header `X-Nex-Bridge` with the bridge's version.
- Server: HTTP/1.1 with keep-alive, bind `127.0.0.1` by default (config key
  `bind_host`; `"0.0.0.0"` = whole LAN). SSE responses send `Connection: close`,
  no Content-Length. Requests need a Content-Length (chunked -> 411). JSON over
  1.4 KB is sent with gzip when the client accepts it (5.0).
- Times are Unix seconds (float) unless the name ends in `_ms`.
- Every client request updates `last_client_seen` (used by keep-awake).

## 2. Config (`bridge/config.json`, created on first run)

```json
{
  "port": 8765,
  "bind_host": "127.0.0.1",
  "public_url": "",
  "token": "***",
  "device_name": "<socket.gethostname()>",
  "engine": "llamacpp",
  "llamacpp_url": "http://127.0.0.1:8080/v1",
  "keep_awake_when_connected": true,
  "terminal_enabled": false,
  "commands_editable": false,
  "chat_model": "",
  "basalt_log": "",
  "basalt_metrics_url": ""
}
```

- `llamacpp_url`: the OpenAI-protocol base of the model server — Basalt or
  llama-server, whichever runs on 8080. The bridge speaks plain OpenAI
  (`/v1/chat/completions`, `/v1/models`) to it.
- `terminal_enabled` (M19): the free terminal is **off** until the owner sets
  this true and restarts the bridge.
- `commands_editable` (M21): creating/editing/deleting saved commands needs
  this true **or** `terminal_enabled` true (both off by default). Running
  existing saved commands is allowed either way. Advertised in `/v1/status`
  and `/v1/commands` so the app can hide the editor.
- `chat_model` (M19): model key the emergency chat uses when the app does not
  name one. Empty = the model server's first model.
- `basalt_log` (M19): Basalt log to read model speed from. Empty = take the
  log path from `services.json` (the `basalt` service's `log` field).
- `basalt_metrics_url` (M21): Basalt's JSON stats endpoint used as the
  primary model-speed source (works whether the bridge or the owner's .bat
  started Basalt). Empty = derived from `llamacpp_url`
  (`<url-without-/v1>/metrics`); the log-tail parsing stays the fallback.
- `public_url` (M17): the address the phone should use; `nexcore doctor` fills
  it from `tailscale serve status`.

Command line: `nexcore run|guard|start|stop|restart|up|down|status|pin|doctor|token`,
options `--port N`, `--data-dir PATH` (config lives there too when given) and for
tests `--fake-llm`.

## 3. Laptop config files (M19)

Two side-car files live next to `config.json` (same folder; with `--data-dir`,
in the data dir). The bridge re-reads them on **every request** — edit without
a restart. Committed examples: `services.example.json`, `commands.example.json`;
the real files are git-ignored.

**`services.json`** — one card per service on the Services screen:

```json
{"services": [
  {"id": "basalt", "name": "Basalt (model server)", "port": 8080,
   "process": "basalt.exe", "log": "C:\\Ai Model\\...\\basalt.log",
   "start": {"command": "...", "cwd": "..."},
   "restart_warning": "Restarting Basalt interrupts whatever the model is doing."}
]}
```

Per-service fields: `id` (app-addressable name), `name`, optional `port`
(probed to detect running), optional `process` (process-name detection; give
port-sharing services Basalt and llama-server a `process` so a card never
claims running just because the other holds the port), optional `log` (last
lines shown on the card), `start` `{command, cwd}` (runs hidden + detached,
output appended to `log`), optional `stop` `{command}` (default: kill the pid),
`restart_warning` / `stop_warning` (shown in the app's confirmations),
`controllable` (default true; the bridge's own card is always controllable).

**`commands.json`** — saved commands shown as buttons:

```json
{"commands": [
  {"id": "free-space", "name": "Disk free space",
   "command": "wmic logicaldisk get caption,freespace,size",
   "cwd": "", "timeout_s": 30, "confirm": false}
]}
```

`timeout_s` default 60, max 600. `confirm: true` makes the app ask before
running. The app only ever sends the command's **id** — never the command text.

## 4. Discovery and pairing (M17, kept)

`GET /ping` (no auth) -> `{"app":"nex-bridge","version":"2.0.0","name":"LEGION","pairing":true}`

The bridge creates a random 6-digit PIN at start and every 10 minutes, printed
in the console with a box around it. `POST /v1/pair` (no auth):
request `{"pin":"123456","device":"iPad Pro"}` ->
```json
{"token":"***","name":"LEGION","port":8765,
 "addresses":[{"kind":"lan","host":"192.168.1.23"},
              {"kind":"tailscale","host":"100.101.102.103"},
              {"kind":"tailscale_dns","host":"legion.tailnet-xyz.ts.net"}]}
```
Wrong PIN -> 403. After 5 wrong PINs the PIN is replaced (new PIN printed) and
`/v1/pair` returns 429 for 60 s. Pairing URL printed in console:
`nexai://pair?url=<address>&pin=<pin>` — the app pairs with the PIN through
`/v1/pair` and stores the returned token; the token is never typed.

## 5. Status and system

`GET /v1/status` ->
```json
{"version":"2.0.0","name":"LEGION","uptime_s":1234.5,"fake":false,
 "lmstudio":{"reachable":true,"url":"http://127.0.0.1:8080/v1",
             "loaded":[{"key":"qwen4-35b-a3b","context_length":262144}],
             "engine":"llamacpp"},
 "keep_awake":{"enabled":true,"active":true},
 "jobs_running":0,
 "public_url":"https://legion15ahp10.tail625cd0.ts.net:8443",
 "bind_host":"127.0.0.1",
 "issues":[],
 "terminal_enabled":false,
 "commands_editable":false,
 "startup":{"mode":"startup-folder","task_installed":false,
            "description":"Started from the Startup folder (after login)."}}
```

- `version`: the bridge's own version (M19). The app shows it in Settings and
  compares it with the app version: on a milestone mismatch it says in plain
  words which side to update (app newer -> install a newer IPA; bridge newer ->
  Settings > Updates).
- `lmstudio` key kept for compatibility; `engine` says what is behind it.
- `issues` (M17): plain-word diagnostics, empty list = nothing wrong
  (`nexbridge/health.py`).
- `terminal_enabled` (M19): the app uses it to hide/disable the Terminal tab.
- `commands_editable` (M21): gates command create/edit/delete (403 otherwise);
  the app hides the editor when false.
- `startup` (M21): how this bridge copy was started — `mode` is
  `"scheduled-task"` (before login; `ops\install-startup-task.ps1` was run),
  `"startup-folder"` (after login) or `"unknown"`; `description` is the
  plain-word text shown in Settings > Health. The bridge reads the
  `NEX_BRIDGE_STARTUP` environment marker its starter set.

`GET /v1/system` -> latest sample (sampler thread every 2 s, ring buffer 30 min):
```json
{"t":1765620000.0,
 "gpu":{"name":"NVIDIA GeForce RTX 5060 Laptop GPU","util_pct":87,
        "vram_used_mb":7480,"vram_total_mb":8151,"temp_c":71,"power_w":78.5},
 "cpu_pct":34.2,"cpu_power_w":20.1,"ram_used_mb":28100,"ram_total_mb":32480,
 "ram_available_mb":9216,
 "battery":{"percent":100,"charging":false,"on_ac":true}}
```
`cpu_power_w` (4.1) is the whole processor chip, from Windows' "Energy Meter"
counters (no driver, no admin); null on laptops without them.
`ram_available_mb` (M19) drives the big RAM tile: warn under 1.5 GB, red under
1 GB. Any unknown value is `null`. Sources: `nvidia-smi` (timeout 3 s,
`CREATE_NO_WINDOW`); CPU via `ctypes` `GetSystemTimes` delta; RAM via
`GlobalMemoryStatusEx` (`ullAvailPhys`); battery via `GetSystemPowerStatus`.

`GET /v1/system/history?seconds=600` -> `{"samples":[<sample>, ...]}` (oldest first).
M21: the bridge keeps **24 hours** — fine 2 s samples for the first 30
minutes, coarse samples (every 15th, ~30 s resolution) beyond that;
`seconds` is clamped to 1..86400. The app zooms 30 min / 6 h / 24 h.

## 6. Services (M19)

`GET /v1/services` ->
```json
{"services":[{"id":"bridge","name":"Nex Bridge (this app)","running":true,
              "port":8765,"pid":1234,"uptime_s":900.0,"started_by":"bridge",
              "controllable":true,"restart_warning":"","stop_warning":"...",
              "log_tail":["..."]},
             {"id":"basalt","name":"Basalt (model server)","running":false,
              "port":8080,"pid":null,"uptime_s":null,"started_by":null,
              "controllable":true,"restart_warning":"...",
              "stop_warning":null,"log_tail":[]}],
 "config_error":null}
```
- The bridge's own card is always first and always running.
- `started_by`: `"bridge"` (the bridge spawned and tracks it) or `"external"`
  (running but not spawned by the bridge — e.g. Basalt started from a terminal).
- `log_tail`: last lines of the service's `log` file (max ~64 KB tail, 40 lines).
- `config_error`: non-null when `services.json` is missing/broken.

`POST /v1/services/<id>/start|stop|restart` (optional body
`{"stop_conflicts":true}`) ->
```json
{"ok":true,"already":false,"service":{<public state>}}
```
- `start` when already running -> `{"ok":true,"already":true,"service":{...}}`.
- `stop` -> `{"ok":true,"was_running":true,"service":{...}}`.
- `409 {"error":"conflict","message":"...","conflicts":[{"id":"llamaserver",
  "name":"llama-server (fallback)"}],"port":8080}` when a same-port service
  runs and `stop_conflicts` is not true — the app offers to stop the other
  first, then retries with `stop_conflicts:true`.
- Basalt/llama-server start hidden + detached with output appended to their
  `log` file, so they keep running if the bridge restarts. The bridge records
  the real listener pid (re-resolved via the port after it comes up).
- Stop/restart of the bridge itself: answers first, then exits (stop) or
  respawns a fresh hidden copy (restart).
- Services are started with `shell=True`; on Windows the child gets
  `CREATE_NEW_PROCESS_GROUP` only (NOT `DETACHED_PROCESS`, which breaks
  stdout redirection to the log file).

### M21 card fields

Every card now carries (M21):

- `state`: `"stopped"` / `"starting"` / `"loading"` / `"ready"` /
  `"crashed"`, and `state_elapsed_s` (seconds in the current state while it
  is still coming up). A service with a `health_url` is `"loading"` while
  its port is open but the health answer says the model is not loaded yet
  (wait up to 2 minutes); `"crashed"` when a bridge-spawned process died
  before becoming ready.
- `uptime_s` while running, `details` (from a `health_url` answer:
  `model`, `max_context`, `loaded`, `loading`, `percent`, `service`) when
  the service answers one.
- `actions`: which buttons the app may show (`["start","stop","restart"]`,
  `["restart"]` for the bridge card, `[]` for status-only cards).
- `status_only` (true for Tailscale-style cards whose state comes from a
  `status_command`, never from a pid or port) and `has_log`.

`GET /v1/services/<id>/log?lines=200` (M21 phase 2, the log viewer's tail
source) -> `{"id":"basalt","name":"Basalt","log":"C:\\...\\basalt.log",
"lines":["..."],"truncated":false}`. `lines` clamped 1..5000; reads the last
4 MiB of the log; a service without a `log` answers `{"log":null,"lines":[]}`;
unknown id -> 404.

## 7. Saved commands (M19)

`GET /v1/commands` ->
```json
{"commands":[{"id":"free-space","name":"Disk free space","confirm":false,
              "timeout_s":30}],
 "config_error":null}
```
The command text never leaves the laptop.

`POST /v1/commands/<id>/run` (optional body `{"timeout_s":N}`) ->
```json
{"ok":true,"exit_code":0,"output":"...","truncated":false,
 "timed_out":false,"seconds":0.4,"name":"Disk free space","id":"free-space"}
```
- Runs via `cmd` (Windows) / `sh`, in the command's `cwd`, with a timeout
  (default 60 s, max 600 s; per-request override clamped to 1..600).
- Output captured to temp files and tree-killed on timeout (a grandchild must
  never hold the pipe). Output over 200 000 chars is cut with `truncated:true`.
- Each run is logged in the bridge log and the app's activity log: the command
  id and exit code — **never the output**.
- `404 not_found` for an unknown id.

### Command management (M20)

The app can create, edit and delete saved commands; the bridge writes
`commands.json` (atomic, unknown keys preserved) and re-reads it per request.

`POST /v1/commands`
```json
{"id":"optional — slugified from name when absent","name":"Restart Basalt",
 "command":"cd /d C:\\llama && llama-server ...","cwd":"optional",
 "timeout_s":60,"confirm":true}
```
-> `201 {"command":{"id":...,"name":...,"command":...,"cwd":...,"confirm":...,"timeout_s":...}}`.
- `name` and `command` required (400 otherwise); a duplicate id never conflicts —
  the new command gets the next free suffix (`temp-cmd-2`, `temp-cmd-3`, ...).
- The id is slugified from the name when absent (`^[a-z0-9-]{1,64}$`; falls back
  to `command-<n>`).
- `timeout_s` clamped 1..600; `confirm` defaults false.
- The public command shape (GET list, POST/PUT responses) includes `command`
  and `cwd` since M20 — the phone needs the text to edit it. Runs still send
  only the id, so a stolen phone alone cannot run arbitrary text.

`PUT /v1/commands/{id}` — same fields, all optional; updates that command in
place (`name`/`command` must stay non-empty when given). -> same 201 shape with
`200`. `DELETE /v1/commands/{id}` -> `{"ok":true,"removed":"<id>"}`; unknown id
-> `404`.

### Command run history (M20)

`GET /v1/commands/history` ->
```json
{"history":[{"id":"free-space","name":"Disk free space","at":1765620000.0,
             "ok":true,"exit_code":0,"seconds":0.4,
             "output_head":"C: 113 GB free of 952 GB"}]}
```
- Newest first, max 50 entries, in-memory only (lost on bridge restart).
- Recorded for every saved-command run (not the terminal). `output_head` is the
  first 300 chars of the output — the only part of an output that leaves the
  laptop outside a run response.

## 8. Free terminal (M19)

`POST /v1/terminal` `{"command":"Get-Process","timeout_s":30}` ->
same ShellResult shape as commands (§7), plus `name:null, id:null`.

- **Off unless `terminal_enabled` is true** in `bridge/config.json`:
  `403 {"error":"forbidden","message":"The terminal is off. Set \"terminal_enabled\": true ..."}`.
- Runs via PowerShell (`powershell -NoProfile -Command`), timeout default 30 s,
  max 300 s.
- The app asks for confirmation before **every** command.
- Each command (the text, truncated to 200 chars in the log) is logged in the
  bridge log and the app's activity log — never its output.
- Security stance: anyone holding the token can run anything on the laptop, so
  the terminal stays behind the token, Tailscale-only, nothing exposed to the
  internet.

### Streaming terminal jobs (M21 phase 2)

The synchronous route above stays for one-shot callers. The app uses jobs so
output **streams while the command runs** and a Stop button works:

`POST /v1/terminal/run` `{"command":"...","timeout_s":60}` (same
`terminal_enabled` gate) -> `201 {"job_id":"<id>","state":"running"}`.

`GET /v1/terminal/run/<id>?after=<chars>` ->
```json
{"job_id":"<id>","command":"...","state":"running","output":"<new text>",
 "total":1234,"exit_code":null,"timed_out":null,"cancelled":null,
 "seconds":null}
```
- `output` is everything produced since the caller's last read; `total` is
  the full buffer length — pass it back as `after` next time. `state` is
  `"running"` or `"done"`; when done, `exit_code`/`timed_out`/`cancelled`/
  `seconds` are filled. Unknown id -> 404.
- Buffer capped at 2 000 000 chars (older text is dropped, `total` keeps
  counting); max 20 jobs, finished jobs kept 1 h.

`POST /v1/terminal/run/<id>/cancel` -> `{"ok":true,"cancelled":true,
"state":"done"}` (the process tree is killed; `cancelled:false` when it had
already finished).

## 9. Model speed from the Basalt log (M19)

Basalt writes one line per finished generation; lines containing `done` carry
`pp=...t/s` (prompt reading), `tg=...t/s` (generation) and `acc=..%` (drafts
accepted). The bridge tails that log (config `basalt_log`, else the `basalt`
service's `log` from `services.json`) and keeps the latest values + history.

`GET /v1/model/speed?limit=30` (up to 500, kept across restarts since 4.5) ->
```json
{"latest":{"t":1765620000.0,"pp_tps":412.3,"tg_tps":78.9,"acc_pct":84.0},
 "history":[{"t":1765619900.0,"pp_tps":402.1,"tg_tps":77.2,"acc_pct":81.0}],
 "log":"C:\\Ai Model\\basalt-v0.9.0-windows-x64\\bin\\basalt.log"}
```
- `latest`/history entries: missing pieces stay `null`; history capped at 30.
- The app shows latest + a small history chart on the Stats screen.

## 10. Chat jobs (emergency chat)

One conversation straight to the model on 8080 through the bridge. A job is one
generation; it runs in a bridge thread independent of any client connection, so
the phone can disconnect and resume. The app keeps nothing long-term.

`POST /v1/chat/jobs`
```json
{"model":"optional — bridge resolves chat_model or the server's first model",
 "messages":[{"role":"user","content":"Hi"}],
 "params":{"temperature":0.7,"max_tokens":4096}}
```
-> `201 {"job_id":"<uuid>"}`. `messages` required (400 otherwise). The bridge
forwards to `POST <llamacpp_url>/chat/completions` with `stream:true` and
`stream_options:{"include_usage":true}`.

Parsing upstream SSE: each `data:` line is JSON; `choices[0].delta.content` ->
content delta; `choices[0].delta.reasoning_content` or `.reasoning` -> reasoning
delta; `usage` (last chunk) -> token counts; `timings` (llama-server) -> speed;
`data: [DONE]` ends. The bridge does NOT split `<think>` tags (the app does).

Job state kept in memory, 2 hours after finish, max 200 jobs:
`id, state (queued|running|done|error|cancelled), created, model, deltas[],
content, reasoning, stats, error, conversation_id, message_id`.

`GET /v1/chat/jobs/{id}/stream?from=0` -> `text/event-stream`:
```
event: delta
data: {"i":0,"c":"Hel","r":""}

event: stats
data: {"ttft_ms":812,"tokens":42,"tokens_per_s":16.4,"elapsed_ms":3370}

event: done
data: {"state":"done","finish_reason":"stop",
       "stats":{"prompt_tokens":1520,"completion_tokens":389,"ttft_ms":812,
                "tokens_per_s":15.9,"total_ms":25280,"tokens_estimated":false}}

event: error
data: {"message":"Basalt is not reachable"}
```
- First sends all stored deltas with `i >= from`, then live ones. `i` is 0-based
  and contiguous. `: ping` comment every 15 s.
- Ends with exactly one `done` or `error` event, then closes.

`GET /v1/chat/jobs/{id}` -> full job (without `deltas`).
`GET /v1/chat/jobs` -> last 50 jobs (content truncated to 200 chars).
`POST /v1/chat/jobs/{id}/cancel` -> `{"ok":true}`, state `cancelled`.
Only one job runs upstream at a time; others wait in `queued` (FIFO).

Fake mode (`--fake-llm`): TTFT ~600 ms, 25 reasoning chunks, then a markdown
answer, ~30 chunks/s, usage at the end.

## 11. Keep awake (kept)

`GET /v1/keepawake` -> `{"enabled":true,"active":true,"reason":"job running"}`
`POST /v1/keepawake` `{"enabled":true}` -> same shape; persists
`keep_awake_when_connected` in config.
Active when: a job is running, OR (enabled and a client request in the last
120 s). Windows: `SetThreadExecutionState` while active. Other OS: no-op.

## 12. Removed in M19 (prove it)

`/v1/models*`, `/v1/files*`, `/v1/git*`, `/v1/conversations*`, `/v1/agent*`,
`/v1/server*` all answer
`404 {"error":"not_found","message":"no such endpoint: <METHOD> <path> (removed in M19)"}`.
The old code stays in git history if it is ever wanted back.

## 13. Laptop power (M20)

`GET /v1/power` ->
```json
{"system_uptime_s":123456.7,"supported":true,"actions":["sleep","restart","shutdown"]}
```
- `system_uptime_s`: seconds since the laptop booted (Windows: `GetTickCount64`;
  other OS: process uptime as a fallback). `supported` false on non-Windows.

`POST /v1/power` `{"action":"sleep|restart|shutdown","delay_s":0,"dry_run":false}`
-> `{"ok":true,"action":"restart","message":"..."}`.
- Windows: restart `shutdown /r /t N`, shutdown `shutdown /s /t N` (N =
  `delay_s`, 0..600, default 0), sleep `rundll32.exe powrprof.dll,SetSuspendState
  0,1,0`. `POST /v1/power/cancel` runs `shutdown /a` (cancels a pending
  restart/shutdown).
- `dry_run:true` returns the command that WOULD run without running it
  (`{"ok":true,"dry_run":true,"command":"shutdown /r /t 0",...}`) — the test
  suite uses this so CI never reboots the runner.
- Unknown action -> `400 bad_request`; non-Windows -> `{"ok":false,"message":...}`.

## 14. Schedules (M20)

Saved commands that run automatically on the laptop. Persisted to
`schedules.json` next to the config (git-ignored; the example is committed).

`GET /v1/schedules` ->
```json
{"schedules":[{"id":"s1","command_id":"free-space","command_name":"Disk free space",
               "mode":"interval|daily|weekly","every_minutes":30,
               "day":null,"at":"09:30","enabled":true,
               "last_run":null,"last_ok":null,"last_exit":null,
               "next_run":1765620000.0,"missing_command":false}],
 "config_error":null}
```
- `mode` semantics: `interval` runs every `every_minutes` (1..10080, default 60)
  starting from creation; `daily` runs every day at `at` (HH:MM, 24 h);
  `weekly` runs on `day` (0=Sunday..6=Saturday) at `at`.
- `next_run` is computed, never stored; `missing_command` true when the
  referenced command was deleted (the schedule stays, silently skipped).

`POST /v1/schedules` `{"command_id":"free-space","mode":"daily","at":"09:30",
"every_minutes":30,"day":0,"enabled":true}` -> `201 {"schedule":{...}}`.
- `command_id` must exist (400 otherwise); `at` must parse as HH:MM for
  daily/weekly (400 otherwise); weekly requires `day` 0..6 (400 otherwise);
  interval requires `every_minutes` 1..10080 (400 otherwise).

`POST /v1/schedules/{id}/toggle` `{"enabled":false}` -> `200 {"schedule":{...}}`.
`DELETE /v1/schedules/{id}` -> `{"ok":true,"removed":"s1"}`. Unknown id -> 404.

The scheduler thread checks every 10 s, runs due schedules through the same
`run_shell` path as saved commands (logging the command id and exit code, never
the output) and records `last_run`/`last_ok`/`last_exit`. Each finished run
publishes a `schedule_run` event (§15).

## 15. Events stream (M20)

`GET /v1/events` -> `text/event-stream` (same SSE plumbing as job streams):
```
event: snapshot
data: {"services":[{"id":"basalt","name":"Basalt","running":true,"pid":123}],
       "battery":{"percent":84,"charging":true,"on_ac":true}}

event: service_state
data: {"id":"basalt","name":"Basalt","running":false,"pid":null}

event: battery
data: {"percent":19,"charging":false,"on_ac":false,
       "why":"low_battery|on_battery|plugged_in|charging_resumed"}

event: schedule_run
data: {"id":"s1","command_id":"free-space","command_name":"Disk free space",
       "ok":true,"exit_code":0,"seconds":0.4}
```
- `snapshot` is sent immediately on connect (the app needs no extra request to
  prime its state); `service_state` fires when a watched service changes
  `running` (watcher checks every 10 s); `battery` fires on threshold crossings
  only (plugged in / unplugged / dropped to <=20% / <=10% while not charging /
  charging resumed); `schedule_run` fires after every scheduled run.
- `: ping` comment every 20 s. The stream ends when the client disconnects.

## 16. Backup (M21 phase 2)

One file for everything the owner configured on the laptop.

`GET /v1/backup/export` ->
```json
{"kind":"nexai-backup","version":1,"exported":"2026-12-19T14:00:00",
 "services":[<raw services.json entries>],
 "commands":[<raw commands.json entries>],
 "schedules":[<raw schedules.json entries>]}
```
Raw file contents, so an import round-trips exactly (the app never
models every field).

`POST /v1/backup/import` (same shape) ->
`{"ok":true,"written":{"services":4,"commands":2,"schedules":1},
"message":"backup imported (4 services, 2 commands, 1 schedules)"}`.
- A missing key is left alone; a key that is present must be a list.
- `services.json`/`commands.json` are re-read per request; the scheduler
  reloads `schedules.json` without a bridge restart.

## 17. Chat job params (M21 phase 2)

`POST /v1/chat/jobs` `params` additionally accepts
`chat_template_kwargs` (4.1: `{"enable_thinking":false}`, or `true` with
`"reasoning_effort"` `low`, `high` or `xhigh` — the chat's Thinking level) and is forwarded to the model server as-is when a
non-empty dict. `max_tokens` was already forwarded.

## 18. Speed test + slowdown watch (M21 phase 3)

`GET /v1/speedtest` ->
```json
{"running":false,"latest":<entry|null>,"error":null,
 "history":[<entry>],"baseline_tps":41.2,"baseline_runs":10,
 "slowdown":null,"prompt":"<the standard prompt>","max_tokens":96,
 "daily":{"enabled":false,"at":""}}
```
Entry: `{"t":<epoch>,"ok":true,"model":<name>,"ttft_ms":<num>,
"prompt_tps":<num|null>,"gen_tps":<num|null>,"prompt_tokens":<int>,
"completion_tokens":<int>,"source":"wall"|"metrics","prompt":<text>}`.
Measurement trusts Basalt's own `/metrics` when the test's request
shows up there (`source:"metrics"`), wall-clock otherwise. History
(≤100 entries) persists in `speedtests.json` in the data dir. The
slowdown warning fires when the latest generation speed drops below
70% of the median of the last ≤10 successful runs (≥3 required).

`POST /v1/speedtest/run` (optional `{"prompt":...,"max_tokens":16..2048}`)
-> `{"ok":true,"running":true,"message":...}`; 409-free: running twice
answers `{"ok":false,"running":true,...}`. Poll `GET /v1/speedtest`.

`POST /v1/speedtest/daily` `{"enabled":bool,"at":"HH:MM"}` ->
`{"ok":true,"daily":{"enabled":...,"at":...}}`; a bad `at` is 400.
Config keys: `speedtest_daily` (default false), `speedtest_daily_at`
(default "09:30"). The bridge runs the test once per day at that
local time when enabled.

## 19. Watchdog (M21 phase 3)

`GET /v1/watchdog` ->
`{"enabled":false,"services":{"basalt":{"enabled":true,"max_restarts_per_hour":3},
"hermes-gateway":{...}},"ram_alert_mb":1024}`.

`POST /v1/watchdog` merges `{"enabled":bool,"services":{<id>:
{"enabled":bool,"max_restarts_per_hour":1..20}},"ram_alert_mb":128..8192}`
and persists to config.json. Behaviour: a watched service that stops
and was not stopped by the owner is restarted (events hub + ntfy
alert). A start that fails is tried again after 1, 3 and then every 10
minutes; the hourly cap stops a crash loop until the hour is over. Both
are reported once (4.8). A service whose `health_url` has answered
before and then says nothing for 4 minutes counts as hanging and is
restarted too; the card's `answers` is true, false or null (no
`health_url`, or off). A RAM alert fires
once per crossing of `ram_alert_mb` (re-arms above 1.5×). Config
keys: `watchdog_enabled` (default false), `watchdog_services`,
`watchdog_ram_alert_mb` (default 1024). The bridge's own card is
never watched. New event types on the stream: `watchdog`, `ram_low`.

## 20. ntfy push (M21 phase 3)

`GET /v1/ntfy` -> `{"enabled":false,"topic":"","configured":false,
"honesty":"ntfy.sh is an outside server: it sees the alert text..."}`.
`POST /v1/ntfy` `{"enabled":bool}` — enabling generates the topic
once (`secrets.token_urlsafe(24)`), config.json only, never logged;
disabling keeps the topic. `POST /v1/ntfy/test` ->
`{"ok":bool,"message":...}` sends one test alert.

Every alert-worthy event on the hub is forwarded when enabled:
`service_state` ("X started/stopped"), `battery` (low / plugged in),
`schedule_run` (result), `watchdog`, `ram_low`. The speed test's
slowdown warning is sent directly. Config keys: `ntfy_enabled`
(default false), `ntfy_topic`.

## 21. Processes (M21 phase 3)

`GET /v1/processes?limit=1..50` ->
`{"processes":[{"pid":int,"name":str,"ram_mb":float,"cpu_pct":float}],
"gpu":[{"pid":int,"name":str,"vram_mb":float}],"supported":bool}`.
Top 30 by RAM (CPU% is a 1 s delta over the wall clock, per core),
cached 5 s; the GPU list comes from `nvidia-smi --query-compute-apps`
(empty when the tool is missing — not an error). Non-Windows:
`supported:false`, empty lists.

`POST /v1/processes/end` `{"pid":int}` -> `{"ok":bool,"pid":int,
"message":...}` — `taskkill /PID n /T /F` (the app confirms first).

## 22. Security (M21 phase 3)

`GET /v1/security/devices` -> `{"devices":[{"id":<12-char hash
prefix>,"name":str,"ip":str,"created":<epoch>,"last_used":<epoch|null>,
"expires":<epoch>,"current":bool}]}` sorted by last-seen. The full
token hash never leaves the laptop; `current` marks the device the
request came from.

`DELETE /v1/security/devices/<id>` -> `{"ok":true,"removed":<id>,
"message":...}` (404 when nothing matches).

`POST /v1/security/rotate` -> `{"ok":true,"token":***"removed":int,
"message":...}`: the calling device gets a fresh token (the response
is the only place it exists) and every other pairing is dropped —
those devices pair again with a new PIN. The caller's OLD token dies
with the rotation.

## 4.0 additions

Every route needs the bearer token. A request refused before its body was
read is answered with `Connection: close`.

### Stack: start / stop everything

`GET /v1/stack` ->
```json
{"running": true, "action": "start", "ok": null, "started": 0, "finished": null,
 "steps": [{"id": "basalt", "name": "Basalt", "state": "working", "message": "loading 12 s"}],
 "services": [{"id": "basalt", "name": "Basalt", "port": 8080, "included": true}]}
```
Step `state`: pending, working, done, failed, skipped. `ok` is null while
running and before the first run.

- `POST /v1/stack/start` / `/v1/stack/stop` -> 202 + the same shape; 409
  `busy` while a run is active. Stop runs in reverse order. The bridge itself
  is never stopped.
- `POST /v1/stack/cancel` skips the steps that have not begun.
- `POST /v1/stack/services {"services": ["basalt", ...]}` sets what is
  included and the order (config key `stack_services`; `[]` = automatic). 400
  for an unknown id or two services on one port.

### Timeline, usage, checkup

- `GET /v1/timeline?limit=100` -> `{"events": [{"n", "t", "kind", "level",
  "text"}]}`, newest first, kept across restarts (max 1000). `level`: info,
  good, warn, bad. `DELETE /v1/timeline` clears it.
- `GET /v1/usage` -> `{"days": [{"day": "2026-12-22", "requests",
  "prompt_tokens", "output_tokens", "gpu_wh", "cpu_wh", "avg_tps"}]}`, 14 days, today
  last.
- `GET /v1/checkup` -> `{"t", "checks": [{"id", "level", "title", "detail",
  "fix"}]}`, worst first. `level`: bad, warn, ok. `fix` is null,
  `{"kind": "service", "id", "action"}` or `{"kind": "stack"}`.

### Chats on every device (4.2)

`POST /v1/chats/sync {"have": {id: updated}, "skip": [id], "deleted": {id: t},
"put": [{"id", "updated", "base", "chat"}]}` ->
`{"t", "newer": [{"id", "updated", "deleted", "chat"}], "wanted": [id],
"conflicts": [...], "more"}`. Times are seconds. `chat` is the app's own
`Conversation`; the bridge stores it unread in `data/chats/`. The app repeats
the call until `newer`, `wanted` and `conflicts` are empty. A `put` whose
`base` is older than the bridge's copy is not saved and comes back in
`conflicts`; the app merges and sends it again.

`POST /v1/app-settings/sync {"values": {key: {"v": any, "t": seconds}}}` ->
all values in the same shape. For each key the later `t` wins.

### Files in chats (4.3)

`POST /v1/chat/jobs` also takes `chat_id` and `tools: {"files": true,
"always_run": false}`. The model then has `write_file`, `edit_file`,
`read_file` and, with `terminal_enabled`, `run_python`. Deltas may carry a step
instead of text: `{"i", "c": "", "r": "", "e": {"id", "kind": "tool"|"file",
"state", "title", "detail", "path", "size", "code", "output", "first_time"}}`;
the same `id` again is an update. `state`: running, waiting, done, failed,
refused, stopped. A `waiting` step is a script that needs
`POST /v1/chat/jobs/{id}/answer {"step", "answer": "allow"|"always"|"deny"}`
(409 when nobody waits; no answer within an hour means no).
Scripts run in the chat's folder with their own Python environment
(`data/chat-python`, made on the first approved script), 180 s at most.
`stats.context_tokens` is prompt + reply of the last round.

`POST /v1/chat/count {"texts": [str], "chat_id", "tools"}` -> `{"tools",
"counts": [int], "exact", "limit"}`: tokens of each text by the model's own
tokenizer (`exact: false` = estimated, the model is off). `tools` is the hidden
part: the guide and the tool descriptions. (4.4)

- `POST /v1/chat/files/{chat}/copy {"from": chat}` for a duplicated chat. (4.4)
- `GET /v1/chat/files/{chat}` -> `{"files": [{"path", "size", "modified"}]}`
- `GET /v1/chat/files/{chat}/content?path=` -> the bytes; `/zip` -> all.
- `POST /v1/chat/files/{chat}?path=` with the raw bytes -> 201 `{"path",
  "size", "text"}`; an existing name gets a number. `DELETE` with `path`, or
  without it for all. Deleting a chat deletes its files.
- `GET /v1/laptop-files` -> `{"folders": [{"id", "name", "path", "exists"}],
  "suggestions": [path]}`; `POST` / `DELETE` `{"path"}` opens or closes one
  (needs `terminal_enabled`; config key `download_folders`).
  `/list?folder=&path=` and `/content?folder=&path=` read. Files and folders
  that usually hold passwords or keys are refused.

### Updates: bridge, Basalt, Hermes

- `GET /v1/updates` -> `{"checking", "checked_at", "components": [{"id",
  "name", "current", "latest", "state", "detail", "notes", "url", "size",
  "reports": [{"title", "url"}]}], "job"}`. `state`: current, available,
  unknown, missing. `reports` = open bug reports naming the new version.
- `job` is null or `{"running", "ids", "steps": [{"id", "component", "title",
  "state", "message", "progress"}], "can_cancel", "started", "finished",
  "ok", "message"}`. `progress` is 0..1 or null. The last job is kept.
- `POST /v1/updates/check` -> 202, runs in the background (also once a day,
  config `updates_check_daily`). `POST /v1/updates/run {"ids": [...]}` -> 202,
  409 while busy. `POST /v1/updates/cancel` works while `can_cancel` is true.
- Order: hermes, basalt, bridge. Basalt is installed next to the old version
  (checksum required), tested with a real question and taken back when it
  fails. The bridge refuses with uncommitted changes, goes back when the new
  code does not load, and restarts; the new copy finishes the job.

### Laptop controls

- `POST /v1/screen/wake`: turns the screen on, answers like `GET /v1/screen`,
  409 when it stays dark. States: ok, dark, saver, locked, asking, no_desktop.
- `GET /v1/outbox`: files for the phone, `{"items":[{id,path,name,t,size,there}]}`.
  `POST {"paths":[...]}` adds, `DELETE /v1/outbox/<id>` puts away. Event `sent`.
- `POST /v1/quick {"action"}`: lock, display_off, display_on, mute, volume_up,
  volume_down, play_pause, next, previous. `dry_run: true` only validates.
- `GET /v1/clipboard` -> `{"ok", "text", "message"}`;
  `POST /v1/clipboard {"text"}`.

These need the signed-in desktop; `/v1/status` says so in `desktop`.

### Other changes

- `POST /v1/security/invite {"name"}` -> 201 `{"token", "name"}`: a separate,
  removable token for another device. Rotate now also replaces the config
  token.
- `/v1/system` samples carry `disk: {"free_gb", "total_gb"}`.
- `/v1/watchdog` has `gpu_alert_c` and `disk_alert_gb`; `/v1/events` has an
  `alert` event `{"kind", "message"}`. A service the owner stopped is left
  alone until it runs again.
- `/v1/backup/import` needs command editing to be on when the file carries
  services or commands (403), keeps the old file as `.bak`, and moves run
  times that lie in the past to the next regular time.
- `gpu[].vram_mb` in `/v1/processes` can be null.
- `/v1/terminal/run` runs PowerShell on Windows, like `/v1/terminal`.

## 4.5: services and monitor

- Service states also include `"stopping"`, `"restarting"` (an action is
  running, `state_elapsed_s` counts it) and `"checking"` (no answer from a
  `status_command` yet; `running` is false and means nothing then).
- `GET /v1/services` never waits for a `status_command`: it returns the last
  answer and renews it in the background.
- Actions on different services run at the same time. Services on one port
  count as one.
- `GET /v1/services/bridge/log` works too; pairing PINs are blanked.
- `GET /v1/system` adds `net {down_bps, up_bps}`, `disk_io {read_bps,
  write_bps}` (bytes per second), `uptime_s`, `gpu.clock_mhz`,
  `gpu.slowed_by` (`"heat"`, `"power"`, null) and `battery.minutes_left`.
  Each can be null.

## 4.6: pictures

A question can name pictures from the folder of its chat (send `chat_id`):
`{"type": "image_url", "image_url": {"url": "chat-file:photo.jpg"}}`. The
bridge replaces it with a data URI (JPEG, PNG, WebP, 20 MB each, the newest
eight of the request); others become a line of text. This works with and
without `tools`.

## 4.8: the guard

`nexcore guard` starts the bridge and starts it again after a crash or when
`/ping` stays silent for about 4 minutes; `nexcore/src/guard.rs` describes how
the two talk. `/v1/status` has `guarded`: false = nobody would restart this copy.
A restart from the app ends the bridge with code 75 and the guard starts it.

A bridge update (5.0: steps `bridge-download`, `bridge-install`, `bridge-start`)
stays "running" until the guard has seen `/ping`, `/v1/status` and
`/v1/services` work for 15 s. If the new version crashes twice or does not answer
in 90 s, the guard puts the old program back and the job ends with `ok: false`.

A pairing token is valid for 365 days after its last use.

## Basalt's web page

`POST /v1/model/page` -> `{"url": "http://100.x.y.z:8444/"}`. Sets up
`tailscale serve --tcp=8444` to 127.0.0.1:8080 the first time. 502 with
`model_page` and a plain message when Tailscale can't do it.

## 5.0: new

- `GET /` (no auth): NexCore in the browser. The page holds nothing; it pairs with
  the PIN like the app.
- `GET /v1/system/stream` -> SSE, event `system` with a sample every 2 s.
- `GET /v1/logs/search?q=&service=&limit=1..1000` -> `{"results": [{"service",
  "name", "line"}], "more": bool}`, newest first for each service. Without
  `service`: all logs, the bridge's own too.
- `GET /v1/chats/search?q=&limit=1..200` -> `{"results": [{"id", "title",
  "updated", "text"}]}`.
- `GET /v1/terminal/run/<id>/stream?after=` -> SSE, `output` events and one `done`,
  each in the shape of `GET /v1/terminal/run/<id>`. That route also takes `wait=1`:
  it answers as soon as there is news, after 20 s at the latest.
- `GET /v1/bridge/stats` -> `{"requests", "average_ms", "slowest": [{"path",
  "count", "longest_ms"}], "ram_mb", "live_streams", "uptime_s"}`.
- `GET /v1/pin` -> `{"pin", "seconds_left"}`, only with the laptop's own token.
- `/v1/status` has `"engine": "rust"`; a backup also holds `automations`.

### Automations

`GET /v1/automations` -> `{"automations": [...], "when": [{"id", "name",
"needs_service"}], "then": [{"id", "name"}]}`. The lists are there to build a form.

`POST /v1/automations` -> 201 `{"automation": {...}}`:
```json
{"name": "optional", "when": "service_crashed", "service": "basalt",
 "then": "notify", "message": "Basalt crashed", "wait_minutes": 5}
```
- `when`: `service_stopped`, `service_crashed`, `service_started` (need `service`),
  `battery_low`, `on_battery`, `plugged_in`, `gpu_hot`, `ram_low`, `disk_low`. The
  last three use the watchdog's limits and need the watchdog switched on.
- `then`: `command` (`command_id`), `service` (`target`, `action` start, stop or
  restart), `stop_everything`, `notify` (`message`; needs ntfy), `sleep`.
- A rule rests for `wait_minutes` (1..1440, default 5) after it ran. One that would
  set itself off again is refused with 400.
- `POST /v1/automations/<id>/toggle` `{"enabled": bool}`, `POST .../run` (now, to try
  it), `DELETE /v1/automations/<id>`. New event on `/v1/events`: `automation`
  `{"id", "ok", "message"}`.

## 5.1: terminals

Real consoles (ConPTY on Windows). They live in the bridge: they go on without a
phone and end with the bridge. All routes need `terminal_enabled` (else 403).

- `GET /v1/terminals` -> `{"terminals": [T], "shells": [{"id", "name"}], "most",
  "home"}`. `POST` `{"shell", "name", "color", "cwd", "command", "cols", "rows"}`
  (all optional) -> 201 `{"terminal": T}`. `command` is typed once the shell is ready.
- T: `id, name, color, shell, shell_name, title, cwd, running, exit_code, created,
  last_output, cols, rows, end, busy, marks, command, command_s, last_command
  {command, exit_code, seconds}, commands, progress {state, percent}, bells, notify,
  watching, pid`. `marks` is false for shells that don't tell where commands begin.
- `GET /v1/terminals/<id>/stream?from=<end>` -> SSE. `reset` `{"d", "end"}`: start
  over, `d` holds the switches that were on already. `data` `{"d", "end"}`: what the
  console printed, escape codes included. `state`: T. `over`: T, nothing more comes.
  Take `end` of the last event as `from` to go on without a gap.
- `POST .../input` `{"data"}`, `.../resize` `{"cols", "rows"}`, `.../clear`,
  `PUT /v1/terminals/<id>` `{"name", "color", "notify"}`, `DELETE`.
- `GET .../file?path=` (relative to its folder), `POST .../file?name=` with the raw
  bytes -> 201 `{"path", "name"}`. It never replaces a file.
- `GET`/`DELETE /v1/terminals/history`, `POST /v1/terminals/order` `{"ids"}`.
- Events: `terminals` (the list changed), `terminal_done` `{"id", "name", "command",
  "exit_code", "seconds", "watching"}` for commands of 10 s and more. The push leaves
  the command out.
- Also new: `POST /v1/open` `{"url"}` (http and https only), quick action `ring`,
  power `delay_s` up to 86400 for all three actions, `pending` in `GET /v1/power`,
  `terminals_open` and `terminals_busy` in `/v1/status`, automations `terminal_done`,
  `terminal_failed` and the action `shutdown`.

## 5.2: files, screen, projects

All routes need `terminal_enabled` (else 403): they can do what a terminal can.
`/v1/laptop-files` stays for apps up to 5.1.

### Files

Paths are whole paths of the laptop. Nothing is ever replaced: a second `a.txt`
becomes `a (2).txt`. Links are listed, but never followed when copying, deleting or
searching.

- `GET /v1/files/places` -> `{"drives": [{"path", "name", "kind", "free", "total"}],
  "places": [{"name", "path"}]}`.
- `GET /v1/files/list?path=` -> `{"path", "parent", "count", "more", "entries": [E]}`, at
  most 5000. E: `name, path, folder, size, modified, hidden, link, secret`. `secret`: may
  hold passwords, so the app asks for Face ID.
- `GET /v1/files/info?path=` -> E and `created, opened, read_only, target`.
- `GET /v1/files/content?path=` -> the bytes. `POST /v1/files/upload?path=<folder>&name=`
  with the raw bytes -> 201.
- `GET /v1/files/text?path=` -> `{"path", "text", "encoding", "crlf", "modified", "size",
  "read_only"}`, up to 2 MB, line ends always `\n`. `PUT /v1/files/text` with the same
  fields saves it; 409 `changed` when `modified` is not the file's (send `"anyway": true`),
  409 `encoding` when the old Windows letters can't hold the text.
- `POST /v1/files/make` `{"folder", "name", "file"}`, `.../rename` `{"path", "name"}` (409
  `exists`), `.../open` `{"path"}` (on the laptop).
- `POST /v1/files/work` -> 202 W. `{"action": "copy" | "move" | "delete" | "zip" | "unzip" |
  "search" | "sizes", "paths", "to", "name", "text", "inside", "forever"}`. `delete` goes to
  the Recycle Bin unless `forever`. `GET /v1/files/work/<id>` -> W: `id, action, state
  (working, done, failed, stopped), done, total, files, name, message, results, largest,
  more`. `POST .../cancel`. Kept for 10 minutes.

### Screen

- `GET /v1/screen` -> `{"state": "ok" | "locked" | "no_desktop" | "unsupported", "message",
  "screens": [{"id", "width", "height", "main"}]}`.
- `GET /v1/screen/frame?screen=&width=&quality=&part=x,y,w,h&seen=&who=` -> a JPEG, and in the
  header `X-Frame` `{"n", "state", "width", "height", "pointer", "part"}`. It answers as soon as
  the picture differs from `seen` (the last `n`), after 8 s with an empty body. A new
  request with the same `who` ends the one before.
- `POST /v1/screen/input` `{"screen", "events": [...]}`: `{"do": "move", "x", "y"}` (0..1),
  `down`/`up` with `button`, `scroll` with `dx`, `dy` (notches), `text`, `key` with `with`
  (ctrl, alt, shift, win). A button that stays down is let go after 10 s of silence.

### Projects

Through `git` and `gh` on the laptop. Never a forced push; pull only fast-forward.

- `GET /v1/projects?fresh=1` -> `{"projects": [P], "folders", "git", "gh"}`. P: `id, name, path,
  branch, upstream, ahead, behind, changes, conflicts, last, github, problem`.
  `POST`/`DELETE /v1/projects/folders` `{"path"}`.
- `GET /v1/projects/<id>` -> P and `files, commits, branches, aside`. `POST` `{"action": "fetch" |
  "pull" | "push" | "commit" | "aside" | "bring_back" | "switch", "message", "files", "branch",
  "new", "aside"}` -> the same with `message`.
- `GET .../diff?file=` or `?commit=` -> `{"text", "more"}`.
- `GET .../builds` -> `{"builds", "workflows"}`, `GET .../builds/<n>` -> `{"state", "jobs"}`,
  `GET .../builds/<n>/log` -> `{"text", "more"}`, `POST .../builds` `{"action": "start" |
  "again" | "failed_again" | "cancel", "build", "workflow", "branch"}`.

## 5.3: inside the laptop

`GET /v1/inside/<what>?days=1..90&fresh=1`. Windows is asked through PowerShell (1 to 5 s),
so answers are kept for a while; `fresh=1` asks again. 502 `inside` with words when it did
not work. Nearly every field can be null.

- `battery`: `there, percent, on_ac, watts_in, watts_out, volt, left_wh, full_wh, design_wh,
  health_pct, cycles, maker, kind, history [{day, full_wh}]`.
- `about`: `maker, model, family, bios, bios_date, cpu, cores, threads, windows, release, build,
  installed, boot, gpus, memory, disks`.
- `problems` (`days`): `[{t, first, count, kind (power, crash, hardware, service, program), level,
  title, more}]`.
- `programs`: `[{name, version, maker, bytes, installed}]`. `updates`: `[{name, id, version,
  available}]` from winget. Installing and removing runs in a terminal (`POST /v1/terminals`).
- `services`: `[{id, name, running, state, start, about, pid}]`. `POST /v1/inside/services` `{"id",
  "action": "start" | "stop" | "restart"}` -> `{"ok", "message"}`; needs `terminal_enabled`.
- `startup`: `{"items": [{place, name, command, on, where}]}`. `POST /v1/inside/startup` `{"place",
  "name", "on"}` -> `{"ok", "message"}`; needs `terminal_enabled`.
- `network`: `adapters, gateway, dns, wifi {name, signal_pct, band}, ping_ms, devices [{name,
  system, ip, online, seen, own, direct}]`. `ports`: `[{port, pid, name, what}]`.
- `POST /v1/inside/speed` -> `{"down_bps", "up_bps", "ping_ms", "used_mb"}`, bytes per second, takes
  about 15 s.
- Automations: `when: "number"` with `metric` (see `numbers` in `GET /v1/automations`), `above`,
  `value`, `minutes`. It speaks once, and again only after the number was fine in between.

### Logs and report

- `GET /v1/logs`: `{logs: [{id, name, path, size, modified, errors, warnings, last_error}]}`,
  counted in the newest 512 KB of each.
- `GET /v1/logs/search?errors=1[&q=]`: only lines that are errors, with or without words.
- `GET /v1/report`: `{text}`. Everything needed to find a fault; secrets are replaced by `****`.
- Timeline kinds new in 5.3: `files`, `project`, `windows`.

## 5.4

`W` = needs the terminal switch.

- `GET /v1/usage?days=1..400`: each day also has `on_s, battery_s, max_temp_c, down_bytes, up_bytes`.
- `GET /v1/files/keeps` -> W `{"keeps": [{id, name, paths, to, mode, at, day, copies, enabled, last_run,
  last_ok, last_message, next_run, made: [{path, t, size, there}], running, share}]}`. `POST` creates one:
  `{name, paths, to, mode: "daily" | "weekly" | "manual", at: "HH:MM", day: 0 (Sunday) .. 6, copies}`.
  `DELETE /v1/files/keeps/<id>` (the zips stay), `POST .../run`, `POST .../enable {"enabled"}`.
- `GET /v1/files/steps` -> W `{"steps": [{id, t, kind: "move" | "rename", what, from, to}]}`, newest first.
  Take back: `POST /v1/files/work {"action": "undo", "step": <id>}`. Nothing is replaced by it.
- `GET /v1/files/versions?path=` -> W `{"versions": [{id, t, size}]}`; `GET /v1/files/versions/<id>?path=` -> `{"text"}`.
- `GET /v1/inside/apps` -> `{"apps": [{name, id}]}`; `POST` W `{"id"}` starts one of them.
- `GET /v1/inside/windows` -> `{"windows": [{id, title, program, pid, small, front}]}`; `POST` W
  `{"id", "action": "front" | "small" | "large" | "close"}`.
- `GET /v1/inside/display` -> `{brightness, mode, modes: [{id, name}]}`; `POST {brightness?, mode?}`.
- Rights: `GET /v1/security/devices` and `/v1/status` have `rights: "all" | "look"`. `POST
  /v1/security/devices/<id> {"rights"}` (never the own one), `POST /v1/security/invite {"name", "rights"}`.
  A device with `look` gets 403 `look_only` for everything but GETs about the laptop's state.
- `GET /v1/security/log?limit=` -> `{"deeds": [{t, first, device, ip, text, ok, count}]}`.


## Ways to the laptop (5.5)

Port 8766 (`home_port`) speaks the same API as 8765, over TLS with a certificate the
laptop makes for itself (`data/home.json`). Clients pin its SHA-256 (`fp`). Only
private addresses are answered. On Windows it opens once the firewall rule "NexCore at
home" exists, which `nexcore up`, `nexcore doctor` or `POST /v1/access/allow` ask for.

- `GET /v1/access` -> `{"home": {"on", "ready", "allowed", "port", "fp"}, "tailscale":
  {"installed", "connected", "state", "keep", "message"}, "addresses": [{"kind", "host",
  "port"?, "scheme"?, "fp"?}]}`. An address without a port is only information. The same
  list is in the answer of `POST /v1/pair`.
- `POST /v1/access` `{"home"?: bool, "tailscale_keep"?: bool}` -> the same.
- `POST /v1/access/allow` -> 202; Windows asks on the laptop's screen.
- `POST /v1/access/tailscale` -> starts Tailscale and connects it, up to 30 s; 502
  `tailscale` says why not (for example a sign-in is needed).

Config: `home_access` (true), `home_port` (8766), `tailscale_keep` (true).


## The model (6.0)

- `GET /v1/engines` -> `{"engines": [{"id", "name", "running", "state", "why", "settings": [{"key",
  "name", "about", "help", "group", "unit", "kind": "switch|onoff|choice|number|text", "options",
  "value"}], "model", "changed", "command"}], "models": [...], "presets": {"active", "list"}, "run"}`.
  The settings come from the start command in services.json (or the script it runs) and from the
  program's own `--help`. `value: null` = the program's own default.
- `POST /v1/engines/<id>/apply` `{"values": {"max-context": "65536", "kv": null}, "model"?: path}` ->
  the run. The new command is saved, the model restarted and asked a test question; when that
  fails, the old command comes back. `GET /v1/engines/run` and the event `engine` say how it goes.
- `POST /v1/engines/presets` (save), `DELETE /v1/engines/presets/<id>`, `POST .../<id>/use`.
- `GET /v1/live` -> `{"asks": [{"id", "who", "since", "tokens", "tps", "state", "can_stop"}], "line",
  "last", "memory", "gate"}`, also as `model` in `/v1/system` and its stream.
  `POST /v1/live/<id>/stop` cuts an answer off.
- Port 8090 (`gate_port`, 0 = off), only on the laptop itself: passes every byte on to the model and
  counts the pieces of the answer. Nothing of the content is kept.
