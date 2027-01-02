import SwiftUI
import UIKit

// The 4.0 look: dark basalt with one glowing colour. Surfaces are flat
// stone, the accent marks what is alive or what to press, and only things
// that float above the content (composer, toasts) are glass.

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }

    /// A colour that follows light and dark mode.
    init(dark: UInt32, light: UInt32) {
        let darkColor = UIColor(Color(hex: dark))
        let lightColor = UIColor(Color(hex: light))
        self.init(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? darkColor : lightColor
        })
    }
}

enum Theme {
    /// Set by SettingsStore from the chosen accent.
    static var accent = AccentPreset.ember.color
    /// Text on an accent-coloured button.
    static let onAccent = Color(dark: 0x170A03, light: 0xFFFFFF)

    static let canvas = Color(dark: 0x0C0E11, light: 0xF3F2EF)
    static let surface = Color(dark: 0x16191E, light: 0xFFFFFF)
    static let raised = Color(dark: 0x22262D, light: 0xE9E7E2)
    static let cardStroke = Color(dark: 0x2A2F37, light: 0xDEDBD4)

    static let success = Color(dark: 0x5BD6A0, light: 0x0F7B52)
    static let warning = Color(dark: 0xF5B84B, light: 0x8F5A06)
    static let danger = Color(dark: 0xFF7A75, light: 0xBE2D2D)

    // For telling things apart: tools, kinds of events. Never for a state.
    static let blue = Color(dark: 0x6EB2FF, light: 0x1D68C4)
    static let violet = Color(dark: 0xB9A0FF, light: 0x6B45C2)
    static let teal = Color(dark: 0x62D2CE, light: 0x0B7A7B)
    static let rose = Color(dark: 0xFF93B5, light: 0xB2375F)
    static let amber = Color(dark: 0xF2BE5C, light: 0x8A5B08)

    /// Colour of a bridge level (good/ok, warn, bad) or service state.
    static func color(for state: String) -> Color {
        switch state {
        case "good", "ok", "ready", "done": success
        case "warn": warning
        case "bad", "crashed", "failed": danger
        case "loading", "starting", "working", "stopping", "restarting": accent
        default: Color.secondary
        }
    }
}

enum Spacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 16
    static let lg: CGFloat = 24
    static let xl: CGFloat = 32
}

enum Radii {
    static let chip: CGFloat = 10
    static let button: CGFloat = 16
    static let card: CGFloat = 22
}

/// Wide letters for headings and numbers; everything else is the system
/// font. All of them scale with Dynamic Type.
enum NexFont {
    static let hero = Font.system(.largeTitle).weight(.semibold).width(.expanded)
    static let heading = Font.system(.headline).weight(.semibold).width(.expanded)
    static let number = Font.system(.title3).weight(.semibold).width(.expanded).monospacedDigit()
    static let mono = Font.system(.footnote, design: .monospaced)
}
