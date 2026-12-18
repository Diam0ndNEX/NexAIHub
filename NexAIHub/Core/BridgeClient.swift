import Foundation

/// One event from a chat job stream (BRIDGE_API.md section 6).
enum JobStreamEvent: Equatable {
    case delta(JobDelta)
    case stats(JobStatsPayload)
    case done(JobDonePayload)
    case failed(String)
}

/// Typed client for every endpoint of BRIDGE_API.md.
struct BridgeClient {
    let host: String
    let port: Int
    let token: String
    /// "http" or "https" — https when the bridge is behind `tailscale serve` (M13).
    var scheme: String = "http"
    /// Per-request timeout override for slow endpoints (model load: 620 s).
    var timeout: TimeInterval = 15

    var baseURL: URL? { URL(string: "\(scheme)://\(host):\(port)") }

    /// One stored session per client (M11): configuration is applied once at
    /// init instead of building a URLSession per request. Per-request
    /// overrides go through request.timeoutInterval.
    let session: URLSession

    init(host: String, port: Int, token: String, scheme: String = "http",
         timeout: TimeInterval = 15) {
        self.host = host
        self.port = port
        self.token = token
        self.scheme = scheme
        self.timeout = timeout
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 700)
        config.urlCache = nil
        config.httpShouldSetCookies = false
        self.session = URLSession(configuration: config)
    }

    // MARK: - Errors

    private func mapError(_ error: Error) -> Error {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return BridgeError.timeout
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet,
                 .dnsLookupFailed, .cannotFindHost:
                return BridgeError.offline
            default: break
            }
        }
        return error
    }

    private func makeRequest(method: String, path: String, body: Data? = nil,
                             auth: Bool = true, timeoutOverride: TimeInterval? = nil) -> URLRequest? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        // Split an optional query string off the path so it is not escaped.
        var fullPath = path
        var query: String?
        if let q = fullPath.firstIndex(of: "?") {
            query = String(fullPath[fullPath.index(after: q)...])
            fullPath = String(fullPath[fullPath.startIndex..<q])
        }
        components.percentEncodedPath = fullPath.hasPrefix("/") ? String(fullPath.dropFirst()) : fullPath
        components.percentEncodedQuery = query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if auth { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        if let timeoutOverride { request.timeoutInterval = timeoutOverride }
        return request
    }

    private func body<T: Encodable>(_ value: T) throws -> Data {
        try BridgeJSON.encoder.encode(value)
    }

    /// Runs a request, decodes a non-2xx error body, and decodes the success type.
    /// M18: every request, reply and failure is also written to ActivityLog
    /// (method + URL + status + duration, or the URLError detail) — never the
    /// body, so the token and PIN stay out of the shareable log.
    private func send<T: Decodable>(_ type: T.Type, method: String, path: String,
                                    requestBody: Data? = nil, auth: Bool = true,
                                    timeoutOverride: TimeInterval? = nil) async throws -> T {
        guard let request = makeRequest(method: method, path: path, body: requestBody,
                                        auth: auth, timeoutOverride: timeoutOverride) else {
            ActivityLog.shared.log("BAD URL \(method) \(scheme)://\(host):\(port)\(path)",
                                   level: "err")
            throw BridgeError.offline
        }
        let url = request.url?.absoluteString ?? path
        ActivityLog.shared.log("-> \(method) \(url)", level: "net")
        let start = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let detail = (error as? URLError)
                .map { "URLError \($0.code.rawValue) (\($0.localizedDescription))" }
                ?? String(describing: error)
            ActivityLog.shared.log("<- FAIL after \(ms) ms: \(detail)", level: "err")
            throw mapError(error)
        }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        guard let http = response as? HTTPURLResponse else {
            ActivityLog.shared.log("<- NOT HTTP after \(ms) ms", level: "err")
            throw BridgeError.offline
        }
        if http.statusCode == 401 {
            ActivityLog.shared.log("<- 401 after \(ms) ms (token rejected)", level: "err")
            throw BridgeError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            ActivityLog.shared.log("<- \(http.statusCode) after \(ms) ms (\(data.count) B)",
                                   level: "err")
            if let err = try? BridgeJSON.decoder.decode(BridgeErrorResponse.self, from: data) {
                throw BridgeError.server(code: err.error, message: err.message)
            }
            throw BridgeError.httpStatus(http.statusCode)
        }
        do {
            let value = try BridgeJSON.decoder.decode(T.self, from: data)
            ActivityLog.shared.log("<- \(http.statusCode) OK after \(ms) ms (\(data.count) B)",
                                   level: "net")
            return value
        } catch {
            ActivityLog.shared.log("<- \(http.statusCode) but DECODE FAILED after \(ms) ms",
                                   level: "err")
            throw BridgeError.decoding(error)
        }
    }

    private func sendOk(method: String, path: String,
                        requestBody: Data? = nil) async throws -> OkResponse {
        try await send(OkResponse.self, method: method, path: path,
                       requestBody: requestBody)
    }

    // MARK: - Discovery (no auth)

    static func ping(host: String, port: Int, scheme: String = "http",
                     timeout: TimeInterval = 2.5) async throws -> PingInfo {
        let client = BridgeClient(host: host, port: port, token: "",
                                  scheme: scheme, timeout: timeout)
        return try await client.send(PingInfo.self, method: "GET", path: "/ping", auth: false)
    }

    /// Pair with the 6-digit PIN. Wrong PIN -> 403, lockout -> 429 (mapped to BridgeError.server).
    static func pair(host: String, port: Int, pin: String, device: String,
                     scheme: String = "http",
                     timeout: TimeInterval = 10) async throws -> PairResponse {
        let client = BridgeClient(host: host, port: port, token: "",
                                  scheme: scheme, timeout: timeout)
        let data = try BridgeJSON.encoder.encode(PairRequest(pin: pin, device: device))
        return try await client.send(PairResponse.self, method: "POST", path: "/v1/pair",
                                     requestBody: data, auth: false)
    }

    // MARK: - Status and system

    func status() async throws -> StatusInfo {
        try await send(StatusInfo.self, method: "GET", path: "/v1/status")
    }

    func system() async throws -> SystemSample {
        try await send(SystemSample.self, method: "GET", path: "/v1/system")
    }

    func systemHistory(seconds: Int = 600) async throws -> SystemHistoryResponse {
        try await send(SystemHistoryResponse.self, method: "GET",
                       path: "/v1/system/history?seconds=\(seconds)")
    }

    // MARK: - Models

    func models() async throws -> ModelsResponse {
        try await send(ModelsResponse.self, method: "GET", path: "/v1/models")
    }

    /// Synchronous on the laptop; can take minutes.
    func loadModel(key: String, contextLength: Int? = nil) async throws -> LoadResult {
        let data = try body(LoadModelRequest(key: key, contextLength: contextLength))
        return try await send(LoadResult.self, method: "POST", path: "/v1/models/load",
                              requestBody: data, timeoutOverride: 620)
    }

    func unloadModel(key: String? = nil, all: Bool = false) async throws -> OkResponse {
        let data = try body(UnloadModelRequest(key: key, all: all))
        return try await send(OkResponse.self, method: "POST", path: "/v1/models/unload",
                              requestBody: data)
    }

    func startServer() async throws -> OkResponse {
        try await sendOk(method: "POST", path: "/v1/server/start")
    }

    // MARK: - Chat jobs

    func createJob(_ request: ChatJobCreateRequest) async throws -> ChatJobCreated {
        let data = try body(request)
        return try await send(ChatJobCreated.self, method: "POST", path: "/v1/chat/jobs",
                              requestBody: data)
    }

    func job(id: String) async throws -> JobInfo {
        try await send(JobInfo.self, method: "GET", path: "/v1/chat/jobs/\(id)")
    }

    func jobs() async throws -> JobListResponse {
        try await send(JobListResponse.self, method: "GET", path: "/v1/chat/jobs")
    }

    func cancelJob(id: String) async throws -> OkResponse {
        try await sendOk(method: "POST", path: "/v1/chat/jobs/\(id)/cancel")
    }

    /// SSE stream of a job from delta index `from` (resume support).
    func streamJob(id: String, from: Int) -> AsyncThrowingStream<JobStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let request = makeRequest(method: "GET",
                                                    path: "/v1/chat/jobs/\(id)/stream?from=\(from)",
                                                    timeoutOverride: 120) else {
                        throw BridgeError.offline
                    }
                    ActivityLog.shared.log("-> STREAM /v1/chat/jobs/\(id)/stream?from=\(from)",
                                           level: "net")
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw BridgeError.offline }
                    if http.statusCode == 401 { throw BridgeError.unauthorized }
                    guard (200..<300).contains(http.statusCode) else {
                        ActivityLog.shared.log("<- STREAM \(http.statusCode) (job \(id))",
                                               level: "err")
                        throw BridgeError.httpStatus(http.statusCode)
                    }
                    var parser = SSEParser()
                    for try await line in bytes.lines {
                        if let event = parser.feed(line), let mapped = Self.mapStreamEvent(event) {
                            continuation.yield(mapped)
                        }
                        if Task.isCancelled { break }
                    }
                    // The final `done`/`error` event may never see a following
                    // `event:` line, so flush whatever is pending.
                    if let event = parser.flush(), let mapped = Self.mapStreamEvent(event) {
                        continuation.yield(mapped)
                    }
                    continuation.finish()
                } catch {
                    ActivityLog.shared.log("<- STREAM FAILED (job \(id)): \(error)", level: "err")
                    continuation.finish(throwing: mapError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func mapStreamEvent(_ event: SSEEvent) -> JobStreamEvent? {
        guard let data = event.data.data(using: .utf8) else { return nil }
        switch event.event {
        case "delta":
            return (try? BridgeJSON.decoder.decode(JobDelta.self, from: data))
                .map(JobStreamEvent.delta)
        case "stats":
            return (try? BridgeJSON.decoder.decode(JobStatsPayload.self, from: data))
                .map(JobStreamEvent.stats)
        case "done":
            return (try? BridgeJSON.decoder.decode(JobDonePayload.self, from: data))
                .map(JobStreamEvent.done)
        case "error":
            if let payload = try? BridgeJSON.decoder.decode(JobErrorPayload.self, from: data) {
                return .failed(payload.message)
            }
            return .failed(event.data)
        default:
            return nil // "ping" comments and unknown events
        }
    }

    // MARK: - Files

    private func q(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    func filesRoots() async throws -> FileRootsResponse {
        try await send(FileRootsResponse.self, method: "GET", path: "/v1/files/roots")
    }

    func filesList(root: String, path: String) async throws -> FileListResponse {
        try await send(FileListResponse.self, method: "GET",
                       path: "/v1/files/list?root=\(q(root))&path=\(q(path))")
    }

    func fileRead(root: String, path: String) async throws -> FileReadResponse {
        try await send(FileReadResponse.self, method: "GET",
                       path: "/v1/files/read?root=\(q(root))&path=\(q(path))")
    }

    func fileWrite(_ request: FileWriteRequest) async throws -> FileWriteResponse {
        let data = try body(request)
        return try await send(FileWriteResponse.self, method: "POST", path: "/v1/files/write",
                              requestBody: data)
    }

    /// Recursive quick-open search (M16 A4): case-insensitive substring
    /// match on root-relative paths inside the selected root.
    func fileSearch(root: String, query: String) async throws -> FileSearchResponse {
        try await send(FileSearchResponse.self, method: "GET",
                       path: "/v1/files/search?root=\(q(root))&q=\(q(query))")
    }

    // MARK: - Git (M16 A3)

    func gitStatus(root: String) async throws -> GitStatusResponse {
        try await send(GitStatusResponse.self, method: "GET",
                       path: "/v1/git/status?root=\(q(root))")
    }

    func gitDiff(root: String, path: String) async throws -> GitDiffResponse {
        try await send(GitDiffResponse.self, method: "GET",
                       path: "/v1/git/diff?root=\(q(root))&path=\(q(path))")
    }

    // MARK: - Conversations sync

    func conversations(since: Double? = nil) async throws -> ConversationListResponse {
        var path = "/v1/conversations"
        if let since { path += "?since=\(since)" }
        return try await send(ConversationListResponse.self, method: "GET", path: path)
    }

    func conversation(id: String) async throws -> Conversation {
        try await send(Conversation.self, method: "GET", path: "/v1/conversations/\(id)")
    }

    func putConversation(_ conversation: Conversation) async throws -> OkResponse {
        let data = try BridgeJSON.encoder.encode(conversation)
        return try await send(OkResponse.self, method: "PUT",
                              path: "/v1/conversations/\(conversation.id.uuidString)",
                              requestBody: data)
    }

    func deleteConversation(id: String) async throws -> OkResponse {
        try await sendOk(method: "DELETE", path: "/v1/conversations/\(id)")
    }

    // MARK: - Keep awake

    func keepAwake() async throws -> KeepAwakeState {
        try await send(KeepAwakeState.self, method: "GET", path: "/v1/keepawake")
    }


    func setKeepAwake(enabled: Bool) async throws -> KeepAwakeState {
        let data = try body(KeepAwakeRequest(enabled: enabled))
        return try await send(KeepAwakeState.self, method: "POST", path: "/v1/keepawake",
                              requestBody: data)
    }

    // MARK: - Agent relay (M14)

    func agentTask(prompt: String, sessionID: String? = nil) async throws -> AgentReceipt {
        let data = try body(AgentTaskRequest(prompt: prompt, sessionID: sessionID))
        return try await send(AgentReceipt.self, method: "POST", path: "/v1/agent/tasks",
                              requestBody: data, timeoutOverride: 30)
    }

    func agentSessions() async throws -> AgentSessionsResponse {
        try await send(AgentSessionsResponse.self, method: "GET", path: "/v1/agent/sessions")
    }

    func agentMessages(sessionID: String) async throws -> AgentMessagesResponse {
        try await send(AgentMessagesResponse.self, method: "GET",
                       path: "/v1/agent/sessions/\(sessionID)/messages")
    }

    func agentRespond(promptID: String, choice: String, sessionID: String? = nil) async throws -> OkResponse {
        struct RespondRequest: Encodable {
            var choice: String
            var sessionID: String?
            enum CodingKeys: String, CodingKey {
                case choice
                case sessionID = "session_id"
            }
        }
        let data = try body(RespondRequest(choice: choice, sessionID: sessionID))
        return try await sendOk(method: "POST",
                                path: "/v1/agent/approvals/\(promptID)/respond",
                                requestBody: data)
    }

    func agentInterrupt(sessionID: String) async throws -> OkResponse {
        struct InterruptRequest: Encodable {
            var sessionID: String
            enum CodingKeys: String, CodingKey {
                case sessionID = "session_id"
            }
        }
        let data = try body(InterruptRequest(sessionID: sessionID))
        return try await sendOk(method: "POST", path: "/v1/agent/interrupt",
                                requestBody: data)
    }

    /// SSE feed of pushed gateway frames, resumable from `since`.
    func agentEvents(since: Int) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let request = makeRequest(method: "GET",
                                                    path: "/v1/agent/events?since=\(since)",
                                                    timeoutOverride: 180) else {
                        throw BridgeError.offline
                    }
                    ActivityLog.shared.log("-> STREAM /v1/agent/events?since=\(since)",
                                           level: "net")
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw BridgeError.offline }
                    if http.statusCode == 401 { throw BridgeError.unauthorized }
                    guard (200..<300).contains(http.statusCode) else {
                        ActivityLog.shared.log("<- STREAM \(http.statusCode) (agent events)",
                                               level: "err")
                        throw BridgeError.httpStatus(http.statusCode)
                    }
                    var parser = SSEParser()
                    for try await line in bytes.lines {
                        if let event = parser.feed(line), let mapped = Self.mapAgentEvent(event) {
                            continuation.yield(mapped)
                        }
                        if Task.isCancelled { break }
                    }
                    if let event = parser.flush(), let mapped = Self.mapAgentEvent(event) {
                        continuation.yield(mapped)
                    }
                    continuation.finish()
                } catch {
                    ActivityLog.shared.log("<- STREAM FAILED (agent events): \(error)",
                                           level: "err")
                    continuation.finish(throwing: mapError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Control frames (`{"done":true}`) carry no id/frame and map to nil.
    static func mapAgentEvent(_ event: SSEEvent) -> AgentEvent? {
        guard let data = event.data.data(using: .utf8) else { return nil }
        return try? BridgeJSON.decoder.decode(AgentEvent.self, from: data)
    }
}

// MARK: - BridgeError

enum BridgeError: LocalizedError {
    case offline
    case unauthorized
    case server(code: String, message: String?)
    case decoding(Error)
    case timeout
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .offline:
            "Can't reach your laptop. Check that Nex Bridge is running."
        case .unauthorized:
            "The pairing token was rejected. Re-pair with the PIN from the bridge."
        case .server(_, let message):
            message ?? "The bridge reported an error."
        case .decoding:
            "Unexpected response from the bridge."
        case .timeout:
            "Your laptop took too long to answer."
        case .httpStatus(let code):
            "Bridge error (HTTP \(code))."
        }
    }
}