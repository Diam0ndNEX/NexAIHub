import XCTest
@testable import NexAIHub

final class FileViewerTests: XCTestCase {

    func testEmptyText() {
        XCTAssertEqual(CodeLines.split(""), [""])
    }

    func testSimpleLines() {
        XCTAssertEqual(CodeLines.split("a\nb\nc"), ["a", "b", "c"])
    }

    func testCRLFAndCR() {
        XCTAssertEqual(CodeLines.split("a\r\nb\rc\nd"), ["a", "b", "c", "d"])
    }

    func testTrailingNewlineKeepsEmptyLastLine() {
        XCTAssertEqual(CodeLines.split("a\nb\n"), ["a", "b", ""])
    }

    func testBlankLinesPreserved() {
        XCTAssertEqual(CodeLines.split("a\n\n\nb"), ["a", "", "", "b"])
    }

    func testRoundTripJoinsBack() {
        let text = "line 1\r\nline 2\n\nline 4\r\n"
        XCTAssertEqual(CodeLines.split(text).joined(separator: "\n"),
                       text.replacingOccurrences(of: "\r\n", with: "\n")
                            .replacingOccurrences(of: "\r", with: "\n"))
    }

    func testFileLanguageMapping() {
        XCTAssertEqual(FileLanguage.name(for: "main.py"), "python")
        XCTAssertEqual(FileLanguage.name(for: "View.swift"), "swift")
        XCTAssertEqual(FileLanguage.name(for: "app.js"), "javascript")
        XCTAssertEqual(FileLanguage.name(for: "index.tsx"), "typescript")
        XCTAssertEqual(FileLanguage.name(for: "notes.MD"), "markdown")
        XCTAssertNil(FileLanguage.name(for: "README"))
        XCTAssertEqual(FileLanguage.name(for: "weird.abc"), "abc")
    }

    func testFontSizeClamped() {
        XCTAssertEqual((CGFloat(2) as CGFloat).clamped(to: 10...24), 10)
        XCTAssertEqual((CGFloat(30) as CGFloat).clamped(to: 10...24), 24)
        XCTAssertEqual((CGFloat(13) as CGFloat).clamped(to: 10...24), 13)
    }
}
