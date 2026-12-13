import SwiftUI

@main
struct NexAIHubApp: App {
    @StateObject private var settings = SettingsStore()
    @StateObject private var connectionManager = ConnectionManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(connectionManager)
                .preferredColorScheme(settings.themePreference.colorScheme)
                .onAppear {
                    connectionManager.start()
                    Task { await connectionManager.probe() }
                }
                .onOpenURL { url in
                    handlePairURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await connectionManager.probe() }
                    }
                }
        }
    }

    /// `nexai://pair?name=...&port=...&token=...&hosts=a,b` printed by the bridge.
    private func handlePairURL(_ url: URL) {
        guard url.scheme == "nexai", url.host == "pair",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else { return }
        guard let token = items.first(where: { $0.name == "token" })?.value,
              !token.isEmpty else { return }
        let port = Int(items.first(where: { $0.name == "port" })?.value ?? "")
            ?? LANScanner.defaultPort
        let name = items.first(where: { $0.name == "name" })?.value ?? "Laptop"
        var endpoints: [Endpoint] = []
        if let hosts = items.first(where: { $0.name == "hosts" })?.value {
            for (index, host) in hosts.split(separator: ",").enumerated() {
                let trimmed = host.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                endpoints.append(Endpoint(kind: index == 0 ? .lan : .custom,
                                          host: trimmed, port: port))
            }
        }
        guard !endpoints.isEmpty else { return }
        connectionManager.addConnection(name: name, endpoints: endpoints, token: token)
        UserDefaults.standard.set(true, forKey: "onboarding.done")
        Task { await connectionManager.probe() }
    }
}
