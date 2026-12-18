import Foundation

// MARK: - LineDiff (M16 A2)

/// One row of a line-level diff: unchanged (`same`), present only in the
/// new content (`added`) or only in the old content (`removed`).
struct DiffLine: Equatable {
    enum Kind: Equatable {
        case same, added, removed
    }

    let kind: Kind
    /// 1-based line number in the old content; nil for `added`.
    let oldNumber: Int?
    /// 1-based line number in the new content; nil for `removed`.
    let newNumber: Int?
    let text: String
}

/// Pure line-level differ (user decision 2026-12-18: line level is
/// enough). Longest-common-subsequence with common prefix/suffix
/// trimming first, so typical edits stay cheap; when the differing
/// middle is larger than `maxMiddleLines` per side the middle degrades
/// to a plain block replace instead of an O(n*m) matrix.
enum LineDiff {
    struct Summary: Equatable {
        let added: Int
        let removed: Int
    }

    static func diff(old: String, new: String,
                     maxMiddleLines: Int = 1500) -> [DiffLine] {
        // An empty file is zero lines, not one empty line (git's
        // `@@ -0,0 +1,2 @@` semantics); CodeLines.split("") would
        // otherwise yield [""].
        let oldLines = old.isEmpty ? [] : CodeLines.split(old)
        let newLines = new.isEmpty ? [] : CodeLines.split(new)

        // Common prefix.
        var prefix = 0
        let prefixMax = Swift.min(oldLines.count, newLines.count)
        while prefix < prefixMax, oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        // Common suffix (never overlapping the prefix).
        var suffix = 0
        let suffixMax = prefixMax - prefix
        while suffix < suffixMax,
              oldLines[oldLines.count - 1 - suffix]
              == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }

        var result: [DiffLine] = []
        result.reserveCapacity(oldLines.count + newLines.count)

        for index in 0..<prefix {
            result.append(DiffLine(kind: .same,
                                   oldNumber: index + 1,
                                   newNumber: index + 1,
                                   text: oldLines[index]))
        }

        let oldMiddle = Array(oldLines[prefix..<(oldLines.count - suffix)])
        let newMiddle = Array(newLines[prefix..<(newLines.count - suffix)])

        if oldMiddle.count * newMiddle.count > maxMiddleLines * maxMiddleLines {
            // Huge differing middle: block replace.
            for (offset, line) in oldMiddle.enumerated() {
                result.append(DiffLine(kind: .removed,
                                       oldNumber: prefix + offset + 1,
                                       newNumber: nil,
                                       text: line))
            }
            for (offset, line) in newMiddle.enumerated() {
                result.append(DiffLine(kind: .added,
                                       oldNumber: nil,
                                       newNumber: prefix + offset + 1,
                                       text: line))
            }
        } else {
            result.append(contentsOf: lcsRows(oldMiddle, newMiddle,
                                              oldStart: prefix,
                                              newStart: prefix))
        }

        for (offset, line) in oldLines[(oldLines.count - suffix)...].enumerated() {
            let oldNumber = oldLines.count - suffix + offset
            result.append(DiffLine(kind: .same,
                                   oldNumber: oldNumber + 1,
                                   newNumber: newLines.count - suffix + offset + 1,
                                   text: line))
        }
        return result
    }

    static func summary(of lines: [DiffLine]) -> Summary {
        Summary(added: lines.count { $0.kind == .added },
                removed: lines.count { $0.kind == .removed })
    }

    /// Parses `git diff` unified output (M16 A3, diff vs HEAD) into
    /// renderable rows: hunk headers and file headers become context
    /// rows without gutter numbers, "\ No newline" markers are skipped,
    /// and `+`/`-` rows get their new/old line numbers from the hunk.
    static func parseUnifiedDiff(_ text: String) -> [DiffLine] {
        if text.isEmpty { return [] }
        var lines: [DiffLine] = []
        var oldNumber = 0
        var newNumber = 0
        for raw in text.split(separator: "\n",
                              omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("@@") {
                if let (oldStart, newStart) = hunkStart(line) {
                    oldNumber = oldStart - 1
                    newNumber = newStart - 1
                }
                lines.append(DiffLine(kind: .same,
                                      oldNumber: nil, newNumber: nil,
                                      text: line))
            } else if line.hasPrefix("\\") {
                continue  // "\ No newline at end of file"
            } else if line.hasPrefix("diff ") || line.hasPrefix("index ")
                        || line.hasPrefix("--- ")
                        || line.hasPrefix("+++ ") {
                // File headers BEFORE the +/- branches: "--- a/x" and
                // "+++ b/x" would otherwise parse as removed/added.
                lines.append(DiffLine(kind: .same,
                                      oldNumber: nil, newNumber: nil,
                                      text: line))
            } else if line.hasPrefix("+") {
                newNumber += 1
                lines.append(DiffLine(kind: .added,
                                      oldNumber: nil, newNumber: newNumber,
                                      text: String(line.dropFirst())))
            } else if line.hasPrefix("-") {
                oldNumber += 1
                lines.append(DiffLine(kind: .removed,
                                      oldNumber: oldNumber, newNumber: nil,
                                      text: String(line.dropFirst())))
            } else {
                oldNumber += 1
                newNumber += 1
                // Context rows carry a leading space marker; drop it so
                // the text column matches the added/removed rows.
                let content = line.hasPrefix(" ")
                    ? String(line.dropFirst()) : line
                lines.append(DiffLine(kind: .same,
                                      oldNumber: oldNumber,
                                      newNumber: newNumber,
                                      text: content))
            }
        }
        return lines
    }

    /// Extracts the old/new start line numbers of `@@ -a,b +c,d @@`.
    private static func hunkStart(_ header: String) -> (Int, Int)? {
        // keepingEmptySubsequences matters: the empty parts around the
        // outer @@ markers are what make parts[1] the range fields.
        let parts = header.split(separator: "@@",
                                 omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 3 else { return nil }
        let fields = parts[1].split(separator: " ").map(String.init)
        guard fields.count >= 2 else { return nil }
        func start(_ field: String) -> Int? {
            let body = field.dropFirst()  // leading "-" or "+"
            let numberText = body.split(separator: ",")
                .first.map(String.init) ?? ""
            return Int(numberText)
        }
        guard let oldStart = start(fields[0]),
              let newStart = start(fields[1]) else { return nil }
        return (oldStart, newStart)
    }

    /// LCS walk over the differing middles (both already prefix/suffix
    /// trimmed). `oldStart`/`newStart` are 0-based offsets for numbering.
    private static func lcsRows(_ old: [String], _ new: [String],
                                oldStart: Int, newStart: Int) -> [DiffLine] {
        let m = old.count
        let n = new.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1),
                       count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                dp[i][j] = old[i] == new[j]
                    ? dp[i + 1][j + 1] + 1
                    : Swift.max(dp[i + 1][j], dp[i][j + 1])
            }
        }

        var rows: [DiffLine] = []
        var i = 0
        var j = 0
        while i < m, j < n {
            if old[i] == new[j] {
                rows.append(DiffLine(kind: .same,
                                     oldNumber: oldStart + i + 1,
                                     newNumber: newStart + j + 1,
                                     text: old[i]))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                rows.append(DiffLine(kind: .removed,
                                     oldNumber: oldStart + i + 1,
                                     newNumber: nil,
                                     text: old[i]))
                i += 1
            } else {
                rows.append(DiffLine(kind: .added,
                                     oldNumber: nil,
                                     newNumber: newStart + j + 1,
                                     text: new[j]))
                j += 1
            }
        }
        while i < m {
            rows.append(DiffLine(kind: .removed,
                                 oldNumber: oldStart + i + 1,
                                 newNumber: nil,
                                 text: old[i]))
            i += 1
        }
        while j < n {
            rows.append(DiffLine(kind: .added,
                                 oldNumber: nil,
                                 newNumber: newStart + j + 1,
                                 text: new[j]))
            j += 1
        }
        return rows
    }
}