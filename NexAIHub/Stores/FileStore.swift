import Foundation
import Combine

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
    @Published var fileContent = ""
    @Published var fileLanguage: String?
    @Published var fileModified: Double?
    @Published var fileTruncated = false
    @Published var isLoadingFile = false
    /// Viewer-local read failure (e.g. a binary file -> HTTP 415).
    @Published var readError: String?
    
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
        error = nil
        Task { await listCurrent() }
    }
    
    /// Breadcrumb component: index 0 = the root itself.
    func navigate(toComponent index: Int) {
        guard index >= 0 else { return }
        let components = currentPathComponents
        currentPath = index == 0 ? ""
            : components[0..<index].joined(separator: "/")
        openFile = nil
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
        openFile = entry
        Task { await readFile() }
    }
    
    func closeFile() {
        openFile = nil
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
                                                     path: path(of: file))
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
    
    /// Saves the edited content. `expectedModified` gives the conflict check
    /// (409 when the file changed on disk). Returns true on success.
    @discardableResult
    func write(_ content: String, expectedModified: Double?) async -> Bool {
        guard let root = selectedRoot, let file = openFile,
              let client = connectionManager.client else { return false }
        do {
            let response = try await client.fileWrite(FileWriteRequest(
                root: root.name, path: path(of: file), content: content,
                expectedModified: expectedModified))
            if response.ok {
                fileModified = response.modified
                fileContent = content
                error = nil
                await listCurrent()
                return true
            }
            return false
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}