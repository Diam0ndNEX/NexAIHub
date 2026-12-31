# PROGRESS

## Milestones
- [x] M0 - Pipeline proof (repo + Build IPA green + Tests green)
- [x] M1 - Bridge core (auth, pairing, status, system, models, chat jobs + resume, fake mode, tests)
- [x] M2 - Bridge extras (files, conversation sync, keep-awake, scripts, tests)
- [x] M3 - App foundation (design system, client, SSE, connection manager, onboarding, tab shell)
- [x] M4 - Chat core (list, streaming jobs, markdown, code, thinking, stats, persistence)
- [x] M5 - Chat power features (actions, presets, attachments, context meter, search, voice)
      - [test] dc037b2 -> Tests 49329061371 SUCCESS (74 tests, 0 failures)
- [x] M6 - Models, Dashboard, Stats, Benchmark
      - [test] be4ebea -> Build 49473407517 + Tests 49474490590 SUCCESS
      - failed builds fixed along the way: 49459967002 (SystemSample
        Identifiable), 49462131476 (Task.detached await), 49470416996
        (private cases), 49472719040 (recordBenchmark tuple), 49473125546.
- [x] M7 - Files (roots, breadcrumbs, viewer, editor, ask-about-file)
      - code written by Cline in d42bd52 (checkpoint before Hermes):
        Features/Files/FilesView.swift + FileViewerView.swift,
        Stores/FileStore.swift + AppRouter.swift, NexAIHubTests/FileViewerTests.swift,
        wired into MainTabView / NexAIHubApp / ChatController (staged attachments)
        / ChatsView (openConversationRequest) / Attachments.swift.
      - Build 49816121624 (7b333bb) SUCCESS - first CI run of the M7 code, no fixes needed.
      - [test] 5b16e1c; its Tests run 49824135535 found 2 FileViewerTests
        CRLF failures - fixed in M8 (CodeLines.split rewrite).
- [x] M8 - iPad excellence and polish
      - ChatsView: iPad NavigationSplitView (list + chat detail, per-window
        selection) with iPhone NavigationStack fallback; searchable, Cmd+N
        new chat, Cmd+K search, connection badge, pull-to-refresh, date
        sections, swipe pin/rename/delete + undo, context menu, export sheet.
      - Shortcuts: Cmd+1..4 tabs + Cmd+, settings (MainTabView); Cmd+N/Cmd+K
        (ChatsView); Cmd+Return send / Cmd+. stop (ChatView).
      - Multiwindow: per-window AppRouter (RootView) - independent tab +
        open-conversation state per window.
      - Drag & drop onto the chat pane (URL/Data/String drop destinations +
        cyan highlight); Files rows drag FileDragItem JSON; FileStore.readText
        reads without opening the viewer.
      - Context menus: chat rows, file rows (Open / Ask about this file /
        Attach to chat), model rows (Load details / Unload / Copy key);
        messages already had Copy (M5).
      - Hover highlights on chat/file/model rows; pull-to-refresh on all tabs.
      - Motion tokens now honour Reduce Motion; dead placeholder views and
        unused sheet state removed from MainTabView.
      - Fixed CodeLines.split CRLF handling (components(separatedBy:
        .newlines) split CR and LF separately; now CRLF = one boundary).
      - CI: runs-on switched macos-15 -> macos-latest (queue congestion);
        simulator picker fixed to resolve via `xcodebuild -showdestinations`
        (89b9ccf) after an iOS 26 runtime drift failure (49909936918).
      - VERIFIED: Build 49919350204 + Tests 49919550266 SUCCESS on d722a66
        (M8 code complete; 84 tests incl. ConversationSyncTests green).
- [x] M9 - Sync, offline, notifications, intents, settings
      - M9-A (d722a66): ConversationStore.sync() - LWW merge against
        /v1/conversations (pure ConversationSync helpers + tests), dirty
        queue, tombstones; sync on foreground + pull-to-refresh; 409
        conflict self-heals on the next pull.
      - M9-B (844094a): local notification when a generation finishes in
        the background (NotificationService, lazy authorization on first
        send) + "Ask Nex AI" App Intent (AskNexRequestStore handoff: new
        chat, prefilled draft, optional immediate send).
      - M9-C (this commit): accent color setting (cyan/violet/indigo,
        DESIGN.md stops) applied via RootView .tint; chat defaults (default
        model + default preset honoured at chat creation); Send with Return
        wired into the composer (onSubmit -> sendDraft); data export
        (ShareLink JSON of all chats) + clear cache; live bridge version in
        Settings > About (from the probe /ping); connection rename + test
        in the ConnectionsSheet context menu; sync after each finished
        message.
      - VERIFIED: Tests 49954197703 SUCCESS on c359ac0. Build IPA runs
        49950555121/49942096533/49940982557 "failed" with zero-step
        cancelled jobs - the runner-capacity issue, not code (same pool as
        the successful 49919350204 on d722a66); re-run dispatched.
- [x] M10 - Whole-project review + final pass (every line, 60 Swift files +
      11 bridge modules + 13 test files + project.yml)
      - 11 fixes found by the review, in one commit:
        1. ChatController.send -> @discardableResult Bool (rejects empty,
           offline, no-client sends instead of silently doing nothing).
        2. jobId now persisted on the streaming message -> the Stop and
           Resume buttons actually reach the laptop job.
        3. resetStreamingContent on re-attach so a from=0 replay cannot
           duplicate text (bridge replays from an offset).
        4. ChatView.sendDraft restores staged attachments when send rejects.
        5. StatsStore.finish(stats:modelKey:) - a cancelled job (nil stats)
           no longer records a fabricated zero history entry.
        6. MainTabView intent handoff honours the conversation's preset
           (PresetLibrary.resolve) instead of always the default.
        7. StatsView benchmark delta compared each run against the newer
           run above it; now compares against the older one (runs is
           newest-first).
        8. MessageSpeaker became its AVSpeechSynthesizerDelegate - the
           speaker icon no longer sticks on after speech finishes.
        9. filesapi.read_text capped content at head+max_bytes; now the
           total is capped at max_bytes.
       10. jobs._fail now releases keep-awake when nothing is running
           (parity with _finish; previously only the done path did).
       11. server.py send_error -> reply_error: the override violated
           BaseHTTPRequestHandler.send_error's contract (Liskov); the
           built-in 501 path stays intact.
      - Bridge suite re-run after the Python fixes: ALL BRIDGE TESTS PASSED.
      - Notes kept unpatched (cosmetic/edge): ChatsView undo-banner timer
        can race on rapid deletes; FileShareView rewrites its temp file on
        body re-render; ChatExporter folds non-ASCII titles to "-"; HEAD
        responses carry a body under keep-alive (URLSession tolerates);
        /v1/status shells `lms ps` per poll (no cache); Bridge.pin_conversation
        is unrouted (pinning rides the whole-object PUT).
- [x] M11 - Hardening
      - [x] Files API: default root = the project folder; secret files
            blocked by name/pattern in list/read/write (403); tests for
            traversal, junctions, capitalisation, trailing dots/spaces
            and NTFS ADS (1ab89f7).
      - [x] Cancel before the first token: chat_stream polls the socket
            in 0.5 s slices (should_stop honoured during long waits),
            upstream connection closes in finally, 600 s silence cap;
            fake TTFT sliced; slow-upstream unit test on a free port
            (a1b054b).
      - [x] BridgeClient builds one URLSession in init (request timeout
            15 s, resource timeout >= 700 s, no cache/cookies);
            ConnectionManager caches the client per (host, port, token)
            (a0580be).
      - [x] Store: pairing tokens stored as SHA-256 hashes with
            constant-time comparison; plaintext entries migrate on
            load; last_used written at most every 5 min, plus on
            issue/expiry and a shutdown flush; tokens never logged
            (a0580be).
      - [x] Relaunch resume: ChatMessage.deltaOffset persisted on every
            delta; resume() re-attaches at the persisted offset; a
            streaming message without a jobId is marked interrupted
            (new State.interrupted case, "Interrupted" label) instead
            of staying stuck (5906d36).
      - [x] conv_id sanitised to [A-Za-z0-9_-] max 64 wherever it forms
            a path (store message files, conversation sync); server
            gains a 60 s connection read/write timeout and a request
            header budget (100 headers / 32 KB -> 431); 25 MB body cap
            kept (5906d36).
      - [x] Debug files deleted (ci-fail.log, fail2.log, fail3.log,
            test_fail.log, testlog.txt, _gitstatus.txt, runs.json) and
            git-ignored (closeout commit).
      - [test] e7a7f77 -> Build IPA 50128477672 + Tests 50128477815
        SUCCESS (84 Swift tests + bridge suite, ALL GREEN).
- [x] M12 - llama-server support
      - [x] Engine behind one interface: new bridge/nexbridge/engine.py
            (Engine base + LlamaCppEngine + make_engine factory);
            LM Studio keeps its existing class, llama-server gets an
            OpenAI-compatible client (/v1/models, /health, /props,
            streaming /chat/completions) (a702d7d).
      - [x] Config: engine key - "llamacpp" (default http://127.0.0.1:8080/v1)
            for configs created from now on, pre-M12 configs keep
            "lmstudio" via load() back-compat; --fake-llm ignores the
            engine setting (a702d7d).
      - [x] Streaming, model list from /v1/models, health check on
            /health; cancel-before-first-token and the 600 s idle cap
            reused via shared open_sse_stream/stream_sse helpers
            (a702d7d).
      - [x] Speed numbers: llama.cpp "timings" captured on the job;
            stats/benchmark prefer timings.predicted_per_second over
            the wall-clock estimate (fallback kept for fake + LM
            Studio) (a702d7d).
      - [x] reasoning_content maps to the existing collapsed "thinking"
            stream (ThinkingBlockView) - no app change needed beyond
            decoding the new optional status field lmstudio.engine
            (a702d7d).
      - [x] Tests: mock llama-server on a free random port, never the
            real 8080 - health, model list, loaded context, streaming
            content, reasoning, usage + timings, cancel before first
            token, no-op load/unload/server_start, unreachable server,
            engine selection, timings-driven speed. Bridge suite ALL
            GREEN locally (13 new checks).
      - [test] f754b7a -> Build IPA 50149500260 + Tests 50149500242
        SUCCESS (84 Swift tests + bridge suite, ALL GREEN).
- [x] M13 - Safe remote access
  - [x] bridge binds `127.0.0.1` by default; new config key `bind_host`
        (`"0.0.0.0"` = whole LAN) (90278fa).
  - [x] per-client rate limiting of failed token/PIN attempts: key
        `"<ip>:<kind>"`, growing cooldowns 1 s, 2 s, 4 s ... capped at
        60 s, `429 rate_limited` + `retry_after` while cooling, any
        success resets (new `bridge/nexbridge/ratelimit.py`) (90278fa).
  - [x] a correct PIN always goes through and resets the cooldown;
        the 10-minute PIN rotation is untouched (90278fa).
  - [x] token never in URLs; https support for `tailscale serve`:
        `Endpoint.scheme`, `BridgeClient.scheme`, ManualConnectView
        "HTTPS (tailscale serve)" toggle, `baseScheme` helper
        (90278fa).
  - [x] README: `tailscale serve --bg --https=443 8765` section,
        never funnel; BRIDGE_API.md: bind_host + rate_limited docs
        (90278fa).
  - [x] Tests: RateLimiter unit checks + HTTP 401/429/reset checks +
        3 Swift scheme tests. Bridge suite ALL GREEN locally
        (88 checks, none against the real 8080).
  - [test] f2645ae -> Tests 50172068410 SUCCESS (87 Swift tests) +
        Build IPA 50174896317 SUCCESS (after a capacity re-dispatch).
- [x] M14 - Agent screen
  - [x] docs/agent-interface.md: Hermes interface recon - four surfaces,
        decision: the bridge talks the Gateway WebSocket RPC (/api/ws,
        subprotocol hermes-gateway-v1, Bearer token); approvals contract
        (prompt.submit / approval.respond params) read from Hermes
        source (1f7fcb0).
  - [x] bridge: stdlib WebSocket client (bridge/nexbridge/wsclient.py,
        RFC 6455 - masked frames, ping/pong/close, no deps) + AgentRelay
        (bridge/nexbridge/agent.py): one long-lived WS, reader thread,
        bounded event deque, SSE resume by relay event id (fcdbc9a).
  - [x] bridge routes: POST /v1/agent/tasks, GET /v1/agent/events (SSE,
        120 s idle close, client reconnects with the last id), GET
        /v1/agent/sessions[/{id}[/messages]], POST
        /v1/agent/approvals/{prompt_id}/respond, POST
        /v1/agent/interrupt; config keys agent_url + agent_token
        ("" = relay off -> 503 agent_unreachable) (fcdbc9a).
  - [x] app: Agent tab (5th, Cmd+5) - send task, live step list from
        pushed frames, approve/deny cards, session history + messages;
        AgentStore owns the reconnecting SSE feed and lifts
        approval.request frames into respondable cards (5c01553).
  - [x] Tests: mock Hermes dashboard inside test_bridge.py (WS RPC +
        REST on a free random port, never real Hermes) - bridge suite
        102 checks ALL GREEN; 7 Swift tests for frame decoding,
        approval extraction and step summaries.
  - [test] 33267fe -> Build IPA 50191139388 SUCCESS; Tests
        50191139188 SUCCESS (92 Swift tests, 0 failures).
- [x] M15 - Code section design proposal
  - [x] docs/code-section-design.md: Option A (light built-in editor:
        file tree, promoted FileViewerView editor, line diff vs disk,
        git porcelain route) vs Option B (VS Code tunnel in a
        WKWebView); comparison table; recommendation A in four
        phases; open questions listed. Nothing built.
  - [test] 1ed34d5 -> Build IPA 50193932852 SUCCESS + Tests
        50193932959 SUCCESS.
  - User decision (2026-12-18): **Option A, phased A1-A4.** Answers:
    (1) Code is a mode inside Files, not a 6th tab (iPhone would hide
    it under "More"); iPad may get a sidebar entry if easy.
    (2) Line-level diff is enough. (3) No git log/blame for now, but
    diff of the open file against HEAD is wanted (review of changes).
    Git routes: read-only, same allowed folders + secret-file blocking
    as the files API, fixed argv (no shell), paths only after "--".

- [x] M16 - Code section, Option A phased (A1 tree/mode, A2 diff,
      A3 git routes + badges + diff vs HEAD, A4 polish).
  - [x] p0: test - pairing survives a bridge restart (terminate the
        server, restart over the same data dir, the same token still
        authenticates): the PIN is only needed once per device.
        (238d10e; Build IPA 50212876412 SUCCESS; bridge suite 105
        checks ALL GREEN.)
  - [x] A1 (a2cdeb0): code mode inside Files - CodePaneView (lazy
        tree, iPad tree+editor split / iPhone push navigation,
        unsaved dots), FilesView codeMode branch + toggle, iPad-only
        "Code" sidebar tab (Cmd+6), FileStore code-mode block
        (bufferKey/setBuffer/markSaved/treeCache), CodeModeTests.
        CI compile fixes: PushToken Hashable, TreeListStyle modifier,
        AnyView to break recursive treeRows (50217790305 +
        50217790436 failure -> carried into ee4c329).
  - [x] A2 (ee4c329 + fix a0c9694): line-level diff - LineDiff.swift
        (prefix/suffix trim + LCS, block-replace fallback beyond
        1500 middle lines), DiffView + FileDiffSheet, 409 conflict
        confirmation dialog (View changes / Reload from disk / Save
        anyway / Keep editing), `force` write flag threaded
        filesapi -> server -> app. Swift type-check timeout fixed by
        splitting view expressions (a0c9694). CI: Build IPA
        50223794555 SUCCESS; Tests 50223794869 found the empty-text
        diff bug ("" must be zero lines), fixed.
  - [x] A3 (eeb6f44 + fix 30b8f53): git - bridge/nexbridge/gitapi.py
        (stdlib only; fixed argv, no shell, client paths only after
        "--", LC_ALL=C, GIT_OPTIONAL_LOCKS=0, 15 s timeout),
        GET /v1/git/status + /v1/git/diff with repo/reason
        degradation (never a 500), app: tree status badges, branch
        label + refresh, diff-vs-HEAD sheet. Bridge suite 114 checks
        ALL GREEN (porcelain -z rename parsing verified with od).
        CI: Build IPA 50230920684 SUCCESS; Tests 50230920649 found
        two parseUnifiedDiff bugs (hunk-header split dropped empty
        parts -> no hunk reset; file headers matched the +/-
        branches first) - fixed in 30b8f53 -> Tests 50237005307 +
        Build IPA 50237005251 SUCCESS.
  - [x] A4 (7b1bfc4): polish - GET /v1/files/search (case-insensitive
        substring on root-relative paths, hidden dirs + secret files
        skipped, 50-result cap) + QuickOpenView sheet behind Cmd+P
        (debounced .task(id:)), Cmd+S keyboard shortcut on Save,
        open-path captured at open time (openFilePath - the code
        tree works from the root, never currentPath; fixes wrong
        file reads/writes from tree navigation), reopen-last-file
        per root via UserDefaults (entering code mode reopens the
        last file when it still exists; stale paths dropped).
        Bridge suite 121 checks ALL GREEN. CI: 7b1bfc4 Build IPA
        50240067090 SUCCESS, Tests 50240067152 red on one mangled
        fixture string -> fixed in 6bfd827 -> Tests 50242994756 +
        Build IPA 50242994852 SUCCESS (117 Swift tests, 0
        failures).

- [x] M17 - Connect me from anywhere.
  - [x] docs/connect.md: every connect fact (addresses incl. the 8443
        serve command + the dashboard-on-443 look-alike trap, config
        keys, PIN rules, ops scripts) + a troubleshooting table.
  - [x] config key `public_url` (default ""); doctor.ps1 fills it from
        `tailscale serve status`; /v1/status reports it + `bind_host`.
  - [x] ops\pin.ps1: prints the public address + the newest PIN box
        from bridge\data\bridge.log (pinlog.py); says so when the
        bridge is down. The 10-minute rotation is the existing pin
        loop; pin.py now also rotates after 5 wrong tries.
  - [x] App: ManualConnectView takes host+port+HTTPS+PIN (PairLink),
        pairs via /v1/pair, token to Keychain; the 43-char token stays
        an advanced option; probes verify /ping app == "nex-bridge"
        (wrong address -> "it isn't the Nex Bridge" message, distinct
        from "laptop did not answer"); nexai://pair?url=<address>&pin=
        <pin> handled; Settings grows a Health section (engine +
        plain-word status issues).
  - [x] Bridge status issues in plain words (nexbridge/health.py):
        stale engine key (+ which key to change), loopback bind
        without public_url, file root outside the project folder.
  - [x] ops scripts: doctor.ps1 (token masked, ports, ping, serve
        entries, status issues; may create the 8443 entry, never
        funnel), start-bridge.ps1 (hidden detached, no second copy,
        log without token, engine-key fix via fixconfig.py — UTF-8 no
        BOM, atomic), stop-bridge.ps1 (bridge only).
        install_autostart.bat now starts the hidden bridge via
        start-bridge.ps1 from the Startup folder (no admin).
  - [x] Tests: bridge suite 141 checks ALL GREEN (m17_unit_tests:
        diagnose messages, pinlog newest-box + CLI exits, fixconfig
        fixed/unchanged/no-file + no BOM; plus a /v1/status M17-field
        check); Swift: PairLink parse, wrong-address probe filter,
        offline messages, scheme baseURL (CI runs them).
  - VERIFIED on the real machine: doctor filled public_url; start
        fixed the missing engine key + started the bridge hidden (PIN
        box in bridge.log, no token); pin.ps1 printed address + PIN;
        stop/start cycle + no-second-copy all good; the autostart .lnk
        installs with the right target (hidden, WindowStyle 7).
  - CI on 8467da1: Build IPA 50280852178 SUCCESS; Tests 50280852190
        SUCCESS (123 Swift tests, 0 failures; bridge suite 141 checks).
        The first Tests run (b72435f, 50276410204) was red on one
        mangled substring in the offline-message test -> fixed in
        8467da1.

- [x] M18 - Activity log + share button.
  ActivityLog.swift (Core): file-backed log in Application Support (trimmed
  to a 256 KB newest tail), levels app/net/err; token and PIN never logged.
  Hooked into every BridgeClient request/reply/failure, both SSE streams,
  probe rounds, pairing changes, manual connect, app launch, scene-phase
  changes and pair-link receipt. Reachable from every onboarding step,
  manual connect and Settings > Diagnostics. See Decisions 2026-12-18.
- [x] M19 - Nex AI becomes the control panel for the laptop.
  - Why: the official Hermes iOS app does chat + agent work better; Nex AI
    keeps the laptop status, control and an emergency chat.
  - Bridge rewritten for M19: services (config-file service list, start/stop/
    restart hidden+detached with log capture, shared-port conflict 409 with
    "stop the other first", pid re-resolved via the port after start),
    saved commands (id-only requests, temp-file capture + tree-kill on
    timeout, id+exit logged, never the output), free terminal (off unless
    terminal_enabled, PowerShell, confirm-before-each-command in the app,
    command text logged, never the output), model speed from Basalt's log
    (pp=/tg=/acc= on "done" lines, latest + 30-entry history), bridge
    VERSION 2.0.0 reported in /ping + /v1/status, ram_available_mb in the
    system sampler. Removed routes: models, files, git, conversations,
    agent, server (404 "removed in M19").
  - Laptop config files: services.json + commands.json (committed .example
    templates, real files git-ignored, re-read per request — no restart).
  - App rewritten: Services (main screen), Stats (big RAM/GPU/CPU/battery
    tiles + battery warning + model-speed card + history charts), Commands,
    Terminal, Emergency chat (one conversation, streaming, t/s per reply,
    New chat, nothing saved, thinking-text handling kept), Settings
    (app version (build) + bridge version + plain-word mismatch advice +
    What's new from the bundled CHANGELOG.md), one-shot changelog sheet
    after an update. Removed: chat list/sync/presets/attachments, Files/
    Code/git, Models tab, Agent tab, Dashboard (and their stores/tests).
  - Versioning: app 2.0.0 (MARKETING_VERSION in project.yml), build number
    rides the CI run number (CURRENT_PROJECT_VERSION override in both
    workflows), CHANGELOG.md bundled as a resource and parsed in-app.
  - Tests: bridge suite rewritten for M19 — 124 checks ALL GREEN (run
    three times); Swift: 78 tests 0 failures in CI; old test files for
    removed features deleted. CI green on b7ec0ef (Build IPA + Tests).
  - Safety rule honoured: nothing real was started/stopped/restarted
    (Basalt, llama-server, gateway, saved commands) — all testing used
    fake services on spare ports and --fake-llm.
- [x] M20 - The giant update: the laptop talks back.
  - Contract first: BRIDGE_API.md grew sections 13 (power), 14
    (schedules), 15 (events) + section 7 command management; the
    public command shape now carries command/cwd (the phone edits
    commands; runs still send only the id).
  - Bridge (VERSION 2.1.0): events.py (EventHub fan-out + Watcher:
    service state changes, battery threshold crossings only, 10 s
    tick), power.py (GetTickCount64 uptime; shutdown/sleep/cancel,
    dry_run for CI), scheduler.py (interval/daily/weekly, schedules.json
    atomic persistence, catch-up after downtime, sequential runs),
    commands.py management (slugified ids with -2 suffixes, atomic
    commands.json writes, per-dir lock), server.py routes: commands
    POST/PUT/DELETE + /v1/commands/history (in-memory deque 50,
    output_head 300 chars), /v1/power (+/cancel), /v1/schedules
    (+toggle/delete), GET /v1/events (SSE: snapshot frame, events,
    20 s ping). Bug found + fixed while testing: send_sse(generate)
    passed the function, not generate() — the events stream 500'd.
  - App: EventsStore (link-state-driven stream + retry, per-type
    notifications, 20-event recent list), Settings > Alerts toggles,
    command editor (create/edit/delete + context menu), schedules UI
    (list/toggle/delete + editor sheet), Recent runs section,
    Settings > Laptop power (sleep/restart/shutdown + cancel +
    uptime), Settings > Pairing QR (CIQRCodeGenerator), Stats chart
    picker (RAM/CPU/GPU temp/VRAM/battery), ShareLink on command +
    terminal output, emergency chat persists across restarts
    (UserDefaults; New chat clears it).
  - Tests: bridge suite 186 checks ALL GREEN (m20_unit_tests +
    HTTP-level M20 block: command CRUD + shape, history, power
    dry-run, schedules CRUD, SSE snapshot + service_state; the old
    M19 "command text hidden" assertion updated to the M20 shape).
    Live-verified on the real machine: bridge 2.1.0 restarted,
    power/schedules/history/commands/events all answer, SSE works
    through tailscale serve (the phone's path), schedules.json
    persists.

- [x] M21 - Nex AI 3.0.0, the giant update (phased: commit + push +
      CI after every phase; intermediate version 2.2.0, final 3.0.0).
  - Phase 0+1 (a8ef873): full review of app + bridge, then the
    owner's eight bugs: commands_editable gate (403 + the app hides
    the editor; running saved commands stays open), honest alerts
    text, ops\install-startup-task.ps1 + uninstall (bridge as a
    before-login scheduled task; /v1/status reports the startup
    mode; the app shows it), sleep says it cannot be woken remotely
    and uses a non-hibernating SetSuspendState(FALSE, TRUE, FALSE),
    Basalt start waits on health_url "loaded" for 2 minutes with a
    loading state + elapsed time (same for any service with a
    health_url), the gateway card uses the Hermes CLI
    (hermes gateway status/start/stop/restart) and the dashboard
    card checks port 9119 only, Tailscale + bridge are status-only
    and the bridge card restarts itself (relaunch via
    ops/start-bridge.ps1, the app waits 6 s), model speed reads
    Basalt's /metrics JSON so it works with the owner's own
    Start Basalt.bat too (log-tail parsing kept as fallback).
    Suite 222 checks.
  - Phase 2 (a232af3 + c04d151): service states + uptime + /health
    details, pull-to-refresh + live updates, full-screen log viewer
    (live tail, search, copy, share), terminal streaming jobs
    (POST /v1/terminal/run + poll/cancel, up/down history, save as
    command, ANSI stripped), emergency chat (copy/regenerate, system
    prompt, thinking switch via chat_template_kwargs, max tokens +
    the empty-reply warning), 24 h stats (coarse ring; 30 min/6 h/
    24 h zoom), backup export/import as one file (scheduler.reload()
    on import), iPad Services split view. Suite 253. Versions
    2.2.0 on both sides (the CI changelog test enforces
    changelog-head == app version on every commit).
  - Phase 3a bridge (fb79f11): speedtest.py (one standard prompt;
    Basalt /metrics first, wall-clock fallback; history in
    speedtests.json; baseline = median of the last 10 runs, warns
    below 70%; optional daily timer), watchdog.py (per-service
    auto-restart with max restarts per hour, 10 s user-action
    grace, never watches the bridge card, RAM alert under 1 GB with
    1.5x hysteresis), ntfy.py (the topic is the secret — generated
    once, never logged; one events->ntfy path via
    EventHub.add_observer), processes.py (PowerShell CPU% +
    nvidia-smi, 5 s cache, taskkill end), store.py
    (list_devices/delete_by_hash_prefix/rotate_tokens — the
    caller's own old token dies too), server.py routes /v1/speedtest*,
    /v1/watchdog, /v1/ntfy*, /v1/processes*, /v1/security/*.
    Suite 303 checks (a self-restart test race fixed: wait for the
    old process to exit before pinging the port).
  - Phase 3b app (37a1fb2 + f735dec): Overview first tab (model +
    latest speed, gateway, RAM, GPU temp, battery, recent alerts,
    quick actions), SpeedTestView (run, history chart, the baseline,
    slowdown warning + Basalt restart, daily schedule), ProcessesView
    (RAM/CPU lists, GPU processes, end behind a confirmation),
    SecurityView (paired devices + last seen + remove + rotate token
    -> replaceActiveToken), BiometricGate (Face ID for terminal,
    power, end process, command editor, stopping services; default
    on), App Intents (Laptop status, Restart Basalt, Restart gateway,
    Run speed test, Run saved command + Shortcuts phrases), Settings
    sections for ntfy / watchdog / Face ID, alertsWatchdog toggle.
    CI fixes: MoveCommandDirection is not nameable on iOS (the
    movement is mapped inside the onMoveCommand closure), computed
    intent dialogs need IntentDialog(stringLiteral:),
    .navigationBarDrawer spelling, WidgetSnapshot needs
    import WidgetKit.
  - Phase 3c widget (b8fd367 + aa26b16): NexWidget extension target
    (WidgetKit, systemSmall "Nex AI status") + the app-side snapshot
    writer (App Group group.com.diam0ndnex.nexaihub; written at
    launch and on background; the widget labels it stale after
    45 min). The widget cannot reach the laptop itself — it renders
    whatever the app last wrote, so it needs the app opened at least
    once. Kept: CI green; the owner confirms it appears and syncs
    with his self-signed IPA.

- [x] 4.0 - Redesign from the ground up (done by Claude, 2026-12-22)
  - Review of 3.0 first; its bugs are listed in CHANGELOG 4.0.0 "Fixed".
  - Bridge: stack.py, insights.py, updates.py (+ update.py for git), quick.py; the restart from the
    phone keeps bridge/config.json; one upstream request per chat message.
  - App: all screens new, `AppStores` creates the stores, chats and terminal
    live in stores. StatsStore and the 3.0 screens are gone.
  - Start Everything.bat / Stop Everything.bat -> ops/start-all.ps1.
  - build.yml starts a real fake-model bridge; LiveBridgeTests runs the app's
    client, chat and every screen against it.
  - Not verified here (needs the laptop): the .bat files and the PowerShell
    parts, quick controls, clipboard, GPU process list, the widget's data with
    a self-signed app group.

## Current milestone / Next step
- **4.6.0 (23 Dec 2026):** pictures in questions (pictures.py, Pictures.swift).
- **4.5.0 (23 Dec 2026):** services never wait for slow status commands,
  actions per service in parallel, more in Monitor (SpeedCard.swift).
- **4.4.0 (22 Dec 2026):** context view and shortening (ChatContext.swift,
  ContextViews.swift, POST /v1/chat/count), find, titles, bug hunt.
- **4.3.2 (22 Dec 2026):** the app is called NexCore, with a new icon (docs/icon.svg).
- **4.3.1 (22 Dec 2026):** with "Make files" off nothing is created on the laptop; code
  blocks are saved on the phone (FileName, FileFormat in ChatFiles.swift).
- **4.3.0 (22 Dec 2026):** the chat makes files: chattools.py (model tools, approved
  scripts), chatfiles.py (one folder per chat, download folders), FileViews.swift.
  Not verified here: tool calls with the real Basalt and Qwen4.
- **4.2.0 (22 Dec 2026):** chats and settings sync over the bridge
  (chats.py, ChatSync.swift, SettingsSync.swift); graphs kept on disk; Face ID text;
  long replies are drawn row by row (ChatRows.swift).
- **4.1.0 (22 Dec 2026):** CPU power (Windows energy meters) in Monitor and Usage;
  thinking levels Off/Low/High/Extra high instead of a switch.
4.0.0: the owner runs git pull, double-clicks Start Everything.bat, installs the
new IPA and reports back.

Older notes:
M21 complete: app + bridge 3.0.0, bridge suite 303 checks ALL GREEN,
CI green. The owner installs the new build and works through the
M21 test list (startup task, ntfy setup, widget, Face ID, intents,
speed test, watchdog, security page). Nothing was started/stopped/
restarted for real during the build (Basalt, llama-server, gateway,
power actions, processes) — all testing used fake services,
--fake-llm and short real requests to 8080.

**Fix 2.0.1 (2026-12-19, same day):** the owner reported the LAN scan
logging `BAD URL` for every host and that pairing has NEVER worked on
any build. Root cause: `BridgeClient.makeRequest` assigned
`percentEncodedPath` WITHOUT the leading slash while `host` was set —
iOS `URLComponents.url` returns nil for that combination, so every
request (ping, pair, all screens) died before the network call. The
line predates M19 (identical in 7ab380f), which is why pairing never
worked on any build. Fix: keep/restore the leading slash and use
`components.path` (percent-encodes as needed); makeRequest is now
internal with four regression tests (BridgeUrlTests.swift). Version
bumped 2.0.0 -> 2.0.1 per the fix rule. Port facts confirmed on the
laptop: bridge listens on 127.0.0.1:8765 only; tailscale serve listens
on 100.102.50.126:8443 (tailnet interface, NOT the 10.0.0.x LAN), so
the LAN scan finding 0 bridges is expected with the loopback bind —
the working address is https://legion15ahp10.tail625cd0.ts.net:8443
(public_url is set in bridge/config.json). Decision (owner, 2026-12-19):
KEEP loopback + tailnet — bind_host stays 127.0.0.1, no 0.0.0.0; the
LAN scan finding 0 bridges is accepted as expected behaviour. The only
connect path is the tailnet address from ops\pin.ps1 (manual connect:
host legion15ahp10.tail625cd0.ts.net, port 8443, HTTPS on).

**Fix 2.0.2 (2026-12-19, same day):** the owner's first real pairing
SUCCEEDED on 2.0.1 (the BAD URL fix works: probes/pair reach the
bridge over tailnet https; LAN scan still 0, expected) — but the app
never left the onboarding screen. Two bugs: (1) ManualConnectView's
success path called onDone(), which for the onboarding sheet only
closed the sheet and never flipped onboarding.done; (2) RootView's
gate required onboardingDone AND a stored connection. Fixes: manual
pairing now sets onboarding.done itself, and the gate treats a stored
connection as onboarding done (connections are only ever created by
pairing — verified ConnectionManager never seeds one). The owner's
existing pairing therefore lands straight in the app on 2.0.2. Also
noted for the user: plain HTTP to the 8443 Tailscale port answers
400 (the TLS proxy), HTTPS must be on.

**2.0.2 continued (same day):** the "bridge is outdated" warning was
legitimate — the running bridge process was from the day before
(1.0.0, pre-M19; FOUR stale processes had accumulated). Stopped all,
started fresh via the ops scripts (single PID, reports 2.0.2; M19
routes verified live: /v1/services 200, /v1/commands 200, terminal
403-when-off). Bridge VERSION bumped to 2.0.2 to align with the app
release train; test_bridge.py version checks are now dynamic
(bridge_version()) so future bumps can't break the suite. Removed the
redundant "bridge" entry from services.example.json — the bridge
inserts its own card, so the owner saw two bridge cards. Note:
services.json/commands.json do not exist yet; the bridge falls back
to the examples with a config note (by design).

**2.0.3 (same day):** the phone then got 401 "token rejected" (+ a
429 burst from the failed-token rate limiter). Root cause: the bridge
test suite used bridge/data as ITS data dir and deletes pairings.json
on every run — the 07:51 test run wiped the phone's pairing (only the
test's own "tester" entry remained). Real bridge and tests share the
store dir (default_data_dir = bridge/data). Fix: the suite now uses a
temp dir (tempfile.mkdtemp + atexit rmtree); verified pairings.json
survives a test run. Also added Settings > "Pair or re-pair a laptop"
(ManualConnectView sheet) — re-pairing was onboarding-only before;
addConnection() updates the same host:port in place, so re-pairing
the same laptop refreshes its token. User must re-pair once (new PIN).

**2.0.3 continued (same day, user request):** "service json is
missing" note + "turn terminal on" + bug/improvement sweep. Done:
real bridge/services.json + bridge/commands.json created (examples
were already laptop-correct; process names verified against tasklist:
basalt.exe/llama-server.exe/hermes.exe/tailscaled.exe all exist).
terminal_enabled: true in config.json. FREE-SPACE BUG: the example
command used wmic, which Windows 11 (build 26300) no longer ships —
exit 1, empty output; replaced with Get-CimInstance Win32_LogicalDisk
(verified: "C: 113 GB free of 952 GB", exit 0). /v1/services latency:
one tasklist per service + one netstat per port service -> one
cached tasklist + one cached netstat per cycle (2 s TTL, invalidated
on spawn); 3-6 s -> ~1 s. netinfo.addresses() dedupes hosts (the
duplicate 100.102.50.126 came from getaddrinfo returning the tailnet
IP among the hostname's addresses). Bridge VERSION 2.0.3 (aligned
with the app; the app's mismatch check compares them). Suite green;
live-verified: terminal 200 ("terminal-ok"), services config_error
None, all running states correct (basalt/hermes/tailscale/dashboard
up, llamaserver down).

## Known problems / notes
- CI workflows trigger on push to `main` only; we work on `main` now (user
  allowed commits there), so pushes trigger CI normally.
- macOS arm64 runner capacity is tight: runs can end "failed" with zero
  steps and the annotation "The job was not acquired by Runner of type
  hosted" - a GitHub capacity issue, not a code bug (macos-15 and
  macos-latest share the same pool). Fix: re-dispatch with
  `gh workflow run <file> --ref main`.
- Root-level Cline debug leftovers: deleted in M11 (2026-12-17);
  .gitignore now covers *.log, runs.json, _gitstatus.txt, testlog.txt.
- docs/ARCHITECTURE.md lists a few files folded into others (PresetStore,
  BenchmarkView) - code is the truth.
- FileViewerView.swift is ~450 lines (over the old 400-line convention, under
  the new ~800-line rule); split only if it grows.

## Decisions
- 2026-12-18 (Hermes): M17 design - health.diagnose() stays pure
  (config + two reachability booleans in, sentences out) so the tests
  assert status messages without servers; PIN parsing lives in Python
  (pinlog.py, CLI exit 0/1) so ops\pin.ps1 shells out instead of
  duplicating the regex; config edits go through fixconfig.py (JSON
  round-trip: key order kept, UTF-8 no BOM, atomic replace); no new
  pin timer (the existing loop already rotates every 600 s);
  stop-bridge.ps1 matches `nex_bridge.py` in the command line, which
  also catches the venv launcher trampoline (parent + real python) -
  both get stopped, which is what you want.
- 2026-12-18 (Hermes): M17 field fixes - manual connect now normalizes
  pasted URLs in the host field (a pasted https:// prefix used to build
  https://https://host... -> "can't reach your laptop"; 6d662da);
  PinManager and AgentRelay printers flush every line, because with
  stdout redirected to bridge.log bare print() block-buffered and the
  rotating PIN boxes never reached the file - pin.ps1 kept reporting
  the startup PIN (691226 was ~40 min stale during the first real
  pairing attempt).
- 2026-12-18 (Hermes): M17 field fix 3 - manual connect DISCARDED the
  typed host:port (the endpoint that just pinged OK) and saved only the
  addresses the pair route advertises, all on the bridge's loopback-only
  port 8765; serve exposes 8443, so every probe failed with "can't reach
  your laptop" even though pairing succeeded and the token was stored.
  connectEndpoints() now always puts the typed endpoint first, pair
  addresses follow as fallbacks (53f5175; 125 Swift tests green).
- 2026-12-18 (Hermes): M18 - activity log + share button.
  ActivityLog.swift (Core): file-backed log in Application Support
  (survives restarts, trimmed to a 256 KB newest tail), lines
  "MM-dd HH:mm:ss [level] message", levels app/net/err; token and PIN
  are never logged because the log gets shared. Hooked into every
  BridgeClient request/reply/failure (method + URL + status + duration
  or the URLError detail), both SSE streams, probe rounds (per-endpoint
  answers), pairing/removal/active-connection changes, manual connect
  (attempt / wrong-address / success / failed), app launch, scene-phase
  changes, pair-link receipt and LAN-scan rounds. The log is reachable
  before pairing too: a glass button in the top-right corner of every
  onboarding step, plus a toolbar button inside manual connect; after
  pairing it stays in Settings > Diagnostics. All open ActivityLogView:
  newest-last list, the ShareLink share button, copy, clear,
  pull-to-refresh. 6 new Swift tests.
- 2026-12-18 (Hermes): M17 field fix 4 - probeEndpoint pinged every
  endpoint as plain http (BridgeClient.ping default), so the https serve
  port looked dead and the app said "can't reach your laptop" right
  after a successful pair (the pair route itself was fine - the bridge
  log showed the nexai://pair line arriving). Probes now use the
  endpoint's own scheme; LAN/http endpoints unaffected.
- 2026-12-18 (Hermes): M16 design - Option A phased A1-A4 (user
  confirmed). Code is a mode inside Files, not a 6th tab (iPhone
  would hide it under "More"; iPad gets a sizeClass-conditional
  sidebar tab). Diff is line-level only; no git log/blame, but diff
  of the open file against HEAD is in. Git routes are read-only with
  the same allowed roots + secret-file blocking as the files API,
  fixed argv (no shell) and client paths only after "--". Quick
  open searches on the bridge (one rule set: hidden dirs + secret
  files skipped), not in Swift.
- 2026-12-18 (Hermes): M14 design - the bridge, not the app, owns the
  Hermes connection: one stdlib WebSocket to the dashboard's Gateway
  RPC (/api/ws) plus REST reads with the same Bearer token, exposed to
  the app as plain HTTP/SSE routes. Keeps the app zero-dependency and
  the token on the laptop only. Tests never start a real Hermes
  session: an in-process mock dashboard (WS + REST on a free port)
  stands in. The SSE feed resumes from the relay's event id, so the
  relay's 120 s idle close is normal, not an error.
- 2026-12-17 (Hermes): M13 rate limiting is per client (`"<ip>:<kind>"`,
  kind token|pin), not global - one spamming device can't lock out the
  others, and the existing wrong-PIN/lock tests keep passing. Failures
  answer `429` with `retry_after`; a correct PIN/token always resets.
- 2026-12-16 (Hermes): M7 accepted as-is from Cline's checkpoint after a
  green Build IPA run - the code already covers every M7 bullet (roots,
  breadcrumbs, icons, sizes/dates, in-folder search, viewer with line
  numbers + highlighting, ask-about-file, attach-to-chat, edit+save with
  expected_modified conflict check, binary/truncated states, share sheet).
- 2026-12-16: user allowed committing + pushing to `main` (AGENTS.md §6
  "never touch main" superseded by direct instruction).
- 2026-12-16: first M7 build attempt (49809697499) was cancelled twice while
  queued (runner congestion), never a compile error; re-dispatched as
  49816121624 -> success.
- 2026-12-16 (Hermes): M8 approach - iPad split view only for Chats (the
  "where it makes sense" case); three .dropDestination modifiers (URL/Data/
  String) instead of onDrop/NSItemProvider (no repo precedent, type-safe);
  drag payload = FileDragItem JSON over plainText; runs-on macos-latest
  (user instruction after macos-15 queue congestion).
- 2026-12-16 (Hermes): M9 design - pure LWW helpers (ConversationSync) +
  orchestration in ConversationStore.sync(); local wins on equal
  timestamps; NotificationService is a lazy enum (no entitlement); intent
  handoff via an environment AskNexRequestStore consumed in MainTabView
  (always mounted); accent colors as an AccentPreset enum in SettingsStore;
  chat defaults applied at creation (no per-chat overrides).
- 2026-12-17 (Hermes): M12 engine design - duck-typed Engine
  interface (LM Studio matches it structurally, no base-class churn);
  status keeps the "lmstudio" key and adds an optional "engine" field
  so the app DTO stays backward compatible; llama.cpp timings win over
  wall-clock speed when present; llama-server load/unload/server_start
  are no-ops (the server runs standalone on 8080).
- 2026-12-16 (Hermes): AGENTS.md refreshed - work on main + push, CI on
  those pushes, runner-capacity note; milestone status lives only in
  PROGRESS.md so AGENTS.md stops going stale.

## 5.0.0: the laptop side in Rust (2026-12-30)
- `nexcore/` replaces `bridge/nexbridge/`, the guard and most of `ops/`. Same API,
  same files; http_test.py passed against both bridges before the old one went.
- Decisions: threads instead of async (a handful of devices); the finished program
  comes from GitHub releases, no git and no compiler on the laptop; the app stays
  Swift. New routes have a page in the browser first, the app has no screens for
  automations and the searches yet.
- Python on the laptop is only needed for chat scripts and Basalt's `uv sync`.

## M10 final checklist (TASK.md section 6)
- [x] Every button/menu item does something real -
      `grep -rn "TODO\|FIXME\|fatalError(" NexAIHub` returns nothing; the only
      "placeholder" hits are legitimate loading-state comments.
- [x] No force unwraps on network data (no `try!` anywhere); network errors
      show a friendly message with Retry.
- [x] Streaming survives app backgrounding and network switches (resume with
      `from`; bridge test covers disconnect-after-10-deltas + resume).
- [x] Stop button cancels on the laptop (job cancel endpoint), not just UI.
- [x] Token stored in Keychain, never in UserDefaults or logs.
- [x] Bridge rejects requests without the token; file access cannot escape
      roots (test_bridge.py: 401 without token, 403 on traversal).
- [x] Long chats scroll smoothly (LazyVStack, throttled updates ~20/s,
      markdown parsed once per finished message and cached).
- [x] iPad: sidebar, keyboard shortcuts, multiwindow, drag & drop.
      iPhone: all screens fit (M8).
- [x] Dark and light mode, Dynamic Type (M3/M8 design pass).
- [x] All unit tests (CI) and all bridge tests pass -
      `ALL BRIDGE TESTS PASSED` re-run 2026-12-17.

Final green CI on `7a3c868`: Build IPA **49985866913** SUCCESS,
Tests **49985866950** SUCCESS. Known limitations (TASK.md §7): bridge
needs the laptop awake + on the same tailnet; `lms ps` is shelled per
status poll (no cache); `pin_conversation` unrouted (pinning rides the
whole-object PUT); ChatsView undo-banner timer can race on rapid deletes;
FileShareView rewrites its temp file on body re-render; ChatExporter folds
non-ASCII titles to `-`; HEAD responses carry a body under keep-alive.
