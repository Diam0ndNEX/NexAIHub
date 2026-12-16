import SwiftUI

// MARK: - Tabs

enum AppTab: String, CaseIterable, Identifiable {
    case chats, models, dashboard, files, settings
    var id: String { rawValue }
}

/// Main shell: five tabs (sidebar-adaptable on iPad) + connection badge.
/// Tab selection lives in AppRouter so other tabs can switch it
/// (Files -> "Ask about this file" opens a chat).
struct MainTabView: View {
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        TabView(selection: $router.tab) {
            ChatsView()
                .tabItem {
                    Label("Chats", systemImage: "bubble.left.and.text.bubble.right")
                        .keyboardShortcut("1", modifiers: .command)
                }
                .tag(AppTab.chats)
            ModelsView()
                .tabItem {
                    Label("Models", systemImage: "cpu")
                        .keyboardShortcut("2", modifiers: .command)
                }
                .tag(AppTab.models)
            DashboardView()
                .tabItem {
                    Label("Dashboard", systemImage: "gauge.with.dots.needle.67percent")
                        .keyboardShortcut("3", modifiers: .command)
                }
                .tag(AppTab.dashboard)
            FilesView()
                .tabItem {
                    Label("Files", systemImage: "folder")
                        .keyboardShortcut("4", modifiers: .command)
                }
                .tag(AppTab.files)
            SettingsRootView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                        .keyboardShortcut(",", modifiers: .command)
                }
                .tag(AppTab.settings)
        }
        .tabViewStyle(.sidebarAdaptable)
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