import SwiftUI
import UniformTypeIdentifiers

/// Settings for M19: connection, appearance, chat text, health, the
/// activity log, the changelog ("What's new") and the version block
/// (app version (build) + bridge version + which side to update when
/// they don't fit together).
struct SettingsRootView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var connectionManager: ConnectionManager
    /// M20: the alerts section shows the most recent laptop event.
    @EnvironmentObject private var eventsStore: EventsStore
    @State private var showConnections = false
    @State private var showActivityLog = false
    @State private var showPair = false
    @State private var showPairQR = false
    /// M17: /v1/status health — engine + plain-word issues.
    @State private var healthStatus: StatusInfo?
    @State private var healthError: String?
    /// M20: laptop power (sleep/restart/shutdown + cancel).
    @State private var powerInfo: PowerInfo?
    @State private var powerError: String?
    @State private var powerMessage: String?
    /// Drives the restart/shutdown confirmation alert.
    @State private var powerAction: String?
    /// M21 phase 2: backup export/import (services + commands +
    /// schedules as one file).
    @State private var backupURL: URL?
    @State private var backupMessage: String?
    @State private var showImportPicker = false
    /// M21 phase 3: security page, Face ID gate, ntfy push, watchdog.
    @State private var showSecurity = false
    @State private var faceIdGate = BiometricGate.isEnabled
    @State private var ntfyState: NtfyState?
    @State private var ntfyError: String?
    @State private var ntfyBusy = false
    @State private var ntfyMessage: String?
    @State private var watchdog: WatchdogSettings?
    @State private var watchdogError: String?
    @State private var watchdogBusy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    Button {
                        showConnections = true
                    } label: {
                        HStack {
                            Text("Laptop connection")
                                .foregroundStyle(.primary)
                            Spacer()
                            ConnectionBadge()
                        }
                    }
                    // Re-pairing is not onboarding-only: if the bridge
                    // ever rejects the stored token (pairings file lost,
                    // token expired), this is the only way back without
                    // deleting the app. addConnection() updates the
                    // existing connection in place for the same
                    // host:port, so re-pairing the same laptop just
                    // refreshes its token.
                    Button {
                        showPair = true
                    } label: {
                        HStack {
                            Text("Pair or re-pair a laptop")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "plus.circle")
                                .foregroundStyle(.secondary)
                        }
                    }
                    // M20: show the pair link (name + token) as a QR
                    // code so another phone can pair by scanning.
                    Button {
                        showPairQR = true
                    } label: {
                        HStack {
                            Text("Pairing QR code")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "qrcode")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Appearance") {
                    Picker("Theme", selection: $settings.themePreference) {
                        ForEach(ThemePreference.allCases) { preference in
                            Text(preference.label).tag(preference)
                        }
                    }
                    Toggle("Haptics", isOn: $settings.hapticsEnabled)
                    Picker("Accent", selection: $settings.accentPreset) {
                        ForEach(AccentPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                }
                Section("Chat text") {
                    Picker("Message size", selection: $settings.chatTextSize) {
                        ForEach(ChatTextSize.allCases) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    Stepper("Code font: \(Int(settings.codeFontSize)) pt",
                            value: $settings.codeFontSize, in: 10...20)
                    Toggle("Send with Return", isOn: $settings.sendWithReturn)
                }
                // M20: which laptop events fire a notification.
                Section("Alerts") {
                    Toggle("Service starts/stops", isOn: $settings.alertsServiceState)
                    Toggle("Battery changes", isOn: $settings.alertsBattery)
                    Toggle("Scheduled command results", isOn: $settings.alertsSchedules)
                    // M21 phase 3: watchdog restarts + low-RAM alerts.
                    Toggle("Watchdog restarts + low RAM", isOn: $settings.alertsWatchdog)
                    if let last = eventsStore.recentEvents.first {
                        LabeledContent("Last laptop event", value: last.text)
                    }
                    // M21 bug 2: be honest — iOS suspends the events
                    // stream seconds after the app goes to the
                    // background, so "notifications" only arrive while
                    // the app is open. M21 phase 3 item 5: real push
                    // when the app is closed goes through ntfy.
                    Text("The laptop pushes these events over a live stream while Nex AI is connected. iOS suspends the stream a few seconds after the app goes to the background — alerts only arrive while the app is open. Events that happen while the app is closed are missed; the next time you open the app it shows the current state. Real push when the app is closed goes through ntfy (Settings > Push alerts).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // M21 phase 3 items 6 + 8: security page and the Face ID
                // gate for dangerous actions.
                Section("Security") {
                    Button {
                        showSecurity = true
                    } label: {
                        Label("Paired devices & token",
                              systemImage: "lock.shield")
                    }
                    Toggle("Face ID for dangerous actions",
                           isOn: $faceIdGate)
                        .onChange(of: faceIdGate) { _, enabled in
                            BiometricGate.isEnabled = enabled
                        }
                    Text("Terminal, power, end process, the command editor and stopping services ask for Face ID first. Turning this off does not turn the laptop-side switches off.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // M21 phase 3 item 5: real push alerts via ntfy.
                Section("Push alerts (ntfy)") {
                    if let ntfyState {
                        Toggle("Send alerts to ntfy", isOn: Binding(
                            get: { ntfyState.enabled },
                            set: { enabled in
                                Task { await setNtfy(enabled: enabled) }
                            }))
                            .disabled(ntfyBusy)
                        if ntfyState.enabled || ntfyState.configured {
                            LabeledContent("Topic", value: ntfyState.topic)
                                .textSelection(.enabled)
                        }
                        Button("Send a test alert") {
                            Task { await sendNtfyTest() }
                        }
                        .disabled(ntfyBusy || !ntfyState.configured)
                        if let ntfyMessage {
                            Label(ntfyMessage, systemImage: "info.circle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Text(ntfyState.honesty
                             ?? "ntfy.sh is an outside server: it sees the alert text, so keep alert texts short and free of secrets. The topic above acts like a password — anyone who knows it can read your alerts, so do not share it. Install the ntfy app and subscribe to the topic.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if let ntfyError {
                        Text(ntfyError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Connect to the laptop to set up ntfy push.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                // M21 phase 3 item 3: watchdog rules on the laptop.
                Section("Watchdog (laptop-side)") {
                    if let watchdog {
                        Toggle("Watch services", isOn: Binding(
                            get: { watchdog.enabled },
                            set: { enabled in
                                Task { await setWatchdogEnabled(enabled) }
                            }))
                            .disabled(watchdogBusy)
                        ForEach(watchdog.services.keys.sorted(), id: \.self) { serviceId in
                            Toggle("\(serviceId) — auto-restart", isOn: Binding(
                                get: { watchdog.services[serviceId]?.enabled ?? false },
                                set: { enabled in
                                    Task { await setWatchdogService(serviceId, enabled: enabled) }
                                }))
                                .disabled(watchdogBusy)
                            Stepper(
                                "Max \(watchdog.services[serviceId]?.maxRestartsPerHour ?? 3) restarts/hour",
                                value: Binding(
                                    get: { watchdog.services[serviceId]?.maxRestartsPerHour ?? 3 },
                                    set: { maximum in
                                        Task { await setWatchdogServiceMax(serviceId, maximum: maximum) }
                                    }),
                                in: 1...20)
                                .disabled(watchdogBusy)
                        }
                        Stepper(
                            "RAM alert under \(watchdog.ramAlertMb) MB",
                            value: Binding(
                                get: { watchdog.ramAlertMb },
                                set: { value in
                                    Task { await setWatchdogRam(value) }
                                }),
                            in: 128...8192, step: 128)
                            .disabled(watchdogBusy)
                        if let watchdogError {
                            Label(watchdogError,
                                  systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(Theme.warning)
                        }
                        Text("If Basalt or the Hermes gateway stops without you touching it, the bridge restarts it (up to the hourly cap) and alerts you. A stop within 10 seconds of a phone action is yours, not a crash.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if let watchdogError {
                        Text(watchdogError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Connect to the laptop to configure the watchdog.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Health") {
                    if let status = healthStatus {
                        LabeledContent("Model server",
                                       value: status.lmstudio?.reachable == true
                                       ? "reachable (\(status.lmstudio?.engine ?? "unknown"))"
                                       : "not reachable")
                        LabeledContent("Terminal",
                                       value: (status.terminalEnabled ?? false)
                                       ? "on" : "off")
                        // M21 bug 1: the laptop-side gate for the
                        // command editor, shown where the owner can
                        // see it.
                        LabeledContent("Command editing",
                                       value: (status.commandsEditable ?? true)
                                       ? "on" : "off")
                        // M21 bug 3: how this bridge copy was started.
                        if let startup = status.startup,
                           let description = startup.description {
                            Label(description, systemImage: "power")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if let issues = status.issues, !issues.isEmpty {
                            ForEach(issues, id: \.self) { issue in
                                Label(issue, systemImage: "exclamationmark.triangle")
                                    .font(.footnote)
                            }
                        } else {
                            Label("No issues reported.",
                                  systemImage: "checkmark.circle")
                                .font(.footnote)
                        }
                    } else if let healthError {
                        Text(healthError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Connect to see the bridge's health.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button("Refresh health") { Task { await loadHealth() } }
                }
                // M20: sleep / restart / shut down the laptop.
                Section("Laptop power") {
                    if let info = powerInfo {
                        LabeledContent("Power control",
                                       value: info.supported ? "available"
                                                             : "not on this laptop")
                        if let uptime = info.systemUptimeS {
                            LabeledContent("Uptime", value: Self.uptimeString(uptime))
                        }
                    } else if let powerError {
                        Text(powerError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Connect to the laptop to control its power.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let powerMessage {
                        Label(powerMessage, systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    let powerOn = powerInfo?.supported == true
                    // M21 bug 4: sleep asks first — the phone cannot
                    // wake the laptop, and the confirmation says so.
                    // M21 phase 3 item 6: power is a dangerous action —
                    // Face ID first (when the gate is on).
                    Button("Sleep…") { confirmPower("sleep") }
                        .disabled(!powerOn)
                    Button("Restart…") { confirmPower("restart") }
                        .disabled(!powerOn)
                    Button("Shut down…") { confirmPower("shutdown") }
                        .disabled(!powerOn)
                    Button("Cancel pending restart/shutdown") {
                        Task { await runPowerCancel() }
                    }
                    Button("Refresh power") { Task { await loadPower() } }
                }
                Section("Diagnostics") {
                    Button {
                        showActivityLog = true
                    } label: {
                        Label("Activity log", systemImage: "doc.text.magnifyingglass")
                    }
                    Text("Every request, reply and error the app sees. Open it and share the log when something goes wrong.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    NavigationLink {
                        ChangelogView(entries: Changelog.entries(),
                                      title: "What's new")
                    } label: {
                        Label("What's new", systemImage: "sparkles")
                    }
                }
                Section("About") {
                    LabeledContent("Nex AI",
                                   value: Versioning.appVersionBuild)
                    LabeledContent("Bridge",
                                   value: connectionManager.bridgeVersion ?? "unknown")
                    if let message = Versioning.compatibilityMessage(
                        appVersion: Versioning.appVersion,
                        bridgeVersion: connectionManager.bridgeVersion) {
                        Label(message, systemImage: "arrow.triangle.2.circlepath")
                            .font(.footnote)
                            .foregroundStyle(Theme.warning)
                    }
                }
                Section("Data") {
                    // M21 phase 2: one backup file for everything.
                    Button("Export backup (services, commands, schedules)…") {
                        Task { await exportBackup() }
                    }
                    if let backupURL {
                        ShareLink(item: backupURL) {
                            Label("Share the exported backup",
                                  systemImage: "square.and.arrow.up")
                        }
                    }
                    Button("Import backup…") { showImportPicker = true }
                    if let backupMessage {
                        Label(backupMessage, systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("The backup file holds your services.json, commands.json and schedules.json. Importing replaces all three on the laptop; the bridge picks the change up without a restart.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        MarkdownCache.clearAll()
                        URLCache.shared.removeAllCachedResponses()
                        Haptics.success()
                    } label: {
                        Label("Clear cache", systemImage: "trash")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    ConnectionBadge { showConnections = true }
                }
            }
            .sheet(isPresented: $showConnections) {
                ConnectionsSheet()
            }
            .sheet(isPresented: $showActivityLog) {
                ActivityLogView()
            }
            .sheet(isPresented: $showPair) {
                ManualConnectView { showPair = false }
            }
            .sheet(isPresented: $showPairQR) {
                PairQRSheet()
            }
            // M21 phase 3 item 8: the security page.
            .sheet(isPresented: $showSecurity) {
                NavigationStack { SecurityView() }
            }
            // M21 phase 2: pick a backup file to import.
            .fileImporter(isPresented: $showImportPicker,
                          allowedContentTypes: [.json],
                          allowsMultipleSelection: false) { result in
                guard let url = try? result.get().first else { return }
                Task { await importBackup(from: url) }
            }
            // M20: restart/shutdown ask first — the laptop really goes
            // down; "Cancel pending" undoes it before the timer expires.
            // M21 bugs 3+4: the confirmations now say what really
            // happens — the login screen after a restart (the bridge
            // starts before login only with the scheduled task), and
            // that the phone cannot wake the laptop from sleep.
            .alert("Restart the laptop?",
                   isPresented: Binding(get: { powerAction == "restart" },
                                        set: { if !$0 { powerAction = nil } })) {
                Button("Restart", role: .destructive) {
                    Task { await runPower(action: "restart", delayS: 10) }
                }
                Button("Cancel", role: .cancel) { powerAction = nil }
            } message: {
                Text("The laptop restarts in 10 seconds. After it comes back it sits at the LOGIN screen: the bridge starts before login only if the scheduled task is installed (Settings > Health shows how this copy starts); Basalt and the Hermes gateway start after you log in. You can cancel from this screen before that happens.")
            }
            .alert("Shut the laptop down?",
                   isPresented: Binding(get: { powerAction == "shutdown" },
                                        set: { if !$0 { powerAction = nil } })) {
                Button("Shut down", role: .destructive) {
                    Task { await runPower(action: "shutdown", delayS: 5) }
                }
                Button("Cancel", role: .cancel) { powerAction = nil }
            } message: {
                Text("The laptop shuts down in 5 seconds and will not come back on its own — press its power button. When it is on again, the bridge starts before login only if the scheduled task is installed; Basalt and the Hermes gateway start after you log in.")
            }
            .alert("Sleep the laptop?",
                   isPresented: Binding(get: { powerAction == "sleep" },
                                        set: { if !$0 { powerAction = nil } })) {
                Button("Sleep", role: .destructive) {
                    Task { await runPower(action: "sleep", delayS: nil) }
                }
                Button("Cancel", role: .cancel) { powerAction = nil }
            } message: {
                Text((powerInfo?.sleepNote
                      ?? "You can't wake the laptop from the phone.")
                     + " Press a key or open the lid to wake it.")
            }
            .onAppear {
                Task { await loadHealth() }
                Task { await loadPower() }
                Task { await loadNtfyWatchdog() }
            }
        }
        .background(AppBackground())
    }

    // MARK: M21 phase 3 item 6 — power asks for Face ID first

    private func confirmPower(_ action: String) {
        BiometricGate.confirm("Power the laptop (\(action))?") {
            powerAction = action
        }
    }

    // MARK: M21 phase 3 — ntfy + watchdog settings

    private func loadNtfyWatchdog() async {
        guard let client = connectionManager.client else { return }
        do {
            ntfyState = try await client.ntfy()
            ntfyError = nil
        } catch {
            ntfyError = (error as? BridgeError)?.errorDescription
                ?? "ntfy state unavailable."
        }
        do {
            watchdog = try await client.watchdog()
            watchdogError = nil
        } catch {
            watchdogError = (error as? BridgeError)?.errorDescription
                ?? "Watchdog state unavailable."
        }
    }

    private func setNtfy(enabled: Bool) async {
        guard let client = connectionManager.client else { return }
        ntfyBusy = true
        defer { ntfyBusy = false }
        do {
            ntfyState = try await client.ntfySetEnabled(enabled)
            ntfyError = nil
            ntfyMessage = enabled
                ? "ntfy push is on — subscribe the ntfy app to the topic above."
                : nil
            if enabled { Haptics.success() }
        } catch {
            ntfyError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func sendNtfyTest() async {
        guard let client = connectionManager.client else { return }
        ntfyBusy = true
        defer { ntfyBusy = false }
        do {
            let result = try await client.ntfyTest()
            ntfyMessage = result.message
                ?? (result.ok ? "Test alert sent — check the ntfy app."
                              : "The test alert failed.")
        } catch {
            ntfyError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func applyWatchdog(_ request: WatchdogUpdateRequest) async {
        guard let client = connectionManager.client else { return }
        watchdogBusy = true
        defer { watchdogBusy = false }
        do {
            watchdog = try await client.watchdogUpdate(request)
            watchdogError = nil
        } catch {
            watchdogError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func setWatchdogEnabled(_ enabled: Bool) async {
        await applyWatchdog(WatchdogUpdateRequest(enabled: enabled))
    }

    private func setWatchdogService(_ serviceId: String,
                                    enabled: Bool) async {
        var services = watchdog?.services ?? [:]
        var rule = services[serviceId] ?? WatchdogServiceRule()
        rule.enabled = enabled
        services[serviceId] = rule
        await applyWatchdog(WatchdogUpdateRequest(services: services))
    }

    private func setWatchdogServiceMax(_ serviceId: String,
                                       maximum: Int) async {
        var services = watchdog?.services ?? [:]
        var rule = services[serviceId] ?? WatchdogServiceRule()
        rule.maxRestartsPerHour = maximum
        services[serviceId] = rule
        await applyWatchdog(WatchdogUpdateRequest(services: services))
    }

    private func setWatchdogRam(_ megabytes: Int) async {
        await applyWatchdog(WatchdogUpdateRequest(ramAlertMb: megabytes))
    }

    /// M17: pull /v1/status (engine + issues) when a client exists.
    private func loadHealth() async {
        guard let client = connectionManager.client else { return }
        do {
            healthStatus = try await client.status()
            healthError = nil
        } catch {
            healthError = (error as? BridgeError)?.errorDescription
                ?? "Health unavailable."
        }
    }

    // MARK: M20 laptop power

    private func loadPower() async {
        guard let client = connectionManager.client else { return }
        do {
            powerInfo = try await client.power()
            powerError = nil
        } catch {
            powerError = (error as? BridgeError)?.errorDescription
                ?? "Power control unavailable."
        }
    }

    private func runPower(action: String, delayS: Int?) async {
        powerAction = nil
        guard let client = connectionManager.client else { return }
        do {
            let result = try await client.powerAction(action: action,
                                                      delayS: delayS)
            powerMessage = result.message
                ?? (result.ok ? "Started: \(action)." : "Power action failed.")
            if result.ok { Haptics.success() }
        } catch {
            powerError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func runPowerCancel() async {
        guard let client = connectionManager.client else { return }
        do {
            let result = try await client.powerCancel()
            powerMessage = result.message
                ?? (result.ok ? "Cancelled the pending power action."
                              : "Nothing to cancel.")
            Haptics.success()
        } catch {
            powerError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    // MARK: M21 phase 2 backup

    /// Writes the bridge's backup file (services + commands +
    /// schedules) to a temporary JSON file and offers it for sharing.
    private func exportBackup() async {
        guard let client = connectionManager.client else { return }
        do {
            let file = try await client.backupExport()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            let data = try encoder.encode(file)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("nexai-backup-\(formatter.string(from: Date())).json")
            try data.write(to: url)
            backupURL = url
            backupMessage = "Backup ready — share or save it (services: \(file.services?.count ?? 0), commands: \(file.commands?.count ?? 0), schedules: \(file.schedules?.count ?? 0))."
            Haptics.success()
        } catch {
            backupMessage = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func importBackup(from url: URL) async {
        guard let client = connectionManager.client else { return }
        do {
            let data = try Data(contentsOf: url)
            let file = try JSONDecoder().decode(BackupFile.self, from: data)
            let result = try await client.backupImport(file)
            backupMessage = result.message ?? "Backup imported."
            if result.ok { Haptics.success() }
        } catch {
            backupMessage = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    static func uptimeString(_ seconds: Double) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }
}

// MARK: - Connections sheet

/// Sheet listing saved connections with live link status.
struct ConnectionsSheet: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @State private var renamingConnection: BridgeConnection?

    var body: some View {
        NavigationStack {
            List {
                ForEach(connectionManager.connections) { connection in
                    Button {
                        connectionManager.setActive(id: connection.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(connection.name)
                                    .font(.body.weight(.medium))
                                Text(connection.endpoints
                                    .map { "\($0.host):\($0.port)" }
                                    .joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if connection.id == connectionManager.activeConnection?.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    .contextMenu {
                        Button("Rename…") { renamingConnection = connection }
                        Button("Test connection") {
                            Task { await connectionManager.probe() }
                        }
                    }
                }
                .onDelete { offsets in
                    for offset in offsets {
                        connectionManager.removeConnection(
                            id: connectionManager.connections[offset].id)
                    }
                }
            }
            .navigationTitle("Connections")
            .navigationBarTitleDisplayMode(.inline)
            .alert("Rename connection", isPresented: Binding(
                get: { renamingConnection != nil },
                set: { if !$0 { renamingConnection = nil } })) {
                TextField("Name", text: Binding(
                    get: { renamingConnection?.name ?? "" },
                    set: { renamingConnection?.name = $0 }))
                Button("Save") {
                    if let connection = renamingConnection,
                       !connection.name.trimmingCharacters(in: .whitespaces).isEmpty {
                        connectionManager.renameConnection(id: connection.id,
                                                           name: connection.name)
                    }
                    renamingConnection = nil
                }
                Button("Cancel", role: .cancel) { renamingConnection = nil }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay {
                if connectionManager.connections.isEmpty {
                    EmptyStateView(systemImage: "laptopcomputer.and.iphone",
                                   title: "No connections",
                                   message: "Pair with your laptop to get started.")
                }
            }
        }
    }
}