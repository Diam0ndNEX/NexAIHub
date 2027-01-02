import Foundation

/// What is going on with the laptop's files. Work goes on when the screen
/// that started it is closed.
@MainActor
final class DiskStore: ObservableObject {
    struct Carried: Equatable {
        var paths: [String]
        var moving: Bool
    }

    @Published private(set) var places: DiskPlaces?
    @Published private(set) var problem: String?
    /// Copying, moving, deleting and zipping; not searches.
    @Published private(set) var works: [DiskWork] = []
    @Published private(set) var uploading: String?
    /// Chosen with Copy or Move, waiting for a folder to put it in.
    @Published var carried: Carried?
    /// Counts up when something changed, so that open folders look again.
    @Published private(set) var version = 0

    @Published var sort: DiskSort { didSet { defaults.set(sort.rawValue, forKey: "disk.sort") } }
    @Published var reversed: Bool { didSet { defaults.set(reversed, forKey: "disk.reversed") } }
    @Published var foldersFirst: Bool { didSet { defaults.set(foldersFirst, forKey: "disk.foldersFirst") } }
    @Published var showHidden: Bool { didSet { defaults.set(showHidden, forKey: "disk.hidden") } }
    @Published private(set) var favourites: [String] { didSet { defaults.set(favourites, forKey: "disk.favourites") } }
    @Published private(set) var recent: [String] { didSet { defaults.set(recent, forKey: "disk.recent") } }

    var onDone: ((String, Bool) -> Void)?
    /// After moving or renaming: what was done, and the step that undoes it.
    var onMoved: ((String, String) -> Void)?
    private let connection: ConnectionManager
    private let defaults: UserDefaults
    private var unlocked = Date.distantPast

    init(connectionManager: ConnectionManager, defaults: UserDefaults = .standard) {
        connection = connectionManager
        self.defaults = defaults
        sort = defaults.string(forKey: "disk.sort").flatMap(DiskSort.init) ?? .name
        reversed = defaults.bool(forKey: "disk.reversed")
        foldersFirst = defaults.object(forKey: "disk.foldersFirst") as? Bool ?? true
        showHidden = defaults.bool(forKey: "disk.hidden")
        favourites = defaults.stringArray(forKey: "disk.favourites") ?? []
        recent = defaults.stringArray(forKey: "disk.recent") ?? []
    }

    // MARK: Looking

    func loadPlaces() async {
        do {
            places = try await connection.call { try await $0.diskPlaces() }
            problem = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            problem = "Nex Bridge on the laptop is older than 5.2. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { problem = error.localizedDescription }
        }
    }

    func list(_ path: String) async throws -> DiskListing {
        let found = try await connection.call { try await $0.diskList(path) }
        recent = Array(([found.path] + recent.filter { $0 != found.path }).prefix(12))
        return found
    }

    func shown(_ listing: DiskListing?, filter: String) -> [DiskItem] {
        var items = listing?.entries ?? []
        if !showHidden { items.removeAll { $0.hidden == true } }
        if !filter.isEmpty { items.removeAll { !$0.name.localizedStandardContains(filter) } }
        return DiskSort.sorted(items, by: sort, reversed: reversed, foldersFirst: foldersFirst)
    }

    func toggleFavourite(_ path: String) {
        if let index = favourites.firstIndex(of: path) { favourites.remove(at: index) } else { favourites.append(path) }
    }

    func forgetRecent() { recent = [] }

    /// Passwords and keys: Face ID first, then five minutes of rest.
    func allow(_ item: DiskItem) async -> Bool {
        guard item.secret == true, Date().timeIntervalSince(unlocked) > 300 else { return true }
        guard await BiometricGate.allow("Open \(item.name), which may hold passwords") else { return false }
        unlocked = Date()
        return true
    }

    func changed() { version += 1 }

    // MARK: Changing

    func make(_ name: String, in folder: String, file: Bool) async throws -> DiskInfo {
        let made = try await connection.call { try await $0.diskMake(DiskMake(folder: folder, name: name, file: file)) }
        changed()
        return made
    }

    func rename(_ path: String, to name: String) async throws {
        let new = try await connection.call { try await $0.diskRename(DiskRename(path: path, name: name)) }
        if let index = favourites.firstIndex(of: path) { favourites[index] = new.path }
        recent.removeAll { $0 == path }
        changed()
        if let step = await newestStep() { onMoved?("It is called \(name) now", step) }
    }

    private func newestStep() async -> String? {
        (try? await connection.client?.undoSteps())?.first?.id
    }

    func upload(_ files: [(url: URL, name: String)], to folder: String) async throws {
        defer {
            uploading = nil
            changed()
        }
        for file in files {
            uploading = file.name
            let opened = file.url.startAccessingSecurityScopedResource()
            defer { if opened { file.url.stopAccessingSecurityScopedResource() } }
            _ = try await connection.call { try await $0.diskUpload(file.url, name: file.name, to: folder) }
        }
    }

    /// Starts something long and follows it to its end.
    func start(_ request: DiskWorkRequest) async throws {
        let first = try await connection.call { try await $0.diskStart(request) }
        works.append(first)
        Task { await follow(first) }
    }

    private func follow(_ first: DiskWork) async {
        var work = first
        var misses = 0
        while work.working, misses < 60 {
            try? await Task.sleep(nanoseconds: 400_000_000)
            do {
                work = try await connection.call { try await $0.diskWork(first.id) }
                misses = 0
                if let index = works.firstIndex(where: { $0.id == first.id }) { works[index] = work }
            } catch BridgeError.server(let code, _) where code == "not_found" {
                // The bridge was restarted, and the work ended with it.
                misses = 60
            } catch {
                misses += 1
            }
        }
        works.removeAll { $0.id == first.id }
        changed()
        if work.working {
            onDone?("\(work.title): the connection was lost, so look whether it is complete.", true)
        } else if first.action == "move", work.state == "done", let step = await newestStep() {
            onMoved?(work.message, step)
        } else {
            onDone?(work.message, work.state == "failed")
        }
    }

    func takeBack(_ step: String) async throws {
        try await start(DiskWorkRequest(action: "undo", paths: [], step: step))
    }

    func stop(_ work: DiskWork) {
        Task { try? await connection.call { try await $0.diskStop(work.id) } }
    }

    func putDown(in folder: String) async throws {
        guard let carried else { return }
        try await start(DiskWorkRequest(action: carried.moving ? "move" : "copy", paths: carried.paths, to: folder))
        self.carried = nil
    }

    /// Searching and measuring: the one who looks gets the steps, and when
    /// nobody looks any more it ends.
    func look(_ request: DiskWorkRequest, step: @escaping (DiskWork) -> Void) async throws {
        var work = try await connection.call { try await $0.diskStart(request) }
        do {
            step(work)
            while work.working {
                try await Task.sleep(nanoseconds: 400_000_000)
                work = try await connection.call { try await $0.diskWork(work.id) }
                step(work)
            }
        } catch {
            stop(work)
            throw error
        }
    }
}
