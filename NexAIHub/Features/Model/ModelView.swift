import SwiftUI

/// Which model runs, how, and everything one can change about it.
struct ModelView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var model: ModelStore
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var system: SystemMonitor
    @EnvironmentObject private var speed: ModelSpeedStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @State private var switching: ModelFile?
    @State private var preset: ModelPreset?
    @State private var editing: ModelPreset?
    @State private var turningOff = false

    private var engine: EngineInfo? { model.active }
    private var service: ServiceInfo? { services.services.first { $0.id == engine?.id } }

    private var line: String {
        guard let engine else { return "" }
        if !engine.running { return "\(engine.name), switched off" }
        var parts: [String] = []
        if let context = service?.details?.maxContext { parts.append("\(context / 1024)K context") }
        if let tps = speed.latest?.tgTps { parts.append("about \(Int(tps.rounded())) tokens a second") }
        return parts.isEmpty ? engine.name : parts.joined(separator: ", ")
    }

    var body: some View {
        NavigationStack {
            Page {
                if !connection.linkState.isConnected { OfflineCard() }
                if model.tooOld {
                    Notice(text: "The laptop side is older than this app. Update Nex Bridge in Settings > Updates.").nexCard()
                } else if let engine {
                    header(engine)
                    if let run = model.run { RunCard(run: run) }
                    MemoryCard()
                    presets
                } else if !connection.linkState.isConnected {
                    EmptyView()
                } else if let error = model.error {
                    Notice(text: error).nexCard()
                } else if model.info != nil {
                    Notice(level: "info", text: "No model server is in the laptop's start list yet. Add Basalt or llama.cpp under Laptop > Services > Edit start list, and its settings appear here.").nexCard()
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 160)
                }
            } trailing: {
                if !model.tooOld, engine != nil {
                    files
                    more
                }
            }
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(RootToolbar())
            .refreshable { await model.refresh() }
            .navigationDestination(for: String.self) { EngineSettingsView(engineID: $0) }
            .navigationDestination(for: ModelSubpage.self) { page in
                switch page {
                case .speed: ScrollView { ModelSpeedCard().padding(Spacing.md) }.nexCanvas().navigationTitle("Speed").navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .task(id: connection.linkState.isConnected) { await model.refresh() }
        .onAppear {
            services.addConsumer()
            system.addConsumer()
            speed.addConsumer()
        }
        .onDisappear {
            services.removeConsumer()
            system.removeConsumer()
            speed.removeConsumer()
        }
        .confirmationDialog("Use \(switching?.name ?? "")?", isPresented: $switching.isSet(), titleVisibility: .visible, presenting: switching) { file in
            Button("Use it") { change(file.engine, EngineChange(model: file.path)) }
        } message: { _ in Text("The model restarts. If the other one does not start, this one comes back by itself.") }
        .confirmationDialog("Switch to \(preset?.name ?? "")?", isPresented: $preset.isSet(), titleVisibility: .visible, presenting: preset) { preset in
            Button("Switch") { run { try await model.use(preset) } }
        } message: { preset in Text("\(preset.about.isEmpty ? "" : preset.about + ". ")The model restarts, and whatever it is writing is interrupted.") }
        .confirmationDialog("Turn the model off?", isPresented: $turningOff, titleVisibility: .visible) {
            Button("Turn off", role: .destructive) { power("stop") }
        } message: { Text("It frees all its memory. Hermes can't think until it is on again.") }
        .sheet(item: $editing) { PresetEditor(preset: $0).modifier(SheetLook()) }
    }

    private func header(_ engine: EngineInfo) -> some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                Text(engine.model?.name ?? engine.name).font(NexFont.hero)
                Text(line).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { engine.running ? (turningOff = true) : power("start") } label: {
                if services.services.contains(where: { $0.id == engine.id && services.isBusy($0) }) { ProgressView() } else { Text(engine.running ? "Turn off" : "Turn on") }
            }
            .buttonStyle(.nexRow)
            .disabled(model.busy || laptop.onlyLooks || !connection.linkState.isConnected)
        }
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            CardHeader(title: "Presets") {
                Menu("Edit") {
                    ForEach((model.info?.presets.list ?? []).filter { $0.id != "everyday" }) { preset in
                        Button(preset.name, systemImage: preset.symbol) { editing = preset }
                    }
                    Divider()
                    Button("New preset", systemImage: "plus") { editing = ModelPreset(id: "", name: "", icon: "star", about: "", values: [:]) }
                }
                .font(.subheadline)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.xs), count: 4), spacing: Spacing.xs) {
                ForEach(model.info?.presets.list ?? []) { one in
                    ChoiceButton(icon: one.symbol, title: one.name, chosen: one.id == model.info?.presets.active) {
                        if one.id != model.info?.presets.active { preset = one }
                    }
                }
            }
            .disabled(model.busy || laptop.onlyLooks || !connection.linkState.isConnected)
        }
    }

    @ViewBuilder
    private var files: some View {
        let others = (model.info?.models ?? []).filter { !$0.used }
        if !others.isEmpty {
            RowGroup(title: "Other models") {
                ForEach(others) { file in
                    HStack {
                        RowLabel(title: file.name, detail: [file.gb.map { String(format: "%.1f GB", $0) }, file.engine == "basalt" ? "for Basalt" : "for llama.cpp"].compactMap { $0 }.joined(separator: ", "))
                        Button("Use") { switching = file }.buttonStyle(.nexRow).disabled(model.busy || laptop.onlyLooks || !connection.linkState.isConnected)
                    }
                }
            }
        }
    }

    private var more: some View {
        RowGroup {
            ForEach(model.info?.engines ?? []) { engine in
                NavigationLink(value: engine.id) {
                    RowLabel(icon: "slider.horizontal.3", title: "All settings of \(engine.name)", detail: engine.why == nil ? "\(engine.changed) set by you" : "Can't be changed here", chevron: true)
                }
            }
            NavigationLink(value: ModelSubpage.speed) { RowLabel(icon: "gauge.with.dots.needle.50percent", title: "Speed of the last answers", value: speed.latest?.tgTps.map { "\(Int($0.rounded()))" } ?? "", chevron: true) }
            Button { router.showSpeedTest = true } label: { RowLabel(icon: "play", title: "Measure it now", detail: "The same question each time", chevron: true) }
            if let engine, engine.running {
                Button { router.openService(engine.id) } label: { RowLabel(icon: "doc.text", title: "\(engine.name) and its log", chevron: true) }
            }
        }
    }

    private func power(_ action: String) {
        guard let id = engine?.id else { return }
        Task {
            if await services.perform(id: id, action: action) { await model.refresh() } else { toaster.show(services.failure(of: id), failed: true) }
        }
    }
    private func change(_ engine: String, _ change: EngineChange) { run { try await model.change(engine, change) } }
    private func run(_ work: @escaping () async throws -> Void) {
        Task { do { try await work() } catch { toaster.show(error) } }
    }
}

enum ModelSubpage: Hashable { case speed }

/// How a change goes: every step, and what came of it.
struct RunCard: View {
    let run: EngineRun
    @EnvironmentObject private var model: ModelStore

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            if run.running { ProgressView().controlSize(.small) } else {
                Image(systemName: run.ok == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(run.ok == true ? Theme.success : Theme.danger)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(run.running ? run.words : run.title).font(.subheadline.weight(.semibold))
                if !run.message.isEmpty { Text(run.message.prefix(1).uppercased() + run.message.dropFirst()).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if !run.running { Button("OK") { model.forgetRun() }.buttonStyle(.nexRow) }
        }
        .nexCard(padding: 14)
    }
}

/// Graphics card and RAM: the model, everything else, what is free.
struct MemoryCard: View {
    @EnvironmentObject private var system: SystemMonitor

    private func bar(_ title: String, used: Double?, total: Double?, model: Double?) -> some View {
        let used = (used ?? 0) / 1024, total = (total ?? 0) / 1024
        let own = min(used, (model ?? 0) / 1024)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.footnote.weight(.medium))
                Spacer()
                Text(total > 0 ? String(format: "%.0f of %.0f GB", used, total) : "–").font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            PartsBar(parts: [.init(name: "Model", amount: own, color: Theme.accent), .init(name: "Everything else", amount: used - own, color: Theme.other)], total: total)
        }
    }

    var body: some View {
        let sample = system.latest
        VStack(alignment: .leading, spacing: 14) {
            bar("Graphics card", used: sample?.gpu?.vramUsedMb, total: sample?.gpu?.vramTotalMb, model: sample?.model?.memory?.vramMb)
            bar("RAM", used: sample?.ramUsedMb, total: sample?.ramTotalMb, model: sample?.model?.memory?.ramMb)
            HStack(spacing: Spacing.md) {
                ForEach([("Model", Theme.accent), ("Everything else", Theme.other)], id: \.0) { name, color in
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 7, height: 7)
                        Text(name).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .nexCard(padding: 14)
    }
}
