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
    var battery: BatterySample?
    
    var id: Double { t ?? 0 }
}

struct SystemHistoryResponse: Codable, Hashable {
    var samples: [SystemSample]
}

// MARK: - Models

struct ModelInfo: Codable, Identifiable, Hashable {
    var key: String
    var name: String?
    var sizeBytes: Int64?
    var quant: String?
    var arch: String?
    var params: String?
    var vision: Bool?
    var maxContext: Int?
    var loaded: Bool?
    var loadedContext: Int?

    var id: String { key }

    var displayName: String { name ?? key }
}

struct ModelsResponse: Codable, Hashable {
    var models: [ModelInfo]
    var source: String?
}

struct LoadModelRequest: Encodable {
    var key: String
    var contextLength: Int?
}

struct UnloadModelRequest: Encodable {
    var key: String?
    var all: Bool?
}

struct LoadResult: Codable, Hashable {
    var ok: Bool
    var seconds: Double?
}

struct OkResponse: Codable, Hashable {
    var ok: Bool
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

// MARK: - Files

struct FileRoot: Codable, Hashable, Identifiable {
    var name: String
    var writable: Bool
    
    var id: String { name }
}

struct FileRootsResponse: Codable, Hashable {
    var roots: [FileRoot]
}

struct FileEntry: Codable, Hashable, Identifiable {
    var name: String
    var dir: Bool
    var size: Int64?
    var modified: Double?
    
    var id: String { name }
}

struct FileListResponse: Codable, Hashable {
    var path: String
    var entries: [FileEntry]
}

struct FileReadResponse: Codable, Hashable {
    var content: String
    var size: Int64?
    var modified: Double?
    var language: String?
    var truncated: Bool?
}

struct FileWriteRequest: Encodable {
    var root: String
    var path: String
    var content: String
    /// Bridge decoder does NOT convertFromSnakeCase, so spell it out.
    var expectedModified: Double?

    enum CodingKeys: String, CodingKey {
        case root, path, content
        case expectedModified = "expected_modified"
    }
}

struct FileWriteResponse: Codable, Hashable {
    var ok: Bool
    var modified: Double?
}

// MARK: - Conversations sync

struct ConversationSummary: Codable, Hashable {
    var id: String
    var title: String
    var updatedAt: Double
    var deleted: Bool?
    var pinned: Bool?
}

struct ConversationListResponse: Codable, Hashable {
    var items: [ConversationSummary]
    var now: Double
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