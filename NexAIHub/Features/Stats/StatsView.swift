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
    // Placeholder for now - will be implemented with history persistence
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    GlassCard {
                        VStack(alignment: .leading, spacing: Spacing.sm) {
                            Label("Generation history", systemImage: "clock")
                                .font(.headline)
                            
                            Text("Stats will appear here once generations finish.\n\nThe app stores: model, TTFT, tok/s, tokens, duration for every completed message.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    
                    GlassCard {
                        VStack(alignment: .leading, spacing: Spacing.sm) {
                            Label("Speed over time", systemImage: "speedometer")
                                .font(.headline)
                            
                            Chart {
                                // Placeholder chart
                            }
                            .frame(height: 140)
                            
                            Text("Tokens per second across recent generations.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Stats")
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