import Foundation

/// What the model is doing right now (6.0).
struct ModelLive: Codable, Hashable {
    struct Ask: Codable, Hashable, Identifiable {
        var id: Int
        var who: String
        var since: Double
        var tokens: Int
        var tps: Double?
        /// "reading" until the first word, then "writing".
        var state: String
        var canStop: Bool
    }
    struct Last: Codable, Hashable {
        var who: String
        var t: Double
        var tokens: Int
        var tps: Double?
    }
    /// What the engine itself takes.
    struct Memory: Codable, Hashable {
        var ramMb: Double?
        var vramMb: Double?
    }
    var asks: [Ask]
    /// Tokens a second, every two seconds.
    var line: [Double]
    var last: Last?
    var memory: Memory?
}

struct EngineSetting: Codable, Hashable, Identifiable {
    var key: String
    var name: String
    var about: String
    var help: String
    var group: String
    var unit: String
    /// switch, onoff, choice, number or text.
    var kind: String
    var options: [String]
    /// nil = the normal one of the program.
    var value: String?
    var id: String { key }

    /// Short, for the end of a row.
    var shown: String {
        guard let value else { return "Normal" }
        if kind == "switch" { return "On" }
        if kind == "onoff" { return value == "on" ? "On" : "Off" }
        guard let number = Double(value) else { return value }
        if unit == "MB" { return number >= 1024 ? String(format: "%g GB", (number / 1024 * 10).rounded() / 10) : "\(value) MB" }
        if unit == "tokens", number >= 1024 { return "\(Int((number / 1024).rounded()))K" }
        return unit.isEmpty || unit == "tokens" ? value : "\(value) \(unit)"
    }
}

struct EngineModel: Codable, Hashable {
    var path: String
    var name: String
    var gb: Double?
}

struct EngineInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var running: Bool
    var state: String?
    /// Why its settings can't be changed here.
    var why: String?
    var settings: [EngineSetting]
    var model: EngineModel?
    var changed: Int
}

struct ModelFile: Codable, Hashable, Identifiable {
    var engine: String
    var path: String
    var name: String
    var gb: Double?
    var used: Bool
    var id: String { engine + path }
}

struct ModelPreset: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var icon: String
    var about: String
    /// engine -> setting -> value; nil = normal.
    var values: [String: [String: String?]]

    var symbol: String {
        switch icon {
        case "sun": "sun.max"
        case "zap": "bolt"
        case "book": "book"
        case "leaf": "leaf"
        default: icon.isEmpty ? "star" : icon
        }
    }
}
struct PresetList: Codable, Hashable {
    var active: String?
    var list: [ModelPreset]
}

/// A change on its way: stop, start, test, and back if it does not work.
struct EngineRun: Codable, Hashable {
    var running: Bool
    var ok: Bool?
    var title: String
    var step: String
    var message: String
    var since: Double

    var words: String {
        switch step {
        case "write": "Saving"
        case "stop": "Stopping the model"
        case "start": "Starting the model"
        case "test": "Asking a test question"
        case "back": "Going back to your old settings"
        default: step
        }
    }
}

struct EnginesInfo: Codable, Hashable {
    var engines: [EngineInfo]
    var models: [ModelFile]
    var presets: PresetList
    var run: EngineRun?
}

/// Settings to change. nil goes over the line as null: back to normal.
struct EngineChange: Encodable {
    var values: [String: String?] = [:]
    var model: String?

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ text: String) { stringValue = text }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
    func encode(to encoder: Encoder) throws {
        var all = encoder.container(keyedBy: Key.self)
        if let model { try all.encode(model, forKey: Key("model")) }
        var inner = all.nestedContainer(keyedBy: Key.self, forKey: Key("values"))
        for (key, value) in values {
            if let value { try inner.encode(value, forKey: Key(key)) } else { try inner.encodeNil(forKey: Key(key)) }
        }
    }
}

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
            run = fresh.run
            error = nil
            tooOld = false
            if fresh.run?.running == true { follow() }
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
                await self.refresh()
                return
            }
        }
    }
    func forgetRun() { if !busy { run = nil } }
}
