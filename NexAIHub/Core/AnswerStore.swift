import Foundation

/// The last answers of the laptop, kept on this device, so that there is
/// something to read while it can't be reached. Only what one looks at:
/// never the clipboard, file contents, devices, tokens or what is typed.
final class AnswerStore: @unchecked Sendable {
    static let shared = AnswerStore(folder: (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory).appendingPathComponent("answers", isDirectory: true))

    private static let paths = ["status", "system", "services", "stack", "timeline", "usage", "checkup", "updates", "commands", "schedules",
                                "automations", "model/speed", "engines", "inside", "files/places", "files/list", "files/keeps", "files/info",
                                "projects", "speedtest", "watchdog", "keepawake", "processes", "logs", "power", "hermes"]
    private static let never = ["/v1/system/stream", "/v1/engines/run", "/v1/logs/search"]
    private static let mostFiles = 500
    private static let mostBytes = 30_000_000
    private static let largest = 3_000_000
    /// The same page asks every few seconds; the disk needs it less often.
    private static let pause: TimeInterval = 10

    private let folder: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "nex.answers", qos: .utility)
    /// Not on the disk yet.
    private var waiting: [URL: (data: Data, at: Date)] = [:]
    private var written: [URL: Date] = [:]
    private var newest: [String: Date] = [:]

    init(folder: URL) {
        self.folder = folder
        queue.async { self.tidy() }
    }

    static func keeps(_ path: String) -> Bool {
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        guard !never.contains(where: bare.hasPrefix) else { return false }
        return paths.contains { bare == "/v1/\($0)" || bare.hasPrefix("/v1/\($0)/") }
    }

    /// "Look again" is the same question.
    private static func same(_ path: String) -> String {
        path.replacingOccurrences(of: "&fresh=1", with: "").replacingOccurrences(of: "?fresh=1", with: "")
    }
    private func place(_ laptop: String, _ path: String) -> URL {
        // Long paths make no good file names.
        var a: UInt64 = 0xcbf29ce484222325, b: UInt64 = 0x84222325cbf29ce4
        for byte in Self.same(path).utf8 {
            a = (a ^ UInt64(byte)) &* 0x100000001b3
            b = (b &+ UInt64(byte)) &* 0x9e3779b97f4a7c15
        }
        return folder.appendingPathComponent(laptop, isDirectory: true)
            .appendingPathComponent(String(a, radix: 16) + String(b, radix: 16) + ".json")
    }

    func keep(_ data: Data, laptop: String, path: String) {
        guard Self.keeps(path), data.count <= Self.largest else { return }
        let url = place(laptop, path), now = Date()
        lock.lock()
        waiting[url] = (data, now)
        newest[laptop] = now
        let due = written[url].map { now.timeIntervalSince($0) >= Self.pause } ?? true
        if due { written[url] = now }
        lock.unlock()
        if due { queue.async { self.write(url) } }
    }

    func find(laptop: String, path: String) -> Data? {
        guard Self.keeps(path) else { return nil }
        let url = place(laptop, path)
        lock.lock()
        let fresh = waiting[url]?.data
        lock.unlock()
        return fresh ?? (try? Data(contentsOf: url))
    }

    /// When the laptop last told anything.
    func lastTime(of laptop: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        if let known = newest[laptop] { return known }
        let all = (try? FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent(laptop), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        newest[laptop] = all.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
        return newest[laptop]
    }

    /// Everything that waits goes to the disk; for when the app goes away.
    func flush() {
        lock.lock()
        let all = Array(waiting.keys)
        lock.unlock()
        queue.sync { all.forEach(write) }
    }

    func forget(laptop: String) {
        lock.lock()
        let own = folder.appendingPathComponent(laptop, isDirectory: true)
        waiting = waiting.filter { $0.key.deletingLastPathComponent().lastPathComponent != laptop }
        newest[laptop] = nil
        written = [:]
        lock.unlock()
        queue.async { try? FileManager.default.removeItem(at: own) }
    }

    private func write(_ url: URL) {
        lock.lock()
        let one = waiting[url]
        lock.unlock()
        guard let one else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        guard (try? one.data.write(to: url, options: options)) != nil else { return }
        lock.lock()
        // A newer one may have come meanwhile; that one keeps waiting.
        if waiting[url]?.at == one.at { waiting[url] = nil }
        lock.unlock()
    }

    /// The oldest ones go when it gets too many or too large.
    private func tidy() {
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var own = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? own.setResourceValues(values)
        #endif
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let laptops = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let all = laptops.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: Array(keys))) ?? [] }
            .compactMap { url -> (URL, Date, Int)? in
                guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true else { return nil }
                return (url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
            }
            .sorted { $0.1 > $1.1 }
        var bytes = 0
        for (n, one) in all.enumerated() {
            bytes += one.2
            if n >= Self.mostFiles || bytes > Self.mostBytes { try? FileManager.default.removeItem(at: one.0) }
        }
    }
}
