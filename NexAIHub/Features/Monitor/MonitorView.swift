import SwiftUI
import Charts

/// The series the history chart can show.
enum StatsChartSeries: String, CaseIterable, Identifiable {
    case gpuLoad, gpuTemp, gpuClock, vramUsed, ram, cpu, totalPower, power, cpuPower
    case download, upload, diskRead, diskWrite, battery
    var id: String { rawValue }

    var label: String {
        switch self {
        case .gpuLoad: "GPU load"
        case .gpuTemp: "GPU temperature"
        case .gpuClock: "GPU clock"
        case .totalPower: "Power together"
        case .download: "Download"
        case .upload: "Upload"
        case .diskRead: "Disk reading"
        case .diskWrite: "Disk writing"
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
        case .gpuClock: sample.gpu?.clockMhz
        case .totalPower: sample.powerW
        case .download: sample.net?.downBps.map { $0 / 1_000_000 }
        case .upload: sample.net?.upBps.map { $0 / 1_000_000 }
        case .diskRead: sample.diskIo?.readBps.map { $0 / 1_000_000 }
        case .diskWrite: sample.diskIo?.writeBps.map { $0 / 1_000_000 }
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
        case .power, .cpuPower, .totalPower: String(format: "%.0f W", value)
        case .gpuClock: String(format: "%.0f MHz", value)
        case .download, .upload, .diskRead, .diskWrite: Format.rate(value * 1_000_000)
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
    @State private var series: StatsChartSeries = .gpuLoad

    var body: some View {
        NavigationStack {
            Page {
                if connection.linkState.isConnected {
                    MetersCard(show: { series = $0 })
                    HistoryCard(series: $series)
                } else {
                    OfflineCard()
                }
            } trailing: {
                if connection.linkState.isConnected {
                    ModelSpeedCard()
                    TrafficCard()
                    UsageCard()
                    HStack(spacing: Spacing.sm) {
                        Button("Processes") { router.showProcesses = true }
                        Button("Checkup") { router.showCheckup = true }
                    }
                    .buttonStyle(.nexSecondary)
                    InsideCard()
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

/// The way to battery, crashes, programs and the rest.
private struct InsideCard: View {
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(title: "Inside the laptop").padding(.bottom, Spacing.xs)
            ForEach(InsidePage.allCases) { page in
                Button { router.inside = InsideStart(page: page) } label: {
                    HStack(spacing: Spacing.sm) {
                        IconTile(icon: page.icon, tint: page.tint, size: 30)
                        Text(page.title)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if page != InsidePage.allCases.last { Divider() }
            }
        }
        .nexCard()
    }
}

private struct MetersCard: View {
    let show: (StatsChartSeries) -> Void
    @EnvironmentObject private var system: SystemMonitor

    /// The graph that belongs to a number.
    private static let graphs: [String: StatsChartSeries] = [
        "GPU": .gpuLoad, "GPU clock": .gpuClock, "Video memory": .vramUsed, "RAM": .ram, "CPU": .cpu, "Power": .totalPower, "Battery": .battery]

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
            if let clock = gpu.clockMhz {
                result.append(Meter(id: "GPU clock", value: String(format: "%.0f MHz", clock),
                                    detail: gpu.slowedBy == "heat" ? "slowed down by heat"
                                        : gpu.slowedBy == "power" ? "at its power limit" : "not held back",
                                    share: nil, level: gpu.slowedBy == "heat" ? "warn" : "ready"))
            }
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
        if let watts = sample.powerW, sample.cpuPowerW != nil, sample.gpu?.powerW != nil {
            result.append(Meter(id: "Power", value: String(format: "%.0f W", watts),
                                detail: "GPU and CPU together", share: nil))
        }
        if let battery = sample.battery {
            result.append(Meter(id: "Battery", value: percent(battery.percent),
                                detail: battery.onAc == false
                                    ? battery.minutesLeft.map { "\(Format.duration(Double($0 * 60))) left" } ?? "on battery"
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
        if let uptime = sample.uptimeS {
            result.append(Meter(id: "Laptop on for", value: Format.duration(uptime),
                                detail: "since the last restart", share: nil))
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
                        if let share = meter.share {
                            MeterBar(value: share,
                                     tint: meter.level == "ready" ? Theme.accent
                                                                  : Theme.color(for: meter.level))
                        }
                        Text(meter.detail.isEmpty ? " " : meter.detail)
                            .font(.caption2)
                            .foregroundStyle(meter.level == "warn" ? Theme.warning : Color.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard let graph = Self.graphs[meter.id] else { return }
                        Haptics.selection()
                        show(graph)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(Self.graphs[meter.id] == nil ? "" : "Shows its graph")
                }
            }
        }
        .nexCard()
    }
}

private struct HistoryCard: View {
    @EnvironmentObject private var system: SystemMonitor
    @Binding var series: StatsChartSeries
    /// A second one, dashed, to see what belongs together.
    @State private var second: StatsChartSeries?
    @State private var window = 1800
    @State private var selected: Date?
    @State private var export: ExportedTable?

    private struct Point: Identifiable {
        var date: Date
        var value: Double
        var id: Date { date }
    }

    /// At most about 240 points: more can't be seen and slows the chart.
    private var points: [Point] { points(of: series) }
    private func points(of series: StatsChartSeries) -> [Point] {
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
                        // Only what this laptop measures.
                        ForEach(StatsChartSeries.allCases.filter { item in
                            item == series || system.latest.map { item.value(for: $0) != nil } ?? true
                        }) { Text($0.label).tag($0) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(series.label).font(NexFont.heading)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .foregroundStyle(Color.primary)
                }
                Menu {
                    Picker("Compare with", selection: $second) {
                        Text("Nothing").tag(StatsChartSeries?.none)
                        ForEach(StatsChartSeries.allCases.filter { item in
                            item != series && system.latest.map { item.value(for: $0) != nil } ?? true
                        }) { Text($0.label).tag(StatsChartSeries?.some($0)) }
                    }
                    Button("Export as a table", systemImage: "tablecells") { export = ExportedTable(system.history) }
                } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 40, minHeight: 40) }
                    .accessibilityLabel("Compare or export")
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
                if let second {
                    let other = self.points(of: second)
                    HStack(spacing: 6) {
                        Capsule().fill(Color.secondary).frame(width: 14, height: 2)
                        Text("\(second.label), \((selected.flatMap { date in other.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) } } ?? other.last).map { second.text($0.value) } ?? "no numbers"). It has its own scale.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                let values = points.map(\.value)
                HStack(alignment: .top) {
                    fact("Lowest", values.min() ?? 0)
                    fact("Average", values.reduce(0, +) / Double(values.count))
                    fact("Highest", values.max() ?? 0)
                }
            }
            Picker("Time", selection: $window) {
                Text("30 min").tag(1800)
                Text("2 h").tag(7200)
                Text("6 h").tag(21_600)
                Text("24 h").tag(86_400)
            }
            .pickerStyle(.segmented)
        }
        .nexCard()
        .task(id: window) { await system.loadHistory(seconds: window) }
        .onChange(of: series) { _, new in if second == new { second = nil } }
        .sheet(item: $export) { ShareSheet(items: [$0.url]).presentationDetents([.medium, .large]) }
    }

    private func fact(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(series.text(value)).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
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
                LineMark(x: .value("Time", point.date), y: .value(series.label, point.value), series: .value("Line", "first"))
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
            if let second {
                // Scaled into the same picture: only the shape is compared.
                let other = self.points(of: second)
                let from = second.fixedRange?.lowerBound ?? other.map(\.value).min() ?? 0
                let to = second.fixedRange?.upperBound ?? other.map(\.value).max() ?? 1
                ForEach(other) { point in
                    LineMark(x: .value("Time", point.date),
                             y: .value(series.label, range.lowerBound + (point.value - from) / max(to - from, 0.001) * (range.upperBound - range.lowerBound)),
                             series: .value("Line", "second"))
                        .foregroundStyle(Color.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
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

/// The numbers of the graph as a CSV file, for Numbers or Excel.
struct ExportedTable: Identifiable {
    let url: URL
    var id: String { url.path }

    init?(_ samples: [SystemSample]) {
        guard !samples.isEmpty else { return nil }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("laptop-numbers.csv")
        guard (try? Self.text(samples).write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
    }
    static func text(_ samples: [SystemSample]) -> String {
        let columns = StatsChartSeries.allCases.filter { item in samples.contains { item.value(for: $0) != nil } }
        let clock = ISO8601DateFormatter()
        var lines = [(["Time"] + columns.map(\.label)).joined(separator: ",")]
        for sample in samples {
            guard let t = sample.t else { continue }
            let values = columns.map { item in item.value(for: sample).map { String(format: "%.2f", $0) } ?? "" }
            lines.append(([clock.string(from: Date(timeIntervalSince1970: t))] + values).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

private struct UsageCard: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter

    private enum Measure: String, CaseIterable, Identifiable {
        case tokens = "Written", read = "Read", requests = "Requests"
        case speed = "Speed", energy = "Energy", cost = "Cost"
        var id: String { rawValue }

        func value(_ day: UsageDay, cents: Double) -> Double {
            let energy = day.gpuWh + (day.cpuWh ?? 0)
            return switch self {
            case .tokens: Double(day.outputTokens)
            case .read: Double(day.promptTokens)
            case .requests: Double(day.requests)
            case .speed: day.avgTps ?? 0
            case .energy: energy
            case .cost: energy / 1000 * cents / 100
            }
        }
    }

    @State private var measure: Measure = .tokens
    /// Cents per kWh, from the owner's electricity bill. 0 = not set.
    @AppStorage("usage.centsPerKwh") private var cents = 0.0
    @State private var askPrice = false
    @State private var price = ""

    private func value(_ day: UsageDay) -> Double { measure.value(day, cents: cents) }

    /// Tokens and energy add up, a speed does not.
    private var summary: Double {
        let days = laptop.usage.map(value)
        guard measure == .speed else { return days.reduce(0, +) }
        let used = days.filter { $0 > 0 }
        return used.isEmpty ? 0 : used.reduce(0, +) / Double(used.count)
    }

    private static let parser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func text(_ value: Double) -> String {
        switch measure {
        case .tokens, .read, .requests: Format.count(Int(value))
        case .speed: String(format: "%.0f tok/s", value)
        case .cost: value.formatted(.currency(code: "EUR"))
        case .energy: value >= 1000 ? String(format: "%.1f kWh", value / 1000)
                                    : String(format: "%.0f Wh", value)
        }
    }

    var body: some View {
        if let today = laptop.usage.last {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Usage") {
                    Menu {
                        Picker("Show", selection: $measure) {
                            ForEach(Measure.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(measure.rawValue)
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                    }
                }
                HStack(alignment: .top) {
                    total("Today", value(today))
                    total(measure == .speed ? "Average, 14 days" : "14 days", summary)
                }
                Chart(laptop.usage) { day in
                    BarMark(x: .value("Day", Self.parser.date(from: day.day) ?? .now, unit: .day),
                            y: .value(measure.rawValue, value(day)), width: .ratio(0.6))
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
                Button { router.inside = InsideStart(page: .days) } label: {
                    HStack {
                        Text("Every day, with hours and heat")
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if measure == .cost {
                    Button(cents > 0 ? "Price: \(cents.formatted()) cents per kWh. Change"
                                     : "Set your electricity price") {
                        price = cents > 0 ? cents.formatted(.number.grouping(.never)) : ""
                        askPrice = true
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                }
                if measure == .energy || measure == .cost {
                    Text(laptop.usage.contains { ($0.cpuWh ?? 0) > 0 }
                         ? "Graphics card and processor, without the screen and the rest. The processor counts since 4.1."
                         : "Energy counts the graphics card only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .nexCard()
            .alert("Electricity price", isPresented: $askPrice) {
                TextField("Cents per kWh", text: $price).keyboardType(.decimalPad)
                Button("Save") {
                    let typed = price.replacingOccurrences(of: ",", with: ".")
                    cents = min(max(Double(typed) ?? 0, 0), 1000)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("How many cents you pay for one kWh. It is on your electricity bill.")
            }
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
