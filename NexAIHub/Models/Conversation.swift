import Foundation

// MARK: - Attachment

struct Attachment: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case text
        case image
        /// Any other type: it lies in the chat's folder on the laptop.
        case file
    }

    var id: UUID
    var kind: Kind
    var name: String
    var text: String?              // for .text attachments
    var imageFile: String?         // file name in Application Support/Images
    /// 4.3: its name in the chat's folder on the laptop.
    var path: String?

    /// The model gets to see it, not only its name.
    var isPicture: Bool {
        guard let path, kind != .text else { return false }
        return ["jpg", "jpeg", "png", "webp"].contains((path as NSString).pathExtension.lowercased())
    }
}

// MARK: - GenerationStats

struct GenerationStats: Codable, Hashable {
    var ttftMs: Int?
    var tokensPerS: Double?
    var completionTokens: Int?
    var promptTokens: Int?
    var totalMs: Int?
    var tokensEstimated: Bool = false
    /// 4.3: how full the model's memory is after this reply.
    var contextTokens: Int?
}

// MARK: - GenerationParams

/// Sampling parameters (used by Conversation.params and chat jobs).
/// Was defined in the deleted Preset.swift; kept here because the
/// Conversation model still carries them.
struct GenerationParams: Codable, Hashable {
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repeatPenalty: Double?
    var maxTokens: Int?
    /// M21 phase 2: forwarded as "chat_template_kwargs" (llama-server
    /// style) — e.g. {"enable_thinking": true} for the thinking
    /// toggle. Servers that don't know the key ignore it.
    var chatTemplateKwargs: [String: JSONValue]?

    static let empty = GenerationParams()

    var isEmpty: Bool {
        temperature == nil && topP == nil && topK == nil
            && minP == nil && repeatPenalty == nil && maxTokens == nil
            && chatTemplateKwargs == nil
    }
}

// MARK: - ChatMessage

struct ChatMessage: Codable, Identifiable, Hashable {
    enum Role: String, Codable {
        case system
        case user
        case assistant
    }

    /// `.done`, `.streaming` or `.error(message)`. Wire format: `state`
    /// string ("done"/"streaming"/"error") + optional `error_message`.
    enum State: Hashable {
        case done
        case streaming
        case error(String)
        case interrupted

        var wireName: String {
            switch self {
            case .done: "done"
            case .streaming: "streaming"
            case .error: "error"
            case .interrupted: "interrupted"
            }
        }

        var errorMessage: String? {
            switch self {
            case .error(let message): message
            case .interrupted: "Interrupted"
            default: nil
            }
        }

        init(wireName: String, errorMessage: String?) {
            switch wireName {
            case "streaming": self = .streaming
            case "error": self = .error(errorMessage ?? "Unknown error")
            case "interrupted": self = .interrupted
            default: self = .done
            }
        }
    }

    var id: UUID
    var role: Role
    var content: String            // final visible text (think tags removed)
    var reasoning: String?
    var attachments: [Attachment]
    var createdAt: Date
    var model: String?
    var stats: GenerationStats?
    var jobId: String?             // while generating / for resume
    /// Last delivered stream delta index; persisted so a relaunch can
    /// re-attach at the right offset instead of replaying (M11).
    var deltaOffset: Int?
    var state: State
    /// 4.3: files made and tools used, in order.
    var steps: [ChatStep]?
    /// 4.3: the length limit ended this reply.
    var cutOff: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, role, content, reasoning, attachments, createdAt
        case model, stats, jobId, state, errorMessage, deltaOffset, steps, cutOff
    }

    init(id: UUID = UUID(), role: Role, content: String, reasoning: String? = nil,
         attachments: [Attachment] = [], createdAt: Date = Date(), model: String? = nil,
         stats: GenerationStats? = nil, jobId: String? = nil, state: State = .done,
         deltaOffset: Int? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.attachments = attachments
        self.createdAt = createdAt
        self.model = model
        self.stats = stats
        self.jobId = jobId
        self.state = state
        self.deltaOffset = deltaOffset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        role = try c.decode(Role.self, forKey: .role)
        content = (try? c.decode(String.self, forKey: .content)) ?? ""
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        attachments = (try? c.decode([Attachment].self, forKey: .attachments)) ?? []
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        stats = try c.decodeIfPresent(GenerationStats.self, forKey: .stats)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId)
        deltaOffset = try c.decodeIfPresent(Int.self, forKey: .deltaOffset)
        let stateName = (try? c.decode(String.self, forKey: .state)) ?? "done"
        let errMsg = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        state = State(wireName: stateName, errorMessage: errMsg)
        steps = try? c.decodeIfPresent([ChatStep].self, forKey: .steps)
        cutOff = try? c.decodeIfPresent(Bool.self, forKey: .cutOff)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(content, forKey: .content)
        try c.encodeIfPresent(reasoning, forKey: .reasoning)
        try c.encode(attachments, forKey: .attachments)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(stats, forKey: .stats)
        try c.encodeIfPresent(jobId, forKey: .jobId)
        try c.encodeIfPresent(deltaOffset, forKey: .deltaOffset)
        try c.encode(state.wireName, forKey: .state)
        try c.encodeIfPresent(state.errorMessage, forKey: .errorMessage)
        try c.encodeIfPresent(steps, forKey: .steps)
        try c.encodeIfPresent(cutOff, forKey: .cutOff)
    }
}

// MARK: - Conversation

struct Conversation: Codable, Identifiable, Hashable {
    var id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var pinned: Bool
    var deleted: Bool              // tombstone for sync
    var model: String?             // model key
    var presetID: UUID?
    var params: GenerationParams?  // per-chat override
    var systemPrompt: String?
    var messages: [ChatMessage]
    /// 4.4: stands for the older messages.
    var summary: ChatSummary?

    init(id: UUID = UUID(), title: String = "New chat", createdAt: Date = Date(),
         updatedAt: Date = Date(), pinned: Bool = false, deleted: Bool = false,
         model: String? = nil, presetID: UUID? = nil, params: GenerationParams? = nil,
         systemPrompt: String? = nil, messages: [ChatMessage] = []) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.pinned = pinned
        self.deleted = deleted
        self.model = model
        self.presetID = presetID
        self.params = params
        self.systemPrompt = systemPrompt
        self.messages = messages
    }

    /// Identity by id only (ARCHITECTURE.md section 2).
    static func == (lhs: Conversation, rhs: Conversation) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var lastMessage: ChatMessage? { messages.last }
}