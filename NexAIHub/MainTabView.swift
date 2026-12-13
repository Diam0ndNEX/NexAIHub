import SwiftUI

// MARK: - Tabs

enum AppTab: String, CaseIterable, Identifiable {
    case chats, models, dashboard, files, settings
    var id: String { rawValue }
}

/// Main shell: five tabs (sidebar-adaptable on iPad) + connection badge.
struct MainTabView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @State private var tab: AppTab = .chats
    @State private var showConnections = false

    var body: some View {
        TabView(selection: $tab) {
            ChatsPlaceholderView()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.text.bubble.right") }
                .tag(AppTab.chats)
            ModelsPlaceholderView()
                .tabItem { Label("Models", systemImage: "cpu") }
                .tag(AppTab.models)
            DashboardPlaceholderView()
                .tabItem { Label("Dashboard", systemImage: "gauge.with.dots.needle.67percent") }
                .tag(AppTab.dashboard)
            FilesPlaceholderView()
                .tabItem { Label("Files", systemImage: "folder") }
                .tag(AppTab.files)
            SettingsRootView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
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

struct ChatsPlaceholderView: View {
    var body: some View {
        MilestonePlaceholder(systemImage: "bubble.left.and.text.bubble.right",
                             title: "No chats yet",
                             message: "Streaming chat with your laptop arrives in M4.")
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

struct FilesPlaceholderView: View {
    var body: some View {
        MilestonePlaceholder(systemImage: "folder",
                             title: "No files yet",
                             message: "The file browser arrives in M7.")
    }
}