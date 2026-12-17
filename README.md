# Nex AI Hub

Chat with the AI models on your own laptop, from your iPhone or iPad.

**Nex AI** is a native iOS/iPadOS app, and **nex_bridge.py** is a small server
that runs next to LM Studio on your Windows laptop. The app only talks to the
bridge (one port, one token); LM Studio itself stays on the laptop and is never
exposed.

```
iPhone/iPad ──(LAN or Tailscale)──> nex_bridge.py :8765 ──> LM Studio :1234
```

What you get: streaming chat that resumes after network loss, presets,
attachments, voice input, a models screen (load/unload via `lms`), a live
dashboard (GPU/VRAM/CPU/RAM/battery + charts), a file browser for your project
folders, stats and benchmark, chat sync between devices, and an
"Ask Nex AI" shortcut.

## 1. Laptop setup

1. Install **Python 3.12+** (tick *Add Python to PATH* during install).
2. Copy the `bridge` folder to the laptop, or use this repo.
3. Double-click `bridge\start_bridge.bat`. A window opens with a 6-digit
   pairing PIN and the addresses the app can reach.
4. Allow it through the firewall the first time — or run
   `bridge\open_firewall.bat` as administrator once.
5. Optional: `bridge\install_autostart.bat` adds a shortcut to the Windows
   Startup folder, so the bridge starts with the laptop.

`config.json` is created on first run (token, port, file roots). It holds your
token, so keep it out of git (it is ignored already).

## 2. LM Studio

Open LM Studio → **Developer** tab → start the server (port 1234, local only is
fine). The bridge can start it automatically (`auto_start_server` in
`config.json`). Models are loaded/unloaded through the `lms` CLI, which must be
on the PATH (LM Studio installs it).

## 3. Remote access (Tailscale)

1. Install **Tailscale** on the laptop and on the iPhone/iPad; log in with the
   same account.
2. Enable **MagicDNS** in the Tailscale admin console.
3. After pairing, the app uses the laptop's Tailscale name automatically.
4. When away from home, the **Tailscale VPN must be on** on the phone.

### HTTPS with `tailscale serve`

The bridge binds to `127.0.0.1` by default (config key `bind_host`), so only
the laptop reaches it directly. To serve it over HTTPS inside your tailnet,
run on the laptop:

```bash
tailscale serve --bg --https=443 8765
```

This proxies `https://<machine>.<tailnet>.ts.net` (port 443) to
`http://127.0.0.1:8765` with a Tailscale-issued certificate. Check with
`tailscale serve status`; remove with `tailscale serve reset`.

Never use `tailscale funnel` — that exposes the bridge to the internet; it
stays tailnet-only. In the app, connect manually with host
`<machine>.<tailnet>.ts.net`, scheme **https**, port **443**.

To serve the whole LAN instead, set `"bind_host": "0.0.0.0"` in
`bridge/config.json`.

## 4. Install the app (IPA)

The app is built by GitHub Actions:

1. Open the latest green **Build IPA** run on the `main` branch.
2. Download the `NexAIHub-ipa` artifact and unzip it.
3. Sign the IPA with your certificate and install it on the device.

Bundle ID: `com.diam0ndnex.nexaihub`. Requires iOS 18 or newer.

## 5. Pairing

1. Be on the same Wi-Fi as the laptop for the first time.
2. Open **Nex AI** → *Find my laptop* (scans the local network for up to 2 s).
3. Enter the 6-digit PIN shown in the bridge window.
4. Done — the token is stored in the Keychain. You can also pair manually
   (host, port, token) or via a `nexai://pair?...` link.

## 6. Troubleshooting

| Problem | Fix |
|---|---|
| Laptop not found on LAN | Same Wi-Fi? Firewall allows TCP 8765 (run `open_firewall.bat` as admin)? Is the bridge running? |
| Works at home but not away | Tailscale on the phone? Same account? MagicDNS enabled? |
| 401 / unauthorized | Token mismatch — re-pair, or copy the token from the bridge window into manual pairing. |
| LM Studio not running | Start the server in LM Studio's Developer tab, or enable `auto_start_server`. |
| Slow generation | Try a smaller model or smaller context length; watch the dashboard for VRAM pressure. |
| Laptop sleeps | Keep-awake is on by default while a job runs; check the dashboard toggle and Windows power settings. |

## Development

- `bridge/` — Python 3.10+ stdlib server. Tests: `python bridge/test_bridge.py`
  (runs against `--fake-llm`, no LM Studio needed).
- `NexAIHub/` — SwiftUI app, zero dependencies, XcodeGen (`project.yml`).
- CI: **Build IPA** on every push to `main`; **Tests** when the commit message
  contains `[test]`.
- Docs: `docs/BRIDGE_API.md` (the contract both sides follow),
  `docs/ARCHITECTURE.md`, `docs/DESIGN.md`, `docs/SWIFT_PITFALLS.md`.
  Milestone status lives in `PROGRESS.md`.