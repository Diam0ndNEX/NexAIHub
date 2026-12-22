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
    /// The service an action is running on (drives per-card spinners).
    @Published private(set) var busyID: String?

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

    func restore(_ seen: LastSeen) { services = seen.services }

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

    func refresh() async {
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
            error = nil
        } catch let err as BridgeError {
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Start/stop/restart. Returns true on success; conflict details are
    /// published in `conflict` (the view shows the alert and can retry
    /// with stopConflicts: true).
    @discardableResult
    func perform(id: String, action: String,
                 stopConflicts: Bool = false) async -> Bool {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return false
        }
        busyID = id
        error = nil
        defer { busyID = nil }
        do {
            let result = try await client.serviceAction(id: id, action: action,
                                                        stopConflicts: stopConflicts)
            if stopConflicts || action != "start" { conflict = nil }
            if let message = result.message, result.ok == false {
                error = message
            }
            if id == "bridge" && action == "restart" {
                // M21 bug 7: the bridge relaunches itself through
                // ops/start-bridge.ps1 (a few seconds); refreshing
                // right away would only show a false "can't reach the
                // bridge". Give the new copy time to come up, then
                // refresh (the 5 s polling loop covers the rest).
                try? await Task.sleep(nanoseconds: 6_000_000_000)
            }
            await refresh()
            return result.ok ?? true
        } catch let err as BridgeError {
            connectionManager.note(err)
            if case .serviceConflict(let payload) = err {
                let name = services.first(where: { $0.id == id })?.name ?? id
                conflict = ServiceConflict(targetID: id, targetName: name,
                                           port: payload.port,
                                           others: payload.conflicts ?? [],
                                           message: payload.message)
                return false
            }
            error = err.errorDescription ?? err.localizedDescription
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func clearConflict() {
        conflict = nil
    }
}