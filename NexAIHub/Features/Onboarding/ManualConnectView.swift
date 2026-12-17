import SwiftUI

/// Fallback for onboarding step 2: connect with a host + port + token
/// (e.g. from the `nexai://pair` URL or a Tailscale MagicDNS name).
struct ManualConnectView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    let onDone: () -> Void

    @State private var host = ""
    @State private var portText = String(LANScanner.defaultPort)
    @State private var useHttps = false
    @State private var name = ""
    @State private var token = ""
    @State private var connecting = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Laptop") {
                    TextField("Host (192.168.1.20 or tailscale name)", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                    Toggle("HTTPS (tailscale serve)", isOn: $useHttps)
                    TextField("Token (from the bridge console)", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Name (optional)", text: $name)
                        .textInputAutocapitalization(.words)
                }
                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                    }
                }
                Section {
                    GradientButton(title: connecting ? "Connecting..." : "Connect",
                                   systemImage: "link",
                                   isDisabled: connecting || host.isEmpty) {
                        Task { await connect() }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Manual connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDone)
                }
            }
        }
    }

    private func connect() async {
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        guard !trimmedHost.isEmpty,
              let portNumber = Int(portText),
              (1...65_535).contains(portNumber) else {
            error = "Enter a host and a valid port."
            return
        }
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            let scheme = useHttps ? "https" : "http"
            let info = try await BridgeClient.ping(host: trimmedHost,
                                                   port: portNumber,
                                                   scheme: scheme,
                                                   timeout: 4)
            let displayName = name.trimmingCharacters(in: .whitespaces)
            let finalName = !displayName.isEmpty ? displayName
                : (!info.name.isEmpty ? info.name : trimmedHost)
            connectionManager.addConnection(
                name: finalName,
                endpoints: [Endpoint(kind: .custom, host: trimmedHost,
                                     port: portNumber,
                                     scheme: useHttps ? "https" : nil)],
                token: token)
            Haptics.success()
            onDone()
        } catch {
            Haptics.error()
            self.error = (error as? BridgeError)?.errorDescription
                ?? "Could not reach \(trimmedHost)."
        }
    }
}