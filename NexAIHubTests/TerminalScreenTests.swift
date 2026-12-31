import XCTest
@testable import NexAIHub

/// The console emulator against what real programs send.
final class TerminalScreenTests: XCTestCase {
    private let e = "\u{1B}"
    private func screen(_ text: String, cols: Int = 10, rows: Int = 4) -> TerminalScreen {
        let screen = TerminalScreen(cols: cols, rows: rows)
        screen.feed(text)
        return screen
    }
    private func shown(_ screen: TerminalScreen) -> [String] {
        screen.grid.map { screen.text(of: $0) }
    }

    func testTextWrapsAndScrolls() {
        let s = screen("abcdefghijkl\r\n1\r\n2\r\n3\r\n4")
        XCTAssertEqual(shown(s), ["1", "2", "3", "4"])
        XCTAssertEqual(s.history.count, 2)
        XCTAssertEqual(s.allText, "abcdefghijkl\n1\n2\n3\n4")
        // Ten letters fit exactly: the eleventh wraps, not the tenth.
        let full = screen("abcdefghij\r\nx")
        XCTAssertEqual(shown(full), ["abcdefghij", "x", "", ""])
    }
    func testProgressBarsRedrawTheirLine() {
        let s = screen("10%\r50%\r100%\(e)[K")
        XCTAssertEqual(shown(s)[0], "100%")
        XCTAssertEqual(shown(screen("abc\u{8}\u{8}X"))[0], "aXc")
        XCTAssertEqual(shown(screen("a\tb"))[0], "a       b")
    }
    func testMovesAndErases() {
        XCTAssertEqual(shown(screen("one\r\ntwo\(e)[1;2HX\(e)[2;3H\(e)[1K"))[0...1], ["oXe", ""])
        XCTAssertEqual(shown(screen("abcdef\(e)[3G\(e)[2P"))[0], "abef")
        XCTAssertEqual(shown(screen("abcdef\(e)[3G\(e)[2@"))[0], "ab  cdef")
        XCTAssertEqual(shown(screen("abcdef\(e)[3G\(e)[2X"))[0], "ab  ef")
        XCTAssertEqual(shown(screen("a\r\nb\r\nc\(e)[1;1H\(e)[L")), ["", "a", "b", "c"])
        XCTAssertEqual(shown(screen("a\r\nb\r\nc\(e)[1;1H\(e)[M")), ["b", "c", "", ""])
        XCTAssertEqual(shown(screen("ab\(e)[3b"))[0], "abbbb")
        // Only the part between two lines scrolls.
        let s = screen("a\r\nb\r\nc\r\nd\(e)[2;3r\(e)[3;1H\n")
        XCTAssertEqual(shown(s), ["a", "c", "", "d"])
        XCTAssertEqual(s.history.count, 0)
        XCTAssertEqual(shown(screen("a\r\nb\(e)[1;1H\(e)M")), ["", "a", "b", ""])
    }
    func testClearKeepsWhatWasThere() {
        let s = screen("old\(e)[H\(e)[2Jnew")
        XCTAssertEqual(shown(s)[0], "new")
        XCTAssertEqual(s.allText, "old\nnew")
        s.feed("\(e)[3J")
        XCTAssertEqual(s.allText, "new")
    }
    func testColours() {
        let s = screen("\(e)[1;31ma\(e)[0;38;5;200;48;2;1;2;3mb\(e)[38:2::9:8:7;4:3mc\(e)[94md\(e)[me")
        let look = s.grid[0].cells.prefix(5).map { s.styles[Int($0.style)] }
        XCTAssertEqual(look[0].fg, .index(1))
        XCTAssertEqual(look[0].flags, .bold)
        XCTAssertEqual(look[1].fg, .index(200))
        XCTAssertEqual(look[1].bg.hex, 0x010203)
        XCTAssertEqual(look[2].fg.hex, 0x090807)
        XCTAssertEqual(look[2].flags, .curlyUnderline)
        XCTAssertEqual(look[3].fg, .index(12))
        XCTAssertEqual(look[4], TermStyle())
        // A cleared line takes the background along.
        let bar = screen("\(e)[44m\(e)[Kx")
        XCTAssertEqual(bar.styles[Int(bar.grid[0].cells[7].style)].bg, .index(4))
    }
    func testWideCharactersAndEmoji() {
        let s = screen("日本a👍🏽é")
        XCTAssertEqual(s.grid[0].cells.prefix(5).map(\.width), [2, 0, 2, 0, 1])
        XCTAssertEqual(shown(s)[0], "日本a👍🏽é")
        XCTAssertEqual(s.col, 8)
        XCTAssertEqual(screen("e\u{301}x").text(of: screen("e\u{301}x").grid[0]), "e\u{301}x")
        XCTAssertEqual(shown(screen("👨‍👩‍👧x"))[0], "👨‍👩‍👧x")
        XCTAssertEqual(shown(screen("🇦🇹🇩🇪"))[0], "🇦🇹🇩🇪")
        // Does not fit in the last column: goes to the next line as a whole.
        XCTAssertEqual(shown(screen("abcdefghi日"))[0...1], ["abcdefghi", "日"])
        // Half of it overwritten: the other half goes too.
        XCTAssertEqual(shown(screen("日\(e)[1;2Hx"))[0], " x")
    }
    func testFullScreenProgramsLeaveNothingBehind() {
        let s = screen("$ vim\(e)[?1049h\(e)[2J\(e)[Hinside")
        XCTAssertTrue(s.alternate)
        XCTAssertEqual(shown(s)[0], "inside")
        s.resize(cols: 12, rows: 5)
        s.feed("\(e)[?1049l")
        XCTAssertFalse(s.alternate)
        XCTAssertEqual(shown(s)[0], "$ vim")
        XCTAssertEqual((s.row, s.col).0, 0)
        XCTAssertEqual((s.row, s.col).1, 5)
        XCTAssertEqual(shown(s).count, 5)
        XCTAssertEqual(s.grid[4].cells.count, 12)
    }
    func testAnotherWidthBreaksLinesAgain() {
        let s = screen("abcdefghijklmno\r\nxy")
        s.resize(cols: 5, rows: 4)
        XCTAssertEqual(s.allText, "abcdefghijklmno\nxy")
        XCTAssertEqual(s.col, 2)
        XCTAssertEqual(s.text(of: s.line(s.cursorLine)), "xy")
        s.resize(cols: 30, rows: 4)
        XCTAssertEqual(s.allText, "abcdefghijklmno\nxy")
        XCTAssertEqual(s.text(of: s.line(s.cursorLine)), "xy")
        for (cols, rows) in [(2, 1), (80, 50), (7, 3), (3, 90), (10, 4)] {
            s.resize(cols: cols, rows: rows)
            XCTAssertEqual(s.allText, "abcdefghijklmno\nxy")
            XCTAssertEqual(s.grid.count, rows)
            XCTAssertTrue(s.grid.allSatisfy { $0.cells.count == cols })
        }
        // Rows alone: the cursor stays where the console believes it to be.
        let tall = screen("a\r\nb")
        tall.resize(cols: 10, rows: 8)
        XCTAssertEqual(tall.row, 1)
        tall.resize(cols: 10, rows: 1)
        XCTAssertEqual(tall.row, 0)
        XCTAssertEqual(shown(tall), ["b"])
    }
    /// Text placed for a window of 10 columns must not end up elsewhere.
    func testThePastKeepsItsOwnSize() {
        let s = TerminalScreen(cols: 40, rows: 8)
        s.feed("\(e)]7700;10;3\u{7}\(e)[3;9Hab\(e)[1;1Hc\(e)]7700;20;3\u{7}")
        XCTAssertEqual((s.cols, s.rows).0, 20)
        XCTAssertEqual(shown(s), ["c", "", "        ab"])
    }
    func testMarksTitleAndLinks() {
        let s = screen("\(e)]0;My title\u{7}\(e)]133;A\u{7}> \(e)]133;B\u{7}ls\r\nx.txt\r\n\(e)]133;D;2\u{7}\(e)]133;A\u{7}> ", cols: 60)
        XCTAssertEqual(s.title, "My title")
        XCTAssertEqual(s.prompts, [0, 2])
        XCTAssertEqual(s.line(0).result, 2)
        XCTAssertEqual(s.lastOutput, "x.txt")
        let l = screen("\(e)]8;;https://a.b/c\(e)\\here\(e)]8;;\(e)\\ see https://example.com/x). localhost:3000/y", cols: 80)
        XCTAssertEqual(l.link(at: TermPoint(line: 0, col: 1)), "https://a.b/c")
        XCTAssertNil(l.link(at: TermPoint(line: 0, col: 5)))
        XCTAssertEqual(l.link(at: TermPoint(line: 0, col: 12)), "https://example.com/x")
        XCTAssertEqual(l.link(at: TermPoint(line: 0, col: 40)), "http://localhost:3000/y")
        // Broken over two lines it is still one address.
        let broken = screen("https://example.com/abc", cols: 12)
        XCTAssertEqual(broken.link(at: TermPoint(line: 1, col: 3)), "https://example.com/abc")
    }
    func testFindAndSelect() {
        let s = screen("Error: äpfel\r\nno error", cols: 20)
        XCTAssertEqual(s.find("error").map(\.line), [0, 1])
        XCTAssertEqual(s.find("apfel").first?.from, 7)
        let word = s.word(at: TermPoint(line: 0, col: 9))
        XCTAssertEqual(s.text(from: word.0, to: word.1), "äpfel")
        XCTAssertEqual(s.text(from: TermPoint(line: 0, col: 7), to: TermPoint(line: 1, col: 1)), "äpfel\nno")
    }
    func testModesAndClipboard() {
        let s = screen("\(e)[?2004h\(e)[?1h\(e)[?1002;1006h\(e)[?25l\(e)[5 q\(e)]52;c;aGk=\u{7}\u{7}")
        XCTAssertTrue(s.bracketedPaste && s.applicationCursor && s.mouseSGR && !s.cursorVisible)
        XCTAssertEqual(s.mouse, .drags)
        XCTAssertEqual(s.cursorShape, .bar)
        XCTAssertEqual(s.copied, "hi")
        XCTAssertEqual(s.bells, 1)
        s.feed("\(e)c")
        XCTAssertTrue(!s.bracketedPaste && s.cursorVisible && s.mouse == .off)
    }
    /// Whatever arrives, it must not crash.
    func testNoiseIsHarmless() {
        var seed: UInt64 = 42
        func random(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % n
        }
        let pieces = ["\(e)[", "\(e)]", "\(e)", "?", ";", "999999999999", "0", "1", "3", "7", "H", "J", "K", "m", "r", "L", "M", "P", "@", "X", "S", "T", "h", "l", "1049", "日", "👍", "a", "\r", "\n",
                      "\u{8}", "\t", "\u{7}", "\(e)\\", "\u{301}", "\(e)[?1049h", "\(e)[?1049l", "\(e)[?6h", "\(e)M", "\(e)D", "\(e)7", "\(e)8", "\(e)c", "b", "\(e)[38;2", "Z", "I", "133;A", "133;D;", "\u{200D}", "\(e)(0", "q"]
        let s = TerminalScreen(cols: 7, rows: 3)
        for round in 0..<60_000 {
            s.feed(pieces[random(pieces.count)])
            if round % 37 == 0 { s.resize(cols: 1 + random(20), rows: 1 + random(9)) }
            if round % 501 == 0 {
                _ = s.allText
                _ = s.find("a")
                _ = s.link(at: TermPoint(line: random(s.lineCount), col: random(s.cols)))
            }
            XCTAssertTrue(s.row < s.rows && s.col < s.cols && s.row >= 0 && s.col >= 0)
        }
        XCTAssertTrue(s.grid.allSatisfy { $0.cells.count == s.cols })
    }
    func testKeys() {
        XCTAssertEqual(TerminalKeys.encode(.up), "\(e)[A")
        XCTAssertEqual(TerminalKeys.encode(.up, application: true), "\(e)OA")
        XCTAssertEqual(TerminalKeys.encode(.right, .control), "\(e)[1;5C")
        XCTAssertEqual(TerminalKeys.encode(.text("c"), .control), "\u{3}")
        XCTAssertEqual(TerminalKeys.encode(.text("x"), .alt), "\(e)x")
        XCTAssertEqual(TerminalKeys.encode(.function(5)), "\(e)[15~")
        XCTAssertEqual(TerminalKeys.encode(.tab, .shift), "\(e)[Z")
        XCTAssertEqual(TerminalKeys.paste("a\r\nb\n", bracketed: true), "\(e)[200~a\rb\r\(e)[201~")
        XCTAssertEqual(TerminalKeys.mouse(button: 64, col: 0, row: 4, down: true, sgr: true), "\(e)[<64;1;5M")
        XCTAssertEqual(TerminalKeys.quoted("C:\\a b", shell: "cmd"), "\"C:\\a b\"")
        XCTAssertEqual(TerminalKeys.quoted("it's", shell: "pwsh"), "'it''s'")
    }
}
