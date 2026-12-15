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
    
    private let connectionManager: ConnectionManager
    private var pollTask: Task<Void, Never>?
    private var consumerCount = 0
    private let historyWindowS = 300 // keep last 5 min for charts
    
    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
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
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
        
        isLoading = false
    }
    
    private func appendToHistory(_ sample: SystemSample?) {
        guard let sample else { return }
        history.append(sample)
        
        // Prune old samples outside the window
        let cutoff = Date().addingTimeInterval(-Double(historyWindowS))
        history = history.filter { sample in
            guard let t = sample.t else { return true }
            let date = Date(timeIntervalSince1970: t)
            return date > cutoff
        }
    }
    
    func loadHistory() async {
        guard let client = connectionManager.client else { return }
        
        do {
            let response = try await client.systemHistory(seconds: 600)
            history = response.samples
        } catch {
            // History is optional; don't set error
        }
    }
}