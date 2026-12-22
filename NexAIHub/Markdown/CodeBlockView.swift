import SwiftUI
import UIKit

/// Fenced code block: dark card in both schemes (DESIGN.md section 5),
/// header with language label + Copy (checkmark feedback) + line-wrap toggle,
/// horizontal scroll, syntax highlighting on finished blocks only.
struct CodeBlockView: View {
    /// The language, maybe followed by a file name: "html countdown.html".
    private let language: String?
    private let code: String
    private let highlighted: Bool
    private let codeFontSize: CGFloat
    /// What it is saved as. Nil: no save button, because it is not a file.
    private let fileName: String?
    private let named: Bool

    init(language info: String?, code: String, highlighted: Bool = true,
         codeFontSize: CGFloat = 13, savable: Bool = true) {
        language = info.flatMap { FileName.fence($0).language }
        self.code = code
        self.highlighted = highlighted
        self.codeFontSize = codeFontSize
        let name = FileName.guess(fence: info, code: code)
        named = name != nil
        fileName = savable
            ? name ?? "code.\(FileLook.ending(for: info.flatMap { FileName.fence($0).language }))" : nil
    }

    @State private var exporting: FileOpener.Shared?
    @State private var page: FileOpener.Shared?

    @State private var copied = false
    @State private var wrapLines = false
    @State private var expanded = false
    @State private var coloredCount = 0

    /// Long code starts short: laying out thousands of lines takes seconds.
    private static let shortLines = 80

    /// The code to show, and how many lines there are when it is cut.
    private var shown: (code: String, allLines: Int?) {
        guard !expanded else { return (code, nil) }
        var lines = 0
        var cut: String.Index?
        for index in code.indices where code[index].isNewline {
            lines += 1
            if lines == Self.shortLines { cut = index }
        }
        guard let cut, lines + 1 > Self.shortLines + 20 else { return (code, nil) }
        return (String(code[..<cut]), lines + 1)
    }

    private var cardBackground: Color { Color(hex: 0x101317) }

    var body: some View {
        let shown = shown
        return VStack(spacing: 0) {
            header
            if wrapLines {
                codeText(shown.code)
                    .padding(Spacing.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: highlighted) {
                    codeText(shown.code).padding(Spacing.sm)
                }
            }
            if let lines = shown.allLines {
                Button("Show all \(lines) lines") { expanded = true }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            // A few lines without a name are an example, not a file.
            if highlighted, let fileName, named || code.utf8.lazy.filter({ $0 == 10 }).count >= 4 {
                saveBar(fileName)
            }
        }
        .sheet(item: $exporting) { SaveToFiles(url: $0.url) }
        .sheet(item: $page) { PageView(url: $0.url) }
        .task(id: "\(highlighted)-\(shown.code.utf8.count)-\(codeFontSize)") {
            guard highlighted else { return }
            await CodeColors.prepare(shown.code, language: language, size: codeFontSize)
            coloredCount += 1
        }
        .background(
            RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                .fill(cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent.opacity(0.8))
            Text(language?.uppercased() ?? "CODE")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.55))
            Spacer()
            Button(action: toggleWrap) {
                Image(systemName: wrapLines ? "arrow.up.left.and.arrow.down.right"
                                            : "arrow.left.and.right.line.horizontal")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.55))
            .accessibilityLabel(wrapLines ? "Disable line wrap" : "Wrap lines")

            if let fileName {
                ShareLink(item: CodeExport(code: code, name: fileName),
                          preview: SharePreview(fileName)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.55))
                .accessibilityLabel("Share as a file")
            }

            Button(action: copy) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                    Text(copied ? "Copied" : "Copy")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(copied ? Theme.success : .white.opacity(0.55))
            .accessibilityLabel("Copy code")
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.xs)
        .background(Color.white.opacity(0.04))
    }

    /// Made on this device: nothing of it touches the laptop.
    private func saveBar(_ name: String) -> some View {
        HStack(spacing: 0) {
            Button { exporting = write(name) } label: {
                Label("Save \(name)", systemImage: "square.and.arrow.down")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            if ["html", "htm"].contains((name as NSString).pathExtension.lowercased()) {
                Button { page = write(name) } label: {
                    Label("Open", systemImage: "play.fill")
                        .frame(minWidth: 96, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Theme.accent)
        .padding(.horizontal, Spacing.sm)
        .background(Color.white.opacity(0.04))
    }

    private func write(_ name: String) -> FileOpener.Shared? {
        guard let url = try? FileFormat.write(code, name: name) else {
            Haptics.error()
            return nil
        }
        return FileOpener.Shared(url: url)
    }

    private func codeText(_ code: String) -> some View {
        // Plain until the colours are ready; reading the count redraws then.
        let ready = highlighted && coloredCount >= 0
            ? CodeColors.ready(code, language: language, size: codeFontSize) : nil
        return SelectableText(
            text: ready ?? NativeText.plain(code, size: codeFontSize,
                                            color: UIColor(HighlightColors.codeCard.base), mono: true),
            wraps: wrapLines)
    }

    private func toggleWrap() {
        Haptics.selection()
        wrapLines.toggle()
    }

    private func copy() {
        Haptics.tap()
        UIPasteboard.general.string = code
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            copied = false
        }
    }
}

/// Colours code once, away from the main thread, and keeps the result for
/// when the block scrolls back into view.
@MainActor
enum CodeColors {
    private struct Key: Hashable {
        var code: String
        var language: String?
        var size: CGFloat
    }

    private static var cache: [Key: NSAttributedString] = [:]

    static func clear() { cache = [:] }

    static func ready(_ code: String, language: String?, size: CGFloat) -> NSAttributedString? {
        cache[Key(code: code, language: language, size: size)]
    }

    static func prepare(_ code: String, language: String?, size: CGFloat) async {
        guard ready(code, language: language, size: size) == nil else { return }
        let tokens = await Task.detached(priority: .userInitiated) {
            SyntaxHighlighter.tokens(code, language: language)
        }.value
        let text = NSMutableAttributedString()
        let font = NativeText.font(size, mono: true)
        var colors: [CodeToken.Kind: UIColor] = [:]
        for token in tokens {
            let color = colors[token.kind] ?? UIColor(HighlightColors.codeCard.color(for: token.kind))
            colors[token.kind] = color
            text.append(NSAttributedString(string: token.text,
                                           attributes: [.font: font, .foregroundColor: color]))
        }
        if cache.count >= 100, let any = cache.keys.first { cache[any] = nil }
        cache[Key(code: code, language: language, size: size)] = text
    }
}

/// A code block as a real file for the share sheet.
struct CodeExport: Transferable {
    let code: String
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            SentTransferredFile(try FileFormat.write(item.code, name: item.name))
        }
    }
}

/// Asks where in the Files app to put a file. The name can be changed there.
struct SaveToFiles: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let done: () -> Void

        init(done: @escaping () -> Void) { self.done = done }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            Haptics.success()
            done()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done() }
    }
}
