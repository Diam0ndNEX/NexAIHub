import AVFoundation
import NaturalLanguage
import QuickLook
import SwiftUI
import UIKit
import WebKit

/// Downloads a file once and shows it. One per screen that lists files.
@MainActor
final class FileOpener: ObservableObject {
    enum Purpose { case look, share }

    struct Shared: Identifiable {
        let id = UUID()
        var url: URL
    }

    /// The file that is on its way.
    @Published private(set) var loading: String?
    @Published var preview: URL?
    @Published var page: Shared?
    @Published var share: Shared?

    func open(_ key: String, for purpose: Purpose, toaster: Toaster,
              download: @escaping () async throws -> URL) {
        guard loading == nil else { return }
        loading = key
        Task {
            defer { loading = nil }
            do {
                let url = try await download()
                switch purpose {
                case .share:
                    share = Shared(url: url)
                case .look:
                    if ["html", "htm"].contains(url.pathExtension.lowercased()) {
                        page = Shared(url: url)
                    } else if QLPreviewController.canPreview(url as NSURL) {
                        preview = url
                    } else {
                        share = Shared(url: url)
                    }
                }
            } catch {
                toaster.show(error)
            }
        }
    }
}

extension View {
    /// Previews and the share sheet of a `FileOpener`.
    func files(_ opener: FileOpener) -> some View { modifier(FileOpenerSheets(opener: opener)) }
}

private struct FileOpenerSheets: ViewModifier {
    @ObservedObject var opener: FileOpener

    func body(content: Content) -> some View {
        content
            .quickLookPreview($opener.preview)
            .sheet(item: $opener.page) { PageView(url: $0.url) }
            .sheet(item: $opener.share) { item in
                ShareSheet(items: [item.url]).presentationDetents([.medium, .large])
            }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// A web page the model made, running for real.
struct PageView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Web(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) { ShareLink(item: url) }
                }
        }
    }

    private struct Web: UIViewRepresentable {
        let url: URL

        func makeUIView(context: Context) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.allowsInlineMediaPlayback = true
            // Its own storage, so a page can't see anything of another one.
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.loadFileURL(url, allowingReadAccessTo: url)
            return view
        }

        func updateUIView(_ view: WKWebView, context: Context) {}
    }
}

// MARK: - In the chat

struct FileCard: View {
    let step: ChatStep
    let busy: Bool
    let onOpen: (FileOpener.Purpose) -> Void

    private var path: String { step.path ?? step.title }

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Button { onOpen(.look) } label: {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: FileLook.icon(for: path))
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 42, height: 42)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12,
                                                                       style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text((path as NSString).lastPathComponent)
                            .font(.body.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(busy ? "Loading" : FileLook.size(step.size))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the file")
            if busy {
                ProgressView().frame(width: 44, height: 44)
            } else {
                Button { onOpen(.share) } label: {
                    Image(systemName: "square.and.arrow.down")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Save or share \(path)")
            }
        }
        .nexCard(padding: 10)
    }
}

/// A tool the model used, in one line. Scripts open to show their code.
struct ToolLine: View {
    let step: ChatStep
    @State private var open = false

    private var canOpen: Bool { step.code != nil || !(step.output ?? "").isEmpty }

    private var icon: String {
        switch step.state {
        case "done": "checkmark.circle"
        case "failed": "exclamationmark.triangle"
        case "refused", "stopped": "nosign"
        default: "gearshape"
        }
    }

    private var note: String {
        switch step.state {
        case "refused": "Not allowed"
        case "stopped": "Stopped"
        default: step.detail ?? ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Button { withAnimation(Motion.snappy) { open.toggle() } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if step.state == "running" {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: icon)
                            .foregroundStyle(step.state == "failed" ? Theme.warning : Color.secondary)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(step.title)
                        if !note.isEmpty {
                            Text(note).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    if canOpen {
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2)
                    }
                    Spacer(minLength: 0)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canOpen)
            if open {
                if let code = step.code { CodeBlockView(language: "python", code: code, savable: false) }
                if let output = step.output, !output.isEmpty {
                    CodeBlockView(language: "output", code: output, highlighted: false, savable: false)
                }
            }
        }
    }
}

/// The model wants to run a script on the laptop.
struct ApprovalCard: View {
    let step: ChatStep
    let onAnswer: (String) async -> Void
    @State private var busy = false
    @State private var showCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Label("Run this on your laptop?", systemImage: "terminal")
                .font(NexFont.heading)
            Text(step.title)
            Button(showCode ? "Hide the script" : "Show the script") {
                withAnimation(Motion.snappy) { showCode.toggle() }
            }
            .font(.subheadline)
            if showCode, let code = step.code {
                CodeBlockView(language: "python", code: code, savable: false)
            }
            Text("A script can do everything you can do on the laptop, also change or delete files.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if step.firstTime == true {
                Notice(level: "info", text: "The first time it also downloads the free Python packages for Word, Excel, PowerPoint, PDF and pictures into the bridge's own folder. That takes a few minutes. Nothing is installed system-wide.")
            }
            HStack(spacing: Spacing.xs) {
                Button("Don't run") { answer("deny") }.buttonStyle(.nexSecondary)
                Button("Run") { answer("allow") }.buttonStyle(.nexPrimary)
            }
            Button("Run, and don't ask again in this chat") { answer("always") }
                .font(.footnote)
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .disabled(busy)
        .nexCard()
    }

    private func answer(_ value: String) {
        busy = true
        Task {
            await onAnswer(value)
            busy = false
        }
    }
}

/// Every file of one chat.
struct ChatFilesView: View {
    let chatID: UUID
    let title: String
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @StateObject private var opener = FileOpener()
    @State private var files: [ChatFile] = []
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                ForEach(files) { file in
                    FileRow(name: file.path, size: file.size, modified: file.modified,
                            busy: opener.loading == file.path) { purpose in
                        open(file.path, purpose)
                    }
                    .listRowBackground(Theme.surface)
                    .swipeActions {
                        Button("Delete", role: .destructive) { remove(file) }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if loaded && files.isEmpty && error == nil {
                    EmptyStateView(systemImage: "doc", title: "No files yet",
                                   message: "Ask for a file, for example “make me an Excel sheet for my budget”.")
                } else if !loaded {
                    ProgressView()
                }
            }
            .navigationTitle("Files in this chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Save all") {
                        let name = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|\n"))
                            .joined(separator: " ").prefix(60) + ".zip"
                        opener.open("zip", for: .share, toaster: toaster) {
                            try await connection.call {
                                try await $0.downloadAllChatFiles(chat: chatID, name: String(name))
                            }
                        }
                    }
                    .disabled(files.isEmpty || opener.loading != nil)
                }
            }
            .files(opener)
            .task { await load() }
            .refreshable { await load() }
        }
    }

    private func load() async {
        do {
            files = try await connection.call { try await $0.chatFiles(chat: chatID) }
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
        loaded = true
    }

    private func open(_ path: String, _ purpose: FileOpener.Purpose) {
        opener.open(path, for: purpose, toaster: toaster) {
            try await connection.call { try await $0.downloadChatFile(chat: chatID, path: path) }
        }
    }

    private func remove(_ file: ChatFile) {
        Task {
            do {
                try await connection.call { try await $0.deleteChatFile(chat: chatID, path: file.path) }
                files.removeAll { $0.id == file.id }
            } catch {
                toaster.show(error)
            }
        }
    }
}

struct FileRow: View {
    let name: String
    let size: Int?
    let modified: Double
    let busy: Bool
    let onOpen: (FileOpener.Purpose) -> Void

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Button { onOpen(.look) } label: {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: FileLook.icon(for: name))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).lineLimit(2)
                        Text("\(FileLook.size(size)), \(Format.ago(modified))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if busy {
                ProgressView()
            } else {
                Button { onOpen(.share) } label: { Image(systemName: "square.and.arrow.down") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Save or share \(name)")
            }
        }
    }
}

// MARK: - From the laptop

/// Folders of the laptop that the owner opened, for downloading only.
struct LaptopFilesView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var state: LaptopFolders?
    @State private var error: String?
    @State private var adding = false
    @State private var newPath = ""

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                if let state {
                    Section {
                        ForEach(state.folders) { folder in
                            NavigationLink {
                                LaptopFolderScreen(folder: folder.id, path: "", title: folder.name)
                            } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(folder.name)
                                        Text(folder.exists ? folder.path : "Not found: \(folder.path)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                } icon: {
                                    Image(systemName: "folder").foregroundStyle(Theme.accent)
                                }
                            }
                            .swipeActions {
                                Button("Close", role: .destructive) { change(folder.path, open: false) }
                            }
                        }
                        if state.folders.isEmpty {
                            Text("Choose which folders you want to download from.")
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Open folders")
                    } footer: {
                        Text("Your devices can only read here. Files that may hold passwords or keys stay hidden.")
                    }
                    .listRowBackground(Theme.surface)
                    Section("Open another one") {
                        ForEach(state.suggestions, id: \.self) { path in
                            Button { change(path, open: true) } label: {
                                Label(path, systemImage: "plus.circle")
                            }
                        }
                        Button { adding = true } label: {
                            Label("Type a path", systemImage: "keyboard")
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay { if state == nil && error == nil { ProgressView() } }
            .navigationTitle("Files on the laptop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .alert("Open a folder", isPresented: $adding) {
                TextField("C:\\Users\\you\\Documents", text: $newPath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Open") { change(newPath, open: true) }
                Button("Cancel", role: .cancel) {}
            }
            .task {
                do {
                    state = try await connection.call { try await $0.laptopFolders() }
                } catch {
                    if !error.isCancelled { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func change(_ path: String, open: Bool) {
        Task {
            if open {
                guard await BiometricGate.allow("Open a folder of the laptop") else { return }
            }
            do {
                state = try await connection.call {
                    try await open ? $0.openLaptopFolder(path) : $0.closeLaptopFolder(path)
                }
                newPath = ""
            } catch {
                toaster.show(error)
            }
        }
    }
}

private struct LaptopFolderScreen: View {
    let folder: Int
    let path: String
    let title: String
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @StateObject private var opener = FileOpener()
    @State private var listing: LaptopListing?
    @State private var error: String?
    @State private var search = ""

    private var shown: [LaptopListing.Entry] {
        let all = listing?.entries ?? []
        return search.isEmpty ? all : all.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            ForEach(shown) { entry in
                Group {
                    if entry.folder {
                        NavigationLink {
                            LaptopFolderScreen(folder: folder, path: inside(entry), title: entry.name)
                        } label: {
                            Label(entry.name, systemImage: "folder").frame(minHeight: 44)
                        }
                    } else {
                        FileRow(name: entry.name, size: entry.size, modified: entry.modified,
                                busy: opener.loading == entry.name) { purpose in
                            let file = inside(entry)
                            opener.open(entry.name, for: purpose, toaster: toaster) {
                                try await connection.call {
                                    try await $0.downloadLaptopFile(folder, path: file)
                                }
                            }
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            if listing?.more == true {
                Text("Only the first 2,000 are shown.").foregroundStyle(.secondary)
                    .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay {
            if listing == nil && error == nil {
                ProgressView()
            } else if listing != nil && shown.isEmpty {
                EmptyStateView(systemImage: "folder", title: "Nothing here",
                               message: search.isEmpty ? "This folder is empty." : "No match.")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search this folder")
        .files(opener)
        .task { await load() }
        .refreshable { await load() }
    }

    private func inside(_ entry: LaptopListing.Entry) -> String {
        path.isEmpty ? entry.name : "\(path)/\(entry.name)"
    }

    private func load() async {
        do {
            listing = try await connection.call { try await $0.listLaptopFolder(folder, path: path) }
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Read aloud

/// Reads a reply out loud in its own language.
@MainActor
final class ReadAloud: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking: UUID?
    private let voice = AVSpeechSynthesizer()

    override init() {
        super.init()
        voice.delegate = self
    }

    func toggle(_ id: UUID, text: String) {
        let wasSpeaking = speaking
        voice.stopSpeaking(at: .immediate)
        speaking = nil
        guard wasSpeaking != id else { return }
        let plain = Self.plain(text)
        guard !plain.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: plain)
        let language = NLLanguageRecognizer.dominantLanguage(for: plain)?.rawValue
        utterance.voice = language.flatMap { AVSpeechSynthesisVoice(language: $0) }
        speaking = id
        // Also with the ringer switched off.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio,
                                                         options: .duckOthers)
        voice.speak(utterance)
    }

    func stop() {
        voice.stopSpeaking(at: .immediate)
        speaking = nil
    }

    /// Without code and Markdown signs.
    nonisolated static func plain(_ text: String) -> String {
        MarkdownParser.parse(text).compactMap(speech).joined(separator: "\n")
    }

    nonisolated private static func speech(_ block: MDBlock) -> String? {
        switch block {
        case .heading(_, let spans), .paragraph(let spans): return words(spans)
        case .list(_, let items): return items.map { words($0.inline) }.joined(separator: "\n")
        case .quote(let blocks): return blocks.compactMap(speech).joined(separator: "\n")
        case .table(let header, let rows, _):
            return ([header] + rows).map { $0.map { words([$0]) }.joined(separator: ", ") }
                .joined(separator: "\n")
        case .rule, .code: return nil
        }
    }

    nonisolated private static func words(_ spans: [MDInline]) -> String {
        spans.map { span in
            switch span {
            case .text(let string), .code(let string): return string
            case .bold(let nested), .italic(let nested), .link(let nested, _): return words(nested)
            }
        }.joined()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.voice.isSpeaking { self.speaking = nil }
        }
    }
}
