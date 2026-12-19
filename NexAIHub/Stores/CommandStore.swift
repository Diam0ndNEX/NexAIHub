import Foundation
import Combine

// MARK: - CommandStore

/// M19 saved commands: the list comes from the laptop's commands.json
/// (name, command, folder, timeout, confirm). The app only ever sends
/// the command's id — the command text never leaves the laptop.
@MainActor
final class CommandStore: ObservableObject {
    @Published private(set) var commands: [CommandInfo] = []
    @Published private(set) var configError: String?
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    /// The command currently running (drives its spinner).
    @Published private(set) var runningID: String?
    /// Output of the last run, shown under the buttons.
    @Published private(set) var lastResult: ShellResult?
    @Published private(set) var lastRunID: String?

    private let connectionManager: ConnectionManager

    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }

    func refresh() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let response = try await client.commands()
            commands = response.commands
            configError = response.configError
            error = nil
        } catch let err as BridgeError {
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Runs one saved command by id. The confirm flag is honoured by the
    /// view (it asks before calling this).
    @discardableResult
    func run(id: String) async -> Bool {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return false
        }
        guard let command = commands.first(where: { $0.id == id }) else { return false }
        runningID = id
        error = nil
        defer { runningID = nil }
        do {
            let result = try await client.runCommand(id: id,
                                                     timeoutS: command.timeoutS)
            lastResult = result
            lastRunID = id
            return result.ok
        } catch let err as BridgeError {
            error = err.errorDescription ?? err.localizedDescription
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func clearResult() {
        lastResult = nil
        lastRunID = nil
    }
}

// MARK: - ModelSpeedStore

/// M19 model speed: polls /v1/model/speed (the bridge parses Basalt's
/// log for pp=/tg=/acc= lines) while the Stats screen is visible.
@MainActor
final class ModelSpeedStore: ObservableObject {
    @Published private(set) var latest: ModelSpeedSample?
    @Published private(set) var history: [ModelSpeedSample] = []
    @Published private(set) var logPath: String?
    @Published private(set) var error: String?

    private let connectionManager: ConnectionManager
    private var pollTask: Task<Void, Never>?
    private var consumerCount = 0

    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }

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

    func refresh() async {
        guard let client = connectionManager.client else { return }
        do {
            let response = try await client.modelSpeed()
            latest = response.latest
            history = response.history
            logPath = response.log
            error = nil
        } catch let err as BridgeError {
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
}