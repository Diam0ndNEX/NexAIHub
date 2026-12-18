import SwiftUI

// MARK: - File type icons

/// SF Symbol + tint per entry type (DESIGN.md section 6 "Files"):
/// swift -> `swift`, py -> `chevron.left.forwardslash.chevron.right`,
/// md -> `doc.richtext`, images -> `photo`, folder -> `folder.fill` accent.
enum FileTypeIcon {
    static func symbol(for entry: FileEntry) -> String {
        if entry.dir { return "folder.fill" }
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "swift": return "swift"
        case "py": return "chevron.left.forwardslash.chevron.right"
        case "js", "ts", "jsx", "tsx": return "curlybraces"
        case "json", "yaml", "yml", "xml", "html", "css": return "curlybraces"
        case "md", "markdown": return "doc.richtext"
        case "png", "jpg", "jpeg", "gif", "heic", "webp": return "photo"
        case "sh", "bat", "ps1": return "terminal"
        case "txt": return "doc.text"
        default: return "doc"
        }
    }
    
    static func tint(for entry: FileEntry) -> Color {
        if entry.dir { return Theme.accent }
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "md", "markdown": return Theme.info
        case "png", "jpg", "jpeg", "gif", "heic", "webp": return Theme.warning
        default: return Theme.accentCyan
        }
    }
}

// MARK: - FilesView

/// Files tab (M7, TASK.md + DESIGN.md "Files"): root menu, breadcrumbs,
/// folder listing with in-folder search and type icons, push navigation
/// to FileViewerView. State lives in FileStore.
struct FilesView: View {
    @EnvironmentObject private var fileStore: FileStore
    @EnvironmentObject private var chatController: ChatController
    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var router: AppRouter
    @Environment(\.horizontalSizeClass) private var sizeClass
    
    @State private var searchText = ""
    @State private var showConnections = false
    /// Quick open sheet (M16 A4, code mode only, ⌘P).
    @State private var showQuickOpen = false
    
    var body: some View {
        NavigationStack {
            Group {
                if fileStore.codeMode {
                    // M16 A1: code mode inside Files (tree + editor).
                    CodePaneView()
                } else if fileStore.roots.isEmpty, !fileStore.isLoading {
                    noRootsState
                } else if fileStore.error != nil, fileStore.entries.isEmpty,
                          !fileStore.isLoading {
                    errorState
                } else {
                    folderScreen
                }
            }
            .background(AppBackground())
            .navigationTitle(fileStore.codeMode ? "Code" : "Files")
            .toolbar {
                if fileStore.codeMode {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            Haptics.tap()
                            showQuickOpen = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("Quick open file")
                        .keyboardShortcut("p", modifiers: .command)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    codeModeToggle
                }
                ToolbarItem(placement: .primaryAction) {
                    rootMenu
                }
                ToolbarItem(placement: .automatic) {
                    ConnectionBadge { showConnections = true }
                }
            }
            .navigationDestination(item: $fileStore.pushToken) { token in
                FileViewerView(entry: token.entry)
            }
            .sheet(isPresented: $showConnections) {
                ConnectionsSheet()
            }
            .sheet(isPresented: $showQuickOpen) {
                QuickOpenView()
            }
        }
        .task {
            if fileStore.roots.isEmpty {
                await fileStore.refreshRoots()
            }
        }
        // iPad sidebar: the Code entry and the Files entry switch the
        // mode. On iPhone router.tab never becomes .code (no such tab),
        // so the toolbar toggle is the only way in.
        .onChange(of: router.tab) { _, newValue in
            switch newValue {
            case .code:
                if !fileStore.codeMode {
                    Task { await fileStore.enterCodeMode() }
                }
            case .files:
                if fileStore.codeMode {
                    fileStore.exitCodeMode()
                }
            default:
                break
            }
        }
    }
    
    // MARK: - Code mode toggle
    
    /// Toolbar toggle between the folder screen and code mode. On iPad
    /// it also moves the sidebar entry, so both stay in sync.
    private var codeModeToggle: some View {
        Button {
            Haptics.tap()
            if fileStore.codeMode {
                fileStore.exitCodeMode()
                if sizeClass == .regular { router.tab = .files }
            } else {
                Task { await fileStore.enterCodeMode() }
                if sizeClass == .regular { router.tab = .code }
            }
        } label: {
            Image(systemName: fileStore.codeMode
                  ? "folder"
                  : "chevron.left.forward.slash")
        }
        .accessibilityLabel(fileStore.codeMode ? "Folder view" : "Code view")
    }
    
    // MARK: - Folder screen
    
    private var folderScreen: some View {
        VStack(spacing: 0) {
            BreadcrumbBar()
            Group {
                if fileStore.isLoading, fileStore.entries.isEmpty {
                    ShimmerRowsView(count: 6)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, Spacing.md)
                } else if visibleEntries.isEmpty {
                    emptyFolderState
                } else {
                    entryList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .searchable(text: $searchText,
                    placement: .navigationBarDrawer(displayMode: .always))
    }
    
    /// Search-filtered, folders-first listing of the current folder.
    private var visibleEntries: [FileEntry] {
        let filtered = searchText.isEmpty
            ? fileStore.entries
            : fileStore.entries.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
            }
        return filtered.sorted { lhs, rhs in
            if lhs.dir != rhs.dir { return lhs.dir }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
    
    private var entryList: some View {
        List(visibleEntries) { entry in
            // M8: files are draggable onto the chat pane; the
            // payload is a JSON FileDragItem (see FileDragItem.swift).
            Group {
                if entry.dir {
                    fileRowButton(entry)
                } else {
                    fileRowButton(entry)
                        .draggable(dragPayload(for: entry))
                }
            }
            .contextMenu { fileRowMenu(for: entry) }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable {
            await fileStore.refresh()
        }
    }
    
    private var rootMenu: some View {
        Menu {
            ForEach(fileStore.roots) { root in
                Button {
                    fileStore.selectRoot(root)
                } label: {
                    Label(root.writable ? root.name : "\(root.name) (read-only)",
                          systemImage: "folder")
                }
            }
            Divider()
            Button {
                Haptics.tap()
                Task { await fileStore.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        } label: {
            Image(systemName: "folder.badge.gearshape")
        }
        .accessibilityLabel("File root")
    }
    
    // MARK: - States
    
    private var noRootsState: some View {
        EmptyStateView(systemImage: "folder",
                       title: "No file roots",
                       message: "Start the bridge on your laptop, then refresh.",
                       actionTitle: "Refresh",
                       action: { Task { await fileStore.refreshRoots() } })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    private var errorState: some View {
        EmptyStateView(systemImage: "exclamationmark.triangle",
                       title: "Something went wrong",
                       message: fileStore.error ?? "Unknown error",
                       actionTitle: "Retry",
                       action: { Task { await fileStore.refresh() } })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    private var emptyFolderState: some View {
        EmptyStateView(systemImage: "folder",
                       title: searchText.isEmpty ? "Empty folder" : "No results",
                       message: searchText.isEmpty
                           ? "This folder has no files."
                           : "Nothing matches \"\(searchText)\" in this folder.",
                       actionTitle: fileStore.error == nil ? nil : "Retry",
                       action: fileStore.error == nil ? nil : {
                           Task { await fileStore.listCurrent() }
                       })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileRowButton(_ entry: FileEntry) -> some View {
        Button {
            fileStore.open(entry)
        } label: {
            FileRowView(entry: entry)
        }
        .buttonStyle(.plain)
    }

    private func dragPayload(for entry: FileEntry) -> String {
        guard let root = fileStore.selectedRoot else { return entry.name }
        return FileDragItem(root: root.name,
                            path: fileStore.path(of: entry),
                            name: entry.name).payload
    }

    @ViewBuilder
    private func fileRowMenu(for entry: FileEntry) -> some View {
        Button {
            fileStore.open(entry)
        } label: {
            Label("Open", systemImage: "doc.text")
        }
        if !entry.dir {
            Button {
                askAbout(entry)
            } label: {
                Label("Ask about this file", systemImage: "sparkles")
            }
            Button {
                attachToChat(entry)
            } label: {
                Label("Attach to chat", systemImage: "paperclip")
            }
        }
    }

    /// "Ask about this file" from a list row: new chat with the file
    /// attached, then switch to the Chats tab (same flow as the viewer).
    private func askAbout(_ entry: FileEntry) {
        Haptics.tap()
        guard let root = fileStore.selectedRoot else { return }
        let path = fileStore.path(of: entry)
        Task { @MainActor in
            guard let text = await fileStore.readText(root: root.name, path: path),
                  !text.isEmpty else { return }
            let attachment = Attachment(id: UUID(), kind: .text, name: entry.name,
                                        text: text, imageFile: nil)
            let conversation = conversationStore.newConversation(model: modelStore.loadedKey)
            chatController.setDraft("Tell me about \(entry.name).", for: conversation.id)
            chatController.stageAttachment(attachment)
            router.tab = .chats
            router.openConversationRequest = conversation.id
        }
    }

    /// "Attach to chat" from a list row: stages the attachment and
    /// switches to the Chats tab (consumed when the chat is opened).
    private func attachToChat(_ entry: FileEntry) {
        Haptics.tap()
        guard let root = fileStore.selectedRoot else { return }
        let path = fileStore.path(of: entry)
        Task { @MainActor in
            guard let text = await fileStore.readText(root: root.name, path: path),
                  !text.isEmpty else { return }
            chatController.stageAttachment(Attachment(id: UUID(), kind: .text,
                                                      name: entry.name, text: text,
                                                      imageFile: nil))
            router.tab = .chats
        }
    }
}

// MARK: - BreadcrumbBar

/// Tappable breadcrumb path (root first); the last component is current.
private struct BreadcrumbBar: View {
    @EnvironmentObject private var fileStore: FileStore
    
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(fileStore.breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        fileStore.navigate(toComponent: index)
                    } label: {
                        Text(crumb)
                            .font(.subheadline.weight(
                                index == fileStore.breadcrumbs.count - 1
                                    ? .semibold : .regular))
                            .foregroundStyle(
                                index == fileStore.breadcrumbs.count - 1
                                    ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Go to \(crumb)")
                }
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xs)
        }
    }

}

// MARK: - FileRowView

/// Folder / file row: type icon, name, size and relative modified date.
struct FileRowView: View {
    let entry: FileEntry
    
    var body: some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: FileTypeIcon.symbol(for: entry))
                .font(.title3)
                .foregroundStyle(FileTypeIcon.tint(for: entry))
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Spacing.xs)
            if !entry.dir {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .hoverEffect(.highlight)
    }
    
    private var subtitle: String {
        var parts: [String] = []
        if entry.dir {
            parts.append("Folder")
        } else if let size = entry.size {
            parts.append(ModelRowView.formatBytes(size))
        }
        if let modified = entry.modified {
            parts.append(Conversation.relativeTime(
                Date(timeIntervalSince1970: modified)))
        }
        return parts.joined(separator: " \u{00B7} ")
    }
}