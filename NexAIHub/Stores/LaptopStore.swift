import Foundation
import Combine

/// 4.0: starting and stopping everything, the laptop's timeline, usage,
/// the checkup and the small laptop controls.
@MainActor
final class LaptopStore: ObservableObject {
    @Published private(set) var stack: StackState?
    @Published private(set) var timeline: [TimelineEvent] = []
    @Published private(set) var usage: [UsageDay] = []
    @Published private(set) var checks: [CheckItem]?
    @Published private(set) var checking = false
    @Published private(set) var status: StatusInfo?
    @Published private(set) var updates: UpdatesState?
    /// The bridge on the laptop is older than 4.0.
    @Published private(set) var bridgeTooOld = false

    private let connection: ConnectionManager
    private var stackTask: Task<Void, Never>?
    private var updatesTask: Task<Void, Never>?
    private var link: AnyCancellable?

    init(connectionManager: ConnectionManager) {
        connection = connectionManager
        link = connectionManager.$linkState
            .map(\.isConnected)
            .removeDuplicates()
            .sink { [weak self] connected in
                guard connected else { return }
                // The value arrives before it is stored, so load afterwards.
                Task { @MainActor [weak self] in await self?.refreshAll() }
            }
    }

    func restore(_ seen: LastSeen) {
        stack = seen.stack
        timeline = seen.timeline
        usage = seen.usage
        checks = seen.checks
        status = seen.status
        updates = seen.updates
    }

    /// This device was given no more than a look.
    var onlyLooks: Bool { status?.rights == "look" }

    var problems: [CheckItem] {
        (checks ?? []).filter { $0.level != "ok" }
    }

    // MARK: Loading

    func refreshAll() async {
        await refreshStack()
        async let line: Void = refreshTimeline()
        async let used: Void = refreshUsage()
        async let health: Void = refreshChecks()
        async let info: Void = refreshStatus()
        async let versions: Void = refreshUpdates()
        _ = await (line, used, health, info, versions)
    }

    func refreshStack() async {
        do {
            let fresh = try await connection.call { try await $0.stack() }
            stack = fresh
            bridgeTooOld = false
            if fresh.running { follow() }
        } catch BridgeError.server(let code, _) where code == "not_found" {
            bridgeTooOld = true
        } catch {
            // Offline: the page shows that already; keep the last state.
        }
    }

    func refreshTimeline() async {
        if let fresh = try? await connection.call({ try await $0.timeline() }) {
            timeline = fresh.events
        }
    }

    func refreshUsage() async {
        if let fresh = try? await connection.call({ try await $0.usage() }) {
            usage = fresh.days
        }
    }

    func refreshStatus() async {
        if let fresh = try? await connection.call({ try await $0.status() }) {
            status = fresh
        }
    }

    func refreshChecks() async {
        checking = true
        defer { checking = false }
        if let fresh = try? await connection.call({ try await $0.checkup() }) {
            checks = fresh.checks
        }
    }

    func clearTimeline() async throws {
        _ = try await connection.call { try await $0.clearTimeline() }
        timeline = []
    }

    // MARK: Start / stop everything

    func run(_ action: String) async throws {
        stack = try await connection.call { try await $0.stackRun(action) }
        follow()
    }

    func cancelRun() async throws {
        stack = try await connection.call { try await $0.stackCancel() }
    }

    func select(_ ids: [String]) async throws {
        stack = try await connection.call { try await $0.stackSelect(ids) }
    }

    /// Polls while a run is active, then refreshes what it changed.
    private func follow() {
        guard stackTask == nil else { return }
        stackTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if let fresh = try? await self.connection.call(live: true, { try await $0.stack() }) {
                    self.stack = fresh
                    if !fresh.running { break }
                }
            }
            guard let self else { return }
            self.stackTask = nil
            self.stack?.ok == false ? Haptics.error() : Haptics.success()
            await self.refreshTimeline()
            await self.refreshChecks()
        }
    }

    // MARK: Updates

    func refreshUpdates() async {
        guard let fresh = try? await connection.call({ try await $0.updates() }) else { return }
        updates = fresh
        if fresh.checking || fresh.job?.running == true { followUpdates() }
    }

    func checkForUpdates() async throws {
        updates = try await connection.call { try await $0.updatesCheck() }
        followUpdates()
    }

    func install(_ ids: [String]) async throws {
        updates = try await connection.call { try await $0.updatesRun(ids) }
        followUpdates()
    }

    func cancelInstall() async throws {
        updates = try await connection.call { try await $0.updatesCancel() }
    }

    /// Keeps asking until the work is over. The bridge restarts itself at
    /// the end of its own update, so missing answers are expected here.
    private func followUpdates() {
        guard updatesTask == nil else { return }
        let installing = updates?.job?.running == true
        updatesTask = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if let fresh = try? await self.connection.call(live: true, { try await $0.updates() }) {
                    misses = 0
                    self.updates = fresh
                    if !fresh.checking && fresh.job?.running != true { break }
                } else {
                    misses += 1
                    if misses > 120 { break }
                    await self.connection.probe()
                }
            }
            guard let self else { return }
            self.updatesTask = nil
            guard installing else { return }
            self.updates?.job?.ok == true ? Haptics.success() : Haptics.error()
            await self.refreshTimeline()
            await self.refreshChecks()
        }
    }

    // MARK: Laptop controls

    func quick(_ action: String) async throws {
        let result = try await connection.call { try await $0.quick(action) }
        guard result.ok else {
            throw BridgeError.server(code: "quick", message: result.message)
        }
    }

    func clipboard() async throws -> String {
        let result = try await connection.call { try await $0.clipboard() }
        guard result.ok else {
            throw BridgeError.server(code: "clipboard", message: result.message)
        }
        return result.text
    }

    func setClipboard(_ text: String) async throws {
        let result = try await connection.call { try await $0.setClipboard(text) }
        guard result.ok else {
            throw BridgeError.server(code: "clipboard", message: result.message)
        }
    }

    func open(_ address: String) async throws {
        let result = try await connection.call { try await $0.openOnLaptop(address) }
        guard result.ok else { throw BridgeError.server(code: "open", message: result.message) }
    }
}
