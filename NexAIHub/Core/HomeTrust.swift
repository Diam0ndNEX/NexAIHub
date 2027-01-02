import CryptoKit
import Foundation
import Security

/// At home the app talks to the laptop directly, without Tailscale. The
/// laptop has a certificate of its own there, and the app accepts exactly
/// that one: nobody else on the network can listen or pretend to be it.
final class HomeTrust: NSObject, URLSessionDelegate, @unchecked Sendable {
    /// The SHA-256 to accept; nil = take any and remember it in `seen`,
    /// for the first contact before pairing.
    private let wanted: String?
    private let lock = NSLock()
    private var last: String?
    var seen: String? { lock.withLock { last } }
    /// Something else answered. iOS calls the request "cancelled" then,
    /// which would look as if the user had stopped it.
    var refused: Bool { lock.withLock { wanted != nil && last != nil && last != wanted?.lowercased() } }

    init(wanted: String?) { self.wanted = wanted }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let first = chain.first else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        let found = Self.fingerprint(SecCertificateCopyData(first) as Data)
        lock.withLock { last = found }
        guard wanted == nil || wanted?.lowercased() == found else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    static func fingerprint(_ certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    /// 10.x, 172.16-31.x, 192.168.x: addresses inside a home.
    static func isHome(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard parts.count == 4, host.filter({ $0 == "." }).count == 3 else { return false }
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
    }
}
