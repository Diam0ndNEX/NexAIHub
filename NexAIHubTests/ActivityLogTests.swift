import XCTest
@testable import NexAIHub

/// M18: the activity log — formatted lines, tail reads, clear, file trim.
final class ActivityLogTests: XCTestCase {
    private var tempURL: URL!

    override func setUp() {
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexai-activity-test-\(UUID().uuidString).log")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempURL)
    }

    func testLogWritesFormattedLine() {
        let log = ActivityLog(fileURL: tempURL)
        log.log("hello world", level: "net")
        let lines = log.lines
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasSuffix("[net] hello world"))
        // Timestamp prefix: "MM-dd HH:mm:ss" = 15 characters.
        let prefix = String(lines[0].prefix(15))
        XCTAssertEqual(prefix.count, 15)
        XCTAssertTrue(prefix.contains("-"))
        XCTAssertTrue(prefix.contains(":"))
    }

    func testTextJoinsLines() {
        let log = ActivityLog(fileURL: tempURL)
        log.log("one")
        log.log("two", level: "err")
        XCTAssertEqual(log.text, log.lines.joined(separator: "\n"))
        XCTAssertTrue(log.text.contains("one"))
        XCTAssertTrue(log.text.contains("[err] two"))
    }

    func testRecentReturnsNewestTail() {
        let log = ActivityLog(fileURL: tempURL)
        for index in 1...10 { log.log("line \(index)") }
        let recent = log.recent(3)
        XCTAssertEqual(recent.count, 3)
        XCTAssertTrue(recent[0].hasSuffix("line 8"))
        XCTAssertTrue(recent[2].hasSuffix("line 10"))
    }

    func testClearEmptiesTheLog() {
        let log = ActivityLog(fileURL: tempURL)
        log.log("x")
        XCTAssertFalse(log.lines.isEmpty)
        log.clear()
        XCTAssertTrue(log.lines.isEmpty)
        XCTAssertEqual(log.text, "")
    }

    func testFileTrimsToNewestTail() {
        // Tiny cap so the trim path runs; the newest entries must survive
        // and the oldest must be dropped.
        let log = ActivityLog(fileURL: tempURL, maxBytes: 2_000)
        for index in 1...200 { log.log("entry number \(index) with some filler text") }
        let lines = log.lines
        XCTAssertLessThanOrEqual(lines.count, 100)
        XCTAssertTrue(lines.last!.hasSuffix("entry number 200 with some filler text"))
        XCTAssertFalse(lines.first!.contains("entry number 1 "))
    }

    func testLogSurvivesReinitFromTheSameFile() {
        ActivityLog(fileURL: tempURL).log("persisted")
        let reopened = ActivityLog(fileURL: tempURL)
        XCTAssertEqual(reopened.lines.count, 1)
        XCTAssertTrue(reopened.lines[0].hasSuffix("persisted"))
    }
}