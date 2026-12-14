import SwiftUI

// MARK: - Tokens

/// One highlighted chunk of code. `tokens(...).map(\.text).joined()`
/// always equals the original source (unit tested).
struct CodeToken: Equatable, Hashable {
    enum Kind: Equatable, Hashable {
        case plain, keyword, string, comment, number, type, function
    }
    var kind: Kind
    var text: String
}

/// Foreground colors per token kind. Code cards are dark in both schemes
/// (DESIGN.md section 5), so these are fixed colors.
struct HighlightColors: Equatable {
    var base: Color
    var keyword: Color
    var string: Color
    var comment: Color
    var number: Color
    var type: Color
    var function: Color

    static let codeCard = HighlightColors(
        base: Color(hex: 0xE8E6F0),
        keyword: Color(hex: 0xFF7AB2),
        string: Color(hex: 0x8FD98F),
        comment: Color(hex: 0x8A86A8),
        number: Color(hex: 0xFFB547),
        type: Color(hex: 0x00D9FF),
        function: Color(hex: 0x6EA8FE))
}

// MARK: - Language specs

struct LanguageSpec {
    var keywords: Set<String>
    var types: Set<String>
    var hashComments: Bool   // # to end of line
    var slashComments: Bool  // // to end of line
    var blockComments: Bool  // /* */
    var tripleQuotes: Bool   // python """..."""
}

let cFamilyKeywords: Set<String> = [
    "if", "else", "for", "while", "do", "switch", "case", "default", "break",
    "continue", "return", "goto", "static", "const", "volatile", "extern",
    "inline", "auto", "register", "sizeof", "typedef", "struct", "union",
    "enum", "class", "public", "private", "protected", "virtual", "override",
    "new", "delete", "this", "nullptr", "null", "nil", "true", "false",
    "template", "typename", "namespace", "using", "friend", "operator",
    "noexcept", "constexpr", "mutable", "final", "func", "package", "import",
    "var", "val", "let", "try", "catch", "finally", "throw", "throws",
    "async", "await", "interface", "map", "chan", "go", "defer", "select",
    "range", "fn", "mut", "impl", "pub", "crate", "use", "mod", "match",
    "loop", "ref", "self"
]

let cFamilyTypes: Set<String> = [
    "int", "char", "float", "double", "void", "long", "short", "unsigned",
    "signed", "bool", "string", "String", "Integer", "Boolean", "Double",
    "Float", "Char", "Byte", "usize", "isize", "i32", "i64", "u32", "u64",
    "f32", "f64", "Int32", "Int64", "UInt32", "UInt64", "object", "any"
]
enum SyntaxHighlighter {

    /// Token spec per language; unknown languages get a C-like generic set.
    static func spec(for language: String?) -> LanguageSpec {
        switch (language ?? "").lowercased() {
        case "swift":
            return LanguageSpec(
                keywords: cFamilyKeywords.union([
                    "guard", "protocol", "extension", "some", "is", "as",
                    "init", "deinit", "inout", "where", "associatedtype",
                    "rethrows", "open", "weak", "unowned", "lazy", "didSet",
                    "willSet", "convenience", "required"
                ]),
                types: cFamilyTypes.union([
                    "Array", "Dictionary", "Set", "Optional", "Data", "URL",
                    "UUID", "Date", "Error", "Result", "View"
                ]),
                hashComments: false, slashComments: true,
                blockComments: true, tripleQuotes: false)
        case "python", "py":
            return LanguageSpec(
                keywords: [
                    "def", "class", "return", "if", "elif", "else", "for",
                    "while", "in", "not", "and", "or", "is", "None", "True",
                    "False", "import", "from", "as", "with", "try", "except",
                    "finally", "raise", "lambda", "yield", "pass", "break",
                    "continue", "global", "nonlocal", "del", "assert",
                    "async", "await", "self"
                ],
                types: ["int", "str", "float", "bool", "list", "dict", "set",
                        "tuple", "bytes"],
                hashComments: true, slashComments: false,
                blockComments: false, tripleQuotes: true)
        case "javascript", "js", "typescript", "ts", "jsx", "tsx":
            return LanguageSpec(
                keywords: cFamilyKeywords.union([
                    "function", "extends", "typeof", "instanceof", "undefined",
                    "super", "void", "yield", "readonly", "declare",
                    "satisfies", "keyof", "infer"
                ]),
                types: ["String", "Number", "Boolean", "Array", "Object",
                        "Promise", "Map", "Set", "JSON", "Math", "Date",
                        "RegExp", "Error", "Function", "Symbol", "BigInt"],
                hashComments: false, slashComments: true,
                blockComments: true, tripleQuotes: false)
        case "json":
            return LanguageSpec(
                keywords: ["true", "false", "null"], types: [],
                hashComments: false, slashComments: false,
                blockComments: false, tripleQuotes: false)
        case "bash", "sh", "shell", "zsh":
            return LanguageSpec(
                keywords: [
                    "if", "then", "else", "elif", "fi", "for", "in", "do",
                    "done", "while", "case", "esac", "function", "return",
                    "exit", "local", "export", "readonly", "unset", "shift"
                ],
                types: [],
                hashComments: true, slashComments: false,
                blockComments: false, tripleQuotes: false)
        case "yaml", "yml":
            return LanguageSpec(
                keywords: ["true", "false", "null", "on", "off"], types: [],
                hashComments: true, slashComments: false,
                blockComments: false, tripleQuotes: false)
        case "html", "xml":
            return LanguageSpec(
                keywords: [], types: [],
                hashComments: false, slashComments: false,
                blockComments: false, tripleQuotes: false)
        default:
            return LanguageSpec(
                keywords: cFamilyKeywords, types: cFamilyTypes,
                hashComments: true, slashComments: true,
                blockComments: true, tripleQuotes: false)
        }
    }
    /// Pure tokenizer: (code, language) -> [CodeToken]. The joined token
    /// text always equals the input (unit tested).
    static func tokens(_ code: String, language: String?) -> [CodeToken] {
        let spec = spec(for: language)
        let chars = Array(code)
        var tokens: [CodeToken] = []
        var plain = ""

        func flush() {
            if !plain.isEmpty {
                tokens.append(CodeToken(kind: .plain, text: plain))
                plain = ""
            }
        }

        var i = 0
        while i < chars.count {
            let ch = chars[i]

            // Line comments: //... or #...
            if (spec.slashComments && ch == "/" && i + 1 < chars.count
                && chars[i + 1] == "/") || (spec.hashComments && ch == "#") {
                var j = i
                while j < chars.count, chars[j] != "\n" { j += 1 }
                flush()
                tokens.append(CodeToken(kind: .comment, text: String(chars[i..<j])))
                i = j
                continue
            }

            // Block comments /* ... */
            if spec.blockComments && ch == "/" && i + 1 < chars.count
                && chars[i + 1] == "*" {
                var end = chars.count
                var k = i + 2
                while k + 1 < chars.count {
                    if chars[k] == "*", chars[k + 1] == "/" {
                        end = k + 2
                        break
                    }
                    k += 1
                }
                flush()
                tokens.append(CodeToken(kind: .comment, text: String(chars[i..<end])))
                i = end
                continue
            }

            // Triple-quoted strings (Python)
            if spec.tripleQuotes && ch == "\"" && i + 2 < chars.count
                && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                var end = chars.count
                var j = i + 3
                while j + 2 < chars.count {
                    if chars[j] == "\"", chars[j + 1] == "\"", chars[j + 2] == "\"" {
                        end = j + 3
                        break
                    }
                    j += 1
                }
                flush()
                tokens.append(CodeToken(kind: .string, text: String(chars[i..<end])))
                i = end
                continue
            }

            // Regular strings, honouring backslash escapes; an unterminated
            // string ends at the newline.
            if ch == "\"" || ch == "'" {
                var j = i + 1
                var end = chars.count
                while j < chars.count {
                    if chars[j] == "\\", j + 1 < chars.count {
                        j += 2
                        continue
                    }
                    if chars[j] == ch {
                        end = j + 1
                        break
                    }
                    if chars[j] == "\n" {
                        end = j
                        break
                    }
                    j += 1
                }
                flush()
                tokens.append(CodeToken(kind: .string, text: String(chars[i..<end])))
                i = end
                continue
            }

            // Numbers: decimal, hex, with _ separators.
            if ch.isNumber {
                var j = i
                if ch == "0" && i + 1 < chars.count
                    && (chars[i + 1] == "x" || chars[i + 1] == "X") {
                    j = i + 2
                    while j < chars.count, chars[j].isHexDigit { j += 1 }
                } else {
                    while j < chars.count,
                          chars[j].isNumber || chars[j] == "." || chars[j] == "_" { j += 1 }
                }
                flush()
                tokens.append(CodeToken(kind: .number, text: String(chars[i..<j])))
                i = j
                continue
            }

            // Identifiers: keywords, types, function calls (name before "(").
            if ch.isLetter || ch == "_" || ch == "$" {
                var j = i
                while j < chars.count, chars[j].isLetter || chars[j].isNumber
                    || chars[j] == "_" || chars[j] == "$" { j += 1 }
                let word = String(chars[i..<j])
                var kind: CodeToken.Kind = .plain
                if spec.keywords.contains(word) {
                    kind = .keyword
                } else if spec.types.contains(word) || firstIsUppercase(word) {
                    kind = .type
                } else {
                    var k = j
                    while k < chars.count, chars[k] == " " { k += 1 }
                    if k < chars.count && chars[k] == "(" { kind = .function }
                }
                flush()
                tokens.append(CodeToken(kind: kind, text: word))
                i = j
                continue
            }

            plain.append(ch)
            i += 1
        }
        flush()
        return tokens
    }

    private static func firstIsUppercase(_ word: String) -> Bool {
        guard word.count > 1, let first = word.first else { return false }
        return first.isUppercase
    }

    /// SwiftUI rendering helper. Fonts are applied by the caller (a `.font`
    /// modifier wins over runs without an explicit font), only colors are
    /// baked in here.
    static func attributed(_ code: String, language: String?,
                           colors: HighlightColors = .codeCard) -> AttributedString {
        var result = AttributedString()
        for token in tokens(code, language: language) {
            var run = AttributedString(token.text)
            let color: Color
            switch token.kind {
            case .plain: color = colors.base
            case .keyword: color = colors.keyword
            case .string: color = colors.string
            case .comment: color = colors.comment
            case .number: color = colors.number
            case .type: color = colors.type
            case .function: color = colors.function
            }
            run.foregroundColor = color
            result.append(run)
        }
        return result
    }
}