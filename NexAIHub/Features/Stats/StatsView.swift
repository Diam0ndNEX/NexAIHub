import SwiftUI
import Charts

// MARK: - StatsChartSeries (M20)

/// Which history series the Stats chart plots (M20: the chart got a
/// picker — RAM was the only option before).
enum StatsChartSeries: String, CaseIterable, Identifiable {
    case ram, cpu, gpuTemp, vramUsed, battery
    var id: String { rawValue }
    var shortLabel: String {
        switch self {
        case .ram: "RAM"
        case .cpu: "CPU"
        case .gpuTemp: "GPU°"
        case .vramUsed: "VRAM"
        case .battery: "Batt"
        }
    }
    var unit: String {
        switch self {
        case .ram, .vramUsed: "MB"
        case .cpu, .battery: "%"
        case .gpuTemp: "°C"
        }
    }
    func value(for sample: SystemSample) -> Double? {
        switch self {
        case .ram: sample.ramAvailableMb
        case .cpu: sample.cpuPct
        case .gpuTemp: sample.gpu?.tempC
        case .vramUsed: sample.gpu?.vramUsedMb
        case .battery: sample.battery?.percent
        }
    }
}

// MARK: - StatsView (M19)

/// The Stats tab: the important laptop numbers big — available RAM
/// (warn under 1.5 GB, red under 1 GB), GPU temperature and VRAM, CPU
/// and battery/charging — plus model speed read from Basalt's log
/// (pp=/tg=/acc=) and the generation history.
///
/// M21 phase 2: the history chart zooms 30 min / 6 h / 24 h (the
/// bridge keeps 24 h of samples), plus pull-to-refresh.
struct StatsView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var systemMonitor: SystemMonitor
    @EnvironmentObject private var modelSpeedStore: ModelSpeedStore
    @EnvironmentObject private var statsStore: StatsStore

    // RAM thresholds (MB): warn under 1.5 GB, red under 1 GB.
    static let ramWarnMb = 1536.0
    static let ramDangerMb = 1024.0

    /// M20: which series the history chart plots.
    @State private var chartSeries: StatsChartSeries = .ram
    /// M21 phase 2: the chart window (seconds).
    @State private var historyWindow = 1800

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    batteryBanner
                    systemTiles
                    historyChart
                    modelSpeedCard
                    generationHistoryCard
                }
                .padding()
            }
            .background(AppBackground())
            .navigationTitle("Stats")
            .onAppear {
                systemMonitor.addConsumer()
                modelSpeedStore.addConsumer()
                Task { await systemMonitor.loadHistory(seconds: historyWindow) }
            }
            .onDisappear {
                systemMonitor.removeConsumer()
                modelSpeedStore.removeConsumer()
            }
            // M21 phase 2: pull to refresh everything on this screen.
            .refreshable {
                async let system: Void = systemMonitor.refresh()
                async let speed: Void = modelSpeedStore.refresh()
                async let history: Void = systemMonitor.loadHistory(
                    seconds: historyWindow)
                _ = await (system, speed, history)
            }
        }
    }

    // MARK: Battery / charger

    /// "My charger is unreliable, so tell me when the laptop runs on battery."
    @ViewBuilder
    private var batteryBanner: some View {
        if let battery = systemMonitor.latest?.battery,
           let onAc = battery.onAc, !onAc {
            GlassCard {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "battery.25")
                        .font(.title2)
                        .foregroundStyle(Theme.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Running on battery")
                            .font(.subheadline.weight(.semibold))
                        Text(battery.percent.map { "Charged to \(Int($0))%. Your charger is unreliable — plug in if you can, the laptop may die mid-generation." }
                                ?? "Your charger is unreliable — plug in if you can.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: System tiles

    private var systemTiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: Spacing.sm)],
                  spacing: Spacing.sm) {
            ramTile
            gpuTile
            cpuTile
            batteryTile
        }
    }

    private var ramTile: some View {
        let sample = systemMonitor.latest
        let available = sample?.ramAvailableMb
        let total = sample?.ramTotalMb ?? 0
        let tint: Color
        if let available, available < Self.ramDangerMb {
            tint = Theme.danger
        } else if let available, available < Self.ramWarnMb {
            tint = Theme.warning
        } else {
            tint = Theme.success
        }
        return GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Label("RAM available", systemImage: "memorychip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let available {
                    Text(String(format: "%.1f GB", available / 1024))
                        .font(Type.statNumber())
                        .monospacedDigit()
                        .foregroundStyle(tint)
                    if total > 0 {
                        Text("of \(String(format: "%.0f GB", total / 1024)) total")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if available < Self.ramWarnMb {
                        Text(available < Self.ramDangerMb
                             ? "Very low — close something."
                             : "Getting low.")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tint)
                    }
                } else {
                    Text("—").font(Type.statNumber()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var gpuTile: some View {
        let gpu = systemMonitor.latest?.gpu
        return GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Label("GPU", systemImage: "display.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let gpu {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if let temp = gpu.tempC {
                            Text(String(format: "%.0f°C", temp))
                                .font(Type.statNumber())
                                .monospacedDigit()
                                .foregroundStyle(temp >= 85 ? Theme.danger : Theme.info)
                        } else {
                            Text("no temp sensor")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let vramUsed = gpu.vramUsedMb, let vramTotal = gpu.vramTotalMb,
                           vramTotal > 0 {
                            Text(String(format: "%.1f/%.0f GB VRAM",
                                        vramUsed / 1024, vramTotal / 1024))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let name = gpu.name {
                        Text(name)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                } else {
                    Text("—").font(Type.statNumber()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var cpuTile: some View {
        let cpu = systemMonitor.latest?.cpuPct
        return GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Label("CPU", systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let cpu {
                    Text(String(format: "%.0f%%", cpu))
                        .font(Type.statNumber())
                        .monospacedDigit()
                        .foregroundStyle(cpu >= 90 ? Theme.danger : Theme.info)
                } else {
                    Text("—").font(Type.statNumber()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var batteryTile: some View {
        let battery = systemMonitor.latest?.battery
        return GlassCard {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Label("Battery", systemImage: "battery.100percent")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let battery {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let percent = battery.percent {
                            Text(String(format: "%.0f%%", percent))
                                .font(Type.statNumber())
                                .monospacedDigit()
                                .foregroundStyle(battery.onAc == false
                                                 ? Theme.warning : Theme.success)
                        } else {
                            Text("—").font(Type.statNumber())
                                .foregroundStyle(.secondary)
                        }
                        if let charging = battery.charging, charging {
                            PillBadge(text: "charging",
                                      systemImage: "bolt.fill",
                                      tint: Theme.success)
                        } else if let onAc = battery.onAc, onAc {
                            PillBadge(text: "on AC", tint: Theme.info)
                        }
                    }
                } else {
                    Text("no battery sensor").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Charts

    /// M20: one chart, five series (RAM/CPU/GPU temp/VRAM/battery),
    /// selected with a picker. M21 phase 2: the window zooms too —
    /// 30 min (fine samples), 6 h and 24 h (coarse samples).
    private var historyChart: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(spacing: Spacing.sm) {
                    Label("History (\(systemMonitor.historyWindowLabel))",
                          systemImage: "chart.xyaxis.line")
                        .font(.headline)
                    Spacer(minLength: 0)
                    Picker("Series", selection: $chartSeries) {
                        ForEach(StatsChartSeries.allCases) { series in
                            Text(series.shortLabel).tag(series)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                Picker("Window", selection: $historyWindow) {
                    Text("30 min").tag(1800)
                    Text("6 h").tag(21600)
                    Text("24 h").tag(86400)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: historyWindow) { seconds in
                    Task {
                        await systemMonitor.loadHistory(seconds: seconds)
                    }
                }
                let points = chartPoints
                if points.count >= 2 {
                    Chart(points, id: \.date) { point in
                        LineMark(x: .value("Time", point.date),
                                 y: .value(chartSeries.unit, point.value))
                            .foregroundStyle(Theme.accentCyan)
                    }
                    .chartYAxis { AxisMarks(position: .trailing) }
                    .frame(height: 100)
                } else {
                    Text("Collecting samples…")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var chartPoints: [(date: Date, value: Double)] {
        systemMonitor.history.compactMap { sample in
            guard let value = chartSeries.value(for: sample) else { return nil }
            return (date: Date(timeIntervalSince1970: sample.t ?? 0),
                    value: value)
        }
    }

    // MARK: Model speed (Basalt log)

    private var modelSpeedCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Model speed (Basalt log)", systemImage: "speedometer")
                    .font(.headline)
                if let latest = modelSpeedStore.latest {
                    HStack(spacing: Spacing.lg) {
                        speedMetric(title: "Prompt read",
                                    value: latest.ppTps.map { String(format: "%.0f t/s", $0) },
                                    tint: Theme.info)
                        speedMetric(title: "Generation",
                                    value: latest.tgTps.map { String(format: "%.1f t/s", $0) },
                                    tint: Theme.accentCyan)
                        speedMetric(title: "Drafts accepted",
                                    value: latest.accPct.map { String(format: "%.0f%%", $0) },
                                    tint: Theme.success)
                    }
                    speedHistoryChart
                } else if modelSpeedStore.error != nil {
                    Text(modelSpeedStore.error ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No generations recorded yet. The bridge reads Basalt's log (lines with \"done\" carry pp=/tg=/acc=); values appear here after the model generates something.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let logPath = modelSpeedStore.logPath, !logPath.isEmpty {
                    Text("log: \(logPath)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func speedMetric(title: String, value: String?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value ?? "—")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(value == nil ? Color.secondary : tint)
        }
    }

    @ViewBuilder
    private var speedHistoryChart: some View {
        let points = modelSpeedStore.history
            .suffix(30)
            .filter { ($0.tgTps ?? 0) > 0 }
            .map { (date: Date(timeIntervalSince1970: $0.t ?? 0),
                   value: $0.tgTps ?? 0) }
        if points.count >= 2 {
            Chart(points, id: \.date) { point in
                LineMark(x: .value("Time", point.date),
                         y: .value("t/s", point.value))
                    .foregroundStyle(Theme.accentCyan)
                PointMark(x: .value("Time", point.date),
                          y: .value("t/s", point.value))
                    .foregroundStyle(Theme.accentCyan)
            }
            .chartYAxis { AxisMarks(position: .trailing) }
            .frame(height: 90)
        }
    }

    // MARK: Generation history (kept from the old Stats screen)

    private var generationHistoryCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("Generation history", systemImage: "clock")
                    .font(.headline)
                HStack(spacing: Spacing.lg) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("TODAY")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(statsStore.tokensToday().formatted())
                            .font(.title3.bold())
                            .monospacedDigit()
                        Text("tokens")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("THIS WEEK")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(statsStore.tokensThisWeek().formatted())
                            .font(.title3.bold())
                            .monospacedDigit()
                        Text("tokens")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let avg = statsStore.averageTokensPerS() {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("AVERAGE")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(String(format: "%.1f", avg))
                                .font(.title3.bold())
                                .monospacedDigit()
                            Text("tok/s")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Across \(statsStore.history.count) generations (emergency chat + benchmark runs).")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}