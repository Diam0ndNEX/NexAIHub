import SwiftUI
import UserNotifications

/// Connect screen until a laptop is paired, then the app. Sheets that any
/// screen can open live here.
struct RootView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var sharing: SharingStore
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
                    .sheet(isPresented: $sharing.asking, onDismiss: sharing.dropAll) {
                        SendToLaptopView().modifier(SheetLook()).presentationDetents([.medium, .large])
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
            ProcessesView().modifier(OfflineNote()).modifier(SheetLook())
        }
        .sheet(isPresented: $router.showLaptopFiles) {
            FilesView().modifier(OfflineNote()).modifier(SheetLook()).presentationSizing(.page)
        }
        .sheet(isPresented: $router.showKeeps) {
            KeepsSheet().modifier(OfflineNote()).modifier(SheetLook()).presentationSizing(.page)
        }
        .sheet(isPresented: $router.showProjects) {
            ProjectsView().modifier(OfflineNote()).modifier(SheetLook()).presentationSizing(.page)
        }
        .sheet(item: $router.inside) { start in
            InsideView(path: start.page.map { [$0] } ?? []).modifier(OfflineNote()).modifier(SheetLook()).presentationSizing(.page)
        }
        .fullScreenCover(isPresented: $router.showScreen) {
            LaptopScreenView().modifier(SheetLook())
        }
        .sheet(isPresented: $router.showAutomations) {
            AutomationsView().modifier(OfflineNote()).modifier(SheetLook())
        }
        .sheet(isPresented: $router.showLogSearch) {
            LogSearchView().modifier(OfflineNote()).modifier(SheetLook())
        }
        .sheet(isPresented: $router.showCheckup) {
            CheckupView().modifier(OfflineNote()).modifier(SheetLook())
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
                router.openTerminal()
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

/// Four tabs and the search: a bar on iPhone, a sidebar on iPad.
struct AppShell: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var settings: SettingsStore
    @AppStorage("changelog.lastSeenVersion") private var lastSeenVersion = ""
    @State private var showNews = false
    /// iOS brings these back after it closed the app in the background.
    @SceneStorage("tab") private var savedTab = ""

    var body: some View {
        TabView(selection: $router.tab) {
            Tab(AppTab.now.title, systemImage: AppTab.now.systemImage, value: AppTab.now) {
                NowView()
            }
            Tab(AppTab.chat.title, systemImage: AppTab.chat.systemImage, value: AppTab.chat) {
                ChatListView()
            }
            Tab(AppTab.model.title, systemImage: AppTab.model.systemImage, value: AppTab.model) {
                ModelView()
            }
            Tab(AppTab.laptop.title, systemImage: AppTab.laptop.systemImage, value: AppTab.laptop) {
                LaptopView()
            }
            Tab(AppTab.search.title, systemImage: AppTab.search.systemImage, value: AppTab.search, role: .search) {
                CommandPalette(inTab: true)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tint(Theme.accent)
        .background { shortcuts }
        .modifier(AskNexHandoff())
        .modifier(QuickActionHandler())
        .onChange(of: router.tab) { _, tab in savedTab = tab.rawValue }
        .onAppear {
            if let tab = AppTab(rawValue: savedTab), tab != .search, AskNexRequestStore.shared.pending == nil {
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

    /// Hardware keyboard: ⌘1–4 tabs, ⌘K search, ⌘, settings.
    private var shortcuts: some View {
        ZStack {
            ForEach(Array(AppTab.allCases.filter { $0 != .search }.enumerated()), id: \.element) { index, tab in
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

/// Settings, on every main screen; the search has its own place in the bar.
struct RootToolbar: ViewModifier {
    @EnvironmentObject private var router: AppRouter

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { router.openSettings() } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
    }
}
