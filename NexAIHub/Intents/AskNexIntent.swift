import AppIntents
import Foundation

// MARK: - AskNexRequestStore

/// One-shot handoff from the "Ask Nex AI" App Intent to the UI (M9). The
/// intent writes `pending`; MainTabView consumes and clears it.
@MainActor
final class AskNexRequestStore: ObservableObject {
    static let shared = AskNexRequestStore()

    struct Request: Identifiable, Equatable {
        var id = UUID()
        var prompt: String
        var sendNow: Bool
    }

    @Published private(set) var pending: Request?

    func submit(prompt: String, sendNow: Bool) {
        pending = Request(prompt: prompt, sendNow: sendNow)
    }

    func clear() { pending = nil }
}

// MARK: - AskNexIntent

/// "Ask Nex AI" — opens the app with the prompt prefilled in the composer;
/// optionally sends it right away (TASK.md M9, SWIFT_PITFALLS App Intents).
struct AskNexIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Nex AI"
    static var openAppWhenRun = true

    @Parameter(title: "Prompt")
    var prompt: String

    @Parameter(title: "Send immediately")
    var sendImmediately: Bool?

    func perform() async throws -> some IntentResult {
        await AskNexRequestStore.shared.submit(prompt: prompt,
                                               sendNow: sendImmediately ?? false)
        return .result()
    }
}

struct NexShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] = [
        AppShortcut(intent: AskNexIntent(),
                    phrases: ["Ask \(.applicationName)"],
                    shortTitle: "Ask Nex AI",
                    systemImageName: "sparkles")
    ]
}
