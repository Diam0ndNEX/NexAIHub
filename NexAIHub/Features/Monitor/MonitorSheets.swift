import SwiftUI
import Charts

// MARK: - Speed test

struct SpeedTestView: View {
    @EnvironmentObject private var speedTest: SpeedTestStore
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var restarting = false

    private var state: SpeedTestState? { speedTest.state }
    private var newest: SpeedTestEntry? { state?.latest ?? state?.history.last }

    var body: some View {
        NavigationStack {
            Page {
                resultCard
                if let slowdown = state?.slowdown { slowCard(slowdown) }
            } trailing: {
                historyCard
                dailyCard
            }
            .navigationTitle("Speed test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { speedTest.addConsumer() }
        .onDisappear { speedTest.removeConsumer() }
    }

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            if let newest {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(newest.genTps.map { String(format: "%.0f", $0) } ?? "–")
                        .font(NexFont.hero)
                        .monospacedDigit()
                    Text("tok/s writing").foregroundStyle(.secondary)
                }
                if let prompt = newest.promptTps {
                    LabeledContent("Reading", value: String(format: "%.0f tok/s", prompt))
                }
                if let first = newest.ttftMs {
                    LabeledContent("First word after", value: String(format: "%.1f s", first / 1000))
                }
                if let usual = state?.baselineTps {
                    LabeledContent("Usual", value: String(format: "%.0f tok/s", usual))
                }
                if let t = newest.t { LabeledContent("Measured", value: Format.ago(t)) }
            } else {
                Text("One short, always identical question shows how fast the model is right now. After a few runs the app knows what is normal and warns you when it gets slow.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let error = state?.error ?? speedTest.error { Notice(level: "bad", text: error) }
            Button {
                Task { await speedTest.run() }
            } label: {
                if speedTest.isRunning {
                    ProgressView().tint(Theme.onAccent)
                } else {
                    Text("Run speed test")
                }
            }
            .buttonStyle(.nexPrimary)
            .disabled(speedTest.isRunning)
        }
        .font(.subheadline)
        .nexCard()
    }

    private func slowCard(_ slowdown: SpeedTestSlowdown) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Notice(text: slowdown.message ?? "The model is slower than usual.")
            Button {
                restarting = true
                Task {
                    defer { restarting = false }
                    let ok = await services.perform(id: "basalt", action: "restart")
                    toaster.show(ok ? "Basalt is restarting" : services.failure(of: "basalt"),
                                 failed: !ok)
                }
            } label: {
                if restarting { ProgressView() } else { Text("Restart Basalt") }
            }
            .buttonStyle(.nexSecondary)
            .disabled(restarting)
        }
        .nexCard()
    }

    @ViewBuilder
    private var historyCard: some View {
        let runs = (state?.history ?? []).filter { $0.genTps != nil }.suffix(30)
        if runs.count > 1 {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Earlier runs")
                Chart {
                    ForEach(Array(runs.enumerated()), id: \.offset) { index, run in
                        LineMark(x: .value("Run", index), y: .value("tok/s", run.genTps ?? 0))
                            .foregroundStyle(Theme.accent)
                        PointMark(x: .value("Run", index), y: .value("tok/s", run.genTps ?? 0))
                            .foregroundStyle(Theme.accent)
                            .symbolSize(24)
                    }
                    if let usual = state?.baselineTps {
                        RuleMark(y: .value("Usual", usual))
                            .foregroundStyle(Color.secondary)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            .annotation(position: .top, alignment: .leading) {
                                Text("usual").font(.caption2).foregroundStyle(.secondary)
                            }
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks(position: .trailing) }
                .frame(height: 170)
            }
            .nexCard()
        }
    }

    private var dailyCard: some View {
        let daily = state?.daily
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            Toggle("Test every day", isOn: Binding(
                get: { daily?.enabled ?? false },
                set: { on in
                    Task { await speedTest.setDaily(enabled: on, at: daily?.at ?? "09:30") }
                }))
            if daily?.enabled == true {
                DatePicker("At", selection: Binding(
                    get: { ClockTime.date(daily?.at ?? "09:30") },
                    set: { date in
                        Task { await speedTest.setDaily(enabled: true, at: ClockTime.text(date)) }
                    }), displayedComponents: .hourAndMinute)
            }
        }
        .disabled(state == nil)
        .nexCard()
    }
}

/// "HH:MM" as the bridge wants it, whatever the phone's 12/24 h setting.
enum ClockTime {
    static func text(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static func date(_ text: String, calendar: Calendar = .current) -> Date {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return Date() }
        return calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0,
                             of: Date()) ?? Date()
    }
}

// MARK: - Processes

struct ProcessesView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var response: ProcessesResponse?
    @State private var error: String?
    @State private var byCPU = false
    @State private var search = ""
    @State private var target: ProcessEntry?

    private var processes: [ProcessEntry] {
        let all = (response?.processes ?? []).filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || "\($0.pid)" == search
            || ($0.what ?? "").localizedCaseInsensitiveContains(search) || ($0.service ?? "").localizedCaseInsensitiveContains(search) }
        return byCPU ? all.sorted { $0.cpuPct > $1.cpuPct } : all
    }

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                if let gpu = response?.gpu, !gpu.isEmpty {
                    Section("On the graphics card") {
                        ForEach(gpu) { entry in
                            LabeledContent(entry.name,
                                           value: entry.vramMb.map { Format.gigabytes($0) } ?? "in use")
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
                if !processes.isEmpty {
                    Section {
                        ForEach(processes) { process in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(process.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text([process.service.map(Format.shortName), process.what, "\(process.pid)"].compactMap { $0 }.joined(separator: ", "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(Format.gigabytes(process.ramMb))
                                    Text(String(format: "%.0f %% CPU", process.cpuPct))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .monospacedDigit()
                            }
                            .swipeActions {
                                Button("End") { target = process }.tint(Theme.danger)
                            }
                            .contextMenu {
                                Button("End process", role: .destructive) { target = process }
                            }
                        }
                    } header: {
                        Picker("Sort", selection: $byCPU) {
                            Text("By memory").tag(false)
                            Text("By CPU").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .textCase(nil)
                    } footer: {
                        Text("Swipe left on a process to end it.")
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if response == nil && error == nil { ProgressView("Asking Windows") }
            }
            .searchable(text: $search, prompt: "Name or number")
            .autocorrectionDisabled()
            .navigationTitle("Processes")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await load() }
            .task {
                while !Task.isCancelled {
                    await load()
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("End \(target?.name ?? "it")?", isPresented: Binding(
                get: { target != nil }, set: { if !$0 { target = nil } }),
                titleVisibility: .visible, presenting: target) { process in
                    Button("End process", role: .destructive) { end(process) }
                } message: { _ in
                    Text("It closes at once, and anything unsaved in it is lost.")
                }
        }
    }

    private func load() async {
        do {
            response = try await connection.call { try await $0.processes(limit: 50) }
            error = nil
        } catch is CancellationError {
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func end(_ process: ProcessEntry) {
        Task {
            guard await BiometricGate.allow("End \(process.name)") else { return }
            do {
                let result = try await connection.call { try await $0.processEnd(pid: process.pid) }
                toaster.show(result.ok ? "\(process.name) ended" : (result.message ?? "That did not work"),
                             failed: !result.ok)
                await load()
            } catch {
                toaster.show(error)
            }
        }
    }
}
