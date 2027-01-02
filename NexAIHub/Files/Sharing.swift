import SwiftUI

/// A file the laptop sent: still there, fetched when one wants it.
struct SentFile: Codable, Hashable, Identifiable {
    var id: String
    var path: String
    var name: String
    var t: Double
    var size: Double?
    var there: Bool
}
struct SentFiles: Codable { var items: [SentFile] }

extension BridgeClient {
    func outbox() async throws -> [SentFile] {
        try await send(SentFiles.self, method: "GET", path: "/v1/outbox").items
    }
    func forgetSent(_ id: String) async throws -> [SentFile] {
        try await send(SentFiles.self, method: "DELETE", path: "/v1/outbox/\(id)").items
    }
}

/// Files on their way between this device and the laptop.
@MainActor
final class SharingStore: ObservableObject {
    /// What the laptop sent and nobody has taken or put away yet.
    @Published private(set) var sent: [SentFile] = []
    /// What other apps handed over, copied so that it stays readable.
    @Published private(set) var taken: [URL] = []
    @Published var asking = false
    @Published private(set) var sending: String?

    private let connection: ConnectionManager
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("to-laptop", isDirectory: true)

    init(connectionManager: ConnectionManager) {
        connection = connectionManager
        // Left over from a time the app was closed in between.
        try? FileManager.default.removeItem(at: folder)
    }

    func refresh() async {
        if let fresh = try? await connection.call(live: true, { try await $0.outbox() }) { sent = fresh }
    }
    func putAway(_ file: SentFile) async throws {
        sent = try await connection.call { try await $0.forgetSent(file.id) }
    }

    /// From the share menu of another app.
    func take(_ url: URL) throws {
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        // Two files can have the same name.
        let own = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let copy = own.appendingPathComponent(url.lastPathComponent)
        var problem: NSError?
        var failure: Error?
        // Waits for files that are still in iCloud.
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &problem) { ready in
            do { try FileManager.default.copyItem(at: ready, to: copy) } catch { failure = error }
        }
        if let error = problem ?? failure { throw error }
        // iOS put its own copy into the app's folder; that one is done.
        if url.path.contains("/Documents/Inbox/") { try? FileManager.default.removeItem(at: url) }
        taken.append(copy)
        asking = true
    }

    /// Sends one after the other; what arrived leaves the list, so trying
    /// again sends nothing twice.
    func send(to folder: String, openFirst: Bool) async throws -> Int {
        defer { sending = nil }
        var count = 0
        while let file = taken.first {
            sending = file.lastPathComponent
            let arrived = try await connection.call(live: true) { try await $0.diskUpload(file, name: file.lastPathComponent, to: folder) }
            drop(file)
            count += 1
            if openFirst, count == 1 { _ = try? await connection.call(live: true) { try await $0.diskOpen(arrived.path) } }
        }
        return count
    }
    func drop(_ file: URL) {
        taken.removeAll { $0 == file }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
    func dropAll() { taken.forEach(drop) }
}

/// "Where to?" for files from another app.
struct SendToLaptopView: View {
    @EnvironmentObject private var sharing: SharingStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @AppStorage("share.folder") private var folder = ""
    @AppStorage("share.open") private var open = false
    @State private var choosing = false
    @State private var error: String?

    private var target: String {
        folder.isEmpty ? disk.places?.places.first { $0.name == "Downloads" }?.path ?? disk.places?.places.first?.path ?? "" : folder
    }

    var body: some View {
        NavigationStack {
            List {
                Section(sharing.taken.count == 1 ? "One file" : "\(sharing.taken.count) files") {
                    ForEach(sharing.taken, id: \.self) { file in
                        Label(file.lastPathComponent, systemImage: "doc").lineLimit(2)
                            .swipeActions { Button("Leave out", role: .destructive) { sharing.drop(file) } }
                    }
                }
                .listRowBackground(Theme.surface)
                Section {
                    Button { choosing = true } label: {
                        RowLabel(icon: "folder", title: "Into", value: target.isEmpty ? "Choose" : LaptopPath.name(target), chevron: true)
                    }
                    .buttonStyle(.plain)
                    Toggle("Open it on the laptop", isOn: $open)
                } footer: { if !target.isEmpty { Text(target) } }
                .listRowBackground(Theme.surface)
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .safeAreaInset(edge: .bottom) {
                Button(action: send) {
                    if let name = sharing.sending { Label("Sending \(name)", systemImage: "arrow.up").lineLimit(1) } else {
                        Text(connection.linkState.isConnected ? "Send" : "Waiting for the laptop")
                    }
                }
                .buttonStyle(.nexPrimary)
                .disabled(sharing.sending != nil || sharing.taken.isEmpty || target.isEmpty || !connection.linkState.isConnected)
                .padding(Spacing.md)
            }
            .navigationTitle("Send to the laptop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        sharing.dropAll()
                        dismiss()
                    }
                    .disabled(sharing.sending != nil)
                }
            }
            .loads { if disk.places == nil { await disk.loadPlaces() } }
            .sheet(isPresented: $choosing) { FolderPicker(title: "Into which folder?") { folder = $0 }.modifier(SheetLook()) }
        }
        .interactiveDismissDisabled(sharing.sending != nil)
    }

    private func send() {
        error = nil
        Task {
            do {
                let count = try await sharing.send(to: target, openFirst: open)
                disk.changed()
                toaster.show(count == 1 ? "It is on the laptop" : "\(count) files are on the laptop")
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// What the laptop sent, on the first page.
struct SentFilesCard: View {
    @EnvironmentObject private var sharing: SharingStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @StateObject private var opener = FileOpener()

    var body: some View {
        if !sharing.sent.isEmpty {
            RowGroup(title: "From your laptop") {
                ForEach(sharing.sent.prefix(8)) { file in
                    HStack(spacing: Spacing.xs) {
                        Button { get(file, .look) } label: {
                            RowLabel(icon: "doc", title: file.name,
                                     detail: file.there ? "\(Format.ago(file.t))\(file.size.map { ", \(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file))" } ?? "")" : "No longer on the laptop")
                        }
                        .disabled(!file.there)
                        if opener.loading == file.id {
                            ProgressView().frame(width: 36)
                        } else {
                            Menu {
                                if file.there {
                                    Button("Save to Files", systemImage: "folder") { get(file, .save) }
                                    Button("Share", systemImage: "square.and.arrow.up") { get(file, .share) }
                                }
                                Button("Put away", systemImage: "checkmark") { putAway(file) }
                            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 36, height: 36) }
                                .accessibilityLabel("More for \(file.name)")
                        }
                    }
                }
            }
            .files(opener)
        }
    }

    private func get(_ file: SentFile, _ purpose: FileOpener.Purpose) {
        opener.open(file.id, for: purpose, toaster: toaster) {
            try await connection.call(live: true) { try await $0.diskDownload(file.path) }
        }
    }
    private func putAway(_ file: SentFile) {
        Task { do { try await sharing.putAway(file) } catch { toaster.show(error) } }
    }
}
