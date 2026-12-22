import SwiftUI
import UIKit

private struct AskAboutKey: EnvironmentKey {
    static let defaultValue: ((String) -> Void)? = nil
}

extension EnvironmentValues {
    /// Set by the chat: adds "Ask about this" to the menu of selected text.
    var askAbout: ((String) -> Void)? {
        get { self[AskAboutKey.self] }
        set { self[AskAboutKey.self] = newValue }
    }
}

/// Text where a long press selects words, with handles, like everywhere else
/// on iOS. SwiftUI's own text selection can only copy a whole paragraph.
struct SelectableText: UIViewRepresentable {
    let text: NSAttributedString
    /// False: long lines stay on one line (code in a horizontal scroll view).
    var wraps = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        // TextKit 1 measures short texts reliably and quickly.
        let view = UITextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.ask = context.environment.askAbout
        view.linkTextAttributes = [.foregroundColor: UIColor(Theme.accent)]
        view.tintColor = UIColor(Theme.accent)
        if view.attributedText != text { view.attributedText = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView,
                      context: Context) -> CGSize? {
        let unlimited = CGFloat.greatestFiniteMagnitude
        var width = wraps ? (proposal.width ?? unlimited) : unlimited
        if !width.isFinite || width <= 0 { width = unlimited }
        let size = uiView.sizeThatFits(CGSize(width: width, height: unlimited))
        return CGSize(width: min(ceil(size.width), width), height: ceil(size.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var ask: ((String) -> Void)?

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let ask, range.length > 0,
                  let text = (textView.text as NSString?)?.substring(with: range) else { return nil }
            let action = UIAction(title: "Ask about this",
                                  image: UIImage(systemName: "text.bubble")) { _ in
                textView.selectedTextRange = nil
                ask(text)
            }
            return UIMenu(children: [action] + suggestedActions)
        }
    }
}

/// Markdown spans as text for `SelectableText`.
enum NativeText {
    static func font(_ size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false,
                     mono: Bool = false) -> UIFont {
        let base = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: weight)
                        : UIFont.systemFont(ofSize: size, weight: weight)
        guard italic, let descriptor = base.fontDescriptor.withSymbolicTraits(
            base.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }

    static func plain(_ text: String, size: CGFloat, color: UIColor = .label,
                      mono: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font(size, mono: mono),
                                                      .foregroundColor: color])
    }

    static func inline(_ spans: [MDInline], size: CGFloat, weight: UIFont.Weight = .regular,
                       italic: Bool = false, link: URL? = nil) -> NSMutableAttributedString {
        let result = NSMutableAttributedString()
        for span in spans {
            switch span {
            case .text(let string):
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: font(size, weight: weight, italic: italic),
                    .foregroundColor: UIColor.label]
                if let link { attributes[.link] = link }
                result.append(NSAttributedString(string: string, attributes: attributes))
            case .bold(let nested):
                result.append(inline(nested, size: size, weight: .bold, italic: italic, link: link))
            case .italic(let nested):
                result.append(inline(nested, size: size, weight: weight, italic: true, link: link))
            case .code(let string):
                result.append(NSAttributedString(string: string, attributes: [
                    .font: font(size - 1, weight: weight, mono: true),
                    .foregroundColor: UIColor(Theme.accent),
                    .backgroundColor: UIColor.label.withAlphaComponent(0.08)]))
            case .link(let nested, let address):
                result.append(inline(nested, size: size, weight: weight, italic: italic,
                                     link: URL(string: address)))
            }
        }
        return result
    }

    static func list(ordered: Bool, items: [MDListItem], size: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            let start = CGFloat(item.indent) * 18
            let style = NSMutableParagraphStyle()
            let text = start + (ordered ? size * 1.6 : size * 1.1)
            style.firstLineHeadIndent = start
            style.headIndent = text
            style.tabStops = [NSTextTab(textAlignment: .left, location: text)]
            style.paragraphSpacing = 4
            let line = NSMutableAttributedString(
                string: ordered ? "\(index + 1).\t" : "\u{2022}\t",
                attributes: [.font: font(size), .foregroundColor: UIColor.secondaryLabel])
            line.append(inline(item.inline, size: size))
            if index < items.count - 1 { line.append(NSAttributedString(string: "\n")) }
            line.addAttribute(.paragraphStyle, value: style,
                              range: NSRange(location: 0, length: line.length))
            result.append(line)
        }
        return result
    }
}

/// A whole reply as one text, to select across paragraphs.
struct SelectTextView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollingText(text: text)
                .padding(.horizontal, Spacing.md)
                .nexCanvas()
                .navigationTitle("Select text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Copy all") {
                            UIPasteboard.general.string = text
                            Haptics.success()
                            dismiss()
                        }
                    }
                }
        }
    }

    private struct ScrollingText: UIViewRepresentable {
        let text: String

        func makeUIView(context: Context) -> UITextView {
            let view = UITextView()
            view.isEditable = false
            view.backgroundColor = .clear
            view.font = .preferredFont(forTextStyle: .body)
            view.textColor = .label
            view.tintColor = UIColor(Theme.accent)
            view.text = text
            return view
        }

        func updateUIView(_ view: UITextView, context: Context) {}
    }
}
