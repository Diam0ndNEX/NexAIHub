import Foundation
import Combine

// MARK: - EmergencyChatController

/// M19 emergency chat: ONE conversation straight to the model on 8080
/// through the existing job/streaming code. Multi-turn, streaming, t/s
/// under each reply, a "New chat" button.
/// M20: the conversation persists on the phone (UserDefaults) and
/// survives app restarts; "New chat" clears it.
@MainActor
final class EmergencyChatController: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published var draft = ""
    @Published private(set) var generating = false
    @Published private(set) var lastError: String?
    /// Set by the app's scenePhase; drives the background-finish notice.
    var isForeground = true

    // MARK: - M21 phase 2: chat settings (persisted on the phone)

    /// Sent as the first system message with every request.
    @Published var systemPrompt = "" {
        didSet { persistSettings() }
    }
    /// "Thinking" on/off: passes chat_template_kwargs
    /// {"enable_thinking": true} to the model.
    @Published var thinkingEnabled = false {
        didSet { persistSettings() }
    }
    /// Optional max-tokens limit (nil = the model's default).
    @Published var maxTokens: Int? = nil {
        didSet { persistSettings() }
    }

    private let connectionManager: ConnectionManager
    private let statsStore: StatsStore
    private var streamTask: Task<Void, Never>?
    private var currentJobID: String?
    private var lastDeltaIndex = 0

    init(connectionManager: ConnectionManager, statsStore: StatsStore) {
        self.connectionManager = connectionManager
        self.statsStore = statsStore
        load()
        loadSettings()
    }

    // MARK: - Persistence (M20)

    private static let persistenceKey = "chat.emergency.messages"

    /// Restore the last conversation. A message that was mid-stream
    /// when the app died is not resumable — mark it interrupted.
    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistenceKey),
              let decoded = try? JSONDecoder().decode([ChatMessage].self,
                                                      from: data) else { return }
        messages = decoded.map { message in
            var copy = message
            if copy.state == .streaming { copy.state = .interrupted }
            return copy
        }
    }

    /// Called after every change to the message list (not per token —
    /// only at message boundaries).
    private func persist() {
        guard let data = try? JSONEncoder().encode(messages) else { return }
        UserDefaults.standard.set(data, forKey: Self.persistenceKey)
    }

    // MARK: - Settings persistence (M21 phase 2)

    private static let settingsKey = "chat.emergency.settings"

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.settingsKey),
              let dict = try? JSONDecoder().decode([String: JSONValue].self,
                                                   from: data) else { return }
        if case .string(let s) = dict["systemPrompt"] { systemPrompt = s }
        if case .bool(let b) = dict["thinkingEnabled"] { thinkingEnabled = b }
        if case .int(let i) = dict["maxTokens"] { maxTokens = i }
    }

    private func persistSettings() {
        var dict: [String: JSONValue] = [:]
        if !systemPrompt.isEmpty { dict["systemPrompt"] = .string(systemPrompt) }
        if thinkingEnabled { dict["thinkingEnabled"] = .bool(true) }
        if let maxTokens { dict["maxTokens"] = .int(maxTokens) }
        guard let data = try? JSONEncoder().encode(dict) else { return }
        UserDefaults.standard.set(data, forKey: Self.settingsKey)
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
        persist()

        startJob(client: client)
        return true
    }

    private func startJob(client: BridgeClient) {
        // All finished messages so far = the multi-turn context.
        var wireMessages: [ChatRequestMessage] = []
        // M21 phase 2: the system prompt goes first when set.
        let system = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !system.isEmpty {
            wireMessages.append(ChatRequestMessage(role: "system",
                                                   content: .text(system)))
        }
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
                                           params: chatParams,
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

    /// M21 phase 2: thinking toggle + max-tokens limit. With thinking
    /// on, a small limit can be spent entirely on thinking and the
    /// reply comes back empty — the app shows a hint instead of a
    /// blank bubble.
    var chatParams: GenerationParams? {
        var params = GenerationParams.empty
        if thinkingEnabled {
            params.chatTemplateKwargs = ["enable_thinking": .bool(true)]
        }
        if let maxTokens, maxTokens > 0 {
            params.maxTokens = maxTokens
        }
        return params.isEmpty ? nil : params
    }

    /// M21 phase 2: regenerate the last reply — drops everything
    /// after the last user message and re-runs with the same context.
    func regenerate() {
        guard !generating else { return }
        guard connectionManager.linkState.isConnected,
              let client = connectionManager.client else {
            lastError = BridgeError.offline.errorDescription
            return
        }
        guard let lastUser = messages.lastIndex(where: { $0.role == .user })
        else { return }
        messages.removeSubrange((lastUser + 1)...)
        lastError = nil
        lastDeltaIndex = 0
        persist()
        startJob(client: client)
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
        persist()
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
            persist()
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
            persist()
            MarkdownCache.clear(id: assistant.id)
        }
        statsStore.reset()
        endGeneration()
    }

    /// "New chat": drops everything — in memory AND on the phone
    /// (the persisted copy is removed). Nothing lives on the laptop.
    func newChat() {
        streamTask?.cancel()
        if let jobID = currentJobID,
           let client = connectionManager.client {
            Task { _ = try? await client.cancelJob(id: jobID) }
        }
        messages = []
        UserDefaults.standard.removeObject(forKey: Self.persistenceKey)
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