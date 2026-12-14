import Foundation
import Combine

// MARK: - StatsStore

/// Live generation metrics of the currently running job (DESIGN.md chip).
/// The job emits `stats` events ~1/s; values here are the latest snapshot.
@MainActor
final class StatsStore: ObservableObject {
    @Published private(set) var ttftMs: Int?
    @Published private(set) var tokensPerS: Double?
    @Published private(set) var tokens: Int?
    @Published private(set) var elapsedMs: Int?
    @Published private(set) var running = false

    func begin() {
        ttftMs = nil
        tokensPerS = nil
        tokens = nil
        elapsedMs = nil
        running = true
    }

    func update(_ payload: JobStatsPayload) {
        ttftMs = payload.ttftMs ?? ttftMs
        tokensPerS = payload.tokensPerS ?? tokensPerS
        tokens = payload.tokens ?? tokens
        elapsedMs = payload.elapsedMs ?? elapsedMs
    }

    /// Finalizes with the `done` payload stats; falls back to live values.
    func finish(stats: JobDoneStats?) {
        running = false
        if let stats {
            ttftMs = stats.ttftMs ?? ttftMs
            tokensPerS = stats.tokensPerS ?? tokensPerS
            tokens = stats.completionTokens ?? tokens
            elapsedMs = stats.totalMs ?? elapsedMs
        }
    }

    func reset() {
        running = false
        ttftMs = nil
        tokensPerS = nil
        tokens = nil
        elapsedMs = nil
    }

    /// Human stats line for the finished assistant message (nil when empty).
    static func statsLine(_ stats: GenerationStats?) -> String? {
        guard let stats else { return nil }
        var pieces: [String] = []
        if let ttft = stats.ttftMs, ttft >= 0 { pieces.append("\(ttft) ms to first token") }
        if let tps = stats.tokensPerS, tps > 0 {
            pieces.append(String(format: "%.1f tok/s", tps))
        }
        if let total = stats.completionTokens ?? stats.promptTokens {
            pieces.append("\(total) tokens")
        }
        if let ms = stats.totalMs, ms > 0 {
            pieces.append(String(format: "%.1f s", Double(ms) / 1000))
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " \u{00B7} ")
    }
}