import SwiftUI

// MARK: - ChatsView

/// Conversation list: search, date sections, new chat, context menu with
/// pin / rename / delete (+ undo), swipe pin / delete, pull-to-refresh.
///
/// Layout (M8, DESIGN.md section 4): iPad gets a NavigationSplitView with
/// the list and the chat side by side; iPhone keeps the classic stack and
/// NavigationLink pushes ChatView. The selection is per-window @State, so
/// multiple windows each keep their own open chat.
struct ChatsView: View {
    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var chatController: ChatController
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var renaming: Conversation?
    @State private var renameText = ""
    @State private var deletedForUndo: Conversation?
    @State private var showUndo = false
    @State private var selectedConversation: UUID?
    @State private var exportItem: ExportedChat?
    @State private var searchPresented = false

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                splitBody
            } else {
                stackBody
            }
        }
        .task { await modelStore.refresh() }
        .onChange(of: router.openConversationRequest) { _, value in
            // "Ask about this file" from the Files tab lands here.
            guard let value else { return }
            selectedConversation = value
            router.openConversationRequest = nil
        }
        .alert("Rename chat", isPresented: renameBinding) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let renaming { conversationStore.rename(id: renaming.id, title: renameText) }
                renaming = nil
            }
        } message: {
            Text("Give this chat a recognisable title.")
        }
        .sheet(item: $exportItem) { item in
            ExportShareView(item: item)
                .presentationDetents([.height(160)])
        }
    }

    // MARK: - Layouts (M8)

    /// iPad: conversation list | chat, side by side.
    private var splitBody: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailPane
        }
        .navigationSplitViewStyle(.balanced)
    }

    /// iPhone: classic stack; rows push ChatView.
    private var stackBody: some View {
        NavigationStack {
            sidebar
                .navigationDestination(item: $selectedConversation) { id in
                    ChatView(conversationID: id,
                             openConversation: { selectedConversation = $0 })
                }
        }
    }

    /// Shared sidebar: empty state or the list, with search, toolbar and
    /// the undo banner.
    private var sidebar: some View {
        Group {
            if conversationStore.visibleConversations.isEmpty {
                emptyState
            } else {
                conversationList
            }
        }
        .background(AppBackground())
        .navigationTitle("Chats")
        .searchable(text: $conversationStore.searchText,
                    isPresented: $searchPresented,
                    placement: .navigationBarDrawer(displayMode: .always))
        .toolbar { chatsToolbar }
        .overlay(alignment: .bottom) { undoBanner }
    }

    /// Split-view detail: the selected chat, or a placeholder that can
    /// start a new one.
    @ViewBuilder
    private var detailPane: some View {
        if let selectedID = selectedConversation,
           conversationStore.conversation(id: selectedID) != nil {
            ChatView(conversationID: selectedID,
                     openConversation: { selectedConversation = $0 })
        } else {
            EmptyStateView(
                systemImage: "bubble.left.and.text.bubble.right",
                title: "Select a chat",
                message: "Pick a conversation, or start a new one.",
                actionTitle: "New chat",
                action: newChat)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppBackground())
        }
    }

    @ToolbarContentBuilder
    private var chatsToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) { ConnectionBadge() }
        ToolbarItem(placement: .primaryAction) {
            Button(action: newChat) {
                Image(systemName: "square.and.pencil")
            }
            .keyboardShortcut("n", modifiers: .command)
            .accessibilityLabel("New chat")
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                Haptics.tap()
                searchPresented = true
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .keyboardShortcut("k", modifiers: .command)
            .accessibilityLabel("Search chats")
        }
    }

    // MARK: - List

    private var conversationList: some View {
        List {
            ForEach(ConversationSections.build(from: conversationStore.filteredConversations())) { section in
                Section {
                    ForEach(section.items) { conversation in
                        chatRow(conversation)
                            .contextMenu {
                                Button {
                                    conversationStore.togglePin(id: conversation.id)
                                } label: {
                                    Label(conversation.pinned ? "Unpin" : "Pin",
                                          systemImage: conversation.pinned ? "pin.slash" : "pin")
                                }
                                Button {
                                    renameText = conversation.title
                                    renaming = conversation
                                } label: {
                                    Label("Rename", systemImage: "text.cursor")
                                }
                                Button {
                                    Haptics.tap()
                                    exportItem = ExportedChat(conversation: conversation)
                                } label: {
                                    Label("Export", systemImage: "square.and.arrow.up")
                                }
                                Button(role: .destructive) {
                                    deleteWithUndo(conversation)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            // M8: swipe pin (leading) and delete (trailing).
                            .swipeActions(edge: .leading) {
                                Button {
                                    Haptics.tap()
                                    conversationStore.togglePin(id: conversation.id)
                                } label: {
                                    Label(conversation.pinned ? "Unpin" : "Pin",
                                          systemImage: conversation.pinned ? "pin.slash" : "pin")
                                }
                                .tint(Theme.accentCyan)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteWithUndo(conversation)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    Text(section.title)
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable {
            await modelStore.refresh()
            await conversationStore.sync()
            conversationStore.load()
        }
    }

    /// One row. In the split view a tap drives the selection (detail pane);
    /// in the stack it pushes ChatView.
    @ViewBuilder
    private func chatRow(_ conversation: Conversation) -> some View {
        let row = ConversationRowView(conversation: conversation,
                                      modelName: modelName(for: conversation))
        if horizontalSizeClass == .regular {
            row
                .contentShape(Rectangle())
                .onTapGesture {
                    Haptics.selection()
                    selectedConversation = conversation.id
                }
        } else {
            NavigationLink {
                ChatView(conversationID: conversation.id,
                         openConversation: { selectedConversation = $0 })
            } label: {
                row
            }
        }
    }

    private var emptyState: some View {
        EmptyStateView(
            systemImage: "bubble.left.and.text.bubble.right",
            title: conversationStore.searchText.isEmpty ? "No chats yet" : "No results",
            message: conversationStore.searchText.isEmpty
                ? "Ask your laptop anything — chats stream over the bridge."
                : "Nothing matches the current search.",
            actionTitle: conversationStore.searchText.isEmpty ? "New chat" : nil,
            action: conversationStore.searchText.isEmpty ? newChat : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var undoBanner: some View {
        if showUndo, let deleted = deletedForUndo {
            HStack(spacing: Spacing.sm) {
                Text("Chat deleted")
                    .font(.subheadline)
                Spacer()
                Button("Undo") {
                    Haptics.success()
                    conversationStore.undoDelete(id: deleted.id)
                    showUndo = false
                    deletedForUndo = nil
                }
                .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: Radii.button, style: .continuous))
            .padding(.horizontal, Spacing.lg)
            .padding(.bottom, Spacing.md)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - Actions

    private func newChat() {
        Haptics.tap()
        let conversation = conversationStore.newConversation(
            model: settings.defaultModelKey ?? modelStore.loadedKey,
            presetID: settings.defaultPreset)
        selectedConversation = conversation.id
    }

    private func deleteWithUndo(_ conversation: Conversation) {
        Haptics.tap()
        conversationStore.delete(id: conversation.id)
        deletedForUndo = conversation
        withAnimation { showUndo = true }
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation { showUndo = false }
            }
        }
    }

    private func modelName(for conversation: Conversation) -> String? {
        conversation.model ?? modelStore.loadedKey
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { renaming != nil },
                set: { if !$0 { renaming = nil } })
    }
}

// MARK: - ConversationRowView

/// List row: title, last-message preview, relative date, model pill,
/// pin marker and a streaming indicator. M8: hover highlight + combined
/// accessibility element.
struct ConversationRowView: View {
    let conversation: Conversation
    var modelName: String? = nil

    var body: some View {
        HStack(spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if conversation.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.accent)
                    }
                    Text(conversation.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if conversation.isStreamingChat {
                        StreamingDotView()
                    }
                }
                Text(conversation.lastMessagePreview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: Spacing.xs)
            VStack(alignment: .trailing, spacing: 4) {
                Text(Conversation.relativeTime(conversation.updatedAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if let modelName, !modelName.isEmpty {
                    PillBadge(text: shortModelName(modelName))
                }
            }
        }
        .padding(.vertical, 2)
        .hoverEffect(.highlight)
        .accessibilityElement(children: .combine)
    }

    private func shortModelName(_ key: String) -> String {
        guard let last = key.split(separator: "/").last else { return key }
        let name = String(last)
        return name.count > 18 ? String(name.prefix(16)) + "…" : name
    }
}

/// Pulsing accent dot shown while a chat is generating.
struct StreamingDotView: View {
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(Theme.accentCyan)
            .frame(width: 7, height: 7)
            .opacity(pulse ? 1.0 : 0.3)
            .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true),
                       value: pulse)
            .onAppear { pulse = true }
            .accessibilityLabel("Generating")
    }
}