import Foundation

/// What the screens showed last. iOS closes apps in the background when it
/// needs memory; with this the app comes back as it was and then updates,
/// instead of starting empty.
struct LastSeen: Codable {
    var saved = Date()
    var services: [ServiceInfo] = []
    var sample: SystemSample?
    var history: [SystemSample] = []
    var commands: [CommandInfo] = []
    var speed: ModelSpeedSample?
    var speeds: [ModelSpeedSample] = []
    var stack: StackState?
    var timeline: [TimelineEvent] = []
    var usage: [UsageDay] = []
    var checks: [CheckItem]?
    var status: StatusInfo?
    var updates: UpdatesState?

    /// Older than this says nothing about the laptop any more.
    static let maxAge: TimeInterval = 30 * 24 * 3600

    static var file: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("last-seen.json")
    }

    func write(to file: URL = LastSeen.file) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func read(from file: URL = LastSeen.file) -> LastSeen? {
        guard let data = try? Data(contentsOf: file),
              let seen = try? JSONDecoder().decode(LastSeen.self, from: data),
              Date().timeIntervalSince(seen.saved) < maxAge else { return nil }
        return seen
    }
}
