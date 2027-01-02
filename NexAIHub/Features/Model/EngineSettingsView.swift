import SwiftUI

/// Every setting this version of Basalt or llama.cpp knows. Changes are
/// collected first and tried together, because each try restarts the model.
struct EngineSettingsView: View {
    let engineID: String
    @EnvironmentObject private var model: ModelStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @State private var changes: [String: String?] = [:]
    @State private var search = ""
    @State private var editing: EngineSetting?
    @State private var asking = false

    private static let groups = ["Memory", "Speed", "Chats", "Start and sleep", "Answers", "Everything else"]
    private var engine: EngineInfo? { model.info?.engines.first { $0.id == engineID } }

    /// As it would be with the changes.
    private func with(_ setting: EngineSetting) -> EngineSetting {
        var one = setting
        if let new = changes[setting.key] {
            one.value = new
            // Back to standard: what was there before you set it is not known.
            if new == nil { (one.now, one.from) = setting.from == "you" ? (setting.normal, setting.normal == nil ? "itself" : "normal") : (setting.now, setting.from) }
        }
        return one
    }
    private func found(_ group: String) -> [EngineSetting] {
        (engine?.settings ?? []).filter { s in
            s.group == group && (search.isEmpty || CommandPalette.matches(search, title: s.name, keywords: "\(s.key) \(s.about) \(s.help)"))
        }.map(with)
    }

    var body: some View {
        List {
            if let why = engine?.why { Section { Notice(level: "info", text: why) }.listRowBackground(Theme.surface) }
            ForEach(Self.groups, id: \.self) { group in
                let all = found(group)
                if !all.isEmpty {
                    Section(group) { ForEach(all) { row($0) } }
                        .listRowBackground(Theme.surface)
                }
            }
            if engine?.why == nil {
                Section {
                    Button("Open the start script's folder", systemImage: "folder") { router.showLaptopFiles = true }
                } footer: {
                    Text("The values are the ones in use now. Coloured ones are set by you, grey ones are the standard of \(engine?.name ?? "the program") or come from the model. “Not set” means that the program decides at the start."
                         + (engine?.file.map { " Some come from \(LaptopPath.name($0))." } ?? ""))
                }
                .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .environment(\.defaultMinListRowHeight, 46)
        .searchable(text: $search, prompt: "Search, also by the real name")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(engine?.name ?? "Settings")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(laptop.onlyLooks)
        .safeAreaInset(edge: .bottom) { if !changes.isEmpty || model.run != nil { bar } }
        .sheet(item: $editing) { setting in
            SettingEditor(setting: with(setting)) { set(setting, $0) }.modifier(SheetLook()).presentationDetents([.medium, .large])
        }
        .confirmationDialog("Restart the model?", isPresented: $asking, titleVisibility: .visible) {
            Button("Try it") { apply() }
        } message: {
            Text(engine?.running == true ? "Whatever it is writing is interrupted. If it does not start or answer, your old settings come back by themselves." : "It is off now, so the settings are saved for its next start.")
        }
    }

    @ViewBuilder
    private func row(_ setting: EngineSetting) -> some View {
        let changed = changes[setting.key] != nil
        if setting.kind == "switch" {
            Toggle(isOn: Binding(get: { setting.isOn }, set: { set(setting, $0 ? "true" : nil) })) { text(setting) }
                // A start command can switch it on, but not off again.
                .disabled(engine?.why != nil || (setting.value == nil && setting.from == "file" && setting.isOn))
        } else {
            Button { editing = setting } label: {
                HStack {
                    text(setting)
                    Spacer(minLength: Spacing.xs)
                    Text(setting.shown).font(.subheadline.weight(changed ? .semibold : .regular)).foregroundStyle(changed || setting.value != nil ? Theme.accent : Color.secondary).lineLimit(1).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(engine?.why != nil)
        }
    }
    private func text(_ setting: EngineSetting) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(setting.name).font(.subheadline)
            if !setting.about.isEmpty { Text(setting.about).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            Text(setting.key).font(.caption2.monospaced()).foregroundStyle(.tertiary)
        }
    }

    private var bar: some View {
        Group {
            if let run = model.run { RunCard(run: run) } else {
                HStack(spacing: Spacing.sm) {
                    Button("Undo") { changes = [:] }.buttonStyle(.nexSecondary).frame(maxWidth: 110)
                    Button(changes.count == 1 ? "Try 1 change" : "Try \(changes.count) changes") { asking = true }.buttonStyle(.nexPrimary)
                }
            }
        }
        .padding(Spacing.sm)
        .background(.bar)
    }

    private func set(_ setting: EngineSetting, _ value: String?) {
        let original = engine?.settings.first { $0.key == setting.key }?.value
        if value == original { changes.removeValue(forKey: setting.key) } else { changes.updateValue(value, forKey: setting.key) }
    }
    private func apply() {
        let wanted = changes
        Task {
            do {
                try await model.change(engineID, EngineChange(values: wanted))
                changes = [:]
            } catch { toaster.show(error) }
        }
    }
}

/// One setting: what it does, and its value.
struct SettingEditor: View {
    let setting: EngineSetting
    let done: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var options: [String] { setting.kind == "onoff" ? ["on", "off"] : setting.options }
    /// Good steps for the sizes of a context.
    private var quick: [String] { setting.unit == "tokens" && ["max-context", "ctx-size"].contains(setting.key) ? ["16384", "32768", "65536", "131072", "262144"] : [] }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text([setting.about, setting.help == setting.about ? "" : setting.help].filter { !$0.isEmpty }.joined(separator: "\n\n"))
                        .font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    LabeledContent("Now") { Text(setting.shown + (setting.origin.isEmpty ? "" : ", \(setting.origin.prefix(1).lowercased() + setting.origin.dropFirst())")).multilineTextAlignment(.trailing) }
                    LabeledContent("Real name") { Text("--" + setting.key).font(.footnote.monospaced()).textSelection(.enabled) }
                }
                .listRowBackground(Theme.surface)
                Section("Value") {
                    choice("Standard" + (setting.normal.map { " (\(setting.words($0)))" } ?? ""), value: nil,
                           note: setting.normal == nil ? "The program decides at the start" : "")
                    ForEach(options, id: \.self) { choice(setting.words($0) == "Automatic" ? "Automatic" : $0, value: $0, note: setting.notes?[$0] ?? "") }
                    if options.isEmpty || setting.free == true {
                        ForEach(quick, id: \.self) { value in choice("\((Int(value) ?? 0) / 1024)K", value: value) }
                        HStack {
                            TextField(setting.kind == "number" ? "Number" : options.isEmpty ? "Value" : "Another value", text: $text)
                                .keyboardType(setting.kind == "number" ? .numbersAndPunctuation : .asciiCapable)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                                .onSubmit(save)
                            if !setting.unit.isEmpty { Text(setting.unit).foregroundStyle(.secondary) }
                            Button("Set", action: save).buttonStyle(.nexRow).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle(setting.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .onAppear {
            let value = setting.value ?? setting.now ?? ""
            text = options.contains(value) ? "" : value
        }
    }

    private func choice(_ name: String, value: String?, note: String = "") -> some View {
        Button {
            done(value)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(Color.primary)
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading) }
                }
                Spacer()
                if setting.value == value { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
            }
            .contentShape(Rectangle())
        }
    }
    private func save() {
        let value = text.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        done(value)
        dismiss()
    }
}

/// A preset is a name and the few settings it changes.
struct PresetEditor: View {
    @State var preset: ModelPreset
    @EnvironmentObject private var model: ModelStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var editing: EngineSetting?
    @State private var deleting = false

    private static let icons = ["star", "bolt", "book", "leaf", "moon", "hammer", "gamecontroller", "sparkles"]
    private var engine: EngineInfo? { model.active }
    private var values: [String: String?] { preset.values[engine?.id ?? ""] ?? [:] }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Name", text: $preset.name)
                    TextField("What it is for", text: $preset.about)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Spacing.sm) {
                            ForEach(Self.icons, id: \.self) { icon in
                                Button { preset.icon = icon } label: {
                                    Image(systemName: icon).frame(width: 40, height: 40)
                                        .foregroundStyle(preset.symbol == icon ? Theme.onButton : Color.primary)
                                        .background(preset.symbol == icon ? Theme.button : Theme.raised, in: Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(icon)
                            }
                        }
                    }
                }
                .listRowBackground(Theme.surface)
                Section {
                    ForEach((engine?.settings ?? []).filter { values[$0.key] != nil }) { setting in
                        Button { editing = shown(setting) } label: {
                            LabeledContent(setting.name, value: shown(setting).shown).foregroundStyle(Color.primary)
                        }
                        .swipeActions { Button("Remove", role: .destructive) { preset.values[engine?.id ?? ""]?.removeValue(forKey: setting.key) } }
                    }
                    Menu("Add a setting", systemImage: "plus") {
                        ForEach((engine?.settings ?? []).filter { values[$0.key] == nil && $0.group != "Everything else" }) { setting in
                            Button(setting.name) { editing = setting }
                        }
                    }
                } header: { Text("What it changes") } footer: { Text("Everything else stays as in Everyday.") }
                .listRowBackground(Theme.surface)
                if !preset.id.isEmpty {
                    Section { Button("Delete", role: .destructive) { deleting = true } }.listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle(preset.id.isEmpty ? "New preset" : "Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { act { try await model.save(preset) } }.disabled(preset.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .sheet(item: $editing) { setting in
                SettingEditor(setting: setting) { value in
                    preset.values[engine?.id ?? "", default: [:]].updateValue(value, forKey: setting.key)
                }
                .modifier(SheetLook()).presentationDetents([.medium, .large])
            }
            .confirmationDialog("Delete this preset?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { act { try await model.delete(preset) } }
            }
        }
    }
    private func shown(_ setting: EngineSetting) -> EngineSetting {
        var one = setting
        one.value = values[setting.key] ?? nil
        return one
    }
    private func act(_ work: @escaping () async throws -> Void) {
        Task { do { try await work(); dismiss() } catch { toaster.show(error) } }
    }
}
