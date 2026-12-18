import Foundation
import Combine

// MARK: - AgentStore

/// Agent tab state (M14): sends prompts to Hermes through the bridge relay,
/// mirrors the pushed gateway frames as a live step list, lifts
/// `approval.request` frames into respondable cards and reads session
/// history. The SSE feed reconnects from the last seen event id, so a
/// dropped connection or the relay's 120 s idle close never loses steps.
@MainActor
final class AgentStore: ObservableObject {
    /// Live steps, newest last (relay event order).
    @Published private(set) var events: [AgentEvent] = []
    /// Approvals currently waiting on the user.
    @Published private(set) var approvals: [AgentApproval] = []
    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var messages: [AgentMessage] = []
    @Published var selectedSessionID: String?
    @Published var isLoadingSessions = false
    @Published var isLoadingMessages = false
    @Published var isSending = false
    @Published var isFeeding = false
    @Published var error: String?

    /// Highest relay event id seen; resume point for the feed.
    @Published private(set) var lastEventID = 0

    private static let maxEvents = 300
    /// Pause between feed reconnects (the relay closes idle feeds by design).
    private static let reconnectDelayNanos: UInt64 = 500_000_000

    private let connectionManager: ConnectionManager
    private var feedTask: Task<Void, Never>?

    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }

    // MARK: - Live feed

    func startFeed() {
        guard feedTask == nil else { return }
        feedTask = Task { [weak self] in
            await self?.feedLoop()
        }
    }

    func stopFeed() {
        feedTask?.cancel()
        feedTask = nil
        isFeeding = false
    }

    private func feedLoop() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.errorDescription
            return
        }
        isFeeding = true
        defer { isFeeding = false }
        while !Task.isCancelled {
            do {
                for try await event in client.agentEvents(since: lastEventID) {
                    if Task.isCancelled { break }
                    lastEventID = event.id
                    events.append(event)
                    if events.count > Self.maxEvents {
                        events.removeFirst(events.count - Self.maxEvents)
                    }
                    if let approval = AgentApproval.extract(from: event) {
                        approvals.removeAll { $0.id == approval.id }
                        approvals.append(approval)
                    }
                }
                if Task.isCancelled { break }
                try await Task.sleep(nanoseconds: Self.reconnectDelayNanos)
            } catch let bridgeError as BridgeError {
                // 503 agent_unreachable: relay off or Hermes down. Stop
                // instead of spinning; the view offers a retry.
                error = bridgeError.errorDescription
                return
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
    }

    func retryFeed() {
        stopFeed()
        startFeed()
    }

    // MARK: - Tasks

    func sendTask(prompt: String) async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.errorDescription
            return
        }
        isSending = true
        defer { isSending = false }
        do {
            _ = try await client.agentTask(prompt: prompt,
                                           sessionID: selectedSessionID)
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    func respond(approval: AgentApproval, choice: String) async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.errorDescription
            return
        }
        do {
            _ = try await client.agentRespond(promptID: approval.id,
                                              choice: choice,
                                              sessionID: approval.sessionID)
            approvals.removeAll { $0.id == approval.id }
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    func interrupt() async {
        guard let client = connectionManager.client,
              let sessionID = selectedSessionID ?? approvals.first?.sessionID else { return }
        do {
            _ = try await client.agentInterrupt(sessionID: sessionID)
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - History

    func refreshSessions() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.errorDescription
            return
        }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            let response = try await client.agentSessions()
            sessions = response.sessions
            if let selected = selectedSessionID,
               !response.sessions.contains(where: { $0.id == selected }) {
                selectedSessionID = nil
            }
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    func clearMessages() {
        messages = []
    }

    func refreshMessages() async {
        guard let client = connectionManager.client,
              let sessionID = selectedSessionID else {
            messages = []
            return
        }
        isLoadingMessages = true
        defer { isLoadingMessages = false }
        do {
            let response = try await client.agentMessages(sessionID: sessionID)
            messages = response.messages
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
}