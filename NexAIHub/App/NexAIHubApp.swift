import SwiftUI

@main
struct NexAIHubApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var stores = AppStores()
    /// A `nexai://pair?url=&pin=` link waiting for the connect screen.
    @State private var pendingLink: PairLink?
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(pendingLink: $pendingLink)
                .nexStores(stores)
                .onAppear {
                    ActivityLog.shared.log("app launched (NexCore \(Versioning.appVersionBuild))")
                    stores.connection.start()
                    Task { await stores.connection.probe() }
                }
                .onOpenURL { pendingLink = stores.handle($0) }
                .onChange(of: scenePhase) { _, phase in
                    stores.chat.isForeground = phase == .active
                    if phase == .active {
                        stores.settingsSync.soon()
                        Task {
                            await stores.connection.probe()
                            await stores.laptop.refreshAll()
                        }
                    }
                    if phase == .background {
                        stores.writeWidgetSnapshot()
                        stores.remember()
                    }
                }
        }
    }
}

/// Every store, created once around one shared connection.
@MainActor
final class AppStores: ObservableObject {
    let settings: SettingsStore
    let connection: ConnectionManager
    let services: ServiceStore
    let system: SystemMonitor
    let commands: CommandStore
    let speed: ModelSpeedStore
    let speedTest: SpeedTestStore
    let keepAwake: KeepAwakeStore
    let laptop: LaptopStore
    let model: ModelStore
    let terminal: TerminalStore
    let chat: ChatStore
    let events: EventsStore
    let disk: DiskStore
    let projects: ProjectStore
    let sharing: SharingStore
    let settingsSync: SettingsSync
    let toaster = Toaster()

    init() {
        let settings = SettingsStore()
        let connection = ConnectionManager()
        self.settings = settings
        self.connection = connection
        services = ServiceStore(connectionManager: connection)
        system = SystemMonitor(connectionManager: connection)
        commands = CommandStore(connectionManager: connection)
        speed = ModelSpeedStore(connectionManager: connection)
        speedTest = SpeedTestStore(connectionManager: connection)
        keepAwake = KeepAwakeStore(connectionManager: connection)
        laptop = LaptopStore(connectionManager: connection)
        model = ModelStore(connectionManager: connection)
        terminal = TerminalStore(connectionManager: connection)
        chat = ChatStore(connectionManager: connection)
        events = EventsStore(connectionManager: connection, settings: settings)
        disk = DiskStore(connectionManager: connection)
        projects = ProjectStore(connectionManager: connection)
        sharing = SharingStore(connectionManager: connection)
        settingsSync = SettingsSync(settings: settings, chat: chat, connection: connection)
        if !connection.connections.isEmpty, let seen = LastSeen.read() {
            services.restore(seen)
            system.restore(seen)
            commands.restore(seen)
            speed.restore(seen)
            laptop.restore(seen)
        }
        disk.onDone = { [toaster] text, failed in toaster.show(text, failed: failed) }
        disk.onMoved = { [toaster, disk] text, step in
            toaster.show(text) { Task { do { try await disk.takeBack(step) } catch { toaster.show(error) } } }
        }
    }

    /// Called when the app leaves the screen: keep what is shown, and use
    /// little memory so that iOS has less reason to close the app.
    func remember() {
        LastSeen(services: services.services, sample: system.latest,
                 history: Array(system.history.suffix(900)), commands: commands.commands,
                 speed: speed.latest, speeds: speed.history, stack: laptop.stack,
                 timeline: laptop.timeline, usage: laptop.usage, checks: laptop.checks,
                 status: laptop.status, updates: laptop.updates).write()
        AnswerStore.shared.flush()
        chat.saveDrafts()
        ReplyCache.clear()
        CodeColors.clear()
        URLCache.shared.removeAllCachedResponses()
    }

    /// The home-screen widget shows whatever was written last.
    func writeWidgetSnapshot() {
        guard let sample = system.latest else { return }
        let model = services.services.first { $0.id == "basalt" }
        WidgetSnapshot.write(modelState: model.map { $0.state ?? ($0.running ? "running" : "stopped") },
                             modelName: model?.details?.model,
                             genTps: speed.latest?.tgTps ?? speedTest.state?.latest?.genTps,
                             ramAvailableMb: sample.ramAvailableMb,
                             batteryPercent: sample.battery?.percent,
                             onAc: sample.battery?.onAc)
    }

    /// Handles `nexai://pair` links. A link with a PIN opens the connect
    /// screen; one with a token (another device's QR code) pairs at once.
    /// A file is one that another app's share menu sent here.
    func handle(_ url: URL) -> PairLink? {
        if url.isFileURL {
            do { try sharing.take(url) } catch { toaster.show(error) }
            return nil
        }
        guard url.scheme == "nexai", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        if let address = value("url"), value("token") == nil {
            return PairLink.parse(urlString: address, pin: value("pin") ?? "")
        }
        guard let invite = DeviceInvite(url: url) else { return nil }
        connection.addConnection(name: invite.name, endpoints: invite.endpoints,
                                 token: invite.token)
        toaster.show("Connected to \(invite.name)")
        Task { await connection.probe() }
        return nil
    }
}

extension View {
    @MainActor
    func nexStores(_ stores: AppStores) -> some View {
        environmentObject(stores.settings)
            .environmentObject(stores.connection)
            .environmentObject(stores.services)
            .environmentObject(stores.system)
            .environmentObject(stores.commands)
            .environmentObject(stores.speed)
            .environmentObject(stores.speedTest)
            .environmentObject(stores.keepAwake)
            .environmentObject(stores.laptop)
            .environmentObject(stores.model)
            .environmentObject(stores.terminal)
            .environmentObject(stores.chat)
            .environmentObject(stores.events)
            .environmentObject(stores.disk)
            .environmentObject(stores.projects)
            .environmentObject(stores.sharing)
            .environmentObject(stores.toaster)
    }
}
