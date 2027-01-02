import SwiftUI
import UserNotifications

/// Connect screen until a laptop is paired, then the app. Sheets that any
/// screen can open live here.
struct RootView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var terminal: TerminalStore
    @StateObject private var router = AppRouter()
    @Binding var pendingLink: PairLink?

    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false

    var body: some View {
        Group {
            if connection.connections.isEmpty {
                ConnectView(prefill: pendingLink, onDone: nil)
                    .id(pendingLink?.id ?? "")
            } else {
                AppShell()
                    // The accent is a plain value, so recolour by rebuilding.
                    .id(settings.accentPreset)
                    .sheet(item: $pendingLink) { link in
                        ConnectView(prefill: link) { pendingLink = nil }
                            .modifier(SheetLook())
                    }
            }
        }
        .modifier(ToastOverlay())
        .sheet(isPresented: $router.showSettings) {
            SettingsView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showPalette) {
            CommandPalette().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showSpeedTest) {
            SpeedTestView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showProcesses) {
            ProcessesView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showLaptopFiles) {
            FilesView().modifier(SheetLook()).presentationSizing(.page)
        }
        .sheet(isPresented: $router.showKeeps) {
            KeepsSheet().modifier(SheetLook()).presentationSizing(.page)
        }
        .sheet(isPresented: $router.showProjects) {
            ProjectsView().modifier(SheetLook()).presentationSizing(.page)
        }
        .sheet(item: $router.inside) { start in
            InsideView(path: start.page.map { [$0] } ?? []).modifier(SheetLook()).presentationSizing(.page)
        }
        .fullScreenCover(isPresented: $router.showScreen) {
            LaptopScreenView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showAutomations) {
            AutomationsView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showLogSearch) {
            LogSearchView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showCheckup) {
            CheckupView().modifier(SheetLook())
        }
        .overlay {
            if settings.appLock && !unlocked { LockScreen { unlocked = true } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { unlocked = false }
        }
        .onAppear {
            UNUserNotificationCenter.current().delegate = NotificationTaps.shared
            NotificationTaps.shared.openTerminal = { id in
                terminal.selectedID = id
                router.tab = .run
                router.terminalDraft = ""
            }
        }
        .environmentObject(router)
        .tint(settings.accentPreset.color)
        .preferredColorScheme(settings.themePreference.colorScheme)
    }
}

/// Sheets don't inherit the overlay or the chosen appearance.
struct SheetLook: ViewModifier {
    @EnvironmentObject private var settings: SettingsStore

    func body(content: Content) -> some View {
        content
            .modifier(ToastOverlay())
            .tint(settings.accentPreset.color)
            .preferredColorScheme(settings.themePreference.colorScheme)
    }
}

private struct LockScreen: View {
    let onUnlock: () -> Void

    var body: some View {
        VStack(spacing: Spacing.md) {
            Image(systemName: "lock.fill")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text("NexCore is locked").font(NexFont.heading)
            Button("Unlock", action: unlock)
                .buttonStyle(.nexPrimary)
                .frame(maxWidth: 220)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .nexCanvas()
        .task { unlock() }
    }

    private func unlock() {
        Task {
            if await BiometricGate.authenticate("Open NexCore") { onUnlock() }
        }
    }
}

/// Five tabs: a bar on iPhone, a sidebar on iPad.
struct AppShell: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var settings: SettingsStore
    @AppStorage("changelog.lastSeenVersion") private var lastSeenVersion = ""
    @State private var showNews = false
    /// iOS brings these back after it closed the app in the background.
    @SceneStorage("tab") private var savedTab = ""

    var body: some View {
        TabView(selection: $router.tab) {
            Tab(AppTab.home.title, systemImage: AppTab.home.systemImage, value: AppTab.home) {
                HomeView()
            }
            Tab(AppTab.control.title, systemImage: AppTab.control.systemImage, value: AppTab.control) {
                ControlView()
            }
            Tab(AppTab.monitor.title, systemImage: AppTab.monitor.systemImage, value: AppTab.monitor) {
                MonitorView()
            }
            Tab(AppTab.run.title, systemImage: AppTab.run.systemImage, value: AppTab.run) {
                RunView()
            }
            Tab(AppTab.chat.title, systemImage: AppTab.chat.systemImage, value: AppTab.chat) {
                ChatListView()
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .background { shortcuts }
        .modifier(AskNexHandoff())
        .modifier(QuickActionHandler())
        .onChange(of: router.tab) { _, tab in savedTab = tab.rawValue }
        .onAppear {
            if let tab = AppTab(rawValue: savedTab), AskNexRequestStore.shared.pending == nil {
                router.tab = tab
            }
            guard let latest = Changelog.latest, latest.version != lastSeenVersion else { return }
            lastSeenVersion = latest.version
            showNews = true
        }
        .sheet(isPresented: $showNews) {
            NavigationStack {
                ChangelogView(entries: Array(Changelog.entries().prefix(1)))
            }
            .modifier(SheetLook())
        }
    }

    /// Hardware keyboard: ⌘1–5 tabs, ⌘K search, ⌘, settings.
    private var shortcuts: some View {
        ZStack {
            ForEach(Array(AppTab.allCases.enumerated()), id: \.element) { index, tab in
                Button(tab.title) { router.tab = tab }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Button("Search") { router.showPalette = true }
                .keyboardShortcut("k", modifiers: .command)
            Button("Settings") { router.openSettings() }
                .keyboardShortcut(",", modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}

/// "Ask NexCore" from Shortcuts opens a new chat with the prompt.
private struct AskNexHandoff: ViewModifier {
    @ObservedObject private var request = AskNexRequestStore.shared
    @EnvironmentObject private var router: AppRouter

    func body(content: Content) -> some View {
        content.onChange(of: request.pending?.id, initial: true) { _, id in
            if id != nil { router.tab = .chat }
        }
    }
}

/// Search and settings, on every main screen.
struct RootToolbar: ViewModifier {
    @EnvironmentObject private var router: AppRouter

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { router.showPalette = true } label: {
                    Label("Search", systemImage: "magnifyingglass")
                }
                Button { router.openSettings() } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
    }
}
