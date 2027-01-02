import Foundation
import UIKit

/// The QR code that connects another phone or iPad:
/// nexai://pair?name=&token=&url=https://host:8443&url=http://10.0.0.10:8765
///
/// Every address is a full URL. 3.0 left the scheme out, so a Tailscale
/// (https) address could never work on the scanning device.
struct DeviceInvite: Equatable {
    var name: String
    var token: String
    var endpoints: [Endpoint]

    init(name: String, token: String, endpoints: [Endpoint]) {
        self.name = name
        self.token = token
        self.endpoints = endpoints
    }

    init?(url: URL) {
        guard url.scheme == "nexai", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let token = items.first(where: { $0.name == "token" })?.value,
              !token.isEmpty else { return nil }
        let endpoints = items.filter { $0.name == "url" }
            .compactMap { item -> Endpoint? in
                guard let text = item.value, let link = PairLink.parse(urlString: text, pin: "") else { return nil }
                // The laptop's own certificate stands behind the "#".
                let own = URLComponents(string: text)?.fragment.flatMap { $0.count == 64 ? $0 : nil }
                return Endpoint(kind: own == nil ? .custom : .lan, host: link.host, port: link.port,
                                scheme: link.https ? "https" : nil, fingerprint: own)
            }
        guard !endpoints.isEmpty else { return nil }
        self.name = items.first { $0.name == "name" }?.value ?? "Laptop"
        self.token = token
        self.endpoints = endpoints
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = "nexai"
        components.host = "pair"
        components.queryItems = [URLQueryItem(name: "name", value: name),
                                 URLQueryItem(name: "token", value: token)]
            + endpoints.map {
                URLQueryItem(name: "url", value: "\($0.baseScheme)://\($0.host):\($0.port)" + ($0.fingerprint.map { "#" + $0 } ?? ""))
            }
        return components.url
    }
}

/// A `nexai://pair?url=<address>&pin=<pin>` link: prefills the connect
/// screen.
struct PairLink: Identifiable, Hashable {
    var host: String
    var port: Int
    var https: Bool
    var pin: String

    var id: String { "\(host):\(port)" }

    /// Parses `http(s)://host[:port]`. A missing port is 8765 (http) or
    /// 443 (https).
    static func parse(urlString: String, pin: String) -> PairLink? {
        guard let components = URLComponents(string: urlString.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        let port = components.port ?? (scheme == "https" ? 443 : LANScanner.defaultPort)
        return PairLink(host: host, port: port, https: scheme == "https",
                        pin: pin.trimmingCharacters(in: .whitespaces))
    }

    /// What someone types: a full address, or just a host. Tailscale names
    /// mean https on 8443, which is what the laptop serves.
    static func fromTyped(_ raw: String, pin: String) -> PairLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("://") { return parse(urlString: text, pin: pin) }
        let tailscale = text.contains(".ts.net")
        guard var link = parse(urlString: (tailscale ? "https://" : "http://") + text,
                               pin: pin) else { return nil }
        if tailscale && link.port == 443 { link.port = 8443 }
        return link
    }
}

/// Pairs with a laptop and stores the connection.
@MainActor
enum Pairing {
    static func connect(_ link: PairLink, using connection: ConnectionManager) async throws {
        var link = link
        // On the home network the laptop shows its own certificate. The app
        // remembers it now and accepts no other one later.
        let first = HomeTrust(wanted: nil)
        let atHome = HomeTrust.isHome(link.host)
        ActivityLog.shared.log("connect -> \(link.https ? "https" : "http")://\(link.host):\(link.port)")
        let info: PingInfo
        do {
            info = try await BridgeClient.ping(host: link.host, port: link.port, scheme: link.https ? "https" : "http",
                                               timeout: 6, trust: atHome && link.https ? first : nil)
        } catch where atHome && !link.https {
            // Typed without "https": the way at home has its own port.
            info = try await BridgeClient.ping(host: link.host, port: LANScanner.homePort, scheme: "https",
                                               timeout: 6, trust: first)
            link.port = LANScanner.homePort
            link.https = true
        }
        let scheme = link.https ? "https" : "http"
        let own = atHome && link.https ? first.seen : nil
        guard info.app == "nex-bridge" else {
            throw BridgeError.server(code: "wrong", message:
                "Something else answered at this address. The Hermes dashboard looks similar; the bridge is on port 8443.")
        }
        let answer = try await BridgeClient.pair(host: link.host, port: link.port, pin: link.pin,
                                                 device: UIDevice.current.name, scheme: scheme,
                                                 trust: own.map { HomeTrust(wanted: $0) })
        let typed = Endpoint(kind: own == nil ? .custom : .lan, host: link.host, port: link.port,
                             scheme: link.https ? "https" : nil, fingerprint: own)
        connection.addConnection(
            name: answer.name.isEmpty ? link.host : answer.name,
            endpoints: endpoints(addresses: answer.addresses, pairPort: answer.port, typed: typed),
            token: answer.token)
        await connection.probe()
    }

    /// The address that just worked leads; the ones the bridge lists
    /// follow as fallbacks.
    static func endpoints(addresses: [PairAddress], pairPort: Int,
                          typed: Endpoint) -> [Endpoint] {
        [typed] + addresses.map { Endpoint.from(pairAddress: $0, port: pairPort) }
            .filter { $0.host != typed.host || $0.port != typed.port }
    }
}
