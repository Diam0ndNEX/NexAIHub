import XCTest
@testable import NexAIHub

/// 5.5: at home without Tailscale.
@MainActor
final class HomeWayTests: XCTestCase {
    private let print = String(repeating: "ab", count: 32)
    private var tail: Endpoint { Endpoint(kind: .custom, host: "legion.ts.net", port: 8443, scheme: "https") }

    private func answer(_ ip: String?, on: Bool = true) throws -> LaptopAccess {
        let lan = ip.map { #"{"kind": "lan", "host": "\#($0)", "port": 8766, "scheme": "https", "fp": "\#(print)"},"# } ?? ""
        let text = #"{"home": {"on": \#(on), "ready": true, "allowed": true, "port": 8766, "fp": "x"}, "tailscale": {"installed": true, "connected": false, "state": "Stopped", "keep": true, "message": "Off"}, "addresses": [\#(lan){"kind": "tailscale", "host": "100.1.2.3"}, {"kind": "tailscale_dns", "host": "legion.ts.net", "port": 8443, "scheme": "https"}]}"#
        return try BridgeJSON.decoder.decode(LaptopAccess.self, from: Data(text.utf8))
    }

    func testLearnsTheWayAtHome() throws {
        let access = try answer("192.168.0.24")
        XCTAssertFalse(access.tailscale.connected)
        let all = Endpoint.updated([tail], with: access.addresses, homeOn: true)
        XCTAssertEqual(all.map(\.host), ["legion.ts.net", "192.168.0.24"], "nothing twice, nothing without a port")
        XCTAssertEqual(all[1].fingerprint, print)
        XCTAssertEqual(all[1].kind, .lan)
        XCTAssertNotNil(all[1].trust)
        XCTAssertNil(all[0].trust)
        XCTAssertEqual(Endpoint.updated(all, with: access.addresses, homeOn: true), all, "no change, nothing to do")
    }

    func testFollowsANewHomeAddress() throws {
        let old = Endpoint.updated([tail], with: try answer("192.168.0.24").addresses, homeOn: true)
        XCTAssertEqual(Endpoint.updated(old, with: try answer("10.0.0.7").addresses, homeOn: true).map(\.host), ["legion.ts.net", "10.0.0.7"])
        // The laptop is somewhere without a network of its own.
        XCTAssertEqual(Endpoint.updated(old, with: try answer(nil).addresses, homeOn: true), old)
        XCTAssertEqual(Endpoint.updated(old, with: try answer(nil, on: false).addresses, homeOn: false), [tail])
        // What 5.4 saved without encryption never worked.
        let dead = Endpoint(kind: .lan, host: "192.168.0.24", port: 8765)
        XCTAssertEqual(Endpoint.updated([tail, dead], with: try answer(nil).addresses, homeOn: true), [tail])
    }

    func testHomeComesFirst() {
        let home = Endpoint(kind: .lan, host: "192.168.0.24", port: 8766, scheme: "https", fingerprint: print)
        let best = chooseEndpoint(results: [ProbeResult(endpoint: tail, latencyMs: 4), ProbeResult(endpoint: home, latencyMs: 30)])
        XCTAssertEqual(best?.endpoint, home)
    }

    func testInviteCarriesTheCertificate() throws {
        let home = Endpoint(kind: .lan, host: "192.168.0.24", port: 8766, scheme: "https", fingerprint: print)
        let url = try XCTUnwrap(DeviceInvite(name: "L", token: "t", endpoints: [tail, home]).url)
        XCTAssertEqual(try XCTUnwrap(DeviceInvite(url: url)).endpoints, [tail, home])
    }

    func testHomeAddresses() {
        for yes in ["192.168.1.2", "10.0.0.8", "172.16.0.1", "172.31.255.1"] { XCTAssertTrue(HomeTrust.isHome(yes), yes) }
        for no in ["100.64.0.1", "172.32.0.1", "8.8.8.8", "legion.ts.net", "192.168.1", "192.168.1.2.3", "192.168.1.999", ""] { XCTAssertFalse(HomeTrust.isHome(no), no) }
    }

    func testFingerprintAndChange() throws {
        XCTAssertEqual(HomeTrust.fingerprint(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertFalse(HomeTrust(wanted: print).refused)
        let body = try BridgeJSON.encoder.encode(LaptopAccessChange(tailscaleKeep: false))
        XCTAssertEqual(String(data: body, encoding: .utf8), #"{"tailscale_keep":false}"#)
    }
}
