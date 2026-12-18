import SwiftUI

/// Settings: appearance + chat text (real now; sync/notifications in M9).
struct SettingsRootView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var conversationStore: ConversationStore
    @State private var showConnections = false
    @State private var showActivityLog = false
    @State private var exportURL: URL?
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
                Section("Chat defaults") {
                    Picker("Default model", selection: $settings.defaultModelKey) {
                        Text("Follow loaded model").tag(nil as String?)
                        ForEach(modelStore.models) { model in
                            Text(model.displayName).tag(model.key as String?)
                        }
                    }
                    Picker("Default preset", selection: $settings.defaultPresetID) {
                        Text("Built-in default").tag(nil as String?)
                        ForEach(PresetLibrary.builtIns) { preset in
                            Text(preset.name).tag(preset.id.uuidString as String?)
                        }
                    }
                }
                Section("Health") {
                    if let status = healthStatus {
                        LabeledContent("Engine",
                                       value: status.lmstudio?.engine ?? "unknown")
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
                Section("Data") {
                    if let url = exportURL {
                        ShareLink(item: url,
                                  preview: SharePreview("Nex AI chats",
                                                        image: Image(systemName: "bubble.left.and.bubble.right"))) {
                            Label("Export all chats", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Button {
                            exportURL = ChatsExport.writeTemporaryFile(
                                conversations: conversationStore.conversations)
                        } label: {
                            Label("Export all chats", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button(role: .destructive) {
                        MarkdownCache.clearAll()
                        URLCache.shared.removeAllCachedResponses()
                        Haptics.success()
                    } label: {
                        Label("Clear cache", systemImage: "trash")
                    }
                }
                Section("About") {
                    LabeledContent("Nex AI Hub", value: appVersion)
                    LabeledContent("Bridge API",
                                   value: connectionManager.bridgeVersion ?? "1.0.0")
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

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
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

// MARK: - Export all chats (M9)

/// One-shot JSON export of every conversation for the share sheet.
/// Written to a temp file on demand; the resulting URL feeds a ShareLink
/// (same proven pattern as ExportedChat in ChatExporter.swift).
enum ChatsExport {
    static func writeTemporaryFile(conversations: [Conversation]) -> URL? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(conversations) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexai-chats.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
