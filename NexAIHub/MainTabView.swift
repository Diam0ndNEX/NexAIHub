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
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var router: AppRouter
    @State private var showConnections = false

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
        .sheet(isPresented: $showConnections) {
            ConnectionsSheet()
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

// MARK: - Placeholder tabs (real screens arrive in M4-M7)

private struct MilestonePlaceholder: View {
    let systemImage: String
    let title: String
    let message: String

    @State private var showConnections = false

    var body: some View {
        NavigationStack {
            EmptyStateView(systemImage: systemImage, title: title, message: message)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AppBackground())
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ConnectionBadge { showConnections = true }
            }
        }
        .sheet(isPresented: $showConnections) {
            ConnectionsSheet()
        }
    }
}

struct ModelsPlaceholderView: View {
    var body: some View {
        MilestonePlaceholder(systemImage: "cpu",
                             title: "No models yet",
                             message: "Model management arrives in M6.")
    }
}

struct DashboardPlaceholderView: View {
    var body: some View {
        MilestonePlaceholder(systemImage: "gauge.with.dots.needle.67percent",
                             title: "No stats yet",
                             message: "Live system stats arrive in M6.")
    }
}