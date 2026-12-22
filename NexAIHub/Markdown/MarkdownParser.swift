import Foundation

// MARK: - AST (pure, unit tested)

/// One inline span of markdown text. `bold`/`italic`/`link` carry nested
/// spans so `**bold with `code`**` keeps its inner formatting.
enum MDInline: Equatable, Hashable {
    case text(String)
    case bold([MDInline])
    case italic([MDInline])
    case code(String)
    case link(text: [MDInline], url: String)
}

/// One list item with its nesting level (leading spaces / 2).
struct MDListItem: Equatable, Hashable {
    var indent: Int
    var inline: [MDInline]
}

enum MDTableAlign: Equatable, Hashable {
    case left, center, right
}

/// One parsed markdown block.
enum MDBlock: Equatable, Hashable {
    case heading(level: Int, inline: [MDInline])
    case paragraph(inline: [MDInline])
    case list(ordered: Bool, items: [MDListItem])
    case quote(blocks: [MDBlock])
    case table(header: [MDInline], rows: [[MDInline]], alignments: [MDTableAlign])
    case rule
    case code(language: String?, code: String)
}

extension MDInline {
    var plainText: String {
        switch self {
        case .text(let string), .code(let string): string
        case .bold(let nested), .italic(let nested), .link(let nested, _):
            nested.map(\.plainText).joined()
        }
    }
}

extension MDBlock {
    /// Everything it says, code included.
    var plainText: String {
        switch self {
        case .heading(_, let spans), .paragraph(let spans): spans.map(\.plainText).joined()
        case .list(_, let items):
            items.map { $0.inline.map(\.plainText).joined() }.joined(separator: "\n")
        case .quote(let blocks): blocks.map(\.plainText).joined(separator: "\n")
        case .table(let header, let rows, _):
            ([header] + rows).map { $0.map(\.plainText).joined(separator: " ") }.joined(separator: "\n")
        case .rule: ""
        case .code(_, let code): code
        }
    }
}

// MARK: - Block parser

/// Pure line-based markdown parser: String -> [MDBlock] (unit tested).
///
/// Supports: ATX headings, paragraphs (soft wrap joins with a space),
/// bullet and ordered lists with indentation nesting, blockquotes
/// (parsed recursively), pipe tables with alignment, horizontal rules
/// and fenced code blocks (``` or ~~~, optional language; an unclosed
/// fence runs to the end of the input).
enum MarkdownParser {

    static func parse(_ markdown: String) -> [MDBlock] {
        parse(lines: markdown.components(separatedBy: "\n"))
    }

    private static func parse(lines: [String]) -> [MDBlock] {
        var blocks: [MDBlock] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }
            if let fence = fenceStart(line) {
                var body: [String] = []
                var j = i + 1
                while j < lines.count {
                    if isFenceEnd(lines[j], matching: fence) {
                        j += 1
                        break
                    }
                    body.append(lines[j])
                    j += 1
                }
                blocks.append(.code(language: fence.language,
                                    code: body.joined(separator: "\n")))
                i = j
                continue
            }
            if isRule(line) {
                blocks.append(.rule)
                i += 1
                continue
            }
            if let heading = heading(line) {
                blocks.append(.heading(level: heading.level,
                                       inline: InlineParser.parse(heading.text)))
                i += 1
                continue
            }
            if isQuoteStart(line) {
                var inner: [String] = []
                var j = i
                while j < lines.count, isQuoteStart(lines[j]) {
                    var stripped = String(lines[j].drop(while: { $0 == " " || $0 == "\t" }))
                    stripped.removeFirst() // the ">"
                    if stripped.first == " " { stripped.removeFirst() }
                    inner.append(stripped)
                    j += 1
                }
                blocks.append(.quote(blocks: parse(lines: inner)))
                i = j
                continue
            }
            if line.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                let header = tableCells(line).map { MDInline.text($0) }
                let aligns = tableAligns(lines[i + 1])
                var rows: [[MDInline]] = []
                var j = i + 2
                while j < lines.count {
                    let row = lines[j]
                    guard row.contains("|"),
                          !row.trimmingCharacters(in: .whitespaces).isEmpty else { break }
                    let rowText: [MDInline] = tableCells(row).map { MDInline.text($0) }
                    rows.append(rowText)
                    j += 1
                }
                blocks.append(.table(header: header,
                                     rows: rows, alignments: aligns))
                i = j
                continue
            }
            if let item = listItem(line) {
                var items: [MDListItem] = []
                let ordered = item.ordered
                var j = i
                while j < lines.count {
                    let candidate = lines[j]
                    if candidate.trimmingCharacters(in: .whitespaces).isEmpty {
                        // Loose list: continue only when the next non-blank
                        // line is an item of the same kind.
                        var k = j
                        while k < lines.count,
                              lines[k].trimmingCharacters(in: .whitespaces).isEmpty { k += 1 }
                        guard k < lines.count, let next = listItem(lines[k]),
                              next.ordered == ordered else { break }
                        j = k
                        continue
                    }
                    guard let entry = listItem(candidate), entry.ordered == ordered else { break }
                    items.append(MDListItem(indent: entry.indent,
                                            inline: InlineParser.parse(entry.text)))
                    j += 1
                }
                blocks.append(.list(ordered: ordered, items: items))
                i = j
                continue
            }
            // Paragraph: consume until a blank line or a new block starts.
            var paragraph: [String] = []
            var j = i
            while j < lines.count {
                let candidate = lines[j]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if !paragraph.isEmpty, isBlockStart(candidate) { break }
                paragraph.append(candidate.trimmingCharacters(in: .whitespaces))
                j += 1
            }
            blocks.append(.paragraph(inline: InlineParser.parse(paragraph.joined(separator: " "))))
            i = j
        }
        return blocks
    }
    // MARK: - Line helpers

    private struct Fence {
        var character: Character
        var length: Int
        var language: String?
    }

    private static func fenceStart(_ line: String) -> Fence? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let marker = trimmed.first, marker == "`" || marker == "~" else { return nil }
        var length = 0
        var index = trimmed.startIndex
        while index < trimmed.endIndex, trimmed[index] == marker {
            length += 1
            index = trimmed.index(after: index)
        }
        guard length >= 3 else { return nil }
        let info = String(trimmed[index...]).trimmingCharacters(in: .whitespaces)
        // With a file name behind it, keep both: the save button needs it.
        let language = FileName.fence(info).name != nil ? info : info.split(separator: " ").first.map(String.init)
        return Fence(character: marker, length: length,
                     language: language?.isEmpty == true ? nil : language)
    }

    private static func isFenceEnd(_ line: String, matching fence: Fence) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let marker = trimmed.first, marker == fence.character else { return false }
        let run = trimmed.prefix(while: { $0 == marker })
        guard run.count >= fence.length else { return false }
        return trimmed.drop(while: { $0 == marker }).allSatisfy({ $0 == " " || $0 == "\t" })
    }

    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, let marker = trimmed.first,
              marker == "-" || marker == "*" || marker == "_" else { return false }
        return trimmed.allSatisfy({ $0 == " " || $0 == marker })
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        var level = 0
        var index = trimmed.startIndex
        while index < trimmed.endIndex, trimmed[index] == "#" {
            level += 1
            index = trimmed.index(after: index)
        }
        guard (1...6).contains(level), index < trimmed.endIndex,
              trimmed[index] == " " else { return nil }
        var text = String(trimmed[index...]).trimmingCharacters(in: .whitespaces)
        // Strip a closing hash sequence, but only when preceded by a space
        // (so "C#" keeps its hash).
        if let space = text.lastIndex(of: " ") {
            let tail = text[text.index(after: space)...]
            if !tail.isEmpty, tail.allSatisfy({ $0 == "#" }) {
                text = String(text[..<space])
            }
        }
        return (level, text)
    }

    private static func isQuoteStart(_ line: String) -> Bool {
        String(line.drop(while: { $0 == " " || $0 == "\t" })).hasPrefix(">")
    }

    private static func listItem(_ line: String) -> (ordered: Bool, indent: Int, text: String)? {
        let indent = line.prefix(while: { $0 == " " }).count / 2
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        if let marker = trimmed.first, "-*+".contains(marker) {
            let rest = trimmed.dropFirst()
            guard rest.first == " " else { return nil }
            return (false, indent,
                    String(rest.drop(while: { $0 == " " || $0 == "\t" })))
        }
        var digits = ""
        var index = trimmed.startIndex
        while index < trimmed.endIndex, trimmed[index].isNumber {
            digits.append(trimmed[index])
            index = trimmed.index(after: index)
        }
        guard !digits.isEmpty, index < trimmed.endIndex,
              trimmed[index] == "." || trimmed[index] == ")" else { return nil }
        let afterMarker = trimmed.index(after: index)
        guard afterMarker < trimmed.endIndex, trimmed[afterMarker] == " " else { return nil }
        let textStart = trimmed.index(after: afterMarker)
        return (true, indent,
                String(trimmed[textStart...].drop(while: { $0 == " " || $0 == "\t" })))
    }

    private static func isBlockStart(_ line: String) -> Bool {
        fenceStart(line) != nil || isRule(line) || heading(line) != nil
            || isQuoteStart(line) || listItem(line) != nil
    }

    private static func tableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            }
            current.append(ch)
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = tableCells(line)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            var body = cell.trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return false }
            if body.hasPrefix(":") { body.removeFirst() }
            if body.hasSuffix(":") { body.removeLast() }
            return !body.isEmpty && body.allSatisfy { $0 == "-" }
        }
    }

    private static func tableAligns(_ line: String) -> [MDTableAlign] {
        tableCells(line).map { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            let left = trimmed.hasPrefix(":")
            let right = trimmed.hasSuffix(":")
            if left && right { return .center }
            if right { return .right }
            return .left
        }
    }
}