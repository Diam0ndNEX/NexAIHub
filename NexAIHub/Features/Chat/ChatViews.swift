import PDFKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ChatListView: View {
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var router: AppRouter
    @ObservedObject private var askNex = AskNexRequestStore.shared
    @State private var selected: UUID?
    @State private var search = ""
    @State private var renaming: Conversation?
    @State private var newTitle = ""
    @State private var preparedDraft: String?
    @SceneStorage("chat") private var savedChat = ""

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
        .task {
            // Another device may be writing: look again while this is open.
            while !Task.isCancelled {
                await chat.sync()
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
        .onAppear {
            if selected == nil, let id = UUID(uuidString: savedChat), chat.conversation(id) != nil {
                selected = id
            }
        }
        .onChange(of: selected) { _, id in savedChat = id?.uuidString ?? "" }
        .onChange(of: router.openChat, initial: true) { _, id in
            guard let id else { return }
            selected = id
            router.openChat = nil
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
                Text((item.lastMessage?.content.prefix(200) ?? "").replacingOccurrences(of: "\n", with: " "))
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
            Button("Duplicate", systemImage: "plus.square.on.square") {
                if let copy = chat.duplicate(item.id) { selected = copy }
            }
            ShareLink(item: ChatExport(chat: item), preview: SharePreview(item.title))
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

/// Written out only when it is really shared.
struct ChatExport: Transferable {
    let chat: Conversation

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation { ChatStore.markdown($0.chat) }
    }
}

struct ChatScreen: View {
    let id: UUID
    @Binding var preparedDraft: String?

    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var services: ServiceStore
    @StateObject private var opener = FileOpener()
    @StateObject private var speaker = ReadAloud()
    @State private var draft = ""
    @State private var files: [Attachment] = []
    @State private var uploading: [String] = []
    @State private var picking = false
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    /// The question that is being edited.
    @State private var editing: UUID?
    @State private var selecting: SelectedText?
    @State private var sheet: ChatSheet?
    /// Nil: "Find" is closed.
    @State private var query: String?
    @State private var match = 0
    @State private var atBottom = true
    @State private var openThoughts: Set<UUID> = []
    /// Goes up when a long reply is ready to be drawn.
    @State private var prepared = 0
    @FocusState private var focused: Bool

    private var conversation: Conversation? { chat.conversation(id) }
    private var writing: Bool { chat.activeID == id }
    private var unprepared: [ChatMessage] {
        (conversation?.messages ?? []).filter(ReplyCache.needsPreparing)
    }
    private var context: (used: Int, limit: Int)? {
        guard let conversation,
              let limit = services.services.compactMap({ $0.details?.maxContext }).first, limit > 0
        else { return nil }
        return (conversation.roughTokens(instructions: chat.instructions(for: id),
                                         tools: chat.makesFiles), limit)
    }
    private func rows(_ messages: [ChatMessage]) -> [ChatRow] {
        ChatRow.rows(for: messages, openThoughts: openThoughts,
                     shortenedAt: conversation?.summary?.through)
    }
    /// The rows that contain what is searched.
    private var matches: [String] {
        guard let query, query.count > 1, let messages = conversation?.messages else { return [] }
        return rows(messages).filter { $0.searchText.localizedStandardContains(query) }.map(\.id)
    }
    private var canSend: Bool {
        !(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty)
            && chat.activeID == nil && connection.linkState.isConnected && uploading.isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let messages = conversation?.messages, !messages.isEmpty, prepared >= 0 {
                        let found = matches
                        ForEach(rows(messages)) { row in
                            ChatRowView(row: row, chatID: id, speed: writing ? chat.liveSpeed : nil,
                                        idle: chat.activeID == nil,
                                        speaking: speaker.speaking == row.message.id,
                                        loading: opener.loading,
                                        act: { act($0, on: row.message) })
                                .padding(.top, row.starts ? Spacing.lg : Spacing.sm)
                                .background {
                                    if found.indices.contains(match), found[match] == row.id {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(Theme.accent.opacity(0.18))
                                            .padding(.horizontal, -6)
                                    }
                                }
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
            .onChange(of: conversation?.messages.last?.content.utf8.count) { _, _ in
                if atBottom { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: conversation?.messages.count) { _, _ in
                withAnimation(Motion.standardSpring) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .safeAreaInset(edge: .top) {
                if let text = query {
                    let found = matches
                    FindBar(query: Binding(get: { text }, set: { query = $0 }),
                            position: min(match, max(0, found.count - 1)), count: found.count,
                            onStep: { step in
                                guard !found.isEmpty else { return }
                                match = (match + step + found.count) % found.count
                                proxy.scrollTo(found[match], anchor: .center)
                            },
                            onClose: { query = nil })
                }
            }
            .onChange(of: query) { _, _ in
                // The newest match first.
                let found = matches
                match = max(0, found.count - 1)
                if let last = found.last { proxy.scrollTo(last, anchor: .center) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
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
        .task(id: unprepared.map(\.id)) {
            // Newest first: that is where the screen opens.
            for message in unprepared.reversed() {
                await ReplyCache.prepare(message)
                prepared += 1
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .nexCanvas()
        .environment(\.askAbout) { quote($0) }
        .navigationTitle(conversation?.title ?? "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Picker("Thinking: \(chat.thinking.label)", systemImage: "brain",
                       selection: $chat.thinking) {
                    ForEach(ThinkingLevel.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
                Toggle("Make files", systemImage: "doc.badge.plus", isOn: $chat.makesFiles)
                Button("Files in this chat", systemImage: "folder") { sheet = .files }
                Button("Instructions for this chat", systemImage: "text.quote") { sheet = .instructions }
                if let conversation, !conversation.messages.isEmpty {
                    Button("Context", systemImage: "chart.pie") { sheet = .context }
                    Button("Find in this chat", systemImage: "magnifyingglass") {
                        match = 0
                        query = ""
                    }
                    ShareLink(item: ChatExport(chat: conversation),
                              preview: SharePreview(conversation.title))
                }
            } label: {
                Label("Chat options", systemImage: "ellipsis")
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { attach(urls) }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: 8, matching: .images)
        .onChange(of: photos) { _, items in attach(items) }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraView { attach($0) }.ignoresSafeArea()
        }
        .dropDestination(for: URL.self) { urls, _ in
            attach(urls.filter(\.isFileURL))
            return true
        }
        .files(opener)
        .sheet(item: $selecting) { SelectTextView(text: $0.text).modifier(SheetLook()) }
        .sheet(item: $sheet) { which in
            switch which {
            case .files:
                ChatFilesView(chatID: id, title: conversation?.title ?? "Chat").modifier(SheetLook())
            case .instructions:
                InstructionsView(text: conversation?.systemPrompt ?? "") {
                    chat.setInstructions($0, for: id)
                }
                .modifier(SheetLook())
            case .context:
                ContextView(chatID: id, draft: draft).modifier(SheetLook())
            case .prompts:
                PromptsView { draft = draft.isEmpty ? $0 : draft + "\n" + $0 }.modifier(SheetLook())
            }
        }
        .onAppear { if draft.isEmpty { draft = chat.drafts[id] ?? "" } }
        .onDisappear {
            speaker.stop()
        }
        .onChange(of: draft) { _, text in
            if editing == nil { chat.drafts[id] = text.isEmpty ? nil : text }
        }
        .onChange(of: preparedDraft, initial: true) { _, text in
            guard let text else { return }
            draft = text
            preparedDraft = nil
        }
    }

    private func act(_ action: ChatRowView.Action, on message: ChatMessage) {
        switch action {
        case .thoughts:
            toggleThoughts(message.id)
        case .regenerate(let level):
            chat.regenerate(in: id, thinking: level)
        case .summary:
            selecting = SelectedText(text: conversation?.summary?.text ?? "")
        case .goOn:
            _ = chat.send("Continue exactly where you stopped.", in: id)
        case .select(let text):
            selecting = SelectedText(text: text)
        case .speak(let text):
            speaker.toggle(message.id, text: text)
        case .edit:
            editing = message.id
            draft = message.content
            files = message.attachments
            focused = true
        case .delete:
            chat.deleteMessage(message.id, in: id)
        case .open(let path, let purpose):
            opener.open(path, for: purpose, toaster: toaster) {
                try await connection.call { try await $0.downloadChatFile(chat: id, path: path) }
            }
        case .answer(let step, let answer, let done):
            Task {
                defer { done() }
                if answer != "deny" {
                    guard await BiometricGate.allow("Run this script on the laptop") else { return }
                }
                do {
                    try await chat.answer(step, of: message, in: id, answer)
                } catch {
                    toaster.show(error)
                }
            }
        }
    }

    /// "Ask about this": the selected words as a quote above the question.
    private func quote(_ text: String) {
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000)
            .split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }
        draft = lines.joined(separator: "\n") + "\n\n" + draft
        focused = true
    }

    private func toggleThoughts(_ message: UUID) {
        withAnimation(Motion.snappy) {
            if openThoughts.remove(message) == nil { openThoughts.insert(message) }
        }
    }

    private var starters: some View {
        let ideas = ["Make me an Excel sheet for ", "Build a small web page that ",
                     "Write a PowerShell script that ", "Explain this error: "]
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
            if let context, Double(context.used) > Double(context.limit) * 0.8 {
                Button { sheet = .context } label: {
                    Label("This chat is getting too long for the model. Tap to shorten it.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(Theme.warning)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Spacing.sm)
            }
            if editing != nil {
                HStack {
                    Label("Editing. Everything after this question is replaced.", systemImage: "pencil")
                    Spacer()
                    Button("Cancel") {
                        editing = nil
                        draft = ""
                        files = []
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Spacing.sm)
            }
            if !uploading.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Copying \(uploading.joined(separator: ", ")) to the laptop").lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Spacing.sm)
            }
            if !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(files) { file in
                            Button { detach(file) } label: {
                                if file.isPicture, let path = file.path {
                                    ChatPicture(chatID: id, path: path, side: 64)
                                        .overlay(alignment: .topTrailing) {
                                            Image(systemName: "xmark.circle.fill")
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, .black.opacity(0.7))
                                                .padding(3)
                                        }
                                } else {
                                    Label(file.name, systemImage: "xmark")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .frame(minHeight: 32)
                                        .background(Theme.raised, in: Capsule())
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(file.name)")
                        }
                    }
                    .padding(.horizontal, Spacing.xs)
                }
            }
            HStack(alignment: .bottom, spacing: Spacing.xs) {
                Menu {
                    Button("Files", systemImage: "folder") { picking = true }
                    Button("Photos", systemImage: "photo") { pickingPhotos = true }
                    if CameraView.isAvailable {
                        Button("Take a photo", systemImage: "camera") { takingPhoto = true }
                    }
                    if UIPasteboard.general.hasImages {
                        Button("Paste picture", systemImage: "doc.on.clipboard") {
                            if let image = UIPasteboard.general.image { attach(image) }
                        }
                    }
                    Button("Saved prompts", systemImage: "text.book.closed") { sheet = .prompts }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Add files or a saved prompt")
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
                if let context, conversation?.messages.isEmpty == false {
                    Button { sheet = .context } label: {
                        ContextRing(used: context.used, limit: context.limit)
                    }
                    .buttonStyle(.plain)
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
        guard canSend, chat.send(draft, attachments: files, replacing: editing, in: id) else { return }
        Haptics.send()
        draft = ""
        files = []
        editing = nil
        chat.drafts[id] = nil
    }

    private func attach(_ urls: [URL]) {
        for url in urls {
            Task {
                await upload(url.lastPathComponent) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let type = UTType(filenameExtension: url.pathExtension)
                    if let type, type.conforms(to: .image), !type.conforms(to: .svg) {
                        return try await chat.uploadPicture(try Data(contentsOf: url),
                                                            named: url.lastPathComponent, to: id)
                    }
                    guard chat.makesFiles else { return try TextFile.read(url) }
                    var saved = try await chat.upload(url, named: url.lastPathComponent, to: id)
                    // The phone reads PDFs best.
                    if saved.text == nil, url.pathExtension.lowercased() == "pdf",
                       let text = PDFDocument(url: url)?.string, !text.isEmpty {
                        saved.text = String(text.prefix(TextFile.limit))
                        saved.kind = .text
                    }
                    return saved
                }
            }
        }
    }

    private func attach(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        photos = []
        for item in items {
            Task {
                await upload("photo.jpg") {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw BridgeError.server(code: "file", message: "The photo could not be read.")
                    }
                    return try await chat.uploadPicture(data, named: "photo.jpg", to: id)
                }
            }
        }
    }

    private func attach(_ image: UIImage) {
        Task {
            await upload("photo.jpg") {
                guard let data = PictureStore.prepare(image) else {
                    throw BridgeError.server(code: "file", message: "The photo could not be read.")
                }
                return try await chat.uploadPicture(data, named: "photo.jpg", to: id)
            }
        }
    }

    private func upload(_ name: String, _ work: () async throws -> Attachment) async {
        uploading.append(name)
        defer { if let index = uploading.firstIndex(of: name) { uploading.remove(at: index) } }
        do {
            files.append(try await work())
        } catch {
            toaster.show(error)
        }
    }

    /// Files of a question that is only being edited stay on the laptop.
    private func detach(_ file: Attachment) {
        files.removeAll { $0.id == file.id }
        guard editing == nil, let path = file.path else { return }
        Task { try? await connection.call { try await $0.deleteChatFile(chat: id, path: path) } }
    }
}

private struct SelectedText: Identifiable {
    let id = UUID()
    let text: String
}

private enum ChatSheet: String, Identifiable {
    case files, instructions, prompts, context
    var id: String { rawValue }
}

private struct InstructionsView: View {
    @State var text: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("For example: answer in German, short sentences", text: $text, axis: .vertical)
                        .lineLimit(5...16)
                } footer: {
                    Text("Only for this chat, instead of the general instructions in Settings. Leave it empty to use those.")
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Instructions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(text)
                        dismiss()
                    }
                }
            }
        }
    }
}

/// Prompts to use again. They are the same on every device.
private struct PromptsView: View {
    let onUse: (String) -> Void
    @EnvironmentObject private var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SavedPrompt?

    var body: some View {
        NavigationStack {
            List {
                ForEach(chat.prompts) { prompt in
                    Button {
                        onUse(prompt.text)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(prompt.title).foregroundStyle(Color.primary)
                            Text(prompt.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            chat.prompts.removeAll { $0.id == prompt.id }
                        }
                        Button("Edit") { draft = prompt }.tint(Theme.accent)
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if chat.prompts.isEmpty {
                    EmptyStateView(systemImage: "text.book.closed", title: "No saved prompts",
                                   message: "Save what you ask often and use it with two taps.",
                                   actionTitle: "New prompt",
                                   action: { draft = SavedPrompt(title: "", text: "") })
                }
            }
            .navigationTitle("Saved prompts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { draft = SavedPrompt(title: "", text: "") } label: {
                        Label("New prompt", systemImage: "plus")
                    }
                }
            }
            .sheet(item: $draft) { prompt in
                PromptEditor(prompt: prompt) { saved in
                    if let index = chat.prompts.firstIndex(where: { $0.id == saved.id }) {
                        chat.prompts[index] = saved
                    } else {
                        chat.prompts.append(saved)
                    }
                }
                .modifier(SheetLook())
            }
        }
    }
}

private struct PromptEditor: View {
    @State var prompt: SavedPrompt
    let onSave: (SavedPrompt) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Group {
                    TextField("Name", text: $prompt.title)
                    TextField("Prompt", text: $prompt.text, axis: .vertical).lineLimit(6...16)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Prompt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if prompt.title.trimmingCharacters(in: .whitespaces).isEmpty {
                            prompt.title = ChatStore.title(for: prompt.text)
                        }
                        onSave(prompt)
                        dismiss()
                    }
                    .disabled(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Reads a file the user picked, with the permission iOS wants for it.
enum TextFile {
    static let limit = 400_000

    /// Only the text, read on this device. Nothing is copied to the laptop.
    static func read(_ url: URL) throws -> Attachment {
        let name = url.lastPathComponent
        let text = url.pathExtension.lowercased() == "pdf"
            ? PDFDocument(url: url)?.string : String(data: try Data(contentsOf: url), encoding: .utf8)
        guard let text, !text.isEmpty else {
            throw BridgeError.server(code: "file", message:
                "\(name) has no plain text. Switch on Make files in the menu to attach it.")
        }
        return Attachment(id: UUID(), kind: .text, name: name, text: String(text.prefix(limit)))
    }

    static func data(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }
}

private struct ChatRowView: View {
    let row: ChatRow
    let chatID: UUID
    let speed: Double?
    /// Nothing is being written, so questions can be asked again.
    let idle: Bool
    let speaking: Bool
    /// The file that is on its way.
    let loading: String?
    let act: (Action) -> Void

    enum Action {
        case thoughts, goOn, edit, delete, summary
        case regenerate(ThinkingLevel?)
        case select(String), speak(String)
        case open(String, FileOpener.Purpose)
        case answer(ChatStep, String, done: () -> Void)
    }

    @EnvironmentObject private var settings: SettingsStore

    private var message: ChatMessage { row.message }

    var body: some View {
        switch row.kind {
        case .question:
            question
        case .thoughtsHeader(let open, let live):
            thoughtsHeader(open: open, live: live)
        case .thoughts(let text):
            SelectableText(text: NativeText.plain(text, size: 13, color: .secondaryLabel))
                .padding(.leading, Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.cardStroke).frame(width: 2)
                }
        case .block(let block, let streaming):
            MarkdownView(blocks: [block], streaming: streaming,
                         bodyFontSize: settings.chatTextSize.bodyFontSize,
                         codeFontSize: settings.codeFontSize)
        case .step(let step):
            if step.isFile {
                FileCard(step: step, busy: loading == step.path) { act(.open(step.path ?? "", $0)) }
            } else if step.state == "waiting" {
                ApprovalCard(step: step) { answer in
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        act(.answer(step, answer) { done.resume() })
                    }
                }
            } else {
                ToolLine(step: step)
            }
        case .shortened:
            Button { act(.summary) } label: {
                Label("The model only knows a summary of everything above", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .overlay(alignment: .bottom) { Divider() }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the summary")
        case .preparing:
            ProgressView().frame(maxWidth: .infinity, minHeight: 80)
        case .footer(let content, let last):
            footer(content: content, last: last)
        }
    }

    private var question: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(message.attachments.filter(\.isPicture)) { file in
                Button { act(.open(file.path ?? file.name, .look)) } label: {
                    ChatPicture(chatID: chatID, path: file.path ?? file.name,
                                side: message.attachments.count > 1 ? 130 : 220)
                }
                .buttonStyle(.plain)
            }
            ForEach(message.attachments.filter { !$0.isPicture }) { file in
                Label(file.name, systemImage: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !message.content.isEmpty {
                Text(message.content)
                    .font(.system(size: settings.chatTextSize.bodyFontSize))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .contextMenu {
                        Button("Copy", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = message.content
                        }
                        Button("Select text", systemImage: "selection.pin.in.out") {
                            act(.select(message.content))
                        }
                        if idle {
                            Button("Edit and ask again", systemImage: "pencil") { act(.edit) }
                            Button("Delete", systemImage: "trash", role: .destructive) { act(.delete) }
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 44)
    }

    private func thoughtsHeader(open: Bool, live: Bool) -> some View {
        Button { act(.thoughts) } label: {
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
    }

    private func details(_ stats: GenerationStats) -> [String] {
        [stats.completionTokens.map { "Written: \($0.formatted()) tokens" },
         stats.promptTokens.map { "Read: \($0.formatted()) tokens" },
         stats.tokensPerS.map { String(format: "Speed: %.1f tokens per second", $0) },
         stats.ttftMs.map { String(format: "First word after %.1f s", Double($0) / 1000) },
         stats.totalMs.map { String(format: "Finished after %.1f s", Double($0) / 1000) }]
            .compactMap { $0 }
    }

    private func footer(content: String, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            if message.state == .streaming {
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
            if message.state == .done && content.isEmpty && (message.steps ?? []).isEmpty {
                Notice(text: "The reply is empty. With thinking on, a low length limit can be used up before the answer starts.")
            }
            if message.cutOff == true && message.state == .done {
                HStack {
                    Notice(text: "The length limit ended this reply.")
                    if last && idle {
                        Button("Continue") { act(.goOn) }.font(.subheadline.weight(.semibold))
                    }
                }
            }
            if message.state != .streaming {
                HStack(spacing: Spacing.sm) {
                    if !content.isEmpty {
                        Button {
                            UIPasteboard.general.string = content
                            Haptics.success()
                        } label: { Image(systemName: "doc.on.doc").frame(width: 32, height: 44) }
                            .accessibilityLabel("Copy the whole reply")
                        Button { act(.select(content)) } label: {
                            Image(systemName: "selection.pin.in.out").frame(width: 32, height: 44)
                        }
                        .accessibilityLabel("Select text")
                        Button { act(.speak(content)) } label: {
                            Image(systemName: speaking ? "stop.circle" : "speaker.wave.2")
                                .frame(width: 32, height: 44)
                        }
                        .accessibilityLabel(speaking ? "Stop reading" : "Read aloud")
                    }
                    if last && idle {
                        Menu {
                            Section("Ask again, thinking") {
                                ForEach(ThinkingLevel.allCases) { level in
                                    Button(level.label) { act(.regenerate(level)) }
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise").frame(width: 32, height: 44)
                        } primaryAction: {
                            act(.regenerate(nil))
                        }
                        .accessibilityLabel("Ask again. Hold to choose how much it thinks.")
                    }
                    if let stats = message.stats {
                        Menu {
                            Section("About this reply") {
                                ForEach(details(stats), id: \.self) { Text($0) }
                            }
                        } label: {
                            Text([stats.tokensPerS.map { String(format: "%.0f tok/s", $0) },
                                  stats.completionTokens.map { "\($0) tokens" }]
                                .compactMap { $0 }.joined(separator: ", "))
                                .font(.caption)
                                .frame(minHeight: 44)
                        }
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
