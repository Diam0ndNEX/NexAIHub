import Foundation

// 5.3: a look inside the laptop. Windows leaves many values out, so nearly
// everything here can be missing.

struct LaptopBattery: Codable {
    struct Day: Codable, Hashable, Identifiable {
        var day: String
        var fullWh: Double
        var id: String { day }
        var date: Date? { Self.format.date(from: day) }
        private static let format: DateFormatter = {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyy-MM-dd"
            return format
        }()
    }
    var there: Bool
    var maker: String?
    var kind: String?
    var designWh: Double?
    var fullWh: Double?
    var leftWh: Double?
    var cycles: Double?
    var healthPct: Double?
    var percent: Double?
    var onAc: Bool?
    var wattsIn: Double?
    var wattsOut: Double?
    var volt: Double?
    var history: [Day]
}

struct LaptopAbout: Codable {
    struct Graphics: Codable, Hashable { var name: String?; var driver: String?; var date: Double? }
    struct Memory: Codable, Hashable { var bytes: Int?; var mhz: Int?; var maker: String?; var slot: String? }
    struct Disk: Codable, Hashable { var name: String?; var bytes: Int?; var kind: String?; var bus: String?; var health: String? }

    var maker: String?
    var model: String?
    var family: String?
    var bios: String?
    var biosDate: Double?
    var cpu: String?
    var cores: Int?
    var threads: Int?
    var windows: String?
    var release: String?
    var build: String?
    var installed: Double?
    var boot: Double?
    var gpus: [Graphics]
    var memory: [Memory]
    var disks: [Disk]
}

struct LaptopProblems: Codable {
    struct Problem: Codable, Hashable, Identifiable {
        var t: Double
        var first: Double
        var count: Int
        var kind: String
        var level: String
        var title: String
        var more: String
        var id: String { title + more }

        var icon: String {
            switch kind {
            case "power": "bolt.slash"
            case "crash": "exclamationmark.octagon"
            case "hardware": "cpu"
            case "service": "gearshape.2"
            default: "app.badge"
            }
        }
    }
    var problems: [Problem]
}

struct LaptopPrograms: Codable {
    struct Program: Codable, Hashable, Identifiable {
        var name: String
        var version: String?
        var maker: String?
        var bytes: Int?
        var installed: String?
        var id: String { "\(name) \(version ?? "")" }
    }
    var programs: [Program]
}

struct LaptopProgramUpdates: Codable {
    struct Update: Codable, Hashable, Identifiable {
        var name: String
        var id: String
        var version: String
        var available: String
    }
    var updates: [Update]
}

struct WindowsServices: Codable {
    struct Service: Codable, Hashable, Identifiable {
        var id: String
        var name: String?
        var running: Bool
        var state: String?
        var start: String?
        var about: String?
        var pid: Int?
    }
    var services: [Service]
}

struct StartupItems: Codable {
    struct Item: Codable, Hashable, Identifiable {
        var place: String
        var name: String
        var command: String?
        var on: Bool
        var `where`: String?
        var id: String { place + name }
        /// Switching these off would leave the phone outside after a restart.
        var isOurs: Bool { name.localizedCaseInsensitiveContains("nexbridge") || name.localizedCaseInsensitiveContains("nexcore") || name.localizedCaseInsensitiveContains("tailscale") }
    }
    var items: [Item]
}

struct LaptopNetwork: Codable {
    struct Adapter: Codable, Hashable { var name: String?; var device: String?; var bps: Int?; var ip: [String]; var network: String? }
    struct Wifi: Codable, Hashable { var name: String; var signalPct: Int?; var band: String? }
    struct Device: Codable, Hashable, Identifiable {
        var name: String
        var system: String?
        var ip: String?
        var online: Bool
        var seen: Double?
        var own: Bool
        var direct: Bool
        var id: String { name + (ip ?? "") }
    }
    var adapters: [Adapter]
    var gateway: String?
    var dns: [String]
    var wifi: Wifi?
    var pingMs: Double?
    var devices: [Device]
}

struct NetworkSpeed: Codable, Hashable {
    var downBps: Double
    var upBps: Double
    var pingMs: Double
    var usedMb: Int
}

struct LaptopPorts: Codable {
    struct Port: Codable, Hashable, Identifiable {
        var port: Int
        var pid: Int
        var name: String?
        var what: String?
        var id: Int { port }
    }
    var ports: [Port]
}

struct WindowsServiceAction: Encodable { var id: String; var action: String }
struct StartupSwitch: Encodable { var place: String; var name: String; var on: Bool }

extension BridgeClient {
    /// The first answer takes Windows some seconds.
    func inside<T: Decodable>(_ type: T.Type, _ what: String, days: Int = 30, fresh: Bool = false) async throws -> T {
        try await send(type, method: "GET", path: "/v1/inside/\(what)?days=\(days)\(fresh ? "&fresh=1" : "")", timeoutOverride: 130)
    }
    func networkSpeed() async throws -> NetworkSpeed {
        try await send(NetworkSpeed.self, method: "POST", path: "/v1/inside/speed", timeoutOverride: 90)
    }
    func windowsService(_ action: WindowsServiceAction) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/inside/services", requestBody: try body(action), timeoutOverride: 70)
    }
    func startupSwitch(_ change: StartupSwitch) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/inside/startup", requestBody: try body(change), timeoutOverride: 70)
    }
}

/// What goes into a command for winget. Names come from the laptop, but a
/// quote in one must not end the word early.
enum WingetCommand {
    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
    static func update(_ id: String) -> String {
        "winget upgrade --id \(quoted(id)) --exact --accept-source-agreements --accept-package-agreements"
    }
    static let updateAll = "winget upgrade --all --accept-source-agreements --accept-package-agreements"
    static func remove(_ name: String) -> String { "winget uninstall --name \(quoted(name)) --exact --accept-source-agreements" }
}
