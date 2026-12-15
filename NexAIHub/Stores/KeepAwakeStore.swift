import Foundation
import Combine

// MARK: - KeepAwakeStore

/// Mirrors `/v1/keepawake` (GET/POST). Refreshes on appear and on re-connect;
/// the Dashboard toggle flips it and shows the returned state.
@MainActor
final class KeepAwakeStore: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var active = false
    
    private let connectionManager: ConnectionManager
    
    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }
    
    func refresh() async {
        guard let client = connectionManager.client else { return }
        do {
            let state = try await client.keepAwake()
            enabled = state.enabled
            active = state.active
        } catch {
            // Offline or transient error: keep the last known state.
        }
    }
    
    func set(enabled newValue: Bool) async {
        guard let client = connectionManager.client else { return }
        do {
            let state = try await client.setKeepAwake(enabled: newValue)
            enabled = state.enabled
            active = state.active
        } catch {
            // Keep the old state on failure.
        }
    }
}