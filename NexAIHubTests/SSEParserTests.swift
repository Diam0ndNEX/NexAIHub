import XCTest
@testable import NexAIHub

final class SSEParserTests: XCTestCase {
    func testEventThenDataDispatchedOnBlankLine() {
        var parser = SSEParser()
        XCTAssertNil(parser.feed("event: delta"))
        XCTAssertNil(parser.feed("data: {\"i\":0}"))
        let event = parser.feed("")
        XCTAssertEqual(event, SSEEvent(event: "delta", data: "{\"i\":0}"))
    }

    func testNewEventLineFlushesPending() {
        var parser = SSEParser()
        XCTAssertNil(parser.feed("event: stats"))
        XCTAssertNil(parser.feed("data: 123"))
        // A new `event:` line supersedes and flushes the pending one.
        let event = parser.feed("event: done")
        XCTAssertEqual(event?.event, "stats")
        XCTAssertEqual(event?.data, "123")
        XCTAssertNil(parser.feed("data: finished"))
        let flushed = parser.flush()
        XCTAssertEqual(flushed, SSEEvent(event: "done", data: "finished"))
        XCTAssertNil(parser.flush())
    }

    func testCommentsAndOtherFieldsIgnored() {
        var parser = SSEParser()
        XCTAssertNil(parser.feed(": ping"))
        XCTAssertNil(parser.feed("id: 42"))
        XCTAssertNil(parser.feed("retry: 5000"))
        XCTAssertNil(parser.feed("data: x"))
        // Blank line dispatches with the default "message" event name.
        let event = parser.feed("")
        XCTAssertEqual(event?.event, "message")
        XCTAssertEqual(event?.data, "x")
    }

    func testMultiLineDataJoinedWithNewline() {
        var parser = SSEParser()
        parser.feed("event: delta")
        parser.feed("data: line1")
        parser.feed("data: line2")
        let event = parser.flush()
        XCTAssertEqual(event?.data, "line1\nline2")
    }

    func testDataWithoutLeadingSpace() {
        var parser = SSEParser()
        parser.feed("event: ping")
        parser.feed("data:hello")
        XCTAssertEqual(parser.flush()?.data, "hello")
    }

    func testFeedLinesCollectsAndFlushes() {
        var parser = SSEParser()
        let events = parser.feedLines([
            "event: delta", "data: a", "",
            "event: done", "data: b",
        ])
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0], SSEEvent(event: "delta", data: "a"))
        XCTAssertEqual(events[1], SSEEvent(event: "done", data: "b"))
    }

    func testAnEventIsThereWithItsData() {
        var parser = SSEParser(oneLine: true)
        XCTAssertNil(parser.feed("event: alert"))
        XCTAssertEqual(parser.feed("data: {}"), SSEEvent(event: "alert", data: "{}"))
        XCTAssertNil(parser.flush())
    }
}
