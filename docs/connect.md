# Connecting the phone

Everything needed to pair an iPhone/iPad with the Nex Bridge — from the
laptop and from anywhere on the tailnet. (M17, "connect me".)

## The addresses

| What | Address | Notes |
|---|---|---|
| Bridge, local | `http://127.0.0.1:8765` | what the bridge binds (`bind_host`) |
| Bridge, public | `https://legion15ahp10.tail625cd0.ts.net:8443` | Tailscale serve, tailnet only — **never funnel** |
| Hermes dashboard | `https://legion15ahp10.tail625cd0.ts.net` (443 → 9119) | looks almost like the bridge's address; **not the bridge** |
| llama-server | `http://127.0.0.1:8080/v1` | the model server (engine `"llamacpp"`) |
| LM Studio | `127.0.0.1:1234` | the other engine; never exposed |

The public address exists because of:

```
tailscale serve --bg --https=8443 http://127.0.0.1:8765
```

Port 443 belongs to the Hermes dashboard (9119). The two addresses look
almost identical — the wrong one once sent the phone to the dashboard.

## config.json (`bridge/config.json` — git-ignored, holds the token)

- `"public_url"` — the address the phone should use (default `""`).
  `ops\doctor.ps1` fills it from `tailscale serve status` when it can
  detect the 8443 entry. `/v1/status` reports it (plus `bind_host`).
- `"engine"` — `"llamacpp"` (llama-server on 8080) or `"lmstudio"`
  (1234). Pre-M12 configs can still say `"lmstudio"` while
  llama-server is the engine that actually answers;
  `ops\start-bridge.ps1` fixes just that key (UTF-8 without BOM,
  everything else exactly as it is — `nexbridge\fixconfig.py`).
- `"token"` — never printed, never logged, never committed.

## The pairing PIN

- 6 digits. The bridge prints them as a box in its console; with the
  ops scripts that console is `bridge\data\bridge.log` (the token never
  goes in).
- Rotates every 10 minutes (the bridge's pin loop) and after 5 wrong
  tries — `/v1/pair` then answers 429 for ~60 s.
- `ops\pin.ps1` reads the **newest** box from the log and prints the
  public address + the current PIN.
- The app's manual connect takes **address + PIN** (host, port, HTTPS),
  pairs through `/v1/pair` and stores the received token in the
  Keychain — the 43-character token is typed never again (the token
  field stays as an advanced option). LAN scanning can't work away from
  home; PIN manual connect works from anywhere on the tailnet.
- Link form: `nexai://pair?url=<address>&pin=<pin>` opens the app
  prefilled (`NexAIHubApp` handles it; RootView sheets ManualConnectView).

## The ops scripts (run from the repo root)

- `ops\doctor.ps1` — checks config (token masked), ports
  8765/8443/8080/1234/9119, the local `/ping`, `tailscale serve status`
  and the bridge's status issues. May create the 8443 serve entry (with
  the exact command above, **never funnel**) and fill an empty
  `public_url`.
- `ops\start-bridge.ps1` — starts the **real** bridge hidden and
  detached (survives agent restarts); never a second copy (probes
  `/ping` first); console output including the PIN boxes goes to
  `bridge\data\bridge.log`; fixes a stale/missing `"engine"` key.
- `ops\stop-bridge.ps1` — stops only the bridge process.
- `ops\pin.ps1` — prints the public address + the current PIN; says so
  when the bridge isn't running.
- `bridge\install_autostart.bat` — puts a hidden-startup shortcut in
  the Startup folder (no administrator rights). Run it once; the bridge
  then starts at sign-in.

These scripts may run the real bridge — the exception to the
`--fake-llm` only rule (AGENTS.md §7). Everything else about
llama-server, ports 8080/1234, the gateway and the dashboard stays as
it was.

## The "connect me" flow (AGENTS.md §9)

1. Run `ops\doctor.ps1`; fix what the scripts allow (start the bridge).
2. Run `ops\pin.ps1`.
3. Answer with the address + the PIN + the note that the PIN is valid
   for about 10 minutes.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| App: "Your laptop did not answer the ping." | bridge off | `ops\start-bridge.ps1` (or sign in — autostart) |
| App: "Something answered, but it isn't the Nex Bridge…" | wrong address — e.g. the Hermes dashboard on 443/9119 answered | use `https://legion15ahp10.tail625cd0.ts.net:8443` |
| Pairing: 403 wrong PIN | PIN rotated since you read it | `ops\pin.ps1` → newest PIN |
| Pairing: 429 after several wrong tries | 5 wrong tries rotated the PIN; ~60 s cooldown | wait, then `ops\pin.ps1` |
| Chat fails; status says engine `"lmstudio"` but llama-server answers | stale config key | `ops\start-bridge.ps1` fixes it; confirm with `ops\doctor.ps1` |
| Phone on the tailnet can't connect, laptop can | 8443 serve entry missing | `ops\doctor.ps1` creates it (never funnel) |
| Status issue: file root outside the project folder | `roots` point above NexAIHub | adjust `"roots"` in config.json (files still work) |
| App: "Can't reach your laptop" after pasting the full address | the host field held `https://…`, so the URL became `https://https://host…` | host without the scheme; pasting a full URL works from the build with the normalize fix |
| pin.ps1 shows the same PIN a long time; pairing: 403 wrong PIN | rotating PIN boxes were block-buffered and never reached bridge.log | printers flush now; restart the bridge if the log ends at an old box |
| `pin.ps1` prints no PIN | `bridge.log` has no box (bridge started outside the scripts) | restart via `ops\start-bridge.ps1` |
| Status issue: loopback bind, no `public_url` | `public_url` never filled | `ops\doctor.ps1` fills it from `tailscale serve status` |
| Two bridge processes after a start | a venv launcher trampoline (parent + real python) | harmless — `stop-bridge.ps1` stops both |