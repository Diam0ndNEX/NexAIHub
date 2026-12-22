import XCTest
@testable import NexAIHub

@MainActor
final class ConnectionSelectionTests: XCTestCase {
    private func endpoint(_ kind: Endpoint.Kind, host: String = "h",
                          port: Int = 8765) -> Endpoint {
        Endpoint(kind: kind, host: host, port: port)
    }

    func testPriorityOrder() {
        XCTAssertLessThan(endpoint(.lan).priority, endpoint(.tailscaleDNS).priority)
        XCTAssertLessThan(endpoint(.tailscaleDNS).priority, endpoint(.tailscale).priority)
        XCTAssertLessThan(endpoint(.tailscale).priority, endpoint(.custom).priority)
    }

    func testLanPreferredOverTailscaleDespiteSlowerLatency() {
        let results = [
            ProbeResult(endpoint: endpoint(.tailscale), latencyMs: 5),
            ProbeResult(endpoint: endpoint(.lan), latencyMs: 40),
        ]
        let best = chooseEndpoint(results: results)
        XCTAssertEqual(best?.endpoint.kind, .lan)
    }

    func testLatencyTieBreakWithinSameKind() {
        let results = [
            ProbeResult(endpoint: endpoint(.custom, host: "b"), latencyMs: 90),
            ProbeResult(endpoint: endpoint(.custom, host: "a"), latencyMs: 10),
        ]
        XCTAssertEqual(chooseEndpoint(results: results)?.endpoint.host, "a")
    }

    func testUnansweredEndpointsIgnored() {
        let results = [
            ProbeResult(endpoint: endpoint(.lan), latencyMs: nil),
            ProbeResult(endpoint: endpoint(.tailscale), latencyMs: nil),
        ]
        XCTAssertNil(chooseEndpoint(results: results))
    }

    func testEmptyResultsReturnNil() {
        XCTAssertNil(chooseEndpoint(results: []))
    }

    func testEndpointFromPairAddress() {
        let address = PairAddress(kind: "tailscale_dns", host: "legion.ts.net")
        let endpoint = Endpoint.from(pairAddress: address, port: 8765)
        XCTAssertEqual(endpoint.kind, .tailscaleDNS)
        XCTAssertEqual(endpoint.host, "legion.ts.net")
        XCTAssertEqual(endpoint.port, 8765)
    }

    func testUnknownPairAddressKindMapsToCustom() {
        let address = PairAddress(kind: "weird", host: "10.0.0.1")
        XCTAssertEqual(Endpoint.from(pairAddress: address, port: 1).kind, .custom)
    }

    func testBridgeErrorMessages() {
        XCTAssertNotNil(BridgeError.offline.errorDescription)
        XCTAssertNotNil(BridgeError.unauthorized.errorDescription)
        XCTAssertEqual(BridgeError.server(code: "x", message: "boom").errorDescription, "boom")
        XCTAssertEqual(BridgeError.server(code: "x", message: nil).errorDescription,
                       "The bridge reported an error.")
        XCTAssertEqual(BridgeError.httpStatus(500).errorDescription, "Bridge error (HTTP 500).")
    }

    func testMapStreamEvent() {
        let delta = SSEEvent(event: "delta", data: "{\"i\":0,\"c\":\"hi\"}")
        guard case .delta(let payload) = BridgeClient.mapStreamEvent(delta) else {
            return XCTFail("expected delta")
        }
        XCTAssertEqual(payload.i, 0)
        XCTAssertEqual(payload.c, "hi")

        let errorEvent = SSEEvent(event: "error", data: "kaboom")
        guard case .failed(let message) = BridgeClient.mapStreamEvent(errorEvent) else {
            return XCTFail("expected failed")
        }
        XCTAssertEqual(message, "kaboom")

        XCTAssertNil(BridgeClient.mapStreamEvent(SSEEvent(event: "ping", data: "")))
        XCTAssertNil(BridgeClient.mapStreamEvent(SSEEvent(event: "unknown", data: "x")))
    }

    func testLinkStateIsConnected() {
        XCTAssertTrue(LinkState.connected(endpoint: endpoint(.lan), latencyMs: 5).isConnected)
        XCTAssertFalse(LinkState.offline("x").isConnected)
        XCTAssertFalse(LinkState.connecting.isConnected)
        XCTAssertFalse(LinkState.unknown.isConnected)
    }

    // MARK: - M13: https scheme on endpoints

    func testEndpointSchemeDefaultsToHTTPWhenAbsent() throws {
        let data = Data(#"{"kind":"lan","host":"h","port":1}"#.utf8)
        let decoded = try JSONDecoder().decode(Endpoint.self, from: data)
        XCTAssertNil(decoded.scheme, "old saved connections must decode")
        XCTAssertEqual(decoded.baseScheme, "http")
    }

    func testEndpointSchemePartOfIdentity() {
        let http = Endpoint(kind: .custom, host: "h", port: 443)
        let https = Endpoint(kind: .custom, host: "h", port: 443, scheme: "https")
        XCTAssertNotEqual(http.id, https.id)
        XCTAssertEqual(https.id, "custom|https|h|443")
    }

    func testBridgeClientUsesSchemeInBaseURL() {
        let plain = BridgeClient(host: "h", port: 8765, token: "t")
        let secure = BridgeClient(host: "h", port: 443, token: "t", scheme: "https")
        XCTAssertEqual(plain.baseURL?.absoluteString, "http://h:8765")
        XCTAssertEqual(secure.baseURL?.absoluteString, "https://h:443")
    }

    // MARK: - M17: wrong-address detection, pair links, status issues

    func testNonBridgeResponderIsIgnored() {
        let results = [
            ProbeResult(endpoint: endpoint(.lan), latencyMs: 5, version: "2.0",
                        isBridge: false),
            ProbeResult(endpoint: endpoint(.tailscale), latencyMs: 9, version: "1.7",
                        isBridge: true),
        ]
        XCTAssertEqual(chooseEndpoint(results: results)?.endpoint.kind, .tailscale)
    }

    func testOnlyWrongAddressAnsweringChoosesNil() {
        let results = [
            ProbeResult(endpoint: endpoint(.lan), latencyMs: 5, isBridge: false),
        ]
        XCTAssertNil(chooseEndpoint(results: results))
    }

    func testOfflineMessageDistinguishesWrongAddress() {
        let wrong = [ProbeResult(endpoint: endpoint(.lan), latencyMs: 5, isBridge: false)]
        let silent = [ProbeResult(endpoint: endpoint(.lan), latencyMs: nil)]
        XCTAssertTrue(offlineMessage(results: wrong).contains("isn't the Nex Bridge"))
        XCTAssertFalse(offlineMessage(results: silent).contains("isn't the Nex Bridge"))
    }

    func testPairLinkParsing() {
        let link = PairLink.parse(urlString: "https://legion.tail625cd0.ts.net:8443",
                                  pin: " 123456 ")
        XCTAssertEqual(link?.host, "legion.tail625cd0.ts.net")
        XCTAssertEqual(link?.port, 8443)
        XCTAssertEqual(link?.https, true)
        XCTAssertEqual(link?.pin, "123456")

        let plain = PairLink.parse(urlString: "http://192.168.1.20:8765", pin: "111111")
        XCTAssertEqual(plain?.https, false)
        XCTAssertEqual(plain?.port, 8765)

        // Missing port falls back to the scheme default.
        let noPort = PairLink.parse(urlString: "https://legion.ts.net", pin: "222222")
        XCTAssertEqual(noPort?.port, 443)
        let noPortHttp = PairLink.parse(urlString: "http://192.168.1.20", pin: "")
        XCTAssertEqual(noPortHttp?.port, 8765)

        XCTAssertNil(PairLink.parse(urlString: "not a url", pin: ""))
        XCTAssertNil(PairLink.parse(urlString: "ftp://host:1", pin: ""))
    }

    func testManualConnectEndpointsLeadWithTyped() {
        let typed = Endpoint(kind: .custom, host: "laptop.ts.net",
                             port: 8443, scheme: "https")
        let addresses = [PairAddress(kind: "lan", host: "192.168.1.5"),
                         PairAddress(kind: "tailscale_dns", host: "laptop.ts.net")]
        let list = Pairing.endpoints(addresses: addresses,
                                                      pairPort: 8765, typed: typed)
        // The endpoint that just answered the ping leads the saved list...
        XCTAssertEqual(list.first, typed)
        // ...and the pair-advertised fallbacks keep their own (loopback) port.
        XCTAssertEqual(list.count, 3, "same host, other port is a real fallback")
        XCTAssertEqual(list[1].port, 8765)
        // Empty advertised list: only the typed one remains.
        XCTAssertEqual(Pairing.endpoints(addresses: [],
                                                          pairPort: 8765,
                                                          typed: typed), [typed])
    }

    func testTypedAddresses() {
        let tail = PairLink.fromTyped(" legion.tail.ts.net ", pin: "1")
        XCTAssertEqual(tail?.port, 8443)
        XCTAssertEqual(tail?.https, true)
        let pasted = PairLink.fromTyped("https://legion.ts.net:8443/", pin: "")
        XCTAssertEqual(pasted?.host, "legion.ts.net")
        XCTAssertEqual(pasted?.port, 8443)
        let lan = PairLink.fromTyped("10.0.0.8", pin: "")
        XCTAssertEqual(lan?.port, 8765)
        XCTAssertEqual(lan?.https, false)
        XCTAssertNil(PairLink.fromTyped("  ", pin: ""))
    }

    func testStatusDecodesM17Fields() throws {
        let json = """
        {"version":"1.7.0","name":"L","public_url":"https://x.ts.net:8443","bind_host":"127.0.0.1","issues":["engine problem"]}
        """
        let status = try BridgeJSON.decoder.decode(StatusInfo.self,
                                                   from: Data(json.utf8))
        XCTAssertEqual(status.publicUrl, "https://x.ts.net:8443")
        XCTAssertEqual(status.bindHost, "127.0.0.1")
        XCTAssertEqual(status.issues, ["engine problem"])
    }

    func testStatusDecodesWithoutM17Fields() throws {
        let json = #"{"version":"1.6.0","name":"L"}"#
        let status = try BridgeJSON.decoder.decode(StatusInfo.self,
                                                   from: Data(json.utf8))
        XCTAssertNil(status.issues)
        XCTAssertNil(status.publicUrl)
    }
}