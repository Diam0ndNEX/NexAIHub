import Foundation

/// Shared JSON coding settings for the bridge contract:
/// snake_case keys, Unix seconds for dates (BRIDGE_API.md section 1).
enum BridgeJSON {
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
}

// MARK: - Discovery and pairing

struct PingInfo: Codable, Hashable {
    var app: String
    var version: String
    var name: String
    var pairing: Bool
}

struct PairAddress: Codable, Hashable {
    /// "lan", "tailscale" or "tailscale_dns"
    var kind: String
    var host: String
}

struct PairResponse: Codable, Hashable {
    var token: String
    var name: String
    var port: Int
    var addresses: [PairAddress]
}

struct PairRequest: Encodable {
    var pin: String
    var device: String
}

// MARK: - Status and system

struct LoadedModelRef: Codable, Hashable {
    var key: String
    var contextLength: Int?
}

/// The model server block of /v1/status. Since M19 the bridge always
/// talks OpenAI protocol to 127.0.0.1:8080 (Basalt or llama-server);
/// the wire key is kept as "lmstudio" for compatibility.
struct LmStudioInfo: Codable, Hashable {
    var reachable: Bool
    var url: String?
    /// Which engine the bridge talks to: "lmstudio" or "llamacpp" (M12).
    var engine: String?
    var loaded: [LoadedModelRef]?
}

struct KeepAwakeState: Codable, Hashable {
    var enabled: Bool
    var active: Bool
    var reason: String?
}

struct StatusInfo: Codable, Hashable {
    var version: String
    var name: String
    var uptimeS: Double?
    var fake: Bool?
    var lmstudio: LmStudioInfo?
    var keepAwake: KeepAwakeState?
    var jobsRunning: Int?
    // M17: the public address the phone should use, the bind host, and
    // plain-word issues (empty list / absent = nothing wrong).
    var publicUrl: String?
    var bindHost: String?
    var issues: [String]?
    // M19: the free terminal is off unless the owner turned it on.
    var terminalEnabled: Bool?
}

struct GpuSample: Codable, Hashable {
    var name: String?
    var utilPct: Double?
    var vramUsedMb: Double?
    var vramTotalMb: Double?
    var tempC: Double?
    var powerW: Double?
}

struct BatterySample: Codable, Hashable {
    var percent: Double?
    var charging: Bool?
    var onAc: Bool?
}

struct SystemSample: Codable, Hashable, Identifiable {
    var t: Double?
    var gpu: GpuSample?
    var cpuPct: Double?
    var ramUsedMb: Double?
    var ramTotalMb: Double?
    /// M19: available RAM (the number the Stats screen leads with).
    var ramAvailableMb: Double?
    var battery: BatterySample?

    var id: Double { t ?? 0 }
}

struct SystemHistoryResponse: Codable, Hashable {
    var samples: [SystemSample]
}

// MARK: - Services (M19)

struct ServiceInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var running: Bool
    var port: Int?
    var pid: Int?
    var uptimeS: Double?
    /// "bridge" (started by the bridge), "external" or nil.
    var startedBy: String?
    var controllable: Bool
    var restartWarning: String?
    var stopWarning: String?
    var logTail: [String]?
}

struct ServiceListResponse: Codable, Hashable {
    var services: [ServiceInfo]
    var configError: String?
}

/// One conflicting service named by a 409 answer.
struct ServiceConflictRef: Codable, Hashable {
    var id: String
    var name: String
}

/// Full 409 body: the conflict list and port live in extra keys that
/// BridgeErrorResponse does not carry, so the client decodes this shape.
struct ServiceConflictPayload: Codable, Hashable {
    var error: String
    var message: String?
    var conflicts: [ServiceConflictRef]?
    var port: Int?
}

struct ServiceActionRequest: Encodable {
    var stopConflicts: Bool
}

/// Answer of POST /v1/services/<id>/(start|stop|restart).
struct ServiceActionResult: Codable, Hashable {
    var ok: Bool?
    var already: Bool?
    var restarted: Bool?
    var wasRunning: Bool?
    var message: String?
    var note: String?
    var service: ServiceInfo?
}

// MARK: - Saved commands (M19)

struct CommandInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var confirm: Bool
    var timeoutS: Int
}

struct CommandListResponse: Codable, Hashable {
    var commands: [CommandInfo]
    var configError: String?
}

struct CommandRunRequest: Encodable {
    var timeoutS: Int?
}

/// Answer of a saved command or a terminal command (same shape).
struct ShellResult: Codable, Hashable {
    var ok: Bool
    var exitCode: Int?
    var output: String?
    var truncated: Bool?
    var timedOut: Bool?
    var seconds: Double?
    /// Only set by saved commands.
    var name: String?
    var id: String?
}

struct TerminalRequest: Encodable {
    var command: String
    var timeoutS: Int?
}

// MARK: - Model speed from the Basalt log (M19)

struct ModelSpeedSample: Codable, Hashable, Identifiable {
    var t: Double?
    /// Prompt reading speed (pp=...t/s).
    var ppTps: Double?
    /// Generation speed (tg=...t/s).
    var tgTps: Double?
    /// Drafts accepted (acc=..%).
    var accPct: Double?

    var id: Double { t ?? 0 }
}

struct ModelSpeedResponse: Codable, Hashable {
    var latest: ModelSpeedSample?
    var history: [ModelSpeedSample]
    var log: String?
}

// MARK: - Chat jobs

struct ChatContentPart: Codable, Hashable {
    struct ImageURL: Codable, Hashable {
        var url: String
    }

    enum Kind: String, Codable {
        case text
        case imageURL = "image_url"
    }

    var type: Kind
    var text: String?
    var imageURL: ImageURL?
}

/// A message body: either a plain string or an array of content parts.
enum ChatMessageContent: Codable, Hashable {
    case text(String)
    case parts([ChatContentPart])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            self = .text(s)
        } else {
            self = .parts(try container.decode([ChatContentPart].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .parts(let p): try container.encode(p)
        }
    }
}

struct ChatRequestMessage: Codable, Hashable {
    var role: String
    var content: ChatMessageContent
}

struct ChatJobCreateRequest: Encodable {
    var model: String?
    var messages: [ChatRequestMessage]
    var params: GenerationParams?
    var conversationId: String?
    var messageId: String?
}

struct ChatJobCreated: Codable, Hashable {
    var jobId: String
}

struct JobDelta: Codable, Hashable {
    var i: Int
    var c: String?
    var r: String?
}

struct JobStatsPayload: Codable, Hashable {
    var ttftMs: Int?
    var tokens: Int?
    var tokensPerS: Double?
    var elapsedMs: Int?
}

struct JobDoneStats: Codable, Hashable {
    var promptTokens: Int?
    var completionTokens: Int?
    var ttftMs: Int?
    var tokensPerS: Double?
    var totalMs: Int?
    var tokensEstimated: Bool?
}

struct JobDonePayload: Codable, Hashable {
    var state: String
    var finishReason: String?
    var stats: JobDoneStats?
}

struct JobErrorPayload: Codable, Hashable {
    var message: String
}

struct JobInfo: Codable, Identifiable, Hashable {
    var id: String
    var state: String
    var content: String?
    var reasoning: String?
    var stats: JobDoneStats?
    var error: String?
    var model: String?
    var created: Double?
}

struct JobListResponse: Codable, Hashable {
    var jobs: [JobInfo]
}

// MARK: - Keep awake

struct KeepAwakeRequest: Encodable {
    var enabled: Bool
}

// MARK: - Errors

struct BridgeErrorResponse: Codable, Hashable {
    var error: String
    var message: String?
}

struct OkResponse: Codable, Hashable {
    var ok: Bool
}