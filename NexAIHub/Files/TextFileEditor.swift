import SwiftUI
import UIKit

/// A text file of the laptop, to read and to change.
struct TextFileEditor: View {
    let path: String
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var disk: DiskStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var file: DiskText?
    @State private var text = ""
    @State private var error: String?
    @State private var saving = false
    @State private var leaving = false
    @State private var newer = false
    @State private var letters = false
    @State private var older = false
    @State private var find = 0
    @AppStorage("disk.editor.size") private var size = 14.0
    @AppStorage("disk.editor.wrap") private var wrap = true

    private var changed: Bool { file.map { $0.text != text } ?? false }

    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    EmptyStateView(systemImage: "doc", title: "Can't edit it", message: error)
                } else if let file {
                    CodeField(text: $text, editable: !file.readOnly, size: size, wrap: wrap, find: find)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .nexCanvas()
            .navigationTitle(LaptopPath.name(path))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { if changed { leaving = true } else { dismiss() } }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let file {
                        Menu {
                            Button("Find", systemImage: "magnifyingglass") { find += 1 }
                            Toggle("Break long lines", isOn: $wrap)
                            Stepper("Letters: \(Int(size))", value: $size, in: 9...28)
                            Button("Load again", systemImage: "arrow.clockwise") { Task { await load() } }
                            if !file.readOnly { Button("Older versions", systemImage: "clock.arrow.circlepath") { older = true } }
                            Section { Text("\(file.encoding), \(file.crlf ? "Windows" : "Unix") line ends") }
                        } label: { Label("More", systemImage: "ellipsis.circle") }
                        if file.readOnly {
                            Text("Read-only").font(.footnote).foregroundStyle(.secondary)
                        } else if saving {
                            ProgressView()
                        } else {
                            Button("Save") { save() }
                                .keyboardShortcut("s", modifiers: .command)
                                .disabled(!changed)
                        }
                    }
                }
            }
            .interactiveDismissDisabled(changed)
            .sheet(isPresented: $older) {
                VersionsView(path: path) { old in
                    text = old
                    toaster.show("Look it over, then save")
                }
                .modifier(SheetLook())
            }
            .confirmationDialog("Close without saving?", isPresented: $leaving, titleVisibility: .visible) {
                Button("Don't save", role: .destructive) { dismiss() }
                Button("Save") { save(thenClose: true) }
            }
            .alert("It was changed on the laptop meanwhile", isPresented: $newer) {
                Button("Keep mine", role: .destructive) { save(anyway: true) }
                Button("Load the laptop's", role: .destructive) { Task { await load() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Only one of the two versions can stay.") }
            .alert("Save as UTF-8?", isPresented: $letters) {
                Button("Save") { save(encoding: "utf-8") }
                Button("Cancel", role: .cancel) {}
            } message: { Text("The file uses old Windows letters, and your text has some it can't hold. Very old programs may show UTF-8 wrong.") }
            .task { if file == nil { await load() } }
        }
    }

    private func load() async {
        do {
            let fresh = try await connection.call { try await $0.diskText(path) }
            file = fresh
            text = fresh.text
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save(anyway: Bool = false, encoding: String? = nil, thenClose: Bool = false) {
        guard let file, !saving else { return }
        saving = true
        let sent = text
        Task {
            defer { saving = false }
            do {
                let request = DiskTextSave(path: file.path, text: sent, encoding: encoding ?? file.encoding, crlf: file.crlf,
                                           modified: file.modified, anyway: anyway)
                let fresh = try await connection.call { try await $0.diskSave(request) }
                // What was typed while it was on its way is not saved yet.
                self.file = fresh
                disk.changed()
                toaster.show("Saved")
                if thenClose { dismiss() }
            } catch BridgeError.server(let code, _) where code == "changed" {
                newer = true
            } catch BridgeError.server(let code, _) where code == "encoding" {
                letters = true
            } catch {
                toaster.show(error)
            }
        }
    }
}

/// For code: no corrections, no curly quotes, with "Find".
private struct CodeField: UIViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let size: Double
    let wrap: Bool
    let find: Int

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.isFindInteractionEnabled = true
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 40, right: 10)
        view.text = text
        context.coordinator.find = find
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        if view.text != text { view.text = text }
        view.isEditable = editable
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        if view.font != font { view.font = font }
        view.textColor = .label
        if view.textContainer.widthTracksTextView != wrap {
            view.textContainer.widthTracksTextView = wrap
            view.textContainer.lineBreakMode = wrap ? .byWordWrapping : .byClipping
            view.textContainer.size = CGSize(width: wrap ? view.bounds.width : 20_000, height: .greatestFiniteMagnitude)
        }
        if context.coordinator.find != find {
            context.coordinator.find = find
            view.findInteraction?.presentFindNavigator(showingReplace: editable)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        var find = 0
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ view: UITextView) { text.wrappedValue = view.text }
    }
}
