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
      - [test] commit: this one.

## Current milestone / Next step
M7 - Files: DONE. Next: **M8 - iPad excellence and polish** (three-column
layouts, keyboard shortcuts Cmd+N/Cmd+Return/Cmd+./Cmd+K/Cmd+1..5/Cmd+,,
multiwindow, drag & drop files/images onto the chat, pointer hover, context
menus; iPhone: composer above keyboard, swipe actions, haptics, pull to
refresh; polish: all empty/loading/error/offline states, animations, Dynamic
Type, VoiceOver, light+dark). Read docs/DESIGN.md section 7 before starting.

## Known problems / notes
- CI workflows trigger on push to `main` only; we work on `main` now (user
  allowed commits there), so pushes trigger CI normally.
- Runner queue can be slow (~15-40 min); check `gh run list --workflow
  build.yml --limit 1` and poll non-blocking.
- Root-level Cline debug leftovers: ci-fail.log, fail2.log, fail3.log,
  test_fail.log, testlog.txt, _gitstatus.txt, runs.json (logs + runs.json
  git-ignored; ask before deleting).
- docs/ARCHITECTURE.md lists a few files folded into others (PresetStore,
  BenchmarkView) - code is the truth.
- FileViewerView.swift is 419 lines (over the old 400-line convention, under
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