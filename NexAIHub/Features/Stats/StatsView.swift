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
            }
        }
    }
}

// MARK: - BenchmarkView

/// Benchmark screen (M6 chunk 3, DESIGN.md "Stats and Benchmark"): fixed
/// prompts (short + medium), runs through a job, shows TTFT and tok/s,
/// saves to history, compare with previous runs.
struct BenchmarkView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    GlassCard {
                        VStack(alignment: .leading, spacing: Spacing.sm) {
                            Label("Benchmark", systemImage: "speedometer")
                                .font(.headline)
                            
                            Text("Runs two fixed prompts (short + medium) and reports TTFT and tokens/s.\n\nResults save to history so you can compare runs.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    
                    GradientButton(title: "Run benchmark", systemImage: "play.fill") {
                        // Placeholder action
                    }
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Benchmark")
        }
    }
}