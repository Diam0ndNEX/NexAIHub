# Changelog

Plain lines for you as the user — newest version first. This same file
is bundled into the app: Settings > What's new shows it, and after an
update the newest entry is shown once on first launch.

## 2.0.3 - 2026-12-19

- Added: Settings > "Pair or re-pair a laptop". Re-pairing no longer
  needs onboarding or deleting the app — if the bridge ever rejects
  your stored token, re-pairing the same laptop refreshes it in place.
- If your phone currently shows "token rejected" (401) everywhere:
  that is the bug below. Update to this build, then re-pair once from
  Settings (you will get a fresh PIN from the laptop).
- Fixed (behind the scenes): the bridge's test suite shared the real
  data folder and one test run wiped the phone's pairing. Tests now
  run in a temporary folder; the real pairings survive every run.
- Faster Services screen: the bridge checks all processes in one
  system call instead of one per service (3-6 s down to ~1 s).
- Fixed: the "Disk free space" button used wmic, which Windows 11
  removed — it returned exit 1 with no output. It now uses
  PowerShell/CIM and shows free/total GB per drive.
- Terminal is ON, and the real services.json / commands.json were
  created — the "services.json is missing" note is gone.
- Pairing no longer advertises a duplicate endpoint.

## 2.0.2 - 2026-12-19

- Fixed: after a successful manual connect the app stayed on the
  onboarding screen ("it said it worked but nothing changed"). Manual
  pairing now finishes onboarding, and a stored connection is treated
  as onboarding done — so your existing pairing takes you straight to
  the Services screen with this build, no re-pairing needed.
- Note: connect with HTTPS on. Plain HTTP to the Tailscale port
  (8443) answers "HTTP 400" — that is the Tailscale proxy, not the
  bridge.
- The bridge now reports the same version as the app (2.0.2), so the
  "bridge is outdated" warning goes away — the bridge on the laptop
  had to be restarted once to pick this up (done: ops\start-bridge.ps1).

## 2.0.1 - 2026-12-19

- Fixed: every connection attempt failed with "BAD URL" before reaching
  the laptop — the app built request addresses without the leading
  slash, which iOS rejects when a host is set. That is why pairing
  never worked. Pairing, connecting and every screen now actually
  reach the bridge.
- Connecting reminder: the bridge only listens on 127.0.0.1:8765, so
  the LAN scan (10.0.0.x) still finds 0 bridges — by design, not a
  bug. Run ops\pin.ps1 on the laptop and use the address + PIN it
  prints: host legion15ahp10.tail625cd0.ts.net, port 8443, HTTPS on
  (the phone needs Tailscale running).

## 2.0.0 - 2026-12-19

- Nex AI has a new job: the control panel for your laptop. The chat,
  files, models and agent screens are gone — the Hermes app does chat
  and agent work better.
- New Services screen (the main screen): start, stop and restart
  Basalt, llama-server, the Hermes gateway and dashboard, Tailscale
  and the bridge itself, with running state, port, PID, uptime and the
  last lines of each service's log. Stop and Restart ask first and say
  what they will interrupt.
- Basalt and llama-server share port 8080: starting one while the
  other runs explains that and offers to stop the other first.
- New Stats screen: available RAM big and colour-coded (warns under
  1.5 GB, red under 1 GB), GPU temperature and VRAM, CPU, and
  battery — with a "running on battery" warning, because your charger
  is unreliable.
- Model speed is now visible: prompt-read and generation t/s plus
  drafts-accepted, read from Basalt's log, with a small history chart.
- New Commands screen: your saved laptop commands as buttons. The app
  only ever sends the command's id, never its text, and shows the
  output. Commands marked "confirm" ask before running.
- New Terminal tab: type a PowerShell command from your phone and see
  the output. It stays off until you set terminal_enabled in the
  laptop config, it asks before every command, and it only runs behind
  your token over Tailscale — nothing is exposed to the internet.
- Emergency chat: one conversation straight to the model on your
  laptop for when the Hermes app is down. Streaming, t/s under each
  reply, a "New chat" button, nothing saved long-term, and the
  thinking-text handling from the old chat is kept.
- Real version numbers: the app is 2.0.0 and every CI build gets its
  own build number, so two IPAs can always be told apart. Settings
  shows "version (build)" for the app and the bridge, and tells you in
  plain words which one to update when they don't fit together.
- The service list, saved commands and the terminal switch live in
  config files on the laptop (services.json, commands.json,
  config.json) — change them without a new app build. Example files
  are committed; the real ones are git-ignored.
- The bridge reports its own version, and the app's end-of-milestone
  routine now bumps versions and writes a changelog entry.

## 1.0.0 - 2026-12-13

- First release: chat with your laptop's model, file and code
  browsing, a system dashboard, an agent relay, pairing with a 6-digit
  PIN over Tailscale or the LAN, rate-limited tokens, and a shareable
  activity log.