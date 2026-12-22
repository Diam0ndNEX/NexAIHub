import Foundation
import Combine

/// How long the model may think. These are the levels Qwen4 really has;
/// "medium" exists as a name but runs as high.
enum ThinkingLevel: String, CaseIterable, Identifiable {
    case off, low, high, xhigh
    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .low: "Low"
        case .high: "High"
        case .xhigh: "Extra high"
        }
    }

    /// Always says it: many models think unless told not to.
    var templateArguments: [String: JSONValue] {
        self == .off ? ["enable_thinking": .bool(false)]
            : ["enable_thinking": .bool(true), "reasoning_effort": .string(rawValue)]
    }

    /// The saved level. Up to 4.0 this was a switch, and on meant high.
    static func saved(in defaults: UserDefaults) -> ThinkingLevel {
        if let raw = defaults.string(forKey: "chat.thinkingLevel"),
           let level = ThinkingLevel(rawValue: raw) { return level }
        return defaults.bool(forKey: "chat.thinking") ? .high : .off
    }
}

/// Chats with the laptop's model. The reply is written by a job on the
/// laptop, so when the phone sleeps or loses the network it reattaches
/// and catches up instead of losing the answer.
@MainActor
final class ChatStore: ObservableObject {
    @Published private(set) var conversations: [Conversation] = []
    /// The chat that is getting a reply right now, if any.
    @Published private(set) var activeID: UUID?
    @Published private(set) var reconnecting = false
    @Published private(set) var liveSpeed: Double?

    @Published var systemPrompt: String {
        didSet { defaults.set(systemPrompt, forKey: "chat.systemPrompt") }
    }
    @Published var thinking: ThinkingLevel {
        didSet { defaults.set(thinking.rawValue, forKey: "chat.thinkingLevel") }
    }
    /// 0 = no limit.
    @Published var maxTokens: Int {
        didSet { defaults.set(maxTokens, forKey: "chat.maxTokens") }
    }

    /// The model may make files in the chat's folder on the laptop.
    @Published var makesFiles: Bool {
        didSet { defaults.set(makesFiles, forKey: "chat.makesFiles") }
    }
    @Published var prompts: [SavedPrompt] {
        didSet { defaults.set(try? JSONEncoder().encode(prompts), forKey: "chat.prompts") }
    }
    /// Text that was typed but not sent, by chat.
    var drafts: [UUID: String] = [:]
    /// Chats whose scripts run without asking, until the app is closed.
    @Published private(set) var trusted: Set<UUID> = []
    /// Keep the chats the same on every paired device.
    @Published var syncsChats: Bool {
        didSet {
            defaults.set(syncsChats, forKey: "chat.sync")
            if syncsChats { syncSoon() } else { syncNote = nil }
        }
    }
    /// How the last sync went, for Settings.
    @Published private(set) var syncNote: String?

    var isForeground = true {
        didSet { if isForeground && !oldValue { syncSoon() } }
    }

    private var syncState = ChatSyncState()
    private var syncing: Task<Void, Never>?
    private var waitingSync: Task<Void, Never>?
    private var linkWatcher: AnyCancellable?
    private let connection: ConnectionManager
    private let defaults: UserDefaults
    private let fileURL: URL
    private var task: Task<Void, Never>?

    init(connectionManager: ConnectionManager, defaults: UserDefaults = .standard,
         fileURL: URL? = nil) {
        connection = connectionManager
        self.defaults = defaults
        systemPrompt = defaults.string(forKey: "chat.systemPrompt") ?? ""
        thinking = ThinkingLevel.saved(in: defaults)
        maxTokens = defaults.integer(forKey: "chat.maxTokens")
        syncsChats = defaults.object(forKey: "chat.sync") as? Bool ?? true
        makesFiles = defaults.object(forKey: "chat.makesFiles") as? Bool ?? true
        prompts = defaults.data(forKey: "chat.prompts")
            .flatMap { try? JSONDecoder().decode([SavedPrompt].self, from: $0) } ?? []
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.fileURL = fileURL ?? base.appendingPathComponent("chats.json")
        load()
        resumePending()
        linkWatcher = connection.$linkState.map(\.isConnected).removeDuplicates()
            .sink { [weak self] connected in
                if connected { self?.syncSoon() }
            }
    }

    // MARK: Chats

    func conversation(_ id: UUID?) -> Conversation? {
        conversations.first { $0.id == id }
    }

    @discardableResult
    func newChat() -> UUID {
        if let empty = conversations.first(where: { $0.messages.isEmpty }) {
            return empty.id
        }
        let chat = Conversation()
        conversations.insert(chat, at: 0)
        return chat.id
    }

    func delete(_ id: UUID) {
        if activeID == id { stop() }
        if let chat = conversation(id), !chat.messages.isEmpty {
            syncState.deleted[id.uuidString] = Self.next(after: chat.updatedAt).timeIntervalSince1970
        }
        syncState.base[id.uuidString] = nil
        drafts[id] = nil
        // The laptop also does this when it hears of the deletion by sync.
        if let client = connection.client {
            Task { try? await client.deleteChatFiles(chat: id) }
        }
        conversations.removeAll { $0.id == id }
        save()
        syncSoon()
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        edit(id) { $0.title = trimmed }
        save()
        syncSoon()
    }

    func togglePin(_ id: UUID) {
        edit(id) { $0.pinned.toggle() }
        sort()
        save()
        syncSoon()
    }

    static func title(for text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 48 ? String(trimmed.prefix(48)) + "…" : trimmed
    }

    nonisolated static func markdown(_ chat: Conversation) -> String {
        "# \(chat.title)\n\n" + chat.messages.map { message in
            "**\(message.role == .user ? "You" : "Model")**\n\n\(message.content)"
        }.joined(separator: "\n\n")
    }

    // MARK: Sending

    /// Instructions for this chat only; empty means the general ones.
    func setInstructions(_ text: String, for id: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        edit(id) { $0.systemPrompt = trimmed.isEmpty ? nil : trimmed }
        save()
        syncSoon()
    }

    func deleteMessage(_ message: UUID, in id: UUID) {
        guard activeID != id else { return }
        edit(id) { $0.messages.removeAll { $0.id == message } }
        save()
        syncSoon()
    }

    /// The owner's answer to a script that wants to run.
    func answer(_ step: ChatStep, of message: ChatMessage, in id: UUID, _ answer: String) async throws {
        guard let job = message.jobId else { throw BridgeError.offline }
        try await connection.call { try await $0.answerScript(job: job, step: step.id, answer: answer) }
        if answer == "always" { trusted.insert(id) }
    }

    /// Copies a file into the chat's folder on the laptop.
    func upload(_ file: URL, named name: String, to id: UUID) async throws -> Attachment {
        let saved = try await connection.call {
            try await $0.uploadChatFile(chat: id, name: name, file: file)
        }
        return Attachment(id: UUID(), kind: saved.text == nil ? .file : .text, name: saved.path,
                          text: saved.text, path: saved.path)
    }

    /// False when nothing was sent, so the composer keeps its text.
    /// ``replacing`` is a question that was edited: it and everything after
    /// it go away.
    func send(_ text: String, attachments: [Attachment] = [], replacing: UUID? = nil,
              in id: UUID) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(trimmed.isEmpty && attachments.isEmpty), activeID == nil,
              connection.linkState.isConnected, conversation(id) != nil else { return false }
        edit(id) { chat in
            if let replacing, let index = chat.messages.firstIndex(where: { $0.id == replacing }) {
                chat.messages.removeSubrange(index...)
            }
            if chat.messages.isEmpty {
                chat.title = Self.title(for: trimmed.isEmpty
                                        ? (attachments.first?.name ?? "New chat") : trimmed)
            }
            chat.messages.append(ChatMessage(role: .user, content: trimmed,
                                             attachments: attachments))
        }
        ask(in: id)
        return true
    }

    /// Drops everything after the last question and asks again.
    func regenerate(in id: UUID) {
        guard activeID == nil, connection.linkState.isConnected,
              let chat = conversation(id),
              let question = chat.messages.lastIndex(where: { $0.role == .user })
        else { return }
        edit(id) { $0.messages.removeSubrange((question + 1)...) }
        ask(in: id)
    }

    static func requestMessages(_ messages: [ChatMessage],
                                systemPrompt: String) -> [ChatRequestMessage] {
        var result: [ChatRequestMessage] = []
        let system = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !system.isEmpty {
            result.append(ChatRequestMessage(role: "system", content: .text(system)))
        }
        for message in messages where message.state != .streaming {
            var text = message.content
            for file in message.attachments {
                guard let body = file.text else {
                    text += "\n\n(Attached file: \(file.path ?? file.name))"
                    continue
                }
                text += "\n\nFile \(file.name):\n````\n\(body)\n````"
            }
            // A reply that was only files still has to be in the history.
            if text.isEmpty, let made = message.steps?.filter(\.isFile), !made.isEmpty {
                text = "(Made \(made.compactMap(\.path).joined(separator: ", ")))"
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            result.append(ChatRequestMessage(role: message.role.rawValue, content: .text(text)))
        }
        return result
    }

    /// Without tools the reply itself is the file; the phone saves it.
    static let codeOnlyGuide = """
        When you write a complete file, put all of it in one code block and put its file name \
        behind the language, for example: ```html countdown.html


        """

    private func ask(in id: UUID) {
        guard let chat = conversation(id) else { return }
        var params = GenerationParams()
        params.chatTemplateKwargs = thinking.templateArguments
        if maxTokens > 0 { params.maxTokens = maxTokens }
        let request = ChatJobCreateRequest(
            model: nil,
            messages: Self.requestMessages(chat.messages,
                                           systemPrompt: (makesFiles ? "" : Self.codeOnlyGuide)
                                            + (chat.systemPrompt ?? systemPrompt)),
            params: params, conversationId: nil, messageId: nil, chatId: id.uuidString,
            tools: makesFiles ? ChatToolsRequest(alwaysRun: trusted.contains(id)) : nil)
        let reply = ChatMessage(role: .assistant, content: "", state: .streaming)
        edit(id) { $0.messages.append(reply) }
        sort()
        save()
        activeID = id
        NotificationService.requestAuthorizationIfNeeded()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await self.connection.call { try await $0.createJob(request) }
                if Task.isCancelled {
                    _ = try? await self.connection.call { try await $0.cancelJob(id: created.jobId) }
                    return
                }
                self.editMessage(reply.id, in: id) {
                    $0.jobId = created.jobId
                    $0.deltaOffset = 0
                }
                self.save()
                await self.follow(message: reply.id, in: id)
            } catch {
                guard !Task.isCancelled else { return }
                self.end(message: reply.id, in: id, state: .error(error.localizedDescription))
            }
        }
    }

    /// Reads the job's stream to its end, reattaching after every drop.
    private func follow(message: UUID, in id: UUID) async {
        var lastProgress = Date()
        while !Task.isCancelled {
            guard let current = conversation(id)?.messages.first(where: { $0.id == message }),
                  let job = current.jobId else { return }
            if let client = connection.client {
                do {
                    for try await event in client.streamJob(id: job, from: current.deltaOffset ?? 0) {
                        if Task.isCancelled { return }
                        reconnecting = false
                        lastProgress = Date()
                        switch event {
                        case .delta(let delta):
                            editMessage(message, in: id) {
                                $0.content += delta.c ?? ""
                                if let more = delta.r, !more.isEmpty {
                                    $0.reasoning = ($0.reasoning ?? "") + more
                                }
                                if let step = delta.e { $0.apply(step) }
                                $0.deltaOffset = delta.i + 1
                            }
                            if delta.e?.state == "waiting", !isForeground {
                                NotificationService.notify(
                                    title: conversation(id)?.title ?? "NexCore",
                                    body: "A script is waiting for your OK.")
                            }
                        case .stats(let stats):
                            liveSpeed = stats.tokensPerS
                        case .done(let done):
                            editMessage(message, in: id) {
                                $0.cutOff = done.finishReason == "length" ? true : nil
                            }
                            finish(message: message, in: id, stats: done.stats)
                            return
                        case .failed(let reason):
                            end(message: message, in: id, state: .error(
                                reason == "job not found"
                                ? "The laptop no longer has this reply. Ask again." : reason))
                            return
                        }
                    }
                } catch BridgeError.unauthorized {
                    end(message: message, in: id,
                        state: .error("This phone was signed out. Pair it again."))
                    return
                } catch {
                    // Dropped connection: fall through and try again.
                }
            }
            if Task.isCancelled { return }
            reconnecting = true
            save()
            // The laptop keeps the reply for two hours.
            if Date().timeIntervalSince(lastProgress) > 7200 {
                end(message: message, in: id, state: .interrupted)
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func finish(message: UUID, in id: UUID, stats: JobDoneStats?) {
        editMessage(message, in: id) {
            // Positions of files point into the text, so only touch it when
            // the model wrote its thoughts there.
            let split = ThinkSplitter.hasThinkBlock($0.content) && ($0.steps ?? []).isEmpty
                ? ThinkSplitter.split($0.content)
                : ThinkSplitter.Parts(reasoning: "", content: $0.content)
            $0.content = split.content
            if !split.reasoning.isEmpty {
                $0.reasoning = [$0.reasoning, split.reasoning].compactMap { $0 }
                    .joined(separator: "\n\n")
            }
            if let stats {
                $0.stats = GenerationStats(
                    ttftMs: stats.ttftMs.map { Int($0) }, tokensPerS: stats.tokensPerS,
                    completionTokens: stats.completionTokens,
                    promptTokens: stats.promptTokens, totalMs: stats.totalMs.map { Int($0) },
                    tokensEstimated: stats.tokensEstimated ?? false,
                    contextTokens: stats.contextTokens)
            }
        }
        end(message: message, in: id, state: .done)
        Haptics.success()
        if !isForeground {
            NotificationService.notify(title: conversation(id)?.title ?? "NexCore",
                                       body: "Your reply is ready.")
        }
    }

    private func end(message: UUID, in id: UUID, state: ChatMessage.State) {
        editMessage(message, in: id) {
            $0.state = state
            $0.closeSteps()
        }
        edit(id) { _ in }
        activeID = nil
        task = nil
        reconnecting = false
        liveSpeed = nil
        save()
        syncSoon()
    }

    func stop() {
        guard let id = activeID,
              let reply = conversation(id)?.messages.last(where: { $0.state == .streaming })
        else { return }
        task?.cancel()
        if let job = reply.jobId, let client = connection.client {
            Task { _ = try? await client.cancelJob(id: job) }
        }
        let empty = reply.content.isEmpty && (reply.steps ?? []).isEmpty
        end(message: reply.id, in: id, state: empty ? .error("Stopped") : .done)
    }

    /// After a relaunch: pick up a reply that was still being written.
    private func resumePending() {
        for chat in conversations {
            for message in chat.messages where message.state == .streaming {
                if message.jobId != nil, activeID == nil {
                    activeID = chat.id
                    task = Task { [weak self] in
                        await self?.follow(message: message.id, in: chat.id)
                    }
                } else {
                    editMessage(message.id, in: chat.id) { $0.state = .interrupted }
                }
            }
        }
    }

    // MARK: Same chats on every device

    /// Shortly after a change, so a few changes in a row are one sync.
    func syncSoon() {
        guard syncsChats else { return }
        waitingSync?.cancel()
        waitingSync = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    /// Runs on its own, so a screen that closes doesn't cut it off.
    func sync() async {
        if let syncing { return await syncing.value }
        guard syncsChats, connection.linkState.isConnected else { return }
        let run = Task { await exchange() }
        syncing = run
        await run.value
        syncing = nil
    }

    private func exchange() async {
        var put: [ChatRecord] = []
        var unreadable: Set<String> = []
        do {
            // Every round settles something; the limit is only a safety net.
            for _ in 0..<60 {
                let ready = conversations.filter { !$0.messages.isEmpty && !isBeingWritten($0) }
                let deleted = syncState.deleted
                let request = ChatSyncRequest(
                    have: Dictionary(uniqueKeysWithValues: ready.map {
                        ($0.id.uuidString, $0.updatedAt.timeIntervalSince1970)
                    }),
                    skip: conversations.filter(isBeingWritten).map(\.id.uuidString)
                        + unreadable,
                    deleted: deleted, put: put)
                let answer = try await connection.call { try await $0.syncChats(request) }
                let refused = Set(answer.conflicts.map(\.id))
                for record in put where !refused.contains(record.id) {
                    syncState.base[record.id] = record.updated
                }
                for (id, when) in deleted where syncState.deleted[id] == when {
                    syncState.deleted[id] = nil
                }
                for record in answer.newer + answer.conflicts where !take(record) {
                    unreadable.insert(record.id)
                }
                put = records(for: answer.wanted)
                if put.isEmpty && answer.newer.isEmpty && answer.conflicts.isEmpty { break }
            }
            sort()
            save()
            syncNote = "Synced at \(Date().formatted(date: .omitted, time: .shortened))."
        } catch BridgeError.httpStatus(404), BridgeError.server(code: "not_found", message: _) {
            syncNote = "Update the bridge first: Settings > Updates."
        } catch {
            save()
            syncNote = "Not synced: \(error.localizedDescription)"
        }
    }

    private func isBeingWritten(_ chat: Conversation) -> Bool {
        chat.id == activeID || chat.messages.contains { $0.state == .streaming }
    }

    /// The chats the laptop asked for, at most a few megabytes at a time.
    private func records(for ids: [String]) -> [ChatRecord] {
        var result: [ChatRecord] = []
        var size = 0
        for id in ids {
            guard let chat = conversation(UUID(uuidString: id)), !isBeingWritten(chat) else { continue }
            size += chat.messages.reduce(500) { total, message in
                total + message.content.utf8.count + (message.reasoning?.utf8.count ?? 0)
                    + message.attachments.reduce(300) { $0 + ($1.text?.utf8.count ?? 0) }
            }
            if size > 5_000_000 && !result.isEmpty { break }
            result.append(ChatRecord(id: id, updated: chat.updatedAt.timeIntervalSince1970,
                                     base: syncState.base[id], chat: chat))
        }
        return result
    }

    /// Takes over the laptop's version of a chat. False when this app can't
    /// read it.
    private func take(_ record: ChatRecord) -> Bool {
        guard let id = UUID(uuidString: record.id) else { return false }
        let mine = conversations.firstIndex { $0.id == id }
        if record.deleted == true {
            if let mine, !isBeingWritten(conversations[mine]),
               record.updated > conversations[mine].updatedAt.timeIntervalSince1970 {
                conversations.remove(at: mine)
            }
            syncState.base[record.id] = nil
            return true
        }
        guard var chat = record.chat, chat.id == id else { return false }
        // Deleted here while the answer was on its way.
        guard syncState.deleted[record.id] == nil else { return true }
        chat.updatedAt = Date(timeIntervalSince1970: record.updated)
        if let mine {
            let local = conversations[mine]
            guard !isBeingWritten(local) else { return true }
            let changedHere = ChatSyncState.isLater(local.updatedAt.timeIntervalSince1970,
                                                    than: syncState.base[record.id] ?? 0)
            if changedHere {
                chat = ChatMerge.merge(local, chat)
                chat.updatedAt = Self.next(after: chat.updatedAt)
            }
            conversations[mine] = chat
        } else {
            conversations.append(chat)
        }
        syncState.base[record.id] = record.updated
        return true
    }

    // MARK: Storage

    private func edit(_ id: UUID, touch: Bool = true, _ change: (inout Conversation) -> Void) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        change(&conversations[index])
        guard touch else { return }
        conversations[index].updatedAt = Self.next(after: conversations[index].updatedAt)
    }

    /// Now, but always later than the last change: another device's clock
    /// may be ahead, and an earlier time would lose against its version.
    private static func next(after last: Date) -> Date {
        max(Date(), last.addingTimeInterval(0.02))
    }

    /// Does not count as a change of the chat: a reply arrives in hundreds of
    /// pieces. `end` marks it once.
    private func editMessage(_ message: UUID, in id: UUID, _ change: (inout ChatMessage) -> Void) {
        edit(id, touch: false) { chat in
            guard let index = chat.messages.lastIndex(where: { $0.id == message }) else { return }
            change(&chat.messages[index])
        }
    }

    private func sort() {
        conversations.sort {
            $0.pinned != $1.pinned ? $0.pinned : $0.updatedAt > $1.updatedAt
        }
    }

    private func save() {
        let kept = conversations.filter { !$0.messages.isEmpty }
        guard let data = try? BridgeJSON.encoder.encode(kept) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? JSONEncoder().encode(syncState).write(to: syncURL, options: .atomic)
    }

    private var syncURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("sync.json")
    }

    private func load() {
        if let data = try? Data(contentsOf: syncURL),
           let saved = try? JSONDecoder().decode(ChatSyncState.self, from: data) {
            syncState = saved
        }
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? BridgeJSON.decoder.decode([Conversation].self, from: data) {
            conversations = saved
            return
        }
        // 3.0 kept a single chat; bring it along once.
        let oldKey = "chat.emergency.messages"
        if let data = defaults.data(forKey: oldKey),
           let messages = try? JSONDecoder().decode([ChatMessage].self, from: data),
           let first = messages.first {
            conversations = [Conversation(title: Self.title(for: first.content),
                                          messages: messages)]
            save()
            defaults.removeObject(forKey: oldKey)
        }
    }
}
