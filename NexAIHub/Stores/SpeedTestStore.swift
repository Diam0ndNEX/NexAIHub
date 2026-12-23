import Foundation
import Combine

// MARK: - SpeedTestStore (M21 phase 3 item 2)

/// Speed test + slowdown watch state. Polls /v1/speedtest while a
/// consumer (the Overview or the speed-test screen) is visible —
/// faster while a test is running so the app shows live progress —
/// and triggers runs / the daily schedule.
@MainActor
final class SpeedTestStore: ObservableObject {
    @Published private(set) var state: SpeedTestState?
    @Published private(set) var error: String?
    @Published private(set) var isRunning = false

    private let connectionManager: ConnectionManager
    private var pollTask: Task<Void, Never>?
    private var consumerCount = 0

    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }

    // MARK: - Consumer lifecycle (same pattern as ServiceStore)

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
            while !Task.isCancelled {
                await self.refresh()
                // Poll faster while a test is running.
                let delay: UInt64 = self.isRunning ? 1_000_000_000
                                                  : 5_000_000_000
                try? await Task.sleep(nanoseconds: delay)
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
        do {
            let fresh = try await client.speedTestState()
            state = fresh
            isRunning = fresh.running
            error = nil
        } catch let err as BridgeError {
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    /// Starts a speed test in the background. True when it started
    /// (false when one is already running or the call failed).
    @discardableResult
    func run() async -> Bool {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return false
        }
        do {
            let result = try await client.speedTestRun()
            error = nil
            await refresh()
            return result.ok
        } catch let err as BridgeError {
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
            return false
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
            return false
        }
    }

    /// The optional daily speed test (laptop-side timer).
    @discardableResult
    func setDaily(enabled: Bool, at: String) async -> Bool {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return false
        }
        do {
            _ = try await client.speedTestDaily(enabled: enabled, at: at)
            error = nil
            await refresh()
            return true
        } catch let err as BridgeError {
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
            return false
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
            return false
        }
    }
}