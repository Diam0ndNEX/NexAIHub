import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Where one can go inside the files.
enum FilePlace: Hashable {
    case folder(String)
    case search(String, text: String)
    case sizes(String)
    case keeps, undo
}

/// Every drive and folder of the laptop.
struct FilesView: View {
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var terminal: TerminalStore
    @Environment(\.dismiss) private var dismiss
    @State private var path: [FilePlace] = []
    @State private var typing = false
    @State private var typed = ""

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if terminal.enabled == false {
                    Notice(text: "Files need the same switch as the terminal. Run \"nexcore terminal --on\" on the laptop, in the folder bridge.")
                        .listRowBackground(Theme.surface)
                }
                if let problem = disk.problem {
                    Notice(level: "bad", text: problem).listRowBackground(Theme.surface)
                }
                if let places = disk.places {
                    Section("Drives") {
                        ForEach(places.drives) { drive in
                            NavigationLink(value: FilePlace.folder(drive.path)) { DriveRow(drive: drive) }
                                .contextMenu {
                                    Button("What takes up the space", systemImage: "chart.bar") { path.append(.sizes(drive.path)) }
                                    Button("Search the whole drive", systemImage: "magnifyingglass") { path.append(.search(drive.path, text: "")) }
                                }
                        }
                    }
                    .listRowBackground(Theme.surface)
                    if !disk.favourites.isEmpty {
                        Section("Favourites") {
                            ForEach(disk.favourites, id: \.self) { folder in
                                link(LaptopPath.name(folder), folder, icon: "star")
                                    .swipeActions {
                                        Button("Remove") { disk.toggleFavourite(folder) }.tint(Theme.danger)
                                    }
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }
                    Section("Folders") {
                        ForEach(places.places) { link($0.name, $0.path, icon: icon($0.name)) }
                        Button { typing = true } label: { Label("Type a path", systemImage: "keyboard") }
                    }
                    .listRowBackground(Theme.surface)
                    Section("Safety") {
                        NavigationLink(value: FilePlace.keeps) { Label("Folder backups", systemImage: "archivebox") }
                        NavigationLink(value: FilePlace.undo) { Label("Take back", systemImage: "arrow.uturn.backward") }
                    }
                    .listRowBackground(Theme.surface)
                    if !disk.recent.isEmpty {
                        Section {
                            ForEach(disk.recent.prefix(6), id: \.self) { link(LaptopPath.name($0), $0, icon: "clock") }
                        } header: {
                            HStack {
                                Text("Last used")
                                Spacer()
                                Button("Forget") { disk.forgetRecent() }.font(.caption)
                            }
                        }
                        .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay { if disk.places == nil && disk.problem == nil { ProgressView() } }
            .navigationTitle("Files on the laptop")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: FilePlace.self) { place in
                switch place {
                case .folder(let folder): FolderScreen(folder: folder, path: $path, close: { dismiss() })
                case .search(let folder, let text): FileSearchScreen(folder: folder, text: text, path: $path)
                case .sizes(let folder): SizesScreen(folder: folder, path: $path)
                case .keeps: KeepsView()
                case .undo: UndoView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .alert("Open a folder", isPresented: $typing) {
                TextField("C:\\AI\\Projects", text: $typed)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Open") {
                    let folder = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !folder.isEmpty { path.append(.folder(folder)) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .loads { await disk.loadPlaces() }
            .refreshable { await disk.loadPlaces() }
        }
        .safeAreaInset(edge: .bottom) { WorkBar() }
    }

    private func link(_ name: String, _ folder: String, icon: String) -> some View {
        NavigationLink(value: FilePlace.folder(folder)) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(folder)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            } icon: {
                Image(systemName: icon).foregroundStyle(Theme.accent)
            }
        }
    }

    private func icon(_ name: String) -> String {
        switch name {
        case "Home": "house"
        case "AI": "cpu"
        case "Desktop": "menubar.dock.rectangle"
        case "Documents": "doc.text"
        case "Downloads": "arrow.down.circle"
        case "Pictures": "photo"
        case "Videos": "film"
        case "Music": "music.note"
        default: "folder"
        }
    }
}

private struct DriveRow: View {
    let drive: DiskPlaces.Drive

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(drive.label, systemImage: drive.kind == "removable" ? "externaldrive" : drive.kind == "network" ? "network" : "internaldrive")
                Spacer()
                Text("\(FileLook.size(drive.free)) free").font(.caption).foregroundStyle(.secondary)
            }
            MeterBar(value: drive.used, tint: drive.used > 0.92 ? Theme.danger : drive.used > 0.8 ? Theme.warning : Theme.accent)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// What is being copied, and what waits for a folder.
struct WorkBar: View {
    @EnvironmentObject private var disk: DiskStore

    var body: some View {
        if !disk.works.isEmpty || disk.uploading != nil {
            VStack(spacing: Spacing.xs) {
                if let name = disk.uploading {
                    HStack(spacing: Spacing.sm) {
                        ProgressView()
                        Text("Sending \(name)").lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                ForEach(disk.works) { work in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(work.name.isEmpty ? work.title : "\(work.title) \(work.name)").lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: Spacing.xs)
                            if let share = work.share { Text("\(Int(share * 100)) %").monospacedDigit().foregroundStyle(.secondary) }
                            Button("Stop") { disk.stop(work) }.foregroundStyle(Theme.danger)
                        }
                        MeterBar(value: work.share ?? 0)
                    }
                }
            }
            .font(.subheadline)
            .padding(Spacing.sm)
            .nexFloating(cornerRadius: 18)
            .padding(.horizontal, Spacing.sm)
            .padding(.bottom, 4)
        }
    }
}

// MARK: - One folder

struct FolderScreen: View {
    let folder: String
    @Binding var path: [FilePlace]
    let close: () -> Void
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @StateObject private var opener = FileOpener()

    @State private var listing: DiskListing?
    @State private var error: String?
    @State private var filter = ""
    @State private var choosing = false
    @State private var chosen: Set<String> = []
    @State private var editing: DiskItem?
    @State private var details: DiskItem?
    @State private var asking: DiskItem?
    @State private var renaming: DiskItem?
    @State private var making: Making?
    @State private var newName = ""
    @State private var deleting: [String] = []
    @State private var askDelete = false
    @State private var pickFiles = false
    @State private var pickPhotos = false
    @State private var photos: [PhotosPickerItem] = []

    private enum Making: String, Identifiable {
        case folder = "New folder", file = "New text file"
        var id: String { rawValue }
    }

    private var items: [DiskItem] { disk.shown(listing, filter: filter) }
    private var hiddenCount: Int {
        disk.showHidden ? 0 : (listing?.entries ?? []).filter { $0.hidden == true }.count
    }

    var body: some View {
        withDialogs
            .fileImporter(isPresented: $pickFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { upload(urls) }
            }
            .photosPicker(isPresented: $pickPhotos, selection: $photos, matching: .any(of: [.images, .videos]))
            .onChange(of: photos) { _, picked in if !picked.isEmpty { upload(picked) } }
            .dropDestination(for: URL.self) { urls, _ in
                upload(urls)
                return !urls.isEmpty
            }
    }

    private var list: some View {
        List(selection: $chosen) {
            Section {
                ForEach(items) { item in
                    row(item).tag(item.path).listRowBackground(Theme.surface)
                }
            } header: {
                PathSteps(folder: folder) { step in go(to: step) }
            } footer: {
                footer
            }
        }
        .environment(\.editMode, .constant(choosing ? EditMode.active : EditMode.inactive))
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay { empty }
    }

    private var page: some View {
        list
            .navigationTitle(LaptopPath.name(folder))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filter, prompt: "Search this folder")
            .onSubmit(of: .search) {
                if !filter.isEmpty { path.append(.search(folder, text: filter)) }
            }
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) { carriedBar }
            .files(opener)
            .loads(disk.version) { await load() }
            .refreshable { await load() }
    }

    private var withSheets: some View {
        page
            .sheet(item: $editing) { item in
                TextFileEditor(path: item.path).modifier(SheetLook()).presentationSizing(.page)
            }
            .sheet(item: $details) { item in
                FileDetails(item: item).modifier(SheetLook()).presentationDetents([.medium, .large])
            }
            .sheet(item: $asking) { item in AskFileView(item: item, done: close).modifier(SheetLook()) }
    }

    private var withNames: some View {
        withSheets
            .alert(making?.rawValue ?? "", isPresented: $making.isSet(), presenting: making) { what in
                TextField("Name", text: $newName).autocorrectionDisabled()
                Button("Create") { make(file: what == .file) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename", isPresented: $renaming.isSet(), presenting: renaming) { item in
                TextField("Name", text: $newName).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Rename") { rename(item) }
                Button("Cancel", role: .cancel) {}
            }
    }

    private var deletingTitle: String {
        deleting.count == 1 ? "Delete \(LaptopPath.name(deleting[0]))?" : "Delete \(deleting.count) items?"
    }

    private var withDialogs: some View {
        withNames
            .confirmationDialog(deletingTitle, isPresented: $askDelete, titleVisibility: .visible) {
                Button("Into the Recycle Bin", role: .destructive) { delete(deleting, forever: false) }
                Button("Delete for good", role: .destructive) { delete(deleting, forever: true) }
            } message: {
                Text("From the Recycle Bin you can get it back on the laptop.")
            }
    }

    // MARK: Parts

    @ViewBuilder
    private func row(_ item: DiskItem) -> some View {
        Group {
            if choosing {
                DiskRow(item: item)
            } else if item.isFolder {
                NavigationLink(value: FilePlace.folder(item.path)) { DiskRow(item: item) }
            } else {
                Button { look(item) } label: { DiskRow(item: item, busy: opener.loading == item.path) }
                    .buttonStyle(.plain)
            }
        }
        .contextMenu { if !choosing { menu(item) } }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete") { confirmDelete([item.path]) }.tint(Theme.danger)
            Button("Details") { details = item }.tint(.gray)
        }
    }

    @ViewBuilder
    private func menu(_ item: DiskItem) -> some View {
        if !item.isFolder {
            Button("Look at it", systemImage: "eye") { look(item) }
            Button("Edit as text", systemImage: "pencil") {
                Task { if await disk.allow(item) { editing = item } }
            }
            Button("Save to this device", systemImage: "square.and.arrow.down") { look(item, for: .save) }
            Button("Share", systemImage: "square.and.arrow.up") { look(item, for: .share) }
            Button("Ask the model about it", systemImage: "bubble.left.and.text.bubble.right") {
                Task { if await disk.allow(item) { asking = item } }
            }
        }
        Button("Open on the laptop", systemImage: "laptopcomputer") {
            attempt {
                let said = try await connection.call { try await $0.diskOpen(item.path) }
                toaster.show(said.message ?? "Opened on the laptop")
            }
        }
        Section {
            Button("Copy", systemImage: "doc.on.doc") { disk.carried = .init(paths: [item.path], moving: false) }
            Button("Move", systemImage: "folder") { disk.carried = .init(paths: [item.path], moving: true) }
            Button("Rename", systemImage: "character.cursor.ibeam") {
                newName = item.name
                renaming = item
            }
            if item.ending == "zip", !item.isFolder {
                Button("Unpack here", systemImage: "archivebox") { work("unzip", [item.path]) }
            } else {
                Button("Zip", systemImage: "doc.zipper") { work("zip", [item.path]) }
            }
        }
        Section {
            if item.isFolder {
                Button(disk.favourites.contains(item.path) ? "No favourite any more" : "Favourite",
                       systemImage: disk.favourites.contains(item.path) ? "star.slash" : "star") { disk.toggleFavourite(item.path) }
                Button("Terminal here", systemImage: "terminal") { openTerminal(item.path) }
                Button("What takes up the space", systemImage: "chart.bar") { path.append(.sizes(item.path)) }
            }
            Button("Copy the path", systemImage: "link") { UIPasteboard.general.string = item.path }
            Button("Details", systemImage: "info.circle") { details = item }
        }
        Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete([item.path]) }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if choosing {
                Button("Done") {
                    choosing = false
                    chosen = []
                }
            } else {
                Menu {
                    Button("New folder", systemImage: "folder.badge.plus") { ask(.folder) }
                    Button("New text file", systemImage: "doc.badge.plus") { ask(.file) }
                    Button("Send files here", systemImage: "square.and.arrow.down") { pickFiles = true }
                    Button("Send photos here", systemImage: "photo.badge.plus") { pickPhotos = true }
                } label: { Label("Add", systemImage: "plus") }
                Menu {
                    Button("Select", systemImage: "checkmark.circle") { choosing = true }
                    Button("Search below too", systemImage: "magnifyingglass") { path.append(.search(folder, text: filter)) }
                    Button("What takes up the space", systemImage: "chart.bar") { path.append(.sizes(folder)) }
                    Button("Terminal here", systemImage: "terminal") { openTerminal(folder) }
                    Button("Take back", systemImage: "arrow.uturn.backward") { path.append(.undo) }
                    Button(disk.favourites.contains(folder) ? "No favourite any more" : "Favourite",
                           systemImage: disk.favourites.contains(folder) ? "star.slash" : "star") { disk.toggleFavourite(folder) }
                    Button("Copy the path", systemImage: "link") { UIPasteboard.general.string = folder }
                    Section("Order") {
                        Picker("Order", selection: $disk.sort) {
                            ForEach(DiskSort.allCases) { Text($0.title).tag($0) }
                        }
                        Toggle("The other way round", isOn: $disk.reversed)
                        Toggle("Folders first", isOn: $disk.foldersFirst)
                    }
                    Toggle("Show hidden files", isOn: $disk.showHidden)
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
        if choosing {
            ToolbarItem(placement: .topBarLeading) {
                Button(chosen.count == items.count ? "None" : "All") {
                    chosen = chosen.count == items.count ? [] : Set(items.map(\.path))
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                let paths = items.map(\.path).filter(chosen.contains)
                Button("Copy") { carry(paths, moving: false) }
                Spacer()
                Button("Move") { carry(paths, moving: true) }
                Spacer()
                Button("Zip") { work("zip", paths) }
                Spacer()
                Button("Delete") { confirmDelete(paths) }.tint(Theme.danger)
            }
        }
    }

    @ViewBuilder
    private var carriedBar: some View {
        if let carried = disk.carried {
            HStack(spacing: Spacing.sm) {
                Text(carried.paths.count == 1 ? LaptopPath.name(carried.paths[0]) : "\(carried.paths.count) items")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Cancel") { disk.carried = nil }
                Button(carried.moving ? "Move here" : "Copy here") { attempt { try await disk.putDown(in: folder) } }
                    .fontWeight(.semibold)
            }
            .font(.subheadline)
            .padding(Spacing.sm)
            .nexFloating(cornerRadius: 18)
            .padding(.horizontal, Spacing.sm)
        }
    }

    @ViewBuilder
    private var empty: some View {
        if let error {
            EmptyStateView(systemImage: "lock", title: "Can't open it", message: error, actionTitle: "Try again") { Task { await load() } }
        } else if listing == nil {
            ProgressView()
        } else if items.isEmpty {
            EmptyStateView(systemImage: "folder", title: "Nothing here",
                           message: !filter.isEmpty ? "Press search on the keyboard to look in the folders below too."
                               : hiddenCount > 0 ? "\(hiddenCount) hidden, see the menu." : "This folder is empty.")
        }
    }

    @ViewBuilder
    private var footer: some View {
        if !items.isEmpty { Text(summary) }
    }

    private var summary: String {
        var parts: [String] = ["\(items.count) items"]
        let size = items.compactMap(\.size).reduce(0, +)
        if size > 0 { parts.append(FileLook.size(size)) }
        if hiddenCount > 0 { parts.append("\(hiddenCount) hidden") }
        if let listing, listing.more { parts.append("only the first \(listing.entries.count) of \(listing.count) are shown") }
        return parts.joined(separator: ", ")
    }

    // MARK: Doing

    private func go(to step: String) {
        if let index = path.lastIndex(of: .folder(step)) {
            path.removeSubrange((index + 1)...)
        } else {
            path.append(.folder(step))
        }
    }

    private func load() async {
        do {
            listing = try await disk.list(folder)
            error = nil
            chosen.formIntersection(listing?.entries.map(\.path) ?? [])
        } catch {
            if !error.isCancelled {
                listing = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func look(_ item: DiskItem, for purpose: FileOpener.Purpose = .look) {
        Task {
            guard await disk.allow(item) else { return }
            opener.open(item.path, for: purpose, toaster: toaster) {
                try await connection.call { try await $0.diskDownload(item.path) }
            }
        }
    }

    private func attempt(_ what: @escaping () async throws -> Void) {
        Task {
            do { try await what() } catch { toaster.show(error) }
        }
    }

    private func ask(_ what: Making) {
        newName = what == .file ? "new.txt" : ""
        making = what
    }

    private func confirmDelete(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        deleting = paths
        askDelete = true
    }

    private func rename(_ item: DiskItem) {
        let name = newName
        attempt { try await disk.rename(item.path, to: name) }
    }

    private func make(file: Bool) {
        let name = newName
        attempt {
            let made = try await disk.make(name, in: folder, file: file)
            if file { editing = DiskItem(name: made.name, path: made.path) }
        }
    }

    private func carry(_ paths: [String], moving: Bool) {
        guard !paths.isEmpty else { return }
        disk.carried = .init(paths: paths, moving: moving)
        choosing = false
        chosen = []
    }

    private func work(_ action: String, _ paths: [String]) {
        guard !paths.isEmpty else { return }
        choosing = false
        chosen = []
        attempt { try await disk.start(DiskWorkRequest(action: action, paths: paths, to: folder)) }
    }

    private func delete(_ paths: [String], forever: Bool) {
        choosing = false
        chosen = []
        attempt {
            if forever { guard await BiometricGate.allow("Delete for good") else { return } }
            try await disk.start(DiskWorkRequest(action: "delete", paths: paths, forever: forever))
        }
    }

    private func openTerminal(_ folder: String) {
        attempt {
            guard await terminal.unlock() else { return }
            _ = try await terminal.open(cwd: folder)
            close()
            router.openTerminal()
        }
    }

    private func upload(_ urls: [URL]) {
        attempt {
            try await disk.upload(urls.map { ($0, $0.lastPathComponent) }, to: folder)
            toaster.show(urls.count == 1 ? "\(urls[0].lastPathComponent) is on the laptop" : "\(urls.count) files are on the laptop")
        }
    }

    private static let stamp: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return format
    }()

    private func upload(_ picked: [PhotosPickerItem]) {
        photos = []
        attempt {
            for (index, item) in picked.enumerated() {
                guard let movie = try await item.loadTransferable(type: PickedFile.self) else { continue }
                defer { try? FileManager.default.removeItem(at: movie.url) }
                let stamp = Self.stamp.string(from: Date())
                let end = movie.url.pathExtension.isEmpty ? "jpg" : movie.url.pathExtension.lowercased()
                try await disk.upload([(movie.url, "Photo \(stamp)\(picked.count > 1 ? " \(index + 1)" : "").\(end)")], to: folder)
            }
            toaster.show(picked.count == 1 ? "It is on the laptop" : "\(picked.count) are on the laptop")
        }
    }
}

/// A photo or video as a file, so that a long video never fills the memory.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedFile(copying: $0.file) }
        FileRepresentation(importedContentType: .image) { try PickedFile(copying: $0.file) }
    }

    private init(copying file: URL) throws {
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(file.pathExtension)
        try FileManager.default.copyItem(at: file, to: target)
        url = target
    }
}

struct DiskRow: View {
    let item: DiskItem
    var busy = false
    var place: String?

    private var detail: String {
        var parts: [String] = []
        if !item.isFolder, item.size != nil { parts.append(FileLook.size(item.size)) }
        if let modified = item.modified { parts.append(Format.ago(modified)) }
        if item.link == true { parts.append("link") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: item.isFolder ? "folder" : FileLook.icon(for: item.name))
                .foregroundStyle(Theme.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(2)
                if let place { Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
                if let hit = item.hit {
                    Text("Line \(hit.line): \(hit.text)").font(NexFont.mono).foregroundStyle(.secondary).lineLimit(2)
                } else if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if item.secret == true {
                Image(systemName: "key").font(.footnote).foregroundStyle(.secondary).accessibilityLabel("May hold passwords")
            }
            if busy { ProgressView() }
        }
        .opacity(item.hidden == true ? 0.6 : 1)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// C: > AI > Projects, each to tap.
private struct PathSteps: View {
    let folder: String
    let open: (String) -> Void

    var body: some View {
        let steps = LaptopPath.steps(folder)
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(steps) { step in
                        Button(step.name) { if step.path != steps.last?.path { open(step.path) } }
                            .foregroundStyle(step.path == steps.last?.path ? Color.primary : Theme.accent)
                            .frame(minHeight: 36)
                            .id(step.path)
                        if step.path != steps.last?.path {
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
                .font(.subheadline)
                .textCase(nil)
            }
            .onAppear { if let last = steps.last { proxy.scrollTo(last.path, anchor: .trailing) } }
        }
    }
}

// MARK: - Search and sizes

struct FileSearchScreen: View {
    let folder: String
    @State var text: String
    @Binding var path: [FilePlace]
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @StateObject private var opener = FileOpener()
    @State private var inside = false
    @State private var work: DiskWork?
    @State private var wanted: Wanted?
    @State private var editing: DiskItem?

    private struct Wanted: Equatable {
        var text: String
        var inside: Bool
        var number: Int
    }

    var body: some View {
        List {
            Section {
                TextField(inside ? "Words in the file" : "Part of the name", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit(begin)
                Toggle("Look inside text files", isOn: $inside)
                if let work, work.working {
                    HStack {
                        ProgressView()
                        Text("\(work.files.formatted()) looked at").monospacedDigit()
                        Spacer()
                        Button("Stop") { wanted = nil }
                    }
                } else {
                    Button("Search", action: begin).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } footer: {
                Text("In \(folder) and everything below it.")
            }
            .listRowBackground(Theme.surface)
            if let work {
                Section(work.working ? "\(work.results.count) so far" : work.message) {
                    ForEach(work.results) { item in
                        Button { open(item) } label: {
                            DiskRow(item: item, busy: opener.loading == item.path, place: LaptopPath.parent(item.path))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if let parent = LaptopPath.parent(item.path) {
                                Button("Show its folder", systemImage: "folder") { path.append(.folder(parent)) }
                            }
                            Button("Copy the path", systemImage: "link") { UIPasteboard.general.string = item.path }
                        }
                        .listRowBackground(Theme.surface)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .files(opener)
        .sheet(item: $editing) { TextFileEditor(path: $0.path).modifier(SheetLook()).presentationSizing(.page) }
        .onAppear { if work == nil, !text.isEmpty { begin() } }
        .task(id: wanted) {
            guard let wanted else { return }
            do {
                try await disk.look(DiskWorkRequest(action: "search", paths: [folder], text: wanted.text, inside: wanted.inside)) { work = $0 }
            } catch {
                work?.state = "stopped"
                work?.message = "Stopped"
                toaster.show(error)
            }
        }
    }

    private func begin() {
        let words = text.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return }
        work = nil
        wanted = Wanted(text: words, inside: inside, number: (wanted?.number ?? 0) + 1)
    }

    private func open(_ item: DiskItem) {
        if item.isFolder { return path.append(.folder(item.path)) }
        Task {
            guard await disk.allow(item) else { return }
            if item.hit != nil { return editing = item }
            opener.open(item.path, for: .look, toaster: toaster) {
                try await connection.call { try await $0.diskDownload(item.path) }
            }
        }
    }
}

struct SizesScreen: View {
    let folder: String
    @Binding var path: [FilePlace]
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var toaster: Toaster
    @State private var work: DiskWork?
    @State private var error: String?

    var body: some View {
        let most = Double(max(1, work?.results.first?.size ?? 1))
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            if let work {
                Section {
                    ForEach(work.results) { item in
                        Button {
                            path.append(item.isFolder ? .sizes(item.path) : .folder(folder))
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Label(item.name, systemImage: item.isFolder ? "folder" : FileLook.icon(for: item.name)).lineLimit(1)
                                    Spacer()
                                    Text(FileLook.size(item.size)).monospacedDigit().foregroundStyle(.secondary)
                                }
                                MeterBar(value: Double(item.size ?? 0) / most)
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text(work.working ? "\(work.files.formatted()) files so far" : work.message)
                } footer: {
                    Text("Tap a folder to look into it.")
                }
                .listRowBackground(Theme.surface)
                if !work.largest.isEmpty {
                    Section("Largest files") {
                        ForEach(work.largest) { item in
                            Button { if let parent = LaptopPath.parent(item.path) { path.append(.folder(parent)) } } label: {
                                DiskRow(item: item, place: LaptopPath.parent(item.path))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay(alignment: .top) { if work?.working != false && error == nil { ProgressView().padding(.top, 4) } }
        .navigationTitle(LaptopPath.name(folder))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Folder", systemImage: "folder") { path.append(.folder(folder)) }
            }
        }
        .task {
            guard work == nil || work?.working == true else { return }
            do {
                try await disk.look(DiskWorkRequest(action: "sizes", paths: [folder])) { work = $0 }
            } catch {
                if !error.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

// MARK: - Details

struct FileDetails: View {
    let item: DiskItem
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var info: DiskInfo?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Group {
                    if let error { Notice(level: "bad", text: error) }
                    if let info {
                        LabeledContent("Kind", value: info.folder ? "Folder" : item.ending.isEmpty ? "File" : item.ending.uppercased())
                        if let size = info.size { LabeledContent("Size", value: "\(FileLook.size(size)) (\(size.formatted()) bytes)") }
                        date("Changed", info.modified)
                        date("Created", info.created)
                        date("Opened", info.opened)
                        if info.readOnly == true, !info.folder { LabeledContent("Read-only", value: "Yes") }
                        if info.hidden == true { LabeledContent("Hidden", value: "Yes") }
                        if let target = info.target { LabeledContent("Leads to", value: target) }
                        if info.secret == true { Notice(level: "info", text: "May hold passwords or keys, so it asks for Face ID.") }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Path")
                            Text(info.path).font(NexFont.mono).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Button("Copy the path") {
                            UIPasteboard.general.string = info.path
                            toaster.show("Copied")
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task {
                do { info = try await connection.call { try await $0.diskInfo(item.path) } } catch { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func date(_ title: String, _ time: Double?) -> some View {
        if let time { LabeledContent(title, value: Date(timeIntervalSince1970: time).formatted(date: .abbreviated, time: .shortened)) }
    }
}
