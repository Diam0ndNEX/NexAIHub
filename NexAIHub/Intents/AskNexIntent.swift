import AppIntents
import Foundation

// MARK: - AskNexRequestStore

/// One-shot handoff from the "Ask NexCore" App Intent to the UI (M9). The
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

/// "Ask NexCore" — opens the app with the prompt prefilled in the composer;
/// optionally sends it right away (TASK.md M9, SWIFT_PITFALLS App Intents).
struct AskNexIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask NexCore"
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
    // M21 phase 3 item 7: only ONE AppShortcutsProvider is allowed
    // per app, so the M21 control shortcuts live here next to the
    // M9 "Ask NexCore" shortcut (their intents are in
    // NexControlIntents.swift).
    static var appShortcuts: [AppShortcut] = [
        AppShortcut(intent: AskNexIntent(),
                    phrases: ["Ask \(.applicationName)"],
                    shortTitle: "Ask NexCore",
                    systemImageName: "sparkles"),
        AppShortcut(
            intent: StartEverythingIntent(),
            phrases: [
                "Start everything with \(.applicationName)",
                "\(.applicationName) start everything"
            ],
            shortTitle: "Start everything",
            systemImageName: "power"),
        AppShortcut(
            intent: StopEverythingIntent(),
            phrases: [
                "Stop everything with \(.applicationName)",
                "\(.applicationName) stop everything"
            ],
            shortTitle: "Stop everything",
            systemImageName: "stop.circle"),
        AppShortcut(
            intent: LockLaptopIntent(),
            phrases: [
                "Lock my laptop with \(.applicationName)",
                "\(.applicationName) lock laptop"
            ],
            shortTitle: "Lock laptop",
            systemImageName: "lock.laptopcomputer"),
        AppShortcut(
            intent: LaptopStatusIntent(),
            phrases: [
                "What is the \(.applicationName) laptop status",
                "\(.applicationName) laptop status"
            ],
            shortTitle: "Laptop status",
            systemImageName: "laptopcomputer"),
        AppShortcut(
            intent: RestartBasaltIntent(),
            phrases: [
                "Restart Basalt with \(.applicationName)",
                "\(.applicationName) restart Basalt"
            ],
            shortTitle: "Restart Basalt",
            systemImageName: "arrow.clockwise"),
        AppShortcut(
            intent: RestartGatewayIntent(),
            phrases: [
                "Restart the Hermes gateway with \(.applicationName)",
                "\(.applicationName) restart gateway"
            ],
            shortTitle: "Restart gateway",
            systemImageName: "arrow.clockwise.circle"),
        AppShortcut(
            intent: RunSpeedTestIntent(),
            phrases: [
                "Run a speed test with \(.applicationName)",
                "\(.applicationName) speed test"
            ],
            shortTitle: "Speed test",
            systemImageName: "speedometer"),
        AppShortcut(
            intent: RunSavedCommandIntent(),
            phrases: [
                "Run a command with \(.applicationName)",
                "\(.applicationName) run command"
            ],
            shortTitle: "Run command",
            systemImageName: "terminal"),
        AppShortcut(
            intent: OpenTerminalIntent(),
            phrases: [
                "New terminal in \(.applicationName)",
                "Open a terminal with \(.applicationName)"
            ],
            shortTitle: "New terminal",
            systemImageName: "plus.rectangle")
    ]
}
