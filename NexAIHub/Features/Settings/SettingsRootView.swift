import SwiftUI

/// Settings for M19: connection, appearance, chat text, health, the
/// activity log, the changelog ("What's new") and the version block
/// (app version (build) + bridge version + which side to update when
/// they don't fit together).
struct SettingsRootView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var connectionManager: ConnectionManager
    @State private var showConnections = false
    @State private var showActivityLog = false
    @State private var showPair = false
    /// M17: /v1/status health — engine + plain-word issues.
    @State private var healthStatus: StatusInfo?
    @State private var healthError: String?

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
                Section("Health") {
                    if let status = healthStatus {
                        LabeledContent("Model server",
                                       value: status.lmstudio?.reachable == true
                                       ? "reachable (\(status.lmstudio?.engine ?? "unknown"))"
                                       : "not reachable")
                        LabeledContent("Terminal",
                                       value: (status.terminalEnabled ?? false)
                                       ? "on" : "off")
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
            .onAppear { Task { await loadHealth() } }
        }
        .background(AppBackground())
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