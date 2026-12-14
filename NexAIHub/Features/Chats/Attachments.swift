import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - AttachmentVault

/// Storage for image attachments: JPEG files (downscaled to max 1024 px)
/// in Application Support/Images. Text attachments live inline in the
/// conversation JSON, so they need no vault.
enum AttachmentVault {
    static let maxTextBytes = 100_000

    static var imagesDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func url(forFile name: String) -> URL? {
        guard !name.isEmpty else { return nil }
        return imagesDirectory.appendingPathComponent(name)
    }

    static func data(for attachment: Attachment) -> Data? {
        guard let url = url(forFile: attachment.imageFile ?? "") else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Saves a picked image (downscaled JPEG) and returns its Attachment.
    static func saveImage(_ imageData: Data, name: String) -> Attachment? {
        guard let jpeg = downscaledJPEG(data: imageData) else { return nil }
        let file = UUID().uuidString + ".jpg"
        let url = imagesDirectory.appendingPathComponent(file)
        do {
            try jpeg.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return Attachment(id: UUID(), kind: .image, name: name,
                          text: nil, imageFile: file)
    }

    /// Downscale so the longest side is <= maxDimension, then JPEG-encode.
    static func downscaledJPEG(data: Data, maxDimension: CGFloat = 1024,
                               quality: CGFloat = 0.8) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxDimension / longest)
        let size = CGSize(width: (image.size.width * scale).rounded(),
                          height: (image.size.height * scale).rounded())
        guard size.width >= 1, size.height >= 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let scaled = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled.jpegData(compressionQuality: quality)
    }

    /// Content types accepted by the composer file importer (text only).
    static var importableContentTypes: [UTType] {
        [.plainText, .utf8PlainText, .sourceCode, .json, .xml, .yaml,
         .commaSeparatedText]
    }
}

// MARK: - ChatRequestBuilder

/// Pure wire-format builder (unit tested): turns a stored ChatMessage with
/// attachments into the bridge content contract (BRIDGE_API.md section 6):
/// - text attachments become fenced blocks labelled with the file name,
/// - images become `image_url` data-URL parts (skipped when data is gone).
enum ChatRequestBuilder {
    static func content(for message: ChatMessage,
                        imageData: (Attachment) -> Data?) -> ChatMessageContent? {
        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        var textBlocks: [String] = []
        var parts: [ChatContentPart] = []
        if !text.isEmpty { textBlocks.append(text) }
        for attachment in message.attachments {
            switch attachment.kind {
            case .text:
                textBlocks.append("```\(attachment.name)\n\(attachment.text ?? "")\n```")
            case .image:
                if let data = imageData(attachment) {
                    parts.append(ChatContentPart(
                        type: .imageURL, text: nil,
                        imageURL: ChatContentPart.ImageURL(
                            url: "data:image/jpeg;base64,\(data.base64EncodedString())")))
                }
            }
        }
        let joined = textBlocks.joined(separator: "\n\n")
        if !joined.isEmpty {
            parts.insert(ChatContentPart(type: .text, text: joined, imageURL: nil), at: 0)
        }
        if parts.isEmpty { return nil }
        if parts.count == 1, let only = parts.first, only.type == .text {
            return .text(only.text ?? "")
        }
        return .parts(parts)
    }
}

// MARK: - PendingAttachmentsRow

/// Horizontal chip row shown above the composer for attachments that are
/// staged but not sent yet. Each chip has a remove button.
struct PendingAttachmentsRow: View {
    let attachments: [Attachment]
    let onRemove: (Attachment) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.xs) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment) {
                        Haptics.tap()
                        onRemove(attachment)
                    }
                }
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xs)
        }
    }
}

private struct AttachmentChip: View {
    let attachment: Attachment
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            thumbnail
            Text(attachment.name)
                .font(.caption)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.name)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: Radii.chip, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radii.chip, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 1)
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        if attachment.kind == .image,
           let url = AttachmentVault.url(forFile: attachment.imageFile ?? ""),
           let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            Image(systemName: "doc.text")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}