import Foundation

/// One chat as the laptop keeps it. `base` is the version this device last
/// had in common with the laptop.
struct ChatRecord: Codable {
    var id: String
    var updated: Double
    var base: Double?
    var deleted: Bool?
    var chat: Conversation?

    init(id: String, updated: Double, base: Double?, chat: Conversation) {
        self.id = id
        self.updated = updated
        self.base = base
        self.chat = chat
    }

    /// One unreadable chat must not stop all the others.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        updated = try values.decode(Double.self, forKey: .updated)
        base = nil
        deleted = try values.decodeIfPresent(Bool.self, forKey: .deleted)
        chat = try? values.decodeIfPresent(Conversation.self, forKey: .chat)
    }
}

/// POST /v1/chats/sync
struct ChatSyncRequest: Encodable {
    /// Chat id -> when it last changed.
    var have: [String: Double]
    /// Chats being written right now.
    var skip: [String]
    var deleted: [String: Double]
    var put: [ChatRecord]
}

struct ChatSyncResponse: Decodable {
    var newer: [ChatRecord]
    var wanted: [String]
    var conflicts: [ChatRecord]
    var more: Bool
}

/// What this device remembers about the laptop's copies.
struct ChatSyncState: Codable {
    var base: [String: Double] = [:]
    var deleted: [String: Double] = [:]

    /// The same tolerance as on the laptop: just above the rounding of `Date`.
    static func isLater(_ one: Double, than other: Double) -> Bool { one > other + 0.00001 }
}

enum ChatMerge {
    /// Both devices changed the same chat: keep every message of both. Title
    /// and pin come from the later change.
    static func merge(_ one: Conversation, _ other: Conversation) -> Conversation {
        let (later, earlier) = one.updatedAt >= other.updatedAt ? (one, other) : (other, one)
        var result = later
        let known = Set(later.messages.map(\.id))
        let missing = earlier.messages.filter { !known.contains($0.id) }
        guard !missing.isEmpty else { return result }
        result.messages = (later.messages + missing).enumerated()
            .sorted {
                $0.element.createdAt != $1.element.createdAt
                    ? $0.element.createdAt < $1.element.createdAt : $0.offset < $1.offset
            }
            .map(\.element)
        return result
    }
}
