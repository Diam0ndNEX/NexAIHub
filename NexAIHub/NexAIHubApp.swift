import SwiftUI

@main
struct NexAIHubApp: App {
    @StateObject private var settings: SettingsStore
    @StateObject private var connectionManager: ConnectionManager
    @StateObject private var conversationStore: ConversationStore
    @StateObject private var statsStore: StatsStore
    @StateObject private var modelStore: ModelStore
    @StateObject private var chatController: ChatController
    @StateObject private var askNexStore: AskNexRequestStore
    @StateObject private var systemMonitor: SystemMonitor
    @StateObject private var keepAwakeStore: KeepAwakeStore
    @StateObject private var fileStore: FileStore
    @StateObject private var agentStore: AgentStore
    /// M17: a `nexai://pair?url=&pin=` link waiting for manual connect.
    @State private var pendingLink: PairLink?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Shared objects as local constants first (SWIFT_PITFALLS #3):
        // ModelStore and ChatController must reference the SAME store
        // instances that get injected into the views.
        let settings = SettingsStore()
        let connectionManager = ConnectionManager()
        let conversationStore = ConversationStore(connectionManager: connectionManager)
        let statsStore = StatsStore()
        _settings = StateObject(wrappedValue: settings)
        _connectionManager = StateObject(wrappedValue: connectionManager)
        _conversationStore = StateObject(wrappedValue: conversationStore)
        _statsStore = StateObject(wrappedValue: statsStore)
        _modelStore = StateObject(wrappedValue: ModelStore(connectionManager: connectionManager))
        _chatController = StateObject(wrappedValue: ChatController(conversationStore: conversationStore,
                                                                   statsStore: statsStore,
                                                                   connectionManager: connectionManager))
        _askNexStore = StateObject(wrappedValue: AskNexRequestStore.shared)
        _systemMonitor = StateObject(wrappedValue: SystemMonitor(connectionManager: connectionManager))
        _keepAwakeStore = StateObject(wrappedValue: KeepAwakeStore(connectionManager: connectionManager))
        _fileStore = StateObject(wrappedValue: FileStore(connectionManager: connectionManager))
        _agentStore = StateObject(wrappedValue: AgentStore(connectionManager: connectionManager))
    }

    var body: some Scene {
        WindowGroup {
            RootView(pendingLink: $pendingLink)
                .environmentObject(settings)
                .environmentObject(connectionManager)
                .environmentObject(conversationStore)
                .environmentObject(statsStore)
                .environmentObject(modelStore)
                .environmentObject(chatController)
                .environmentObject(askNexStore)
                .environmentObject(systemMonitor)
                .environmentObject(keepAwakeStore)
                .environmentObject(fileStore)
                .environmentObject(agentStore)
                .preferredColorScheme(settings.themePreference.colorScheme)
                .onAppear {
                    ActivityLog.shared.log("app launched (Nex AI Hub)", level: "app")
                    connectionManager.start()
                    Task {
                        await connectionManager.probe()
                        await conversationStore.sync()
                    }
                    conversationStore.load()
                }
                .onOpenURL { url in
                    handlePairURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    ActivityLog.shared.log("scene phase -> \(String(describing: phase))", level: "app")
                    chatController.isForeground = (phase == .active)
                    if phase == .active {
                        Task {
                            await connectionManager.probe()
                            await conversationStore.sync()
                        }
                    }
                }
        }
    }

    /// `nexai://pair?name=...&port=...&token=...&hosts=a,b` printed by the bridge.
    private func handlePairURL(_ url: URL) {
        guard url.scheme == "nexai", url.host == "pair",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else { return }
        // M17 link: nexai://pair?url=<address>&pin=<pin> — prefill manual
        // connect instead of typing anything.
        if let urlString = items.first(where: { $0.name == "url" })?.value,
           !urlString.isEmpty {
            let pin = items.first(where: { $0.name == "pin" })?.value ?? ""
            ActivityLog.shared.log("pair link received: \(urlString) (pin: \(pin.isEmpty ? "no" : "yes"))", level: "app")
            if let link = PairLink.parse(urlString: urlString, pin: pin) {
                pendingLink = link
            }
            return
        }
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
