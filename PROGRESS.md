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
        [test] commit: this one.

## Current milestone / Next step
M8 - iPad excellence and polish: DONE (pending CI verdict on the [test]
commit). Next: **M9 - Sync, offline, notifications, intents, settings**
(/v1/conversations sync with LWW + tombstones, offline mode, local
notification on finished background generation, App Intent "Ask Nex AI",
complete Settings incl. the send-with-Return-on-iPad default from
DESIGN.md section 6). Then M10 - polish pass, README, final checklist.

## Known problems / notes
- CI workflows trigger on push to `main` only; we work on `main` now (user
  allowed commits there), so pushes trigger CI normally.
- Runner queue can be slow (15-40+ min, jobs cancelled while queued with
  zero steps = congestion, not compile errors); switched to macos-latest
  2026-12-16. A fresh `gh workflow run` dispatch sometimes starts where
  push-triggered runs stay queued.
- Root-level Cline debug leftovers: ci-fail.log, fail2.log, fail3.log,
  test_fail.log, testlog.txt, _gitstatus.txt, runs.json (logs + runs.json
  git-ignored; ask before deleting).
- docs/ARCHITECTURE.md lists a few files folded into others (PresetStore,
  BenchmarkView) - code is the truth.
- FileViewerView.swift is ~450 lines (over the old 400-line convention, under
  the new ~800-line rule); split only if it grows.

## Decisions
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