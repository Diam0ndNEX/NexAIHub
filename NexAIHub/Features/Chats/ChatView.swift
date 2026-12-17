import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - ChatView

/// Chat screen: message list with auto-scroll + jump-to-bottom, streaming
/// through ChatController (bridge SSE), composer with send/stop, model
/// picker in the header and a live stats chip while generating.
///
/// Attachment helpers (M5 chunk 2) and voice input (chunk 4) live in
/// ChatView+Attachments / VoiceInputView to keep this file lean.
struct ChatView: View {
    let conversationID: UUID

    @EnvironmentObject var conversationStore: ConversationStore
    @EnvironmentObject var modelStore: ModelStore
    @EnvironmentObject var chatController: ChatController
    @EnvironmentObject private var statsStore: StatsStore
    @EnvironmentObject private var fileStore: FileStore
    @EnvironmentObject private var settings: SettingsStore

    @StateObject private var speaker = MessageSpeaker()
    @StateObject private var voice = VoiceInputController()

    @State private var autoFollow = true
    @State private var showJumpButton = false
    @State private var isDropTargeted = false

    // M5 attachments (chunk 2) - internal so ChatView+Attachments can drive
    // them from the extension in Attachments.swift.
    @State var pendingAttachments: [Attachment] = []
    @State var photoPickerItems: [PhotosPickerItem] = []
    @State var showFileImporter = false
    @State var attachmentError: String?

    // M5 chunk 3: settings sheet + context meter
    @State private var showSettings = false
    var contextState: (estimated: Int, limit: Int)? {
        guard let conversation else { return nil }
        guard let limit = ContextMeter.contextLimit(
                models: modelStore.models,
                modelKey: modelStore.modelKey(for: conversation.model)),
              limit > 0 else { return nil }
        return (ContextMeter.estimatedTokens(conversation: conversation), limit)
    }

    /// Set by ChatsView so "New chat with summary" can land in the new chat.
    var openConversation: ((UUID) -> Void)?

    private static let bottomID = "chat.bottom"

    var conversation: Conversation? {
        conversationStore.conversation(id: conversationID)
    }

    /// Chat pane: messages + composer, with M8 drag & drop support.
    /// Extracted from `body` — the chained drop destinations made the
    /// whole body expression too big for the type checker.
    @ViewBuilder
    private func chatPane(_ conversation: Conversation) -> some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                messagesList(conversation)
                composer(conversation)
            }
        }
        // M8: drop files / images / text from the Files tab or
        // other apps anywhere on the chat pane. In-app file drags
        // arrive as JSON `FileDragItem` strings (see FileDragItem).
        .dropDestination(for: URL.self, action: { urls, _ in
            for url in urls { stageDroppedURL(url) }
            return true
        }, isTargeted: { isDropTargeted = $0 })
        .dropDestination(for: Data.self, action: { dataList, _ in
            for data in dataList { stageImageData(data) }
            return true
        }, isTargeted: { isDropTargeted = $0 })
        .dropDestination(for: String.self, action: { strings, _ in
            for text in strings { stageDroppedString(text) }
            return true
        }, isTargeted: { isDropTargeted = $0 })
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                    .strokeBorder(Theme.accentCyan, lineWidth: 2)
                    .background(
                        RoundedRectangle(cornerRadius: Radii.card,
                                         style: .continuous)
                            .fill(Theme.accentCyan.opacity(0.05)))
                    .padding(Spacing.xs)
                    .allowsHitTesting(false)
            }
        }
    }

    var body: some View {
        Group {
            if let conversation {
                chatPane(conversation)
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
        .onAppear {
            chatController.resume(conversationID)
            consumeStagedAttachments()
        }
        .onChange(of: chatController.stagedAttachments.count) { _, _ in
            consumeStagedAttachments()
        }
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

    // MARK: - Drag & drop (M8)

    private func stageDroppedURL(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard !url.hasDirectoryPath else { return }
        let name = url.lastPathComponent
        if let type = UTType(filenameExtension: url.pathExtension),
           type.conforms(to: .image),
           let data = try? Data(contentsOf: url) {
            stageImageData(data, name: name)
            return
        }
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            pendingAttachments.append(Attachment(id: UUID(), kind: .text,
                                                name: name, text: text, imageFile: nil))
            Haptics.success()
        } else {
            attachmentError = "Can't read \(name)."
            Haptics.error()
        }
    }

    private func stageImageData(_ data: Data, name: String = "Dropped image") {
        if let attachment = AttachmentVault.saveImage(data, name: name) {
            pendingAttachments.append(attachment)
            Haptics.success()
        } else {
            Haptics.error()
        }
    }

    private func stageDroppedString(_ string: String) {
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let item = FileDragItem.parse(string) {
            stageDroppedFileItem(item)
            return
        }
        pendingAttachments.append(Attachment(id: UUID(), kind: .text,
                                            name: "Dropped text", text: string, imageFile: nil))
        Haptics.success()
    }

    private func stageDroppedFileItem(_ item: FileDragItem) {
        Task { @MainActor in
            guard let text = await fileStore.readText(root: item.root, path: item.path),
                  !text.isEmpty else {
                attachmentError = "Can't read \(item.name) from the laptop."
                Haptics.error()
                return
            }
            pendingAttachments.append(Attachment(id: UUID(), kind: .text,
                                                name: item.name, text: text, imageFile: nil))
            Haptics.success()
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
                    // TASK.md M9: Return sends, Shift+Return inserts a newline.
                    .onSubmit(sendDraft)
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
                micButton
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
        .onDisappear { voice.stop() }
    }

    // MARK: Attachments (M5 chunk 2) - moved to ChatView+Attachments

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
            .keyboardShortcut(".", modifiers: .command)
            .accessibilityLabel("Stop generating")
        } else {
            let draftEmpty = chatController.draft(for: conversationID)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let canSend = !draftEmpty || !pendingAttachments.isEmpty
            Button {
                sendDraft()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(canSend && chatController.isConnected
                        ? Theme.accentCyan : Theme.accent.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!canSend || !chatController.isConnected)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Send")
        }
    }

    /// Send the current draft (the send button and ⌘Return both call this).
    private func sendDraft() {
        guard let conversation else { return }
        Haptics.tap()
        let attachments = pendingAttachments
        pendingAttachments = []
        if !chatController.send(conversationID,
                                preset: preset(for: conversation),
                                modelKey: modelStore.modelKey(for: conversation.model),
                                attachments: attachments) {
            // Rejected (e.g. offline): keep the attachments for a retry.
            pendingAttachments = attachments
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

    // MARK: - Settings sheet (M5 chunk 3) - trim moved to extension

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

    // MARK: - Voice input (M5 chunk 4)

    private var micButton: some View {
        VoiceInputView(controller: voice) { text in
            let draft = chatController.draft(for: conversationID)
            let separator = draft.isEmpty ? "" : " "
            chatController.setDraft(draft + separator + text, for: conversationID)
        }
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