import Foundation

/// Activity log (M18): one line per thing the app does or receives — every
/// request, every reply, every failure, connection changes, pairing.
/// Persisted to a file in Application Support so it survives restarts, and
/// the share button in Settings hands the whole thing to the share sheet so
/// a field problem can be sent verbatim instead of described from memory.
///
/// Levels: "app" (lifecycle, connections, pairing), "net" (requests and
/// replies), "err" (failures). The token and the PIN are never logged — the
/// log gets shared, so secrets stay out of it.
final class ActivityLog {
    static let shared = ActivityLog()

    /// Trim the file when it grows past this (keeps the newest tail).
    static let defaultMaxBytes = 256 * 1024

    private let fileURL: URL
    private let maxBytes: Int
    private let lock = NSLock()

    init(fileURL: URL? = nil, maxBytes: Int = ActivityLog.defaultMaxBytes) {
        self.maxBytes = maxBytes
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base.appendingPathComponent("nexai-activity.log")
        }
    }

    // MARK: - Writing

    func log(_ message: String, level: String = "app") {
        let entry = ActivityEntry(date: Date(), level: level, message: message)
        let line = Self.format(entry)
        lock.lock()
        defer { lock.unlock() }
        appendLine(line)
    }

    private func appendLine(_ line: String) {
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: fileURL)
        }
        trimIfNeeded()
    }

    /// Keeps the newest tail while the file is bigger than maxBytes.
    private func trimIfNeeded() {
        guard var size = try? fileSize(), size > maxBytes else { return }
        while size > maxBytes {
            guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
            let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
            guard lines.count > 20 else { return }
            let keep = lines.suffix(max(20, lines.count / 2))
            let data = Data((keep.joined(separator: "\n") + "\n").utf8)
            try? data.write(to: fileURL, options: .atomic)
            size = (try? fileSize()) ?? 0
        }
    }

    private func fileSize() throws -> Int {
        try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }

    // MARK: - Reading

    /// Every line, oldest first. The file is the source of truth, so the log
    /// survives app restarts and shares everything, not just this session.
    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// Newest `count` lines (the log sheet shows these).
    func recent(_ count: Int) -> [String] { Array(lines.suffix(count)) }

    var text: String { lines.joined(separator: "\n") }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? Data().write(to: fileURL, options: .atomic)
    }

    // MARK: - Format

    struct ActivityEntry: Hashable {
        let date: Date
        let level: String
        let message: String
    }

    static func format(_ entry: ActivityEntry) -> String {
        "\(stamp.string(from: entry.date)) [\(entry.level)] \(entry.message)"
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}