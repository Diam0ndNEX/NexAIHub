import SwiftUI

/// A reply prepared for the screen. Parsing a long one takes a moment, so
/// it is done once, and away from the main thread.
struct PreparedReply: Sendable {
    var content = ""
    /// The text cut where the model made a file or used a tool:
    /// `sections[i]` comes before the steps at `cuts[i]`.
    var sections: [[MDBlock]] = []
    var cuts: [Int] = []
    /// The thoughts in pieces, so only the visible ones are laid out.
    var thoughts: [String] = []

    static func make(content raw: String, reasoning: String?, cuts: [Int] = []) -> PreparedReply {
        var thoughts = [reasoning ?? ""]
        var content: [String] = []
        var sections: [[MDBlock]] = []
        let bytes = Array(raw.utf8)
        let ends = cuts.map { min(max($0, 0), bytes.count) } + [bytes.count]
        var start = 0
        for end in ends {
            let part = String(decoding: bytes[start..<max(start, end)], as: UTF8.self)
            start = max(start, end)
            // Some models write their thoughts into the text itself.
            let split = ThinkSplitter.split(part)
            thoughts.append(split.reasoning)
            if !split.content.isEmpty { content.append(split.content) }
            sections.append(MarkdownParser.parse(split.content).flatMap(inParts))
        }
        return PreparedReply(
            content: content.joined(separator: "\n\n"), sections: sections, cuts: cuts,
            thoughts: pieces(of: thoughts.filter { !$0.isEmpty }.joined(separator: "\n\n")))
    }

    /// Lines grouped to about 1,500 characters.
    static func pieces(of text: String, size: Int = 1500) -> [String] {
        guard text.utf8.count > size else { return text.isEmpty ? [] : [text] }
        var result: [String] = []
        var current: [Substring] = []
        var length = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            current.append(line)
            length += line.utf8.count + 1
            if length >= size {
                result.append(current.joined(separator: "\n"))
                current = []
                length = 0
            }
        }
        if !current.isEmpty { result.append(current.joined(separator: "\n")) }
        return result
    }

    /// Numbered lists stay whole, because each part would start at 1.
    private static func inParts(_ block: MDBlock) -> [MDBlock] {
        guard case .list(false, let items) = block, items.count > 30 else { return [block] }
        return stride(from: 0, to: items.count, by: 20).map {
            .list(ordered: false, items: Array(items[$0..<min($0 + 20, items.count)]))
        }
    }
}

/// Prepared replies by message.
@MainActor
enum ReplyCache {
    private struct Entry {
        var size: Int
        var cuts: [Int]
        var finished: Bool
        var at: Date
        var reply: PreparedReply
    }

    private static var entries: [UUID: Entry] = [:]
    /// Shorter replies are quicker to parse than to wait for.
    static let smallSize = 12_000

    private static func size(_ message: ChatMessage) -> Int {
        message.content.utf8.count + (message.reasoning?.utf8.count ?? 0)
    }

    private static func cuts(_ message: ChatMessage) -> [Int] {
        Set((message.steps ?? []).map { $0.at ?? 0 }).sorted()
    }

    private static func isFresh(_ message: ChatMessage) -> Bool {
        guard let entry = entries[message.id] else { return false }
        return entry.size == size(message) && entry.cuts == cuts(message)
            && (entry.finished || message.state == .streaming)
    }

    static func clear() { entries = [:] }

    /// Nil: a long reply that still has to be prepared.
    static func reply(for message: ChatMessage) -> PreparedReply? {
        if isFresh(message) { return entries[message.id]?.reply }
        let size = size(message)
        if message.state == .streaming {
            // Often enough to look live; less often the longer it gets.
            if let entry = entries[message.id], entry.cuts == cuts(message),
               Date().timeIntervalSince(entry.at) < max(0.1, Double(size) / 80_000) {
                return entry.reply
            }
        } else if size > smallSize {
            return entries[message.id]?.reply
        }
        let reply = PreparedReply.make(content: message.content, reasoning: message.reasoning,
                                       cuts: cuts(message))
        store(reply, for: message)
        return reply
    }

    static func needsPreparing(_ message: ChatMessage) -> Bool {
        message.role != .user && message.state != .streaming
            && size(message) > smallSize && !isFresh(message)
    }

    static func prepare(_ message: ChatMessage) async {
        let cuts = cuts(message)
        let reply = await Task.detached(priority: .userInitiated) {
            PreparedReply.make(content: message.content, reasoning: message.reasoning, cuts: cuts)
        }.value
        store(reply, for: message)
    }

    private static func store(_ reply: PreparedReply, for message: ChatMessage) {
        if entries.count >= 300, entries[message.id] == nil, let any = entries.keys.first {
            entries[any] = nil
        }
        entries[message.id] = Entry(size: size(message), cuts: reply.cuts,
                                    finished: message.state != .streaming,
                                    at: Date(), reply: reply)
    }
}

/// One line of the chat screen. A long reply is many rows, so the list only
/// lays out what is on the screen.
struct ChatRow: Identifiable {
    enum Kind {
        case question
        case thoughtsHeader(open: Bool, live: Bool)
        case thoughts(String)
        case block(MDBlock, streaming: Bool)
        case step(ChatStep)
        case preparing
        /// The older part ends here; the model only has its summary.
        case shortened
        case footer(content: String, last: Bool)
    }

    var id: String
    var message: ChatMessage
    var kind: Kind
    /// First row of a message: more space above.
    var starts = false

    /// What "Find" looks through.
    var searchText: String {
        switch kind {
        case .question: message.content
        case .block(let block, _): block.plainText
        case .step(let step): step.title
        case .thoughts(let text): text
        default: ""
        }
    }

    @MainActor
    static func rows(for messages: [ChatMessage], openThoughts: Set<UUID>,
                     shortenedAt: UUID? = nil) -> [ChatRow] {
        var rows: [ChatRow] = []
        for message in messages {
            let first = rows.count
            func add(_ name: String, _ kind: Kind) {
                rows.append(ChatRow(id: "\(message.id)-\(name)", message: message, kind: kind))
            }
            if message.role == .user {
                add("question", .question)
            } else {
                let streaming = message.state == .streaming
                let reply = ReplyCache.reply(for: message)
                if let reply {
                    if !reply.thoughts.isEmpty {
                        let open = openThoughts.contains(message.id)
                        add("thoughts", .thoughtsHeader(open: open,
                                                        live: streaming && reply.content.isEmpty))
                        if open {
                            for (index, piece) in reply.thoughts.enumerated() {
                                add("t\(index)", .thoughts(piece))
                            }
                        }
                    }
                    for (part, blocks) in reply.sections.enumerated() {
                        for (index, block) in blocks.enumerated() {
                            add("b\(part)-\(index)", .block(block, streaming: streaming))
                        }
                        guard part < reply.cuts.count else { continue }
                        for step in message.steps ?? [] where (step.at ?? 0) == reply.cuts[part] {
                            add("s-\(step.id)", .step(step))
                        }
                    }
                } else {
                    add("preparing", .preparing)
                }
                add("footer", .footer(content: reply?.content ?? message.content,
                                      last: message.id == messages.last?.id))
            }
            if rows.count > first { rows[first].starts = first > 0 }
            if message.id == shortenedAt { add("shortened", .shortened) }
        }
        return rows
    }
}
