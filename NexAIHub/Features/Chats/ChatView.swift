import SwiftUI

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
        .toolbar { modelPickerToolbar }
        .environmentObject(speaker)
        .task { await modelStore.refresh() }
        .onAppear { chatController.resume(conversationID) }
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
            HStack(alignment: .bottom, spacing: Spacing.xs) {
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
            Button {
                Haptics.tap()
                chatController.send(conversationID,
                                    preset: preset(for: conversation),
                                    modelKey: modelStore.modelKey(for: conversation.model))
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(draftEmpty || !chatController.isConnected
                        ? Theme.accent.opacity(0.4) : Theme.accentCyan)
            }
            .buttonStyle(.plain)
            .disabled(draftEmpty || !chatController.isConnected)
            .accessibilityLabel("Send")
        }
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { chatController.draft(for: conversationID) },
            set: { chatController.setDraft($0, for: conversationID) })
    }

    private func preset(for conversation: Conversation) -> Preset {
        PresetLibrary.builtIns.first(where: { $0.id == conversation.presetID })
            ?? PresetLibrary.defaultPreset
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