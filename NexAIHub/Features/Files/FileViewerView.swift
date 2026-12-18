import SwiftUI

// MARK: - FileViewerView

/// Code viewer / editor for one file (M7, TASK.md): line numbers, syntax
/// highlighting via `SyntaxHighlighter`, font-size controls, edit & save with
/// the `expected_modified` conflict check, plus cross-tab actions:
/// "Ask about this file" (new chat via AppRouter) and "Attach to chat"
/// (staged attachment queue in ChatController).
struct FileViewerView: View {
    let entry: FileEntry

    @EnvironmentObject private var fileStore: FileStore
    @EnvironmentObject private var chatController: ChatController
    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var modelStore: ModelStore
    @EnvironmentObject private var router: AppRouter

    @State private var isEditing = false
    @State private var isSaving = false
    @State private var saveFailed = false
    @State private var showConflict = false
    @State private var showDiff = false
    @State private var showGitDiff = false
    @State private var gitDiffText = ""
    @State private var gitDiffLoading = false
    @State private var codeFontSize: CGFloat = FileViewerFont.defaultSize
    @State private var showShareSheet = false

    private var language: String? {
        fileStore.fileLanguage ?? FileLanguage.name(for: entry.name)
    }

    /// Editor text lives in the FileStore buffer (M16 A1) so the code
    /// tree can mark unsaved files and switching files keeps each
    /// file's edits. Falls back to the disk content when untouched.
    private var bufferKey: String { fileStore.bufferKey(for: entry) }

    private var draft: Binding<String> {
        Binding(
            get: { fileStore.buffers[bufferKey] ?? fileStore.fileContent },
            set: { fileStore.setBuffer($0, key: bufferKey) })
    }

    private var draftText: String { draft.wrappedValue }

    var body: some View {
        Group {
            if fileStore.isLoadingFile {
                ProgressView("Opening \(entry.name)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let readError = fileStore.readError,
                      fileStore.fileContent.isEmpty {
                viewerError(readError)
            } else {
                viewerBody
            }
        }
        .navigationTitle(entry.name)
        .navigationBarTitleDisplayMode(.inline)
        .background(AppBackground())
        .toolbar { viewerToolbar }
        .sheet(isPresented: $showShareSheet) { FileShareView(entry: entry) }
        .confirmationDialog("Save changes?", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The file changed on disk since it was opened. "
                + "Reopen it to get the newest version.")
        }
        // M16 A2: 409 conflict prompt - the file was saved elsewhere
        // while editing. Edits stay in the buffer either way.
        .confirmationDialog("File changed on disk", isPresented: $showConflict) {
            Button("View changes") { showDiff = true }
            Button("Reload from disk") { reloadFromDisk() }
            Button("Save anyway") { Task { await forceSave() } }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text("This file was saved somewhere else since you opened it. "
                + "Reload to discard your edits, or overwrite the file.")
        }
        .sheet(isPresented: $showDiff) {
            FileDiffSheet(oldContent: fileStore.fileContent,
                          newContent: draftText,
                          language: language,
                          fontSize: codeFontSize)
        }
        .sheet(isPresented: $showGitDiff) {
            GitDiffSheet(path: entry.name,
                         diffText: gitDiffText,
                         language: language,
                         fontSize: codeFontSize)
        }
    }

    // MARK: - Body

    private var viewerBody: some View {
        VStack(spacing: 0) {
            if fileStore.fileTruncated {
                truncatedBanner
            }
            if isEditing {
                editorPane
            } else {
                readPane
            }
        }
    }

    private var readPane: some View {
        CodeLinesView(lines: CodeLines.split(fileStore.fileContent),
                      language: language,
                      fontSize: codeFontSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var editorPane: some View {
        TextEditor(text: draft)
            .font(Type.code(size: codeFontSize))
            .scrollContentBackground(.hidden)
            .padding(.horizontal, Spacing.xs)
            .autocorrectionDisabled(true)
            .textInputAutocapitalization(.never)
            .background(
                Color(hex: 0x171226)
                    .opacity(Color.isDarkEnvironment ? 1 : 0.06))
            .disabled(isSaving)
    }

    private var truncatedBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "scissors")
                .font(.caption)
            Text("File is too large - only the first part was loaded.")
                .font(.caption)
            Spacer()
        }
        .foregroundStyle(Theme.warning)
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(Theme.warning.opacity(0.08))
    }

    private func viewerError(_ message: String) -> some View {
        EmptyStateView(systemImage: "doc.badge.exclamationmark",
                       title: "Can't preview this file",
                       message: message,
                       actionTitle: "Retry",
                       action: { Task { await fileStore.readFile() } })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            // Reading: font size. Editing: preview + save.
            if isEditing {
                Button {
                    Haptics.tap()
                    showDiff = true
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .accessibilityLabel("Show changes")
                Button {
                    Haptics.tap()
                    isEditing = false
                    // Preview discards edits (same behaviour as before A1).
                    fileStore.setBuffer(fileStore.fileContent, key: bufferKey)
                } label: {
                    Image(systemName: "eye")
                }
                .accessibilityLabel("Preview")
                Button {
                    Haptics.tap()
                    Task { await save() }
                } label: {
                    if isSaving {
                        ProgressView()
                    } else {
                        Image(systemName: "square.and.arrow.down")
                    }
                }
                .disabled(isSaving)
                .accessibilityLabel("Save")
                .keyboardShortcut("s", modifiers: .command)
            } else {
                Button {
                    Haptics.selection()
                    changeFontSize(by: -1)
                } label: {
                    Image(systemName: "textformat.size.smaller")
                }
                .disabled(codeFontSize <= FileViewerFont.min)
                .accessibilityLabel("Smaller code")
                Button {
                    Haptics.selection()
                    changeFontSize(by: 1)
                } label: {
                    Image(systemName: "textformat.size.larger")
                }
                .disabled(codeFontSize >= FileViewerFont.max)
                .accessibilityLabel("Larger code")
            }
        }
        ToolbarItemGroup(placement: .automatic) {
            // Diff vs HEAD (M16 A3): only in code mode, where the git
            // routes make sense.
            if fileStore.codeMode {
                Button {
                    Haptics.tap()
                    Task { await showGitDiffNow() }
                } label: {
                    if gitDiffLoading {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.left.arrow.right.square")
                    }
                }
                .disabled(gitDiffLoading)
                .accessibilityLabel("Diff vs HEAD")
            }
            if !isEditing, !fileStore.fileTruncated {
                Button {
                    Haptics.tap()
                    isEditing = true
                    // Seed the buffer from disk the first time; an
                    // existing buffer keeps earlier unsaved edits (A1).
                    if fileStore.buffers[bufferKey] == nil {
                        fileStore.setBuffer(fileStore.fileContent,
                                            key: bufferKey)
                    }
                } label: {
                    Image(systemName: "pencil")
                }
                .disabled(!canEdit)
                .accessibilityLabel("Edit file")
            }
            Menu {
                Button {
                    askAboutThisFile()
                } label: {
                    Label("Ask about this file", systemImage: "sparkles")
                }
                Button {
                    attachToChat()
                } label: {
                    Label("Attach to chat", systemImage: "paperclip")
                }
                Divider()
                Button {
                    Haptics.tap()
                    showShareSheet = true
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("File actions")
        }
    }

    private var canEdit: Bool {
        // Truncated reads would silently cut the file on save.
        !fileStore.fileTruncated
    }

    // MARK: - Actions

    private func changeFontSize(by step: Int) {
        codeFontSize = (codeFontSize + CGFloat(step) * 2)
            .clamped(to: FileViewerFont.min...FileViewerFont.max)
    }

    private func save() async {
        isSaving = true
        let result = await fileStore.write(draftText,
                                           expectedModified: fileStore.fileModified)
        isSaving = false
        switch result {
        case .saved:
            Haptics.success()
        case .conflict:
            Haptics.error()
            showConflict = true
        case .failed:
            Haptics.error()
            saveFailed = true
        }
    }

    /// Overwrites the file ignoring the conflict check (A2 prompt).
    private func forceSave() async {
        isSaving = true
        let result = await fileStore.write(draftText,
                                           expectedModified: fileStore.fileModified,
                                           force: true)
        isSaving = false
        switch result {
        case .saved:
            Haptics.success()
        case .conflict:
            Haptics.error()
            showConflict = true
        case .failed:
            Haptics.error()
            saveFailed = true
        }
    }

    /// Conflict prompt "Reload from disk": drops the buffer and reads
    /// the newest version from the bridge.
    private func reloadFromDisk() {
        Haptics.tap()
        fileStore.discardBuffer(for: entry)
        Task { await fileStore.readFile() }
    }

    /// "Diff vs HEAD": fetches the file's unified diff against the last
    /// commit and opens the sheet (empty diff -> "No changes vs HEAD").
    private func showGitDiffNow() async {
        gitDiffLoading = true
        let text = await fileStore.gitDiffText(for: entry)
        gitDiffLoading = false
        guard let text else { return }
        gitDiffText = text
        showGitDiff = true
    }

    /// "Ask about this file": new chat with the file attached, then switch
    /// to the Chats tab and open it there (AppRouter one-shot request).
    private func askAboutThisFile() {
        Haptics.tap()
        guard let attachment = attachmentForChat() else { return }
        let conversation = conversationStore.newConversation(model: modelStore.loadedKey)
        chatController.setDraft("Tell me about \(entry.name).", for: conversation.id)
        chatController.stageAttachment(attachment)
        router.tab = .chats
        router.openConversationRequest = conversation.id
    }

    /// "Attach to chat": stages the attachment; ChatView consumes it into the
    /// composer when the chat is (re-)opened from the Chats tab.
    private func attachToChat() {
        Haptics.tap()
        guard let attachment = attachmentForChat() else { return }
        chatController.stageAttachment(attachment)
        router.tab = .chats
    }

    private func attachmentForChat() -> Attachment? {
        let text = isEditing ? draftText : fileStore.fileContent
        guard !text.isEmpty else { return nil }
        return Attachment(id: UUID(), kind: .text, name: entry.name,
                          text: text, imageFile: nil)
    }
}

// MARK: - CodeLines

/// Pure line splitter for the file viewer (unit tested). Splits on newline
/// separators, handles CR / CRLF / LF and never drops or reorders content:
/// joining the result with LF always equals the original. CRLF counts as
/// ONE boundary. Iterates Unicode scalars, NOT Characters: a CRLF pair is a
/// single grapheme cluster, so a Character loop would never see the CR or
/// the LF of the pair on its own.
enum CodeLines {
    static func split(_ text: String) -> [String] {
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if scalar == "\u{000D}" {
                lines.append(String(current))
                current = String.UnicodeScalarView()
                // Consume a following LF (CRLF = one boundary); otherwise
                // the scalar belongs to the next line.
                if let next = scalars.next(), next != "\u{000A}" {
                    current.append(next)
                }
                continue
            }
            if scalar == "\u{000A}" || scalar == "\u{2028}" || scalar == "\u{2029}" {
                lines.append(String(current))
                current = String.UnicodeScalarView()
                continue
            }
            current.append(scalar)
        }
        lines.append(String(current))
        return lines
    }
}

// MARK: - CodeLinesView

/// Read-only code view: line-number gutter + syntax-highlighted rows on the
/// dark card look used by CodeBlockView (DESIGN.md section 5). Gutter and
/// text scroll together (plain VStack inside a ScrollView - no per-row lazy
/// rendering, fine for the bridge's max_file_bytes).
struct CodeLinesView: View {
    let lines: [String]
    var language: String?
    var fontSize: CGFloat = 13

    private var cardBackground: Color { Color(hex: 0x171226) }
    private var gutterWidth: CGFloat {
        CGFloat("\(lines.count)".count) * fontSize * 0.62 + 24
    }

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            HStack(alignment: .top, spacing: 0) {
                gutter
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        highlightedRow(line)
                    }
                }
            }
            .padding(.vertical, Spacing.sm)
            .padding(.trailing, Spacing.sm)
        }
        .background(cardBackground)
    }

    private var gutter: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(0..<lines.count, id: \.self) { index in
                Text("\(index + 1)")
                    .font(Type.code(size: fontSize))
                    .foregroundStyle(Color.white.opacity(0.28))
                    .lineLimit(1)
                    .frame(minWidth: gutterWidth, alignment: .trailing)
            }
        }
        .padding(.leading, Spacing.sm)
        .background(Color.white.opacity(0.03))
    }

    private func highlightedRow(_ line: String) -> some View {
        let attributed = SyntaxHighlighter.attributed(
            line.isEmpty ? " " : line, language: language)
        return Text(attributed)
            .font(Type.code(size: fontSize))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}

// MARK: - FileShareView

/// Sheet content for the viewer "Share" action: writes the current content
/// to a temporary file with the real file name and hands the URL to the
/// system share sheet (same approach as ExportedChat in M5).
struct FileShareView: View {
    let entry: FileEntry
    @EnvironmentObject private var fileStore: FileStore

    private var fileURL: URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(entry.name)
        do {
            try fileStore.fileContent.write(to: url, atomically: true,
                                            encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    var body: some View {
        VStack(spacing: Spacing.md) {
            if let fileURL {
                ShareLink(item: fileURL,
                          preview: SharePreview(entry.name,
                                                image: Image(systemName:
                                                    FileTypeIcon.symbol(
                                                        for: entry)))) {
                    Label("Share \(entry.name)", systemImage: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, Spacing.lg)
                        .padding(.vertical, Spacing.sm + 2)
                        .background(Theme.accentGradient,
                                    in: RoundedRectangle(cornerRadius: Radii.button,
                                                         style: .continuous))
                        .foregroundStyle(.white)
                }
            } else {
                ProgressView()
            }
            Text("Shares the file exactly as loaded from the bridge.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(Spacing.lg)
        .frame(maxWidth: 420)
        .background(AppBackground())
    }
}

// MARK: - FileViewerFont / helpers

/// Font size range and default for the code viewer.
enum FileViewerFont {
    static let min: CGFloat = 10
    static let max: CGFloat = 24
    static let defaultSize: CGFloat = 13
}

extension Comparable {
    /// Clamps the value into `range` (used for font-size steps).
    func clamped(to range: ClosedRange<Self>) -> Self {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - FileLanguage

/// Extension -> highlighter language, mirroring the bridge's `language_of`
/// (bridge/nexbridge/filesapi.py). Falls back to the extension itself so the
/// generic tokenizer spec is used for unknown types.
enum FileLanguage {
    static func name(for fileName: String) -> String? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        switch ext {
        case "py": return "python"
        case "swift": return "swift"
        case "js", "jsx": return "javascript"
        case "ts", "tsx": return "typescript"
        case "md", "markdown": return "markdown"
        case "sh": return "shell"
        case "bat": return "batch"
        case "ps1": return "powershell"
        case "c", "h": return "c"
        case "cs": return "csharp"
        case "kt": return "kotlin"
        case "rs": return "rust"
        case "yml", "yaml": return "yaml"
        default: return ext
        }
    }
}
