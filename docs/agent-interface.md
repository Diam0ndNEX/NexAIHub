# Agent interface — what Hermes exposes for tasks, progress and approvals

Recon notes for M14 (Agent screen). Everything below was read from the code
on this laptop (`%LOCALAPPDATA%\hermes\hermes-agent`, checked 2026-12-17) and
from `hermes --help`; nothing is guessed. File references are relative to the
Hermes checkout unless stated.

## 1. The four surfaces Hermes offers

| Surface | What it is | Good for |
| --- | --- | --- |
| CLI (`hermes …`) | one-shot and interactive commands | scripts, cron, sending a message |
| Gateway WebSocket RPC (`/api/ws`) | JSON frames: call methods, receive events | starting tasks, live progress, approvals |
| Dashboard HTTP API (FastAPI, `/api/...`) | REST reads of sessions and config | history, search, stats |
| `hermes proxy` | local OpenAI-compatible proxy to OAuth providers | raw model access, not the agent loop |

The gateway WebSocket RPC is the only surface that covers all three things the
Agent screen needs (start a task, watch steps, answer approvals), so the bridge
uses it. The details of each surface follow.

## 2. CLI

From `hermes --help` (checked 2026-12-17):

- `hermes -z PROMPT` — run one prompt head-lessly.
- `hermes send` — send a message to a configured platform (scripts, cron, CI).
- `hermes gateway attach` — attach a local client: prints the gateway's
  WebSocket URL and a single-use session ticket.
- `hermes gateway tickets` — mint single-use HTTP and WebSocket tickets for a
  client that reaches the gateway over SSH.
- `hermes approvals` — approval-prompt tools (mine history into allowlist
  proposals).
- `hermes chat` / `hermes` — interactive TUI.

Useful for a script, but a TTY-oriented CLI cannot stream steps to the app or
carry approve/deny buttons, so it is not the integration path.

## 3. Gateway WebSocket RPC — the integration path

### 3.1 Transport and handshake

- URL: the dashboard origin + `/api/ws`
  (`hermes_cli/gateway_client.py:44` `gateway_ws_target`).
- Subprotocols: the client offers `GATEWAY_WS_PROTOCOL = "hermes-gateway-v1"`
  plus one ticket subprotocol prefixed `hermes-gateway-ticket.`
  (`hermes_cli/gateway_client.py:17`, `hermes_cli/web_server_boundary.py:224`).
  Browsers cannot set `Authorization` on a WebSocket upgrade, so tickets exist;
  a native client may instead send `Authorization` on the upgrade
  (`hermes_cli/dashboard_auth/routes.py:689`).
- A reconnecting client opens with a folded handshake method `client.hello`,
  which applies the connection's capabilities
  (`hermes_cli/gateway/drain_control.py:99-105`).
- Frames are JSON-RPC-like: the client calls `rpc(method, **params)` and gets
  `{result}` or `{error}` back (`hermes_cli/gateway_client.py:239`).

### 3.2 Method names (confirmed, not guessed)

The interactive allowlist in `hermes_cli/gateway/drain_control.py:99-105`
(`RESTART_WAIT_WS_METHODS`) plus the session commands found in
`hermes_cli/web_routers/` and `gateway/`:

- Lifecycle: `client.hello`, `ping`, `runtime.describe`.
- Sessions: `session.list`, `session.info`, `session.create`,
  `session.activate`, `session.resume`, `session.detach`, `session.mutate`,
  `session.export`, `session.prune`, `session.automation`,
  `session.context_breakdown`, `session.account_usage`.
- Turns: `prompt.submit` (a person's prompt; carries `session_id` — see
  `hermes_cli/gateway_agent.py:912`), `prompt.receipt`, `session.interrupt`.
- Replay: `session.events.since` — read events after a cursor, used to
  re-attach after a reconnect (`drain_control.py:101`).
- Approvals and clarifies: `approval.pending`, `approval.received`,
  `approval.respond`, `clarify.respond`, `clarify.lock`.

### 3.3 Events (progress streaming)

- The gateway pushes event frames on the same socket; the PTY side publishes
  them through `/api/pub` and the dashboard fans them out to `/api/events`
  subscribers on a channel (`hermes_cli/web_routers/chat_ws.py:744-790`) —
  this is the tool-call feed the React sidebar renders.
- Prompt events a client must answer: `approval.request` and
  `clarify.request`; they settle with `approval.settled` / `clarify.settled`
  (`hermes_cli/web_server_session_relay_prompts.py:1-30`).

### 3.4 Approval contract (the approve/deny buttons)

From `hermes_cli/web_server_session_relay_prompts.py`:

- The gateway opens a prompt with an `approval.request` / `clarify.request`
  event and takes the answer through `approval.respond` / `clarify.respond`
  carrying `prompt_id` and `execution_generation`.
- An approval request's fields: `command`, `description`, `choices`,
  `timeout_s`, `edit` (`_APPROVAL_FIELDS`, same file).
- Older clients answer a server-to-client request frame instead (method in
  `PERSON_METHODS`), or send `approval.respond` with just `request_id`; the
  relay fills the canonical fields. Current clients get frames unchanged.
- Approval behaviour is configured by `approvals.mode` in `config.yaml`
  (this project's Hermes uses `approvals.unattended_mode: approve`); a mode
  change refreshes live sessions' indicators
  (`hermes_cli/web_routers/config_env.py:200-217`).

## 4. Dashboard HTTP API (history and reads)

FastAPI app served by `hermes dashboard` (default port 9119,
`hermes_cli/main_dashboard.py:55`; modes `dashboard` or `serve`).

Session routes (`hermes_cli/web_routers/sessions.py`):

- `GET /api/sessions` — list sessions (with ETag/If-None-Match support).
- `GET /api/sessions/search` — full-text search.
- `GET /api/sessions/{session_id}` — one session.
- `GET /api/sessions/{session_id}/messages` — the transcript.
- `GET /api/sessions/{session_id}/timeline` — timeline view.
- `GET /api/sessions/{session_id}/messages/around` — page around a message.
- `GET /api/sessions/{session_id}/messages/{message_id}` — one message.
- `GET /api/sessions/stats`, `GET /api/sessions/empty/count`.

Auth (`hermes_cli/dashboard_auth/`):

- Cookie sessions for browsers; native clients exchange a login for
  `access_token` / `refresh_token` with `"token_type": "Bearer"` and
  `expires_at` (`dashboard_auth/routes.py:189-191`) and send
  `Authorization: Bearer <token>` (`dashboard_auth/request_utils.py:31`).
- `/api/auth/me` reports the current identity; `__HERMES_AUTH_REQUIRED__`
  tells the frontend which scheme the gated API expects
  (`hermes_cli/web_server_dashboard.py:187-233`).
- This laptop's dashboard additionally sits behind basic auth and
  `tailscale serve` (HTTPS in the tailnet) — see the repo README.

## 5. Chosen integration for Nex AI Hub

The bridge (stdlib-only Python) becomes the agent relay, exactly like it
already relays the model server:

1. **`bridge/nexbridge/agent.py`** — a minimal RFC 6455 WebSocket client
   (socket + `hashlib` + `base64` handshake, masked text frames) that holds
   one connection to the Hermes dashboard `/api/ws`, calls
   `client.hello` / `prompt.submit` / `approval.respond` / `session.interrupt`
   and collects event frames. Stdlib-only keeps the project's rule; the
   handshake is ~60 lines.
2. **Bridge endpoints** (same token auth as everything else, token never in
   URLs):
   - `POST /v1/agent/tasks` — start or continue a session with a prompt.
   - `GET /v1/agent/events` — SSE stream of agent events (the bridge
     relays WS frames as SSE, reusing the chat streaming plumbing).
   - `GET /v1/agent/sessions` and `GET /v1/agent/sessions/{id}/messages` —
     history (HTTP reads against the dashboard API).
   - `POST /v1/agent/approvals/{prompt_id}/respond` — approve or deny.
3. **Config** — new keys in `bridge/config.json` (git-ignored, so secrets are
   fine): `agent_url` (dashboard origin) and `agent_token` (Bearer). No
   secrets in logs; the token is never printed.
4. **App** — an Agent screen: session picker, task composer, live step list
   from the SSE feed, approve/deny buttons on `approval.request` events,
   transcript of past sessions. `ObservableObject` + `@Published` like the
   rest of the app.

## 6. Test strategy

- The bridge tests already run a mock HTTP server on a free random port; the
  agent tests add a **mock WebSocket backend** speaking the same frame
  protocol (handshake, `prompt.submit` receipt, `approval.request` event,
  `approval.respond` reply) on another random port.
- **Never start a real Hermes session from tests** — the real dashboard is
  only used manually, like the real llama-server on 8080.
- App-side: pure helpers (event → step view model, approval payload shape)
  get unit tests in `NexAIHubTests`.

## 7. Notes and open items

- The event feed's exact frame schema for tool calls is produced by the
  dispatcher and fanned out via `/api/pub`; the bridge only needs to forward
  frames and render `approval.request` specially, so the Agent screen does not
  depend on the full schema.
- `session.events.since` gives reconnect replay; the bridge should persist a
  cursor per session so the app can re-attach after a relaunch (same idea as
  the chat job resume in M11).
- If the dashboard is down, agent endpoints must fail with a clean
  `lmstudio_unreachable`-style error code (new: `agent_unreachable`) rather
  than hanging — same convention as the engine health checks.