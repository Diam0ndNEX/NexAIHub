import SwiftUI

// MARK: - Color(hex:)

extension Color {
    /// sRGB color from a 0xRRGGBB value, e.g. `Color(hex: 0x0D0A28)`.
    init(hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

// MARK: - Brand colors and gradients (DESIGN.md section 1)

enum Theme {
    // Background gradient
    static let bgDarkTop = Color(hex: 0x0D0A28)
    static let bgDarkBottom = Color(hex: 0x1A0838)
    static let bgLightTop = Color(hex: 0xF6F5FB)
    static let bgLightBottom = Color(hex: 0xECEAF7)

    // Accent gradient "Nex": cyan -> violet
    static let accentCyan = Color(hex: 0x00D9FF)
    static let accentViolet = Color(hex: 0x9E59FF)
    static let accent = Color(hex: 0x7C6BFF)

    // Semantic
    static let success = Color(hex: 0x3DDC97)
    static let warning = Color(hex: 0xFFB547)
    static let danger = Color(hex: 0xFF5C7A)
    static let info = accentCyan

    static var backgroundGradient: LinearGradient {
        LinearGradient(colors: [bgDarkTop, bgDarkBottom],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Background gradient for the current color scheme (DESIGN.md section 1).
    static func background(scheme: ColorScheme) -> LinearGradient {
        scheme == .dark
            ? LinearGradient(colors: [bgDarkTop, bgDarkBottom],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
            : LinearGradient(colors: [bgLightTop, bgLightBottom],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accentCyan, accentViolet],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Card background material + stroke per DESIGN.md.
    static var cardStroke: Color {
        Color.isDarkEnvironment ? .white.opacity(0.08) : .black.opacity(0.06)
    }
}

extension Color {
    /// True when the current UI environment is dark mode.
    /// `UITraitCollection.current` is safe to read from any context.
    static var isDarkEnvironment: Bool {
        UITraitCollection.current.userInterfaceStyle == .dark
    }
}

// MARK: - Spacing and radii (DESIGN.md section 1)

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
    static let button: CGFloat = 14
    static let card: CGFloat = 20
    static let sheet: CGFloat = 24
}

// MARK: - Typography helpers (DESIGN.md section 2)

enum Type {
    /// Stats numbers: rounded, monospaced digits, bold.
    static func statNumber(_ size: CGFloat = 22) -> Font {
        .system(size: size, weight: .bold, design: .rounded)
    }

    /// Code font (monospaced), size configurable.
    static func code(size: CGFloat = 13) -> Font {
        .system(size: size, design: .monospaced)
    }
}

// MARK: - View modifiers

/// Applies the card look: material background, 1 px stroke, radius 20 continuous.
struct GlassCardModifier: ViewModifier {
    var padding: CGFloat = Spacing.md

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            }
    }
}

extension View {
    func glassCard(padding: CGFloat = Spacing.md) -> some View {
        modifier(GlassCardModifier(padding: padding))
    }
}