import XCTest
@testable import NexAIHub

/// M14 agent relay decoding + presentation logic. Pure functions only:
/// the store's feed loop needs a live bridge and is exercised end to end
/// by the bridge suite's mock dashboard instead.
final class AgentEventTests: XCTestCase {
    private func decodeEvent(_ json: String) throws -> AgentEvent {
        try JSONDecoder().decode(AgentEvent.self, from: Data(json.utf8))
    }

    func testApprovalRequestFrameLiftsIntoApproval() throws {
        let event = try decodeEvent("""
        {"id": 17, "frame": {"jsonrpc": "2.0", "method": "approval.request",
         "params": {"prompt_id": "p-42", "command": "rm -rf build",
                    "description": "Remove the build folder",
                    "session_id": "s-7"}}}
        """)
        XCTAssertEqual(event.id, 17)
        let approval = try XCTUnwrap(AgentApproval.extract(from: event))
        XCTAssertEqual(approval.id, "p-42")
        XCTAssertEqual(approval.command, "rm -rf build")
        XCTAssertEqual(approval.description, "Remove the build folder")
        XCTAssertEqual(approval.sessionID, "s-7")
    }

    func testApprovalExtractIgnoresOtherFrames() throws {
        let event = try decodeEvent("""
        {"id": 3, "frame": {"method": "session.step", "params": {"prompt_id": "x"}}}
        """)
        XCTAssertNil(AgentApproval.extract(from: event))
    }

    func testApprovalExtractRequiresPromptID() throws {
        let event = try decodeEvent("""
        {"id": 4, "frame": {"method": "approval.request", "params": {"command": "ls"}}}
        """)
        XCTAssertNil(AgentApproval.extract(from: event))
    }

    func testControlFrameWithoutIDMapsToNil() throws {
        let event = SSEEvent(event: "message", data: "{\"done\": true}")
        XCTAssertNil(BridgeClient.mapAgentEvent(event))
    }

    func testAgentValueDecodesEveryShape() throws {
        let frame: AgentFrame = try JSONDecoder().decode(
            AgentFrame.self, from: Data("""
            {"method": "m", "params": {"s": "text", "n": 3, "f": 1.5,
             "b": true, "a": [1, "two"], "o": {"k": "v"}}}
            """.utf8))
        let params = try XCTUnwrap(frame.params)
        XCTAssertEqual(params["s"], .string("text"))
        XCTAssertEqual(params["n"], .number(3))
        XCTAssertEqual(params["f"], .number(1.5))
        XCTAssertEqual(params["b"], .bool(true))
        XCTAssertEqual(params["a"], .array([.number(1), .string("two")]))
        XCTAssertEqual(params["o"], .object(["k": .string("v")]))
        XCTAssertEqual(params["s"]?.displayString, "text")
        XCTAssertEqual(params["n"]?.displayString, "3")
        XCTAssertEqual(params["b"]?.displayString, "yes")
    }

    func testSummaryShowsMethodAndSortedParams() throws {
        let event = try decodeEvent("""
        {"id": 9, "frame": {"method": "session.step",
         "params": {"tool": "ls", "path": "/tmp"}}}
        """)
        let text = AgentEventSummary.text(for: event)
        XCTAssertTrue(text.hasPrefix("session.step"))
        XCTAssertTrue(text.contains("path: /tmp"))
        XCTAssertTrue(text.contains("tool: ls"))
        // path sorts before tool
        XCTAssertTrue(text.range(of: "path: /tmp")!.lowerBound
                      < text.range(of: "tool: ls")!.lowerBound)
    }

    func testSummaryWithoutParamsIsJustTheMethod() throws {
        let event = try decodeEvent("""
        {"id": 10, "frame": {"method": "done"}}
        """)
        XCTAssertEqual(AgentEventSummary.text(for: event), "done")
    }
}