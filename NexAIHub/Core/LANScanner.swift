import Foundation

/// A bridge discovered on the local network.
struct FoundBridge: Identifiable, Hashable {
    var host: String
    var port: Int
    var name: String
    var version: String
    var pairing: Bool
    var https = false

    var address: String { "\(https ? "https" : "http")://\(host):\(port)" }
    var id: String { "\(host):\(port)" }
    var displayName: String { name.isEmpty ? host : name }
}

/// Scans the local /24 subnet for bridges (`GET /ping` on 8765, max ~2 s).
enum LANScanner {
    static let defaultPort = 8765
    /// Where the laptop listens for phones on the same network (5.5).
    static let homePort = 8766

    // MARK: - Interface facts (getifaddrs)

    /// Own IPv4 address + netmask; prefers `en0` (Wi-Fi), falls back to the
    /// first non-loopback IPv4 interface.
    static func localIPv4AndMask() -> (ip: String, mask: String)? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0 else { return nil }
        defer { freeifaddrs(ifaddrPtr) }

        var fallback: (name: String, ip: String, mask: String)?
        var best: (ip: String, mask: String)?
        var ptr = ifaddrPtr
        while let current = ptr {
            let iface = current.pointee
            let name = String(cString: iface.ifa_name)
            if let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               name != "lo0", let netmask = iface.ifa_netmask {
                let ip = ipv4String(addr)
                let mask = ipv4String(netmask)
                if let ip, let mask {
                    if name == "en0" {
                        best = (ip, mask)
                        break
                    }
                    if fallback == nil { fallback = (name, ip, mask) }
                }
            }
            ptr = iface.ifa_next
        }
        return best ?? fallback.map { ($0.ip, $0.mask) }
    }

    private static func ipv4String(_ addr: UnsafeMutablePointer<sockaddr>) -> String? {
        var hostBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var result: UnsafePointer<CChar>?
        addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { ptr in
            result = inet_ntop(AF_INET, &ptr.pointee.sin_addr, &hostBuffer,
                               socklen_t(INET_ADDRSTRLEN))
        }
        guard let result else { return nil }
        return String(cString: result)
    }

    private static func ipv4ToUInt32(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4 else { return nil }
        return parts.reduce(UInt32(0)) { ($0 << 8) | $1 }
    }

    /// Hosts in the same subnet as our primary IPv4 interface, excluding us.
    static func subnetHosts() -> [String] {
        guard let (ip, mask) = localIPv4AndMask(),
              let ipNum = ipv4ToUInt32(ip),
              let maskNum = ipv4ToUInt32(mask) else { return [] }
        let network = ipNum & maskNum
        let broadcast = network | ~maskNum
        guard broadcast > network + 1 else { return [] } // /31 or smaller
        var hosts: [String] = []
        for value in (network + 1)...(broadcast - 1) where value != ipNum {
            let a = (value >> 24) & 0xFF
            let b = (value >> 16) & 0xFF
            let c = (value >> 8) & 0xFF
            let d = value & 0xFF
            hosts.append("\(a).\(b).\(c).\(d)")
        }
        return hosts
    }

    // MARK: - Scan

    /// The laptop with this certificate, wherever it is on this network.
    static func find(fingerprint: String, port: Int) async -> String? {
        let hosts = subnetHosts()
        // A company's network is no home, and too large to ask everybody.
        guard !hosts.isEmpty, hosts.count <= 1022 else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            for host in hosts {
                group.addTask {
                    let info = try? await BridgeClient.ping(host: host, port: port, scheme: "https", timeout: 2,
                                                            trust: HomeTrust(wanted: fingerprint))
                    return info?.app == "nex-bridge" ? host : nil
                }
            }
            for await found in group {
                if let found {
                    group.cancelAll()
                    return found
                }
            }
            return nil
        }
    }

    /// Bridges on this network, over the way made for it; older ones answer
    /// without encryption.
    static func scan() async -> [FoundBridge] {
        let found = await scan(port: homePort, https: true)
        return found.isEmpty ? await scan(port: defaultPort, https: false) : found
    }

    /// Parallel `/ping` scan of the whole subnet; returns bridges that answer.
    private static func scan(port: Int, https: Bool, timeout: TimeInterval = 2.0) async -> [FoundBridge] {
        let hosts = subnetHosts()
        ActivityLog.shared.log("lan scan: \(hosts.count) host(s), port \(port)", level: "app")
        guard !hosts.isEmpty else { return [] }
        return await withTaskGroup(of: FoundBridge?.self) { group in
            for host in hosts {
                group.addTask {
                    do {
                        let info = try await BridgeClient.ping(host: host, port: port, scheme: https ? "https" : "http",
                                                               timeout: timeout, trust: https ? HomeTrust(wanted: nil) : nil)
                        guard info.app == "nex-bridge" else { return nil }
                        return FoundBridge(host: host, port: port, name: info.name,
                                           version: info.version, pairing: info.pairing, https: https)
                    } catch {
                        return nil
                    }
                }
            }
            var found: [FoundBridge] = []
            for await result in group {
                if let result { found.append(result) }
            }
            ActivityLog.shared.log("lan scan result: \(found.count) bridge(s): "
                + found.map { "\($0.host):\($0.port)" }.joined(separator: ", "), level: "app")
            return found.sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }
    }
}