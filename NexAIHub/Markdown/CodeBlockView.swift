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

    private var cardBackground: Color { Color(hex: 0x171226) }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView(.horizontal, showsIndicators: highlighted && !wrapLines) {
                codeText
                    .padding(Spacing.sm)
                    .frame(maxWidth: wrapLines ? .infinity : nil, alignment: .leading)
            }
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
                .foregroundStyle(Theme.accentCyan.opacity(0.8))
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
    private var codeText: some View {
        let font = Font.system(size: codeFontSize, design: .monospaced)
        if highlighted {
            Text(SyntaxHighlighter.attributed(code, language: language))
                .font(font)
                .textSelection(.enabled)
        } else {
            // Streaming: plain monospaced, no highlighting (ARCHITECTURE.md s6).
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