import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - ChatView

/// Chat screen: message list with auto-scroll + jump-to-bottom, streaming
/// through ChatController (bridge SSE), composer with send/stop, model
/// picker in the header and a live stats chip while generating.
struct ChatView: View {
    let conversationID: UUID

    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var chatController: ChatController
    @EnvironmentObject private var statsStore: StatsStore

    @StateObject private var speaker = MessageSpeaker()

    @State private var autoFollow = true
    @State private var showJumpButton = false

    // M5 attachments (chunk 2)
    @State private var pendingAttachments: [Attachment] = []
    @State private var photoPickerItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var attachmentError: String?

    // M5 chunk 3: settings sheet + context meter
    @State private var showSettings = false

    /// Set by ChatsView so "New chat with summary" can land in the new chat.
    var openConversation: ((UUID) -> Void)?

    private static let bottomID = "chat.bottom"

    private var conversation: Conversation? {
        conversationStore.conversation(id: conversationID)
    }

    var body: some View {
        Group {
            if let conversation {
                ZStack {
                    AppBackground()
                    VStack(spacing: 0) {
                        messagesList(conversation)
                        composer(conversation)
                    }
                }
            } else {
                EmptyStateView(systemImage: "exclamationmark.bubble",
                               title: "Chat not found",
                               message: "This conversation was deleted.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppBackground())
            }
        }
        .navigationTitle(conversation?.title ?? "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { settingsToolbar; modelPickerToolbar }
        .environmentObject(speaker)
        .task { await modelStore.refresh() }
        .onAppear { chatController.resume(conversationID) }
        .sheet(isPresented: $showSettings) {
            ChatSettingsSheet(conversationID: conversationID)
        }
    }

    // MARK: - Messages

    @ViewBuilder
    private func messagesList(_ conversation: Conversation) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spacing.md) {
                    ForEach(conversation.messages) { message in
                        MessageRowView(message: message, conversationID: conversationID)
                            .id(message.id)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomID)
                }
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
            }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(scrollGesture)
            .onChange(of: conversation.messages.count) { _, _ in
                follow(proxy: proxy)
            }
            .onChange(of: conversation.messages.last?.content) { _, _ in
                follow(proxy: proxy)
            }
            .overlay(alignment: .bottomTrailing) {
                jumpButton(proxy: proxy)
            }
        }
    }

    private var scrollGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                if value.translation.height > 0, autoFollow {
                    autoFollow = false
                    showJumpButton = true
                }
            }
            .onEnded { value in
                if value.translation.height < -12, !autoFollow {
                    autoFollow = true
                    showJumpButton = false
                }
            }
    }

    private func follow(proxy: ScrollViewProxy) {
        guard autoFollow else { return }
        withAnimation(Motion.messageInsert) {
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        }
    }

    @ViewBuilder
    private func jumpButton(proxy: ScrollViewProxy) -> some View {
        if showJumpButton {
            Button {
                Haptics.tap()
                autoFollow = true
                showJumpButton = false
                withAnimation(Motion.messageInsert) {
                    proxy.scrollTo(Self.bottomID, anchor: .bottom)
                }
            } label: {
                Image(systemName: "arrow.down")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Theme.accentGradient))
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            }
            .padding(.trailing, Spacing.md)
            .padding(.bottom, Spacing.xs)
            .transition(.scale.combined(with: .opacity))
            .accessibilityLabel("Jump to bottom")
        }
    }

    // MARK: - Composer

    private func composer(_ conversation: Conversation) -> some View {
        VStack(spacing: Spacing.xs) {
            if statsStore.running {
                liveStatsChip
            }
            if let error = chatController.lastError {
                errorBanner(error)
            }
            if let error = attachmentError {
                errorBanner(error)
            }
            if let state = contextState,
               let fraction = ContextMeter.fraction(estimated: state.estimated,
                                                    limit: state.limit),
               ContextMeter.overThreshold(fraction) {
                ContextMeterBanner(fraction: fraction,
                                   onTrim: { trimOldest(conversation) },
                                   onNewChatWithSummary: { newChatWithSummary(conversation) })
            }
            if visionWarningVisible {
                visionWarningBanner
            }
            if !pendingAttachments.isEmpty {
                PendingAttachmentsRow(attachments: pendingAttachments) { attachment in
                    pendingAttachments.removeAll { $0.id == attachment.id }
                }
            }
            HStack(alignment: .bottom, spacing: Spacing.xs) {
                attachmentMenu
                PhotosPicker(selection: $photoPickerItems, maxSelectionCount: 4,
                             matching: .images) {
                    Image(systemName: "photo")
                        .font(.system(size: 20))
                        .foregroundStyle(Theme.accentCyan)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("Attach photo")
                .onChange(of: photoPickerItems) { _, items in
                    processPhotos(items)
                }
                TextField("Message…", text: draftBinding, axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.horizontal, Spacing.sm + 2)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: Radii.button,
                                                     style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Radii.button, style: .continuous)
                            .strokeBorder(Theme.cardStroke, lineWidth: 1)
                    }

                sendButton(conversation)
            }
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.xs)
        .background(.bar)
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: AttachmentVault.importableContentTypes,
                      allowsMultipleSelection: true) { result in
            importFiles(result)
        }
    }

    // MARK: Attachments (M5 chunk 2)

    private var attachmentMenu: some View {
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

    private var effectiveModelKey: String? {
        modelStore.modelKey(for: conversation?.model)
    }

    private var visionWarningVisible: Bool {
        guard pendingAttachments.contains(where: { $0.kind == .image }) else { return false }
        guard let key = effectiveModelKey else { return false }
        return modelStore.models.first(where: { $0.key == key })?.vision == false
    }

    private var visionWarningBanner: some View {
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

    private func pasteText() {
        Haptics.tap()
        guard let string = UIPasteboard.general.string,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pendingAttachments.append(Attachment(id: UUID(), kind: .text,
                                             name: "Pasted text", text: string,
                                             imageFile: nil))
    }

    private func processPhotos(_ items: [PhotosPickerItem]) {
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

    private func importFiles(_ result: Result<[URL], Error>) {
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

    private var liveStatsChip: some View {
        HStack(spacing: Spacing.xs) {
            ProgressView()
                .controlSize(.mini)
            Text(liveStatsText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, Spacing.xs)
    }

    private var liveStatsText: String {
        var pieces: [String] = []
        if let tps = statsStore.tokensPerS {
            pieces.append(String(format: "%.1f tok/s", tps))
        }
        if let tokens = statsStore.tokens {
            pieces.append("\(tokens) tok")
        }
        if let elapsed = statsStore.elapsedMs {
            pieces.append(String(format: "%.0fs", Double(elapsed) / 1000))
        }
        return pieces.isEmpty ? "Generating…" : pieces.joined(separator: " · ")
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
            Text(message)
                .font(.caption)
                .lineLimit(2)
            Spacer()
        }
        .foregroundStyle(Theme.warning)
        .padding(.horizontal, Spacing.xs)
    }

    @ViewBuilder
    private func sendButton(_ conversation: Conversation) -> some View {
        if chatController.isGenerating(conversationID) {
            Button {
                Haptics.tap()
                chatController.stop(conversationID)
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Theme.danger)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop generating")
        } else {
            let draftEmpty = chatController.draft(for: conversationID)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let canSend = !draftEmpty || !pendingAttachments.isEmpty
            Button {
                Haptics.tap()
                let attachments = pendingAttachments
                pendingAttachments = []
                chatController.send(conversationID,
                                    preset: preset(for: conversation),
                                    modelKey: modelStore.modelKey(for: conversation.model),
                                    attachments: attachments)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(canSend && chatController.isConnected
                        ? Theme.accentCyan : Theme.accent.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!canSend || !chatController.isConnected)
            .accessibilityLabel("Send")
        }
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { chatController.draft(for: conversationID) },
            set: { chatController.setDraft($0, for: conversationID) })
    }

    private func preset(for conversation: Conversation) -> Preset {
        PresetLibrary.resolve(conversation)
    }

    // MARK: - Settings sheet (M5 chunk 3)

    @ToolbarContentBuilder
    private var settingsToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                Haptics.tap()
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .accessibilityLabel("Chat settings")
        }
    }

    /// Estimated prompt tokens + the model's context limit (nil = hidden).
    private var contextState: (estimated: Int, limit: Int)? {
        guard let conversation else { return nil }
        guard let limit = ContextMeter.contextLimit(
                models: modelStore.models,
                modelKey: modelStore.modelKey(for: conversation.model)),
              limit > 0 else { return nil }
        return (ContextMeter.estimatedTokens(conversation: conversation), limit)
    }

    private func trimOldest(_ conversation: Conversation) {
        Haptics.tap()
        guard let limit = contextState?.limit else { return }
        var updated = conversation
        updated.messages = ContextMeter.trimmed(conversation: conversation, limit: limit)
        conversationStore.update(updated, debounce: false)
    }

    private func newChatWithSummary(_ conversation: Conversation) {
        Haptics.tap()
        let fresh = conversationStore.newConversation(model: conversation.model)
        chatController.setDraft(ContextMeter.summaryRequest(from: conversation),
                                for: fresh.id)
        chatController.send(fresh.id,
                            preset: PresetLibrary.resolve(conversation),
                            modelKey: modelStore.modelKey(for: conversation.model))
        openConversation?(fresh.id)
    }

    // MARK: - Model picker (header)

    @ToolbarContentBuilder
    private var modelPickerToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    conversationStore.setModel(id: conversationID, model: nil)
                } label: {
                    Label("Auto (bridge default)",
                          systemImage: conversation?.model == nil
                            ? "checkmark" : "circle")
                }
                ForEach(modelStore.models) { model in
                    Button {
                        conversationStore.setModel(id: conversationID, model: model.key)
                    } label: {
                        Label(model.name ?? model.key,
                              systemImage: conversation?.model == model.key
                                ? "checkmark" : "circle")
                    }
                }
            } label: {
                Label(shortModelLabel, systemImage: "cpu")
            }
            .accessibilityLabel("Model picker")
        }
    }

    private var shortModelLabel: String {
        let key = conversation?.model ?? modelStore.loadedKey ?? "Auto"
        if let last = key.split(separator: "/").last {
            let name = String(last)
            return name.count > 14 ? String(name.prefix(12)) + "…" : name
        }
        return key
    }
}