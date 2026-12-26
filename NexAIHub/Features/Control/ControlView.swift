import SwiftUI
import UIKit

/// Services, laptop controls, clipboard and power.
struct ControlView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var events: EventsStore
    @EnvironmentObject private var router: AppRouter
    @State private var path: [String] = []
    @State private var editStack = false

    var body: some View {
        NavigationStack(path: $path) {
            Page {
                if connection.linkState.isConnected {
                    servicesCard
                } else {
                    OfflineCard()
                }
            } trailing: {
                if connection.linkState.isConnected {
                    QuickControlsCard()
                    VStack(alignment: .leading, spacing: Spacing.sm) {
                        CardHeader(title: "Files")
                        Text("Download files from folders of your laptop, also those Hermes made.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Open files") { router.showLaptopFiles = true }
                            .buttonStyle(.nexSecondary)
                    }
                    .nexCard()
                    ClipboardCard()
                    PowerCard()
                    VersionsCard()
                }
            }
            .navigationTitle("Control")
            .modifier(RootToolbar())
            .refreshable { await services.refresh() }
            .navigationDestination(for: String.self) { ServiceScreen(serviceID: $0) }
        }
        .onAppear {
            services.addConsumer()
            openRequested()
            Task { await laptop.refreshStatus() }
        }
        .onDisappear { services.removeConsumer() }
        .onChange(of: router.openServiceID) { _, _ in openRequested() }
        .onChange(of: events.serviceStateVersion) { _, _ in
            Task { await services.refresh() }
        }
        .sheet(isPresented: $editStack) {
            StackEditor().modifier(SheetLook())
        }
    }

    private func openRequested() {
        guard let id = router.openServiceID else { return }
        path = [id]
        router.openServiceID = nil
    }

    private var servicesCard: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            CardHeader(title: "Services") {
                Button("Edit start list") { editStack = true }
                    .font(.subheadline)
            }
            if let error = services.configError { Notice(text: error) }
            if let error = services.error {
                Notice(text: "Not up to date\(services.updatedAt.map { ", from \(Format.ago($0.timeIntervalSince1970))" } ?? ""). \(error)")
            }
            if services.services.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 80)
            }
            ForEach(services.services) { service in
                NavigationLink(value: service.id) { ServiceRow(service: service) }
                    .buttonStyle(.plain)
                if service.id != services.services.last?.id { Divider() }
            }
        }
        .nexCard()
    }
}

private struct ServiceRow: View {
    let service: ServiceInfo
    @EnvironmentObject private var services: ServiceStore

    private var state: String { services.state(of: service) }

    private var detail: String {
        if let model = service.details?.model, service.running { return model }
        if let uptime = service.uptimeS, service.running { return "up \(Format.duration(uptime))" }
        return service.port.map { "port \($0)" } ?? ""
    }

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: ServiceIcon.name(for: service))
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(state == "stopped" ? Color.secondary : Theme.color(for: state))
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name).font(.body.weight(.medium))
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: Spacing.xs)
            if services.isBusy(service) { ProgressView() }
            Text(ServiceIcon.word(for: state))
                .font(.subheadline)
                .foregroundStyle(state == "stopped" ? Color.secondary : Theme.color(for: state))
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - One service

struct ServiceScreen: View {
    let serviceID: String
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var toaster: Toaster
    @State private var confirming: String?

    private var service: ServiceInfo? {
        services.services.first { $0.id == serviceID }
    }

    var body: some View {
        Page {
            if let service {
                facts(service)
                buttons(service)
                if service.id == "basalt", service.running {
                    ModelPageButton()
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 200)
            }
        } trailing: {
            if let service, service.hasLog == true || !(service.logTail ?? []).isEmpty {
                log(service)
            }
        }
        .navigationTitle(service.map { Format.shortName($0.name) } ?? "Service")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await services.refresh() }
        .onAppear { services.addConsumer() }
        .onDisappear { services.removeConsumer() }
        .confirmationDialog(
            confirming == "stop" ? "Stop \(name)?" : "Restart \(name)?",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible, presenting: confirming) { action in
                Button(action == "stop" ? "Stop" : "Restart", role: .destructive) {
                    perform(action)
                }
            } message: { action in
                Text(warning(action))
            }
        .alert("Port in use", isPresented: Binding(
            get: { services.conflict?.targetID == serviceID },
            set: { if !$0 { services.clearConflict() } })) {
                Button("Switch") { perform("start", stopConflicts: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                let others = (services.conflict?.others ?? []).map { Format.shortName($0.name) }
                Text("\(others.joined(separator: ", ")) uses the same port. Stop it and start \(name)?")
            }
    }

    private var name: String { service.map { Format.shortName($0.name) } ?? "it" }

    private func warning(_ action: String) -> String {
        let own = action == "stop" ? service?.stopWarning : service?.restartWarning
        if let own, !own.isEmpty { return own }
        return "Anything using it right now is interrupted."
    }

    private func facts(_ service: ServiceInfo) -> some View {
        let state = services.state(of: service)
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.xs) {
                StateDot(state: state, size: 11)
                Text(ServiceIcon.word(for: state).capitalized).font(NexFont.number)
                Spacer()
                if let elapsed = service.stateElapsedS {
                    Text("\(Int(elapsed)) s")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if state == "loading", let percent = service.details?.percent {
                MeterBar(value: percent / 100)
            }
            if let model = service.details?.model { LabeledContent("Model", value: model) }
            if let context = service.details?.maxContext {
                LabeledContent("Context", value: "\(context.formatted()) tokens")
            }
            if let uptime = service.uptimeS, service.running {
                LabeledContent("Running for", value: Format.duration(uptime))
            }
            if let port = service.port { LabeledContent("Port", value: "\(port)") }
            if let pid = service.pid { LabeledContent("Process", value: "\(pid)") }
            if service.statusOnly == true, let text = service.stopWarning, !text.isEmpty {
                Notice(level: "info", text: text)
            }
            if state == "crashed" {
                Notice(level: "bad", text: "It stopped before it was ready. The end of the log usually says why.")
            }
            if let failure = services.failures[service.id] { Notice(level: "bad", text: failure) }
            if let error = services.error {
                Notice(text: "Not up to date\(services.updatedAt.map { ", from \(Format.ago($0.timeIntervalSince1970))" } ?? ""). \(error)")
            }
        }
        .font(.subheadline)
        .nexCard()
    }

    @ViewBuilder
    private func buttons(_ service: ServiceInfo) -> some View {
        let actions = service.actions ?? []
        let busy = services.isBusy(service)
        if !actions.isEmpty {
            HStack(spacing: Spacing.sm) {
                if actions.contains("start"), !service.running, service.state != "loading" {
                    Button { perform("start") } label: {
                        if busy { ProgressView().tint(Theme.onAccent) } else { Text("Start") }
                    }
                    .buttonStyle(.nexPrimary)
                } else {
                    if actions.contains("restart") {
                        Button { confirming = "restart" } label: {
                            if busy { ProgressView() } else { Text("Restart") }
                        }
                        .buttonStyle(.nexSecondary)
                    }
                    if actions.contains("stop") {
                        Button("Stop") { confirming = "stop" }
                            .buttonStyle(.nexDanger)
                    }
                }
            }
            .disabled(busy)
        }
    }

    private func log(_ service: ServiceInfo) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Log") {
                if service.hasLog == true {
                    NavigationLink("Open") {
                        LogScreen(serviceID: service.id, serviceName: name)
                    }
                    .font(.subheadline)
                }
            }
            let tail = (service.logTail ?? []).suffix(12)
            if tail.isEmpty {
                Text(service.hasLog == true ? "Nothing written yet."
                                            : "This service has no log.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text(tail.map(TerminalText.clean).joined(separator: "\n"))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .nexCard()
    }

    private func perform(_ action: String, stopConflicts: Bool = false) {
        Task {
            if action == "stop" {
                guard await BiometricGate.allow("Stop \(name)") else { return }
            }
            if await services.perform(id: serviceID, action: action, stopConflicts: stopConflicts) {
                Haptics.success()
            } else if services.conflict == nil {
                toaster.show(services.failure(of: serviceID), failed: true)
            }
        }
    }
}

struct LogScreen: View {
    let serviceID: String
    let serviceName: String
    @EnvironmentObject private var connection: ConnectionManager
    @State private var lines: [String] = []
    @State private var loaded = false
    @State private var search = ""
    @State private var live = true
    @State private var error: String?

    private var shown: [String] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        return needle.isEmpty ? lines
            : lines.filter { $0.localizedCaseInsensitiveContains(needle) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : line)
                            .font(.caption2.monospaced())
                            .foregroundStyle(isError(line) ? Theme.danger : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(Spacing.sm)
            }
            // The content, not the count: a long log always has 500 lines.
            .onChange(of: lines) { _, _ in
                if live && search.isEmpty { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .nexCanvas()
        .overlay {
            if let error, lines.isEmpty {
                EmptyStateView(systemImage: "doc.text", title: "No log", message: error)
            } else if !loaded {
                ProgressView()
            } else if shown.isEmpty {
                EmptyStateView(systemImage: "doc.text",
                               title: lines.isEmpty ? "Nothing written yet" : "No match",
                               message: lines.isEmpty ? "New lines show up here by themselves."
                                                      : "No line contains “\(search)”.")
            }
        }
        .navigationTitle("\(serviceName) log")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search this log")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { live.toggle() } label: {
                    Label(live ? "Pause" : "Follow", systemImage: live ? "pause" : "play")
                }
                ShareLink(item: shown.joined(separator: "\n"))
            }
        }
        .task(id: live) {
            repeat {
                await load()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            } while live && !Task.isCancelled
        }
    }

    private func isError(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("error") || lower.contains("fatal") || lower.contains("traceback")
    }

    private func load() async {
        do {
            let id = serviceID
            let log = try await connection.call { try await $0.serviceLog(id: id, lines: 500) }
            lines = log.lines.map(TerminalText.clean)
            error = log.log == nil ? "This service does not write a log file." : nil
            loaded = true
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// What "Start everything" starts, and in which order.
private struct StackEditor: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var order: [StackOption] = []
    @State private var saving = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($order) { $option in
                        Toggle(isOn: $option.included) {
                            Text(option.name)
                            if let port = option.port {
                                Text("Port \(port)")
                            }
                        }
                    }
                    .onMove { order.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text("Started from top to bottom, stopped from bottom to top. Two services on the same port can't run together. Start Everything.bat uses this list too.")
                }
                .listRowBackground(Theme.surface)
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Start list")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(saving || !order.contains(where: \.included))
                }
            }
            .task {
                await laptop.refreshStack()
                let all = laptop.stack?.services ?? []
                order = all.filter(\.included) + all.filter { !$0.included }
            }
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await laptop.select(order.filter(\.included).map(\.id))
                Haptics.success()
                dismiss()
            } catch {
                toaster.show(error)
            }
        }
    }
}

// MARK: - Laptop controls

private struct QuickControlsCard: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster

    private struct Control: Identifiable {
        var id: String
        var title: String
        var icon: String
    }

    private let rows: [[Control]] = [
        [.init(id: "lock", title: "Lock", icon: "lock"),
         .init(id: "display_off", title: "Screen off", icon: "display"),
         .init(id: "mute", title: "Mute", icon: "speaker.slash"),
         .init(id: "volume_down", title: "Quieter", icon: "speaker.minus")],
        [.init(id: "volume_up", title: "Louder", icon: "speaker.plus"),
         .init(id: "previous", title: "Previous", icon: "backward.end"),
         .init(id: "play_pause", title: "Play or pause", icon: "playpause"),
         .init(id: "next", title: "Next", icon: "forward.end")],
    ]

    private var available: Bool { laptop.status?.desktop ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Laptop")
            Grid(horizontalSpacing: Spacing.xs, verticalSpacing: Spacing.xs) {
                ForEach(rows.indices, id: \.self) { index in
                    GridRow {
                        ForEach(rows[index]) { control in
                            Button { run(control.id) } label: {
                                Image(systemName: control.icon).font(.body.weight(.medium))
                            }
                            .buttonStyle(.nexSecondary)
                            .accessibilityLabel(control.title)
                        }
                    }
                }
            }
            .disabled(!available)
            if !available {
                Notice(level: "info", text: "The bridge was started before you logged in, so it can't reach the desktop. Log in and double-click Start Everything.bat to use these.")
            }
        }
        .nexCard()
    }

    private func run(_ action: String) {
        Haptics.tap()
        Task {
            do {
                try await laptop.quick(action)
                if action == "lock" { toaster.show("Laptop locked") }
            } catch {
                toaster.show(error)
            }
        }
    }
}

private struct ClipboardCard: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Clipboard")
            HStack(spacing: Spacing.sm) {
                Button("Send to laptop", action: send).buttonStyle(.nexSecondary)
                Button("Get from laptop", action: fetch).buttonStyle(.nexSecondary)
            }
            .disabled(busy)
        }
        .nexCard()
    }

    private func send() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            toaster.show("There is no text to send", failed: true)
            return
        }
        work("Sent to your laptop") { try await laptop.setClipboard(text) }
    }

    private func fetch() {
        work("Copied from your laptop") {
            // It can hold a password someone just copied there.
            guard await BiometricGate.allow("Read the laptop's clipboard") else {
                throw CancellationError()
            }
            let text = try await laptop.clipboard()
            guard !text.isEmpty else {
                throw BridgeError.server(code: "empty", message: "The laptop's clipboard has no text")
            }
            UIPasteboard.general.string = text
        }
    }

    private func work(_ done: String, _ action: @escaping () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await action()
                toaster.show(done)
            } catch is CancellationError {
            } catch {
                toaster.show(error)
            }
        }
    }
}

// MARK: - Power

private struct PowerCard: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var keepAwake: KeepAwakeStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster
    @State private var info: PowerInfo?
    @State private var confirming: String?
    /// When a restart or shutdown goes off; the card offers to stop it.
    @State private var pending: Date?

    private let delay = 20

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Power") {
                if let uptime = info?.systemUptimeS {
                    Text("on for \(Format.duration(uptime))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: Binding(get: { keepAwake.enabled },
                                 set: { value in Task { await keepAwake.set(enabled: value) } })) {
                Text("Stay awake while I'm connected")
            }
            if pending != nil {
                Button("Cancel it", action: cancel).buttonStyle(.nexPrimary)
            }
            HStack(spacing: Spacing.sm) {
                Button("Sleep") { confirming = "sleep" }.buttonStyle(.nexSecondary)
                Button("Restart") { confirming = "restart" }.buttonStyle(.nexSecondary)
                Button("Shut down") { confirming = "shutdown" }.buttonStyle(.nexDanger)
            }
            .disabled(info?.supported == false)
        }
        .nexCard()
        .task {
            await keepAwake.refresh()
            info = try? await connection.call { try await $0.power() }
        }
        .confirmationDialog(title, isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible, presenting: confirming) { action in
                Button(verb(action), role: .destructive) { run(action) }
            } message: { action in
                Text(explain(action))
            }
    }

    private var title: String { confirming.map { "\(verb($0)) the laptop?" } ?? "" }

    private func verb(_ action: String) -> String {
        switch action {
        case "sleep": "Sleep"
        case "restart": "Restart"
        default: "Shut down"
        }
    }

    private func explain(_ action: String) -> String {
        switch action {
        case "sleep":
            return (info?.sleepNote ?? "You can't wake the laptop from the phone.")
        case "restart":
            let early = laptop.status?.startup?.taskInstalled == true
            return "It restarts in \(delay) seconds. " + (early
                ? "The bridge comes back before login, so you can start everything from here."
                : "It then waits at the login screen, and you can't reach it until someone logs in.")
        default:
            return "It shuts down in \(delay) seconds and needs its power button to come back."
        }
    }

    private func run(_ action: String) {
        Task {
            guard await BiometricGate.allow("\(verb(action)) the laptop") else { return }
            do {
                let seconds = delay
                let result = try await connection.call {
                    try await $0.powerAction(action: action,
                                             delayS: action == "sleep" ? nil : seconds)
                }
                toaster.show(result.message ?? verb(action), failed: !result.ok)
                guard result.ok, action != "sleep" else { return }
                let when = Date().addingTimeInterval(Double(seconds))
                pending = when
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                if pending == when { pending = nil }
            } catch {
                toaster.show(error)
            }
        }
    }

    private func cancel() {
        Task {
            do {
                let result = try await connection.call { try await $0.powerCancel() }
                pending = nil
                toaster.show(result.message ?? "Cancelled", failed: !result.ok)
            } catch {
                toaster.show(error)
            }
        }
    }
}
