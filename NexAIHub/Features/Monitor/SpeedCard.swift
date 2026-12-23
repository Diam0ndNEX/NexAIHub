import SwiftUI
import Charts

/// How fast the model wrote and read, request by request.
struct ModelSpeedCard: View {
    @EnvironmentObject private var speed: ModelSpeedStore
    @EnvironmentObject private var speedTest: SpeedTestStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            CardHeader(title: "Model speed") {
                Button("Speed test") { router.showSpeedTest = true }
                    .font(.subheadline)
            }
            if speed.latest == nil {
                Text("No requests yet. The numbers show up after the model has answered something.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                SpeedChart(requests: speed.history)
            }
            if let slowdown = speedTest.state?.slowdown?.message {
                Notice(text: slowdown)
            }
        }
        .nexCard()
    }
}

struct SpeedChart: View {
    let requests: [ModelSpeedSample]
    @State private var measure: Measure = .writing
    @State private var selected: String?

    enum Measure: String, CaseIterable, Identifiable {
        case writing = "Writing", reading = "Reading", drafts = "Drafts used"
        var id: String { rawValue }

        func value(_ sample: ModelSpeedSample) -> Double? {
            switch self {
            case .writing: sample.tgTps
            case .reading: sample.ppTps
            case .drafts: sample.accPct
            }
        }

        var unit: String { self == .drafts ? "%" : "tok/s" }
    }

    struct Bar: Identifiable {
        var id: String
        var value: Double
        var sample: ModelSpeedSample
    }

    /// The newest requests that have this number, oldest first. The x axis
    /// is a list of names on purpose: with plain numbers Swift Charts gives
    /// the bars no width, and the chart stayed empty.
    static func bars(_ requests: [ModelSpeedSample], _ measure: Measure) -> [Bar] {
        requests.compactMap { sample in measure.value(sample).map { ($0, sample) } }
            .suffix(40).enumerated()
            .map { Bar(id: "\($0.offset)", value: $0.element.0, sample: $0.element.1) }
    }

    var body: some View {
        let bars = Self.bars(requests, measure)
        let average = bars.isEmpty ? 0 : bars.map(\.value).reduce(0, +) / Double(bars.count)
        let shown = bars.first { $0.id == selected } ?? bars.last
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Picker("Show", selection: $measure) {
                ForEach(Measure.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            if let shown {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(number(shown.value)).font(NexFont.hero).monospacedDigit()
                    Text(measure.unit).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Text(about(shown.sample, newest: shown.id == bars.last?.id))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Chart {
                    ForEach(bars) { bar in
                        BarMark(x: .value("Request", bar.id), y: .value(measure.unit, bar.value))
                            .foregroundStyle(Theme.accent.opacity(bar.id == shown.id ? 1 : 0.45))
                            .cornerRadius(2)
                    }
                    if bars.count > 2 {
                        RuleMark(y: .value("Average", average))
                            .foregroundStyle(Color.secondary)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    }
                }
                .chartXSelection(value: $selected)
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) }
                .frame(height: 130)
                .accessibilityLabel("\(measure.rawValue) of the last \(bars.count) requests, average \(number(average)) \(measure.unit)")
                HStack(alignment: .top) {
                    fact("Average", number(average))
                    fact("Best", number(bars.map(\.value).max() ?? 0))
                    fact("Lowest", number(bars.map(\.value).min() ?? 0))
                    fact("Requests", "\(bars.count)")
                }
            } else {
                Text(measure == .drafts ? "The model did not use drafts yet."
                                        : "No request with this number yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 130)
            }
        }
        .onChange(of: measure) { _, _ in selected = nil }
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0)))
    }

    private func about(_ sample: ModelSpeedSample, newest: Bool) -> String {
        var parts = [newest ? "Newest request" : "Request"]
        if let t = sample.t {
            parts.append(Date(timeIntervalSince1970: t)
                .formatted(.dateTime.day().month(.abbreviated).hour().minute()))
        }
        if let read = sample.promptTokens { parts.append("read \(Format.count(read))") }
        if let wrote = sample.outputTokens { parts.append("wrote \(Format.count(wrote)) tokens") }
        return parts.joined(separator: ", ")
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Internet and disk, now and over the last minutes.
struct TrafficCard: View {
    @EnvironmentObject private var system: SystemMonitor

    private struct Line: Identifiable {
        var id: String
        var icon: String
        var now: Double?
        var values: [Double]
    }

    private var lines: [Line] {
        let recent = system.history.suffix(90)
        func line(_ name: String, _ icon: String, _ value: (SystemSample) -> Double?) -> Line {
            Line(id: name, icon: icon, now: system.latest.flatMap(value), values: recent.compactMap(value))
        }
        var result: [Line] = []
        if system.latest?.net != nil {
            result.append(line("Download", "arrow.down") { $0.net?.downBps })
            result.append(line("Upload", "arrow.up") { $0.net?.upBps })
        }
        if system.latest?.diskIo != nil {
            result.append(line("Disk reading", "internaldrive") { $0.diskIo?.readBps })
            result.append(line("Disk writing", "square.and.pencil") { $0.diskIo?.writeBps })
        }
        return result
    }

    var body: some View {
        let lines = lines
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.md) {
                CardHeader(title: "Internet and disk")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: Spacing.lg)],
                          alignment: .leading, spacing: Spacing.md) {
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 5) {
                            Label(line.id, systemImage: line.icon)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(Format.rate(line.now)).font(NexFont.number)
                            Chart(Array(line.values.enumerated()), id: \.offset) { index, value in
                                AreaMark(x: .value("Time", index), y: .value("Speed", value))
                                    .foregroundStyle(Theme.accent.opacity(0.18))
                                LineMark(x: .value("Time", index), y: .value("Speed", value))
                                    .foregroundStyle(Theme.accent)
                                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                            }
                            .chartXAxis(.hidden)
                            .chartYAxis(.hidden)
                            // A quiet line stays flat instead of looking busy.
                            .chartYScale(domain: 0...max(100_000, line.values.max() ?? 0))
                            .frame(height: 34)
                            .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .nexCard()
        }
    }
}
