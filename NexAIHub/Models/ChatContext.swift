import Foundation

/// The older part of a chat in short, for the model. The messages stay in
/// the chat; only the model no longer gets them.
struct ChatSummary: Codable, Hashable {
    var text: String
    /// The last message that is covered.
    var through: UUID
    var at: Date
}

/// What the model gets with the next question, in named pieces.
struct ContextPiece: Hashable {
    enum Part: String, CaseIterable, Identifiable {
        case instructions, summary, questions, files, pictures, replies, draft
        var id: String { rawValue }

        var title: String {
            switch self {
            case .instructions: "Instructions"
            case .summary: "Summary of the older part"
            case .questions: "Your questions"
            case .files: "Attached files"
            case .pictures: "Pictures (about)"
            case .replies: "Replies"
            case .draft: "What you are typing"
            }
        }
    }

    var part: Part
    var text: String
    var message: UUID?
    /// Pictures can't be counted as text. A server uses roughly one token for
    /// 32 x 32 pixels, so about this much for one from the phone.
    static let pictureTokens = 1500
}

/// POST /v1/chat/count
struct ChatCountRequest: Encodable {
    var texts: [String]
    var chatId: String
    var tools: ChatToolsRequest?
}

struct ChatCountResponse: Codable {
    /// The tools and their explanation, which no message shows.
    var tools: Int
    var counts: [Int]
    /// False: the model wasn't there to count, so it is an estimate.
    var exact: Bool
    var limit: Int?
}

extension Conversation {
    /// The messages the model still gets.
    var remembered: ArraySlice<ChatMessage> {
        guard let summary, let index = messages.firstIndex(where: { $0.id == summary.through })
        else { return messages[...] }
        return messages[(index + 1)...]
    }

    func pieces(instructions: String, draft: String = "") -> [ContextPiece] {
        var pieces: [ContextPiece] = []
        func add(_ part: ContextPiece.Part, _ text: String, _ message: UUID? = nil) {
            if !text.isEmpty { pieces.append(ContextPiece(part: part, text: text, message: message)) }
        }
        add(.instructions, instructions)
        add(.summary, summary?.text ?? "")
        for message in remembered where message.state != .streaming {
            add(message.role == .user ? .questions : .replies, message.content, message.id)
            for file in message.attachments {
                add(file.isPicture ? .pictures : .files, file.text ?? file.name, message.id)
            }
        }
        add(.draft, draft)
        return pieces
    }

    /// Quick and rough, for the ring next to the text field.
    func roughTokens(instructions: String, tools: Bool) -> Int {
        let all = pieces(instructions: instructions)
        let bytes = all.reduce(0) { $0 + $1.text.utf8.count + 12 }
        let pictures = min(8, all.filter { $0.part == .pictures }.count)
        return bytes * 2 / 7 + pictures * ContextPiece.pictureTokens + (tools ? 700 : 0)
    }

    /// The message the summary ends at was removed: the model gets the rest
    /// of the messages again, so nothing is missing.
    mutating func dropLostSummary() {
        if let summary, !messages.contains(where: { $0.id == summary.through }) { self.summary = nil }
    }

    /// Up to where a chat is shortened: the last two questions stay as they
    /// are. Nil: too little to shorten.
    var shortenThrough: Int? {
        let questions = remembered.indices.filter { messages[$0].role == .user }
        guard questions.count > 2 else { return nil }
        return questions[questions.count - 2] - 1
    }
}

enum ChatTitle {
    /// The model's suggestion, cleaned. Nil when it isn't a title.
    static func clean(_ raw: String) -> String? {
        let line = ThinkSplitter.split(raw).content.split(whereSeparator: \.isNewline).first ?? ""
        let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t#*_\"'`.„“”:"))
        guard (2...70).contains(text.count) else { return nil }
        return text
    }
}
