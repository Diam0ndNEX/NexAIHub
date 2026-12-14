import Foundation
import SwiftUI

// MARK: - ChatExporter

/// Pure markdown export of a conversation (M5: "export as Markdown").
/// Streaming messages are skipped; reasoning becomes a blockquote.
enum ChatExporter {
    static func markdown(for conversation: Conversation) -> String {
        var lines: [String] = ["# \(conversation.title)", ""]
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        lines.append("*Exported from Nex AI Hub · \(formatter.string(from: conversation.updatedAt))*")

        for message in conversation.messages where message.state != .streaming {
            lines.append("")
            lines.append(message.role == .user ? "## You" : "## Nex")
            lines.append("")
            if message.role == .assistant,
               let reasoning = message.reasoning, !reasoning.isEmpty {
                let quoted = reasoning.replacingOccurrences(of: "\n", with: "\n> ")
                lines.append("> **Thinking:** \(quoted)")
                lines.append("")
            }
            for attachment in message.attachments {
                if attachment.kind == .text {
                    lines.append("```\(attachment.name)")
                    lines.append(attachment.text ?? "")
                    lines.append("```")
                } else {
                    lines.append("*[image: \(attachment.name)]*")
                }
            }
            if !message.content.isEmpty {
                lines.append(message.content)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Share-sheet file name: title with invalid characters folded to "-",
    /// capped, ".md" suffix. Never empty.
    static func shareFileName(for title: String) -> String {
        let invalid = CharacterSet.alphanumerics.inverted
        var base = title.components(separatedBy: invalid).joined(separator: "-")
        while base.contains("--") { base = base.replacingOccurrences(of: "--", with: "-") }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.count > 60 { base = String(base.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
        return "\(base.isEmpty ? "chat" : base).md"
    }
}

// MARK: - ExportedChat (ShareLink item)

/// Transferable wrapper so `ShareLink` can export a chat as a .md file.
struct ExportedChat: Transferable, Identifiable, Hashable {
    var conversationID: UUID
    var title: String
    var markdown: String

    init(conversation: Conversation) {
        conversationID = conversation.id
        title = conversation.title
        markdown = ChatExporter.markdown(for: conversation)
    }

    var id: UUID { conversationID }
    var fileName: String { ChatExporter.shareFileName(for: title) }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText,
                           exportedFileName: \.fileName) { item in
            Data(item.markdown.utf8)
        }
    }
}

// MARK: - ExportShareView

/// Sheet content for the chats-list "Export" action: a share link that
/// hands the markdown file to the system share sheet.
struct ExportShareView: View {
    let item: ExportedChat

    var body: some View {
        VStack(spacing: Spacing.md) {
            ShareLink(item: item) {
                Label("Share \(item.fileName)", systemImage: "square.and.arrow.up")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.sm + 2)
                    .background(Theme.accentGradient,
                                in: RoundedRectangle(cornerRadius: Radii.button,
                                                     style: .continuous))
                    .foregroundStyle(.white)
            }
            Text("Markdown export of “\(item.title)”")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppBackground())
    }
}