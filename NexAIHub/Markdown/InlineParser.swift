import Foundation

/// Pure inline-span parser: bold, italic, inline code and links, with
/// backslash escapes (unit tested). Unclosed markers stay literal text.
enum InlineParser {

    static func parse(_ text: String) -> [MDInline] {
        let chars = Array(text)
        var spans: [MDInline] = []
        var buffer = ""

        func flush() {
            if !buffer.isEmpty {
                spans.append(.text(buffer))
                buffer = ""
            }
        }

        var i = 0
        while i < chars.count {
            let ch = chars[i]

            // Backslash escapes: \* \_ \` \[ \\ and friends.
            if ch == "\\", i + 1 < chars.count, "\\*_`[]".contains(chars[i + 1]) {
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            // Inline code: `code`
            if ch == "`", let close = chars[(i + 1)...].firstIndex(of: "`") {
                flush()
                spans.append(.code(String(chars[(i + 1)..<close])))
                i = close + 1
                continue
            }

            // Bold: **text** or __text__
            if ch == "*", i + 1 < chars.count, chars[i + 1] == "*",
               let close = findMarker(chars, from: i + 2, marker: "**") {
                flush()
                spans.append(.bold(parse(String(chars[(i + 2)..<close]))))
                i = close + 2
                continue
            }
            if ch == "_", i + 1 < chars.count, chars[i + 1] == "_",
               let close = findMarker(chars, from: i + 2, marker: "__") {
                flush()
                spans.append(.bold(parse(String(chars[(i + 2)..<close]))))
                i = close + 2
                continue
            }

            // Italic: *text* or _text_ (single markers only).
            if ch == "*" || ch == "_",
               !(ch == "*" && i + 1 < chars.count && chars[i + 1] == "*"),
               !(ch == "_" && i + 1 < chars.count && chars[i + 1] == "_"),
               opensOK(chars, i, marker: ch),
               let close = findItalicClose(chars, from: i + 1, marker: ch) {
                flush()
                spans.append(.italic(parse(String(chars[(i + 1)..<close]))))
                i = close + 1
                continue
            }

            // Links: [text](url)
            if ch == "[",
               let closeBracket = findUnescaped(chars, from: i + 1, target: "]"),
               closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
               let closeParen = findUnescaped(chars, from: closeBracket + 2, target: ")") {
                flush()
                let innerText = String(chars[(i + 1)..<closeBracket])
                var url = String(chars[(closeBracket + 2)..<closeParen])
                    .trimmingCharacters(in: .whitespaces)
                if url.hasPrefix("<"), url.hasSuffix(">"), url.count >= 2 {
                    url.removeFirst()
                    url.removeLast()
                }
                spans.append(.link(text: parse(innerText), url: url))
                i = closeParen + 1
                continue
            }

            buffer.append(ch)
            i += 1
        }
        flush()
        return spans
    }

    // MARK: - Helpers

    /// First index >= `from` where `marker` occurs, not escaped and with
    /// at least one character of content before it.
    private static func findMarker(_ chars: [Character], from: Int, marker: String) -> Int? {
        let markerChars = Array(marker)
        var i = from
        while i + markerChars.count <= chars.count {
            let escaped = i > 0 && chars[i - 1] == "\\"
            if !escaped {
                var matched = true
                for k in 0..<markerChars.count where chars[i + k] != markerChars[k] {
                    matched = false
                    break
                }
                if matched, i > from { return i }
            }
            i += 1
        }
        return nil
    }

    private static func findItalicClose(_ chars: [Character], from: Int,
                                        marker: Character) -> Int? {
        var i = from
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == marker, i > from, closesOK(chars, i, marker: marker) {
                return i
            }
            i += 1
        }
        return nil
    }

    /// `_` does not open emphasis inside a word (snake_case stays literal).
    private static func opensOK(_ chars: [Character], _ i: Int, marker: Character) -> Bool {
        guard marker == "_" else { return true }
        if i == 0 { return true }
        return !chars[i - 1].isLetter && !chars[i - 1].isNumber
    }

    private static func closesOK(_ chars: [Character], _ close: Int,
                                 marker: Character) -> Bool {
        guard marker == "_" else { return true }
        if close + 1 >= chars.count { return true }
        return !chars[close + 1].isLetter && !chars[close + 1].isNumber
    }

    private static func findUnescaped(_ chars: [Character], from: Int,
                                      target: Character) -> Int? {
        var i = from
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == target { return i }
            i += 1
        }
        return nil
    }
}