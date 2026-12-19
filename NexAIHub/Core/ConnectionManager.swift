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
        case .lan: "LAN"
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
        return Endpoint(kind: kind, host: address.host, port: port)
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
    private static let connectionsKey = "connections.list"
    private let pathMonitor = NWPathMonitor()
    private var monitorStarted = false
    private var retryLoop: Task<Void, Never>?
    /// Client cache (M11): one BridgeClient/URLSession per (host, port,
    /// scheme, token); rebuilt only when the active endpoint or token changes.
    private var cachedClient: BridgeClient?
    private var cachedClientKey: (String, Int, String, String)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.connectionsKey),
           let list = try? BridgeJSON.decoder.decode([BridgeConnection].self, from: data),
           !list.isEmpty {
            connections = list
            activeConnectionID = list.first?.id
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
        let key = (endpoint.host, endpoint.port, scheme, token)
        if let cachedClientKey, cachedClientKey == key, let cachedClient {
            return cachedClient
        }
        let client = BridgeClient(host: endpoint.host, port: endpoint.port,
                                  token: token, scheme: scheme)
        cachedClient = client
        cachedClientKey = key
        return client
    }

    // MARK: - Lifecycle

    /// Call once at launch / scenePhase active.
    func start() {
        startMonitoring()
        guard retryLoop == nil else { return }
        retryLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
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
        if activeConnectionID == id { activeConnectionID = connections.first?.id }
        persist()
        linkState = .unknown
        ActivityLog.shared.log("removed connection \"\(name)\"", level: "app")
    }

    func setActive(id: UUID) {
        guard connections.contains(where: { $0.id == id }) else { return }
        activeConnectionID = id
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
        cachedClient = nil
        cachedClientKey = nil
        linkState = .unknown
        ActivityLog.shared.log("token rotated (new token stored)", level: "app")
        Task { await probe() }
    }

    private func persist() {
        if let data = try? BridgeJSON.encoder.encode(connections) {
            defaults.set(data, forKey: Self.connectionsKey)
        }
    }

    // MARK: - Probing

    func probe() async {
        linkState = .connecting
        let endpoints = activeConnection?.endpoints ?? []
        guard !endpoints.isEmpty else {
            ActivityLog.shared.log("probe: no connection saved yet", level: "app")
            linkState = .offline("No connection saved yet.")
            return
        }
        ActivityLog.shared.log("probe: trying \(endpoints.count) endpoint(s): "
            + endpoints.map { "\($0.baseScheme)://\($0.host):\($0.port)" }
                .joined(separator: ", "), level: "app")
        var results: [ProbeResult] = []
        await withTaskGroup(of: ProbeResult.self) { group in
            for endpoint in endpoints {
                group.addTask { await Self.probeEndpoint(endpoint) }
            }
            for await result in group { results.append(result) }
        }
        if let best = chooseEndpoint(results: results), let latency = best.latencyMs {
            ActivityLog.shared.log("probe: CONNECTED via \(best.endpoint.host):\(best.endpoint.port) (\(latency) ms)", level: "app")
            linkState = .connected(endpoint: best.endpoint, latencyMs: latency)
            bridgeVersion = best.version
        } else {
            let message = offlineMessage(results: results)
            ActivityLog.shared.log("probe: OFFLINE — \(message) ["
                + results.map { "\($0.endpoint.host):\($0.endpoint.port) -> \($0.latencyMs.map { "\($0) ms" } ?? "no answer")" }
                    .joined(separator: ", ") + "]", level: "app")
            linkState = .offline(message)
            bridgeVersion = nil
        }
    }

    private static func probeEndpoint(_ endpoint: Endpoint) async -> ProbeResult {
        let start = Date()
        do {
            // M17 field fix 4: probe with the endpoint's OWN scheme. The
            // serve port (8443) speaks TLS; probing it as plain http made
            // every https endpoint look dead - "can't reach your laptop"
            // right after a successful pair. LAN/http endpoints unaffected
            // (scheme nil -> http, as before).
            let info = try await BridgeClient.ping(host: endpoint.host, port: endpoint.port,
                                                   scheme: endpoint.scheme ?? "http",
                                                   timeout: 2.5)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return ProbeResult(endpoint: endpoint, latencyMs: max(0, ms),
                               version: info.version,
                               isBridge: info.app == "nex-bridge")
        } catch {
            return ProbeResult(endpoint: endpoint, latencyMs: nil, version: nil)
        }
    }

    /// Call after any request fails with a connection error.
    func noteRequestFailure() {
        Task { await probe() }
    }

    // MARK: - NWPathMonitor

    private func startMonitoring() {
        guard !monitorStarted else { return }
        monitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in await self?.probe() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "nex.pathmonitor"))
    }
}