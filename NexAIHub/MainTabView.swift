import SwiftUI

// MARK: - Tabs

enum AppTab: String, CaseIterable, Identifiable {
    case chats, models, dashboard, files, code, agent, settings
    var id: String { rawValue }
}

/// Main shell: six tabs (sidebar-adaptable on iPad) + connection badge.
/// Tab selection lives in AppRouter so other tabs can switch it
/// (Files -> "Ask about this file" opens a chat).
///
/// `code` is NOT a tab on iPhone: a sixth/seventh tab would hide under
/// "More", so code mode lives inside Files there (M16 A1). On iPad it
/// gets its own sidebar entry, which FilesView syncs with the mode.
struct MainTabView: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var askNex: AskNexRequestStore
    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var chatController: ChatController
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.horizontalSizeClass) private var sizeClass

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
            if sizeClass == .regular {
                // iPad-only sidebar entry (M16 A1); iPhone reaches code
                // mode through the Files toolbar toggle instead.
                FilesView()
                    .tabItem {
                        Label("Code", systemImage: "chevron.left.forward.slash")
                            .keyboardShortcut("6", modifiers: .command)
                    }
                    .tag(AppTab.code)
            }
            AgentView()
                .tabItem {
                    Label("Agent", systemImage: "sparkles.rectangle.stack")
                        .keyboardShortcut("5", modifiers: .command)
                }
                .tag(AppTab.agent)
            SettingsRootView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                        .keyboardShortcut(",", modifiers: .command)
                }
                .tag(AppTab.settings)
        }
        .tabViewStyle(.sidebarAdaptable)
        // "Ask Nex AI" App Intent handoff (M9). Each window that receives the
        // pending request opens its own chat — with two windows open the
        // intent effectively starts one chat per window.
        .onChange(of: askNex.pending?.id) { _, _ in
            guard let request = askNex.pending else { return }
            let conversation = conversationStore.newConversation(
                model: settings.defaultModelKey ?? modelStore.loadedKey,
                presetID: settings.defaultPreset)
            router.tab = .chats
            router.openConversationRequest = conversation.id
            chatController.setDraft(request.prompt, for: conversation.id)
            if request.sendNow {
                chatController.send(conversation.id,
                                    preset: PresetLibrary.resolve(conversation),
                                    modelKey: modelStore.modelKey(for: conversation.model),
                                    attachments: [])
            }
            askNex.clear()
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