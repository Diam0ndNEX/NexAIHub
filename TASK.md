# TASK: Build "Nex AI Hub" (iPhone + iPad app + laptop bridge)

You are building this project completely by yourself, from start to finish.
Nobody will answer questions. Read this file fully once, then work milestone
by milestone. `PROGRESS.md` is your memory between sessions: read it first in
every new session and update it after every step.

## 1. What we are building

**Nex AI Hub** is a native iOS/iPadOS app (SwiftUI, one IPA for iPhone and iPad)
that lets the owner use the AI models that run in **LM Studio on his Windows
laptop** from his iPhone 17 Pro Max and iPad Pro M5, at home (Wi-Fi) and away
(mobile data, any Wi-Fi) through **Tailscale**.

It has two parts in this one repository:

1. **`bridge/nex_bridge.py`**: a small server that runs on the laptop next to
   LM Studio. Python 3 standard library only (psutil optional). It proxies
   chat to LM Studio, runs generations as resumable jobs, reports system stats
   (GPU, VRAM, CPU, RAM, battery), loads/unloads models via the `lms` CLI,
   browses project files, keeps the laptop awake, and stores synced chats.
2. **`NexAIHub/`**: the iOS app. Chat with streaming, a models screen, a live
   dashboard with charts, a file browser, stats, benchmark, settings. It must
   look beautiful, feel smooth, and every visible feature must really work.

The app only talks to the bridge (one port, one token). LM Studio itself
stays on `127.0.0.1:1234` on the laptop and is never exposed.

```
iPhone/iPad ──(LAN or Tailscale 100.x / MagicDNS)──> nex_bridge.py :8765 ──> LM Studio :1234
                                                           └──> lms CLI, nvidia-smi, files
```

## 2. Fixed facts (do not change)

| Item | Value |
|---|---|
| Project folder | `NexAIHub` (repo root, inside the user's projects folder) |
| GitHub repo | `Diam0ndNEX/NexAIHub` (public is fine; create it if it does not exist) |
| App name on home screen | `Nex AI` |
| Bundle ID | `com.diam0ndnex.nexaihub` |
| Deployment target | iOS 18.0 (runner SDK is iOS 18.5; NO iOS 26 APIs) |
| Language / UI | Swift 5 mode, SwiftUI, `ObservableObject` + `@Published` only |
| Dependencies | NONE (no Swift packages, no CocoaPods). Apple frameworks only |
| Project generation | XcodeGen from `project.yml` (already provided, working) |
| Build | GitHub Actions (provided): `build.yml` builds the unsigned IPA artifact `NexAIHub-ipa` on every push (~1.5 min); `test.yml` runs unit tests on a simulator and checks the app launches without crashing (~7 min), only when the commit message contains `[test]` |
| Bridge | Python 3.10+ stdlib, port 8765, Windows first (must also run on macOS/Linux for tests, with features degrading to null) |
| Laptop | Windows, NVIDIA RTX 5060 8 GB, 32 GB RAM, LM Studio 0.4.x with `lms` CLI |

The provided files already build green: `project.yml`, `.github/workflows/build.yml`,
`NexAIHub/NexAIHubApp.swift` (placeholder), `NexAIHub/Assets.xcassets` (app
icon + colors), `NexAIHubTests/SmokeTests.swift`, `.gitignore`. Keep the icon
and colors. You may edit `project.yml` only to add things (keep all existing keys).

## 3. Documents (read the one you need for the current milestone)

| File | When to read |
|---|---|
| `.clinerules` | Always on. Working rules, build loop, stop rules |
| `docs/BRIDGE_API.md` | M1, M2, and whenever you write app networking code. It is the contract both sides follow exactly |
| `docs/ARCHITECTURE.md` | M3 onwards. App file layout, stores, data models, networking, persistence |
| `docs/DESIGN.md` | M3 onwards. Design system, every screen, UX details, animations |
| `docs/SWIFT_PITFALLS.md` | Before writing Swift, and whenever a build fails |
| `PROGRESS.md` | Start of every session; update after every step |

## 4. CRITICAL safety rule for development

You (the coding agent) are running on the SAME LM Studio on this laptop.
During development you must NEVER:
- call `lms load`, `lms unload`, `lms server stop`, or eject models,
- send chat requests to the real LM Studio (port 1234),
- run the bridge without `--fake-llm` while testing chat, models or load/unload.

Doing any of these would unload or block the model you are running on and the
task would die. All bridge tests use `--fake-llm`. Read-only `lms --help`,
`lms ls --json`, `lms ps --json` and `lms version` ARE allowed (to learn the
real output format). The user tests the real connection at the end.

## 5. Milestones

Work strictly in order. A milestone is DONE only when its "Done when" is true.
After each milestone: final commit with `[test]` in the message, push, wait for both Build IPA and Tests, update PROGRESS.md.

### M0: Pipeline proof
- Create the GitHub repo `Diam0ndNEX/NexAIHub` if missing, push the provided files to `main`.
- Done when: Build IPA run is green with artifact `NexAIHub-ipa`, and a commit with `[test]` gives a green Tests run.

### M1: Bridge core (`bridge/`)
Implement in `bridge/nex_bridge.py` (one file is fine, or a small package `bridge/nexbridge/` plus `nex_bridge.py` entry):
- Config file `bridge/config.json` created on first run (token, port, LM Studio URL, `lms` path, file roots), see BRIDGE_API.md section 2.
- Startup banner: version, LAN IPs, Tailscale IP/name (if `tailscale` CLI exists), port, 6-digit pairing PIN, token hint.
- Endpoints: `/ping`, `/v1/pair`, `/v1/status`, `/v1/system`, `/v1/system/history`, `/v1/models`, `/v1/models/load`, `/v1/models/unload`, `/v1/server/start`, chat jobs (`/v1/chat/jobs*`) with SSE streaming and resume, cancel.
- `--fake-llm` mode: fake models, fake load/unload, fake streaming (reasoning part, then a markdown answer with a code block, ~30 tokens/s), so everything is testable without LM Studio.
- `bridge/test_bridge.py`: starts the bridge in `--fake-llm` mode on a free port with a temp data dir and tests every endpoint: auth required (401 without token), pairing with PIN (and lockout after 5 wrong PINs), status, system (keys present, values may be null), models, load/unload (fake), job streaming, **resume** (disconnect after 10 deltas, reconnect with `from=10`, final text equals `GET /v1/chat/jobs/{id}` content), cancel.
- Done when: `python bridge/test_bridge.py` prints `ALL BRIDGE TESTS PASSED` on this Windows laptop. (No CI needed for bridge-only changes, but still commit and push.)

### M2: Bridge extras
- Files: `/v1/files/roots|list|read|write` with strict path safety (no `..`, no symlink escape, no absolute paths, size limits, text only).
- Conversation sync store: `/v1/conversations*` (JSON files in `bridge/data/conversations/`, last-write-wins, tombstones).
- Keep-awake: `/v1/keepawake` + automatic keep-awake while a job runs and while a client was seen in the last 2 minutes (setting). Windows `SetThreadExecutionState`, no-op elsewhere.
- LM Studio helper: if LM Studio server is unreachable and `auto_start_server` is true, run `lms server start` once (production only, never in tests).
- Scripts: `bridge/start_bridge.bat`, `bridge/install_autostart.bat` (puts a shortcut into the Windows Startup folder via PowerShell), `bridge/open_firewall.bat` (adds an inbound rule for TCP 8765, needs admin, explains itself).
- Extend `test_bridge.py`: files (list/read/write, traversal attempts rejected with 403), conversations (put/get/list since/delete/409 on older write), keepawake toggle.
- Done when: `ALL BRIDGE TESTS PASSED` again.

### M3: App foundation
Read ARCHITECTURE.md and DESIGN.md fully first.
- Design system (`DesignSystem/`): colors, gradients, typography, spacing, reusable components (GlassCard, StatTile, PillBadge, GradientButton, ShimmerView, EmptyStateView, ConnectionBadge), haptics helper, animation constants.
- Core: `KeychainStore`, `SettingsStore`, `BridgeClient` (async/await, JSON, auth header, timeouts, typed errors), `SSEParser` (pure, unit tested), `ConnectionManager` (multiple endpoints, parallel `/ping` probe, picks best, `NWPathMonitor` re-probe, latency, status).
- Onboarding/pairing: welcome screen -> "Find my laptop" (scan local /24 subnet for `/ping` on 8765, max 2 s) -> enter 6-digit PIN -> store token + all addresses; plus "Enter manually" (host, port, token) and `nexai://pair?...` URL handling.
- App shell: `TabView` with `.tabViewStyle(.sidebarAdaptable)`: Chats, Models, Dashboard, Files, Settings. Each tab shows a real empty state until its milestone.
- Unit tests: SSE parser, endpoint selection logic, settings round-trip.
- Done when: CI green, launch check OK.

### M4: Chat core
- Conversation list (sidebar column on iPad, list on iPhone) with title, last message preview, relative date, model name; new chat button.
- Chat screen: messages, composer (multi-line, send, stop), streaming through bridge jobs with resume after network loss/app background, throttled UI updates (max ~20/s), auto-scroll that stops when the user scrolls up + "jump to bottom" button.
- Markdown renderer (own, no dependencies): headings, paragraphs, bold/italic/inline code/links, lists, quotes, tables, rules, fenced code blocks with language label, syntax highlighting and Copy button.
- Reasoning: show `reasoning` deltas and `<think>...</think>` content as a collapsible "Thinking" block (collapsed after it ends, shows duration).
- Per-message stats line: TTFT, tokens/s, tokens, duration, model; tap for details.
- Local persistence (JSON files), auto title from first user message (trimmed), model picker in the chat header (loaded models first).
- Unit tests: markdown block parser, think-tag splitter, syntax highlighter tokens, conversation JSON round-trip.
- Done when: CI green.

### M5: Chat power features
- Message actions (context menu + swipe/long-press): copy, share, edit & resend (user msgs), regenerate (assistant), delete, read aloud (`AVSpeechSynthesizer`).
- Presets: system prompt + parameters (temperature, top_p, top_k, min_p, repeat_penalty, max_tokens, context hint). Built-in presets: "Coding", "Precise", "Creative", "Default (use LM Studio settings)". Per-chat override sheet.
- Attachments: text/code files via `fileImporter` (inline as fenced block with filename), images via `PhotosPicker`/camera (sent as `image_url` data URL; show warning if model is not vision capable), paste.
- Context meter: estimated prompt tokens vs model context length; when over 85%, offer "trim oldest" or "start new chat with summary".
- Conversation search (titles + content), pin, rename, delete (with undo), export as Markdown (share sheet).
- Voice input: hold mic button -> `SFSpeechRecognizer` on-device dictation into the composer.
- Done when: CI green.

### M6: Models, Dashboard, Stats, Benchmark
- Models tab: list from `/v1/models` (name, quant, size, params, loaded badge, vision badge), search, load sheet (context length slider/presets 8K-128K), unload, unload all, LM Studio server status + start button, progress UI while loading (it can take minutes).
- Dashboard tab: connection card (endpoint type LAN/Tailscale, latency), loaded model card, live tiles (GPU %, VRAM used/total, GPU temp, GPU W, CPU %, RAM, laptop battery + charging) refreshed every 2 s while visible, Swift Charts history (last 10 min from `/v1/system/history`), warnings (VRAM > 95%, GPU temp >= 87 C, laptop on battery), keep-awake toggle.
- Stats: every finished generation is stored locally (model, ttft, tok/s, tokens, date). Stats screen: averages per model, tokens today/week, chart of tok/s over time.
- Benchmark: fixed prompt (short + medium), runs through a job, shows TTFT and tok/s, saves to history, compare with previous runs.
- Done when: CI green.

### M7: Files
- Files tab: roots from `/v1/files/roots`, folder navigation with breadcrumbs, icons by file type, sizes, dates, search in current folder, file viewer with line numbers + syntax highlighting, "Ask about this file" (new chat with file attached), "Attach to current chat", edit and save small text files (conflict check via `expected_modified`).
- Done when: CI green.

### M8: iPad excellence and polish
- iPad: three-column layouts where useful, keyboard shortcuts (`.keyboardShortcut`): Cmd+N new chat, Cmd+Return send, Cmd+. stop, Cmd+K search, Cmd+1...5 tabs, Cmd+, settings; multiple windows (each window its own selected chat), drag & drop files/images onto the chat, pointer hover effects, context menus everywhere.
- iPhone: composer above keyboard, swipe actions, haptics, pull to refresh.
- Polish: all empty, loading, error and offline states designed (DESIGN.md section 7); animations; Dynamic Type; VoiceOver labels; light and dark mode both look right (dark is default theme).
- Done when: CI green.

### M9: Sync, offline, extras
- Chat sync through `/v1/conversations` so iPhone and iPad show the same chats (sync on launch, on foreground, after each finished message; last-write-wins; tombstones). Offline: everything readable, sending shows a clear offline state and queued message option.
- Local notification when a generation that was running while the app was in background finishes (poll job state on foreground; also schedule via background task when possible).
- App Intent "Ask Nex AI" (App Intents in the main app target, no extension) that opens the app with a prompt.
- Settings screen complete: connections (edit, re-pair, remove, test), appearance (theme, accent, text size in chat, code font size), chat defaults (preset, model, send with Return on iPad), data (export all chats, clear cache), about (versions of app + bridge).
- Done when: CI green.

### M10: Final quality pass
- Go through the checklist in section 6 file by file; fix everything.
- Write `README.md` (user setup guide, see section 7).
- PROGRESS.md final summary with: all milestones, final green run id, known limitations.
- Done when: CI green and checklist all ticked in PROGRESS.md.

## 6. Final checklist (tick in PROGRESS.md during M10)
- [ ] Every button/menu item does something real (no placeholders, no TODO in code: `grep -rn "TODO\|FIXME\|fatalError(" NexAIHub` returns nothing important).
- [ ] No force unwraps on network data; all network errors show a friendly message with Retry.
- [ ] Streaming survives: app backgrounded 30 s, Wi-Fi to mobile data switch (resume with `from`).
- [ ] Stop button cancels on the laptop (job cancel endpoint), not just in the UI.
- [ ] Token stored in Keychain, never in UserDefaults or logs.
- [ ] Bridge rejects requests without the token; file access cannot escape roots.
- [ ] Long chats (500 messages) scroll smoothly (LazyVStack, throttled updates, markdown parsed once per finished message, cached).
- [ ] iPad: sidebar, keyboard shortcuts, multiwindow, drag & drop work. iPhone: all screens fit, nothing under the Dynamic Island or home indicator.
- [ ] Dark and light mode, Dynamic Type up to XXL do not break layouts.
- [ ] All unit tests and all bridge tests pass.

## 7. README.md must contain (user guide, simple English)
1. Laptop: install Python 3.12 (check "Add to PATH"), copy `bridge` folder or use the repo, run `bridge\start_bridge.bat`, allow firewall (or run `open_firewall.bat` as admin), optional `install_autostart.bat`.
2. LM Studio: Developer tab -> start the server (port 1234, local only is fine). The bridge can start it automatically.
3. Remote access: install Tailscale on the laptop and on iPhone/iPad, log in with the same account, enable MagicDNS; the app uses the laptop's Tailscale name automatically after pairing. Mention: Tailscale VPN must be on on the phone when away.
4. Install the IPA: download artifact `NexAIHub-ipa` from the latest green run, unzip, sign with your certificate, install.
5. Pairing: same Wi-Fi first time -> "Find my laptop" -> enter the PIN shown in the bridge window.
6. Troubleshooting table: not found on LAN, works at home but not away, 401, LM Studio not running, slow speed, laptop sleeps.
