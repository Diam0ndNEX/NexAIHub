import SwiftUI

/// Settings: appearance + chat text (real now; sync/notifications in M9).
struct SettingsRootView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var connectionManager: ConnectionManager
    @State private var showConnections = false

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
                Section("About") {
                    LabeledContent("Nex AI Hub", value: appVersion)
                    LabeledContent("Bridge API", value: "1.0.0")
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
        }
        .background(AppBackground())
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