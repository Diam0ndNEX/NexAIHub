import SwiftUI

/// A `nexai://pair?url=<address>&pin=<pin>` link (M17): the address + PIN
/// prefill for manual connect, so the phone never types anything.
/// Identifiable so RootView can sheet it.
struct PairLink: Identifiable, Hashable {
    var host: String
    var port: Int
    var https: Bool
    var pin: String

    var id: String { "\(host):\(port)" }

    /// Parses `http(s)://host[:port]`. The scheme decides HTTPS; a missing
    /// port falls back to 8765 (http) or 443 (https). Nil when unusable.
    static func parse(urlString: String, pin: String) -> PairLink? {
        guard let components = URLComponents(string: urlString.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        let port = components.port ?? (scheme == "https" ? 443 : LANScanner.defaultPort)
        return PairLink(host: host, port: port, https: scheme == "https",
                        pin: pin.trimmingCharacters(in: .whitespaces))
    }
}

/// Manual connect (M17): address + PIN. Pairs through the existing pairing
/// route and stores the token it receives, so the token is never typed.
/// The old token field stays as an advanced option. Pings first and
/// refuses anything that isn't the Nex Bridge (wrong-address detection).
struct ManualConnectView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    let prefill: PairLink?
    let onDone: () -> Void

    @State private var host = ""
    @State private var portText = String(LANScanner.defaultPort)
    @State private var useHttps = false
    @State private var pin = ""
    @State private var name = ""
    @State private var advancedToken = ""
    @State private var connecting = false
    @State private var error: String?
    @State private var showLog = false

    init(prefill: PairLink? = nil, onDone: @escaping () -> Void) {
        self.prefill = prefill
        self.onDone = onDone
        _host = State(initialValue: prefill?.host ?? "")
        _portText = State(initialValue: String(prefill?.port ?? LANScanner.defaultPort))
        _useHttps = State(initialValue: prefill?.https ?? false)
        _pin = State(initialValue: prefill?.pin ?? "")
    }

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
                    TextField("PIN (6 digits from the bridge)", text: $pin)
                        .keyboardType(.numberPad)
                    TextField("Name (optional)", text: $name)
                        .textInputAutocapitalization(.words)
                }
                Section("Advanced") {
                    TextField("Token (only if pairing is off)", text: $advancedToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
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
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        showLog = true
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                    }
                    .accessibilityLabel("Activity log")
                }
            }
            .sheet(isPresented: $showLog) {
                ActivityLogView()
            }
        }
    }

    /// Accepts a bare host, or a pasted URL like `https://host:8443/` —
    /// the scheme, path and trailing port are stripped; the HTTPS toggle
    /// and the Port field still decide scheme and port. (M17 fix: pasting
    /// the full address used to build https://https://host... -> "can't
    /// reach your laptop".)
    static func normalizeHost(_ raw: String) -> String {
        var h = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["https://", "http://"] where h.hasPrefix(prefix) {
            h = String(h.dropFirst(prefix.count))
        }
        if let cut = h.firstIndex(where: { $0 == "/" || $0 == "?" }) {
            h = String(h[..<cut])
        }
        if let colon = h.lastIndex(of: ":"),
           h.index(after: colon) != h.endIndex,
           h[h.index(after: colon)...].allSatisfy({ $0.isNumber }) {
            h = String(h[..<colon])
        }
        return h
    }

    /// M17 field fix: manual connect endpoints. The typed endpoint (the
    /// host + port + scheme that JUST answered the ping) always leads; the
    /// pair route's advertised addresses follow as fallbacks. Without this
    /// the bridge's own port (loopback-only 8765) silently replaces the
    /// working one — serve exposes 8443 — and every probe then fails with
    /// "can't reach your laptop" even though pairing succeeded.
    static func connectEndpoints(addresses: [PairAddress], pairPort: Int,
                                 typed: Endpoint) -> [Endpoint] {
        var endpoints = [typed]
        endpoints += addresses.map { Endpoint.from(pairAddress: $0, port: pairPort) }
        return endpoints
    }

    private func connect() async {
        let trimmedHost = Self.normalizeHost(host)
        guard !trimmedHost.isEmpty,
              let portNumber = Int(portText),
              (1...65_535).contains(portNumber) else {
            error = "Enter a host and a valid port."
            return
        }
        let scheme = useHttps ? "https" : "http"
        let token = advancedToken.trimmingCharacters(in: .whitespaces)
        let trimmedPin = pin.trimmingCharacters(in: .whitespaces)
        if token.isEmpty && trimmedPin.count != 6 {
            error = "Enter the 6-digit PIN from the bridge — or a token under Advanced."
            return
        }
        ActivityLog.shared.log("manual connect -> \(scheme)://\(trimmedHost):\(portNumber) (\(token.isEmpty ? "PIN" : "advanced token"))", level: "app")
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            // Wrong-address detection: ping first and only accept a real
            // Nex Bridge (the Hermes dashboard answers similarly).
            let info = try await BridgeClient.ping(host: trimmedHost,
                                                   port: portNumber,
                                                   scheme: scheme,
                                                   timeout: 4)
            guard info.app == "nex-bridge" else {
                error = "That is not the Nex Bridge — something else answered at \(trimmedHost):\(portNumber). Check the address (the Hermes dashboard looks similar)."
                ActivityLog.shared.log("manual connect: WRONG ADDRESS — \"\(info.app)\" answered at \(trimmedHost):\(portNumber)", level: "err")
                return
            }
            let finalToken: String
            let pairName: String
            let addresses: [PairAddress]
            let pairPort: Int
            if token.isEmpty {
                // PIN path: pair through the existing route, keep the token.
                let response = try await BridgeClient.pair(
                    host: trimmedHost, port: portNumber,
                    pin: trimmedPin, device: UIDevice.current.name,
                    scheme: scheme)
                finalToken = response.token
                pairName = response.name
                addresses = response.addresses
                pairPort = response.port
            } else {
                finalToken = token
                pairName = info.name
                addresses = []
                pairPort = portNumber
            }
            let displayName = name.trimmingCharacters(in: .whitespaces)
            let resolvedName = !displayName.isEmpty ? displayName
                : (!pairName.isEmpty ? pairName
                   : (!info.name.isEmpty ? info.name : trimmedHost))
            let typed = Endpoint(kind: .custom, host: trimmedHost,
                                 port: portNumber,
                                 scheme: useHttps ? "https" : nil)
            let endpoints = Self.connectEndpoints(addresses: addresses,
                                                  pairPort: pairPort,
                                                  typed: typed)
            connectionManager.addConnection(name: resolvedName,
                                            endpoints: endpoints,
                                            token: finalToken)
            ActivityLog.shared.log("manual connect: SUCCESS — paired as \"\(resolvedName)\"", level: "app")
            // Manual pairing IS onboarding finishing — without this the
            // app sat on the onboarding screen forever after a successful
            // manual connect (the sheet's onDone only closed the sheet).
            UserDefaults.standard.set(true, forKey: "onboarding.done")
            Haptics.success()
            onDone()
        } catch {
            Haptics.error()
            let message = (error as? BridgeError)?.errorDescription
                ?? "Could not reach \(trimmedHost)."
            self.error = message
            ActivityLog.shared.log("manual connect: FAILED — \(message)", level: "err")
        }
    }
}