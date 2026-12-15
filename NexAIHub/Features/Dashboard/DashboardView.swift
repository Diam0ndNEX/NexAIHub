import SwiftUI
import Charts

// MARK: - DashboardView

/// Dashboard tab (M6 chunk 2, DESIGN.md "Dashboard"): connection card, loaded
/// model card, live tiles grid, Swift Charts history, warnings banner, keep-awake
/// toggle, link to Stats/Benchmark.
struct DashboardView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var systemMonitor: SystemMonitor
    @EnvironmentObject private var keepAwakeStore: KeepAwakeStore
    
    @State private var showConnections = false
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    connectionCard
                    loadedModelCard
                    warningsBanner
                    LiveTilesGrid()
                    HistoryChartsView()
                    keepAwakeToggle
                    NavigationLink(destination: StatsRootView()) {
                        HStack {
                            Label("Stats & Benchmark", systemImage: "chart.line.uptrend.xyaxis")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.tertiary)
                        }
                        .glassCard()
                    }
                    .buttonStyle(.plain)
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Dashboard")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    ConnectionBadge { showConnections = true }
                }
            }
            .sheet(isPresented: $showConnections) {
                ConnectionsSheet()
            }
            .onAppear {
                systemMonitor.addConsumer()
                Task { await systemMonitor.loadHistory() }
                Task { await keepAwakeStore.refresh() }
            }
            .onDisappear {
                systemMonitor.removeConsumer()
            }
            .refreshable {
                await systemMonitor.refresh()
            }
        }
    }
    
    // MARK: - Connection card
    
    private var connectionCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack {
                    Label("Connection", systemImage: "network")
                        .font(.headline)
                    Spacer()
                    ConnectionBadge { showConnections = true }
                }
                
                if case .connected(let endpoint, let latency) = connectionManager.linkState {
                    HStack(spacing: Spacing.sm) {
                        PillBadge(text: endpoint.label, tint: Theme.success)
                        Text("\(latency) ms")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if case .connecting = connectionManager.linkState {
                    Text("Connecting...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if case .offline(let reason) = connectionManager.linkState {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Checking...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
    
    // MARK: - Loaded model card
    
    private var loadedModelCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Label("Loaded model", systemImage: "cpu")
                    .font(.headline)
                
                if let model = modelStore.loadedModel {
                    HStack(spacing: Spacing.sm) {
                        Text(model.displayName)
                            .font(.title3.bold())
                        if let quant = model.quant, let size = model.sizeBytes {
                            Text("\(quant) · \(ModelRowView.formatBytes(size))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    
                    if let loadedContext = model.loadedContext {
                        Text("Context: \(loadedContext.formatted()) tokens")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("No model loaded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
    
    // MARK: - Warnings banner
    
    private var warningsBanner: some View {
        WarningsBanner(sample: systemMonitor.latest)
    }
    
    // MARK: - Keep awake toggle
    
    private var keepAwakeToggle: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack {
                    Label("Keep awake", systemImage: "power")
                        .font(.headline)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { keepAwakeStore.enabled },
                        set: { newValue in
                            Haptics.selection()
                            Task { await keepAwakeStore.set(enabled: newValue) }
                        }
                    ))
                    .labelsHidden()
                }
                if keepAwakeStore.active {
                    Text("Active while a job runs or the app is in use.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}