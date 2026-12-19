import XCTest
@testable import NexAIHub

/// Regression tests for the "BAD URL" bug: with a host set,
/// URLComponents.url returns nil when the path does not start with "/",
/// so every request (ping, pair, everything) died in makeRequest before
/// touching the network — which is why pairing never worked. The tests
/// pin the exact URLs the app must build.
final class BridgeUrlTests: XCTestCase {
    func testPingUrlKeepsLeadingSlash() {
        let client = BridgeClient(host: "10.0.0.11", port: 8765, token: "")
        let request = client.makeRequest(method: "GET", path: "/ping", auth: false)
        XCTAssertEqual(request?.url?.absoluteString, "http://10.0.0.11:8765/ping")
    }

    func testTailnetHostWithQueryStaysIntact() {
        let client = BridgeClient(host: "legion15ahp10.tail625cd0.ts.net",
                                  port: 8443, token: "t", scheme: "https")
        let request = client.makeRequest(method: "GET",
                                         path: "/v1/services/basalt/log?lines=40")
        XCTAssertEqual(request?.url?.absoluteString,
                       "https://legion15ahp10.tail625cd0.ts.net:8443/v1/services/basalt/log?lines=40")
    }

    func testRelativePathGetsASlash() {
        let client = BridgeClient(host: "10.0.0.5", port: 8765, token: "")
        let request = client.makeRequest(method: "GET", path: "ping", auth: false)
        XCTAssertEqual(request?.url?.absoluteString, "http://10.0.0.5:8765/ping")
    }

    func testServiceActionUrl() {
        let client = BridgeClient(host: "127.0.0.1", port: 8765, token: "tok")
        let request = client.makeRequest(method: "POST",
                                         path: "/v1/services/basalt/start")
        XCTAssertEqual(request?.url?.absoluteString,
                       "http://127.0.0.1:8765/v1/services/basalt/start")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }
}