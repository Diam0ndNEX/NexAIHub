import SwiftUI

/// How full the model's memory is, as a small ring next to the text field.
struct ContextRing: View {
    let used: Int
    let limit: Int

    private var share: Double { min(1, Double(used) / Double(max(limit, 1))) }
    private var tint: Color { share > 0.9 ? Theme.danger : share > 0.75 ? Theme.warning : Theme.accent }

    var body: some View {
        ZStack {
            Circle().stroke(Theme.raised, lineWidth: 3.5)
            Circle()
                .trim(from: 0, to: max(0.02, share))
                .stroke(tint, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 21, height: 21)
        .frame(width: 36, height: 40)
        .contentShape(Rectangle())
        .accessibilityLabel("Context")
        .accessibilityValue("\(Int(share * 100)) percent used")
    }
}

/// What takes how much of the model's memory, and what to do about it.
struct ContextView: View {
    let chatID: UUID
    let draft: String
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var pieces: [ContextPiece] = []
    @State private var count: ChatCountResponse?
    @State private var error: String?
    @State private var showSummary = false

    private struct Slice: Identifiable {
        var id: String
        var title: String
        var tokens: Int
        var color: Color
    }

    private struct Big: Identifiable {
        var id: UUID
        var title: String
        var tokens: Int
    }

    private var conversation: Conversation? { chat.conversation(chatID) }
    private var limit: Int? {
        services.services.compactMap { $0.details?.maxContext }.first ?? count?.limit
    }

    private var slices: [Slice] {
        guard let count else { return [] }
        let colors: [ContextPiece.Part: Color] = [
            .instructions: Color(dark: 0x5CC8FF, light: 0x0369A1),
            .summary: Color(dark: 0x8FD46A, light: 0x3F7A1E),
            .questions: Color(dark: 0xF5B84B, light: 0x8F5A06),
            .files: Color(dark: 0xA99BFF, light: 0x5B45D6),
            .pictures: Color(dark: 0x7FE0E8, light: 0x0B6E78),
            .replies: Color(dark: 0xFF7A3D, light: 0xC2410C),
            .draft: Color(dark: 0xFF9DB5, light: 0xB0305A)]
        var result: [Slice] = []
        if count.tools > 0 {
            result.append(Slice(id: "tools", title: "File tools", tokens: count.tools,
                                color: Color(dark: 0x5BD6A0, light: 0x0F7B52)))
        }
        for part in ContextPiece.Part.allCases {
            let tokens = zip(pieces, count.counts).filter { $0.0.part == part }.reduce(0) { $0 + $1.1 }
            if tokens > 0 {
                result.append(Slice(id: part.id, title: part.title, tokens: tokens,
                                    color: colors[part] ?? Theme.accent))
            }
        }
        return result
    }

    private var used: Int { slices.reduce(0) { $0 + $1.tokens } }

    /// Messages with their files, biggest first.
    private var biggest: [Big] {
        guard let count, let conversation else { return [] }
        var sizes: [UUID: Int] = [:]
        for (piece, tokens) in zip(pieces, count.counts) {
            if let message = piece.message { sizes[message, default: 0] += tokens }
        }
        return conversation.messages.compactMap { message in
            guard let tokens = sizes[message.id], tokens > 200 else { return nil }
            let text = message.content.prefix(80).replacingOccurrences(of: "\n", with: " ")
            let name = text.isEmpty ? message.attachments.first?.name ?? "Files" : text
            return Big(id: message.id, title: (message.role == .user ? "You: " : "Model: ") + name,
                       tokens: tokens)
        }
        .sorted { $0.tokens > $1.tokens }.prefix(5).map { $0 }
    }

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                if count != nil {
                    Section { overview } footer: {
                        Text(count?.exact == true
                             ? "Counted by the model. Thoughts are not kept for the next question."
                             : "Estimated, because the model isn't running. Thoughts are not kept for the next question.")
                    }
                    .listRowBackground(Theme.surface)
                    Section { shortenRow } footer: {
                        Text("The model sums up everything except the last two questions. You still see all messages, and you can undo it.")
                    }
                    .listRowBackground(Theme.surface)
                    if !biggest.isEmpty {
                        Section("Takes the most") {
                            ForEach(biggest) { item in
                                LabeledContent {
                                    Text(item.tokens.formatted()).monospacedDigit()
                                } label: {
                                    Text(item.title).lineLimit(2)
                                }
                                .swipeActions {
                                    Button("Delete", role: .destructive) {
                                        chat.deleteMessage(item.id, in: chatID)
                                        Task { await load() }
                                    }
                                }
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay { if count == nil && error == nil { ProgressView("Counting") } }
            .navigationTitle("Context")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .sheet(isPresented: $showSummary) {
                SelectTextView(text: conversation?.summary?.text ?? "").modifier(SheetLook())
            }
            .task { await load() }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .firstTextBaseline) {
                Text(Format.count(used)).font(NexFont.hero)
                if let limit { Text("of \(Format.count(limit)) tokens").foregroundStyle(.secondary) }
                Spacer()
                if let limit, limit > 0 {
                    Text("\(Int((Double(used) / Double(limit) * 100).rounded())) %").font(NexFont.number)
                }
            }
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(slices) { slice in
                        slice.color.frame(width: max(3, geometry.size.width * Double(slice.tokens)
                                                     / Double(max(limit ?? used, used, 1))))
                    }
                    Spacer(minLength: 0)
                }
                .background(Theme.raised)
                .clipShape(Capsule())
            }
            .frame(height: 14)
            .accessibilityHidden(true)
            VStack(spacing: 10) {
                ForEach(slices) { slice in
                    line(slice.color, slice.title, slice.tokens)
                }
                if let limit { line(Theme.raised, "Free", max(0, limit - used)) }
            }
        }
        .padding(.vertical, Spacing.xs)
    }

    private func line(_ color: Color, _ title: String, _ tokens: Int) -> some View {
        HStack(spacing: Spacing.xs) {
            Circle().fill(color).frame(width: 10, height: 10)
                .overlay { Circle().strokeBorder(Theme.cardStroke, lineWidth: 1) }
            Text(title)
            Spacer()
            Text(tokens.formatted()).foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var shortenRow: some View {
        if chat.shortening == chatID {
            HStack(spacing: Spacing.sm) {
                ProgressView()
                Text("The model is summing up")
            }
        } else {
            Button("Shorten this chat") {
                Task {
                    do {
                        try await chat.shorten(chatID)
                        await load()
                    } catch {
                        toaster.show(error)
                    }
                }
            }
            .disabled(chat.activeID != nil || chat.shortening != nil
                      || conversation?.shortenThrough == nil)
        }
        if conversation?.summary != nil {
            Button("Show the summary") { showSummary = true }
            Button("Undo, give the model everything again") {
                chat.undoShorten(chatID)
                Task { await load() }
            }
        }
    }

    private func load() async {
        do {
            let result = try await chat.countContext(of: chatID, draft: draft)
            pieces = result.pieces
            count = result.count
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// Search in the open chat, above the messages.
struct FindBar: View {
    @Binding var query: String
    let position: Int
    let count: Int
    let onStep: (Int) -> Void
    let onClose: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in this chat", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .onSubmit { onStep(1) }
            if !query.isEmpty {
                Text(count == 0 ? "0" : "\(position + 1)/\(count)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Group {
                Button { onStep(-1) } label: { Image(systemName: "chevron.up").frame(width: 36, height: 44) }
                    .accessibilityLabel("Previous")
                Button { onStep(1) } label: { Image(systemName: "chevron.down").frame(width: 36, height: 44) }
                    .accessibilityLabel("Next")
            }
            .disabled(count == 0)
            Button("Done", action: onClose).fontWeight(.semibold)
        }
        .padding(.horizontal, Spacing.sm)
        .nexFloating(cornerRadius: 18)
        .padding(.horizontal, Spacing.sm)
        .onAppear { focused = true }
    }
}
