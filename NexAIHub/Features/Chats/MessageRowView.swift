import SwiftUI

// MARK: - MessageRowView

/// One chat message: user bubble (right) or assistant block (left, markdown).
/// Assistant blocks carry the collapsible Thinking section, the streaming
/// caret, the error state and the tap-able stats line.
struct MessageRowView: View {
    let message: ChatMessage
    @State private var showStats = false

    var body: some View {
        switch message.role {
        case .user:
            userBubble
        case .assistant:
            assistantBlock
        case .system:
            systemNote
        }
    }

    // MARK: User

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 48)
            Text(message.content)
                .textSelection(.enabled)
                .padding(.horizontal, Spacing.sm + 2)
                .padding(.vertical, 10)
                .background(
                    Theme.accentGradient.opacity(0.85),
                    in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
                .foregroundStyle(.white)
        }
    }

    // MARK: Assistant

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
            if let errorMessage = message.state.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
            }
            statsLine
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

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
                    if let model = message.model {
                        Text("· \(model)")
                    }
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

    private var systemNote: some View {
        Text(message.content)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

// MARK: - ThinkingBlockView

/// Collapsible reasoning section: expanded while the model is thinking,
/// collapsed once the reply is finished (TASK.md M4).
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