import SwiftUI
import UIKit
import CoreImage
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var laptop: LaptopStore

    /// What is set there, without opening it.
    private func now(_ page: SettingsPage) -> String {
        switch page {
        case .connections: connection.linkState.isConnected ? "Connected" : "Not connected"
        case .look: settings.accentPreset.rawValue.capitalized
        case .security: settings.appLock ? "App locked" : ""
        case .update: laptop.updates?.available.isEmpty == false ? "Available" : ""
        case .about: Versioning.appVersion
        default: ""
        }
    }

    private let groups: [[SettingsPage]] = [
        [.connections, .security], [.look, .chat],
        [.alerts, .watchdog], [.backup, .update, .about],
    ]

    var body: some View {
        NavigationStack(path: $router.settingsPath) {
            List {
                ForEach(groups, id: \.self) { group in
                    Section {
                        ForEach(group) { page in
                            NavigationLink(value: page) {
                                HStack(spacing: Spacing.sm) {
                                    IconTile(icon: page.systemImage, tint: page.tint)
                                    Text(page.title)
                                    Spacer(minLength: Spacing.xs)
                                    Text(now(page)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .modifier(SettingsLook(title: "Settings"))
            .navigationDestination(for: SettingsPage.self) { page in
                destination(page).modifier(SettingsLook(title: page.title))
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case .connections: ConnectionSettings()
        case .look: LookSettings()
        case .alerts: AlertSettings()
        case .watchdog: WatchdogSettingsPage()
        case .security: SecuritySettings()
        case .backup: BackupSettings()
        case .update: UpdatesView()
        case .chat: ChatSettings()
        case .about: AboutSettings()
        }
    }
}

private extension SettingsPage {
    var tint: Color {
        switch self {
        case .connections: Theme.blue
        case .security: Theme.success
        case .look: Theme.rose
        case .chat: Theme.accent
        case .alerts: Theme.danger
        case .watchdog: Theme.teal
        case .backup: Theme.violet
        case .update: Theme.blue
        case .about: Theme.amber
        }
    }
}

private struct SettingsLook: ViewModifier {
    let title: String

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// Runs an action and shows its error as a toast.
@MainActor
private func attempt(_ toaster: Toaster, _ work: @escaping () async throws -> Void) {
    Task {
        do { try await work() } catch is CancellationError {} catch { toaster.show(error) }
    }
}

// MARK: - Connection

private struct ConnectionSettings: View {
    @EnvironmentObject private var connection: ConnectionManager
    @State private var adding = false
    @State private var renaming: BridgeConnection?
    @State private var removing: BridgeConnection?
    @State private var name = ""

    var body: some View {
        List {
            Section {
                switch connection.linkState {
                case .connected(let endpoint, let ms):
                    LabeledContent("Status", value: "Connected")
                    LabeledContent("Way", value: endpoint.fingerprint != nil ? "At home, without Tailscale"
                                   : endpoint.host.hasSuffix(".ts.net") || endpoint.host.hasPrefix("100.") ? "Through Tailscale" : "Direct")
                    LabeledContent("Address", value: endpoint.host)
                    LabeledContent("Response time", value: "\(ms) ms")
                    if let version = connection.bridgeVersion {
                        LabeledContent("Bridge", value: version)
                    }
                case .offline(let message):
                    Notice(level: "bad", text: message)
                case .connecting, .unknown:
                    LabeledContent("Status", value: "Connecting")
                }
                if let message = Versioning.compatibilityMessage(
                    appVersion: Versioning.appVersion, bridgeVersion: connection.bridgeVersion) {
                    Notice(text: message)
                }
                Button("Check again") { Task { await connection.probe() } }
            }
            .listRowBackground(Theme.surface)
            WaysSection()
                .listRowBackground(Theme.surface)
            Section("Laptops") {
                ForEach(connection.connections) { item in
                    Button { connection.setActive(id: item.id) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).foregroundStyle(Color.primary)
                                Text(item.endpoints.first?.host ?? "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.id == connection.activeConnection?.id {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    .accessibilityLabel("Active")
                            }
                        }
                    }
                    .swipeActions {
                        Button("Remove") { removing = item }.tint(Theme.danger)
                        Button("Rename") {
                            name = item.name
                            renaming = item
                        }
                    }
                }
                Button("Connect a laptop", systemImage: "plus") { adding = true }
            }
            .listRowBackground(Theme.surface)
        }
        .sheet(isPresented: $adding) {
            ConnectView(prefill: nil) { adding = false }.modifier(SheetLook())
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil },
                                              set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Save") {
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                if let renaming, !trimmed.isEmpty {
                    connection.renameConnection(id: renaming.id, name: trimmed)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { item in
                Button("Remove", role: .destructive) { connection.removeConnection(id: item.id) }
            } message: { _ in
                Text("You need a new PIN from the laptop to connect again.")
            }
    }
}

/// At home over the Wi-Fi, from everywhere through Tailscale.
private struct WaysSection: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster
    @State private var access: LaptopAccess?
    @State private var busy = false

    var body: some View {
        Group {
            if let access {
                Section {
                    Toggle("Connect at home without Tailscale", isOn: Binding(
                        get: { access.home.on },
                        set: { on in change { try await $0.setAccess(LaptopAccessChange(home: on)) } }))
                    if access.home.on && !access.home.allowed {
                        Notice(text: "Windows still has to allow it. Tap Allow, then click Yes on the laptop's screen.")
                        Button("Allow") { allow() }
                    }
                } footer: {
                    Text("On the same Wi-Fi this device goes straight to the laptop, encrypted. That also works with another VPN, as long as it lets you reach your own network.")
                }
                .disabled(busy || laptop.onlyLooks)
                if access.tailscale.installed {
                    Section {
                        LabeledContent("Tailscale on the laptop", value: access.tailscale.message)
                        if !access.tailscale.connected {
                            Button { change { try await $0.startTailscale() } } label: {
                                HStack {
                                    Text("Turn on Tailscale")
                                    if busy { Spacer(); ProgressView() }
                                }
                            }
                        }
                        Toggle("Keep it on", isOn: Binding(
                            get: { access.tailscale.keep },
                            set: { on in change { try await $0.setAccess(LaptopAccessChange(tailscaleKeep: on)) } }))
                    } footer: {
                        Text("NexCore opens Tailscale by itself when the laptop starts, so you don't have to.")
                    }
                    .disabled(busy || laptop.onlyLooks)
                }
            }
        }
        .task(id: connection.linkState.isConnected) { await load() }
    }

    private func load() async {
        guard connection.linkState.isConnected else { access = nil; return }
        // An older bridge does not have this; then nothing is shown.
        access = try? await connection.client?.access()
    }

    private func change(_ work: @escaping (BridgeClient) async throws -> LaptopAccess) {
        busy = true
        attempt(toaster) {
            defer { busy = false }
            let fresh = try await connection.call(work)
            access = fresh
            connection.update(fresh)
        }
    }

    /// The answer comes from a click on the laptop, so look a few times.
    private func allow() {
        busy = true
        attempt(toaster) {
            defer { busy = false }
            access = try await connection.call { try await $0.allowAtHome() }
            for _ in 0..<30 where access?.home.ready != true {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                if let fresh = try? await connection.client?.access() { access = fresh }
            }
            if let access { connection.update(access) }
            toaster.show(access?.home.ready == true ? "It works at home without Tailscale now" : "Windows did not allow it",
                         failed: access?.home.ready != true)
        }
    }
}

// MARK: - Look, chat

private struct LookSettings: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        List {
            Section("Colour") {
                HStack {
                    ForEach(AccentPreset.allCases) { preset in
                        Button {
                            Haptics.selection()
                            settings.accentPreset = preset
                        } label: {
                            VStack(spacing: 6) {
                                Circle()
                                    .fill(preset.color)
                                    .frame(width: 40, height: 40)
                                    .overlay {
                                        if settings.accentPreset == preset {
                                            Image(systemName: "checkmark")
                                                .font(.body.bold())
                                                .foregroundStyle(Theme.onAccent)
                                        }
                                    }
                                Text(preset.label).font(.caption).foregroundStyle(Color.primary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(settings.accentPreset == preset ? .isSelected : [])
                    }
                }
                .padding(.vertical, 6)
            }
            .listRowBackground(Theme.surface)
            Section {
                Picker("Appearance", selection: $settings.themePreference) {
                    ForEach(ThemePreference.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Vibration", isOn: $settings.hapticsEnabled)
            }
            .listRowBackground(Theme.surface)
            Section {
                NavigationLink("What Now shows") { HomeCardsEditor() }
            }
            .listRowBackground(Theme.surface)
        }
    }
}

private struct HomeCardsEditor: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        List {
            Section("Shown, in this order") {
                ForEach(settings.homeCards) { if $0 != .tools { Text($0.title) } }
                    .onMove { settings.homeCards.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { settings.homeCards.remove(atOffsets: $0) }
            }
            .listRowBackground(Theme.surface)
            let hidden = HomeCard.allCases.filter { $0 != .tools && !settings.homeCards.contains($0) }
            if !hidden.isEmpty {
                Section("Hidden") {
                    ForEach(hidden) { card in
                        Button { settings.homeCards.append(card) } label: { Label(card.title, systemImage: "plus.circle.fill") }
                    }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .environment(\.editMode, .constant(.active))
        .modifier(SettingsLook(title: "Cards on Now"))
    }
}

private struct ChatSettings: View {
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        List {
            Section {
                Toggle("Make files", isOn: $chat.makesFiles)
            } footer: {
                Text("On: the model makes files in a folder on the laptop, also Word, Excel and PDF. You approve every script. Off: it only writes text, nothing is created or run on the laptop, and you save code from the chat straight to this device.")
            }
            .listRowBackground(Theme.surface)
            Section {
                Toggle("Name chats automatically", isOn: $chat.writesTitles)
            } footer: {
                Text("After the first answer the model gives the chat a short title.")
            }
            .listRowBackground(Theme.surface)
            Section {
                Toggle("Sync between devices", isOn: $chat.syncsChats)
            } footer: {
                Text(["Chats, instructions, thinking level, reply length, pinned commands and colours are the same on every device you paired. Your laptop keeps the copy. Deleting a chat deletes it everywhere.",
                      chat.syncNote].compactMap { $0 }.joined(separator: " "))
            }
            .listRowBackground(Theme.surface)
            Section {
                TextField("Instructions", text: $chat.systemPrompt, axis: .vertical)
                    .lineLimit(3...10)
            } header: {
                Text("Instructions for the model")
            } footer: {
                Text("Sent with every message, for example the language or tone you want.")
            }
            .listRowBackground(Theme.surface)
            Section {
                Picker("Thinking", selection: $chat.thinking) {
                    ForEach(ThinkingLevel.allCases) { Text($0.label).tag($0) }
                }
                Picker("Longest reply", selection: $chat.maxTokens) {
                    Text("No limit").tag(0)
                    ForEach([1024, 2048, 4096, 8192, 16_384], id: \.self) {
                        Text("\($0) tokens").tag($0)
                    }
                }
            } footer: {
                Text("More thinking helps with hard questions, but one reply can take many times longer. It counts towards the length.")
            }
            .listRowBackground(Theme.surface)
            Section {
                Picker("Text size", selection: $settings.chatTextSize) {
                    ForEach(ChatTextSize.allCases) { Text($0.label).tag($0) }
                }
                Stepper("Code size \(Int(settings.codeFontSize))", value: $settings.codeFontSize,
                        in: 10...20)
                Toggle("Return key sends", isOn: $settings.sendWithReturn)
            } footer: {
                Text("With a hardware keyboard, Shift and Return starts a new line.")
            }
            .listRowBackground(Theme.surface)
        }
    }
}

// MARK: - Alerts

private struct AlertSettings: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var ntfy: NtfyState?

    var body: some View {
        List {
            Section {
                Toggle("Services start or stop", isOn: $settings.alertsServiceState)
                Toggle("Battery", isOn: $settings.alertsBattery)
                Toggle("Schedules", isOn: $settings.alertsSchedules)
                Toggle("Long commands in a terminal", isOn: $settings.alertsTerminal)
                Toggle("Watchdog, heat, memory, disk", isOn: $settings.alertsWatchdog)
            } header: {
                Text("While the app is open")
            } footer: {
                Text("iOS cuts the connection soon after you leave the app. The Timeline shows what you missed.")
            }
            .listRowBackground(Theme.surface)
            Section {
                if let ntfy {
                    Toggle("Push through ntfy", isOn: Binding(get: { ntfy.enabled }, set: { on in
                        attempt(toaster) {
                            self.ntfy = try await connection.call { try await $0.ntfySetEnabled(on) }
                        }
                    }))
                    if ntfy.enabled {
                        LabeledContent("Topic") {
                            Text(ntfy.topic).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        Button("Copy topic") {
                            UIPasteboard.general.string = ntfy.topic
                            toaster.show("Copied")
                        }
                        Button("Send a test") {
                            attempt(toaster) {
                                let result = try await connection.call { try await $0.ntfyTest() }
                                toaster.show(result.ok ? "Sent. Check the ntfy app."
                                             : (result.message ?? "It did not go out"),
                                             failed: !result.ok)
                            }
                        }
                    }
                } else {
                    Text("Connect to your laptop to change this.").foregroundStyle(.secondary)
                }
            } header: {
                Text("While the app is closed")
            } footer: {
                Text("Install the free ntfy app and subscribe to your topic. The alert text goes through ntfy.sh, and anyone who knows the topic can read it, so keep it to yourself.")
            }
            .listRowBackground(Theme.surface)
        }
        .task { ntfy = try? await connection.call { try await $0.ntfy() } }
    }
}

private struct WatchdogSettingsPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var toaster: Toaster
    @State private var rules: WatchdogSettings?

    var body: some View {
        List {
            if let rules {
                Section {
                    Toggle("Watch my services", isOn: Binding(get: { rules.enabled }, set: {
                        update(WatchdogUpdateRequest(enabled: $0))
                    }))
                } footer: {
                    Text("Restarts a service that crashes or hangs. One that you stopped yourself stays off.")
                }
                .listRowBackground(Theme.surface)
                if rules.enabled {
                    Section("Restart after a crash") {
                        ForEach(rules.services.keys.sorted(), id: \.self) { id in
                            let rule = rules.services[id] ?? WatchdogServiceRule()
                            Toggle(name(id), isOn: Binding(get: { rule.enabled }, set: { on in
                                var changed = rule
                                changed.enabled = on
                                update(WatchdogUpdateRequest(services: [id: changed]))
                            }))
                            if rule.enabled {
                                Stepper("At most \(rule.maxRestartsPerHour) times an hour",
                                        value: Binding(get: { rule.maxRestartsPerHour }, set: { count in
                                            var changed = rule
                                            changed.maxRestartsPerHour = count
                                            update(WatchdogUpdateRequest(services: [id: changed]))
                                        }), in: 1...20)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                    Section("Warn me when") {
                        Stepper("RAM is under \(Format.gigabytes(Double(rules.ramAlertMb)))",
                                value: Binding(get: { rules.ramAlertMb }, set: {
                                    update(WatchdogUpdateRequest(ramAlertMb: $0))
                                }), in: 256...8192, step: 256)
                        if let degrees = rules.gpuAlertC {
                            Stepper("The GPU reaches \(degrees) °C",
                                    value: Binding(get: { degrees }, set: {
                                        update(WatchdogUpdateRequest(gpuAlertC: $0))
                                    }), in: 60...100)
                        }
                        if let gigabytes = rules.diskAlertGb {
                            Stepper("The disk has under \(gigabytes) GB",
                                    value: Binding(get: { gigabytes }, set: {
                                        update(WatchdogUpdateRequest(diskAlertGb: $0))
                                    }), in: 5...200, step: 5)
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            } else {
                Text("Connect to your laptop to change this.")
                    .foregroundStyle(.secondary)
                    .listRowBackground(Theme.surface)
            }
        }
        .task { rules = try? await connection.call { try await $0.watchdog() } }
    }

    private func name(_ id: String) -> String {
        services.services.first { $0.id == id }.map { Format.shortName($0.name) } ?? id
    }

    private func update(_ request: WatchdogUpdateRequest) {
        attempt(toaster) {
            rules = try await connection.call { try await $0.watchdogUpdate(request) }
        }
    }
}

// MARK: - Security

private struct SecuritySettings: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var toaster: Toaster
    @State private var devices: [SecurityDevice] = []
    @State private var gate = BiometricGate.isEnabled
    @State private var removing: SecurityDevice?
    @State private var confirmRotate = false
    @State private var invite: DeviceInvite?
    @State private var inviting = false
    @State private var invitedToLook = false

    var body: some View {
        List {
            Section {
                Toggle("Lock the app with Face ID", isOn: $settings.appLock)
                Toggle("Face ID for risky actions", isOn: Binding(get: { gate }, set: { on in
                    if on {
                        gate = true
                        BiometricGate.isEnabled = true
                    } else {
                        // Turning it off is a risky action too.
                        Task {
                            guard await BiometricGate.authenticate("Turn off Face ID for risky actions")
                            else { return }
                            gate = false
                            BiometricGate.isEnabled = false
                        }
                    }
                }))
            } footer: {
                Text("Risky actions are stopping things, power, the terminal, editing commands and reading the laptop's clipboard.")
            }
            .listRowBackground(Theme.surface)
            Section("Devices with access") {
                ForEach(devices) { row($0) }
                Button("Add a device with a QR code", systemImage: "qrcode") { inviting = true }
                    .disabled(!connection.linkState.isConnected)
                    .confirmationDialog("What may the new device do?", isPresented: $inviting, titleVisibility: .visible) {
                        Button("Everything") { makeInvite(onlyLook: false) }
                        Button("Only look") { makeInvite(onlyLook: true) }
                    } message: { Text("Only look means: numbers, services and problems. No files, chats, screen or terminal, and it can't change anything.") }
                NavigationLink("What they did") { DeviceLogView() }
            }
            .listRowBackground(Theme.surface)
            Section {
                Button("Sign out all other devices", role: .destructive) { confirmRotate = true }
                    .disabled(!connection.linkState.isConnected)
            }
            .listRowBackground(Theme.surface)
        }
        .refreshable { await load() }
        .task { await load() }
        .sheet(item: $invite) { InviteSheet(invite: $0, onlyLook: invitedToLook).modifier(SheetLook()) }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { device in
                Button("Remove", role: .destructive) {
                    attempt(toaster) {
                        _ = try await connection.call { try await $0.securityRemove(id: device.id) }
                        await load()
                    }
                }
            } message: { _ in
                Text("It loses access at once and needs a new PIN or QR code.")
            }
        .confirmationDialog("Sign out all other devices?", isPresented: $confirmRotate,
                            titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                attempt(toaster) {
                    let result = try await connection.call { try await $0.securityRotate() }
                    if let token = result.token { connection.replaceActiveToken(token) }
                    toaster.show("Signed out \(result.removed ?? 0) other devices")
                    await load()
                }
            }
        } message: {
            Text("This device stays connected and gets a new key.")
        }
    }

    private func load() async {
        if let fresh = try? await connection.call({ try await $0.securityDevices() }) {
            devices = fresh.devices
        }
    }

    private func row(_ device: SecurityDevice) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.current ? "\(device.name) (this one)" : device.name)
                Text([device.lastUsed.map { "Last seen \(Format.ago($0))" } ?? "Not used yet", device.onlyLooks ? "may only look" : nil]
                    .compactMap { $0 }.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !device.current {
                Menu {
                    // An older bridge does not know rights.
                    if device.rights != nil {
                        Button(device.onlyLooks ? "May do everything" : "May only look", systemImage: device.onlyLooks ? "lock.open" : "eye") {
                            setRights(device, onlyLook: !device.onlyLooks)
                        }
                    }
                    Button("Remove", systemImage: "trash", role: .destructive) { removing = device }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                    .accessibilityLabel("Options for \(device.name)")
            }
        }
        .swipeActions {
            if !device.current {
                Button("Remove") { removing = device }.tint(Theme.danger)
            }
        }
    }

    private func setRights(_ device: SecurityDevice, onlyLook: Bool) {
        attempt(toaster) {
            guard await BiometricGate.allow("Change what \(device.name) may do") else { return }
            devices = try await connection.call { try await $0.setRights(device.id, onlyLook: onlyLook) }.devices
            toaster.show(onlyLook ? "\(device.name) may only look now" : "\(device.name) may do everything now")
        }
    }

    private func makeInvite(onlyLook: Bool) {
        attempt(toaster) {
            guard await BiometricGate.allow("Give another device access") else { return }
            let result = try await connection.call { try await $0.invite(name: "Added by QR code", onlyLook: onlyLook) }
            invite = DeviceInvite(name: connection.activeConnection?.name ?? result.name,
                                  token: result.token,
                                  endpoints: connection.activeConnection?.endpoints ?? [])
            invitedToLook = onlyLook
            await load()
        }
    }
}

/// Which device did what, from the laptop's own notes.
struct DeviceLogView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @State private var deeds: [DeviceDeed]?
    @State private var error: String?
    @State private var only: String?

    private var shown: [DeviceDeed] { (deeds ?? []).filter { only == nil || $0.device == only } }
    private var names: [String] { Array(Set((deeds ?? []).map(\.device))).sorted() }

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            if names.count > 1 {
                Picker("Device", selection: $only) {
                    Text("All").tag(String?.none)
                    ForEach(names, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .listRowBackground(Theme.surface)
            }
            if !shown.isEmpty {
                Section { ForEach(shown) { row($0) } } footer: { Text("Only what was done, never what was typed, sent or read. The last 1000 entries.") }
                    .listRowBackground(Theme.surface)
            }
        }
        .overlay {
            if deeds == nil, error == nil { ProgressView() } else if deeds?.isEmpty == true {
                EmptyStateView(systemImage: "list.bullet.clipboard", title: "Nothing yet", message: "From now on the laptop notes what each device does.")
            }
        }
        .modifier(SettingsLook(title: "What they did"))
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(_ deed: DeviceDeed) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            Image(systemName: deed.ok ? "checkmark.circle" : "xmark.octagon").foregroundStyle(deed.ok ? Theme.success : Theme.danger)
                .accessibilityLabel(deed.ok ? "Done" : "Refused or failed")
            VStack(alignment: .leading, spacing: 2) {
                Text(deed.count > 1 ? "\(deed.text), \(deed.count) times" : deed.text)
                Text([deed.device, deed.ip].filter { !$0.isEmpty }.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(Format.ago(deed.t)).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        do {
            deeds = try await connection.call { try await $0.deviceDeeds() }
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            error = "Nex Bridge on the laptop is older than 5.4. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

extension DeviceInvite: Identifiable {
    var id: String { token }
}

private struct InviteSheet: View {
    let invite: DeviceInvite
    let onlyLook: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: Spacing.md) {
                if let url = invite.url, let image = QRCode.image(for: url.absoluteString) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 280)
                        .padding(Spacing.md)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: Radii.card,
                                                                      style: .continuous))
                        .accessibilityLabel("QR code for the other device")
                }
                Text("Scan it with the other device's camera. NexCore has to be installed there. \(onlyLook ? "Whoever scans this code sees how your laptop is doing, and no more." : "Whoever scans this code can control your laptop.")")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(Spacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .nexCanvas()
            .navigationTitle("Add a device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

enum QRCode {
    static func image(for string: String, scale: CGFloat = 8) -> UIImage? {
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(string.utf8), forKey: "inputMessage")
        filter?.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter?.outputImage?
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

// MARK: - Backup

private struct BackupSettings: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var toaster: Toaster
    @State private var exported: URL?
    @State private var picking = false
    @State private var pending: BackupFile?

    var body: some View {
        List {
            Section {
                NavigationLink("Folder backups") { KeepsView() }
            } footer: { Text("Your own folders, zipped by plan, with the last few kept.") }
                .listRowBackground(Theme.surface)
            Section {
                Button("Create a backup", action: export)
                if let exported {
                    Button("Save it to Files", systemImage: "folder") { HandOver.save([exported]) }
                    Button("Share it", systemImage: "square.and.arrow.up") { HandOver.share([exported]) }
                }
            } footer: {
                Text("Holds the laptop's services, commands and schedules. No tokens or chats.")
            }
            .listRowBackground(Theme.surface)
            Section {
                Button("Restore a backup") { picking = true }
            } footer: {
                Text("Command editing has to be on in the laptop's config, because a backup can contain commands.")
            }
            .listRowBackground(Theme.surface)
        }
        .disabled(!connection.linkState.isConnected)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json]) { result in
            attempt(toaster) {
                let data = try TextFile.data(try result.get())
                guard let file = try? JSONDecoder().decode(BackupFile.self, from: data),
                      file.kind == "nexai-backup" else {
                    throw BridgeError.server(code: "file", message: "This is not a NexCore backup")
                }
                pending = file
            }
        }
        .confirmationDialog("Restore this backup?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible, presenting: pending) { file in
                Button("Replace what is on the laptop", role: .destructive) { restore(file) }
            } message: { file in
                Text("\(file.services?.count ?? 0) services, \(file.commands?.count ?? 0) commands and \(file.schedules?.count ?? 0) schedules. The laptop keeps its old files with .bak at the end.")
            }
    }

    private func export() {
        attempt(toaster) {
            let file = try await connection.call { try await $0.backupExport() }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            let day = Date().formatted(.iso8601.year().month().day())
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("nexai-backup-\(day).json")
            try encoder.encode(file).write(to: url, options: .atomic)
            exported = url
            toaster.show("Backup is ready")
        }
    }

    private func restore(_ file: BackupFile) {
        attempt(toaster) {
            guard await BiometricGate.allow("Restore a backup to the laptop") else { return }
            let result = try await connection.call { try await $0.backupImport(file) }
            toaster.show(result.ok ? "Backup restored" : (result.message ?? "That did not work"),
                         failed: !result.ok)
            await services.refresh()
            await commands.refresh()
        }
    }
}

// MARK: - About

private struct AboutSettings: View {
    var body: some View {
        List {
            Section {
                LabeledContent("Version", value: Versioning.appVersionBuild)
                NavigationLink("What's new") {
                    ChangelogView(entries: Changelog.entries())
                }
                NavigationLink("What the app did") { ActivityLogView() }
            } footer: {
                Text("Every request the app made. It never contains your token or PIN.")
            }
            .listRowBackground(Theme.surface)
            Section {
                ReportButton()
            } header: { Text("When something does not work") } footer: {
                Text("One text with everything that helps to find the reason: checkup, services, errors, logs. Passwords, tokens and PINs are taken out. Have a look before you send it, because names of files and programs are in it.")
            }
            .listRowBackground(Theme.surface)
        }
    }
}

struct ChangelogView: View {
    let entries: [ChangelogEntry]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented

    var body: some View {
        List {
            ForEach(entries) { entry in
                Section {
                    ForEach(Array(entry.lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.subheadline)
                    }
                } header: {
                    HStack {
                        Text(entry.version).font(NexFont.heading).foregroundStyle(Color.primary)
                        Spacer()
                        Text(entry.date)
                    }
                    .textCase(nil)
                }
                .listRowBackground(Theme.surface)
            }
        }
        .modifier(SettingsLook(title: "What's new"))
        .toolbar {
            // Only the sheet after an update shows a single version.
            if entries.count == 1 {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { dismiss() }
                }
            }
        }
    }
}

struct ActivityLogView: View {
    @State private var all: [String] = []
    @State private var onlyErrors = false
    @State private var search = ""
    private var lines: [String] {
        all.filter { (!onlyErrors || $0.contains("[err]")) && (search.isEmpty || $0.localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .foregroundStyle(line.contains("[err]") ? Theme.danger : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Spacing.sm)
        }
        .defaultScrollAnchor(.bottom)
        .modifier(SettingsLook(title: "Activity log"))
        .searchable(text: $search, prompt: "Search the log")
        .overlay { if lines.isEmpty { EmptyStateView(systemImage: "checkmark.seal", title: onlyErrors ? "No errors" : "Nothing here", message: search.isEmpty ? "The app noted nothing of this kind." : "No line contains it.") } }
        .onAppear { all = ActivityLog.shared.recent(1500) }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(onlyErrors ? "All" : "Errors") { onlyErrors.toggle() }
                HandOverButton(name: "NexCore app log.txt") { lines.joined(separator: "\n") }
                Button("Clear") {
                    ActivityLog.shared.clear()
                    all = []
                }
            }
        }
    }
}
