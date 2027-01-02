import Foundation
import Combine

// MARK: - SystemMonitor

/// Polls `/v1/system` every 2 s while a consumer (Dashboard) is visible.
/// Stops polling when no consumer is watching (onAppear/onDisappear counter).
@MainActor
final class SystemMonitor: ObservableObject {
    @Published private(set) var latest: SystemSample?
    @Published private(set) var history: [SystemSample] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    /// M21 phase 2: how much history the chart currently shows, and
    /// the label the UI uses for it (30 min / 6 h / 24 h zoom).
    @Published private(set) var historyWindowS = 1800
    @Published private(set) var historyWindowLabel = "last 30 min"
    
    private let connectionManager: ConnectionManager
    private var pollTask: Task<Void, Never>?
    private var consumerCount = 0
    
    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }
    
    func restore(_ seen: LastSeen) {
        latest = seen.sample
        history = seen.history
    }

    // MARK: - Consumer lifecycle
    
    func addConsumer() {
        consumerCount += 1
        if consumerCount == 1 {
            startPolling()
        }
    }
    
    func removeConsumer() {
        consumerCount = max(0, consumerCount - 1)
        if consumerCount == 0 {
            stopPolling()
        }
    }
    
    // MARK: - Polling
    
    private func startPolling() {
        stopPolling() // safety
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            while !Task.isCancelled {
                // The laptop sends every sample by itself; asking each time
                // is only for a bridge that can't do that.
                if let client = self.connectionManager.client {
                    do {
                        for try await sample in client.systemStream() {
                            guard !Task.isCancelled else { return }
                            // The first one repeats what was just loaded.
                            guard sample.t == nil || sample.t != self.latest?.t else { continue }
                            self.latest = sample
                            self.error = nil
                            self.appendToHistory(sample)
                        }
                    } catch {}
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { break }
                await self.refresh()
            }
        }
    }
    
    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
    
    func refresh() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return
        }
        
        isLoading = true
        error = nil
        
        do {
            latest = try await client.system()
            appendToHistory(latest)
        } catch let err as BridgeError {
            connectionManager.note(err)
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
        
        isLoading = false
    }
    
    private func appendToHistory(_ sample: SystemSample?) {
        guard let sample else { return }
        history.append(sample)
        
        // Prune old samples outside the window (M21 phase 2: the
        // window follows the chart zoom — 30 min / 6 h / 24 h).
        let cutoff = Date().addingTimeInterval(-Double(historyWindowS))
        history = history.filter { sample in
            guard let t = sample.t else { return true }
            let date = Date(timeIntervalSince1970: t)
            return date > cutoff
        }
    }
    
    /// Loads the laptop-side history for the chart. M21 phase 2: the
    /// bridge keeps 24 h (fine samples for the first 30 min, coarse
    /// beyond), so the app can zoom 30 min / 6 h / 24 h.
    func loadHistory(seconds: Int = 1800) async {
        guard let client = connectionManager.client ?? connectionManager.memory else { return }
        
        do {
            let response = try await client.systemHistory(seconds: seconds)
            history = response.samples
            historyWindowS = max(300, seconds)
            historyWindowLabel = Self.windowLabel(seconds: seconds)
        } catch {
            // History is optional; don't set error
        }
    }
    
    static func windowLabel(seconds: Int) -> String {
        if seconds <= 3600 {
            return "last \(seconds / 60) min"
        }
        if seconds < 86400 {
            return "last \(seconds / 3600) h"
        }
        return "last \(seconds / 3600) h"
    }
}