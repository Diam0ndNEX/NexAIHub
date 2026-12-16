import SwiftUI
import UIKit

/// Animation constants (DESIGN.md section 3). Every token collapses to an
/// instant change when the user enabled Reduce Motion, so call sites need
/// no extra checks.
enum Motion {
    private static var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

    /// Standard spring used for most UI transitions.
    static var standardSpring: Animation {
        reduced ? .linear(duration: 0) : .spring(response: 0.35, dampingFraction: 0.85)
    }
    /// Quick snappy animation for small controls.
    static var snappy: Animation {
        reduced ? .linear(duration: 0) : .snappy
    }

    /// New chat message: `.move(edge: .bottom).combined(with: .opacity)`.
    static var messageInsert: Animation {
        reduced ? .linear(duration: 0) : .spring(response: 0.4, dampingFraction: 0.85)
    }

    /// Pulsing caret shown at the end of a streaming message.
    static var caretPulse: Animation {
        reduced ? .linear(duration: 0)
                : .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
    }

    /// Skeleton shimmer sweep.
    static var shimmer: Animation {
        reduced ? .linear(duration: 0)
                : .linear(duration: 1.4).repeatForever(autoreverses: false)
    }

    /// Three-dot typing indicator (use per-dot delay for the stagger).
    static var dotsPulse: Animation {
        reduced ? .linear(duration: 0)
                : .easeInOut(duration: 0.6).repeatForever(autoreverses: true)
    }
}

/// Three dots with staggered scale animation (typing / connecting indicator).
struct TypingDotsView: View {
    var color: Color = .secondary
    @State private var animate = false

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .scaleEffect(animate ? 1.0 : 0.55)
                    .animation(Motion.dotsPulse.delay(Double(i) * 0.18), value: animate)
            }
        }
        .accessibilityHidden(true)
        .onAppear { animate = true }
    }
}