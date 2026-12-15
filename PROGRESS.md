# PROGRESS

## Milestones
- [x] M0 - Pipeline proof (repo + Build IPA green + Tests green)
- [x] M1 - Bridge core (auth, pairing, status, system, models, chat jobs + resume, fake mode, tests)
- [x] M2 - Bridge extras (files, conversation sync, keep-awake, scripts, tests)
- [x] M3 - App foundation (design system, client, SSE, connection manager, onboarding, tab shell)
- [x] M4 - Chat core (list, streaming jobs, markdown, code, thinking, stats, persistence)
- [x] M5 - Chat power features (actions, presets, attachments, context meter, search, voice)
      - [test] dc037b2 -> Tests 49329061371 SUCCESS (74 tests, 0 failures)
- [ ] M6 - Models, Dashboard, Stats, Benchmark
      - chunk 1 Models: DONE (a9b0898 [test] -> Tests 49419622193 SUCCESS)
      - chunk 2 Dashboard + chunk 3 Stats: written, build pending (see below)
      - chunk 4 Benchmark: in progress
- [ ] M7 - Files (roots, breadcrumbs, viewer, editor, ask-about-file)
- [ ] M8 - iPad excellence and polish (shortcuts, drag & drop, states, a11y)
- [ ] M9 - Sync, offline, extras (conversation sync, notifications, App Intent, settings complete)
- [ ] M10 - Final quality pass (checklist, README, final summary)

## Current milestone / Next step
M6 - Models, Dashboard, Stats, Benchmark.

Chunk 1 (Models) DONE and tested: ModelsView + LoadModelSheet + ModelRowView
(Build 49419622147 + Tests 49419622193 both green).

Chunk 2 (Dashboard) written in 060cce7:
- Stores/SystemMonitor.swift: polls /v1/system every 2 s while a consumer is
  visible (addConsumer/removeConsumer counter), keeps a 5-min history buffer,
  loadHistory() fills it from /v1/system/history.
- Features/Dashboard/DashboardView.swift: connection card (endpoint label +
  latency), loaded-model card (name, quant, size, context), warnings banner,
  LiveTilesGrid, HistoryChartsView, keep-awake toggle card, "Stats &
  Benchmark" NavigationLink -> StatsRootView.
- Features/Dashboard/LiveTilesGrid.swift: 8 tiles (GPU %, VRAM, temp, power,
  CPU %, RAM, battery, last tok/s); 2 columns iPhone / 4 iPad; shimmer while
  loading.
- Features/Dashboard/HistoryChartsView.swift: Swift Charts LineMark +
  AreaMark with gradient, segmented picker (5/10/30 min via windowSeconds).
- Features/Dashboard/WarningsBanner.swift: VRAM > 95 %, temp >= 87 C, on
  battery.
- NexAIHubApp: systemMonitor @StateObject + .environmentObject.
- MainTabView: real DashboardView replaces the placeholder.
- APIModels: SystemSample now Identifiable (id = t) - fix for build
  49459967002 failure ("requires that 'SystemSample' conform to
  'Identifiable'" x3 in HistoryChartsView). Fix = 2d4bc2b.

Chunk 3 (Stats) written in 3dab36a:
- Stores/StatsStore.swift: GenerationHistoryEntry (model, ttft, tok/s,
  tokens, totalMs, date); history @Published + Application Support/stats.json
  persistence (atomic, debounced 0.5 s, cap 5000, load at init);
  aggregations averageTokensPerS / averageTTFT / tokensToday /
  tokensThisWeek / perModelStats; finish() now appends to history.
- Features/Stats/StatsView.swift: StatsRootView (TabView: Stats | Benchmark),
  StatsView with counters cards (today/week), per-model averages card,
  speed summary card; empty state when no history.

Chunk 4 (Benchmark) NEXT: BenchmarkView still a placeholder. Needs:
  - StatsStore.finish/statsLine gain a modelKey parameter (ChatController
    knows the assistant message's model) so history entries carry the model.
  - BenchmarkView: run short + medium fixed prompts through jobs, live
    progress (elapsed / TTFT / tok/s), result cards, benchmark history list,
    delta vs previous run ("+4 %").

Build status: 49459967002 FAILED (SystemSample Identifiable) -> fixed in
2d4bc2b; build 49462131476 (f77c64b, includes the fix) pending/queued -
check non-blocking. M6 final [test] commit comes after Benchmark lands.
