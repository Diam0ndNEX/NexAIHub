import Foundation
import Combine

// MARK: - ChatController

/// Drives one conversation: send -> POST /v1/chat/jobs -> SSE stream ->
/// update ChatMessage state. Stop cancels the job; re-open resumes from the
/// last seen delta index via `streamJob(id:from:)` (BRIDGE_API.md section 6).
@MainActor
final class ChatController: ObservableObject {
    @Published var drafts: [UUID: String] = [:]
    @Published var lastError: String?
    @Published private(set) var generating = false
    /// Set by the app's scenePhase; drives the background-finish notification.
    var isForeground = true

    private let conversationStore: ConversationStore
    private let statsStore: StatsStore
    private let connectionManager: ConnectionManager
    private var streamTasks: [UUID: Task<Void, Never>] = [:]
    private var lastDeltaIndex: [UUID: Int] = [:]

    init(conversationStore: ConversationStore, statsStore: StatsStore,
         connectionManager: ConnectionManager) {
        self.conversationStore = conversationStore
        self.statsStore = statsStore
        self.connectionManager = connectionManager
    }

    var isConnected: Bool { connectionManager.linkState.isConnected }

    func draft(for id: UUID) -> String {
        drafts[id] ?? ""
    }

    func setDraft(_ text: String, for conversationID: UUID) {
        drafts[conversationID] = text
    }

    func isGenerating(_ conversationID: UUID) -> Bool {
        generating && streamTasks[conversationID] != nil
    }
    
    // MARK: - Staged attachments from the Files tab (M7)
    
    /// Attachments staged by FileViewerView ("Attach to chat"). ChatView
    /// consumes them into its composer on appear / change.
    @Published var stagedAttachments: [Attachment] = []
    
    func stageAttachment(_ attachment: Attachment) {
        stagedAttachments.append(attachment)
    }
    
    @discardableResult
    func consumeStagedAttachments() -> [Attachment] {
        let staged = stagedAttachments
        stagedAttachments = []
        return staged
    }

    // MARK: - Send

    /// Returns false when the send was rejected (e.g. offline) so the caller
    /// can restore what it had already taken out of the composer.
    @discardableResult
    func send(_ conversationID: UUID, preset: Preset, modelKey: String?,
              attachments: [Attachment] = []) -> Bool {
        let text = (drafts[conversationID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return false }
        guard let conversation = conversationStore.conversation(id: conversationID) else { return false }
        guard connectionManager.linkState.isConnected,
              let client = connectionManager.client else {
            lastError = BridgeError.offline.errorDescription
            return false
        }

        NotificationService.requestAuthorizationIfNeeded()
        drafts[conversationID] = ""

        // 1. Append the user message (+ auto title) and persist immediately.
        var updated = conversation
        var userMessage = ChatMessage(role: .user, content: text, attachments: attachments)
        userMessage.model = modelKey
        updated.messages.append(userMessage)
        if updated.title == "New chat" {
            let seed = text.isEmpty ? (attachments.first?.name ?? "Attachment") : text
            updated.title = ConversationTitles.autoTitle(from: seed)
        }
        conversationStore.update(updated, debounce: false)

        // 2. Append the placeholder and start the job.
        startJob(conversationID, preset: preset, modelKey: modelKey)
        return true
    }

    /// Appends the streaming assistant placeholder, builds the request and
    /// starts the SSE stream. Used by send, regenerate and edit & resend.
    private func startJob(_ conversationID: UUID, preset: Preset, modelKey: String?) {
        guard let conversation = conversationStore.conversation(id: conversationID),
              connectionManager.linkState.isConnected,
              let client = connectionManager.client else {
            if connectionManager.client == nil {
                lastError = BridgeError.offline.errorDescription
            }
            return
        }

        var updated = conversation
        var assistant = ChatMessage(role: .assistant, content: "", state: .streaming)
        assistant.model = modelKey
        updated.messages.append(assistant)
        conversationStore.update(updated, debounce: false)

        let request = Self.makeRequest(conversation: updated, preset: preset,
                                       assistantID: assistant.id)
        generating = true
        lastError = nil
        statsStore.begin()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await client.createJob(request)
                self.lastDeltaIndex[conversationID] = 0
                self.attachJobId(conversationID, jobId: created.jobId)
                await self.stream(conversationID, client: client, jobID: created.jobId, from: 0)
            } catch let bridgeError as BridgeError {
                self.fail(conversationID, message: bridgeError.errorDescription ?? "Error")
            } catch {
                self.fail(conversationID, message: error.localizedDescription)
            }
        }
        streamTasks[conversationID] = task
    }

    // MARK: - Message actions (M5)

    /// Drops the trailing assistant message and regenerates the answer.
    func regenerate(_ conversationID: UUID, preset: Preset, modelKey: String?) {
        guard !isGenerating(conversationID),
              var updated = conversationStore.conversation(id: conversationID),
              let last = updated.messages.last, last.role == .assistant else { return }
        updated.messages.removeLast()
        conversationStore.update(updated, debounce: false)
        startJob(conversationID, preset: preset, modelKey: modelKey)
    }

    /// Replaces a user message with edited text, drops everything after it
    /// and re-runs the generation.
    func editResend(_ conversationID: UUID, messageID: UUID, text: String,
                    preset: Preset, modelKey: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenerating(conversationID),
              var updated = conversationStore.conversation(id: conversationID),
              let index = updated.messages.firstIndex(where: { $0.id == messageID }),
              updated.messages[index].role == .user else { return }
        updated.messages[index].content = trimmed
        if index + 1 < updated.messages.count {
            updated.messages.removeSubrange((index + 1)...)
        }
        conversationStore.update(updated, debounce: false)
        startJob(conversationID, preset: preset, modelKey: modelKey)
    }

    func deleteMessage(_ conversationID: UUID, messageID: UUID) {
        guard var updated = conversationStore.conversation(id: conversationID) else { return }
        updated.messages.removeAll { $0.id == messageID }
        conversationStore.update(updated)
    }

    /// Builds the API request: system prompt from the preset (per-chat
    /// override wins), then all finished messages before the placeholder.
    private static func makeRequest(conversation: Conversation, preset: Preset,
                                    assistantID: UUID) -> ChatJobCreateRequest {
        var messages: [ChatRequestMessage] = []
        let system = conversation.systemPrompt ?? preset.systemPrompt
        if let system, !system.isEmpty {
            messages.append(ChatRequestMessage(role: "system", content: .text(system)))
        }
        for message in conversation.messages where message.state != .streaming {
            let content: ChatMessageContent
            if message.attachments.isEmpty {
                let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                content = .text(text)
            } else {
                guard let built = ChatRequestBuilder.content(
                        for: message, imageData: AttachmentVault.data) else { continue }
                content = built
            }
            messages.append(ChatRequestMessage(role: message.role.rawValue,
                                               content: content))
        }
        return ChatJobCreateRequest(
            model: conversation.model,
            messages: messages,
            params: conversation.params ?? (preset.params.isEmpty ? nil : preset.params),
            conversationId: conversation.id.uuidString,
            messageId: assistantID.uuidString)
    }

    // MARK: - Stream

    private func stream(_ conversationID: UUID, client: BridgeClient,
                        jobID: String, from: Int) async {
        do {
            for try await event in client.streamJob(id: jobID, from: from) {
                if Task.isCancelled { return }
                switch event {
                case .delta(let delta):
                    lastDeltaIndex[conversationID] = delta.i + 1
                    apply(delta: delta, to: conversationID)
                case .stats(let payload):
                    statsStore.update(payload)
                case .done(let payload):
                    finish(conversationID: conversationID, payload: payload)
                    return
                case .failed(let message):
                    fail(conversationID, message: message)
                    return
                }
            }
            // Stream ended without done/error: keep whatever we received.
            finish(conversationID: conversationID, payload: nil)
        } catch {
            guard !Task.isCancelled else { return }
            fail(conversationID, message: (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription)
        }
    }

    private func apply(delta: JobDelta, to conversationID: UUID) {
        guard var updated = conversationStore.conversation(id: conversationID),
              let lastIndex = updated.messages.indices.last,
              updated.messages[lastIndex].role == .assistant,
              updated.messages[lastIndex].state == .streaming else { return }
        if let piece = delta.c {
            updated.messages[lastIndex].content += piece
        }
        if let piece = delta.r, !piece.isEmpty {
            updated.messages[lastIndex].reasoning =
                (updated.messages[lastIndex].reasoning ?? "") + piece
        }
        // Persist the stream offset so a relaunch re-attaches here (M11).
        updated.messages[lastIndex].deltaOffset = delta.i + 1
        conversationStore.update(updated)
    }

    private func finish(conversationID: UUID, payload: JobDonePayload?) {
        guard var updated = conversationStore.conversation(id: conversationID),
              let lastIndex = updated.messages.indices.last,
              updated.messages[lastIndex].role == .assistant else { return }
        var message = updated.messages[lastIndex]
        message.state = .done
        message.content = ThinkSplitter.split(message.content).content
        if let stats = payload?.stats {
            message.stats = GenerationStats(
                ttftMs: stats.ttftMs, tokensPerS: stats.tokensPerS,
                completionTokens: stats.completionTokens, promptTokens: stats.promptTokens,
                totalMs: stats.totalMs, tokensEstimated: stats.tokensEstimated ?? false)
        }
        statsStore.finish(stats: payload?.stats, modelKey: message.model)
        updated.messages[lastIndex] = message
        conversationStore.update(updated, debounce: false)
        MarkdownCache.clear(id: message.id)
        endGeneration(conversationID)
        // A generation that finished while the app was backgrounded gets a
        // local notification (M9); foreground finishes stay silent.
        if !isForeground {
            NotificationService.notify(title: "Nex AI",
                                       body: "\(updated.title) is ready.")
        }
        // TASK.md M9: sync after each finished message.
        Task { await conversationStore.sync() }
    }

    private func fail(_ conversationID: UUID, message: String) {
        lastError = message
        stopMessageState(conversationID, error: message)
        statsStore.reset()
        endGeneration(conversationID)
    }

    private func stopMessageState(_ conversationID: UUID, error: String) {
        guard var updated = conversationStore.conversation(id: conversationID),
              let lastIndex = updated.messages.indices.last,
              updated.messages[lastIndex].role == .assistant else { return }
        var message = updated.messages[lastIndex]
        if message.content.isEmpty {
            message.state = .error(error)
        } else {
            message.state = .done
            message.content = ThinkSplitter.split(message.content).content
        }
        updated.messages[lastIndex] = message
        conversationStore.update(updated, debounce: false)
        MarkdownCache.clear(id: message.id)
    }

    // MARK: - Stop / resume

    /// Persists the bridge's job id on the streaming placeholder so stop()
    /// can cancel the job and resume() can re-attach after an app restart.
    private func attachJobId(_ conversationID: UUID, jobId: String) {
        guard var updated = conversationStore.conversation(id: conversationID),
              let lastIndex = updated.messages.indices.last,
              updated.messages[lastIndex].state == .streaming else { return }
        updated.messages[lastIndex].jobId = jobId
        conversationStore.update(updated, debounce: false)
    }

    /// Drops the partial text of a streaming message. Used when resume()
    /// replays a job from delta 0 — otherwise re-applied deltas would
    /// duplicate the text that is already persisted.
    private func resetStreamingContent(_ conversationID: UUID) {
        guard var updated = conversationStore.conversation(id: conversationID),
              let lastIndex = updated.messages.indices.last,
              updated.messages[lastIndex].state == .streaming else { return }
        updated.messages[lastIndex].content = ""
        updated.messages[lastIndex].reasoning = nil
        conversationStore.update(updated, debounce: false)
    }

    func stop(_ conversationID: UUID) {
        // Always stop listening to the stream; ask the bridge to cancel the
        // job too so the laptop stops generating (needs the persisted job id).
        streamTasks[conversationID]?.cancel()
        if let conversation = conversationStore.conversation(id: conversationID),
           let last = conversation.messages.last, let jobID = last.jobId,
           let client = connectionManager.client {
            Task { _ = try? await client.cancelJob(id: jobID) }
        }
        stopMessageState(conversationID, error: "Stopped")
        statsStore.reset()
        endGeneration(conversationID)
    }

    /// Re-attaches to a running job (app re-opened mid-generation). The
    /// persisted delta offset decides where the replay starts; a streaming
    /// message without a job id is unrecoverable and gets marked (M11).
    func resume(_ conversationID: UUID) {
        guard streamTasks[conversationID] == nil,
              let conversation = conversationStore.conversation(id: conversationID),
              let last = conversation.messages.last, last.state == .streaming,
              last.role == .assistant else { return }
        guard let jobID = last.jobId else {
            markInterrupted(conversationID)
            return
        }
        guard let client = connectionManager.client else { return }
        generating = true
        statsStore.begin()
        let from = last.deltaOffset ?? lastDeltaIndex[conversationID] ?? 0
        if from == 0 {
            resetStreamingContent(conversationID)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.stream(conversationID, client: client, jobID: jobID, from: from)
        }
        streamTasks[conversationID] = task
    }

    /// Marks a streaming message whose job cannot be re-attached (no job id
    /// persisted, e.g. a crash before the job was created) as interrupted
    /// instead of leaving the spinner on forever (M11).
    private func markInterrupted(_ conversationID: UUID) {
        guard var updated = conversationStore.conversation(id: conversationID),
              let lastIndex = updated.messages.indices.last,
              updated.messages[lastIndex].state == .streaming else { return }
        var message = updated.messages[lastIndex]
        message.state = .interrupted
        if !message.content.isEmpty {
            message.content = ThinkSplitter.split(message.content).content
        }
        updated.messages[lastIndex] = message
        conversationStore.update(updated, debounce: false)
        MarkdownCache.clear(id: message.id)
    }

    private func endGeneration(_ conversationID: UUID) {
        streamTasks[conversationID] = nil
        if streamTasks.isEmpty { generating = false }
    }
}