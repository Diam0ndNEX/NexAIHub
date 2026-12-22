import SwiftUI
import UIKit

/// Fenced code block: dark card in both schemes (DESIGN.md section 5),
/// header with language label + Copy (checkmark feedback) + line-wrap toggle,
/// horizontal scroll, syntax highlighting on finished blocks only.
struct CodeBlockView: View {
    let language: String?
    let code: String
    var highlighted = true
    var codeFontSize: CGFloat = 13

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
            ScrollView(.horizontal, showsIndicators: highlighted && !wrapLines) {
                codeText(shown.code)
                    .padding(Spacing.sm)
                    .frame(maxWidth: wrapLines ? .infinity : nil, alignment: .leading)
            }
            if let lines = shown.allLines {
                Button("Show all \(lines) lines") { expanded = true }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .task(id: "\(highlighted)-\(shown.code.utf8.count)") {
            guard highlighted else { return }
            await CodeColors.prepare(shown.code, language: language)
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

    @ViewBuilder
    private func codeText(_ code: String) -> some View {
        let font = Font.system(size: codeFontSize, design: .monospaced)
        // Plain until the colours are ready; reading the count redraws then.
        if highlighted, coloredCount >= 0, let text = CodeColors.ready(code, language: language) {
            Text(text)
                .font(font)
                .textSelection(.enabled)
        } else {
            Text(code)
                .font(font)
                .foregroundStyle(HighlightColors.codeCard.base)
                .textSelection(.enabled)
        }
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
    }

    private static var cache: [Key: AttributedString] = [:]

    static func ready(_ code: String, language: String?) -> AttributedString? {
        cache[Key(code: code, language: language)]
    }

    static func prepare(_ code: String, language: String?) async {
        guard ready(code, language: language) == nil else { return }
        let text = await Task.detached(priority: .userInitiated) {
            SyntaxHighlighter.attributed(code, language: language)
        }.value
        if cache.count >= 100, let any = cache.keys.first { cache[any] = nil }
        cache[Key(code: code, language: language)] = text
    }
}
