import SwiftUI
import Charts

/// The series the history chart can show.
enum StatsChartSeries: String, CaseIterable, Identifiable {
    case gpuLoad, gpuTemp, vramUsed, ram, cpu, power, cpuPower, battery
    var id: String { rawValue }

    var label: String {
        switch self {
        case .gpuLoad: "GPU load"
        case .gpuTemp: "GPU temperature"
        case .vramUsed: "Video memory"
        case .ram: "Available RAM"
        case .cpu: "CPU"
        case .power: "GPU power"
        case .cpuPower: "CPU power"
        case .battery: "Battery"
        }
    }

    func value(for sample: SystemSample) -> Double? {
        switch self {
        case .gpuLoad: sample.gpu?.utilPct
        case .gpuTemp: sample.gpu?.tempC
        case .vramUsed: sample.gpu?.vramUsedMb.map { $0 / 1024 }
        case .ram: sample.ramAvailableMb.map { $0 / 1024 }
        case .cpu: sample.cpuPct
        case .power: sample.gpu?.powerW
        case .cpuPower: sample.cpuPowerW
        case .battery: sample.battery?.percent
        }
    }

    func text(_ value: Double) -> String {
        switch self {
        case .gpuLoad, .cpu, .battery: String(format: "%.0f %%", value)
        case .gpuTemp: String(format: "%.0f °C", value)
        case .vramUsed, .ram: String(format: "%.1f GB", value)
        case .power, .cpuPower: String(format: "%.0f W", value)
        }
    }

    /// Percentages keep their full scale; the rest follows the data.
    var fixedRange: ClosedRange<Double>? {
        switch self {
        case .gpuLoad, .cpu, .battery: 0...100
        default: nil
        }
    }
}

struct MonitorView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var system: SystemMonitor
    @EnvironmentObject private var speed: ModelSpeedStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        NavigationStack {
            Page {
                if connection.linkState.isConnected {
                    MetersCard()
                    HistoryCard()
                } else {
                    OfflineCard()
                }
            } trailing: {
                if connection.linkState.isConnected {
                    ModelSpeedCard()
                    UsageCard()
                    HStack(spacing: Spacing.sm) {
                        Button("Processes") { router.showProcesses = true }
                        Button("Checkup") { router.showCheckup = true }
                    }
                    .buttonStyle(.nexSecondary)
                }
            }
            .navigationTitle("Monitor")
            .modifier(RootToolbar())
            .refreshable {
                await system.refresh()
                await laptop.refreshUsage()
            }
        }
        .onAppear {
            system.addConsumer()
            speed.addConsumer()
            Task { await laptop.refreshUsage() }
        }
        .onDisappear {
            system.removeConsumer()
            speed.removeConsumer()
        }
    }
}

private struct MetersCard: View {
    @EnvironmentObject private var system: SystemMonitor

    private struct Meter: Identifiable {
        var id: String
        var value: String
        var detail: String
        var share: Double?
        var level = "ready"
    }

    private var meters: [Meter] {
        guard let sample = system.latest else { return [] }
        var result: [Meter] = []
        if let gpu = sample.gpu {
            result.append(Meter(id: "GPU", value: percent(gpu.utilPct),
                                detail: [gpu.tempC.map { String(format: "%.0f °C", $0) },
                                         gpu.powerW.map { String(format: "%.0f W", $0) }]
                                    .compactMap { $0 }.joined(separator: ", "),
                                share: gpu.utilPct.map { $0 / 100 },
                                level: (gpu.tempC ?? 0) >= 87 ? "bad" : "ready"))
            result.append(Meter(id: "Video memory", value: Format.gigabytes(gpu.vramUsedMb),
                                detail: "of \(Format.gigabytes(gpu.vramTotalMb))",
                                share: share(gpu.vramUsedMb, gpu.vramTotalMb)))
        }
        result.append(Meter(id: "RAM", value: Format.gigabytes(sample.ramAvailableMb),
                            detail: "available of \(Format.gigabytes(sample.ramTotalMb))",
                            share: share(sample.ramUsedMb, sample.ramTotalMb),
                            level: (sample.ramAvailableMb ?? 9999) < 1024 ? "bad" : "ready"))
        result.append(Meter(id: "CPU", value: percent(sample.cpuPct),
                            detail: sample.cpuPowerW.map { String(format: "%.0f W", $0) } ?? "",
                            share: sample.cpuPct.map { $0 / 100 }))
        if let battery = sample.battery {
            result.append(Meter(id: "Battery", value: percent(battery.percent),
                                detail: battery.onAc == false ? "on battery"
                                    : battery.charging == true ? "charging" : "plugged in",
                                share: battery.percent.map { $0 / 100 },
                                level: battery.onAc == false && (battery.percent ?? 100) <= 20
                                    ? "bad" : "ready"))
        }
        if let disk = sample.disk, let free = disk.freeGb, let total = disk.totalGb, total > 0 {
            result.append(Meter(id: "Disk", value: String(format: "%.0f GB", free),
                                detail: String(format: "free of %.0f GB", total),
                                share: 1 - free / total, level: free < 15 ? "warn" : "ready"))
        }
        return result
    }

    private func percent(_ value: Double?) -> String {
        value.map { String(format: "%.0f %%", $0) } ?? "–"
    }

    private func share(_ part: Double?, _ whole: Double?) -> Double? {
        guard let part, let whole, whole > 0 else { return nil }
        return part / whole
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            CardHeader(title: "Right now")
            if meters.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 160)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: Spacing.lg,
                                         alignment: .topLeading)],
                      alignment: .leading, spacing: Spacing.md) {
                ForEach(meters) { meter in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(meter.id).font(.caption).foregroundStyle(.secondary)
                        Text(meter.value)
                            .font(NexFont.number)
                            .contentTransition(.numericText())
                        MeterBar(value: meter.share ?? 0,
                                 tint: meter.level == "ready" ? Theme.accent
                                                              : Theme.color(for: meter.level))
                        Text(meter.detail.isEmpty ? " " : meter.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .nexCard()
    }
}

private struct HistoryCard: View {
    @EnvironmentObject private var system: SystemMonitor
    @State private var series: StatsChartSeries = .gpuLoad
    @State private var window = 1800
    @State private var selected: Date?

    private struct Point: Identifiable {
        var date: Date
        var value: Double
        var id: Date { date }
    }

    /// At most about 240 points: more can't be seen and slows the chart.
    private var points: [Point] {
        let all = system.history.compactMap { sample -> Point? in
            guard let t = sample.t, let value = series.value(for: sample) else { return nil }
            return Point(date: Date(timeIntervalSince1970: t), value: value)
        }
        let step = max(1, all.count / 240)
        return all.enumerated().filter { $0.offset % step == 0 }.map(\.element)
    }

    var body: some View {
        let points = points
        let marked = selected.flatMap { date in
            points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        }
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack {
                Menu {
                    Picker("Show", selection: $series) {
                        ForEach(StatsChartSeries.allCases) { Text($0.label).tag($0) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(series.label).font(NexFont.heading)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .foregroundStyle(Color.primary)
                }
                Spacer()
                if let shown = marked ?? points.last {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(series.text(shown.value)).font(NexFont.number)
                        if marked != nil {
                            Text(shown.date.formatted(date: .omitted, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if points.count < 2 {
                Text(series == .cpuPower && system.latest != nil && system.latest?.cpuPowerW == nil
                     ? "This laptop doesn't report its CPU power."
                     : "The chart fills up while the bridge is running.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                chart(points, marked: marked)
            }
            Picker("Time", selection: $window) {
                Text("30 min").tag(1800)
                Text("6 h").tag(21_600)
                Text("24 h").tag(86_400)
            }
            .pickerStyle(.segmented)
        }
        .nexCard()
        .task(id: window) { await system.loadHistory(seconds: window) }
    }

    private func chart(_ points: [Point], marked: Point?) -> some View {
        let values = points.map(\.value)
        let low = values.min() ?? 0
        let high = values.max() ?? 1
        let pad = max((high - low) * 0.15, 0.5)
        let range = series.fixedRange ?? max(0, low - pad)...(high + pad)
        return Chart {
            ForEach(points) { point in
                AreaMark(x: .value("Time", point.date),
                         yStart: .value("Low", range.lowerBound),
                         yEnd: .value(series.label, point.value))
                    .foregroundStyle(LinearGradient(
                        colors: [Theme.accent.opacity(0.28), Theme.accent.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.date), y: .value(series.label, point.value))
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
            if let marked {
                RuleMark(x: .value("Time", marked.date))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                PointMark(x: .value("Time", marked.date), y: .value(series.label, marked.value))
                    .foregroundStyle(Theme.accent)
            }
        }
        .chartYScale(domain: range)
        .chartXSelection(value: $selected)
        .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .frame(height: 200)
        .accessibilityLabel("\(series.label), between \(series.text(low)) and \(series.text(high))")
    }
}

private struct ModelSpeedCard: View {
    @EnvironmentObject private var speed: ModelSpeedStore
    @EnvironmentObject private var speedTest: SpeedTestStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            CardHeader(title: "Model speed") {
                Button("Speed test") { router.showSpeedTest = true }
                    .font(.subheadline)
            }
            if let latest = speed.latest {
                HStack(alignment: .top) {
                    figure("Writing", latest.tgTps, "tok/s")
                    figure("Reading", latest.ppTps, "tok/s")
                    figure("Drafts used", latest.accPct, "%")
                }
                let recent = speed.history.compactMap(\.tgTps)
                if recent.count > 1 {
                    Chart(Array(recent.enumerated()), id: \.offset) { index, value in
                        BarMark(x: .value("Request", index), y: .value("tok/s", value),
                                width: .ratio(0.6))
                            .foregroundStyle(Theme.accent.opacity(index == recent.count - 1 ? 1 : 0.45))
                            .cornerRadius(2)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) }
                    .frame(height: 90)
                    .accessibilityLabel("Writing speed of the last \(recent.count) requests")
                }
            } else {
                Text("No requests yet. The numbers show up after the model has answered something.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let slowdown = speedTest.state?.slowdown?.message {
                Notice(text: slowdown)
            }
        }
        .nexCard()
    }

    private func figure(_ title: String, _ value: Double?, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value.map { $0.formatted(.number.precision(.fractionLength(0))) } ?? "–")
                    .font(NexFont.number)
                Text(unit).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct UsageCard: View {
    @EnvironmentObject private var laptop: LaptopStore

    private enum Measure: String, CaseIterable, Identifiable {
        case tokens = "Tokens", requests = "Requests", energy = "Energy"
        var id: String { rawValue }

        func value(_ day: UsageDay) -> Double {
            switch self {
            case .tokens: Double(day.outputTokens)
            case .requests: Double(day.requests)
            case .energy: day.gpuWh + (day.cpuWh ?? 0)
            }
        }
    }

    @State private var measure: Measure = .tokens

    private static let parser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func text(_ value: Double) -> String {
        switch measure {
        case .tokens, .requests: Format.count(Int(value))
        case .energy: value >= 1000 ? String(format: "%.1f kWh", value / 1000)
                                    : String(format: "%.0f Wh", value)
        }
    }

    var body: some View {
        if let today = laptop.usage.last {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Usage")
                HStack(alignment: .top) {
                    total("Today", measure.value(today))
                    total("14 days", laptop.usage.map { measure.value($0) }.reduce(0, +))
                }
                Chart(laptop.usage) { day in
                    BarMark(x: .value("Day", Self.parser.date(from: day.day) ?? .now, unit: .day),
                            y: .value(measure.rawValue, measure.value(day)), width: .ratio(0.6))
                        .foregroundStyle(Theme.accent.opacity(day.id == today.id ? 1 : 0.45))
                        .cornerRadius(3)
                }
                .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 4)) { _ in
                        AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                    }
                }
                .frame(height: 120)
                Picker("Show", selection: $measure) {
                    ForEach(Measure.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if measure == .energy {
                    Text(laptop.usage.contains { ($0.cpuWh ?? 0) > 0 }
                         ? "Graphics card and processor, without the screen and the rest. The processor counts since 4.1."
                         : "Energy counts the graphics card only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .nexCard()
        }
    }

    private func total(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(text(value)).font(NexFont.number)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
