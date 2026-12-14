import SwiftUI

// MARK: - ContextMeter (pure logic, unit tested)

/// Estimates how full the model context is. Pure functions only; the view
/// layer (ContextMeterBanner / ContextMeterRow) renders the results.
enum ContextMeter {
    /// Fixed token cost charged per image attachment.
    static let imageTokenCost = 64
    /// Show the trim banner at this fraction of the context limit.
    static let trimThreshold = 0.85
    /// Color change point for the meter (DESIGN.md "Chat": 70% / 85%).
    static let warnThreshold = 0.70

    /// Rough prompt-size estimate: chars/4 per message + system prompt +
    /// fixed cost per image attachment.
    static func estimatedTokens(conversation: Conversation) -> Int {
        estimate(messages: conversation.messages,
                 systemPrompt: effectiveSystemPrompt(conversation))
    }

    static func estimate(messages: [ChatMessage], systemPrompt: String?) -> Int {
        var total = 0
        if let systemPrompt, !systemPrompt.isEmpty {
            total += max(1, systemPrompt.count / 4)
        }
        for message in messages {
            total += message.content.count / 4
            if let reasoning = message.reasoning, !reasoning.isEmpty {
                total += reasoning.count / 4
            }
            for attachment in message.attachments {
                switch attachment.kind {
                case .image:
                    total += imageTokenCost
                case .text:
                    total += (attachment.text?.count ?? 0) / 4
                }
            }
        }
        return total
    }

    /// Context limit for the effective model: `loadedContext` when the model
    /// is loaded, else `maxContext`; nil when unknown (meter stays hidden).
    static func contextLimit(models: [ModelInfo], modelKey: String?) -> Int? {
        guard let key = modelKey,
              let model = models.first(where: { $0.key == key }) else { return nil }
        if model.loaded == true {
            return model.loadedContext ?? model.maxContext
        }
        return model.maxContext
    }

    /// Estimated/limit as 0...1, nil when the limit is unknown or zero.
    static func fraction(estimated: Int, limit: Int?) -> Double? {
        guard let limit, limit > 0 else { return nil }
        return Double(estimated) / Double(limit)
    }

    /// True when the trim banner should show.
    static func overThreshold(_ fraction: Double?) -> Bool {
        (fraction ?? 0) >= trimThreshold
    }

    /// Drops oldest messages until the estimate is <= 85% of the limit,
    /// always keeping at least the last exchange (the last user message and
    /// everything after it). Returns the new message list.
    static func trimmed(conversation: Conversation, limit: Int) -> [ChatMessage] {
        let threshold = Int(Double(limit) * trimThreshold)
        let system = effectiveSystemPrompt(conversation)
        let messages = conversation.messages
        // Floor: never drop past the start of the last exchange.
        let floorIndex = messages.lastIndex(where: { $0.role == .user }) ?? messages.count
        var start = 0
        while start < floorIndex,
              estimate(messages: Array(messages[start...]), systemPrompt: system) > threshold {
            start += 1
            while start < floorIndex, messages[start].role != .user { start += 1 }
        }
        return Array(messages[start...])
    }

    /// The system prompt in effect: per-chat override wins over the preset.
    static func effectiveSystemPrompt(_ conversation: Conversation) -> String? {
        conversation.systemPrompt ?? PresetLibrary.resolve(conversation).systemPrompt
    }

    /// Prompt for "New chat with summary": the model writes the summary of
    /// the transcript (no local heuristic - PROGRESS.md decision).
    static func summaryRequest(from conversation: Conversation,
                               maxChars: Int = 6000) -> String {
        let lines = conversation.messages.compactMap { message -> String? in
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let role = message.role == .user ? "User" : "Assistant"
            return "\(role): \(text)"
        }
        let transcript = lines.joined(separator: "\n\n")
        let clipped = transcript.count > maxChars
            ? "..." + transcript.suffix(maxChars)
            : transcript
        return """
        Summarize this conversation in a few short paragraphs so a new chat \
        can continue where it left off. Keep key decisions, code and open \
        questions.

        \(clipped)
        """
    }
}

// MARK: - ContextMeterBanner

/// Shown above the composer once the context is >= 85% full: thin meter,
/// "Trim oldest" and "New chat with summary" actions.
struct ContextMeterBanner: View {
    let fraction: Double
    let onTrim: () -> Void
    let onNewChatWithSummary: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                Text("Context is \(Int((fraction * 100).rounded()))% full.")
                    .font(.caption)
                Spacer()
            }
            .foregroundStyle(Theme.warning)
            ProgressView(value: min(fraction, 1))
                .tint(Theme.danger)
                .accessibilityLabel("Context \(Int((fraction * 100).rounded())) percent full")
            HStack(spacing: Spacing.sm) {
                Button("Trim oldest", action: onTrim)
                    .font(.caption.weight(.semibold))
                Button("New chat with summary", action: onNewChatWithSummary)
                    .font(.caption.weight(.semibold))
                Spacer()
            }
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, 4)
    }
}

// MARK: - ContextMeterRow

/// Compact meter row for the chat settings sheet.
struct ContextMeterRow: View {
    let estimated: Int
    let limit: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let limit, limit > 0 {
                let fraction = Double(estimated) / Double(limit)
                HStack {
                    Text("~\(estimated.formatted()) of \(limit.formatted()) tokens")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((min(fraction, 1) * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(meterColor(fraction))
                }
                ProgressView(value: min(fraction, 1))
                    .tint(meterColor(fraction))
            } else {
                Text("~\(estimated.formatted()) tokens (context length unknown)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func meterColor(_ fraction: Double) -> Color {
        if fraction >= ContextMeter.trimThreshold { return Theme.danger }
        if fraction >= ContextMeter.warnThreshold { return Theme.warning }
        return Theme.success
    }
}