import Foundation

/// What a key sends to a console.
enum TerminalKey: Hashable {
    case up, down, left, right, home, end, pageUp, pageDown, insert, delete
    case enter, tab, escape, backspace
    case function(Int)
    case text(String)
}

struct KeyModifiers: OptionSet, Hashable {
    let rawValue: Int
    static let shift = KeyModifiers(rawValue: 1)
    static let alt = KeyModifiers(rawValue: 2)
    static let control = KeyModifiers(rawValue: 4)
}

enum TerminalKeys {
    static func encode(_ key: TerminalKey, _ mods: KeyModifiers = [], application: Bool = false) -> String {
        let number = 1 + mods.rawValue
        func arrow(_ letter: String) -> String {
            if mods.isEmpty { return application ? "\u{1B}O\(letter)" : "\u{1B}[\(letter)" }
            return "\u{1B}[1;\(number)\(letter)"
        }
        func tilde(_ code: Int) -> String { mods.isEmpty ? "\u{1B}[\(code)~" : "\u{1B}[\(code);\(number)~" }
        let alt = mods.contains(.alt) ? "\u{1B}" : ""
        switch key {
        case .up: return arrow("A")
        case .down: return arrow("B")
        case .right: return arrow("C")
        case .left: return arrow("D")
        case .home: return arrow("H")
        case .end: return arrow("F")
        case .insert: return tilde(2)
        case .delete: return tilde(3)
        case .pageUp: return tilde(5)
        case .pageDown: return tilde(6)
        case .function(let n):
            if (1...4).contains(n) {
                let letter = ["P", "Q", "R", "S"][n - 1]
                return mods.isEmpty ? "\u{1B}O\(letter)" : "\u{1B}[1;\(number)\(letter)"
            }
            let codes = [5: 15, 6: 17, 7: 18, 8: 19, 9: 20, 10: 21, 11: 23, 12: 24]
            return codes[n].map(tilde) ?? ""
        // Tools that take several lines read this as "a new line".
        case .enter: return mods.contains(.shift) ? "\u{1B}\r" : alt + "\r"
        case .tab: return mods.contains(.shift) ? "\u{1B}[Z" : alt + "\t"
        case .escape: return alt + "\u{1B}"
        case .backspace: return alt + (mods.contains(.control) ? "\u{8}" : "\u{7F}")
        case .text(let text):
            guard mods.contains(.control), text.unicodeScalars.count == 1, let c = text.lowercased().unicodeScalars.first else { return alt + text }
            switch c {
            case "a"..."z": return alt + String(Unicode.Scalar(UInt8(c.value & 0x1F)))
            case " ", "@", "2": return alt + "\0"
            case "[", "3": return alt + "\u{1B}"
            case "\\", "4": return alt + "\u{1C}"
            case "]", "5": return alt + "\u{1D}"
            case "^", "6": return alt + "\u{1E}"
            case "_", "7", "-": return alt + "\u{1F}"
            case "8", "?": return alt + "\u{7F}"
            default: return alt + text
            }
        }
    }

    /// Pasted text: lines end the way the Enter key does, and a program that
    /// asked for it is told where the paste begins and ends.
    static func paste(_ text: String, bracketed: Bool) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        guard bracketed else { return lines }
        return "\u{1B}[200~" + lines.replacingOccurrences(of: "\u{1B}[201~", with: "") + "\u{1B}[201~"
    }

    /// A mouse event at a cell (from 0). Buttons: 0 left, 64/65 the wheel.
    static func mouse(button: Int, col: Int, row: Int, down: Bool, sgr: Bool) -> String {
        if sgr { return "\u{1B}[<\(button);\(col + 1);\(row + 1)\(down ? "M" : "m")" }
        guard col < 94, row < 94 else { return "" }
        let bytes = [32 + (down ? button : 3), 33 + col, 33 + row].compactMap { Unicode.Scalar($0) }
        return "\u{1B}[M" + String(String.UnicodeScalarView(bytes))
    }

    /// A path typed for a shell.
    static func quoted(_ path: String, shell: String) -> String {
        let plain = path.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "/\\:._-~".unicodeScalars.contains($0) }
        if plain { return path }
        if shell == "cmd" { return "\"\(path)\"" }
        if shell == "powershell" || shell == "pwsh" { return "'" + path.replacingOccurrences(of: "'", with: "''") + "'" }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
