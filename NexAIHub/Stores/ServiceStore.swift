import Foundation
import Combine

// MARK: - ServiceStore

/// M19 Services screen state: polls /v1/services while visible and
/// performs start/stop/restart. A 409 shared-port conflict (Basalt vs
/// llama-server) is surfaced as `conflict` so the UI can offer
/// "stop the other one first" (stop_conflicts retry).
@MainActor
final class ServiceStore: ObservableObject {
    @Published private(set) var services: [ServiceInfo] = []
    @Published private(set) var configError: String?
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    /// Set when a start hit a port conflict; the view shows the alert.
    @Published var conflict: ServiceConflict?
    /// What this phone is doing right now: service -> start, stop, restart.
    /// Every service on its own, so one restart never blocks another.
    @Published private(set) var busy: [String: String] = [:]
    /// Why the last action on a service did not work.
    @Published private(set) var failures: [String: String] = [:]
    /// When the list last came from the laptop.
    @Published private(set) var updatedAt: Date?
    private var loading: Task<Void, Never>?

    /// What a 409 told us: which services hold the port, and which one
    /// we were trying to start.
    struct ServiceConflict: Identifiable, Hashable {
        var targetID: String
        var targetName: String
        var port: Int?
        var others: [ServiceConflictRef]
        var message: String?
        var id: String { targetID }
    }

    private let connectionManager: ConnectionManager
    private var pollTask: Task<Void, Never>?
    private var consumerCount = 0

    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }

    func restore(_ seen: LastSeen) {
        services = seen.services
        updatedAt = seen.saved
    }

    /// The state to show. While this phone waits for an action that comes
    /// first, the list can be a few seconds old.
    func state(of service: ServiceInfo) -> String {
        switch busy[service.id] {
        case "start": "starting"
        case "stop": "stopping"
        case "restart": "restarting"
        default: service.state ?? (service.running ? "ready" : "stopped")
        }
    }

    /// Also when another device or the laptop itself is working on it.
    func isBusy(_ service: ServiceInfo) -> Bool {
        busy[service.id] != nil || ["stopping", "restarting"].contains(service.state)
    }

    func failure(of id: String) -> String { failures[id] ?? error ?? "That did not work" }

    // MARK: - Consumer lifecycle (same pattern as SystemMonitor)

    func addConsumer() {
        consumerCount += 1
        if consumerCount == 1 { startPolling() }
    }

    func removeConsumer() {
        consumerCount = max(0, consumerCount - 1)
        if consumerCount == 0 { stopPolling() }
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await self.refresh()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Actions

    /// The request runs on its own: closing a screen stops the waiting, not
    /// the request. It used to be cancelled each time a service was opened,
    /// and the next screen then said "cancelled".
    func refresh() async {
        if let loading { return await loading.value }
        // Cleared by the task itself: whoever waits for it finds it gone.
        let task = Task {
            await load()
            loading = nil
        }
        loading = task
        await task.value
    }

    /// One that started after this call.
    private func refreshAgain() async {
        while let loading { await loading.value }
        await refresh()
    }

    private func load() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let response = try await client.services()
            services = response.services
            configError = response.configError
            updatedAt = Date()
            error = nil
        } catch {
            guard !error.isCancelled else { return }
            connectionManager.note(error)
            self.error = error.localizedDescription
        }
    }

    /// Start/stop/restart. Returns true on success; conflict details are
    /// published in `conflict` (the view shows the alert and can retry
    /// with stopConflicts: true).
    @discardableResult
    func perform(id: String, action: String,
                 stopConflicts: Bool = false) async -> Bool {
        guard busy[id] == nil else { return false }
        failures[id] = nil
        guard let client = connectionManager.client else {
            failures[id] = BridgeError.offline.localizedDescription
            return false
        }
        busy[id] = action
        defer { busy[id] = nil }
        do {
            let result = try await client.serviceAction(id: id, action: action,
                                                        stopConflicts: stopConflicts)
            if stopConflicts || action != "start" { conflict = nil }
            if result.ok == false {
                failures[id] = result.message ?? result.service?.note ?? result.note
                    ?? (action == "stop" ? "It is still running." : "It did not come up. Look at its log.")
            }
            // The answer already says how the service is now.
            if let fresh = result.service, let index = services.firstIndex(where: { $0.id == id }) {
                services[index] = fresh
            }
            if id == "bridge" && action == "restart" {
                // The bridge starts itself again, which takes a few seconds.
                // Asking right away would only show "can't reach it".
                try? await Task.sleep(nanoseconds: 6_000_000_000)
            }
            await refreshAgain()
            return result.ok ?? true
        } catch BridgeError.serviceConflict(let payload) {
            let name = services.first(where: { $0.id == id })?.name ?? id
            conflict = ServiceConflict(targetID: id, targetName: name, port: payload.port,
                                       others: payload.conflicts ?? [], message: payload.message)
            return false
        } catch {
            connectionManager.note(error)
            failures[id] = error.localizedDescription
            await refreshAgain()
            return false
        }
    }

    func clearConflict() {
        conflict = nil
    }
}