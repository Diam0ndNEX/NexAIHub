import Foundation

/// The output of saved commands and logs as plain text.
enum TerminalText {
    private static let ansi = try? NSRegularExpression(
        pattern: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]|\u{001B}[=>]")

    /// Removes colour codes; a line that was redrawn keeps its last state.
    static func clean(_ text: String) -> String {
        var result = text
        if let ansi {
            result = ansi.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: "")
        }
        return result
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                line.components(separatedBy: "\r").last { !$0.isEmpty } ?? ""
            }
            .joined(separator: "\n")
    }
}
