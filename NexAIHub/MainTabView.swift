import SwiftUI

// MARK: - Tabs

/// M19: Nex AI is the laptop's control panel. M21: Overview is the
/// new first tab (one glance at everything + quick actions);
/// Services, Stats, Commands, Terminal and the emergency chat are the
/// other tabs. The old chats/models/dashboard/files/code/agent tabs
/// are gone (their bridge routes are gone too).
enum AppTab: String, CaseIterable, Identifiable {
    case overview, services, stats, commands, terminal, chat, settings
    var id: String { rawValue }
}

/// Main shell: seven tabs (sidebar-adaptable on iPad) + connection badge.
struct MainTabView: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var askNex: AskNexRequestStore
    @EnvironmentObject private var emergencyChat: EmergencyChatController
    @EnvironmentObject private var serviceStore: ServiceStore
    @EnvironmentObject private var commandStore: CommandStore
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// Post-update changelog: shown once on first launch after an update.
    @AppStorage("changelog.lastSeenVersion") private var lastSeenVersion = ""
    @State private var showChangelog = false

    var body: some View {
        TabView(selection: $router.tab) {
            OverviewView()
                .tabItem {
                    Label("Overview", systemImage: "square.grid.2x2")
                        .keyboardShortcut("1", modifiers: .command)
                }
                .tag(AppTab.overview)
            ServicesView()
                .tabItem {
                    Label("Services", systemImage: "slider.horizontal.3")
                        .keyboardShortcut("2", modifiers: .command)
                }
                .tag(AppTab.services)
            StatsView()
                .tabItem {
                    Label("Stats", systemImage: "gauge.with.dots.needle.67percent")
                        .keyboardShortcut("3", modifiers: .command)
                }
                .tag(AppTab.stats)
            CommandsView()
                .tabItem {
                    Label("Commands", systemImage: "scroll")
                        .keyboardShortcut("4", modifiers: .command)
                }
                .tag(AppTab.commands)
            TerminalView()
                .tabItem {
                    Label("Terminal", systemImage: "terminal")
                        .keyboardShortcut("5", modifiers: .command)
                }
                .tag(AppTab.terminal)
            EmergencyChatView()
                .tabItem {
                    Label("Chat", systemImage: "bubble.left")
                        .keyboardShortcut("6", modifiers: .command)
                }
                .tag(AppTab.chat)
            SettingsRootView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                        .keyboardShortcut(",", modifiers: .command)
                }
                .tag(AppTab.settings)
        }
        .tabViewStyle(.sidebarAdaptable)
        // "Ask Nex AI" App Intent handoff: the intent now lands on the
        // emergency chat tab (the full chat lives in the Hermes app).
        .onChange(of: askNex.pending?.id) { _, _ in
            guard let request = askNex.pending else { return }
            router.tab = .chat
            emergencyChat.acceptIntent(prompt: request.prompt,
                                       sendNow: request.sendNow)
            askNex.clear()
        }
        // After an update, show the newest changelog entry once.
        .onAppear {
            if let latest = Changelog.latest,
               latest.version != lastSeenVersion {
                lastSeenVersion = latest.version
                showChangelog = true
            }
        }
        .sheet(isPresented: $showChangelog) {
            if let latest = Changelog.latest {
                ChangelogView(entries: [latest],
                              title: "What's new in \(latest.version)")
            }
        }
    }
}

// MARK: - Shared background

/// App-wide gradient background for tab roots (DESIGN.md section 1).
struct AppBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Theme.background(scheme: colorScheme).ignoresSafeArea()
    }
}