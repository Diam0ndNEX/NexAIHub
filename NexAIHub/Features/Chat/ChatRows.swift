import SwiftUI

/// A reply prepared for the screen. Parsing a long one takes a moment, so
/// it is done once, and away from the main thread.
struct PreparedReply: Sendable {
    var content = ""
    var blocks: [MDBlock] = []
    /// The thoughts in pieces, so only the visible ones are laid out.
    var thoughts: [String] = []

    static func make(content raw: String, reasoning: String?) -> PreparedReply {
        // Some models write their thoughts into the text itself.
        let split = ThinkSplitter.split(raw)
        let thoughts = [reasoning ?? "", split.reasoning].filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return PreparedReply(content: split.content,
                             blocks: MarkdownParser.parse(split.content).flatMap(inParts),
                             thoughts: pieces(of: thoughts))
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

    private static func isFresh(_ message: ChatMessage) -> Bool {
        guard let entry = entries[message.id] else { return false }
        return entry.size == size(message) && (entry.finished || message.state == .streaming)
    }

    /// Nil: a long reply that still has to be prepared.
    static func reply(for message: ChatMessage) -> PreparedReply? {
        if isFresh(message) { return entries[message.id]?.reply }
        let size = size(message)
        if message.state == .streaming {
            // Often enough to look live; less often the longer it gets.
            if let entry = entries[message.id],
               Date().timeIntervalSince(entry.at) < max(0.1, Double(size) / 80_000) {
                return entry.reply
            }
        } else if size > smallSize {
            return entries[message.id]?.reply
        }
        let reply = PreparedReply.make(content: message.content, reasoning: message.reasoning)
        store(reply, for: message)
        return reply
    }

    static func needsPreparing(_ message: ChatMessage) -> Bool {
        message.role != .user && message.state != .streaming
            && size(message) > smallSize && !isFresh(message)
    }

    static func prepare(_ message: ChatMessage) async {
        let reply = await Task.detached(priority: .userInitiated) {
            PreparedReply.make(content: message.content, reasoning: message.reasoning)
        }.value
        store(reply, for: message)
    }

    private static func store(_ reply: PreparedReply, for message: ChatMessage) {
        if entries.count >= 300, entries[message.id] == nil, let any = entries.keys.first {
            entries[any] = nil
        }
        entries[message.id] = Entry(size: size(message), finished: message.state != .streaming,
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
        case preparing
        case footer(content: String, last: Bool)
    }

    var id: String
    var message: ChatMessage
    var kind: Kind
    /// First row of a message: more space above.
    var starts = false

    @MainActor
    static func rows(for messages: [ChatMessage], openThoughts: Set<UUID>) -> [ChatRow] {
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
                    for (index, block) in reply.blocks.enumerated() {
                        add("b\(index)", .block(block, streaming: streaming))
                    }
                } else {
                    add("preparing", .preparing)
                }
                add("footer", .footer(content: reply?.content ?? message.content,
                                      last: message.id == messages.last?.id))
            }
            if rows.count > first { rows[first].starts = first > 0 }
        }
        return rows
    }
}
