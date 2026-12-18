import SwiftUI

// MARK: - CodePaneView (M16 A1)

/// Code mode inside Files (user decision 2026-12-18): a lazy file tree
/// plus the existing FileViewerView editor. NOT a tab of its own - on
/// iPhone a sixth tab would hide under "More", so the mode lives inside
/// the Files tab behind a toolbar toggle.
///
/// - iPhone (compact): the tree is a list; tapping a file pushes the
///   editor through the Files stack's existing destination.
/// - iPad (regular): tree + editor side by side; the tree selects into
///   the detail pane without a push (`FileStore.openCodeFile`), and the
///   Code entry appears in the iPad sidebar (MainTabView).
///
/// Directories load through the files API on first expand and cache
/// (`FileStore.loadTreeDir`); unsaved files carry a dot marker in the
/// tree while their buffers live in the store (A2 adds the diff view).
struct CodePaneView: View {
    @EnvironmentObject private var fileStore: FileStore
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var isRegular: Bool { sizeClass == .regular }

    var body: some View {
        Group {
            if fileStore.roots.isEmpty, !fileStore.isLoading {
                noRootsState
            } else if isRegular {
                HStack(spacing: 0) {
                    treePane
                        .frame(width: 300)
                    Divider()
                    detailPane
                }
            } else {
                treePane
            }
        }
    }

    // MARK: - Tree

    private var treePane: some View {
        VStack(spacing: 0) {
            treeHeader
            treeList
                .modifier(TreeListStyle(isRegular: isRegular))
                .scrollContentBackground(.hidden)
        }
    }

    private var treeList: some View {
        List {
            if fileStore.treeCache[""] == nil {
                ShimmerRowsView(count: 6)
                    .listRowSeparator(.hidden)
            } else {
                treeRows(dir: "", depth: 0)
            }
        }
    }

    private var treeHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(fileStore.selectedRoot?.name ?? "No file root")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            if let branch = fileStore.gitBranch {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityLabel("Branch \(branch)")
            }
            Spacer()
            Button {
                Haptics.tap()
                Task { await refreshTree() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel("Refresh tree")
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
    }

    private func refreshTree() async {
        await fileStore.loadTreeDir("")
        for dir in fileStore.treeExpanded where dir != "" {
            await fileStore.loadTreeDir(dir)
        }
        await fileStore.refreshGit()
    }

    /// Recursive tree rows; directories render their children only while
    /// expanded, and each expand loads lazily on first use.
    @ViewBuilder
    private func treeRows(dir: String, depth: Int) -> some View {
        ForEach(fileStore.treeChildren(dir)) { entry in
            let childPath = dir.isEmpty ? entry.name : dir + "/" + entry.name
            TreeRowView(
                entry: entry,
                depth: depth,
                isExpanded: fileStore.treeExpanded.contains(childPath),
                isDirty: !entry.dir
                    && fileStore.isDirty(FileStore.bufferKey(
                        root: fileStore.selectedRoot?.name ?? "",
                        path: childPath)),
                gitStatus: entry.dir ? nil : fileStore.gitEntries[childPath],
                isSelected: !entry.dir && fileStore.openFile?.id == entry.id,
                onToggle: { fileStore.toggleTreeDir(childPath) },
                onOpen: { openTarget(entry, in: childPath) })
            if entry.dir, fileStore.treeExpanded.contains(childPath) {
                // AnyView breaks the recursive opaque-type chain.
                AnyView(treeRows(dir: childPath, depth: depth + 1))
            }
        }
    }

    /// Opens a tree target. `dir` is the entry's root-relative parent
    /// folder - the code tree works from the root, never `currentPath`
    /// (A4), so the editor reads/writes the right file.
    private func openTarget(_ entry: FileEntry, in dir: String) {
        if isRegular {
            fileStore.openCodeFile(entry, in: dir)
        } else {
            fileStore.open(entry)
        }
    }

    // MARK: - Detail (iPad)

    @ViewBuilder
    private var detailPane: some View {
        if let openFile = fileStore.openFile {
            FileViewerView(entry: openFile)
        } else {
            VStack(spacing: Spacing.sm) {
                Image(systemName: "chevron.left.forward.slash")
                    .font(.largeTitle)
                    .foregroundStyle(.tertiary)
                Text("Select a file to open it here")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var noRootsState: some View {
        EmptyStateView(systemImage: "folder",
                       title: "No file roots",
                       message: "Start the bridge on your laptop, then refresh.",
                       actionTitle: "Refresh",
                       action: { Task { await fileStore.refreshRoots() } })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - TreeListStyle

/// Sidebar list style on iPad, inset grouped on iPhone (a ternary of
/// two different ListStyle types does not type-check).
private struct TreeListStyle: ViewModifier {
    let isRegular: Bool

    func body(content: Content) -> some View {
        if isRegular {
            content.listStyle(.sidebar)
        } else {
            content.listStyle(.insetGrouped)
        }
    }
}

// MARK: - TreeRowView

/// One row of the code tree: folder (expand/collapse) or file (open),
/// with an unsaved-changes dot for dirty buffers.
private struct TreeRowView: View {
    let entry: FileEntry
    let depth: Int
    let isExpanded: Bool
    let isDirty: Bool
    /// Porcelain status letter from /v1/git/status (M16 A3); nil when
    /// the folder is not a git repo or the entry has no status.
    let gitStatus: String?
    let isSelected: Bool
    let onToggle: () -> Void
    let onOpen: () -> Void

    var body: some View {
        Button(action: entry.dir ? onToggle : onOpen) {
            HStack(spacing: 6) {
                Image(systemName: entry.dir
                      ? (isExpanded ? "folder.fill" : "folder")
                      : FileTypeIcon.symbol(for: entry))
                    .foregroundStyle(entry.dir
                        ? Theme.accent
                        : FileTypeIcon.tint(for: entry))
                    .accessibilityHidden(true)
                Text(entry.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let gitStatus = gitStatus {
                    Text(gitStatus)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Self.gitBadgeColor(gitStatus))
                        .accessibilityLabel("Git status: \(gitStatus)")
                }
                if isDirty {
                    Circle()
                        .fill(Theme.warning)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("Unsaved changes")
                }
                if entry.dir {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 3)
            .listRowBackground(isSelected
                               ? Theme.accent.opacity(0.15)
                               : Color.clear)
        }
        .buttonStyle(.plain)
        .padding(.leading, CGFloat(depth) * 14)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.dir
                            ? "\(entry.name), folder\(isExpanded ? ", expanded" : "")"
                            : entry.name)
    }

    static func gitBadgeColor(_ status: String) -> Color {
        if status == "??" { return Theme.success }
        if status == "D" { return Theme.danger }
        if status == "M" { return Theme.warning }
        return Theme.accent
    }
}