import SwiftUI

// "When this happens, do that", on the laptop. It works while the app is
// closed.

struct Automation: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var when: String
    var then: String
    var enabled: Bool
    var service: String?
    var commandId: String?
    var target: String?
    var action: String?
    var message: String?
    var waitMinutes: Int?
    var lastRun: Double?
    var lastOk: Bool?
    var metric: String?
    var above: Bool?
    var value: Double?
    var minutes: Int?
}
/// A number a rule can watch.
struct AutomationNumber: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var unit: String
    var low: Double
    var high: Double
}
struct AutomationWhen: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var needsService: Bool
}
struct AutomationThen: Codable, Hashable, Identifiable {
    var id: String
    var name: String
}
struct AutomationList: Codable, Hashable {
    var automations: [Automation]
    var when: [AutomationWhen]
    var then: [AutomationThen]
    /// Since 5.3.
    var numbers: [AutomationNumber]?
}
struct AutomationReply: Codable, Hashable { var automation: Automation }
struct AutomationRequest: Encodable {
    var name = ""
    var when = ""
    var then = ""
    var service: String?
    var commandId: String?
    var target: String?
    var action: String?
    var message: String?
    var waitMinutes = 5
    var metric: String?
    var above: Bool?
    var value: Double?
    var minutes: Int?
}

struct AutomationsView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var list: AutomationList?
    @State private var error: String?
    @State private var adding = false
    @State private var running: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                ForEach(list?.automations ?? []) { rule in
                    row(rule).listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if let list, list.automations.isEmpty {
                    EmptyStateView(systemImage: "bolt.badge.clock", title: "No automations yet",
                                   message: "For example: when Basalt crashes, send a push. Or when a long command in a terminal is done, shut the laptop down.",
                                   actionTitle: "New automation") { adding = true }
                } else if list == nil && error == nil { ProgressView() }
            }
            .navigationTitle("Automations")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await load() }
            .task {
                await load()
                if commands.commands.isEmpty { await commands.refresh() }
                if services.services.isEmpty { await services.refresh() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { adding = true } label: { Label("New automation", systemImage: "plus") }.disabled(list == nil)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $adding) {
                if let list {
                    AutomationEditor(list: list) { await load() }.modifier(SheetLook())
                }
            }
        }
    }

    private func row(_ rule: Automation) -> some View {
        HStack {
            Toggle(isOn: Binding(get: { rule.enabled }, set: { on in work { try await $0.setAutomation(rule.id, enabled: on) } })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(rule.name.isEmpty ? "When \(name(when: rule))" : rule.name).font(.body.weight(.medium))
                    Text(sentence(rule)).font(.caption).foregroundStyle(.secondary)
                    if let last = rule.lastRun {
                        Text("\(rule.lastOk == false ? "Failed" : "Ran") \(Format.ago(last))")
                            .font(.caption)
                            .foregroundStyle(rule.lastOk == false ? Theme.danger : Color.secondary)
                    }
                }
            }
            Menu {
                Button("Try it now", systemImage: "play") { tryOut(rule) }
                Button("Delete", systemImage: "trash", role: .destructive) { work { try await $0.deleteAutomation(rule.id) } }
            } label: {
                if running == rule.id { ProgressView().frame(width: 44, height: 44) } else { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
            }
            .accessibilityLabel("Options")
        }
    }
    private func service(_ id: String?) -> String {
        services.services.first { $0.id == id }.map { Format.shortName($0.name) } ?? id ?? "a service"
    }
    private func name(when rule: Automation) -> String {
        if let metric = rule.metric, let value = rule.value {
            let number = list?.numbers?.first { $0.id == metric }
            let time = (rule.minutes ?? 0) > 0 ? " for \(rule.minutes ?? 0) min" : ""
            return "\(number?.name ?? metric) is \(rule.above == true ? "over" : "under") \(value.formatted()) \(number?.unit ?? "")\(time)"
        }
        let text = list?.when.first { $0.id == rule.when }?.name ?? rule.when
        return rule.service == nil ? text : text.replacingOccurrences(of: "a service", with: service(rule.service))
    }
    private func sentence(_ rule: Automation) -> String {
        let action: String = switch rule.then {
        case "command": "run “\(commands.commands.first { $0.id == rule.commandId }?.name ?? rule.commandId ?? "a command")”"
        case "service": "\(rule.action ?? "restart") \(service(rule.target))"
        case "notify": "push: \(rule.message ?? "")"
        default: list?.then.first { $0.id == rule.then }?.name ?? rule.then
        }
        return "When \(name(when: rule)): \(action)"
    }
    private func load() async {
        do {
            list = try await connection.call { try await $0.automations() }
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
    private func work(_ action: @escaping (BridgeClient) async throws -> Void) {
        Task {
            guard await BiometricGate.allow("Change automations on the laptop") else { return await load() }
            do { try await connection.call(action) } catch { toaster.show(error) }
            await load()
        }
    }
    private func tryOut(_ rule: Automation) {
        Task {
            guard await BiometricGate.allow("Run this on the laptop") else { return }
            running = rule.id
            defer { running = nil }
            do {
                let result = try await connection.call { try await $0.runAutomation(rule.id) }
                toaster.show(result.message ?? "Done", failed: !result.ok)
            } catch { toaster.show(error) }
            await load()
        }
    }
}

private struct AutomationEditor: View {
    let list: AutomationList
    let done: () async -> Void
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var commands: CommandStore
    @Environment(\.dismiss) private var dismiss
    @State private var rule = AutomationRequest()
    @State private var error: String?
    @State private var saving = false

    private var needsService: Bool { list.when.first { $0.id == rule.when }?.needsService ?? false }
    private var number: AutomationNumber? { list.numbers?.first { $0.id == rule.metric } }

    @ViewBuilder
    private var numberFields: some View {
        Picker("Number", selection: Binding(get: { rule.metric ?? "" }, set: { choose($0) })) {
            ForEach(list.numbers ?? []) { Text($0.name).tag($0.id) }
        }
        Picker("Is", selection: Binding(get: { rule.above ?? true }, set: { rule.above = $0 })) {
            Text("over").tag(true)
            Text("under").tag(false)
        }
        .pickerStyle(.segmented)
        LabeledContent(number?.unit ?? "") {
            TextField("Limit", value: Binding(get: { rule.value ?? 0 }, set: { rule.value = $0 }), format: .number)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
        }
        Stepper((rule.minutes ?? 0) == 0 ? "At once" : "For \(rule.minutes ?? 0) min", value: Binding(get: { rule.minutes ?? 0 }, set: { rule.minutes = $0 }), in: 0...240)
    }

    private func choose(_ metric: String) {
        rule.metric = metric
        let usual: [String: (Bool, Double)] = ["gpu_temp": (true, 85), "gpu_load": (false, 5), "vram": (true, 95), "cpu": (true, 90),
                                               "ram_free": (false, 2), "battery": (false, 30), "disk_free": (false, 20), "download": (true, 10)]
        let start = usual[metric] ?? (true, 50)
        rule.above = start.0
        rule.value = start.1
        rule.minutes = metric == "battery" || metric == "disk_free" ? 0 : 5
    }

    private var usesLimits: Bool { ["gpu_hot", "ram_low", "disk_low"].contains(rule.when) }

    var body: some View {
        NavigationStack {
            Form {
                Section("When") {
                    Picker("This happens", selection: $rule.when) { ForEach(list.when) { Text($0.name).tag($0.id) } }
                    if needsService {
                        Picker("Service", selection: Binding(get: { rule.service ?? "" }, set: { rule.service = $0 })) {
                            ForEach(services.services) { Text(Format.shortName($0.name)).tag($0.id) }
                        }
                    }
                    if rule.when == "number" { numberFields }
                    if usesLimits { Notice(level: "info", text: "Uses the limits in Settings > Watchdog, and the watchdog has to be on.") }
                }
                Section("Then") {
                    Picker("Do this", selection: $rule.then) { ForEach(list.then) { Text($0.name).tag($0.id) } }
                    switch rule.then {
                    case "command":
                        Picker("Command", selection: Binding(get: { rule.commandId ?? "" }, set: { rule.commandId = $0 })) {
                            ForEach(commands.commands) { Text($0.name).tag($0.id) }
                        }
                    case "service":
                        Picker("Service", selection: Binding(get: { rule.target ?? "" }, set: { rule.target = $0 })) {
                            ForEach(services.services.filter { $0.id != "bridge" && $0.statusOnly != true }) { Text(Format.shortName($0.name)).tag($0.id) }
                        }
                        Picker("Action", selection: Binding(get: { rule.action ?? "restart" }, set: { rule.action = $0 })) {
                            Text("Restart").tag("restart")
                            Text("Start").tag("start")
                            Text("Stop").tag("stop")
                        }
                    case "notify":
                        TextField("Message", text: Binding(get: { rule.message ?? "" }, set: { rule.message = $0 }))
                        Notice(level: "info", text: "Pushes need ntfy, see Settings > Alerts.")
                    default: EmptyView()
                    }
                }
                Section {
                    Stepper("Then rest for \(rule.waitMinutes) min", value: $rule.waitMinutes, in: 1...240)
                    TextField("Name (optional)", text: $rule.name)
                } footer: { Text("Works on the laptop, also when the app is closed.") }
                if let error { Notice(level: "bad", text: error) }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("New automation")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                guard rule.when.isEmpty else { return }
                rule.when = list.when.first?.id ?? ""
                rule.then = list.then.first { $0.id == "notify" }?.id ?? list.then.first?.id ?? ""
                rule.service = services.services.first?.id
                rule.target = services.services.first { $0.id != "bridge" && $0.statusOnly != true }?.id
                rule.commandId = commands.commands.first?.id
                rule.action = "restart"
            }
            .onChange(of: rule.when) { _, when in
                if when == "number", rule.metric == nil { choose(list.numbers?.first?.id ?? "gpu_temp") }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Add", action: save).disabled(saving) }
            }
        }
    }
    private func save() {
        saving = true
        Task {
            defer { saving = false }
            guard await BiometricGate.allow("Add an automation on the laptop") else { return }
            do {
                try await connection.call { try await $0.addAutomation(rule) }
                Haptics.success()
                await done()
                dismiss()
            } catch {
                if !error.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

// MARK: - Search in all logs

struct LogHit: Codable, Hashable {
    var service: String
    var name: String
    var line: String
}
struct LogSearchResult: Codable, Hashable {
    var results: [LogHit]
    var more: Bool
}

struct LogSearchView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var result: LogSearchResult?
    @State private var error: String?
    @State private var busy = false

    private var groups: [(name: String, lines: [String])] {
        var order: [String] = [], all: [String: [String]] = [:]
        for hit in result?.results ?? [] {
            if all[hit.name] == nil { order.append(hit.name) }
            all[hit.name, default: []].append(TerminalText.clean(hit.line))
        }
        return order.map { ($0, all[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                ForEach(groups, id: \.name) { group in
                    Section("\(group.name), \(group.lines.count)") {
                        ForEach(Array(group.lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = line } }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
                if result?.more == true { Text("There is more. Search for something longer.").font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear) }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if busy && result == nil { ProgressView() } else if search.isEmpty {
                    EmptyStateView(systemImage: "doc.text.magnifyingglass", title: "Search all logs", message: "Every service and Nex Bridge itself, the newest lines first.")
                } else if let result, result.results.isEmpty {
                    EmptyStateView(systemImage: "doc.text", title: "No match", message: "No log contains “\(search)”.")
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "For example: error")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .task(id: search) {
                let needle = search.trimmingCharacters(in: .whitespaces)
                guard !needle.isEmpty else { return result = nil }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                busy = true
                defer { busy = false }
                do {
                    result = try await connection.call { try await $0.searchLogs(needle) }
                    error = nil
                } catch {
                    if !error.isCancelled { self.error = error.localizedDescription }
                }
            }
            .navigationTitle("Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
