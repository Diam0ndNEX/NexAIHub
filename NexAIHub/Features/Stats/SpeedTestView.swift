import SwiftUI
import Charts

// MARK: - SpeedTestView (M21 phase 3 item 2)

/// The speed test screen: one standard prompt, prompt-reading and
/// generation speed, the history chart, the slowdown warning (with a
/// Basalt restart when the model has had a slowdown after a day or
/// more of uptime) and the optional daily run.
struct SpeedTestView: View {
    @EnvironmentObject private var speedTestStore: SpeedTestStore
    @EnvironmentObject private var serviceStore: ServiceStore
    @Environment(\.dismiss) private var dismiss

    @State private var dailyEnabled = false
    @State private var dailyTime = Date()
    @State private var dailyLoaded = false
    @State private var busyRestart = false
    @State private var restartMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    if let slowdown = speedTestStore.state?.slowdown {
                        slowdownCard(slowdown)
                    }
                    runCard
                    if let error = speedTestStore.error {
                        GlassCard {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(Theme.warning)
                        }
                    }
                    latestCard
                    historyCard
                    dailyCard
                }
                .padding(.horizontal)
                .padding(.bottom, Spacing.lg)
            }
            .background(AppBackground())
            .navigationTitle("Speed test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                speedTestStore.addConsumer()
                Task { await speedTestStore.refresh() }
            }
            .onDisappear {
                speedTestStore.removeConsumer()
            }
            .onChange(of: speedTestStore.state?.daily?.enabled) { _, enabled in
                guard !dailyLoaded else { return }
                dailyEnabled = enabled ?? false
                dailyLoaded = true
            }
            .onChange(of: speedTestStore.state?.daily?.at) { _, at in
                guard !dailyLoaded else { return }
                if let at, Self.parseHHMM(at) != nil {
                    dailyTime = Self.dateWith(at)
                    dailyLoaded = true
                }
            }
            .overlay(alignment: .bottom) {
                if let restartMessage {
                    Text(restartMessage)
                        .font(.footnote)
                        .padding(10)
                        .background(.regularMaterial,
                                    in: RoundedRectangle(cornerRadius: 10,
                                                         style: .continuous))
                        .padding(.bottom, Spacing.md)
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                withAnimation { self.restartMessage = nil }
                            }
                        }
                }
            }
        }
    }

    // MARK: Cards

    private func slowdownCard(_ slowdown: SpeedTestSlowdown) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Label("The model is slowing down",
                      systemImage: "turtle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.warning)
                Text(slowdown.message ?? "")
                    .font(.footnote)
                if slowdown.suggestRestart == true {
                    Button {
                        Haptics.tap()
                        busyRestart = true
                        Task {
                            let ok = await serviceStore.perform(id: "basalt",
                                                                action: "restart")
                            busyRestart = false
                            restartMessage = ok
                                ? "Basalt restart requested"
                                : (serviceStore.error ?? "the restart failed")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if busyRestart {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Restart Basalt")
                                .font(.footnote.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Theme.accentGradient,
                                    in: RoundedRectangle(
                                        cornerRadius: Radii.button,
                                        style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(busyRestart)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var runCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("Speed test")
                    .font(.subheadline.weight(.semibold))
                Text("Sends one standard prompt to the model and records how fast it reads prompts and generates tokens. The numbers come from Basalt's own stats when available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if speedTestStore.isRunning {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Running on the laptop — this takes a few seconds")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button {
                        Haptics.tap()
                        Task { await speedTestStore.run() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                            Text("Run speed test")
                                .font(.footnote.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Theme.accentGradient,
                                    in: RoundedRectangle(
                                        cornerRadius: Radii.button,
                                        style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
                if let prompt = speedTestStore.state?.prompt {
                    Text("Prompt: \(prompt)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var latestCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("Latest result")
                    .font(.subheadline.weight(.semibold))
                if let entry = speedTestStore.state?.latest {
                    let sourceText = entry.source == "metrics"
                        ? "Basalt's own numbers"
                        : "measured on the laptop"
                    HStack(spacing: Spacing.lg) {
                        metric("Generation",
                               entry.genTps.map {
                                   String(format: "%.1f tok/s", $0)
                               } ?? "—")
                        metric("Prompt reading",
                               entry.promptTps.map {
                                   String(format: "%.0f tok/s", $0)
                               } ?? "—")
                        metric("First token",
                               entry.ttftMs.map {
                                   String(format: "%.0f ms", $0)
                               } ?? "—")
                    }
                    Text("Source: \(sourceText) · \(entry.model ?? "?")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No test yet — run one above. After three runs the bridge knows your usual speed and warns when it drops.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let baseline = speedTestStore.state?.baselineTps {
                    Text("Usual generation speed: \(String(format: "%.1f", baseline)) tok/s (median of the last runs)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let runs = speedTestStore.state?.baselineRuns {
                    Text("\(runs) of 3 runs recorded — the slowdown warning needs three runs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.semibold))
        }
    }

    private var historyCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("History")
                    .font(.subheadline.weight(.semibold))
                let entries = speedTestStore.state?.history ?? []
                if entries.count < 2 {
                    Text("The chart appears after two tests.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Chart(entries) { entry in
                        LineMark(x: .value("Time",
                                           Date(timeIntervalSince1970: entry.t ?? 0)),
                                 y: .value("tok/s", entry.genTps ?? 0))
                            .foregroundStyle(Theme.accent)
                        PointMark(x: .value("Time",
                                            Date(timeIntervalSince1970: entry.t ?? 0)),
                                  y: .value("tok/s", entry.genTps ?? 0))
                            .foregroundStyle(Theme.accent)
                    }
                    .chartYAxisLabel("generation tok/s")
                    .frame(height: 160)
                    ForEach(entries.suffix(8).reversed()) { entry in
                        HStack {
                            Text(entry.t.map { Self.relative($0) } ?? "?")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(entry.genTps.map {
                                String(format: "%.1f tok/s", $0)
                            } ?? "—")
                            .font(.caption)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var dailyCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("Daily test")
                    .font(.subheadline.weight(.semibold))
                Text("Run the speed test once a day on the laptop. A drop against your usual speed raises the slowdown warning above (and an ntfy push when it is on).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Run daily", isOn: $dailyEnabled)
                    .font(.footnote)
                    .onChange(of: dailyEnabled) { _, enabled in
                        Task {
                            _ = await speedTestStore.setDaily(
                                enabled: enabled, at: Self.hhmm(dailyTime))
                        }
                    }
                DatePicker("At", selection: $dailyTime,
                           displayedComponents: .hourAndMinute)
                    .font(.footnote)
                    .onChange(of: dailyTime) { _, time in
                        Task {
                            _ = await speedTestStore.setDaily(
                                enabled: dailyEnabled, at: Self.hhmm(time))
                        }
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Time helpers

    static func hhmm(_ date: Date) -> String {
        let calendar = Calendar.current
        return String(format: "%02d:%02d",
                      calendar.component(.hour, from: date),
                      calendar.component(.minute, from: date))
    }

    static func parseHHMM(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else {
            return nil
        }
        return (hour, minute)
    }

    /// Today at HH:MM (the bridge runs the daily test in laptop time).
    static func dateWith(_ text: String) -> Date {
        guard let (hour, minute) = parseHHMM(text) else { return Date() }
        var components = Calendar.current.dateComponents(
            [.year, .month, .day], from: Date())
        components.hour = hour
        components.minute = minute
        return Calendar.current.date(from: components) ?? Date()
    }

    static func relative(_ epoch: Double) -> String {
        let seconds = Date().timeIntervalSince1970 - epoch
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) h ago" }
        return "\(Int(seconds / 86400)) d ago"
    }
}