import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import Speech
import AVFoundation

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

// MARK: - Voice input (M5 chunk 4)

/// SFSpeechRecognizer dictation: requests authorization lazily on first
/// press, prefers on-device recognition, streams partial transcripts into
/// the composer. SWIFT_PITFALLS: `SFSpeechRecognizer.requestAuthorization`
/// + `AVAudioEngine` input; stop when the view disappears.
@MainActor
final class VoiceInputController: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case listening
        case denied
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var liveText = ""

    private var audioEngine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var onFinal: ((String) -> Void)?

    var isAvailable: Bool { recognizer?.isAvailable ?? false }

    /// Tap handler: idle -> start; listening -> stop; denied -> re-request.
    func toggle(onTranscript: @escaping (String) -> Void) {
        switch state {
        case .idle, .denied:
            start(onTranscript: onTranscript)
        case .listening:
            stop()
        }
    }

    private func start(onTranscript: @escaping (String) -> Void) {
        // Authorization first; start the engine only when granted.
        Task {
            let auth = await Self.requestAuth()
            guard auth else {
                state = .denied
                return
            }
            begin(onTranscript: onTranscript)
        }
    }

    private static func requestAuth() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private func begin(onTranscript: @escaping (String) -> Void) {
        let engine = AVAudioEngine()
        let speechRequest = SFSpeechAudioBufferRecognitionRequest()
        speechRequest.shouldReportPartialResults = true
        let recognizer = SFSpeechRecognizer()
        if recognizer?.supportsOnDeviceRecognition == true {
            speechRequest.requiresOnDeviceRecognition = true
        }
        self.recognizer = recognizer
        self.request = speechRequest
        self.audioEngine = engine
        self.onFinal = onTranscript

        let input = engine.inputNode
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) {
            buffer, _ in speechRequest.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            liveText = ""
            state = .idle
            removeTap()
            return
        }
        task = recognizer?.recognitionTask(with: speechRequest) { [weak self] result, _ in
            guard let self else { return }
            Task { @MainActor in
                if let result {
                    self.liveText = result.bestTranscription.formattedString
                }
            }
        }
        state = .listening
        liveText = ""
    }

    func stop() {
        guard state == .listening else { return }
        task?.finish()
        removeTap()
        audioEngine?.stop()
        state = .idle
        if let onFinal, !liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onFinal(liveText)
        }
        onFinal = nil
        liveText = ""
    }

    private func removeTap() {
        audioEngine?.inputNode.removeTap(onBus: 0)
    }
}

/// Mic button + live transcript overlay, driven by VoiceInputController.
struct VoiceInputView: View {
    @ObservedObject var controller: VoiceInputController
    let onTranscript: (String) -> Void

    var body: some View {
        Button {
            Haptics.tap()
            controller.toggle(onTranscript: onTranscript)
        } label: {
            Image(systemName: controller.state == .listening
                  ? "waveform.circle.fill" : "mic")
                .font(.system(size: controller.state == .listening ? 30 : 22))
                .foregroundStyle(controller.state == .listening
                                 ? Theme.accentCyan
                                 : (controller.state == .denied ? Theme.danger
                                    : Theme.accentCyan.opacity(0.85)))
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(controller.state == .listening
                            ? "Stop dictation" : "Dictate a message")
        .overlay(alignment: .bottom) {
            if controller.state == .listening, !controller.liveText.isEmpty {
                Text(controller.liveText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, Spacing.xs)
                    .padding(.bottom, 38)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

// MARK: - ChatView helpers (attachments + context actions)

extension ChatView {
    // MARK: Staged attachments from the Files tab (M7)
    
    /// Moves attachments staged by FileViewerView ("Attach to chat") into
    /// the composer chip row.
    func consumeStagedAttachments() {
        let staged = chatController.consumeStagedAttachments()
        guard !staged.isEmpty else { return }
        pendingAttachments.append(contentsOf: staged)
    }
    
    // MARK: Attachments (M5 chunk 2)

    var attachmentMenu: some View {
        Menu {
            Button {
                Haptics.tap()
                showFileImporter = true
            } label: {
                Label("File…", systemImage: "doc")
            }
            Button {
                pasteText()
            } label: {
                Label("Paste text", systemImage: "doc.on.clipboard")
            }
            .disabled(UIPasteboard.general.string?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 20))
                .foregroundStyle(Theme.accentCyan)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel("Add attachment")
    }

    var effectiveModelKey: String? {
        modelStore.modelKey(for: conversation?.model)
    }

    var visionWarningVisible: Bool {
        guard pendingAttachments.contains(where: { $0.kind == .image }) else { return false }
        guard let key = effectiveModelKey else { return false }
        return modelStore.models.first(where: { $0.key == key })?.vision == false
    }

    var visionWarningBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye.slash.fill")
                .font(.caption)
            Text("The selected model is not vision-capable; images may be ignored.")
                .font(.caption)
                .lineLimit(2)
            Spacer()
        }
        .foregroundStyle(Theme.warning)
        .padding(.horizontal, Spacing.xs)
    }

    func pasteText() {
        Haptics.tap()
        guard let string = UIPasteboard.general.string,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pendingAttachments.append(Attachment(id: UUID(), kind: .text,
                                             name: "Pasted text", text: string,
                                             imageFile: nil))
    }

    func processPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        photoPickerItems = []
        Task {
            var index = pendingAttachments.count
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    continue
                }
                index += 1
                if let attachment = AttachmentVault.saveImage(data, name: "Photo \(index)") {
                    pendingAttachments.append(attachment)
                } else {
                    attachmentError = "Could not read the picked photo"
                }
            }
        }
    }

    func importFiles(_ result: Result<[URL], Error>) {
        Haptics.tap()
        switch result {
        case .success(let urls):
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   text.count <= AttachmentVault.maxTextBytes {
                    pendingAttachments.append(Attachment(
                        id: UUID(), kind: .text,
                        name: url.lastPathComponent, text: text, imageFile: nil))
                } else {
                    attachmentError = "Could not read \(url.lastPathComponent) (too large or not UTF-8)"
                }
            }
        case .failure:
            attachmentError = "File import failed"
        }
    }

    // MARK: Context meter actions (M5 chunk 3)

    func trimOldest(_ conversation: Conversation) {
        Haptics.tap()
        guard let limit = contextState?.limit else { return }
        var updated = conversation
        updated.messages = ContextMeter.trimmed(conversation: conversation, limit: limit)
        conversationStore.update(updated, debounce: false)
    }

    func newChatWithSummary(_ conversation: Conversation) {
        Haptics.tap()
        let fresh = conversationStore.newConversation(model: conversation.model)
        chatController.setDraft(ContextMeter.summaryRequest(from: conversation),
                                for: fresh.id)
        chatController.send(fresh.id,
                            preset: PresetLibrary.resolve(conversation),
                            modelKey: modelStore.modelKey(for: conversation.model))
        openConversation?(fresh.id)
    }
}