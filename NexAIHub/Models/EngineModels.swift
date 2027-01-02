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
    /// What you set; nil = nothing.
    var value: String?
    /// What it is right now, whoever said so (6.1).
    var now: String?
    /// you, file (Basalt's settings file), model, normal or itself.
    var from: String?
    /// What it is when nobody says anything, if the program tells.
    var normal: String?
    /// Something else than the options is possible too.
    var free: Bool?
    /// What each option means.
    var notes: [String: String]?
    var id: String { key }

    /// On or off, for the kind "switch".
    var isOn: Bool { (value ?? now) == "true" || (value ?? now) == "on" }
    /// Who chose the value that is shown.
    var origin: String {
        if value != nil { return "Set by you" }
        switch from {
        case "file": return "From Basalt's settings file"
        case "model": return "From the model"
        case "normal": return "Standard"
        default: return ""
        }
    }

    /// Short, for the end of a row.
    var shown: String {
        words(value ?? now)
    }
    func words(_ value: String?) -> String {
        guard let value else { return kind == "switch" ? "Off" : "Not set" }
        if kind == "switch" { return value == "true" || value == "on" ? "On" : "Off" }
        if kind == "onoff" { return value == "on" ? "On" : "Off" }
        if value == "auto" { return "Automatic" }
        guard let number = Double(value) else { return value }
        if unit == "MB" { return number >= 1024 ? String(format: "%g GB", (number / 1024 * 10).rounded() / 10) : "\(value) MB" }
        if unit == "tokens", number >= 1024 { return "\(Int((number / 1024).rounded()))K" }
        if unit == "s", number >= 120 { return "\(Int((number / 60).rounded())) min" }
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
    /// Basalt's own settings file, when it starts with one.
    var file: String?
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
