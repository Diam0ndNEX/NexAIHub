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
    
    @State private var searchText = ""
    @State private var showConnections = false
    
    var body: some View {
        NavigationStack {
            Group {
                if fileStore.roots.isEmpty, !fileStore.isLoading {
                    noRootsState
                } else if fileStore.error != nil, fileStore.entries.isEmpty,
                          !fileStore.isLoading {
                    errorState
                } else {
                    folderScreen
                }
            }
            .background(AppBackground())
            .navigationTitle("Files")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    rootMenu
                }
                ToolbarItem(placement: .automatic) {
                    ConnectionBadge { showConnections = true }
                }
            }
            .navigationDestination(item: $fileStore.openFile) { entry in
                FileViewerView(entry: entry)
            }
            .sheet(isPresented: $showConnections) {
                ConnectionsSheet()
            }
        }
        .task {
            if fileStore.roots.isEmpty {
                await fileStore.refreshRoots()
            }
        }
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
            Button {
                fileStore.open(entry)
            } label: {
                FileRowView(entry: entry)
            }
            .buttonStyle(.plain)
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