import SwiftUI

// MARK: - GlassCard

/// Card container: ultra-thin material, 1 px stroke, radius 20 continuous.
struct GlassCard<Content: View>: View {
    var padding: CGFloat = Spacing.md
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            }
    }
}

// MARK: - StatTile

/// Dashboard / stats tile: icon + title + big rounded monospaced number.
struct StatTile: View {
    let title: String
    let value: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    var tint: Color = Theme.info

    var body: some View {
        GlassCard {
            HStack(alignment: .top, spacing: Spacing.sm) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.title3)
                        .foregroundStyle(tint)
                        .frame(width: 28)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(value)
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - PillBadge

/// Small capsule badge (model chip, "Loaded", "Vision", ...).
struct PillBadge: View {
    let text: String
    var systemImage: String? = nil
    var tint: Color = Theme.accent

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(tint.opacity(0.14)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1))
        .fixedSize()
    }
}

// MARK: - GradientButton

/// Primary action button with the Nex accent gradient.
struct GradientButton: View {
    let title: String
    var systemImage: String? = nil
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        Button(action: {
            Haptics.tap()
            action()
        }) {
            HStack(spacing: Spacing.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title)
                    .fontWeight(.semibold)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: Radii.button, style: .continuous)
                    .fill(Theme.accentGradient)
            )
            .opacity(isDisabled ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(title)
    }
}

// MARK: - EmptyStateView

/// Empty state: icon + title + one line + optional action (DESIGN.md section 7).
struct EmptyStateView: View {
    let systemImage: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: Spacing.md) {
            Image(systemName: systemImage)
                .font(.system(size: 52, weight: .semibold))
                .foregroundStyle(Theme.accentGradient)
                .accessibilityHidden(true)
            VStack(spacing: Spacing.xxs) {
                Text(title)
                    .font(.title3.bold())
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle, let action {
                GradientButton(title: actionTitle, action: action)
                    .frame(maxWidth: 260)
            }
        }
        .padding(Spacing.lg)
        .frame(maxWidth: 420)
    }
}

// MARK: - ShimmerView

/// Skeleton placeholder with a sweeping highlight (loading state).
struct ShimmerView: View {
    var height: CGFloat = 16
    var cornerRadius: CGFloat = Radii.chip
    @State private var animate = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.quaternary)
            .frame(height: height)
            .overlay {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .white.opacity(0.14), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.5)
                        .offset(x: animate ? geo.size.width : -geo.size.width * 0.5)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .onAppear {
                withAnimation(Motion.shimmer) { animate = true }
            }
            .accessibilityHidden(true)
    }
}

/// Stack of shimmer rows for list / grid loading states.
struct ShimmerRowsView: View {
    var count = 5
    var rowHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: Spacing.sm) {
            ForEach(0..<count, id: \.self) { _ in
                ShimmerView(height: rowHeight, cornerRadius: Radii.button)
            }
        }
        .padding(.horizontal)
    }
}

// MARK: - StreamingCaretView

/// Soft pulsing caret shown at the end of streaming text (DESIGN.md section 3).
struct StreamingCaretView: View {
    @State private var pulse = false

    var body: some View {
        Text("▍")
            .foregroundStyle(Theme.accentCyan)
            .opacity(pulse ? 1.0 : 0.25)
            .animation(Motion.caretPulse, value: pulse)
            .accessibilityHidden(true)
            .onAppear { pulse = true }
    }
}