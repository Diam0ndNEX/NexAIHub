import XCTest
@testable import NexAIHub

final class MarkdownParserTests: XCTestCase {

    func testHeadings() {
        let blocks = MarkdownParser.parse("# Title\n## Sub ##\n###### Deep")
        XCTAssertEqual(blocks, [
            .heading(level: 1, inline: [.text("Title")]),
            .heading(level: 2, inline: [.text("Sub")]),
            .heading(level: 6, inline: [.text("Deep")]),
        ])
    }

    func testHeadingKeepsHashInCSharp() {
        let blocks = MarkdownParser.parse("## C# tips")
        XCTAssertEqual(blocks.first, .heading(level: 2, inline: [.text("C# tips")]))
    }

    func testInlineSpans() throws {
        let blocks = MarkdownParser.parse(
            "Hello **world** and *you* and `code` and [site](https://x.dev)")
        guard blocks.count == 1, case .paragraph(let inline) = blocks[0] else {
            return XCTFail("expected one paragraph")
        }
        XCTAssertEqual(inline, [
            .text("Hello "),
            .bold([.text("world")]),
            .text(" and "),
            .italic([.text("you")]),
            .text(" and "),
            .code("code"),
            .text(" and "),
            .link(text: [.text("site")], url: "https://x.dev"),
        ])
    }

    func testNestedBoldWithCode() throws {
        let blocks = MarkdownParser.parse("**bold with `code` inside**")
        guard let first = blocks.first, case .paragraph(let inline) = first else {
            return XCTFail()
        }
        XCTAssertEqual(inline, [.bold([.text("bold with "), .code("code"),
                                       .text(" inside")])])
    }

    func testEscapedMarkersStayLiteral() throws {
        let blocks = MarkdownParser.parse("2 \\* 3 = 6 \\*\\* yes")
        guard let first = blocks.first, case .paragraph(let inline) = first else {
            return XCTFail()
        }
        XCTAssertEqual(inline, [.text("2 * 3 = 6 ** yes")])
    }

    func testSoftWrapJoinsParagraph() throws {
        let blocks = MarkdownParser.parse("line one\nline two\n\nnext para")
        XCTAssertEqual(blocks.count, 2)
        guard case .paragraph(let firstLine) = blocks[0],
              case .paragraph(let secondLine) = blocks[1] else { return XCTFail() }
        XCTAssertEqual(firstLine, [.text("line one line two")])
        XCTAssertEqual(secondLine, [.text("next para")])
    }

    func testBulletAndOrderedLists() throws {
        let blocks = MarkdownParser.parse("- a\n- b\n  - nested\n1. first\n2. second")
        XCTAssertEqual(blocks.count, 2)
        guard case .list(ordered: false, let bullets) = blocks[0],
              case .list(ordered: true, let numbers) = blocks[1] else { return XCTFail() }
        XCTAssertEqual(bullets.map(\.inline),
                       [[.text("a")], [.text("b")], [.text("nested")]])
        XCTAssertEqual(bullets.map(\.indent), [0, 0, 1])
        XCTAssertEqual(numbers.map(\.inline), [[.text("first")], [.text("second")]])
    }

    func testTableWithAlignment() throws {
        let blocks = MarkdownParser.parse("| A | B |\n|:--|--:|\n| 1 | 2 |\n| 3 | 4 |")
        guard blocks.count == 1,
              case .table(let header, let rows, let aligns) = blocks[0] else {
            return XCTFail()
        }
        XCTAssertEqual(header, [.text("A"), .text("B")])
        XCTAssertEqual(aligns, [.left, .right])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], [.text("1"), .text("2")])
        XCTAssertEqual(rows[1], [.text("3"), .text("4")])
    }

    func testQuoteIsRecursive() throws {
        let blocks = MarkdownParser.parse("> # Quoted\n> some **text**")
        guard blocks.count == 1, case .quote(let inner) = blocks[0] else { return XCTFail() }
        XCTAssertEqual(inner.count, 2)
        XCTAssertEqual(inner[0], .heading(level: 1, inline: [.text("Quoted")]))
        guard case .paragraph(let inline) = inner[1] else { return XCTFail() }
        XCTAssertEqual(inline, [.text("some "), .bold([.text("text")])])
    }

    func testRuleAndFencedCode() throws {
        let blocks = MarkdownParser.parse(
            "a\n\n---\n\n```python\nprint(1)\n```\n\n~~~\nraw\n~~~")
        XCTAssertEqual(blocks, [
            .paragraph(inline: [.text("a")]),
            .rule,
            .code(language: "python", code: "print(1)"),
            .code(language: nil, code: "raw"),
        ])
    }

    func testUnclosedFenceRunsToEnd() throws {
        let blocks = MarkdownParser.parse("```swift\nlet x = 1\nmore")
        XCTAssertEqual(blocks, [.code(language: "swift", code: "let x = 1\nmore")])
    }

    func testEmptyInput() {
        XCTAssertEqual(MarkdownParser.parse(""), [])
        XCTAssertEqual(MarkdownParser.parse("  \n\n "), [])
    }
}