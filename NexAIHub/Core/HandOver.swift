import SwiftUI
import UIKit

/// Gives files to other apps. Shown straight by UIKit, over whatever is on
/// the screen: inside a SwiftUI sheet, iOS closed "Save to Files" again
/// before anything was saved.
@MainActor
enum HandOver {
    /// Asks where in the Files app to put it. The name can be changed there.
    static func save(_ files: [URL]) {
        guard !files.isEmpty else { return }
        show { UIDocumentPickerViewController(forExporting: files, asCopy: true) }
    }
    static func share(_ files: [URL]) {
        guard !files.isEmpty else { return }
        show { UIActivityViewController(activityItems: files, applicationActivities: nil) }
    }

    /// A text as a real file: only files can be saved.
    static func file(_ name: String, _ text: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("handover/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clean = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|\n")).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let url = folder.appendingPathComponent(clean.isEmpty ? "file.txt" : clean)
        try Data(text.utf8).write(to: url)
        return url
    }

    private static func show(_ make: @escaping @MainActor () -> UIViewController) {
        Task {
            // The menu that was tapped is still closing.
            try? await Task.sleep(nanoseconds: 350_000_000)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let window = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.windows.first(where: \.isKeyWindow),
                  var top = window.rootViewController else { return }
            while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
            let page = make()
            // On the iPad this one hangs on a place.
            if let pop = page.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            top.present(page, animated: true)
        }
    }
}

/// "Save to Files" and "Share" for a text, for use inside a menu.
struct HandOverItems: View {
    let name: String
    let text: () -> String
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        Button("Save to Files", systemImage: "folder") { give(HandOver.save) }
        Button("Share", systemImage: "square.and.arrow.up") { give(HandOver.share) }
    }
    @MainActor private func give(_ how: @MainActor ([URL]) -> Void) {
        do { how([try HandOver.file(name, text())]) } catch { toaster.show(error) }
    }
}

/// The same as one button.
struct HandOverButton: View {
    let name: String
    let text: () -> String

    var body: some View {
        Menu { HandOverItems(name: name, text: text) } label: { Label("Save or share", systemImage: "square.and.arrow.up") }
    }
}
