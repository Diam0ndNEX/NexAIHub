import Foundation

/// Splits `<think>...</think>` blocks out of raw model content.
///
/// BRIDGE_API.md section 6: the bridge does NOT split think tags, so the
/// app does. Reasoning also arrives separately via `r` deltas; this covers
/// models that emit tags inside the content stream. Multiple blocks are
/// supported, matching is case-insensitive, and an unterminated block
/// (streaming in progress) puts everything after `<think>` into reasoning.
enum ThinkSplitter {

    struct Parts: Equatable {
        var reasoning: String
        var content: String
    }

    static let openTag = "<think>"
    static let closeTag = "</think>"

    static func split(_ raw: String) -> Parts {
        var reasoningPieces: [String] = []
        var contentPieces: [String] = []
        var rest = Substring(raw)
        var inThink = false

        while !rest.isEmpty {
            let marker = inThink ? closeTag : openTag
            if let range = rest.range(of: marker, options: .caseInsensitive) {
                let before = String(rest[rest.startIndex..<range.lowerBound])
                if inThink {
                    reasoningPieces.append(before)
                } else {
                    contentPieces.append(before)
                }
                rest = String(rest[range.upperBound...])
                inThink.toggle()
            } else {
                if inThink {
                    reasoningPieces.append(String(rest))
                } else {
                    contentPieces.append(String(rest))
                }
                break
            }
        }

        let reasoning = reasoningPieces.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let content = contentPieces.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Parts(reasoning: reasoning, content: content)
    }

    /// True when the raw content carries at least one think tag (used by
    /// the UI to show the Thinking block before any reasoning arrives).
    static func hasThinkBlock(_ raw: String) -> Bool {
        raw.range(of: openTag, options: .caseInsensitive) != nil
    }
}