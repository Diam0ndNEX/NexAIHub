import Foundation
import Combine

// MARK: - EmergencyChatController

/// M19 emergency chat: ONE conversation straight to the model on 8080
/// through the existing job/streaming code. Multi-turn, streaming, t/s
/// under each reply, a "New chat" button, nothing saved long-term (the
/// messages live in memory only; closing the app drops them).
@MainActor
final class EmergencyChatController: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published var draft = ""
    @Published private(set) var generating = false
    @Published private(set) var lastError: String?
    /// Set by the app's scenePhase; drives the background-finish notice.
    var isForeground = true

    private let connectionManager: ConnectionManager
    private let statsStore: StatsStore
    private var streamTask: Task<Void, Never>?
    private var currentJobID: String?
    private var lastDeltaIndex = 0

    init(connectionManager: ConnectionManager, statsStore: StatsStore) {
        self.connectionManager = connectionManager
        self.statsStore = statsStore
    }

    var isConnected: Bool { connectionManager.linkState.isConnected }

    // MARK: - Send

    /// Returns false when the send was rejected (offline, empty) so the
    /// caller can restore the composer text.
    @discardableResult
    func send(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !generating else { return false }
        guard connectionManager.linkState.isConnected,
              let client = connectionManager.client else {
            lastError = BridgeError.offline.errorDescription
            return false
        }
        lastError = nil
        draft = ""

        var userMessage = ChatMessage(role: .user, content: trimmed)
        messages.append(userMessage)

        var assistant = ChatMessage(role: .assistant, content: "", state: .streaming)
        messages.append(assistant)

        startJob(client: client)
        return true
    }

    private func startJob(client: BridgeClient) {
        // All finished messages so far = the multi-turn context.
        var wireMessages: [ChatRequestMessage] = []
        for message in messages where message.state != .streaming {
            let text = message.content
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            wireMessages.append(ChatRequestMessage(role: message.role.rawValue,
                                                   content: .text(text)))
        }
        let request = ChatJobCreateRequest(model: nil,   // bridge resolves the
                                           // configured chat model (8080)
                                           messages: wireMessages,
                                           params: nil,
                                           conversationId: nil,
                                           messageId: nil)
        generating = true
        lastDeltaIndex = 0
        statsStore.begin()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await client.createJob(request)
                self.currentJobID = created.jobId
                await self.stream(client: client, jobID: created.jobId, from: 0)
            } catch let bridgeError as BridgeError {
                self.fail(message: bridgeError.errorDescription ?? "Error")
            } catch {
                self.fail(message: error.localizedDescription)
            }
        }
        streamTask = task
    }

    // MARK: - Stream

    private func stream(client: BridgeClient, jobID: String, from: Int) async {
        do {
            for try await event in client.streamJob(id: jobID, from: from) {
                if Task.isCancelled { return }
                switch event {
                case .delta(let delta):
                    lastDeltaIndex = delta.i + 1
                    apply(delta: delta)
                case .stats(let payload):
                    statsStore.update(payload)
                case .done(let payload):
                    finish(payload: payload)
                    return
                case .failed(let message):
                    fail(message: message)
                    return
                }
            }
            // Stream ended without done/error: keep whatever we received.
            finish(payload: nil)
        } catch {
            guard !Task.isCancelled else { return }
            fail(message: (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription)
        }
    }

    private func apply(delta: JobDelta) {
        guard let lastIndex = messages.indices.last,
              messages[lastIndex].role == .assistant,
              messages[lastIndex].state == .streaming else { return }
        if let piece = delta.c {
            messages[lastIndex].content += piece
        }
        if let piece = delta.r, !piece.isEmpty {
            // Keep the old chat's thinking-text handling: reasoning is
            // accumulated separately and rendered in its own block.
            messages[lastIndex].reasoning =
                (messages[lastIndex].reasoning ?? "") + piece
        }
    }

    private func finish(payload: JobDonePayload?) {
        guard let lastIndex = messages.indices.last,
              messages[lastIndex].role == .assistant else { return }
        var message = messages[lastIndex]
        message.state = .done
        // Think tags stripped from the visible text, same as the old chat.
        message.content = ThinkSplitter.split(message.content).content
        if let stats = payload?.stats {
            message.stats = GenerationStats(
                ttftMs: stats.ttftMs, tokensPerS: stats.tokensPerS,
                completionTokens: stats.completionTokens,
                promptTokens: stats.promptTokens,
                totalMs: stats.totalMs,
                tokensEstimated: stats.tokensEstimated ?? false)
        }
        statsStore.finish(stats: payload?.stats, modelKey: nil)
        messages[lastIndex] = message
        MarkdownCache.clear(id: message.id)
        endGeneration()
        if !isForeground {
            NotificationService.notify(title: "Nex AI",
                                       body: "Emergency chat reply is ready.")
        }
    }

    private func fail(message: String) {
        lastError = message
        if let lastIndex = messages.indices.last,
           messages[lastIndex].role == .assistant {
            var assistant = messages[lastIndex]
            if assistant.content.isEmpty {
                assistant.state = .error(message)
            } else {
                assistant.state = .done
                assistant.content = ThinkSplitter.split(assistant.content).content
            }
            messages[lastIndex] = assistant
            MarkdownCache.clear(id: assistant.id)
        }
        statsStore.reset()
        endGeneration()
    }

    // MARK: - Stop / new chat

    func stop() {
        streamTask?.cancel()
        if let jobID = currentJobID,
           let client = connectionManager.client {
            Task { _ = try? await client.cancelJob(id: jobID) }
        }
        if let lastIndex = messages.indices.last,
           messages[lastIndex].role == .assistant {
            var assistant = messages[lastIndex]
            if assistant.content.isEmpty {
                assistant.state = .error("Stopped")
            } else {
                assistant.state = .done
                assistant.content = ThinkSplitter.split(assistant.content).content
            }
            messages[lastIndex] = assistant
            MarkdownCache.clear(id: assistant.id)
        }
        statsStore.reset()
        endGeneration()
    }

    /// "New chat": drops everything. Nothing was ever saved long-term,
    /// so there is nothing to delete on the laptop side.
    func newChat() {
        streamTask?.cancel()
        if let jobID = currentJobID,
           let client = connectionManager.client {
            Task { _ = try? await client.cancelJob(id: jobID) }
        }
        messages = []
        draft = ""
        lastError = nil
        lastDeltaIndex = 0
        currentJobID = nil
        statsStore.reset()
        endGeneration()
    }

    /// Accepts a draft + immediate send from the Ask Nex intent.
    func acceptIntent(prompt: String, sendNow: Bool) {
        draft = prompt
        if sendNow { _ = send(prompt) }
    }

    private func endGeneration() {
        streamTask = nil
        currentJobID = nil
        generating = false
    }
}