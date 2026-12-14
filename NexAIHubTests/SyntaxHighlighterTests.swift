import XCTest
@testable import NexAIHub

final class SyntaxHighlighterTests: XCTestCase {

    func testSwiftTokens() {
        let tokens = SyntaxHighlighter.tokens("let x = 42 // hi", language: "swift")
        XCTAssertTrue(tokens.contains(CodeToken(kind: .keyword, text: "let")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .number, text: "42")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .comment, text: "// hi")))
    }

    func testFunctionAndTypeDetection() {
        let tokens = SyntaxHighlighter.tokens("print(String(x))", language: "swift")
        XCTAssertTrue(tokens.contains(CodeToken(kind: .function, text: "print")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .type, text: "String")))
    }

    func testStringsWithEscapes() {
        let code = "say \"hi\\\" there\""
        let tokens = SyntaxHighlighter.tokens(code, language: nil)
        XCTAssertTrue(tokens.contains(CodeToken(kind: .string, text: "\"hi\\\" there\"")))
        XCTAssertEqual(tokens.map(\.text).joined(), code)
    }

    func testPythonHashCommentAndTripleQuote() {
        let code = "def f():\n    return \"\"\"doc\"\"\" # c"
        let tokens = SyntaxHighlighter.tokens(code, language: "python")
        XCTAssertTrue(tokens.contains(CodeToken(kind: .keyword, text: "def")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .string, text: "\"\"\"doc\"\"\"")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .comment, text: "# c")))
    }

    func testHexNumbers() {
        let tokens = SyntaxHighlighter.tokens("let m = 0xFF", language: "swift")
        XCTAssertTrue(tokens.contains(CodeToken(kind: .number, text: "0xFF")))
    }

    func testBlockComment() {
        let code = "a /* x */ b"
        let tokens = SyntaxHighlighter.tokens(code, language: "swift")
        XCTAssertTrue(tokens.contains(CodeToken(kind: .comment, text: "/* x */")))
        XCTAssertEqual(tokens.map(\.text).joined(), code)
    }

    func testTokensReassemble() {
        let code = """
        func f(x: Int) -> String {
            // note
            let s = "a\\(x)b" /* block */
            return s
        }
        """
        let reassembled = SyntaxHighlighter.tokens(code, language: "swift")
            .map(\.text).joined()
        XCTAssertEqual(reassembled, code)
    }

    func testUnknownLanguageGeneric() {
        let tokens = SyntaxHighlighter.tokens("if x { return } # c", language: "brainfuck")
        XCTAssertTrue(tokens.contains(CodeToken(kind: .keyword, text: "if")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .keyword, text: "return")))
        XCTAssertTrue(tokens.contains(CodeToken(kind: .comment, text: "# c")))
    }
}