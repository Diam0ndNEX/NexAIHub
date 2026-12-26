import UIKit

/// Haptics helper (singleton, no state). `SettingsStore` keeps `isEnabled` in sync.
enum Haptics {
    static var isEnabled = true

    static func tap() { impact(.light) }
    static func selection() {
        guard isEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
    static func send() { impact(.medium) }
    static func success() { notify(.success) }
    static func warning() { notify(.warning) }
    static func error() { notify(.error) }

    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard isEnabled else { return }
        let g = UIImpactFeedbackGenerator(style: style)
        g.impactOccurred()
    }

    private static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard isEnabled else { return }
        let g = UINotificationFeedbackGenerator()
        g.notificationOccurred(type)
    }
}// CI timing check: a one-line change.
