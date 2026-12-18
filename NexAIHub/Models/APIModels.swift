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
    // M17: the public address the phone should use, the bind host, and
    // plain-word issues (empty list / absent = nothing wrong).
    var publicUrl: String?
    var bindHost: String?
    var issues: [String]?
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

/// One quick-open hit (M16 A4): a file found by the recursive search.
struct FileSearchHit: Codable, Hashable, Identifiable {
    var name: String
    /// Root-relative path - the list identity.
    var path: String
    var size: Int64?
    var modified: Double?

    var id: String { path }
}

struct FileSearchResponse: Codable, Hashable {
    var query: String
    var results: [FileSearchHit]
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
    /// True skips the mtime conflict check ("Save anyway", M16 A2).
    var force: Bool = false

    enum CodingKeys: String, CodingKey {
        case root, path, content, force
        case expectedModified = "expected_modified"
    }
}

struct FileWriteResponse: Codable, Hashable {
    var ok: Bool
    var modified: Double?
}

// MARK: - Git (M16 A3, read-only)

struct GitStatusEntry: Codable, Hashable {
    var path: String
    /// One porcelain letter: M, A, D, R, C or "??" (untracked).
    var status: String
}

struct GitStatusResponse: Codable, Hashable {
    var repo: Bool
    var reason: String?
    var branch: String?
    var entries: [GitStatusEntry]?
}

struct GitDiffResponse: Codable, Hashable {
    var repo: Bool
    var reason: String?
    var path: String?
    var untracked: Bool?
    var diff: String?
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

// MARK: - Agent relay (M14)

struct AgentTaskRequest: Encodable {
    var prompt: String
    var sessionID: String?

    enum CodingKeys: String, CodingKey {
        case prompt
        case sessionID = "session_id"
    }
}

struct AgentReceipt: Decodable, Hashable {
    var accepted: Bool?
    var receiptID: String?
    var sessionID: String?

    enum CodingKeys: String, CodingKey {
        case accepted
        case receiptID = "receipt_id"
        case sessionID = "session_id"
    }
}

/// One pushed gateway frame from the relay: `{"id":17,"frame":{...}}`.
/// `id` is the bridge-assigned sequence number used for SSE resume.
struct AgentEvent: Decodable, Hashable, Identifiable {
    var id: Int
    var frame: AgentFrame
}

/// A JSON-RPC frame as pushed by the Hermes gateway. `method`/`params` are
/// absent on control frames such as the idle marker `{"done":true}`.
struct AgentFrame: Decodable, Hashable {
    var method: String?
    var params: [String: AgentValue]?
}

/// Loose JSON value: approval params mix strings, numbers and nested data
/// and the gateway adds keys over time, so nothing here is typed hard.
enum AgentValue: Decodable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([AgentValue])
    case object([String: AgentValue])

    init(from decoder: Decoder) throws {
        if let v = try? decoder.singleValueContainer().decode(Bool.self) {
            self = .bool(v)
            return
        }
        if let v = try? decoder.singleValueContainer().decode(Double.self) {
            self = .number(v)
            return
        }
        if let v = try? decoder.singleValueContainer().decode(String.self) {
            self = .string(v)
            return
        }
        if var u = try? decoder.unkeyedContainer() {
            var arr: [AgentValue] = []
            while !u.isAtEnd {
                arr.append(try u.decode(AgentValue.self))
            }
            self = .array(arr)
            return
        }
        if let c = try? decoder.container(keyedBy: AgentDynamicKey.self) {
            var obj: [String: AgentValue] = [:]
            for key in c.allKeys {
                obj[key.stringValue] = try c.decode(AgentValue.self, forKey: key)
            }
            self = .object(obj)
            return
        }
        self = .string("")   // null and anything exotic read as empty
    }

    /// Single-line rendering for the live-steps list.
    var displayString: String? {
        switch self {
        case .string(let s): return s
        case .number(let n):
            return n == n.rounded() ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "yes" : "no"
        case .array(let a): return a.count == 0 ? "[]" : "\(a.count) item(s)"
        case .object: return "{...}"
        }
    }
}

struct AgentDynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
}

/// An approval the agent is waiting on, lifted out of an
/// `approval.request` frame. `prompt_id` is what `approval.respond` needs.
struct AgentApproval: Identifiable, Hashable {
    var id: String
    var command: String?
    var description: String?
    var sessionID: String?

    static func extract(from event: AgentEvent) -> AgentApproval? {
        guard event.frame.method == "approval.request",
              let params = event.frame.params,
              case .string(let pid) = params["prompt_id"] else { return nil }
        func text(_ key: String) -> String? {
            if case .string(let s)? = params[key] { return s }
            return nil
        }
        return AgentApproval(id: pid,
                             command: text("command"),
                             description: text("description"),
                             sessionID: text("session_id"))
    }
}

struct AgentSessionsResponse: Decodable, Hashable {
    var sessions: [AgentSession]
}

struct AgentSession: Decodable, Hashable, Identifiable {
    var id: String
    var title: String?
}

struct AgentMessagesResponse: Decodable, Hashable {
    var messages: [AgentMessage]
}

struct AgentMessage: Decodable, Hashable {
    var role: String?
    var content: String?
}

/// One-line text for a pushed frame, used by the live-steps list.
enum AgentEventSummary {
    static func text(for event: AgentEvent) -> String {
        guard let method = event.frame.method else { return "event #\(event.id)" }
        var parts = [method]
        if let params = event.frame.params, !params.isEmpty {
            for key in params.keys.sorted().prefix(3) {
                if let value = params[key]?.displayString, !value.isEmpty {
                    parts.append("\(key): \(value)")
                }
            }
        }
        return parts.joined(separator: " \u{2014} ")
    }
}
