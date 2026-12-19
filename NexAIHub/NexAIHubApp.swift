import SwiftUI

@main
struct NexAIHubApp: App {
    @StateObject private var settings: SettingsStore
    @StateObject private var connectionManager: ConnectionManager
    @StateObject private var statsStore: StatsStore
    @StateObject private var askNexStore: AskNexRequestStore
    @StateObject private var systemMonitor: SystemMonitor
    @StateObject private var keepAwakeStore: KeepAwakeStore
    @StateObject private var serviceStore: ServiceStore
    @StateObject private var commandStore: CommandStore
    @StateObject private var modelSpeedStore: ModelSpeedStore
    @StateObject private var emergencyChat: EmergencyChatController
    /// M20: the live laptop events stream (service/battery/schedule
    /// alerts). Observes the connection manager's link state itself.
    @StateObject private var eventsStore: EventsStore
    /// M21 phase 3: speed test + slowdown watch.
    @StateObject private var speedTestStore: SpeedTestStore
    /// M17: a `nexai://pair?url=&pin=` link waiting for manual connect.
    @State private var pendingLink: PairLink?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Shared objects as local constants first (SWIFT_PITFALLS #3):
        // every store must reference the SAME ConnectionManager instance
        // that gets injected into the views.
        let settings = SettingsStore()
        let connectionManager = ConnectionManager()
        let statsStore = StatsStore()
        _settings = StateObject(wrappedValue: settings)
        _connectionManager = StateObject(wrappedValue: connectionManager)
        _statsStore = StateObject(wrappedValue: statsStore)
        _askNexStore = StateObject(wrappedValue: AskNexRequestStore.shared)
        _systemMonitor = StateObject(wrappedValue: SystemMonitor(connectionManager: connectionManager))
        _keepAwakeStore = StateObject(wrappedValue: KeepAwakeStore(connectionManager: connectionManager))
        _serviceStore = StateObject(wrappedValue: ServiceStore(connectionManager: connectionManager))
        _commandStore = StateObject(wrappedValue: CommandStore(connectionManager: connectionManager))
        _modelSpeedStore = StateObject(wrappedValue: ModelSpeedStore(connectionManager: connectionManager))
        _speedTestStore = StateObject(wrappedValue: SpeedTestStore(connectionManager: connectionManager))
        _emergencyChat = StateObject(wrappedValue: EmergencyChatController(connectionManager: connectionManager,
                                                                          statsStore: statsStore))
        _eventsStore = StateObject(wrappedValue: EventsStore(connectionManager: connectionManager,
                                                             settings: settings))
    }

    var body: some Scene {
        WindowGroup {
            RootView(pendingLink: $pendingLink)
                .environmentObject(settings)
                .environmentObject(connectionManager)
                .environmentObject(statsStore)
                .environmentObject(askNexStore)
                .environmentObject(systemMonitor)
                .environmentObject(keepAwakeStore)
                .environmentObject(serviceStore)
                .environmentObject(commandStore)
                .environmentObject(modelSpeedStore)
                .environmentObject(speedTestStore)
                .environmentObject(emergencyChat)
                .environmentObject(eventsStore)
                .preferredColorScheme(settings.themePreference.colorScheme)
                .onAppear {
                    ActivityLog.shared.log("app launched (Nex AI \(Versioning.appVersionBuild))",
                                           level: "app")
                    connectionManager.start()
                    Task { await connectionManager.probe() }
                    // M21 phase 3 item 9: give the home-screen widget
                    // the latest numbers shortly after launch (the
                    // stores need a moment to load) and again whenever
                    // the app goes to the background.
                    Task {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        writeWidgetSnapshot()
                    }
                }
                .onOpenURL { url in
                    handlePairURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    ActivityLog.shared.log("scene phase -> \(String(describing: phase))", level: "app")
                    emergencyChat.isForeground = (phase == .active)
                    if phase == .active {
                        Task { await connectionManager.probe() }
                    }
                    if phase == .background {
                        writeWidgetSnapshot()
                    }
                }
        }
    }

    /// M21 phase 3 item 9: write the widget snapshot (model state +
    /// latest speed, RAM available, battery) to the shared App Group
    /// container. The widget renders whatever it finds here and says
    /// when it is stale.
    private func writeWidgetSnapshot() {
        let basalt = serviceStore.services.first { $0.id == "basalt" }
        let modelState: String?
        if let basalt {
            modelState = basalt.state
                ?? (basalt.running ? "running" : "stopped")
        } else {
            modelState = nil
        }
        let sample = systemMonitor.latest
        WidgetSnapshot.write(modelState: modelState,
                             modelName: basalt?.details?.model,
                             genTps: speedTestStore.state?.latest?.genTps,
                             ramAvailableMb: sample?.ramAvailableMb,
                             batteryPercent: sample?.battery?.percent,
                             onAc: sample?.battery?.onAc)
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