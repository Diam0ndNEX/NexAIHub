import XCTest
@testable import NexAIHub

final class ThinkSplitterTests: XCTestCase {

    private var open: String { ThinkSplitter.openTag }
    private var close: String { ThinkSplitter.closeTag }

    func testNoTags() {
        let parts = ThinkSplitter.split("plain answer")
        XCTAssertEqual(parts.reasoning, "")
        XCTAssertEqual(parts.content, "plain answer")
    }

    func testThinkAtStart() {
        let parts = ThinkSplitter.split(open + "thinking here" + close + " answer")
        XCTAssertEqual(parts.reasoning, "thinking here")
        XCTAssertEqual(parts.content, "answer")
    }

    func testCompleteThinkBlockBetweenText() {
        let parts = ThinkSplitter.split("a " + open + "one" + close + " b "
                                        + open + "two" + close + " c")
        XCTAssertEqual(parts.reasoning, "one\n\ntwo")
        XCTAssertEqual(parts.content, "a  b  c")
    }

    func testUnterminatedBlockGoesToReasoning() {
        let parts = ThinkSplitter.split("prefix  " + open + "so far")
        XCTAssertEqual(parts.reasoning, "so far")
        XCTAssertEqual(parts.content, "prefix")
    }

    func testCaseInsensitive() {
        let parts = ThinkSplitter.split("x <THINK>deep" + close + " y")
        XCTAssertEqual(parts.reasoning, "deep")
        XCTAssertEqual(parts.content, "x  y")
    }

    func testHasThinkBlock() {
        XCTAssertTrue(ThinkSplitter.hasThinkBlock("a " + open + " b"))
        XCTAssertFalse(ThinkSplitter.hasThinkBlock("plain"))
    }
}
