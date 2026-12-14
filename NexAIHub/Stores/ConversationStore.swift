import Foundation
import Combine

// MARK: - Auto title helper

enum ConversationTitles {
    /// Title from the first user message: first non-empty line, trimmed,
    /// capped at 48 characters (TASK.md M4).
    static func autoTitle(from text: String) -> String {
        let line = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        let collapsed = line.components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.count <= 48 { return collapsed.isEmpty ? "New chat" : collapsed }
        let index = collapsed.index(collapsed.startIndex, offsetBy: 45)
        return String(collapsed[..<index]) + "..."
    }
}

// MARK: - Conversation display helpers

extension Conversation {
    /// "5m", "3h", "2d", then a short date (DESIGN.md chats list).
    var relativeTime: String {
        Self.relativeTime(updatedAt)
    }

    static func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        let formatted = formatter.localizedString(for: date, relativeTo: Date())
        if !formatted.isEmpty, !formatted.contains(",") { return formatted }
        let formatter2 = DateFormatter()
        let days = Calendar.current.dateComponents([.day], from: date, to: Date()).day ?? 0
        formatter2.dateFormat = days < 365 ? "d MMM" : "d MMM yy"
        return formatter2.string(from: date)
    }

    /// Preview of the last message for the list row (2 lines in the view).
    var lastMessagePreview: String {
        guard let last = messages.last else { return "" }
        let text = last.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return last.role == .assistant ? "Thinking..." : "Attachment"
        }
        let prefix = last.role == .user ? "You: " : ""
        return prefix + text.replacingOccurrences(of: "\n", with: " ")
    }

    /// True while any message is still streaming (animated dot in the row).
    var isStreamingChat: Bool {
        messages.contains { $0.state == .streaming }
    }
}

// MARK: - ConversationStore

/// List + JSON persistence, one file per conversation
/// (`Application Support/Conversations/<id>.json`, ARCHITECTURE.md section 3).
/// Atomic writes, debounced 0.5 s while streaming, on a background task.
@MainActor
final class ConversationStore: ObservableObject {
    @Published private(set) var conversations: [Conversation] = []
    @Published private(set) var isLoading = false
    @Published var searchText = ""

    private let directory: URL
    private var saveTasks: [UUID: Task<Void, Never>] = [:]

    init(directory: URL? = nil) {
        let base = directory ?? Self.defaultDirectory()
        self.directory = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Conversations", isDirectory: true)
    }

    // MARK: - Load

    /// Decodes all conversation files at launch (fine for < 2000 chats).
    func load() {
        isLoading = true
        let dir = directory
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir,
                                                                 includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "json" } ?? []
        var loaded: [Conversation] = []
        for url in urls {
            if let data = try? Data(contentsOf: url),
               let conversation = try? BridgeJSON.decoder.decode(Conversation.self, from: data) {
                loaded.append(conversation)
            }
        }
        conversations = loaded.sorted { $0.updatedAt > $1.updatedAt }
        isLoading = false
    }

    // MARK: - Queries

    func conversation(id: UUID?) -> Conversation? {
        guard let id else { return nil }
        return conversations.first(where: { $0.id == id })
    }

    /// Visible (not tombstoned) conversations, newest first.
    var visibleConversations: [Conversation] {
        conversations.filter { !$0.deleted }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Search over titles and message content.
    func filteredConversations() -> [Conversation] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return visibleConversations }
        return visibleConversations.filter { conversation in
            if conversation.title.lowercased().contains(query) { return true }
            return conversation.messages.contains {
                $0.content.lowercased().contains(query)
            }
        }
    }

    // MARK: - Mutations

    /// Creates a new chat, persists it and returns it.
    @discardableResult
    func newConversation(model: String? = nil) -> Conversation {
        var conversation = Conversation(title: "New chat", model: model)
        conversation.updatedAt = Date()
        conversations.insert(conversation, at: 0)
        save(conversation, debounce: false)
        return conversation
    }

    /// Updates a conversation in the list and persists it (debounced).
    func update(_ conversation: Conversation, debounce: Bool = true) {
        var updated = conversation
        updated.updatedAt = Date()
        if let index = conversations.firstIndex(where: { $0.id == updated.id }) {
            conversations[index] = updated
        } else {
            conversations.insert(updated, at: 0)
        }
        save(updated, debounce: debounce)
    }

    func rename(id: UUID, title: String) {
        guard let conversation = conversation(id: id),
              !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        var updated = conversation
        updated.title = title.trimmingCharacters(in: .whitespaces)
        update(updated)
    }

    func togglePin(id: UUID) {
        guard let conversation = conversation(id: id) else { return }
        var updated = conversation
        updated.pinned.toggle()
        update(updated)
    }

    func setModel(id: UUID, model: String?) {
        guard let conversation = conversation(id: id) else { return }
        var updated = conversation
        updated.model = model
        update(updated)
    }

    /// Marks deleted (tombstone kept for sync); undo restores it.
    func delete(id: UUID) {
        guard let conversation = conversation(id: id) else { return }
        var updated = conversation
        updated.deleted = true
        update(updated)
    }

    func undoDelete(id: UUID) {
        guard let conversation = conversation(id: id) else { return }
        var updated = conversation
        updated.deleted = false
        update(updated)
    }

    // MARK: - Persistence

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func save(_ conversation: Conversation, debounce: Bool) {
        if debounce {
            saveTasks[conversation.id]?.cancel()
            let id = conversation.id
            saveTasks[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                self.saveTasks[id] = nil
                self.writeNow(conversation)
            }
        } else {
            writeNow(conversation)
        }
    }

    private func writeNow(_ conversation: Conversation) {
        guard let data = try? BridgeJSON.encoder.encode(conversation) else { return }
        let url = fileURL(for: conversation.id)
        Task.detached {
            _ = try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Sections (pure, unit tested)

struct ConversationSection: Identifiable {
    var id: String
    var title: String
    var items: [Conversation]
}

enum ConversationSections {
    /// Pinned / Today / Yesterday / Previous 7 days / Older (DESIGN.md).
    /// Input is expected newest-first; empty sections are dropped.
    static func build(from conversations: [Conversation], now: Date = Date()) -> [ConversationSection] {
        let calendar = Calendar.current
        guard let startOfToday = calendar.date(bySettingHour: 0, minute: 0, second: 0,
                                               of: now),
              let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday),
              let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday)
        else {
            return [ConversationSection(id: "all", title: "All", items: conversations)]
        }

        var pinned: [Conversation] = []
        var today: [Conversation] = []
        var yesterday: [Conversation] = []
        var week: [Conversation] = []
        var older: [Conversation] = []

        for conversation in conversations {
            if conversation.pinned {
                pinned.append(conversation)
            } else if conversation.updatedAt >= startOfToday {
                today.append(conversation)
            } else if conversation.updatedAt >= startOfYesterday {
                yesterday.append(conversation)
            } else if conversation.updatedAt >= startOfWeek {
                week.append(conversation)
            } else {
                older.append(conversation)
            }
        }

        var sections: [ConversationSection] = []
        if !pinned.isEmpty { sections.append(ConversationSection(id: "pinned", title: "Pinned", items: pinned)) }
        if !today.isEmpty { sections.append(ConversationSection(id: "today", title: "Today", items: today)) }
        if !yesterday.isEmpty { sections.append(ConversationSection(id: "yesterday", title: "Yesterday", items: yesterday)) }
        if !week.isEmpty { sections.append(ConversationSection(id: "week", title: "Previous 7 days", items: week)) }
        if !older.isEmpty { sections.append(ConversationSection(id: "older", title: "Older", items: older)) }
        return sections
    }
}