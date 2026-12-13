import SwiftUI

/// Onboarding step 1: brand + single CTA.
struct WelcomeView: View {
    let onContinue: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: Spacing.lg) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Theme.accentGradient.opacity(0.16))
                    .frame(width: 150, height: 150)
                Image(systemName: "sparkles")
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(Theme.accentGradient)
            }
            .accessibilityHidden(true)
            VStack(spacing: Spacing.xs) {
                Text("Nex AI Hub")
                    .font(.largeTitle.bold())
                Text("Your laptop's AI, on your iPhone and iPad.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            GradientButton(title: "Connect to my laptop",
                           systemImage: "laptopcomputer.and.iphone",
                           action: onContinue)
                .padding(.horizontal, Spacing.lg)
                .padding(.bottom, Spacing.xl)
        }
        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
        .padding()
    }
}