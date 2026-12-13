import XCTest
@testable import NexAIHub

final class ConnectionSelectionTests: XCTestCase {
    private func endpoint(_ kind: Endpoint.Kind, host: String = "h",
                          port: Int = 8765) -> Endpoint {
        Endpoint(kind: kind, host: host, port: port)
    }

    func testPriorityOrder() {
        XCTAssertLessThan(Endpoint.Kind.lan.priority, Endpoint.Kind.tailscaleDNS.priority)
        XCTAssertLessThan(Endpoint.Kind.tailscaleDNS.priority, Endpoint.Kind.tailscale.priority)
        XCTAssertLessThan(Endpoint.Kind.tailscale.priority, Endpoint.Kind.custom.priority)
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
}