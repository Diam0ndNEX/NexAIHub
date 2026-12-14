import Foundation
import Combine

// MARK: - ModelStore

/// /v1/models list + load/unload with progress. `loadedKey` is the model
/// currently loaded in LM Studio (or nil when idle).
@MainActor
final class ModelStore: ObservableObject {
    @Published private(set) var models: [ModelInfo] = []
    @Published private(set) var loadedKey: String?
    @Published private(set) var isLoading = false
    @Published private(set) var loadingKey: String?     // model being loaded
    @Published var loadProgress: String?                // "Waking the laptop..."
    @Published var error: String?
    /// Last successful /v1/status info (bridge version, fake mode, etc).
    @Published private(set) var status: StatusInfo?

    private weak var connectionManager: ConnectionManager?
    private var loadTask: Task<Void, Never>?

    init(connectionManager: ConnectionManager) {
        self.connectionManager = connectionManager
    }

    var loadedModel: ModelInfo? {
        guard let loadedKey else { return nil }
        return models.first(where: { $0.key == loadedKey })
    }

    /// The model to use for new messages: the chat's model, else the loaded
    /// one, else nil (bridge picks its default).
    func modelKey(for chatModel: String?) -> String? {
        chatModel ?? loadedKey
    }

    func refresh() async {
        guard let client = connectionManager?.client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let response = try await client.models()
            status = (try? await client.status())
            models = response.models.sorted { lhs, rhs in
                if (lhs.loaded ?? false) != (rhs.loaded ?? false) {
                    return lhs.loaded ?? false
                }
                return lhs.key < rhs.key
            }
            loadedKey = models.first(where: { $0.loaded ?? false })?.key
            error = nil
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Loads a model (synchronous on the laptop, up to 620 s). Returns true
    /// on success. Concurrent calls replace the previous one.
    @discardableResult
    func load(key: String, contextLength: Int? = nil) async -> Bool {
        guard let client = connectionManager?.client else {
            error = BridgeError.offline.errorDescription
            return false
        }
        loadTask?.cancel()
        loadingKey = key
        loadProgress = "Waking the laptop..."
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await client.loadModel(key: key,
                                                        contextLength: contextLength)
                guard !Task.isCancelled else { return }
                self.loadedKey = result.ok ? key : self.loadedKey
                self.loadProgress = nil
                self.loadingKey = nil
                self.error = nil
                await self.refresh()
            } catch let bridgeError as BridgeError {
                guard !Task.isCancelled else { return }
                self.loadProgress = nil
                self.loadingKey = nil
                self.error = bridgeError.errorDescription
            } catch {
                guard !Task.isCancelled else { return }
                self.loadProgress = nil
                self.loadingKey = nil
                self.error = error.localizedDescription
            }
        }
        loadTask = task
        _ = await task.value
        return loadingKey == nil && error == nil
    }

    func unload(key: String? = nil) async {
        guard let client = connectionManager?.client else { return }
        do {
            _ = try await client.unloadModel(key: key, all: key == nil)
            loadedKey = nil
            error = nil
            await refresh()
        } catch let bridgeError as BridgeError {
            error = bridgeError.errorDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
}
