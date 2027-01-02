import Foundation

/// One event from a chat job stream (BRIDGE_API.md section 6).
enum JobStreamEvent: Equatable {
    case delta(JobDelta)
    case stats(JobStatsPayload)
    case done(JobDonePayload)
    case failed(String)
}

/// Typed client for every endpoint of BRIDGE_API.md. Since M19 the route
/// set is the control-panel one: status/system, services, saved commands,
/// free terminal, model speed, chat jobs and keep-awake. The old
/// models/files/git/conversations/agent routes are gone (404 by design).
struct BridgeClient {
    let host: String
    let port: Int
    let token: String
    /// "http" or "https" — https when the bridge is behind `tailscale serve` (M13).
    var scheme: String = "http"
    /// Per-request timeout override for slow endpoints (commands: up to 600 s).
    var timeout: TimeInterval = 15

    var baseURL: URL? { URL(string: "\(scheme)://\(host):\(port)") }

    /// One stored session per client (M11): configuration is applied once at
    /// init instead of building a URLSession per request. Per-request
    /// overrides go through request.timeoutInterval.
    let session: URLSession
    private let trust: HomeTrust?
    /// Under which name the answers of this laptop are kept; nil keeps none.
    private let laptop: String?
    /// Asks nobody: only what was kept, everything else is "offline".
    private let fromMemory: Bool

    init(host: String, port: Int, token: String, scheme: String = "http",
         timeout: TimeInterval = 15, trust: HomeTrust? = nil, laptop: String? = nil, fromMemory: Bool = false) {
        self.laptop = laptop
        self.fromMemory = fromMemory
        self.host = host
        self.port = port
        self.token = token
        self.scheme = scheme
        self.timeout = timeout
        self.trust = trust
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 700)
        config.urlCache = nil
        config.httpShouldSetCookies = false
        self.session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
    }

    // MARK: - Errors

    func mapError(_ error: Error) -> Error {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled where trust?.refused == true: return BridgeError.offline
            case .timedOut: return BridgeError.timeout
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet,
                 .dnsLookupFailed, .cannotFindHost:
                return BridgeError.offline
            default: break
            }
        }
        return error
    }

    // Internal (not private) so the URL-construction regression tests can
    // call it directly — the "BAD URL" bug lived exactly here.
    func makeRequest(method: String, path: String, body: Data? = nil,
                             auth: Bool = true, timeoutOverride: TimeInterval? = nil) -> URLRequest? {
        if fromMemory { return nil }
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
        // The leading slash MUST stay: with a host set, URLComponents.url
        // returns nil for a path that does not start with "/", and every
        // request died with "BAD URL" before touching the network — this
        // is why pairing never worked. `path` percent-encodes as needed.
        components.path = fullPath.hasPrefix("/") ? fullPath : "/" + fullPath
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

    func body<T: Encodable>(_ value: T) throws -> Data {
        try BridgeJSON.encoder.encode(value)
    }

    /// Runs a request, decodes a non-2xx error body, and decodes the success type.
    /// M18: every request, reply and failure is also written to ActivityLog
    /// (method + URL + status + duration, or the URLError detail) — never the
    /// body, so the token and PIN stay out of the shareable log.
    func send<T: Decodable>(_ type: T.Type, method: String, path: String,
                                    requestBody: Data? = nil, auth: Bool = true,
                                    timeoutOverride: TimeInterval? = nil) async throws -> T {
        if fromMemory {
            guard method == "GET", let laptop, let data = AnswerStore.shared.find(laptop: laptop, path: path),
                  let value = try? BridgeJSON.decoder.decode(T.self, from: data) else { throw BridgeError.offline }
            return value
        }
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
            // Stopped by the app itself, for example because another address
            // was faster, or a look whether an address answers at all.
            let harmless = error.isCancelled || path == "/ping"
            ActivityLog.shared.log("<- \(harmless ? "no answer" : "FAIL") after \(ms) ms: \(detail)", level: harmless ? "net" : "err")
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
            if method == "GET", let laptop { AnswerStore.shared.keep(data, laptop: laptop, path: path) }
            return value
        } catch {
            ActivityLog.shared.log("<- \(http.statusCode) but DECODE FAILED after \(ms) ms",
                                   level: "err")
            throw BridgeError.decoding(error)
        }
    }

    // MARK: - Discovery (no auth)

    static func ping(host: String, port: Int, scheme: String = "http",
                     timeout: TimeInterval = 2.5, trust: HomeTrust? = nil) async throws -> PingInfo {
        let client = BridgeClient(host: host, port: port, token: "",
                                  scheme: scheme, timeout: timeout, trust: trust)
        // A URLSession lives until it is invalidated; every probe leaked one.
        defer { client.session.finishTasksAndInvalidate() }
        return try await client.send(PingInfo.self, method: "GET", path: "/ping", auth: false)
    }

    /// Pair with the 6-digit PIN. Wrong PIN -> 403, lockout -> 429 (mapped to BridgeError.server).
    static func pair(host: String, port: Int, pin: String, device: String,
                     scheme: String = "http",
                     timeout: TimeInterval = 10, trust: HomeTrust? = nil) async throws -> PairResponse {
        let client = BridgeClient(host: host, port: port, token: "",
                                  scheme: scheme, timeout: timeout, trust: trust)
        defer { client.session.finishTasksAndInvalidate() }
        let data = try BridgeJSON.encoder.encode(PairRequest(pin: pin, device: device))
        return try await client.send(PairResponse.self, method: "POST", path: "/v1/pair",
                                     requestBody: data, auth: false)
    }

    // MARK: - Ways to the laptop (5.5)

    func access() async throws -> LaptopAccess {
        try await send(LaptopAccess.self, method: "GET", path: "/v1/access")
    }

    func setAccess(_ change: LaptopAccessChange) async throws -> LaptopAccess {
        try await send(LaptopAccess.self, method: "POST", path: "/v1/access", requestBody: try body(change))
    }

    /// Windows then asks on the laptop's screen.
    func allowAtHome() async throws -> LaptopAccess {
        try await send(LaptopAccess.self, method: "POST", path: "/v1/access/allow")
    }

    func startTailscale() async throws -> LaptopAccess {
        try await send(LaptopAccess.self, method: "POST", path: "/v1/access/tailscale", timeoutOverride: 60)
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

    // MARK: - Services (M19)

    func services() async throws -> ServiceListResponse {
        try await send(ServiceListResponse.self, method: "GET", path: "/v1/services",
                       timeoutOverride: 25)
    }

    /// Start/stop/restart one service. Starting a service whose port is
    /// taken by another one answers 409 with the conflict list; that is
    /// surfaced as .serviceConflict so the UI can offer "stop it first".
    func serviceAction(id: String, action: String,
                       stopConflicts: Bool = false) async throws -> ServiceActionResult {
        let requestBody = try body(ServiceActionRequest(stopConflicts: stopConflicts))
        // The Hermes CLI alone may take up to 90 s for a restart.
        guard let request = makeRequest(method: "POST",
                                        path: "/v1/services/\(id)/\(action)",
                                        body: requestBody, timeoutOverride: 110) else {
            throw BridgeError.offline
        }
        let url = request.url?.absoluteString ?? "/v1/services/\(id)/\(action)"
        ActivityLog.shared.log("-> POST \(url)", level: "net")
        let start = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw mapError(error)
        }
        guard let http = response as? HTTPURLResponse else { throw BridgeError.offline }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        switch http.statusCode {
        case 200..<300:
            ActivityLog.shared.log("<- \(http.statusCode) OK after \(ms) ms", level: "net")
            do {
                return try BridgeJSON.decoder.decode(ServiceActionResult.self, from: data)
            } catch {
                throw BridgeError.decoding(error)
            }
        case 401:
            throw BridgeError.unauthorized
        case 409:
            ActivityLog.shared.log("<- 409 conflict after \(ms) ms", level: "err")
            if let conflict = try? BridgeJSON.decoder
                .decode(ServiceConflictPayload.self, from: data) {
                throw BridgeError.serviceConflict(conflict)
            }
            throw BridgeError.server(code: "conflict", message: "Port conflict.")
        default:
            ActivityLog.shared.log("<- \(http.statusCode) after \(ms) ms", level: "err")
            if let err = try? BridgeJSON.decoder.decode(BridgeErrorResponse.self, from: data) {
                throw BridgeError.server(code: err.error, message: err.message)
            }
            throw BridgeError.httpStatus(http.statusCode)
        }
    }

    // MARK: - Saved commands (M19)

    func commands() async throws -> CommandListResponse {
        try await send(CommandListResponse.self, method: "GET", path: "/v1/commands")
    }

    /// Runs a saved command by id — the command text never leaves the
    /// laptop. The optional timeout overrides the command's own one.
    func runCommand(id: String, timeoutS: Int? = nil) async throws -> ShellResult {
        var requestBody: Data?
        if let timeoutS {
            requestBody = try body(CommandRunRequest(timeoutS: timeoutS))
        }
        // The command itself can run up to its timeout (max 600 s); give
        // the HTTP request headroom on top of that.
        let override = TimeInterval((timeoutS ?? 60) + 20)
        return try await send(ShellResult.self, method: "POST",
                              path: "/v1/commands/\(id)/run",
                              requestBody: requestBody,
                              timeoutOverride: override)
    }

    // MARK: - Free terminal (M19; off unless the owner enabled it)

    func terminal(command: String, timeoutS: Int? = nil) async throws -> ShellResult {
        try await send(ShellResult.self, method: "POST", path: "/v1/terminal",
                       requestBody: try body(TerminalRequest(command: command,
                                                             timeoutS: timeoutS)),
                       timeoutOverride: TimeInterval((timeoutS ?? 30) + 20))
    }

    // MARK: - M21 phase 2 (streaming terminal, log viewer, backup)

    /// Starts a terminal command as a streaming job; poll
    /// terminalOutput for the growing output while it runs.
    func terminalRun(command: String, timeoutS: Int? = nil) async throws -> TerminalRunResponse {
        try await send(TerminalRunResponse.self, method: "POST",
                       path: "/v1/terminal/run",
                       requestBody: try body(TerminalRequest(command: command,
                                                             timeoutS: timeoutS)))
    }

    func terminalOutput(jobID: String, after: Int) async throws -> TerminalOutput {
        try await send(TerminalOutput.self, method: "GET",
                       path: "/v1/terminal/run/\(jobID)?after=\(after)")
    }

    func terminalCancel(jobID: String) async throws -> TerminalCancelResponse {
        try await send(TerminalCancelResponse.self, method: "POST",
                       path: "/v1/terminal/run/\(jobID)/cancel")
    }

    /// The log viewer's tail source (M21 phase 2). `lines` is
    /// clamped to 1..5000 on the laptop.
    /// Where Basalt's own web page is. The laptop sets up the way to it.
    func modelPage() async throws -> ModelPage {
        try await send(ModelPage.self, method: "POST", path: "/v1/model/page",
                       timeoutOverride: 70)
    }

    func serviceLog(id: String, lines: Int = 300) async throws -> ServiceLogResponse {
        try await send(ServiceLogResponse.self, method: "GET",
                       path: "/v1/services/\(id)/log?lines=\(lines)")
    }

    /// Services + commands + schedules as one backup file (M21 phase 2).
    func backupExport() async throws -> BackupFile {
        try await send(BackupFile.self, method: "GET",
                       path: "/v1/backup/export", timeoutOverride: 30)
    }

    func backupImport(_ file: BackupFile) async throws -> BackupImportResult {
        try await send(BackupImportResult.self, method: "POST",
                       path: "/v1/backup/import",
                       requestBody: try body(file), timeoutOverride: 30)
    }

    // MARK: - Model speed (M19)

    func modelSpeed() async throws -> ModelSpeedResponse {
        try await send(ModelSpeedResponse.self, method: "GET", path: "/v1/model/speed?limit=200")
    }

    // MARK: - Chat jobs

    func createJob(_ request: ChatJobCreateRequest) async throws -> ChatJobCreated {
        try await send(ChatJobCreated.self, method: "POST", path: "/v1/chat/jobs",
                       requestBody: try body(request))
    }

    func job(id: String) async throws -> JobInfo {
        try await send(JobInfo.self, method: "GET", path: "/v1/chat/jobs/\(id)")
    }

    func jobs() async throws -> JobListResponse {
        try await send(JobListResponse.self, method: "GET", path: "/v1/chat/jobs")
    }

    func cancelJob(id: String) async throws -> OkResponse {
        try await send(OkResponse.self, method: "POST",
                       path: "/v1/chat/jobs/\(id)/cancel")
    }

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
                    var parser = SSEParser(oneLine: true)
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

    // MARK: - Keep awake

    func keepAwake() async throws -> KeepAwakeState {
        try await send(KeepAwakeState.self, method: "GET", path: "/v1/keepawake")
    }

    func setKeepAwake(enabled: Bool) async throws -> KeepAwakeState {
        try await send(KeepAwakeState.self, method: "POST", path: "/v1/keepawake",
                       requestBody: try body(KeepAwakeRequest(enabled: enabled)))
    }

    // MARK: - Command management (M20)

    /// Add a saved command on the laptop. The id is slugified from the
    /// name when absent; a taken id gets a -2 suffix there.
    func createCommand(_ request: CommandCreateRequest) async throws -> CommandInfo {
        let response: CommandResponse = try await send(CommandResponse.self,
                                                       method: "POST",
                                                       path: "/v1/commands",
                                                       requestBody: try body(request))
        return response.command
    }

    /// Edit one saved command in place; only the provided fields change.
    func updateCommand(id: String, _ request: CommandUpdateRequest) async throws -> CommandInfo {
        let response: CommandResponse = try await send(CommandResponse.self,
                                                       method: "PUT",
                                                       path: "/v1/commands/\(id)",
                                                       requestBody: try body(request))
        return response.command
    }

    func deleteCommand(id: String) async throws -> CommandRemovedResponse {
        try await send(CommandRemovedResponse.self, method: "DELETE",
                       path: "/v1/commands/\(id)")
    }

    /// The most recent saved-command runs (newest first, max 50).
    func commandHistory() async throws -> CommandHistoryResponse {
        try await send(CommandHistoryResponse.self, method: "GET",
                       path: "/v1/commands/history")
    }

    // MARK: - Laptop power (M20)

    func power() async throws -> PowerInfo {
        try await send(PowerInfo.self, method: "GET", path: "/v1/power")
    }

    /// Sleep / restart / shut the laptop down. `dryRun` returns the
    /// command that would run without running it (used by tests).
    func powerAction(action: String, delayS: Int? = nil,
                     dryRun: Bool = false) async throws -> PowerResult {
        try await send(PowerResult.self, method: "POST", path: "/v1/power",
                       requestBody: try body(PowerRequest(action: action,
                                                          delayS: delayS,
                                                          dryRun: dryRun)))
    }

    /// Cancel a pending scheduled restart/shutdown.
    func powerCancel(dryRun: Bool = false) async throws -> PowerResult {
        try await send(PowerResult.self, method: "POST", path: "/v1/power/cancel",
                       requestBody: try body(PowerCancelRequest(dryRun: dryRun)))
    }

    // MARK: - Schedules (M20)

    func schedules() async throws -> ScheduleListResponse {
        try await send(ScheduleListResponse.self, method: "GET",
                       path: "/v1/schedules")
    }

    func createSchedule(_ request: ScheduleCreateRequest) async throws -> ScheduleInfo {
        let response: ScheduleResponse = try await send(ScheduleResponse.self,
                                                        method: "POST",
                                                        path: "/v1/schedules",
                                                        requestBody: try body(request))
        return response.schedule
    }

    func toggleSchedule(id: String, enabled: Bool) async throws -> ScheduleInfo {
        let response: ScheduleResponse = try await send(ScheduleResponse.self,
                                                        method: "POST",
                                                        path: "/v1/schedules/\(id)/toggle",
                                                        requestBody: try body(
                                                            ScheduleToggleRequest(enabled: enabled)))
        return response.schedule
    }

    func deleteSchedule(id: String) async throws -> ScheduleRemovedResponse {
        try await send(ScheduleRemovedResponse.self, method: "DELETE",
                       path: "/v1/schedules/\(id)")
    }

    // MARK: - Events stream (M20)

    /// GET /v1/events: the snapshot frame first, then live
    /// service/battery/schedule events until the stream is cancelled
    /// (BRIDGE_API.md section 15). The bridge pings every 20 s, so the
    /// request timeout only fires when the laptop truly goes quiet.
    func events() -> AsyncThrowingStream<BridgeEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let request = makeRequest(method: "GET",
                                                    path: "/v1/events",
                                                    timeoutOverride: 120) else {
                        throw BridgeError.offline
                    }
                    ActivityLog.shared.log("-> STREAM /v1/events", level: "net")
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw BridgeError.offline
                    }
                    if http.statusCode == 401 { throw BridgeError.unauthorized }
                    guard (200..<300).contains(http.statusCode) else {
                        ActivityLog.shared.log("<- STREAM /v1/events \(http.statusCode)",
                                               level: "err")
                        throw BridgeError.httpStatus(http.statusCode)
                    }
                    var parser = SSEParser(oneLine: true)
                    for try await line in bytes.lines {
                        if let event = parser.feed(line),
                           let mapped = Self.mapBridgeEvent(event) {
                            continuation.yield(mapped)
                        }
                        if Task.isCancelled { break }
                    }
                    continuation.finish()
                } catch {
                    ActivityLog.shared.log("<- STREAM /v1/events ended: \(error.localizedDescription)", level: error.isCancelled ? "net" : "err")
                    continuation.finish(throwing: mapError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func mapBridgeEvent(_ event: SSEEvent) -> BridgeEvent? {
        guard let data = event.data.data(using: .utf8) else { return nil }
        switch event.event {
        case "snapshot":
            return (try? BridgeJSON.decoder.decode(EventSnapshot.self, from: data))
                .map(BridgeEvent.snapshot)
        case "service_state":
            return (try? BridgeJSON.decoder
                .decode(ServiceStateEvent.self, from: data))
                .map(BridgeEvent.serviceState)
        case "battery":
            return (try? BridgeJSON.decoder.decode(BatteryEvent.self, from: data))
                .map(BridgeEvent.battery)
        case "schedule_run":
            return (try? BridgeJSON.decoder
                .decode(ScheduleRunEvent.self, from: data))
                .map(BridgeEvent.scheduleRun)
        case "watchdog":
            return (try? BridgeJSON.decoder
                .decode(WatchdogEvent.self, from: data))
                .map(BridgeEvent.watchdog)
        case "ram_low":
            return (try? BridgeJSON.decoder
                .decode(RamLowEvent.self, from: data))
                .map(BridgeEvent.ramLow)
        case "alert":
            return (try? BridgeJSON.decoder.decode(AlertEvent.self, from: data))
                .map(BridgeEvent.alert)
        case "terminal_done":
            return (try? BridgeJSON.decoder.decode(TerminalDoneEvent.self, from: data))
                .map(BridgeEvent.terminalDone)
        case "terminals":
            return .terminals
        case "automation":
            return (try? BridgeJSON.decoder.decode(AutomationEvent.self, from: data))
                .map(BridgeEvent.automation)
        case "sent":
            return (try? BridgeJSON.decoder.decode(SentEvent.self, from: data)).map(BridgeEvent.sent)
        default:
            return nil // ": ping" comments and unknown events
        }
    }

    // MARK: - 5.1

    func automations() async throws -> AutomationList {
        try await send(AutomationList.self, method: "GET", path: "/v1/automations")
    }
    func addAutomation(_ rule: AutomationRequest) async throws {
        _ = try await send(AutomationReply.self, method: "POST", path: "/v1/automations", requestBody: try body(rule))
    }
    func setAutomation(_ id: String, enabled: Bool) async throws {
        _ = try await send(AutomationReply.self, method: "POST", path: "/v1/automations/\(id)/toggle",
                           requestBody: try body(["enabled": enabled]))
    }
    func runAutomation(_ id: String) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/automations/\(id)/run",
                       requestBody: try body(EmptyBody()), timeoutOverride: 120)
    }
    func deleteAutomation(_ id: String) async throws {
        _ = try await send(OkResponse.self, method: "DELETE", path: "/v1/automations/\(id)")
    }
    func searchLogs(_ text: String) async throws -> LogSearchResult {
        try await send(LogSearchResult.self, method: "GET", path: "/v1/logs/search?limit=300&q=\(Self.escape(text))")
    }
    func openOnLaptop(_ address: String) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/open", requestBody: try body(["url": address]))
    }
    /// A sample every two seconds, without asking each time.
    func systemStream() -> AsyncThrowingStream<SystemSample, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let request = makeRequest(method: "GET", path: "/v1/system/stream", timeoutOverride: 40) else { throw BridgeError.offline }
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw BridgeError.offline }
                    if http.statusCode == 401 { throw BridgeError.unauthorized }
                    guard (200..<300).contains(http.statusCode) else { throw BridgeError.httpStatus(http.statusCode) }
                    for try await line in bytes.lines where line.hasPrefix("data: ") {
                        continuation.yield(try BridgeJSON.decoder.decode(SystemSample.self, from: Data(line.utf8.dropFirst(6))))
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: mapError(error)) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 5.1 terminals

    func terminals() async throws -> TerminalList {
        try await send(TerminalList.self, method: "GET", path: "/v1/terminals")
    }
    func openTerminal(_ request: TerminalOpenRequest) async throws -> TerminalInfo {
        try await send(TerminalReply.self, method: "POST", path: "/v1/terminals",
                       requestBody: try body(request)).terminal
    }
    func changeTerminal(_ id: String, _ request: TerminalChangeRequest) async throws -> TerminalInfo {
        try await send(TerminalReply.self, method: "PUT", path: "/v1/terminals/\(id)",
                       requestBody: try body(request)).terminal
    }
    func closeTerminal(_ id: String) async throws {
        _ = try await send(OkResponse.self, method: "DELETE", path: "/v1/terminals/\(id)")
    }
    func resizeTerminal(_ id: String, cols: Int, rows: Int) async throws {
        _ = try await send(OkResponse.self, method: "POST", path: "/v1/terminals/\(id)/resize",
                           requestBody: try body(["cols": cols, "rows": rows]))
    }
    func clearTerminal(_ id: String) async throws {
        _ = try await send(OkResponse.self, method: "POST", path: "/v1/terminals/\(id)/clear",
                           requestBody: try body(EmptyBody()))
    }
    func arrangeTerminals(_ ids: [String]) async throws {
        _ = try await send(OkResponse.self, method: "POST", path: "/v1/terminals/order",
                           requestBody: try body(["ids": ids]))
    }
    func terminalHistory() async throws -> [TerminalRun] {
        try await send(TerminalHistory.self, method: "GET", path: "/v1/terminals/history").commands
    }
    func clearTerminalHistory() async throws {
        _ = try await send(OkResponse.self, method: "DELETE", path: "/v1/terminals/history")
    }
    /// Not through `send`: every key would fill the activity log, and what is
    /// typed can be a password.
    func typeInTerminal(_ id: String, _ text: String) async throws {
        guard let request = makeRequest(method: "POST", path: "/v1/terminals/\(id)/input",
                                        body: try body(["data": text])) else { throw BridgeError.offline }
        do {
            let (data, response) = try await session.data(for: request)
            try Self.check(response, data)
        } catch {
            throw mapError(error)
        }
    }
    func uploadToTerminal(_ id: String, name: String, file: URL) async throws -> TerminalUpload {
        guard var request = makeRequest(method: "POST",
                                        path: "/v1/terminals/\(id)/file?name=\(Self.escape(name))",
                                        timeoutOverride: 300) else { throw BridgeError.offline }
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await session.upload(for: request, fromFile: file)
            try Self.check(response, data)
            return try BridgeJSON.decoder.decode(TerminalUpload.self, from: data)
        } catch {
            throw mapError(error)
        }
    }
    func downloadFromTerminal(_ id: String, path: String) async throws -> URL {
        let name = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "file"
        return try await download("/v1/terminals/\(id)/file?path=\(Self.escape(path))", name: name)
    }
    /// What a terminal prints from `from` on, live.
    func streamTerminal(_ id: String, from: Int) -> AsyncThrowingStream<TerminalStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let request = makeRequest(method: "GET", path: "/v1/terminals/\(id)/stream?from=\(from)",
                                                    timeoutOverride: 40) else { throw BridgeError.offline }
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw BridgeError.offline }
                    if http.statusCode == 401 { throw BridgeError.unauthorized }
                    guard (200..<300).contains(http.statusCode) else { throw BridgeError.httpStatus(http.statusCode) }
                    // The bridge writes one "data:" line per event. Waiting for
                    // the event after it would show every key one key late.
                    var name = ""
                    for try await line in bytes.lines {
                        if line.hasPrefix("event: ") {
                            name = String(line.dropFirst(7))
                        } else if line.hasPrefix("data: ") {
                            let data = Data(line.utf8.dropFirst(6))
                            switch name {
                            case "data":
                                let chunk = try BridgeJSON.decoder.decode(TerminalChunk.self, from: data)
                                continuation.yield(.text(chunk.d, end: chunk.end))
                            case "reset":
                                let chunk = try BridgeJSON.decoder.decode(TerminalChunk.self, from: data)
                                continuation.yield(.reset(chunk.d, end: chunk.end))
                            case "state":
                                continuation.yield(.state(try BridgeJSON.decoder.decode(TerminalInfo.self, from: data)))
                            case "over":
                                continuation.yield(.over(try BridgeJSON.decoder.decode(TerminalInfo.self, from: data)))
                            default: break
                            }
                        }
                        if Task.isCancelled { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: mapError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 4.0

    func stack() async throws -> StackState {
        try await send(StackState.self, method: "GET", path: "/v1/stack")
    }

    /// "start" or "stop".
    func stackRun(_ action: String) async throws -> StackState {
        try await send(StackState.self, method: "POST", path: "/v1/stack/\(action)",
                       requestBody: try body(EmptyBody()))
    }

    func stackCancel() async throws -> StackState {
        try await send(StackState.self, method: "POST", path: "/v1/stack/cancel",
                       requestBody: try body(EmptyBody()))
    }

    func stackSelect(_ ids: [String]) async throws -> StackState {
        try await send(StackState.self, method: "POST", path: "/v1/stack/services",
                       requestBody: try body(StackSelection(services: ids)))
    }

    func timeline(limit: Int = 200) async throws -> TimelineResponse {
        try await send(TimelineResponse.self, method: "GET",
                       path: "/v1/timeline?limit=\(limit)")
    }

    /// 4.2: the same chats on every device.
    func syncChats(_ request: ChatSyncRequest) async throws -> ChatSyncResponse {
        try await send(ChatSyncResponse.self, method: "POST", path: "/v1/chats/sync",
                       requestBody: try body(request), timeoutOverride: 60)
    }

    // MARK: - Files (4.3)

    /// A value for a query string: everything special is escaped.
    static func escape(_ value: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        allowed.insert(charactersIn: "0123456789-._~/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    func answerScript(job: String, step: String, answer: String) async throws {
        _ = try await send(OkResponse.self, method: "POST", path: "/v1/chat/jobs/\(job)/answer",
                           requestBody: try body(ScriptAnswer(step: step, answer: answer)))
    }

    func countTokens(_ request: ChatCountRequest) async throws -> ChatCountResponse {
        try await send(ChatCountResponse.self, method: "POST", path: "/v1/chat/count",
                       requestBody: try body(request), timeoutOverride: 60)
    }

    func copyChatFiles(from source: UUID, to chat: UUID) async throws {
        _ = try await send(ChatFilesResponse.self, method: "POST",
                           path: "/v1/chat/files/\(chat.uuidString)/copy",
                           requestBody: try body(["from": source.uuidString]))
    }

    func chatFiles(chat: UUID) async throws -> [ChatFile] {
        try await send(ChatFilesResponse.self, method: "GET",
                       path: "/v1/chat/files/\(chat.uuidString)").files
    }

    func deleteChatFile(chat: UUID, path: String) async throws {
        _ = try await send(OkResponse.self, method: "DELETE",
                           path: "/v1/chat/files/\(chat.uuidString)?path=\(Self.escape(path))")
    }

    func deleteChatFiles(chat: UUID) async throws {
        _ = try await send(OkResponse.self, method: "DELETE",
                           path: "/v1/chat/files/\(chat.uuidString)")
    }

    func uploadChatFile(chat: UUID, name: String, file: URL) async throws -> UploadedFile {
        guard var request = makeRequest(method: "POST",
                                        path: "/v1/chat/files/\(chat.uuidString)?path=\(Self.escape(name))",
                                        timeoutOverride: 120) else { throw BridgeError.offline }
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await session.upload(for: request, fromFile: file)
            try Self.check(response, data)
            return try BridgeJSON.decoder.decode(UploadedFile.self, from: data)
        } catch {
            throw mapError(error)
        }
    }

    func downloadChatFile(chat: UUID, path: String) async throws -> URL {
        try await download("/v1/chat/files/\(chat.uuidString)/content?path=\(Self.escape(path))",
                           name: (path as NSString).lastPathComponent)
    }

    func downloadAllChatFiles(chat: UUID, name: String) async throws -> URL {
        try await download("/v1/chat/files/\(chat.uuidString)/zip", name: name)
    }

    func laptopFolders() async throws -> LaptopFolders {
        try await send(LaptopFolders.self, method: "GET", path: "/v1/laptop-files")
    }

    func openLaptopFolder(_ path: String) async throws -> LaptopFolders {
        try await send(LaptopFolders.self, method: "POST", path: "/v1/laptop-files",
                       requestBody: try body(FolderRequest(path: path)))
    }

    func closeLaptopFolder(_ path: String) async throws -> LaptopFolders {
        try await send(LaptopFolders.self, method: "DELETE", path: "/v1/laptop-files",
                       requestBody: try body(FolderRequest(path: path)))
    }

    func listLaptopFolder(_ folder: Int, path: String) async throws -> LaptopListing {
        try await send(LaptopListing.self, method: "GET",
                       path: "/v1/laptop-files/list?folder=\(folder)&path=\(Self.escape(path))")
    }

    func downloadLaptopFile(_ folder: Int, path: String) async throws -> URL {
        try await download("/v1/laptop-files/content?folder=\(folder)&path=\(Self.escape(path))",
                           name: (path as NSString).lastPathComponent)
    }

    /// Saves to a temporary place under its real name, for previews and the
    /// share sheet.
    func download(_ path: String, name: String) async throws -> URL {
        guard let request = makeRequest(method: "GET", path: path, timeoutOverride: 120)
        else { throw BridgeError.offline }
        ActivityLog.shared.log("-> download \(name)", level: "net")
        do {
            let (file, response) = try await session.download(for: request)
            let failed = (response as? HTTPURLResponse).map { $0.statusCode >= 300 } ?? true
            try Self.check(response, failed ? (try? Data(contentsOf: file)) ?? Data() : Data())
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("downloads/\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(name.isEmpty ? "file" : name)
            try FileManager.default.moveItem(at: file, to: target)
            return target
        } catch {
            ActivityLog.shared.log("<- download failed: \(error.localizedDescription)", level: "err")
            throw mapError(error)
        }
    }

    static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw BridgeError.offline }
        if http.statusCode == 401 { throw BridgeError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            if let error = try? BridgeJSON.decoder.decode(BridgeErrorResponse.self, from: data) {
                throw BridgeError.server(code: error.error, message: error.message)
            }
            throw BridgeError.httpStatus(http.statusCode)
        }
    }

    /// 4.2: the settings that are the same on every device.
    func syncSettings(_ values: SharedSettings) async throws -> SharedSettings {
        try await send(SharedSettings.self, method: "POST", path: "/v1/app-settings/sync",
                       requestBody: try body(values))
    }

    func clearTimeline() async throws -> OkResponse {
        try await send(OkResponse.self, method: "DELETE", path: "/v1/timeline")
    }

    func usage(days: Int = 14) async throws -> UsageResponse {
        try await send(UsageResponse.self, method: "GET", path: "/v1/usage?days=\(days)")
    }

    func checkup() async throws -> CheckupResponse {
        try await send(CheckupResponse.self, method: "GET", path: "/v1/checkup",
                       timeoutOverride: 30)
    }

    func updates() async throws -> UpdatesState {
        try await send(UpdatesState.self, method: "GET", path: "/v1/updates")
    }

    func updatesCheck() async throws -> UpdatesState {
        try await send(UpdatesState.self, method: "POST", path: "/v1/updates/check",
                       requestBody: try body(EmptyBody()))
    }

    func updatesRun(_ ids: [String]) async throws -> UpdatesState {
        try await send(UpdatesState.self, method: "POST", path: "/v1/updates/run",
                       requestBody: try body(UpdatesRunRequest(ids: ids)))
    }

    func updatesCancel() async throws -> UpdatesState {
        try await send(UpdatesState.self, method: "POST", path: "/v1/updates/cancel",
                       requestBody: try body(EmptyBody()))
    }

    func quick(_ action: String) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/quick",
                       requestBody: try body(QuickRequest(action: action)))
    }

    func clipboard() async throws -> ClipboardText {
        try await send(ClipboardText.self, method: "GET", path: "/v1/clipboard",
                       timeoutOverride: 20)
    }

    func setClipboard(_ text: String) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/clipboard",
                       requestBody: try body(ClipboardRequest(text: text)),
                       timeoutOverride: 20)
    }

    func setRights(_ id: String, onlyLook: Bool) async throws -> SecurityDevicesResponse {
        try await send(SecurityDevicesResponse.self, method: "POST", path: "/v1/security/devices/\(id)",
                       requestBody: try body(DeviceRights(rights: onlyLook ? "look" : "all")))
    }

    func deviceDeeds() async throws -> [DeviceDeed] {
        try await send(DeviceDeeds.self, method: "GET", path: "/v1/security/log?limit=1000").deeds
    }

    func invite(name: String, onlyLook: Bool = false) async throws -> InviteResult {
        try await send(InviteResult.self, method: "POST", path: "/v1/security/invite",
                       requestBody: try body(InviteRequest(name: name, rights: onlyLook ? "look" : nil)))
    }

    // MARK: - M21 phase 3 (speed test, watchdog, ntfy, processes, security)

    func speedTestState() async throws -> SpeedTestState {
        try await send(SpeedTestState.self, method: "GET", path: "/v1/speedtest")
    }

    /// Starts a speed test in the background; poll speedTestState
    /// while `running` is true.
    func speedTestRun(prompt: String? = nil,
                      maxTokens: Int? = nil) async throws -> SpeedTestRunResult {
        try await send(SpeedTestRunResult.self, method: "POST",
                       path: "/v1/speedtest/run",
                       requestBody: try body(SpeedTestRunRequest(
                           prompt: prompt, maxTokens: maxTokens)))
    }

    func speedTestDaily(enabled: Bool, at: String) async throws -> SpeedTestDailyResult {
        try await send(SpeedTestDailyResult.self, method: "POST",
                       path: "/v1/speedtest/daily",
                       requestBody: try body(SpeedTestDailyRequest(
                           enabled: enabled, at: at)))
    }

    func watchdog() async throws -> WatchdogSettings {
        try await send(WatchdogSettings.self, method: "GET", path: "/v1/watchdog")
    }

    func watchdogUpdate(_ request: WatchdogUpdateRequest) async throws -> WatchdogSettings {
        try await send(WatchdogSettings.self, method: "POST",
                       path: "/v1/watchdog",
                       requestBody: try body(request))
    }

    func ntfy() async throws -> NtfyState {
        try await send(NtfyState.self, method: "GET", path: "/v1/ntfy")
    }

    func ntfySetEnabled(_ enabled: Bool) async throws -> NtfyState {
        try await send(NtfyState.self, method: "POST", path: "/v1/ntfy",
                       requestBody: try body(NtfyToggleRequest(enabled: enabled)))
    }

    func ntfyTest() async throws -> NtfyTestResult {
        try await send(NtfyTestResult.self, method: "POST", path: "/v1/ntfy/test",
                       timeoutOverride: 20)
    }

    func processes(limit: Int = 15) async throws -> ProcessesResponse {
        try await send(ProcessesResponse.self, method: "GET",
                       path: "/v1/processes?limit=\(limit)",
                       timeoutOverride: 25)
    }

    func processEnd(pid: Int) async throws -> ProcessEndResult {
        try await send(ProcessEndResult.self, method: "POST",
                       path: "/v1/processes/end",
                       requestBody: try body(ProcessEndRequest(pid: pid)),
                       timeoutOverride: 25)
    }

    func securityDevices() async throws -> SecurityDevicesResponse {
        try await send(SecurityDevicesResponse.self, method: "GET",
                       path: "/v1/security/devices")
    }

    func securityRemove(id: String) async throws -> SecurityRemoveResult {
        try await send(SecurityRemoveResult.self, method: "DELETE",
                       path: "/v1/security/devices/\(id)")
    }

    /// Every device is signed out; this phone gets `token` back and
    /// must store it (the response is the only place it exists).
    func securityRotate() async throws -> SecurityRotateResult {
        try await send(SecurityRotateResult.self, method: "POST",
                       path: "/v1/security/rotate")
    }
}

// MARK: - BridgeError

extension Error {
    /// The app itself gave up the request, for example because the screen
    /// was closed. Nothing went wrong, so nobody needs to read about it.
    var isCancelled: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}

enum BridgeError: LocalizedError {
    case offline
    case unauthorized
    case server(code: String, message: String?)
    case decoding(Error)
    case timeout
    case httpStatus(Int)
    /// M19: starting a service whose port is taken (409) carries the
    /// conflicting service names so the UI can offer to stop it first.
    case serviceConflict(ServiceConflictPayload)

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
        case .serviceConflict(let payload):
            payload.message ?? "Port conflict."
        }
    }
}