import Foundation
import Combine
import Network

// MARK: - Endpoint / connection / link state

struct Endpoint: Codable, Hashable, Identifiable {
    enum Kind: String, Codable, Hashable {
        case lan
        case tailscale
        case tailscaleDNS = "tailscale_dns"
        case custom
    }

    var kind: Kind
    var host: String
    var port: Int
    /// "https" when reached via `tailscale serve` (M13); nil = http.
    var scheme: String?
    /// The laptop's own certificate; only on its home network (5.5).
    var fingerprint: String?

    /// What decides whether the other side really is the laptop.
    var trust: HomeTrust? { fingerprint.map { HomeTrust(wanted: $0) } }

    /// Effective URL scheme ("http" unless https is stored).
    var baseScheme: String { scheme ?? "http" }

    var id: String { "\(kind.rawValue)|\(scheme ?? "http")|\(host)|\(port)" }

    /// Lower is better: lan < tailscaleDNS < tailscale < custom.
    var priority: Int {
        switch kind {
        case .lan: 0
        case .tailscaleDNS: 1
        case .tailscale: 2
        case .custom: 3
        }
    }

    var label: String {
        switch kind {
        case .lan: "At home"
        case .tailscale: "Tailscale"
        case .tailscaleDNS: "Tailscale DNS"
        case .custom: "Custom"
        }
    }

    /// Maps a PairAddress.kind string from the bridge onto an Endpoint.
    static func from(pairAddress address: PairAddress, port: Int) -> Endpoint {
        let kind: Kind
        switch address.kind {
        case "tailscale_dns": kind = .tailscaleDNS
        case "tailscale": kind = .tailscale
        case "lan": kind = .lan
        default: kind = .custom
        }
        return Endpoint(kind: kind, host: address.host, port: address.port ?? port,
                        scheme: address.scheme == "https" ? "https" : nil, fingerprint: address.fp)
    }

    /// The saved addresses, brought up to date with what the laptop says.
    /// What it does not mention stays, except a home address: that changes,
    /// and an old one belongs to somebody else's device by now.
    static func updated(_ saved: [Endpoint], with fresh: [PairAddress], homeOn: Bool) -> [Endpoint] {
        // Without a port it is not meant for the phone.
        let new = fresh.filter { $0.port != nil }.map { from(pairAddress: $0, port: 0) }
        let home = new.filter { $0.kind == .lan }
        var all = saved.filter { old in
            if old.kind == .lan { return homeOn && home.isEmpty && old.fingerprint != nil }
            return !(homeOn && home.contains { $0.host == old.host && $0.port == old.port })
        }
        for one in new where !all.contains(where: { $0.host == one.host && $0.port == one.port }) { all.append(one) }
        return all
    }
}

struct BridgeConnection: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var endpoints: [Endpoint]

    static func == (lhs: BridgeConnection, rhs: BridgeConnection) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum LinkState: Equatable {
    case unknown
    case connecting
    case connected(endpoint: Endpoint, latencyMs: Int)
    case offline(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

// MARK: - Probe + pure selection

struct ProbeResult: Hashable {
    var endpoint: Endpoint
    var latencyMs: Int? // nil = did not answer
    var version: String? // bridge version from /ping; nil = no answer
    /// False when something else answered (e.g. the Hermes dashboard) —
    /// M17 wrong-address detection. Defaults true: an endpoint that
    /// answered is assumed to be the bridge unless the probe says so.
    var isBridge: Bool = true
}

/// Pure endpoint selection (unit tested): among endpoints that answered,
/// pick the best by kind priority (lan < tailscaleDNS < tailscale < custom),
/// ties broken by latency.
func chooseEndpoint(results: [ProbeResult]) -> ProbeResult? {
    let answered = results.filter { $0.latencyMs != nil && $0.isBridge }
    guard let best = answered.min(by: { lhs, rhs in
        if lhs.endpoint.priority != rhs.endpoint.priority {
            return lhs.endpoint.priority < rhs.endpoint.priority
        }
        return (lhs.latencyMs ?? Int.max) < (rhs.latencyMs ?? Int.max)
    }) else { return nil }
    return best
}

/// Plain-word offline message (M17): distinguishes "nothing answered" from
/// "something else answered" (e.g. the Hermes dashboard on a similar
/// address) so the user knows to check the address, not the laptop.
func offlineMessage(results: [ProbeResult]) -> String {
    let anyAnswer = results.contains { $0.latencyMs != nil }
    let bridgeAnswer = results.contains { $0.latencyMs != nil && $0.isBridge }
    if anyAnswer && !bridgeAnswer {
        return "Something answered, but it isn't the Nex Bridge — check the address (the Hermes dashboard on this machine looks similar)."
    }
    if results.contains(where: { $0.endpoint.kind == .lan && $0.endpoint.fingerprint != nil }) {
        return "Your laptop did not answer, neither on this Wi-Fi nor through Tailscale."
    }
    return "Your laptop did not answer the ping."
}

// MARK: - ConnectionManager

@MainActor
final class ConnectionManager: ObservableObject {
    @Published private(set) var connections: [BridgeConnection] = []
    @Published private(set) var activeConnectionID: UUID?
    @Published private(set) var linkState: LinkState = .unknown
    /// Bridge version reported by the last successful probe (Settings > About).
    @Published private(set) var bridgeVersion: String?

    private let defaults: UserDefaults
    static let connectionsKey = "connections.list"
    static let activeKey = "connections.active"
    static let lastKey = "connections.last"

    private struct LastEndpoint: Codable {
        var connection: UUID?
        var endpoint: Endpoint
        var latencyMs: Int
        var at: Date
    }

    private let pathMonitor = NWPathMonitor()
    private var monitorStarted = false
    private var probing = false
    private var lastFailureProbe = Date.distantPast
    private var retryLoop: Task<Void, Never>?
    /// Client cache (M11): one BridgeClient/URLSession per (host, port,
    /// scheme, token); rebuilt only when the active endpoint or token changes.
    private var cachedClient: BridgeClient?
    private var cachedClientKey: (String, Int, String, String, String)?
    private var learned: (Endpoint, Date)?
    private var lastSearch = Date.distantPast

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.connectionsKey),
           let list = try? BridgeJSON.decoder.decode([BridgeConnection].self, from: data),
           !list.isEmpty {
            connections = list
            let saved = defaults.string(forKey: Self.activeKey)
                .flatMap(UUID.init(uuidString:))
            activeConnectionID = list.contains { $0.id == saved }
                ? saved : list.first?.id
            // Where the laptop answered last. Start from there, so the app
            // comes back without a loading screen; the check follows at once.
            if let data = defaults.data(forKey: Self.lastKey),
               let last = try? JSONDecoder().decode(LastEndpoint.self, from: data),
               last.connection == activeConnectionID,
               Date().timeIntervalSince(last.at) < 6 * 3600,
               activeConnection?.endpoints.contains(last.endpoint) == true {
                linkState = .connected(endpoint: last.endpoint, latencyMs: last.latencyMs)
            }
        }
    }

    var activeConnection: BridgeConnection? {
        if let id = activeConnectionID,
           let match = connections.first(where: { $0.id == id }) {
            return match
        }
        return connections.first
    }

    /// Client for the active connection, or nil when offline / not paired yet.
    /// Cached per (host, port, token) so one URLSession is reused (M11).
    var client: BridgeClient? {
        guard case .connected(let endpoint, _) = linkState,
              let connection = activeConnection,
              let token = KeychainStore.read(account: connection.id.uuidString),
              !token.isEmpty else {
            cachedClient = nil
            cachedClientKey = nil
            return nil
        }
        let scheme = endpoint.scheme ?? "http"
        let key = (endpoint.host, endpoint.port, scheme, token, endpoint.fingerprint ?? "")
        if let cachedClientKey, cachedClientKey == key, let cachedClient {
            return cachedClient
        }
        let client = BridgeClient(host: endpoint.host, port: endpoint.port,
                                  token: token, scheme: scheme, trust: endpoint.trust, laptop: connection.id.uuidString)
        cachedClient = client
        cachedClientKey = key
        return client
    }

    /// What the laptop told last, for reading while it can't be reached.
    var memory: BridgeClient? {
        guard let id = activeConnection?.id.uuidString else { return nil }
        if let cachedMemory, cachedMemory.id == id { return cachedMemory.client }
        let client = BridgeClient(host: "", port: 0, token: "", laptop: id, fromMemory: true)
        cachedMemory = (id, client)
        return client
    }
    private var cachedMemory: (id: String, client: BridgeClient)?
    /// Since when it is what it is, while not connected.
    var lastContact: Date? {
        activeConnection.flatMap { AnswerStore.shared.lastTime(of: $0.id.uuidString) }
    }

    // MARK: - Lifecycle

    /// Call once at launch / scenePhase active.
    func start() {
        startMonitoring()
        guard retryLoop == nil else { return }
        retryLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self else { return }
                if case .offline = self.linkState { await self.probe() }
            }
        }
    }

    // MARK: - Persistence

    /// Saves a paired laptop. Re-pairing the same host+port updates in place.
    func addConnection(name: String, endpoints: [Endpoint], token: String) {
        let hostKey = endpoints.first.map { "\($0.host):\($0.port)" } ?? name
        if let index = connections.firstIndex(where: {
            $0.endpoints.first.map { "\($0.host):\($0.port)" } == hostKey
        }) {
            var updated = connections[index]
            updated.name = name
            updated.endpoints = endpoints
            connections[index] = updated
            activeConnectionID = updated.id
            KeychainStore.save(token, account: updated.id.uuidString)
        } else {
            let connection = BridgeConnection(id: UUID(), name: name, endpoints: endpoints)
            connections.append(connection)
            activeConnectionID = connection.id
            KeychainStore.save(token, account: connection.id.uuidString)
        }
        persist()
        // M18: no token in the log — the log gets shared.
        ActivityLog.shared.log("paired: saved \"\(name)\" with \(endpoints.count) endpoint(s): "
            + endpoints.map { "\($0.baseScheme)://\($0.host):\($0.port)" }
                .joined(separator: ", "), level: "app")
    }

    func removeConnection(id: UUID) {
        let name = connections.first(where: { $0.id == id })?.name ?? "?"
        connections.removeAll { $0.id == id }
        KeychainStore.delete(account: id.uuidString)
        AnswerStore.shared.forget(laptop: id.uuidString)
        if activeConnectionID == id { activeConnectionID = connections.first?.id }
        persist()
        linkState = .unknown
        ActivityLog.shared.log("removed connection \"\(name)\"", level: "app")
    }

    func setActive(id: UUID) {
        guard connections.contains(where: { $0.id == id }) else { return }
        activeConnectionID = id
        persist()
        linkState = .unknown
        if let name = connections.first(where: { $0.id == id })?.name {
            ActivityLog.shared.log("active connection -> \"\(name)\"", level: "app")
        }
        Task { await probe() }
    }

    func renameConnection(id: UUID, name: String) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        var updated = connections[index]
        updated.name = name
        connections[index] = updated
        persist()
    }

    /// M21 phase 3 (security page): token rotation — the bridge gave
    /// this device a fresh token; store it and drop the cached client
    /// so the next request uses it.
    func replaceActiveToken(_ newToken: String) {
        guard let connection = activeConnection, !newToken.isEmpty else { return }
        KeychainStore.save(newToken, account: connection.id.uuidString)
        // The address did not change, so the link stays up and the next
        // request simply uses the new token.
        cachedClient = nil
        cachedClientKey = nil
        ActivityLog.shared.log("token rotated (new token stored)", level: "app")
    }

    private func persist() {
        if let data = try? BridgeJSON.encoder.encode(connections) {
            defaults.set(data, forKey: Self.connectionsKey)
        }
        if let activeConnectionID {
            defaults.set(activeConnectionID.uuidString, forKey: Self.activeKey)
        }
    }

    // MARK: - Probing

    func probe() async {
        guard !probing else { return }
        probing = true
        defer { probing = false }
        // Stay connected while re-checking. Dropping to "connecting" here
        // made every screen flash an error each time the app came back.
        if !linkState.isConnected { linkState = .connecting }
        let endpoints = activeConnection?.endpoints ?? []
        guard !endpoints.isEmpty else {
            ActivityLog.shared.log("probe: no connection saved yet", level: "app")
            linkState = .offline("No connection saved yet.")
            return
        }
        ActivityLog.shared.log("probe: trying \(endpoints.count) endpoint(s): "
            + endpoints.map { "\($0.baseScheme)://\($0.host):\($0.port)" }
                .joined(separator: ", "), level: "app")
        let connectionID = activeConnection?.id
        var results = await Self.probeAll(endpoints)
        if linkState.isConnected, chooseEndpoint(results: results) == nil {
            // One missed answer is often only a hiccup of the network. Ask
            // again, with more patience, before saying "offline".
            try? await Task.sleep(nanoseconds: 700_000_000)
            results = await Self.probeAll(endpoints, timeout: 6)
        }
        // The user switched laptops while this was running.
        guard connectionID == activeConnection?.id else {
            Task { await probe() }
            return
        }
        if let best = chooseEndpoint(results: results), let latency = best.latencyMs {
            ActivityLog.shared.log("probe: CONNECTED via \(best.endpoint.host):\(best.endpoint.port) (\(latency) ms)", level: "app")
            linkState = .connected(endpoint: best.endpoint, latencyMs: latency)
            bridgeVersion = best.version
            let last = LastEndpoint(connection: connectionID, endpoint: best.endpoint,
                                    latencyMs: latency, at: Date())
            defaults.set(try? JSONEncoder().encode(last), forKey: Self.lastKey)
            learnAddresses(through: best.endpoint)
        } else if await findAtHome(endpoints) {
            Task { await probe() }
        } else {
            let message = offlineMessage(results: results)
            ActivityLog.shared.log("probe: OFFLINE — \(message) ["
                + results.map { "\($0.endpoint.host):\($0.endpoint.port) -> \($0.latencyMs.map { "\($0) ms" } ?? "no answer")" }
                    .joined(separator: ", ") + "]", level: "app")
            linkState = .offline(message)
            bridgeVersion = nil
            defaults.removeObject(forKey: Self.lastKey)
        }
    }

    /// Once connected, the laptop tells all its addresses. So a phone that
    /// got in through Tailscale also knows the way at home from then on.
    private func learnAddresses(through endpoint: Endpoint) {
        if let learned, learned.0 == endpoint, Date().timeIntervalSince(learned.1) < 300 { return }
        learned = (endpoint, Date())
        let id = activeConnection?.id
        Task {
            // An older bridge does not know this yet.
            guard let client, let access = try? await client.access() else { return }
            update(access, of: id)
        }
    }

    func update(_ access: LaptopAccess, of id: UUID? = nil) {
        guard let index = connections.firstIndex(where: { $0.id == (id ?? activeConnection?.id) }) else { return }
        let new = Endpoint.updated(connections[index].endpoints, with: access.addresses, homeOn: access.home.on)
        guard !new.isEmpty, new != connections[index].endpoints else { return }
        connections[index].endpoints = new
        persist()
        ActivityLog.shared.log("addresses: " + new.map { "\($0.label) \($0.host):\($0.port)" }.joined(separator: ", "), level: "app")
        // Perhaps there is a better way now.
        Task { await probe() }
    }

    /// Nothing answers, but this may be the laptop's own Wi-Fi where it got
    /// a new address: look for its certificate. At most once a minute.
    private func findAtHome(_ endpoints: [Endpoint]) async -> Bool {
        guard let known = endpoints.first(where: { $0.kind == .lan && $0.fingerprint != nil }),
              let wanted = known.fingerprint,
              Date().timeIntervalSince(lastSearch) > 60 else { return false }
        lastSearch = Date()
        let id = activeConnection?.id
        guard let host = await LANScanner.find(fingerprint: wanted, port: known.port), host != known.host,
              let index = connections.firstIndex(where: { $0.id == id }),
              let place = connections[index].endpoints.firstIndex(of: known) else { return false }
        connections[index].endpoints[place].host = host
        persist()
        ActivityLog.shared.log("found the laptop at home again: \(host)", level: "app")
        return true
    }

    /// Asks every address at once. The first bridge that answers starts a
    /// short grace period for a better one, so one dead address no longer
    /// costs its full timeout on every connect.
    private static func probeAll(_ endpoints: [Endpoint],
                                 timeout: TimeInterval = 2.5) async -> [ProbeResult] {
        await withTaskGroup(of: ProbeResult?.self) { group in
            for endpoint in endpoints {
                group.addTask { await probeEndpoint(endpoint, timeout: timeout) }
            }
            var results: [ProbeResult] = []
            var graceStarted = false
            for await result in group {
                guard let result else { break }   // grace period is over
                results.append(result)
                if results.count == endpoints.count { break }
                if result.latencyMs != nil, result.isBridge, !graceStarted {
                    graceStarted = true
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        return nil
                    }
                }
            }
            group.cancelAll()
            return results
        }
    }

    private static func probeEndpoint(_ endpoint: Endpoint,
                                      timeout: TimeInterval) async -> ProbeResult {
        let start = Date()
        do {
            // M17 field fix 4: probe with the endpoint's OWN scheme. The
            // serve port (8443) speaks TLS; probing it as plain http made
            // every https endpoint look dead - "can't reach your laptop"
            // right after a successful pair. LAN/http endpoints unaffected
            // (scheme nil -> http, as before).
            let info = try await BridgeClient.ping(host: endpoint.host, port: endpoint.port,
                                                   scheme: endpoint.scheme ?? "http",
                                                   timeout: timeout, trust: endpoint.trust)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return ProbeResult(endpoint: endpoint, latencyMs: max(0, ms),
                               version: info.version,
                               isBridge: info.app == "nex-bridge")
        } catch {
            return ProbeResult(endpoint: endpoint, latencyMs: nil, version: nil)
        }
    }

    /// Call when a request fails. A connection problem triggers a new
    /// probe, so the app notices within seconds that the laptop is gone.
    func note(_ error: Error) {
        switch error {
        case BridgeError.offline, BridgeError.timeout:
            guard Date().timeIntervalSince(lastFailureProbe) > 3 else { return }
            lastFailureProbe = Date()
            Task { await probe() }
        default:
            break
        }
    }

    /// Runs one request on the active connection and reports failures.
    /// Without a connection, questions get the last answer, and everything
    /// else fails. `live` wants an answer of this moment or none.
    func call<T>(live: Bool = false, _ work: (BridgeClient) async throws -> T) async throws -> T {
        // Just opened: the connection is there in a moment.
        for _ in 0..<30 where self.client == nil && !connections.isEmpty && (linkState == .unknown || linkState == .connecting) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let client = self.client else {
            guard !live, let memory = self.memory else { throw BridgeError.offline }
            return try await work(memory)
        }
        do {
            return try await work(client)
        } catch {
            note(error)
            throw error
        }
    }

    // MARK: - NWPathMonitor

    private func startMonitoring() {
        guard !monitorStarted else { return }
        monitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                // Another network: the laptop may be on it.
                self?.lastSearch = .distantPast
                await self?.probe()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "nex.pathmonitor"))
    }
}