import SwiftUI
import Charts

// MARK: - StatsRootView

/// Root of the Stats tab: tabbed between Stats and Benchmark.
/// Pushed from Dashboard or a dedicated tab.
struct StatsRootView: View {
    @State private var selectedTab = 0
    
    var body: some View {
        TabView(selection: $selectedTab) {
            StatsView()
                .tabItem { Label("Stats", systemImage: "chart.bar") }
                .tag(0)
            BenchmarkView()
                .tabItem { Label("Benchmark", systemImage: "speedometer") }
                .tag(1)
        }
    }
}

// MARK: - StatsView

/// Stats screen (M6 chunk 3, DESIGN.md "Stats and Benchmark"): per-model
/// averages (TTFT, tok/s, total tokens), today/this week counters, tok/s
/// over time chart.
struct StatsView: View {
    @EnvironmentObject private var statsStore: StatsStore
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    if statsStore.history.isEmpty {
                        emptyState
                    } else {
                        countersCards
                        perModelCard
                        speedChart
                    }
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Stats")
        }
    }
    
    private var emptyState: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Generation history", systemImage: "clock")
                    .font(.headline)
                
                Text("Stats will appear here once generations finish.\n\nThe app stores: model, TTFT, tok/s, tokens, duration for every completed message.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
    
    private var countersCards: some View {
        HStack(spacing: Spacing.sm) {
            GlassCard {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text("TODAY")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("\(statsStore.tokensToday().formatted())")
                        .font(Type.statNumber())
                        .monospacedDigit()
                    Text("tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            
            GlassCard {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text("THIS WEEK")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("\(statsStore.tokensThisWeek().formatted())")
                        .font(Type.statNumber())
                        .monospacedDigit()
                    Text("tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    
    private var perModelCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Per-model averages", systemImage: "cpu")
                    .font(.headline)
                
                let models = statsStore.perModelStats()
                if models.isEmpty {
                    Text("No model data yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(models.keys).sorted(), id: \.self) { modelKey in
                        if let stats = models[modelKey] {
                            modelRow(modelKey: modelKey, stats: stats)
                        }
                    }
                }
            }
        }
    }
    
    private func modelRow(modelKey: String, stats: (tokensPerS: Double, ttft: Int, totalTokens: Int)) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(modelKey)
                .font(.caption.bold())
            HStack(spacing: Spacing.md) {
                if stats.tokensPerS > 0 {
                    Label(String(format: "%.1f tok/s", stats.tokensPerS),
                          systemImage: "speedometer")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if stats.ttft > 0 {
                    Label("\(stats.ttft) ms TTFT", systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if stats.totalTokens > 0 {
                    Label("\(stats.totalTokens.formatted()) tokens", systemImage: "number")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
    
    private var speedChart: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Speed over time", systemImage: "speedometer")
                    .font(.headline)
                
                if let avgTps = statsStore.averageTokensPerS() {
                    HStack(spacing: Spacing.xs) {
                        Text("Average:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f tok/s", avgTps))
                            .font(.caption.bold())
                            .foregroundStyle(Theme.accentCyan)
                    }
                }
                
                if let avgTtft = statsStore.averageTTFT() {
                    HStack(spacing: Spacing.xs) {
                        Text("Avg TTFT:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(avgTtft) ms")
                            .font(.caption.bold())
                            .foregroundStyle(Theme.warning)
                    }
                }
                
                Text("Across \(statsStore.history.count) generations.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                
                speedChartView
            }
        }
    }
    
    /// Swift Charts tok/s over the last 50 generations (DESIGN.md "chart of
    /// tok/s over time").
    @ViewBuilder
    private var speedChartView: some View {
        let points = statsStore.history
            .suffix(50)
            .filter { ($0.tokensPerS ?? 0) > 0 }
            .map { (date: $0.date, value: $0.tokensPerS ?? 0) }
        if points.count >= 2 {
            Chart(points, id: \.date) { point in
                LineMark(x: .value("Time", point.date),
                         y: .value("tok/s", point.value))
                    .foregroundStyle(Theme.accentCyan)
                PointMark(x: .value("Time", point.date),
                          y: .value("tok/s", point.value))
                    .foregroundStyle(Theme.accentCyan)
            }
            .chartYAxis {
                AxisMarks(position: .trailing)
            }
            .frame(height: 120)
        } else {
            Text("Need at least two generations to draw a chart.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - BenchmarkView

/// Benchmark screen (M6 chunk 3, DESIGN.md "Stats and Benchmark"): fixed
/// prompts (short + medium), runs through a job, shows TTFT and tok/s,
/// saves to history, compare with previous runs ("+4 % faster").
struct BenchmarkView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var statsStore: StatsStore
    
    private struct BenchmarkCase: Identifiable {
        let id: String
        let title: String
        let prompt: String
    }
    
    /// Fixed prompts (TASK.md M6: "fixed prompt (short + medium)").
    private static let cases: [BenchmarkCase] = [
        BenchmarkCase(id: "short", title: "Short prompt",
                      prompt: "List three uses of a laptop GPU in one sentence each."),
        BenchmarkCase(id: "medium", title: "Medium prompt",
                      prompt: """
                      Explain what a quantized language model is, why quantization \
                      shrinks the memory footprint, and what trade-offs it makes. \
                      Use short paragraphs and one small markdown list.
                      """),
    ]
    
    private struct RunResult {
        var ttftMs: Int?
        var tokensPerS: Double?
        var completionTokens: Int?
        var totalMs: Int?
    }
    
    private struct RunState {
        var elapsed: Int
        var ttftMs: Int?
        var tokensPerS: Double?
    }
    
    @State private var running = false
    @State private var currentCaseIndex = 0
    @State private var runState: RunState?
    @State private var results: [RunResult?] = [nil, nil]
    @State private var error: String?
    @State private var elapsedTimer: Task<Void, Never>?
    
    private var modelKey: String? { modelStore.loadedKey }
    
    /// History entries for the currently loaded model (newest last).
    private var benchmarkRuns: [GenerationHistoryEntry] {
        statsStore.history.filter { $0.model != nil && $0.model == modelKey }
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    introCard
                    runButton
                    if running { progressCard }
                    if let error { errorCard(error) }
                    if results.contains(where: { $0 != nil }) { resultsCards }
                    historyCard
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Benchmark")
            .onDisappear { elapsedTimer?.cancel() }
        }
    }
    
    private var introCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Benchmark", systemImage: "speedometer")
                    .font(.headline)
                
                Text("Runs two fixed prompts (short + medium) through the loaded model and reports TTFT and tokens/s.\n\nResults save to history so you can compare runs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                
                if let modelKey {
                    PillBadge(text: modelKey, systemImage: "cpu", tint: Theme.accentCyan)
                } else {
                    Text("No model loaded — load one in the Models tab first.")
                        .font(.caption)
                        .foregroundStyle(Theme.warning)
                }
            }
        }
    }
    
    private var runButton: some View {
        GradientButton(title: running ? "Running..." : "Run benchmark",
                       systemImage: "play.fill",
                       isDisabled: running || modelKey == nil || !connectionManager.linkState.isConnected) {
            Haptics.tap()
            startRun()
        }
    }
    
    private var progressCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(spacing: Spacing.xs) {
                    ProgressView()
                    Text("Prompt \(currentCaseIndex + 1) of \(Self.cases.count): \(Self.cases[currentCaseIndex].title)")
                        .font(.caption.bold())
                }
                if let runState {
                    HStack(spacing: Spacing.md) {
                        Label("\(runState.elapsed)s", systemImage: "clock")
                        if let ttft = runState.ttftMs {
                            Label("\(ttft) ms TTFT", systemImage: "bolt")
                        }
                        if let tps = runState.tokensPerS {
                            Label(String(format: "%.1f tok/s", tps), systemImage: "speedometer")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
    
    private func errorCard(_ message: String) -> some View {
        GlassCard {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.danger)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
    // MARK: - Results
    
    private var resultsCards: some View {
        VStack(spacing: Spacing.sm) {
            ForEach(Array(Self.cases.enumerated()), id: \.element.id) { index, testCase in
                if let result = results[index] {
                    resultCard(title: testCase.title, result: result)
                }
            }
        }
    }
    
    private func resultCard(title: String, result: RunResult) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title).font(.caption.bold())
                HStack(spacing: Spacing.md) {
                    if let ttft = result.ttftMs {
                        Label("\(ttft) ms", systemImage: "bolt").font(.caption)
                    }
                    if let tps = result.tokensPerS {
                        Label(String(format: "%.1f tok/s", tps),
                              systemImage: "speedometer").font(.caption)
                    }
                    if let tokens = result.completionTokens {
                        Label("\(tokens) tok", systemImage: "number").font(.caption)
                    }
                }
                .foregroundStyle(.secondary)
            }
        }
    }
    
    // MARK: - History
    
    private var historyCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Benchmark history", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                let runs = Array(benchmarkRuns.suffix(8).reversed())
                if runs.isEmpty {
                    Text("No benchmark runs yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(runs.enumerated()), id: \.element.id) { position, entry in
                        // `runs` is newest-first, so the chronologically
                        // previous run for a row sits one position below it.
                        historyRow(entry: entry,
                                   delta: position < runs.count - 1
                                       ? deltaString(current: entry.tokensPerS ?? 0,
                                                     previous: runs[position + 1].tokensPerS ?? 0)
                                       : nil)
                    }
                }
            }
        }
    }
    
    private func historyRow(entry: GenerationHistoryEntry, delta: String?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                if let tps = entry.tokensPerS, tps > 0 {
                    Text(String(format: "%.1f tok/s", tps))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let delta {
                Text(delta).font(.caption2.bold())
                    .foregroundStyle(delta.hasPrefix("+") ? Theme.success : Theme.danger)
            }
        }
        .padding(.vertical, 2)
    }
    
    /// "+4 % faster" / "-2 % slower" vs the previous run (DESIGN.md).
    private func deltaString(current: Double, previous: Double) -> String? {
        guard previous > 0, current > 0 else { return nil }
        let pct = (current - previous) / previous * 100
        guard abs(pct) >= 0.5 else { return "±0 %" }
        return pct > 0 ? String(format: "+%.0f %% faster", pct)
                       : String(format: "-%.0f %% slower", abs(pct))
    }
    // MARK: - Run logic
    
    private func startRun() {
        error = nil
        results = [nil, nil]
        running = true
        currentCaseIndex = 0
        runState = RunState(elapsed: 0, ttftMs: nil, tokensPerS: nil)
        elapsedTimer?.cancel()
        elapsedTimer = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, var state = runState else { break }
                state.elapsed += 1
                runState = state
            }
        }
        Task { await runAllCases() }
    }
    
    private func runAllCases() async {
        guard let client = connectionManager.client else {
            finishRun(error: BridgeError.offline.errorDescription)
            return
        }
        for (index, testCase) in Self.cases.enumerated() {
            currentCaseIndex = index
            runState = RunState(elapsed: 0, ttftMs: nil, tokensPerS: nil)
            do {
                let result = try await runCase(testCase, client: client)
                results[index] = result
            } catch let bridgeError as BridgeError {
                finishRun(error: bridgeError.errorDescription)
                return
            } catch {
                finishRun(error: error.localizedDescription)
                return
            }
        }
        finishRun(error: nil)
    }
    /// Runs one fixed prompt through a bridge job and collects its stats.
    private func runCase(_ testCase: BenchmarkCase, client: BridgeClient) async throws -> RunResult {
        let request = ChatJobCreateRequest(
            model: modelKey,
            messages: [ChatRequestMessage(role: "user", content: .text(testCase.prompt))],
            params: nil,
            conversationId: nil,
            messageId: nil)
        let created = try await client.createJob(request)
        var ttftMs: Int?
        var tokensPerS: Double?
        var completionTokens: Int?
        var totalMs: Int?
        var finished = false
        for try await event in client.streamJob(id: created.jobId, from: 0) {
            switch event {
            case .stats(let payload):
                ttftMs = payload.ttftMs ?? ttftMs
                tokensPerS = payload.tokensPerS ?? tokensPerS
                await MainActor.run {
                    var state = runState
                    state?.ttftMs = ttftMs
                    state?.tokensPerS = tokensPerS
                    runState = state
                }
            case .done(let payload):
                if let stats = payload.stats {
                    ttftMs = stats.ttftMs ?? ttftMs
                    tokensPerS = stats.tokensPerS ?? tokensPerS
                    completionTokens = stats.completionTokens ?? completionTokens
                    totalMs = stats.totalMs ?? totalMs
                }
                finished = true
            case .failed(let message):
                throw BridgeError.server(code: "benchmark", message: message)
            case .delta:
                break
            }
        }
        guard finished else {
            throw BridgeError.server(code: "benchmark", message: "Job ended without a result.")
        }
        return RunResult(ttftMs: ttftMs, tokensPerS: tokensPerS,
                         completionTokens: completionTokens, totalMs: totalMs)
    }
    
    private func finishRun(error: String?) {
        elapsedTimer?.cancel()
        running = false
        runState = nil
        self.error = error
        if error == nil {
            // Save results to history (DESIGN.md: compare runs).
            for result in results.compactMap({ $0 }) {
                statsStore.recordBenchmark(model: modelKey,
                                           result: (result.ttftMs, result.tokensPerS,
                                                    result.completionTokens, result.totalMs))
            }
            Haptics.success()
        } else {
            Haptics.warning()
        }
    }
}