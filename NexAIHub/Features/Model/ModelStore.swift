import Foundation

extension BridgeClient {
    func engines() async throws -> EnginesInfo {
        try await send(EnginesInfo.self, method: "GET", path: "/v1/engines", timeoutOverride: 45)
    }
    func engineRun() async throws -> EngineRun? {
        try await send(EngineRun?.self, method: "GET", path: "/v1/engines/run")
    }
    func changeEngine(_ id: String, _ change: EngineChange) async throws -> EngineRun {
        try await send(EngineRun.self, method: "POST", path: "/v1/engines/\(id)/apply", requestBody: try body(change), timeoutOverride: 30)
    }
    func usePreset(_ id: String) async throws -> EngineRun {
        try await send(EngineRun.self, method: "POST", path: "/v1/engines/presets/\(id)/use", timeoutOverride: 30)
    }
    func savePreset(_ preset: ModelPreset) async throws -> PresetList {
        try await send(PresetList.self, method: "POST", path: "/v1/engines/presets", requestBody: try body(preset))
    }
    func deletePreset(_ id: String) async throws -> PresetList {
        try await send(PresetList.self, method: "DELETE", path: "/v1/engines/presets/\(id)")
    }
    func stopAnswer(_ id: Int) async throws -> ModelLive {
        try await send(ModelLive.self, method: "POST", path: "/v1/live/\(id)/stop")
    }
}

/// The engines of the laptop, and a change that is being tried.
@MainActor
final class ModelStore: ObservableObject {
    @Published private(set) var info: EnginesInfo?
    @Published private(set) var run: EngineRun?
    @Published private(set) var error: String?
    /// The bridge is older than 6.0.
    @Published private(set) var tooOld = false

    private let connection: ConnectionManager
    private var follower: Task<Void, Never>?

    init(connectionManager: ConnectionManager) { connection = connectionManager }

    /// The engine that runs, else the first one that is set up.
    var active: EngineInfo? { info?.engines.first(where: \.running) ?? info?.engines.first }
    var busy: Bool { run?.running == true }

    func refresh() async {
        do {
            let fresh = try await connection.call { try await $0.engines() }
            info = fresh
            // Kept from before, "being changed" is long over.
            run = connection.linkState.isConnected || fresh.run?.running != true ? fresh.run : nil
            error = nil
            tooOld = false
            if busy { follow() }
        } catch BridgeError.server(let code, _) where code == "not_found" {
            tooOld = true
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
    func change(_ engine: String, _ change: EngineChange) async throws {
        run = try await connection.call { try await $0.changeEngine(engine, change) }
        follow()
    }
    func use(_ preset: ModelPreset) async throws {
        run = try await connection.call { try await $0.usePreset(preset.id) }
        follow()
    }
    func save(_ preset: ModelPreset) async throws {
        info?.presets = try await connection.call { try await $0.savePreset(preset) }
    }
    func delete(_ preset: ModelPreset) async throws {
        info?.presets = try await connection.call { try await $0.deletePreset(preset.id) }
    }
    private func follow() {
        follower?.cancel()
        follower = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard let self, !Task.isCancelled else { return }
                // The line can be gone for a moment; the change goes on.
                guard let fresh = try? await self.connection.client?.engineRun() else { continue }
                self.run = fresh
                if fresh.running { continue }
                try? await Task.sleep(nanoseconds: 800_000_000)
                // One lost answer must not leave the old values on the page.
                repeat {
                    await self.refresh()
                    if self.error == nil { return }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                } while !Task.isCancelled
                return
            }
        }
    }
    func forgetRun() { if !busy { run = nil } }
}
