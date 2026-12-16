import Foundation

// MARK: - FileDragItem

/// Payload for dragging file rows from the Files tab onto a chat (M8).
/// Travels as a JSON string (String is natively Transferable via
/// UTType.plainText); the receiving chat reads the content back through
/// FileStore using root + relative path.
struct FileDragItem: Codable {
    let root: String
    let path: String
    let name: String

    /// JSON payload for `.draggable(_:)`.
    var payload: String {
        guard let data = try? JSONEncoder().encode(self),
              let string = String(data: data, encoding: .utf8) else { return name }
        return string
    }

    /// Parses a drop-provider string back into an item. Returns nil for
    /// plain external text drags (handled as a text attachment instead).
    static func parse(_ string: String) -> FileDragItem? {
        guard let data = string.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(FileDragItem.self, from: data)
    }
}