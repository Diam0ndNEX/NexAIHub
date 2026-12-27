import Combine
import Foundation

struct SharedValue: Codable, Equatable {
    var v: JSONValue
    /// When it was changed, in seconds.
    var t: Double
}

struct SharedSettings: Codable {
    var values: [String: SharedValue]
}

/// Keeps the settings that belong to the person, not to one device, the same
/// everywhere. For each of them the later change wins.
///
/// Not shared on purpose: app lock, notifications, text sizes and haptics.
@MainActor
final class SettingsSync {
    private struct Item {
        /// The same key in UserDefaults and on the laptop.
        var key: String
        var read: () -> JSONValue
        var write: (JSONValue) -> Void
    }

    private static let stateKey = "settings.sync"
    private let connection: ConnectionManager
    private let chat: ChatStore
    private let defaults: UserDefaults
    private let items: [Item]
    private var known: [String: SharedValue]
    private var watchers: Set<AnyCancellable> = []
    private var waiting: Task<Void, Never>?
    private var running: Task<Void, Never>?

    init(settings: SettingsStore, chat: ChatStore, connection: ConnectionManager,
         defaults: UserDefaults = .standard) {
        self.connection = connection
        self.chat = chat
        self.defaults = defaults
        items = [
            Item(key: "settings.accent", read: { .string(settings.accentPreset.rawValue) }) {
                if case .string(let raw) = $0, let value = AccentPreset(rawValue: raw) {
                    settings.accentPreset = value
                }
            },
            Item(key: "settings.themePreference", read: { .string(settings.themePreference.rawValue) }) {
                if case .string(let raw) = $0, let value = ThemePreference(rawValue: raw) {
                    settings.themePreference = value
                }
            },
            Item(key: "settings.pinnedCommands",
                 read: { .array(settings.pinnedCommands.map(JSONValue.string)) }) {
                guard case .array(let list) = $0 else { return }
                settings.pinnedCommands = list.compactMap {
                    if case .string(let id) = $0 { return id }
                    return nil
                }
            },
            Item(key: "chat.systemPrompt", read: { .string(chat.systemPrompt) }) {
                if case .string(let text) = $0 { chat.systemPrompt = text }
            },
            Item(key: "chat.thinkingLevel", read: { .string(chat.thinking.rawValue) }) {
                if case .string(let raw) = $0, let value = ThinkingLevel(rawValue: raw) {
                    chat.thinking = value
                }
            },
            Item(key: "chat.makesFiles", read: { .bool(chat.makesFiles) }) {
                if case .bool(let value) = $0 { chat.makesFiles = value }
            },
            Item(key: "chat.writesTitles", read: { .bool(chat.writesTitles) }) {
                if case .bool(let value) = $0 { chat.writesTitles = value }
            },
            Item(key: "chat.prompts", read: {
                .array(chat.prompts.map {
                    .object(["id": .string($0.id.uuidString), "title": .string($0.title),
                             "text": .string($0.text)])
                })
            }) {
                guard case .array(let list) = $0 else { return }
                chat.prompts = list.compactMap {
                    guard case .object(let item) = $0, case .string(let raw)? = item["id"],
                          case .string(let title)? = item["title"],
                          case .string(let text)? = item["text"],
                          let id = UUID(uuidString: raw) else { return nil }
                    return SavedPrompt(id: id, title: title, text: text)
                }
            },
            Item(key: "chat.maxTokens", read: { .int(chat.maxTokens) }) {
                if case .int(let value) = $0, value >= 0 { chat.maxTokens = value }
            },
        ]
        let saved = defaults.data(forKey: Self.stateKey)
            .flatMap { try? JSONDecoder().decode([String: SharedValue].self, from: $0) }
        known = saved ?? [:]
        if saved == nil {
            // Chosen before this version: counts, but any later change wins.
            for item in items where defaults.object(forKey: item.key) != nil {
                known[item.key] = SharedValue(v: item.read(), t: 1)
            }
            store()
        }
        settings.objectWillChange.sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$systemPrompt.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$thinking.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$maxTokens.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$makesFiles.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$writesTitles.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$prompts.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        chat.$syncsChats.dropFirst().sink { [weak self] _ in self?.soon() }.store(in: &watchers)
        connection.$linkState.map(\.isConnected).removeDuplicates().sink { [weak self] connected in
            if connected { self?.soon() }
        }.store(in: &watchers)
    }

    func soon() {
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    func sync() async {
        noteChanges()
        while let running { await running.value }
        guard chat.syncsChats, connection.linkState.isConnected else { return }
        // Cleared by the task itself, see ChatStore.sync().
        let run = Task {
            await exchange()
            running = nil
        }
        running = run
        await run.value
    }

    /// Everything that differs from what was last known was changed here.
    private func noteChanges() {
        var changed = false
        for item in items {
            let value = item.read()
            if let old = known[item.key] {
                guard old.v != value else { continue }
            } else if defaults.object(forKey: item.key) == nil {
                continue
            }
            known[item.key] = SharedValue(v: value, t: Date().timeIntervalSince1970)
            changed = true
        }
        if changed { store() }
    }

    private func exchange() async {
        let sent = SharedSettings(values: known)
        // An older bridge doesn't know this; chats already say so.
        guard let answer = try? await connection.call({ try await $0.syncSettings(sent) })
        else { return }
        noteChanges()
        for item in items {
            guard let theirs = answer.values[item.key],
                  ChatSyncState.isLater(theirs.t, than: known[item.key]?.t ?? 0) else { continue }
            if item.read() != theirs.v { item.write(theirs.v) }
            // What was really taken over: an unknown value changes nothing.
            known[item.key] = SharedValue(v: item.read(), t: theirs.t)
        }
        store()
    }

    private func store() {
        if let data = try? JSONEncoder().encode(known) {
            defaults.set(data, forKey: Self.stateKey)
        }
    }
}
