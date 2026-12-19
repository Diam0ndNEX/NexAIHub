import SwiftUI
import UIKit

// MARK: - EmergencyChatView (M19)

/// The emergency chat: one conversation straight to the model on 8080
/// through the bridge's job/streaming code. Multi-turn, streaming, t/s
/// under each reply, "New chat" button. M20: the conversation persists
/// on the phone and survives app restarts; "New chat" clears it. The
/// thinking-text handling (collapsible reasoning block) is the one the
/// old chat had.
struct EmergencyChatView: View {
    @EnvironmentObject private var emergencyChat: EmergencyChatController
    @EnvironmentObject private var settings: SettingsStore
    @State private var showNewChatConfirm = false
    @State private var showChatSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messagesList
                composer
            }
            .navigationTitle("Emergency chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            Haptics.tap()
                            showChatSettings = true
                        } label: {
                            Label("Chat settings",
                                  systemImage: "slider.horizontal.3")
                        }
                        Button {
                            Haptics.tap()
                            showNewChatConfirm = true
                        } label: {
                            Label("New chat",
                                  systemImage: "square.and.pencil")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Chat options")
                }
            }
            .confirmationDialog("Start a new chat?",
                                isPresented: $showNewChatConfirm,
                                titleVisibility: .visible) {
                Button("New chat") {
                    emergencyChat.newChat()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This conversation is not saved anywhere — starting a new one drops it.")
            }
            // M21 phase 2: system prompt, thinking toggle, max tokens.
            .sheet(isPresented: $showChatSettings) { chatSettingsSheet }
        }
    }

    // MARK: Chat settings (M21 phase 2)

    private var chatSettingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("System prompt",
                              text: $emergencyChat.systemPrompt,
                              axis: .vertical)
                        .lineLimit(2...6)
                } header: {
                    Text("System prompt")
                } footer: {
                    Text("Sent with every message as the first system message. Applies from the next send — it does not rewrite existing replies.")
                }
                Section {
                    Toggle("Thinking", isOn: $emergencyChat.thinkingEnabled)
                    if emergencyChat.thinkingEnabled {
                        Label("With thinking on, a small max-tokens limit can be spent entirely on thinking and the reply comes back empty. Keep the limit generous (or turn thinking off) when you need a quick answer.",
                              systemImage: "brain.head.profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Thinking")
                } footer: {
                    Text("The model gets the thinking switch through chat_template_kwargs; a server that doesn't know the key ignores it.")
                }
                Section {
                    Toggle("Limit max tokens", isOn: Binding(
                        get: { emergencyChat.maxTokens != nil },
                        set: { limited in
                            emergencyChat.maxTokens = limited
                                ? (emergencyChat.maxTokens ?? 2048) : nil
                        }))
                    if let maxTokens = emergencyChat.maxTokens {
                        Stepper("Max tokens: \(maxTokens)",
                                value: Binding(
                                    get: { maxTokens },
                                    set: { emergencyChat.maxTokens = $0 }),
                                in: 256...8192, step: 256)
                    }
                } header: {
                    Text("Max tokens")
                } footer: {
                    Text("Qwen can spend everything on thinking and return no answer when this limit is small — an empty reply shows a hint here instead of a blank bubble. Regenerate from the reply's menu after changing this.")
                }
            }
            .navigationTitle("Chat settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showChatSettings = false }
                }
            }
        }
    }

    // MARK: Messages

    private var messagesList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Spacing.md) {
                    if emergencyChat.messages.isEmpty {
                        emptyState
                            .padding(.top, Spacing.xl)
                    }
                    ForEach(emergencyChat.messages) { message in
                        EmergencyMessageRowView(
                            message: message,
                            textFont: settings.chatTextSize.bodyFontSize,
                            isLast: message.id
                                == emergencyChat.messages.last?.id,
                            onRegenerate: { emergencyChat.regenerate() })
                            .id(message.id)
                    }
                    if let error = emergencyChat.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("error")
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, Spacing.sm)
            }
            .onChange(of: emergencyChat.messages.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard let lastID = emergencyChat.messages.last?.id else { return }
        withAnimation(Motion.standardSpring) {
            proxy.scrollTo(lastID, anchor: .bottom)
        }
    }

    private var emptyState: some View {
        VStack(spacing: Spacing.sm) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 40))
                .foregroundStyle(Theme.accentGradient)
            Text("Emergency chat")
                .font(.headline)
            Text("For when the Hermes app is not an option. Talks straight to the model on your laptop — one conversation, nothing saved.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, Spacing.xl)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: Spacing.xs) {
            HStack(alignment: .bottom, spacing: Spacing.sm) {
                TextField("Message", text: $emergencyChat.draft, axis: .vertical)
                    .font(.system(size: settings.chatTextSize.bodyFontSize))
                    .lineLimit(1...6)
                    .padding(.horizontal, Spacing.sm + 2)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: Radii.button,
                                                    style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Radii.button,
                                         style: .continuous)
                            .strokeBorder(Theme.cardStroke, lineWidth: 1)
                    }
                    .submitLabel(settings.sendWithReturn ? .send : .done)
                    .onSubmit {
                        if settings.sendWithReturn { send() }
                    }
                if emergencyChat.generating {
                    Button {
                        Haptics.tap()
                        emergencyChat.stop()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(Theme.danger)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                } else {
                    Button {
                        Haptics.tap()
                        send()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(canSend ? Theme.accent : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, Spacing.sm)
        .background(.bar)
    }

    private var canSend: Bool {
        !emergencyChat.draft
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !emergencyChat.generating
            && emergencyChat.isConnected
    }

    private func send() {
        let text = emergencyChat.draft
        if !emergencyChat.send(text) {
            // Rejected (offline etc.) — keep the text in the composer.
            emergencyChat.draft = text
        }
    }
}

// MARK: - EmergencyMessageRowView

/// One message of the emergency chat: user bubble (right) or assistant
/// block (left, markdown) with the collapsible Thinking section, the
/// streaming caret, the error state and the tap-able stats line (t/s).
struct EmergencyMessageRowView: View {
    let message: ChatMessage
    let textFont: CGFloat
    /// M21 phase 2: the newest message offers "Regenerate".
    var isLast = false
    var onRegenerate: (() -> Void)? = nil

    @State private var showStats = false

    var body: some View {
        Group {
            switch message.role {
            case .user:
                userBubble
            case .assistant:
                assistantBlock
            case .system:
                Text(message.content)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 48)
            Text(message.content)
                .font(.system(size: textFont))
                .textSelection(.enabled)
                .padding(.horizontal, Spacing.sm + 2)
                .padding(.vertical, 10)
                .background(
                    Theme.accentGradient.opacity(0.85),
                    in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
                .foregroundStyle(.white)
        }
        .contextMenu {
            if !message.content.isEmpty {
                Button {
                    Haptics.tap()
                    UIPasteboard.general.string = message.content
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
        }
    }

    private var assistantBlock: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let reasoning = message.reasoning, !reasoning.isEmpty {
                ThinkingBlockView(reasoning: reasoning,
                                  streaming: message.state == .streaming)
            }
            if !message.content.isEmpty || message.state == .streaming {
                MarkdownView(blocks: MarkdownCache.blocks(
                                for: message.id,
                                content: message.content,
                                streaming: message.state == .streaming),
                             streaming: message.state == .streaming)
                if message.state == .streaming {
                    StreamingCaretView()
                }
            }
            // M21 phase 2: an empty reply is explained, not shown blank.
            if message.state == .done && message.content.isEmpty {
                Label("The reply came back empty. With thinking on, a small max-tokens limit is spent entirely on thinking — raise the limit in Chat settings or turn thinking off, then regenerate.",
                      systemImage: "lightbulb")
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
            }
            if let errorMessage = message.state.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
            }
            statsLine
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            if !message.content.isEmpty {
                Button {
                    Haptics.tap()
                    UIPasteboard.general.string = message.content
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            // M21 phase 2: regenerate the newest reply.
            if isLast, let onRegenerate {
                Button {
                    Haptics.tap()
                    onRegenerate()
                } label: {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                }
            }
        }
    }

    /// t/s under the reply (M19 requirement), tap for the full numbers.
    @ViewBuilder
    private var statsLine: some View {
        if let line = StatsStore.statsLine(message.stats) {
            Button {
                showStats = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9))
                    Text(line)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showStats) {
                StatsDetailSheet(message: message)
            }
            .accessibilityLabel("Generation stats: \(line)")
        }
    }
}

// MARK: - ThinkingBlockView

/// Collapsible reasoning section: expanded while the model is thinking,
/// collapsed once the reply is finished (the old chat's handling, kept).
struct ThinkingBlockView: View {
    let reasoning: String
    let streaming: Bool

    @State private var userOverride: Bool? = nil

    private var isExpanded: Bool { userOverride ?? streaming }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Button {
                Haptics.tap()
                withAnimation(Motion.standardSpring) { userOverride = !isExpanded }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                    Image(systemName: "brain.head.profile")
                        .font(.caption)
                    Text(streaming ? "Thinking…" : "Thought")
                        .font(.caption.weight(.semibold))
                    if streaming {
                        TypingDotsView()
                    }
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(reasoning)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
        .padding(Spacing.xs + 2)
        .background(Color.white.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: Radii.chip, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radii.chip, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 1)
        }
    }
}

// MARK: - StatsDetailSheet

/// Tap target of the stats line: full per-message metrics (DESIGN.md).
struct StatsDetailSheet: View {
    let message: ChatMessage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let stats = message.stats {
                    if let ttft = stats.ttftMs {
                        LabeledContent("Time to first token", value: "\(ttft) ms")
                    }
                    if let tps = stats.tokensPerS {
                        LabeledContent("Speed",
                                       value: String(format: "%.1f tok/s", tps))
                    }
                    if let completion = stats.completionTokens {
                        LabeledContent("Completion tokens", value: "\(completion)")
                    }
                    if let prompt = stats.promptTokens {
                        LabeledContent("Prompt tokens", value: "\(prompt)")
                    }
                    if let total = stats.totalMs {
                        LabeledContent("Duration",
                                       value: String(format: "%.1f s", Double(total) / 1000))
                    }
                    if stats.tokensEstimated {
                        Section {
                            Label("Token counts estimated by the bridge",
                                  systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("No stats for this message.")
                        .foregroundStyle(.secondary)
                }
                if let model = message.model {
                    LabeledContent("Model", value: model)
                }
            }
            .navigationTitle("Generation stats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}