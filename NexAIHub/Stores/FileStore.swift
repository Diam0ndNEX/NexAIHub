import Foundation
import Combine

// MARK: - PushToken

/// One push of the viewer onto the Files stack. The fresh `id` per open
/// makes `.navigationDestination(item:)` fire again even when the same
/// file is re-opened after a pop (A1).
struct PushToken: Identifiable, Hashable {
    let id = UUID()
    let entry: FileEntry
}

// MARK: - FileStore

/// Files tab state (M7, TASK.md): roots from /v1/files/roots, folder
/// navigation (root + relative path), listings, file reads and
/// conflict-checked writes. Navigation lives in the store so the root list,
/// breadcrumbs and the viewer all stay in sync.
@MainActor
final class FileStore: ObservableObject {
    @Published private(set) var roots: [FileRoot] = []
    @Published private(set) var selectedRoot: FileRoot?
    /// "" = root itself, else "/"-separated relative path.
    @Published private(set) var currentPath = ""
    @Published private(set) var entries: [FileEntry] = []
    @Published private(set) var isLoading = false
    @Published var error: String?
    
    /// File currently open in the viewer (nil = root/folder listing).
    @Published var openFile: FileEntry?
    /// Drives the folder-screen push (`.navigationDestination(item:)`).
    /// A fresh token per open so re-opening the same file after a pop
    /// pushes again. Code mode on iPad keeps this nil so the tree can
    /// show the editor in the split's detail pane instead (A1).
    @Published var pushToken: PushToken?
    @Published var fileContent = ""
    @Published var fileLanguage: String?
    @Published var fileModified: Double?
    @Published var fileTruncated = false
    @Published var isLoadingFile = false
    /// Viewer-local read failure (e.g. a binary file -> HTTP 415).
    @Published var readError: String?
    
    /// Root-relative path of `openFile`, captured when the file opens.
    /// The folder screen prefixes `currentPath` while the code tree
    /// works from the root (A4), so reads/writes use this captured
    /// path instead of recomputing it from navigation state.
    private var openFilePath: String?
    
    private let connectionManager: ConnectionManager
    
    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }
    
    // MARK: - Roots
    
    func refreshRoots() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.errorDescription
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let response = try await client.filesRoots()
            roots = response.roots
            error = nil
            // Restore selection by name, else pick the first root.
            if let selected = selectedRoot,
               let restored = roots.first(where: { $0.name == selected.name }) {
                selectedRoot = restored
            } else {
                selectedRoot = roots.first
            }
            currentPath = ""
            if selectedRoot != nil {
                await listCurrent()
            }
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
    
    // MARK: - Navigation
    
    func selectRoot(_ root: FileRoot) {
        Haptics.tap()
        selectedRoot = root
        currentPath = ""
        openFile = nil
        openFilePath = nil
        pushToken = nil
        treeCache = [:]
        treeExpanded = []
        error = nil
        Task {
            await listCurrent()
            await refreshGit()
        }
    }
    
    /// Breadcrumb component: index 0 = the root itself.
    func navigate(toComponent index: Int) {
        guard index >= 0 else { return }
        let components = currentPathComponents
        currentPath = index == 0 ? ""
            : components[0..<index].joined(separator: "/")
        openFile = nil
        openFilePath = nil
        pushToken = nil
        Task { await listCurrent() }
    }
    
    func enterFolder(_ entry: FileEntry) {
        Haptics.tap()
        currentPath = currentPath.isEmpty ? entry.name
            : currentPath + "/" + entry.name
        Task { await listCurrent() }
    }
    
    func open(_ entry: FileEntry) {
        guard !entry.dir else {
            enterFolder(entry)
            return
        }
        Haptics.tap()
        let rel = path(of: entry)
        openFile = entry
        openFilePath = rel
        rememberOpened(rel)
        pushToken = PushToken(entry: entry)
        Task { await readFile() }
    }
    
    func closeFile() {
        openFile = nil
        openFilePath = nil
        pushToken = nil
        fileContent = ""
        fileLanguage = nil
        fileModified = nil
        fileTruncated = false
        readError = nil
    }
    
    // MARK: - Listing
    
    private var currentPathComponents: [String] {
        currentPath.isEmpty ? [] : currentPath.split(separator: "/").map(String.init)
    }
    
    /// Breadcrumb labels (root name first), for the breadcrumb bar.
    var breadcrumbs: [String] {
        guard let root = selectedRoot else { return [] }
        return [root.name] + currentPathComponents
    }
    
    /// Full relative path of the entry with `name` in the current folder.
    func path(of entry: FileEntry) -> String {
        currentPath.isEmpty ? entry.name : currentPath + "/" + entry.name
    }
    
    /// Re-lists the current folder (pull-to-refresh / toolbar refresh);
    /// falls back to a full roots refresh when no root is selected.
    func refresh() async {
        if selectedRoot != nil {
            await listCurrent()
        } else {
            await refreshRoots()
        }
    }
    
    func listCurrent() async {
        guard let root = selectedRoot,
              let client = connectionManager.client else {
            error = BridgeError.offline.errorDescription
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let response = try await client.filesList(root: root.name, path: currentPath)
            entries = response.entries
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
    
    // MARK: - File read / write
    
    func readFile() async {
        guard let root = selectedRoot, let file = openFile,
              let client = connectionManager.client else { return }
        isLoadingFile = true
        defer { isLoadingFile = false }
        var failure: String?
        do {
            let response = try await client.fileRead(root: root.name,
                                                     path: openFilePath
                                                        ?? path(of: file))
            fileContent = response.content
            fileLanguage = response.language
            fileModified = response.modified
            fileTruncated = response.truncated ?? false
            readError = nil
        } catch let bridgeError as BridgeError {
            // Viewer-local: the folder screen behind it keeps its own state.
            failure = bridgeError.errorDescription
        } catch {
            failure = error.localizedDescription
        }
        readError = failure
    }
    
    // MARK: - Code mode (M16 A1)
    
    /// Code mode inside Files (user decision 2026-12-18): file tree +
    /// editor instead of the folder screen. Not a tab of its own - on
    /// iPhone a sixth tab would hide under "More".
    @Published var codeMode = false
    
    /// Directories expanded in the code tree; key = root-relative dir
    /// path ("" = the root itself).
    @Published private(set) var treeExpanded: Set<String> = []
    
    /// Lazy per-directory listings, filled on first expand.
    @Published private(set) var treeCache: [String: [FileEntry]] = [:]
    
    /// Editor buffers keyed by `bufferKey(root:path:)`; a nil entry means
    /// "untouched" and the viewer falls back to the disk content.
    @Published private(set) var buffers: [String: String] = [:]
    
    /// Buffer keys whose text differs from the content at first edit -
    /// the unsaved markers in the tree.
    @Published private(set) var dirtyBuffers: Set<String> = []
    
    /// Disk content per buffer key, captured on the first edit; the
    /// dirty comparison baseline.
    private var bufferOriginals: [String: String] = [:]
    
    /// "rootName/relPath" - one key per openable file across the roots.
    static func bufferKey(root: String, path: String) -> String {
        path.isEmpty ? root : root + "/" + path
    }
    
    func bufferKey(for entry: FileEntry) -> String {
        Self.bufferKey(root: selectedRoot?.name ?? "",
                       path: openFilePath ?? path(of: entry))
    }
    
    func isDirty(_ key: String) -> Bool {
        guard let current = buffers[key],
              let original = bufferOriginals[key] else { return false }
        return current != original
    }
    
    /// Records an edit. The first write for a key captures the disk
    /// content as the dirty baseline (the viewer only edits the open
    /// file, so `fileContent` is that file's content at that moment).
    func setBuffer(_ text: String, key: String) {
        if bufferOriginals[key] == nil {
            bufferOriginals[key] = fileContent
        }
        buffers[key] = text
        if text == bufferOriginals[key] {
            dirtyBuffers.remove(key)
        } else {
            dirtyBuffers.insert(key)
        }
    }
    
    /// A successful save makes the new content the baseline.
    func markSaved(_ key: String, content: String) {
        bufferOriginals[key] = content
        buffers[key] = content
        dirtyBuffers.remove(key)
    }
    
    func treeChildren(_ dir: String) -> [FileEntry] {
        treeCache[dir] ?? []
    }
    
    @discardableResult
    func loadTreeDir(_ dir: String) async -> [FileEntry] {
        guard let root = selectedRoot,
              let client = connectionManager.client else { return [] }
        do {
            let response = try await client.filesList(root: root.name, path: dir)
            treeCache[dir] = response.entries
            return response.entries
        } catch {
            treeCache[dir] = []
            return []
        }
    }
    
    func toggleTreeDir(_ dir: String) {
        Haptics.tap()
        if treeExpanded.contains(dir) {
            treeExpanded.remove(dir)
        } else {
            treeExpanded.insert(dir)
            if treeCache[dir] == nil {
                Task { await loadTreeDir(dir) }
            }
        }
    }
    
    /// Enters code mode: loads the roots if needed and the tree root,
    /// with the root itself expanded.
    func enterCodeMode() async {
        codeMode = true
        if selectedRoot == nil {
            await refreshRoots()
        }
        if selectedRoot != nil {
            treeExpanded.insert("")
            if treeCache[""] == nil {
                await loadTreeDir("")
            }
            await refreshGit()
            await reopenLastFile()
        }
    }
    
    func exitCodeMode() {
        codeMode = false
    }

    // MARK: - Git status (M16 A3, read-only)

    /// Branch of the selected root's repo; nil when not a repo.
    @Published private(set) var gitBranch: String?

    /// Root-relative path -> porcelain status letter ("M", "A", "D",
    /// "??" ...); drives the tree badges in code mode.
    @Published private(set) var gitEntries: [String: String] = [:]

    func refreshGit() async {
        guard let root = selectedRoot,
              let client = connectionManager.client else {
            gitBranch = nil
            gitEntries = [:]
            return
        }
        do {
            let response = try await client.gitStatus(root: root.name)
            guard response.repo else {
                gitBranch = nil
                gitEntries = [:]
                return
            }
            gitBranch = response.branch
            var map: [String: String] = [:]
            for entry in response.entries ?? [] {
                map[entry.path] = entry.status
            }
            gitEntries = map
        } catch {
            gitBranch = nil
            gitEntries = [:]
        }
    }
    
    /// Unified diff of the open file against HEAD (M16 A3); nil when
    /// offline, not a repo, or the route fails.
    func gitDiffText(for entry: FileEntry) async -> String? {
        guard let root = selectedRoot,
              let client = connectionManager.client else { return nil }
        do {
            let response = try await client.gitDiff(root: root.name,
                                                    path: openFilePath
                                                        ?? path(of: entry))
            return response.repo ? (response.diff ?? "") : nil
        } catch {
            return nil
        }
    }

    /// Tree selection on iPad: opens the file for editing WITHOUT the
    /// full-screen push (the split view shows it in the detail pane).
    /// `dir` is the entry's root-relative parent folder ("" = root);
    /// the code tree works from the root, never `currentPath` (A4).
    func openCodeFile(_ entry: FileEntry, in dir: String = "") {
        guard !entry.dir else { return }
        Haptics.tap()
        openFile = entry
        let rel = dir.isEmpty ? entry.name : dir + "/" + entry.name
        openFilePath = rel
        rememberOpened(rel)
        pushToken = nil
        readError = nil
        Task { await readFile() }
    }
    
    // MARK: - Quick open / last file (M16 A4)
    
    /// UserDefaults key holding the last opened file of a root.
    nonisolated static func lastOpenedKey(root: String) -> String {
        "nexaihub.lastOpenedFile.\(root)"
    }
    
    private func rememberOpened(_ relPath: String) {
        guard let root = selectedRoot, !relPath.isEmpty else { return }
        UserDefaults.standard.set(relPath,
                                  forKey: Self.lastOpenedKey(root: root.name))
    }
    
    /// Reopens the last file of the selected root when entering code
    /// mode (A4): expands its parent folders and opens it when it
    /// still exists; a stale path is dropped silently. Skipped when a
    /// file is already open.
    private func reopenLastFile() async {
        guard let root = selectedRoot, openFile == nil else { return }
        let key = Self.lastOpenedKey(root: root.name)
        guard let rel = UserDefaults.standard.string(forKey: key),
              !rel.isEmpty else { return }
        let components = rel.split(separator: "/").map(String.init)
        guard let name = components.last else { return }
        var dir = ""
        for component in components.dropLast() {
            dir = dir.isEmpty ? component : dir + "/" + component
            treeExpanded.insert(dir)
            _ = await loadTreeDir(dir)
        }
        let entries = await loadTreeDir(dir)
        guard let entry = entries.first(where: { $0.name == name && !$0.dir })
        else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        openCodeFile(entry, in: dir)
    }
    
    /// Quick-open search results for the selected root (empty on error).
    func searchFiles(_ query: String) async -> [FileSearchHit] {
        guard let root = selectedRoot,
              let client = connectionManager.client else { return [] }
        do {
            let response = try await client.fileSearch(root: root.name,
                                                       query: query)
            return response.results
        } catch {
            return []
        }
    }
    
    /// Opens a quick-open hit: expands its parent folders in the tree
    /// and opens the file in the editor (A4).
    func openSearchHit(_ hit: FileSearchHit) {
        let parts = hit.path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return }
        Task {
            var dir = ""
            for component in parts.dropLast() {
                dir = dir.isEmpty ? component : dir + "/" + component
                treeExpanded.insert(dir)
                if treeCache[dir] == nil {
                    await loadTreeDir(dir)
                }
            }
            openCodeFile(FileEntry(name: name, dir: false, size: hit.size,
                                   modified: hit.modified), in: dir)
        }
    }
    
    /// Reads a file by root + relative path without touching the viewer
    /// state (drag & drop onto chats and row context menus, M8).
    /// Nil when offline or unreadable.
    func readText(root: String, path: String) async -> String? {
        guard let client = connectionManager.client else { return nil }
        do {
            let response = try await client.fileRead(root: root, path: path)
            return response.content
        } catch {
            return nil
        }
    }
    
    /// Result of a write attempt (M16 A2): saved, the disk moved on
    /// first (409 -> conflict prompt in the viewer), or a plain failure.
    enum FileWriteResult: Equatable {
        case saved
        case conflict
        case failed(String)
    }

    /// Maps a write error to a result. Pure so the 409 conflict path is
    /// unit-testable without a bridge.
    static func mapWriteError(_ error: Error) -> FileWriteResult {
        if case BridgeError.server(let code, _) = error, code == "conflict" {
            return .conflict
        }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription, !description.isEmpty {
            return .failed(description)
        }
        return .failed(error.localizedDescription)
    }

    /// Drops the editing buffer for a file (conflict "Reload from disk"
    /// in A2): the viewer falls back to freshly-read disk content.
    func discardBuffer(for entry: FileEntry) {
        let key = bufferKey(for: entry)
        buffers[key] = nil
        bufferOriginals[key] = nil
        dirtyBuffers.remove(key)
    }

    /// Saves the edited content. `expectedModified` gives the conflict
    /// check (409 -> `.conflict`); `force` overwrites regardless.
    func write(_ content: String, expectedModified: Double?,
               force: Bool = false) async -> FileWriteResult {
        guard let root = selectedRoot, let file = openFile,
              let client = connectionManager.client else {
            return .failed("No file selected")
        }
        do {
            let response = try await client.fileWrite(FileWriteRequest(
                root: root.name,
                path: openFilePath ?? path(of: file),
                content: content,
                expectedModified: expectedModified, force: force))
            if response.ok {
                fileModified = response.modified
                fileContent = content
                markSaved(bufferKey(for: file), content: content)
                error = nil
                await listCurrent()
                await refreshGit()
                return .saved
            }
            return .conflict
        } catch {
            let result = Self.mapWriteError(error)
            if case .failed(let message) = result {
                self.error = message
            }
            return result
        }
    }
}