import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ChatListView: View {
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @ObservedObject private var askNex = AskNexRequestStore.shared
    @State private var selected: UUID?
    @State private var search = ""
    @State private var renaming: Conversation?
    @State private var newTitle = ""
    @State private var preparedDraft: String?

    private var shown: [Conversation] {
        let all = chat.conversations.filter { !$0.messages.isEmpty }
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return all }
        return all.filter { item in
            item.title.localizedCaseInsensitiveContains(needle)
                || item.messages.contains { $0.content.localizedCaseInsensitiveContains(needle) }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selected) {
                ForEach(shown) { item in
                    row(item).tag(item.id)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if shown.isEmpty {
                    EmptyStateView(
                        systemImage: "bubble.left.and.text.bubble.right",
                        title: search.isEmpty ? "No chats yet" : "No match",
                        message: search.isEmpty
                            ? "Talk straight to the model on your laptop, also when Hermes is down."
                            : "No chat contains “\(search)”.",
                        actionTitle: search.isEmpty ? "New chat" : nil,
                        action: { selected = chat.newChat() })
                }
            }
            .searchable(text: $search, prompt: "Search chats")
            .navigationTitle("Chat")
            .modifier(RootToolbar())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { selected = chat.newChat() } label: {
                        Label("New chat", systemImage: "square.and.pencil")
                    }
                    .keyboardShortcut("n", modifiers: .command)
                }
            }
        } detail: {
            NavigationStack {
                if let selected, chat.conversation(selected) != nil {
                    ChatScreen(id: selected, preparedDraft: $preparedDraft).id(selected)
                } else {
                    EmptyStateView(systemImage: "bubble.left", title: "Pick a chat",
                                   message: "Or start a new one.",
                                   actionTitle: "New chat",
                                   action: { self.selected = chat.newChat() })
                        .frame(maxHeight: .infinity)
                        .nexCanvas()
                }
            }
        }
        .onChange(of: askNex.pending?.id, initial: true) { _, _ in takeShortcutRequest() }
        .alert("Rename chat", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Title", text: $newTitle)
                Button("Rename") {
                    if let renaming { chat.rename(renaming.id, to: newTitle) }
                }
                Button("Cancel", role: .cancel) {}
            }
    }

    private func row(_ item: Conversation) -> some View {
        HStack(spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if item.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel("Pinned")
                    }
                    Text(item.title).font(.body.weight(.medium)).lineLimit(1)
                }
                Text(item.lastMessage?.content.replacingOccurrences(of: "\n", with: " ") ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if chat.activeID == item.id {
                StateDot(state: "working")
            } else {
                Text(Format.ago(item.updatedAt.timeIntervalSince1970))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) { remove(item) }
        }
        .swipeActions(edge: .leading) {
            Button(item.pinned ? "Unpin" : "Pin") { chat.togglePin(item.id) }
                .tint(Theme.accent)
        }
        .contextMenu {
            Button(item.pinned ? "Unpin" : "Pin", systemImage: "pin") { chat.togglePin(item.id) }
            Button("Rename", systemImage: "pencil") {
                newTitle = item.title
                renaming = item
            }
            ShareLink(item: ChatStore.markdown(item))
            Button("Delete", systemImage: "trash", role: .destructive) { remove(item) }
        }
    }

    private func remove(_ item: Conversation) {
        if selected == item.id { selected = nil }
        chat.delete(item.id)
    }

    private func takeShortcutRequest() {
        guard let request = askNex.pending else { return }
        askNex.clear()
        let id = chat.newChat()
        selected = id
        preparedDraft = request.prompt
        guard request.sendNow else { return }
        Task {
            // Right after launch the link may still be coming up.
            for _ in 0..<20 where !connection.linkState.isConnected {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            if chat.send(request.prompt, in: id) {
                preparedDraft = nil
            } else {
                toaster.show("Not sent: the laptop can't be reached", failed: true)
            }
        }
    }
}

private struct ChatScreen: View {
    let id: UUID
    @Binding var preparedDraft: String?

    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var toaster: Toaster
    @State private var draft = ""
    @State private var files: [Attachment] = []
    @State private var picking = false
    @State private var atBottom = true
    @FocusState private var focused: Bool

    private var conversation: Conversation? { chat.conversation(id) }
    private var writing: Bool { chat.activeID == id }
    private var canSend: Bool {
        !(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty)
            && chat.activeID == nil && connection.linkState.isConnected
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spacing.lg) {
                    if let messages = conversation?.messages, !messages.isEmpty {
                        ForEach(messages) { message in
                            MessageView(message: message,
                                        speed: writing ? chat.liveSpeed : nil,
                                        onRegenerate: message.id == messages.last?.id && !writing
                                            ? { chat.regenerate(in: id) } : nil)
                        }
                    } else {
                        starters
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(Spacing.md)
                .frame(maxWidth: 780)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height
                    >= geometry.contentSize.height + geometry.contentInsets.bottom - 80
            } action: { _, value in
                atBottom = value
            }
            // Follow the reply only while the reader is at the end.
            .onChange(of: conversation?.messages.last?.content) { _, _ in
                if atBottom { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: conversation?.messages.count) { _, _ in
                withAnimation(Motion.standardSpring) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom && writing {
                    Button {
                        withAnimation(Motion.standardSpring) { proxy.scrollTo("end", anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .nexFloating(cornerRadius: 22)
                    .padding(Spacing.md)
                    .accessibilityLabel("Go to the end")
                }
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .nexCanvas()
        .navigationTitle(conversation?.title ?? "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Picker("Thinking: \(chat.thinking.label)", systemImage: "brain",
                       selection: $chat.thinking) {
                    ForEach(ThinkingLevel.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
                if let conversation, !conversation.messages.isEmpty {
                    ShareLink(item: ChatStore.markdown(conversation))
                }
            } label: {
                Label("Chat options", systemImage: "ellipsis")
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.text, .sourceCode, .json, .log],
                      allowsMultipleSelection: true, onCompletion: attach)
        .onChange(of: preparedDraft, initial: true) { _, text in
            guard let text else { return }
            draft = text
            preparedDraft = nil
        }
    }

    private var starters: some View {
        let ideas = ["Explain this error: ", "Write a PowerShell script that ",
                     "Summarize this file", "Help me decide between "]
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Ask your laptop").font(NexFont.hero)
                .padding(.bottom, Spacing.xs)
            ForEach(ideas, id: \.self) { idea in
                Button {
                    draft = idea
                    focused = true
                } label: {
                    Text(idea.trimmingCharacters(in: .whitespaces) + (idea.hasSuffix(" ") ? "…" : ""))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .nexCard(padding: 14)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, Spacing.xl)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if chat.reconnecting && writing {
                Label("Reconnecting. The laptop keeps writing.", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Spacing.sm)
            } else if !connection.linkState.isConnected {
                Label("Your laptop can't be reached", systemImage: "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
                    .padding(.horizontal, Spacing.sm)
            }
            if !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(files) { file in
                            Button { files.removeAll { $0.id == file.id } } label: {
                                Label(file.name, systemImage: "xmark")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 32)
                                    .background(Theme.raised, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(file.name)")
                        }
                    }
                    .padding(.horizontal, Spacing.xs)
                }
            }
            HStack(alignment: .bottom, spacing: Spacing.xs) {
                Button { picking = true } label: {
                    Image(systemName: "paperclip")
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Attach a text file")
                TextField("Message", text: $draft, axis: .vertical)
                    .font(.system(size: settings.chatTextSize.bodyFontSize))
                    .lineLimit(1...8)
                    .focused($focused)
                    .padding(.vertical, 9)
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        guard settings.sendWithReturn,
                              !press.modifiers.contains(.shift) else { return .ignored }
                        send()
                        return .handled
                    }
                if writing {
                    Button { chat.stop() } label: {
                        Image(systemName: "stop.fill").modifier(RoundIcon(tint: Theme.danger))
                    }
                    .accessibilityLabel("Stop")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up").modifier(RoundIcon(tint: Theme.accent))
                    }
                    .disabled(!canSend)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(6)
        .nexFloating()
        .frame(maxWidth: 780)
        .padding(.horizontal, Spacing.sm)
        .padding(.bottom, Spacing.xs)
    }

    private func send() {
        guard canSend, chat.send(draft, attachments: files, in: id) else { return }
        Haptics.send()
        draft = ""
        files = []
    }

    private func attach(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        for url in urls {
            do {
                files.append(try TextFile.read(url))
            } catch {
                toaster.show(error)
            }
        }
    }
}

/// Reads a file the user picked, with the permission iOS wants for it.
enum TextFile {
    static let limit = 400_000

    static func data(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    static func read(_ url: URL) throws -> Attachment {
        let data = try data(url)
        guard data.count <= limit, let text = String(data: data, encoding: .utf8) else {
            throw BridgeError.server(code: "file", message: data.count > limit
                ? "\(url.lastPathComponent) is too large (400 KB at most)"
                : "\(url.lastPathComponent) is not a text file")
        }
        return Attachment(id: UUID(), kind: .text, name: url.lastPathComponent, text: text)
    }
}

private struct MessageView: View {
    let message: ChatMessage
    let speed: Double?
    let onRegenerate: (() -> Void)?
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        if message.role == .user { question } else { answer }
    }

    private var question: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(message.attachments) { file in
                Label(file.name, systemImage: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !message.content.isEmpty {
                Text(message.content)
                    .font(.system(size: settings.chatTextSize.bodyFontSize))
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 44)
        .contextMenu { copyButton }
    }

    private var streaming: Bool { message.state == .streaming }

    private var answer: some View {
        // Some models write their thoughts into the text itself.
        let split = ThinkSplitter.split(message.content)
        let thoughts = [message.reasoning, split.reasoning.isEmpty ? nil : split.reasoning]
            .compactMap { $0 }.joined(separator: "\n\n")
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            if !thoughts.isEmpty {
                ThoughtsView(text: thoughts, live: streaming && split.content.isEmpty)
            }
            if !split.content.isEmpty {
                MarkdownView(blocks: MarkdownCache.blocks(for: message.id, content: split.content,
                                                          streaming: streaming),
                             streaming: streaming,
                             bodyFontSize: settings.chatTextSize.bodyFontSize,
                             codeFontSize: settings.codeFontSize)
            }
            if streaming {
                HStack(spacing: Spacing.xs) {
                    StreamingCaretView()
                    if let speed, speed > 0 {
                        Text(String(format: "%.0f tok/s", speed))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            if let error = message.state.errorMessage { Notice(level: "bad", text: error) }
            if message.state == .done && split.content.isEmpty {
                Notice(text: "The reply is empty. With thinking on, a low length limit can be used up before the answer starts.")
            }
            if !streaming {
                HStack(spacing: Spacing.md) {
                    if !split.content.isEmpty {
                        Button {
                            UIPasteboard.general.string = split.content
                            Haptics.success()
                        } label: { Image(systemName: "doc.on.doc").frame(width: 32, height: 44) }
                            .accessibilityLabel("Copy")
                    }
                    if let onRegenerate {
                        Button(action: onRegenerate) {
                            Image(systemName: "arrow.clockwise").frame(width: 32, height: 44)
                        }
                        .accessibilityLabel("Ask again")
                    }
                    if let stats = message.stats {
                        Text([stats.tokensPerS.map { String(format: "%.0f tok/s", $0) },
                              stats.completionTokens.map { "\($0) tokens" }]
                            .compactMap { $0 }.joined(separator: ", "))
                            .font(.caption)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { copyButton }
    }

    private var copyButton: some View {
        Button("Copy", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = message.content
        }
    }
}

private struct ThoughtsView: View {
    let text: String
    let live: Bool
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Button { withAnimation(Motion.snappy) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    if live { TypingDotsView(color: Theme.accent) }
                    Text(live ? "Thinking" : "Thoughts")
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, Spacing.sm)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Theme.cardStroke).frame(width: 2)
                    }
            }
        }
    }
}
