import SwiftUI

/// A folder backup by plan, as the laptop keeps it.
struct FolderKeep: Codable, Hashable, Identifiable {
    struct Made: Codable, Hashable, Identifiable {
        var path: String
        var t: Double
        var size: Int?
        var there: Bool
        var id: String { path }
    }
    var id: String
    var name: String
    var paths: [String]
    var to: String
    /// daily, weekly or manual.
    var mode: String
    var at: String?
    var day: Int
    var copies: Int
    var enabled: Bool
    var lastRun: Double?
    var lastOk: Bool?
    var lastMessage: String
    var nextRun: Double?
    var made: [Made]
    var running: Bool
    var share: Double?
}

struct FolderKeeps: Codable { var keeps: [FolderKeep] }

struct FolderKeepRequest: Encodable {
    var name: String
    var paths: [String]
    var to: String
    var mode: String
    var at: String?
    /// 0 is Sunday.
    var day: Int
    var copies: Int
}

/// Something that can be taken back.
struct UndoStep: Codable, Hashable, Identifiable {
    var id: String
    var t: Double
    var kind: String
    var what: String
    var from: String
    var to: String
}
struct UndoSteps: Codable { var steps: [UndoStep] }

struct TextVersions: Codable {
    struct Version: Codable, Hashable, Identifiable {
        var id: String
        var t: Double
        var size: Int
    }
    var versions: [Version]
}
struct TextVersion: Codable { var text: String }
private struct Enabled: Encodable { var enabled: Bool }

extension BridgeClient {
    func keeps() async throws -> [FolderKeep] {
        try await send(FolderKeeps.self, method: "GET", path: "/v1/files/keeps").keeps
    }
    func addKeep(_ request: FolderKeepRequest) async throws {
        _ = try await send(FolderKeepMade.self, method: "POST", path: "/v1/files/keeps", requestBody: try body(request))
    }
    func deleteKeep(_ id: String) async throws -> [FolderKeep] {
        try await send(FolderKeeps.self, method: "DELETE", path: "/v1/files/keeps/\(id)").keeps
    }
    func runKeep(_ id: String) async throws -> [FolderKeep] {
        try await send(FolderKeeps.self, method: "POST", path: "/v1/files/keeps/\(id)/run", requestBody: try body(EmptyBody()), timeoutOverride: 60).keeps
    }
    func enableKeep(_ id: String, _ on: Bool) async throws -> [FolderKeep] {
        try await send(FolderKeeps.self, method: "POST", path: "/v1/files/keeps/\(id)/enable", requestBody: try body(Enabled(enabled: on))).keeps
    }
    func undoSteps() async throws -> [UndoStep] {
        try await send(UndoSteps.self, method: "GET", path: "/v1/files/steps").steps
    }
    func textVersions(_ path: String) async throws -> [TextVersions.Version] {
        try await send(TextVersions.self, method: "GET", path: "/v1/files/versions?path=\(Self.escape(path))").versions
    }
    func textVersion(_ id: String, of path: String) async throws -> String {
        try await send(TextVersion.self, method: "GET", path: "/v1/files/versions/\(id)?path=\(Self.escape(path))").text
    }
}
private struct FolderKeepMade: Codable { var id: String }

// MARK: - Folder backups

struct KeepsView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var keeps: [FolderKeep]?
    @State private var error: String?
    @State private var making = false
    @State private var removing: FolderKeep?

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                if let error { Notice(level: "bad", text: error).nexCard() }
                if let keeps {
                    if keeps.isEmpty {
                        EmptyStateView(systemImage: "archivebox", title: "No folder backups yet",
                                       message: "Choose folders, and the laptop zips them by itself and keeps the last few. Best onto another drive.",
                                       actionTitle: "Set one up") { making = true }
                    }
                    ForEach(keeps) { card($0) }
                } else if error == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(Spacing.md)
            .frame(maxWidth: 700)
            .frame(maxWidth: .infinity)
        }
        .nexCanvas()
        .navigationTitle("Folder backups")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Add", systemImage: "plus") { making = true }.disabled(keeps == nil) } }
        .task {
            while !Task.isCancelled {
                await load()
                let busy = keeps?.contains(where: \.running) ?? false
                try? await Task.sleep(nanoseconds: busy ? 1_000_000_000 : 8_000_000_000)
            }
        }
        .refreshable { await load() }
        .sheet(isPresented: $making, onDismiss: { Task { await load() } }) { NewKeepView().modifier(SheetLook()) }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: $removing.isSet(), titleVisibility: .visible, presenting: removing) { keep in
            Button("Remove the plan", role: .destructive) { act { try await $0.deleteKeep(keep.id) } }
        } message: { _ in Text("No more backups are made. The ones that exist stay where they are.") }
    }

    private func card(_ keep: FolderKeep) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                IconTile(icon: "archivebox.fill", tint: keep.lastOk == false ? Theme.danger : Theme.teal, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(keep.name).font(NexFont.heading).lineLimit(1)
                    Text(plan(keep)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                menu(keep)
            }
            if keep.running {
                HStack {
                    Text("Zipping").font(.footnote)
                    Spacer()
                    if let share = keep.share { Text("\(Int(share * 100)) %").font(.footnote).monospacedDigit().foregroundStyle(.secondary) }
                }
                MeterBar(value: keep.share ?? 0)
            } else if keep.lastOk == false {
                Notice(level: "bad", text: keep.lastMessage)
            }
            VStack(alignment: .leading, spacing: 3) {
                Label(keep.paths.map(LaptopPath.name).joined(separator: ", "), systemImage: "folder").lineLimit(2)
                Label(keep.to, systemImage: "arrow.right.to.line").lineLimit(2).truncationMode(.head)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            if !keep.made.isEmpty {
                Divider()
                ForEach(keep.made.prefix(3)) { made in
                    HStack {
                        Image(systemName: made.there ? "checkmark.circle" : "questionmark.circle").foregroundStyle(made.there ? Theme.success : Theme.warning)
                        Text(Date(timeIntervalSince1970: made.t).formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Text(made.there ? FileLook.size(made.size) : "gone").foregroundStyle(.secondary)
                    }
                    .font(.footnote)
                }
                if keep.made.count > 3 { Text("\(keep.made.count - 3) older").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .opacity(keep.enabled ? 1 : 0.6)
        .nexCard()
    }

    private func menu(_ keep: FolderKeep) -> some View {
        Menu {
            Button("Back up now", systemImage: "play") { act { try await $0.runKeep(keep.id) } }.disabled(keep.running)
            if keep.mode != "manual" {
                Button(keep.enabled ? "Pause" : "Go on", systemImage: keep.enabled ? "pause" : "arrow.clockwise") { act { try await $0.enableKeep(keep.id, !keep.enabled) } }
            }
            Button("Remove the plan", systemImage: "trash", role: .destructive) { removing = keep }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
            .accessibilityLabel("Options for \(keep.name)")
    }

    private func plan(_ keep: FolderKeep) -> String {
        guard keep.enabled else { return "Paused" }
        let at = keep.at ?? ""
        let when = switch keep.mode {
        case "daily": "Every day at \(at)"
        case "weekly": "Every \(NewKeepView.days[min(6, max(0, keep.day))]) at \(at)"
        default: "Only when you start it"
        }
        return "\(when), keeps \(keep.copies)"
    }

    private func load() async {
        do {
            keeps = try await connection.call { try await $0.keeps() }
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            error = "Nex Bridge on the laptop is older than 5.4. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func act(_ what: @escaping (BridgeClient) async throws -> [FolderKeep]) {
        Task {
            do { keeps = try await connection.call(what) } catch { toaster.show(error) }
        }
    }
}

struct NewKeepView: View {
    static let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var folders: [String] = []
    @State private var target: String?
    @State private var mode = "daily"
    @State private var time = Calendar.current.date(from: DateComponents(hour: 20, minute: 0)) ?? .now
    @State private var day = 0
    @State private var copies = 5
    @State private var picking: Picking?
    @State private var saving = false

    private enum Picking: String, Identifiable {
        case folder, target
        var id: String { rawValue }
    }

    private var sameDrive: Bool {
        guard let target, let drive = LaptopPath.steps(target).first?.path else { return false }
        return folders.contains { LaptopPath.steps($0).first?.path == drive }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("What") {
                    ForEach(folders, id: \.self) { folder in
                        Label { Text(folder).lineLimit(2).truncationMode(.head) } icon: { Image(systemName: "folder").foregroundStyle(Theme.accent) }
                    }
                    .onDelete { folders.remove(atOffsets: $0) }
                    Button("Add a folder", systemImage: "plus") { picking = .folder }
                }
                .listRowBackground(Theme.surface)
                Section {
                    Button { picking = .target } label: {
                        LabeledContent("Into") { Text(target ?? "Choose").lineLimit(1).truncationMode(.head) }
                    }
                } footer: {
                    if sameDrive { Text("This is the same drive. If it breaks, the backups are gone too. Another drive or a stick is safer.").foregroundStyle(Theme.warning) }
                }
                .listRowBackground(Theme.surface)
                Section {
                    Picker("When", selection: $mode) {
                        Text("Every day").tag("daily")
                        Text("Every week").tag("weekly")
                        Text("Only by hand").tag("manual")
                    }
                    if mode == "weekly" { Picker("Day", selection: $day) { ForEach([1, 2, 3, 4, 5, 6, 0], id: \.self) { Text(Self.days[$0]).tag($0) } } }
                    if mode != "manual" { DatePicker("At", selection: $time, displayedComponents: .hourAndMinute) }
                    Stepper("Keep the last \(copies)", value: $copies, in: 1...60)
                    TextField("Name (optional)", text: $name)
                } footer: { Text("If the laptop is off or asleep at that time, it is done as soon as it is on again. Each backup is a whole zip, so \(copies) of them need \(copies) times the space. Only zips made here are removed again.") }
                    .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("New folder backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(folders.isEmpty || target == nil || saving) }
            }
            .sheet(item: $picking) { what in
                FolderPicker(title: what == .folder ? "Back up this folder" : "Put the backups here") { folder in
                    if what == .target { target = folder } else if !folders.contains(folder) { folders.append(folder) }
                }
                .modifier(SheetLook())
            }
        }
    }

    private func save() {
        guard let target else { return }
        saving = true
        let clock = Calendar.current.dateComponents([.hour, .minute], from: time)
        let request = FolderKeepRequest(name: name, paths: folders, to: target, mode: mode,
                                        at: mode == "manual" ? nil : String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0),
                                        day: day, copies: copies)
        Task {
            do {
                try await connection.call { try await $0.addKeep(request) }
                dismiss()
            } catch { toaster.show(error) }
            saving = false
        }
    }
}

/// Walks through the laptop's folders to choose one.
struct FolderPicker: View {
    let title: String
    let chosen: (String) -> Void
    @EnvironmentObject private var disk: DiskStore
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let places = disk.places {
                    Section("Folders") { ForEach(places.places) { row($0.name, $0.path, "folder") } }.listRowBackground(Theme.surface)
                    Section("Drives") { ForEach(places.drives) { row($0.label, $0.path, "internaldrive") } }.listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay { if disk.places == nil { ProgressView() } }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .navigationDestination(for: String.self) { folder in
                PickerLevel(folder: folder) {
                    chosen(folder)
                    dismiss()
                }
            }
            .task { if disk.places == nil { await disk.loadPlaces() } }
        }
    }

    private func row(_ name: String, _ folder: String, _ icon: String) -> some View {
        NavigationLink(value: folder) { Label(name, systemImage: icon) }
    }
}

private struct PickerLevel: View {
    let folder: String
    let choose: () -> Void
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var disk: DiskStore
    @State private var folders: [DiskItem]?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            ForEach(folders ?? []) { item in
                NavigationLink(value: item.path) { Label(item.name, systemImage: "folder") }.listRowBackground(Theme.surface)
            }
            if folders?.isEmpty == true { Text("No folders in here").foregroundStyle(.secondary).listRowBackground(Color.clear) }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay { if folders == nil, error == nil { ProgressView() } }
        .navigationTitle(LaptopPath.name(folder))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button("Choose \(LaptopPath.name(folder))", action: choose).buttonStyle(.nexPrimary).padding(Spacing.md)
        }
        .task {
            do {
                // Not through the store: looking here is no "last used".
                let all = try await connection.call { try await $0.diskList(folder) }.entries
                folders = DiskSort.sorted(all.filter { $0.isFolder && (disk.showHidden || $0.hidden != true) }, by: .name, reversed: false, foldersFirst: false)
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Taking back

struct UndoView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var toaster: Toaster
    @State private var steps: [UndoStep]?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            if let steps, !steps.isEmpty {
                Section { ForEach(steps) { row($0) } } footer: {
                    Text("Nothing is ever replaced: if something else is in the old place by now, it stays as it is. Deleted files are in the laptop's Recycle Bin. Older versions of a text are in its editor, in the menu.")
                }
                .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay {
            if steps?.isEmpty == true {
                EmptyStateView(systemImage: "arrow.uturn.backward", title: "Nothing to take back",
                               message: "What you move or rename here shows up in this list. Deleted files are in the laptop's Recycle Bin.")
            } else if steps == nil, error == nil { ProgressView() }
        }
        .navigationTitle("Take back")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: disk.version) { await load() }
        .refreshable { await load() }
    }

    private func row(_ step: UndoStep) -> some View {
        HStack(spacing: Spacing.sm) {
            IconTile(icon: step.kind == "rename" ? "character.cursor.ibeam" : "folder", tint: Theme.blue, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.kind == "rename" ? "\(step.what) is now \(LaptopPath.name(step.to))" : "\(step.what) moved to \(LaptopPath.name(LaptopPath.parent(step.to) ?? step.to))")
                    .lineLimit(3)
                Text(Format.ago(step.t)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Take back") {
                Task { do { try await disk.takeBack(step.id) } catch { toaster.show(error) } }
            }
            .buttonStyle(.borderless)
            .disabled(!disk.works.isEmpty)
        }
    }

    private func load() async {
        do {
            steps = try await connection.call { try await $0.undoSteps() }
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            error = "Nex Bridge on the laptop is older than 5.4. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// What was in a text before each change made here.
struct VersionsView: View {
    let path: String
    let use: (String) -> Void
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [TextVersions.Version]?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                ForEach(versions ?? []) { version in
                    NavigationLink(value: version) {
                        LabeledContent(Date(timeIntervalSince1970: version.t).formatted(date: .abbreviated, time: .shortened), value: FileLook.size(version.size))
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if versions?.isEmpty == true {
                    EmptyStateView(systemImage: "clock.arrow.circlepath", title: "No older versions",
                                   message: "Each time you save here, the text from before is kept: 20 per file. Changes made on the laptop itself are not in it, and neither are files that may hold passwords.")
                } else if versions == nil, error == nil { ProgressView() }
            }
            .navigationTitle("Older versions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .navigationDestination(for: TextVersions.Version.self) { version in
                OldText(path: path, version: version) {
                    use($0)
                    dismiss()
                }
            }
            .task {
                do { versions = try await connection.call { try await $0.textVersions(path) } } catch { self.error = error.localizedDescription }
            }
        }
    }
}

private struct OldText: View {
    let path: String
    let version: TextVersions.Version
    let use: (String) -> Void
    @EnvironmentObject private var connection: ConnectionManager
    @State private var text: String?
    @State private var error: String?

    var body: some View {
        ScrollView {
            if let error { Notice(level: "bad", text: error).padding() }
            // Long texts are slow in one piece, and the start says enough.
            Text(String((text ?? "").prefix(60_000)))
                .font(NexFont.mono)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.md)
                .textSelection(.enabled)
        }
        .nexCanvas()
        .overlay { if text == nil, error == nil { ProgressView() } }
        .navigationTitle(Date(timeIntervalSince1970: version.t).formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Use this") { if let text { use(text) } }.disabled(text == nil) }
        }
        .task {
            do { text = try await connection.call { try await $0.textVersion(version.id, of: path) } } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Asking the model about a file

struct AskFileView: View {
    let item: DiskItem
    let done: () -> Void
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var busy = false
    @FocusState private var typing: Bool

    static let pictures: Set<String> = ["jpg", "jpeg", "png", "heic", "webp", "gif", "bmp"]
    private var isPicture: Bool { Self.pictures.contains(item.ending) }
    private var ideas: [String] {
        if isPicture { return ["What is in this picture?", "Read out all the text in it"] }
        if ["log", "txt"].contains(item.ending) { return ["Summarise this", "What went wrong here, and how do I fix it?"] }
        if ["py", "js", "ts", "rs", "swift", "cpp", "c", "cs", "html", "css", "json", "ps1", "bat", "sh"].contains(item.ending) {
            return ["Explain this to me", "Find mistakes in it", "How can this be better?"]
        }
        return ["Summarise this", "What are the most important points?"]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    HStack(spacing: Spacing.sm) {
                        IconTile(icon: FileLook.icon(for: item.name), size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).fontWeight(.medium).lineLimit(2)
                            Text(FileLook.size(item.size)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .nexCard()
                    TextField("Your question", text: $question, axis: .vertical)
                        .lineLimit(2...8)
                        .focused($typing)
                        .nexCard()
                    ForEach(ideas, id: \.self) { idea in
                        Button(idea) { question = idea }.buttonStyle(.nexSecondary)
                    }
                    if item.secret == true {
                        Notice(text: "This file may hold passwords. The model runs on your laptop, but the chat then holds its text and goes to your other devices.")
                    }
                }
                .padding(Spacing.md)
            }
            .nexCanvas()
            .disabled(busy)
            .navigationTitle("Ask the model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else {
                        Button("Ask", action: ask).disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .onAppear { typing = true }
        }
    }

    private func ask() {
        guard chat.activeID == nil else { return toaster.show("The model is still writing an answer. Try again when it is done.", failed: true) }
        busy = true
        let words = question
        Task {
            defer { busy = false }
            do {
                let id = try await Self.start(item, words, chat: chat, connection: connection)
                dismiss()
                done()
                router.openChat = id
                router.tab = .chat
            } catch { toaster.show(error) }
        }
    }

    /// A new chat with the file in it, already on its way.
    static func start(_ item: DiskItem, _ words: String, chat: ChatStore, connection: ConnectionManager) async throws -> UUID {
        let local = try await connection.call { try await $0.diskDownload(item.path) }
        defer { try? FileManager.default.removeItem(at: local) }
        let id = chat.newChat()
        let file: Attachment
        if pictures.contains(item.ending) {
            file = try await chat.uploadPicture(Data(contentsOf: local), named: item.name, to: id)
        } else {
            file = try await chat.upload(local, named: item.name, to: id)
        }
        guard chat.send(words, attachments: [file], in: id) else {
            throw BridgeError.server(code: "busy", message: "The model could not be asked just now. Try again.")
        }
        return id
    }
}

/// The folder backups on their own, from Home and the search.
struct KeepsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            KeepsView().toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
}
