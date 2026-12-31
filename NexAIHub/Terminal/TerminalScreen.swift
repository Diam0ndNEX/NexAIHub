import Foundation

// What a console prints is text with commands in it: "go to line 3", "red",
// "clear to the end". This file keeps the picture that comes out of it. It
// knows nothing about UIKit, so it is tested without a phone.

/// 0 = the default colour, else one of the 256 or an exact one.
struct TermColor: Hashable {
    var raw: UInt32 = 0
    static let standard = TermColor()
    static func index(_ number: Int) -> TermColor { TermColor(raw: 1 << 24 | UInt32(max(0, min(255, number)))) }
    static func rgb(_ red: Int, _ green: Int, _ blue: Int) -> TermColor {
        func part(_ value: Int) -> UInt32 { UInt32(max(0, min(255, value))) }
        return TermColor(raw: 2 << 24 | part(red) << 16 | part(green) << 8 | part(blue))
    }
    var number: Int? { raw >> 24 == 1 ? Int(raw & 0xFF) : nil }
    var hex: UInt32? { raw >> 24 == 2 ? raw & 0xFFFFFF : nil }
}

struct TermStyle: Hashable {
    struct Flags: OptionSet, Hashable {
        let rawValue: UInt16
        static let bold = Flags(rawValue: 1)
        static let faint = Flags(rawValue: 2)
        static let italic = Flags(rawValue: 4)
        static let underline = Flags(rawValue: 8)
        static let doubleUnderline = Flags(rawValue: 16)
        static let curlyUnderline = Flags(rawValue: 32)
        static let blink = Flags(rawValue: 64)
        static let inverse = Flags(rawValue: 128)
        static let hidden = Flags(rawValue: 256)
        static let strike = Flags(rawValue: 512)
        static let overline = Flags(rawValue: 1024)
        static let lines: Flags = [.underline, .doubleUnderline, .curlyUnderline]
    }
    var fg = TermColor.standard
    var bg = TermColor.standard
    var line = TermColor.standard
    var flags: Flags = []
    /// 1-based number of a link in `TerminalScreen.links`.
    var link: UInt16 = 0
}

struct TermCell: Equatable {
    /// A character; from 0x110000 on a number in `clusters`; 0 = nothing.
    var code: UInt32 = 0
    var style: UInt16 = 0
    /// 2 for wide characters; the cell after one has 0.
    var width: UInt8 = 1
}

struct TermLine: Equatable {
    var cells: [TermCell]
    /// It goes on in the next line only because the window ended.
    var wrapped = false
    /// Where a prompt begins, and how its command ended.
    var prompt = false
    var result: Int?

    init(cols: Int, style: UInt16 = 0) {
        cells = Array(repeating: TermCell(style: style), count: cols)
    }
    /// Cells up to the last one with something in it.
    var used: Int { (cells.lastIndex { $0.code != 0 || $0.width == 0 } ?? -1) + 1 }
}

struct TermPoint: Hashable, Comparable {
    var line: Int
    var col: Int
    static func < (a: TermPoint, b: TermPoint) -> Bool { (a.line, a.col) < (b.line, b.col) }
}

final class TerminalScreen {
    enum CursorShape { case block, underline, bar }
    enum Mouse { case off, clicks, drags, moves }

    private struct Saved {
        var row = 0, col = 0
        var style = TermStyle()
        var origin = false, autowrap = true
        var charsets = [false, false]
        var shift = 0
    }

    private(set) var cols: Int
    private(set) var rows: Int
    /// Lines that left the top, oldest first.
    private(set) var history: [TermLine] = []
    private(set) var grid: [TermLine]
    /// How many lines were thrown away before `history`.
    private(set) var dropped = 0
    var maxHistory = 10_000

    private(set) var row = 0
    private(set) var col = 0
    private(set) var styles: [TermStyle] = [TermStyle()]
    private(set) var links: [String] = []
    private(set) var clusters: [String] = []

    private(set) var title = ""
    private(set) var cursorVisible = true
    private(set) var cursorShape = CursorShape.block
    private(set) var cursorBlinks = true
    private(set) var applicationCursor = false
    private(set) var bracketedPaste = false
    private(set) var focusEvents = false
    private(set) var mouse = Mouse.off
    private(set) var mouseSGR = false
    private(set) var alternate = false
    /// A program is in the middle of drawing: better wait with showing it.
    private(set) var synchronized = false
    private(set) var bells = 0
    /// Set when a program copies something (OSC 52).
    var copied: String?

    private var style = TermStyle()
    private var styleID: UInt16 = 0
    private var styleIDs: [TermStyle: UInt16] = [TermStyle(): 0]
    private var clusterIDs: [String: UInt32] = [:]
    private var pendingWrap = false
    private var top = 0
    private var bottom: Int
    private var origin = false
    private var autowrap = true
    private var insert = false
    private var newline = false
    private var tabs: Set<Int> = []
    private var charsets = [false, false]
    private var shift = 0
    private var last: Unicode.Scalar = " "
    private var saved = Saved()
    private var savedMain = Saved()
    private var mainGrid: [TermLine] = []

    private enum State { case ground, escape, charset(Int), hash, csi, osc, string, stringEscape(Bool), skip }
    private var state = State.ground
    private var params = ""
    private var osc: [UInt8] = []

    init(cols: Int, rows: Int) {
        self.cols = max(2, cols)
        self.rows = max(1, rows)
        grid = (0..<max(1, rows)).map { _ in TermLine(cols: max(2, cols)) }
        bottom = max(1, rows) - 1
        resetTabs()
    }

    // MARK: - Reading

    /// Everything: what scrolled away and what is on the screen.
    var lineCount: Int { history.count + grid.count }
    var cursorLine: Int { history.count + row }

    func line(_ number: Int) -> TermLine {
        number < history.count ? history[number] : grid[min(number - history.count, grid.count - 1)]
    }
    func text(of cell: TermCell) -> String {
        if cell.code == 0 { return " " }
        if cell.code >= 0x110000 { return clusters[Int(cell.code - 0x110000)] }
        return Unicode.Scalar(cell.code).map { String(Character($0)) } ?? " "
    }
    func text(of line: TermLine, from: Int = 0, to: Int? = nil) -> String {
        var out = ""
        let end = min(to ?? line.used, line.cells.count)
        var index = from
        while index < end {
            let cell = line.cells[index]
            if cell.width != 0 { out += text(of: cell) }
            index += 1
        }
        return out
    }
    /// The text between two points, both included. Lines that only wrapped
    /// come out as one.
    func text(from a: TermPoint, to b: TermPoint) -> String {
        let (start, end) = a < b ? (a, b) : (b, a)
        var out = ""
        for number in max(0, start.line)...max(0, min(end.line, lineCount - 1)) where number < lineCount {
            let line = line(number)
            let from = number == start.line ? start.col : 0
            let to = number == end.line ? min(end.col + 1, line.used) : line.used
            var part = from < to ? text(of: line, from: from, to: to) : ""
            let more = number < end.line
            if !(more && line.wrapped) {
                while part.last == " " { part.removeLast() }
            }
            out += part
            if more && !line.wrapped { out += "\n" }
        }
        return out
    }
    /// All of it, without empty lines at the end.
    var allText: String {
        var text = text(from: TermPoint(line: 0, col: 0), to: TermPoint(line: lineCount - 1, col: cols))
        while text.last?.isNewline == true { text.removeLast() }
        return text
    }
    /// The word (path, address, name) at a point.
    func word(at point: TermPoint) -> (TermPoint, TermPoint) {
        let line = line(point.line)
        func inside(_ col: Int) -> Bool {
            guard line.cells.indices.contains(col) else { return false }
            let cell = line.cells[col]
            if cell.width == 0 { return true }
            guard cell.code != 0 else { return false }
            return !" \t\"'`()[]{}<>|,;│".contains(text(of: cell))
        }
        guard inside(point.col) else { return (point, point) }
        var from = point.col, to = point.col
        while inside(from - 1) { from -= 1 }
        while inside(to + 1) { to += 1 }
        return (TermPoint(line: point.line, col: from), TermPoint(line: point.line, col: to))
    }
    /// First and last line of the whole line that `number` belongs to.
    func wholeLine(_ number: Int) -> ClosedRange<Int> {
        var from = number, to = number
        while from > 0, line(from - 1).wrapped { from -= 1 }
        while to < lineCount - 1, line(to).wrapped { to += 1 }
        return from...to
    }
    private static let address = try? NSRegularExpression(
        pattern: #"(?:https?://|www\.)[^\s"'<>`│|]+|\b(?:localhost|127\.0\.0\.1):\d{2,5}(?:/[^\s"'<>`]*)?"#)
    /// The link at a point: one the program set, or an address in the text.
    func link(at point: TermPoint) -> String? {
        let here = line(point.line)
        guard here.cells.indices.contains(point.col) else { return nil }
        let number = styles[Int(here.cells[point.col].style)].link
        if number > 0 { return links[Int(number) - 1] }
        let lines = wholeLine(point.line)
        var text = "", offset = 0
        for number in lines {
            let line = line(number)
            for (col, cell) in line.cells.enumerated() where cell.width != 0 {
                if number == point.line, col <= point.col { offset = text.utf16.count }
                text += self.text(of: cell)
            }
        }
        let all = NSRange(location: 0, length: text.utf16.count)
        for match in Self.address?.matches(in: text, range: all) ?? [] {
            var found = (text as NSString).substring(with: match.range)
            while let last = found.last, ".,;:!?".contains(last) || (last == ")" && !found.contains("(")) { found.removeLast() }
            if match.range.location <= offset, offset < match.range.location + found.utf16.count {
                return found.hasPrefix("http") ? found : (found.hasPrefix("www") ? "https://" : "http://") + found
            }
        }
        return nil
    }
    /// Where a text occurs, top to bottom.
    func find(_ needle: String, limit: Int = 2000) -> [(line: Int, from: Int, to: Int)] {
        guard !needle.isEmpty else { return [] }
        var found: [(Int, Int, Int)] = []
        for number in 0..<lineCount {
            let line = line(number)
            var plain = "", columns: [Int] = []
            for (col, cell) in line.cells.prefix(line.used).enumerated() where cell.width != 0 {
                let part = text(of: cell)
                plain += part
                columns.append(contentsOf: repeatElement(col, count: part.count))
            }
            var from = plain.startIndex
            while let range = plain.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: from..<plain.endIndex) {
                let a = plain.distance(from: plain.startIndex, to: range.lowerBound)
                let b = plain.distance(from: plain.startIndex, to: range.upperBound) - 1
                if columns.indices.contains(a), columns.indices.contains(b) { found.append((number, columns[a], columns[b])) }
                if found.count >= limit { return found }
                from = range.upperBound > range.lowerBound ? range.upperBound : plain.index(after: range.lowerBound)
            }
        }
        return found
    }
    /// Lines on which a prompt stands.
    var prompts: [Int] { (0..<lineCount).filter { line($0).prompt } }
    /// What the last finished command printed, without the prompt lines.
    var lastOutput: String? {
        let marks = prompts
        guard marks.count >= 2 else { return nil }
        let (from, to) = (marks[marks.count - 2], marks[marks.count - 1])
        // The line with the command itself may be wrapped.
        let first = wholeLine(from).upperBound + 1
        guard first < to else { return nil }
        return text(from: TermPoint(line: first, col: 0), to: TermPoint(line: to - 1, col: cols))
    }

    // MARK: - Feeding

    func feed(_ text: String) {
        for scalar in text.unicodeScalars { take(scalar) }
    }

    private func take(_ c: Unicode.Scalar) {
        let v = c.value
        switch state {
        case .ground:
            if v >= 0x20 && v != 0x7F { print(c) } else { control(v) }
        case .escape: escape(c)
        case .charset(let which):
            charsets[which] = c == "0"
            state = .ground
        case .hash:
            if c == "8" { alignmentTest() }
            state = .ground
        case .csi:
            if v >= 0x40 && v <= 0x7E {
                state = .ground
                sequence(c)
                params = ""
            } else if v == 0x1B {
                params = ""
                state = .escape
            } else if v == 0x18 || v == 0x1A {
                params = ""
                state = .ground
            } else if v < 0x20 {
                control(v)
            } else if params.utf8.count < 256 {
                params.unicodeScalars.append(c)
            }
        case .osc:
            if v == 7 {
                state = .ground
                command(String(decoding: osc, as: UTF8.self))
            } else if v == 0x1B {
                state = .stringEscape(true)
            } else if osc.count < 1_000_000 {
                osc.append(contentsOf: Array(String(c).utf8))
            }
        case .string:
            if v == 0x1B { state = .stringEscape(false) } else if v == 7 { state = .ground }
        case .stringEscape(let isCommand):
            state = .ground
            if isCommand { command(String(decoding: osc, as: UTF8.self)) }
            if c != "\\" {
                state = .escape
                escape(c)
            }
        case .skip: state = .ground
        }
    }

    private func control(_ v: UInt32) {
        switch v {
        case 7: bells += 1
        case 8:
            if col > 0 { col -= 1 }
            pendingWrap = false
        case 9:
            pendingWrap = false
            repeat { col += 1 } while col < cols - 1 && !tabs.contains(col)
            col = min(col, cols - 1)
        case 10, 11, 12:
            lineFeed()
            if newline { col = 0 }
        case 13:
            col = 0
            pendingWrap = false
        case 14: shift = 1
        case 15: shift = 0
        case 0x1B: state = .escape
        default: break
        }
    }

    private func escape(_ c: Unicode.Scalar) {
        state = .ground
        switch c {
        case "[":
            params = ""
            state = .csi
        case "]":
            osc.removeAll(keepingCapacity: true)
            state = .osc
        case "P", "X", "^", "_": state = .string
        case "(": state = .charset(0)
        case ")": state = .charset(1)
        case "*", "+", "%", " ": state = .skip
        case "#": state = .hash
        case "7": save()
        case "8": restore()
        case "D": lineFeed()
        case "E":
            col = 0
            lineFeed()
        case "M":
            pendingWrap = false
            if row == top { scrollDown(1) } else if row > 0 { row -= 1 }
        case "H": tabs.insert(col)
        case "c": reset()
        case "\u{1B}": state = .escape
        default: break
        }
    }

    // MARK: Characters

    private static let drawing: [Character: UInt32] = [
        "`": 0x25C6, "a": 0x2592, "f": 0xB0, "g": 0xB1, "j": 0x2518, "k": 0x2510, "l": 0x250C, "m": 0x2514, "n": 0x253C,
        "o": 0x23BA, "p": 0x23BB, "q": 0x2500, "r": 0x23BC, "s": 0x23BD, "t": 0x251C, "u": 0x2524, "v": 0x2534, "w": 0x252C,
        "x": 0x2502, "y": 0x2264, "z": 0x2265, "{": 0x3C0, "|": 0x2260, "}": 0xA3, "~": 0xB7]

    static func width(of c: Unicode.Scalar) -> Int {
        let v = c.value
        if v < 0x300 { return v == 0xAD ? 0 : 1 }
        switch v {
        case 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x2064, 0xFE00...0xFE0F, 0xFEFF, 0xE0100...0xE01EF, 0x1F3FB...0x1F3FF: return 0
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xA960...0xA97F,
             0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD: return 2
        case 0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F900...0x1F9FF, 0x1FA70...0x1FAFF, 0x1F1E6...0x1F1FF: return c.properties.isEmojiPresentation ? 2 : 1
        case 0x231A...0x2B55: return c.properties.isEmojiPresentation ? 2 : 1
        default: break
        }
        switch c.properties.generalCategory {
        case .nonspacingMark, .enclosingMark: return 0
        default: return c.properties.isEmojiPresentation ? 2 : 1
        }
    }

    private func print(_ input: Unicode.Scalar) {
        var c = input
        if charsets[shift], c.value < 0x80, let drawn = Self.drawing[Character(c)], let other = Unicode.Scalar(drawn) { c = other }
        var width = c.value < 0x300 ? (c.value == 0xAD ? 0 : 1) : Self.width(of: c)
        if joins(c, width: width) { return }
        if width == 0 { return }
        if width > cols { width = 1 }
        if pendingWrap && autowrap {
            grid[row].wrapped = true
            col = 0
            lineFeed()
        }
        pendingWrap = false
        if col + width > cols {
            guard autowrap else { return }
            grid[row].wrapped = true
            col = 0
            lineFeed()
        }
        if insert { shiftRight(width) }
        put(TermCell(code: c.value, style: styleID, width: UInt8(width)))
        last = c
        col += width
        if col >= cols {
            col = cols - 1
            pendingWrap = true
        }
    }
    private func put(_ cell: TermCell) {
        clearHalves(col)
        if cell.width == 2 { clearHalves(col + 1) }
        grid[row].cells[col] = cell
        if cell.width == 2 { grid[row].cells[col + 1] = TermCell(code: 0, style: cell.style, width: 0) }
    }
    /// Writing over one half of a wide character removes the other one.
    private func clearHalves(_ at: Int) {
        guard at < cols else { return }
        if grid[row].cells[at].width == 0, at > 0 { grid[row].cells[at - 1] = TermCell(style: grid[row].cells[at - 1].style) }
        if grid[row].cells[at].width == 2, at + 1 < cols { grid[row].cells[at + 1] = TermCell(style: grid[row].cells[at].style) }
    }
    /// Accents, skin tones and joined emoji go into the cell before.
    private func joins(_ c: Unicode.Scalar, width: Int) -> Bool {
        guard c.value >= 0x300 else { return false }
        var at = pendingWrap ? col : col - 1
        guard at >= 0 else { return false }
        if grid[row].cells[at].width == 0 { at -= 1 }
        guard at >= 0, grid[row].cells[at].code != 0 else { return false }
        let before = text(of: grid[row].cells[at])
        let flags = 0x1F1E6...0x1F1FF
        let pair = flags.contains(Int(c.value)) && before.unicodeScalars.count == 1 && flags.contains(Int(before.unicodeScalars.first?.value ?? 0))
        guard width == 0 || pair || before.unicodeScalars.last?.value == 0x200D else { return false }
        guard c.value != 0x200B, c.value != 0xFEFF, before.unicodeScalars.count < 16 else { return true }
        grid[row].cells[at].code = cluster(before + String(c))
        return true
    }
    private func cluster(_ text: String) -> UInt32 {
        if let known = clusterIDs[text] { return known }
        guard clusters.count < 200_000 else { return 0xFFFD }
        let id = 0x110000 + UInt32(clusters.count)
        clusters.append(text)
        clusterIDs[text] = id
        return id
    }

    // MARK: Moving

    private func lineFeed() {
        pendingWrap = false
        if row == bottom { scrollUp(1) } else if row < rows - 1 { row += 1 }
    }
    private var blank: TermLine { TermLine(cols: cols, style: blankStyle) }
    /// Cleared cells keep only the background.
    private var blankStyle: UInt16 {
        style.bg == .standard ? 0 : id(TermStyle(bg: style.bg))
    }
    private func scrollUp(_ count: Int) {
        let count = min(max(count, 0), bottom - top + 1)
        guard count > 0 else { return }
        if top == 0 && !alternate {
            history.append(contentsOf: grid[0..<count])
            if history.count > maxHistory + 1000 {
                let extra = history.count - maxHistory
                history.removeFirst(extra)
                dropped += extra
            }
        }
        grid.removeSubrange(top..<(top + count))
        grid.insert(contentsOf: repeatElement(blank, count: count), at: bottom - count + 1)
    }
    private func scrollDown(_ count: Int) {
        let count = min(max(count, 0), bottom - top + 1)
        guard count > 0 else { return }
        grid.removeSubrange((bottom - count + 1)...bottom)
        grid.insert(contentsOf: repeatElement(blank, count: count), at: top)
    }
    private func move(row newRow: Int, col newCol: Int) {
        pendingWrap = false
        let (low, high) = origin ? (top, bottom) : (0, rows - 1)
        row = min(max(newRow, low), high)
        col = min(max(newCol, 0), cols - 1)
    }
    private func shiftRight(_ count: Int) {
        let count = min(count, cols - col)
        grid[row].cells.insert(contentsOf: repeatElement(TermCell(style: blankStyle), count: count), at: col)
        grid[row].cells.removeLast(count)
        if grid[row].cells[cols - 1].width == 2 { grid[row].cells[cols - 1] = TermCell(style: blankStyle) }
    }
    private func clear(row: Int, from: Int, to: Int) {
        guard from < to else { return }
        let empty = TermCell(style: blankStyle)
        if from > 0, grid[row].cells[from].width == 0 { grid[row].cells[from - 1] = empty }
        if to < cols, grid[row].cells[to].width == 0 { grid[row].cells[to] = empty }
        for index in from..<to { grid[row].cells[index] = empty }
        if to >= cols { grid[row].wrapped = false }
        if from == 0 && to >= cols {
            grid[row].prompt = false
            grid[row].result = nil
        }
    }

    // MARK: CSI

    private func sequence(_ final: Unicode.Scalar) {
        let lead = params.unicodeScalars.first.map { "?><=".unicodeScalars.contains($0) ? $0 : " " } ?? " "
        let middle = params.unicodeScalars.last.map { $0.value >= 0x20 && $0.value <= 0x2F ? $0 : "." } ?? "."
        let digits = params.unicodeScalars.filter { ($0.value >= 0x30 && $0.value <= 0x3B) }
        if final == "m" {
            if lead == " " { colours(params) }
            return
        }
        let p = String(String.UnicodeScalarView(digits)).split(separator: ";", omittingEmptySubsequences: false).map { Int($0.prefix(6)) }
        func n(_ index: Int, _ otherwise: Int = 1) -> Int {
            let value = index < p.count ? p[index] ?? 0 : 0
            return value == 0 ? otherwise : value
        }
        if middle != "." {
            if middle == " ", final == "q" { shape(n(0, 0)) }
            if middle == "!", final == "p" { softReset() }
            return
        }
        if lead == "?" {
            switch final {
            case "h": for mode in p { set(mode ?? 0, true) }
            case "l": for mode in p { set(mode ?? 0, false) }
            case "J": eraseScreen(n(0, 0))
            case "K": eraseLine(n(0, 0))
            default: break
            }
            return
        }
        guard lead == " " else { return }
        switch final {
        case "A": move(row: max(row - n(0), row >= top ? top : 0), col: col)
        case "B", "e": move(row: min(row + n(0), row <= bottom ? bottom : rows - 1), col: col)
        case "C", "a": move(row: row, col: col + n(0))
        case "D": move(row: row, col: col - n(0))
        case "E": move(row: min(row + n(0), row <= bottom ? bottom : rows - 1), col: 0)
        case "F": move(row: max(row - n(0), row >= top ? top : 0), col: 0)
        case "G", "`": move(row: row, col: n(0) - 1)
        case "H", "f": move(row: n(0) - 1 + (origin ? top : 0), col: n(1) - 1)
        case "d": move(row: n(0) - 1 + (origin ? top : 0), col: col)
        case "I": for _ in 0..<min(n(0), cols) { control(9) }
        case "Z":
            for _ in 0..<min(n(0), cols) where col > 0 {
                repeat { col -= 1 } while col > 0 && !tabs.contains(col)
            }
            pendingWrap = false
        case "J": eraseScreen(n(0, 0))
        case "K": eraseLine(n(0, 0))
        case "L", "M":
            guard row >= top && row <= bottom else { return }
            let old = top
            top = row
            // Not a scroll of the screen: nothing goes into the history.
            if final == "L" { scrollDown(n(0)) } else { deleteLines(n(0)) }
            top = old
            col = 0
            pendingWrap = false
        case "P":
            pendingWrap = false
            let count = min(n(0), cols - col)
            clearHalves(col)
            grid[row].cells.removeSubrange(col..<(col + count))
            grid[row].cells.append(contentsOf: repeatElement(TermCell(style: blankStyle), count: count))
            if grid[row].cells[col].width == 0 { grid[row].cells[col] = TermCell(style: blankStyle) }
            grid[row].wrapped = false
        case "@":
            pendingWrap = false
            clearHalves(col)
            shiftRight(n(0))
        case "X":
            pendingWrap = false
            clear(row: row, from: col, to: min(cols, col + n(0)))
        case "S": scrollUp(n(0))
        case "T": if p.count < 2 { scrollDown(n(0)) }
        case "b": for _ in 0..<min(n(0), cols * rows) { print(last) }
        case "g": if n(0, 0) == 3 { tabs.removeAll() } else { tabs.remove(col) }
        case "h", "l":
            for mode in p {
                if mode == 4 { insert = final == "h" }
                if mode == 20 { newline = final == "h" }
            }
        case "r":
            let (a, b) = (n(0) - 1, min(n(1, rows), rows) - 1)
            guard a < b else { return }
            top = a
            bottom = b
            move(row: origin ? top : 0, col: 0)
        case "s": save()
        case "u": restore()
        default: break
        }
    }
    private func deleteLines(_ count: Int) {
        let count = min(count, bottom - top + 1)
        grid.removeSubrange(top..<(top + count))
        grid.insert(contentsOf: repeatElement(blank, count: count), at: bottom - count + 1)
    }
    private func eraseLine(_ how: Int) {
        pendingWrap = false
        switch how {
        case 1: clear(row: row, from: 0, to: col + 1)
        case 2: clear(row: row, from: 0, to: cols)
        default: clear(row: row, from: col, to: cols)
        }
    }
    private func eraseScreen(_ how: Int) {
        pendingWrap = false
        switch how {
        case 1:
            for line in 0..<row { grid[line] = blank }
            clear(row: row, from: 0, to: col + 1)
        case 2:
            // As Windows Terminal does it: what was there can be scrolled to.
            if !alternate, let last = grid.lastIndex(where: { $0.used > 0 }) { history.append(contentsOf: grid[0...last]) }
            for line in 0..<rows { grid[line] = blank }
        case 3:
            dropped += history.count
            history.removeAll()
        default:
            clear(row: row, from: col, to: cols)
            for line in (row + 1)..<max(rows, row + 1) { grid[line] = blank }
        }
    }
    private func shape(_ number: Int) {
        cursorShape = number >= 5 ? .bar : number >= 3 ? .underline : .block
        cursorBlinks = number == 0 || number % 2 == 1
    }
    private func set(_ mode: Int, _ on: Bool) {
        switch mode {
        case 1: applicationCursor = on
        case 6:
            origin = on
            move(row: on ? top : 0, col: 0)
        case 7: autowrap = on
        case 12: cursorBlinks = on
        case 25: cursorVisible = on
        case 9, 1000: mouse = on ? .clicks : .off
        case 1002: mouse = on ? .drags : .off
        case 1003: mouse = on ? .moves : .off
        case 1004: focusEvents = on
        case 1006: mouseSGR = on
        case 1048: if on { save() } else { restore() }
        case 47, 1047, 1049: switchScreen(on, keep: mode == 1049)
        case 2004: bracketedPaste = on
        case 2026: synchronized = on
        default: break
        }
    }
    private func switchScreen(_ on: Bool, keep: Bool) {
        guard on != alternate else { return }
        if on {
            if keep {
                save()
                savedMain = saved
            }
            mainGrid = grid
            grid = (0..<rows).map { _ in TermLine(cols: cols) }
        } else {
            grid = mainGrid
            mainGrid = []
        }
        alternate = on
        top = 0
        bottom = rows - 1
        pendingWrap = false
        if !on && keep {
            saved = savedMain
            restore()
        }
    }
    private func save() {
        saved = Saved(row: row, col: col, style: style, origin: origin, autowrap: autowrap, charsets: charsets, shift: shift)
    }
    private func restore() {
        style = saved.style
        styleID = id(style)
        origin = saved.origin
        autowrap = saved.autowrap
        charsets = saved.charsets
        shift = saved.shift
        row = min(saved.row, rows - 1)
        col = min(saved.col, cols - 1)
        pendingWrap = false
    }
    private func resetTabs() { tabs = Set(stride(from: 8, to: 1000, by: 8)) }
    private func softReset() {
        style = TermStyle()
        styleID = 0
        (origin, insert, newline, autowrap, cursorVisible, applicationCursor) = (false, false, false, true, true, false)
        (top, bottom, charsets, shift, pendingWrap) = (0, rows - 1, [false, false], 0, false)
    }
    private func reset() {
        if alternate { switchScreen(false, keep: false) }
        softReset()
        (bracketedPaste, focusEvents, mouse, mouseSGR, synchronized) = (false, false, .off, false, false)
        (row, col, saved) = (0, 0, Saved())
        shape(0)
        resetTabs()
        eraseScreen(2)
    }
    /// A clean sheet, for when everything is sent again.
    func startOver() {
        reset()
        history.removeAll()
        grid = (0..<rows).map { _ in TermLine(cols: cols) }
        (state, params, dropped, title) = (.ground, "", 0, "")
    }
    private func alignmentTest() {
        for line in 0..<rows { grid[line].cells = Array(repeating: TermCell(code: 0x45), count: cols) }
    }

    // MARK: Colours

    private func id(_ style: TermStyle) -> UInt16 {
        if let known = styleIDs[style] { return known }
        guard styles.count < 65_000 else { return 0 }
        let id = UInt16(styles.count)
        styles.append(style)
        styleIDs[style] = id
        return id
    }
    private func colours(_ text: String) {
        // "38;2;1;2;3", "38:2::1:2:3" and "4:3" all occur.
        let groups = text.split(separator: ";", omittingEmptySubsequences: false).map { part in
            part.split(separator: ":", omittingEmptySubsequences: false).map { Int($0.prefix(6)) ?? 0 }
        }
        let all = groups.isEmpty ? [[0]] : groups.map { $0.isEmpty ? [0] : $0 }
        var index = 0
        func colour() -> TermColor? {
            let group = all[index]
            if group.count > 1 {
                if group[1] == 5, group.count > 2 { return .index(group[2]) }
                if group[1] == 2, group.count > 4 {
                    let rgb = group.suffix(3)
                    return .rgb(rgb[rgb.startIndex], rgb[rgb.startIndex + 1], rgb[rgb.startIndex + 2])
                }
                return nil
            }
            func next(_ ahead: Int) -> Int { index + ahead < all.count ? all[index + ahead][0] : 0 }
            if next(1) == 5 {
                defer { index += 2 }
                return .index(next(2))
            }
            if next(1) == 2 {
                defer { index += 4 }
                return .rgb(next(2), next(3), next(4))
            }
            return nil
        }
        while index < all.count {
            let code = all[index][0]
            switch code {
            case 0: style = TermStyle(link: style.link)
            case 1: style.flags.insert(.bold)
            case 2: style.flags.insert(.faint)
            case 3: style.flags.insert(.italic)
            case 4:
                style.flags.subtract(.lines)
                switch all[index].count > 1 ? all[index][1] : 1 {
                case 0: break
                case 2: style.flags.insert(.doubleUnderline)
                case 3, 4, 5: style.flags.insert(.curlyUnderline)
                default: style.flags.insert(.underline)
                }
            case 5, 6: style.flags.insert(.blink)
            case 7: style.flags.insert(.inverse)
            case 8: style.flags.insert(.hidden)
            case 9: style.flags.insert(.strike)
            case 21:
                style.flags.subtract(.lines)
                style.flags.insert(.doubleUnderline)
            case 22: style.flags.subtract([.bold, .faint])
            case 23: style.flags.remove(.italic)
            case 24: style.flags.subtract(.lines)
            case 25: style.flags.remove(.blink)
            case 27: style.flags.remove(.inverse)
            case 28: style.flags.remove(.hidden)
            case 29: style.flags.remove(.strike)
            case 30...37: style.fg = .index(code - 30)
            case 38: if let c = colour() { style.fg = c }
            case 39: style.fg = .standard
            case 40...47: style.bg = .index(code - 40)
            case 48: if let c = colour() { style.bg = c }
            case 49: style.bg = .standard
            case 53: style.flags.insert(.overline)
            case 55: style.flags.remove(.overline)
            case 58: if let c = colour() { style.line = c }
            case 59: style.line = .standard
            case 90...97: style.fg = .index(code - 82)
            case 100...107: style.bg = .index(code - 92)
            default: break
            }
            index += 1
        }
        styleID = id(style)
    }

    // MARK: OSC

    private func command(_ text: String) {
        let parts = text.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        let rest = parts.count > 1 ? String(parts[1]) : ""
        switch parts.first ?? "" {
        case "0", "2": title = rest
        case "8":
            let target = rest.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init) ?? ""
            if target.isEmpty {
                style.link = 0
            } else if let known = links.lastIndex(of: target) {
                style.link = UInt16(known + 1)
            } else if links.count < 5000 {
                links.append(target)
                style.link = UInt16(links.count)
            }
            styleID = id(style)
        case "52":
            let data = rest.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).last ?? ""
            if data != "?", let bytes = Data(base64Encoded: String(data)) { copied = String(decoding: bytes, as: UTF8.self) }
        case "7700":
            // From our own bridge: the window had this size from here on.
            let size = rest.split(separator: ";").compactMap { Int($0) }
            if size.count == 2, (2...500).contains(size[0]), (1...300).contains(size[1]) { resize(cols: size[0], rows: size[1]) }
        case "133":
            switch rest.first {
            case "A": grid[row].prompt = true
            case "D":
                // The mark belongs to the prompt of the command that ended.
                let code = rest.split(separator: ";").dropFirst().first.flatMap { Int($0) } ?? 0
                guard let at = (0...cursorLine).reversed().first(where: { line($0).prompt }), line(at).result == nil else { return }
                if at < history.count { history[at].result = code } else { grid[at - history.count].result = code }
            default: break
            }
        default: break
        }
    }

    // MARK: - Another size

    func resize(cols newCols: Int, rows newRows: Int) {
        let (newCols, newRows) = (max(2, newCols), max(1, newRows))
        guard newCols != cols || newRows != rows else { return }
        if alternate {
            grid = Self.crop(grid, newCols, newRows)
            // The other screen is laid out when it comes back; its own cursor
            // is the saved one.
            let keep = (row, col)
            let other = grid
            (row, col) = (min(savedMain.row, rows - 1), min(savedMain.col, cols - 1))
            grid = mainGrid
            reflow(newCols, newRows)
            mainGrid = grid
            (savedMain.row, savedMain.col) = (row, col)
            grid = other
            (row, col) = (min(keep.0, newRows - 1), min(keep.1, newCols - 1))
        } else {
            reflow(newCols, newRows)
        }
        (cols, rows, top, bottom, pendingWrap) = (newCols, newRows, 0, newRows - 1, false)
        saved.row = min(saved.row, rows - 1)
        saved.col = min(saved.col, cols - 1)
    }
    private static func crop(_ lines: [TermLine], _ cols: Int, _ rows: Int) -> [TermLine] {
        (0..<rows).map { index in
            var line = index < lines.count ? lines[index] : TermLine(cols: cols)
            if line.cells.count > cols {
                line.cells.removeLast(line.cells.count - cols)
                if line.cells[cols - 1].width == 2 { line.cells[cols - 1] = TermCell() }
            } else {
                line.cells.append(contentsOf: repeatElement(TermCell(), count: cols - line.cells.count))
            }
            return line
        }
    }
    /// Lines that were broken at the old edge are broken again at the new
    /// one. The cursor stays on its character, and if possible on its row,
    /// because that is where the console on the laptop believes it to be.
    private func reflow(_ newCols: Int, _ newRows: Int) {
        let cursor = (line: history.count + row, col: col)
        var lines = history + grid
        // Empty lines below the cursor are only the rest of the window.
        while lines.count > cursor.line + 1, let last = lines.last, last.used == 0 { lines.removeLast() }
        var out: [TermLine] = []
        out.reserveCapacity(lines.count)
        var at = (line: 0, col: 0)
        if newCols == cols {
            out = lines
            at = cursor
        } else {
            var index = 0
            while index < lines.count {
                var end = index
                while end < lines.count - 1, lines[end].wrapped { end += 1 }
                var cells: [TermCell] = []
                var cursorAt: Int?
                for number in index...end {
                    if number == cursor.line { cursorAt = cells.count + cursor.col }
                    let line = lines[number]
                    cells.append(contentsOf: number < end ? line.cells[...] : line.cells.prefix(line.used))
                }
                if let c = cursorAt, cells.count < c { cells.append(contentsOf: repeatElement(TermCell(), count: c - cells.count)) }
                var from = 0
                var first = true
                repeat {
                    var to = min(from + newCols, cells.count)
                    // A wide character does not get torn apart.
                    if to < cells.count, to > from + 1, cells[to].width == 0 { to -= 1 }
                    var line = TermLine(cols: newCols)
                    line.cells.replaceSubrange(0..<(to - from), with: cells[from..<to])
                    line.wrapped = to < cells.count
                    if first {
                        line.prompt = lines[index].prompt
                        line.result = lines[index].result
                    }
                    if let c = cursorAt, c >= from, c < to || to >= cells.count {
                        at = (out.count, min(c - from, newCols - 1))
                    }
                    out.append(line)
                    first = false
                    from = to
                } while from < cells.count
                index = end + 1
            }
        }
        let start = max(0, at.line - min(row, newRows - 1))
        history = Array(out[..<start])
        grid = Self.crop(Array(out[start..<min(out.count, start + newRows)]), newCols, newRows)
        row = at.line - start
        col = min(at.col, newCols - 1)
    }
}
