import Foundation

// MARK: - Attachment

struct Attachment: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case text
        case image
    }

    var id: UUID
    var kind: Kind
    var name: String
    var text: String?              // for .text attachments
    var imageFile: String?         // file name in Application Support/Images
}

// MARK: - GenerationStats

struct GenerationStats: Codable, Hashable {
    var ttftMs: Int?
    var tokensPerS: Double?
    var completionTokens: Int?
    var promptTokens: Int?
    var totalMs: Int?
    var tokensEstimated: Bool = false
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

        var wireName: String {
            switch self {
            case .done: "done"
            case .streaming: "streaming"
            case .error: "error"
            }
        }

        var errorMessage: String? {
            switch self {
            case .error(let message): message
            default: nil
            }
        }

        init(wireName: String, errorMessage: String?) {
            switch wireName {
            case "streaming": self = .streaming
            case "error": self = .error(errorMessage ?? "Unknown error")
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
    var state: State

    private enum CodingKeys: String, CodingKey {
        case id, role, content, reasoning, attachments, createdAt
        case model, stats, jobId, state, errorMessage
    }

    init(id: UUID = UUID(), role: Role, content: String, reasoning: String? = nil,
         attachments: [Attachment] = [], createdAt: Date = Date(), model: String? = nil,
         stats: GenerationStats? = nil, jobId: String? = nil, state: State = .done) {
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
        let stateName = (try? c.decode(String.self, forKey: .state)) ?? "done"
        let errMsg = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        state = State(wireName: stateName, errorMessage: errMsg)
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
        try c.encode(state.wireName, forKey: .state)
        try c.encodeIfPresent(state.errorMessage, forKey: .errorMessage)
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