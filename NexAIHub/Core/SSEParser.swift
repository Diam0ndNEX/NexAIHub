import Foundation

/// One Server-Sent Event: an `event:` name plus its `data:` payload.
struct SSEEvent: Equatable, Sendable {
    var event: String
    var data: String
}

/// Pure SSE line parser (unit tested).
///
/// `URLSession.AsyncBytes.lines` drops empty lines, so a blank-line dispatch
/// may never arrive. Instead a new `event:` line starts a new event and
/// dispatches any pending event that has both name and data (BRIDGE_API.md:
/// the bridge always sends `event:` followed by one `data:` line).
/// Blank lines are still handled, and `: ping` comments are ignored.
struct SSEParser {
    /// The bridge sends every event with one `data:` line, so it is complete
    /// with that line. Waiting for the next event would show each one late:
    /// an alert only came through when something else happened.
    var oneLine = false
    private var eventName: String?
    private var dataLines: [String] = []

    init(oneLine: Bool = false) { self.oneLine = oneLine }

    /// Feed one raw line (without the trailing newline). Returns an event
    /// when a previous pending event became complete (or was superseded).
    mutating func feed(_ line: String) -> SSEEvent? {
        if line.hasPrefix(":") { return nil } // comment (": ping")
        if line.hasPrefix("event:") {
            let pending = flush()
            eventName = String(line.dropFirst("event:".count)).trimmingCharacters(in: .whitespaces)
            dataLines = []
            return pending
        }
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst("data:".count))
            if value.hasPrefix(" ") { value.removeFirst() }
            dataLines.append(value)
            return oneLine ? flush() : nil
        }
        if line.isEmpty { return flush() }
        return nil // other fields (id:, retry:) are ignored
    }

    /// Dispatch the pending event if it has both a name (or defaults to
    /// "message") and at least one data line.
    mutating func flush() -> SSEEvent? {
        guard !dataLines.isEmpty else { return nil }
        let event = SSEEvent(event: eventName ?? "message",
                             data: dataLines.joined(separator: "\n"))
        eventName = nil
        dataLines = []
        return event
    }

    /// Feed many lines (e.g. `bytes.lines`) and collect dispatched events.
    mutating func feedLines<S: Sequence>(_ lines: S) -> [SSEEvent] where S.Element == String {
        var out: [SSEEvent] = []
        for line in lines {
            if let e = feed(line) { out.append(e) }
        }
        if let e = flush() { out.append(e) }
        return out
    }
}