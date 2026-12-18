import XCTest
@testable import NexAIHub

// MARK: - LineDiffTests (M16 A2)

/// Pure logic for the line-level diff behind the "Show changes" action
/// and the 409 conflict prompt.
final class LineDiffTests: XCTestCase {

    private func kinds(_ lines: [DiffLine]) -> [DiffLine.Kind] {
        lines.map(\.kind)
    }

    func testIdenticalContentIsAllSame() {
        let text = "a\nb\nc"
        let diff = LineDiff.diff(old: text, new: text)
        XCTAssertEqual(diff.count, 3)
        XCTAssertTrue(diff.allSatisfy { $0.kind == .same })
        XCTAssertEqual(diff.map(\.text), ["a", "b", "c"])
        // Numbering agrees on both sides.
        XCTAssertEqual(diff.map(\.oldNumber), [1, 2, 3])
        XCTAssertEqual(diff.map(\.newNumber), [1, 2, 3])
    }

    func testInsertedLineIsMarkedAdded() {
        let diff = LineDiff.diff(old: "a\nc", new: "a\nb\nc")
        XCTAssertEqual(kinds(diff), [.same, .added, .same])
        XCTAssertEqual(diff[1].text, "b")
        XCTAssertNil(diff[1].oldNumber)
        XCTAssertEqual(diff[1].newNumber, 2)
    }

    func testDeletedLineIsMarkedRemoved() {
        let diff = LineDiff.diff(old: "a\nb\nc", new: "a\nc")
        XCTAssertEqual(kinds(diff), [.same, .removed, .same])
        XCTAssertEqual(diff[1].text, "b")
        XCTAssertNil(diff[1].newNumber)
        XCTAssertEqual(diff[1].oldNumber, 2)
    }

    func testChangedLineIsRemovePlusAdd() {
        let diff = LineDiff.diff(old: "a\nold\nc", new: "a\nnew\nc")
        // Middle: removed "old" + added "new" (order within the hunk is
        // diff-internal; the set is what matters).
        let middle = Array(diff.dropFirst().prefix(2))
        XCTAssertEqual(Set(middle.map(\.kind)), [.removed, .added])
        XCTAssertTrue(middle.contains { $0.text == "old" && $0.kind == .removed })
        XCTAssertTrue(middle.contains { $0.text == "new" && $0.kind == .added })
        XCTAssertEqual(diff.last?.kind, .same)
        XCTAssertEqual(diff.last?.text, "c")
    }

    func testEmptyOldIsAllAdded() {
        let diff = LineDiff.diff(old: "", new: "a\nb")
        XCTAssertEqual(kinds(diff), [.added, .added])
        XCTAssertEqual(diff.map(\.newNumber), [1, 2])
        let summary = LineDiff.summary(of: diff)
        XCTAssertEqual(summary.added, 2)
        XCTAssertEqual(summary.removed, 0)
    }

    func testEmptyNewIsAllRemoved() {
        let diff = LineDiff.diff(old: "a\nb", new: "")
        XCTAssertEqual(kinds(diff), [.removed, .removed])
        let summary = LineDiff.summary(of: diff)
        XCTAssertEqual(summary.added, 0)
        XCTAssertEqual(summary.removed, 2)
    }

    func testBothEmptyIsNoRows() {
        XCTAssertTrue(LineDiff.diff(old: "", new: "").isEmpty)
    }

    func testPrefixSuffixTrimmingKeepsNumbering() {
        // Shared head and tail must stay `same` with correct numbers
        // even when the middle changes.
        let old = "h1\nh2\nmid\nT1\nT2"
        let new = "h1\nh2\nMID\nT1\nT2"
        let diff = LineDiff.diff(old: old, new: new)
        XCTAssertEqual(kinds(diff), [.same, .same, .removed, .added,
                                     .same, .same])
        XCTAssertEqual(diff[2].oldNumber, 3)
        XCTAssertNil(diff[2].newNumber)
        XCTAssertEqual(diff[3].newNumber, 3)
        XCTAssertNil(diff[3].oldNumber)
        XCTAssertEqual(diff[4].oldNumber, 4)
        XCTAssertEqual(diff[4].newNumber, 4)
    }

    func testHugeMiddleDegradesToBlockReplace() {
        let old = (0..<50).map { "o\($0)" }.joined(separator: "\n")
        let new = (0..<50).map { "n\($0)" }.joined(separator: "\n")
        // maxMiddleLines = 3 -> 3*3 = 9 < 50*50, so block replace.
        let diff = LineDiff.diff(old: old, new: new, maxMiddleLines: 3)
        let summary = LineDiff.summary(of: diff)
        XCTAssertEqual(summary.removed, 50)
        XCTAssertEqual(summary.added, 50)
        // Removed rows come first, then added rows.
        XCTAssertEqual(Array(kinds(diff).prefix(50)).uniqueKinds(), [.removed])
        XCTAssertEqual(Array(kinds(diff).suffix(50)).uniqueKinds(), [.added])
    }

    func testRejoinInvariantForSmallEdits() {
        // Rebuilding old/new from the diff must reproduce the inputs.
        let old = "x\ny\nz"
        let new = "x\nY\nz\nw"
        let diff = LineDiff.diff(old: old, new: new)
        let rebuiltOld = diff.filter { $0.kind != .added }.map(\.text)
        let rebuiltNew = diff.filter { $0.kind != .removed }.map(\.text)
        XCTAssertEqual(rebuiltOld.joined(separator: "\n"), old)
        XCTAssertEqual(rebuiltNew.joined(separator: "\n"), new)
    }

    // MARK: - parseUnifiedDiff (M16 A3, git diff vs HEAD)

    func testParseUnifiedDiffNumbersAndKinds() {
        let text = """
        diff --git a/x.txt b/x.txt
        index 1234567..89abcde 100644
        --- a/x.txt
        +++ b/x.txt
        @@ -1,3 +1,3 @@
         keep
        -gone
        +new
        tail
        """
        let lines = LineDiff.parseUnifiedDiff(text)
        // File header rows + hunk header become context rows without
        // gutter numbers.
        XCTAssertEqual(lines.count, 9)
        XCTAssertTrue(lines[0..<5].allSatisfy { $0.kind == .same })
        XCTAssertTrue(lines[0..<5].allSatisfy { $0.oldNumber == nil
                                                    && $0.newNumber == nil })
        XCTAssertEqual(lines[4].text, "@@ -1,3 +1,3 @@")
        // Body rows: keep(1,1), gone(old 2), new(new 2), tail(3,3).
        XCTAssertEqual(lines[5].text, "keep")
        XCTAssertEqual(lines[5].oldNumber, 1)
        XCTAssertEqual(lines[5].newNumber, 1)
        XCTAssertEqual(lines[6].kind, .removed)
        XCTAssertEqual(lines[6].oldNumber, 2)
        XCTAssertNil(lines[6].newNumber)
        XCTAssertEqual(lines[7].kind, .added)
        XCTAssertEqual(lines[7].newNumber, 2)
        XCTAssertNil(lines[7].oldNumber)
        XCTAssertEqual(lines[8].text, "tail")
        XCTAssertEqual(lines[8].oldNumber, 3)
        XCTAssertEqual(lines[8].newNumber, 3)
        let summary = LineDiff.summary(of: lines)
        XCTAssertEqual(summary.added, 1)
        XCTAssertEqual(summary.removed, 1)
    }

    func testParseUnifiedDiffNoNewlineMarkerIsSkipped() {
        let text = "@@ -0,0 +1,2 @@\n+a\n+b\n\\ No newline at end of file"
        let lines = LineDiff.parseUnifiedDiff(text)
        XCTAssertEqual(lines.map(\.kind), [.same, .added, .added])
        XCTAssertEqual(lines.count, 3)
    }

    func testParseUnifiedDiffEmptyTextIsNoRows() {
        XCTAssertTrue(LineDiff.parseUnifiedDiff("").isEmpty)
    }
}

private extension Array where Element == DiffLine.Kind {
    func uniqueKinds() -> [DiffLine.Kind] {
        var seen: [DiffLine.Kind] = []
        for kind in self where !seen.contains(kind) { seen.append(kind) }
        return seen
    }
}