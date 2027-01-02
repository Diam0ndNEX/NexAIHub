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
    /// M21 bug 1: whether the laptop allows creating/editing saved
    /// commands at all (terminal_enabled or commands_editable, both
    /// laptop-side, default off). Running existing commands is always
    /// allowed. Defaults to true so a pre-M21 bridge keeps its M20
    /// behaviour; the bridge enforces the gate anyway (403).
    @Published private(set) var canEdit = true

    private let connectionManager: ConnectionManager

    func restore(_ seen: LastSeen) { commands = seen.commands }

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
            // M21 bug 1: the laptop decides; absent = pre-M21 bridge.
            canEdit = response.commandsEditable ?? true
            error = nil
        } catch let err as BridgeError {
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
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
            // M20: the bridge records every run; show it right away.
            await refreshHistory()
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

    func clearResult() {
        lastResult = nil
        lastRunID = nil
    }

    // MARK: - M20 management (create/edit/delete, history, schedules)

    /// The most recent saved-command runs (newest first, max 50).
    @Published private(set) var history: [CommandHistoryEntry] = []
    @Published private(set) var schedules: [ScheduleInfo] = []
    @Published private(set) var schedulesError: String?
    /// True while a create/edit/delete/schedule call is in flight.
    @Published private(set) var isManaging = false

    /// Best-effort: history/schedule failures must not break the tab.
    func refreshHistory() async {
        guard let client = connectionManager.client ?? connectionManager.memory else { return }
        do {
            history = try await client.commandHistory().history
        } catch {
            // Keep whatever we had; the commands list is the main surface.
        }
    }

    func refreshSchedules() async {
        guard let client = connectionManager.client ?? connectionManager.memory else { return }
        do {
            let response = try await client.schedules()
            schedules = response.schedules
            schedulesError = response.configError
        } catch let err as BridgeError {
            connectionManager.note(err)
            schedulesError = err.errorDescription ?? err.localizedDescription
        } catch {
            if !error.isCancelled { schedulesError = error.localizedDescription }
        }
    }

    /// Create (draft.existingID == nil) or update one saved command,
    /// then refresh the list. Throws BridgeError on failure.
    func save(draft: CommandDraft) async throws {
        guard let client = connectionManager.client else {
            throw BridgeError.offline
        }
        isManaging = true
        defer { isManaging = false }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = draft.command.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = draft.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existingID = draft.existingID {
            _ = try await client.updateCommand(id: existingID,
                                               CommandUpdateRequest(
                                                   name: name,
                                                   command: command,
                                                   // "" clears the folder;
                                                   // nil would keep it.
                                                   cwd: cwd,
                                                   timeoutS: draft.timeoutS,
                                                   confirm: draft.confirm))
        } else {
            _ = try await client.createCommand(CommandCreateRequest(
                name: name,
                command: command,
                cwd: cwd.isEmpty ? nil : cwd,
                timeoutS: draft.timeoutS,
                confirm: draft.confirm))
        }
        await refresh()
    }

    func remove(id: String) async throws {
        guard let client = connectionManager.client else {
            throw BridgeError.offline
        }
        isManaging = true
        defer { isManaging = false }
        _ = try await client.deleteCommand(id: id)
        await refresh()
    }

    func addSchedule(commandId: String, mode: String, everyMinutes: Int?,
                     at: String?, day: Int?) async throws {
        guard let client = connectionManager.client else {
            throw BridgeError.offline
        }
        isManaging = true
        defer { isManaging = false }
        _ = try await client.createSchedule(ScheduleCreateRequest(
            commandId: commandId,
            mode: mode,
            everyMinutes: everyMinutes,
            day: day,
            at: at,
            enabled: true))
        await refreshSchedules()
    }

    func setScheduleEnabled(id: String, enabled: Bool) async throws {
        guard let client = connectionManager.client else {
            throw BridgeError.offline
        }
        isManaging = true
        defer { isManaging = false }
        _ = try await client.toggleSchedule(id: id, enabled: enabled)
        await refreshSchedules()
    }

    func removeSchedule(id: String) async throws {
        guard let client = connectionManager.client else {
            throw BridgeError.offline
        }
        isManaging = true
        defer { isManaging = false }
        _ = try await client.deleteSchedule(id: id)
        await refreshSchedules()
    }
}

// MARK: - CommandDraft (M20)

/// Editable copy of a saved command for the editor sheet.
/// `existingID == nil` means "create a new command".
struct CommandDraft: Identifiable {
    var id = UUID()
    var existingID: String?
    var name = ""
    var command = ""
    var cwd = ""
    var timeoutS = 30
    var confirm = true

    init(existing: CommandInfo? = nil) {
        existingID = existing?.id
        name = existing?.name ?? ""
        command = existing?.command ?? ""
        cwd = existing?.cwd ?? ""
        timeoutS = existing?.timeoutS ?? 30
        confirm = existing?.confirm ?? true
    }
    init(command: String, cwd: String) {
        self.command = command
        self.cwd = cwd
        name = command.split(separator: " ").prefix(3).joined(separator: " ")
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

    func restore(_ seen: LastSeen) {
        latest = seen.speed
        history = seen.speeds
    }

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
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}