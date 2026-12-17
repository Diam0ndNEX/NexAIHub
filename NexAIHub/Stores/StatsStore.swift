import Foundation
import Combine

// MARK: - GenerationHistoryEntry

/// A single finished generation, stored for Stats & Benchmark.
struct GenerationHistoryEntry: Codable, Identifiable, Hashable {
    var id: UUID
    var model: String?
    var ttftMs: Int?
    var tokensPerS: Double?
    var completionTokens: Int?
    var totalMs: Int?
    var date: Date
    
    init(model: String?, stats: GenerationStats?, date: Date = Date()) {
        self.id = UUID()
        self.model = model
        self.ttftMs = stats?.ttftMs
        self.tokensPerS = stats?.tokensPerS
        self.completionTokens = stats?.completionTokens
        self.totalMs = stats?.totalMs
        self.date = date
    }
}

// MARK: - StatsStore

/// Live generation metrics of the currently running job (DESIGN.md chip).
/// The job emits `stats` events ~1/s; values here are the latest snapshot.
/// Also stores history of finished generations for the Stats tab.
@MainActor
final class StatsStore: ObservableObject {
    @Published private(set) var ttftMs: Int?
    @Published private(set) var tokensPerS: Double?
    @Published private(set) var tokens: Int?
    @Published private(set) var elapsedMs: Int?
    @Published private(set) var running = false
    
    /// History of finished generations (last 5000 entries).
    @Published private(set) var history: [GenerationHistoryEntry] = []
    
    private static let historyFileKey = "stats.json"
    private static let historyCap = 5000
    
    private var historySaveTask: Task<Void, Never>?
    
    init() {
        loadHistory()
    }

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
    /// `modelKey` is recorded in the history entry when known. A nil `stats`
    /// (stream ended without a done payload, e.g. after stop) only clears the
    /// live chip — no history entry is recorded for it.
    func finish(stats: JobDoneStats?, modelKey: String? = nil) {
        running = false
        guard let stats else { return }
        ttftMs = stats.ttftMs ?? ttftMs
        tokensPerS = stats.tokensPerS ?? tokensPerS
        tokens = stats.completionTokens ?? tokens
        elapsedMs = stats.totalMs ?? elapsedMs

        // Add to history
        let entry = GenerationHistoryEntry(
            model: modelKey,
            stats: GenerationStats(
                ttftMs: stats.ttftMs,
                tokensPerS: stats.tokensPerS,
                completionTokens: stats.completionTokens,
                promptTokens: nil,
                totalMs: stats.totalMs,
                tokensEstimated: stats.tokensEstimated ?? false
            )
        )
        addHistory(entry)
    }

    func reset() {
        running = false
        ttftMs = nil
        tokensPerS = nil
        tokens = nil
        elapsedMs = nil
    }
    
    /// Records a benchmark run into history (DESIGN.md: results save to
    /// history so runs can be compared).
    func recordBenchmark(model: String?, result: (ttftMs: Int?, tokensPerS: Double?,
                                                completionTokens: Int?, totalMs: Int?)) {
        let entry = GenerationHistoryEntry(
            model: model,
            stats: GenerationStats(
                ttftMs: result.ttftMs,
                tokensPerS: result.tokensPerS,
                completionTokens: result.completionTokens,
                promptTokens: nil,
                totalMs: result.totalMs,
                tokensEstimated: false))
        addHistory(entry)
    }
    
    // MARK: - History
    
    func addHistory(_ entry: GenerationHistoryEntry) {
        history.append(entry)
        
        // Cap to last 5000 entries
        if history.count > Self.historyCap {
            history = Array(history.suffix(Self.historyCap))
        }
        
        // Debounced save
        historySaveTask?.cancel()
        historySaveTask = Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5s debounce
            guard !Task.isCancelled else { return }
            await self?.saveHistory()
        }
    }
    
    private func saveHistory() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let fileURL = dir.appendingPathComponent(Self.historyFileKey)
        
        do {
            let data = try BridgeJSON.encoder.encode(history)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Silently fail
        }
    }
    
    private func loadHistory() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let fileURL = dir.appendingPathComponent(Self.historyFileKey)
        
        guard let data = try? Data(contentsOf: fileURL),
              let loaded = try? BridgeJSON.decoder.decode([GenerationHistoryEntry].self, from: data) else {
            return
        }
        
        history = loaded
    }
    
    func clearHistory() {
        history = []
        saveHistory()
    }
    
    // MARK: - Aggregations for Stats tab
    
    /// Average tokens/s across all history.
    func averageTokensPerS() -> Double? {
        let valid = history.filter { ($0.tokensPerS ?? 0) > 0 }
        guard !valid.isEmpty else { return nil }
        let sum = valid.compactMap { $0.tokensPerS }.reduce(0, +)
        return sum / Double(valid.count)
    }
    
    /// Average TTFT (ms) across all history.
    func averageTTFT() -> Int? {
        let valid = history.filter { ($0.ttftMs ?? 0) > 0 }
        guard !valid.isEmpty else { return nil }
        let sum = valid.compactMap { $0.ttftMs }.reduce(0, +)
        return sum / valid.count
    }
    
    /// Tokens generated today.
    func tokensToday() -> Int {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: Date())
        return history
            .filter { $0.date >= startOfDay }
            .compactMap { $0.completionTokens }
            .reduce(0, +)
    }
    
    /// Tokens generated this week (last 7 days).
    func tokensThisWeek() -> Int {
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: Date())!
        return history
            .filter { $0.date >= cutoff }
            .compactMap { $0.completionTokens }
            .reduce(0, +)
    }
    
    /// Per-model stats (model key -> [tokens/s, ttft, total tokens]).
    func perModelStats() -> [String: (tokensPerS: Double, ttft: Int, totalTokens: Int)] {
        var result: [String: (tokensPerS: [Double], ttft: [Int], tokens: [Int])] = [:]
        
        for entry in history {
            guard let model = entry.model else { continue }
            if result[model] == nil {
                result[model] = ([], [], [])
            }
            if let tps = entry.tokensPerS { result[model]!.tokensPerS.append(tps) }
            if let ttft = entry.ttftMs { result[model]!.ttft.append(ttft) }
            if let tokens = entry.completionTokens { result[model]!.tokens.append(tokens) }
        }
        
        var averages: [String: (tokensPerS: Double, ttft: Int, totalTokens: Int)] = [:]
        for (model, arrays) in result {
            let avgTps = arrays.tokensPerS.isEmpty ? 0 : arrays.tokensPerS.reduce(0, +) / Double(arrays.tokensPerS.count)
            let avgTtft = arrays.ttft.isEmpty ? 0 : arrays.ttft.reduce(0, +) / arrays.ttft.count
            let totalTokens = arrays.tokens.reduce(0, +)
            averages[model] = (avgTps, avgTtft, totalTokens)
        }
        
        return averages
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